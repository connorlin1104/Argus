//
//  TrajectoryPath.swift
//  Argus
//
//  Turns persisted human DetectionMarkers (enriched with bbox center/height
//  since tier 2) into drawable movement tracks for the playback overlay.
//  Pure logic, no Vision re-scan, fully unit-testable — the view only maps
//  the normalized points onto the video rect.
//
//  Markers store one sample per detected person per sampled frame, with no
//  identity. Two people in one frame would zigzag if joined naively, so
//  samples are greedily linked into tracks by time gap + spatial jump.
//

import Foundation

enum TrajectoryPath {

    // TUNING: samples further apart than this in time start a new track.
    // The analyzer samples ~5 frames/s, so 1 s tolerates a few missed frames.
    static let linkMaxGapMs = 1000
    // TUNING: a step longer than this (normalized frame units) is a different
    // person or a detector jump, not walking — start a new track instead.
    static let linkMaxJump = 0.2
    // TUNING: how much past movement the overlay draws behind the person.
    static let defaultTrailMs = 4000
    // TUNING: a track's head counts as "live" (drawn as a ring) while its
    // newest sample is at most this old.
    static let liveHeadMs = 600

    /// One sample, in top-left-origin normalized video coordinates, placed at
    /// the person's feet (bottom-center of the bbox) — ground contact reads
    /// as a path; the bbox center floats at chest height.
    struct Point: Equatable, Sendable {
        let timestampMs: Int
        let x: Double
        let y: Double
        /// Normalized bbox height — the view sizes the head ring with it.
        let height: Double
    }

    struct Track: Equatable, Sendable {
        var points: [Point]
    }

    /// Human markers that carry a position, converted to feet points and
    /// sorted by time. Legacy markers (no x/y/h) are skipped.
    static func points(from markers: [DetectionMarker]) -> [Point] {
        markers.compactMap { m -> Point? in
            guard m.kind == DetectionKind.human.rawValue,
                  let x = m.x, let y = m.y, let h = m.h else { return nil }
            // Vision boxes are lower-left origin: feet sit at y - h/2.
            // Flip to top-left for drawing.
            let feetY = 1 - (Double(y) - Double(h) / 2)
            return Point(timestampMs: m.timestampMs,
                         x: clamp(Double(x)),
                         y: clamp(feetY),
                         height: Double(h))
        }
        .sorted { $0.timestampMs < $1.timestampMs }
    }

    /// Greedy nearest-neighbor linking: each sample joins the closest track
    /// whose newest point is recent and near enough; otherwise it starts a
    /// new track. A track takes at most one sample per timestamp, so two
    /// people seen in the same frame always land on separate tracks.
    static func tracks(from points: [Point]) -> [Track] {
        var tracks: [Track] = []
        var index = 0
        while index < points.count {
            let ts = points[index].timestampMs
            var group: [Point] = []
            while index < points.count, points[index].timestampMs == ts {
                group.append(points[index])
                index += 1
            }
            var claimed = Set<Int>()
            for p in group {
                var best: (track: Int, dist: Double)?
                for (t, track) in tracks.enumerated() where !claimed.contains(t) {
                    guard let last = track.points.last,
                          ts - last.timestampMs <= linkMaxGapMs else { continue }
                    let dist = hypot(p.x - last.x, p.y - last.y)
                    guard dist <= linkMaxJump else { continue }
                    if best == nil || dist < best!.dist { best = (t, dist) }
                }
                if let best {
                    tracks[best.track].points.append(p)
                    claimed.insert(best.track)
                } else {
                    tracks.append(Track(points: [p]))
                    claimed.insert(tracks.count - 1)
                }
            }
        }
        return tracks
    }

    static func tracks(from markers: [DetectionMarker]) -> [Track] {
        tracks(from: points(from: markers))
    }

    /// Each track clipped to the trail window ending at `nowMs`. Tracks with
    /// nothing in the window are dropped, so a person who left frame fades
    /// out once their last sample ages past the trail.
    static func visible(_ tracks: [Track], atMs nowMs: Int,
                        trailMs: Int = defaultTrailMs) -> [Track] {
        let start = nowMs - trailMs
        return tracks.compactMap { track in
            let pts = track.points.filter {
                $0.timestampMs >= start && $0.timestampMs <= nowMs
            }
            return pts.isEmpty ? nil : Track(points: pts)
        }
    }

    /// True when the track's newest sample is recent enough that the person
    /// is (probably) still on screen at `nowMs`.
    static func hasLiveHead(_ track: Track, atMs nowMs: Int) -> Bool {
        guard let last = track.points.last else { return false }
        return nowMs - last.timestampMs <= liveHeadMs
    }

    private static func clamp(_ v: Double) -> Double { min(1, max(0, v)) }
}
