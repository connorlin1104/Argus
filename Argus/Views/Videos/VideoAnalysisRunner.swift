//
//  VideoAnalysisRunner.swift
//  Argus
//
//  Pulls the "Analyze all" batch loop out of VideoListView so the view stays small.
//  Walks each VideoRecording, runs DetectionEngine, writes back detection markers,
//  and inserts a new Event when a human comes within the proximity threshold.
//

import Foundation
import SwiftData

enum VideoAnalysisRunner {

    /// TUNING: how many clips run through Vision at once. Detection is
    /// CPU/Neural-Engine heavy, so a small window overlaps file I/O with
    /// compute without starving the UI; higher values give diminishing
    /// returns and can thrash on thermally-limited devices.
    private static let maxConcurrentScans = 2

    /// The Sendable slice of a VideoRecording that the off-main detection
    /// tasks need — @Model objects themselves must stay on the main actor.
    private struct ScanItem: Sendable {
        let index: Int
        let url: URL
        let vfovDegrees: Double
    }

    /// - Parameter manageBatch: pass false when the caller drives the
    ///   analyzer's batch lifecycle itself (the post-import scheduler runs
    ///   several per-event slices under one batch so the progress chip
    ///   doesn't restart per event). Ticks are emitted either way.
    /// - Parameter maxConcurrent: how many clips run through Vision at once.
    ///   Defaults to the thermally-safe bulk value; the post-import scheduler
    ///   passes a higher value for the small per-event priority slices so the
    ///   event the user is waiting on finishes sooner.
    /// - Returns: how many clips were actually scanned. Unreachable files
    ///   and failed decodes still tick the progress bar but don't count, so
    ///   the caller can tell "analyzed" from "skipped everything".
    @MainActor
    @discardableResult
    static func runAnalysis(
        videos: [VideoRecording],
        analyzer: VideoAnalyzer,
        modelContext: ModelContext,
        manageBatch: Bool = true,
        maxConcurrent: Int = maxConcurrentScans
    ) async -> Int {
        if manageBatch { analyzer.beginBatch(total: videos.count) }
        defer { if manageBatch { analyzer.endBatch() } }
        analyzer.scansInFlight += 1
        defer { analyzer.scansInFlight -= 1 }

        // Resolve bookmarks up front on the main actor; only Sendable data
        // (URL + FOV) crosses into the detection tasks.
        var items: [ScanItem] = []
        for (index, video) in videos.enumerated() {
            guard let url = BookmarkResolver.resolveURL(for: video) else {
                analyzer.tickBatch(label: "Skipped (bookmark)")
                continue
            }
            items.append(ScanItem(
                index: index,
                url: url,
                vfovDegrees: TeslaCamera.verticalFOVDegrees(for: video.camera)
            ))
        }

        // Runs in its own task so the banner's Cancel can stop in-flight
        // decodes right away (cancellation reaches every child scan).
        let work = Task { @MainActor () -> Int in
            // Sliding window: at most maxConcurrent clips are in Vision at any
            // moment. Results are applied on the main actor as each clip
            // finishes, so the model writes stay serialized while detection
            // overlaps across clips.
            var interrupted: [ScanItem] = []
            var scanned = 0
            await withTaskGroup(of: (item: ScanItem, scan: ClipScanResult).self) { group in
                var next = 0
                func addNextScan() {
                    guard next < items.count, !Task.isCancelled else { return }
                    let item = items[next]
                    next += 1
                    group.addTask {
                        let didAccess = item.url.startAccessingSecurityScopedResource()
                        defer { if didAccess { item.url.stopAccessingSecurityScopedResource() } }
                        // Offloaded iCloud Drive clips are placeholders: fetch
                        // the real file first, or the scan "finishes" instantly
                        // with nothing decoded. A failed download counts as an
                        // interrupted decode (retried once, then skipped).
                        // TUNING: how long one clip may take to download.
                        guard await UbiquitousFile.ensureDownloaded([item.url], timeout: 300) else {
                            return (item, ClipScanResult(detections: [], humanContext: [],
                                                         decodeInterrupted: true))
                        }
                        let scan = await DetectionEngine.runDetections(
                            url: item.url,
                            vfovDegrees: item.vfovDegrees
                        )
                        return (item, scan)
                    }
                }
                for _ in 0..<max(1, maxConcurrent) { addNextScan() }

                while let result = await group.next() {
                    addNextScan()
                    // An interrupted decode (screen lock killed the session) must
                    // not be persisted — partial detections written as a finished
                    // scan are indistinguishable from "nothing happened". Queue
                    // for one retry at batch end; the tick comes then.
                    if result.scan.decodeInterrupted {
                        interrupted.append(result.item)
                        continue
                    }
                    let video = videos[result.item.index]
                    await apply(
                        scan: result.scan,
                        to: video,
                        analyzer: analyzer,
                        modelContext: modelContext
                    )
                    scanned += 1
                    analyzer.tickBatch(label: "Done \(video.url.lastPathComponent)")
                }
            }

            // Retry interrupted clips once, sequentially — by batch end the
            // device is typically unlocked again and the decode succeeds. A clip
            // that fails twice ticks as skipped so the batch count stays honest
            // and the next launch or import resumes it (resumeUnfinishedAnalysis).
            for item in interrupted {
                if Task.isCancelled { break }
                let video = videos[item.index]
                let didAccess = item.url.startAccessingSecurityScopedResource()
                defer { if didAccess { item.url.stopAccessingSecurityScopedResource() } }
                _ = await UbiquitousFile.ensureDownloaded([item.url], timeout: 300)
                let scan = await DetectionEngine.runDetections(
                    url: item.url,
                    vfovDegrees: item.vfovDegrees
                )
                if scan.decodeInterrupted {
                    analyzer.tickBatch(label: "Skipped (decode interrupted) \(video.url.lastPathComponent)")
                } else {
                    await apply(
                        scan: scan,
                        to: video,
                        analyzer: analyzer,
                        modelContext: modelContext
                    )
                    scanned += 1
                    analyzer.tickBatch(label: "Done \(video.url.lastPathComponent)")
                }
            }
            return scanned
        }
        analyzer.activeScan = work
        // Cancel tapped between two events' scans (during a summary).
        if analyzer.cancelRequested { work.cancel() }
        let scanned = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        analyzer.activeScan = nil
        return scanned
    }

