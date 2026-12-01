import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// T2 (catalog half), T9–T15 (S05 brief section 6): the durable edit store on a real v3
/// catalog created by the production factory.
@Suite("S05 edit store: commit, idempotency, undo/redo/branching, snapshots, checkpoints, errors", .serialized)
struct S05EditStoreTests {
    // MARK: T10 / T11

    @Test("T10: the same ID and intent returns the recorded outcome (no second revision); another intent is invalidInput")
    func idempotentRetry() async throws {
        let c = try await S05.catalog("s05-idempotent")
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let commit = try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 37)
        let first = try await c.store.commitRevision(commit)
        #expect(!first.replayed && first.generation.rawValue == 1 && first.revisionID == commit.newRevisionID)
        let again = try await c.store.commitRevision(commit)
        #expect(again.replayed && again.revisionID == first.revisionID && again.sequence == first.sequence && again.generation == first.generation)
        #expect(try await S05.count(c.store, "revisions", where: "variant_id = x'\(photo.variantID.networkOrderBytes.map { String(format: "%02x", $0) }.joined())'") == 2)

        let other = try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 50, commandID: commit.commandID)
        let error = await caughtPhotoErrorAsync { _ = try await c.store.commitRevision(other) }
        #expect(error?.code == .invalidInput)
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed)")
    }

    @Test("T11: staleGeneration changes nothing (no command, revision, history or head move)")
    func staleGeneration() async throws {
        let c = try await S05.catalog("s05-stale")
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        _ = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 10))
        let counts = { () async throws -> [Int] in
            [try await S05.count(c.store, "commands"), try await S05.count(c.store, "revisions"), try await S05.count(c.store, "history_events")]
        }
        let before = try await counts()
        let stale = try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 20)
        let error = await caughtPhotoErrorAsync { _ = try await c.store.commitRevision(stale) }
        #expect(error?.code == .staleGeneration)
        #expect(try await counts() == before)
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.generation.rawValue == 1)
        try await c.store.close()
    }

    // MARK: T12 branches and persistence

    @Test("T12: A, B, undo, undo, redo, C: redo cleared, parents A→B and A→C, generation = events − 1, persisted across reopen")
    func branching() async throws {
        let c = try await S05.catalog("s05-branch")
        defer { c.workspace.remove() }
        let baseline = c.photos[0].revisionID
        let variant = c.photos[0].variantID
        let a = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: baseline, generation: 0, hundredths: 10))
        let b = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: a.revisionID, generation: 1, hundredths: 20))
        var state = try await c.store.historyState(for: variant)
        #expect(state.undo == HistoryStep(target: a.revisionID, label: "Exposure") && state.redo == nil)

        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: b.revisionID, to: a.revisionID, generation: 2))
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: a.revisionID, to: baseline, generation: 3))
        state = try await c.store.historyState(for: variant)
        #expect(state.head == baseline && state.undo == nil, "⌘Z at the baseline has nothing to undo")
        #expect(state.redo?.target == a.revisionID)
        let nothing = await caughtPhotoErrorAsync {
            _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: baseline, to: baseline, generation: 4))
        }
        #expect(nothing?.code == .invalidInput)

        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .redo, from: baseline, to: a.revisionID, generation: 4))
        state = try await c.store.historyState(for: variant)
        #expect(state.head == a.revisionID && state.redo?.target == b.revisionID)
        let wrongRedo = await caughtPhotoErrorAsync {
            _ = try await c.store.moveHead(try S05.move(c, photo: 0, .redo, from: a.revisionID, to: baseline, generation: 5))
        }
        #expect(wrongRedo?.code == .invalidInput, "redo only to the top of the stack")

        let cRev = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: a.revisionID, generation: 5, hundredths: 30))
        state = try await c.store.historyState(for: variant)
        #expect(state.redo == nil, "a new edit after undo branches and clears redo")
        #expect(state.generation.rawValue == 6)
        let facts = try await c.store.pool.read { db -> (Int, Int, Data?, Data?) in
            let events = try Int.fetchOne(db, sql: "SELECT count(*) FROM history_events WHERE variant_id = ?", arguments: [StoredValues.blob(variant)]) ?? -1
            let redo = try Int.fetchOne(db, sql: "SELECT count(*) FROM redo_entries") ?? -1
            let parentB = try Data.fetchOne(db, sql: "SELECT parent_revision FROM revisions WHERE revision_id = ?", arguments: [StoredValues.blob(b.revisionID)])
            let parentC = try Data.fetchOne(db, sql: "SELECT parent_revision FROM revisions WHERE revision_id = ?", arguments: [StoredValues.blob(cRev.revisionID)])
            return (events, redo, parentB, parentC)
        }
        #expect(facts.0 - 1 == 6, "generation = history events − 1")
        #expect(facts.1 == 0)
        #expect(facts.2 == Data(a.revisionID.networkOrderBytes) && facts.3 == Data(a.revisionID.networkOrderBytes), "A→B and A→C")
        try await c.store.close()

        // Persisted: the history survives a reopen (undo after relaunch, ADR-040 item 4).
        let reopened = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: c.paths, request: .writable, lease: c.lease) as? GRDBCatalogStore)
        let after = try await reopened.historyState(for: variant)
        #expect(after.head == cRev.revisionID && after.undo?.target == a.revisionID && after.undo?.label == "Exposure")
        _ = try await reopened.moveHead(try S05.move(c, photo: 0, .undo, from: cRev.revisionID, to: a.revisionID, generation: 6))
        try await reopened.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.prefix(600))")
    }

    // MARK: T13 snapshots

    @Test("T13: snapshot create/apply/delete; apply copies the bytes as a new revision; the abandoned branch stays reachable")
    func snapshots() async throws {
        let c = try await S05.catalog("s05-snapshots")
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let a = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 40))
        let snapshot = SnapshotID()
        let created = try await c.store.createSnapshot(SnapshotCreate(
            commandID: CommandID(), intent: Data(#"{"snapshot":"one"}"#.utf8), snapshotID: snapshot, variantID: photo.variantID,
            revisionID: a.revisionID, name: "Before contrast"
        ))
        #expect(created.revisionID == a.revisionID)
        #expect(try await c.store.historyState(for: photo.variantID).generation.rawValue == 1, "a snapshot is no head move")
        // Move on: undo to the baseline, then branch with another edit (A becomes abandoned).
        _ = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: a.revisionID, to: photo.revisionID, generation: 1))
        let branch = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: photo.revisionID, generation: 2, hundredths: -20))
        let applied = try await c.store.applySnapshot(SnapshotApply(
            commandID: CommandID(), intent: Data(#"{"apply":"one"}"#.utf8), snapshotID: snapshot, variantID: photo.variantID,
            baseRevisionID: branch.revisionID, expectedGeneration: try VariantGeneration(3), newRevisionID: RevisionID(),
            historyEventID: HistoryEventID()
        ))
        let copies = try await c.store.pool.read { db -> (Data?, Data?, String?) in
            let original = try Data.fetchOne(db, sql: "SELECT recipe FROM revisions WHERE revision_id = ?", arguments: [StoredValues.blob(a.revisionID)])
            let copy = try Data.fetchOne(db, sql: "SELECT recipe FROM revisions WHERE revision_id = ?", arguments: [StoredValues.blob(applied.revisionID)])
            let action = try String.fetchOne(db, sql: "SELECT action FROM history_events WHERE after_revision = ? ORDER BY sequence DESC LIMIT 1",
                                             arguments: [StoredValues.blob(applied.revisionID)])
            return (original, copy, action)
        }
        #expect(copies.0 != nil && copies.0 == copies.1, "the applied revision copies the snapshot's recipe bytes")
        #expect(copies.2 == "snapshot.apply")
        #expect(applied.recipeHash == a.recipeHash)
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.target == branch.revisionID && state.undo?.label == "Apply Snapshot Before contrast", "⌘Z returns to the previous head")

        _ = try await c.store.deleteSnapshot(SnapshotDelete(commandID: CommandID(), intent: Data(#"{"delete":"one"}"#.utf8), snapshotID: snapshot))
        #expect(try await c.store.snapshots(for: photo.variantID).isEmpty)
        #expect(try await c.store.revisionRecord(a.revisionID) != nil, "deleting a snapshot never deletes its revision")
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed)")
    }

    // MARK: T14 checkpoints

    @Test("T14: checkpoint upsert/supersede, stale base skipped, the final commit deletes it atomically, recovery idempotent")
    func checkpoints() async throws {
        let c = try await S05.catalog("s05-checkpoints")
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let gesture = GestureID()
        func checkpoint(_ sequence: Int64, hundredths: Int, base: RevisionID, generation: Int64) throws -> GestureCheckpoint {
            let bytes = try RecipeEncoder.encode(S05.recipe(asset: photo.assetID, hundredths: hundredths))
            return GestureCheckpoint(
                gestureID: gesture, variantID: photo.variantID, baseRevisionID: base, baseGeneration: try VariantGeneration(generation),
                checkpointSequence: sequence, recipe: bytes, recipeHash: try S03.sha256(bytes, workspace: c.workspace), recordedAtMilliseconds: 1
            )
        }
        #expect(try await c.store.writeCheckpoint(try checkpoint(1, hundredths: 10, base: photo.revisionID, generation: 0)) == .written)
        #expect(try await c.store.writeCheckpoint(try checkpoint(2, hundredths: 20, base: photo.revisionID, generation: 0)) == .written)
        #expect(try await c.store.writeCheckpoint(try checkpoint(1, hundredths: 30, base: photo.revisionID, generation: 0)) == .superseded,
                "an older write never replaces a newer one")
        let rows = try await c.store.recoveryCheckpoints()
        #expect(rows.count == 1 && rows[0].checkpointSequence == 2)
        #expect(try await c.store.writeCheckpoint(try checkpoint(3, hundredths: 40, base: photo.revisionID, generation: 5)) == .skippedStaleBase)

        // The gesture's final commit deletes its checkpoint in the same transaction.
        let commit = try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: 25, gesture: gesture)
        let acknowledged = try await c.store.commitRevision(commit)
        #expect(try await c.store.recoveryCheckpoints().isEmpty)

        // A crash mid-gesture leaves a checkpoint: launch recovery commits it once; a retry with
        // the same command replays; a second "launch" finds nothing to recover.
        let gesture2 = GestureID()
        let bytes = try RecipeEncoder.encode(S05.recipe(asset: photo.assetID, hundredths: 99))
        let hash = try S03.sha256(bytes, workspace: c.workspace)
        _ = try await c.store.writeCheckpoint(GestureCheckpoint(
            gestureID: gesture2, variantID: photo.variantID, baseRevisionID: acknowledged.revisionID, baseGeneration: acknowledged.generation,
            checkpointSequence: 1, recipe: bytes, recipeHash: hash, recordedAtMilliseconds: 2
        ))
        let recover = try S05.edit(c, photo: 0, base: acknowledged.revisionID, generation: 1, hundredths: 99, gesture: gesture2, action: .recover, recipeBytes: bytes)
        let recovered = try await c.store.commitRevision(recover)
        #expect(try await c.store.recoveryCheckpoints().isEmpty, "recovery deletes the checkpoint atomically")
        let replay = try await c.store.commitRevision(recover)
        #expect(replay.replayed && replay.revisionID == recovered.revisionID)
        #expect(try await c.store.recoveryCheckpoints().isEmpty)
        let state = try await c.store.historyState(for: photo.variantID)
        #expect(state.undo?.label == "Recovered Exposure (not saved before quit)" && state.undo?.target == acknowledged.revisionID,
                "⌘Z removes the recovered step")

        // A stale checkpoint is discarded by a logged command, never applied.
        let stale = GestureID()
        _ = try await c.store.writeCheckpoint(GestureCheckpoint(
            gestureID: stale, variantID: photo.variantID, baseRevisionID: recovered.revisionID, baseGeneration: recovered.generation,
            checkpointSequence: 1, recipe: bytes, recipeHash: hash, recordedAtMilliseconds: 3
        ))
        _ = try await c.store.discardCheckpoint(CheckpointDiscard(commandID: CommandID(), intent: Data(#"{"discard":1}"#.utf8), gestureID: stale))
        #expect(try await c.store.recoveryCheckpoints().isEmpty)
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.discardCheckpoint'") == 1)
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed)")
    }

    // MARK: T9 constraints

    @Test("T9: cross-variant redo/snapshot/checkpoint rows, duplicate redo positions and immutability are refused; FKs clean")
    func constraints() async throws {
        let c = try await S05.catalog("s05-constraints", photos: 2)
        defer { c.workspace.remove() }
        let one = c.photos[0]
        let two = c.photos[1]
        let a = try await c.store.commitRevision(try S05.edit(c, photo: 0, base: one.revisionID, generation: 0, hundredths: 10))
        let undo = try await c.store.moveHead(try S05.move(c, photo: 0, .undo, from: a.revisionID, to: one.revisionID, generation: 1))
        _ = undo
        let undoEvent = try await c.store.pool.read { db in
            try Data.fetchOne(db, sql: "SELECT event_id FROM history_events WHERE action = 'undo'")
        }
        let commandID = try await c.store.pool.read { db in try Data.fetchOne(db, sql: "SELECT command_id FROM commands LIMIT 1") }
        func refused(_ sql: String, _ arguments: StatementArguments) async -> Bool {
            do {
                try await c.store.pool.write { db in try db.execute(sql: sql, arguments: arguments) }
                return false
            } catch {
                return true
            }
        }
        // Redo target and source event of another variant.
        #expect(await refused("INSERT INTO redo_entries VALUES(?, 1, ?, ?)", [StoredValues.blob(two.variantID), StoredValues.blob(a.revisionID), undoEvent]))
        // Duplicate position.
        #expect(await refused("INSERT INTO redo_entries VALUES(?, 0, ?, ?)", [StoredValues.blob(one.variantID), StoredValues.blob(one.revisionID), undoEvent]))
        // Snapshot of another variant's revision.
        #expect(await refused("INSERT INTO snapshots VALUES(?, ?, ?, ?, 99, 'x')",
                              [Data(SnapshotID().networkOrderBytes), StoredValues.blob(two.variantID), StoredValues.blob(a.revisionID), commandID]))
        // Checkpoint whose base belongs to another variant.
        #expect(await refused(
            "INSERT INTO recovery_checkpoints VALUES(?, ?, ?, 0, 1, 'develop.gesture', X'7B7D', ?, 0)",
            [Data(GestureID().networkOrderBytes), StoredValues.blob(two.variantID), StoredValues.blob(one.revisionID), Data(repeating: 1, count: 32)]
        ))
        // Immutability: revisions and snapshots.
        #expect(await refused("UPDATE revisions SET recipe = X'7B7D' WHERE revision_id = ?", [StoredValues.blob(a.revisionID)]))
        let snapshot = SnapshotID()
        _ = try await c.store.createSnapshot(SnapshotCreate(
            commandID: CommandID(), intent: Data("{}".utf8), snapshotID: snapshot, variantID: one.variantID, revisionID: a.revisionID, name: "s"
        ))
        #expect(await refused("UPDATE snapshots SET revision_id = ? WHERE snapshot_id = ?", [StoredValues.blob(one.revisionID), StoredValues.blob(snapshot)]))
        // A snapshot of a revision of another variant through the API is integrityFailure.
        let crossed = await caughtPhotoErrorAsync {
            _ = try await c.store.createSnapshot(SnapshotCreate(
                commandID: CommandID(), intent: Data("{}".utf8), snapshotID: SnapshotID(), variantID: two.variantID, revisionID: a.revisionID, name: "x"
            ))
        }
        #expect(crossed?.code == .integrityFailure, "a violated constraint in an edit transaction is integrityFailure")
        let fk = try await c.store.pool.read { db in try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count }
        #expect(fk == 0)
        try await c.store.close()
    }

    // MARK: T2 (catalog half): the strict codec and the write-time gate

    @Test("T2: StrictRecipeCodec maps decoder outcomes; the store refuses another asset's recipe and mismatched artifacts")
    func codecAndGate() async throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let pinned = try S05.recipe(asset: asset, hundredths: 37)
        let bytes = try codec.encodeForWrite(pinned)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == pinned)
        #expect(String(decoding: bytes, as: UTF8.self).contains(#""providerConfig":{"decoderSelection":"pinned","decoderVersion":"9","kind":"cameraRaw","providerID":"apple.cirawfilter"}"#))
        let future = Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: #""version":1"#, with: #""version":2"#).utf8)
        #expect(throws: PhotoError.self) { _ = try codec.decode(future, ownerAssetID: asset, context: .read) }
        do {
            _ = try codec.decode(future, ownerAssetID: asset, context: .read)
        } catch {
            #expect((error as? PhotoError)?.code == .unsupportedOperation, "a newer operation blocks rendering")
        }
        do {
            _ = try codec.decode(Data("{".utf8), ownerAssetID: asset, context: .read)
        } catch {
            #expect((error as? PhotoError)?.code == .integrityFailure)
        }
        do {
            _ = try codec.decode(bytes, ownerAssetID: AssetID(), context: .write)
        } catch {
            #expect((error as? PhotoError)?.code == .invalidInput, "another asset's recipe is rejected before writing")
        }
        let badRole = DevelopRecipe(
            sourceAssetID: asset, providerConfig: pinned.providerConfig, exposure: pinned.exposure,
            acceptedArtifacts: [AcceptedArtifactReference(hash: S03.digest(7), role: "two words", formatID: "test", formatVersion: 1)]
        )
        #expect(throws: PhotoError.self) { _ = try codec.encodeForWrite(badRole) }

        let c = try await S05.catalog("s05-gate", photos: 2)
        defer { c.workspace.remove() }
        let foreign = try RecipeEncoder.encode(S05.recipe(asset: c.photos[1].assetID, hundredths: 10))
        let wrongOwner = try S05.edit(c, photo: 0, base: c.photos[0].revisionID, generation: 0, hundredths: 10, recipeBytes: foreign)
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitRevision(wrongOwner) }?.code == .invalidInput)
        let artifact = CommittedArtifact(hash: S03.digest(9), byteLength: 10, formatID: "test", formatVersion: 1, role: "mask")
        let base = try S05.edit(c, photo: 0, base: c.photos[0].revisionID, generation: 0, hundredths: 10)
        let unreferenced = RevisionCommit(
            commandID: base.commandID, kind: base.kind, intent: base.intent, variantID: base.variantID, baseRevisionID: base.baseRevisionID,
            expectedGeneration: base.expectedGeneration, newRevisionID: base.newRevisionID, historyEventID: base.historyEventID,
            action: .edit, label: base.label, recipe: base.recipe, recipeHash: base.recipeHash, artifacts: [artifact]
        )
        #expect(await caughtPhotoErrorAsync { _ = try await c.store.commitRevision(unreferenced) }?.code == .invalidInput,
                "acceptedArtifacts must equal the committed artifact rows")
        #expect(try await S05.count(c.store, "commands", where: "kind = 'edit.exposure'") == 0, "nothing was written")
        try await c.store.close()
    }

    // MARK: T21 (store half): commit → reopen → Develop reads the same recipe and hash

    @Test("T21 (store half): after commit and reopen, Develop's source is the committed head, strictly decoded, same hash")
    func roundTrip() async throws {
        let c = try await S05.catalog("s05-roundtrip")
        defer { c.workspace.remove() }
        let photo = c.photos[0]
        let commit = try S05.edit(c, photo: 0, base: photo.revisionID, generation: 0, hundredths: -137)
        _ = try await c.store.commitRevision(commit)
        try await c.store.close()
        let reopened = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: c.paths, request: .writable, lease: c.lease) as? GRDBCatalogStore)
        let record = try #require(try await reopened.developSource(for: photo.variantID))
        #expect(record.headRevisionID == commit.newRevisionID && record.headRecipeHash == commit.recipeHash && record.headRecipe == commit.recipe)
        #expect(record.recipe == (try S05.recipe(asset: photo.assetID, hundredths: -137)) && record.generation.rawValue == 1)
        #expect(try RecipeEncoder.encode(try #require(record.recipe)) == commit.recipe, "the decoded head re-encodes to its stored bytes")
        let descriptor = try #require(try await reopened.variantDescriptors(for: [photo.variantID]).first)
        #expect(descriptor.headRecipeHash == commit.recipeHash, "the grid looks up thumbnails by the Saved head hash")
        try await reopened.close()
    }

    // MARK: T15 error mapping

    @Test("T15: SQLITE_FULL → diskFull; an I/O error → ioFailure; a constraint in an edit → integrityFailure")
    func errorMapping() {
        #expect(SQLiteErrorMapping.map(DatabaseError(resultCode: .SQLITE_FULL), operation: "edit").code == .diskFull)
        #expect(SQLiteErrorMapping.map(DatabaseError(resultCode: .SQLITE_IOERR), operation: "edit").code == .ioFailure)
        #expect(SQLiteErrorMapping.map(DatabaseError(resultCode: .SQLITE_CONSTRAINT), operation: "edit", constraintCode: .integrityFailure).code
                == .integrityFailure)
        #expect(SQLiteErrorMapping.map(DatabaseError(resultCode: .SQLITE_CONSTRAINT), operation: "import").code == .invalidInput)
    }
}
