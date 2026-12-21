# Argus 1.4 — Implementation Plan (Tier 5 field feedback)

Derived from the Dec 19–20 drive session (ROADMAP.md "Tier 5"). This is the
design/execution doc; ROADMAP.md stays the ordering. Status of each item is
tracked here as we build.

## Headline finding (decides the whole shape of 5B)

**Distance and dwell are already persisted — 5B is a scoring/surfacing change,
not a Vision re-scan.**

- Every human `DetectionMarker` already stores `d` (estimated meters) and
  `timestampMs` (VideoRecording.swift:56–59). Vehicle/plate markers don't carry
  position, which is fine — the moat is about people near the car.
- `Analyzer.computeScore()` already blends proximity (45%) + presence (30%) +
  count (10%) + motion (10%) + plates (5%) (Analyzer.swift:163–177).
- `classifyEventTag()` already gates "Touched" on `d < 1.5m && presence > 3s`
  (EventTag.swift:38–40).

So the work is: (a) refine the scoring math, (b) **surface** distance/dwell on
the scrubber and in the UI, (c) re-anchor "Touched" to a car-perimeter crossing,
(d) make contact events searchable. All of it backfills over existing markers
with no re-decode. No SwiftData schema change is strictly required for the math
(everything recomputes from `markers`), though we add two cached scalars on
`Event` for fast sort/filter (see 5B-4).

Detections are per-frame, **not** tracked frame-to-frame (no identity chains).
Dwell is reconstructed as the longest gap-bounded run (Analyzer.swift:126–144,
`maxGapMs = 3000`). Frames are sampled every 5th (DetectionEngine.swift:102),
~6/sec at 30fps.

---

## Sequencing

1. **5B foundation** — `ProximityProfile` pure helper + tests (no UI, no device
   needed). Backbone for scrubber color, Touched, High Activity.
2. **5B Touched rework** — perimeter-line crossing replaces the 1.5m heuristic.
3. **5B scrubber + High Activity** — color by proximity/dwell; re-score.
4. **5B search recall** — contact/collision concept end-to-end.
5. **5C** — drop auto-keep; notification + sort-to-top.
6. **5D** — event↔event nav, event→Videos jump, Mac export-as-folder.
7. **5E** — idempotency leak, finished-summary alert, throughput, doc fixes.

Each numbered chunk is its own commit (or small group). 5B-1 lands first because
everything else in 5B reads from it.

---

## 5B. Distance- and dwell-aware detection

### 5B-1 — `ProximityProfile` foundation (FIRST)

New pure helper `Argus/Helpers/ProximityProfile.swift`, computed from a
`[DetectionMarker]` (or `[Detection]`) with no Vision, no I/O — fully unit
testable.

Produces, per clip (and foldable per event):
- **Closest approach** (min `d`) — already have it, centralize here.
- **Dwell-by-band**: seconds spent in distance bands, e.g. `<1m`, `1–2m`,
  `2–4m`, `>4m`, using the same gap-bounded-run logic as
  `computePresenceSeconds` so a 50s-apart double walk-by doesn't read as 50s.
- **Proximity×dwell weight**: integral of `proximity(d) · dt` over runs, where
  `proximity(d) = clamp(3.0 / max(d, 0.5), 0, 1)` (reuse the existing curve from
  computeScore for continuity). This is the single number that means "close AND
  sustained."
- **Per-time severity samples**: `[(timestampMs, severity 0–1)]` so the scrubber
  can color each tick by proximity instead of only kind.

Tests (`ArgusTests`): synthetic marker arrays →
- distant crowd (all `d>6`, high count) → low weight, low max severity.
- one person at 0.8m for 4s → high weight, Touched-eligible.
- brief close pass (0.8m for <1s) → high max severity, low dwell weight.
- two walk-bys 50s apart → dwell counts the longer run only, not the sum.

### 5B-2 — "Touched" rework via car-perimeter line

Current: `d < 1.5m && presence > 3s` (EventTag.swift:39) — fires on people near
*other* cars too, since `d` is distance-from-camera, not distance-from-our-car.

Plan:
- Define a **buffered perimeter** in normalized frame space per camera: a region
  just outside our car's hood/trunk/door edge in each Tesla camera's FOV. Our car
  occupies a known, fixed portion of each fixed-mount camera frame, so the
  perimeter is a per-camera constant (front/back/left/right repeaters), not
  per-clip geometry. Encode as a small table keyed off the canonical camera IDs
  in TeslaCamera.swift (same place the FOV table lives).
