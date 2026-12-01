import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// Command kinds written by export (auditable ordering; document 17). Items are not commands:
/// their transitions are guarded by the job's state and generation.
enum ExportCommandKind {
    static let enqueue = "export.enqueue"
    static let cancel = "export.cancel"
    static let retry = "export.retry"
    static let retryItem = "export.retryItem"
    static let reconcile = "export.reconcile"
    static let resume = "export.resume"
    static let discard = "export.discard"
}

/// Value conversions and reads shared by the export store (migration v6).
enum ExportQueries {
    static let itemColumns = """
        job_id, item_id, item_token, variant_id, revision_id, recipe_hash, source_hash, dependency_hash, config_index,
        settings_hash, output_root_id, output_name, name_suffix, state, attempt, output_hash, output_bytes, output_width,
        output_height, outcome_code, outcome_detail, output_subpath
        """

    /// 16 network-order bytes of a UUID (item tokens).
    static func blob(_ uuid: UUID) -> DatabaseValue {
        Data(withUnsafeBytes(of: uuid.uuid) { Array($0) }).databaseValue
    }

    static func uuid(_ value: DatabaseValue, column: String) throws -> UUID {
        guard case .blob(let data) = value.storage, data.count == 16 else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "column \(column) is not a 16-byte BLOB")
        }
        let b = Array(data)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// `output_key`: SHA-256 of the UTF-8 collision key (NFC + case folding of `<subpath>/<name>`).
    static func keyHash(_ collisionKey: String) -> DatabaseValue {
        Data(ParserSHA256.digest(Array(collisionKey.utf8))).databaseValue
    }

    /// True when a pending, promoting or failed item in `root` holds this key (optionally other
    /// than one item).
    static func isReserved(_ db: Database, root: OutputRootID, key: String, except: (JobID, Int64)? = nil) throws -> Bool {
        if let except {
            return try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS(SELECT 1 FROM job_items WHERE output_root_id = ? AND output_key = ?
                                  AND state IN ('pending','promoting','failed') AND NOT (job_id = ? AND item_id = ?))
                    """,
                arguments: [StoredValues.blob(root), keyHash(key), StoredValues.blob(except.0), except.1]
            ) ?? false
        }
        return try Bool.fetchOne(
            db,
            sql: """
                SELECT EXISTS(SELECT 1 FROM job_items WHERE output_root_id = ? AND output_key = ?
                              AND state IN ('pending','promoting','failed'))
                """,
            arguments: [StoredValues.blob(root), keyHash(key)]
        ) ?? false
    }

    static func item(_ row: Row) throws -> ExportItemRecord {
        guard let state = ExportItemState(rawValue: row["state"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown export item state")
        }
        let suffix: Int64? = row["name_suffix"]
        let bytes: Int64? = row["output_bytes"]
        let width: Int64? = row["output_width"]
        let height: Int64? = row["output_height"]
        let attempt: Int64 = row["attempt"]
        let configIndex: Int64 = row["config_index"]
        return ExportItemRecord(
            jobID: try StoredValues.entityID(row["job_id"], column: "job_id"),
            itemID: row["item_id"],
            itemToken: try uuid(row["item_token"], column: "item_token"),
            variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"),
            revisionID: try StoredValues.entityID(row["revision_id"], column: "revision_id"),
            recipeHash: try StoredValues.digest(row["recipe_hash"], column: "recipe_hash"),
            sourceHash: try StoredValues.digest(row["source_hash"], column: "source_hash"),
            dependencyHash: try StoredValues.digest(row["dependency_hash"], column: "dependency_hash"),
            configIndex: Int(configIndex),
            settingsHash: try StoredValues.digest(row["settings_hash"], column: "settings_hash"),
            outputRootID: try StoredValues.entityID(row["output_root_id"], column: "output_root_id"),
            outputName: row["output_name"],
            nameSuffix: suffix.map { Int($0) },
            state: state,
            attempt: Int(attempt),
            outputHash: try StoredValues.optionalDigest(row["output_hash"], column: "output_hash"),
            outputBytes: bytes,
            outputWidth: width.map { Int($0) },
            outputHeight: height.map { Int($0) },
            outcomeCode: row["outcome_code"],
            outcomeDetail: row["outcome_detail"],
            outputSubpath: row["output_subpath"]
        )
    }

    static func item(_ db: Database, job: JobID, itemID: Int64) throws -> ExportItemRecord? {
        try Row.fetchOne(
            db, sql: "SELECT \(itemColumns) FROM job_items WHERE job_id = ? AND item_id = ?",
            arguments: [StoredValues.blob(job), itemID]
        ).map(item)
    }

    static func jobState(_ db: Database, job: JobID) throws -> (state: ExportJobState, generation: Int64)? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT state, generation FROM jobs WHERE job_id = ? AND kind = 'export'", arguments: [StoredValues.blob(job)]
        ) else { return nil }
        guard let state = ExportJobState(rawValue: row["state"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown export job state")
        }
        return (state, row["generation"])
    }

    static func intent(_ db: Database, job: JobID) throws -> ExportJobIntent? {
        guard let data = try Data.fetchOne(
            db, sql: "SELECT intent FROM jobs WHERE job_id = ? AND kind = 'export'", arguments: [StoredValues.blob(job)]
        ) else { return nil }
        return try CanonicalJSON.decode(ExportJobIntent.self, from: data)
    }

    static func summary(_ db: Database, job: JobID) throws -> ExportJobSummary? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT state, generation, intent, enqueue_sequence, error_code, retry_count FROM jobs WHERE job_id = ? AND kind = 'export'",
            arguments: [StoredValues.blob(job)]
        ) else { return nil }
        guard let state = ExportJobState(rawValue: row["state"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown export job state")
        }
        let intent = try CanonicalJSON.decode(ExportJobIntent.self, from: row["intent"])
        var counts: [ExportItemState: Int] = [:]
        for countRow in try Row.fetchAll(
            db, sql: "SELECT state, count(*) AS n FROM job_items WHERE job_id = ? GROUP BY state", arguments: [StoredValues.blob(job)]
        ) {
            guard let itemState = ExportItemState(rawValue: countRow["state"]) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "unknown export item state")
            }
            let count: Int = countRow["n"]
            counts[itemState] = count
        }
        let errorText: String? = row["error_code"]
        let retries: Int64 = row["retry_count"]
        return ExportJobSummary(
            jobID: job, state: state, generation: row["generation"], enqueueSequence: row["enqueue_sequence"], format: intent.format,
            destinationRootID: intent.destinationRootID, destinationName: intent.destinationName, targetCount: intent.targetCount,
            counts: ExportItemCounts(byState: counts), errorCode: errorText.flatMap(PhotoErrorCode.init(rawValue:)), retryCount: Int(retries),
            configCount: intent.configs.count
        )
    }

    static func requireSummary(_ db: Database, job: JobID) throws -> ExportJobSummary {
        guard let summary = try summary(db, job: job) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such export job")
        }
        return summary
    }

    static let rootColumns = "root_id, kind, source_root_id, bookmark, volume_uuid, display_name"

    static func root(_ db: Database, id: OutputRootID) throws -> OutputRootRecord? {
        try Row.fetchOne(
            db, sql: "SELECT \(rootColumns) FROM output_roots WHERE root_id = ?", arguments: [StoredValues.blob(id)]
        ).map { try root($0) }
    }

    /// An `output_roots` row (S21d reads its kind and source root too).
    static func root(_ row: Row) throws -> OutputRootRecord {
        let kindText: String = row["kind"]
        guard let kind = OutputRootKindValue(rawValue: kindText) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown output root kind")
        }
        let sourceRoot: SourceRootID? = try StoredValues.optionalEntityID(row["source_root_id"], column: "source_root_id")
        return OutputRootRecord(
            rootID: try StoredValues.entityID(row["root_id"], column: "root_id"), bookmark: row["bookmark"],
            volumeUUID: row["volume_uuid"], displayName: row["display_name"], kind: kind, sourceRootID: sourceRoot
        )
    }

    /// The stem an item's name was allocated from: the name without its extension and without
    /// its own `-N` suffix.
    static func stem(of name: String, suffix: Int?) -> (stem: String, fileExtension: String) {
        let ext = (name as NSString).pathExtension
        var base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        if let suffix, base.hasSuffix("-\(suffix)") { base = String(base.dropLast("-\(suffix)".count)) }
        return (base, ext)
    }

    /// Allocates a free name for an item of `root` starting after suffix `after` (nil: from the
    /// plain name), skipping `occupied` (destination listing), `assigned` (this transaction) and
    /// the catalog's reservations (except the item's own row).
    ///
    /// S21d: below a `subpath`, `occupied` holds the plain-name keys of that folder's listing,
    /// while `assigned`, the reservation and the returned key are over `<subpath>/<name>`.
    static func allocateName(
        _ db: Database, root: OutputRootID, stem: String, fileExtension: String, occupied: Set<String>, assigned: Set<String>,
        startingAfter after: Int?, except: (JobID, Int64)?, subpath: String? = nil
    ) throws -> (name: String, suffix: Int?, key: String) {
        let first = (after ?? 0) + 1
        for n in first...(first + 10_000) {
            let name = OutputNaming.candidate(stem: stem, suffix: n, fileExtension: fileExtension)
            let key = OutputNaming.collisionKey(name, subpath: subpath)
            if occupied.contains(OutputNaming.collisionKey(name)) || assigned.contains(key) { continue }
            if try isReserved(db, root: root, key: key, except: except) { continue }
            guard !OutputNaming.isRefusedFinalName(name) else { continue }
            return (name, n > 1 ? n : nil, key)
        }
        throw PhotoError(.resourceUnavailable, safeDiagnostic: "no free export name after 10000 candidates")
    }
}

extension Optional where Wrapped == ExportJobSummary {
    func unwrappedExport() throws -> ExportJobSummary {
        guard let self else { throw PhotoError(.integrityFailure, safeDiagnostic: "export job row disappeared") }
        return self
    }
}
