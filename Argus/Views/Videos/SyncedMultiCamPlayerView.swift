//
//  SyncedMultiCamPlayerView.swift
//  Argus
//
//  Multi-camera synchronized playback. Plays Front/Left/Right/Rear in a
//  2x2 grid driven by a single play/pause/scrub controller. Tapping a tile
//  enters focus mode where the chosen camera is enlarged.
//
//  Sibling files (extensions on this view):
//   - SyncedMultiCamPlayerView+Tiles.swift     — grid + tile + sidebar UI
//   - SyncedMultiCamPlayerView+Controls.swift  — wall clock, scrubber, keyboard
//   - SyncedMultiCamPlayerView+Playback.swift  — AVPlayer setup / teardown / seek
//
//  Search keywords: UI:multi-cam, LAYOUT:multi-cam, TUNING:multi-cam
//

import SwiftUI
import AVKit
import SwiftData

struct SyncedMultiCamPlayerView: View {
    let videos: [VideoRecording]
    /// LAYOUT: Focused camera is owned by the parent so the camera-select
    /// buttons can live outside the player (e.g. in EventDetailView's left column).
    @Binding var focusedCamera: String?

    /// Used by setupPlayers to pull continuation clips from the library —
    /// the event query only matches clips covering the trigger timestamp,
    /// so a camera whose footage continues past the seam needs its next
    /// minute fetched here. Internal so the +Playback extension can read it.
    @Environment(\.modelContext) var modelContext

    /// LAYOUT: iPhone landscape collapses verticalSizeClass to .compact. We use
    /// this to drop the wallclock badge and cap tile heights so the player fits
    /// inside the (very short) landscape viewport.
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var isLandscapeCompact: Bool { verticalSizeClass == .compact }
    #else
    private var isLandscapeCompact: Bool { false }
    #endif

    // === Playback state (shared with the +Playback / +Controls extensions) ===
    // NOTE: these are intentionally `internal` (no `private`) so the sibling
    // extension files can read/write them. Don't make these `private`.
    @State var players: [String: AVPlayer] = [:]
    @State var resolvedURLs: [String: URL] = [:]
    /// Every URL that granted security-scoped access in setup; released in
    /// tearDown. Stitching means a camera can hold access to several files.
    @State var accessedURLs: [URL] = []
    @State var offsets: [String: Double] = [:]     // seconds from anchor
    @State var durations: [String: Double] = [:]
    @State var anchor: Date = .distantFuture
    @State var totalDuration: Double = 0
    @State var positionSeconds: Double = 0
    @State var isPlaying: Bool = false
    @State var timeObserverToken: Any?
    @State var primaryCamera: String = ""
    @State var isScrubbing: Bool = false
    /// True while setupPlayers decode-verifies and stitches clips. That takes
    /// a few seconds on iPhone, and the black tiles it shows in the meantime
    /// read as a hang without a spinner.
    @State var isLoadingPlayers: Bool = false
    /// Text under the loading spinner ("Downloading from iCloud…" while
    /// offloaded clips come down).
    @State var loadingMessage: String = "Loading footage…"
    /// Shown over the tiles when footage couldn't be made playable.
    @State var footageNotice: String? = nil
    /// Per-camera width:height ratio measured from each clip's video track.
    /// Tesla footage size differs by hardware generation (HW3 is 4:3, HW4 is
    /// ~3:2), so tiles read from here instead of assuming one ratio.
    @State var aspectRatios: [String: CGFloat] = [:]
    /// Detection markers of the clip actually loaded per camera. The scrubber
    /// reads these instead of `videos` directly — when an event's timestamp
    /// sits on the seam between two clips, `videos` can contain both minutes
    /// per camera, and drawing all of them overlaid two clips' worth of ticks
    /// on one timeline.
    @State var markersByCamera: [String: [DetectionMarker]] = [:]
    /// Person movement tracks per camera, linked once from markersByCamera
    /// in setupPlayers so the overlay only filters by time each frame.
    @State var trajectoryTracksByCamera: [String: [TrajectoryPath.Track]] = [:]
    /// UI: whether detected-person paths draw over the tiles. Persisted so
    /// the choice sticks across events and launches.
    @AppStorage("showTrajectoryPaths") var showTrajectoryPaths: Bool = true
    /// Notification tokens for per-item error observers — console-only
    /// diagnostics that attribute decode failures to a camera and file.
    /// Removed in tearDown.
    @State var playbackErrorObservers: [NSObjectProtocol] = []

    /// LAYOUT: Canonical camera display order. Only cameras present in `videos`
    /// show up. In the 2x2 grid this reads row by row: Front top-left, Rear
    /// top-right, Left bottom-left, Right bottom-right.
    let preferredCameraOrder: [String] = ["front", "back", "left_repeater", "right_repeater"]

    // === TUNING KNOBS ===
    /// LAYOUT: Max width of the 2x2 grid. Generous — on macOS the detail page
    /// sizes the player column to the window height, so this cap only kicks
    /// in on very large displays.
    let playerMaxWidth: CGFloat = 1600
    /// LAYOUT: Max width of the focused tile. Slightly larger than `playerMaxWidth`
    /// because the grid's 4-pt inter-tile spacing makes the 2x2 layout feel a touch
    /// wider than a single tile at the same cap.
    let focusTileMaxWidth: CGFloat = 1602

    /// Cameras to render, in display order, deduped.
    /// The camera shown full-size: the focused one, or the only one when
    /// there's a single camera (a phone video). A grid of one tile is
    /// pointless, so that case skips the grid entirely.
    var shownCamera: String? {
        focusedCamera ?? (orderedCameras.count == 1 ? orderedCameras.first : nil)
    }

