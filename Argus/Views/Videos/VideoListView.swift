//
//  VideoListView.swift
//  Argus
//
//  Grouped list of all imported clips. Also exposes the "Analyze all" toolbar
//  button that kicks off the Vision detection batch.
//
//  Sub-components:
//   - VideoRow             — single clip row with thumbnail
//   - PlayerSheet          — modal player sheet
//   - VideoAnalysisRunner  — the analyze-all batch loop
//
//  Search keywords: UI:videos-list, BUTTON:analyze, TEXT:videos-list
//

import SwiftUI
import SwiftData

struct VideoListView: View {
    @Environment(\.modelContext) private var modelContext
    #if os(iOS)
    /// LAYOUT: iPhone landscape gives the popup card a near-full-screen surface,
    /// so the tab bar at the bottom is dead pixels. Detect it via verticalSizeClass.
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var isLandscape: Bool { verticalSizeClass == .compact }
    #endif
    private var videoAnalyzer = VideoAnalyzer.shared
    @State private var playingVideo: VideoRecording?
    /// UI: gate the scan-all button behind a confirmation — scanning a big
    /// library takes a while and can make the phone feel slow.
    @State private var showScanConfirmation = false
    /// UI: confirmation for removing clips no event references. The count is
    /// captured on tap so the alert title can say how many would go.
    @State private var showTrimConfirmation = false
    @State private var trimCount = 0
    /// UI: newest-day-first (default) vs oldest-first grouping (5D-2).
    @State private var sortNewestFirst = true
    /// UI: date-jump popover state and its picked day (5D-2).
    @State private var showDateJump = false
    @State private var jumpDate = Date()
    /// Day group a jump (event reveal or the date picker) asked to scroll to.
    /// Consumed by the ScrollViewReader, then cleared.
    @State private var scrollTarget: Date?
    var eventTime: Date?
    /// NAV: set when an event detail jumps here via "Show in Videos" (5D-2).
    /// Optional so the event-scoped list and previews still build without it.
    @Environment(VideosTabRouter.self) private var videosRouter: VideosTabRouter?

    @Query(sort: [SortDescriptor(\VideoRecording.startTime, order: .reverse)])
    var videos: [VideoRecording]

