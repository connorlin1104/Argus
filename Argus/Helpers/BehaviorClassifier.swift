//
//  BehaviorClassifier.swift
//  Argus
//
//  Deterministic tier 2 behavior classification. Reconstructs what a person
//  did from the human bounding-box trajectory of one clip's detections —
//  pure logic, no model call, so it runs on every device and is fully
//  unit-testable. The same trajectory features also produce short
//  movement-pattern fact lines that feed the AI summarizer's facts block.
//

import Foundation
import CoreGraphics

// MARK: - Behavior enum

/// Movement patterns observed in a clip, stored space-separated on
/// Event.behaviors (plateText precedent). Multi-value: one event can be
/// approached + inspected + returned. Raw values must never be substrings of
/// one another — the events list filters with a store-side `contains` on the
/// joined string.
/// TEXT: labels show on behavior chips, the detail view, and the evidence
/// report. Keep BehaviorChip's switch in sync if wording changes.
enum EventBehavior: String, CaseIterable, Sendable {
    case walkedBy, approached, inspected, paced, returned

    var label: String {
        switch self {
        case .walkedBy:   return "Walked by"
        case .approached: return "Approached"
        case .inspected:  return "Inspected"
        case .paced:      return "Paced"
        case .returned:   return "Returned"
        }
    }
}

// MARK: - Classifier

enum BehaviorClassifier {

    // TUNING: gap (ms) that splits detections into separate presence runs —
    // mirrors VideoAnalyzer.computePresenceSeconds.
    static let runGapMs = 3000
    // TUNING: runs shorter than this many samples are blips with no usable
    // trajectory.
    static let minRunSamples = 3
    // TUNING: per-step center displacement below this reads as standing
    // still — under Vision bbox jitter; a walking adult moves >= 0.05 per
    // sampled step at ~5 samples/second.
    static let stillStepEpsilon = 0.012
    // TUNING: a stop must last this long to count as inspecting; anything
    // shorter is a glance mid-stride.
    static let inspectPauseSeconds = 2.0
    // TUNING: same touch range as the "touched" tag rule.
    static let touchRangeMeters = 1.5
    // TUNING: "walked by" needs this much net lateral travel (normalized
    // frame widths) with no pause longer than walkByMaxPauseSeconds.
    static let walkByNetDX = 0.35
    static let walkByMaxPauseSeconds = 1.0
    // TUNING: "approached" must close at least approachDropMeters and end
    // inside the tag's 3 m approach range. Distances are median-of-3
    // smoothed so pinhole jitter can't fake a close.
    static let approachDropMeters = 1.5
    static let approachEndMeters = 3.0
    // TUNING: "paced" needs this many direction reversals over steps larger
    // than the deadband, with enough accumulated lateral path. One
    // turnaround is normal (walked past, came back to a door); three sign
    // changes is genuine back-and-forth.
    static let paceStepDeadband = 0.015
    static let paceReversals = 3
    static let paceMinPathDX = 0.6
    // TUNING: "returned" needs two real visits (each at least
    // returnMinRunSeconds) separated by this gap. 3 s gaps are occlusion
    // flicker and were already merged into one run.
    static let returnGapMs = 30_000
    static let returnMinRunSeconds = 1.5

    // MARK: Sample

    /// One human sighting reduced to the values the trajectory rules need.
    /// Built from a live Detection at scan time, or from an enriched
    /// DetectionMarker when only persisted markers are available.
    struct HumanSample: Sendable {
        let timestampMs: Int
        let centerX: Double
        let centerY: Double
        let height: Double
        let distanceMeters: Double?

        init(timestampMs: Int, centerX: Double, centerY: Double,
             height: Double, distanceMeters: Double?) {
            self.timestampMs = timestampMs
            self.centerX = centerX
            self.centerY = centerY
            self.height = height
            self.distanceMeters = distanceMeters
        }

        init(detection: Detection) {
            self.init(timestampMs: detection.timestampMs,
                      centerX: Double(detection.bbox.midX),
                      centerY: Double(detection.bbox.midY),
                      height: Double(detection.bbox.height),
                      distanceMeters: detection.estimatedDistanceMeters)
        }

