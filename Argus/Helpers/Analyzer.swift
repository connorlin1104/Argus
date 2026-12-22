//
//  Analyzer.swift
//  Argus
//
//  Observable façade around DetectionEngine. Owns the progress state shown
//  in the toolbar and the batch lifecycle helpers used by VideoListView.
//
//  See also:
//   - DetectionEngine.swift    — the actual per-frame Vision pipeline
//   - Detection.swift          — Detection / DetectionSummary types
//   - EventTag.swift           — classifyEventTag()
//   - TeslaCamera.swift        — FOV table + canonical camera IDs
//

import Foundation
import Observation
import CoreGraphics
#if os(iOS)
import UIKit
#endif

// MARK: - Analyzer state

@Observable
@MainActor
class VideoAnalyzer {
    /// Single shared instance so the Videos-tab progress chip reflects scans
    /// no matter who starts them (the toolbar button or the post-import
    /// auto-run in EventsImportRunner).
    static let shared = VideoAnalyzer()

    // === Live progress state (drives the toolbar UI) ===
    var isAnalyzing: Bool = false
    var progress: Double = 0.0
    var currentTaskLabel: String = ""
    var totalVideos: Int = 0
    
    var completedVideos: Int = 0
    /// When the current batch started — drives the elapsed clock in the
    /// analyzing banner. Nil between batches.
    var batchStartedAt: Date? = nil
    /// Set by the banner's Cancel button; the scan and the scheduler's
    /// event loop both stop at the next opportunity. Reset by beginBatch.
    var cancelRequested: Bool = false
    /// The running clip scan, so Cancel can stop in-flight decodes
    /// immediately instead of waiting for each clip to finish.
    var activeScan: Task<Int, Never>? = nil

    // === TUNING KNOBS ===
    /// Distance (m) at which a human is considered "too close" and gets flagged.
    /// TUNING: lower = more sensitive, fires events from further away.
    var humanProximityThresholdMeters: Double = 3.0

    // MARK: - Public API

    /// Returns the first timestamp (ms) where a human is closer than the proximity threshold.
    func firstProximityEvent(in detections: [Detection]) -> Int? {
        for d in detections where d.kind == .human {
            if let dist = d.estimatedDistanceMeters, dist <= humanProximityThresholdMeters {
                return d.timestampMs
            }
        }
        return nil
    }

    // MARK: - Summarization

    /// Rolls a Detection array up into a single summary + interestingness score.
    /// `cameraID` is the clip's camera, needed to tell whether a close person
    /// actually reached *our* car (the own-car contact zone) versus merely came
    /// close to the lens. Defaults to nil for callers/tests without a camera —
    /// those report no touch rather than guessing.
    nonisolated static func summarize(detections: [Detection],
                                      cameraID: String? = nil) -> DetectionSummary {
        let humans = detections.filter { $0.kind == .human }
                               .sorted(by: { $0.timestampMs < $1.timestampMs })
        let vehicles = detections.filter { $0.kind == .vehicle }
        let plates = detections.filter { $0.kind == .licensePlate }

        let closestHuman = humans.compactMap { $0.estimatedDistanceMeters }.min()
        let presenceSeconds = computePresenceSeconds(humans: humans)
        let meanMotion = computeMeanMotion(humans: humans)
        let touchedOwnCar = computeTouchedOwnCar(humans: humans, cameraID: cameraID)
        // Proximity×dwell profile drives the activity score: it already folds
        // "how close" and "how long" together over gap-bounded runs, so a
        // distant-but-busy scene can't inflate the score the way raw presence
        // and count used to.
        let profile = ProximityProfile.make(detections: detections)
        let score = computeScore(
            profile: profile,
            humanCount: humans.count,
            meanMotion: meanMotion,
            hasPlates: !plates.isEmpty
        )

        return DetectionSummary(
            humanCount: humans.count,
            vehicleCount: vehicles.count,
            plateCount: plates.count,
            closestHumanMeters: closestHuman,
            touchedOwnCar: touchedOwnCar,
            humanPresenceSeconds: presenceSeconds,
            meanHumanMotion: meanMotion,
            score: score,
            firstPlateText: verifiedPlateReads(in: detections).first
        )
    }

    /// True when a person reached our car's body: feet inside the camera's
    /// own-car contact zone (TeslaCamera.bboxReachesOwnCar) AND within touch
    /// distance, for at least a couple of sampled frames. Both gates plus the
    /// sustained-count make this conservative — a one-frame bbox jitter over
    /// the hood, or a close pass off to the side next to another car, won't
    /// trip it. Nil camera (unknown lens) can never touch.
    private nonisolated static func computeTouchedOwnCar(humans: [Detection],
                                                         cameraID: String?) -> Bool {
        guard let cameraID else { return false }
        // TUNING: both gates — distance (shared with the behavior rules) and
        // the contact zone — plus this many frames of agreement before a touch
        // is claimed. Raise the count to be stricter.
        let touchRange = BehaviorClassifier.touchRangeMeters
        let requiredSamples = 2
        let reaching = humans.filter { d in
            guard let dist = d.estimatedDistanceMeters, dist <= touchRange else { return false }
            return TeslaCamera.bboxReachesOwnCar(d.bbox, cameraID: cameraID)
        }
        return reaching.count >= requiredSamples
    }

