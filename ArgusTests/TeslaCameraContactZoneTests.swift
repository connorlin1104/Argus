//
//  TeslaCameraContactZoneTests.swift
//  ArgusTests
//
//  Tier 5B "Touched" rework: a person is only "Touched" when they reach OUR
//  car's body, not merely when they come close to the lens. These cover the
//  per-camera contact-zone table (TeslaCamera.bboxReachesOwnCar) and the
//  end-to-end tag path (summarize → classifyEventTag) that the field feedback
//  flagged — someone standing at a neighboring parked car used to read "Touched".
//

import Foundation
import CoreGraphics
import Testing
@testable import Argus

@MainActor
struct TeslaCameraContactZoneTests {

    // MARK: - Helpers

    /// A human detection whose feet (bbox bottom-center) sit at (`footX`,
    /// `footY`) in Vision's lower-left normalized space, at distance `d`.
    private func human(_ ms: Int, footX: Double, footY: Double,
                       d: Double, height: Double = 0.4) -> Detection {
        Detection(kind: .human, timestampMs: ms,
                  bbox: CGRect(x: footX - 0.05, y: footY, width: 0.1, height: height),
                  confidence: 0.9, estimatedDistanceMeters: d,
                  licensePlateText: nil)
    }

    // MARK: - Zone geometry

    @Test func feetInBottomCenterReachOurCar() {
        // Feet low and centered — standing at the front bumper.
        let bbox = CGRect(x: 0.45, y: 0.04, width: 0.1, height: 0.4)
        #expect(TeslaCamera.bboxReachesOwnCar(bbox, cameraID: "front"))
        #expect(TeslaCamera.bboxReachesOwnCar(bbox, cameraID: "back"))
    }

    @Test func feetOffToTheSideDoNotReach() {
        // Low but far to the left edge — a visitor at the car parked next to us.
        let sideBbox = CGRect(x: 0.0, y: 0.04, width: 0.1, height: 0.4)
        #expect(!TeslaCamera.bboxReachesOwnCar(sideBbox, cameraID: "front"))
    }

    @Test func feetHighInFrameDoNotReach() {
        // Centered but standing well up the frame — further down the lot.
        let farBbox = CGRect(x: 0.45, y: 0.5, width: 0.1, height: 0.4)
        #expect(!TeslaCamera.bboxReachesOwnCar(farBbox, cameraID: "front"))
    }

    @Test func unknownCameraNeverReaches() {
        let bbox = CGRect(x: 0.45, y: 0.04, width: 0.1, height: 0.4)
        #expect(TeslaCamera.ownCarContactZone(for: "fisheye") == nil)
        #expect(!TeslaCamera.bboxReachesOwnCar(bbox, cameraID: "fisheye"))
    }

    @Test func zoneResolvesThroughCanonicalIDs() {
        // Legacy numeric and modern string IDs map to the same zone.
        #expect(TeslaCamera.ownCarContactZone(for: "0")
                == TeslaCamera.ownCarContactZone(for: "front"))
        #expect(TeslaCamera.ownCarContactZone(for: "5")
                == TeslaCamera.ownCarContactZone(for: "back"))
        #expect(TeslaCamera.ownCarContactZone(for: "left_repeater") != nil)
        #expect(TeslaCamera.ownCarContactZone(for: "right_repeater") != nil)
    }

    // MARK: - End-to-end tag path

    @Test func personAtOurCarTagsTouched() {
        // Close, feet in the zone, sustained ~4 s.
        let dets = (0..<20).map { human($0 * 200, footX: 0.5, footY: 0.05, d: 1.0) }
        let summary = VideoAnalyzer.summarize(detections: dets, cameraID: "front")
        #expect(summary.touchedOwnCar)
        #expect(classifyEventTag(summary) == .touched)
    }

    @Test func personAtNeighboringCarDoesNotTagTouched() {
        // Just as close and just as long, but off to the side — at the next
        // car over. The old distance-only rule tagged this "Touched"; now it
        // must not. It still registers as a nearby person (not Noise/Unknown).
        let dets = (0..<20).map { human($0 * 200, footX: 0.04, footY: 0.05, d: 1.0) }
        let summary = VideoAnalyzer.summarize(detections: dets, cameraID: "front")
        #expect(!summary.touchedOwnCar)
        #expect(classifyEventTag(summary) != .touched)
    }

    @Test func missingCameraNeverTouches() {
        // No camera context (legacy/aggregate path) can't claim a touch.
        let dets = (0..<20).map { human($0 * 200, footX: 0.5, footY: 0.05, d: 1.0) }
        let summary = VideoAnalyzer.summarize(detections: dets, cameraID: nil)
        #expect(!summary.touchedOwnCar)
        #expect(classifyEventTag(summary) != .touched)
    }

    @Test func singleInZoneFrameIsNotSustained() {
        // One close in-zone frame surrounded by out-of-zone samples is bbox
        // jitter, not a touch — the required-samples gate rejects it.
        var dets = (0..<20).map { human($0 * 200, footX: 0.5, footY: 0.5, d: 1.0) }
        dets[10] = human(2000, footX: 0.5, footY: 0.05, d: 1.0)
        let summary = VideoAnalyzer.summarize(detections: dets, cameraID: "front")
        #expect(!summary.touchedOwnCar)
    }

    @Test func distantPersonOverHoodDoesNotTouch() {
        // Feet land in the zone but distance says they're far — the second gate
        // keeps a person framed above the hood from counting.
        let dets = (0..<20).map { human($0 * 200, footX: 0.5, footY: 0.05, d: 6.0) }
        let summary = VideoAnalyzer.summarize(detections: dets, cameraID: "front")
        #expect(!summary.touchedOwnCar)
    }
}
