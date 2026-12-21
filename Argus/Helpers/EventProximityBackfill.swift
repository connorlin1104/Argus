//
//  EventProximityBackfill.swift
//  Argus
//
//  Tier 5B-4: fold an event's clips through ProximityProfile to (a) cache the
//  two proximity scalars on the Event for fast list sort/filter and (b)
//  re-score + re-tag legacy events with the 5B-3 proximity×dwell math.
//
//  All of it reads persisted DetectionMarkers only — no Vision, no re-decode —
//  so it backfills over an existing library at launch and runs again inline
//  whenever a scan applies a clip. The markers stay the source of truth; the
//  Event scalars are a cache.
//
//  New scans get the scalars inline (VideoAnalysisRunner.apply → refreshScalars)
//  and the new score/tag from VideoAnalyzer.summarize directly, so only
//  pre-1.4 events need the one-time launch pass (backfillAll).
//
//  See also:
//   - ProximityProfile.swift     — the fold (weight, closest, dwell)
//   - Analyzer.swift             — summarize / computeScore (score + tag source)
//   - VideoAnalysisRunner.swift  — inline scalar refresh on scan
//

import Foundation
import SwiftData
import CoreGraphics

enum EventProximityBackfill {

    /// Bump when the fold/score math changes so the launch pass re-runs once
    /// over an already-backfilled library (mirrors tripGroupingVersion).
    static let version = 1

    /// Sentinel for `Event.closestApproachMeters` when no human with a
    /// measured distance was recorded. Negative so it can never be mistaken
    /// for a real (always ≥ 0) distance.
    static let noApproach: Double = -1

    // MARK: - Inline (scan) path

    /// Refresh only the cached scalars for one event from its clips' markers.
    /// Idempotent — always recomputes from the current persisted markers, so a
    /// re-scan or a partial import converges on the right total without
    /// double-counting. Score and tag are left to the scan, which already uses
    /// the new math. Call after a scan enriches or creates the event.
    @MainActor
    static func refreshScalars(for event: Event, modelContext: ModelContext) {
        let profile = combinedProfile(of: clips(covering: event, modelContext: modelContext))
        event.proximityWeight = profile.weight
        event.closestApproachMeters = profile.closestMeters ?? noApproach
    }

    // MARK: - Launch backfill

    /// One-time pass over every finished event: fold its clips, cache the
    /// scalars, and recompute interestingnessScore + tag with the 5B-3 math.
    /// Skips events still pending/incomplete (their scan will set everything)
    /// and never zeroes an event whose footage isn't imported. Yields between
    /// events so a large library doesn't block the first frame.
    @MainActor
    static func backfillAll(modelContext: ModelContext) async {
        let events = (try? modelContext.fetch(FetchDescriptor<Event>())) ?? []
        var touched = false
        for event in events {
            if event.isPendingAnalysis || event.analysisIncomplete { continue }
            recompute(event, modelContext: modelContext)
            touched = true
            await Task.yield()
        }
        if touched { try? modelContext.save() }
    }

    /// Fold one event's clips into its scalars, score, and tag. Scalars are
    /// always written (0 / noApproach when there's no close human, which is a
    /// true cached value). Score and tag are only rewritten when the clips
    /// actually yielded detections, so an event whose footage isn't imported
    /// keeps whatever it had.
    @MainActor
    static func recompute(_ event: Event, modelContext: ModelContext) {
        let clips = clips(covering: event, modelContext: modelContext)
        var profiles: [ProximityProfile] = []
        var summaries: [DetectionSummary] = []
        for clip in clips {
            let markers = clip.markers
            profiles.append(ProximityProfile.make(markers: markers))
            let detections = markers.compactMap(detection(from:))
            if !detections.isEmpty {
                summaries.append(
                    VideoAnalyzer.summarize(detections: detections, cameraID: clip.camera))
            }
        }
        let profile = ProximityProfile.combined(profiles)
        event.proximityWeight = profile.weight
        event.closestApproachMeters = profile.closestMeters ?? noApproach

        guard let combined = aggregate(summaries, plateText: event.plateText) else { return }
        event.interestingnessScore = combined.score
        event.tag = classifyEventTag(combined).rawValue
    }

