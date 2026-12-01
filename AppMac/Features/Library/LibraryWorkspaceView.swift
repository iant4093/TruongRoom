import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Library workspace (document 33): left Navigator/Folders/Collections and Import, center
/// grid with a filter bar and status footer, right Quick Info, bottom filmstrip. S03 adds
/// import and the virtualized grid; S05a flags, ratings and labels; S19a the filter bar, sort
/// orders, the thumbnail-size slider and the Library filmstrip; S19b the Catalog, Folders and
/// Collections panels; S19c the right panel's Keywording, Keyword List and Metadata sections; S20d
/// the loupe (``LibraryLoupeView``) over the grid.
struct LibraryWorkspaceView: View {
    let contentWidth: CGFloat
    let catalogSummary: CatalogSummary?
    let library: LibraryController
    let imports: ImportController
    /// S05a: the save state (flags/ratings/labels are saved from the Library too).
    let edits: DurableEditController
    /// S07: background preview building (footer progress with Pause and Cancel; ADR-044).
    let previews: PreviewBuildController
    @FocusState private var filterFocused: Bool

    var body: some View {
        let widths = LayoutMetrics.sidebarWidths(forContentWidth: contentWidth)
        WorkspaceScaffold(
            leftWidth: widths.left,
            rightWidth: widths.right,
            bottomHeight: LayoutMetrics.filmstripHeight,
            leftID: RegionID(identifier: "library.left", label: "Library left panel"),
            centerID: RegionID(identifier: "library.center", label: "Photo grid"),
            rightID: RegionID(identifier: "library.right", label: "Library right panel"),
            bottomID: RegionID(identifier: "library.filmstrip", label: "Filmstrip")
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    PanelSection(title: "Navigator", emptyText: "No photo preview yet")
                    // S19b: Catalog, Folders and Collections in Lightroom order (document 33).
                    if let sources = library.sources {
                        SourcesPanelView(sources: sources)
                    }
                    ImportPanelView(imports: imports, catalogSummary: catalogSummary)
                }
            }
        } center: {
            VStack(spacing: 0) {
                // `\` hides the bar; a hidden bar keeps filtering and the footer says "filtered".
                // ⌘F shows it again before it focuses the text field.
                if library.filterBarVisible {
                    FilterBarView(library: library, filterFocused: $filterFocused)
                    Divider()
                    // "Metadata ▾": Date, Camera, Lens, ISO Speed, Focal Length (hidden with the bar).
                    if library.metadataBrowserVisible {
                        MetadataBrowserView(library: library)
                        Divider()
                    }
                }
                gridRegion
                    .background(Theme.contentBackground)
                Divider()
                footer
            }
            .onChange(of: library.filterFocusRequest) { _, _ in
                // ⌘F: the controller showed the bar in this same update. With the bar already shown the field takes
                // focus now; a bar hidden by \ is only inserted by this update, and SwiftUI drops a focus request for a
                // field that is not in the window yet (lease 12, S19a RU-2: ⌘F after \ left the field unfocused), so
                // the request is made again on the next turn of the main loop, once the field exists.
                filterFocused = true
                DispatchQueue.main.async { filterFocused = true }
            }
        } right: {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    QuickInfoView(
                        descriptor: library.focusedDescriptor,
                        metadata: quickInfoMetadata
                    )
                    // S19c: Keywording, Keyword List and Metadata (Lightroom's right-panel order).
                    if let panel = library.metadataPanel, catalogSummary != nil {
                        KeywordingPanelView(panel: panel)
                        KeywordListView(panel: panel)
                        MetadataPanelView(panel: panel, edits: edits)
                    }
                }
            }
        } bottom: {
            // S19a: the Library's own strip of the displayed (filtered, sorted) order. No SwiftUI
            // accessibility modifier here: the AppKit strip ("library.filmstripScroll") exposes
            // its items itself; the scaffold's "library.filmstrip" region contains it.
            if catalogSummary != nil, library.support == .supported, library.loadError == nil {
                HostedAppKitView(view: library.filmstrip.scrollView)
            } else {
                EmptyRegionMessage("No photos to show in the filmstrip")
            }
        }
    }

    @ViewBuilder
    private var gridRegion: some View {
        if let catalogSummary {
            if let error = library.loadError {
                EmptyRegionMessage("The Library could not be shown", detail: error)
                    .accessibilityIdentifier("library.emptyState")
            } else if library.support == .needsMigration {
                EmptyRegionMessage(
                    "“\(catalogSummary.displayName)” needs a format upgrade to show photos",
                    detail: "Upgrading requires a verified backup, which is not available in this build. The catalog was not changed."
                )
                .accessibilityIdentifier("library.emptyState")
            } else if library.support == .unsupportedSchema {
                EmptyRegionMessage(
                    "“\(catalogSummary.displayName)” was created by a newer TruongRoom",
                    detail: "This build cannot show its photos. The catalog was not changed."
                )
                .accessibilityIdentifier("library.emptyState")
            } else if library.sourceIsEmpty {
                // S19b: a source without photos says so (never the "import photos" hint of an
                // empty catalog, and never a silent empty grid).
                EmptyRegionMessage(
                    "\(library.sourceTitle): no photos",
                    detail: library.emptySourceText ?? "This source holds no photos."
                )
                .accessibilityIdentifier("library.emptySource")
            } else if library.photoCount == 0, !library.filterHidesEverything {
                EmptyRegionMessage(
                    "“\(catalogSummary.displayName)” has no photos yet",
                    detail: catalogSummary.mode.isWritable
                        ? "Import photos with File ▸ Import Photos… (⌘⇧I)."
                        : "This catalog is open read-only, so photos cannot be imported."
                )
                .accessibilityIdentifier("library.emptyState")
            } else {
                // The grid stays in place when a filter matches nothing; the message lies over it,
                // so "no match" is never mistaken for an empty catalog (S19 brief section 4).
                ZStack {
                    LibraryGridRepresentable(grid: library.grid)
                    // S20d: the loupe lies over the grid, which stays in place (selection and scroll kept).
                    if let loupe = library.loupe, loupe.isVisible {
                        LibraryLoupeView(loupe: loupe)
                    }
                    if library.filterHidesEverything {
                        VStack(spacing: 10) {
                            EmptyRegionMessage(
                                "No photos match the filter",
                                detail: "\(library.filterSummary). \(library.totalCount.formatted()) photos are hidden."
                            )
                            .frame(maxHeight: 90)
                            Button("Turn Filters Off (⌘L)") { library.setFiltersEnabled(false) }
                                .accessibilityIdentifier("library.noMatches.filtersOff")
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Theme.contentBackground)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("library.noMatches")
                    }
                }
            }
        } else {
            EmptyRegionMessage(
                "No catalog open",
                detail: "Create one with File ▸ New Catalog… or open one with File ▸ Open Catalog… (⌘O)."
            )
            .accessibilityIdentifier("library.emptyState")
        }
    }

    /// The focused photo's shown flag/rating/label (a prediction while saving).
    private var quickInfoMetadata: PhotoMetadata? {
        _ = library.metadataRevision
        _ = edits.metadataRevision
        guard let focused = library.selection.focused, library.focusedDescriptor != nil else { return nil }
        return library.displayedMetadata(focused)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            // "312 of 10000 photos · filtered" while a filter rule is applied, else "98 photos".
            Text(library.photoCountText)
                .lineLimit(1)
                .fixedSize()
                .accessibilityIdentifier("library.photoCount")
                .accessibilityValue("\(library.photoCount)")
            displayedFacts
            if let notice = library.metadataNotice {
                Text(notice)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("library.metadataNotice")
                    .accessibilityValue(notice)
            }
            if let notice = library.sourceNotice {
                Text(notice)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                    .help(notice)
                    .accessibilityIdentifier("library.sourceNotice")
                    .accessibilityValue(notice)
            }
            if let notice = library.filterNotice {
                Text(notice)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("library.filterNotice")
                    .accessibilityValue(notice)
                Button("Dismiss") { library.dismissFilterNotice() }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("library.filterNotice.dismiss")
            }
            Text(library.selectionStatus)
                .accessibilityIdentifier("library.selectionStatus")
                .accessibilityValue(library.selectionStatus)
            Text(library.focusedDescriptor?.fileName ?? "")
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("library.focusedItem")
                .accessibilityValue(library.selection.focused?.description ?? "none")
            if let feedback = library.metadataFeedback {
                Text(feedback)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("library.metadataFeedback")
                    .accessibilityValue(feedback)
            }
            Spacer(minLength: 0)
            // S05a: the save state in Library (the toolbar shows the same text).
            Text(edits.saveState.text)
                .accessibilityIdentifier("library.saveState")
                .accessibilityLabel(edits.saveState.text)
                .accessibilityValue(edits.saveState.accessibilityValue)
            PreviewBuildFooter(previews: previews)
            Text(library.thumbnailNote)
                .lineLimit(1)
                .foregroundStyle(.tertiary)
                .help("Grid thumbnails are the previews your camera embedded in each file, or a rendered preview of the saved state once the photo was rendered in Develop. Unsaved edits never appear here.")
                .accessibilityIdentifier("library.thumbnailNote")
                .accessibilityValue(library.thumbnailNote)
            // S19a: thumbnail size, 96–256 pt (document 33 footer "thumb size").
            Slider(
                value: Binding(get: { library.thumbnailSide }, set: { library.setThumbnailSide($0) }),
                in: Double(LibraryGridViewController.itemSideRange.lowerBound)...Double(LibraryGridViewController.itemSideRange.upperBound)
            )
            .controlSize(.mini)
            .frame(width: 90)
            .help("Thumbnail size")
            // The slider keeps its own accessibility value (a position UI automation can set);
            // the size in points is the fact `library.thumbnailSide`.
            .accessibilityIdentifier("library.thumbnailSize")
            .accessibilityLabel("Thumbnail size")
        }
        .font(Theme.secondaryFont)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(Theme.panelBackground)
    }

    /// What exactly is displayed, as accessibility values without visible text (S19a; the
    /// verifier's oracle V94 reads them): the total before the filter, the SHA-256 of the
    /// displayed variant IDs in order, the source, the applied sort and the filter summary.
    private var displayedFacts: some View {
        HStack(spacing: 0) {
            fact("library.totalCount", "Photos before the filter", "\(library.totalCount)")
            fact("library.displayedDigest", "Displayed photo list digest", library.displayedDigest)
            fact("library.source", "Library source", library.source.storedValue)
            fact("library.sourceName", "Library source name", library.sourceTitle)
            fact("library.displayedSort", "Displayed sort order", library.displayedSort.storedValue)
            fact("library.filterSummary", "Filter", library.filterSummary)
            fact("library.filtered", "Filter applied", library.displayedIsFiltered ? "filtered" : "unfiltered")
            fact("library.thumbnailSide", "Thumbnail size in points", "\(Int(library.thumbnailSide))")
            fact("library.displayedGeneration", "Displayed list generation", "\(library.displayed.generation)")
            fact("library.facetsGeneration", "Metadata column counts generation", "\(library.facetsGeneration)")
        }
    }

    private func fact(_ identifier: String, _ label: String, _ value: String) -> some View {
        Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(label)
            .accessibilityValue(value)
    }
}

