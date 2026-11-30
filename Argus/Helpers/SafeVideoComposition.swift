//
//  SafeVideoComposition.swift
//  Argus
//
//  Builds the video composition for a stitched asset, returning nil if
//  AVFoundation would reject it. Setting a bad composition on an AVPlayerItem
//  or AVAssetExportSession raises an Objective-C exception, which Swift can't
//  catch, so the app aborts. Per the SDK, that happens when renderSize,
//  renderScale, or frameDuration is zero or less. Phone videos stitched into
//  one composition (mixed orientations, variable frame rates) hit this:
//  opening one of those events crashed Argus on every try.
//  Search keywords: CRASH:videoComposition
//

import AVFoundation

enum SafeVideoComposition {

    /// A composition safe to assign, or nil to play without one.
    static func make(for asset: AVAsset) async -> AVVideoComposition? {
        guard let composition = try? await AVMutableVideoComposition
            .videoComposition(withPropertiesOf: asset) else { return nil }
        let size = composition.renderSize
        guard size.width.isFinite, size.height.isFinite,
              size.width >= 1, size.height >= 1 else {
            print("SafeVideoComposition: rejected renderSize \(size)")
            return nil
        }
        // A bad frame rate is repairable; 30 fps matches the footage.
        let frame = composition.frameDuration
        if !(frame.isValid && frame.isNumeric && frame > .zero) {
            composition.frameDuration = CMTime(value: 1, timescale: 30)
        }
        if !(composition.renderScale > 0) { composition.renderScale = 1 }
        if composition.sourceTrackIDForFrameTiming < 0 {
            composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        }
        return composition
    }
}
