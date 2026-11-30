//
//  EventChips.swift
//  Argus
//
//  Small pill-shaped badges used by EventRow, EventDetailView, and the map.
//  Search keywords: UI:chip, COLOR:chip, TEXT:chip
//

import SwiftUI

// MARK: - Chip flow layout

/// Lays chips out side by side, wrapping onto a new line whenever the next
/// chip wouldn't fit — labels never truncate. Rows are leading-aligned.
struct ChipFlowLayout: Layout {
    /// LAYOUT: gap between chips, both horizontally and between rows.
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = computeRows(maxWidth: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height }
            + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in computeRows(maxWidth: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(
                    // Center each chip vertically within its row.
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                    anchor: .topLeading,
                    proposal: .unspecified
                )
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let neededWidth = current.width
                + (current.indices.isEmpty ? 0 : spacing)
                + size.width
            if !current.indices.isEmpty && neededWidth > maxWidth {
                rows.append(current)
                current = Row()
            }
            current.width += (current.indices.isEmpty ? 0 : spacing) + size.width
            current.indices.append(index)
            current.height = max(current.height, size.height)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}

// MARK: - Zone chip

/// Pill chip showing a matching geofence name (e.g. "Home"). Tint and SF
/// Symbol default to green / no-icon but can be overridden per-zone by the
/// caller after looking up the matching Geofence via GeofenceStyle.
struct ZoneChip: View {
    let zone: String
    /// Per-zone color override (defaults to green when nil).
    var tint: Color? = nil
    /// Per-zone SF Symbol shown before the name (omitted when nil).
    var symbol: String? = nil

    var body: some View {
        let effectiveTint = tint ?? .green
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.caption2)
            }
            Text(zone)
                .font(.caption2.bold())
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(effectiveTint)
        .liquidGlassChip(tint: effectiveTint)
    }
}

// MARK: - Tag chip

/// Behavior tag chip — color & label depend on the event's tag string.
/// COLOR: edit the switch below to change tag colors site-wide.
struct TagChip: View {
    let tag: String
    var body: some View {
        // TEXT: label per tag — keep in sync with EventTag.label if both used
        let (label, color): (String, Color) = {
            switch tag {
            case "touched":    return ("Touched", .red)
            case "lingered":   return ("Lingered", .orange)
            case "approached": return ("Approached", .yellow)
            case "passing":    return ("Passing", .blue)
            case "vehicle":    return ("Vehicle", .purple)
            case "noise":      return ("Noise", .gray)
            default:           return (tag.capitalized, .secondary)
            }
        }()
        Text(label)
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .liquidGlassChip(tint: color)
    }
}

// MARK: - Behavior chip

/// Tier 2 movement-pattern chip (EventBehavior raw value). Colors sit
/// deliberately outside the tag palette (red/orange/yellow/blue/purple/gray)
/// and the zone green / incomplete pink, so a behavior never reads as a tag.
/// TEXT: keep labels in sync with EventBehavior.label.
struct BehaviorChip: View {
    let behavior: String
    var body: some View {
        let (label, color, symbol): (String, Color, String) = {
            switch behavior {
            case "walkedBy":   return ("Walked by", .mint, "figure.walk")
            case "approached": return ("Approached", .cyan, "figure.walk.arrival")
            case "inspected":  return ("Inspected", .indigo, "eye")
            case "paced":      return ("Paced", .teal, "arrow.left.arrow.right")
            case "returned":   return ("Returned", .brown, "arrow.uturn.backward")
            default:           return (behavior.capitalized, .secondary, "figure.walk")
            }
        }()
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.caption2)
            Text(label)
                .font(.caption2.bold())
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(color)
        .liquidGlassChip(tint: color)
    }
}

// MARK: - Incomplete chip

/// Shown on events whose import never finished analyzing (app quit mid-scan,
/// or no clip covering the event was imported). Settings offers re-run and
/// remove actions for these.
struct IncompleteChip: View {
    var body: some View {
        // TEXT: incomplete-import chip
        // COLOR: pink, deliberately NOT orange — the "Lingered" tag chip and
        // map marker are orange, and a status chip must not read as a
        // behavior tag when both sit on the same row.
        Text("Incomplete")
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(.pink)
            .liquidGlassChip(tint: .pink)
            .help("This event's footage couldn't be analyzed. Argus retries on its own when the footage is reachable, or you can remove incomplete imports in Settings.")
    }
}

// MARK: - Score badge

/// Interestingness badge. Shows a plain-language activity level instead of
/// the raw 0–100 number — "62" meant nothing to users.
/// COLOR: red = high, orange = moderate, yellow = low. TUNING below.
struct ScoreBadge: View {
    let score: Double
    var body: some View {
        let pct = max(0, min(1, score))
        // TUNING: threshold breakpoints — keep in sync with label(for:)
        let color: Color = pct > 0.66 ? .red : (pct > 0.33 ? .orange : .yellow)
        Text(ScoreBadge.label(for: score))
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .liquidGlassChip(tint: color)
            .help("Activity level estimated from the clip scan (proximity, time on screen, movement)")
    }

    /// Shared wording so the map popover and any other score readout say the
    /// same thing as the chip.
    static func label(for score: Double) -> String {
        let pct = max(0, min(1, score))
        // TUNING: threshold breakpoints for the activity wording
        if pct > 0.66 { return "High activity" }
        if pct > 0.33 { return "Moderate activity" }
        return "Low activity"
    }
}
