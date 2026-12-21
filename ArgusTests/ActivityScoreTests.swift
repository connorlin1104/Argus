//
//  ActivityScoreTests.swift
//  ArgusTests
//
//  Tier 5B-3 re-score: the activity score (and the "High activity" badge it
//  drives) now keys off proximity×dwell instead of raw presence and detection
//  count. These assert the drive-session failure — a far-off but busy lot
//  clearing High activity — is fixed end to end through VideoAnalyzer.summarize,
//  while a close lingerer still ranks High.
//

import Foundation
import CoreGraphics
import Testing
@testable import Argus

@MainActor
struct ActivityScoreTests {

    // MARK: - Helpers

    /// A human detection at distance `d`; 200 ms steps mirror the scan rate.
    private func human(_ ms: Int, d: Double, x: Double = 0.5) -> Detection {
        Detection(kind: .human, timestampMs: ms,
                  bbox: CGRect(x: x - 0.05, y: 0.2, width: 0.1, height: 0.4),
                  confidence: 0.9, estimatedDistanceMeters: d,
                  licensePlateText: nil)
    }

    /// The "High activity" cutoff ScoreBadge uses.
    private let highCutoff = 0.66

    // MARK: - Scenarios

    @Test func distantBusyLotDoesNotReachHighActivity() {
        // Six people milling around 7 m out for ~8 s each — lots of detections,
        // long presence, but nobody comes near the car. Under the old
        // presence+count scoring this cleared High; now it must not.
        var dets: [Detection] = []
        for person in 0..<6 {
            for step in 0..<40 {
                dets.append(human(step * 200, d: 7.0, x: 0.1 + Double(person) * 0.12))
            }
        }
        let summary = VideoAnalyzer.summarize(detections: dets)
        #expect(summary.score < highCutoff)
        #expect(ScoreBadge.label(for: summary.score) != "High activity")
    }

    @Test func closeLingererReachesHighActivity() {
        // One person at 0.8 m for ~8 s — close and sustained.
        let dets = (0..<40).map { human($0 * 200, d: 0.8) }
        let summary = VideoAnalyzer.summarize(detections: dets)
        #expect(summary.score > highCutoff)
        #expect(ScoreBadge.label(for: summary.score) == "High activity")
    }

    @Test func closeLingererOutscoresDistantCrowd() {
        var crowd: [Detection] = []
        for person in 0..<8 {
            for step in 0..<60 {
                crowd.append(human(step * 200, d: 8.0, x: 0.05 + Double(person) * 0.1))
            }
        }
        let lingerer = (0..<40).map { human($0 * 200, d: 0.8) }
        #expect(VideoAnalyzer.summarize(detections: lingerer).score
                > VideoAnalyzer.summarize(detections: crowd).score)
    }

    @Test func noHumansScoresLow() {
        let vehicles = (0..<30).map {
            Detection(kind: .vehicle, timestampMs: $0 * 200,
                      bbox: CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.4),
                      confidence: 0.9, estimatedDistanceMeters: nil,
                      licensePlateText: nil)
        }
        let summary = VideoAnalyzer.summarize(detections: vehicles)
        #expect(summary.score < 0.33)
        #expect(ScoreBadge.label(for: summary.score) == "Low activity")
    }
}
