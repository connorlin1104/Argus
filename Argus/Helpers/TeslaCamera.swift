//
//  TeslaCamera.swift
//  Argus
//
//  Camera ID normalization and lens metadata for Tesla's four exterior cameras.
//  Supports both the legacy numeric IDs (0/3/4/5) and the modern string names
//  emitted by current firmware (front / left_repeater / right_repeater / back).
//

import Foundation
import CoreGraphics
import AVFoundation

// MARK: - Camera registry

enum TeslaCamera {

    /// Canonical camera ID used everywhere in the UI.
    /// TEXT: maps raw Tesla strings → the lowercased keys we use internally.
    static func canonical(_ raw: String) -> String {
        switch raw.lowercased() {
        case "0", "front":                      return "front"
        case "3", "left", "left_repeater":      return "left_repeater"
        case "4", "right", "right_repeater":    return "right_repeater"
        case "5", "back", "rear":               return "back"
        default:                                 return raw.lowercased()
        }
    }

    /// Approximate vertical FOV in degrees, used for monocular distance estimates.
    /// TUNING: adjust these if you want distance numbers to lean closer/further.
    static func verticalFOVDegrees(for cameraID: String) -> Double {
        switch canonical(cameraID) {
        case "front": return 50.0
        case "left_repeater", "right_repeater": return 75.0
        case "back": return 75.0
        default: return 60.0
        }
    }

    /// Friendly name. Returns "" if the camera ID is not one we recognize,
    /// so callers can omit the field rather than show a meaningless raw ID.
    /// TEXT: change these strings to relabel cameras everywhere in the UI.
    static func displayName(for cameraID: String) -> String {
        switch canonical(cameraID) {
        case "front":          return "Front"
        case "left_repeater":  return "Left"
        case "right_repeater": return "Right"
        case "back":           return "Rear"
        default:               return ""
        }
    }

    // MARK: - Own-car contact zone (tier 5B "Touched" rework)

    /// Normalized region of a camera's frame (Vision convention: origin
    /// lower-left, [0,1]) occupied by *our own* car's body, plus a small
    /// approach buffer. A person standing at our car has their feet inside
    /// this region; a person merely close to the lens next to a *neighboring*
    /// parked car does not. This is the discriminator the old `d < 1.5 m` tag
    /// rule lacked — distance is distance-from-camera, so it fired on anyone
    /// close, regardless of whether they were near *us*.
    ///
    /// In each exterior camera our car's body sits low in the frame (the hood
    /// in front, the trunk/bumper in back, the flank in the repeaters), so the
    /// zones are center-weighted bottom bands. Returns nil for cameras we don't
    /// recognize, so an unknown camera never claims a touch.
    ///
    /// TUNING: conservative placeholders — biased toward MISSING a touch rather
    /// than false-firing (an over-eager "Touched" claim is the worse error).
    /// Measure these against real footage per camera and widen/raise a band if
    /// genuine touches are being missed. Coordinates are fractions of the frame:
    /// `y: 0` is the bottom edge, `height` reaches up from there; `x: 0.15,
    /// width: 0.70` keeps the center 70% and drops the far-left/right edges
    /// where an adjacent car's visitor would stand.
    static func ownCarContactZone(for cameraID: String) -> CGRect? {
        switch canonical(cameraID) {
        case "front":
            // Hood fills the bottom-center; someone at the front bumper.
            return CGRect(x: 0.15, y: 0.0, width: 0.70, height: 0.30)
        case "back":
            // Trunk / rear bumper fills the bottom-center.
            return CGRect(x: 0.15, y: 0.0, width: 0.70, height: 0.30)
        case "left_repeater", "right_repeater":
            // The repeater looks back along our flank; our body runs low across
            // the frame, so the band is a touch wider and lower.
            return CGRect(x: 0.10, y: 0.0, width: 0.80, height: 0.28)
        default:
            return nil
        }
    }

    /// Whether a human bounding box reaches our car's contact zone. Tests the
    /// bbox's bottom-center — the person's feet / nearest ground contact —
    /// because that is what lands on our car's body when they're adjacent to
    /// it; a tall person leaning over the hood still has feet in the zone.
    /// `bbox` is normalized, Vision lower-left origin. Returns false for any
    /// camera without a known zone.
    static func bboxReachesOwnCar(_ bbox: CGRect, cameraID: String) -> Bool {
        guard let zone = ownCarContactZone(for: cameraID) else { return false }
        let foot = CGPoint(x: bbox.midX, y: bbox.minY)
        return zone.contains(foot)
    }
}

// MARK: - Footage aspect ratio

/// Reads the true width:height ratio of a clip from its video track.
/// Tesla footage size varies by camera hardware — HW3 records 1280×960 (4:3)
/// while HW4 records 1448×938 / 2896×1876 (~3:2) — so player surfaces must
/// measure each clip instead of assuming one ratio.
enum VideoAspect {

    /// Used while the real ratio is still loading, or if the track can't be
    /// read. 4:3 matches the older (HW3) footage.
    static let fallbackRatio: CGFloat = 4.0 / 3.0

    /// Width / height of the first video track, corrected for the track's
    /// preferred transform. Returns nil if the file has no readable video track.
    static func ratio(of url: URL) async -> CGFloat? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform)
        else { return nil }
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        let width = abs(rect.width)
        let height = abs(rect.height)
        guard width > 0, height > 0 else { return nil }
        return width / height
    }
}

// MARK: - Distance estimation

/// Pinhole-model distance estimate using a known real-world object height.
/// - bboxHeightNormalized: object's bbox height in [0,1] of the frame
/// - vfovDegrees: camera vertical field of view
/// - realHeightMeters: assumed real-world height (e.g. 1.7 m for an adult)
func estimateDistanceMeters(bboxHeightNormalized: CGFloat,
                            vfovDegrees: Double,
                            realHeightMeters: Double) -> Double? {
    guard bboxHeightNormalized > 0 else { return nil }
    let vfovRad = vfovDegrees * .pi / 180.0
    let denom = 2.0 * tan(vfovRad / 2.0) * Double(bboxHeightNormalized)
    guard denom > 0 else { return nil }
    return realHeightMeters / denom
}