    /// Plate reads verified by cross-frame consensus: the same normalized
    /// text must be read in at least 2 sampled frames before it's trusted
    /// anywhere (event plateText, watchlist matching, the AI summary).
    /// Single-frame reads are where OCR garbage comes from — a blurry
    /// misread or a sticker fragment appears once; a real plate stays on
    /// screen for seconds and gets read repeatedly. Returns the most common
    /// raw spelling of each verified plate, most frequent plate first.
    nonisolated static func verifiedPlateReads(in detections: [Detection]) -> [String] {
        var groups: [String: [String]] = [:]
        for d in detections where d.kind == .licensePlate {
            guard let raw = d.licensePlateText else { continue }
            let normalized = EventSearchMatcher.normalizePlate(raw)
            guard !normalized.isEmpty else { continue }
            groups[normalized, default: []].append(raw)
        }
        // TUNING: frames of agreement required before a read counts as real.
        return groups.values
            .filter { $0.count >= 2 }
            .sorted { $0.count > $1.count }
            .compactMap { reads in
                Dictionary(grouping: reads, by: { $0 })
                    .max { $0.value.count < $1.value.count }?.key
            }
    }

    /// Longest continuous stretch a human stayed on screen. First-to-last
    /// sighting overcounted badly — two brief walk-bys 50 seconds apart read
    /// as 50 seconds of presence and got tagged "Lingered".
    private nonisolated static func computePresenceSeconds(humans: [Detection]) -> Double {
        guard let first = humans.first else { return 0 }
        // TUNING: detections are sampled several times per second; gaps longer
        // than this many ms split one sighting into two separate runs.
        let maxGapMs = 3000
        var longestMs = 0
        var runStartMs = first.timestampMs
        var previousMs = first.timestampMs
        for d in humans.dropFirst() {
            if d.timestampMs - previousMs > maxGapMs {
                longestMs = max(longestMs, previousMs - runStartMs)
                runStartMs = d.timestampMs
            }
            previousMs = d.timestampMs
        }
        longestMs = max(longestMs, previousMs - runStartMs)
        // single-frame blip → tiny presence so it's not zero
        return longestMs > 0 ? Double(longestMs) / 1000.0 : 0.2
    }

    private nonisolated static func computeMeanMotion(humans: [Detection]) -> Double {
        // Mean per-frame motion: average distance between consecutive human bbox centers (normalized).
        guard humans.count >= 2 else { return 0 }
        var motionSum: Double = 0
        var motionN: Int = 0
        for i in 1..<humans.count {
            let a = humans[i - 1].bbox
            let b = humans[i].bbox
            let dx = Double((a.midX) - (b.midX))
            let dy = Double((a.midY) - (b.midY))
            motionSum += (dx * dx + dy * dy).squareRoot()
            motionN += 1
        }
        return motionN > 0 ? motionSum / Double(motionN) : 0
    }

    // TUNING: tweak weights here to change which signals push score higher.
    // The headline change for 1.4: presence and count no longer stand on their
    // own — a far-off supermarket crowd used to clear "High activity" on dwell
    // and detection count alone. Now the two proximity-aware terms carry 75% of
    // the score, and both go to zero when nobody comes within ~4 m:
    //   - peak closeness (maxSeverity) — did anyone actually get close, even
    //     briefly;
    //   - sustained closeness — seconds spent within the mid band or nearer,
    //     from the dwell histogram, so distance gates dwell instead of raw
    //     presence rewarding a long-but-distant scene.
    private nonisolated static func computeScore(profile: ProximityProfile,
                                                 humanCount: Int,
                                                 meanMotion: Double,
                                                 hasPlates: Bool) -> Double {
        // Seconds spent within ~4 m (contact + near + mid bands). A crowd that
        // stays beyond 4 m contributes nothing here.
        let closeDwell = (profile.dwellByBand[.contact] ?? 0)
                       + (profile.dwellByBand[.near] ?? 0)
                       + (profile.dwellByBand[.mid] ?? 0)
        var score: Double = 0
        // TUNING: peak proximity — someone got close at all. 0.5 m saturates.
        score += profile.maxSeverity * 0.45
        // TUNING: sustained proximity — 8 s within ~4 m saturates.
        score += min(1.0, closeDwell / 8.0) * 0.30
        score += min(1.0, meanMotion * 5.0) * 0.10                // active movement bonus
        score += min(1.0, Double(humanCount) / 60.0) * 0.10       // many detections
        score += hasPlates ? 0.05 : 0                             // any plate spotted
        return score
    }

