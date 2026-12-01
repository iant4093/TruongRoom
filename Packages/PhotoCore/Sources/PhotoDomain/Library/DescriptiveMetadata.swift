import Foundation

// Descriptive metadata (S19c; S19 brief sections 2.2 and 2.4; ADR-048): the IPTC-style text
// fields and the keywords of one variant. Like flags, ratings and labels they travel on immutable
// revisions: a change is a new revision that copies the base revision's recipe bytes verbatim,
// so render, preview and job keys (recipe and artifact hashes, document 17) never change.
//
// A revision names its set by the SHA-256 of the set's canonical bytes (`descriptive_sets`,
// content-addressed and shared). Canonical bytes, version 1 (UTF-8 JSON, keys in byte order, no
// spaces; written and strictly decoded by `PhotoParsers/Library/DescriptiveSetDecoder`):
//
//     {"fields":{"caption":{"value":"…"},"title":{"value":""}},"keywords":["<uuid>",…],"v":1}
//
// A field that is absent falls back to the value the file declared at import (document 05); a
// field with `{"value":""}` is explicitly empty. Keywords are IDs in byte order, so renaming a
// keyword creates no revision. The empty set (no field, no keyword) has no row: a revision then
// holds NULL.

/// The text fields of the Metadata panel.
public enum DescriptiveField: String, Sendable, Hashable, CaseIterable, Codable {
    case title
    case caption
    case creator
    case copyright
    case sublocation
    case city
    case state
    case country

    /// The panel's row order.
    public static let panelOrder: [DescriptiveField] = [.title, .caption, .creator, .copyright, .sublocation, .city, .state, .country]

    public var displayName: String {
        switch self {
        case .title: "Title"
        case .caption: "Caption"
        case .creator: "Creator"
        case .copyright: "Copyright"
        case .sublocation: "Sublocation"
        case .city: "City"
        case .state: "State / Province"
        case .country: "Country"
        }
    }

    /// Only the caption may hold line breaks.
    public var allowsLineBreaks: Bool { self == .caption }
}

/// Bounds and normalization of a field's text.
public enum DescriptiveText {
    /// At most this many Unicode scalars per field (IPTC's caption bound; proposed).
    public static let maximumScalars = 2000

    /// The stored form of typed text: Unicode NFC, CRLF and CR as LF, surrounding whitespace
    /// removed. Throws `invalidInput` for a control character (a line feed is allowed in the
    /// caption only) or more than ``maximumScalars`` scalars. An empty result is valid: it is
    /// the explicitly empty value.
    public static func normalized(_ text: String, for field: DescriptiveField) throws(PhotoError) -> String {
        let unified = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let trimmed = unified.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard isValid(trimmed, for: field) else {
            throw PhotoError(
                .invalidInput,
                safeDiagnostic: "\(field.rawValue) must be at most \(maximumScalars) characters without control characters"
            )
        }
        return trimmed
    }

