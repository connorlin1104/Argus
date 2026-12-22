//
//  EventsListView.swift
//  Argus
//
//  The primary list of imported Sentry events. Handles search, smart-filter
//  chips, multi-select, import, and navigation into EventDetailView.
//
//  Structure: the thin outer EventsListView owns the filter state and
//  rebuilds EventsListRoot whenever a filter changes. The root's @Query is
//  constructed in init from that filter snapshot, so archived/favorites/tag/
//  week/zone filtering and sorting all run in the SwiftData store instead of
//  fetching every event and filtering in memory. Only free-text search stays
//  in-memory (EventSearchMatcher spans fields a #Predicate can't express).
//
//  Sub-components:
//   - EventRow                   — single row in the list
//   - EventChips                 — ZoneChip / TagChip / ScoreBadge
//   - EventsImport               — file-importer plumbing
//   - EventsListToolbar          — filter / import toolbar items + row context menu
//   - EventsListFilterState      — extracted filter+sort state
//   - EventsListSelection        — extracted multi-select state
//   - EventsSmartFilterBar       — chip bar above the list
//   - EventExportProgressSheet   — modal sheet shown during export
//   - LiquidGlassStyle           — chip / card backgrounds
//
//  Search keywords: UI:events-list, TEXT:events-list, LAYOUT:events-list
//

import SwiftUI
import SwiftData
import QuickLook
import PhotosUI

struct EventsListView: View {
    @State private var filterState = EventsListFilterState()

    /// Needed by the At Home / At Work smart-filter chips so they can map
    /// the user's zone names to the icon family the user picked.
    @Query(sort: \Geofence.name) private var fences: [Geofence]

    /// NAV: set by the Map tab to open an event here; the root pushes it and
    /// clears the binding.
    var externalOpenEvent: Binding<Event?> = .constant(nil)

    var body: some View {
        // Reading filterState inside EventsListRoot.init is tracked by this
        // body, so any filter change re-creates the root with a fresh query.
        EventsListRoot(filterState: filterState, fences: fences,
                       externalOpenEvent: externalOpenEvent)
    }
}