    /// Write one clip's detection results back into the store: markers on the
    /// VideoRecording, plus an enriched or freshly inserted Event when a
    /// human came within the proximity threshold.
    @MainActor
    private static func apply(
        scan: ClipScanResult,
        to video: VideoRecording,
        analyzer: VideoAnalyzer,
        modelContext: ModelContext
    ) async {
        let detections = scan.detections
        let summary = VideoAnalyzer.summarize(detections: detections, cameraID: video.camera)
        let tag = classifyEventTag(summary)
        let behaviors = BehaviorClassifier.classify(detections: detections)
        // The stored start time and camera, not a re-parse of the filename:
        // phone videos have no Tesla filename, and parsing gave nil, so
        // their plates, behaviors, and proximity never reached the event.
        let startTime: Date? = video.startTime
        let cameraName = video.camera

        // Persist detection markers so the scrubber can show them later.
        // Human markers also carry their bbox center/height and distance
        // (rounded to keep the JSON small) so the summarizer can rebuild the
        // movement narrative from storage without re-running Vision.
        let markers = detections.map { d -> DetectionMarker in
            var marker = DetectionMarker(kind: d.kind.rawValue, timestampMs: d.timestampMs)
            if d.kind == .human {
                marker.x = roundedF(d.bbox.midX, places: 3)
                marker.y = roundedF(d.bbox.midY, places: 3)
                marker.h = roundedF(d.bbox.height, places: 3)
                marker.d = d.estimatedDistanceMeters.map { roundedF($0, places: 1) }
            }
            return marker
        }
        video.setMarkers(markers)
        // Carried items / companions seen alongside people — the summarizer
        // reads this off the clip so it can say what the person had with them.
        video.humanContext = scan.humanContext.joined(separator: ", ")

        // Store plate reads on whichever event covers this clip, so watchlist
        // matching works off OCR text instead of hoping the AI summary quotes
        // it. Plates attach regardless of human proximity — a drive-by car
        // never trips the proximity check. Only consensus-verified reads (the
        // same text in ≥2 sampled frames) are stored: single-frame misreads
        // were landing in plateText and triggering false watchlist matches.
        let plateReads = VideoAnalyzer.verifiedPlateReads(in: detections)
        if !plateReads.isEmpty, let startTime {
            let wideWindow = startTime.addingTimeInterval(-incidentWindowSeconds)...video.endTime.addingTimeInterval(incidentWindowSeconds)
            if let existing = nearestEvent(toClipFrom: startTime,
                                           through: video.endTime,
                                           inWindow: wideWindow,
                                           modelContext: modelContext) {
                merge(plateReads: plateReads, into: existing)
            }
        }

        // Behaviors attach to the event this clip covers — the clip-cover
        // window, not the wide plate window, so a neighboring event can't
        // pick up another minute's movement pattern.
        if !behaviors.isEmpty, let startTime {
            let coverWindow = startTime...EventClipMatcher.latestEventTimestamp(after: video.endTime)
            if let covered = nearestEvent(toClipFrom: startTime,
                                          through: video.endTime,
                                          inWindow: coverWindow,
                                          modelContext: modelContext) {
                merge(behaviors: behaviors, into: covered)
            }
        }

        if let proximityMs = analyzer.firstProximityEvent(in: detections),
           let startTime {
            // Dedupe: if an existing event's timestamp falls within this
            // video's recording window (plus the shared trailing tolerance —
            // Tesla stamps events a few seconds after clips end), enrich it
            // instead of inserting a duplicate. Imported Sentry events
            // already cover the incident; the scan just adds the
            // score/tag/AI summary.
            if let existing = existingEvent(
                inWindow: startTime...EventClipMatcher.latestEventTimestamp(after: video.endTime),
                modelContext: modelContext
            ) {
                if summary.score > existing.interestingnessScore {
                    existing.interestingnessScore = summary.score
                }
                if existing.tag == "unknown" {
                    existing.tag = tag.rawValue
                }
                // Placeholder (not just empty): an earlier pass with no
                // markers writes "no activity detected yet", and this scan
                // may be the one that found the activity. Skipped entirely
                // without Apple Intelligence — the model call would just
                // stamp an unsupported-device notice over the placeholder.
                if EventSummarizer.isAvailable,
                   EventSummarizer.isPlaceholderSummary(existing.summary) {
                    existing.summary = await EventSummarizer.summarize(
                        event: existing,
                        detection: summary,
                        videos: [video]
                    )
                }
                // Cache the proximity scalars from every clip now covering the
                // event (this one included), for fast list sort/filter.
                EventProximityBackfill.refreshScalars(for: existing, modelContext: modelContext)
            } else if existingEvent(
                inWindow: startTime.addingTimeInterval(-incidentWindowSeconds)...video.endTime.addingTimeInterval(incidentWindowSeconds),
                modelContext: modelContext
            ) != nil {
                // Same incident, different minute: Sentry saves ~10 minutes of
                // clips per event, so a clip whose own window doesn't contain
                // the trigger timestamp is still the same footage. Creating an
                // event here duplicated real Sentry events minute-by-minute.
            } else {
                // Timestamp the event at the proximity moment itself, clamped
                // slightly inside the clip. Using the clip's raw start time put
                // the event exactly on the seam shared with the previous clip,
                // and the detail view's clip-matching query then pulled in two
                // minutes of footage for every camera.
                let clipSeconds = video.endTime.timeIntervalSince(startTime)
                let insetSeconds = min(
                    max(0.5, Double(proximityMs) / 1000.0),
                    max(0.5, clipSeconds - 0.5)
                )
                let event = buildEvent(
                    cameraName: cameraName,
                    startTime: startTime.addingTimeInterval(insetSeconds),
                    summary: summary,
                    tag: tag
                )
                merge(plateReads: plateReads, into: event)
                // The cover-window block above found no event to enrich
                // because this one didn't exist yet.
                merge(behaviors: behaviors, into: event)
                if EventSummarizer.isAvailable {
                    event.summary = await EventSummarizer.summarize(
                        event: event,
                        detection: summary,
                        videos: [video]
                    )
                }
                modelContext.insert(event)
                EventProximityBackfill.refreshScalars(for: event, modelContext: modelContext)
            }
        }

        // Persist this clip's scanned state unconditionally. A zero-detection
        // clip writes markersJSON = "[]" above but trips none of the branches
        // that used to be the only savers, so it previously relied on autosave;
        // when autosave didn't flush before the app was killed the clip came
        // back as unscanned (markersJSON == "") and re-queued forever (5E-1).
        // This single save also supersedes the per-branch saves above, so a
        // multi-signal clip saves once instead of three times.
        do { try modelContext.save() } catch { print("save failed: \(error)") }
    }