    /// True for text exactly as ``normalized(_:for:)`` would store it.
    public static func isValid(_ text: String, for field: DescriptiveField) -> Bool {
        var count = 0
        for scalar in text.unicodeScalars {
            count += 1
            if count > maximumScalars { return false }
            if scalar.value == 0x0A {
                if !field.allowsLineBreaks { return false }
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                return false
            }
        }
        return isNFC(text) && sameScalars(text, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// True when the text's Unicode scalars are already in Normalization Form C. (Swift's `==`
    /// on strings compares by canonical equivalence, so it cannot answer this.)
    public static func isNFC(_ text: String) -> Bool {
        sameScalars(text, text.precomposedStringWithCanonicalMapping)
    }

    static func sameScalars(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.elementsEqual(b.unicodeScalars)
    }
}

/// The descriptive metadata of one variant at one revision.
public struct DescriptiveSet: Sendable, Hashable {
    public static let bodyVersion = 1
    /// `descriptive_sets.body` bound (bytes).
    public static let maximumBodyBytes = 65536
    public static let maximumKeywords = 512

    /// Present = an explicit value (possibly empty); absent = the file's value.
    public let fields: [DescriptiveField: String]
    /// Distinct keyword IDs in canonical (byte) order.
    public let keywords: [KeywordID]

    /// No field and no keyword: stored as NULL on a revision.
    public static let empty = DescriptiveSet(uncheckedFields: [:], keywords: [])

    public init(fields: [DescriptiveField: String] = [:], keywords: [KeywordID] = []) throws(PhotoError) {
        for (field, value) in fields {
            guard DescriptiveText.isValid(value, for: field) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "\(field.rawValue) text is not in its stored form")
            }
        }
        let ordered = Self.canonicalOrder(keywords)
        guard ordered.count == keywords.count else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a keyword is listed twice")
        }
        guard ordered.count <= Self.maximumKeywords else {
            throw PhotoError(.invalidInput, safeDiagnostic: "more than \(Self.maximumKeywords) keywords on one photo")
        }
        self.fields = fields
        self.keywords = ordered
    }

    private init(uncheckedFields: [DescriptiveField: String], keywords: [KeywordID]) {
        fields = uncheckedFields
        self.keywords = keywords
    }

    public var isEmpty: Bool { fields.isEmpty && keywords.isEmpty }

    /// Distinct IDs ordered by their 16 network-order bytes (equal to the byte order of their
    /// lowercase text form).
    public static func canonicalOrder(_ ids: [KeywordID]) -> [KeywordID] {
        Array(Set(ids)).sorted { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }
    }

    /// The set after `patch`. Removing an absent keyword, adding a present one, clearing an absent
    /// field or setting an equal value changes nothing, so the result may equal `self`.
    public func applying(_ patch: DescriptivePatch) throws(PhotoError) -> DescriptiveSet {
        var fields = self.fields
        for (field, value) in patch.set { fields[field] = value }
        for field in patch.clear { fields[field] = nil }
        var keywords = Set(self.keywords)
        keywords.subtract(patch.removeKeywords)
        keywords.formUnion(patch.addKeywords)
        return try DescriptiveSet(fields: fields, keywords: Array(keywords))
    }

    /// What the panel shows for a field: the explicit value, else the file's value, else nothing.
    public func effective(_ field: DescriptiveField, file: [DescriptiveField: String]) -> DescriptiveValue {
        if let value = fields[field] { return DescriptiveValue(text: value, source: .catalog) }
        if let value = file[field], !value.isEmpty { return DescriptiveValue(text: value, source: .file) }
        return DescriptiveValue(text: "", source: .unset)
    }
}

/// One field's shown value and where it comes from.
public struct DescriptiveValue: Sendable, Hashable {
    public enum Source: String, Sendable, Hashable {
        /// Set in the catalog (possibly explicitly empty).
        case catalog
        /// Not set in the catalog: the value the file declared at import ("from file").
        case file
        /// Not set anywhere.
        case unset
    }

    public let text: String
    public let source: Source

    public init(text: String, source: Source) {
        self.text = text
        self.source = source
    }
}

/// One change to descriptive metadata, applied to every target of a batch
/// (`batches.field = 'descriptive'`). Canonical bytes, version 1:
///
///     {"addKeywords":[…],"clear":[…],"removeKeywords":[…],"set":{"caption":"…"},"v":1}
public struct DescriptivePatch: Sendable, Hashable {
    public static let formatVersion = 1
    /// Bytes of the canonical form (a keyword delete may remove a whole subtree's IDs).
    public static let maximumByteCount = 256 * 1024
    public static let maximumRemovedKeywords = 4096

    /// Explicit values (an empty text is the explicitly empty value).
    public let set: [DescriptiveField: String]
    /// Fields that go back to the file's value.
    public let clear: Set<DescriptiveField>
    public let addKeywords: [KeywordID]
    public let removeKeywords: [KeywordID]

    public init(
        set: [DescriptiveField: String] = [:], clear: Set<DescriptiveField> = [], addKeywords: [KeywordID] = [],
        removeKeywords: [KeywordID] = []
    ) throws(PhotoError) {
        for (field, value) in set {
            guard DescriptiveText.isValid(value, for: field) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "\(field.rawValue) text is not in its stored form")
            }
        }
        let added = DescriptiveSet.canonicalOrder(addKeywords)
        let removed = DescriptiveSet.canonicalOrder(removeKeywords)
        guard added.count == addKeywords.count, removed.count == removeKeywords.count else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a keyword is listed twice in a change")
        }
        guard Set(set.keys).isDisjoint(with: clear), Set(added).isDisjoint(with: removed) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a change sets and clears the same field or keyword")
        }
        guard !(set.isEmpty && clear.isEmpty && added.isEmpty && removed.isEmpty) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an empty descriptive change")
        }
        guard added.count <= DescriptiveSet.maximumKeywords, removed.count <= Self.maximumRemovedKeywords else {
            throw PhotoError(.invalidInput, safeDiagnostic: "too many keywords in one change")
        }
        self.set = set
        self.clear = clear
        self.addKeywords = added
        self.removeKeywords = removed
    }

    /// True when applying the patch to `set` changes nothing (the item is `unchanged`).
    public func holds(in set: DescriptiveSet) -> Bool {
        (try? set.applying(self)) == set
    }

    /// Fields and keyword changes the patch touches, for labels.
    public var touchedFields: [DescriptiveField] {
        DescriptiveField.panelOrder.filter { self.set[$0] != nil || clear.contains($0) }
    }

    public var changesKeywords: Bool { !addKeywords.isEmpty || !removeKeywords.isEmpty }
}

