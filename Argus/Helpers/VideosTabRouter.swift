//
//  VideosTabRouter.swift
//  Argus
//
//  Tier 5D-2: lets an event jump into the Videos tab and reveal its day.
//  Owned by MainView and injected into the environment so a deeply-nested
//  EventDetailView can request the jump without threading a closure through
//  EventsListView. MainView watches `revealDay` to switch tabs; VideoListView
//  scrolls its (unfiltered) list to that day group and clears the request.
//

import Foundation
import Observation

@Observable
@MainActor
final class VideosTabRouter {
    /// Timestamp an event asked the Videos tab to reveal. Set by EventDetailView;
    /// MainView flips the tab and VideoListView scrolls to the nearest day group,
    /// then clears this back to nil.
    var revealDay: Date?
}
