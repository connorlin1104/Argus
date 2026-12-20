//
//  GuideVideoView.swift
//  Argus
//
//  Short, silent, looping how-to clip for guide screens (the import sheet,
//  later the import help). Plays a video bundled with the app by name.
//
//  To add one: drop `<name>.mp4` (or .mov) anywhere inside the Argus/ folder
//  — the synced Xcode group bundles it automatically, no project edits.
//  Keep it short (5–10 s), H.264/HEVC, roughly 16:9, with NO audio track
//  (an audio track can pause the user's music even though we mute it).
//  Got a GIF?
//  Convert it to MP4 first (much smaller, and AVPlayer can't play GIFs).
//
//  When the file is missing: Debug builds show a dashed placeholder so the
//  slot is visible while designing; Release builds hide the view entirely.
//  Search keywords: UI:guide-video
//

import SwiftUI
import AVFoundation

struct GuideVideoView: View {
    /// Bundle resource name without extension, e.g. "import-scope".
    let resource: String
    // TUNING: fallback frame shape, used for the placeholder and until the
    // clip's real aspect ratio loads. The live clip sizes to its own shape
    // (portrait or landscape), so a phone screen recording doesn't pillar-box.
    var aspectRatio: CGFloat = 16.0 / 9.0
    // TUNING: cap so a tall portrait clip doesn't dominate the sheet. Landscape
    // clips at sheet width stay well under this, so the cap only bites portrait.
    var maxHeight: CGFloat = 360

    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?
    /// The clip's real display aspect ratio (width / height, rotation applied),
    /// loaded from the asset; nil until it lands, then we size to it.
    @State private var displayAspect: CGFloat?

    private var url: URL? {
        Bundle.main.url(forResource: resource, withExtension: "mp4")
            ?? Bundle.main.url(forResource: resource, withExtension: "mov")
    }

    var body: some View {
        if let url {
            Group {
                if let player {
                    PlayerLayerView(player: player)
                } else {
                    Color.secondary.opacity(0.1)
                }
            }
            .aspectRatio(displayAspect ?? aspectRatio, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: maxHeight)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityHidden(true)
            .onAppear { start(url) }
            .onDisappear { stop() }
            .task { await loadAspect(url) }
        } else {
            placeholder
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        #if DEBUG
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            .foregroundStyle(.tertiary)
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                VStack(spacing: 6) {
                    Image(systemName: "play.rectangle")
                        .font(.title2)
                    Text("\(resource).mp4")
                        .font(.caption.monospaced())
                }
                .foregroundStyle(.secondary)
            }
        #else
        EmptyView()
        #endif
    }

    private func start(_ url: URL) {
        if player == nil {
            let queue = AVQueuePlayer()
            queue.isMuted = true
            // A looping how-to clip shouldn't keep the screen awake.
            queue.preventsDisplaySleepDuringVideoPlayback = false
            looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
            player = queue
        }
        player?.play()
    }

    private func stop() {
        player?.pause()
    }

    /// Read the clip's natural size and rotation so the frame matches its real
    /// shape — a portrait phone recording stores a rotation transform, so we
    /// apply it before computing width / height.
    private func loadAspect(_ url: URL) async {
        guard displayAspect == nil else { return }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else { return }
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        let width = abs(rect.width), height = abs(rect.height)
        if width > 0, height > 0 { displayAspect = width / height }
    }
}

#Preview {
    GuideVideoView(resource: "import-scope").padding()
}
