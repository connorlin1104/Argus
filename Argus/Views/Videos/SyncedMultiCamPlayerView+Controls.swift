//
//  SyncedMultiCamPlayerView+Controls.swift
//  Argus
//
//  Transport bar (play/pause/scrubber/time), wall-clock badge,
//  invisible keyboard shortcut layer, and detection-marker rendering.
//  Search keywords: UI:transport, UI:scrubber, UI:wall-clock, BUTTON:play
//

import SwiftUI
import AVFoundation

extension SyncedMultiCamPlayerView {

    // MARK: - Wall clock badge

    /// UI: floating wall-clock badge that shows the real-world capture time
    /// (anchor date + current playback position).
    /// TEXT: change formatters here to relabel the badge.
    var wallClockBadge: some View {
        let now = anchor.addingTimeInterval(positionSeconds)
        let dateString = now.formatted(date: .abbreviated, time: .omitted)
        let timeStringValue = now.formatted(date: .omitted, time: .standard)
        return VStack(spacing: 0) {
            // FONT: monospaced HH:MM:SS, change size/weight here
            Text(timeStringValue)
                .font(.system(size: 26, weight: .semibold, design: .monospaced))
            Text(dateString)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // COLOR: thin material capsule background
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.2), lineWidth: 0.5)
        )
        .allowsHitTesting(false)
    }

    // MARK: - Transport bar

    /// UI: bottom transport bar with play/pause, scrubber, and time readout.
    /// Sharing lives in the event page's Share menu (top right).
    /// LAYOUT: padding + glass card defined at the end of the body block here.
    @ViewBuilder
    var controlBar: some View {
        HStack(spacing: 12) {
            // BUTTON: play/pause toggle
            Button {
                togglePlay()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.title2)
                    .frame(width: 28)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.space, modifiers: [])

            // UI: scrubber + marker overlay
            ZStack(alignment: .top) {
                Slider(
                    value: $positionSeconds,
                    in: 0...max(totalDuration, 0.1),
                    onEditingChanged: { editing in
                        isScrubbing = editing
                        if editing {
                            // PLAYBACK: snap each player to the current thumb
                            // position right away so the very first drag tick
                            // shows the right frame.
                            scrubSeekAll(to: positionSeconds)
                        } else {
                            // PLAYBACK: precise final seek + resume playback
                            // if we were playing before the drag started.
                            seekAll(to: positionSeconds)
                        }
                    }
                )
                // PLAYBACK: drive frame updates in real time while the user
                // drags. The slider's `onEditingChanged` only fires at the
                // start/end of the gesture; this onChange fires for every
                // intermediate value so the video tracks the thumb.
                .onChange(of: positionSeconds) { _, newValue in
                    if isScrubbing { scrubSeekAll(to: newValue) }
                }
                GeometryReader { geo in
                    ForEach(allMarkers, id: \.self) { marker in
                        let fraction = totalDuration > 0 ? marker.eventSeconds / totalDuration : 0
                        Rectangle()
                            // COLOR: tick color by kind; human ticks fade with
                            // distance (see markerColor severity).
                            .fill(markerColor(marker.kind, severity: marker.severity))
                            // LAYOUT: marker tick width/height
                            .frame(width: 2, height: 8)
                            .offset(x: CGFloat(fraction) * geo.size.width, y: -2)
                    }
                }
                .frame(height: 8)
                .allowsHitTesting(false)
            }

            // BUTTON: toggle detected-person movement paths on the tiles.
            Button {
                showTrajectoryPaths.toggle()
            } label: {
                Image(systemName: "figure.walk.motion")
                    .foregroundStyle(showTrajectoryPaths ? Color.red : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help(showTrajectoryPaths ? "Hide movement paths (P)" : "Show movement paths (P)")
            .accessibilityLabel(showTrajectoryPaths ? "Hide movement paths" : "Show movement paths")

            // TEXT: "current / total" time readout, e.g. "0:42 / 1:00"
            Text(timeString(positionSeconds) + " / " + timeString(totalDuration))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)

        }
        // LAYOUT: transport bar inner padding. No outer horizontal padding —
        // the parent constrains width so this card matches the video feed above.
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .liquidGlassCard(cornerRadius: 14)
    }

    // MARK: - Keyboard shortcuts

    /// Invisible buttons that wire keyboard shortcuts to playback actions.
    /// J/K/L mirror video-editor conventions; ←/→ scrub by 5 s; P toggles
    /// movement paths.
    var keyboardShortcutLayer: some View {
        ZStack {
            Button("") { seekRelative(-5) }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { seekRelative(5) }.keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { seekRelative(-10) }.keyboardShortcut("j", modifiers: [])
            Button("") { togglePlay() }.keyboardShortcut("k", modifiers: [])
            Button("") { seekRelative(10) }.keyboardShortcut("l", modifiers: [])
            Button("") { showTrajectoryPaths.toggle() }.keyboardShortcut("p", modifiers: [])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
    }

    func seekRelative(_ delta: Double) {
        let target = min(max(0, positionSeconds + delta), totalDuration)
        positionSeconds = target
        seekAll(to: target)
    }

    /// Formats seconds as `M:SS` for the time readout.
    func timeString(_ s: Double) -> String {
        let total = Int(s.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    // MARK: - Detection markers

    /// One detection marker (one tick on the scrubber).
    struct EventMarker: Hashable {
        let kind: String
        let eventSeconds: Double
        /// Proximity severity 0…1 for human ticks, from the marker's distance
        /// (ProximityProfile.severity). Drives tick intensity so a distant
        /// pedestrian reads faint and someone at the car reads vivid. 1 for
        /// vehicle/plate ticks and for legacy human markers that carry no
        /// distance — those keep full intensity rather than vanishing.
        var severity: Double = 1.0
    }

    /// All detection markers across the loaded camera tracks, mapped to global
    /// timeline seconds. Reads `markersByCamera` (captured in setupPlayers for
    /// the one clip chosen per camera) rather than `videos`, which can hold two
    /// adjacent clips per camera when the event timestamp sits on a clip seam —
    /// drawing those overlaid a second minute of ticks on the timeline. Keys
    /// are canonical camera IDs, matching `offsets`.
    /// TUNING: plate reads closer together than this are one continuous
    /// sighting — only the first gets a tick. OCR samples ~every 0.5 s, so
    /// following a car re-reads its plate all clip long ("blue everywhere").
    private static let plateRunGapMs = 2000

    var allMarkers: [EventMarker] {
        var out: [EventMarker] = []
        for (cam, markers) in markersByCamera {
            let offset = offsets[cam] ?? 0
            var lastPlateMs: Int? = nil
            for m in markers.sorted(by: { $0.timestampMs < $1.timestampMs }) {
                // Vehicle detections are whole-frame classifications — a
                // dashcam sees a car in nearly every frame, so drawing them
                // floods the bar purple and drowns the real activity ticks.
                if m.kind == "vehicle" { continue }
                if m.kind == "licensePlate" {
                    let isSameRun = lastPlateMs.map {
                        m.timestampMs - $0 <= Self.plateRunGapMs
                    } ?? false
                    lastPlateMs = m.timestampMs
                    // Collapse each continuous run into one tick at the moment
                    // the plate first became readable.
                    if isSameRun { continue }
                }
                // Only human ticks carry proximity; vehicle/plate stay full.
                let severity: Double = (m.kind == "human")
                    ? m.d.map { ProximityProfile.severity(forMeters: Double($0)) } ?? 1.0
                    : 1.0
                out.append(EventMarker(
                    kind: m.kind,
                    eventSeconds: offset + Double(m.timestampMs) / 1000.0,
                    severity: severity
                ))
            }
        }
        // Two cameras can log the same kind at the same millisecond, and the
        // scrubber's ForEach identifies ticks by value — dedupe or SwiftUI
        // warns about duplicate IDs and renders unpredictably.
        var seen = Set<EventMarker>()
        return out.filter { seen.insert($0).inserted }
    }

    /// COLOR: marker tick color per detection kind. Human ticks keep the red
    /// hue but scale opacity by proximity severity, so a distant pedestrian is
    /// pale and someone at the car is vivid. `severity` is ignored for other
    /// kinds.
    func markerColor(_ kind: String, severity: Double = 1.0) -> Color {
        switch kind {
        case "human":
            // TUNING: faintest a close-enough-to-log tick ever gets. Keeps a
            // distant pedestrian visible without competing with a close one.
            let floor = 0.35
            let intensity = floor + (1.0 - floor) * max(0.0, min(1.0, severity))
            return Color.red.opacity(intensity)
        case "vehicle": return .purple
        case "licensePlate": return .blue
        default: return .yellow
        }
    }
}