    var orderedCameras: [String] {
        let present = Array(Set(videos.map { TeslaCamera.canonical($0.camera) }))
        var ordered = preferredCameraOrder.filter { present.contains($0) }
        // Append anything unknown at the end so we never silently hide a clip.
        for cam in present where !preferredCameraOrder.contains(cam) {
            ordered.append(cam)
        }
        return ordered
    }

    /// Representative footage ratio for layout math (all four cameras on one
    /// car share a generation, so any loaded ratio works). Falls back to 4:3
    /// until the tracks finish loading.
    var referenceAspectRatio: CGFloat {
        aspectRatios[primaryCamera] ?? aspectRatios.values.first ?? VideoAspect.fallbackRatio
    }

    /// Fingerprint used to drive `.task(id:)` — when the input video list changes,
    /// we tear down & re-setup the players.
    var videoFingerprint: String {
        videos.map { "\($0.url.path)|\($0.startTime.timeIntervalSince1970)" }
              .joined(separator: ",")
    }

    // MARK: - Body

    /// Width the video + timeline should occupy. Focus mode uses the slightly
    /// wider focusTileMaxWidth; grid mode uses playerMaxWidth.
    var currentPlayerWidth: CGFloat {
        shownCamera != nil ? focusTileMaxWidth : playerMaxWidth
    }

    var body: some View {
        Group {
            if isLandscapeCompact {
                landscapeBody
            } else {
                standardBody
            }
        }
        .task(id: videoFingerprint) {
            isLoadingPlayers = true
            footageNotice = nil
            await setupPlayers()
            isLoadingPlayers = false
            // Cosmetic (tiles show the 4:3 fallback until ratios land) — no
            // reason to hold the loading overlay for it.
            await loadAspectRatios()
        }
        .onDisappear {
            tearDown()
        }
    }

    /// UI: spinner shown over the tiles while players set up. White styling —
    /// the tiles underneath render black until their players exist.
    private var loadingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text(loadingMessage)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.35))
        .allowsHitTesting(false)
    }

    /// UI: message over the tiles when footage can't play (e.g. an iCloud
    /// download failed), so black tiles don't read as a bug.
    private func noticeOverlay(_ text: String) -> some View {
        Text(text)
            .font(.callout.weight(.medium))
            .foregroundStyle(.white.opacity(0.9))
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black.opacity(0.35))
            .allowsHitTesting(false)
    }

    /// macOS / iPad / iPhone-portrait layout — natural vertical stacking with
    /// the wallclock badge floating above the player.
    @ViewBuilder
    private var standardBody: some View {
        VStack(spacing: 8) {
            // UI: floating wall-clock badge above the grid
            wallClockBadge
                .padding(.top, -12)

            // UI: main player area — 2x2 grid or focused single tile.
            // Camera-select buttons now live OUTSIDE this view (see EventDetailView),
            // so the tile/grid can hug the right edge cleanly.
            Group {
                if let focused = shownCamera {
                    tile(camID: focused, showsExitButton: false)
                        .frame(maxWidth: focusTileMaxWidth)
                } else {
                    grid()
                        .frame(maxWidth: playerMaxWidth)
                }
            }
            .overlay {
                if isLoadingPlayers {
                        loadingOverlay
                    } else if let footageNotice {
                        noticeOverlay(footageNotice)
                    }
            }

            keyboardShortcutLayer

            // UI: transport bar (play/pause + scrubber + time).
            // Width-matched to the video above so the timeline lines up.
            controlBar
                .frame(maxWidth: currentPlayerWidth)
        }
        .frame(maxWidth: currentPlayerWidth)
    }

    /// iPhone landscape layout — drops the wallclock badge (the user reported it
    /// was eating space the focused tile could use) and explicitly caps the
    /// focused/grid heights via a GeometryReader so the tiles can't
    /// overflow the short landscape viewport.
    @ViewBuilder
    private var landscapeBody: some View {
        GeometryReader { geo in
            // Reserve room for the control bar + inter-row spacing. Tighter
            // than the original 64 so the focused tile gets a little more
            // headroom (user feedback after seeing the first cut).
            let chromeReserve: CGFloat = 56
            let videoBudget = max(120, geo.size.height - chromeReserve)
            // 2x2 grid: each tile gets half the budget minus row spacing.
            // Scaled down a touch so the grid reads as "compact" instead of
            // edge-to-edge.
            let gridSpacing: CGFloat = 4
            let gridTileMax = max(80, (videoBudget - gridSpacing) / 2 * 0.9)
            let gridTileWidth = gridTileMax * referenceAspectRatio
            // Cap the grid's total width to (tileWidth * 2 + spacing) so
            // both columns sit adjacent to each other. Without this, the
            // .flexible() columns spread to playerMaxWidth and the smaller
            // tiles sit at the outer edges with a huge gap in the middle.
            let gridTotalWidth = gridTileWidth * 2 + gridSpacing

            VStack(spacing: 8) {
                Group {
                    if let focused = shownCamera {
                        tile(camID: focused, showsExitButton: false)
                            .frame(maxWidth: focusTileMaxWidth, maxHeight: videoBudget)
                    } else {
                        grid(tileMaxHeight: gridTileMax)
                            .frame(maxWidth: min(playerMaxWidth, gridTotalWidth))
                    }
                }
                .overlay {
                    if isLoadingPlayers {
                        loadingOverlay
                    } else if let footageNotice {
                        noticeOverlay(footageNotice)
                    }
                }

                keyboardShortcutLayer

                controlBar
                    .frame(maxWidth: currentPlayerWidth)
            }
            .frame(maxWidth: currentPlayerWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
