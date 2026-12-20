//
//  EventShareMenu.swift
//  Argus
//
//  Resolves the matched VideoRecording bookmarks into temp file URLs (via
//  EventFileVendor) so ShareLink and Quick Look can vend the clips to other
//  apps. The temp files persist for the rest of the session (so an in-flight
//  share is never broken) and are swept on the next app launch.
//
//  Lifetime gotcha: this view is rendered inside menus (row context menu,
//  detail toolbar), and menu content is torn down the moment the menu
//  dismisses — which is BEFORE any button's Task runs. @State written after
//  dismissal is lost, so every action passes its results forward directly,
//  and Quick Look presentation is owned by the host view via a binding.
//

import SwiftUI
import SwiftData
import QuickLook
import UniformTypeIdentifiers

struct EventShareMenu: View {
    let event: Event

    /// Owned by the hosting view (which outlives the menu) — it attaches
    /// `.quickLookPreview` to itself. Presenting from inside dismissed menu
    /// content silently does nothing.
    @Binding var quickLookURL: URL?

    /// Set when a clip action can't read any footage (unplugged drive, moved
    /// files). Owned by the host (same teardown reason as `quickLookURL`) so
    /// the alert survives the menu's dismissal — a clip button that silently
    /// no-ops reads as "unresponsive" (2.1a).
    @Binding var shareWarning: String?

    /// Matched videos by timestamp overlap (same predicate EventDetailView uses).
    @Query private var matchedVideos: [VideoRecording]
    /// Whole watchlist — the evidence report's watchlist callout matches
    /// against it.
    @Query private var watchlist: [Watchlist]

    /// Shared explanation for the "no footage could be read" alert — the
    /// unplugged-drive case is by far the most common cause.
    private static let unreadableFootageMessage =
        "Argus couldn't read this event's clips. If the footage is on a drive, make sure it's connected, then try again."