    /// TUNING: how far (seconds) around a clip's window an existing event's
    /// timestamp suppresses creating a new scan event. Sentry records up to
    /// ~10 minutes of clips per incident with the trigger timestamp near the
    /// end, so neighboring minutes of an imported event are the same incident.
    private static let incidentWindowSeconds: TimeInterval = 10 * 60

    /// Append new plate reads to the event's stored plate text, deduped by
    /// normalized form so re-scans don't accumulate the same plate twice.
    @MainActor
    private static func merge(plateReads: [String], into event: Event) {
        var reads = event.plateText.split(separator: " ").map(String.init)
        var seen = Set(reads.map { EventSearchMatcher.normalizePlate($0) })
        for read in plateReads {
            let normalized = EventSearchMatcher.normalizePlate(read)
            guard !normalized.isEmpty, !seen.contains(normalized) else { continue }
            seen.insert(normalized)
            reads.append(read.replacingOccurrences(of: " ", with: ""))
        }
        event.plateText = reads.joined(separator: " ")
    }

    /// Union new behaviors into the event's stored set, ordered by the
    /// enum's case order so re-scans produce a stable string.
    @MainActor
    private static func merge(behaviors: Set<EventBehavior>, into event: Event) {
        guard !behaviors.isEmpty else { return }
        let union = Set(event.behaviorList.compactMap(EventBehavior.init(rawValue:)))
            .union(behaviors)
        event.behaviors = EventBehavior.allCases
            .filter(union.contains)
            .map(\.rawValue)
            .joined(separator: " ")
    }