- "Touched" = a human marker whose bbox **foot point** (bottom-center, derived
  from `x`, `y`, `h`) **crosses into** the perimeter band AND `d` is below a
  tight threshold (contact distance). Crossing (outside→inside) is the signal,
  not mere presence.
- Keep a distance fallback for cameras where the perimeter table is unset, so
  legacy behavior degrades gracefully.
- Connor to confirm exact perimeter insets per camera against real footage
  before locking numbers — ship with conservative defaults + a TUNING comment.

Touches: EventTag.swift (classify), new perimeter table in TeslaCamera.swift,
ProximityProfile (crossing detection). Tests over synthetic trajectories that
cross vs graze the band.

### 5B-3 — Scrubber color + High Activity re-score

**Status: done (new scans).** Scrubber human ticks now fade with distance
(markerColor severity, from the marker's `d` via ProximityProfile.severity).
computeScore rebuilt on the proximity×dwell profile: peak closeness (0.45) +
sustained closeness within ~4 m (0.30) carry the score, so a distant-but-busy
lot no longer clears High on presence+count. Covered by ActivityScoreTests. The
persisted `interestingnessScore` on *existing* events still needs the 5B-4
backfill to pick up the new math; new scans get it immediately.

- **Scrubber** (SyncedMultiCamPlayerView+Controls.swift:158–215): today ticks
  are colored by kind only (human=red, vehicle=purple, plate=blue). Add a
  proximity-driven intensity: human ticks scale from pale→saturated red by the
  5B-1 per-time severity, so a distant pedestrian is faint and a close lingerer
  is vivid. Keep kind hue; modulate alpha/intensity by severity.
- **High Activity** (Analyzer.computeScore + EventChips ScoreBadge:187–210,
  threshold 0.66): replace flat `presence/15` with the 5B-1 proximity×dwell
  weight so distant supermarket crowds stop crossing 0.66. Re-tune the three
  band cutoffs (low/moderate/high) against the drive data. Persisted score is
  `Event.interestingnessScore`; recompute on backfill (see 5B-4).

### 5B-4 — Backfill + cached event scalars

**Status: done.** `Event` gained `proximityWeight` + `closestApproachMeters`
(additive `Double` defaults, `-1`/`EventProximityBackfill.noApproach` = no
measured approach). New helper `EventProximityBackfill` folds an event's clips'
markers through `ProximityProfile` — reconstructing `Detection`s so the existing
`summarize`/`computeScore`/`classifyEventTag` path runs over stored data, with
no re-decode. Scans refresh the scalars inline (`VideoAnalysisRunner.apply →
refreshScalars`); a versioned one-shot launch pass (`proximityBackfillVersion`
in MainView, yields between events) re-scores + re-tags legacy events and caches
their scalars. Footage-less and still-pending events are left untouched. Covered
by `EventProximityBackfillTests`.

- Add two cached `Double` fields to `Event`: `proximityWeight` and
  `closestApproachMeters` (SwiftData default-valued, so migration is additive and
  lossless). They exist for fast list sort/filter and search; the source of
  truth stays the markers.
- One-time backfill pass (Settings → maintenance, same pattern as the old
  "Analyze Behaviors" button, now automatic on launch for legacy events): fold
  each event's clips through ProximityProfile, write the scalars, recompute
  `interestingnessScore` and `tag`. No re-decode — reads `markers` only.

### 5B-5 — Contact/collision search recall

**Status: done.** `SearchTag` gained a `contact` case; `generatePlan` teaches
the model to emit it for hit/struck/bumped/collision queries and translates it
to the stored `touched` tag (`storedTag(forSearchTag:)`), also seeding a
`contact` term so the alias scores. `EventSearchMatcher.haystack` folds a hidden,
fact-derived alias (`contactSearchAliases` = "contact collision impact hit struck
bumped scratched") into a touched event's searchable text — never into the
summary, so the no-invented-actions rule stays intact. Works on both the AI-on
(term + tag bonus + anchoring) and AI-off (literal matcher) paths. Covered by
`ContactSearchTests`. Still TODO: verify against the real "lady hit our car" clip
on re-import. Keys off the `touched` tag as the contact signal (5B-2's output).

Root cause (confirmed): "Touched" is a tag, but the tag is deliberately excluded
from the AI summary text (EventSummarizer.swift:230–233), the summary prompt
*forbids* the word "touch/contact" (135–139), and `SearchTag` has no
collision/impact case (EventNLSearcher.swift:347–352). So a collision clip is
literally unsearchable by meaning.

Plan:
- Add a `contact`/`collision` concept to `SearchTag` and the stage-1 plan
  synonym map ("hit", "struck", "collision", "impact", "bumped", "scratched").
- When 5B-2 fires a perimeter crossing (true contact), write a searchable,
  non-hallucinated phrase into the event's searchable text — e.g. set a
  `contact` flag that `EventSearchMatcher` folds into the haystack
  (EventSearchMatcher.swift:42–53) as "contact with vehicle", WITHOUT loosening
  the summary's no-invented-actions rule (the phrase is fact-derived from a
  geometric crossing, not model narration).
- Verify against the known "lady hit our car" clip once we can re-import it.

---

## 5C. Drop auto save-to-device on flagged plate

**Status: done.** Removed both auto-`keep()` calls (import drain + watchlistDidChange);
manual keep paths untouched. A watchlist match now sets a cached
`Event.matchesWatchlist` flag (kept fresh by
`ImportFollowUpScheduler.reconcileWatchlistFlags` on scan, add, remove, and a
silent launch pass) and `watchlistDidChange` posts the existing ImportAlerts
watchlist banner instead of copying footage. EventsListView floats flagged
events to the top in-memory across all sort modes (not on AI-ranked results).
Covered by WatchlistFlagReconcileTests. Simulator non-functional here — run Cmd-U.


Current: `watchlistDidChange` + post-import drain call
`EventFootageKeeper.keep()` for matching events (ImportFollowUpScheduler.swift:
220–224, 405–416), silently copying footage to device.

Plan:
- Remove the auto-`keep()` calls (keep the manual keep path intact).
- On a new watchlist match, post a notification (ArgusNotifier already has the
  watchlist-match banner at ImportAlerts; reuse it) so the user decides.
- Auto-sort flagged (watchlist-matching) events to the top of the Events list
  when not filtered out — add a sort key in EventsListView's ordering
  (currently score-reverse, EventsListView.swift:219) that floats matches above.

Touches: ImportFollowUpScheduler, EventsListView ordering, maybe a
`matchesWatchlist` cached flag on Event for cheap sorting.

---

## 5D. Navigation & UX

### 5D-1 — Event ↔ event navigation
**Status: done.** EventDetailView now takes `siblings: [Event]` (the list's live
filtered order) + a `navigateTo` closure; the navigationDestination replaces the
top of `path` so each hop swaps the pushed event (Back still returns to the
list). Prev/next are pure (`EventSiblingNavigator`, unit-tested) and surface as
toolbar chevrons (disabled at the ends), macOS ←/→ shortcuts, and an iOS
horizontal-dominant swipe. VERIFY on-device: (a) macOS plain ←/→ while the Notes
field is focused — may need an ⌥ modifier if it steals the cursor keys; (b) the
iOS swipe coexisting with vertical scroll / the player scrubber.

Today detail is a `NavigationStack` push of a single `Event`
(EventsListView.swift:256–281; EventDetailView takes one `@Bindable event`). The
ordered, filtered array lives in the parent (`EventsListRoot` `@Query`), not in
the detail view.
- Pass the ordered event IDs (or an index + provider) into EventDetailView.
- iOS: left/right swipe (`.gesture` / `TabView`-paged detail) to move prev/next.
- macOS: arrow-key commands (`.onKeyPress(.leftArrow/.rightArrow)` or a
  `.keyboardShortcut`) to move prev/next, updating the pushed event.

### 5D-2 — Event → Videos-tab jump + date sort
**Status: done.** A new `VideosTabRouter` (`@Observable`, owned by MainView,
injected into the environment) lets EventDetailView's "Show in Videos" toolbar
button set `revealDay = event.timestamp`; MainView watches it and switches to
the Videos tab, and VideoListView scrolls its unfiltered list to the nearest day
group (ScrollViewReader keyed on each Section's start-of-day) then clears the
request. The Videos tab also gained a sort menu (newest/oldest — flips both the
day order and within-day rows) and a "Jump to date" popover whose graphical
DatePicker scrolls to the nearest day group. The reveal scroll is deferred
~150ms so the just-switched tab has laid out first. VERIFY on-device: (a) the
cross-tab scroll lands on the right day on a large library; (b) the date-jump
popover presentation on iPhone.

- MainView tabs are an enum (`MainTab`), `selectedTab` is `@State`
  (MainView.swift:12–20). VideoListView already accepts `eventTime: Date?` but
  only *filters*; it has no scroll-to-date.
- Add a shared selection object (or a `scrollToDate` binding) so an event can
  switch `selectedTab = .videos` and scroll the unfiltered list to its day group
  via `ScrollViewReader` keyed on the day-group id.
- Add a Videos-tab sort/date control (the grouping is hard-coded reverse-chrono,
  VideoListView.swift:38, 282–290): a menu for newest/oldest + a date picker that
  scrolls to the nearest day group.

### 5D-3 — Mac export as a folder
**Status: verified — no code change.** Audited every Mac path that writes clip
files to a user-chosen location: the per-event "Save clips to folder…"
(`EventShareMenu.saveClips`) writes into a dated subfolder (`saveFolderName`,
lines 214/219), and the multi-event Export (`EventsListView` →
`EventExporter.export`) zips with per-event dated subfolders (`folderName`, line
97). The only loose writes are into temp staging for the share sheet / Quick
Look, which never touch a user directory. The "4 loose files" report maps to one
event's ≤4 clips from the per-event save path — already fixed in 1.3. VERIFY
on-device once: run "Save clips to folder…" and confirm the dated subfolder.

- `EventExporter` already writes dated subfolders into the zip
  (EventExporter.swift:97, 243–248). The loose-files complaint is the per-event
  `EventShareMenu.saveClips` path — already fixed in 1.3 to use a dated subfolder.
  **Verify** the exact "export" action the user hit dropped 4 loose files; if it's
  the multi-event zip export, confirm subfoldering; if it's a different Mac menu,
  point it at the subfolder vend. Likely already resolved by the 1.3 saveClips fix
  — confirm on device before doing more.

### 5D-4 — Exit-event lag / over-scroll (low)
**Status: investigated — skipped by decision.** Root cause is near-certain: the
multi-cam player's `tearDown()` runs in `onDisappear`, and clearing `players`
deallocates the whole `AVPlayer` → `AVPlayerItem` → `AVMutableComposition` +
`videoComposition` graph synchronously on the main thread during the pop
animation — that's the hitch. Connor's repro was a near-max library (extreme
case), so it's not worth a speculative change to this correctness-sensitive file
(carries the -12860 / security-scope fixes). Left as-is; revisit only if it shows
up on normal libraries. Fix if ever needed: hand the drained players to a
background queue so the graph releases off the main thread.

Investigate the hitch leaving a detail view; possibly just teardown cost. Profile
before changing anything.

---

## 5E. Lower priority

### 5E-1 — Watchlist-add idempotency leak (correctness)
**Status: done.** Root cause found by inspection: `VideoAnalysisRunner.apply`
wrote `markersJSON = "[]"` for a zero-detection clip but only called
`modelContext.save()` inside the plate / behavior / proximity branches — none of
which a zero-detection clip trips. So the "[]" write relied on SwiftData
autosave, and when autosave didn't flush before the app was killed the clip
reverted to the default `markersJSON == ""`, matched the unscanned predicate, and
re-queued every launch. Fix: collapsed the three per-branch saves into one
unconditional save at the end of `apply`, so every scanned clip (empty or not)
persists its scanned state immediately — and a multi-signal clip now saves once
instead of three times. Regression test: `UnscannedClipPredicateTests` drives the
exact unscanned predicate over a real store (scanned-empty excluded, truly
unscanned included). VERIFY on-device once: scan, force-quit, relaunch, confirm
zero-detection clips don't re-queue.

Suspected: clips with zero detections re-queue forever. Investigation so far:
`setMarkers([])` *should* write `"[]"` (VideoRecording.swift:68–75), and the
"unscanned" predicate is `markersJSON == ""` (ImportFollowUpScheduler.swift:
334–336). The empty-encode fallback to `""` is unlikely to be the cause.
**Open question — verify first:** is the marker write for a zero-detection clip
actually *persisted*? The analysis loop (VideoAnalysisRunner.swift ~114–122)
relies on SwiftData autosave; confirm with a device/unit test that a scanned
zero-detection clip has `markersJSON == "[]"` in the store after a relaunch. If
autosave isn't flushing, add an explicit save; if it is, the leak is elsewhere
(e.g. the resume predicate also matching `"[]"` somewhere). Don't "fix" before
reproducing.

### 5E-2 — Analysis-finished summary alert
**Status: done.** The "Analysis finished" notification (`VideoAnalyzer.endBatch`)
now appends a one-line result built from the pass's events: "1 event flagged." /
"3 events flagged." / "Nothing notable." Flagged = the same signals the per-kind
banners fire on — a watchlist plate match OR a high-activity score
(`ImportAlerts.flaggedCount`, distinct events, so a watchlist-and-busy event
counts once) — so the summary and the banners always agree. The import pass
(`ImportFollowUpScheduler`) feeds the count from its `alertSnapshots`; the manual
Videos-tab scan passes nil (no event context) and keeps the plain clip count.
Covered by `ImportAlertsTests` (flaggedCount + wording). VERIFY on-device once:
import footage with Argus in the background, confirm the finished banner names
the flagged count.

Extend the existing analysis-finished notification (ArgusNotifier) with a
one-line result: "1 clip flagged" / "nothing notable." Compute from the pass's
new/updated events.

### 5E-3 — Analysis throughput (low)
**Status: instrumented — measuring before optimizing.** Added near-zero-overhead
per-stage timing to `DetectionEngine.runDetections` (`isProfilingEnabled`, on by
default). Each scanned clip logs one greppable `SCAN-PROFILE` line splitting
total into **decode** (copyNextSampleBuffer, paid on every frame since we decode
all and sample 1 in 5) vs **Vision**, with Vision bucketed into frames that run
OCR vs not — so the OCR surcharge falls out as the per-frame gap between buckets.
No detection behavior changed. NEXT: run a real library scan, read the split,
then pick the lever from the numbers.

Deliberately did **not** ship a speculative optimization — each candidate is
risky on this correctness-sensitive, night-security hot path:
- **Skip fully-dark frames** would drop detections exactly when they matter most
  (someone approaching the car at night, lit only dimly). Needs validation that a
  luma gate never suppresses a real approach before it can ship.
- **Raise stride on far/empty clips** risks missing a late-appearing person; a
  clip isn't known-empty until scanned.
- **Parallelize decode** past the current 2-wide bulk window needs thermal
  measurement on iPhone; on macOS it's likely a safe win (not thermally capped)
  but the right value still wants the profile numbers.

Hypothesis from static reading (to confirm with the log): OCR (`VNRecognizeTextRequest`
`.accurate`) is the per-frame hot spot (already strided to 1/3), but full-clip
**decode** may rival it since every frame is decoded to use every 5th — if so the
lever is reader-level striding, not Vision. The `SCAN-PROFILE` decode-vs-vision
split settles it.

1,947 clips in 6h37m. Candidate: parallelize decode, raise frame-sample stride
for far/empty clips, skip fully-dark frames. Measure before optimizing.

### 5E-4 — Verify alert-banner + Seen Before triggers
**Status: verified — no code change.** Both triggers are by-design and correct:

- **Alert banners** (`ImportAlerts.alerts`, fired per import pass from
  `ImportFollowUpScheduler`): a **Watchlist match** banner when an event matched a
  watched plate, and a **High activity** banner when `score > 0.66` AND the event
  isn't already a watchlist hit (dedupe — never two banners for one event). At
  most one banner per kind per pass, naming the newest. These are the same
  signals 5E-2's finished-summary line counts.
- **Seen Before** (`EventPlateSightingsSection` + `PlateSightings.sightings`):
  shows when a plate this event's scan confirmed (≥2 frames → `Event.plateText`)
  also appears on **at least one other event**, matched in OCR-folded form so
  look-alikes count as one vehicle; hidden when nothing repeats.

One correction to this item's premise: Seen Before does **not** require a *prior*
event — it links the focus plate to any other event with the same plate, **past
or future** (sorted newest-first, with a within-a-week "nearby" count). That's
intentional and correct for retroactive imports, where a later import can surface
an earlier sighting. No change needed; closing.

### 5E-5 — Rewrite `BehaviorTestChecklist.md` steps 7–8
**Status: done (doc only).** Steps 7–8 referenced the removed "Analyze Behaviors
in Event Clips" Settings button. Rewrote step 7 ("Detached drive") to test the
automatic flow's graceful degradation — unplug + relaunch, confirm unreachable
footage stays pending/Incomplete and is never marked analyzed-empty or thrown as
an error (matches `resumeUnfinishedAnalysis`, which skips unreachable clips
without burning a retry). Rewrote step 8 to force the re-run via a relaunch (the
resume pass) or the Videos-tab scan button. Updated the intro to note analysis is
automatic and point re-scans at the Videos tab.

The "Analyze Behaviors in Event Clips" button was removed Nov 30; the flow is
automatic now. Update the manual-test steps.

---

## Risks / notes
- 5B threshold tuning is subjective and needs the drive on hand for validation;
  ship conservative defaults with TUNING comments, iterate on device.
- Perimeter geometry (5B-2) is the one genuinely new piece — everything else is
  refinement of existing math. Get Connor's per-camera insets before locking.
- `Event` field additions are additive SwiftData migrations (default values) —
  safe, but test a launch against a pre-1.4 store.
- Never edit the pbxproj; new source files auto-include via the synced folder.
