//
//  WatchlistFlagReconcileTests.swift
//  ArgusTests
//
//  Tier 5C: a watchlist plate match no longer silently copies footage — it
//  flags the event so the Events list floats it to the top. The cached flag is
//  kept fresh by ImportFollowUpScheduler.reconcileWatchlistFlags on add,
//  remove, and launch. These tests drive that reconcile over an in-memory
//  store without running an import.
//

import Foundation
import Testing
import SwiftData
@testable import Argus

@MainActor
struct WatchlistFlagReconcileTests {

    /// Held for the whole test (Swift Testing makes a fresh suite instance per
    /// test). A ModelContext doesn't keep its container alive, so reading
    /// mainContext off a throwaway container freed the store right away and
    /// SwiftData trapped mid-test, crashing the whole test process.
    private let container: ModelContainer

    init() throws {
        let schema = Schema([Event.self, VideoRecording.self, Geofence.self, Watchlist.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: config)
    }

    private func event(plateText: String) -> Event {
        let e = Event(source: "Tesla", camera: "front", city: "Austin",
                      estLatitude: "30.0", estLongitude: "-97.0",
                      reason: "sentry_aware_object_detection",
                      timestamp: Date(timeIntervalSince1970: 1_700_000_000))
        e.plateText = plateText
        return e
    }

    @Test func addingAWatchedPlateFlagsMatchingEvents() {
        let ctx = container.mainContext
        let hit = event(plateText: "8SNY185")
        let miss = event(plateText: "ZZZ999")
        ctx.insert(hit); ctx.insert(miss)
        ctx.insert(Watchlist(plateText: "8SNY185"))

        let newly = ImportFollowUpScheduler.reconcileWatchlistFlags(modelContext: ctx)
        #expect(hit.matchesWatchlist)
        #expect(!miss.matchesWatchlist)
        #expect(newly.map(\.plateText) == ["8SNY185"])
    }

    @Test func reconcileIsIdempotentForAlreadyFlaggedEvents() {
        let ctx = container.mainContext
        let hit = event(plateText: "8SNY185")
        ctx.insert(hit)
        ctx.insert(Watchlist(plateText: "8SNY185"))

        _ = ImportFollowUpScheduler.reconcileWatchlistFlags(modelContext: ctx)
        // A second pass with nothing changed must not re-report the match.
        let again = ImportFollowUpScheduler.reconcileWatchlistFlags(modelContext: ctx)
        #expect(hit.matchesWatchlist)
        #expect(again.isEmpty)
    }

    @Test func removingTheLastWatchedPlateUnflagsEvents() {
        let ctx = container.mainContext
        let hit = event(plateText: "8SNY185")
        let entry = Watchlist(plateText: "8SNY185")
        ctx.insert(hit); ctx.insert(entry)
        _ = ImportFollowUpScheduler.reconcileWatchlistFlags(modelContext: ctx)
        #expect(hit.matchesWatchlist)

        ctx.delete(entry)
        let newly = ImportFollowUpScheduler.reconcileWatchlistFlags(modelContext: ctx)
        #expect(!hit.matchesWatchlist)
        #expect(newly.isEmpty)
    }
}
