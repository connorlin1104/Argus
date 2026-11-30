//
//  PlateSightings.swift
//  Argus
//
//  Vehicle re-identification by plate: "this plate showed up on 4 events".
//  Built only from `Event.plateText`, the reads the scan confirmed in at
//  least two frames, so one-frame OCR noise never links two events (see
//  docs/reid-spike.md, "Vehicles by plate: GO"). Plates are compared in
//  OCR-folded form (O→0, I/L→1, B→8, S→5, Z→2), the same folding plate
//  search uses, so 8SNY185 and BSNY1B5 count as one vehicle.
//  Pure (snapshots in, sightings out) so it's unit-testable.
//  Search keywords: REID:plate
//

import Foundation

enum PlateSightings {

    struct Snapshot: Equatable {
        /// Caller's index for mapping back to its Event.
        let key: Int
        let timestamp: Date
        let plateText: String
    }

    /// One plate on the focus event and every other event it appeared on.
    struct Sighting: Equatable {
        /// The plate as read on the focus event, for display.
        let plate: String
        /// Other events with the same (folded) plate, newest first.
        let otherKeys: [Int]
        /// How many of those fall within `nearbyWindow` of the focus event.
        let nearbyCount: Int
    }

    // TUNING: "nearby" means within a week either side of the event.
    static let nearbyWindow: TimeInterval = 7 * 24 * 3600

    /// Plates on `focus` that also appear on at least one other event, most
    /// sightings first.
    static func sightings(for focus: Snapshot, in all: [Snapshot]) -> [Sighting] {
        let focusPlates = plates(in: focus.plateText)
        guard !focusPlates.isEmpty else { return [] }

        var out: [Sighting] = []
        for (display, folded) in focusPlates {
            let others = all
                .filter { $0.key != focus.key }
                .filter { plates(in: $0.plateText).contains { $0.folded == folded } }
                .sorted { $0.timestamp > $1.timestamp }
            guard !others.isEmpty else { continue }
            let nearby = others.filter {
                abs($0.timestamp.timeIntervalSince(focus.timestamp)) <= nearbyWindow
            }.count
            out.append(Sighting(plate: display, otherKeys: others.map(\.key), nearbyCount: nearby))
        }
        return out.sorted { $0.otherKeys.count > $1.otherKeys.count }
    }

    /// Plate words in a plateText string as (display, folded) pairs, one per
    /// distinct folded plate.
    static func plates(in plateText: String) -> [(display: String, folded: String)] {
        var seen = Set<String>()
        var out: [(String, String)] = []
        for word in EventSearchMatcher.plateWords(in: plateText) {
            let folded = EventSearchMatcher.normalizePlate(word)
            guard !folded.isEmpty, seen.insert(folded).inserted else { continue }
            out.append((word, folded))
        }
        return out
    }
}
