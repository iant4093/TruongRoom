import Foundation

// Keywords (S19c; S19 brief sections 2.4 and 4; ADR-048). A keyword is a catalog definition
// (`keywords`): a name under an optional parent, unique among its live siblings by its lookup
// key (Unicode NFC plus case folding, the rule of ``ImportPaths/destinationKey(_:)``). A photo
// carries keyword IDs in its descriptive set, so a rename changes no revision. A deleted
// keyword is a tombstone: its row stays because old revisions name it.

public enum KeywordEntityKind: EntityKind { public static let kindName = "keyword" }
/// A keyword definition (`keywords.keyword_id`).
public typealias KeywordID = EntityID<KeywordEntityKind>

/// Names and their uniqueness key.
public enum KeywordName {
    /// `keywords.name`: 1…256 characters.
    public static let maximumScalars = 256
    public static let maximumSynonyms = 64
    /// `keywords.synonyms` bound (bytes of the JSON array).
    public static let maximumSynonymBytes = 16384

    /// The stored spelling of a typed name: NFC, surrounding whitespace removed, inner runs of
    /// whitespace as one space. Nil when it is empty, longer than 256 scalars or holds a control
    /// character.
    public static func normalized(_ text: String) -> String? {
        let pieces = text.precomposedStringWithCanonicalMapping.split(whereSeparator: { $0.isWhitespace })
        let joined = pieces.joined(separator: " ")
        return isValid(joined) ? joined : nil
    }

