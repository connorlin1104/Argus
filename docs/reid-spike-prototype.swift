// reid-spike-prototype.swift
//
// Standalone feasibility harness for appearance re-ID (ROADMAP Tier 2 #4).
// NOT part of the Xcode target. Run from Terminal on a Mac (macOS 15+):
//
//   1. Dump person crops from real clips (unzipped Tesla folders work as-is):
//        swift docs/reid-spike-prototype.swift dump  ~/ReID/clips  ~/ReID/crops
//
//   2. Sort crops by hand in Finder into one folder per person:
//        ~/ReID/labeled/personA/*.png, ~/ReID/labeled/personB/*.png, ...
//      Keep the generated filenames: they carry date + camera, which the
//      evaluator uses to split pairs into same-day / cross-day / same-camera.
//      Throw away junk crops (partial bodies, false detections).
//
//   3. Evaluate:
//        swift docs/reid-spike-prototype.swift eval  ~/ReID/labeled  [~/ReID/pairs.csv]
//
// Prints distance distributions per pair category, a threshold sweep, AUC,
// per-crop cost, and a go/no-go line against the criteria in reid-spike.md.
// Runs two variants: A = raw bbox crop, B = background masked out with
// VNGenerateForegroundInstanceMaskRequest (tests whether the shared driveway
// background is what's making crops look alike).

import Foundation
import AVFoundation
import Vision
import CoreImage
import CoreImage.CIFilterBuiltins

// MARK: - Tunables (mirror DetectionEngine where relevant)

let frameStride = 5            // DetectionEngine samples every 5th frame
let maxDecodeDimension: CGFloat = 1920
let minBBoxHeight: CGFloat = 0.15   // smaller people are too few pixels to print
let cropsPerTrack = 3          // keep the N largest sightings per track
let trackIoU: CGFloat = 0.3    // greedy IoU association between sampled frames
let trackMaxGapMs = 1000

let ciContext = CIContext()

// MARK: - Shared helpers

func featurePrint(for image: CGImage, variant: String) throws -> VNFeaturePrintObservation? {
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    if variant == "B-masked" {
        let maskReq = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([maskReq])
        guard let mask = maskReq.results?.first, !mask.allInstances.isEmpty else { return nil }
        let masked = try mask.generateMaskedImage(ofInstances: mask.allInstances,
                                                  from: handler,
                                                  croppedToInstancesExtent: false)
        // Composite over mid-gray so the background is a constant, not black.
        let fg = CIImage(cvPixelBuffer: masked)
        let gray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: fg.extent)
        guard let cg = ciContext.createCGImage(fg.composited(over: gray), from: fg.extent) else { return nil }
        return try featurePrint(for: cg, variant: "A-raw")
    }
    let req = VNGenerateImageFeaturePrintRequest()
    req.imageCropAndScaleOption = .scaleFit   // keep the tall person aspect ratio
    try handler.perform([req])
    return req.results?.first
}

func floats(_ obs: VNFeaturePrintObservation) -> [Float] {
    obs.data.withUnsafeBytes { raw in
        switch obs.elementType {
        case .float:  return Array(raw.bindMemory(to: Float.self))
        case .double: return raw.bindMemory(to: Double.self).map(Float.init)
        default:      return []
        }
    }
}

func l2(_ a: [Float], _ b: [Float]) -> Float {
    var s: Float = 0
    for i in 0..<min(a.count, b.count) { let d = a[i] - b[i]; s += d * d }
    return s.squareRoot()
}

func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    guard !i.isNull else { return 0 }
    let inter = i.width * i.height
    return inter / (a.width * a.height + b.width * b.height - inter)
}

// MARK: - dump: clips -> person crops

struct Sighting { let ms: Int; let bbox: CGRect; let crop: CGImage }
final class Track { var last: Sighting; var all: [Sighting]; init(_ s: Sighting) { last = s; all = [s] } }