    // MARK: - Clip lookup

    /// Every stored clip whose window covers the event's timestamp. Same rule
    /// as ImportFollowUpScheduler.clips(for:) — start before the event, end
    /// within the shared trailing tolerance after it.
    @MainActor
    static func clips(covering event: Event, modelContext: ModelContext) -> [VideoRecording] {
        let t = event.timestamp
        let cutoff = EventClipMatcher.earliestClipEnd(for: t)
        let descriptor = FetchDescriptor<VideoRecording>(
            predicate: #Predicate<VideoRecording> { v in
                v.startTime <= t && v.endTime >= cutoff
            }
        )
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    // MARK: - Pure folding

    /// Combine several clips' marker-derived profiles into one event-level
    /// profile (weight and dwell sum, closest is the min).
    static func combinedProfile(of clips: [VideoRecording]) -> ProximityProfile {
        ProximityProfile.combined(clips.map { ProximityProfile.make(markers: $0.markers) })
    }

    /// Reconstruct a Detection from a persisted marker so the existing
    /// summarize/score/tag path can run over stored data. Returns nil for an
    /// unknown kind. The reconstructed values that the summary math reads are
    /// faithful: the human foot point (bbox bottom-center) is (x, y − h/2) and
    /// the distance is `d`, neither of which depends on bbox *width* — width
    /// isn't persisted, so a nominal width is used and never affects the score
    /// or tag. Plate TEXT isn't stored in markers, so firstPlateText comes from
    /// the event's own plateText in `aggregate`, not from here.
    static func detection(from marker: DetectionMarker) -> Detection? {
        guard let kind = DetectionKind(rawValue: marker.kind) else { return nil }
        guard kind == .human else {
            // Vehicle/plate markers carry no geometry; only their kind (for the
            // count and the hasPlates score term) matters.
            return Detection(kind: kind, timestampMs: marker.timestampMs,
                             bbox: .zero, confidence: 1,
                             estimatedDistanceMeters: nil, licensePlateText: nil)
        }
        // A legacy human marker predating 5B carries no geometry; it still
        // represents a real human sighting (counts toward humanCount and
        // presence) but contributes no proximity — nil distance keeps it out
        // of the weight/closest fold, and a fixed center yields zero motion.
        let h = marker.h.map(Double.init) ?? 0.4
        let centerX = marker.x.map(Double.init) ?? 0.5
        let centerY = marker.y.map(Double.init) ?? (0.2 + h / 2)
        let width = max(0.02, h * 0.4)
        let bbox = CGRect(x: centerX - width / 2, y: centerY - h / 2,
                          width: width, height: h)
        return Detection(kind: .human, timestampMs: marker.timestampMs, bbox: bbox,
                         confidence: 1,
                         estimatedDistanceMeters: marker.d.map(Double.init),
                         licensePlateText: nil)
    }

    /// Roll several clip summaries (same incident, one per camera) into one
    /// event-level summary for scoring and tagging. Score is the max clip
    /// score — matching how the scan enriches an event (it keeps the highest).
    /// Returns nil when no clip produced detections, so the caller can leave a
    /// footage-less event untouched.
    static func aggregate(_ summaries: [DetectionSummary], plateText: String) -> DetectionSummary? {
        guard !summaries.isEmpty else { return nil }
        return DetectionSummary(
            humanCount: summaries.reduce(0) { $0 + $1.humanCount },
            vehicleCount: summaries.reduce(0) { $0 + $1.vehicleCount },
            plateCount: summaries.reduce(0) { $0 + $1.plateCount },
            closestHumanMeters: summaries.compactMap(\.closestHumanMeters).min(),
            touchedOwnCar: summaries.contains { $0.touchedOwnCar },
            humanPresenceSeconds: summaries.map(\.humanPresenceSeconds).max() ?? 0,
            meanHumanMotion: summaries.map(\.meanHumanMotion).max() ?? 0,
            score: summaries.map(\.score).max() ?? 0,
            firstPlateText: plateText.isEmpty ? nil : plateText
        )
    }
}