    init(eventTime: Date?) {
        self.eventTime = eventTime
        if let et = eventTime {
            let cutoff = EventClipMatcher.earliestClipEnd(for: et)
            _videos = Query(
                filter: #Predicate { video in
                    video.startTime <= et && video.endTime >= cutoff
                },
                sort: [SortDescriptor(\VideoRecording.startTime, order: .reverse)]
            )
        }
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            content
                // TEXT: title (changes when viewing event-scoped clips)
                .navigationTitle(eventTime == nil ? "Videos" : "Event clips")
                #if os(macOS)
                .navigationSubtitle("\(videos.count) clip\(videos.count == 1 ? "" : "s")")
                #endif
                .toolbar { analyzeToolbar }
                // UI: confirmation pop-up before a scan kicks off.
                // TEXT: scan explainer — keep in sync with the button's help.
                .alert("Scan \(videos.count) clip\(videos.count == 1 ? "" : "s")?", isPresented: $showScanConfirmation) {
                    Button("Continue") { runAnalysis() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Every clip is scanned on this device to find people, vehicles, and license plates. The results power event tags, activity levels, and AI summaries. Scanning can take a while and the app may feel slow until it finishes. Nothing leaves your device.")
                }
        }
        // UI: confirmation pop-up for "remove clips without events". Attached
        // to the stack, not `content`, so it can't collide with the scan alert.
        .alert(
            trimCount == 0
                ? "No clips to remove"
                : "Remove \(trimCount) clip\(trimCount == 1 ? "" : "s")?",
            isPresented: $showTrimConfirmation
        ) {
            if trimCount > 0 {
                Button("Remove", role: .destructive) {
                    EventDeleter.deleteVideosWithoutEvents(modelContext: modelContext)
                }
            }
            Button(trimCount == 0 ? "OK" : "Cancel", role: .cancel) {}
        } message: {
            Text(trimCount == 0
                // TEXT: nothing-to-remove explainer
                ? "Every clip in the library belongs to an event."
                // TEXT: trim explainer — clips events use are never removed
                : "This removes only the clips not attached to any event. Clips that belong to an event stay, and the original files on your drive are never touched.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // UI: the video popup is a manual overlay on both platforms so that
        // clicks anywhere outside the card (the dimmed backdrop) dismiss it.
        // We can't use `.sheet` on macOS for this — sheets are modal and
        // swallow outside clicks.
        .overlay {
            if let video = playingVideo {
                playerOverlay(video: video)
                    // Slight fade-in feels less abrupt than instant.
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: playingVideo)
        // NAV: an event asked to be revealed here (5D-2). Only the full Videos
        // tab (eventTime == nil) honors it; scroll to the nearest day group
        // and clear the request so it fires once.
        .onChange(of: videosRouter?.revealDay) { _, day in
            guard eventTime == nil, let day else { return }
            scrollTarget = nearestDay(to: day)
            videosRouter?.revealDay = nil
        }
        #if os(iOS)
        // LAYOUT: hide the tab bar while the popup card is up in landscape so
        // the video isn't fighting the tab strip for screen space.
        .toolbar(playingVideo != nil && isLandscape ? .hidden : .automatic, for: .tabBar)
        #endif
    }

    /// Centered modal: dimmed backdrop + PlayerSheet card. Tapping the
    /// backdrop dismisses; the card sizes to its natural content (header +
    /// 4:3 video) so there's no empty grey area under the video. In iPhone
    /// landscape the card width is computed from the available height so the
    /// chrome hugs the 4:3 video instead of stretching to the full screen
    /// width (which left big white gutters on either side of the clip).
    @ViewBuilder
    private func playerOverlay(video: VideoRecording) -> some View {
        ZStack {
            // UI: dimmed backdrop covers the whole window/screen.
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { playingVideo = nil }

            sizedPlayerCard(video: video)
                .padding(20)
        }
    }

    /// Platform/orientation-specific sizing for the popup card. The card
    /// chrome (background fill, rounded clip, shadow) lives inside this
    /// helper so the iPhone-landscape branch can apply it to a tight,
    /// video-sized card instead of to the entire centered container.
    @ViewBuilder
    private func sizedPlayerCard(video: VideoRecording) -> some View {
        #if os(macOS)
        // macOS: cap width so the card stays roughly the size of the old
        // `.sheet` instead of stretching to the full window width.
        decoratedCard(video: video)
            .frame(maxWidth: 1000)
            .fixedSize(horizontal: false, vertical: true)
        #else
        if isLandscape {
            // LAYOUT: compute the card width from the available height so it
            // wraps the 4:3 video. PlayerSheet drops its header in landscape,
            // so the card width is just videoH * 4/3, and `.fixedSize` lets
            // the card height match the video instead of forcing a tall
            // frame with an empty band beneath the clip.
            GeometryReader { geo in
                let availH = max(120, geo.size.height)
                let videoW = availH * 4.0 / 3.0
                let cardW = min(geo.size.width, videoW)

                decoratedCard(video: video)
                    .frame(width: cardW)
                    .fixedSize(horizontal: false, vertical: true)
                    // Center horizontally / vertically within the greedy GeometryReader.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            // LAYOUT: portrait keeps the original shrink-wrap behavior so
            // the dim backdrop reads as a clean modal card.
            decoratedCard(video: video)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
        }
        #endif
    }

    /// PlayerSheet with the card chrome (rounded background fill, clip,
    /// shadow) baked in. Sizing modifiers are applied by the caller so the
    /// chrome wraps only the actual card bounds.
    private func decoratedCard(video: VideoRecording) -> some View {
        PlayerSheet(video: video) { playingVideo = nil }
            .background(
                RoundedRectangle(cornerRadius: 18)
                    .fill(cardBackground)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .shadow(radius: 18)
    }

    /// Platform-appropriate solid background for the popup card.
    private var cardBackground: some ShapeStyle {
        #if os(iOS)
        return Color(uiColor: .systemBackground)
        #else
        return Color(nsColor: .windowBackgroundColor)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        if videos.isEmpty {
            // UI: empty state with friendly explanation
            ContentUnavailableView(
                "No videos", // TEXT
                systemImage: "play.rectangle.on.rectangle",
                description: Text(eventTime == nil
                    // TEXT: empty-state hint depending on context
                    ? "Import a Tesla Sentry event folder to populate this list."
                    : "No clips overlap this event's timestamp.")
            )
        } else {
            list
        }
    }

    /// UI: grouped list by date. Each row's whole area is the tap target —
    /// matches the events-list interaction model. Wrapped in a ScrollViewReader
    /// so an event reveal or the date picker can scroll to a day group (5D-2);
    /// each Section is keyed by its day so `scrollTo(day)` lands on it.
    private var list: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(grouped) { group in
                    Section(header: Text(group.label)) {
                        ForEach(group.videos) { video in
                            VideoRow(video: video)
                                .contentShape(Rectangle())
                                .onTapGesture { playingVideo = video }
                        }
                    }
                    .id(group.day)
                }
            }
            .listStyle(.inset)
            // A jump arrives from the Videos tab switch (event reveal) or the
            // date picker. Defer the scroll a beat so a just-switched tab has
            // laid out before scrollTo runs, otherwise it's a no-op.
            .onChange(of: scrollTarget) { _, target in
                guard let target else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    withAnimation { proxy.scrollTo(target, anchor: .top) }
                    scrollTarget = nil
                }
            }
        }
    }

