import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// S22b sidecar reads on schema 12 catalogs (migration v12; S22 brief section 9). The rows are
/// written only inside an import chunk's writer transaction, by the registration of the RAW they
/// belong to (``SidecarReadWriter``); reads run on the reader pool.
extension GRDBCatalogStore: SidecarReadStore {
    var hasSidecarReads: Bool { summary.schemaVersion.rawValue >= V12SidecarReadSchema.version }

    public var sidecarStore: (any SidecarReadStore)? { hasSidecarReads ? self : nil }

    public func sidecarPairMembers(job: JobID, pairKeys: [String]) async throws -> [SidecarPairMember] {
        let keys = Array(Set(pairKeys)).sorted()
        guard !keys.isEmpty else { return [] }
        return try await read("read sidecar pair members") { db in
            let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")
            var arguments: [DatabaseValue] = [StoredValues.blob(job)]
            arguments += keys.map(\.databaseValue)
            arguments.append(SidecarLimits.maximumPairMembers.databaseValue)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT ordinal, relative_path, file_class, discovered_size, discovered_mtime_ns FROM import_items
                    WHERE job_id = ? AND pair_key IN (\(placeholders)) ORDER BY ordinal LIMIT ?
                    """,
                arguments: StatementArguments(arguments)
            )
            return try rows.map { row in
                guard let fileClass = ImportFileClass(rawValue: row["file_class"]) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "unknown import file class")
                }
                return SidecarPairMember(
                    ordinal: row["ordinal"], relativePath: row["relative_path"], fileClass: fileClass, discoveredSize: row["discovered_size"],
                    discoveredModificationNanoseconds: row["discovered_mtime_ns"]
                )
            }
        }
    }

    public func sidecarReportRows(job: JobID, after ordinal: Int64?, limit: Int) async throws -> [(ordinal: Int64, row: SidecarReportRow)] {
        guard hasSidecarReads else { return [] }
        let window = min(max(limit, 1), SidecarLimits.reportWindow)
        return try await read("read sidecar report rows") { db in
            try SidecarReadQueries.rows(db, job: job, after: ordinal ?? -1, limit: window)
        }
    }

    public func sidecarSummary(job: JobID) async throws -> SidecarImportSummary? {
        guard hasSidecarReads else { return nil }
        return try await read("summarize sidecar reads") { db in
            var summary = SidecarImportSummary()
            var after: Int64 = -1
            while true {
                let page = try SidecarReadQueries.rows(db, job: job, after: after, limit: SidecarLimits.reportWindow)
                for entry in page { summary.add(entry.row) }
                guard let last = page.last, page.count == SidecarLimits.reportWindow else { break }
                after = last.ordinal
            }
            return summary.sidecarsFound == 0 ? nil : summary
        }
    }

    public func variantsWithSidecarLensSettings(among variants: [VariantID]) async throws -> Set<VariantID> {
        guard hasSidecarReads, !variants.isEmpty else { return [] }
        return try await read("read sidecar lens settings") { db in
            var found = Set<VariantID>()
            for window in stride(from: 0, to: variants.count, by: SidecarLimits.reportWindow).map({ Array(variants[$0..<min($0 + SidecarLimits.reportWindow, variants.count)]) }) {
                let placeholders = Array(repeating: "?", count: window.count).joined(separator: ",")
                let values = try DatabaseValue.fetchAll(
                    db, sql: "SELECT variant_id FROM sidecar_reads WHERE lens_settings = 1 AND variant_id IN (\(placeholders))",
                    arguments: StatementArguments(window.map { StoredValues.blob($0) })
                )
                for value in values { found.insert(try StoredValues.entityID(value, column: "variant_id")) }
            }
            return found
        }
    }

    public func retainedSidecar(variant: VariantID) async throws -> RetainedSidecarBytes? {
        guard hasSidecarReads else { return nil }
        return try await read("read a retained sidecar") { db in
            // Batch B1-I: the one retained-interchange store (migration v13 moved v12's `retained_sidecars` rows there).
            if try RetainedInterchange.isPresent(db) {
                guard let kept = try RetainedInterchange.decoded(db, owner: variant.uuid, role: RetainedInterchange.sidecarRole) else { return nil }
                return RetainedSidecarBytes(variantID: variant, bytes: Data(kept.bytes), sha256: kept.sha256)
            }
            guard let row = try Row.fetchOne(
                db, sql: "SELECT sidecar_sha256, decoded_length, compressed FROM retained_sidecars WHERE variant_id = ?",
                arguments: [StoredValues.blob(variant)]
            ) else { return nil }
            let digest = try StoredValues.digest(row["sidecar_sha256"], column: "sidecar_sha256")
            let decoded = try SidecarReadWriter.inflate(row["compressed"] as Data, decodedLength: row["decoded_length"], expected: digest)
            return RetainedSidecarBytes(variantID: variant, bytes: Data(decoded), sha256: digest)
        }
    }
}

enum SidecarReadQueries {
    /// One window of report rows with the photo's file name (the RAW item's last path component)
    /// and whether its XMP companion, when the job attached one, was a different byte sequence
    /// from the one read (`import_items.source_hash` of the companion).
    static func rows(_ db: Database, job: JobID, after: Int64, limit: Int) throws -> [(ordinal: Int64, row: SidecarReportRow)] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT s.ordinal, s.variant_id, s.sidecar_file_name, s.sidecar_sha256, s.process_version, s.outcome, s.reason, s.error,
                       s.applied, s.substituted, s.deferred, s.unsupported, s.unknown, s.default_assumed, s.unverified_mapping,
                       s.local_corrections, s.lens_settings, s.rating, s.label, s.detail, i.relative_path,
                       c.state AS companion_state, c.source_hash AS companion_hash
                FROM sidecar_reads s
                JOIN import_items i ON i.job_id = s.job_id AND i.ordinal = s.ordinal
                LEFT JOIN import_items c ON c.job_id = s.job_id AND c.ordinal = s.sidecar_ordinal
                WHERE s.job_id = ? AND s.ordinal > ? ORDER BY s.ordinal LIMIT ?
                """,
            arguments: [StoredValues.blob(job), after, limit]
        )
        return try rows.map { row -> (ordinal: Int64, row: SidecarReportRow) in
            guard let outcome = SidecarOutcome(rawValue: row["outcome"]) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "unknown sidecar outcome")
            }
            let detail = try CanonicalJSON.decode(SidecarReadReport.self, from: row["detail"])
            let sha = try StoredValues.optionalDigest(row["sidecar_sha256"], column: "sidecar_sha256")
            let companionHash = try StoredValues.optionalDigest(row["companion_hash"], column: "source_hash")
            let companionState: String? = row["companion_state"]
            // Only an attached companion (`imported`, `attachedSidecar`) is compared; a pending or
            // failed one has no verified bytes yet.
            let differs = companionState == ImportItemState.imported.rawValue && sha != nil && companionHash != nil && companionHash != sha
            let relativePath: String = row["relative_path"]
            let ordinal: Int64 = row["ordinal"]
            return (ordinal: ordinal, row: SidecarReportRow(
                fileName: (relativePath as NSString).lastPathComponent, variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"),
                outcome: outcome, reason: row["reason"], error: row["error"], sidecarFileName: row["sidecar_file_name"], sidecarSHA256: sha,
                processVersion: row["process_version"],
                counts: SidecarCounts(
                    applied: row["applied"], substituted: row["substituted"], deferred: row["deferred"], unsupported: row["unsupported"],
                    unknown: row["unknown"], defaultAssumed: row["default_assumed"], unverifiedMapping: row["unverified_mapping"]
                ),
                rating: row["rating"], label: row["label"], defaultAssumedFields: detail.defaultAssumed,
                unverifiedMappingFields: detail.unverifiedMapping, localCorrections: row["local_corrections"],
                lensSettings: (row["lens_settings"] as Int64) == 1, copyDiffers: differs
            ))
        }
    }
}

