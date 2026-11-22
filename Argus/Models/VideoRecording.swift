//
//  VideoRecording.swift
//  Argus
//
//  Created by Connor Lin on 8/15/25.
//

import SwiftData
import Foundation

@Model
final class VideoRecording {
    var url: URL
    var bookmark: Data
    var camera: String
    var startTime: Date
    var endTime: Date

    /// Serialized [DetectionMarker] JSON, written by the analyzer.
    var markersJSON: String = ""

    /// Comma-separated phrases for notable things Vision saw in frames where
    /// a person was on screen ("a backpack, a box or package"). Written by
    /// the analyzer; feeds the AI summary so it can say what the person was
    /// carrying or had with them.
    var humanContext: String = ""

    /// Filename of this clip's app-owned copy in ClipStore. "" for legacy
    /// rows that still reference the source drive through `bookmark` — those
    /// only play while the drive is attached.
    var localFileName: String = ""

    init(url: URL, bookmark: Data, camera: String, startTime: Date, endTime: Date,
         localFileName: String = "") {
        self.url = url
        self.bookmark = bookmark
        self.camera = camera
        self.startTime = startTime
        self.endTime = endTime
        self.localFileName = localFileName
    }
}

struct DetectionMarker: Codable, Hashable, Sendable {
    /// "human" | "vehicle" | "licensePlate"
    let kind: String
    /// Milliseconds from the start of this VideoRecording.
    let timestampMs: Int

    // Normalized bbox center (x, y), bbox height (h), and estimated distance
    // in meters (d), rounded by the analyzer to keep the JSON small. Only
    // human markers carry these — they feed BehaviorClassifier's trajectory
    // rules without re-running Vision. Optional with defaults so legacy
    // marker JSON still decodes and DetectionMarker(kind:timestampMs:) call
    // sites keep compiling.
    var x: Float? = nil
    var y: Float? = nil
    var h: Float? = nil
    var d: Float? = nil
}

extension VideoRecording {
    var markers: [DetectionMarker] {
        guard !markersJSON.isEmpty, let data = markersJSON.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([DetectionMarker].self, from: data)) ?? []
    }

    func setMarkers(_ markers: [DetectionMarker]) {
        guard let data = try? JSONEncoder().encode(markers),
              let str = String(data: data, encoding: .utf8) else {
            markersJSON = ""
            return
        }
        markersJSON = str
    }
}
