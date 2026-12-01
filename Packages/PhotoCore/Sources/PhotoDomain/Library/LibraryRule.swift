import Foundation

// The Library filter-rule format, version 1 (S19 brief section 2.6; S19a). One rule tree is
// shared by the filter bar (S19a) and smart collections (S19b). It is a value: the catalog
// compiles it to SQL through a whitelist with bound arguments only (`PhotoCatalog/Queries/
// RuleCompiler`), and no user text is ever part of a statement.
//
// Canonical bytes (`LibraryRuleCodec.encode`, PhotoContracts; written by PhotoParsers'
// `LibraryRuleWriter`): UTF-8 JSON with keys in byte order and no spaces,
//
//     {"match":"all","rules":[{"field":"rating","op":">=","value":3},
//                             {"group":{"match":"any","rules":[…]}}],"v":1}
//
// ≤ 64 KiB, depth ≤ 4 (the root is depth 1), ≤ 64 nodes. The strict decoder and the canonical
// writer of these bytes are `PhotoParsers/Library/RuleDecoder` (fuzzed on Linux, with their round
// trip); `LibraryRuleCodec` maps between its parsed tree and these types.
//
// What version 1 evaluates in S19a: `pick ==`; `rating ==, >=, <=`; `colorLabel in`;
// `edited ==`; `availability in`; `fileType in`; `camera`/`lens ==, in, empty`;
// `iso`/`focalLength between`; `captureTime between`; `text contains, startsWith` over
// `scope ⊆ {camera, filename, lens}`. S19c adds `keyword anyOf, allOf, noneOf` (a list of
// keyword IDs), `keyword empty` (a boolean; the brief's `notEmpty` is read as `empty false`) and
// the text scopes `title`, `caption` and `keywords` (the filter bar's text searches them too).
// The brief's other names (`collection`, `folder`, `captureTime inLast`, and the `unsupported`
// node) are **reserved**: the decoder answers "needs a newer TruongRoom" for them (never a
// partial evaluation) until a slice defines them.

/// How a group combines its rules.
public enum LibraryRuleMatch: String, Sendable, Hashable, CaseIterable {
    /// Every rule holds (an empty group holds).
    case all
    /// At least one rule holds (an empty group does not hold).
    case any
    /// No rule holds (an empty group holds).
    case none
}

/// `rating` operators.
public enum LibraryRatingComparison: String, Sendable, Hashable, CaseIterable {
    case equal = "=="
    case atLeast = ">="
    case atMost = "<="

    /// "≥", "=", "≤" for the filter bar and summaries.
    public var symbol: String {
        switch self {
        case .equal: "="
        case .atLeast: "≥"
        case .atMost: "≤"
        }
    }
}

/// `fileType` values (S19 brief section 2.6). The catalog derives a photo's type from the
/// ImageIO type identifier recorded at import: `com.adobe.raw-image` is DNG, `public.jpeg`,
/// `public.heic`/`public.heif`, `public.tiff` and `public.png` are the rendered formats, and
/// every other imported type is a camera RAW (import admits nothing else; S03, ADR-047).
public enum LibraryFileType: String, Sendable, Hashable, CaseIterable {
    case raw = "RAW"
    case dng = "DNG"
    case jpeg = "JPEG"
    case heif = "HEIF"
    case tiff = "TIFF"
    case png = "PNG"
}

/// What a `text` rule searches (version 1 as evaluated by S19a).
public enum LibraryTextScope: String, Sendable, Hashable, CaseIterable {
    /// `coalesce(model, make)`: what Quick Info shows as Camera.
    case camera
    /// The last path component of the primary location.
    case filename
    case lens
    /// S19c: the title the photo shows in the Metadata panel: the catalog's value (an explicitly
    /// empty one included), else the one the file declared at import.
    case title
    /// S19c: the caption, the same way as the title.
    case caption
    /// S19c: the names of the keywords the photo has: those its Saved head carries and every
    /// live keyword they are inside (the meaning of ``LibraryKeywordCondition``).
    case keywords

    /// The scopes whose values travel on revisions (S19c descriptive metadata), so a head move
    /// or a keyword definition change can change what they match.
    public static let descriptive: Set<LibraryTextScope> = [.title, .caption, .keywords]
}

