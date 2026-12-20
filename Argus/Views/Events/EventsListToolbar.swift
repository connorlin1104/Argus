//
//  EventsListToolbar.swift
//  Argus
//
//  Toolbar content + row context menu for EventsListView.
//  Search keywords: UI:events-toolbar, BUTTON:events-toolbar
//

import SwiftUI
import SwiftData

/// Right-click / long-press menu on a row: favorite / rename / archive / share / delete.
/// Rename is wired through a closure so the parent can drive an alert with a
/// TextField — context menus can't host inline text editing themselves.
struct EventRowContextMenu: View {
    @Environment(\.modelContext) private var modelContext
    let event: Event
    /// Quick Look target, owned by the hosting list (menu content is torn
    /// down on dismiss, so the preview can't be presented from in here).
    @Binding var quickLookURL: URL?
    /// Clip-action failure message, owned by the host for the same teardown
    /// reason as `quickLookURL`.
    @Binding var shareWarning: String?
    var onRename: (() -> Void)? = nil
    /// Wired to the parent's confirmation dialog — deletion also removes the
    /// event's orphaned clips (EventDeleter), so it deserves a confirm step.
    var onDelete: (() -> Void)? = nil

    var body: some View {
        // BUTTON: favorite toggle (context menu)
        Button {
            event.isFavorite.toggle()
            // Favoriting auto-keeps the footage (best-effort — see the same
            // hook on the detail view's star).
            if event.isFavorite && !event.keptOnDevice {
                let context = modelContext
                Task { try? await EventFootageKeeper.keep(event: event, modelContext: context) }
            } else if !event.isFavorite && event.keptOnDevice {
                // Symmetric: unstarring takes the save back with it.
                EventFootageKeeper.remove(event: event, modelContext: modelContext)
            }
        } label: {
            Label(event.isFavorite ? "Unfavorite" : "Favorite",
                  systemImage: event.isFavorite ? "star.slash" : "star")
        }
        // BUTTON: keep footage on device (context menu). Best-effort from the
        // menu — the detail view's Keep row is where failures explain
        // themselves (drive unplugged, disk full).
        if !event.keptOnDevice {
            Button {
                let context = modelContext
                Task { try? await EventFootageKeeper.keep(event: event, modelContext: context) }
            } label: {
                Label("Keep on Device", systemImage: "square.and.arrow.down")
            }
        }
        // BUTTON: rename (context menu) — parent presents the rename alert.
        if let onRename {
            Button {
                onRename()
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
        }
        // BUTTON: archive toggle (context menu)
        Button {
            event.isArchived.toggle()
        } label: {
            Label(event.isArchived ? "Unarchive" : "Archive",
                  systemImage: event.isArchived ? "tray.and.arrow.up" : "archivebox")
        }
        Divider()
        // BUTTON: share / quick-look via EventShareMenu
        EventShareMenu(event: event, quickLookURL: $quickLookURL, shareWarning: $shareWarning)
        Divider()
        // BUTTON: delete (context menu) — parent confirms, then EventDeleter
        // removes the event and any clips no other event references.
        Button(role: .destructive) {
            if let onDelete {
                onDelete()
            } else {
                EventDeleter.delete(events: [event], modelContext: modelContext)
            }
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }
}

/// The "filter funnel" menu in the navigation bar.
struct EventsFilterMenu: ToolbarContent {
    @Binding var favoritesOnly: Bool
    @Binding var showArchived: Bool
    @Binding var tagFilter: String
    @Binding var behaviorFilter: String
    @Binding var sortMode: EventsListFilterState.SortMode

    var body: some ToolbarContent {
        // BUTTON: filter menu (funnel icon)
        ToolbarItem {
            Menu {
                // TEXT: filter menu items
                Toggle("Favorites only", isOn: $favoritesOnly)
                Toggle("Show archived", isOn: $showArchived)
                Picker("Tag", selection: $tagFilter) {
                    Text("All").tag("all")
                    // TEXT: tag options — keep in sync with TagChip switch
                    ForEach(["touched", "lingered", "approached", "passing", "vehicle", "noise", "unknown"], id: \.self) { t in
                        Text(t.capitalized).tag(t)
                    }
                }
                Picker("Behavior", selection: $behaviorFilter) {
                    Text("All").tag("all")
                    // TEXT: behavior options — labels come from EventBehavior
                    ForEach(EventBehavior.allCases, id: \.rawValue) { behavior in
                        Text(behavior.label).tag(behavior.rawValue)
                    }
                }
                Picker("Sort by", selection: $sortMode) {
                    ForEach(EventsListFilterState.SortMode.allCases) { Text($0.label).tag($0) }
                }
            } label: {
                Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
            }
        }
    }
}

/// "Import" button used on both the empty state and the populated list.
///
/// Both platforms lead with the folder picker. On iOS a few USB / SD storage
/// providers don't surface an "Open" affordance in the folder picker, so the
/// menu keeps a multi-file fallback ("Select All" works on every provider).
struct EventsImportToolbar: ToolbarContent {
    /// Presents the shared import fileImporter in the given mode.
    let present: (ImportPickerMode) -> Void
    /// Opens the Photos library picker for videos.
    var presentPhotos: (() -> Void)? = nil
    /// Opens the USB-drive how-to sheet (iOS menu only).
    var showHelp: (() -> Void)? = nil

    var body: some ToolbarContent {
        // BUTTON: import (top-right cloud-arrow icon)
        ToolbarItem {
            #if os(iOS)
            Menu {
                importChoices
                if let showHelp {
                    Divider()
                    Button {
                        showHelp()
                    } label: {
                        Label("How to import…", systemImage: "questionmark.circle")
                    }
                }
            } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            #else
            // Click imports a folder (the common case); the arrow opens the
            // menu with the other choices.
            Menu {
                importChoices
            } label: {
                // Title + icon — the bare glyph alone is ambiguous next to
                // the selection-mode keep/export icons.
                Label("Import", systemImage: "square.and.arrow.down")
                    .labelStyle(.titleAndIcon)
            } primaryAction: {
                present(.folder)
            }
            #endif
        }
    }

    /// BUTTONS: the three ways in. Import Folder leads and says it's the
    /// one to use: bulk, and it reads each event's event.json (time, place,
    /// trigger). The subtitles keep people from treating Select Files as
    /// "import my videos" and losing that metadata.
    @ViewBuilder
    private var importChoices: some View {
        Button {
            present(.folder)
        } label: {
            choiceLabel("Import Folder…", subtitle: "Recommended for TeslaCam footage",
                        icon: "folder")
        }
        Button {
            present(.files)
        } label: {
            choiceLabel("Select Files…", subtitle: "Individual clips or other videos",
                        icon: "doc.on.doc")
        }
        if let presentPhotos {
            Button {
                presentPhotos()
            } label: {
                choiceLabel("Import from Photos…", subtitle: "Videos in your photo library",
                            icon: "photo.on.rectangle")
            }
        }
    }

    /// TEXT: menu item with a second line (iOS menus show it under the
    /// title; macOS menus keep just the title).
    @ViewBuilder
    private func choiceLabel(_ title: String, subtitle: String, icon: String) -> some View {
        #if os(iOS)
        Label {
            Text(title)
            Text(subtitle)
        } icon: {
            Image(systemName: icon)
        }
        #else
        Label(title, systemImage: icon)
        #endif
    }
}