/// "Building previews 34/98 · Pause · Cancel" (ADR-044 item 2). It pauses on its own while you
/// edit ("Previews waiting … (editing)") and resumes 1 s after the last input; "Preview cache full
/// (N of M)" stops it (ADR-044 item 1). The accessibility value is the progress for the UI tests.
struct PreviewBuildFooter: View {
    let previews: PreviewBuildController

    var body: some View {
        if previews.isVisible {
            HStack(spacing: 6) {
                // Fixed width while the count grows (monospaced digits, the widest count reserved), so
                // the buttons after it stay where they are. The whole group keeps its ideal width: a
                // partly flexible group is offered an equal share of the footer first, which
                // truncated the buttons to "P…" and "Ca…" (seen in the S07 real-use screenshots).
                ZStack(alignment: .leading) {
                    Text(previews.widestText).lineLimit(1).monospacedDigit().hidden().accessibilityHidden(true)
                    Text(previews.text)
                        .lineLimit(1)
                        .monospacedDigit()
                        .accessibilityIdentifier("library.previews")
                        .accessibilityLabel(previews.text)
                        .accessibilityValue(previews.progress.accessibilityValue)
                }
                if previews.canPause {
                    Button("Pause") { previews.pause() }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("library.previews.pause")
                }
                if previews.canResume {
                    Button("Resume") { previews.resume() }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("library.previews.resume")
                }
                if previews.canRetry {
                    Button("Retry") { previews.retry() }
                        .buttonStyle(.link)
                        .help("Free space in the preview cache first; previews already built are kept.")
                        .accessibilityIdentifier("library.previews.retry")
                }
                if previews.canCancel {
                    Button("Cancel") { previews.cancel() }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("library.previews.cancel")
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .help("Rendered previews (1024 and 256 px) are built in the background after import. Building waits while you edit and while an export runs.")
        }
    }
}

/// Hosts the controller-owned AppKit grid; the same scroll view instance is re-parented on
/// every workspace switch, so scroll position and selection survive.
struct LibraryGridRepresentable: NSViewRepresentable {
    let grid: LibraryGridViewController

    func makeNSView(context: Context) -> NSScrollView {
        grid.scrollView.removeFromSuperview()
        // Once the scroll view is in the window again, the focused photo is brought into view (it may have changed in
        // Develop, and re-parenting does not keep the clip view's position reliably).
        DispatchQueue.main.async { [grid] in grid.revealFocused() }
        return grid.scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}

/// Quick Info for the focused photo (metadata-declared values; C-6). S05a adds read-only
/// Flag, Rating and Label rows (document 33); editing them is the S19 metadata panel.
struct QuickInfoView: View {
    let descriptor: VariantDescriptor?
    var metadata: PhotoMetadata?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Quick Info")
            if let descriptor {
                VStack(alignment: .leading, spacing: 4) {
                    row("File", descriptor.fileName)
                    row("Captured", descriptor.captureTime.flatMap(FloatingCaptureTime.display(milliseconds:)) ?? "Unknown")
                    row("Camera", descriptor.camera ?? "Unknown")
                    row("Lens", descriptor.lens ?? "No lens data")
                    row("Size", "\(descriptor.width) × \(descriptor.height) (declared by the file)")
                    if descriptor.availability != .available { row("Status", "Offline") }
                    if let metadata {
                        row("Flag", metadata.pick.displayName)
                        row("Rating", metadata.rating.stars == 0 ? "None" : "\(metadata.rating.starText) (\(metadata.rating.stars) of 5)")
                        row("Label", metadata.colorLabel.displayName)
                    }
                }
                .font(Theme.secondaryFont)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("library.quickInfo")
            } else {
                Text("No photo selected")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            Divider()
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
            Text(value).lineLimit(2).truncationMode(.middle)
        }
    }
}
