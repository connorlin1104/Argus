//
//  RoadmapBacklogTests.swift
//  ArgusTests
//
//  Pure-logic tests for the 1.3 backlog helpers: import alerts (watchlist /
//  high activity), plate sightings (vehicle re-ID), and manual-event
//  clustering.
//

import Foundation
import Testing
@testable import Argus

struct ImportAlertsTests {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func snap(_ key: String, minutes: Double = 0, score: Double = 0.1,
                      plates: [String] = []) -> ImportAlerts.Snapshot {
        .init(key: key, name: "Event \(key)", timestamp: base.addingTimeInterval(minutes * 60),
              score: score, watchlistPlates: plates)
    }

    @Test func quietImportPostsNothing() {
        #expect(ImportAlerts.alerts(for: [snap("a"), snap("b", score: 0.5)]).isEmpty)
    }

    @Test func singleWatchlistHitNamesPlateAndEvent() {
        let alerts = ImportAlerts.alerts(for: [snap("a", plates: ["8SNY185"])])
        #expect(alerts.count == 1)
        #expect(alerts[0].kind == .watchlistMatch)
        #expect(alerts[0].eventKey == "a")
        #expect(alerts[0].body.contains("8SNY185"))
        #expect(alerts[0].body.contains("Event a"))
    }

    @Test func manyHitsCollapseToOneBannerOpeningNewest() {
        let alerts = ImportAlerts.alerts(for: [
            snap("old", minutes: 0, plates: ["AAA111"]),
            snap("new", minutes: 10, plates: ["BBB222"]),
        ])
        #expect(alerts.count == 1)
        #expect(alerts[0].eventKey == "new")
        #expect(alerts[0].body.contains("2 watched plates"))
        #expect(alerts[0].body.contains("2 new events"))
    }

    @Test func highActivitySkipsEventsAlreadyAlertedForWatchlist() {
        let alerts = ImportAlerts.alerts(for: [
            snap("watch", score: 0.9, plates: ["AAA111"]),
            snap("busy", minutes: -5, score: 0.8),
            snap("calm", score: 0.66),   // at the threshold, not above
        ])
        #expect(alerts.map(\.kind) == [.watchlistMatch, .highActivity])
        #expect(alerts[1].eventKey == "busy")
        #expect(alerts[1].body.contains("Event busy"))
    }

    // 5E-2: the analysis-finished summary line.

    @Test func flaggedCountMatchesTheBannerSignals() {
        // A watchlist event that's also busy counts once, not twice.
        let events = [
            snap("watch", score: 0.9, plates: ["AAA111"]),
            snap("busy", score: 0.8),
            snap("calm", score: 0.66),   // at the threshold, not above → not flagged
            snap("quiet", score: 0.1),
        ]
        #expect(ImportAlerts.flaggedCount(for: events) == 2)
        #expect(ImportAlerts.flaggedCount(for: []) == 0)
    }

    @Test func summaryLineReadsNaturally() {
        #expect(ImportAlerts.finishedSummaryLine(flagged: 0) == "Nothing notable.")
        #expect(ImportAlerts.finishedSummaryLine(flagged: 1) == "1 event flagged.")
        #expect(ImportAlerts.finishedSummaryLine(flagged: 3) == "3 events flagged.")
    }
}

struct PlateSightingsTests {
    private let day: TimeInterval = 24 * 3600
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func snap(_ key: Int, days: Double, _ plates: String) -> PlateSightings.Snapshot {
        .init(key: key, timestamp: base.addingTimeInterval(days * day), plateText: plates)
    }

    @Test func noRepeatNoSighting() {
        let focus = snap(0, days: 0, "7ABC123")
        #expect(PlateSightings.sightings(for: focus, in: [focus, snap(1, days: 1, "9XYZ999")]).isEmpty)
    }