private struct EventsListRoot: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable var filterState: EventsListFilterState

    /// Filter + sort applied store-side; see descriptor(for:fences:).
    @Query private var events: [Event]

    /// fetchLimit-1 probe used only to distinguish "no events imported yet"
    /// (hero import UI) from "current filter matches nothing".
    @Query private var anyEvent: [Event]

    // === Extracted state ===
    @State private var selection = EventsListSelection()
    /// Quick Look target for the row context menu's share submenu. Owned here
    /// (not by the menu content) because menu views are torn down on dismiss —
    /// a preview anchored inside them never presents.
    @State private var quickLookURL: URL? = nil
    /// Clip-action failure message (unplugged drive, moved files) from the row
    /// share menu. Owned here for the same teardown reason as `quickLookURL`.
    @State private var shareWarning: String? = nil
    /// Import picker, both platforms. On iOS a few USB / SD storage providers
    /// don't surface an "Open" affordance in the system folder picker, so a
    /// multi-file mode stays available as a fallback. Mode is stored separately
    /// from the presented flag (rather than as one optional) so the completion
    /// handler still knows the mode even if SwiftUI resets the presentation
    /// binding first.
    @State private var importPickerMode: ImportPickerMode = .folder
    @State private var showImportPicker: Bool = false
    /// Photos library picker for "Import from Photos…".
    @State private var showPhotosPicker: Bool = false
    @State private var photoSelection: [PhotosPickerItem] = []

    // === Import instructions (iOS) ===
    /// The very first Import tap detours through the how-to sheet — finding a
    /// USB drive in the Files picker is a multi-step dance nobody discovers
    /// on their own. Later taps go straight to the picker.
    @AppStorage("hasSeenImportInstructions") private var hasSeenImportInstructions = false
    /// Set when the user pauses analysis from the banner (see
    /// ImportFollowUpScheduler.pausedKey); shows the Resume banner.
    @AppStorage(ImportFollowUpScheduler.pausedKey) private var analysisPaused = false
    /// Set by the banner's Cancel (vs Pause): analysis is stopped the same
    /// way, but the paused banner stays hidden — no Resume nagging.
    @AppStorage(ImportFollowUpScheduler.pausedBannerHiddenKey) private var pausedBannerHidden = false
    @State private var showImportInstructions = false
    /// Mode the instructions sheet's "Continue to import" resumes with.
    @State private var instructionsContinueMode: ImportPickerMode = .folder
    /// Set by the sheet's continue button; the picker is presented from
    /// onDismiss so the fileImporter never races the sheet's dismissal.
    @State private var resumePickerAfterInstructions = false

    // === Import scope wizard ===
    /// Folder the picker returned, held while the scope sheet asks how much
    /// of it to import. The import itself starts from the sheet's onDismiss.
    @State private var pendingImportURL: URL? = nil
    @State private var showImportScope = false
    /// Range picked in the sheet; nil means the sheet was cancelled.
    @State private var chosenImportScope: ImportScope? = nil

    // === AI search ===
    /// In-flight natural-language search. Lives here (not in filterState)
    /// because it's plumbing, not filter state; unstructured, so it keeps
    /// running even if a chip change re-creates this root mid-search.
    @State private var aiSearchTask: Task<Void, Never>? = nil

    // === Export state ===
    @State private var exportInProgress: Bool = false
    @State private var exportProgress: Double = 0
    @State private var exportLabel: String = ""
    @State private var exportedZipURL: URL? = nil
    /// Non-nil when the finished zip is missing clips (unplugged drive etc.);
    /// shown as a warning on the success pane.
    @State private var exportWarning: String? = nil

    // === Import feedback ===
    /// Shared banner state every import path (picker, drop, iOS files) feeds.
    private var importFeedback = ImportFeedback.shared
    /// Drives the post-import "Analyzing…" banner — the scan progress lives
    /// here on the Events tab, since this is where its results appear.
    private var videoAnalyzer = VideoAnalyzer.shared

    // === Navigation ===
    /// NAV: typed path for the events tab. Push events with `path.append(event)`.
    @State private var path: [Event] = []
    /// NAV: cross-tab open request from the Map tab (see MainView).
    var externalOpenEvent: Binding<Event?>

    // === Rename (long-press context menu) ===
    /// UI: event currently being renamed via the row long-press / right-click menu.
    /// Drives the rename alert below.
    @State private var renamingEvent: Event? = nil
    @State private var renameDraft: String = ""

    // === Delete confirmation ===
    /// Events pending deletion (single row via context menu, or the whole
    /// multi-selection). Non-empty drives the confirmation dialog.
    @State private var pendingDeletion: [Event] = []

    init(filterState: EventsListFilterState, fences: [Geofence],
         externalOpenEvent: Binding<Event?>) {
        self.filterState = filterState
        self.externalOpenEvent = externalOpenEvent
        _events = Query(Self.descriptor(for: filterState, fences: fences))
        // Pending events don't count as "imported" yet — the hero import UI
        // (with the analyzing banner over it) stays up until the first one
        // finishes its scan.
        var probe = FetchDescriptor<Event>(
            predicate: #Predicate { $0.isPendingAnalysis == false }
        )
        probe.fetchLimit = 1
        _anyEvent = Query(probe)
    }

    // MARK: - Query construction

    /// Translate the filter state into a store-side fetch. Comparisons that
    /// don't involve the model are precomputed into flags so the #Predicate
    /// body only contains model-field expressions SwiftData can translate.
    private static func descriptor(
        for state: EventsListFilterState,
        fences: [Geofence]
    ) -> FetchDescriptor<Event> {
        let showArchived = state.showArchived
        let favoritesOnly = state.favoritesOnly || state.smartFilter == .starred
        let tagFilter = state.tagFilter
        let anyTag = tagFilter == "all"
        let cutoff: Date = state.smartFilter == .thisWeek
            ? Date().addingTimeInterval(-7 * 24 * 60 * 60)
            : .distantPast

        // At Home / At Work match by the icon family of the fence, not the
        // literal zone name, so "Dad's house" with the house icon still
        // falls under "At Home".
        var zoneNames: [String] = []
        var inZoneNames = false
        var outsideZoneOnly = false
        switch state.smartFilter {
        case .atHome:
            zoneNames = Array(GeofenceCategory.homeZoneNames(in: fences))
            inZoneNames = true
        case .atWork:
            zoneNames = Array(GeofenceCategory.workZoneNames(in: fences))
            inZoneNames = true
        case .outsideZone:
            outsideZoneOnly = true
        case .all, .starred, .thisWeek:
            break
        }

        let predicate = #Predicate<Event> { event in
            (showArchived || !event.isArchived)
            && (!favoritesOnly || event.isFavorite)
            && (anyTag || event.tag == tagFilter)
            && event.timestamp >= cutoff
            && (!inZoneNames || zoneNames.contains(event.zone))
            // `== ""` rather than .isEmpty — SwiftData mistranslates .isEmpty
            // on stored strings and the clause silently matches nothing.
            && (!outsideZoneOnly || event.zone == "")
            // Freshly imported events stay hidden until their clips are
            // scanned + summarized (the banner shows the analysis progress).
            && event.isPendingAnalysis == false
        }

        let sort: [SortDescriptor<Event>]
        switch state.sortMode {
        case .newest:
            sort = [SortDescriptor(\Event.timestamp, order: .reverse)]
        case .oldest:
            sort = [SortDescriptor(\Event.timestamp, order: .forward)]
        case .score:
            sort = [SortDescriptor(\Event.interestingnessScore, order: .reverse),
                    SortDescriptor(\Event.timestamp, order: .reverse)]
        }
        return FetchDescriptor<Event>(predicate: predicate, sortBy: sort)
    }

    // MARK: - Filter pipeline

    /// Free-text search over the already query-filtered set. This is the only
    /// remaining in-memory pass.
    var filteredEvents: [Event] {
        // AI results (Return pressed): keep the model's ranked order, mapped
        // through the live query so chip/archive filters still apply — an
        // event the current chips exclude silently drops from the AI list. A
        // watchlist match must NOT jump the line on an explicit query, so the
        // float below is skipped here.
        if let ids = filterState.aiResultIDs {
            let byID = Dictionary(uniqueKeysWithValues: events.map { ($0.persistentModelID, $0) })
            return applyBehaviorFilter(ids.compactMap { byID[$0] })
        }
        let base: [Event]
        if filterState.searchText.isEmpty {
            base = events
        } else {
            base = events.filter { EventSearchMatcher.matches(event: $0, query: filterState.searchText) }
        }
        // Browse/keyword list: lift watchlist-flagged events to the top,
        // whatever the sort mode, so a plate the user is watching for is the
        // first thing they see.
        return floatWatchlistMatches(applyBehaviorFilter(base))
    }

    /// Behavior filter runs in memory, not in the @Query #Predicate — adding
    /// an eighth clause there pushed the macro expansion past the type-checker's
    /// limit. Exact element match, applied to AI results and keyword results
    /// alike.
    private func applyBehaviorFilter(_ events: [Event]) -> [Event] {
        let behaviorFilter = filterState.behaviorFilter
        guard behaviorFilter != "all" else { return events }
        return events.filter { $0.behaviorList.contains(behaviorFilter) }
    }

    /// Stable partition that lifts watchlist-flagged events above the rest
    /// while preserving the current sort order within each group.
    private func floatWatchlistMatches(_ events: [Event]) -> [Event] {
        let matched = events.filter { $0.matchesWatchlist }
        guard !matched.isEmpty, matched.count < events.count else { return events }
        return matched + events.filter { !$0.matchesWatchlist }
    }

    private var hasAnyEvents: Bool { !anyEvent.isEmpty }

    /// Detail screen for a pushed event. Pulled out of the navigationDestination
    /// closure because inlining it (with the live siblings + paging closure)
    /// pushed the body's modifier chain past the type-checker's limit. Passes
    /// the current filtered order so the detail can page prev/next (5D-1), and a
    /// replace-top closure so each hop swaps the pushed event instead of
    /// stacking a new push — Back always returns straight to the list.
    @ViewBuilder
    private func detailDestination(for event: Event) -> some View {
        EventDetailView(event: event, siblings: filteredEvents, navigateTo: { target in
            if !path.isEmpty { path[path.count - 1] = target }
        })
    }

    // MARK: - Body

    var body: some View {
        NavigationStack(path: $path) {
            content
                // The empty state says "Drop in a Tesla Sentry folder" — this
                // is what makes that true. Dropped folders run the same import
                // path as the picker (Finder drags carry read access).
                .dropDestination(for: URL.self) { urls, _ in
                    guard !urls.isEmpty else { return false }
                    for url in urls {
                        EventsImportRunner.handle(result: .success(url), modelContext: modelContext)
                    }
                    return true
                }
                // safeAreaInset, not .overlay(alignment: .bottom): an overlay
                // ignores the tab bar's safe area, so the banner rendered on
                // top of the tab items and swallowed their taps while an
                // import/analysis was running ("tab navigation doesn't work").
                .safeAreaInset(edge: .bottom) { importBanner }
                .navigationTitle("Events")
                #if os(macOS)
                .navigationSubtitle(hasAnyEvents
                    ? "\(filteredEvents.count) of \(totalEventCount)"
                    : "")
                #endif
                .navigationDestination(for: Event.self) { event in
                    detailDestination(for: event)
                }
                // LAYOUT: Apply the same modifiers in both states so the
                // navigation bar reserves identical space — otherwise the
                // search-bar height delta makes the tab bar appear shifted
                // between empty and populated states.
                // LAYOUT: explicit navigationBarDrawer placement on iOS. The
                // iOS 26 default puts the search field in the BOTTOM toolbar
                // on iPhone; that extra bottom accessory left the tab bar
                // displaced (icons half off-screen) after switching tabs, and
                // shifted the Map tab's content down with it.
                #if os(iOS)
                .searchable(text: $filterState.searchText,
                            placement: .navigationBarDrawer,
                            prompt: "Search city, plate, summary, name…")
                #else
                .searchable(text: $filterState.searchText, prompt: "Search city, plate, summary, name…")
                #endif
                // Return runs the AI pass over summaries; typing stays
                // instant keyword search.
                .onSubmit(of: .search) { startAISearch() }
                .onChange(of: filterState.searchText) { _, _ in
                    // Any edit drops back to keyword mode. Guarded so plain
                    // typing doesn't touch AI state on every keystroke.
                    guard filterState.aiResultIDs != nil || filterState.aiIsSearching
                            || filterState.aiNotice != nil else { return }
                    aiSearchTask?.cancel()
                    filterState.clearAISearch()
                }
                .toolbar { toolbarContent }
                // Single fileImporter for both import modes: SwiftUI ignores a
                // second fileImporter attached to the same view (its binding
                // flips but no panel appears), which is what broke the iOS
                // folder picker when folder and files each had their own.
                .fileImporter(
                    isPresented: $showImportPicker,
                    allowedContentTypes: {
                        switch importPickerMode {
                        case .folder: [.folder]
                        case .files: [.movie, .json]
                        }
                    }(),
                    allowsMultipleSelection: importPickerMode != .folder
                ) { result in
                    switch importPickerMode {
                    case .folder:
                        // Folder picks detour through the scope wizard; the
                        // import starts from the wizard sheet's onDismiss.
                        if case .success(let urls) = result, let url = urls.first {
                            pendingImportURL = url
                            chosenImportScope = nil
                            showImportScope = true
                        }
                    case .files:
                        EventsImportRunner.handleFiles(result: result, modelContext: modelContext)
                    }
                }
                // Original files (.current), not transcoded copies: keeps
                // the recording date and GPS the camera embedded.
                .photosPicker(isPresented: $showPhotosPicker,
                              selection: $photoSelection,
                              matching: .videos,
                              preferredItemEncoding: .current)
                .onChange(of: photoSelection) { _, items in
                    guard !items.isEmpty else { return }
                    EventsImportRunner.handlePhotos(items: items, modelContext: modelContext)
                    photoSelection = []
                }
        }
        .environment(\.openEvent, OpenEventAction { event in
            path.append(event)
        })
        // NAV: Map-tab pin taps land here — push the event and clear the
        // request so the same pin can be tapped again later.
        .onChange(of: externalOpenEvent.wrappedValue) { _, event in
            guard let event else { return }
            path.append(event)
            externalOpenEvent.wrappedValue = nil
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showImportScope, onDismiss: {
            // Start the import only after the sheet is fully gone so the
            // banner (and any refused-second-import message) is visible.
            if let url = pendingImportURL, let scope = chosenImportScope {
                EventsImportRunner.beginImport(url: url, scope: scope, modelContext: modelContext)
            }
            pendingImportURL = nil
            chosenImportScope = nil
        }) {
            ImportScopeSheet(
                folderName: pendingImportURL?.lastPathComponent ?? "the folder",
                folderURL: pendingImportURL,
                onChoose: { scope in chosenImportScope = scope }
            )
        }
        .sheet(isPresented: $showImportInstructions, onDismiss: {
            if resumePickerAfterInstructions {
                resumePickerAfterInstructions = false
                presentImportPicker(instructionsContinueMode)
            }
        }) {
            ImportInstructionsSheet(onContinue: {
                resumePickerAfterInstructions = true
            })
        }
        .sheet(isPresented: $exportInProgress) {
            EventExportProgressSheet(
                progress: $exportProgress,
                label: $exportLabel,
                exportedURL: $exportedZipURL,
                warning: $exportWarning,
                onDismiss: { exportInProgress = false }
            )
        }
        .alert("Rename event", isPresented: Binding(
            get: { renamingEvent != nil },
            set: { if !$0 { renamingEvent = nil } }
        )) {
            TextField("Name this event", text: $renameDraft)
            Button("Save") { commitRename() }
            Button("Cancel", role: .cancel) { renamingEvent = nil }
        }
        .confirmationDialog(
            pendingDeletion.count == 1
                ? "Delete this event?"
                : "Delete \(pendingDeletion.count) events?",
            isPresented: Binding(
                get: { !pendingDeletion.isEmpty },
                set: { if !$0 { pendingDeletion = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button(pendingDeletion.count == 1
                    ? "Delete event"
                    : "Delete \(pendingDeletion.count) events",
                   role: .destructive) {
                commitDeletion()
            }
            Button("Cancel", role: .cancel) { pendingDeletion = [] }
        } message: {
            Text("This removes the event\(pendingDeletion.count == 1 ? "" : "s") and \(pendingDeletion.count == 1 ? "its" : "their") videos from the app. The original video files stay untouched on disk.")
        }
    }

    #if os(macOS)
    /// Total row count for the "X of Y" subtitle. A COUNT query — cheap even
    /// on big libraries, and re-evaluated whenever the filtered query updates.
    private var totalEventCount: Int {
        (try? modelContext.fetchCount(FetchDescriptor<Event>())) ?? 0
    }
    #endif

    @ViewBuilder
    private var content: some View {
        if !hasAnyEvents {
            emptyState
        } else {
            populatedContent
        }
    }

    // MARK: - Import feedback banner

    /// Floating status shown while an import runs and after it finishes, so
    /// picking a folder always visibly does something — even when the folder
    /// held no events or everything was a duplicate.
    @ViewBuilder
    private var importBanner: some View {
        if importFeedback.isImporting {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    if importFeedback.totalEvents > 0 {
                        // UI: determinate progress — one tick per event folder.
                        ProgressView(value: Double(importFeedback.eventsProcessed),
                                     total: Double(max(1, importFeedback.totalEvents)))
                            .progressViewStyle(.linear)
                            // LAYOUT: same as the analyzing bar below — shrinks
                            // on a phone so the count stays on one line.
                            .frame(minWidth: 40, idealWidth: 120, maxWidth: 120)
                        // TEXT: in-flight import banner (counted)
                        Text("Importing… \(importFeedback.eventsProcessed)/\(importFeedback.totalEvents)")
                            .font(.callout.monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .layoutPriority(1)
                    } else {
                        ProgressView().controlSize(.small)
                        Text("Importing…") // TEXT: in-flight import banner (counting)
                    }
                    if let started = importFeedback.startedAt {
                        // UI: elapsed clock — ticks on its own via the .timer style.
                        Text(started, style: .timer)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    // BUTTON: cancel import — keeps everything imported so far.
                    Button("Cancel") {
                        EventsImportRunner.cancelImport()
                    }
                    .buttonStyle(.borderless)
                }
                if videoAnalyzer.isAnalyzing {
                    // TEXT: an import takes over this banner while a scan is
                    // mid-batch; without this line the hidden progress read as
                    // "importing cancelled my analysis". The scheduler really
                    // does pause between events while the import runs — see
                    // ImportFollowUpScheduler.drain.
                    Text("Analysis is paused while the import runs — it resumes on its own.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .liquidGlassCard(cornerRadius: 12)
            .padding(.bottom, 8)
        } else if videoAnalyzer.isAnalyzing {
            // UI: clip-scan progress. Events stay hidden until analyzed, so
            // this doubles as "your import is on its way" feedback.
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    ProgressView(value: videoAnalyzer.progress)
                        .progressViewStyle(.linear)
                        // LAYOUT: full 140 wherever there's room; on a phone
                        // the bar gives up width so the count stays on one line.
                        .frame(minWidth: 40, idealWidth: 140, maxWidth: 140)
                    // TEXT: analyzing banner
                    Text("Analyzing videos… \(videoAnalyzer.completedVideos)/\(videoAnalyzer.totalVideos)")
                        .font(.callout.monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .layoutPriority(1)
                    if let started = videoAnalyzer.batchStartedAt {
                        // UI: elapsed clock — ticks on its own via the .timer style.
                        Text(started, style: .timer)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                // LAYOUT: caption and buttons share a row when they fit;
                // otherwise the buttons drop below, left aligned, instead of
                // floating beside a wrapped caption.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        analyzingCaption
                        analyzingButtons
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        analyzingCaption
                        analyzingButtons
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .liquidGlassCard(cornerRadius: 12)
            .padding(.bottom, 8)
        } else if let message = importFeedback.message {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    importFeedback.message = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: 520)
            .liquidGlassCard(cornerRadius: 12)
            .padding(.bottom, 8)
            // Auto-dismiss after a while; a new import resets the clock
            // because the banner view is re-created for the new message.
            .task(id: message) {
                try? await Task.sleep(for: .seconds(8))
                if importFeedback.message == message {
                    importFeedback.message = nil
                }
            }
        } else if analysisPaused && !pausedBannerHidden {
            // UI: shown after the analyzing banner's Cancel, until the user
            // resumes or imports something (which lifts the pause).
            HStack(spacing: 10) {
                Image(systemName: "pause.circle")
                    .foregroundStyle(.secondary)
                // TEXT: paused-analysis banner
                Text("Analysis paused")
                    .font(.callout)
                // BUTTON: resume analysis — picks up the unscanned clips.
                Button("Resume") {
                    let queued = ImportFollowUpScheduler.shared
                        .resumeUnfinishedAnalysis(modelContext: modelContext, userInitiated: true)
                    if !queued {
                        // TEXT: resume found nothing it could scan
                        importFeedback.message = "Nothing left to analyze. Clips on a drive that isn't connected will scan when it's plugged in."
                    }
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .liquidGlassCard(cornerRadius: 12)
            .padding(.bottom, 8)
        }
    }

    private var analyzingCaption: some View {
        // TEXT: analysis reads clips straight off the drive now that
        // import doesn't copy them — unplugging mid-scan strands it.
        Text("Keep the drive plugged in until analysis finishes.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var analyzingButtons: some View {
        HStack(spacing: 12) {
            // BUTTON: pause analysis — scanned clips keep their results;
            // the paused banner's Resume picks up the rest.
            Button("Pause") {
                videoAnalyzer.requestPause()
            }
            // BUTTON: cancel analysis — same stop, but no Resume banner;
            // the rest stays unscanned until a new import or Resume
            // from Settings.
            Button("Cancel") {
                videoAnalyzer.requestCancel()
            }
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .disabled(videoAnalyzer.cancelRequested)
    }

    // MARK: - Empty state

    /// Hero layout shown when no events have been imported. Larger artwork
    /// and a prominent primary action — the top-right toolbar import button
    /// is too small to discover on first launch.
    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "tray.and.arrow.down.fill")
                .font(.system(size: 72))
                .foregroundStyle(.tint)
                .symbolRenderingMode(.hierarchical)
            Text("No events yet")
                .font(.largeTitle.bold())
            Text("Drop in a Tesla Sentry folder from your USB drive. We'll pull every clip, location, and trigger reason in automatically.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                // LAYOUT: minWidth is load-bearing. When macOS measures the
                // window's ideal size (first launch, no saved frame), this
                // text is proposed a degenerate near-zero width; the
                // fixedSize below then reports the height of a maximally
                // wrapped one-character column (~1800pt), the window adopts
                // it, and every launch restores a window taller than the
                // screen — the "everything pushed down / half-hidden tab
                // icons / low map pin" bug. The floor keeps the measured
                // wrap sane; real layouts always offer ≥ 300pt anyway.
                .frame(minWidth: 300, idealWidth: 480, maxWidth: 480)
                .padding(.horizontal, 24)
                // Without this the text truncates to one line ("…locatio…")
                // instead of wrapping when the window is short.
                .fixedSize(horizontal: false, vertical: true)
            #if os(iOS)
            // BUTTON: empty-state import (iOS) — opens the folder picker.
            Button {
                presentImportPicker(.folder)
            } label: {
                Label("Import folder", systemImage: "square.and.arrow.down")
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 6)
            Text("Pick your TeslaCam or SentryClips folder — every event inside is imported automatically.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            // BUTTON: empty-state file fallback (iOS) — for storage providers
            // whose folder picker won't show an "Open" affordance.
            Button("Can't open the folder? Select files instead…") {
                presentImportPicker(.files)
            }
            .font(.footnote)
            // BUTTON: empty-state import help (iOS) — reopens the how-to guide.
            Button("How do I import from a USB drive?") {
                presentImportInstructions()
            }
            .font(.footnote)
            #else
            Button {
                presentImportPicker(.folder)
            } label: {
                Label("Import folder", systemImage: "square.and.arrow.down")
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 6)
            Text("You can also tap the import icon in the top-right corner anytime.")
                .font(.caption)
                .foregroundStyle(.tertiary)
            #endif
        }
        // Centers the hero on its own (default .center alignment) — no
        // Spacers needed, and Spacers here inflate the ideal-height answer
        // the macOS window sizes itself by.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Populated content

    /// Smart-filter bar is rendered above the list/empty-results pane so it
    /// stays visible (and tappable) when a chip filters to zero results —
    /// otherwise the user has no way to undo the filter. The empty-results
    /// pane is stretched to .infinity so the chip bar stays pinned at the
    /// top (matching List's greedy fill); without that, the VStack
    /// shrink-wraps and the chips drift toward the screen's center.
    private var populatedContent: some View {
        VStack(spacing: 0) {
            EventsSmartFilterBar(state: filterState)
            aiSearchBanner
            if filteredEvents.isEmpty {
                // A natural-language query usually has zero keyword matches,
                // so mid-search the pane would read as "No Results" — show the
                // searching state front and center instead.
                if filterState.aiIsSearching {
                    aiSearchingPlaceholder
                } else {
                    ContentUnavailableView.search
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                listBody
            }
        }
        // Presenter for the context menu's Quick Look — anchored here so it
        // survives the menu's dismissal.
        .quickLookPreview($quickLookURL)
        // Clip-action failure alert — anchored here (not in the menu) so it
        // survives the menu's dismissal.
        .alert("Can't read footage", isPresented: Binding(
            get: { shareWarning != nil },
            set: { if !$0 { shareWarning = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(shareWarning ?? "")
        }
    }

    /// Status row for the Return-triggered AI search: progress while the two
    /// model calls run, then explicit "AI results" framing — the results are
    /// model-ranked and can be wrong, so the label plus a one-tap way back to
    /// keyword matches is the mitigation. Also hosts the unavailability
    /// notice so Return always answers visibly (2.1a).
    @ViewBuilder
    private var aiSearchBanner: some View {
        // While keyword matches are still visible the in-flight state is this
        // compact row; with zero visible rows it moves into the content pane
        // (aiSearchingPlaceholder) so the screen never looks empty mid-search.
        if filterState.aiIsSearching && !filteredEvents.isEmpty {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                // TEXT: AI search in-flight banner
                Text("Searching with AI…")
                    .font(.callout)
                // BUTTON: cancel AI search
                Button("Cancel") {
                    aiSearchTask?.cancel()
                    filterState.clearAISearch()
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if filterState.aiResultIDs != nil {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.tint)
                // TEXT: AI results banner
                Text("AI results for “\(filterState.aiQuery)” — \(filteredEvents.count)")
                    .font(.callout)
                    .lineLimit(1)
                // BUTTON: back to plain keyword matching
                Button("Show keyword matches") {
                    filterState.clearAISearch()
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let notice = filterState.aiNotice {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                // TEXT: AI search unavailable notice
                Text(notice)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    filterState.clearAISearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Centered stand-in for the empty-results pane while the AI search runs.
    private var aiSearchingPlaceholder: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            // TEXT: AI search in-flight placeholder
            Text("Searching with AI…")
                .font(.headline)
            // BUTTON: cancel AI search (placeholder variant)
            Button("Cancel") {
                aiSearchTask?.cancel()
                filterState.clearAISearch()
            }
            .buttonStyle(.borderless)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var listBody: some View {
        if selection.isSelecting {
            List(selection: $selection.selectedIDs) { rows }
                .listStyle(.inset)
        } else {
            List { rows }
                .listStyle(.inset)
        }
    }

    @ViewBuilder
    private var rows: some View {
        ForEach(filteredEvents) { event in
            let row = EventRow(event: event)
                .tag(event.persistentModelID)
                .contentShape(Rectangle())
                .contextMenu {
                    EventRowContextMenu(
                        event: event,
                        quickLookURL: $quickLookURL,
                        shareWarning: $shareWarning,
                        onRename: { beginRename(event) },
                        onDelete: { pendingDeletion = [event] }
                    )
                }
            if selection.isSelecting {
                // No tap gesture in select mode — a row-level gesture eats
                // the clicks the List needs for its selection handling
                // (plain click, cmd-click, shift-click all dead-ended).
                row
            } else {
                row.onTapGesture { path.append(event) }
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if hasAnyEvents {
            #if os(iOS)
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(selection.isSelecting ? "Done" : "Select") {
                    if selection.isSelecting { selection.clear() }
                    else { selection.isSelecting = true }
                }
            }
            #else
            ToolbarItem {
                Button(selection.isSelecting ? "Done selecting" : "Select") {
                    if selection.isSelecting { selection.clear() }
                    else { selection.isSelecting = true }
                }
            }
            #endif

            if selection.isSelecting && !selection.selectedIDs.isEmpty {
                // macOS collapses toolbar labels to icon-only by default, and
                // the bare glyphs read ambiguously (the keep icon was mistaken
                // for import) — force title + icon on the Mac.
                ToolbarItem {
                    // BUTTON: bulk Keep on Device — outcome lands in the
                    // shared banner, so the tap always answers (2.1a).
                    Button {
                        runKeepSelected()
                    } label: {
                        Label("Keep on Device (\(selection.selectedIDs.count))",
                              systemImage: "square.and.arrow.down.on.square")
                        #if os(macOS)
                        .labelStyle(.titleAndIcon)
                        #endif
                    }
                }
                ToolbarItem {
                    Button {
                        runExport()
                    } label: {
                        Label("Export (\(selection.selectedIDs.count))",
                              systemImage: "square.and.arrow.up.on.square")
                        #if os(macOS)
                        .labelStyle(.titleAndIcon)
                        #endif
                    }
                }
                ToolbarItem {
                    // BUTTON: delete selected — confirmed via the shared dialog.
                    Button(role: .destructive) {
                        pendingDeletion = selection.resolveSelected(from: events)
                    } label: {
                        Label("Delete (\(selection.selectedIDs.count))",
                              systemImage: "trash")
                        #if os(macOS)
                        .labelStyle(.titleAndIcon)
                        #endif
                    }
                }
            }

            EventsFilterMenu(
                favoritesOnly: $filterState.favoritesOnly,
                showArchived: $filterState.showArchived,
                tagFilter: $filterState.tagFilter,
                behaviorFilter: $filterState.behaviorFilter,
                sortMode: $filterState.sortMode
            )
        }
        EventsImportToolbar(
            present: { presentImportPicker($0) },
            presentPhotos: { showPhotosPicker = true },
            showHelp: { presentImportInstructions() }
        )
    }

    // MARK: - Import picker

    /// Sets the picker mode before presenting so the shared fileImporter shows
    /// the right panel (folder vs multi-file) for whichever button was tapped.
    /// On iOS the first-ever import detours through the instructions sheet,
    /// whose continue button lands back here with the same mode.
    private func presentImportPicker(_ mode: ImportPickerMode) {
        #if os(iOS)
        if !hasSeenImportInstructions {
            hasSeenImportInstructions = true
            presentImportInstructions(continueMode: mode)
            return
        }
        #endif
        importPickerMode = mode
        showImportPicker = true
    }

    /// Opens the how-to sheet; its "Continue to import" resumes the picker in
    /// the given mode via the sheet's onDismiss.
    private func presentImportInstructions(continueMode: ImportPickerMode = .folder) {
        instructionsContinueMode = continueMode
        showImportInstructions = true
    }

    // MARK: - Rename

    /// Pre-fills the draft with the current display name so users edit from a
    /// familiar baseline, then opens the rename alert.
    private func beginRename(_ event: Event) {
        let original = event.reason.isEmpty ? "" : EventSummarizer.humanizeReason(event.reason)
        renameDraft = event.customName.isEmpty ? original : event.customName
        renamingEvent = event
    }

    /// Treat blank or "matches the auto-generated label" as "no custom name"
    /// so we don't shadow future humanizeReason changes with a frozen copy.
    private func commitRename() {
        guard let event = renamingEvent else { return }
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = event.reason.isEmpty ? "" : EventSummarizer.humanizeReason(event.reason)
        event.customName = (trimmed.isEmpty || trimmed == original) ? "" : trimmed
        renamingEvent = nil
    }

    // MARK: - Delete

    /// Runs after the confirmation dialog. Also clears any selection so the
    /// toolbar count doesn't reference rows that no longer exist.
    private func commitDeletion() {
        EventDeleter.delete(events: pendingDeletion, modelContext: modelContext)
        pendingDeletion = []
        selection.clear()
    }

    // MARK: - Keep on device (bulk)

    /// Copy every selected event's footage into the app. Failures (drive
    /// unplugged, disk full) are summarized in the banner instead of stopping
    /// at the first event, so one unreachable clip doesn't sink the batch.
    private func runKeepSelected() {
        let selected = selection.resolveSelected(from: events)
        selection.clear()
        guard !selected.isEmpty else { return }
        Task { @MainActor in
            var kept = 0
            var failed = 0
            for event in selected where !event.keptOnDevice {
                do {
                    try await EventFootageKeeper.keep(event: event, modelContext: modelContext)
                    kept += 1
                } catch {
                    failed += 1
                }
            }
            let alreadyKept = selected.count - kept - failed
            // TEXT: bulk-keep result banner
            var text = "Saved footage for \(kept) event\(kept == 1 ? "" : "s") on this device."
            if alreadyKept > 0 { text += " \(alreadyKept) already saved." }
            if failed > 0 { text += " \(failed) couldn't be saved — plug in the drive they came from, check free space, and try again." }
            ImportFeedback.shared.message = text
        }
    }

    // MARK: - AI search

    /// Runs the two-stage natural-language search over the current query
    /// results. Candidates are snapshotted on the main actor first (SwiftData
    /// models can't cross actors); the unstructured Task keeps running even
    /// if this root is re-created, and the stale guard drops results that
    /// land after the query text changed.
    private func startAISearch() {
        let query = filterState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !events.isEmpty else { return }
        guard EventNLSearcher.isAvailable else {
            // Return must answer visibly even when the model can't run.
            filterState.aiNotice = EventNLSearcher.unavailabilityExplanation
            return
        }
        aiSearchTask?.cancel()
        filterState.aiIsSearching = true
        filterState.aiNotice = nil
        filterState.aiResultIDs = nil
        let candidates = EventNLSearcher.makeCandidates(events: events, query: query)
        aiSearchTask = Task { @MainActor in
            let ordered = await EventNLSearcher.search(query: query, candidates: candidates)
            let current = filterState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Task.isCancelled, current == query else { return }
            filterState.aiResultIDs = ordered
            filterState.aiQuery = query
            filterState.aiIsSearching = false
        }
    }

    // MARK: - Export

    private func runExport() {
        let selected = selection.resolveSelected(from: events)
        guard !selected.isEmpty else { return }
        exportProgress = 0
        exportLabel = "Preparing…"
        exportInProgress = true
        exportedZipURL = nil
        exportWarning = nil

        Task { @MainActor in
            do {
                let result = try await EventExporter.export(
                    events: selected,
                    modelContext: modelContext,
                    progress: { p, label in
                        exportProgress = p
                        exportLabel = label
                    }
                )
                var warnings: [String] = []
                if !result.eventsWithoutClips.isEmpty {
                    let n = result.eventsWithoutClips.count
                    warnings.append("\(n) event\(n == 1 ? " has" : "s have") no matching videos, so \(n == 1 ? "its folder" : "their folders") in the zip contain\(n == 1 ? "s" : "") only metadata: \(result.eventsWithoutClips.joined(separator: "; "))")
                }
                if !result.skippedClips.isEmpty {
                    let n = result.skippedClips.count
                    warnings.append("\(n) file\(n == 1 ? "" : "s") couldn't be read and \(n == 1 ? "is" : "are") missing from the zip — is the source drive still connected? Missing: \(result.skippedClips.joined(separator: ", "))")
                }
                if !result.pdfFailures.isEmpty {
                    let n = result.pdfFailures.count
                    warnings.append("\(n) evidence report\(n == 1 ? "" : "s") couldn't be generated — the affected folder\(n == 1 ? " still contains its" : "s still contain their") clips and event.json: \(result.pdfFailures.joined(separator: ", "))")
                }
                exportWarning = warnings.isEmpty ? nil : warnings.joined(separator: "\n\n")
                exportedZipURL = result.zipURL
                exportLabel = "Done"
            } catch {
                exportLabel = "Failed: \(error.localizedDescription)"
            }
        }
    }
}

#Preview {
    EventsListView()
}

// MARK: - Cross-view navigation

/// NAV: action that pushes an Event onto the events-tab navigation stack.
struct OpenEventAction {
    var callback: (Event) -> Void
    func callAsFunction(_ event: Event) { callback(event) }
}

extension EnvironmentValues {
    @Entry var openEvent: OpenEventAction = OpenEventAction { _ in }
}
