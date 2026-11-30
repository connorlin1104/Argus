//
//  ArgusNotifier.swift
//  Argus
//
//  Thin wrapper over UNUserNotificationCenter: the user-facing on/off
//  preference, the system permission prompt, and a single post() entry
//  point every future notification goes through. Local notifications only,
//  no server and no push entitlement.
//
//  Adding a new notification: pick a stable `Kind`, then call
//  `ArgusNotifier.shared.post(...)`. post() is a silent no-op when the user
//  turned notifications off or denied permission, so call sites never need
//  to check.
//

import Foundation
import Observation
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@Observable
@MainActor
final class ArgusNotifier: NSObject {
    static let shared = ArgusNotifier()

    /// UserDefaults key for the in-app toggle (separate from the system
    /// permission: the user can mute Argus without visiting system Settings).
    static let enabledDefaultsKey = "notificationsEnabled"

    /// Stable identifiers — also used as thread identifiers so the system
    /// groups notifications of one kind together.
    enum Kind: String {
        case analysisFinished
        case weeklyDigest
        case watchlistMatch
        case highActivity
        case test
    }

    /// Per-kind opt-outs under the master toggle (both default on).
    static let watchlistAlertsKey = "notifyWatchlistMatches"
    static let highActivityAlertsKey = "notifyHighActivity"

    /// userInfo key carrying `EventsImportRunner.eventKey` so a tap can open
    /// the event the notification is about.
    static let eventKeyUserInfo = "eventKey"

    /// Set when the user taps a weekly digest notification; MainView shows
    /// the digest sheet and clears it.
    var openDigestRequested = false

    /// Set when the user taps a notification about one event (watchlist hit,
    /// high activity); MainView opens that event and clears it.
    var openEventKeyRequested: String?

    /// Whether a per-kind preference allows posting. Unset reads as on.
    func allows(_ kind: Kind) -> Bool {
        let key: String
        switch kind {
        case .watchlistMatch: key = Self.watchlistAlertsKey
        case .highActivity: key = Self.highActivityAlertsKey
        default: return true
        }
        return UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    /// Last known system authorization; refreshed on demand.
    private(set) var authorization: UNAuthorizationStatus = .notDetermined

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledDefaultsKey) }
    }

    private var center: UNUserNotificationCenter { .current() }

    private override init() {
        super.init()
    }

    /// Call once at launch: installs the delegate so banners still show
    /// while Argus is frontmost (the system hides them by default).
    func configure() {
        center.delegate = self
        Task { await refreshAuthorization() }
    }

    func refreshAuthorization() async {
        authorization = await center.notificationSettings().authorizationStatus
    }

    /// Shows the system prompt the first time; afterwards just reports the
    /// existing answer. Returns whether Argus may post.
    @discardableResult
    func requestPermission() async -> Bool {
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            print("ArgusNotifier: authorization request failed: \(error)")
        }
        await refreshAuthorization()
        return canPost
    }

    /// True when both the in-app toggle and the system permission allow it.
    var canPost: Bool {
        guard isEnabled else { return false }
        switch authorization {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    /// Whether the user is looking at Argus right now. Notifications about
    /// work the user is already watching are noise, so most kinds only post
    /// when this is false.
    var isAppActive: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        NSApp?.isActive ?? false
        #endif
    }

    /// Posts a local notification immediately.
    /// - Parameter onlyWhenInactive: skip it when Argus is frontmost.
    /// - Parameter eventKey: event to open when the notification is tapped.
    func post(_ kind: Kind, title: String, body: String,
              onlyWhenInactive: Bool = false, eventKey: String? = nil) {
        guard canPost, allows(kind) else { return }
        if onlyWhenInactive && isAppActive { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = kind.rawValue
        if let eventKey { content.userInfo = [Self.eventKeyUserInfo: eventKey] }
        // Same kind replaces the previous one instead of stacking.
        let request = UNNotificationRequest(identifier: kind.rawValue,
                                            content: content, trigger: nil)
        center.add(request) { error in
            if let error { print("ArgusNotifier: post \(kind.rawValue) failed: \(error)") }
        }
    }

    /// Schedules a notification for a specific moment, replacing any pending
    /// one of the same kind. Used for content Argus can compute ahead of
    /// time (the weekly digest), since the app won't be running to post it.
    func schedule(_ kind: Kind, title: String, body: String, at date: Date) {
        guard canPost else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = kind.rawValue
        let parts = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
        let request = UNNotificationRequest(identifier: kind.rawValue,
                                            content: content, trigger: trigger)
        center.add(request) { error in
            if let error { print("ArgusNotifier: schedule \(kind.rawValue) failed: \(error)") }
        }
    }
}

extension ArgusNotifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// Tapping a notification: the digest opens its sheet, an event alert
    /// opens its event, others just bring Argus forward.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let request = response.notification.request
        let eventKey = request.content.userInfo[Self.eventKeyUserInfo] as? String
        let isDigest = request.identifier == Kind.weeklyDigest.rawValue
        await MainActor.run {
            if isDigest {
                ArgusNotifier.shared.openDigestRequested = true
            } else if let eventKey {
                ArgusNotifier.shared.openEventKeyRequested = eventKey
            }
        }
    }
}
