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
            Text("Argus tells you when long work, like analyzing footage, finishes while you're in another app.")
        }
        .task { await notifier.refreshAuthorization() }
        // Permission can change in system Settings while Argus is in the
        // background; re-read it when the user comes back.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task {
                    await notifier.refreshAuthorization()
                    if notifier.authorization == .denied { enabled = false }
                }
            }
        }
    }
}
