//
//  EventPlateSightingsSection.swift
//  Argus
//
//  "Seen before" card on EventDetailView: for each plate this event's scan
//  confirmed, how many other events the same plate appeared on, with the
//  list one tap away. Hidden when no plate repeats. Rows push the other
//  event through the \.openEvent environment action.
//  Search keywords: UI:plate-sightings, TEXT:plate-sightings, REID:plate
//

import SwiftUI
import SwiftData

struct EventPlateSightingsSection: View {
    let event: Event

    @Environment(\.openEvent) private var openEvent
    @Query(sort: [SortDescriptor(\Event.timestamp, order: .reverse)])
    private var allEvents: [Event]

    /// Which plate rows are expanded to show their event list.
    @State private var expanded: Set<String> = []

    // TUNING: rows listed per plate before "and N more".
    private let maxListed = 8

    private var sightings: [PlateSightings.Sighting] {
        guard !event.plateText.isEmpty else { return [] }
        let withPlates = allEvents.enumerated().filter { !$0.element.plateText.isEmpty }
        let snapshots = withPlates.map {
            PlateSightings.Snapshot(key: $0.offset, timestamp: $0.element.timestamp,
                                    plateText: $0.element.plateText)
        }
        guard let focus = allEvents.firstIndex(where: { $0.id == event.id }) else { return [] }
        return PlateSightings.sightings(
            for: PlateSightings.Snapshot(key: focus, timestamp: event.timestamp,
                                         plateText: event.plateText),
            in: snapshots)
    }

    var body: some View {
        let sightings = self.sightings
        if !sightings.isEmpty {
            SectionCard(title: "Seen Before", symbol: "car.2") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(sightings, id: \.plate) { sighting in
                        plateBlock(sighting)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func plateBlock(_ sighting: PlateSightings.Sighting) -> some View {
        let isOpen = expanded.contains(sighting.plate)
        Button {
            withAnimation(.snappy) {
                if isOpen { expanded.remove(sighting.plate) } else { expanded.insert(sighting.plate) }
            }
        } label: {
            HStack(spacing: 8) {
                Text(sighting.plate)
                    .font(.callout.monospaced().weight(.semibold))
                // TEXT: e.g. "on 4 other events · 2 this week"
                Text(caption(sighting))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(isOpen ? "Hides the events" : "Shows the other events with this plate")

        if isOpen {
            ForEach(sighting.otherKeys.prefix(maxListed), id: \.self) { key in
                if allEvents.indices.contains(key) {
                    eventRow(allEvents[key])
                }
            }
            if sighting.otherKeys.count > maxListed {
                Text("and \(sighting.otherKeys.count - maxListed) more. Search the plate to see them all.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func caption(_ s: PlateSightings.Sighting) -> String {
        let n = s.otherKeys.count
        let base = "on \(n) other event\(n == 1 ? "" : "s")"
        guard s.nearbyCount > 0, s.nearbyCount < n else {
            return s.nearbyCount == n && n > 0 ? base + ", all within a week" : base
        }
        return base + " · \(s.nearbyCount) within a week"
    }

    private func eventRow(_ other: Event) -> some View {
        Button {
            openEvent(other)
        } label: {
            HStack(spacing: 8) {
                Text(other.timestamp.formatted(date: .abbreviated, time: .shortened))
                    .font(.callout.monospacedDigit())
                Text(other.zone.isEmpty ? other.displayName : other.zone)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.leading, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
