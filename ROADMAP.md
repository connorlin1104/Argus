# Argus Roadmap

Prioritized outline for upcoming releases. Each tier gets expanded into a
concrete implementation plan (files to touch, data flow, tests) when we
start it — this document is the ordering, not the design.

Status: 1.1 approved and released (Nov 2026). 1.2 (Tier 0 fixes +
Evidence Package + natural-language search) is fully verified. Tier 2
behavior classification was built on top of it (Nov 2026) and passed its
manual test round; 1.2 and Tier 2 ship together to App Store review
(include a sample footage zip in the review notes). Remaining untested
paths all need the Tesla drive on hand: behavior backfill scan, its
detached-drive alert, idempotent re-run, and the detached-drive export
warning.

## Tier 0 — Bug fixes (shipped in 1.2)

1. **Lock-mid-scan silent partial scans** — DONE, verified on device
   Nov 17. Interrupted decodes are flagged via `reader.status`, never
   persisted, retried once at batch end; idle timer disabled while
   scanning.
2. **Frozen playback past 1:00** — DONE, verified on device Nov 17. The
   stitcher sets `item.videoComposition` on cross-file compositions
   (FigFilePlayer -12860 workaround) and logs creation failures loudly.

## Tier 1 — Evidence Package export (shipped in 1.2)

DONE, verified on macOS and iPhone. Every exported event folder includes
`evidence-report.pdf` beside `event.json`: print-styled report with map
snapshot, AI summary, marker-picked video stills with captions, metadata
table, watchlist callout, and possible plate reads grouped by similarity.
Per-event share menu offers Share clips / Share report / Quick Look, plus
macOS save-to-disk actions. Rendered via SwiftUI `ImageRenderer` into a
vector CGContext PDF; stills picked from persisted detection markers
(`EventStillPicker`, unit-tested); PDF failures never fail the export.

## Tier 2 — Smarter detection (the moat)

3. **Behavior classification** — DONE (ships with 1.2). Deterministic
   trajectory rules (`BehaviorClassifier`) over per-frame human bbox
   samples classify walked by / approached / inspected / paced /
   returned. Behaviors persist on `Event.behaviors`, surface as chips, a
   list filter, an Also noted row (detail view + evidence PDF), keyword
   and AI search terms, and movement facts in AI summaries. Legacy
   libraries backfill via Settings → Analyze Behaviors in Event Clips.
   No new ML — enriched `DetectionMarker` positions enable future
   re-classification without a Vision re-scan.
4. **Person/vehicle re-identification** — "same person appeared 3× this
   week" via Vision feature prints: appearance clustering, explicitly not
   facial identification. Needs a feasibility spike before committing.

## Tier 3 — Proactivity & reach

5. **Notifications / weekly digest** — local notification on watchlist
   match or high-score event; LLM-generated weekly rollup of notable
   events.
6. **iOS gap closing** — multi-cam grid playback and clip export parity
   (both currently macOS-only).

## Tier 4 — Smaller wins (slot in anywhere)

- ~~Natural-language search over AI summaries~~ — DONE, shipped early as
  part of 1.2 (two-stage on-device FoundationModels pipeline, now
  behavior-aware).
- **Better import instructions** — the how-to-import sheet
  (`ImportInstructionsSheet`) is six text steps; testers still stumble on
  the Files-app dance. Add an animated walkthrough of finding the drive
  and opening TeslaCam — authored as a GIF, but likely embedded as a
  short looping video or frame sequence, since SwiftUI has no native GIF
  playback and a video asset is smaller at screen-recording sizes.
  Consider one loop per tricky step (find the drive, the no-Open-button
  fallback) rather than a single long one.
- Detected-path trajectory overlay on video playback — cheaper than
  originally scoped: Tier 2 now persists per-frame x/y/height on
  `DetectionMarker`, so the path data already exists.
- Harden `ImportFollowUpScheduler` / `IncompleteEventDetector`
  (stranded-event recovery is fragile per code comments).
- Manual event creation from arbitrary footage.
