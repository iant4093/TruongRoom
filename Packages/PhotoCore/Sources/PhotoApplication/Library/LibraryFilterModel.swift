import Foundation
import PhotoContracts
import PhotoDomain

/// The Edited attribute of the filter bar.
public enum LibraryEditedFilter: String, Sendable, Hashable, CaseIterable {
    case any
    case edited
    case unedited

    public var displayName: String {
        switch self {
        case .any: "Any"
        case .edited: "Edited"
        case .unedited: "Unedited"
        }
    }
}

/// S20c: the Virtual Copy attribute of the filter bar.
public enum LibraryCopyFilter: String, Sendable, Hashable, CaseIterable {
    case any
    case copies
    case masters

    public var displayName: String {
        switch self {
        case .any: "Any"
        case .copies: "Virtual Copies"
        case .masters: "Masters"
        }
    }
}

/// What the Library filter bar holds (S19a; S19 brief section 4): text, flag toggles, a rating
/// comparison, label chips, Edited, Offline and file types. It is window UI state, never catalog
/// data; the grid query receives the ``rule`` it stands for.
///
/// The rule has one canonical shape, so a persisted rule restores to exactly the same bar:
/// `all` of, in this order and each at most once, the text (`contains` over every text scope:
/// camera, file name, lens and, since S19c, title, caption and keywords), the flags (one
/// `pick ==`, or an `any` group of two), the rating, the labels (`colorLabel in`), Edited
/// (`edited ==`), Offline (`availability in` everything that is not `available`), the file
/// types (`fileType in`), then one `any` group per metadata column with a selection, in column
/// order (``LibraryMetadataColumn/node(for:)``), and then the S19c keyword filter. Every flag,
/// label or type selected at once excludes nothing and is left out. (A text rule persisted by an
/// S19a build names the three older scopes only, so it no longer restores to the bar and the bar
/// starts empty.)
public struct LibraryFilterState: Sendable, Hashable {
    /// As typed. The rule uses ``effectiveText``.
    public var text = ""
    /// Empty = any flag.
    public var picks: Set<Pick> = []
    public var ratingComparison = LibraryRatingComparison.atLeast
    /// nil = any rating.
    public var rating: Rating?
    /// Empty = any label; `.none` is "No Label".
    public var labels: Set<ColorLabel> = []
    public var edited = LibraryEditedFilter.any
    /// Only photos whose original is not available (offline, missing or changed).
    public var offlineOnly = false
    /// Empty = any type.
    public var fileTypes: Set<LibraryFileType> = []
    /// The metadata columns' selections ("Metadata ▾"); a missing or empty set selects nothing.
    public var metadata: [LibraryMetadataColumn: Set<LibraryFacetValue>] = [:]
    /// S19c: photos that have one of these keywords (the Keyword List's filter arrow). Empty = any.
    public var keywords: Set<KeywordID> = []
    /// S20c: virtual copies only, masters only, or any (`virtualCopy ==`, last in the rule).
    public var copies = LibraryCopyFilter.any

    public init() {}

    public static let textScope = Set(LibraryTextScope.allCases)
    public static let unavailable: Set<LocationAvailability> = [.offline, .missing, .changed]

