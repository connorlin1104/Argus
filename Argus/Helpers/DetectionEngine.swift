//
//  DetectionEngine.swift
//  Argus
//
//  The actual per-frame Vision pipeline. Lives outside the Observable
//  VideoAnalyzer so the heavy work runs `nonisolated` off the main actor.
//

import Foundation
import AVFoundation
import Vision
import CoreGraphics

// MARK: - Frame walker

/// Everything one clip scan produces: the per-frame detections plus
/// human-readable phrases for notable things Vision classified in frames
/// where a person was also on screen ("a backpack", "a box or package").
struct ClipScanResult: Sendable {
    let detections: [Detection]
    let humanContext: [String]
    /// True when the decode didn't run to completion — the reader failed
    /// mid-clip (e.g. iOS tore down the decode session on screen lock) or
    /// couldn't be created at all. Detections may be partial; callers must
    /// not persist them as a finished scan.
    let decodeInterrupted: Bool

    init(detections: [Detection], humanContext: [String], decodeInterrupted: Bool = false) {
        self.detections = detections
        self.humanContext = humanContext
        self.decodeInterrupted = decodeInterrupted
    }
}

enum DetectionEngine {

    /// Longest frame edge the decoder outputs for Vision. HW3 clips
    /// (1280×960) pass through untouched; HW4 front clips (2896×1876) decode
    /// at half size. Human rects use normalized bboxes so distance estimates
    /// are unaffected; plates that only resolve above this size were already
    /// unreadable in the sampled frames.
    private static let maxDecodeDimension: CGFloat = 1920

    /// 5E-3 throughput profiling: logs a one-line per-clip breakdown (decode
    /// vs Vision vs the OCR surcharge) so a real library scan shows where the
    /// ~12 s/clip actually goes before we optimize anything. Console only,
    /// invisible to users, a handful of clock reads per frame. Flip to false
    /// to silence the log.
    private static let isProfilingEnabled = true

