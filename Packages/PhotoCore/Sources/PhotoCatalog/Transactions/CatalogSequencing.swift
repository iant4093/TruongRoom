import Foundation
import GRDB
import PhotoDomain

/// Sequence allocation and compare-and-advance head primitives (document 30: "A command
/// allocates its sequence in the same writer transaction that updates catalog_info.
/// Enforce expected generation using UPDATE variants ... WHERE variant_id=? AND
/// generation=?; require exactly one changed row").
///
/// Internal on purpose: S02 ships no public edit API. S03 (baseline revisions) and S05
/// (edits) call these from inside one writer transaction together with the command,
/// revision and history rows, so a failure rolls all of them back.
enum CatalogSequencing {
    /// Advances `catalog_info.committed_sequence` by one and returns the new command
    /// sequence. Must run inside the writer transaction that records the command.
    static func allocateCommandSequence(_ db: Database) throws -> CommandSequence {
        guard db.isInsideTransaction else {
            throw PhotoError(.invalidInput, safeDiagnostic: "sequence allocation requires a writer transaction")
        }
        guard let stored = try Int64.fetchOne(db, sql: "SELECT committed_sequence FROM catalog_info WHERE singleton = 1") else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "catalog_info row is missing")
        }
        let next = try CatalogSequence(stored).nextCommandSequence()
        try db.execute(
            sql: "UPDATE catalog_info SET committed_sequence = ? WHERE singleton = 1 AND committed_sequence = ?",
            arguments: [next.rawValue, stored]
        )
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "committed_sequence changed concurrently")
        }
        return next
    }

    /// Moves a variant's head to `newHead` only if its generation still equals `expected`,
    /// and returns the new generation. Zero changed rows → `staleGeneration` with no
    /// change; the caller's transaction must then roll back (no acknowledgement).
    static func advanceHead(
        _ db: Database, variant: VariantID, expected: VariantGeneration, newHead: RevisionID
    ) throws -> VariantGeneration {
        guard db.isInsideTransaction else {
            throw PhotoError(.invalidInput, safeDiagnostic: "head update requires a writer transaction")
        }
        let next = try expected.next()
        // S19c: the keyword mirror follows the head in the same transaction (verifier V85). The
        // old head's set is read before the move; a catalog without the S19c tables has no mirror.
        let mirrored = try DescriptiveSchema.isPresent(db)
        let oldDescriptive = try mirrored ? DescriptiveSets.headHash(db, variant: variant) : nil
        try db.execute(
            sql: "UPDATE variants SET head_revision = ?, generation = ? WHERE variant_id = ? AND generation = ?",
            arguments: [StoredValues.blob(newHead), next.rawValue, StoredValues.blob(variant), expected.rawValue]
        )
        let changed = db.changesCount
        switch changed {
        case 1:
            if mirrored { try KeywordMirror.refresh(db, variant: variant, oldHash: oldDescriptive, newHead: newHead) }
            return next
        case 0:
            throw PhotoError(
                .staleGeneration, retryability: .transient,
                safeDiagnostic: "variant generation is no longer \(expected.rawValue)"
            )
        default:
            throw PhotoError(.integrityFailure, safeDiagnostic: "head update changed \(changed) rows")
        }
    }
}
