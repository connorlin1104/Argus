//
//  EventProximityBackfillTests.swift
//  ArgusTests
//
//  Tier 5B-4: the launch backfill folds a legacy event's persisted markers
//  into the cached proximity scalars (proximityWeight, closestApproachMeters)
//  and re-scores + re-tags it with the 5B-3 proximity×dwell math — all without
//  re-decoding video. These cover the marker→Detection reconstruction, the
//  cross-clip aggregation, and the end-to-end recompute over an in-memory store,
//  including the guards that keep it from clobbering footage-less or in-flight
//  events.
//

import Foundation
import CoreGraphics
import SwiftData
import Testing
@testable import Argus

@MainActor
struct EventProximityBackfillTests {

    // nonisolated: used as a default argument, which is evaluated outside
    // the suite's main actor.
    nonisolated private static let base = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Fixtures

    /// Held for the whole test (Swift Testing makes a fresh suite instance per
    /// test). A ModelContext doesn't keep its container alive, so reading
    /// mainContext off a throwaway container freed the store right away and
    /// SwiftData trapped mid-test, crashing the whole test process.
    private let container: ModelContainer

    init() throws {
        let schema = Schema([Event.self, VideoRecording.self, Geofence.self, Watchlist.self])
        let config = ModelConfiguration(schema: schema,
                                        isStoredInMemoryOnly: true,
                                        cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: [config])
    }

    /// A persisted human marker at distance `d`, feet near the bottom-center so
    /// `front` reads it as reaching our car. 200 ms steps mirror the scan rate.
    private func humanMarker(_ ms: Int, d: Double, x: Double = 0.5,
                             y: Double = 0.25, h: Double = 0.4) -> DetectionMarker {
        var m = DetectionMarker(kind: "human", timestampMs: ms)
        m.x = Float(x); m.y = Float(y); m.h = Float(h); m.d = Float(d)
        return m
    }

    private func clip(markers: [DetectionMarker], camera: String = "front",
                      start: Date = base, duration: TimeInterval = 60) -> VideoRecording {
        let clip = VideoRecording(
            url: URL(fileURLWithPath: "/tmp/clip-\(UUID().uuidString).mp4"),
            bookmark: Data(), camera: camera,
            startTime: start, endTime: start.addingTimeInterval(duration))
        clip.setMarkers(markers)
        return clip
    }

    private func event(at timestamp: Date = base.addingTimeInterval(30),
                       pending: Bool = false, incomplete: Bool = false) -> Event {
        let e = Event(source: "Tesla", camera: "front", city: "Austin",
                      estLatitude: "30", estLongitude: "-97",
                      reason: "user_interaction_honk", timestamp: timestamp)
        e.isPendingAnalysis = pending
        e.analysisIncomplete = incomplete
        return e
    }

    // MARK: - End-to-end recompute

    @Test func closeLingererBackfillsHighScoreAndScalars() throws {
        let context = container.mainContext
        let e = event()
        context.insert(e)
        context.insert(clip(markers: (0..<40).map { humanMarker($0 * 200, d: 0.8) }))

        EventProximityBackfill.recompute(e, modelContext: context)

        #expect(e.interestingnessScore > 0.66)
        #expect(e.tag == EventTag.touched.rawValue)
        #expect(e.proximityWeight > 0)
        #expect(abs(e.closestApproachMeters - 0.8) < 0.01)
    }

    @Test func distantCrowdBackfillsLowScore() throws {
        let context = container.mainContext
        let e = event()
        context.insert(e)
        var markers: [DetectionMarker] = []
        for person in 0..<6 {
            for step in 0..<40 {
                markers.append(humanMarker(step * 200, d: 7.0,
                                           x: 0.1 + Double(person) * 0.12, y: 0.6))
            }
        }
        context.insert(clip(markers: markers))

        EventProximityBackfill.recompute(e, modelContext: context)

        #expect(e.interestingnessScore < 0.66)
        #expect(e.tag != EventTag.touched.rawValue)
        // The nearest-approach cache still reflects how far they stayed.
        #expect(abs(e.closestApproachMeters - 7.0) < 0.01)
    }