public enum LibraryTextMatch: String, Sendable, Hashable, CaseIterable {
    case contains
    case startsWith
}

/// `camera` and `lens` operators.
public enum LibraryNameCondition: Sendable, Hashable {
    /// `==`: exactly this text (byte-exact up to canonical equivalence: the NFC or the NFD form).
    case equals(String)
    /// `in`: exactly one of these texts (each up to canonical equivalence).
    case anyOf(Set<String>)
    /// `empty`: true = the file declares none; false = it declares one.
    case empty(Bool)
}

/// `keyword` operators (S19c). A photo *has* a keyword when its Saved head carries that keyword or
/// one of its live descendants (a photo tagged "Kyoto" has "Japan"); a tombstoned keyword is had
/// by no photo.
public enum LibraryKeywordCondition: Sendable, Hashable {
    /// The photo has at least one of these keywords.
    case anyOf(Set<KeywordID>)
    /// The photo has every one of these keywords.
    case allOf(Set<KeywordID>)
    /// The photo has none of these keywords.
    case noneOf(Set<KeywordID>)
    /// true = the photo has no live keyword at all; false = it has at least one.
    case empty(Bool)
}

/// One `{field, op, value}` rule.
public enum LibraryCondition: Sendable, Hashable {
    case pick(Pick)
    case rating(LibraryRatingComparison, Rating)
    case colorLabel(Set<ColorLabel>)
    /// The head recipe differs from the variant's baseline recipe ("Edited in TruongRoom",
    /// C19-10; a flag, rating or label never makes a photo edited: they copy the recipe bytes).
    case edited(Bool)
    case availability(Set<LocationAvailability>)
    case fileType(Set<LibraryFileType>)
    case camera(LibraryNameCondition)
    case lens(LibraryNameCondition)
    /// Inclusive bounds; a photo without an ISO value never matches.
    case iso(lower: Int, upper: Int)
    /// Inclusive bounds in millimetres; a photo without a focal length never matches.
    case focalLength(lower: Double, upper: Double)
    /// Inclusive bounds in floating-local milliseconds (S03 C-9); a photo without a capture
    /// time never matches.
    case captureTime(lower: Int64, upper: Int64)
    /// Case-insensitive for ASCII letters only (SQLite's built-in folding; the system SQLite has
    /// no ICU); canonically equivalent spellings are equal (the NFC or the NFD form of the text
    /// matches). It matches when any scope matches.
    case text(LibraryTextMatch, String, scope: Set<LibraryTextScope>)
    /// S19c: the photo's keywords (see ``LibraryKeywordCondition``).
    case keyword(LibraryKeywordCondition)
    /// S20c: true = the photo is a virtual copy (`variants.copy_of_variant` is set); false = a
    /// master. Field `virtualCopy`, operator `==`, a boolean (an older build reads it as a rule of a
    /// newer TruongRoom and shows nothing, never a partial evaluation).
    case virtualCopy(Bool)
}

public indirect enum LibraryRuleNode: Sendable, Hashable {
    case condition(LibraryCondition)
    case group(LibraryRule)
}

/// A rule group; the root of a rule tree is a group.
public struct LibraryRule: Sendable, Hashable {
    public static let formatVersion = 1
    public static let maximumByteCount = 64 * 1024
    public static let maximumDepth = 4
    public static let maximumNodes = 64
    /// Texts (a search text, a camera or lens name): 1…256 Unicode scalars, no control characters.
    public static let maximumTextScalars = 256
    public static let maximumSetCount = 64
    public static let maximumISO = 100_000_000
    public static let maximumFocalLength = 100_000.0
    /// Year 0001…9999 in floating-local milliseconds.
    public static let captureTimeRange: ClosedRange<Int64> = -62_135_596_800_000...253_402_300_799_999

    public var match: LibraryRuleMatch
    public var rules: [LibraryRuleNode]

    public init(match: LibraryRuleMatch = .all, rules: [LibraryRuleNode] = []) {
        self.match = match
        self.rules = rules
    }

    /// Conditions and nested groups below this group (the root itself is not counted).
    public var nodeCount: Int {
        var count = 0
        for node in rules {
            count += 1
            if case .group(let group) = node { count += group.nodeCount }
        }
        return count
    }

