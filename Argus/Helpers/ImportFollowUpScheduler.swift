//
//  ImportFollowUpScheduler.swift
//  Argus
//
//  Queues the autonomous post-import work (AI summaries + Vision clip scans)
//  so it only starts once importing has fully settled. Big imports used to
//  race their own follow-up work: each import kicked off a scan immediately,
//  and any import that landed while a scan was running had its batch dropped
//  (the analyzer is single-flight). Now every import enqueues its fresh
//  models here; the drain waits for all in-flight imports plus a quiet
//  period, merges the queued batches, and runs the follow-ups once.
//

import Foundation
import SwiftData

@MainActor
final class ImportFollowUpScheduler {

    static let shared = ImportFollowUpScheduler()

    /// TUNING: quiet period after the last import before auto-work starts.
    /// Long enough to bridge back-to-back picker sessions, short enough that
    /// a single import doesn't feel unresponsive.
    private let settleSeconds: Double = 5

    /// Set by a user-initiated resume so the next drain skips the settle
    /// wait and the progress banner appears right after the tap.
    private var startNextDrainImmediately = false

    /// TUNING: concurrent clip scans for the per-event priority slices.
    #if os(iOS)
    private let priorityConcurrency = 2
    #else
    private let priorityConcurrency = 4
    #endif

    private var activeImports = 0
    private var pendingEvents: [Event] = []
    private var pendingVideos: [VideoRecording] = []
    private var drainTask: Task<Void, Never>? = nil
    /// True while a drain is running its chunks. Only one drain runs at a
    /// time: two interleaved drains raced each other into the single-flight
    /// analyzer, and the loser's events were revealed without ever being
    /// scanned. Batches queued meanwhile run when the current drain ends.
    private var isDraining = false

    /// UserDefaults key: automatic analysis attempts per event key. An
    /// event whose scan keeps dying (a clip that crashes the app) stops
    /// being retried after `maxAutoAttempts`; a finished pass clears its
    /// count. Replaces the old once-ever guard, which treated every
    /// force-quit as a crash and then revealed unscanned events as done.
    static let attemptCountsKey = "analysisAutoAttemptCounts"
    /// TUNING: automatic tries per event before Argus stops retrying it.
    static let maxAutoAttempts = 3

    /// UserDefaults key: the user cancelled analysis from the banner.
    /// Launches then leave unscanned events alone (they used to restart the
    /// scan every time the app opened) until the user taps Resume or
    /// imports something new.
    static let pausedKey = "analysisPausedByUser"

    /// UserDefaults key: hide the "Analysis paused / Resume" banner. Set by
    /// the banner's Cancel (which stops analysis for good, no resume
    /// nagging), cleared by Pause. Auto-restart is governed by `pausedKey`
    /// either way; this key only controls the banner.
    static let pausedBannerHiddenKey = "analysisPauseBannerHidden"

    static var isPausedByUser: Bool {
        UserDefaults.standard.bool(forKey: pausedKey)
    }

    /// Called by VideoAnalyzer.requestPause / requestCancel. The running
    /// drain notices `cancelRequested` and wraps up on its own.
    func userPausedAnalysis(showResumeBanner: Bool = true) {
        UserDefaults.standard.set(true, forKey: Self.pausedKey)
        UserDefaults.standard.set(!showResumeBanner, forKey: Self.pausedBannerHiddenKey)
    }

    /// Call when an import begins. Pauses any scheduled (not yet started)
    /// drain so the follow-up work never overlaps a running import.
    func importWillStart() {
        // A new import (or a manual event) is the user asking for analysis
        // again, so it lifts a pause from the banner's Cancel.
        UserDefaults.standard.set(false, forKey: Self.pausedKey)
        activeImports += 1
        drainTask?.cancel()
        drainTask = nil
    }

    /// Call when an import finishes, with the models it actually inserted.
    /// Schedules the merged follow-up pass once no imports remain in flight.
    func importDidFinish(events: [Event], videos: [VideoRecording], modelContext: ModelContext) {
        pendingEvents.append(contentsOf: events)
        pendingVideos.append(contentsOf: videos)
        activeImports = max(0, activeImports - 1)
        scheduleDrain(modelContext: modelContext)
    }

