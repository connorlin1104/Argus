//
//  UnscannedClipPredicateTests.swift
//  ArgusTests
//
//  Tier 5E-1: the "clips with zero detections re-queue forever" leak. A
//  scanned clip with no detections stores markersJSON = "[]" (not ""), so the
//  resume scheduler's unscanned predicate (markersJSON == "") must exclude it.
//  These drive that predicate over a real SwiftData store — if the "[]" ever
//  leaks back to "" (the default), or the predicate mistranslates, a scanned
//  empty clip would re-queue every launch. VideoAnalysisRunner.apply now saves
//  the "[]" write unconditionally so it actually persists; this locks in the
//  invariant that persistence depends on.
//

import Foundation
import Testing
import SwiftData
@testable import Argus

@MainActor
struct UnscannedClipPredicateTests {

    /// Held for the whole test (Swift Testing makes a fresh suite instance per
    /// test). A ModelContext doesn't keep its container alive, so reading
    /// mainContext off a throwaway container freed the store right away and
    /// SwiftData trapped mid-test, crashing the whole test process.
    private let container: ModelContainer

    init() throws {
        let schema = Schema([Event.self, VideoRecording.self, Geofence.self, Watchlist.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: config)
    }

    private func clip() -> VideoRecording {
        VideoRecording(url: URL(fileURLWithPath: "/tmp/front.mp4"),
                       bookmark: Data(), camera: "front",
                       startTime: Date(timeIntervalSince1970: 1_700_000_000),
                       endTime: Date(timeIntervalSince1970: 1_700_000_060))
    }

    /// The resume scheduler's exact predicate: unscanned == markersJSON "".
    private func unscanned(in ctx: ModelContext) -> [VideoRecording] {
        (try? ctx.fetch(FetchDescriptor<VideoRecording>(
            predicate: #Predicate<VideoRecording> { $0.markersJSON == "" }
        ))) ?? []
    }

    @Test func zeroDetectionScanMarksClipScanned() {
        let scanned = clip()
        scanned.setMarkers([])
        // The whole point: an empty scan is "[]", never "".
        #expect(scanned.markersJSON == "[]")
        #expect(scanned.markers.isEmpty)
    }

    @Test func scannedEmptyClipIsNotRequeued() {
        let ctx = container.mainContext
        let scanned = clip()
        scanned.setMarkers([])
        ctx.insert(scanned)
        try! ctx.save()

        // A scanned zero-detection clip must NOT come back as unscanned —
        // otherwise it re-queues forever (5E-1).
        #expect(unscanned(in: ctx).isEmpty)
    }

    @Test func trulyUnscannedClipIsRequeued() {
        let ctx = container.mainContext
        let fresh = clip()            // never scanned → markersJSON defaults to ""
        ctx.insert(fresh)
        try! ctx.save()

        #expect(unscanned(in: ctx).count == 1)
    }

    @Test func scannedClipWithDetectionsIsNotRequeued() {
        let ctx = container.mainContext
        let scanned = clip()
        scanned.setMarkers([DetectionMarker(kind: "human", timestampMs: 500)])
        ctx.insert(scanned)
        try! ctx.save()

        #expect(unscanned(in: ctx).isEmpty)
    }
}
