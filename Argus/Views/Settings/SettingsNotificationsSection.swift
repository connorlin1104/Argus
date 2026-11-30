//
//  SettingsNotificationsSection.swift
//  Argus
//
//  Settings UI for local notifications: the on/off toggle (which triggers
//  the system permission prompt on first enable), a pointer to system
//  Settings when permission was denied, and a test button.
//

import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#endif

struct SettingsNotificationsSection: View {
    @AppStorage(ArgusNotifier.enabledDefaultsKey) private var enabled = false
    @AppStorage(WeeklyDigestScheduler.enabledKey) private var digestEnabled = false
    @AppStorage(WeeklyDigestScheduler.weekdayKey)
    private var digestWeekday = WeeklyDigestScheduler.defaultWeekday
    @AppStorage(WeeklyDigestScheduler.minuteOfDayKey)
    private var digestMinuteOfDay = WeeklyDigestScheduler.defaultMinuteOfDay
    @AppStorage(ArgusNotifier.watchlistAlertsKey) private var watchlistAlerts = true
    @AppStorage(ArgusNotifier.highActivityAlertsKey) private var highActivityAlerts = true
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    private var notifier = ArgusNotifier.shared

    var body: some View {
        Section {
            Toggle(isOn: $enabled) {
                Label("Notifications", systemImage: "bell.badge")
            }
            .onChange(of: enabled) { _, isOn in
                guard isOn else { return }
                Task {
                    // First enable shows the system prompt; if the user says
                    // no, flip the toggle back so it never lies.
                    if !(await notifier.requestPermission()) { enabled = false }
                    reschedule()
                }
            }

            if notifier.authorization == .denied {
                Text("Notifications are turned off for Argus in system Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                #if os(iOS)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                #endif
            }

            if enabled && notifier.canPost {
                // UI: per-kind alerts posted when an import's analysis
                // finds something (one banner per kind per import).
                Toggle(isOn: $watchlistAlerts) {
                    Label("Watchlist Matches", systemImage: "eye")
                }
                Toggle(isOn: $highActivityAlerts) {
                    Label("High Activity", systemImage: "flame")
                }
                // UI: weekly digest — one notification a week rolling up
                // the last 7 days, delivered at the chosen day + time.
                Toggle(isOn: $digestEnabled) {
                    Label("Weekly Digest", systemImage: "calendar.badge.clock")
                }
                if digestEnabled {
                    Picker("Day", selection: $digestWeekday) {
                        ForEach(1...7, id: \.self) { day in
                            Text(Calendar.current.weekdaySymbols[day - 1]).tag(day)
                        }
                    }
                    DatePicker("Time", selection: digestTime, displayedComponents: .hourAndMinute)
                }
                Button {
                    notifier.openDigestRequested = true
                } label: {
                    Label("View This Week", systemImage: "list.bullet.rectangle")
                }
                Button {
                    notifier.post(.test, title: "Argus",
                                  body: "Notifications are working.")
                } label: {
                    Label("Send Test Notification", systemImage: "paperplane")
                }
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Argus tells you when analysis finishes while you're in another app, and when newly imported footage shows a watched plate or a lot of activity. The weekly digest rolls up the last 7 days.")
        }
        .task { await notifier.refreshAuthorization() }
        // Any change to the digest settings (or notifications themselves)
        // replaces the pending digest so it fires at the new time.
        .onChange(of: digestEnabled) { reschedule() }
        .onChange(of: digestWeekday) { reschedule() }
        .onChange(of: digestMinuteOfDay) { reschedule() }
        .onChange(of: enabled) { reschedule() }
        // Permission can change in system Settings while Argus is in the
        // background; re-read it when the user comes back.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task {
                    await notifier.refreshAuthorization()
                    if notifier.authorization == .denied { enabled = false }
                    reschedule()
                }
            }
        }
    }

    /// Bridges the stored minutes-after-midnight to a DatePicker Date.
    private var digestTime: Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: digestMinuteOfDay / 60,
                                  minute: digestMinuteOfDay % 60,
                                  second: 0, of: Date()) ?? Date()
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            digestMinuteOfDay = (parts.hour ?? 18) * 60 + (parts.minute ?? 0)
        }
    }

    private func reschedule() {
        WeeklyDigestScheduler.reschedule(modelContext: modelContext)
    }
}
