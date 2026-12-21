//
//  ProximityProfile.swift
//  Argus
//
//  Tier 5B foundation: distance- and dwell-aware rollup of one clip's (or one
//  event's) human detections. Pure logic over persisted markers — no Vision,
//  no I/O — so it backfills over existing libraries and is fully unit-testable.
//
//  The drive session showed the old scoring ignored *how close* and *how long*:
//  a distant supermarket crowd scored the same as someone lingering at the
//  door. This type turns the trajectory BehaviorClassifier already reconstructs
//  into the numbers the scrubber, "High Activity", and "Touched" rework read:
//
//   - closestMeters   — nearest a person came (min distance).
//   - weight          — proximity×dwell: ∫ severity(d)·dt over presence runs.
//                       One number meaning "close AND sustained". A far crowd
//                       and a brief close pass both stay low; a close lingerer
//                       is high.
//   - dwellByBand     — seconds spent in each distance band.
//   - maxSeverity     — peak per-sample severity (drives the hottest scrubber
//                       tick).
//   - severitySamples — per-time severity, so the scrubber can color each tick
//                       by proximity instead of only by kind.
//
//  Reuses BehaviorClassifier.HumanSample + splitRuns so run boundaries and the
//  position/distance decoding stay identical to the behavior rules.
//
//  See also:
//   - BehaviorClassifier.swift — HumanSample, splitRuns, runGapMs
//   - Analyzer.swift           — computeScore (the proximity curve this mirrors)
//

import Foundation

// MARK: - Distance bands

/// Coarse distance buckets for the dwell histogram. Thresholds are the same
/// breakpoints the tag rules care about (contact ~1 m, approach ~3 m).
enum ProximityBand: String, CaseIterable, Sendable {
    case contact   // < 1 m — arm's reach / touching range
    case near      // 1–2 m
    case mid       // 2–4 m
    case far       // >= 4 m

    // TUNING: band edges in meters. Keep `contact` aligned with the Touched
    // rework's contact distance and `mid`'s top aligned with the 3–4 m
    // "approached" range.
    static func of(_ meters: Double) -> ProximityBand {
        switch meters {
        case ..<1.0:  return .contact
        case ..<2.0:  return .near
        case ..<4.0:  return .mid
        default:      return .far
        }
    }
}

// MARK: - Profile

struct ProximityProfile: Sendable, Equatable {
    /// Nearest a person came, meters. Nil when no human carried a distance
    /// (legacy position-less markers, or no humans at all).
    let closestMeters: Double?
    /// Proximity×dwell integral, in "severity-seconds". The headline number
    /// for ranking: high only when someone is both close and stays.
    let weight: Double
    /// Peak per-sample severity 0…1 — the single hottest moment.
    let maxSeverity: Double
    /// Seconds of presence attributed to each distance band. Every band is
    /// present (0 when unused) so callers can read it without optionals.
    let dwellByBand: [ProximityBand: Double]
    /// Per-time severity, time-ordered — one entry per human sample that
    /// carried a distance. Feeds the scrubber's proximity coloring.
    let severitySamples: [SeveritySample]

    struct SeveritySample: Sendable, Equatable {
        let timestampMs: Int
        /// 0…1, from `ProximityProfile.severity(forMeters:)`.
        let severity: Double
    }

    static let empty = ProximityProfile(
        closestMeters: nil, weight: 0, maxSeverity: 0,
        dwellByBand: Dictionary(uniqueKeysWithValues: ProximityBand.allCases.map { ($0, 0) }),
        severitySamples: []
    )

    // MARK: Severity curve

    /// Proximity severity 0…1 for a distance. Mirrors the proximity term in
    /// Analyzer.computeScore (`3 / max(d, 0.5)`, clamped) so the scrubber,
    /// score, and Touched signal all agree on what "close" means. 0.5 m or
    /// closer saturates at 1; ~3 m reads ~1; it fades out beyond that.
    static func severity(forMeters meters: Double) -> Double {
        min(1.0, max(0.0, 3.0 / max(meters, 0.5)))
    }