    /// Walks a video, runs Vision requests every 5th frame, and returns
    /// every detection it finds (humans, vehicles, license plates) plus
    /// the carried-object / companion context seen alongside people.
    static func runDetections(url: URL, vfovDegrees: Double) async -> ClipScanResult {
        let asset = AVURLAsset(url: url)
        // Setup failures count as interruptions, not empty clips: track
        // loading and reader creation both fail while the device is locked
        // (protected data unavailable), and writing an empty "completed"
        // scan here is exactly the silent-partial-scan bug.
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
            return ClipScanResult(detections: [], humanContext: [], decodeInterrupted: true)
        }
        guard let reader = try? AVAssetReader(asset: asset) else {
            return ClipScanResult(detections: [], humanContext: [], decodeInterrupted: true)
        }
        // Decode capped at maxDecodeDimension — full-size 32BGRA frames from
        // HW4 cameras are ~21 MB each and were a big slice of the scan's
        // memory footprint on iPhones.
        var outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        if let naturalSize = try? await track.load(.naturalSize) {
            let longSide = max(naturalSize.width, naturalSize.height)
            if longSide > maxDecodeDimension {
                let scale = maxDecodeDimension / longSide
                outputSettings[kCVPixelBufferWidthKey as String] = Int(naturalSize.width * scale)
                outputSettings[kCVPixelBufferHeightKey as String] = Int(naturalSize.height * scale)
            }
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        reader.add(output)
        reader.startReading()

        var detections: [Detection] = []
        var contextCounts: [String: Int] = [:]
        var frameCount = 0
        var sampledCount = 0
        // 5E-3 per-stage wall-clock. `decodeSeconds` is paid on every frame
        // (copyNextSampleBuffer decodes all of them even though we sample 1 in
        // 5); Vision is split into frames that run OCR vs not, so the OCR
        // surcharge falls out as the per-frame delta between the two buckets.
        var decodeSeconds = 0.0
        var visionSecondsText = 0.0, visionFramesText = 0
        var visionSecondsNoText = 0.0, visionFramesNoText = 0
        // TUNING: any of these labels reported by Vision counts as a vehicle.
        let vehicleLabels: Set<String> = [
            "car", "truck", "automobile", "vehicle", "van", "suv",
            "pickup", "motorcycle", "bus", "minivan", "sedan", "convertible"
        ]

        // Each iteration runs inside its own autoreleasepool. Sample buffers
        // and Vision's per-frame intermediates are autoreleased, and this
        // loop has no await for the runtime to drain at — without the pool
        // they piled up for the whole clip (gigabytes), which iOS answered
        // by killing the app a few clips into a batch scan.
        let loopStart = CFAbsoluteTimeGetCurrent()
        while true {
            // Cancel button: stop decoding now. Reported as interrupted so
            // the partial result is never saved as a finished scan.
            if Task.isCancelled {
                reader.cancelReading()
                return ClipScanResult(detections: [], humanContext: [], decodeInterrupted: true)
            }
            let finished = autoreleasepool { () -> Bool in
                let decodeStart = CFAbsoluteTimeGetCurrent()
                let sample = output.copyNextSampleBuffer()
                decodeSeconds += CFAbsoluteTimeGetCurrent() - decodeStart
                guard let sample else { return true }
                // TUNING: change "% 5" to scan more or fewer frames.
                if frameCount % 5 == 0, let pixelBuffer = CMSampleBufferGetImageBuffer(sample) {
                    let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                    let timestampMs = Int(pts * 1000)

                    // TUNING: accurate text recognition dominates scan time,
                    // and a readable plate stays on screen for seconds — OCR
                    // at most every 3rd sampled frame (~every 15th frame).
                    // analyzeFrame further skips it when no vehicle is on
                    // screen (5E-3), so this is a ceiling, not a guarantee.
                    let includeText = sampledCount % 3 == 0
                    let visionStart = CFAbsoluteTimeGetCurrent()
                    let frame = analyzeFrame(
                        pixelBuffer: pixelBuffer,
                        timestampMs: timestampMs,
                        vfovDegrees: vfovDegrees,
                        vehicleLabels: vehicleLabels,
                        includeText: includeText
                    )
                    let visionDelta = CFAbsoluteTimeGetCurrent() - visionStart
                    if frame.ranTextRecognition { visionSecondsText += visionDelta; visionFramesText += 1 }
                    else { visionSecondsNoText += visionDelta; visionFramesNoText += 1 }
                    detections.append(contentsOf: frame.detections)
                    for phrase in frame.contextPhrases {
                        contextCounts[phrase, default: 0] += 1
                    }
                    sampledCount += 1
                }
                frameCount += 1
                return false
            }
            if finished { break }
        }

        // copyNextSampleBuffer returns nil for end-of-file AND for a failed
        // reader — locking the phone mid-scan tears down the decode session
        // and the loop above exits early with partial detections. Only a
        // .completed reader means the whole clip was actually scanned.
        guard reader.status == .completed else {
            return ClipScanResult(
                detections: detections,
                humanContext: [],
                decodeInterrupted: true
            )
        }

        // Noise gate: a phrase must show up in at least 2 sampled frames.
        // TUNING: raise the floor or the cap if summaries mention clutter.
        let context = contextCounts
            .filter { $0.value >= 2 }
            .sorted { $0.value > $1.value }
            .prefix(4)
            .map(\.key)
        if isProfilingEnabled {
            logScanProfile(name: url.lastPathComponent,
                           total: CFAbsoluteTimeGetCurrent() - loopStart,
                           decode: decodeSeconds,
                           visionText: visionSecondsText, framesText: visionFramesText,
                           visionNoText: visionSecondsNoText, framesNoText: visionFramesNoText,
                           frames: frameCount, sampled: sampledCount)
        }
        return ClipScanResult(detections: detections, humanContext: Array(context))
    }