    @Test func countsOtherEventsAndNearbyWindow() {
        let focus = snap(0, days: 0, "7ABC123")
        let all = [focus,
                   snap(1, days: -2, "7ABC123"),
                   snap(2, days: 3, "7ABC123 5QRS000"),
                   snap(3, days: -30, "7ABC123")]
        let result = PlateSightings.sightings(for: focus, in: all)
        #expect(result.count == 1)
        #expect(result[0].plate == "7ABC123")
        #expect(result[0].otherKeys == [2, 1, 3])   // newest first
        #expect(result[0].nearbyCount == 2)
    }

    @Test func ocrLookAlikesCountAsSamePlate() {
        let focus = snap(0, days: 0, "8SNY185")
        let result = PlateSightings.sightings(for: focus, in: [focus, snap(1, days: 1, "BSNY1B5")])
        #expect(result.first?.otherKeys == [1])
    }

    @Test func ignoresNonPlateWords() {
        let focus = snap(0, days: 0, "HELLO")
        #expect(PlateSightings.plates(in: focus.plateText).isEmpty)
    }
}

struct ManualEventBuilderTests {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func clip(_ cam: String, at seconds: TimeInterval, duration: TimeInterval = 60)
        -> ManualEventBuilder.Clip {
        .init(url: URL(fileURLWithPath: "/tmp/\(cam)-\(Int(seconds)).mp4"),
              camera: cam, start: base.addingTimeInterval(seconds), duration: duration)
    }

    @Test func continuousFootageIsOneEvent() {
        let clips = [clip("front", at: 0), clip("back", at: 0),
                     clip("front", at: 60), clip("left_repeater", at: 120)]
        #expect(ManualEventBuilder.clusters(clips).count == 1)
    }

    @Test func gapSplitsIntoSeparateEvents() {
        let clips = [clip("front", at: 0), clip("front", at: 60),
                     clip("front", at: 60 + 60 + 91)]   // 91 s after the last clip ended
        let clusters = ManualEventBuilder.clusters(clips)
        #expect(clusters.map(\.count) == [2, 1])
    }

    @Test func timestampSitsInsideFirstClip() {
        #expect(ManualEventBuilder.timestamp(for: [clip("front", at: 60), clip("front", at: 0)])
                == base.addingTimeInterval(30))
        // Short clip: halfway in, so the event never falls past its end.
        #expect(ManualEventBuilder.timestamp(for: [clip("front", at: 0, duration: 20)])
                == base.addingTimeInterval(10))
    }

    @Test func readsPhoneGPSFromISO6709() {
        let withAltitude = ManualEventBuilder.parseISO6709("+37.3349-122.0090+012.345/")
        #expect(withAltitude == .init(latitude: 37.3349, longitude: -122.009))
        let southEast = ManualEventBuilder.parseISO6709("-33.8688+151.2093/")
        #expect(southEast == .init(latitude: -33.8688, longitude: 151.2093))
        #expect(ManualEventBuilder.parseISO6709("") == nil)
        #expect(ManualEventBuilder.parseISO6709("+00.0000+000.0000/") == nil)   // null island
        #expect(ManualEventBuilder.parseISO6709("not a location") == nil)
    }

    @Test func clusterLocationIsEarliestFix() {
        var later = clip("video", at: 60)
        later.location = .init(latitude: 2, longitude: 2)
        var first = clip("video", at: 0)
        first.location = .init(latitude: 1, longitude: 1)
        #expect(ManualEventBuilder.location(for: [later, first])?.latitude == 1)
        #expect(ManualEventBuilder.location(for: [clip("front", at: 0)]) == nil)
    }

    @Test func phoneVideoHasNoTeslaLabel() {
        #expect(TeslaCamera.displayName(for: ManualEventBuilder.plainVideoCamera).isEmpty)
        #expect(ManualEventBuilder.camera(for: [clip(ManualEventBuilder.plainVideoCamera, at: 0)])
                == ManualEventBuilder.plainVideoCamera)
    }

    @Test func prefersFrontCamera() {
        #expect(ManualEventBuilder.camera(for: [clip("back", at: 0), clip("front", at: 0)]) == "front")
        #expect(ManualEventBuilder.camera(for: [clip("back", at: 0), clip("back", at: 60),
                                                clip("left_repeater", at: 0)]) == "back")
    }
}