        /// Legacy markers carry no position; those can't contribute to a
        /// trajectory, so they produce no sample.
        init?(marker: DetectionMarker) {
            guard marker.kind == DetectionKind.human.rawValue,
                  let x = marker.x, let y = marker.y, let h = marker.h else {
                return nil
            }
            self.init(timestampMs: marker.timestampMs,
                      centerX: Double(x),
                      centerY: Double(y),
                      height: Double(h),
                      distanceMeters: marker.d.map(Double.init))
        }
    }

    // MARK: Classification

    static func classify(detections: [Detection]) -> Set<EventBehavior> {
        classify(samples: samples(from: detections))
    }

    static func classify(samples: [HumanSample]) -> Set<EventBehavior> {
        classify(runFeatures: runFeatures(for: samples))
    }

    private static func classify(runFeatures: [RunFeatures]) -> Set<EventBehavior> {
        var result: Set<EventBehavior> = []
        for f in runFeatures {
            let inspected = (f.touchPauseSeconds ?? 0) >= inspectPauseSeconds
            let approached = qualifiesAsApproach(f)
            if inspected { result.insert(.inspected) }
            if approached { result.insert(.approached) }
            if f.reversals >= paceReversals && f.pathDX >= paceMinPathDX {
                result.insert(.paced)
            }
            // A run that approached or inspected wasn't a pass-through, even
            // if it also crossed most of the frame getting there.
            if !inspected && !approached,
               abs(f.netDX) >= walkByNetDX,
               f.longestPauseSeconds < walkByMaxPauseSeconds {
                result.insert(.walkedBy)
            }
        }
        let visits = runFeatures.filter { $0.durationSeconds >= returnMinRunSeconds }
        if visits.count >= 2 {
            for i in 1..<visits.count
            where visits[i].startMs - visits[i - 1].endMs >= returnGapMs {
                result.insert(.returned)
                break
            }
        }
        return result
    }

    private static func qualifiesAsApproach(_ f: RunFeatures) -> Bool {
        guard f.distanceSampleCount >= 4,
              let start = f.startDistance, let end = f.endDistance else {
            return false
        }
        return start - end >= approachDropMeters && end <= approachEndMeters
    }

    // MARK: Narrative

    /// Short deterministic fact lines for the summarizer, derived from the
    /// same features as classification. Unlike the tag, these are verified
    /// facts the model is allowed to restate. Highest-signal first, capped
    /// so multi-behavior clips don't flood the prompt.
    static func movementNarrative(detections: [Detection]) -> [String] {
        movementNarrative(samples: samples(from: detections))
    }

    static func movementNarrative(markers: [DetectionMarker]) -> [String] {
        movementNarrative(samples: markers.compactMap(HumanSample.init(marker:)))
    }

    static func movementNarrative(samples: [HumanSample]) -> [String] {
        let features = runFeatures(for: samples)
        let behaviors = classify(runFeatures: features)
        guard !behaviors.isEmpty else { return [] }

        var lines: [String] = []
        if behaviors.contains(.inspected),
           let pause = features.compactMap(\.touchPauseSeconds).max() {
            lines.append("movement pattern: came within arm's reach and paused for about \(formatSeconds(pause)) seconds")
        }
        if behaviors.contains(.approached),
           let best = features.filter(qualifiesAsApproach).max(by: {
               (($0.startDistance ?? 0) - ($0.endDistance ?? 0)) <
               (($1.startDistance ?? 0) - ($1.endDistance ?? 0))
           }),
           let start = best.startDistance, let end = best.endDistance {
            lines.append("movement pattern: approached the car, closing from about \(formatMeters(start)) meters to about \(formatMeters(end)) meters")
        }
        if behaviors.contains(.returned) {
            let visits = features.filter { $0.durationSeconds >= returnMinRunSeconds }.count
            lines.append("movement pattern: left and came back; seen in \(visits) separate visits")
        }
        if behaviors.contains(.paced) {
            lines.append("movement pattern: paced back and forth in view")
        }
        if behaviors.contains(.walkedBy) {
            lines.append("movement pattern: walked past without stopping")
        }
        // TUNING: cap so the facts block stays small even when several
        // patterns fire at once.
        return Array(lines.prefix(3))
    }

    // MARK: Trajectory features