    init(event: Event, quickLookURL: Binding<URL?>, shareWarning: Binding<String?>) {
        self.event = event
        _quickLookURL = quickLookURL
        _shareWarning = shareWarning
        let t = event.timestamp
        let cutoff = EventClipMatcher.earliestClipEnd(for: t)
        _matchedVideos = Query(
            filter: #Predicate<VideoRecording> { v in
                v.startTime <= t && v.endTime >= cutoff
            }
        )
    }

    var body: some View {
        Menu {
            // BUTTON: stage clips, then open the system share sheet
            Button {
                Task {
                    let urls = await stageClips()
                    if urls.isEmpty {
                        shareWarning = Self.unreadableFootageMessage
                    } else {
                        presentShare(urls: urls)
                    }
                }
            } label: {
                Label("Share clips…", systemImage: "square.and.arrow.up")
            }
            .disabled(matchedVideos.isEmpty)

            // BUTTON: generate the Evidence Package PDF and share just it.
            // Not gated on matched clips — a report with map + metadata and
            // no stills is still useful.
            Button {
                Task { await shareReport() }
            } label: {
                Label("Share report…", systemImage: "doc.richtext")
            }

            #if os(macOS)
            // The macOS share sheet has no save-to-disk service (unlike iOS's
            // Save to Files), so without these the only way to get files out
            // locally was a Messages round-trip to yourself.
            Divider()

            // BUTTON: copy the event's clip files into a user-chosen folder.
            Button {
                Task { await saveClips() }
            } label: {
                Label("Save clips to folder…", systemImage: "folder")
            }
            .disabled(matchedVideos.isEmpty)

            // BUTTON: write the Evidence Package PDF straight to disk via a
            // save panel.
            Button {
                Task { await saveReport() }
            } label: {
                Label("Save report as PDF…", systemImage: "square.and.arrow.down")
            }

            Divider()
            #endif

            // BUTTON: open the most active matched clip in Quick Look
            Button {
                Task {
                    if let url = await stageQuickLookClip() {
                        quickLookURL = url
                    } else {
                        shareWarning = Self.unreadableFootageMessage
                    }
                }
            } label: {
                Label("Quick Look", systemImage: "eye")
            }
            .disabled(matchedVideos.isEmpty)
        } label: {
            // TEXT: menu title. Shows as text + chevron inside context menus,
            // collapses to the icon in toolbars.
            Label("Share", systemImage: "square.and.arrow.up")
        }
    }

    /// Stages the matched clips into session-lifetime temp files and returns
    /// their URLs directly (no @State round-trip — see lifetime gotcha above).
    @MainActor
    private func stageClips() async -> [URL] {
        let staging = EventFileVendor.makeStagingRoot(prefix: "event-share")
        var urls: [URL] = []
        for video in matchedVideos {
            do {
                urls.append(try EventFileVendor.vend(video: video, stagingRoot: staging))
            } catch {
                print("EventShareMenu: couldn't stage \(video.url.lastPathComponent): \(error)")
            }
        }
        return urls
    }

    /// Quick Look previews a single file, so stage the clip where something
    /// actually happens — most human detection markers, total markers as the
    /// tiebreaker — instead of an arbitrary first match, which was usually a
    /// camera pointed at nothing.
    @MainActor
    private func stageQuickLookClip() async -> URL? {
        func activity(_ video: VideoRecording) -> (Int, Int) {
            let markers = video.markers
            return (markers.filter { $0.kind == "human" }.count, markers.count)
        }
        guard let best = matchedVideos.max(by: { activity($0) < activity($1) }) else {
            return nil
        }
        let staging = EventFileVendor.makeStagingRoot(prefix: "event-share")
        do {
            return try EventFileVendor.vend(video: best, stagingRoot: staging)
        } catch {
            print("EventShareMenu: couldn't stage \(best.url.lastPathComponent): \(error)")
            return nil
        }
    }

    /// Generate the Evidence Package PDF into session-lifetime staging
    /// (swept on next launch, like shared clips) and hand it to the share
    /// sheet. Regenerated per share so edits to name/notes/summary between
    /// shares are reflected.
    @MainActor
    private func shareReport() async {
        let staging = EventFileVendor.makeStagingRoot(prefix: "event-share")
        let dest = staging.appendingPathComponent(
            EvidencePackageRenderer.pdfFileName(for: event))
        do {
            try await EvidencePackageRenderer.writePDF(
                event: event,
                videos: matchedVideos,
                watchlist: watchlist,
                to: dest
            )
            presentShare(urls: [dest])
        } catch {
            print("EventShareMenu: evidence report failed: \(error)")
        }
    }

    #if os(macOS)
    /// Copy the matched clip files into a folder the user picks. The open
    /// panel's grant covers the chosen directory, so vend can write there.
    /// Clips land in a dated subfolder (so a multi-clip event stays grouped
    /// instead of scattering loose files into the chosen directory), and the
    /// result is reported: silence here looked exactly like a failure.
    @MainActor
    private func saveClips() async {
        // Warn up front if nothing can be read, so the user isn't made to pick
        // a destination for an event whose footage is offline.
        guard anyClipReachable() else {
            shareWarning = Self.unreadableFootageMessage
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save Clips"
        panel.message = "Choose a folder for this event's clips."
        guard panel.runModal() == .OK, let dir = panel.url else { return }

        let subfolder = Self.saveFolderName(for: event)
        var saved = 0
        var failed: [String] = []
        for video in matchedVideos {
            do {
                _ = try EventFileVendor.vend(video: video, stagingRoot: dir, subfolder: subfolder)
                saved += 1
            } catch {
                failed.append(video.url.lastPathComponent)
                print("EventShareMenu: couldn't save \(video.url.lastPathComponent): \(error)")
            }
        }

        let destination = dir.appendingPathComponent(subfolder, isDirectory: true)
        if saved == 0 {
            shareWarning = Self.unreadableFootageMessage
        } else if !failed.isEmpty {
            shareWarning = "Saved \(saved) of \(saved + failed.count) clips to “\(subfolder)”. \(failed.count) couldn't be read — if they're on a drive, make sure it's connected. Missing: \(failed.joined(separator: ", "))"
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } else {
            // All good — jump the user to the files they just saved.
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        }
    }

    /// True if at least one matched clip resolves to a file that's actually on
    /// disk right now — the same resolution vend uses, minus the copy. Lets the
    /// save flow warn before the panel instead of after the user picks a folder.
    private func anyClipReachable() -> Bool {
        for video in matchedVideos {
            guard let url = BookmarkResolver.resolveURL(for: video) else { continue }
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            if FileManager.default.fileExists(atPath: url.path) { return true }
        }
        return false
    }

    /// Filesystem-safe dated folder name for saved clips, e.g.
    /// "Front Door Camera 2026-12-19 14-30-05" or "Event 2026-12-19 14-30-05".
    private static func saveFolderName(for event: Event) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let stamp = fmt.string(from: event.timestamp)
        let base = event.customName.isEmpty ? "Event" : event.customName
        let name = "\(base) \(stamp)"
        return name.components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-")
    }

    /// Generate the Evidence Package PDF directly at a user-chosen location.
    @MainActor
    private func saveReport() async {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = EvidencePackageRenderer.pdfFileName(for: event)
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        try? FileManager.default.removeItem(at: dest)
        do {
            try await EvidencePackageRenderer.writePDF(
                event: event,
                videos: matchedVideos,
                watchlist: watchlist,
                to: dest
            )
        } catch {
            print("EventShareMenu: evidence report save failed: \(error)")
        }
    }
    #endif

    /// Programmatic ShareLink presentation — wraps the URLs in an
    /// AnyTransferable list so the system share sheet handles them.
    private func presentShare(urls: [URL]) {
        guard !urls.isEmpty else { return }
        #if canImport(AppKit)
        let picker = NSSharingServicePicker(items: urls as [Any])
        if let win = NSApp.keyWindow,
           let view = win.contentView {
            picker.show(relativeTo: .zero, of: view, preferredEdge: .minY)
        }
        #else
        // On iOS the in-menu ShareLink is the conventional path; for the
        // programmatic flow we hand off to UIActivityViewController.
        let av = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?
            .keyWindow?
            .rootViewController?
            .present(av, animated: true)
        #endif
    }
}
