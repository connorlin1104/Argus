# Argus Roadmap

Prioritized outline for upcoming releases. Each tier gets expanded into a
concrete implementation plan (files to touch, data flow, tests) when we
start it — this document is the ordering, not the design.

Status: 1.2 (build 4) approved and live on the App Store (Nov 2026),
shipping Tier 0 fixes, Evidence Package export, natural-language search,
and Tier 2 behavior classification. Remaining untested paths all need
the Tesla drive on hand: behavior backfill scan, its detached-drive
alert, idempotent re-run, and the detached-drive export warning.

In progress for 1.3 (Nov 29, built, needs on-device testing): trajectory
overlay, local notifications, weekly digest. Re-ID spike written up.
Next up after that: redesigned import walkthrough.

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
   - **Vehicles by plate: GO.** "Plate seen on N events this week" from the
     already-stored, consensus-verified `Event.plateText`. No new Vision work.
   - **People by appearance: conditional.** Run the harness
     (`docs/reid-spike-prototype.swift`) on labeled real crops first; go only
     at AUC >= 0.90 on same-camera different-person pairs. Even then the
     claim stays "similar-looking person (same outfit) returned", never
     identity across days.

## Tier 3 — Proactivity & reach

5. **Notifications / weekly digest** — notification plumbing DONE
   (`ArgusNotifier`, Settings toggle + test button, analysis-finished alert
   when Argus isn't frontmost). Fact check: iOS suspends the app on lock and
   video decode fails in the background, so "lock the phone and get pinged
   when analysis is done" only works on macOS today; iOS 26
   `BGContinuedProcessingTask` is worth a device test but reportedly pauses
   while locked. Weekly digest: IN PROGRESS. Still to pick: watchlist-match
   and high-score-event notifications.
6. **iOS gap closing** — multi-cam grid playback and clip export parity
   (both currently macOS-only).

## Tier 4 — Smaller wins (slot in anywhere)

- ~~Natural-language search over AI summaries~~ — DONE, shipped early as
  part of 1.2 (two-stage on-device FoundationModels pipeline, now
  behavior-aware).
- **Redesigned import walkthrough** — NEXT. Replace the one big text-heavy
  popup (`ImportInstructionsSheet`, six text steps) with a step-by-step
  visual guide; testers still stumble on the Files-app dance. Each step
  gets a short looping video/GIF showing exactly where to tap (find the
  drive, open TeslaCam, the no-Open-button fallback). Connor has a specific
  design in mind — get it from him before building. SwiftUI has no native
  GIF playback, so loops likely ship as small video assets.
- ~~Detected-path trajectory overlay on video playback~~ — DONE (Nov 29):
  fading red path + feet ring per person on each camera tile, P / walking-
  figure toggle. Built from stored `DetectionMarker` positions; legacy
  events need Settings → Analyze Behaviors first.
- Harden `ImportFollowUpScheduler` / `IncompleteEventDetector`
  (stranded-event recovery is fragile per code comments).
- Manual event creation from arbitrary footage.
