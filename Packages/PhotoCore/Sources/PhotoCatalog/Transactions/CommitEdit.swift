import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// The single revision-insert path (S05 brief section 2.2 step 4; S05a amends only this).
///
/// Inside the caller's writer transaction, after the command row exists:
/// 1. the variant's head and generation must equal the command's base and expected
///    generation (else `staleGeneration`, and the whole transaction rolls back);
/// 2. the recipe bytes are strictly decoded for the owning asset (rejected → `invalidInput`)
///    and their `acceptedArtifacts` must equal the command's artifact rows;
/// 3. `INSERT revisions` (parent = base, sequence = the command's) with the flag, rating and
///    label **copied from the base** in the same statement, or set by a metadata command
///    (S05a; V46: an exposure edit never clears a rating), then `INSERT OR IGNORE artifacts`
///    (an existing row must agree on length and format) and `revision_artifacts`;
/// 4. `INSERT history_events` (before = base, after = new revision);
/// 5. compare-and-advance the head (`CatalogSequencing.advanceHead`);
/// 6. `DELETE redo_entries` of the variant (the branch point) and the completed gesture's
///    recovery checkpoint.
enum RevisionWriter {
    static let codec = StrictRecipeCodec()

    static func insertAndAdvance(
        _ db: Database, _ commit: RevisionCommit, sequence: CommandSequence, package: CatalogPackagePaths? = nil
    ) throws -> VariantGeneration {
        guard commit.action.createsRevision else {
            throw PhotoError(.invalidInput, commandID: commit.commandID, safeDiagnostic: "\(commit.action.rawValue) does not create a revision")
        }
        let head = try VariantHeadQuery.head(db, variant: commit.variantID)
        guard head.revision == commit.baseRevisionID, head.generation == commit.expectedGeneration else {
            throw PhotoError(
                .staleGeneration, retryability: .permanent, commandID: commit.commandID,
                safeDiagnostic: "variant head moved (generation \(head.generation.rawValue), expected \(commit.expectedGeneration.rawValue))"
            )
        }
        let recipe = try codec.decode(commit.recipe, ownerAssetID: head.assetID, context: .write)
        let referenced = Set(recipe.acceptedArtifacts.map { ArtifactKey(hash: $0.hash, role: $0.role, formatID: $0.formatID, formatVersion: $0.formatVersion) })
        let committed = Set(commit.artifacts.map { ArtifactKey(hash: $0.hash, role: $0.role, formatID: $0.formatID, formatVersion: $0.formatVersion) })
        guard referenced == committed, referenced.count == commit.artifacts.count, referenced.count == recipe.acceptedArtifacts.count else {
            throw PhotoError(.invalidInput, commandID: commit.commandID, safeDiagnostic: "recipe acceptedArtifacts differ from the committed artifact rows")
        }
        guard commit.recipe.count >= RecipeEncoder.minimumByteCount, commit.recipe.count <= RecipeEncoder.maximumByteCount else {
            throw PhotoError(.invalidInput, commandID: commit.commandID, safeDiagnostic: "recipe size out of bounds")
        }
        // A metadata command, and only a metadata command, sets the metadata; every other path
        // copies the base's (V46).
        guard (commit.action == .metadata) == (commit.metadata != nil) else {
            throw PhotoError(.invalidInput, commandID: commit.commandID, safeDiagnostic: "only a metadata command sets flag/rating/label")
        }
        let metadata = try commit.metadata ?? MetadataColumns.read(db, revision: commit.baseRevisionID, variant: commit.variantID)
        // S19c: only a descriptive command (a `metadata` step) names a new descriptive set; every
        // other path copies the base's `descriptive_hash` in the same statement (V86). A catalog
        // without the S19c tables has no such column.
        let hasDescriptive = try DescriptiveSchema.isPresent(db)
        guard commit.descriptive == .copyBase || (commit.action == .metadata && hasDescriptive) else {
            throw PhotoError(.invalidInput, commandID: commit.commandID, safeDiagnostic: "only a descriptive command sets a descriptive set")
        }
        var descriptiveHash: SHA256Digest?
        if hasDescriptive {
            switch commit.descriptive {
            case .copyBase: descriptiveHash = try DescriptiveSets.hash(db, revision: commit.baseRevisionID, variant: commit.variantID)
            case .set(let hash): descriptiveHash = hash
            }
        }

        var arguments: [DatabaseValue] = [
            StoredValues.blob(commit.newRevisionID), StoredValues.blob(commit.variantID), StoredValues.blob(commit.baseRevisionID),
            StoredValues.blob(commit.commandID), sequence.rawValue.databaseValue, Int64(recipe.graphVersion).databaseValue,
            Int64(BaselineRecipe.schemaVersion).databaseValue, commit.recipe.databaseValue, StoredValues.blob(commit.recipeHash),
            Int64(metadata.pick.rawValue).databaseValue, Int64(metadata.rating.stars).databaseValue, metadata.colorLabel.rawValue.databaseValue,
        ]
        if hasDescriptive { arguments.append(descriptiveHash.map { StoredValues.blob($0) } ?? .null) }
        try db.execute(
            sql: """
                INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version,
                    recipe_version, recipe, recipe_hash, pick, rating, color_label\(hasDescriptive ? ", descriptive_hash" : ""))
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?\(hasDescriptive ? ", ?" : ""))
                """,
            arguments: StatementArguments(arguments)
        )
        for artifact in commit.artifacts {
            try insertArtifact(db, artifact, commandID: commit.commandID, package: package)
            try db.execute(
                sql: "INSERT INTO revision_artifacts(revision_id, artifact_hash, role) VALUES(?, ?, ?)",
                arguments: [StoredValues.blob(commit.newRevisionID), StoredValues.blob(artifact.hash), artifact.role]
            )
        }
        try db.execute(
            sql: """
                INSERT INTO history_events(event_id, variant_id, command_id, sequence, before_revision, after_revision, action, label)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                StoredValues.blob(commit.historyEventID), StoredValues.blob(commit.variantID), StoredValues.blob(commit.commandID),
                sequence.rawValue, StoredValues.blob(commit.baseRevisionID), StoredValues.blob(commit.newRevisionID),
                commit.action.rawValue, commit.label,
            ]
        )
        let generation = try CatalogSequencing.advanceHead(
            db, variant: commit.variantID, expected: commit.expectedGeneration, newHead: commit.newRevisionID
        )
        try db.execute(sql: "DELETE FROM redo_entries WHERE variant_id = ?", arguments: [StoredValues.blob(commit.variantID)])
        if let gesture = commit.completesGesture {
            try db.execute(sql: "DELETE FROM recovery_checkpoints WHERE gesture_id = ?", arguments: [StoredValues.blob(gesture)])
        }
        return generation
    }

    /// The accepted artifacts of a revision (a snapshot apply or a metadata revision copies them
    /// with its recipe bytes).
    static func artifacts(_ db: Database, of revision: RevisionID) throws -> [CommittedArtifact] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT a.artifact_hash, a.byte_length, a.format_id, a.format_version, ra.role FROM revision_artifacts ra
                JOIN artifacts a ON a.artifact_hash = ra.artifact_hash WHERE ra.revision_id = ? ORDER BY ra.artifact_hash, ra.role
                """,
            arguments: [StoredValues.blob(revision)]
        ).map { row in
            CommittedArtifact(
                hash: try StoredValues.digest(row["artifact_hash"], column: "artifact_hash"), byteLength: row["byte_length"],
                formatID: row["format_id"], formatVersion: UInt32(clamping: row["format_version"] as Int64), role: row["role"]
            )
        }
    }

