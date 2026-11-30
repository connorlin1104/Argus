//
//  WeeklyDigestView.swift
//  Argus
//
//  "Your week" sheet: the last 7 days of events rolled up — an on-device AI
//  recap (when available), counts at a glance, watchlist hits, and the
//  standout events, each of which opens in the Events tab.
//  Opened from the weekly digest notification or Settings.
//  Search keywords: UI:weekly-digest, TEXT:weekly-digest
//

import SwiftUI
import SwiftData

struct WeeklyDigestView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    /// Called with an event the user tapped; the parent dismisses the sheet
    /// and navigates to it.
    var onOpenEvent: (Event) -> Void

    @State private var digest: WeeklyDigest?
    @State private var events: [Event] = []
    @State private var rollup: String?
    @State private var isGeneratingRollup = false

    var body: some View {
        NavigationStack {
            Group {
                if let digest {
                    content(digest)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Your Week")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { await load() }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }

    @ViewBuilder
    private func content(_ digest: WeeklyDigest) -> some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(rangeText(digest))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(digest.notificationBody)
                        .font(.headline)
                }
                .padding(.vertical, 2)
                if isGeneratingRollup {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Writing your recap…").foregroundStyle(.secondary)
                    }
                } else if let rollup {
                    Label {
                        Text(rollup)
                    } icon: {
                        Image(systemName: "sparkles").foregroundStyle(.purple)
                    }
                }
            }

            if digest.totalEvents > 0 {
                Section("At a glance") {
                    ForEach(digest.tagCounts, id: \.value) { item in
                        countRow(item.value.label, item.count)
                    }
                    ForEach(digest.behaviorCounts, id: \.value) { item in
                        countRow(item.value.label, item.count)
                    }
                    if let busy = digest.busiestDay, digest.totalEvents > 1 {
                        countRow("Busiest day: \(busy.value.formatted(.dateTime.weekday(.wide)))",
                                 busy.count)
                    }
                }
            }

            if !digest.watchlistHits.isEmpty {
                Section("Watchlist") {
                    ForEach(digest.watchlistHits, id: \.value) { hit in
                        countRow(hit.value, hit.count, unit: "event")
                            .font(.body.monospaced())
                    }
                }
            }

            if !digest.notable.isEmpty {
                Section("Worth a look") {
                    ForEach(digest.notable, id: \.key) { snap in
                        Button {
                            guard events.indices.contains(snap.key) else { return }
                            onOpenEvent(events[snap.key])
                        } label: {
                            notableRow(snap)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func countRow(_ label: String, _ count: Int, unit: String? = nil) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(unit.map { "\(count) \($0)\(count == 1 ? "" : "s")" } ?? "\(count)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func notableRow(_ snap: WeeklyDigest.EventSnapshot) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(snap.name).font(.body.weight(.medium))
                Text(snap.timestamp.formatted(date: .abbreviated, time: .shortened)
                     + (snap.zone.isEmpty ? "" : " · \(snap.zone)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !snap.watchlistPlates.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Watchlist match")
            }
            Text(snap.tag.label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    private func rangeText(_ digest: WeeklyDigest) -> String {
        let fmt = Date.FormatStyle().month(.abbreviated).day()
        let last = Calendar.current.date(byAdding: .second, value: -1, to: digest.end) ?? digest.end
        return "\(digest.start.formatted(fmt)) – \(last.formatted(fmt))"
    }

    /// Last 7 days ending now — matches what the notification covered when
    /// it's opened from a tap.
    private func load() async {
        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -7, to: end) ?? end
        let built = WeeklyDigestScheduler.makeDigest(modelContext: modelContext,
                                                     start: start, end: end)
        digest = built.digest
        events = built.events
        guard built.digest.totalEvents > 0, EventSummarizer.isAvailable else { return }
        isGeneratingRollup = true
        rollup = await WeeklyDigestRollup.generate(facts: built.digest.factLines)
        isGeneratingRollup = false
    }
}
