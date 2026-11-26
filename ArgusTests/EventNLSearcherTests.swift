//
//  EventNLSearcherTests.swift
//  ArgusTests
//
//  Pure-logic coverage of the natural-language search pipeline: plan
//  application, scoring, prompt building, and index mapping. The model
//  stages are never invoked — tests exercise everything deterministic
//  around them, following the SummaryQualityTests pattern.
//

import Foundation
import Testing
@testable import Argus

@MainActor
struct EventNLSearcherTests {

    // MARK: - Helpers

    private func event(summary: String = "",
                       tag: String = "unknown",
                       plateText: String = "",
                       behaviors: String = "",
                       timestamp: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> Event {
        let event = Event(source: "Tesla", camera: "front", city: "Austin",
                          estLatitude: "30.0", estLongitude: "-97.0",
                          reason: "sentry_aware_object_detection",
                          timestamp: timestamp)
        event.summary = summary
        event.tag = tag
        event.plateText = plateText
        event.behaviors = behaviors
        return event
    }

    private func candidates(_ events: [Event],
                            query: String = "") -> [EventNLSearcher.Candidate] {
        EventNLSearcher.makeCandidates(events: events, query: query)
    }

    /// A date at the given local hour, so time-of-day band tests aren't
    /// timezone-dependent.
    private func date(hour: Int, day: Int = 10) -> Date {
        Calendar.current.date(from: DateComponents(
            year: 2026, month: 6, day: day, hour: hour, minute: 30))!
    }

    // MARK: - Fallback plan

    @Test func fallbackPlanTokenizesAndLowercases() {
        let plan = EventNLSearcher.fallbackPlan(query: "  Someone NEAR the Car ")
        #expect(plan.terms == ["someone", "near", "the", "car"])
        #expect(plan.daysBack == nil)
        #expect(plan.tags.isEmpty)
        #expect(plan.timeOfDay == nil)
    }

    // MARK: - Plan corroboration

    @Test func corroboratedDropsUncuedTimeFilters() {
        // The model invents timeOfDay/daysBack on queries that mention
        // neither (observed on-device: every behavior query came back
        // morning). Without a time cue in the query, both are dropped.
        var plan = EventNLSearcher.Plan(terms: ["walked"])
        plan.timeOfDay = .morning
        plan.daysBack = 1
        let vetted = EventNLSearcher.corroborated(
            plan, query: "someone who walked past")
        #expect(vetted.timeOfDay == nil)
        #expect(vetted.daysBack == nil)
        #expect(vetted.terms == ["walked"])
    }

    @Test func corroboratedKeepsCuedTimeFilters() {
        var plan = EventNLSearcher.Plan()
        plan.timeOfDay = .night
        plan.daysBack = 7
        // "night" cues the band (punctuation stripped); the digit cues the
        // window.
        let vetted = EventNLSearcher.corroborated(
            plan, query: "who came by at night in the past 7 days?")
        #expect(vetted.timeOfDay == .night)
        #expect(vetted.daysBack == 7)

        // Word-only timeframe, no digit.
        var weekly = EventNLSearcher.Plan()
        weekly.daysBack = 7
        #expect(EventNLSearcher.corroborated(
            weekly, query: "people from last week").daysBack == 7)
    }

    @Test func corroboratedIgnoresSpatialPast() {
        // "walked past" and "drove past" are spatial — "past" alone must
        // not justify a days-back window.
        var plan = EventNLSearcher.Plan()
        plan.daysBack = 1
        #expect(EventNLSearcher.corroborated(
            plan, query: "cars that drove past slowly").daysBack == nil)
    }

    // MARK: - Scoring

    @Test func scoreCountsTermsTagsAndRawMatch() {
        // Query deliberately matches nothing so the raw-match boost stays out
        // of the way (EventSearchMatcher treats an empty query as match-all).
        let plain = candidates([event(summary: "A person stayed near the rear camera.")],
                               query: "zzzqqq")[0]
        let plan = EventNLSearcher.Plan(terms: ["person", "rear", "banana"])
        // Two term hits, no tag, no raw match.
        #expect(EventNLSearcher.score(plain, plan: plan) == 2)

        var tagged = plan
        tagged.tags = ["lingered"]
        let lingerer = candidates([event(summary: "A person stayed near the rear camera.",
                                         tag: "lingered")],
                                  query: "zzzqqq")[0]
        #expect(EventNLSearcher.score(lingerer, plan: tagged) == 4)
    }

    @Test func scoreCountsBehaviorMatches() {
        // A plan tag that names a movement pattern scores against
        // Event.behaviors, not just the single tag field.
        let inspector = candidates([event(behaviors: "approached inspected")],
                                   query: "zzzqqq")[0]
        var plan = EventNLSearcher.Plan()
        plan.tags = ["inspected"]
        #expect(EventNLSearcher.score(inspector, plan: plan) == 2)

        // approached exists as both a tag and a behavior — the bonuses stack.
        var both = EventNLSearcher.Plan()
        both.tags = ["approached"]
        let approacher = candidates([event(tag: "approached",
                                           behaviors: "approached")],
                                    query: "zzzqqq")[0]
        #expect(EventNLSearcher.score(approacher, plan: both) == 4)
    }

    @Test func rawQueryMatchOutranksTermHits() {
        // The plate event matches the raw query (+3) and should beat an
        // event with a single term hit — a typed plate must surface even if
        // the model's expanded terms ignore it.
        let plateEvent = event(plateText: "8SNY185")
        let proseEvent = event(summary: "A vehicle passed by.")
        let pool = candidates([proseEvent, plateEvent], query: "8sny185")
        let plan = EventNLSearcher.Plan(terms: ["vehicle"])
        let ranked = EventNLSearcher.prefilter(pool, plan: plan)
        #expect(ranked.first?.id == pool[1].id)
    }

    // MARK: - Prefilter

    @Test func prefilterRanksByScoreThenRecency() {
        let older = event(summary: "A person approached.",
                          timestamp: Date(timeIntervalSince1970: 1_000))
        let newer = event(summary: "A person approached.",
                          timestamp: Date(timeIntervalSince1970: 2_000))
        let noHit = event(summary: "Nothing happened.",
                          timestamp: Date(timeIntervalSince1970: 3_000))
        let pool = candidates([older, noHit, newer])
        let plan = EventNLSearcher.Plan(terms: ["person"])
        let ranked = EventNLSearcher.prefilter(pool, plan: plan)
        #expect(ranked.map(\.id) == [pool[2].id, pool[0].id, pool[1].id])
    }

    @Test func prefilterAppliesDaysBackWindow() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let recent = event(summary: "x", timestamp: now.addingTimeInterval(-2 * 86_400))
        let old = event(summary: "x", timestamp: now.addingTimeInterval(-30 * 86_400))
        let pool = candidates([recent, old])
        var plan = EventNLSearcher.Plan()
        plan.daysBack = 7
        let ranked = EventNLSearcher.prefilter(pool, plan: plan, now: now)
        #expect(ranked.map(\.id) == [pool[0].id])
    }

    @Test func nightBandWrapsAroundMidnight() {
        let lateEvening = event(timestamp: date(hour: 23))
        let earlyMorning = event(timestamp: date(hour: 3))
        let noon = event(timestamp: date(hour: 12))
        let pool = candidates([lateEvening, earlyMorning, noon])
        var plan = EventNLSearcher.Plan()
        plan.timeOfDay = .night
        let ranked = EventNLSearcher.prefilter(pool, plan: plan)
        #expect(Set(ranked.map(\.id)) == Set([pool[0].id, pool[1].id]))
    }

    @Test func emptyingTimeFiltersAreRelaxed() {
        // Every event is months old — a hallucinated "last week" must not
        // produce zero results; the window is dropped instead.
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let old = event(summary: "A person approached.",
                        timestamp: now.addingTimeInterval(-90 * 86_400))
        let pool = candidates([old])
        var plan = EventNLSearcher.Plan(terms: ["person"])
        plan.daysBack = 7
        let ranked = EventNLSearcher.prefilter(pool, plan: plan, now: now)
        #expect(ranked.count == 1)
    }

    @Test func prefilterCapsAtLimit() {
        let pool = candidates((0..<40).map { i in
            event(timestamp: Date(timeIntervalSince1970: Double(i)))
        })
        let ranked = EventNLSearcher.prefilter(pool, plan: EventNLSearcher.Plan())
        #expect(ranked.count == EventNLSearcher.candidateLimit)
    }

    // MARK: - Prompt lines

    @Test func promptLinesNumberEntriesAndClipSummaries() {
        let long = String(repeating: "word ", count: 60)  // 300 chars
        let pool = candidates([
            event(summary: "Short summary.", tag: "lingered"),
            event(summary: long),
        ])
        let lines = EventNLSearcher.promptLines(for: pool)
        #expect(lines.count == 2)
        #expect(lines[0].hasPrefix("0 | "))
        #expect(lines[0].contains("lingered"))
        #expect(lines[0].contains("Short summary."))
        #expect(lines[1].hasPrefix("1 | "))
        #expect(lines[1].hasSuffix("…"))
        // Word-boundary truncation never cuts mid-word: the clipped text is
        // whole "word" repetitions.
        #expect(!lines[1].contains("wor…"))
    }

    @Test func promptLinesIncludeBehaviorLabels() {
        // The rerank model sees behaviors as plain labels even when the
        // summary is a placeholder — that's all it has to match phrases
        // like came up close and paused.
        let pool = candidates([event(tag: "touched",
                                     behaviors: "walkedBy inspected")])
        let lines = EventNLSearcher.promptLines(for: pool)
        #expect(lines[0].contains("walked by, inspected"))
    }

    @Test func placeholderSummariesNeverReachThePrompt() {
        // Empty summaries are placeholders; the candidate line carries the
        // metadata only.
        let pool = candidates([event(summary: "", tag: "touched")])
        #expect(pool[0].summary.isEmpty)
        let lines = EventNLSearcher.promptLines(for: pool)
        #expect(lines[0].contains("(no summary)"))
    }

    @Test func clipKeepsShortTextAndTruncatesLongText() {
        #expect(EventNLSearcher.clip("short", to: 150) == "short")
        let clipped = EventNLSearcher.clip("aaa bbb ccc ddd", to: 11)
        #expect(clipped == "aaa bbb…")
    }

    // MARK: - Anchoring

    @Test func anchoredPrependsConfirmedMatchesTheModelDropped() {
        // The rerank model skipped the one event whose behaviors confirm
        // the plan tag (observed on-device) — anchoring must restore it
        // ahead of the model's picks.
        let pacer = event(behaviors: "walkedBy paced")
        let stander = event(summary: "A person stood still.")
        let pool = candidates([pacer, stander])
        var plan = EventNLSearcher.Plan()
        plan.tags = ["paced"]
        let result = EventNLSearcher.anchored([pool[1].id],
                                              shortlist: pool, plan: plan)
        #expect(result == [pool[0].id, pool[1].id])
    }

    @Test func anchoredNeverDuplicatesRankedAnchors() {
        // An event the model DID rank and that also anchors appears once,
        // in the anchor slot.
        let approacher = event(tag: "approached", behaviors: "approached")
        let other = event(summary: "A vehicle passed.")
        let pool = candidates([approacher, other])
        var plan = EventNLSearcher.Plan()
        plan.tags = ["approached"]
        let result = EventNLSearcher.anchored([pool[1].id, pool[0].id],
                                              shortlist: pool, plan: plan)
        #expect(result == [pool[0].id, pool[1].id])
    }

    @Test func anchoredLeavesTaglessPlansAlone() {
        // No plan tags → no anchors → the model's order passes through.
        let pool = candidates([event(), event(behaviors: "paced")])
        let ranked = [pool[0].id]
        let result = EventNLSearcher.anchored(ranked,
                                              shortlist: pool,
                                              plan: EventNLSearcher.Plan())
        #expect(result == ranked)
    }

    // MARK: - Index mapping

    @Test func mapIndicesDropsJunkAndPreservesOrder() {
        let pool = candidates([event(), event(), event()])
        let ids = EventNLSearcher.mapIndices([5, 1, 1, -1, 0, 99], candidates: pool)
        #expect(ids == [pool[1].id, pool[0].id])
        #expect(EventNLSearcher.mapIndices([], candidates: pool).isEmpty)
    }

    // MARK: - Candidate snapshot

    @Test func makeCandidatesMirrorsSearchFields() {
        let source = event(summary: "A person approached the car.",
                           tag: "approached", plateText: "8SNY185",
                           behaviors: "approached inspected")
        source.customName = "Parking lot visitor"
        let snapshot = candidates([source], query: "austin")[0]
        #expect(snapshot.behaviors == ["approached", "inspected"])
        #expect(snapshot.haystack.contains("austin"))
        #expect(snapshot.haystack.contains("a person approached the car."))
        #expect(snapshot.haystack.contains("parking lot visitor"))
        #expect(snapshot.matchesRawQuery)
        #expect(snapshot.camera == "Front")
    }
}
