import Foundation
import PhotoDomain

/// Develop's read-only catalog queries (S04). S04 writes nothing to the catalog: no
/// commands, revisions, history or asset rows (D4-1).
public protocol DevelopQuery: AnyObject, Sendable {
    /// The head revision, asset and primary location facts of one variant, or nil when
    /// the variant is not in the catalog.
    func developSource(for variantID: VariantID) async throws -> DevelopSourceRecord?
    /// S20d (S20 brief section 6.3): the revision Develop's Before pane shows for `variantID`:
    /// `revision` when given (a snapshot's or a History step's; it must belong to the variant), else
    /// the variant's import baseline (`variants.baseline_revision`, schema 10; the variant's first
    /// revision before it). Read-only; nil when the variant or the revision is not there.
    func comparisonRevision(for variantID: VariantID, revision: RevisionID?) async throws -> ComparisonRevision?
}

extension DevelopQuery {
    /// Test doubles that predate S20d have no Before source.
    public func comparisonRevision(for variantID: VariantID, revision: RevisionID?) async throws -> ComparisonRevision? { nil }
}

/// S20d: one stored revision as the Before pane renders it: its exact bytes and hash, and the
/// recipe as the strict decoder read them (nil with `recipeFailure` when it rejected them; the
/// Before pane then says it cannot be shown, never substitutes another recipe).
public struct ComparisonRevision: Sendable, Hashable {
    public let variantID: VariantID
    public let revisionID: RevisionID
    /// True for the variant's import baseline (`baseline_revision`).
    public let isBaseline: Bool
    public let recipeBytes: Data
    public let recipeHash: SHA256Digest
    public let recipe: DevelopRecipe?
    public let recipeFailure: PhotoError?

    public init(
        variantID: VariantID, revisionID: RevisionID, isBaseline: Bool, recipeBytes: Data, recipeHash: SHA256Digest, recipe: DevelopRecipe?,
        recipeFailure: PhotoError? = nil
    ) {
        self.variantID = variantID
        self.revisionID = revisionID
        self.isBaseline = isBaseline
        self.recipeBytes = recipeBytes
        self.recipeHash = recipeHash
        self.recipe = recipe
        self.recipeFailure = recipe == nil
            ? (recipeFailure ?? PhotoError(.unsupportedOperation, safeDiagnostic: "the revision's recipe was not decoded"))
            : nil
    }
}