    /// 1 for a group without nested groups.
    public var depth: Int {
        var deepest = 0
        for node in rules {
            if case .group(let group) = node { deepest = max(deepest, group.depth) }
        }
        return deepest + 1
    }

    /// True when a flag, rating, label, edit or descriptive change (keywords, a title or caption
    /// text scope) can change which photos match, so an acknowledged head move must re-run the
    /// query (capture time, camera, lens and file facts never change).
    public var dependsOnHeadState: Bool {
        for node in rules {
            switch node {
            case .group(let group):
                if group.dependsOnHeadState { return true }
            case .condition(let condition):
                switch condition {
                // A keyword change is a head move too (descriptive metadata travels on revisions).
                case .pick, .rating, .colorLabel, .edited, .keyword: return true
                case .text(_, _, let scope):
                    if !scope.isDisjoint(with: LibraryTextScope.descriptive) { return true }
                case .availability, .fileType, .camera, .lens, .iso, .focalLength, .captureTime, .virtualCopy: break
                }
            }
        }
        return false
    }

    /// The bounds of version 1. A rule that fails here is never encoded, stored or compiled.
    public func validate() throws(PhotoError) {
        guard depth <= Self.maximumDepth else {
            throw PhotoError(.invalidInput, safeDiagnostic: "filter rule is nested deeper than \(Self.maximumDepth)")
        }
        guard nodeCount <= Self.maximumNodes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "filter rule has more than \(Self.maximumNodes) rules")
        }
        try validateNodes()
    }

    private func validateNodes() throws(PhotoError) {
        for node in rules {
            switch node {
            case .group(let group):
                try group.validateNodes()
            case .condition(let condition):
                try Self.validate(condition)
            }
        }
    }

    static func validate(_ condition: LibraryCondition) throws(PhotoError) {
        switch condition {
        case .pick, .rating, .edited, .virtualCopy:
            return
        case .colorLabel(let labels):
            try requireSet(labels.count, of: "color label")
        case .availability(let values):
            try requireSet(values.count, of: "availability")
        case .fileType(let types):
            try requireSet(types.count, of: "file type")
        case .camera(let name), .lens(let name):
            switch name {
            case .equals(let text):
                try requireText(text)
            case .anyOf(let texts):
                try requireSet(texts.count, of: "name")
                for text in texts { try requireText(text) }
            case .empty:
                return
            }
        case .iso(let lower, let upper):
            guard lower >= 0, upper <= maximumISO, lower <= upper else {
                throw PhotoError(.invalidInput, safeDiagnostic: "filter rule ISO bounds are out of range")
            }
        case .focalLength(let lower, let upper):
            guard lower.isFinite, upper.isFinite, lower >= 0, upper <= maximumFocalLength, lower <= upper else {
                throw PhotoError(.invalidInput, safeDiagnostic: "filter rule focal length bounds are out of range")
            }
        case .captureTime(let lower, let upper):
            guard captureTimeRange.contains(lower), captureTimeRange.contains(upper), lower <= upper else {
                throw PhotoError(.invalidInput, safeDiagnostic: "filter rule capture time bounds are out of range")
            }
        case .text(_, let text, let scope):
            try requireText(text)
            try requireSet(scope.count, of: "text scope")
        case .keyword(let keyword):
            switch keyword {
            case .anyOf(let ids), .allOf(let ids), .noneOf(let ids):
                try requireSet(ids.count, of: "keyword")
            case .empty:
                return
            }
        }
    }

    private static func requireSet(_ count: Int, of name: String) throws(PhotoError) {
        guard count >= 1, count <= maximumSetCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "filter rule \(name) list must hold 1...\(maximumSetCount) values")
        }
    }

    /// 1…256 Unicode scalars, none of them a C0 control or DEL.
    public static func isValidText(_ text: String) -> Bool {
        var count = 0
        for scalar in text.unicodeScalars {
            count += 1
            if count > maximumTextScalars || scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        return count >= 1
    }

    private static func requireText(_ text: String) throws(PhotoError) {
        guard isValidText(text) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "filter rule text must be 1...\(maximumTextScalars) characters without control characters")
        }
    }
}
