//
//  SyncedMultiCamPlayerView+Export.swift
//  Argus
//
//  Export a ±5 second clip from the primary camera around the current
//  scrubber position. macOS asks where to save it; iOS renders it to a temp
//  file and opens the share sheet (Save Video, Save to Files, Messages…).
//  Search keywords: BUTTON:export, EXPORT:clip
//

import SwiftUI
import AVFoundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension SyncedMultiCamPlayerView {
    /// TUNING: seconds either side of the playhead in an exported clip.
    var exportHalfWindow: Double { 5 }

    /// Export a ±5s clip from the primary camera at the current scrubber position.
    @MainActor
    func exportCurrentClip() async {
        guard let range = exportRange() else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        // TEXT: default filename pattern
        let fileName = "clip-\(TeslaCamera.displayName(for: primaryCamera))-\(stamp).mp4"

        #if os(macOS)
        // UI: macOS save panel for choosing destination .mp4
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = fileName
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        isExporting = true
        defer { isExporting = false }
        _ = await writeClip(range: range, to: destURL)
        #else
        // iOS has no save panel: render into a temp folder, then hand the
        // file to the share sheet. Temp files are cleared on the next export.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipExports", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destURL = dir.appendingPathComponent(fileName)
        isExporting = true
        let ok = await writeClip(range: range, to: destURL)
        isExporting = false
        if ok { presentShareSheet(for: destURL) }
        #endif
    }

    /// The primary camera's local time range to export, clamped to its clip.
    private func exportRange() -> CMTimeRange? {
        let localTime = positionSeconds - (offsets[primaryCamera] ?? 0)
        let duration = durations[primaryCamera] ?? 0
        let startLocal = max(0, localTime - exportHalfWindow)
        let endLocal = min(duration, localTime + exportHalfWindow)
        guard endLocal > startLocal else { return nil }
        return CMTimeRange(
            start: CMTime(seconds: startLocal, preferredTimescale: 600),
            end: CMTime(seconds: endLocal, preferredTimescale: 600)
        )
    }

    /// Renders `range` of the primary camera's asset to `destURL` as MP4.
    @MainActor
    private func writeClip(range: CMTimeRange, to destURL: URL) async -> Bool {
        // The camera's asset may be a stitched composition of several clips —
        // exporting from it (not a single file) lets the window cross seams.
        guard let asset = assetsByCamera[primaryCamera],
              let exporter = AVAssetExportSession(
                asset: asset,
                presetName: AVAssetExportPresetHighestQuality
              ) else { return false }
        // Stitched compositions need a video composition or segments from
        // a second source file render as nothing (same OS bug the player
        // hit — see setupPlayers). Harmless for single-segment cases.
        if asset is AVComposition {
            exporter.videoComposition = try? await AVMutableVideoComposition
                .videoComposition(withPropertiesOf: asset)
        }
        exporter.timeRange = range
        try? FileManager.default.removeItem(at: destURL)
        do {
            try await exporter.export(to: destURL, as: .mp4)
            return true
        } catch {
            print("Export failed: \(error)")
            return false
        }
    }

    #if os(iOS)
    /// Presents the system share sheet from the topmost view controller (the
    /// event page may itself be inside a sheet).
    @MainActor
    private func presentShareSheet(for url: URL) {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard var top = scene?.keyWindow?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        // iPad needs an anchor for the popover.
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 80,
                                        width: 0, height: 0)
            popover.permittedArrowDirections = .down
        }
        top.present(sheet, animated: true)
    }
    #endif
}