/// The rows a RAW's registration writes for its sidecar, inside the chunk's transaction, after the
/// registration's own rows (S22 brief section 9 items 4–6).
enum SidecarReadWriter {
    static func hasTables(_ db: Database) throws -> Bool {
        try db.tableExists("sidecar_reads")
    }

    static func record(
        _ db: Database, job: JobID, ordinal: Int64, variant: VariantID, command: CommandID, _ record: SidecarReadRecord
    ) throws {
        guard try hasTables(db) else {
            throw PhotoError(.unsupportedOperation, commandID: command, safeDiagnostic: "this catalog cannot record sidecar reads")
        }
        let report = record.report
        let detail = try CanonicalJSON.encode(report)
        guard detail.count >= 2, detail.count <= 65536 else {
            throw PhotoError(.invalidInput, commandID: command, safeDiagnostic: "the sidecar report is \(detail.count) bytes; allowed 65536")
        }
        let counts = record.counts
        // Typed intermediates keep the type checker within budget (one value per column, in order).
        let sidecarOrdinal: DatabaseValue = record.sidecarOrdinal?.databaseValue ?? .null
        let sidecarSHA: DatabaseValue = report.sidecarSHA256.map { StoredValues.blob($0) } ?? .null
        let sidecarSize: DatabaseValue = report.sidecarSize?.databaseValue ?? .null
        let processVersion: DatabaseValue = report.processVersion?.databaseValue ?? .null
        let reason: DatabaseValue = report.reason?.databaseValue ?? .null
        let errorValue: DatabaseValue = report.error?.databaseValue ?? .null
        let lensSettings: DatabaseValue = (report.lensSettings ? 1 : 0).databaseValue
        let rating: DatabaseValue = report.rating?.databaseValue ?? .null
        let label: DatabaseValue = report.label?.databaseValue ?? .null
        let labelSlot: DatabaseValue = report.labelSlot?.rawValue.databaseValue ?? .null
        let identity: [DatabaseValue] = [
            StoredValues.blob(job), ordinal.databaseValue, StoredValues.blob(variant), StoredValues.blob(command),
            sidecarOrdinal, report.sidecarFileName.databaseValue, sidecarSHA, sidecarSize,
            processVersion, report.outcome.rawValue.databaseValue, reason, errorValue,
        ]
        let tallies: [DatabaseValue] = [
            counts.applied.databaseValue, counts.substituted.databaseValue, counts.deferred.databaseValue,
            counts.unsupported.databaseValue, counts.unknown.databaseValue, counts.defaultAssumed.databaseValue,
            counts.unverifiedMapping.databaseValue,
        ]
        let trailing: [DatabaseValue] = [
            report.localCorrections.databaseValue, lensSettings, rating, label, labelSlot,
            detail.databaseValue, report.tableVersion.databaseValue,
        ]
        let values: [DatabaseValue] = identity + tallies + trailing
        try db.execute(
            sql: """
                INSERT INTO sidecar_reads(job_id, ordinal, variant_id, command_id, sidecar_ordinal, sidecar_file_name, sidecar_sha256,
                    sidecar_size, process_version, outcome, reason, error, applied, substituted, deferred, unsupported, unknown,
                    default_assumed, unverified_mapping, local_corrections, lens_settings, rating, label, label_slot, detail, table_version)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: StatementArguments(values)
        )
        guard let retained = record.retained else { return }
        guard let sha = report.sidecarSHA256, sha == retained.sha256 else {
            throw PhotoError(.invalidInput, commandID: command, safeDiagnostic: "retained sidecar bytes are not the bytes the report names")
        }
        guard retained.decodedLength >= 1, retained.decodedLength <= XMPLimits.standard.maximumBytes else {
            throw PhotoError(.invalidInput, commandID: command, safeDiagnostic: "retained sidecar length out of bounds")
        }
        // The compressed bytes must decode to exactly the bytes read before they are kept
        // (``RetainedInterchange/insert`` inflates them, bounded, and compares the hash). Batch B1-I:
        // one retained-interchange store for sidecars and Lightroom catalog texts (ADR-075 item 1).
        try RetainedInterchange.insert(
            db, owner: variant.uuid, source: .xmpSidecar, role: RetainedInterchange.sidecarRole, position: 0, compressed: retained.compressed,
            decodedSHA256: retained.sha256, decodedLength: retained.decodedLength, command: command, what: "retained sidecar bytes"
        )
    }

    static func inflate(_ compressed: Data, decodedLength: Int, expected: SHA256Digest) throws -> [UInt8] {
        let decoded: [UInt8]
        do {
            decoded = try BoundedZlib.inflate([UInt8](compressed), decodedLength: decodedLength)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "retained sidecar bytes do not inflate (\(error.kind.rawValue))")
        }
        guard ParserSHA256.digest(decoded) == expected.bytes else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "retained sidecar bytes do not match their SHA-256")
        }
        return decoded
    }
}

extension ImportKeywords {
    /// S22b: keyword paths from a sidecar (`lr:hierarchicalSubject`, root first): each level is
    /// the live keyword with that lookup key under the previous level, created at the
    /// registration's sequence when there is none; the photo gets each path's leaf.
    static func resolvePaths(_ db: Database, paths: [[String]], sequence: CommandSequence) throws -> [KeywordID] {
        guard !paths.isEmpty, try DescriptiveSchema.isPresent(db) else { return [] }
        var leaves: [KeywordID] = []
        for path in paths.prefix(DescriptiveSet.maximumKeywords) where !path.isEmpty && path.allSatisfy(KeywordName.isValid) {
            var parent: KeywordID?
            for name in path {
                let existing = try DatabaseValue.fetchOne(
                    db,
                    sql: "SELECT keyword_id FROM keywords WHERE ifnull(parent_id, x'') = ifnull(?, x'') AND lookup = ? AND deleted_sequence IS NULL",
                    arguments: [parent.map { StoredValues.blob($0) } ?? .null, KeywordName.lookup(name)]
                )
                if let existing {
                    parent = try StoredValues.entityID(existing, column: "keyword_id")
                } else {
                    let id = KeywordID()
                    try KeywordRows.insert(
                        db, KeywordState(id: id, parentID: parent, attributes: KeywordAttributes(name: name), isDeleted: false), sequence: sequence
                    )
                    parent = id
                }
            }
            if let leaf = parent, !leaves.contains(leaf) { leaves.append(leaf) }
        }
        return leaves
    }
}
