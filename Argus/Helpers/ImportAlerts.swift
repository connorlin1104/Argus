//
//  ImportAlerts.swift
//  Argus
//
//  Decides which "heads up" notifications a finished import pass should
//  post: one for watchlist plate matches, one for high-activity events.
//  At most one notification per kind per pass, so a 200-event import
//  never buries the user in banners. Pure (snapshots in, alerts out) so the
//  wording and thresholds are unit-testable; ImportFollowUpScheduler
//  snapshots events and posts the result.
//  Search keywords: NOTIFY:watchlist, NOTIFY:high-activity
//

import Foundation

enum ImportAlerts {

    /// One analyzed event reduced to what the alert needs.
    struct Snapshot: Equatable {
        /// `EventsImportRunner.eventKey`, used to open the event on tap.
        let key: String
        let name: String
        let timestamp: Date
        let score: Double
        /// Watched plates this event matched (exact or look-alike).
        let watchlistPlates: [String]
    }

    struct Alert: Equatable {
        let kind: ArgusNotifier.Kind
        let title: String
        let body: String
        /// Event a tap opens: the newest one the alert covers.
        let eventKey: String
    }

    // TUNING: score above which an event counts as "high activity". Matches
    // ScoreBadge's "High activity" breakpoint so the banner and the chip agree.
    static let highActivityThreshold = 0.66

    static func alerts(for events: [Snapshot]) -> [Alert] {
        var out: [Alert] = []

        let watch = events.filter { !$0.watchlistPlates.isEmpty }
            .sorted { $0.timestamp > $1.timestamp }
        if let newest = watch.first {
            let plates = orderedUnique(watch.flatMap(\.watchlistPlates))
            let plateText = plates.count == 1 ? plates[0] : "\(plates.count) watched plates"
            let body = watch.count == 1
                ? "\(plateText) appeared in \(newest.name) (\(time(newest.timestamp)))."
                : "\(plateText) appeared in \(watch.count) new events. Tap to see the latest."
            out.append(Alert(kind: .watchlistMatch,
                             title: "Watchlist match",
                             body: body,
                             eventKey: newest.key))
        }

        // Watchlist events already got a banner; don't ping twice for one.
        let busy = events.filter {
            $0.watchlistPlates.isEmpty && $0.score > highActivityThreshold
        }.sorted { $0.timestamp > $1.timestamp }
        if let newest = busy.first {
            let body = busy.count == 1
                ? "\(newest.name) (\(time(newest.timestamp))) looks worth a look."
                : "\(busy.count) new events had a lot going on. Tap to see the latest."
            out.append(Alert(kind: .highActivity,
                             title: "High activity",
                             body: body,
                             eventKey: newest.key))
        }
        return out
    }

    /// Distinct events in this pass worth surfacing: a watchlist plate match
    /// or a high-activity score. A watchlist event that's also busy counts
    /// once. Drives the analysis-finished summary line (5E-2) — the same
    /// signals the per-kind banners above fire on, so the count and the
    /// banners always agree.
    static func flaggedCount(for events: [Snapshot]) -> Int {
        events.filter {
            !$0.watchlistPlates.isEmpty || $0.score > highActivityThreshold
        }.count
    }

    /// The one-line result appended to the "Analysis finished" notification:
    /// how many events this pass flagged, or that nothing stood out.
    static func finishedSummaryLine(flagged: Int) -> String {
        switch flagged {
        case 0: return "Nothing notable."
        case 1: return "1 event flagged."
        default: return "\(flagged) events flagged."
        }
    }

    private static func orderedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    private static func time(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}