    // MARK: Builders

    /// Build from live detections (scan time).
    static func make(detections: [Detection]) -> ProximityProfile {
        make(samples: BehaviorClassifier.samples(from: detections))
    }

    /// Build from persisted markers (backfill / UI). Position-less legacy
    /// markers produce no samples and fold away to `.empty`-like zeros.
    static func make(markers: [DetectionMarker]) -> ProximityProfile {
        make(samples: markers.compactMap(BehaviorClassifier.HumanSample.init(marker:)))
    }

    /// Core: integrate severity over gap-bounded presence runs. Each step
    /// contributes its own duration (clamped to the run-gap so a swallowed gap
    /// can't inflate dwell) at the earlier sample's distance — the same
    /// first-to-last accounting `computePresenceSeconds` uses.
    static func make(samples rawSamples: [BehaviorClassifier.HumanSample]) -> ProximityProfile {
        let samples = rawSamples.sorted { $0.timestampMs < $1.timestampMs }
        guard !samples.isEmpty else { return .empty }

        // Cap per-step duration at the run gap: within a run steps are a few
        // hundred ms apart, so this only trims pathological spacing.
        let maxStepSeconds = Double(BehaviorClassifier.runGapMs) / 1000.0

        var closest: Double? = nil
        var weight = 0.0
        var maxSeverity = 0.0
        var dwell = Dictionary(uniqueKeysWithValues: ProximityBand.allCases.map { ($0, 0.0) })
        var severitySamples: [SeveritySample] = []

        for run in BehaviorClassifier.splitRuns(samples) {
            for (i, sample) in run.enumerated() {
                guard let d = sample.distanceMeters else { continue }
                closest = min(closest ?? d, d)
                let sev = severity(forMeters: d)
                maxSeverity = max(maxSeverity, sev)
                severitySamples.append(
                    SeveritySample(timestampMs: sample.timestampMs, severity: sev))

                // Duration this sample "owns": the gap to the next sample in
                // the run. The last sample in a run owns nothing (first-to-last
                // accounting), matching presence-seconds.
                guard i + 1 < run.count else { continue }
                let stepSeconds = min(maxStepSeconds,
                    Double(run[i + 1].timestampMs - sample.timestampMs) / 1000.0)
                guard stepSeconds > 0 else { continue }
                weight += sev * stepSeconds
                dwell[ProximityBand.of(d), default: 0] += stepSeconds
            }
        }

        return ProximityProfile(
            closestMeters: closest,
            weight: weight,
            maxSeverity: maxSeverity,
            dwellByBand: dwell,
            severitySamples: severitySamples.sorted { $0.timestampMs < $1.timestampMs }
        )
    }

    // MARK: Aggregation

    /// Fold several clip profiles into one event-level profile. Weight and
    /// per-band dwell sum; closest is the min; maxSeverity is the max. Samples
    /// are concatenated (clip-local timestamps — fine for an event-level
    /// summary, not for a single shared timeline).
    static func combined(_ profiles: [ProximityProfile]) -> ProximityProfile {
        guard !profiles.isEmpty else { return .empty }
        var closest: Double? = nil
        var weight = 0.0
        var maxSeverity = 0.0
        var dwell = Dictionary(uniqueKeysWithValues: ProximityBand.allCases.map { ($0, 0.0) })
        var samples: [SeveritySample] = []
        for p in profiles {
            if let c = p.closestMeters { closest = min(closest ?? c, c) }
            weight += p.weight
            maxSeverity = max(maxSeverity, p.maxSeverity)
            for (band, seconds) in p.dwellByBand { dwell[band, default: 0] += seconds }
            samples.append(contentsOf: p.severitySamples)
        }
        return ProximityProfile(
            closestMeters: closest, weight: weight, maxSeverity: maxSeverity,
            dwellByBand: dwell,
            severitySamples: samples.sorted { $0.timestampMs < $1.timestampMs })
    }
}