    private struct ArtifactKey: Hashable {
        let hash: SHA256Digest
        let role: String
        let formatID: String
        let formatVersion: UInt32
    }

    /// `INSERT OR IGNORE artifacts`; an existing row for the same hash must agree on byte
    /// length and format (content addressing: one hash, one byte string).
    /// Internal since S23c: the Lightroom import and relink reference promoted artifacts the same way.
    static func insertArtifact(
        _ db: Database, _ artifact: CommittedArtifact, commandID: CommandID, package: CatalogPackagePaths?
    ) throws {
        guard artifact.byteLength > 0, !artifact.formatID.isEmpty, !artifact.role.isEmpty else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "artifact row has an empty length, format or role")
        }
        if let row = try Row.fetchOne(
            db, sql: "SELECT byte_length, format_id, format_version FROM artifacts WHERE artifact_hash = ?",
            arguments: [StoredValues.blob(artifact.hash)]
        ) {
            let length: Int64 = row["byte_length"]
            let format: String = row["format_id"]
            let version: Int64 = row["format_version"]
            guard length == artifact.byteLength, format == artifact.formatID, version == Int64(artifact.formatVersion) else {
                throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "an artifact row with this hash disagrees on length or format")
            }
            return
        }
        // S05b review F2: a new row must name a file that exists now. The storage cleanup only
        // unlinks inside a writer transaction after re-checking the rows, so this check (in this
        // writer transaction) and a removal can never interleave: an edit never points at a file
        // the cleanup deleted. A missing file fails the command visibly instead.
        if let package {
            let path = package.promotedArtifactURL(artifact.hash).path(percentEncoded: false)
            let type = (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
            guard type == .typeRegular else {
                throw PhotoError(
                    .integrityFailure, commandID: commandID,
                    safeDiagnostic: "a mask file this edit references is missing from the catalog; the edit was not saved"
                )
            }
        }
        try db.execute(
            sql: "INSERT INTO artifacts(artifact_hash, byte_length, format_id, format_version, verified_at) VALUES(?, ?, ?, ?, ?)",
            arguments: [
                StoredValues.blob(artifact.hash), artifact.byteLength, artifact.formatID, Int64(artifact.formatVersion),
                Int64(Date().timeIntervalSince1970 * 1000),
            ]
        )
    }
}

