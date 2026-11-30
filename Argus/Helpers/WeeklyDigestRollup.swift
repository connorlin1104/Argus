//
//  WeeklyDigestRollup.swift
//  Argus
//
//  Optional prose rollup of a WeeklyDigest from the on-device model. Same
//  facts-only contract as EventSummarizer: the model restates verified
//  counts, never invents. Returns nil when the model is unavailable, slow,
//  or there's nothing to say — the digest view shows the counts either way.
//

import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

enum WeeklyDigestRollup {

    // TUNING: give up on the model after this long; counts still show.
    static let timeoutSeconds = 20.0

    static func generate(facts: [String]) async -> String? {
        guard !facts.isEmpty else { return nil }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else { return nil }
            let factsBlock = facts.map { "- \($0)" }.joined(separator: "\n")
            let text = await withTimeout(seconds: timeoutSeconds) { () -> String? in
                let session = LanguageModelSession(instructions: """
                You write a short weekly recap of Tesla Sentry Mode events for \
                the car's owner, from counts an automated detector produced.

                Rules:
                - Every claim must come from a listed fact. Never add events, \
                  people, intent, places, or plate characters that aren't listed.
                - Lead with the most notable thing (watchlist plates, then \
                  touched, then people coming close), then the overall volume.
                - Copy plate characters exactly as given.
                - Plain prose, 2 to 3 short sentences, no lists, no markdown.
                """)
                do {
                    let response = try await session.respond(
                        to: "Weekly facts:\n\(factsBlock)\n\nWrite the recap.",
                        options: GenerationOptions(sampling: .greedy))
                    return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                } catch {
                    return nil
                }
            } ?? nil
            return (text?.isEmpty ?? true) ? nil : text
        }
        #endif
        return nil
    }
}
