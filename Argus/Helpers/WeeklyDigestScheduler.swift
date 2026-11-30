//
//  WeeklyDigestScheduler.swift
//  Argus
//
//  Keeps exactly one pending "weekly digest" local notification scheduled
//  for the user's chosen weekday/time, with its text computed from the
//  library right now.
//
//  Why computing early is accurate: new events only ever appear through an
//  import while Argus is open, and we reschedule whenever the app leaves the
//  foreground and whenever an analysis batch finishes. So the counts baked
//  into the pending notification already cover the full window ending at
//  its fire time. Caveat: if Argus isn't opened for more than a week, only
//  the one pending digest fires until the next launch reschedules.
//

import Foundation
import SwiftData
import UserNotifications

@MainActor
enum WeeklyDigestScheduler {

    // MARK: Preferences

    static let enabledKey = "weeklyDigestEnabled"
    /// Calendar weekday, 1 = Sunday … 7 = Saturday.
    static let weekdayKey = "weeklyDigestWeekday"
    /// Minutes after midnight.
    static let minuteOfDayKey = "weeklyDigestMinuteOfDay"

    // TUNING: default delivery — Sunday 6:00 PM.
    static let defaultWeekday = 1
    static let defaultMinuteOfDay = 18 * 60

    static var weekday: Int {
        let v = UserDefaults.standard.integer(forKey: weekdayKey)
        return (1...7).contains(v) ? v : defaultWeekday
    }

    static var minuteOfDay: Int {
        UserDefaults.standard.object(forKey: minuteOfDayKey) as? Int ?? defaultMinuteOfDay
    }

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    // MARK: Scheduling

    /// The next delivery moment strictly after `now`.
    static func nextFireDate(after now: Date = Date(), calendar: Calendar = .current) -> Date? {
        var parts = DateComponents()
        parts.weekday = weekday
        parts.hour = minuteOfDay / 60
        parts.minute = minuteOfDay % 60
        return calendar.nextDate(after: now, matching: parts, matchingPolicy: .nextTime)
    }

    /// Replaces the pending digest notification (or removes it when the
    /// digest or notifications are off). Cheap: one fetch + pure counting.
    static func reschedule(modelContext: ModelContext) {
        let center = UNUserNotificationCenter.current()
        let id = ArgusNotifier.Kind.weeklyDigest.rawValue
        center.removePendingNotificationRequests(withIdentifiers: [id])
        guard isEnabled, ArgusNotifier.shared.canPost,
              let fire = nextFireDate() else { return }

        let start = Calendar.current.date(byAdding: .day, value: -7, to: fire) ?? fire
        let digest = makeDigest(modelContext: modelContext, start: start, end: fire).digest
        ArgusNotifier.shared.schedule(.weeklyDigest,
                                      title: digest.notificationTitle,
                                      body: digest.notificationBody,
                                      at: fire)
    }

    // MARK: Building

    /// Snapshots non-archived, analyzed events and builds the digest. Also
    /// returns the events in key order so a view can open one.
    static func makeDigest(modelContext: ModelContext, start: Date, end: Date)
        -> (digest: WeeklyDigest, events: [Event]) {
        var descriptor = FetchDescriptor<Event>(
            predicate: #Predicate { $0.timestamp >= start && $0.timestamp < end
                && !$0.isArchived && !$0.isPendingAnalysis },
            sortBy: [SortDescriptor(\.timestamp)])
        descriptor.includePendingChanges = true
        let events = (try? modelContext.fetch(descriptor)) ?? []
        let watchlist = (try? modelContext.fetch(FetchDescriptor<Watchlist>())) ?? []

        let snapshots = events.enumerated().map { index, event in
            WeeklyDigest.EventSnapshot(
                key: index,
                name: event.customName.isEmpty
                    ? EventSummarizer.humanizeReason(event.reason) : event.customName,
                timestamp: event.timestamp,
                tag: EventTag(rawValue: event.tag) ?? .unknown,
                score: event.interestingnessScore,
                behaviors: event.behaviorList.compactMap(EventBehavior.init(rawValue:)),
                watchlistPlates: WatchlistMatcher.matches(event: event, in: watchlist)
                    .map(\.entry.plateText),
                zone: event.zone)
        }
        return (WeeklyDigest.build(events: snapshots, start: start, end: end), events)
    }
}
