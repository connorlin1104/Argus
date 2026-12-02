# Argus Roadmap

Prioritized outline for upcoming releases. Each tier gets expanded into a
concrete implementation plan (files to touch, data flow, tests) when we
start it — this document is the ordering, not the design.

Status: 1.2 (build 4) approved and live on the App Store (Nov 2026),
shipping Tier 0 fixes, Evidence Package export, natural-language search,
and Tier 2 behavior classification. Remaining untested paths all need
the Tesla drive on hand: behavior backfill scan, its detached-drive
alert, idempotent re-run, and the detached-drive export warning.

1.3 (Nov 30): built, needs on-device testing. Includes the trajectory
overlay, local notifications (analysis finished, watchlist match, high
activity), the weekly digest, plate re-ID ("Seen Before"), iOS clip
export, hardened import follow-ups, manual events from clips, and the
redesigned import scope sheet. Still to do before shipping: record the two
guide videos and run the device tests.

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

3. **Behavior classification** — DONE (shipped in 1.2). Deterministic
   trajectory rules (`BehaviorClassifier`) over per-frame human bbox
   samples classify walked by / approached / inspected / paced /
   returned. Behaviors persist on `Event.behaviors`, surface as chips, a
   list filter, an Also noted row (detail view + evidence PDF), keyword
   and AI search terms, and movement facts in AI summaries. Legacy
   libraries backfill via Settings → Analyze Behaviors in Event Clips.
   No new ML — enriched `DetectionMarker` positions enable future
   re-classification without a Vision re-scan.
4. **Person/vehicle re-identification** — spike DONE, see
   `docs/reid-spike.md`. Split decision:
   - **Vehicles by plate: DONE (Nov 30).** "Seen Before" card on the event
     page lists every other event with the same plate (OCR-folded, from the
     consensus-verified `Event.plateText`), with a within-a-week count.
     `PlateSightings`, unit-tested.
   - **People by appearance: conditional.** Run the harness
     (`docs/reid-spike-prototype.swift`) on labeled real crops first; go only
     at AUC >= 0.90 on same-camera different-person pairs. Even then the
     claim stays "similar-looking person (same outfit) returned", never
     identity across days. Still BLOCKED on Connor labeling real crops;
     not built.

## Tier 3 — Proactivity & reach

5. **Notifications / weekly digest** — notification plumbing DONE
   (`ArgusNotifier`, Settings toggle, analysis-finished alert
   when Argus isn't frontmost). Fact check: iOS suspends the app on lock and
   video decode fails in the background, so "lock the phone and get pinged
   when analysis is done" only works on macOS today; iOS 26
   `BGContinuedProcessingTask` is worth a device test but reportedly pauses
   while locked. Weekly digest: DONE (Nov 29). Opt-in under Settings → Notifications,
   with a chosen day and time, a "Your Week" sheet (on-device AI recap,
   counts, watchlist hits, standout events), and a View This Week button.
   Watchlist-match and high-activity alerts: DONE (Nov 30). At most one
   banner per kind per import pass (`ImportAlerts`), posted when the
   follow-up analysis finishes; tapping opens the newest event. Each kind
   has its own toggle under Settings → Notifications.
6. **iOS gap closing** — DONE (Nov 30). The multi-cam grid already played
   on iPhone; clip export now works there too (share button in the
   transport bar renders the ±5 s clip and opens the share sheet, including
   Save Video to Photos).

## Tier 4 — Smaller wins (slot in anywhere)

- ~~Natural-language search over AI summaries~~ — DONE, shipped early as
  part of 1.2 (two-stage on-device FoundationModels pipeline, now
  behavior-aware).
- **Redesigned import walkthrough** — PARTLY DONE (Nov 29).
  - Import scope sheet: DONE. It has four choice tiles (Last week / Last
    month / Everything / Pick dates) with sizes, and one Import button, so a
    stray tap never starts an import.
  - Video slot: DONE. `GuideVideoView` plays a muted, looping clip from the
    bundle; drop the file into Argus/ and it plays with no code change.
  - TODO: record `import-scope.mp4` (5–10 s, about 16:9, no audio track).
  - TODO: record a help-sheet video and add
    `GuideVideoView(resource: "import-help")` to the top of
    `ImportInstructionsSheet`. Its text stays as is, per Connor.
- ~~Detected-path trajectory overlay on video playback~~ — DONE (Nov 29):
  fading red path + feet ring per person on each camera tile, P / walking-
  figure toggle. Built from stored `DetectionMarker` positions; legacy
  events without positions show no path (the Analyze Behaviors button was
  removed Nov 30; new imports classify automatically).
- ~~Harden `ImportFollowUpScheduler` / `IncompleteEventDetector`~~ — DONE
  (Nov 30). Drains are serialized, so two can no longer race the
  single-flight analyzer and reveal events that were never scanned. Events
  deleted mid-queue are skipped instead of trapping. At launch (and after
  each import), any event with unscanned clips Argus can reach is resumed,
  up to 3 automatic tries per event; the count resets when a pass scans
  every clip, so a crashing clip can't crash-loop. The analyzing banner
  has Cancel; a cancelled scan stays paused across launches until Resume,
  a new import, or a new watchlist plate.
- ~~Manual event creation from arbitrary footage~~ — DONE (Nov 30). Import
  menu → Select Files… (Files) or Import from Photos… takes any videos
  (RecentClips, loose clips, phone videos) and makes one event per
  continuous stretch (`ManualEventBuilder`). Phone videos use their
  embedded date + GPS and play as one unlabeled video (no camera grid);
  Tesla clips borrow location from the nearest imported event. Then the
  normal scan + summary pipeline runs. Videos
  tab "Transfer to Events" now gets the same zone, trip, scan and summary.
