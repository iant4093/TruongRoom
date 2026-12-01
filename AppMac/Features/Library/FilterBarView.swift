import AppKit
import PhotoApplication
import PhotoDomain
import SwiftUI

/// The Library filter bar (S19a; S19 brief section 4; documents 02/33): text, flag toggles,
/// stars with ≥/=/≤, label chips with their letters, Edited, Offline and file type, then the
/// sort order and Filters On/Off. Every control changes ``LibraryController``'s filter state,
/// which asks the catalog for the filtered list; nothing here knows about SQL.
///
/// Width: with room (about 850 pt, the center at 1440×900) flags, stars and labels are direct
/// toggles and Edited, Offline and file type sit in "More"; in a narrower center (1280×800) all
/// attributes collapse into one "Attributes" menu instead of wrapping or disappearing (UI-QA,
/// document 33). `ViewThatFits` picks the widest arrangement that fits. "Metadata ▾" (both
/// arrangements) shows the column browser (``MetadataBrowserView``).
///
/// Nothing is color-only: a label chip shows its letter, an active toggle has a filled
/// background and reports "on" as its accessibility value.
struct FilterBarView: View {
    let library: LibraryController
    var filterFocused: FocusState<Bool>.Binding

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(inlineAttributes: true)
            bar(inlineAttributes: false)
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Theme.panelBackground)
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("library.filterBar")
                .accessibilityLabel("Filter bar")
                .accessibilityValue(library.filtersEnabled ? "filters on" : "filters off")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.filterBar.group")
        .accessibilityLabel("Filter bar")
    }

    /// Without an open catalog there is nothing to filter or sort: the attribute, sort and
    /// Filters controls are disabled and the text field says so (it still accepts typing, so
    /// plain keys never switch the workspace from inside it; S01 R4).
    private var hasCatalog: Bool { library.catalogSummary != nil }

    private func bar(inlineAttributes: Bool) -> some View {
        HStack(spacing: 6) {
            textField
            Group {
                if inlineAttributes {
                    flagToggles
                    ratingControls
                    labelChips
                    moreMenu
                } else {
                    attributesMenu
                }
                metadataToggle
                if !library.filter.keywords.isEmpty { keywordChip }
                Spacer(minLength: 4)
                sortControls
                filtersToggle
            }
            .disabled(!hasCatalog)
        }
        .font(Theme.secondaryFont)
    }

    // MARK: Text

    /// While the field has focus, plain keys (G, D, P, 0–9, `\`) type text; Return applies at
    /// once, Escape leaves the field without clearing it (S19 brief section 4).
    private var textField: some View {
        TextField(
            "Filter",
            text: Binding(get: { library.filter.text }, set: { library.setFilterText($0) }),
            prompt: Text(hasCatalog ? "Filter text" : "Filter (no catalog open)")
        )
        .textFieldStyle(.roundedBorder)
        .frame(width: 150)
        .focused(filterFocused)
        .writingToolsBehavior(.disabled)
        .onExitCommand { filterFocused.wrappedValue = false }
        .onSubmit {
            library.commitFilterText()
            filterFocused.wrappedValue = false
        }
        .help("Shows photos whose file name, camera, lens, title, caption or keywords contain this text (⌘F)")
        .accessibilityIdentifier("library.filterField")
        .accessibilityLabel(hasCatalog ? "Filter photos by file name, camera, lens, title, caption or keywords" : "Filter photos (no catalog open: nothing to filter)")
    }

    // MARK: Keyword (S19c)

    /// The keyword filter set from the Keyword List's arrow; a click clears it.
    private var keywordChip: some View {
        let name = library.keywordFilterName ?? (library.filter.keywords.count == 1 ? "Keyword" : "\(library.filter.keywords.count) keywords")
        return Button {
            library.setKeywordFilter([])
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "tag")
                Text(name).lineLimit(1)
                Image(systemName: "xmark")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help("Showing photos with this keyword (or a keyword inside it). Click to clear.")
        .accessibilityIdentifier("library.filter.keyword")
        .accessibilityLabel("Keyword filter")
        .accessibilityValue(name)
    }

    // MARK: Attributes, inline

    private var flagToggles: some View {
        HStack(spacing: 2) {
            ForEach([Pick.picked, .unflagged, .rejected], id: \.self) { pick in
                FilterToggle(
                    identifier: "library.filter.flag.\(pick.storedValue)", label: pick.displayName, isOn: library.filter.picks.contains(pick),
                    help: "Show \(pick.displayName.lowercased()) photos"
                ) {
                    library.togglePick(pick)
                } content: {
                    Image(systemName: Self.symbol(pick))
                }
            }
        }
    }

    private static func symbol(_ pick: Pick) -> String {
        switch pick {
        case .picked: "flag.fill"
        case .unflagged: "flag"
        case .rejected: "xmark.circle"
        }
    }

    private var ratingControls: some View {
        HStack(spacing: 1) {
            Menu {
                comparisonItems
                Divider()
                unratedItem
            } label: {
                Text(library.filter.ratingComparison.symbol)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Rating is at least, exactly or at most the chosen stars")
            .accessibilityIdentifier("library.filter.ratingComparison")
            .accessibilityLabel("Rating comparison")
            .accessibilityValue(library.filter.ratingComparison.rawValue)
            ForEach(1...5, id: \.self) { stars in
                let active = (library.filter.rating?.stars ?? 0) >= stars
                Button {
                    library.setRating(try? Rating(stars))
                } label: {
                    Image(systemName: active ? "star.fill" : "star")
                        .frame(width: 16, height: 20)
                }
                .buttonStyle(.borderless)
                .help("\(stars) star\(stars == 1 ? "" : "s") (again to clear the rating filter)")
                .accessibilityIdentifier("library.filter.rating.\(stars)")
                .accessibilityLabel("\(stars) star\(stars == 1 ? "" : "s")")
                .accessibilityValue(library.filter.rating?.stars == stars ? "on" : "off")
            }
        }
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("library.filter.rating")
                .accessibilityLabel("Rating filter")
                .accessibilityValue(library.filter.rating.map { "\(library.filter.ratingComparison.rawValue) \($0.stars)" } ?? "any")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.filter.rating.group")
        .accessibilityLabel("Rating filter")
    }

    @ViewBuilder private var comparisonItems: some View {
        ForEach(LibraryRatingComparison.allCases, id: \.self) { comparison in
            Toggle(Self.name(comparison), isOn: Binding(
                get: { library.filter.ratingComparison == comparison },
                set: { _ in library.setRatingComparison(comparison) }
            ))
        }
    }

    private var unratedItem: some View {
        Toggle("Unrated Only", isOn: Binding(
            get: { library.filter.rating == Rating.none && library.filter.ratingComparison == .equal },
            set: { isOn in
                if isOn {
                    library.setRatingComparison(.equal)
                    if library.filter.rating != Rating.none { library.setRating(Rating.none) }
                } else if library.filter.rating == Rating.none {
                    library.setRating(Rating.none)
                }
            }
        ))
    }

    private static func name(_ comparison: LibraryRatingComparison) -> String {
        switch comparison {
        case .atLeast: "Rating Is at Least (≥)"
        case .equal: "Rating Is Exactly (=)"
        case .atMost: "Rating Is at Most (≤)"
        }
    }

    private var labelChips: some View {
        HStack(spacing: 2) {
            ForEach([ColorLabel.red, .yellow, .green, .blue, .purple, .none], id: \.self) { label in
                let isOn = library.filter.labels.contains(label)
                FilterToggle(
                    identifier: "library.filter.label.\(label.rawValue)", label: Self.name(label), isOn: isOn,
                    help: "Show photos with \(label == .none ? "no color label" : "the \(label.displayName.lowercased()) label")"
                ) {
                    library.toggleLabel(label)
                } content: {
                    Text(label == .none ? "–" : label.initial)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(label == .none ? Color.primary : Color(nsColor: MetadataBadges.chipText(label)))
                        .frame(width: 16, height: 14)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(label == .none ? Color.clear : Color(nsColor: MetadataBadges.chipColor(label)))
                        )
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary, lineWidth: label == .none ? 1 : 0))
                }
            }
        }
    }

    private static func name(_ label: ColorLabel) -> String {
        label == .none ? "No Label" : label.displayName
    }

    /// Edited, Offline and file type (inline arrangement).
    private var moreMenu: some View {
        let active = library.filter.edited != .any || library.filter.offlineOnly || !library.filter.fileTypes.isEmpty
            || library.filter.copies != .any
        return Menu {
            editedItems
            Divider()
            copyItems
            Divider()
            offlineItem
            Divider()
            fileTypeItems
        } label: {
            Text(active ? "More •" : "More")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Edited or unedited, offline originals, file type")
        .accessibilityIdentifier("library.filter.more")
        .accessibilityLabel("More filters")
        .accessibilityValue(active ? "on" : "off")
    }

    // MARK: Attributes, collapsed

    private var attributesMenu: some View {
        let state = library.filter
        let active = !state.picks.isEmpty || state.rating != nil || !state.labels.isEmpty || state.edited != .any || state.offlineOnly
            || !state.fileTypes.isEmpty || state.copies != .any
        return Menu {
            Section("Flag") {
                ForEach([Pick.picked, .unflagged, .rejected], id: \.self) { pick in
                    Toggle(pick.displayName, isOn: Binding(get: { library.filter.picks.contains(pick) }, set: { _ in library.togglePick(pick) }))
                }
            }
            Section("Rating") {
                comparisonItems
                ForEach(1...5, id: \.self) { stars in
                    Toggle("\(stars) Star\(stars == 1 ? "" : "s")", isOn: Binding(
                        get: { library.filter.rating?.stars == stars },
                        set: { _ in library.setRating(try? Rating(stars)) }
                    ))
                }
                unratedItem
            }
            Section("Color Label") {
                ForEach([ColorLabel.red, .yellow, .green, .blue, .purple, .none], id: \.self) { label in
                    Toggle(Self.name(label), isOn: Binding(get: { library.filter.labels.contains(label) }, set: { _ in library.toggleLabel(label) }))
                }
            }
            Section("Edits") { editedItems }
            Section("Virtual Copies") { copyItems }
            Section("Availability") { offlineItem }
            Section("File Type") { fileTypeItems }
        } label: {
            Text(active ? "Attributes •" : "Attributes")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Flag, rating, color label, edited, offline and file type filters")
        .accessibilityIdentifier("library.filter.attributes")
        .accessibilityLabel("Attribute filters")
        .accessibilityValue(active ? "on" : "off")
    }

    // MARK: Shared menu items

    @ViewBuilder private var editedItems: some View {
        ForEach(LibraryEditedFilter.allCases, id: \.self) { value in
            Toggle(Self.name(value), isOn: Binding(get: { library.filter.edited == value }, set: { _ in library.setEdited(value) }))
        }
    }

    private static func name(_ value: LibraryEditedFilter) -> String {
        switch value {
        case .any: "Edited or Unedited"
        case .edited: "Edited Only"
        case .unedited: "Unedited Only"
        }
    }

    /// S20c: Virtual Copies Only / Masters Only (the `virtualCopy` rule).
    @ViewBuilder private var copyItems: some View {
        ForEach(LibraryCopyFilter.allCases, id: \.self) { value in
            Toggle(Self.name(value), isOn: Binding(get: { library.filter.copies == value }, set: { _ in library.setCopies(value) }))
        }
    }

    private static func name(_ value: LibraryCopyFilter) -> String {
        switch value {
        case .any: "Masters and Virtual Copies"
        case .copies: "Virtual Copies Only"
        case .masters: "Masters Only"
        }
    }

    private var offlineItem: some View {
        Toggle("Offline Only", isOn: Binding(get: { library.filter.offlineOnly }, set: { library.setOfflineOnly($0) }))
            .help("Photos whose original is offline, missing or changed")
    }

    @ViewBuilder private var fileTypeItems: some View {
        ForEach(LibraryFileType.allCases, id: \.self) { type in
            Toggle(type.rawValue, isOn: Binding(get: { library.filter.fileTypes.contains(type) }, set: { _ in library.toggleFileType(type) }))
        }
    }

    // MARK: Metadata columns

    /// "Metadata ▾" shows or hides the column browser below the bar; "•" marks a column selection
    /// that filters while the browser is hidden.
    private var metadataToggle: some View {
        let selected = library.filter.metadata.values.contains { !$0.isEmpty }
        return FilterToggle(
            identifier: "library.filter.metadata", label: "Metadata columns", isOn: library.metadataBrowserVisible,
            help: "Show or hide the Date, Camera, Lens, ISO Speed and Focal Length columns"
        ) {
            library.setMetadataBrowserVisible(!library.metadataBrowserVisible)
        } content: {
            Text(selected ? "Metadata • ▾" : "Metadata ▾")
                .padding(.horizontal, 4)
        }
    }

    // MARK: Sort and Filters On/Off

    private var sortControls: some View {
        HStack(spacing: 2) {
            Menu {
                ForEach(LibrarySortKey.allCases, id: \.self) { key in
                    Toggle(key.displayName, isOn: Binding(get: { library.sort.key == key }, set: { _ in library.setSort(key: key) }))
                }
            } label: {
                Text("Sort: \(library.sort.key.displayName)")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Sort order of the grid and the filmstrip")
            .accessibilityIdentifier("library.sort")
            .accessibilityLabel("Sort order")
            .accessibilityValue(library.sort.storedValue)
            Button {
                library.setSortAscending(!library.sort.ascending)
            } label: {
                Image(systemName: library.sort.ascending ? "arrow.up" : "arrow.down")
                    .frame(width: 16, height: 20)
            }
            .buttonStyle(.borderless)
            .help(library.sort.ascending ? "Ascending; click for descending" : "Descending; click for ascending")
            .accessibilityIdentifier("library.sort.direction")
            .accessibilityLabel("Sort direction")
            .accessibilityValue(library.sort.ascending ? "ascending" : "descending")
        }
    }

    private var filtersToggle: some View {
        FilterToggle(
            identifier: "library.filtersEnabled", label: "Filters", isOn: library.filtersEnabled,
            help: "Turn all filters on or off without changing them (⌘L)"
        ) {
            library.setFiltersEnabled(!library.filtersEnabled)
        } content: {
            Text(library.filtersEnabled ? "Filters On" : "Filters Off")
                .padding(.horizontal, 4)
        }
    }
}

/// A small toggle of the filter bar: a filled background and the accessibility value "on" while
/// active (never color alone: the glyph, letter or text stays the same and the fill is a shape).
struct FilterToggle<Content: View>: View {
    let identifier: String
    let label: String
    let isOn: Bool
    let help: String
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        Button(action: action) {
            content()
                .frame(minWidth: 20, minHeight: 20)
                .background(RoundedRectangle(cornerRadius: 4).fill(isOn ? Color.primary.opacity(0.22) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(isOn ? Color.primary.opacity(0.6) : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "on" : "off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
