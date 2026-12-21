//
//  EventSiblingNavigator.swift
//  Argus
//
//  Tier 5D-1: previous/next within the Events list's current filtered order,
//  so the detail view can page between events (iOS swipe, macOS arrow keys).
//  Pure (ordered array + current event → neighbor) so it's unit-testable
//  without SwiftUI or a NavigationStack.
//

import Foundation

enum EventSiblingNavigator {

    /// Index of `event` within `siblings`, matched by persistent ID so a
    /// re-fetched instance still resolves. nil when the event isn't in the
    /// current list (e.g. opened from the map while a filter excludes it) —
    /// paging is then disabled rather than jumping somewhere arbitrary.
    static func index(of event: Event, in siblings: [Event]) -> Int? {
        siblings.firstIndex { $0.persistentModelID == event.persistentModelID }
    }

    /// The event above `event` in the list, or nil at the top (or when absent).
    static func previous(of event: Event, in siblings: [Event]) -> Event? {
        guard let i = index(of: event, in: siblings), i > 0 else { return nil }
        return siblings[i - 1]
    }

    /// The event below `event` in the list, or nil at the bottom (or when absent).
    static func next(of event: Event, in siblings: [Event]) -> Event? {
        guard let i = index(of: event, in: siblings), i < siblings.count - 1 else { return nil }
        return siblings[i + 1]
    }
}
