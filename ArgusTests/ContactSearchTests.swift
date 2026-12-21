//
//  ContactSearchTests.swift
//  ArgusTests
//
//  Tier 5B-5: a confirmed car contact (the "touched" tag, 5B-2's perimeter
//  crossing) must be findable by collision-family queries — "collision",
//  "someone hit the car" — even though the AI summary is forbidden from ever
//  saying "touch" or "contact". Recall comes from a fact-derived alias folded
//  into the search haystack plus a contact→touched tag translation, both
//  exercised here without invoking the model.
//

import Foundation
import Testing
@testable import Argus

@MainActor
struct ContactSearchTests {

    private func event(tag: String, summary: String = "", plateText: String = "") -> Event {
        let e = Event(source: "Tesla", camera: "front", city: "Austin",
                      estLatitude: "30.0", estLongitude: "-97.0",
                      reason: "sentry_aware_object_detection",
                      timestamp: Date(timeIntervalSince1970: 1_700_000_000))
        e.tag = tag
        e.summary = summary
        e.plateText = plateText
        return e
    }

    // MARK: - Haystack fold

    @Test func contactAliasesFoldOnlyIntoTouchedEvents() {
        #expect(EventSearchMatcher.haystack(for: event(tag: "touched"))
            .contains(EventSearchMatcher.contactSearchAliases))
        #expect(!EventSearchMatcher.haystack(for: event(tag: "passing"))
            .contains(EventSearchMatcher.contactSearchAliases))
    }

    @Test func isCarContactTracksTheTouchedTag() {
        #expect(EventSearchMatcher.isCarContact(event(tag: "touched")))
        #expect(!EventSearchMatcher.isCarContact(event(tag: "approached")))
    }

    // MARK: - Literal matcher (AI-off path)

    @Test func collisionFamilyQueriesMatchContactEvents() {
        let hit = event(tag: "touched")
        for query in ["collision", "contact", "impact", "struck", "bumped", "scratched"] {
            #expect(EventSearchMatcher.matches(event: hit, query: query),
                    "\(query) should match a car-contact event")
        }
    }

    @Test func collisionQueriesDoNotMatchNonContactEvents() {
        // A passing car is not a contact — a collision search must not surface it.
        let passing = event(tag: "passing", summary: "A vehicle passed by.")
        #expect(!EventSearchMatcher.matches(event: passing, query: "collision"))
        #expect(!EventSearchMatcher.matches(event: passing, query: "impact"))
    }

    // MARK: - Tag translation

    @Test func contactSearchTagMapsToTouched() {
        #expect(EventNLSearcher.storedTag(forSearchTag: "contact")
                == EventTag.touched.rawValue)
        // Everything else passes through untouched.
        #expect(EventNLSearcher.storedTag(forSearchTag: "lingered") == "lingered")
        #expect(EventNLSearcher.storedTag(forSearchTag: "approached") == "approached")
    }

    // MARK: - Scoring + anchoring (AI-on deterministic path)

    @Test func contactPlanBoostsAndAnchorsContactEvents() {
        let hit = EventNLSearcher.makeCandidates(
            events: [event(tag: "touched")], query: "zzzqqq")[0]
        // What generatePlan produces for a collision query after translation:
        // the touched tag plus a "contact" term.
        var plan = EventNLSearcher.Plan(terms: ["contact"])
        plan.tags = [EventTag.touched.rawValue]
        // +1 haystack alias term hit, +2 tag bonus, no raw-query match.
        #expect(EventNLSearcher.score(hit, plan: plan) == 3)

        let ranked = EventNLSearcher.anchored([], shortlist: [hit], plan: plan)
        #expect(ranked == [hit.id])
    }

    @Test func contactPlanRanksContactAboveAPassingSighting() {
        let hit = event(tag: "touched")
        let passing = event(tag: "passing", summary: "A vehicle passed by.")
        let pool = EventNLSearcher.makeCandidates(events: [passing, hit], query: "zzzqqq")
        var plan = EventNLSearcher.Plan(terms: ["contact"])
        plan.tags = [EventTag.touched.rawValue]
        let ranked = EventNLSearcher.prefilter(pool, plan: plan)
        #expect(ranked.first?.id == pool[1].id)
    }
}