    /// The typed text without surrounding white space and control characters, at most 256
    /// Unicode scalars (the rule format's bound); empty = no text rule.
    public var effectiveText: String {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where scalar.value >= 0x20 && scalar.value != 0x7F { kept.append(scalar) }
        let cleaned = String(kept).trimmingCharacters(in: .whitespacesAndNewlines)
        var clipped = String.UnicodeScalarView()
        for scalar in cleaned.unicodeScalars.prefix(LibraryRule.maximumTextScalars) { clipped.append(scalar) }
        // Clipping can expose white space again; the result is stable under this function.
        return String(clipped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var effectivePicks: Set<Pick> { picks.count == Pick.allCases.count ? [] : picks }
    private var effectiveLabels: Set<ColorLabel> { labels.count == ColorLabel.allCases.count ? [] : labels }
    private var effectiveTypes: Set<LibraryFileType> { fileTypes.count == LibraryFileType.allCases.count ? [] : fileTypes }

    /// True when the bar restricts nothing.
    public var isEmpty: Bool { rule == nil }

    /// The rule the bar stands for, or nil when it restricts nothing.
    public var rule: LibraryRule? {
        var nodes: [LibraryRuleNode] = []
        let text = effectiveText
        if !text.isEmpty { nodes.append(.condition(.text(.contains, text, scope: Self.textScope))) }
        let picks = effectivePicks.sorted { $0.rawValue < $1.rawValue }
        if picks.count == 1 {
            nodes.append(.condition(.pick(picks[0])))
        } else if picks.count > 1 {
            nodes.append(.group(LibraryRule(match: .any, rules: picks.map { .condition(.pick($0)) })))
        }
        if let rating { nodes.append(.condition(.rating(ratingComparison, rating))) }
        if !effectiveLabels.isEmpty { nodes.append(.condition(.colorLabel(effectiveLabels))) }
        switch edited {
        case .any: break
        case .edited: nodes.append(.condition(.edited(true)))
        case .unedited: nodes.append(.condition(.edited(false)))
        }
        if offlineOnly { nodes.append(.condition(.availability(Self.unavailable))) }
        if !effectiveTypes.isEmpty { nodes.append(.condition(.fileType(effectiveTypes))) }
        for column in LibraryMetadataColumn.allCases {
            if let node = column.node(for: metadata[column] ?? []) { nodes.append(node) }
        }
        if !keywords.isEmpty { nodes.append(.condition(.keyword(.anyOf(keywords)))) }
        switch copies {
        case .any: break
        case .copies: nodes.append(.condition(.virtualCopy(true)))
        case .masters: nodes.append(.condition(.virtualCopy(false)))
        }
        return nodes.isEmpty ? nil : LibraryRule(match: .all, rules: nodes)
    }

    /// The rule a metadata column's counts are taken under (Lightroom's cascade): every filter of
    /// the bar except this column's selection and those of the columns to its right.
    public func facetRule(for column: LibraryMetadataColumn) -> LibraryRule? {
        var left = self
        let columns = LibraryMetadataColumn.allCases
        if let index = columns.firstIndex(of: column) {
            for other in columns[index...] { left.metadata[other] = nil }
        }
        return left.rule
    }

    /// Selects `value` in `column`: alone (a plain click; the same single value again clears the
    /// column), or toggled into the selection (`extend`, a ⌘-click). Returns false, and changes
    /// nothing, when the column would exceed ``LibraryMetadataColumn/maximumSelection``.
    @discardableResult
    public mutating func selectFacet(_ value: LibraryFacetValue, in column: LibraryMetadataColumn, extend: Bool) -> Bool {
        var selection = metadata[column] ?? []
        if extend {
            if selection.contains(value) {
                selection.remove(value)
            } else {
                guard selection.count < column.maximumSelection else { return false }
                selection.insert(value)
            }
        } else {
            selection = selection == [value] ? [] : [value]
        }
        metadata[column] = selection.isEmpty ? nil : selection
        return true
    }

    /// The bar a canonical filter-bar rule restores to, or nil when `rule` is not one (another
    /// shape is never guessed at: the caller says the saved filter could not be restored).
    public init?(rule: LibraryRule) {
        guard rule.match == .all, !rule.rules.isEmpty else { return nil }
        self.init()
        var seen = Set<String>()
        for node in rule.rules {
            switch node {
            case .group(let group):
                if group.rules.allSatisfy({ if case .condition(.pick) = $0 { true } else { false } }) {
                    guard group.match == .any, group.rules.count == 2, seen.insert("pick").inserted else { return nil }
                    for nested in group.rules {
                        guard case .condition(.pick(let pick)) = nested, picks.insert(pick).inserted else { return nil }
                    }
                } else {
                    guard let selection = LibraryMetadataColumn.selection(of: group),
                          seen.insert("metadata." + selection.column.rawValue).inserted,
                          selection.values.count <= selection.column.maximumSelection
                    else { return nil }
                    metadata[selection.column] = selection.values
                }
            case .condition(let condition):
                switch condition {
                case .text(.contains, let value, let scope):
                    guard scope == Self.textScope, seen.insert("text").inserted else { return nil }
                    text = value
                    guard effectiveText == value else { return nil }
                case .pick(let pick):
                    guard seen.insert("pick").inserted else { return nil }
                    picks = [pick]
                case .rating(let comparison, let value):
                    guard seen.insert("rating").inserted else { return nil }
                    ratingComparison = comparison
                    rating = value
                case .colorLabel(let values):
                    guard seen.insert("label").inserted, !values.isEmpty, values.count < ColorLabel.allCases.count else { return nil }
                    labels = values
                case .edited(let value):
                    guard seen.insert("edited").inserted else { return nil }
                    edited = value ? .edited : .unedited
                case .availability(let values):
                    guard values == Self.unavailable, seen.insert("availability").inserted else { return nil }
                    offlineOnly = true
                case .fileType(let values):
                    guard seen.insert("fileType").inserted, !values.isEmpty, values.count < LibraryFileType.allCases.count else { return nil }
                    fileTypes = values
                case .keyword(.anyOf(let ids)):
                    guard seen.insert("keyword").inserted, !ids.isEmpty else { return nil }
                    keywords = ids
                case .virtualCopy(let value):
                    guard seen.insert("virtualCopy").inserted else { return nil }
                    copies = value ? .copies : .masters
                case .text, .camera, .lens, .iso, .focalLength, .captureTime, .keyword:
                    return nil
                }
            }
        }
        // The same bar must stand for the same rule (order included), else it is not canonical.
        guard self.rule == rule else { return nil }
    }

    /// "Text “0042” · Picked or Rejected · Rating ≥ 3 · Red · Edited · Offline · RAW", or
    /// "No filter" (the `library.filterSummary` accessibility value).
    public var summary: String {
        var parts: [String] = []
        let text = effectiveText
        if !text.isEmpty { parts.append("Text “\(text)”") }
        let picks = effectivePicks.sorted { $0.rawValue > $1.rawValue }
        if !picks.isEmpty { parts.append(picks.map(\.displayName).joined(separator: " or ")) }
        if let rating { parts.append("Rating \(ratingComparison.symbol) \(rating.stars)") }
        let labels = ColorLabel.allCases.filter { effectiveLabels.contains($0) }
        if !labels.isEmpty { parts.append(labels.map { $0 == .none ? "No Label" : $0.displayName }.joined(separator: " or ")) }
        if edited != .any { parts.append(edited.displayName) }
        if offlineOnly { parts.append("Offline") }
        let types = LibraryFileType.allCases.filter { effectiveTypes.contains($0) }
        if !types.isEmpty { parts.append(types.map(\.rawValue).joined(separator: " or ")) }
        for column in LibraryMetadataColumn.allCases {
            guard let values = metadata[column], !values.isEmpty else { continue }
            let names = values.sorted(by: LibraryFacetValue.displayOrder).map { $0.displayText(in: column) }
            parts.append("\(column.displayName): " + names.joined(separator: " or "))
        }
        if !keywords.isEmpty { parts.append(keywords.count == 1 ? "Keyword" : "\(keywords.count) keywords") }
        if copies != .any { parts.append(copies.displayName) }
        return parts.isEmpty ? "No filter" : parts.joined(separator: " · ")
    }
}

/// What a relaunch found in the UI preferences for the open catalog.
public enum LibraryFilterRestore: Sendable, Hashable {
    /// Nothing was stored, or it belongs to another catalog: the bar starts empty.
    case none
    case restored(LibraryFilterState)
    /// Stored bytes this build cannot use; the bar starts empty and the footer says so.
    /// `needsNewerBuild`: the rule uses a version, field or operator of a newer TruongRoom.
    case unreadable(needsNewerBuild: Bool)
}

/// Saving and restoring the filter bar across launches (S19a real-use: "relaunch persistence of
/// the filter and sort"). The bytes are the canonical rule (strictly decoded on the way back),
/// tagged with the catalog they belong to; a filter is never carried into another catalog.
public enum LibraryFilterPersistence {
    /// The bytes to store for `state`, or nil when the bar is empty or the rule is rejected
    /// (then nothing is stored, and a relaunch starts empty).
    public static func ruleBytes(_ state: LibraryFilterState, codec: any LibraryRuleCodec) -> Data? {
        guard let rule = state.rule else { return nil }
        return try? codec.encode(rule)
    }

    public static func restore(
        ruleBytes: Data?, storedCatalogID: String?, catalogID: CatalogID, codec: any LibraryRuleCodec
    ) -> LibraryFilterRestore {
        guard let ruleBytes, let storedCatalogID, storedCatalogID == catalogID.description else { return .none }
        guard ruleBytes.count <= LibraryRule.maximumByteCount else { return .unreadable(needsNewerBuild: false) }
        let rule: LibraryRule
        do {
            rule = try codec.decode(ruleBytes, context: .read)
        } catch {
            return .unreadable(needsNewerBuild: ((error as Any) as? PhotoError)?.code == .unsupportedOperation)
        }
        guard let state = LibraryFilterState(rule: rule) else { return .unreadable(needsNewerBuild: false) }
        return .restored(state)
    }
}