    // MARK: - Batch progress

    /// Runners holding the batch open. A manual scan and the post-import
    /// drain can overlap; the banner closes when the last one ends.
    private var batchOwners = 0
    /// Clip scans currently inside VideoAnalysisRunner.runAnalysis. The
    /// drain serializes on this instead of isAnalyzing — once it has
    /// batch-joined, isAnalyzing can no longer tell "banner open" apart
    /// from "decodes actually in flight".
    var scansInFlight = 0

    func beginBatch(total: Int) {
        batchOwners += 1
        if isAnalyzing {
            // A second runner joins the open batch (an import's follow-up
            // landing during a manual scan, or vice versa): extend the tally
            // so the banner keeps one continuous count instead of finishing
            // and restarting at zero. The joiner is fresh user intent, so a
            // stop requested against the old runner doesn't carry over.
            totalVideos += total
            progress = totalVideos > 0 ? Double(completedVideos) / Double(totalVideos) : 0
            cancelRequested = false
            return
        }
        totalVideos = total
        completedVideos = 0
        progress = 0
        isAnalyzing = true
        cancelRequested = false
        batchStartedAt = Date()
        currentTaskLabel = "Starting analysis…"
        // Auto-lock mid-batch kills the in-flight decode sessions (the
        // silent-partial-scan bug) — keep the screen awake while scanning.
        // Manual locks are still caught by the reader.status check + retry.
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
    }

    /// A later import's clips join the running batch: the analyzing banner
    /// keeps one continuous tally instead of finishing and restarting at
    /// zero for the second import (see ImportFollowUpScheduler.drain).
    func extendBatch(by additional: Int) {
        guard isAnalyzing, additional > 0 else { return }
        totalVideos += additional
        progress = Double(completedVideos) / Double(totalVideos)
    }

    func tickBatch(label: String) {
        completedVideos += 1
        if totalVideos > 0 {
            progress = Double(completedVideos) / Double(totalVideos)
        }
        currentTaskLabel = label
    }

    /// Counts clips that were queued but won't be scanned, so the progress
    /// chip still reaches 100%.
    func skipTicks(_ count: Int, label: String) {
        for _ in 0..<max(0, count) { tickBatch(label: label) }
    }

    /// BUTTON: analyzing-banner Pause. Clips already scanned keep their
    /// results; the paused banner's Resume picks up the rest. Argus won't
    /// restart the scan on its own until the user taps Resume or imports
    /// something (see ImportFollowUpScheduler).
    func requestPause() {
        stopScanning(showResumeBanner: true)
    }

    /// BUTTON: analyzing-banner Cancel. Same stop and same keep-results
    /// behavior, but no Resume banner afterwards — the rest stays unscanned
    /// until a new import.
    func requestCancel() {
        stopScanning(showResumeBanner: false)
    }

    private func stopScanning(showResumeBanner: Bool) {
        guard isAnalyzing else { return }
        cancelRequested = true
        activeScan?.cancel()
        ImportFollowUpScheduler.shared.userPausedAnalysis(showResumeBanner: showResumeBanner)
    }

    /// - Parameter flaggedEvents: how many events this pass surfaced
    ///   (watchlist match or high activity), for the summary line. Nil when
    ///   the caller has no event context (the manual Videos-tab scan) — then
    ///   the notification stays the plain clip count.
    func endBatch(flaggedEvents: Int? = nil) {
        // Last owner out closes the batch; an earlier finisher just hands
        // the banner over to whoever is still scanning.
        batchOwners = max(0, batchOwners - 1)
        guard batchOwners == 0 else { return }
        // Only worth a ping if the user walked away mid-batch — they can
        // already see the progress chip when Argus is frontmost.
        if completedVideos > 0 {
            let clips = completedVideos == 1 ? "1 clip" : "\(completedVideos) clips"
            var body = "Argus finished analyzing \(clips)."
            if let flaggedEvents {
                body += " " + ImportAlerts.finishedSummaryLine(flagged: flaggedEvents)
            }
            ArgusNotifier.shared.post(.analysisFinished,
                                      title: "Analysis finished",
                                      body: body,
                                      onlyWhenInactive: true)
            // In-app mirror of that notification: post() skips it while Argus
            // is frontmost, so show the same line in the Events-tab banner
            // instead. Not after a Pause/Cancel — the user stopped this pass
            // themselves, and "finished" would claim work that didn't happen.
            if !cancelRequested && ArgusNotifier.shared.isAppActive {
                ImportFeedback.shared.message = body
            }
        }
        isAnalyzing = false
        batchStartedAt = nil
        currentTaskLabel = ""
        progress = 0
        totalVideos = 0
        completedVideos = 0
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
    }
}