/// One commit of a revision-creating command, with idempotent replay (document 30).
enum CommitEditTransaction {
    /// `package`: when given, a new artifact row requires its promoted file to exist (review F2).
    static func run(_ db: Database, _ commit: RevisionCommit, package: CatalogPackagePaths? = nil) throws -> EditAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: commit.commandID, kind: commit.kind, intent: commit.intent) {
            return try EditResults.acknowledgement(recorded, commandID: commit.commandID, variantID: commit.variantID)
        }
        let generation = try commit.expectedGeneration.next()
        let sequence = try CommandLedger.insert(db, id: commit.commandID, kind: commit.kind, intent: commit.intent) { sequence in
            try CanonicalJSON.encode(EditCommandResult(
                revisionID: commit.newRevisionID, generation: generation.rawValue, sequence: sequence.rawValue,
                recipeHash: commit.recipeHash, osRawIdentity: commit.provenance.osRawIdentity
            ))
        }
        let advanced = try RevisionWriter.insertAndAdvance(db, commit, sequence: sequence, package: package)
        guard advanced == generation else {
            throw PhotoError(.integrityFailure, commandID: commit.commandID, safeDiagnostic: "head advanced to an unexpected generation")
        }
        return EditAcknowledgement(
            commandID: commit.commandID, variantID: commit.variantID, revisionID: commit.newRevisionID, sequence: sequence,
            generation: generation, recipeHash: commit.recipeHash, replayed: false
        )
    }
}

/// Recorded results of edit commands.
enum EditResults {
    static func acknowledgement(_ recorded: CommandLedger.Recorded, commandID: CommandID, variantID: VariantID) throws -> EditAcknowledgement {
        let result = try CanonicalJSON.decode(EditCommandResult.self, from: recorded.result)
        guard result.sequence == recorded.sequence.rawValue else {
            throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "recorded result sequence differs from the command row")
        }
        return EditAcknowledgement(
            commandID: commandID, variantID: variantID, revisionID: result.revisionID, sequence: recorded.sequence,
            generation: try VariantGeneration(result.generation), recipeHash: result.recipeHash, replayed: true
        )
    }
}

/// The current head of a variant, read inside a transaction.
enum VariantHeadQuery {
    struct Head {
        let revision: RevisionID
        let generation: VariantGeneration
        let assetID: AssetID
    }

    static func head(_ db: Database, variant: VariantID) throws -> Head {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT head_revision, generation, asset_id FROM variants WHERE variant_id = ?",
            arguments: [StoredValues.blob(variant)]
        ) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such variant")
        }
        return Head(
            revision: try StoredValues.entityID(row["head_revision"], column: "head_revision"),
            generation: try VariantGeneration(try StoredValues.integer(row["generation"], column: "generation")),
            assetID: try StoredValues.entityID(row["asset_id"], column: "asset_id")
        )
    }
}
