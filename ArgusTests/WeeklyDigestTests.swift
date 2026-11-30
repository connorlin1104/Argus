//
//  WeeklyDigestTests.swift
//  ArgusTests
//
//  Pure-logic tests for the weekly digest rollup: window filtering, counts,
//  notable ordering, busiest day, and notification wording.
//

import Foundation
import Testing
@testable import Argus

struct WeeklyDigestTests {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    /// Sunday Nov 22 2026 00:00 UTC → window start.
    private var start: Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: 22))! }
    private var end: Date { calendar.date(byAdding: .day, value: 7, to: start)! }

    private func event(_ key: Int, day: Int, hour: Int = 12, tag: EventTag = .passing,
                       score: Double = 0.1, behaviors: [EventBehavior] = [],
                       plates: [String] = []) -> WeeklyDigest.EventSnapshot {
        let ts = calendar.date(byAdding: .hour, value: day * 24 + hour, to: start)!
        return .init(key: key, name: "Event \(key)", timestamp: ts, tag: tag, score: score,
                     behaviors: behaviors, watchlistPlates: plates, zone: "")
    }

    private func build(_ events: [WeeklyDigest.EventSnapshot]) -> WeeklyDigest {
        WeeklyDigest.build(events: events, start: start, end: end, calendar: calendar)
    }

    @Test func emptyWeekIsQuiet() {
        let d = build([])
        #expect(d.totalEvents == 0)
        #expect(d.notificationBody == "Quiet week. No new events.")
        #expect(d.notable.isEmpty)
        #expect(d.busiestDay == nil)
    }

    @Test func eventsOutsideWindowAreIgnored() {
        let d = build([event(0, day: -1), event(1, day: 2), event(2, day: 7)])
        #expect(d.totalEvents == 1)
    }

    @Test func tagCountsSkipNoiseAndSortByFrequency() {
        let d = build([event(0, day: 0, tag: .noise), event(1, day: 1, tag: .approached),
                       event(2, day: 1, tag: .passing), event(3, day: 2, tag: .passing)])
        #expect(d.tagCounts.map(\.value) == [.passing, .approached])
        #expect(d.tagCounts.map(\.count) == [2, 1])
    }

    @Test func watchlistHitsCountEventsNotReads() {
        let d = build([event(0, day: 0, plates: ["8SNY185", "8SNY185"]),
                       event(1, day: 1, plates: ["8SNY185"])])
        #expect(d.watchlistHits == [.init(value: "8SNY185", count: 2)])
    }

    @Test func notableRanksWatchlistThenScoreAndCaps() {
        let d = build([
            event(0, day: 0, tag: .touched, score: 0.9),
            event(1, day: 1, tag: .passing, score: 0.2, plates: ["ABC123"]),
            event(2, day: 2, tag: .approached, score: 0.5),
            event(3, day: 3, tag: .lingered, score: 0.7),
            event(4, day: 4, tag: .passing, score: 0.99),   // not notable
        ])
        #expect(d.notable.map(\.key) == [1, 0, 3])
    }

    @Test func busiestDayPicksMostEvents() {
        let d = build([event(0, day: 1), event(1, day: 3, hour: 1), event(2, day: 3, hour: 20)])
        #expect(d.busiestDay?.count == 2)
        #expect(d.busiestDay?.value == calendar.date(byAdding: .day, value: 3, to: start))
    }

    @Test func notificationBodyLeadsWithHighlights() {
        let d = build([event(0, day: 0, tag: .touched, plates: ["ABC123"]),
                       event(1, day: 1, tag: .approached),
                       event(2, day: 2, tag: .passing)])
        #expect(d.notificationBody == "3 events: 1 watchlist match, 1 touched, 1 up close.")
    }

    @Test func notificationBodyWithoutHighlights() {
        let d = build([event(0, day: 0, tag: .passing)])
        #expect(d.notificationBody == "1 event, nothing that came close to the car.")
    }

    @Test func factLinesIncludeCountsAndPlates() {
        let d = build([event(0, day: 0, tag: .approached, behaviors: [.inspected], plates: ["ABC123"])])
        #expect(d.factLines.contains("total events: 1"))
        #expect(d.factLines.contains("events tagged approached: 1"))
        #expect(d.factLines.contains("events where someone came within arm's reach and paused: 1"))
        #expect(d.factLines.contains("watchlist plate ABC123 seen in 1 event"))
    }
}
