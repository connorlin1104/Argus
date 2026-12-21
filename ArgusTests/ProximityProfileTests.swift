//
//  ProximityProfileTests.swift
//  ArgusTests
//
//  Pure-logic coverage of the tier 5B proximity/dwell rollup. Synthetic
//  detection arrays model the drive-session scenarios the rework must fix:
//  a distant crowd must stay low, a close lingerer must rank high, a brief
//  close pass must peak without accruing dwell, and two walk-bys must not sum.
//

import Foundation
import CoreGraphics
import Testing
@testable import Argus

@MainActor
struct ProximityProfileTests {

    // MARK: - Helpers

    /// A human detection at distance `d`; 200 ms steps mirror the real scan
    /// rate. Position is incidental here — proximity math reads `d`.
    private func human(_ ms: Int, d: Double, x: Double = 0.5) -> Detection {
        Detection(kind: .human, timestampMs: ms,
                  bbox: CGRect(x: x - 0.05, y: 0.2, width: 0.1, height: 0.4),
                  confidence: 0.9, estimatedDistanceMeters: d,
                  licensePlateText: nil)
    }

    private func profile(_ detections: [Detection]) -> ProximityProfile {
        ProximityProfile.make(detections: detections)
    }

    // MARK: - Severity curve

    @Test func severitySaturatesUpCloseAndFadesFar() {
        #expect(ProximityProfile.severity(forMeters: 0.5) == 1.0)
        #expect(ProximityProfile.severity(forMeters: 0.2) == 1.0)   // clamped
        #expect(ProximityProfile.severity(forMeters: 10) < 0.35)
        // The near field (<=3 m) saturates at 1 — a person at 0.5 m and at 3 m
        // both read "close". Gradation lives in the fade region beyond 3 m,
        // where nearer is strictly more severe.
        #expect(ProximityProfile.severity(forMeters: 3) == 1.0)
        #expect(ProximityProfile.severity(forMeters: 4) >
                ProximityProfile.severity(forMeters: 8))
    }

    // MARK: - Bands

    @Test func bandEdges() {
        #expect(ProximityBand.of(0.5) == .contact)
        #expect(ProximityBand.of(1.0) == .near)
        #expect(ProximityBand.of(2.0) == .mid)
        #expect(ProximityBand.of(4.0) == .far)
        #expect(ProximityBand.of(50) == .far)
    }

    // MARK: - Scenarios

    @Test func distantCrowdStaysLow() {
        // Many people, all far away, for a long time — the supermarket lot.
        var dets: [Detection] = []
        for person in 0..<6 {
            for step in 0..<40 {
                dets.append(human(step * 200, d: 7.0, x: 0.1 + Double(person) * 0.12))
            }
        }
        let p = profile(dets)
        #expect(p.maxSeverity < 0.45)
        // Zero accrues in the contact/near bands no matter how many or how long.
        #expect(p.dwellByBand[.contact] == 0)
        #expect(p.dwellByBand[.near] == 0)
        #expect((p.dwellByBand[.far] ?? 0) > 0)
    }

    @Test func closeLingererRanksHigh() {
        // One person at 0.8 m for ~5 s.
        let dets = (0..<26).map { human($0 * 200, d: 0.8) }
        let p = profile(dets)
        #expect(p.maxSeverity > 0.9)
        #expect((p.closestMeters ?? .infinity) < 1.0)
        // ~5 s of presence at near-max severity → clearly higher than a
        // far crowd standing around much longer.
        #expect(p.weight > 4.0)
        #expect((p.dwellByBand[.contact] ?? 0) > 4.0)
    }

    @Test func briefClosePassPeaksButDoesNotDwell() {
        // Someone walks past close (0.9 m) but only for ~0.8 s.
        let dets = (0..<5).map { human($0 * 200, d: 0.9) }
        let p = profile(dets)
        // Peak severity is high (they were close)...
        #expect(p.maxSeverity > 0.9)
        // ...but the accumulated weight is small (they didn't stay).
        #expect(p.weight < 1.5)
    }

    @Test func closeLingererOutweighsDistantCrowd() {
        let crowd = { () -> [Detection] in
            var d: [Detection] = []
            for person in 0..<8 {
                for step in 0..<60 {
                    d.append(human(step * 200, d: 8.0, x: 0.05 + Double(person) * 0.1))
                }
            }
            return d
        }()
        let lingerer = (0..<26).map { human($0 * 200, d: 0.8) }
        #expect(profile(lingerer).weight > profile(crowd).weight)
    }

    @Test func twoWalkBysDoNotSumDwellAcrossTheGap() {
        // Two ~0.8 s close passes 50 s apart. Presence accounting is
        // per-run; the 50 s gap owns no dwell.
        let first = (0..<5).map { human($0 * 200, d: 0.9) }
        let second = (0..<5).map { human(50_000 + $0 * 200, d: 0.9) }
        let p = profile(first + second)
        // Contact dwell is the sum of the two short runs (~1.6 s), nowhere
        // near the 50 s separating them.
        #expect((p.dwellByBand[.contact] ?? 0) < 2.0)
    }

    // MARK: - Edge cases

    @Test func emptyAndLegacyPositionlessFoldToZero() {
        #expect(profile([]) == ProximityProfile.empty)
        // Legacy markers without distance contribute nothing.
        let legacy = [DetectionMarker(kind: "human", timestampMs: 100),
                      DetectionMarker(kind: "human", timestampMs: 300)]
        let p = ProximityProfile.make(markers: legacy)
        #expect(p.weight == 0)
        #expect(p.closestMeters == nil)
        #expect(p.severitySamples.isEmpty)
    }

    @Test func combinedFoldsAcrossClips() {
        let a = profile((0..<10).map { human($0 * 200, d: 1.0) })
        let b = profile((0..<10).map { human($0 * 200, d: 0.6) })
        let c = ProximityProfile.combined([a, b])
        #expect(c.weight == a.weight + b.weight)
        #expect(c.closestMeters == 0.6)
        #expect(c.maxSeverity == max(a.maxSeverity, b.maxSeverity))
        #expect(ProximityProfile.combined([]) == ProximityProfile.empty)
    }
}
