//
//  ArgusApp.swift
//  Argus
//
//  Created by Connor Lin on 8/12/25.
//

import SwiftUI
import SwiftData

/// User-selectable appearance, persisted via @AppStorage. `system` follows
/// the device setting; the other two force a color scheme.
enum AppearanceSetting: String, CaseIterable {
    case system, light, dark

    static let defaultsKey = "appearanceSetting"

    /// nil means "follow the system" for .preferredColorScheme.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light:  return .light
        case .dark:   return .dark
        }
    }

    var label: String {
        switch self {
        case .system: return "System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }
}

@main
struct ArgusApp: App {
    static let iCloudSyncDefaultsKey = "iCloudSyncEnabled"

    @AppStorage(AppearanceSetting.defaultsKey)
    private var appearance: AppearanceSetting = .system

    /// Whether the sync toggle was on when the container was built this
    /// launch. Container config is fixed at launch, so a mid-session toggle
    /// flip only takes effect after a relaunch — Settings uses the pair of
    /// these flags to say so.
    static private(set) var cloudSyncRequestedAtLaunch = false

    /// True only when the CloudKit-backed MetadataStore actually
    /// initialized. False when sync was requested but the container fell
    /// back to local-only (missing iCloud entitlement, signed-out account),
    /// so Settings can tell the user their data is NOT syncing.
    static private(set) var cloudSyncActive = false

    var sharedModelContainer: ModelContainer = {
        let useICloud = UserDefaults.standard.bool(forKey: iCloudSyncDefaultsKey)
        ArgusApp.cloudSyncRequestedAtLaunch = useICloud

        // Event + Geofence + Watchlist are syncable; VideoRecording and
        // ImportSource stay local because they hold security-scoped URLs and
        // bookmarks that don't translate across devices.
        let cloudConfig = ModelConfiguration(
            "MetadataStore",
            schema: Schema([Event.self, Geofence.self, Watchlist.self]),
            isStoredInMemoryOnly: false,
            cloudKitDatabase: useICloud ? .automatic : .none
        )
        let localConfig = ModelConfiguration(
            "VideosStore",
            schema: Schema([VideoRecording.self, ImportSource.self]),
            isStoredInMemoryOnly: false,
            cloudKitDatabase: .none
        )

        do {
            let container = try ModelContainer(
                for: Event.self, Geofence.self, Watchlist.self, VideoRecording.self, ImportSource.self,
                configurations: cloudConfig, localConfig
            )
            ArgusApp.cloudSyncActive = useICloud
            return container
        } catch {
            // Most common cause: iCloud entitlement missing. Fall back to local-only.
            print("CloudKit-backed container failed (\(error)); falling back to local store.")
            let fallbackCloud = ModelConfiguration(
                "MetadataStore",
                schema: Schema([Event.self, Geofence.self, Watchlist.self]),
                isStoredInMemoryOnly: false,
                cloudKitDatabase: .none
            )
            do {
                return try ModelContainer(
                    for: Event.self, Geofence.self, Watchlist.self, VideoRecording.self, ImportSource.self,
                    configurations: fallbackCloud, localConfig
                )
            } catch {
                fatalError("Could not create ModelContainer: \(error)")
            }
        }
    }()

    init() {
        // Privacy: remove share/export video copies staged in the temp dir
        // by previous sessions (see EventFileVendor.sweepStaleStaging).
        EventFileVendor.sweepStaleStaging()
        // Install the notification delegate early so banners show even
        // while Argus is frontmost.
        ArgusNotifier.shared.configure()
    }

    var body: some Scene {
        WindowGroup {
            MainView()
                .preferredColorScheme(appearance.colorScheme)
        }
        // macOS sizes a first-launch window to the content's *ideal* size,
        // which layout quirks can blow up to taller-than-the-screen (and the
        // bad frame then gets saved + restored forever). Pin a sane default;
        // ignored on iOS.
        .defaultSize(width: 1100, height: 750)
        .modelContainer(sharedModelContainer)
    }
}
