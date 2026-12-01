import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The SQL half of the promoted-orphan GC (S05b brief section 5; document 30 "GC runs only with
/// exclusive writer coordination after a fresh reachability mark over retained revisions,
/// snapshots, jobs, recovery and backup pins").
///
/// The mark R is every `artifacts` row (all are referenced by immutable revisions: no history
/// pruning in R1) ∪ every `backup_artifacts` pin ∪ the hashes the caller holds in memory. Every
/// table that references `artifacts(artifact_hash)` must be listed in ``registry``; a slice that
/// adds such a table (checkpoint artifacts, profiles, job items) extends it, and the independent
/// verifier (V57) fails on an unregistered artifact foreign key.
///
/// The cleanup deletes **no catalog rows**: it removes only unreferenced artifact files. Rows
/// are never purged in R1, and v4's `batches_permanent` and `batch_items_permanent` triggers would
/// refuse it anyway. A later purge of removed photos (S19 Remove from Catalog) needs a migration
/// that relaxes those triggers first; until then their rows (and the revisions they name) keep
/// their artifacts reachable, which the report counts as `keptReferenced`.
enum StorageGC {
    /// Tables whose rows reference artifact hashes and the column, covered by the mark.
    static let registry: [(table: String, column: String)] = [
        ("revision_artifacts", "artifact_hash"),
        ("backup_artifacts", "artifact_hash"),
        // S23c (v14): kept Lightroom previews and Smart Previews (authoritative for offline originals).
        ("lightroom_previews", "artifact_hash"),
        ("lightroom_smart_previews", "artifact_hash"),
    ]
    static let batchSize = 256

    static func mark(_ db: Database) throws -> StorageMarkFacts {
        var registered: [SHA256Digest: Int64] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT artifact_hash, byte_length FROM artifacts") {
            registered[try StoredValues.digest(row["artifact_hash"], column: "artifact_hash")] =
                try StoredValues.integer(row["byte_length"], column: "byte_length")
        }
        var pinned = Set<SHA256Digest>()
        for (table, column) in registry where table != "revision_artifacts" {
            // S23c: a table of a later migration is absent on an older catalog (nothing to pin there).
            guard try db.tableExists(table) else { continue }
            for value in try DatabaseValue.fetchAll(db, sql: "SELECT DISTINCT \(column) FROM \(table)") {
                pinned.insert(try StoredValues.digest(value, column: column))
            }
        }
        try requireRegistryCoversForeignKeys(db)
        return StorageMarkFacts(registered: registered, pinned: pinned, registry: registry.map { "\($0.table).\($0.column)" })
    }

    /// Refuses to plan a sweep when a table references `artifacts` but is not in the registry.
    static func requireRegistryCoversForeignKeys(_ db: Database) throws {
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
        let known = Set(registry.map(\.table))
        for table in tables {
            let references = try Row.fetchAll(db, sql: "SELECT \"table\" FROM pragma_foreign_key_list(?)", arguments: [table])
            for reference in references where (reference["table"] as String?) == "artifacts" && !known.contains(table) {
                throw PhotoError(.integrityFailure, safeDiagnostic: "an artifact reference is not registered in the storage cleanup mark")
            }
        }
    }

    /// Re-checks each candidate inside the caller's writer transaction and removes those still
    /// unreferenced. A removal failure is counted, never fatal.
    static func sweep(
        _ db: Database, _ batch: [SHA256Digest], active: Set<SHA256Digest>, remove: (SHA256Digest) throws -> Bool
    ) throws -> StorageSweepOutcome {
        var removed: [SHA256Digest] = []
        var kept: [SHA256Digest] = []
        var failures = 0
        for hash in batch {
            if active.contains(hash) {
                kept.append(hash)
                continue
            }
            var referenced = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM artifacts WHERE artifact_hash = ?", arguments: [StoredValues.blob(hash)]
            ) ?? 1
            for (table, column) in registry where referenced == 0 {
                guard try db.tableExists(table) else { continue }
                referenced += try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM \(table) WHERE \(column) = ?", arguments: [StoredValues.blob(hash)]
                ) ?? 1
            }
            guard referenced == 0 else {
                kept.append(hash)
                continue
            }
            do {
                if try remove(hash) {
                    removed.append(hash)
                } else {
                    // The file changed since the plan (refreshed by a new reference): kept.
                    kept.append(hash)
                }
            } catch {
                failures += 1
            }
        }
        return StorageSweepOutcome(removed: removed, keptOnRecheck: kept, failures: failures)
    }

    static func sha256Hex(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        for byte in ParserSHA256.digest([UInt8](data)) {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