    // MARK: - Toolbar

    /// BUTTON: "Scan clips". Runs on-device Vision detection to find people /
    /// vehicles / license plates. Results are written back into each clip's
    /// markersJSON and feed event tags + AI summaries. NOT an export.
    /// While a scan runs, only a small spinner shows here — the full progress
    /// bar lives in the Events tab banner, where the results appear.
    @ToolbarContentBuilder
    private var analyzeToolbar: some ToolbarContent {
        ToolbarItem {
            if videoAnalyzer.isAnalyzing {
                ProgressView()
                    .controlSize(.small)
                    .help("Scanning clips — progress shows in the Events tab.")
            } else {
                Button {
                    showScanConfirmation = true
                } label: {
                    Label("Scan clips for people & plates", systemImage: "wand.and.stars")
                }
                .disabled(videos.isEmpty)
                .help("Runs on-device Vision detection on every clip to find people, vehicles, and license plates. Results power event tags, scores, and AI summaries. No files are exported.")
            }
        }
        // BUTTON: remove clips no event references — frees up this list
        // without touching any event's footage. Hidden in the event-scoped
        // "Event clips" list, where every clip belongs to the event.
        if eventTime == nil {
            ToolbarItem {
                Button {
                    trimCount = EventDeleter.videosWithoutEvents(modelContext: modelContext).count
                    showTrimConfirmation = true
                } label: {
                    Label("Remove clips not in any event", systemImage: "trash")
                }
                // Disabled mid-scan — the analyzer is iterating these rows.
                .disabled(videos.isEmpty || videoAnalyzer.isAnalyzing)
                .help("Removes clips that aren't part of any event. Events keep all their clips, and files on your drive are untouched.")
            }
            // MENU: newest- vs oldest-first day grouping (5D-2).
            ToolbarItem {
                Menu {
                    Picker("Sort", selection: $sortNewestFirst) {
                        Label("Newest first", systemImage: "arrow.down").tag(true)
                        Label("Oldest first", systemImage: "arrow.up").tag(false)
                    }
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
                .disabled(videos.isEmpty)
                .help("Order the day groups newest or oldest first.")
            }
            // BUTTON: jump to a date — scrolls to the nearest day group (5D-2).
            ToolbarItem {
                Button {
                    showDateJump = true
                } label: {
                    Label("Jump to date", systemImage: "calendar")
                }
                .disabled(videos.isEmpty)
                .help("Scroll the list to the clips nearest a date.")
                .popover(isPresented: $showDateJump) {
                    dateJumpPopover
                }
            }
        }
    }

    /// Date picker shown from the "Jump to date" toolbar button. Picking a day
    /// scrolls the list to the nearest day group and dismisses (5D-2).
    private var dateJumpPopover: some View {
        VStack(spacing: 12) {
            DatePicker("Go to date",
                       selection: $jumpDate,
                       displayedComponents: [.date])
                .datePickerStyle(.graphical)
                .labelsHidden()
            Button("Go to Nearest Day") {
                scrollTarget = nearestDay(to: jumpDate)
                showDateJump = false
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .frame(minWidth: 280)
    }

    // MARK: - Actions

    /// One day's worth of clips. `day` (start-of-day) is the stable scroll id;
    /// `label` is the formatted header. Identifiable on `day`.
    private struct DayGroup: Identifiable {
        let day: Date
        let label: String
        let videos: [VideoRecording]
        var id: Date { day }
    }

    /// Group videos by calendar day (used for the section headers). Sections
    /// must be sorted by real dates — sorting the formatted strings put "Mar"
    /// above "Aug" (alphabetical), scrambling the chronological order. The sort
    /// menu (5D-2) flips both the day order and the within-day row order; rows
    /// come newest-first from the @Query's reverse startTime sort, so oldest
    /// mode reverses them.
    private var grouped: [DayGroup] {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        let calendar = Calendar.current
        let groups = Dictionary(grouping: videos) { calendar.startOfDay(for: $0.startTime) }
        return groups
            .sorted { sortNewestFirst ? $0.key > $1.key : $0.key < $1.key }
            .map { DayGroup(day: $0.key,
                            label: formatter.string(from: $0.key),
                            videos: sortNewestFirst ? $0.value : Array($0.value.reversed())) }
    }

    /// The day group nearest `date`, for scroll-to-reveal and the date picker.
    /// nil when there are no clips to scroll to.
    private func nearestDay(to date: Date) -> Date? {
        grouped.map(\.day).min {
            abs($0.timeIntervalSince(date)) < abs($1.timeIntervalSince(date))
        }
    }

    private func runAnalysis() {
        let snapshot = Array(videos)
        Task { @MainActor in
            await VideoAnalysisRunner.runAnalysis(
                videos: snapshot,
                analyzer: videoAnalyzer,
                modelContext: modelContext
            )
        }
    }
}