    /// One greppable line per scanned clip (prefix `SCAN-PROFILE`). `base` is
    /// the human-rectangles + classify cost on frames where OCR didn't run;
    /// `+ocr` is the same two plus text recognition (measured ~300 ms vs
    /// ~22 ms per frame) — since the 5E-3 gate, the `+ocr` count also shows
    /// how often the vehicle gate actually let OCR through.
    private static func logScanProfile(name: String, total: Double, decode: Double,
                                       visionText: Double, framesText: Int,
                                       visionNoText: Double, framesNoText: Int,
                                       frames: Int, sampled: Int) {
        func perFrame(_ seconds: Double, _ count: Int) -> String {
            count > 0 ? String(format: "%.1fms/f", seconds / Double(count) * 1000) : "–"
        }
        print(String(format:
            "SCAN-PROFILE %@: total %.1fs | decode %.1fs | vision %.1fs " +
            "[base %d f=%.1fs %@, +ocr %d f=%.1fs %@] | frames %d sampled %d",
            name, total, decode, visionText + visionNoText,
            framesNoText, visionNoText, perFrame(visionNoText, framesNoText),
            framesText, visionText, perFrame(visionText, framesText),
            frames, sampled))
    }

    // MARK: - Human context labels

    /// Vision classification tokens worth surfacing when a person is on
    /// screen, mapped to the phrase the AI summary should use. Identifiers
    /// are matched token-wise (split on "_"), so "box" can't match "boxer".
    /// TUNING: extend this map to surface more carried items / companions.
    private static let humanContextPhrases: [String: String] = [
        "backpack": "a backpack",
        "handbag": "a bag", "purse": "a bag", "bag": "a bag",
        "suitcase": "luggage", "luggage": "luggage", "briefcase": "a briefcase",
        "box": "a box or package", "package": "a box or package", "parcel": "a box or package", "carton": "a box or package",
        "phone": "a phone", "smartphone": "a phone", "cellphone": "a phone", "telephone": "a phone",
        "umbrella": "an umbrella",
        "bicycle": "a bicycle", "bike": "a bicycle",
        "skateboard": "a skateboard", "scooter": "a scooter",
        "stroller": "a stroller",
        "dog": "a dog", "cat": "a cat",
        "helmet": "a helmet", "hat": "a hat", "hood": "a hood",
        "flashlight": "a flashlight",
        "ladder": "a ladder", "toolbox": "tools", "tool": "tools",
        "camera": "a camera",
        "guitar": "an instrument case",
    ]

    // MARK: - Single frame

    private static func analyzeFrame(pixelBuffer: CVPixelBuffer,
                                     timestampMs: Int,
                                     vfovDegrees: Double,
                                     vehicleLabels: Set<String>,
                                     includeText: Bool) -> (detections: [Detection], contextPhrases: [String], ranTextRecognition: Bool) {
        let humanRequest = VNDetectHumanRectanglesRequest()
        let classifyRequest = VNClassifyImageRequest()

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer)
        try? handler.perform([humanRequest, classifyRequest])

        // 5E-3: accurate OCR costs ~15× the rest of the frame put together
        // (~300 ms vs ~22 ms measured), so it only runs when the classifier
        // actually sees a vehicle — a plate can't be on screen without one.
        // Driving footage still OCRs at the normal cadence; an empty street
        // in sentry footage skips the surcharge entirely.
        // TUNING: 0.2 floor — deliberately below the 0.3 vehicle-detection
        // floor so a weakly classified car still gets its plate read.
        let vehicleMightBeOnScreen = classifyRequest.results?.contains {
            vehicleLabels.contains($0.identifier.lowercased()) && $0.confidence > 0.2
        } ?? false
        let textRequest = VNRecognizeTextRequest()
        textRequest.recognitionLevel = .accurate
        textRequest.usesLanguageCorrection = false
        let ranText = includeText && vehicleMightBeOnScreen
        if ranText { try? handler.perform([textRequest]) }

        var detections: [Detection] = []

        if let humans = humanRequest.results {
            for obs in humans {
                let bbox = obs.boundingBox
                let distance = estimateDistanceMeters(
                    bboxHeightNormalized: bbox.height,
                    vfovDegrees: vfovDegrees,
                    // TUNING: 1.7 m adult average — change to bias distance estimates.
                    realHeightMeters: 1.7
                )
                detections.append(Detection(
                    kind: .human,
                    timestampMs: timestampMs,
                    bbox: bbox,
                    confidence: obs.confidence,
                    estimatedDistanceMeters: distance,
                    licensePlateText: nil
                ))
            }
        }

