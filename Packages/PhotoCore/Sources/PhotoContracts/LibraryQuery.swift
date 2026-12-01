import Foundation
import PhotoDomain

/// Whether the open catalog's schema supports the Library grid (S03 needs migration v2).
public enum LibrarySupport: Sendable, Hashable {
    case supported
    /// An older catalog opened read-only because it needs a migration (C-1/C-8).
    case needsMigration
    /// A newer catalog whose layout this build does not know.
    case unsupportedSchema
}

/// What the grid asks for (S19a): a source, an optional filter rule and a sort order. A value:
/// the same request always names the same query, and nothing in it is ever SQL.
public struct LibraryQueryRequest: Sendable, Hashable {
    public var source: LibrarySource
    /// nil = no filter (Filters Off, or nothing set in the filter bar).
    public var rule: LibraryRule?
    public var sort: LibrarySort

    public init(source: LibrarySource = .allPhotographs, rule: LibraryRule? = nil, sort: LibrarySort = .standard) {
        self.source = source
        self.rule = rule
        self.sort = sort
    }

    /// All Photographs, no filter, capture time ascending: the grid's order since S03.
    public static let standard = LibraryQueryRequest()
}

/// The displayed variant IDs in order, and how many the source holds before the filter (the
/// footer's "312 of 10,000 photos"). Both come from one read snapshot.
public struct LibraryQueryResult: Sendable, Hashable {
    public let variantIDs: [VariantID]
    public let totalCount: Int

    public init(variantIDs: [VariantID], totalCount: Int) {
        self.variantIDs = variantIDs
        self.totalCount = totalCount
    }
}

/// A metadata column's counts (S19a "Metadata ▾"): the values of `column` among the photos of
/// `source` that `rule` matches (the other filters and the columns to the column's left), with
/// how many photos have each.
public struct LibraryFacetRequest: Sendable, Hashable {
    public var source: LibrarySource
    public var rule: LibraryRule?
    public var column: LibraryMetadataColumn

    public init(source: LibrarySource = .allPhotographs, rule: LibraryRule? = nil, column: LibraryMetadataColumn) {
        self.source = source
        self.rule = rule
        self.column = column
    }
}

public struct LibraryFacetCount: Sendable, Hashable {
    public let value: LibraryFacetValue
    public let count: Int

    public init(value: LibraryFacetValue, count: Int) {
        self.value = value
        self.count = count
    }
}

/// Grid queries (implemented by PhotoCatalog). IDs only for the whole list; descriptors
/// only for requested IDs.
public protocol LibraryQuery: AnyObject, Sendable {
    var librarySupport: LibrarySupport { get }
    /// Every variant ID in displayed order `(capture_time, asset_id, variant_id)`; NULL
    /// capture times first (documents 17/30: deterministic tie-breaks). S20c (schema 11): an
    /// asset's variants in creation order (master first), and the stack display rule (a collapsed
    /// stack by its top only; an expanded one together in stack order at its top's place).
    func variantIDsInDisplayOrder() async throws -> [VariantID]
    /// The variant IDs of `request.source` that match `request.rule`, in `request.sort` order
    /// (S19a). The rule is compiled through a whitelist with bound arguments only; an invalid
    /// rule is `invalidInput` and nothing is read. `LibraryQueryRequest.standard` returns exactly
    /// ``variantIDsInDisplayOrder()``.
    func variantIDs(matching request: LibraryQueryRequest) async throws -> LibraryQueryResult
    /// The values and counts of one metadata column (S19a), in display order
    /// (``LibraryFacetValue/displayOrder(_:_:)``). Names that differ only by canonical
    /// equivalence are one value (precomposed). An invalid rule is `invalidInput`.
    func facetCounts(matching request: LibraryFacetRequest) async throws -> [LibraryFacetCount]
    /// Descriptors for the given IDs (any order; unknown IDs are omitted).
    func variantDescriptors(for ids: [VariantID]) async throws -> [VariantDescriptor]
    func sourceRootRecords() async throws -> [SourceRootRecord]
}

public enum LibraryRuleDecodeContext: Sendable, Hashable {
    /// Stored bytes: a rule this build cannot read is `unsupportedOperation` ("needs a newer
    /// TruongRoom": shown, never partly evaluated) or `integrityFailure` (damaged).
    case read
    /// Bytes about to be stored: every rejection is `invalidInput`, and nothing is written.
    case write
}

/// Encodes a rule to its canonical version 1 bytes and decodes stored bytes with the strict
/// decoder (implemented by PhotoCatalog over PhotoParsers, like ``RecipeCodec``).
public protocol LibraryRuleCodec: Sendable {
    /// The canonical bytes, after the strict decoder accepted them and returned the same rule
    /// (the write-time self-consistency gate). `invalidInput` otherwise.
    func encode(_ rule: LibraryRule) throws(PhotoError) -> Data
    func decode(_ bytes: Data, context: LibraryRuleDecodeContext) throws(PhotoError) -> LibraryRule
}
