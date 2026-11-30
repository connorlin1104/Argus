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
    // TUNING: frame shape for the clip and placeholder.
    var aspectRatio: CGFloat = 16.0 / 9.0

    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?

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
            .aspectRatio(aspectRatio, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityHidden(true)
            .onAppear { start(url) }
            .onDisappear { stop() }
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
}

#Preview {
    GuideVideoView(resource: "import-scope").padding()
}