    /// True for a name exactly as ``normalized(_:)`` returns it.
    public static func isValid(_ name: String) -> Bool {
        var count = 0
        for scalar in name.unicodeScalars {
            count += 1
            if count > maximumScalars || scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        // Scalar for scalar: Swift's `==` would call a decomposed spelling equal to its NFC form.
        guard count >= 1, DescriptiveText.isNFC(name) else { return false }
        return DescriptiveText.sameScalars(name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "), name)
    }

    /// The sibling-uniqueness and autocomplete key: NFC plus case folding (`keywords.lookup`).
    public static func lookup(_ name: String) -> String {
        ImportPaths.destinationKey(name)
    }

    /// Names typed in the Keywording field cannot hold the separators of its syntax.
    public static func isTypable(_ name: String) -> Bool {
        isValid(name) && !name.contains(",") && !name.contains(">")
    }
}

/// The attributes of a keyword a user can edit.
public struct KeywordAttributes: Sendable, Hashable {
    public var name: String
    public var synonyms: [String]
    public var includeOnExport: Bool
    public var exportParents: Bool
    public var exportSynonyms: Bool
    public var isPerson: Bool

    public init(
        name: String, synonyms: [String] = [], includeOnExport: Bool = true, exportParents: Bool = true, exportSynonyms: Bool = true,
        isPerson: Bool = false
    ) {
        self.name = name
        self.synonyms = synonyms
        self.includeOnExport = includeOnExport
        self.exportParents = exportParents
        self.exportSynonyms = exportSynonyms
        self.isPerson = isPerson
    }

    /// Valid name; ≤64 distinct valid synonyms (by lookup key).
    public var isValid: Bool {
        guard KeywordName.isValid(name), synonyms.count <= KeywordName.maximumSynonyms else { return false }
        guard synonyms.allSatisfy(KeywordName.isValid) else { return false }
        return Set(synonyms.map(KeywordName.lookup)).count == synonyms.count
    }
}

/// One keyword row.
public struct Keyword: Sendable, Hashable, Identifiable {
    public let id: KeywordID
    public let parentID: KeywordID?
    public let attributes: KeywordAttributes
    /// True for a tombstone (`deleted_sequence IS NOT NULL`).
    public let isDeleted: Bool

    public init(id: KeywordID, parentID: KeywordID?, attributes: KeywordAttributes, isDeleted: Bool = false) {
        self.id = id
        self.parentID = parentID
        self.attributes = attributes
        self.isDeleted = isDeleted
    }

    public var name: String { attributes.name }
    public var lookup: String { KeywordName.lookup(attributes.name) }

    /// The row's state as a definition command records it.
    public var state: KeywordState {
        KeywordState(id: id, parentID: parentID, attributes: attributes, isDeleted: isDeleted)
    }
}

/// The whole mutable state of a keyword row: what a definition command changes and what its
/// undo restores (`definition_ops.payload`).
public struct KeywordState: Sendable, Hashable {
    public let id: KeywordID
    public var parentID: KeywordID?
    public var attributes: KeywordAttributes
    public var isDeleted: Bool

    public init(id: KeywordID, parentID: KeywordID?, attributes: KeywordAttributes, isDeleted: Bool) {
        self.id = id
        self.parentID = parentID
        self.attributes = attributes
        self.isDeleted = isDeleted
    }

    public func deleted(_ deleted: Bool) -> KeywordState {
        var copy = self
        copy.isDeleted = deleted
        return copy
    }
}

/// One keyword's change in a definition command. `before == nil`: the command created the row.
public struct KeywordChange: Sendable, Hashable {
    public let before: KeywordState?
    public let after: KeywordState

    public init(before: KeywordState?, after: KeywordState) {
        self.before = before
        self.after = after
    }

    public var keywordID: KeywordID { after.id }

    /// What an undo leaves: the state before, or the created row as a tombstone (a keyword row
    /// is never hard-deleted).
    public var reverted: KeywordState { before ?? after.deleted(true) }
}

/// A new keyword a command creates (the Keywording field, or Keyword List ▸ New Keyword).
public struct KeywordDraft: Sendable, Hashable {
    public let id: KeywordID
    /// An existing keyword, or a draft earlier in the same list.
    public let parentID: KeywordID?
    public let name: String

    public init(id: KeywordID = KeywordID(), parentID: KeywordID?, name: String) {
        self.id = id
        self.parentID = parentID
        self.name = name
    }
}

/// A keyword with its photo counts (the Keyword List).
public struct KeywordListEntry: Sendable, Hashable, Identifiable {
    public let keyword: Keyword
    /// Photos whose Saved head carries this keyword itself.
    public let directCount: Int
    /// Photos that carry this keyword or one of its live descendants (each photo once).
    public let inclusiveCount: Int

    public init(keyword: Keyword, directCount: Int, inclusiveCount: Int) {
        self.keyword = keyword
        self.directCount = directCount
        self.inclusiveCount = inclusiveCount
    }

    public var id: KeywordID { keyword.id }
}

/// The live keywords as a tree (parents before children; siblings by lookup key, then name).
public struct KeywordTree: Sendable, Hashable {
    public struct Row: Sendable, Hashable, Identifiable {
        public let entry: KeywordListEntry
        /// 0 for a root keyword.
        public let depth: Int
        public let hasChildren: Bool

        public var id: KeywordID { entry.keyword.id }
    }

    public static let maximumDepth = 32
    public static let empty = KeywordTree(entries: [])

    public let rows: [Row]
    private let byID: [KeywordID: KeywordListEntry]
    private let children: [KeywordID?: [KeywordID]]

    /// Tombstones are ignored; a keyword whose parent is missing or deleted is shown at the root
    /// (the verifier reports such rows; the list never hides a live keyword).
    public init(entries: [KeywordListEntry]) {
        var byID: [KeywordID: KeywordListEntry] = [:]
        for entry in entries where !entry.keyword.isDeleted { byID[entry.keyword.id] = entry }
        var children: [KeywordID?: [KeywordID]] = [:]
        for entry in byID.values {
            let parent = entry.keyword.parentID.flatMap { byID[$0] == nil ? nil : $0 }
            children[parent, default: []].append(entry.keyword.id)
        }
        for key in children.keys {
            children[key]?.sort { first, second in
                guard let a = byID[first]?.keyword, let b = byID[second]?.keyword else { return false }
                if a.lookup != b.lookup { return Array(a.lookup.utf8).lexicographicallyPrecedes(Array(b.lookup.utf8)) }
                if a.name != b.name { return Array(a.name.utf8).lexicographicallyPrecedes(Array(b.name.utf8)) }
                return a.id.networkOrderBytes.lexicographicallyPrecedes(b.id.networkOrderBytes)
            }
        }
        var rows: [Row] = []
        var visited = Set<KeywordID>()
        func walk(_ parent: KeywordID?, depth: Int) {
            guard depth <= Self.maximumDepth else { return }
            for id in children[parent] ?? [] where visited.insert(id).inserted {
                guard let entry = byID[id] else { continue }
                rows.append(Row(entry: entry, depth: depth, hasChildren: !(children[id] ?? []).isEmpty))
                walk(id, depth: depth + 1)
            }
        }
        walk(nil, depth: 0)
        self.rows = rows
        self.byID = byID
        self.children = children
    }

    public var isEmpty: Bool { rows.isEmpty }
    public var count: Int { byID.count }

    public func keyword(_ id: KeywordID) -> Keyword? { byID[id]?.keyword }
    public func entry(_ id: KeywordID) -> KeywordListEntry? { byID[id] }

    public func children(of parent: KeywordID?) -> [Keyword] {
        (children[parent] ?? []).compactMap { byID[$0]?.keyword }
    }

    /// The live child of `parent` with this name's lookup key.
    public func child(of parent: KeywordID?, named name: String) -> Keyword? {
        let key = KeywordName.lookup(name)
        return children(of: parent).first { $0.lookup == key }
    }

    /// Every live keyword with this name's lookup key, at any depth.
    public func keywords(named name: String) -> [Keyword] {
        let key = KeywordName.lookup(name)
        return rows.map(\.entry.keyword).filter { $0.lookup == key }
    }

    /// Names from the root to the keyword: ["Places", "Japan", "Kyoto"].
    public func path(of id: KeywordID) -> [String] {
        var names: [String] = []
        var current: KeywordID? = id
        var steps = 0
        while let next = current, let keyword = byID[next]?.keyword, steps <= Self.maximumDepth {
            names.append(keyword.name)
            current = keyword.parentID
            steps += 1
        }
        return names.reversed()
    }

    /// "Places > Japan > Kyoto".
    public func displayPath(of id: KeywordID) -> String {
        path(of: id).joined(separator: " > ")
    }

    /// The keyword and every live descendant, parents first.
    public func subtree(of id: KeywordID) -> [Keyword] {
        guard let root = byID[id]?.keyword else { return [] }
        var result = [root]
        var index = 0
        while index < result.count, result.count <= 100_000 {
            result.append(contentsOf: children(of: result[index].id))
            index += 1
        }
        return result
    }

    /// True when `ancestor` is `id` itself or one of its ancestors (a move under it would be a cycle).
    public func isAncestor(_ ancestor: KeywordID, of id: KeywordID) -> Bool {
        var current: KeywordID? = id
        var steps = 0
        while let next = current, steps <= Self.maximumDepth {
            if next == ancestor { return true }
            current = byID[next]?.keyword.parentID
            steps += 1
        }
        return false
    }
}

/// The Keywording field's syntax (S19 brief section 4): entries separated by commas; an entry
/// `Parent > Child` names a path from the root, parent first. (Lightroom Classic also accepts
/// `Child < Parent`; which form its field uses is unverified, C19-20, so only the documented
/// parent-first form is read and `<` is refused rather than guessed.)
public enum KeywordEntryParser {
    public static let maximumEntries = 64

    public enum Failure: Error, Sendable, Hashable {
        /// Nothing but separators and spaces.
        case empty
        /// An entry has an empty or invalid name (the 1-based entry number).
        case invalidName(entry: Int)
        case tooManyEntries
        /// `<` is not read (see the type's note).
        case unsupportedSeparator
        case tooDeep(entry: Int)
    }

    /// The typed paths in order, each as names from the root; duplicates (by lookup keys) removed.
    public static func parse(_ text: String) -> Result<[[String]], Failure> {
        guard !text.contains("<") else { return .failure(.unsupportedSeparator) }
        var paths: [[String]] = []
        var seen = Set<[String]>()
        for (index, entry) in text.split(separator: ",", omittingEmptySubsequences: false).enumerated() {
            if entry.allSatisfy(\.isWhitespace) { continue }
            var names: [String] = []
            for component in entry.split(separator: ">", omittingEmptySubsequences: false) {
                guard let name = KeywordName.normalized(String(component)), KeywordName.isTypable(name) else {
                    return .failure(.invalidName(entry: index + 1))
                }
                names.append(name)
            }
            guard names.count <= KeywordTree.maximumDepth else { return .failure(.tooDeep(entry: index + 1)) }
            if seen.insert(names.map(KeywordName.lookup)).inserted { paths.append(names) }
            guard paths.count <= maximumEntries else { return .failure(.tooManyEntries) }
        }
        return paths.isEmpty ? .failure(.empty) : .success(paths)
    }

    /// The text still being typed after the last comma, and inside it after the last `>`:
    /// what autocomplete completes.
    public static func completionPrefix(_ text: String) -> String {
        let entry = text.split(separator: ",", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let component = entry.split(separator: ">", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        return component.trimmingCharacters(in: .whitespaces)
    }
}

/// Typed keyword paths resolved against the live keywords: which existing keywords they mean and
/// which keywords must be created first.
public struct KeywordResolution: Sendable, Hashable {
    /// The keyword each typed path ends at (existing, or a draft's ID), without duplicates.
    public let assign: [KeywordID]
    /// New keywords, parents before children.
    public let create: [KeywordDraft]

    public init(assign: [KeywordID], create: [KeywordDraft]) {
        self.assign = assign
        self.create = create
    }

    /// Resolution rules:
    /// - a path `A > B` walks from the root by lookup key and creates what is missing;
    /// - a single name means the root keyword of that name, else the only live keyword of that
    ///   name anywhere, else a new root keyword (two keywords of one name in different places
    ///   make it ambiguous, so the root form is created rather than one of them guessed).
    public static func resolve(_ paths: [[String]], in tree: KeywordTree) -> KeywordResolution {
        var assign: [KeywordID] = []
        var create: [KeywordDraft] = []
        // Drafts by (parent, lookup key), so two typed paths share a new parent.
        var drafted: [DraftKey: KeywordID] = [:]
        for path in paths {
            guard let first = path.first else { continue }
            if path.count == 1, tree.child(of: nil, named: first) == nil, drafted[DraftKey(parent: nil, key: KeywordName.lookup(first))] == nil {
                let matches = tree.keywords(named: first)
                if matches.count == 1 {
                    if !assign.contains(matches[0].id) { assign.append(matches[0].id) }
                    continue
                }
            }
            var parent: KeywordID?
            var parentIsDraft = false
            for name in path {
                let key = DraftKey(parent: parent, key: KeywordName.lookup(name))
                if !parentIsDraft, let existing = tree.child(of: parent, named: name) {
                    parent = existing.id
                } else if let draft = drafted[key] {
                    parent = draft
                    parentIsDraft = true
                } else {
                    let draft = KeywordDraft(parentID: parent, name: name)
                    create.append(draft)
                    drafted[key] = draft.id
                    parent = draft.id
                    parentIsDraft = true
                }
            }
            if let leaf = parent, !assign.contains(leaf) { assign.append(leaf) }
        }
        return KeywordResolution(assign: assign, create: create)
    }

    private struct DraftKey: Hashable {
        let parent: KeywordID?
        let key: String
    }
}
