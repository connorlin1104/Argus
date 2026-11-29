# Re-identification spike (ROADMAP Tier 2 #4)

**Recommendation: split it in two.**

- **Vehicles, by plate: GO now.** "This plate showed up on 4 events this week" can be built from data Argus already stores, it's accurate, and it needs no new Vision work.
- **People, by appearance: conditional GO.** Spend 1–2 days running the experiment below on real footage. Only build the feature if it passes. Even if it passes, the claim has to be narrow: "a similar-looking person (same outfit) showed up again," within hours or a few days. "Same person all week" is not something any on-device method can promise once clothes change.

## What the pipeline gives us today

- `DetectionEngine.runDetections` decodes each clip (capped at 1920 px; HW3 clips stay 1280×960) and runs Vision on **every 5th frame**, about 7 samples per second. Each sampled frame runs `VNDetectHumanRectanglesRequest` and `VNClassifyImageRequest`, and accurate OCR runs on every 3rd sampled frame. OCR takes most of the scan time.
- **The person boxes and the frame pixels only exist together inside `analyzeFrame`**, which runs in a per-frame `autoreleasepool`. After that the pixels are gone. So appearance prints have to be computed right there, or you have to decode the clip again later.
- What gets saved: `VideoRecording.markersJSON` holds a `DetectionMarker` per detection. Human markers keep the box center (x, y), box **height** (h) and distance (d), but **not the box width and no pixels**. `Event` stores `plateText` (plate reads confirmed in at least 2 frames), `behaviors`, `zone` and lat/lon. `VideoRecording` lives in the local-only `VideosStore`. `Event` lives in `MetadataStore`, which can sync over CloudKit.
- **There is no tracking of individual people.** The "runs" in `BehaviorClassifier.splitRuns` and `computePresenceSeconds` only split on time gaps. If two people are on screen together, their detections end up in the same run.
- **Vehicles are only labeled per frame** (the `VNClassifyImageRequest` vehicle box covers the whole frame). There are no vehicle boxes to crop, so matching vehicles by appearance would need a new detector. Plates are the only realistic way to re-identify vehicles.

## Apple API options

- **`VNGenerateImageFeaturePrintRequest`** (works on all our deployment targets). Measured on this Mac: revision 2 gives **768 Float32 values (3 KB), already scaled to length 1**, so `computeDistance` returns a value between 0 and 2. A cold single crop took about 12 ms. On the Neural Engine, batched into the per-frame `handler.perform`, it should cost a few ms. Set `regionOfInterest` to the person's box and use `.scaleFit` so you don't have to copy pixels. It's a synchronous VN* call, the same style as `DetectionEngine`.
- **Swift `GenerateImageFeaturePrintRequest`** (iOS 18 / macOS 15). The deployment targets are iOS 18.0 and macOS 15.0, so it's available. It gives the same model with an async `perform(on:)` and `distance(to:)`. But the async call doesn't fit the synchronous autoreleasepool loop, so **use the VN API for now**.
- **Honest limits.** A feature print is a general "what does this image look like" vector, trained on whole-image categories. It is **not trained to tell people apart**. In practice it mostly encodes clothing color and shape, body pose, and **the background**. Expected failure modes:
  1. **Background leakage.** Sentry clips of the same car in the same driveway share most of their crop pixels, so two different people at home can look closer to each other than one person at two places. This is the biggest risk, and the experiment tests it directly with "hard negative" pairs (different people, same camera). Masking out the background with `VNGenerateForegroundInstanceMaskRequest` is the fix to try.
  2. **Clothing changes.** Any matching across days fails when the outfit changes. Even purpose-built re-ID models do badly on this.
  3. **Night footage.** Low-light clips are noisy with washed-out color, and color is most of the signal.
  4. **Small people.** On HW3 repeater and pillar cameras a person at 5–8 m is under about 150 px tall. Only print boxes with height ≥ 0.15 of the frame.
- **Alternative: a bundled re-ID model** such as OSNet (512-d output; roughly 1–9 MB depending on width). This is the backup if the experiment comes out marginal. The torchreid code is MIT, but the **public pretrained weights are trained on Market-1501, DukeMTMC (withdrawn) and MSMT17, which are research or non-commercial datasets**. That's a real problem for an App Store app. Those models were also trained on surveillance cameras mounted high, not on low dashcam fisheyes, and they still depend on clothing.

## Design (if the experiment passes)

