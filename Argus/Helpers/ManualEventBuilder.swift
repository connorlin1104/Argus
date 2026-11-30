//
//  ManualEventBuilder.swift
//  Argus
//
//  Turns clips the user picked by hand into events, for footage with no
//  event.json: RecentClips (continuous dashcam), a folder whose event.json
//  went missing, or any other video. Picked clips are grouped into one event
//  per stretch of continuous footage (a gap longer than `clusterGap` starts a
//  new event), so selecting a morning's RecentClips gives one event per
//  drive instead of one giant event.
//
//  Tesla-named files (YYYY-MM-DD_HH-mm-ss-camera.mp4) get their real start
//  time and camera. Other videos fall back to the file's creation date and
//  play as the Front camera.
//  Search keywords: IMPORT:manual, TUNING:manual-event
//

import Foundation
import AVFoundation
import SwiftData

enum ManualEventBuilder {

    /// The reason stored on events created this way.
    static let reason = "manual_event"

    // TUNING: footage gap that splits picked clips into separate events.
    static let clusterGap: TimeInterval = 90
    // TUNING: how far into the first clip the event's timestamp sits. Inside
    // the clip so EventClipMatcher links every camera's clip for that minute.
    static let timestampOffset: TimeInterval = 30

    /// One picked clip with what grouping needs.
    struct Clip: Equatable {
        let url: URL
        let camera: String
        let start: Date
        let duration: TimeInterval
        var end: Date { start.addingTimeInterval(duration) }
    }

    // MARK: - Pure grouping

    /// Clips grouped into continuous stretches, each sorted by start time.
    /// Cameras recording the same minute overlap, so they land together.
    static func clusters(_ clips: [Clip]) -> [[Clip]] {
        var out: [[Clip]] = []
        var clusterEnd = Date.distantPast
        for clip in clips.sorted(by: { $0.start < $1.start }) {
            if out.isEmpty || clip.start.timeIntervalSince(clusterEnd) > clusterGap {
                out.append([clip])
                clusterEnd = clip.end
            } else {
                out[out.count - 1].append(clip)
                clusterEnd = max(clusterEnd, clip.end)
            }
        }
        return out
    }

    /// The event timestamp for a cluster: a little into its first clip.
    static func timestamp(for cluster: [Clip]) -> Date? {
        guard let first = cluster.min(by: { $0.start < $1.start }) else { return nil }
        return first.start.addingTimeInterval(min(timestampOffset, first.duration / 2))
    }

    /// The camera the event is filed under: Front when present, else the
    /// camera with the most footage in the cluster.
    static func camera(for cluster: [Clip]) -> String {
        let cams = cluster.map { TeslaCamera.canonical($0.camera) }
        if cams.contains("front") { return "front" }
        let counts = Dictionary(cams.map { ($0, 1) }, uniquingKeysWith: +)
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key ?? "front"
    }

    // MARK: - Building

    /// Reads each picked video's start time, camera, and duration, then
    /// returns one (Event, clips) pair per continuous stretch. Location is
    /// left blank; the caller fills it from a nearby imported event.
    static func build(files: [URL]) async -> [(event: Event, videos: [VideoRecording])] {
        let videoFiles = files.filter {
            ["mp4", "mov", "m4v"].contains($0.pathExtension.lowercased())
        }
        var clips: [Clip] = []
        for file in videoFiles {
            if Task.isCancelled { return [] }
            let (parsedStart, parsedCamera) = parseFilename(file.lastPathComponent)
            let asset = AVURLAsset(url: file)
            let seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
            let duration = seconds.isFinite && seconds > 0 ? seconds : 60
            var start = parsedStart
            if start == nil { start = await fallbackStart(file: file, asset: asset) }
            guard let start else { continue }
            let camera = parsedStart != nil && !parsedCamera.isEmpty ? parsedCamera : "front"
            clips.append(Clip(url: file, camera: camera, start: start, duration: duration))
        }

        return clusters(clips).compactMap { cluster in
            guard let timestamp = timestamp(for: cluster) else { return nil }
            let event = Event(source: "Manual",
                              camera: camera(for: cluster),
                              city: "",
                              estLatitude: "",
                              estLongitude: "",
                              reason: reason,
                              timestamp: timestamp)
            let videos = cluster.map { clip in
                VideoRecording(url: clip.url,
                               bookmark: BookmarkResolver.mint(for: clip.url) ?? Data(),
                               camera: clip.camera,
                               startTime: clip.start,
                               endTime: clip.end,
                               localFileName: "")
            }
            return (event, videos)
        }
    }

    /// Start time for a video without a Tesla filename: the recording date
    /// embedded in the file, else the file's creation date.
    private static func fallbackStart(file: URL, asset: AVURLAsset) async -> Date? {
        if let item = try? await asset.load(.creationDate),
           let date = try? await item.load(.dateValue) {
            return date
        }
        return (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    // MARK: - Location

    /// Copy GPS + city + address from the nearest imported event with a real
    /// fix. TUNING: the 1-hour window keeps it on the same drive without
    /// pulling a location from an unrelated trip earlier in the day.
    @MainActor
    static func borrowLocation(for event: Event, modelContext: ModelContext,
                               within seconds: TimeInterval = 3600) {
        guard let neighbor = nearestEventWithGPS(to: event.timestamp,
                                                 modelContext: modelContext,
                                                 within: seconds) else { return }
        event.city = neighbor.city
        event.estLatitude = neighbor.estLatitude
        event.estLongitude = neighbor.estLongitude
        if !neighbor.address.isEmpty { event.address = neighbor.address }
    }

    @MainActor
    static func nearestEventWithGPS(to date: Date, modelContext: ModelContext,
                                    within seconds: TimeInterval = 3600) -> Event? {
        let lower = date.addingTimeInterval(-seconds)
        let upper = date.addingTimeInterval(seconds)
        let descriptor = FetchDescriptor<Event>(
            predicate: #Predicate<Event> { event in
                event.timestamp >= lower && event.timestamp <= upper &&
                event.estLatitude != "" && event.estLongitude != "" &&
                event.estLatitude != "0" && event.estLongitude != "0"
            }
        )
        return ((try? modelContext.fetch(descriptor)) ?? []).min {
            abs($0.timestamp.timeIntervalSince(date)) < abs($1.timestamp.timeIntervalSince(date))
        }
    }
}