    /// Float rounding for marker fields — markers serialize to JSON, so
    /// trimming decimals keeps markersJSON compact.
    private static func roundedF(_ value: Double, places: Int) -> Float {
        let scale = pow(10.0, Double(places))
        return Float((value * scale).rounded() / scale)
    }

    private static func roundedF(_ value: CGFloat, places: Int) -> Float {
        roundedF(Double(value), places: places)
    }

    /// The event whose timestamp sits closest to the clip's own recording
    /// window — 0 distance when inside it. `existingEvent(inWindow:)` takes
    /// `.first` of the fetch, which is fine for existence checks, but the
    /// ±10-minute plate window can hold several events and an arbitrary pick
    /// attached plates to a neighboring event.
    @MainActor
    private static func nearestEvent(
        toClipFrom clipStart: Date,
        through clipEnd: Date,
        inWindow window: ClosedRange<Date>,
        modelContext: ModelContext
    ) -> Event? {
        let lower = window.lowerBound
        let upper = window.upperBound
        let descriptor = FetchDescriptor<Event>(
            predicate: #Predicate<Event> { event in
                event.timestamp >= lower && event.timestamp <= upper
            }
        )
        let candidates = (try? modelContext.fetch(descriptor)) ?? []
        func distance(_ event: Event) -> TimeInterval {
            if event.timestamp >= clipStart && event.timestamp <= clipEnd { return 0 }
            return min(abs(event.timestamp.timeIntervalSince(clipStart)),
                       abs(event.timestamp.timeIntervalSince(clipEnd)))
        }
        return candidates.min { distance($0) < distance($1) }
    }

    /// Look up an existing Event whose timestamp falls inside the given window.
    /// Used to avoid creating scan-duplicates of imported Sentry events.
    @MainActor
    private static func existingEvent(
        inWindow window: ClosedRange<Date>,
        modelContext: ModelContext
    ) -> Event? {
        let lower = window.lowerBound
        let upper = window.upperBound
        let descriptor = FetchDescriptor<Event>(
            predicate: #Predicate<Event> { event in
                event.timestamp >= lower && event.timestamp <= upper
            }
        )
        return (try? modelContext.fetch(descriptor))?.first
    }

    /// Build the Event that gets inserted when a video trips the proximity
    /// check and no existing event covers this window. Reason is a short
    /// human-readable phrase — detection metrics live on `interestingnessScore`
    /// and the AI summary, not in the trigger label.
    private static func buildEvent(cameraName: String,
                                   startTime: Date,
                                   summary: DetectionSummary,
                                   tag: EventTag) -> Event {
        return Event(
            source: "App",
            camera: cameraName,
            city: "unknown",
            estLatitude: "0",
            estLongitude: "0",
            reason: "Detected nearby person",
            timestamp: startTime,
            interestingnessScore: summary.score,
            tag: tag.rawValue
        )
    }

}
