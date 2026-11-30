//
//  WeeklyDigest.swift
//  Argus
//
//  Pure rollup of a week of events: counts, notable events, watchlist hits,
//  busiest day, plus the notification wording and the fact lines handed to
//  the on-device model for the prose rollup. No SwiftData here — callers
//  snapshot events on the main actor first, so this stays Sendable and
//  unit-testable.
//

import Foundation

struct WeeklyDigest: Sendable, Equatable {

    /// One event reduced to what the digest needs. `key` is an opaque index
    /// the caller uses to map back to its Event (for "open this event").
    struct EventSnapshot: Sendable, Equatable {
        let key: Int
        let name: String
        let timestamp: Date
        let tag: EventTag
        let score: Double
        let behaviors: [EventBehavior]
        /// Watched plates this event matched (exact or look-alike).
        let watchlistPlates: [String]
        let zone: String
    }

    struct Count<T: Sendable & Equatable>: Sendable, Equatable {
        let value: T
        let count: Int
    }

    let start: Date
    let end: Date
    let totalEvents: Int
    /// Tag counts, most frequent first, noise/unknown left out.
    let tagCounts: [Count<EventTag>]
    let behaviorCounts: [Count<EventBehavior>]
    /// Watched plate → number of events it appeared in, most first.
    let watchlistHits: [Count<String>]
    /// Up to `maxNotable` standout events, most notable first.
    let notable: [EventSnapshot]
    let busiestDay: Count<Date>?

    // TUNING: how many standout events the digest lists.
    static let maxNotable = 3
    // TUNING: tags that count as "something happened near the car".
    static let notableTags: Set<EventTag> = [.touched, .lingered, .approached]

    // MARK: - Build

    static func build(events: [EventSnapshot], start: Date, end: Date,
                      calendar: Calendar = .current) -> WeeklyDigest {
        let inWeek = events.filter { $0.timestamp >= start && $0.timestamp < end }

        let tagCounts = counted(inWeek.map(\.tag).filter { $0 != .noise && $0 != .unknown },
                                order: EventTag.allCases)
        let behaviorCounts = counted(inWeek.flatMap(\.behaviors),
                                     order: EventBehavior.allCases)

        var plateCounts: [String: Int] = [:]
        for e in inWeek { for p in Set(e.watchlistPlates) { plateCounts[p, default: 0] += 1 } }
        let watchlistHits = plateCounts
            .map { Count(value: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.value < $1.value }

        // Watchlist hits first, then notable tags, each by score.
        let notable = inWeek
            .filter { !$0.watchlistPlates.isEmpty || notableTags.contains($0.tag) }
            .sorted {
                let a = !$0.watchlistPlates.isEmpty, b = !$1.watchlistPlates.isEmpty
                if a != b { return a }
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.timestamp > $1.timestamp
            }
            .prefix(maxNotable)

        var dayCounts: [Date: Int] = [:]
        for e in inWeek { dayCounts[calendar.startOfDay(for: e.timestamp), default: 0] += 1 }
        let busiest = dayCounts
            .max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }
            .map { Count(value: $0.key, count: $0.value) }

        return WeeklyDigest(start: start, end: end, totalEvents: inWeek.count,
                            tagCounts: tagCounts, behaviorCounts: behaviorCounts,
                            watchlistHits: watchlistHits, notable: Array(notable),
                            busiestDay: busiest)
    }

    /// Counts most-frequent first; ties keep the enum's declared order.
    private static func counted<T: Hashable & Sendable>(_ values: [T], order: [T]) -> [Count<T>] {
        var counts: [T: Int] = [:]
        for v in values { counts[v, default: 0] += 1 }
        return order.compactMap { v in counts[v].map { Count(value: v, count: $0) } }
            .enumerated()
            .sorted { $0.element.count != $1.element.count
                ? $0.element.count > $1.element.count : $0.offset < $1.offset }
            .map(\.element)
    }

    // MARK: - Wording

    private func count(of tag: EventTag) -> Int {
        tagCounts.first { $0.value == tag }?.count ?? 0
    }

    // TEXT: notification title.
    var notificationTitle: String { "Your week in Argus" }

    /// TEXT: one-line notification body, highest-signal facts first.
    var notificationBody: String {
        guard totalEvents > 0 else { return "Quiet week. No new events." }
        var highlights: [String] = []
        let plates = watchlistHits.reduce(0) { $0 + $1.count }
        if plates > 0 { highlights.append(plural(plates, "watchlist match", "watchlist matches")) }
        let touched = count(of: .touched)
        if touched > 0 { highlights.append("\(touched) touched") }
        let close = count(of: .approached) + count(of: .lingered)
        if close > 0 { highlights.append("\(close) up close") }
        let head = plural(totalEvents, "event", "events")
        guard !highlights.isEmpty else { return "\(head), nothing that came close to the car." }
        return "\(head): " + highlights.prefix(3).joined(separator: ", ") + "."
    }

    /// Verified fact lines for the model. Same "facts only" contract as the
    /// per-event summarizer: the model may restate these, never add to them.
    var factLines: [String] {
        var lines = ["total events: \(totalEvents)"]
        for t in tagCounts { lines.append("events tagged \(t.value.label.lowercased()): \(t.count)") }
        for b in behaviorCounts { lines.append("events where someone \(b.value.factPhrase): \(b.count)") }
        for w in watchlistHits { lines.append("watchlist plate \(w.value) seen in \(plural(w.count, "event", "events"))") }
        if let busy = busiestDay, totalEvents > 1 {
            let day = busy.value.formatted(.dateTime.weekday(.wide))
            lines.append("busiest day: \(day) with \(plural(busy.count, "event", "events"))")
        }
        return lines
    }

    private func plural(_ n: Int, _ one: String, _ many: String) -> String {
        "\(n) \(n == 1 ? one : many)"
    }
}

extension EventBehavior {
    /// Verb phrase for digest fact lines ("events where someone ...").
    var factPhrase: String {
        switch self {
        case .walkedBy:   return "walked by"
        case .approached: return "approached the car"
        case .inspected:  return "came within arm's reach and paused"
        case .paced:      return "paced back and forth"
        case .returned:   return "left and came back"
        }
    }
}
