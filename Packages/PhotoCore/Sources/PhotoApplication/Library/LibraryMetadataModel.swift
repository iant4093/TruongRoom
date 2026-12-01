import Foundation
import PhotoContracts
import PhotoDomain

/// What the Metadata, Keywording and Keyword List panels show for a selection, and the change
/// each user action means (S19c; S19 brief section 4). Pure values: the AppKit side shows them
/// and hands the resulting patch to the durable command path; nothing here reads the catalog.
public enum MetadataPanelModel {
    /// Shown instead of a value when the selected photos differ.
    public static let mixedPlaceholder = "‹mixed›"

    /// One row of the Metadata panel.
    public struct FieldRow: Sendable, Hashable, Identifiable {
        public let field: DescriptiveField
        /// The text the field starts editing with (empty when mixed or unset).
        public let text: String
        public let isMixed: Bool
        /// The value is the one the file declared at import, not one set in the catalog.
        public let isFromFile: Bool

        public init(field: DescriptiveField, text: String, isMixed: Bool, isFromFile: Bool) {
            self.field = field
            self.text = text
            self.isMixed = isMixed
            self.isFromFile = isFromFile
        }

        public var id: DescriptiveField { field }

        /// The placeholder of an empty field: "‹mixed›" or nothing.
        public var placeholder: String { isMixed ? MetadataPanelModel.mixedPlaceholder : "" }

        /// Never by appearance alone: "mixed", "from file: …", the text, or "empty".
        public var accessibilityValue: String {
            if isMixed { return "mixed" }
            if text.isEmpty { return "empty" }
            return isFromFile ? "from file: \(text)" : text
        }
    }

    public static func rows(_ summary: DescriptiveSelectionSummary) -> [FieldRow] {
        DescriptiveField.panelOrder.map { field in
            switch summary.state(field) {
            case .mixed:
                FieldRow(field: field, text: "", isMixed: true, isFromFile: false)
            case .same(let value):
                FieldRow(field: field, text: value.text, isMixed: false, isFromFile: value.source == .file)
            }
        }
    }

    /// What committing a field (Return or focus loss) means.
    public enum FieldCommit: Sendable, Hashable {
        /// Nothing to change: the text is what every selected photo already shows, or a mixed
        /// field was left untouched.
        case unchanged
        case patch(DescriptivePatch)
        /// The text cannot be stored (the message says why).
        case invalid(String)
    }

    /// - A field that shows one value: a different text sets it on every target (an emptied
    ///   field becomes explicitly empty, which also hides the file's value).
    /// - A mixed field: any typed text sets it on every target; left empty it changes nothing
    ///   (emptying mixed values is the context menu's Clear, never an accident of focus loss).
    public static func commit(_ row: FieldRow, typed: String) -> FieldCommit {
        let text: String
        do {
            text = try DescriptiveText.normalized(typed, for: row.field)
        } catch {
            return .invalid("\(row.field.displayName) can hold at most \(DescriptiveText.maximumScalars) characters and no control characters")
        }
        if row.isMixed {
            guard !text.isEmpty else { return .unchanged }
        } else if text == row.text {
            return .unchanged
        }
        do {
            return .patch(try DescriptivePatch(set: [row.field: text]))
        } catch {
            return .invalid("\(row.field.displayName) could not be set")
        }
    }

    /// "Use File Value": the field goes back to what the file declared (no explicit value).
    public static func revertToFile(_ field: DescriptiveField) -> DescriptivePatch? {
        try? DescriptivePatch(clear: [field])
    }

    /// "Clear": explicitly empty on every target (also for a mixed field).
    public static func clear(_ field: DescriptiveField) -> DescriptivePatch? {
        try? DescriptivePatch(set: [field: ""])
    }

    // MARK: Keywords

    /// A keyword's checkbox for the selection.
    public enum KeywordCheck: String, Sendable, Hashable {
        /// Every selected photo carries it.
        case on
        /// Some do.
        case mixed
        case off

        public var accessibilityValue: String {
            switch self {
            case .on: "on all selected photos"
            case .mixed: "on some selected photos"
            case .off: "not on the selected photos"
            }
        }
    }

    public static func check(_ keyword: KeywordID, in summary: DescriptiveSelectionSummary) -> KeywordCheck {
        guard summary.photoCount > 0, let count = summary.keywordCounts[keyword], count > 0 else { return .off }
        return count >= summary.photoCount ? .on : .mixed
    }

