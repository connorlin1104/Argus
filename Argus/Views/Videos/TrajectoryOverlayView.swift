//
//  TrajectoryOverlayView.swift
//  Argus
//
//  Draws detected-person movement paths over one camera tile. Must be laid
//  over a view that exactly matches the video rect (the tile's aspect-fit
//  PlayerLayerView), so normalized points map straight onto its size.
//  Search keywords: UI:trajectory-overlay, COLOR:trajectory
//

import SwiftUI

struct TrajectoryOverlayView: View {
    let tracks: [TrajectoryPath.Track]
    /// Playback position in this camera's own clip time.
    let nowMs: Int
    var trailMs: Int = TrajectoryPath.defaultTrailMs

    // COLOR: path stroke — matches the red human ticks on the scrubber.
    private let pathColor = Color.red

    var body: some View {
        Canvas { context, size in
            let visible = TrajectoryPath.visible(tracks, atMs: nowMs, trailMs: trailMs)
            for track in visible {
                let pts = track.points
                // Segments fade with age so direction of travel reads at a
                // glance: old end faint, newest end solid.
                for i in pts.indices.dropFirst() {
                    let a = pts[i - 1], b = pts[i]
                    let age = Double(nowMs - b.timestampMs) / Double(max(trailMs, 1))
                    let opacity = max(0.15, 1 - age)
                    var path = Path()
                    path.move(to: point(a, in: size))
                    path.addLine(to: point(b, in: size))
                    context.stroke(path,
                                   with: .color(pathColor.opacity(opacity)),
                                   style: StrokeStyle(lineWidth: lineWidth(size),
                                                      lineCap: .round))
                }
                guard let head = pts.last,
                      TrajectoryPath.hasLiveHead(track, atMs: nowMs) else { continue }
                // UI: ring at the person's feet, sized loosely to their bbox.
                let center = point(head, in: size)
                let r = max(4, min(18, head.height * size.height * 0.12))
                let ring = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r,
                                                  width: r * 2, height: r * 2))
                context.fill(ring, with: .color(pathColor.opacity(0.25)))
                context.stroke(ring, with: .color(pathColor), lineWidth: 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func point(_ p: TrajectoryPath.Point, in size: CGSize) -> CGPoint {
        CGPoint(x: p.x * size.width, y: p.y * size.height)
    }

    /// LAYOUT: thinner strokes on small grid tiles, bolder when focused.
    private func lineWidth(_ size: CGSize) -> CGFloat {
        max(1.5, min(4, size.width / 220))
    }
}