    private func scheduleDrain(modelContext: ModelContext) {
        guard activeImports == 0, !isDraining else { return }
        guard !pendingEvents.isEmpty || !pendingVideos.isEmpty else { return }
        drainTask?.cancel()
        let delay = startNextDrainImmediately ? 0 : settleSeconds
        startNextDrainImmediately = false
        drainTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            await self.drain(modelContext: modelContext)
        }
    }

    private func drain(modelContext: ModelContext) async {
        // Another import may have started during the quiet period; it will
        // reschedule us when it finishes.
        guard activeImports == 0, !isDraining else { return }
        drainTask = nil
        isDraining = true
        defer {
            isDraining = false
            // Batches that arrived mid-drain (imports or Settings re-runs)
            // were held back by isDraining; start them now.
            scheduleDrain(modelContext: modelContext)
        }

        let watchlistEntries = (try? modelContext.fetch(FetchDescriptor<Watchlist>())) ?? []
        var alertSnapshots: [ImportAlerts.Snapshot] = []
        var batchOpen = false
        // One round per queued batch. A batch that lands mid-scan (the user
        // imports more while analysis runs) extends the running banner count
        // and scans in this same pass — the tally adds up instead of the
        // chip finishing and restarting at zero for the second import.
        rounds: while true {
            let (events, videos) = consumePending()
            if events.isEmpty && videos.isEmpty { break }

            // Event-by-event: scan one event's clips, summarize that event,
            // then move to the next. Scanning the entire import before
            // writing any summary left every event with an empty scrubber
            // and a placeholder summary until the whole batch finished
            // (minutes on big imports); this way the newest event is fully
            // usable within seconds.
            var remaining = videos
            var chunks: [(event: Event, videos: [VideoRecording])] = []
            for event in events.sorted(by: { $0.timestamp > $1.timestamp }) {
                let t = event.timestamp
                let matched = remaining.filter {
                    EventClipMatcher.covers(start: $0.startTime, end: $0.endTime, timestamp: t)
                }
                remaining.removeAll { clip in matched.contains { $0 === clip } }
                // The trigger camera's clip is the one the user opens first —
                // scan it ahead of the other angles.
                let triggerCam = TeslaCamera.canonical(event.camera)
                let ordered = matched.sorted { a, b in
                    (TeslaCamera.canonical(a.camera) == triggerCam ? 0 : 1)
                        < (TeslaCamera.canonical(b.camera) == triggerCam ? 0 : 1)
                }
                chunks.append((event, ordered))
            }

            // One batch across every round so the progress chip shows
            // overall progress instead of restarting per event or per import.
            let matchedCount = chunks.reduce(0) { $0 + $1.videos.count }
            if batchOpen {
                VideoAnalyzer.shared.extendBatch(by: matchedCount)
            } else {
                // Join-aware: if a manual Videos-tab scan is mid-batch, this
                // folds the round into its open banner count (one continuous
                // tally) instead of waiting for it to finish and restarting
                // the chip at zero.
                VideoAnalyzer.shared.beginBatch(total: matchedCount)
                batchOpen = true
            }
            // Serialize with any scan already decoding (the manual scan this
            // round may have batch-joined, or a run still winding down):
            // the count is already merged above, but stacking this round's
            // decodes on top of its would double the concurrency.
            while VideoAnalyzer.shared.scansInFlight > 0
                    || EventsImportRunner.autoSummaryRunner.isRunning {
                if VideoAnalyzer.shared.cancelRequested {
                    abandon(chunks.map(\.event), modelContext: modelContext)
                    break rounds
                }
                try? await Task.sleep(for: .seconds(1))
            }
            for (index, chunk) in chunks.enumerated() {
                // A new import reads the same drive this scan decodes from —
                // racing it starves the decoder and the skipped clips made
                // the import look like it had cancelled this pass. Hold
                // between events until the import lands; its batch joins
                // this count in the next round.
                while activeImports > 0 || EventsImportRunner.isImportRunning {
                    if VideoAnalyzer.shared.cancelRequested { break }
                    VideoAnalyzer.shared.currentTaskLabel = "Paused while importing…"
                    try? await Task.sleep(for: .seconds(1))
                }
                if VideoAnalyzer.shared.cancelRequested {
                    abandon(chunks[index...].map(\.event), modelContext: modelContext)
                    break rounds
                }
                // The user can delete an event (or its clips) while earlier
                // chunks scan; skip it instead of trapping on a dead model.
                if chunk.event.isDeleted || chunk.event.modelContext == nil {
                    VideoAnalyzer.shared.skipTicks(chunk.videos.count, label: "Skipped (event deleted)")
                    continue
                }
                let liveVideos = chunk.videos.filter { !$0.isDeleted && $0.modelContext != nil }
                let chunk = (event: chunk.event, videos: liveVideos)
                var scannedCount = 0
                if !chunk.videos.isEmpty {
                    scannedCount = await VideoAnalysisRunner.runAnalysis(
                        videos: chunk.videos,
                        analyzer: VideoAnalyzer.shared,
                        modelContext: modelContext,
                        manageBatch: false,
                        // A chunk is one event's camera angles (~4 clips) and the
                        // user is actively waiting on it. On the Mac, scan them
                        // all at once; iPhones can't afford 4 concurrent decode
                        // pipelines while the user may also be playing clips.
                        maxConcurrent: priorityConcurrency
                    )
                }
                // Cancelled mid-event: its partial scan isn't a finished pass,
                // so don't summarize it or mark it complete.
                if VideoAnalyzer.shared.cancelRequested {
                    abandon(chunks[index...].map(\.event), modelContext: modelContext)
                    break rounds
                }
                // Every clip unreachable or undecodable: nothing was analyzed,
                // so a summary would wrongly claim "no activity". This was the
                // "68 clips in 2 seconds" pass that marked everything complete.
                let scanFailed = !chunk.videos.isEmpty && scannedCount == 0
                if EventSummarizer.isAvailable && !scanFailed {
                    await EventsImportRunner.autoSummaryRunner.runAndWait(
                        events: [chunk.event],
                        modelContext: modelContext
                    )
                }
                // A watchlist plate match flags the event so it floats to the top
                // of the Events list and the pass's heads-up banner names it. We no
                // longer auto-copy the footage — the user decides whether to keep it
                // (the banner is the prompt). Computed once here and reused for the
                // alert snapshot below.
                let watchMatches = watchlistEntries.isEmpty ? [] :
                    WatchlistMatcher.matches(event: chunk.event, in: watchlistEntries)
                chunk.event.matchesWatchlist = !watchMatches.isEmpty
                // Scan + summary done — reveal the event in the list. Saved per
                // chunk so each event appears the moment it's ready instead of
                // when the whole batch lands. An event whose chunk matched no
                // clips (and that has none in the store from an earlier import)
                // gets the Incomplete chip instead of silently looking done; a
                // completed pass clears the flag, so re-running analysis on a
                // rescued event self-heals.
                chunk.event.analysisIncomplete = scanFailed || (chunk.videos.isEmpty
                    && !storeHasClips(for: chunk.event, modelContext: modelContext))
                chunk.event.isPendingAnalysis = false
                // Reset the retry budget only when every clip scanned — an
                // event with one corrupt clip would otherwise reset and retry
                // on every launch forever.
                if scannedCount == chunk.videos.count { Self.clearAttempts(for: chunk.event) }
                do { try modelContext.save() } catch {
                    print("modelContext.save failed: \(error)")
                }
                let plates = watchMatches.map { $0.entry.plateText.uppercased() }
                alertSnapshots.append(ImportAlerts.Snapshot(
                    key: EventsImportRunner.eventKey(chunk.event),
                    name: chunk.event.displayName,
                    timestamp: chunk.event.timestamp,
                    score: chunk.event.interestingnessScore,
                    watchlistPlates: plates))
            }
            // Round done. If an import is still in flight, wait here with
            // the batch open so its clips extend this count in the next
            // round instead of draining later as a fresh batch.
            while activeImports > 0 || EventsImportRunner.isImportRunning {
                if VideoAnalyzer.shared.cancelRequested { break rounds }
                VideoAnalyzer.shared.currentTaskLabel = "Paused while importing…"
                try? await Task.sleep(for: .seconds(1))
            }
        }
        guard batchOpen else { return }
        // Heads-up banners (watchlist match, high activity): at most one per
        // kind for the whole pass. Posted even while Argus is frontmost —
        // the user may be on another tab, and these are the events they'd
        // want to jump to.
        for alert in ImportAlerts.alerts(for: alertSnapshots) {
            ArgusNotifier.shared.post(alert.kind, title: alert.title,
                                      body: alert.body, eventKey: alert.eventKey)
        }
        // Clips no event's timestamp falls inside (the other minutes of a
        // Sentry save) are NOT scanned automatically — sweeping the whole
        // library pegged the phone for the better part of an hour on big
        // imports, and the timeline already surfaces those clips. The
        // Videos tab's manual scan covers them if the user wants markers.
        VideoAnalyzer.shared.endBatch(
            flaggedEvents: ImportAlerts.flaggedCount(for: alertSnapshots))
    }

    /// Pop everything queued so far: deduped (a post-import incomplete retry
    /// can queue the same fresh clip the import itself queued) and filtered
    /// of anything the user deleted while it sat in the queue — touching a
    /// deleted model's properties traps.
    private func consumePending() -> (events: [Event], videos: [VideoRecording]) {
        var seenEvents = Set<ObjectIdentifier>()
        let events = pendingEvents.filter {
            !$0.isDeleted && $0.modelContext != nil && seenEvents.insert(ObjectIdentifier($0)).inserted
        }
        var seenVideos = Set<ObjectIdentifier>()
        let videos = pendingVideos.filter {
            !$0.isDeleted && $0.modelContext != nil && seenVideos.insert(ObjectIdentifier($0)).inserted
        }
        pendingEvents = []
        pendingVideos = []
        return (events, videos)
    }

    /// Wrap up events a Cancel left unfinished: reveal any still hidden
    /// (fresh imports wait for their scan) and give back the automatic try
    /// they were charged, since a cancel isn't a crash.
    private func abandon(_ events: [Event], modelContext: ModelContext) {
        var counts = Self.attemptCounts()
        for event in events where !event.isDeleted && event.modelContext != nil {
            if event.isPendingAnalysis {
                event.isPendingAnalysis = false
                event.analysisIncomplete = !storeHasClips(for: event, modelContext: modelContext)
            }
            let key = EventsImportRunner.eventKey(event)
            if let n = counts[key] {
                counts[key] = n > 1 ? n - 1 : nil
            }
        }
        Self.saveAttempts(counts)
        do { try modelContext.save() } catch {
            print("modelContext.save failed: \(error)")
        }
    }

    /// Reveal events left hidden by a previous session (app quit or crashed
    /// mid-scan — the pending queues are in-memory, so their follow-ups are
    /// gone). Called once at launch, before any import can queue; follow
    /// with resumeUnfinishedAnalysis to re-queue their scans.
    func releaseStrandedEvents(modelContext: ModelContext) {
        guard activeImports == 0, pendingEvents.isEmpty else { return }
        let descriptor = FetchDescriptor<Event>(
            predicate: #Predicate { $0.isPendingAnalysis == true }
        )
        guard let stranded = try? modelContext.fetch(descriptor), !stranded.isEmpty else { return }
        let windows = IncompleteEventDetector.clipWindows(modelContext: modelContext)
        for event in stranded {
            // Revealed right away, not re-hidden: the resumed pass fills in
            // markers and the summary in place. Only events with no footage
            // at all get the Incomplete chip — on playable footage it reads
            // as data loss (tester feedback 2026-09-20).
            event.isPendingAnalysis = false
            event.analysisIncomplete = !IncompleteEventDetector.hasAssociatedVideo(
                timestamp: event.timestamp, windows: windows)
        }
        do { try modelContext.save() } catch {
            print("modelContext.save failed: \(error)")
        }
    }

    /// Re-queue every event that still has unscanned clips Argus can open
    /// now: a session killed mid-analysis, a scan that failed (offline
    /// iCloud, drive unplugged), or footage imported after the event. One
    /// rule covers the old launch rescue and the Settings re-run button.
    /// Only the unscanned clips are queued, so a resumed event picks up
    /// where it stopped. Call at launch (after releaseStrandedEvents) and
    /// after each import.
    /// - Parameter userInitiated: the banner's Resume button. Lifts the
    ///   pause and ignores the automatic-try limit (that limit only exists
    ///   to stop a crashing clip from looping on every launch).
    /// - Returns: whether anything was queued.
    @discardableResult
    func resumeUnfinishedAnalysis(modelContext: ModelContext, userInitiated: Bool = false) -> Bool {
        if userInitiated {
            UserDefaults.standard.set(false, forKey: Self.pausedKey)
        } else if Self.isPausedByUser {
            return false
        }
        // `== ""` rather than .isEmpty — SwiftData mistranslates .isEmpty on
        // stored strings. A scanned clip always has markers ("[]" if empty).
        let unscanned = (try? modelContext.fetch(FetchDescriptor<VideoRecording>(
            predicate: #Predicate<VideoRecording> { $0.markersJSON == "" }
        ))) ?? []
        guard !unscanned.isEmpty else { return false }
        let events = ((try? modelContext.fetch(FetchDescriptor<Event>())) ?? [])
            .filter { !$0.isPendingAnalysis }
        var attempts = Self.attemptCounts()
        var retryEvents: [Event] = []
        var retryVideos: [VideoRecording] = []
        var reachability: [PersistentIdentifier: Bool] = [:]
        for event in events {
            let key = EventsImportRunner.eventKey(event)
            guard userInitiated || attempts[key, default: 0] < Self.maxAutoAttempts else { continue }
            let t = event.timestamp
            let clips = unscanned.filter {
                EventClipMatcher.covers(start: $0.startTime, end: $0.endTime, timestamp: t)
            }
            let reachable = clips.filter { clip in
                if let known = reachability[clip.persistentModelID] { return known }
                let ok = Self.isReachable(clip)
                reachability[clip.persistentModelID] = ok
                return ok
            }
            // Unreachable footage isn't counted as a try: wait for a launch
            // with the drive attached instead of burning attempts.
            guard !reachable.isEmpty else { continue }
            attempts[key, default: 0] += 1
            retryEvents.append(event)
            retryVideos.append(contentsOf: reachable)
        }
        guard !retryEvents.isEmpty else { return false }
        Self.saveAttempts(attempts)
        enqueue(events: retryEvents, videos: retryVideos, modelContext: modelContext,
                immediately: userInitiated)
        return true
    }

    /// Whether a clip's file can be opened now. Offloaded iCloud files
    /// aren't readable yet but can be downloaded, so they count.
    private static func isReachable(_ clip: VideoRecording) -> Bool {
        guard let url = BookmarkResolver.resolveURL(for: clip) else { return false }
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.isReadableFile(atPath: url.path)
            || UbiquitousFile.isInICloud(url)
    }

    private static func attemptCounts() -> [String: Int] {
        UserDefaults.standard.dictionary(forKey: attemptCountsKey) as? [String: Int] ?? [:]
    }

    private static func saveAttempts(_ counts: [String: Int]) {
        // TUNING: cap remembered entries so the defaults entry stays small.
        let trimmed = counts.count > 500
            ? Dictionary(uniqueKeysWithValues: counts.sorted { $0.value > $1.value }.prefix(500).map { ($0.key, $0.value) })
            : counts
        UserDefaults.standard.set(trimmed, forKey: attemptCountsKey)
    }

    private static func clearAttempts(for event: Event) {
        var counts = attemptCounts()
        guard counts.removeValue(forKey: EventsImportRunner.eventKey(event)) != nil else { return }
        saveAttempts(counts)
    }

    /// A plate was added to the watchlist. Stand-in for the old Settings
    /// "Scan Event Clips for Plates" button: scan event clips that still have
    /// no plate reads, then re-flag already-scanned events that match now so
    /// they float to the top of the list, and post the watchlist banner for
    /// the new matches so the user can decide whether to keep the footage (we
    /// no longer copy it automatically). Counts as a user request, so it lifts
    /// a Cancel pause.
    func watchlistDidChange(modelContext: ModelContext) {
        resumeUnfinishedAnalysis(modelContext: modelContext, userInitiated: true)
        let newlyMatched = Self.reconcileWatchlistFlags(modelContext: modelContext)
        notifyWatchlistMatches(newlyMatched, modelContext: modelContext)
    }

    /// Recompute every event's cached `matchesWatchlist` flag against the
    /// current watchlist so flagged events float to the top of the Events
    /// list. Fresh on both add and remove (a deleted plate un-flags its
    /// events) and self-healing at launch. Returns the events whose flag
    /// flipped false→true, for a heads-up; the launch pass ignores that.
    @MainActor
    @discardableResult
    static func reconcileWatchlistFlags(modelContext: ModelContext) -> [Event] {
        let entries = (try? modelContext.fetch(FetchDescriptor<Watchlist>())) ?? []
        let events = (try? modelContext.fetch(FetchDescriptor<Event>())) ?? []
        var newlyMatched: [Event] = []
        var changed = false
        for event in events {
            let matched = !entries.isEmpty
                && !WatchlistMatcher.matches(event: event, in: entries).isEmpty
            if matched && !event.matchesWatchlist { newlyMatched.append(event) }
            if event.matchesWatchlist != matched {
                event.matchesWatchlist = matched
                changed = true
            }
        }
        if changed { try? modelContext.save() }
        return newlyMatched
    }

    /// Post the shared watchlist banner (ImportAlerts) for events that just
    /// started matching, so adding a plate pings the user the same way a fresh
    /// import does.
    private func notifyWatchlistMatches(_ events: [Event], modelContext: ModelContext) {
        guard !events.isEmpty else { return }
        let entries = (try? modelContext.fetch(FetchDescriptor<Watchlist>())) ?? []
        let snapshots = events.map { event in
            ImportAlerts.Snapshot(
                key: EventsImportRunner.eventKey(event),
                name: event.displayName,
                timestamp: event.timestamp,
                score: event.interestingnessScore,
                watchlistPlates: WatchlistMatcher.matches(event: event, in: entries)
                    .map { $0.entry.plateText.uppercased() })
        }
        for alert in ImportAlerts.alerts(for: snapshots) {
            ArgusNotifier.shared.post(alert.kind, title: alert.title,
                                      body: alert.body, eventKey: alert.eventKey)
        }
    }

    /// Automatic stand-in for the old "Generate Summaries for All Events"
    /// button: summarize events that never got one (imported before the
    /// summarizer existed, or while Apple Intelligence was off). Skips
    /// events queued or incomplete — those get summarized by their scan —
    /// and "no activity" results, so launches don't redo finished work.
    func backfillSummaries(modelContext: ModelContext) {
        guard EventSummarizer.isAvailable else { return }
        let events = (try? modelContext.fetch(FetchDescriptor<Event>())) ?? []
        let pending = events.filter {
            !$0.isPendingAnalysis && !$0.analysisIncomplete
                && EventSummarizer.neverSummarized($0.summary)
        }
        guard !pending.isEmpty else { return }
        EventsImportRunner.autoSummaryRunner.run(events: pending, modelContext: modelContext)
    }

    /// Queue already-stored events for a follow-up pass outside an import
    /// (Settings re-run, launch rescue, manual events). Same pipeline and
    /// same serialization as an import's batch.
    func enqueue(events: [Event], videos: [VideoRecording], modelContext: ModelContext,
                 immediately: Bool = false) {
        if immediately { startNextDrainImmediately = true }
        importWillStart()
        importDidFinish(events: events, videos: videos, modelContext: modelContext)
    }

    /// Every stored clip covering any of the events, deduped.
    func clips(for events: [Event], modelContext: ModelContext) -> [VideoRecording] {
        var seen = Set<PersistentIdentifier>()
        var out: [VideoRecording] = []
        for event in events {
            let t = event.timestamp
            let cutoff = EventClipMatcher.earliestClipEnd(for: t)
            let descriptor = FetchDescriptor<VideoRecording>(
                predicate: #Predicate<VideoRecording> { v in
                    v.startTime <= t && v.endTime >= cutoff
                }
            )
            for video in (try? modelContext.fetch(descriptor)) ?? []
            where seen.insert(video.persistentModelID).inserted {
                out.append(video)
            }
        }
        return out
    }

    /// Whether any already-imported clip's window covers the event — a
    /// re-imported duplicate's chunk is empty (its clips were deduped) even
    /// though the event is fully backed by footage.
    private func storeHasClips(for event: Event, modelContext: ModelContext) -> Bool {
        let t = event.timestamp
        let cutoff = EventClipMatcher.earliestClipEnd(for: t)
        let descriptor = FetchDescriptor<VideoRecording>(
            predicate: #Predicate<VideoRecording> { v in
                v.startTime <= t && v.endTime >= cutoff
            }
        )
        return ((try? modelContext.fetchCount(descriptor)) ?? 0) > 0
    }
}