    /// A checkbox click, resolved against the focused photo like a label key (S05a): when the
    /// focused photo carries the keyword it is removed from every target, else added to every
    /// target.
    public static func toggle(_ keyword: KeywordID, focusedCarries: Bool) -> DescriptivePatch? {
        if focusedCarries { return try? DescriptivePatch(removeKeywords: [keyword]) }
        return try? DescriptivePatch(addKeywords: [keyword])
    }

    /// "Kyoto, Travel*": the selection's keywords by name, with an asterisk on those only some
    /// selected photos carry (the note under the Keywording field says what the asterisk means).
    public static func keywordText(_ summary: DescriptiveSelectionSummary, tree: KeywordTree) -> String {
        var parts: [(String, String)] = []
        for (id, count) in summary.keywordCounts where count > 0 {
            guard let keyword = tree.keyword(id) else { continue }
            parts.append((keyword.lookup, keyword.name + (count < summary.photoCount ? "*" : "")))
        }
        return parts.sorted { Array($0.0.utf8).lexicographicallyPrecedes(Array($1.0.utf8)) || ($0.0 == $1.0 && $0.1 < $1.1) }
            .map(\.1).joined(separator: ", ")
    }

    /// What typed Keywording text means.
    public enum KeywordEntry: Sendable, Hashable {
        /// The keywords to add to every target and the new keywords to create first.
        case add(DescriptivePatch, create: [KeywordDraft])
        case invalid(String)
    }

    public static func entry(_ text: String, tree: KeywordTree) -> KeywordEntry {
        switch KeywordEntryParser.parse(text) {
        case .failure(.empty):
            return .invalid("Type one or more keywords, separated by commas")
        case .failure(.invalidName(let entry)):
            return .invalid("Keyword \(entry) is not a valid name (1 to 256 characters)")
        case .failure(.tooManyEntries):
            return .invalid("At most \(KeywordEntryParser.maximumEntries) keywords at once")
        case .failure(.unsupportedSeparator):
            return .invalid("Write a hierarchy parent first: Places > Japan > Kyoto")
        case .failure(.tooDeep(let entry)):
            return .invalid("Keyword \(entry) is nested deeper than \(KeywordTree.maximumDepth) levels")
        case .success(let paths):
            let resolution = KeywordResolution.resolve(paths, in: tree)
            guard let patch = try? DescriptivePatch(addKeywords: resolution.assign) else {
                return .invalid("Too many keywords at once")
            }
            return .add(patch, create: resolution.create)
        }
    }

    /// The step name of a keyword entry or toggle: "Add Keyword Kyoto", "Remove Keyword Kyoto",
    /// or "Keywords" for several.
    public static func keywordStep(_ patch: DescriptivePatch, tree: KeywordTree, created: [KeywordDraft] = []) -> String {
        func name(_ id: KeywordID) -> String? {
            tree.keyword(id)?.name ?? created.first(where: { $0.id == id })?.name
        }
        if patch.removeKeywords.isEmpty, patch.addKeywords.count == 1, let name = name(patch.addKeywords[0]) { return "Add Keyword \(name)" }
        if patch.addKeywords.isEmpty, patch.removeKeywords.count == 1, let name = name(patch.removeKeywords[0]) { return "Remove Keyword \(name)" }
        return "Keywords"
    }

    // MARK: Templates

    /// The change applying a template makes and its step name, or nil for an empty template.
    public static func apply(_ template: MetadataTemplate) -> (patch: DescriptivePatch, step: String)? {
        guard let patch = try? template.body.patch() else { return nil }
        return (patch, DescriptiveLabels.template(template.name))
    }

    /// What applying a template to photos does now (ADR-115 area review finding 2).
    public struct TemplateApplication: Sendable, Hashable {
        /// The change, or nil when nothing is left to apply.
        public let patch: DescriptivePatch?
        public let step: String
        /// Keywords the template names that were deleted since it was saved: left out.
        public let droppedKeywords: Int
    }

    /// The change applying a template makes against the live keywords. A keyword deleted since
    /// the template was saved is left out and counted (as the import path does), so applying the
    /// template never names a tombstone: that is a permanent save failure in the transaction.
    public static func apply(_ template: MetadataTemplate, liveIn tree: KeywordTree) -> TemplateApplication {
        let step = DescriptiveLabels.template(template.name)
        let live = template.body.keywords.filter { tree.keyword($0) != nil }
        let dropped = template.body.keywords.count - live.count
        guard let body = try? MetadataTemplateBody(fields: template.body.fields, keywords: live), let patch = try? body.patch() else {
            return TemplateApplication(patch: nil, step: step, droppedKeywords: dropped)
        }
        return TemplateApplication(patch: patch, step: step, droppedKeywords: dropped)
    }
}