        if let texts = textRequest.results {
            for obs in texts {
                guard let candidate = obs.topCandidates(1).first else { continue }
                let raw = candidate.string
                guard isLicensePlateLike(raw) else { continue }
                detections.append(Detection(
                    kind: .licensePlate,
                    timestampMs: timestampMs,
                    bbox: obs.boundingBox,
                    confidence: candidate.confidence,
                    estimatedDistanceMeters: nil,
                    licensePlateText: raw
                ))
            }
        }

        var contextPhrases: [String] = []
        if let classes = classifyRequest.results {
            let topVehicle = classes
                // TUNING: 0.3 confidence floor for "this frame contains a vehicle".
                .filter { vehicleLabels.contains($0.identifier.lowercased()) && $0.confidence > 0.3 }
                .max(by: { $0.confidence < $1.confidence })
            if let v = topVehicle {
                detections.append(Detection(
                    kind: .vehicle,
                    timestampMs: timestampMs,
                    bbox: CGRect(x: 0, y: 0, width: 1, height: 1),
                    confidence: v.confidence,
                    estimatedDistanceMeters: nil,
                    licensePlateText: nil
                ))
            }

            // Carried items / companions — only meaningful when a person is
            // actually in the frame, so the summary can say "carrying a box"
            // instead of narrating random street objects.
            let humanOnScreen = !(humanRequest.results?.isEmpty ?? true)
            if humanOnScreen {
                for obs in classes where obs.confidence > 0.25 {
                    let tokens = obs.identifier.lowercased()
                        .split(whereSeparator: { $0 == "_" || $0 == " " })
                    for token in tokens {
                        if let phrase = humanContextPhrases[String(token)],
                           !contextPhrases.contains(phrase) {
                            contextPhrases.append(phrase)
                        }
                    }
                }
            }
        }

        return (detections, contextPhrases, ranText)
    }

    // MARK: - License plate filter

    /// Heuristic: license-plate-like strings are 4-8 chars, uppercase alphanumeric,
    /// and contain at least one digit and one letter — minus the uppercase
    /// letter+digit text a dashcam constantly reads that is NOT a plate
    /// (route signs, exit numbers, car model badges).
    static func isLicensePlateLike(_ raw: String) -> Bool {
        let stripped = raw.replacingOccurrences(of: " ", with: "")
                          .replacingOccurrences(of: "-", with: "")
        guard (4...8).contains(stripped.count) else { return false }
        let upper = stripped.uppercased()
        guard upper == stripped else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        guard stripped.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        let hasDigit = stripped.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) })
        let hasLetter = stripped.unicodeScalars.contains(where: { CharacterSet.uppercaseLetters.contains($0) })
        guard hasDigit && hasLetter else { return false }
        return !isRoadSignOrBadge(stripped)
    }

    /// Common non-plate strings that pass the shape check above.
    /// TUNING: extend these prefixes/patterns if a recurring sign or badge
    /// keeps showing up as a phantom plate.
    private static func isRoadSignOrBadge(_ text: String) -> Bool {
        // Route / lane / exit signage: a signage word followed by digits
        // ("US101", "EXIT12", "HOV2", "HWY99", "RT66", "SR520").
        let signPrefixes = ["US", "SR", "RT", "RTE", "HWY", "EXIT", "HOV", "MPH", "SPEED", "LANE", "MILE"]
        for prefix in signPrefixes where text.hasPrefix(prefix) {
            if text.dropFirst(prefix.count).allSatisfy(\.isNumber) { return true }
        }
        // Car model badges: "MODEL3", "MODELY" style.
        if text.hasPrefix("MODEL") { return true }
        // Single letter + digits ("F150", "E350", "X5M" trims to X5, "I8").
        // Badge shape on trucks and German sedans; real US plates virtually
        // never have a 1-letter prefix with nothing after the digits.
        if text.first!.isLetter, text.dropFirst().allSatisfy(\.isNumber) { return true }
        return false
    }
}
