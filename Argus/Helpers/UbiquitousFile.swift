//
//  UbiquitousFile.swift
//  Argus
//
//  Downloads iCloud Drive clips before Argus reads them. With "Optimize
//  Storage" on, iCloud leaves only a placeholder on the device: the clip's
//  bookmark still resolves, but there are no frames to decode. Scans then
//  skipped every clip in an instant, and the player showed black (or, before
//  SafeVideoComposition, crashed on the empty stitched composition).
//  The file's security scope must be active while calling these.
//  Search keywords: ICLOUD:download
//

import Foundation

enum UbiquitousFile {

    /// True for an iCloud Drive file whose contents aren't on the device.
    static func needsDownload(_ url: URL) -> Bool {
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(
            forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              values.isUbiquitousItem == true else { return false }
        return values.ubiquitousItemDownloadingStatus != .current
    }

    /// Whether the file is in iCloud Drive, downloaded or not. An offloaded
    /// file still counts as reachable: Argus can download it.
    static func isInICloud(_ url: URL) -> Bool {
        FileManager.default.isUbiquitousItem(at: url)
    }

    /// Starts downloading every offloaded file, then waits until all are on
    /// the device. Returns false on timeout (no network, iCloud signed out).
    static func ensureDownloaded(_ urls: [URL], timeout: TimeInterval) async -> Bool {
        let pending = urls.filter(needsDownload)
        guard !pending.isEmpty else { return true }
        for url in pending {
            do {
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
            } catch {
                print("UbiquitousFile: download request failed for \(url.lastPathComponent): \(error)")
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if !pending.contains(where: needsDownload) { return true }
            // TUNING: poll interval while waiting on iCloud.
            try? await Task.sleep(for: .milliseconds(500))
        }
        return !pending.contains(where: needsDownload)
    }
}
