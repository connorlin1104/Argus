//
//  ImportScopeSheet.swift
//  Argus
//
//  Asked right after the user picks a folder, before the import starts:
//  how far back to import. Clips outside the chosen range are never probed,
//  which is what makes a scoped import of a months-deep SSD fast.
//
//  Layout: a short looping guide video on top, four big choice tiles
//  (Everything / Last week / Last month / Pick dates), and one Import button
//  pinned at the bottom. Choose first, then confirm, so a stray tap never
//  starts an import. Cancel just dismisses without importing.
//  Search keywords: UI:import-scope, TEXT:import-scope
//

import SwiftUI

struct ImportScopeSheet: View {
    @Environment(\.dismiss) private var dismiss

    /// Name of the folder that's about to be imported, for the header.
    let folderName: String
    /// The picked folder itself, for the disk-size estimate; nil (previews)
    /// just hides the size labels.
    var folderURL: URL? = nil
    /// Called with the chosen window; the parent starts the import from its
    /// onDismiss so the sheet and the banner never race.
    let onChoose: (ImportScope) -> Void

    // VIDEO: bundle name of the guide clip shown at the top. Drop
    // `import-scope.mp4` into the Argus/ folder and it plays automatically.
    static let guideVideo = "import-scope"

    /// The four tiles. Order here is the order on screen.
    private enum Choice: CaseIterable, Identifiable {
        case lastWeek, lastMonth, everything, custom
        var id: Self { self }

        var title: String {
            switch self {
            case .lastWeek: "Last week"
            case .lastMonth: "Last month"
            case .everything: "Everything"
            case .custom: "Pick dates"
            }
        }

        var symbol: String {
            switch self {
            case .lastWeek: "calendar.badge.clock"
            case .lastMonth: "calendar"
            case .everything: "tray.full"
            case .custom: "calendar.badge.plus"
            }
        }
    }

    // TUNING: the tile selected when the sheet opens.
    @State private var choice: Choice = .lastWeek
    /// Pick-dates defaults: the last week, ending today.
    @State private var customStart = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var customEnd = Date()

    /// Per-directory clip sizes, scanned once off the main actor when the
    /// sheet appears; nil while the scan is still running (or unavailable).
    @State private var directorySizes: [ImportSizeEstimator.DirectorySize]? = nil

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    GuideVideoView(resource: Self.guideVideo)

                    // TEXT: folder being imported
                    Label(folderName, systemImage: "folder.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    tiles

                    if choice == .custom {
                        datePickers
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    // TEXT: the one line of reassurance (was a paragraph).
                    Text("Nothing is copied, so importing is quick. You can always import again with a wider range.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                .padding()
                .animation(.snappy, value: choice)
            }
            .safeAreaInset(edge: .bottom) { importButton }
            .navigationTitle("What to import?")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task { await scanFolderSizes() }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 600)
        #endif
    }

    // MARK: Pieces

    private var tiles: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12)],
                  spacing: 12) {
            ForEach(Choice.allCases) { item in
                tile(item)
            }
        }
    }

    // BUTTON: scope tile — selects, doesn't import.
    private func tile(_ item: Choice) -> some View {
        let selected = choice == item
        return Button {
            choice = item
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: item.symbol)
                    .font(.title2)
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Spacer(minLength: 0)
                Text(item.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                // TEXT: per-tile disk size (blank for Pick dates; the
                // Import button shows the live size for the picked range).
                Text(item == .custom ? " " : (sizeLabel(for: scope(for: item)) ?? " "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, minHeight: 104, alignment: .leading)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(selected ? AnyShapeStyle(.tint.opacity(0.15))
                                   : AnyShapeStyle(.fill.tertiary))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear),
                                  lineWidth: 2)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var datePickers: some View {
        VStack(spacing: 10) {
            DatePicker("From", selection: $customStart,
                       in: ...customEnd, displayedComponents: .date)
            Divider()
            DatePicker("To", selection: $customEnd,
                       in: customStart...Date.distantFuture, displayedComponents: .date)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.fill.tertiary)
        )
    }

    // BUTTON: the only thing that starts an import.
    private var importButton: some View {
        Button {
            onChoose(currentScope)
            dismiss()
        } label: {
            VStack(spacing: 2) {
                Text("Import").font(.headline)
                if let size = sizeLabel(for: currentScope) {
                    // TEXT: footage size for the current choice
                    Text("\(size) of footage")
                        .font(.caption)
                        .opacity(0.85)
                        .monospacedDigit()
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: Logic

    private var currentScope: ImportScope { scope(for: choice) }

    private func scope(for item: Choice) -> ImportScope {
        switch item {
        case .lastWeek: .lastDays(7)
        case .lastMonth: .lastDays(30)
        case .everything: .everything
        case .custom: .custom(start: customStart, end: customEnd)
        }
    }

    /// Sum the folder's clip sizes off the main actor. Metadata-only, but a
    /// slow USB storage provider can still take a moment — the labels simply
    /// appear once the scan lands.
    private func scanFolderSizes() async {
        guard let folderURL, directorySizes == nil else { return }
        directorySizes = await Task.detached(priority: .userInitiated) {
            ImportSizeEstimator.scan(url: folderURL)
        }.value
    }

    /// "1.2 GB"-style disk cost for one scope; nil while the scan is running
    /// (or when the sheet has no folder, as in previews).
    private func sizeLabel(for scope: ImportScope) -> String? {
        guard let directorySizes else { return nil }
        let bytes = ImportSizeEstimator.bytes(for: scope, sizes: directorySizes)
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

#Preview {
    ImportScopeSheet(folderName: "TeslaCam", onChoose: { _ in })
}