    @Test func closeLingererOutscoresDistantCrowd() throws {
        let context = container.mainContext
        let near = event(at: Self.base.addingTimeInterval(30))
        let far = event(at: Self.base.addingTimeInterval(1000))
        context.insert(near)
        context.insert(far)
        context.insert(clip(markers: (0..<40).map { humanMarker($0 * 200, d: 0.8) }))
        var crowd: [DetectionMarker] = []
        for person in 0..<8 {
            for step in 0..<60 {
                crowd.append(humanMarker(step * 200, d: 8.0,
                                         x: 0.05 + Double(person) * 0.1, y: 0.6))
            }
        }
        context.insert(clip(markers: crowd, start: Self.base.addingTimeInterval(970)))

        EventProximityBackfill.recompute(near, modelContext: context)
        EventProximityBackfill.recompute(far, modelContext: context)

        #expect(near.interestingnessScore > far.interestingnessScore)
    }

    // MARK: - Guards

    @Test func recomputeLeavesFootagelessEventUntouched() throws {
        let context = container.mainContext
        let e = event()
        e.interestingnessScore = 0.5
        e.tag = EventTag.lingered.rawValue
        context.insert(e)   // no clips inserted

        EventProximityBackfill.recompute(e, modelContext: context)

        // Score and tag are preserved — never zeroed when there's no footage.
        #expect(e.interestingnessScore == 0.5)
        #expect(e.tag == EventTag.lingered.rawValue)
        // Scalars read as "nothing recorded".
        #expect(e.proximityWeight == 0)
        #expect(e.closestApproachMeters == EventProximityBackfill.noApproach)
    }

    @Test func legacyPositionlessMarkersYieldNoApproach() throws {
        let context = container.mainContext
        let e = event()
        context.insert(e)
        // Pre-5B markers carry kind + timestamp only, no x/y/h/d.
        let legacy = (0..<30).map { DetectionMarker(kind: "human", timestampMs: $0 * 200) }
        context.insert(clip(markers: legacy))

        EventProximityBackfill.recompute(e, modelContext: context)

        // No geometry → no proximity, but the humans still register as a sighting.
        #expect(e.proximityWeight == 0)
        #expect(e.closestApproachMeters == EventProximityBackfill.noApproach)
        #expect(e.tag != EventTag.unknown.rawValue)
        #expect(e.tag != EventTag.noise.rawValue)
    }

    @Test func backfillAllSkipsPendingAndIncomplete() async throws {
        let context = container.mainContext
        let ready = event(at: Self.base.addingTimeInterval(30))
        let pending = event(at: Self.base.addingTimeInterval(1030), pending: true)
        context.insert(ready)
        context.insert(pending)
        context.insert(clip(markers: (0..<40).map { humanMarker($0 * 200, d: 0.8) }))
        context.insert(clip(markers: (0..<40).map { humanMarker($0 * 200, d: 0.8) },
                            start: Self.base.addingTimeInterval(1000)))

        await EventProximityBackfill.backfillAll(modelContext: context)

        #expect(ready.proximityWeight > 0)
        // Still pending — its own scan will set these, so the pass left it alone.
        #expect(pending.proximityWeight == 0)
        #expect(pending.closestApproachMeters == EventProximityBackfill.noApproach)
    }

    // MARK: - Pure aggregation

    @Test func aggregateTakesMaxScoreMinClosestAnyTouched() {
        let a = DetectionSummary(humanCount: 2, vehicleCount: 1, plateCount: 0,
                                 closestHumanMeters: 4.0, touchedOwnCar: false,
                                 humanPresenceSeconds: 3, meanHumanMotion: 0.1,
                                 score: 0.4, firstPlateText: nil)
        let b = DetectionSummary(humanCount: 1, vehicleCount: 0, plateCount: 2,
                                 closestHumanMeters: 0.9, touchedOwnCar: true,
                                 humanPresenceSeconds: 8, meanHumanMotion: 0.02,
                                 score: 0.8, firstPlateText: nil)
        let combined = EventProximityBackfill.aggregate([a, b], plateText: "ABC123")

        #expect(combined?.score == 0.8)
        #expect(combined?.closestHumanMeters == 0.9)
        #expect(combined?.touchedOwnCar == true)
        #expect(combined?.humanCount == 3)
        #expect(combined?.plateCount == 2)
        #expect(combined?.firstPlateText == "ABC123")
    }

    @Test func aggregateOfNothingIsNil() {
        #expect(EventProximityBackfill.aggregate([], plateText: "") == nil)
    }
}