    /// Per-run trajectory features the rules read. Internal so tests can
    /// probe thresholds directly.
    struct RunFeatures: Sendable {
        /// Net lateral displacement, normalized frame widths (signed).
        let netDX: Double
        /// Accumulated |dx| over all steps.
        let pathDX: Double
        /// Direction sign changes over steps larger than paceStepDeadband.
        let reversals: Int
        /// Longest still stretch (consecutive steps under stillStepEpsilon).
        let longestPauseSeconds: Double
        /// Longest still stretch whose closest known distance was within
        /// touchRangeMeters. Nil when no pause came that close.
        let touchPauseSeconds: Double?
        /// Median of the first/last 3 known distances (time order).
        let startDistance: Double?
        let endDistance: Double?
        let distanceSampleCount: Int
        let durationSeconds: Double
        let startMs: Int
        let endMs: Int
    }

    static func splitRuns(_ samples: [HumanSample]) -> [[HumanSample]] {
        guard let first = samples.first else { return [] }
        var runs: [[HumanSample]] = []
        var current = [first]
        for sample in samples.dropFirst() {
            if let previous = current.last,
               sample.timestampMs - previous.timestampMs > runGapMs {
                runs.append(current)
                current = [sample]
            } else {
                current.append(sample)
            }
        }
        runs.append(current)
        return runs
    }

    static func features(of run: [HumanSample]) -> RunFeatures {
        guard let first = run.first, let last = run.last else {
            return RunFeatures(netDX: 0, pathDX: 0, reversals: 0,
                               longestPauseSeconds: 0, touchPauseSeconds: nil,
                               startDistance: nil, endDistance: nil,
                               distanceSampleCount: 0, durationSeconds: 0,
                               startMs: 0, endMs: 0)
        }
        var pathDX = 0.0
        var reversals = 0
        var lastSign = 0
        var longestPause = 0.0
        var touchPause: Double? = nil
        var pauseStart: Int? = nil

        func closePause(endingAt endIndex: Int) {
            guard let start = pauseStart else { return }
            pauseStart = nil
            let seconds = Double(run[endIndex].timestampMs - run[start].timestampMs) / 1000
            longestPause = max(longestPause, seconds)
            let minDistance = run[start...endIndex].compactMap(\.distanceMeters).min()
            if let minDistance, minDistance <= touchRangeMeters,
               seconds > (touchPause ?? 0) {
                touchPause = seconds
            }
        }

        for i in 1..<run.count {
            let dx = run[i].centerX - run[i - 1].centerX
            let dy = run[i].centerY - run[i - 1].centerY
            pathDX += abs(dx)
            if abs(dx) >= paceStepDeadband {
                let sign = dx > 0 ? 1 : -1
                if lastSign != 0, sign != lastSign { reversals += 1 }
                lastSign = sign
            }
            if (dx * dx + dy * dy).squareRoot() < stillStepEpsilon {
                if pauseStart == nil { pauseStart = i - 1 }
            } else {
                closePause(endingAt: i - 1)
            }
        }
        closePause(endingAt: run.count - 1)

        let distances = run.compactMap(\.distanceMeters)
        return RunFeatures(
            netDX: last.centerX - first.centerX,
            pathDX: pathDX,
            reversals: reversals,
            longestPauseSeconds: longestPause,
            touchPauseSeconds: touchPause,
            startDistance: median(Array(distances.prefix(3))),
            endDistance: median(Array(distances.suffix(3))),
            distanceSampleCount: distances.count,
            durationSeconds: Double(last.timestampMs - first.timestampMs) / 1000,
            startMs: first.timestampMs,
            endMs: last.timestampMs
        )
    }

    // MARK: Helpers

    /// Human detections reduced to samples, time-ordered.
    static func samples(from detections: [Detection]) -> [HumanSample] {
        detections.filter { $0.kind == .human }
            .map(HumanSample.init(detection:))
    }

    private static func runFeatures(for samples: [HumanSample]) -> [RunFeatures] {
        let sorted = samples.sorted { $0.timestampMs < $1.timestampMs }
        return splitRuns(sorted)
            .filter { $0.count >= minRunSamples }
            .map(features(of:))
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[values.count / 2]
    }

    /// Half-meter rounding, whole numbers without the trailing .0 — matches
    /// the summarizer's distance phrasing style.
    private static func formatMeters(_ meters: Double) -> String {
        let rounded = (meters * 2).rounded() / 2
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        return String(format: "%.1f", rounded)
    }

    private static func formatSeconds(_ seconds: Double) -> String {
        String(Int(seconds.rounded()))
    }
}
