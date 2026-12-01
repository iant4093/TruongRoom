import AppKit
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The Library filter bar's metadata columns ("Metadata ▾"; S19 brief section 4; orchestrator
/// ruling on the S19a review): Date, Camera, Lens, ISO Speed and Focal Length side by side in a
/// 140-pt strip below the bar, as in Lightroom Classic's Library Filter ▸ Metadata browser.
///
/// - Each column lists the values of the photos that the other filters and the columns to its
///   left leave (Lightroom's cascade), with a count, then "Unknown …" last. "All (N Cameras)"
///   clears the column.
/// - A click selects one value (the same single value again clears the column); ⌘-click adds or
///   removes a value. A selected value that no longer occurs stays listed with 0 so it can be
///   deselected.
/// - The selection is an ordinary filter rule (camera/lens `in`, capture day, ISO and focal
///   length ranges), so the grid, the footer, Filters On/Off, Clear Filter and relaunch treat it
///   like every other filter.
///
/// Nothing is color-only: a selected row has a filled background and the accessibility value "on".
struct MetadataBrowserView: View {
    let library: LibraryController

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(LibraryMetadataColumn.allCases.enumerated()), id: \.element) { index, column in
                if index > 0 { Divider() }
                MetadataColumnView(library: library, column: column)
            }
        }
        .frame(height: 140)
        .background(Theme.panelBackground)
        .font(Theme.secondaryFont)
        .disabled(library.catalogSummary == nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.metadataBrowser")
        .accessibilityLabel("Metadata filter columns")
    }
}

private struct MetadataColumnView: View {
    let library: LibraryController
    let column: LibraryMetadataColumn

    private var selection: Set<LibraryFacetValue> { library.filter.metadata[column] ?? [] }

    /// The column's counts, plus selected values that no longer occur (count 0).
    private var rows: [LibraryFacetCount] {
        let counts = library.facets[column] ?? []
        let present = Set(counts.map(\.value))
        let missing = selection.subtracting(present).map { LibraryFacetCount(value: $0, count: 0) }
        return (counts + missing).sorted { LibraryFacetValue.displayOrder($0.value, $1.value) }
    }

    private var pluralName: String {
        switch column {
        case .date: "Dates"
        case .camera: "Cameras"
        case .lens: "Lenses"
        case .iso: "ISO Speeds"
        case .focalLength: "Focal Lengths"
        }
    }

    var body: some View {
        let rows = self.rows
        VStack(alignment: .leading, spacing: 0) {
            Text(column.displayName)
                .font(Theme.secondaryFont.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .accessibilityAddTraits(.isHeader)
            Divider()
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let known = rows.filter { $0.value != .unknown }.count
                    MetadataRow(
                        identifier: "library.metadata.\(column.rawValue).all", title: "All (\(known.formatted()) \(pluralName))", count: nil,
                        isOn: selection.isEmpty, help: "Show every \(column.displayName.lowercased()) (clears this column)"
                    ) {
                        library.clearFacetColumn(column)
                    }
                    ForEach(rows, id: \.value) { row in
                        MetadataRow(
                            identifier: "library.metadata.\(column.rawValue).\(row.value.key)", title: row.value.displayText(in: column),
                            count: row.count, isOn: selection.contains(row.value),
                            help: "Click to show only these photos; ⌘-click to add or remove"
                        ) {
                            let extend = NSEvent.modifierFlags.contains(.command)
                            library.selectFacet(row.value, in: column, extend: extend)
                        }
                    }
                }
            }
        }
        .frame(minWidth: 110, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.metadata.\(column.rawValue)")
        .accessibilityLabel("\(column.displayName) column")
    }
}

private struct MetadataRow: View {
    let identifier: String
    let title: String
    /// nil for the "All" row.
    let count: Int?
    let isOn: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let count {
                    Text(count.formatted())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(Rectangle().fill(isOn ? Color.primary.opacity(0.18) : Color.clear))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(count.map { "\(title), \($0) photos" } ?? title)
        .accessibilityValue(isOn ? "on" : "off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