/// `batches.kind` and `batches.field` values written by S19c (open tokens, C19-1).
public enum DescriptiveBatchKind {
    /// Field values and keyword assignments on photos.
    public static let set = "descriptive.set"
    public static let keywordCreate = "keyword.create"
    public static let keywordRename = "keyword.rename"
    public static let keywordMove = "keyword.move"
    public static let keywordEdit = "keyword.edit"
    /// A tombstone of a keyword and its descendants plus their removal from every head.
    public static let keywordDelete = "keyword.delete"

    public static let descriptiveField = "descriptive"
    public static let keywordField = "keyword"

    /// Kinds that change a keyword definition (`definition_ops`).
    public static let definitionKinds: Set<String> = [keywordCreate, keywordRename, keywordMove, keywordEdit, keywordDelete]
    public static let all: Set<String> = definitionKinds.union([set])
}

/// Labels of descriptive batches and their per-photo history steps (document 02: menus name the
/// step; counts are the frozen target count).
public enum DescriptiveLabels {
    /// "Caption", "Keywords", "Title and Keywords", or "Metadata" for three or more parts.
    public static func step(_ patch: DescriptivePatch) -> String {
        var parts = patch.touchedFields.map(\.displayName)
        if patch.changesKeywords { parts.append("Keywords") }
        switch parts.count {
        case 0: return "Metadata"
        case 1: return parts[0]
        case 2: return "\(parts[0]) and \(parts[1])"
        default: return "Metadata"
        }
    }

    /// "Caption (20 Photos)": the batch and Edit ▸ Undo titles.
    public static func batch(_ step: String, count: Int) -> String {
        "\(step) (\(MetadataLabels.photos(count)))"
    }

    /// The history event of each item: "Caption", or "Caption (batch of 20)".
    public static func event(_ step: String, count: Int) -> String {
        count == 1 ? step : "\(step) (batch of \(count))"
    }

    /// "Template ©Ada".
    public static func template(_ name: String) -> String { "Template \(name)" }

    public static func keywordCreate(_ name: String) -> String { "Create Keyword \(name)" }
    public static func keywordRename(_ from: String, to: String) -> String { "Rename Keyword \(from) to \(to)" }
    public static func keywordMove(_ name: String) -> String { "Move Keyword \(name)" }
    public static func keywordEdit(_ name: String) -> String { "Edit Keyword \(name)" }

    /// "Delete Keyword Travel", or "Delete Keyword Travel (20 Photos)" when photos carried it.
    public static func keywordDelete(_ name: String, photos: Int) -> String {
        photos == 0 ? "Delete Keyword \(name)" : "Delete Keyword \(name) (\(MetadataLabels.photos(photos)))"
    }

    /// ADR-115 area review finding 2: a change naming keywords deleted since it was chosen is
    /// refused when it is planned. "A keyword of this change was deleted. Nothing was changed."
    public static func deletedKeywordsRefusal(_ count: Int) -> String {
        count == 1 ? "A keyword of this change was deleted. Nothing was changed."
            : "\(count) keywords of this change were deleted. Nothing was changed."
    }

    /// ADR-115 area review finding 2: the note when a template is applied without the keywords
    /// deleted since it was saved. "1 keyword of the template was deleted and is not applied".
    public static func templateDroppedKeywords(_ count: Int) -> String {
        count == 1 ? "1 keyword of the template was deleted and is not applied"
            : "\(count) keywords of the template were deleted and are not applied"
    }

    /// A label within the 1…256-byte column bound.
    public static func bounded(_ label: String) -> String {
        guard label.utf8.count > 256 else { return label }
        var result = ""
        for character in label {
            guard (result + String(character) + "…").utf8.count <= 256 else { break }
            result.append(character)
        }
        return result + "…"
    }
}
