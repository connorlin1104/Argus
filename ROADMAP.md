# Argus Roadmap

Prioritized outline for upcoming releases. Each tier gets expanded into a
concrete implementation plan (files to touch, data flow, tests) when we
start it — this document is the ordering, not the design.

Status: 1.2 (build 4) approved and live on the App Store (Nov 2026),
shipping Tier 0 fixes, Evidence Package export, natural-language search,
and Tier 2 behavior classification. Remaining untested paths all need
the Tesla drive on hand: behavior backfill scan, its detached-drive
alert, idempotent re-run, and the detached-drive export warning.

1.3 (build 7): APPROVED and live on the App Store (Dec 20). Device-tested Dec 19–20 against a ~300 GB Tesla drive.
Includes the trajectory overlay, local notifications (analysis finished,
watchlist match, high activity), the weekly digest, plate re-ID ("Seen
Before"), iOS clip export, hardened import follow-ups, manual events from
clips, and the redesigned import scope sheet. Guide video DONE: a single
portrait screen-recording (`import-scope.mp4`) now feeds both the scope
sheet and the import-help sheet; `GuideVideoView` auto-sizes to the clip's
real shape. Core flows passed (idempotent re-run, watchlist scan, analysis
on launch). The drive session surfaced a punch list — see "Tier 5 — Field
feedback" below.

1.4 (in progress): working the Tier 5 backlog. Full execution plan in
docs/plan-1.4.md. Headline finding: distance and dwell are already stored on
every human marker, so 5B is a scoring/surfacing change, not a Vision re-scan.
Started with the 5B foundation — `ProximityProfile` folds a clip's markers into
a proximity-by-dwell rollup (closest approach, a proximity-times-dwell weight,
per-band dwell seconds, per-time severity samples) that the scrubber coloring,
High Activity re-score, and Touched rework all read from.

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
    bundle; drop the file into Argus/ and it plays with no code change. It
    now reads the clip's natural size (rotation applied) and sizes to it,
    capped at 360 pt tall, so a portrait phone recording doesn't pillar-box.
  - Guide video: DONE (Dec 19). One 8 s portrait screen recording
    (`import-scope.mp4`, audio stripped) covers both slots —
    `ImportInstructionsSheet` now points its slot at `ImportScopeSheet.guideVideo`.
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

## Tier 5 — Field feedback (Dec 19–20 drive session)

Punch list from testing 1.3 against a ~300 GB real Tesla drive. The headline
theme is that detection ignores distance and dwell time, which makes "High
Activity" and "Touched" mostly noise. Grouped by priority.

### 5A. Build-6 bug fixes (ship-blockers)

All DONE (Dec 20). The three clip actions shared one root cause: when
`EventFileVendor.vend` can't resolve the footage (unplugged drive, moved
files) it threw, the catch only `print`ed, and the action silently no-oped.
Fix: a host-owned `shareWarning` binding (same teardown pattern as
`quickLookURL`) threaded through `EventShareMenu` → `EventRowContextMenu` →
`EventsListView`/`EventDetailView`, surfaced as a "Can't read footage" alert.

- **Share clips — silent when drive disconnected.** DONE. Empty staging now
  raises the alert instead of `presentShare` bailing on `[]`.
- **Save clips to folder — silent failure + loose files.** DONE. Now writes
  into a dated subfolder ("`<name> yyyy-MM-dd HH-mm-ss`"), reveals it in
  Finder on success, and alerts on total/partial read failure.
- **Quick Look — no-op when drive disconnected.** DONE. Nil staging raises
  the alert.
- **Videos-tab delete copy is inaccurate.** DONE. Dropped the false "only
  show in this list" claim; reworded to "removes only the clips not attached
  to any event." Behavior was already correct.

### 5B. Distance- and dwell-aware detection (the moat — biggest items)

- **Distance must weight severity.** Today the scrubber paints the same red
  for a person right next to the car and one barely visible in the distance.
  Color/severity should scale with proximity.
- **Dwell time matters as much as distance.** Someone close for a *long* time
  = high activity; someone merely walking past (close but briefly) = not.
  Combine proximity × sustained duration.
- **High Activity rework (depends on the two above).** Currently near-useless:
  dominated by false positives from distant pedestrians (e.g. a busy
  supermarket lot). Re-score with distance + dwell so far-away crowds stop
  flagging.
- **Car-perimeter line / bounding box for contact detection.** Draw a
  buffered perimeter (an imaginary line a bit outside the car) on every clip;
  something crossing into it is a strong signal of contact/intrusion.
  (Connor to elaborate on exact geometry if needed.)
- **"Touched" rework.** The current Touched banner is useless — it mostly
  fires on people touching *other* cars nearby. Re-anchor it to our car via
  the perimeter line above: a crossing of the buffered line becomes the
  Touched signal instead of the current heuristic.
- **AI search + summary recall is poor.** A known collision clip ("a lady hit
  our car") couldn't be found through any search phrasing; Connor had to dig
  manually for ~1 hour. Improve NL-search recall and the summary's coverage
  of contact/impact events.

### 5C. Behavior change

- **Drop auto save-to-device on a flagged plate.** Instead: post a
  notification so the user knows, and auto-sort flagged events to the top of
  the Events tab (when not filtered out), rather than silently keeping
  footage. (Supersedes the current `watchlistDidChange` auto-keep.)

### 5D. Navigation & UX

- **Event-to-event navigation.** Moving between events requires open → exit →
  remember place → open next. Add iOS left/right swipe between events and Mac
  arrow-key navigation.
- **Jump from an event to its clips in the Videos tab.** With ~10 000 videos,
  finding the matching date means tedious scrolling. Add a "find more in
  Videos tab" action that jumps to the event's date, and/or a top-of-list
  sort / date-input control on the Videos tab.
- **Mac export as a folder.** Exporting on Mac drops 4 loose files; bundle
  them into one folder containing the 4 clips.
- **Exit-event lag on Mac (low).** Brief hitch when leaving an event, plus
  over-scroll (one scroll gesture travels too far). Possibly just lag.

### 5E. Lower priority

- **Analysis throughput (low).** 1 947 clips took 6 h 37 m. Expected, but a
  candidate for later optimization.
- **Verify alert-banner + Seen Before triggers.** Neither surfaced in testing;
  likely by design (Seen Before needs the same plate in a *prior* event, and
  the matched plate appeared in only one). Confirm the exact conditions.
- **Watchlist-add idempotency.** A second watchlist add re-scanned 41 clips
  when it should have found 0. Suspect clips with *no* detections never get
  their `markersJSON` written ("" instead of "[]"), so they look unscanned
  forever and re-queue on every add. Fast today, but a correctness leak.
- **Analysis-finished summary alert.** After a scan, tell the user what was
  (or wasn't) found — e.g. "1 clip flagged." Extends the existing
  analysis-finished notification.
- **Rewrite `BehaviorTestChecklist.md` steps 7–8** for the automatic flow
  (the "Analyze Behaviors in Event Clips" button was removed Nov 30).
