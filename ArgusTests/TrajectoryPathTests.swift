//
//  TrajectoryPathTests.swift
//  ArgusTests
//
//  Pure-logic tests for the playback trajectory overlay: coordinate flip,
//  legacy-marker skipping, track linking, and the trail window.
//

import Foundation
import Testing
@testable import Argus

struct TrajectoryPathTests {

    private func human(_ ms: Int, x: Float, y: Float, h: Float = 0.2) -> DetectionMarker {
        var m = DetectionMarker(kind: "human", timestampMs: ms)
        m.x = x; m.y = y; m.h = h
        return m
    }

    // MARK: - Points

    @Test func pointsSitAtFeetInTopLeftCoordinates() {
        // Vision center y 0.5, height 0.2 → feet at 0.4 (lower-left) → 0.6 top-left.
        let pts = TrajectoryPath.points(from: [human(0, x: 0.3, y: 0.5, h: 0.2)])
        #expect(pts.count == 1)
        #expect(abs(pts[0].x - 0.3) < 1e-6)
        #expect(abs(pts[0].y - 0.6) < 1e-6)
    }

    @Test func legacyAndNonHumanMarkersAreSkipped() {
        var plate = DetectionMarker(kind: "licensePlate", timestampMs: 100)
        plate.x = 0.5; plate.y = 0.5; plate.h = 0.1
        let markers = [
            DetectionMarker(kind: "human", timestampMs: 0),   // legacy, no position
            plate,
            human(200, x: 0.5, y: 0.5),
        ]
        #expect(TrajectoryPath.points(from: markers).map(\.timestampMs) == [200])
    }

    // MARK: - Linking

    @Test func steadyWalkFormsOneTrack() {
        let markers = (0..<6).map { human($0 * 200, x: 0.1 + Float($0) * 0.05, y: 0.5) }
        let tracks = TrajectoryPath.tracks(from: markers)
        #expect(tracks.count == 1)
        #expect(tracks[0].points.count == 6)
    }

    @Test func twoPeopleInSameFramesStaySeparate() {
        var markers: [DetectionMarker] = []
        for i in 0..<5 {
            markers.append(human(i * 200, x: 0.1 + Float(i) * 0.02, y: 0.5))
            markers.append(human(i * 200, x: 0.9 - Float(i) * 0.02, y: 0.5))
        }
        let tracks = TrajectoryPath.tracks(from: markers)
        #expect(tracks.count == 2)
        #expect(tracks.allSatisfy { $0.points.count == 5 })
        // Neither track should jump across the frame.
        for t in tracks {
            let xs = t.points.map(\.x)
            #expect((xs.max()! - xs.min()!) < 0.2)
        }
    }

    @Test func longTimeGapStartsNewTrack() {
        let markers = [human(0, x: 0.5, y: 0.5), human(200, x: 0.52, y: 0.5),
                       human(5000, x: 0.54, y: 0.5)]
        #expect(TrajectoryPath.tracks(from: markers).count == 2)
    }

    @Test func bigSpatialJumpStartsNewTrack() {
        let markers = [human(0, x: 0.1, y: 0.5), human(200, x: 0.8, y: 0.5)]
        #expect(TrajectoryPath.tracks(from: markers).count == 2)
    }

    // MARK: - Trail window

    @Test func visibleClipsToTrailAndDropsStaleTracks() {
        let walk = (0..<10).map { human($0 * 1000, x: 0.1 + Float($0) * 0.01, y: 0.5) }
        let tracks = TrajectoryPath.tracks(from: walk)
        let atFive = TrajectoryPath.visible(tracks, atMs: 5000, trailMs: 2000)
        #expect(atFive.first?.points.map(\.timestampMs) == [3000, 4000, 5000])
        #expect(TrajectoryPath.visible(tracks, atMs: 20_000, trailMs: 2000).isEmpty)
        #expect(TrajectoryPath.visible(tracks, atMs: -1, trailMs: 2000).isEmpty)
    }

    @Test func liveHeadOnlyWhileRecent() {
        let track = TrajectoryPath.Track(points: TrajectoryPath.points(from: [human(1000, x: 0.5, y: 0.5)]))
        #expect(TrajectoryPath.hasLiveHead(track, atMs: 1200))
        #expect(!TrajectoryPath.hasLiveHead(track, atMs: 3000))
    }
}
