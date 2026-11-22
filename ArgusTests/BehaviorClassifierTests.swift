//
//  BehaviorClassifierTests.swift
//  ArgusTests
//
//  Pure-logic coverage of the tier 2 behavior classifier: trajectory rules,
//  movement narrative, and marker backward compatibility. Synthetic Detection
//  arrays — Vision is never invoked.
//

import Foundation
import CoreGraphics
import Testing
@testable import Argus

@MainActor
struct BehaviorClassifierTests {

    // MARK: - Helpers

    /// A human detection centered at `x`, 0.1 wide. 200 ms steps between
    /// samples mirror the real ~5 samples/second scan rate.
    private func human(_ ms: Int, x: Double, d: Double? = nil,
                       h: Double = 0.4) -> Detection {
        Detection(kind: .human, timestampMs: ms,
                  bbox: CGRect(x: x - 0.05, y: 0.2, width: 0.1, height: h),
                  confidence: 0.9, estimatedDistanceMeters: d,
                  licensePlateText: nil)
    }

    private func vehicle(_ ms: Int) -> Detection {
        Detection(kind: .vehicle, timestampMs: ms,
                  bbox: CGRect(x: 0.4, y: 0.1, width: 0.3, height: 0.3),
                  confidence: 0.9, estimatedDistanceMeters: nil,
                  licensePlateText: nil)
    }

    /// Steady lateral crossing: x 0.1 → 0.9 in 0.05 steps, constant distance.
    private var walkBy: [Detection] {
        (0..<17).map { human($0 * 200, x: 0.1 + Double($0) * 0.05, d: 5.0) }
    }

    /// Closes from 6 m to 1.2 m while drifting laterally, then stands still
    /// within touch range for ~2.7 s.
    private var approachThenPause: [Detection] {
        let approach = (0..<10).map { i in
            human(i * 300, x: 0.3 + Double(i) * 0.02,
                  d: 6.0 - Double(i) * 0.533)
        }
        let pause = (0..<9).map { j in
            human(3000 + j * 300, x: 0.48, d: 1.2)
        }
        return approach + pause
    }

    // MARK: - Classification

    @Test func straightWalkByClassifiesWalkedByOnly() {
        #expect(BehaviorClassifier.classify(detections: walkBy) == [.walkedBy])
    }

    @Test func approachThenPauseWithinTouchRange() {
        let behaviors = BehaviorClassifier.classify(detections: approachThenPause)
        #expect(behaviors.contains(.approached))
        #expect(behaviors.contains(.inspected))
        // A run that closed in and stopped was not a pass-through.
        #expect(!behaviors.contains(.walkedBy))
    }

    @Test func backAndForthClassifiesPaced() {
        // Four legs 0.2 ↔ 0.8 (0.1 steps) = 3 direction reversals.
        var xs: [Double] = []
        for leg in 0..<4 {
            let forward = leg % 2 == 0
            for step in 0..<6 {
                xs.append(forward ? 0.2 + Double(step) * 0.1
                                  : 0.8 - Double(step) * 0.1)
            }
        }
        let detections = xs.enumerated().map { human($0.offset * 200, x: $0.element) }
        let behaviors = BehaviorClassifier.classify(detections: detections)
        #expect(behaviors.contains(.paced))
        // Net displacement is ~0, so it never reads as a walk-by.
        #expect(!behaviors.contains(.walkedBy))
    }

    @Test func separatedRunsClassifyReturned() {
        let firstVisit = (0..<4).map { human($0 * 1000, x: 0.5 + Double($0) * 0.02) }
        let secondVisit = (0..<4).map { human(40_000 + $0 * 1000, x: 0.5 + Double($0) * 0.02) }
        let behaviors = BehaviorClassifier.classify(detections: firstVisit + secondVisit)
        #expect(behaviors.contains(.returned))
    }

    @Test func emptyAndVehicleOnlyClassifyNothing() {
        #expect(BehaviorClassifier.classify(detections: []).isEmpty)
        let vehiclesOnly = (0..<10).map { vehicle($0 * 200) }
        #expect(BehaviorClassifier.classify(detections: vehiclesOnly).isEmpty)
    }

    @Test func twoSampleBlipClassifiesNothing() {
        let blip = [human(0, x: 0.1, d: 1.0), human(200, x: 0.9, d: 1.0)]
        #expect(BehaviorClassifier.classify(detections: blip).isEmpty)
    }

    // MARK: - Narrative

    @Test func walkByNarrativeLine() {
        let lines = BehaviorClassifier.movementNarrative(detections: walkBy)
        #expect(lines == ["movement pattern: walked past without stopping"])
    }

    @Test func inspectNarrativeLeadsAndMentionsSeconds() {
        let lines = BehaviorClassifier.movementNarrative(detections: approachThenPause)
        // Priority order: the touch-range pause is the headline, the
        // approach follows; never more than 3 lines.
        #expect(lines.count <= 3)
        #expect(lines.first?.hasPrefix("movement pattern: came within arm's reach") == true)
        #expect(lines.first?.contains("seconds") == true)
        #expect(lines.contains { $0.contains("approached the car") })
    }

    // MARK: - Marker compatibility

    @Test func legacyMarkerJSONDecodesWithNilPosition() throws {
        let json = #"[{"kind":"human","timestampMs":100}]"#
        let decoded = try JSONDecoder().decode([DetectionMarker].self,
                                               from: Data(json.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].x == nil)
        // Position-less markers can't feed the trajectory rules.
        #expect(BehaviorClassifier.HumanSample(marker: decoded[0]) == nil)
        #expect(BehaviorClassifier.movementNarrative(markers: decoded).isEmpty)
    }

    @Test func enrichedMarkerRoundTripsThroughStorage() {
        let video = VideoRecording(url: URL(fileURLWithPath: "/tmp/clip.mp4"),
                                   bookmark: Data(), camera: "front",
                                   startTime: Date(timeIntervalSince1970: 0),
                                   endTime: Date(timeIntervalSince1970: 60))
        var marker = DetectionMarker(kind: "human", timestampMs: 500)
        marker.x = 0.5
        marker.y = 0.3
        marker.h = 0.4
        marker.d = 2.5
        video.setMarkers([marker])
        let roundTrip = video.markers
        #expect(roundTrip == [marker])
        #expect(BehaviorClassifier.HumanSample(marker: roundTrip[0]) != nil)
    }
}
