import Foundation
import PhotoDomain

// Virtual copies and stacks (S20c; S20 brief sections 4 and 5; ADR-051). Their commands are
// Library ops (`variant.create`, `variant.rename`, `stack.*`) committed through
// ``CollectionStore/commitLibraryOpChunk(_:)`` on the one Library undo list; this protocol holds
// the reads the application plans them from (in submission order, so each plan sees the catalog as
// every earlier command left it).

/// Reads of virtual copies and stacks (PhotoCatalog implements them on schema 11).
public protocol VariantStackStore: AnyObject, Sendable {
    /// Every stack that holds at least one of `variants` (live or dormant rows), with its rows in
    /// position order and which members are live.
    func stacks(containing variants: [VariantID]) async throws -> [StackSnapshot]
    /// The variants, in the order asked (unknown IDs are omitted).
    func variantRecords(_ variants: [VariantID]) async throws -> [VariantRecord]
    /// The live virtual copies of every asset whose master is among `variants` (Remove from Catalog
    /// of a master removes its copies too, U20-7), in creation order; the masters themselves are not
    /// listed.
    func liveCopies(ofMasters variants: [VariantID]) async throws -> [VariantID]
}