1. **Track people within a clip.** In `runDetections`, link human boxes between sampled frames with a simple greedy IoU match (IoU ≥ 0.3, gap ≤ 1 s). This gives one track per person and also makes the behavior runs more accurate.
2. **Compute prints during the scan.** Inside `analyzeFrame`, add one `VNGenerateImageFeaturePrintRequest` per qualifying box (h ≥ 0.15), limited to about 1 per track per second, in the same `perform` call. Keep the **3 largest boxes per track**, spread out in time. A 60 s clip with 20 s of a person present adds at most about 20 prints. Compared with the OCR cost, that should be low single-digit percent (measure it).
3. **Storage.** Add a new `@Model AppearanceSample` in **`VideosStore`, which stays local and never syncs** (don't touch `VideoRecording` or `markersJSON`). Fields: `clipStart`, `camera`, `trackStartMs`/`trackEndMs`, `bbox`, `printRevision`, `vector: Data`. Store the vector as Float16 (1.5 KB each; the harness checks that our own L2 distance matches `computeDistance`). That's about 4.5 KB per track, so 1,000 sightings is about 5 MB. Delete rows when their clip is deleted. Adding a new model is a lightweight migration.
4. **Clustering** is pure logic and unit-testable, like `BehaviorClassifier`. Group sightings by location (`Event.zone`, otherwise lat/lon rounded to 3 decimals), over a rolling 7-day window. The distance between two sightings is the median of the 3×3 pairwise distances. Merge sightings with union-find when that distance is below T, with two rules:
   - **Never merge sightings that overlap in time on the same camera.** Two people at once can't be one person.
   - **Use average linkage instead of chaining single links.** Otherwise A≈B and B≈C wrongly merges A with C.

   Count **visits** as distinct events. The same person seen on front and repeater cameras in one incident counts once. With a few hundred sightings this is trivial to compute when needed, so don't store cluster IDs.
5. **UI.** On the event detail (and as a row chip): **"Similar-looking person · 3 visits this week"**. Tapping it lists the other events, with thumbnails pulled from the clip at view time (the `EvidencePackageRenderer` approach). Never save crops. The plate version, "Plate 7ABC123 · 4 events this week", uses the same chip.
6. **Backfill.** Copy the Settings "Analyze Behaviors in Event Clips" button. A cheaper path is possible because markers keep timestamps and heights: for each old track, grab only the 3 frames with the largest h (AVAssetImageGenerator), run human detection again on just those frames to get exact boxes, and print them. No full re-scan. Clips on a disconnected drive are reported, the same way the behavior scan does it.
7. **Privacy.** This compares body and outfit appearance, not identity: no faces, no names, no "tag this person" in v1 (naming would turn it into identification). Vectors stay on the device and in the local store only, never in CloudKit. Settings gets a toggle plus "Delete appearance data". All copy says "similar-looking", never "same person".

## Experiment (1–2 days)

Harness: `docs/reid-spike-prototype.swift` (standalone, typechecks, not in the target).

1. `swift docs/reid-spike-prototype.swift dump <clipsDir> <cropsDir>` finds people, tracks them, and writes the 3 largest crops per track.
2. Sort the crops by hand into `labeled/<person>/`. The goal is **at least 8 people**, with some appearing on 2+ cameras or days. Include people at night and on repeater cameras, plus **different people filmed by the same camera at the same spot**. Your own family and neighbors walking past the parked car is the easiest source.
3. `swift docs/reid-spike-prototype.swift eval <labeledDir> pairs.csv` reports distance spread per pair type, the threshold that allows 2% false matches against hard negatives, recall at that threshold, AUC, and ms per crop. It runs two variants: **A = raw crop** and **B = background masked**.

**GO** (person feature): AUC ≥ 0.90 for same-person-same-day vs. different people, **and** at least 60% same-day recall at ≤ 2% hard-negative false matches, for variant A or B. Cross-day recall is reported but not required; its number decides how strong the UI wording can be.
**MARGINAL** (AUC 0.80–0.90): try 5 crops per track, masking, or the min-of-pairs distance. If it's still marginal, look at a re-ID model with weights we're licensed to ship.
**NO-GO**: AUC < 0.80, or hard negatives mixed in with true matches (background is doing the matching). In that case ship only the plate feature.

Local footage: `~/Downloads/Tesla Footage for Review.zip` (25 clips, two Sentry events on 2025-03-06 and 2025-03-29) is enough to check that the harness runs. It probably doesn't have enough repeat people to settle the question; the clips in the app's ClipStore (`Application Support/Clips`) are a better source.