func dump(clipsDir: URL, outDir: URL) async throws {
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let clips = FileManager.default.enumerator(at: clipsDir, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL }
        .filter { $0.pathExtension.lowercased() == "mp4" && !$0.path.contains("__MACOSX") } ?? []
    var written = 0
    for clip in clips.sorted(by: { $0.path < $1.path }) {
        let stem = clip.deletingPathExtension().lastPathComponent  // 2025-03-06_16-16-39-right_repeater
        let asset = AVURLAsset(url: clip)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { continue }
        let reader = try AVAssetReader(asset: asset)
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let size = try await track.load(.naturalSize)
        let longSide = max(size.width, size.height)
        if longSide > maxDecodeDimension {
            let s = maxDecodeDimension / longSide
            settings[kCVPixelBufferWidthKey as String] = Int(size.width * s)
            settings[kCVPixelBufferHeightKey as String] = Int(size.height * s)
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        reader.startReading()

        var tracks: [Track] = []
        var frame = 0
        while let sample = output.copyNextSampleBuffer() {
            defer { frame += 1 }
            guard frame % frameStride == 0, let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
            let ms = Int(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) * 1000)
            let req = VNDetectHumanRectanglesRequest()
            try? VNImageRequestHandler(cvPixelBuffer: pb).perform([req])
            let full = CIImage(cvPixelBuffer: pb)
            for obs in req.results ?? [] where obs.boundingBox.height >= minBBoxHeight {
                let b = obs.boundingBox
                // Vision and CIImage both use a lower-left origin.
                let px = CGRect(x: b.minX * full.extent.width, y: b.minY * full.extent.height,
                                width: b.width * full.extent.width, height: b.height * full.extent.height)
                    .insetBy(dx: -b.width * full.extent.width * 0.1, dy: -b.height * full.extent.height * 0.05)
                    .intersection(full.extent)
                guard let cg = ciContext.createCGImage(full.cropped(to: px), from: px) else { continue }
                let s = Sighting(ms: ms, bbox: b, crop: cg)
                if let t = tracks.filter({ ms - $0.last.ms <= trackMaxGapMs && iou($0.last.bbox, b) >= trackIoU })
                    .max(by: { iou($0.last.bbox, b) < iou($1.last.bbox, b) }) {
                    t.last = s; t.all.append(s)
                } else {
                    tracks.append(Track(s))
                }
            }
        }
        for (ti, t) in tracks.enumerated() where t.all.count >= 3 {
            for s in t.all.sorted(by: { $0.bbox.height > $1.bbox.height }).prefix(cropsPerTrack) {
                let url = outDir.appendingPathComponent("\(stem)_t\(ti)_\(s.ms).png")
                try ciContext.writePNGRepresentation(of: CIImage(cgImage: s.crop), to: url,
                                                     format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                written += 1
            }
        }
        print("\(stem): \(tracks.filter { $0.all.count >= 3 }.count) tracks")
    }
    print("Wrote \(written) crops to \(outDir.path). Sort them into one folder per person, then run eval.")
}

// MARK: - eval: labeled crops -> distances + verdict

struct Crop { let identity: String; let name: String; let date: String; let camera: String; let url: URL }

func parse(_ url: URL, identity: String) -> Crop {
    // 2025-03-06_16-16-39-right_repeater_t2_41200.png
    let name = url.deletingPathExtension().lastPathComponent
    let date = String(name.prefix(10))
    let afterTime = name.dropFirst(20)                    // "right_repeater_t2_41200"
    let camera = afterTime.components(separatedBy: "_t").first ?? ""
    return Crop(identity: identity, name: name, date: date, camera: camera, url: url)
}

func category(_ a: Crop, _ b: Crop) -> String {
    if a.identity == b.identity { return a.date == b.date ? "same-person/same-day" : "same-person/cross-day" }
    return a.camera == b.camera ? "diff-person/same-camera (hard)" : "diff-person/other"
}

func percentile(_ v: [Float], _ p: Double) -> Float {
    guard !v.isEmpty else { return .nan }
    let s = v.sorted(); return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

func auc(pos: [Float], neg: [Float]) -> Double {  // P(same-pair distance < diff-pair distance)
    guard !pos.isEmpty, !neg.isEmpty else { return .nan }
    var wins = 0.0
    for p in pos { for n in neg { wins += p < n ? 1 : (p == n ? 0.5 : 0) } }
    return wins / Double(pos.count * neg.count)
}

func eval(labeledDir: URL, csvOut: URL?) throws {
    let fm = FileManager.default
    var crops: [Crop] = []
    for dir in try fm.contentsOfDirectory(at: labeledDir, includingPropertiesForKeys: [.isDirectoryKey]) {
        guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
        for f in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        where ["png", "jpg", "jpeg"].contains(f.pathExtension.lowercased()) {
            crops.append(parse(f, identity: dir.lastPathComponent))
        }
    }
    print("\(crops.count) crops, \(Set(crops.map(\.identity)).count) identities\n")
    var csv = "a,b,category,variant,distance\n"

    for variant in ["A-raw", "B-masked"] {
        var prints: [(Crop, VNFeaturePrintObservation)] = []
        let t0 = Date()
        for c in crops {
            guard let src = CGImageSourceCreateWithURL(c.url as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let fp = try featurePrint(for: img, variant: variant) else { continue }
            prints.append((c, fp))
        }
        let msPerCrop = Date().timeIntervalSince(t0) * 1000 / Double(max(1, prints.count))
        guard let first = prints.first?.1 else { continue }
        print("=== Variant \(variant): \(prints.count) prints, \(first.elementCount) x \(first.elementType == .float ? "Float32" : "Float64"), ~\(String(format: "%.1f", msPerCrop)) ms/crop (incl. PNG decode)")

        var byCat: [String: [Float]] = [:]
        var maxL2Delta: Float = 0
        for i in 0..<prints.count { for j in (i + 1)..<prints.count {
            let (a, pa) = prints[i], (b, pb) = prints[j]
            // Skip pairs from the same track: trivially similar, not a re-ID test.
            // Track key = filename minus the trailing "_<ms>".
            if a.name.split(separator: "_").dropLast() == b.name.split(separator: "_").dropLast() { continue }
            var d: Float = 0
            try pa.computeDistance(&d, to: pb)
            maxL2Delta = max(maxL2Delta, abs(d - l2(floats(pa), floats(pb))))
            let cat = category(a, b)
            byCat[cat, default: []].append(d)
            csv += "\(a.name),\(b.name),\(cat),\(variant),\(d)\n"
        }}
        print("computeDistance vs own L2 max delta: \(maxL2Delta) (≈0 means raw Float16 storage + own L2 is safe)")
        for (cat, v) in byCat.sorted(by: { $0.key < $1.key }) {
            print(String(format: "  %-34@ n=%4d  p10=%.3f  median=%.3f  p90=%.3f",
                         cat as NSString, v.count, percentile(v, 0.1), percentile(v, 0.5), percentile(v, 0.9)))
        }

        let sameDay = byCat["same-person/same-day"] ?? []
        let crossDay = byCat["same-person/cross-day"] ?? []
        let hard = byCat["diff-person/same-camera (hard)"] ?? []
        let allNeg = hard + (byCat["diff-person/other"] ?? [])
        // Threshold = largest distance keeping hard-negative false matches <= 2%.
        let threshold = percentile(hard.isEmpty ? allNeg : hard, 0.02)
        func rate(_ v: [Float]) -> Double { v.isEmpty ? .nan : Double(v.filter { $0 < threshold }.count) / Double(v.count) }
        let a = auc(pos: sameDay, neg: allNeg)
        print(String(format: "  threshold@2%%FMR=%.3f  recall same-day=%.0f%%  cross-day=%.0f%%  AUC(same-day vs diff)=%.3f",
                     threshold, rate(sameDay) * 100, rate(crossDay) * 100, a))
        let verdict: String
        if a >= 0.90 && rate(sameDay) >= 0.60 { verdict = "GO (same-outfit, short-horizon matching is viable)" }
        else if a >= 0.80 { verdict = "MARGINAL (try more crops/track, masking, or a re-ID model)" }
        else { verdict = "NO-GO for generic feature prints" }
        print("  verdict: \(verdict)\n")
    }
    if let csvOut { try csv.write(to: csvOut, atomically: true, encoding: .utf8); print("Pairs written to \(csvOut.path)") }
}

// MARK: - Entry point

let args = CommandLine.arguments
switch (args.count > 1 ? args[1] : "") {
case "dump" where args.count >= 4:
    try await dump(clipsDir: URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath),
                   outDir: URL(fileURLWithPath: (args[3] as NSString).expandingTildeInPath))
case "eval" where args.count >= 3:
    try eval(labeledDir: URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath),
             csvOut: args.count >= 4 ? URL(fileURLWithPath: (args[3] as NSString).expandingTildeInPath) : nil)
default:
    print("usage:\n  swift reid-spike-prototype.swift dump <clipsDir> <cropsOutDir>\n  swift reid-spike-prototype.swift eval <labeledDir> [pairs.csv]")
}
