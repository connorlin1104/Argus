//
//  EventSiblingNavigatorTests.swift
//  ArgusTests
//
//  Tier 5D-1: paging prev/next through the list's filtered order. The ordering
//  resolution is pure, so it's tested here directly over an in-memory store
//  (persistent IDs need a container) without a NavigationStack.
//

import Foundation
import Testing
import SwiftData
@testable import Argus

@MainActor
struct EventSiblingNavigatorTests {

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

    private func makeThree() -> (ModelContext, [Event]) {
        let ctx = container.mainContext
        let events = (0..<3).map { i in
            let e = Event(source: "Tesla", camera: "front", city: "Austin",
                          estLatitude: "30.0", estLongitude: "-97.0", reason: "r",
                          timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)))
            ctx.insert(e)
            return e
        }
        return (ctx, events)
    }

    @Test func neighborsInTheMiddle() {
        let (_, e) = makeThree()
        #expect(EventSiblingNavigator.previous(of: e[1], in: e) === e[0])
        #expect(EventSiblingNavigator.next(of: e[1], in: e) === e[2])
    }

    @Test func edgesHaveNoNeighborPastThem() {
        let (_, e) = makeThree()
        #expect(EventSiblingNavigator.previous(of: e[0], in: e) == nil)
        #expect(EventSiblingNavigator.next(of: e[2], in: e) == nil)
    }

    @Test func eventOutsideTheListHasNoNeighbors() {
        let (ctx, e) = makeThree()
        let orphan = Event(source: "Tesla", camera: "front", city: "Austin",
                           estLatitude: "30.0", estLongitude: "-97.0", reason: "r",
                           timestamp: Date(timeIntervalSince1970: 1_800_000_000))
        ctx.insert(orphan)
        #expect(EventSiblingNavigator.previous(of: orphan, in: e) == nil)
        #expect(EventSiblingNavigator.next(of: orphan, in: e) == nil)
    }

    @Test func emptyListIsSafe() {
        let (_, e) = makeThree()
        #expect(EventSiblingNavigator.previous(of: e[0], in: []) == nil)
        #expect(EventSiblingNavigator.next(of: e[0], in: []) == nil)
    }
}
