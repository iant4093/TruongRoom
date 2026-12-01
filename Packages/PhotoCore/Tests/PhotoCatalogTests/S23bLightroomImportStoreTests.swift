import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// S23b store tests (S23 brief sections 6 and 7; ADR-050): migration v13 (dispatched as v12), the
/// phase-0 start (job, import row, roots, collections with origins and converted or
/// matches-nothing rules, keywords reused or created), one window (an offline master with its
/// baseline, flag/rating/label, descriptive set, keyword links, membership, Lightroom history,
/// a snapshot and retained bytes; a virtual copy), stacks, finish, cancel and resume with their
/// generations, idempotent replays, the window's all-or-nothing rule, the read-only history, and
/// the independent verifier (V-L9…V-L14 with the S03/S05/S19/S20 checks) after every scenario.
/// The application-level pipeline (reader → adapter → store) is S23bLightroomIntegrationTests
/// (hosted); the real app is LightroomImportRealUseTests.
/// A fetched row's values, detached from its statement (pre-build review, batch B1-I). GRDB's `Row` is
/// explicitly not `Sendable`, so a `Row` cannot be the result of an awaited `read`; the S23b and S23c
/// store tests return this from their reads and index it as they would the row.
struct DetachedRow: Sendable {
    let names: [String]
    let values: [DatabaseValue]

    init(_ row: Row) {
        names = Array(row.columnNames)
        values = Array(row.databaseValues)
    }

    subscript<Value: DatabaseValueConvertible>(_ index: Int) -> Value {
        Value.fromDatabaseValue(values[index])!
    }

    subscript<Value: DatabaseValueConvertible>(_ name: String) -> Value {
        Value.fromDatabaseValue(values[names.firstIndex(of: name)!])!
    }
}

@Suite("S23b Lightroom import in the catalog", .serialized)
struct S23bLightroomImportStoreTests {
    // MARK: Builders

    struct Fixture {
        let catalog: S05.Catalog
        let importID: LightroomImportID
        let jobID: JobID
        let collections: [Int64: CollectionID]
    }

    static let identity = LightroomCatalogIdentity(value: "lr:SYNTHETIC-STORE-TEST", source: .storeProvider)

    static func digest(_ bytes: [UInt8]) throws -> SHA256Digest { try SHA256Digest(bytes: ParserSHA256.digest(bytes)) }

    static func retained(_ text: String, owner: UUID, role: LightroomRetainedBytes.Role) throws -> LightroomRetainedBytes {
        let bytes = Array(text.utf8)
        return LightroomRetainedBytes(ownerID: owner, role: role, framed: Data(try LightroomBlob.deflate(bytes)), decodedSHA256: try digest(bytes),
                                      decodedLength: bytes.count)
    }

    static func recipe(_ asset: AssetID, hundredths: Int = 0) throws -> (Data, SHA256Digest) {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        let bytes = try base.with(exposure: try ExposureValue(hundredths: hundredths)).encoded()
        return (bytes, try digest([UInt8](bytes)))
    }

    static func offlineMetadata(_ name: String) throws -> Data {
        try CanonicalJSON.encode(["dimensionsSource": AnyCodable.text("lightroomCatalog"), "height": .number(4640), "originalFileName": .text(name),
                                  "typeIdentifier": .text("public.camera-raw-image"), "v": .number(1), "width": .number(6960)])
    }

    enum AnyCodable: Encodable {
        case text(String)
        case number(Int)
        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let text): try container.encode(text)
            case .number(let number): try container.encode(number)
            }
        }
    }

    /// A catalog with two S03 photos and a started import: one set with a manual collection and a
    /// smart collection (one converted rule, one that matches nothing), a keyword tree that reuses
    /// an existing keyword name at the top level, and two roots (one offline, one skipped).
    /// S23c: `historyMode` lets the S23c store tests start an import with *Keep full Lightroom history*.
    static func started(_ name: String, historyMode: LightroomHistoryMode = .namesAndDates) async throws -> Fixture {
        let catalog = try await S05.catalog(name, photos: 2)
        let store = catalog.store
        let importID = LightroomImportID()
        let jobID = JobID()
        let options = LightroomImportOptions(roots: [LightroomRootPlan(lrRootID: 1, decision: .importOffline), LightroomRootPlan(lrRootID: 2, decision: .skip)],
                                             labelMapping: [LightroomLabelMapping(text: "Approved", label: .green)], historyMode: historyMode)
        let intent = LightroomImportIntent(importID: importID, catalogFileName: "Synthetic.lrcat", identity: identity, databaseVersion: "1504001",
                                           cameraRawVersion: "18.0.0", sourceSHA256: try digest(Array("catalog".utf8)), openMode: .immutable, options: options)
        let intentBytes = try CanonicalJSON.encode(intent)
        let set = CollectionID(), manual = CollectionID(), smart = CollectionID(), never = CollectionID()
        let converted = Data(#"{"match":"all","rules":[{"field":"rating","op":">=","value":3}],"v":1}"#.utf8)
        let nothing = Data(#"{"match":"any","rules":[],"v":1}"#.utf8)
        let start = LightroomImportStart(
            commandID: CommandID(), jobID: jobID, intent: intent, intentBytes: intentBytes, intentHash: try digest([UInt8](intentBytes)),
            stagedSHA256: try digest(Array("catalog".utf8)),
            roots: [LightroomRootRecord(id: 1, name: "RootA", absolutePath: "/Volumes/Old/RootA/", relativePathFromCatalog: nil, folderCount: 1, photoCount: 2),
                    LightroomRootRecord(id: 2, name: "RootB", absolutePath: "/Volumes/Old/RootB/", relativePathFromCatalog: "originals/RootB/", folderCount: 1,
                                        photoCount: 1)],
            bindings: [],
            collections: [
                LightroomCollectionCommit(lrID: 300, collectionID: set, kind: .set, parentLRID: nil, name: "Synthetic Set", source: "Lightroom",
                                          creationID: "com.adobe.ag.library.group", ruleBytes: nil, ruleStatus: nil, lrRule: nil),
                LightroomCollectionCommit(lrID: 301, collectionID: manual, kind: .manual, parentLRID: 300, name: "Synthetic Collection", source: "Lightroom",
                                          creationID: "com.adobe.ag.library.collection", ruleBytes: nil, ruleStatus: nil, lrRule: nil),
                LightroomCollectionCommit(lrID: 302, collectionID: smart, kind: .smart, parentLRID: 300, name: "Synthetic Smart", source: "Lightroom",
                                          creationID: "com.adobe.ag.library.smart_collection", ruleBytes: converted, ruleStatus: .converted,
                                          lrRule: Data("s = { }".utf8)),
                LightroomCollectionCommit(lrID: 303, collectionID: never, kind: .smart, parentLRID: nil, name: "Relative Dates", source: "Lightroom",
                                          creationID: "com.adobe.ag.library.smart_collection", ruleBytes: nothing, ruleStatus: .unsupported,
                                          lrRule: Data("s = { }".utf8)),
            ],
            keywords: [
                LightroomKeywordRecord(id: 201, parentID: nil, name: "Places", isPerson: false, includeOnExport: true, exportParents: true, exportSynonyms: true,
                                       synonyms: []),
                LightroomKeywordRecord(id: 202, parentID: 201, name: "Japan", isPerson: false, includeOnExport: true, exportParents: true, exportSynonyms: true,
                                       synonyms: ["Nippon"]),
                LightroomKeywordRecord(id: 204, parentID: nil, name: "Synthetic Person", isPerson: true, includeOnExport: false, exportParents: true,
                                       exportSynonyms: true, synonyms: []),
            ],
            notes: ["a Lightroom system collection was not imported"]
        )
        let summary = try await store.startLightroomImport(start, stagedFolderName: "0b1c2d3e-0000-4000-8000-000000000001", sourceFolderBookmark: nil)
        #expect(summary.jobState == "running" && summary.phase == .masters && summary.generation == 0)
        #expect(summary.collections == 4 && summary.keywords == 3)
        // A replay of the same start command returns the same import and writes nothing new.
        let commands = try await S05.count(store, "commands")
        _ = try await store.startLightroomImport(start, stagedFolderName: "0b1c2d3e-0000-4000-8000-000000000001", sourceFolderBookmark: nil)
        #expect(try await S05.count(store, "commands") == commands)
        return Fixture(catalog: catalog, importID: importID, jobID: jobID, collections: [300: set, 301: manual, 302: smart, 303: never])
    }

    static func masterCommit(_ f: Fixture, lr: Int64, global: String, hundredths: Int, snapshot: Bool, notes: [String] = []) throws -> LightroomPhotoCommit {
        let asset = AssetID()
        let variant = VariantID()
        let (recipe, hash) = try recipe(asset, hundredths: hundredths)
        var snapshots: [LightroomSnapshotCommit] = []
        var retained = [try retained("s = { Exposure2012 = 0.35, }\n", owner: variant.uuid, role: .developSettings),
                        try retained("<x:xmpmeta/>", owner: variant.uuid, role: .metadataPacket)]
        if snapshot {
            let (snapshotRecipe, snapshotHash) = try Self.recipe(asset, hundredths: 0)
            let snapshotID = SnapshotID()
            snapshots.append(LightroomSnapshotCommit(commandID: CommandID(), snapshotID: snapshotID, revisionID: RevisionID(), name: "Before",
                                                     recipe: snapshotRecipe, recipeHash: snapshotHash, lrSnapshotID: 1))
            retained.append(try Self.retained("s = { }\n", owner: snapshotID.uuid, role: .snapshotSettings))
        }
        var report = LightroomPhotoReport(outcome: .partial, applied: ["Exposure2012"], deferred: ["Contrast2012 (S09)"], masksPending: ["radial": 2],
                                          offline: true)
        for note in notes { report.note(note) }
        return LightroomPhotoCommit(
            commandID: CommandID(), lrIDLocal: lr, lrGlobalID: global,
            placement: .newAsset(assetID: asset, original: .offline(lrRootID: 1, relativePath: "2026/\(global).CR3", fileName: "\(global).CR3", md5: nil),
                                 width: 6960, height: 4640, orientation: 1, captureTime: 1_767_323_045_670, metadataJSON: try offlineMetadata("\(global).CR3")),
            variantID: variant, revisionID: RevisionID(), historyEventID: HistoryEventID(), recipe: recipe, recipeHash: hash, pick: .picked,
            rating: try Rating(5), colorLabel: .red, fields: [.caption: "A synthetic caption"], lrKeywordIDs: [202, 204],
            memberships: [LightroomMembershipCommit(lrCollectionID: 301, position: lr - 100), LightroomMembershipCommit(lrCollectionID: 302, position: 0)],
            history: [LightroomHistoryRow(position: 0, name: "Import", stepDate: "1.000", settingsSHA256: try digest([1])),
                      LightroomHistoryRow(position: 1, name: "Exposure", stepDate: "2.000", settingsSHA256: nil)],
            snapshots: snapshots, retained: retained, outcome: .partial, reportJSON: try CanonicalJSON.encode(report)
        )
    }

    static func copyCommit(_ f: Fixture, masterGlobal: String, masterAsset: AssetID, lr: Int64, global: String) throws -> LightroomPhotoCommit {
        let variant = VariantID()
        let (recipe, hash) = try recipe(masterAsset, hundredths: 10)
        return LightroomPhotoCommit(
            commandID: CommandID(), lrIDLocal: lr, lrGlobalID: global, placement: .virtualCopy(masterGlobalID: masterGlobal, preferredLabel: "Copy 1"),
            variantID: variant, revisionID: RevisionID(), historyEventID: HistoryEventID(), recipe: recipe, recipeHash: hash, pick: .unflagged,
            rating: try Rating(1), colorLabel: .yellow, fields: [:], lrKeywordIDs: [201], memberships: [LightroomMembershipCommit(lrCollectionID: 301, position: 9)],
            history: [], snapshots: [], retained: [], outcome: .fully, reportJSON: try CanonicalJSON.encode(LightroomPhotoReport(outcome: .fully))
        )
    }

    static func command(_ summary: LightroomImportSummary) -> LightroomImportCommand {
        LightroomImportCommand(commandID: CommandID(), importID: summary.importID, jobID: summary.jobID, generation: summary.generation)
    }

    // MARK: Migration

    @Test("v12 → current (v13 is S23b's) on a copy of the populated v12 fixture: rows intact, golden schema, the contiguous identifiers, verifier passes")
    func migrate() async throws {
        let workspace = try TestWorkspace("s23b-migrate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Copy")
        try loadFixture("v12-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let tables = ["assets", "variants", "revisions", "history_events", "commands", "collections", "keywords", "stacks", "sidecar_reads"]
        let before = try await queue.read { db in try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 } }
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let after = try await queue.read { db -> ([Int], [String], String, [Int64]) in
            (try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 },
             try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier"), try SchemaSnapshot.render(db),
             try Row.fetchOne(db, sql: "SELECT schema_version, min_reader, min_writer FROM catalog_info").map { [$0[0], $0[1], $0[2]] } ?? [])
        }
        try queue.close()
        #expect(after.0 == before)
        #expect(after.1 == CurrentSchema.identifiers)
        #expect(after.1.contains("v11") && after.1.contains("v12") && after.1.contains("v13"), "migrations are contiguous in merge order (batch B1-I)")
        // S23c: the production list now ends at v14; the newest golden is checked.
        #expect(after.2 == (try String(contentsOf: fixturesFolder.appending(path: CurrentSchema.goldenName), encoding: .utf8)))
        #expect(after.3 == CurrentSchema.versionRecord)
        try JSONSerialization.data(withJSONObject: ["catalogID": "00112233-4455-6677-8899-aabbccddeeff", "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let verification = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        #expect(verification.passed, "verifier: \(verification.failed) \(S05.failedAssertions(verification.output))")
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
        #expect(store.lightroomImportStore != nil)
        try await store.close()
    }

    @Test("A v13 step that fails leaves no Lightroom table and v12's retained_sidecars in place (v12 stays applied)")
    func failedMigration() async throws {
        let workspace = try TestWorkspace("s23b-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v12-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        // S23c: the production list ends at v14 now; keep every step before v13.
        let failing = CatalogSchema(migrations: CatalogSchema.production.migrations.filter { $0.version.rawValue < 13 } + [
            CatalogSchema.v13Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        let before = try await queue.read { db in try SchemaSnapshot.render(db) }
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let after = try await queue.read { db -> (String, Bool, Bool, Bool) in
            (try SchemaSnapshot.render(db), try db.tableExists("lightroom_imports"), try db.tableExists("retained_interchange"),
             try db.tableExists("retained_sidecars"))
        }
        try queue.close()
        #expect(after.0 == before && !after.1 && !after.2 && after.3)
    }

    /// Batch B1-I (ADR-075 item 1): migration v13 moves the retained sidecars a schema-12 build wrote into
    /// the one retained-interchange store and drops v12's table. The same rows as
    /// `Tests/IndependentVerifier/test_retained_interchange_migration.py` (which runs the DDL without the app).
    @Test("v12 → v13 moves a retained sidecar into retained_interchange with its bytes, hash and command; the sidecar store reads it back")
    func retainedSidecarsMove() async throws {
        let workspace = try TestWorkspace("b1i-retained-move")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Move")
        try loadFixture("v12-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let text = Array("<x:xmpmeta xmlns:x='adobe:ns:meta/'>synthetic sidecar</x:xmpmeta>".utf8)
        let digest = try Self.digest(text)
        let compressed = Data(try BoundedZlib.deflate(text))
        let owner = try await queue.write { db -> (id: VariantID, variant: Data, command: Data) in
            let row = try #require(try Row.fetchOne(db, sql: """
                SELECT i.job_id, i.ordinal, v.variant_id, r.command_id FROM import_items i
                JOIN variants v ON v.asset_id = i.asset_id AND v.copy_of_variant IS NULL
                JOIN revisions r ON r.revision_id = v.baseline_revision
                WHERE i.state = 'imported' ORDER BY i.ordinal DESC LIMIT 1
                """))
            let variant: Data = row["variant_id"], command: Data = row["command_id"]
            let variantID: VariantID = try StoredValues.entityID(row["variant_id"], column: "variant_id")
            try db.execute(sql: """
                INSERT INTO sidecar_reads(job_id, ordinal, variant_id, command_id, sidecar_ordinal, sidecar_file_name, sidecar_sha256, sidecar_size,
                    process_version, outcome, reason, error, applied, substituted, deferred, unsupported, unknown, default_assumed,
                    unverified_mapping, local_corrections, lens_settings, rating, label, label_slot, detail, table_version)
                VALUES(?, ?, ?, ?, NULL, 'IMG.xmp', ?, ?, NULL, 'metadataOnly', NULL, NULL, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL, NULL, NULL, ?, 'synthetic')
                """, arguments: [row["job_id"] as Data, row["ordinal"] as Int64, variant, command, StoredValues.blob(digest), text.count, Data("{}".utf8)])
            try db.execute(sql: "INSERT INTO retained_sidecars(variant_id, sidecar_sha256, decoded_length, compressed, command_id) VALUES(?, ?, ?, ?, ?)",
                           arguments: [variant, StoredValues.blob(digest), text.count, compressed, command])
            return (variantID, variant, command)
        }
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let moved = try await queue.read { db -> (Bool, [DetachedRow]) in
            (try db.tableExists("retained_sidecars"),
             try Row.fetchAll(db, sql: "SELECT owner_id, role, position, source, compressed, decoded_sha256, decoded_length, command_id FROM retained_interchange")
                .map { DetachedRow($0) })
        }
        try queue.close()
        #expect(!moved.0, "v12's table is dropped once its rows are moved")
        let row = try #require(moved.1.first)
        #expect(moved.1.count == 1)
        #expect((row["owner_id"] as Data) == owner.variant && (row["command_id"] as Data) == owner.command)
        #expect((row["role"] as String) == "sidecar" && (row["source"] as String) == "xmpSidecar" && (row["position"] as Int64) == 0)
        #expect((row["compressed"] as Data) == compressed && (row["decoded_length"] as Int64) == Int64(text.count))
        #expect((row["decoded_sha256"] as Data) == Data(digest.bytes))
        try JSONSerialization.data(withJSONObject: ["catalogID": "00112233-4455-6677-8899-aabbccddeeff", "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
        let kept = try #require(try await store.retainedSidecar(variant: owner.id))
        #expect(kept.bytes == Data(text) && kept.sha256 == digest, "the sidecar store reads the moved row through the one store")
        try await store.close()
    }

    // MARK: Phase 0, windows, stacks, finish

    @Test("start, one window of a master (offline, snapshot, history, retained bytes) and its virtual copy, stacks, finish: every row and the verifier")
    func fullImport() async throws {
        let f = try await Self.started("s23b-full")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        var summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let master = try Self.masterCommit(f, lr: 101, global: "G-101", hundredths: 35, snapshot: true)
        let window = LightroomImportWindow(importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters,
                                           photos: [master], skipped: [LightroomSkippedPhoto(lrIDLocal: 112, lrGlobalID: "G-101", reason: .duplicateGlobalID)],
                                           lastIDLocal: 112)
        let ack = try await store.commitLightroomWindow(window)
        #expect(ack.imported == 1 && ack.skipped == 1 && !ack.replayed)
        // ADR-129 item 6: the size and orientation the master was placed with, which its virtual copy's frame is read from.
        let placed = try await store.lightroomAssetFrame(assetID: try await Self.asset(of: master.variantID, store))
        #expect(placed == LightroomAssetFrame(width: 6960, height: 4640, orientation: 1))
        #expect(try await store.lightroomAssetFrame(assetID: AssetID()) == nil)
        // A replay of the same window returns the recorded result and writes nothing.
        let commands = try await S05.count(store, "commands")
        let replay = try await store.commitLightroomWindow(window)
        #expect(replay.replayed && replay.sequence == ack.sequence)
        #expect(try await S05.count(store, "commands") == commands)

        let row = try await store.pool.read { db -> (Int64, Int64, String, Int64, Int64, Int64, Int64) in
            let asset = try Row.fetchOne(db, sql: "SELECT a.byte_length, a.source_hash IS NULL, v.label, r.pick, r.rating, h.action = 'import', "
                                         + "(SELECT count(*) FROM offline_originals o WHERE o.asset_id = a.asset_id) FROM variants v "
                                         + "JOIN assets a ON a.asset_id = v.asset_id JOIN revisions r ON r.revision_id = v.baseline_revision "
                                         + "JOIN history_events h ON h.variant_id = v.variant_id WHERE v.variant_id = ?",
                                         arguments: [StoredValues.blob(master.variantID)])!
            return (asset[0], asset[1], asset[2], asset[3], asset[4], asset[5], asset[6])
        }
        #expect(row.0 == 0 && row.1 == 1 && row.2 == "" && row.3 == 1 && row.4 == 5 && row.5 == 1 && row.6 == 1)
        #expect(try await S05.count(store, "variant_keywords", where: "variant_id = x'\(master.variantID.hexBytes)'") == 2)
        #expect(try await S05.count(store, "collection_members") == 1, "a smart collection holds no members; the manual one does")
        #expect(try await S05.count(store, "lightroom_history") == 2)
        #expect(try await S05.count(store, "snapshots") == 1)
        #expect(try await S05.count(store, "retained_interchange", where: "source = 'lightroomCatalog'") == 3)
        #expect(try await S05.count(store, "retained_interchange", where: "role IN ('developSettings', 'metadataPacket', 'snapshotSettings') AND position = 0") == 3)
        // The read-only history refuses an update.
        let refused = await caughtPhotoErrorAsync {
            try await store.editWrite("try to edit Lightroom history") { db in try db.execute(sql: "UPDATE lightroom_history SET name = 'x'") }
        }
        #expect(refused != nil)

        summary = try await store.advanceLightroomPhase(Self.command(summary), to: .copies)
        #expect(summary.phase == .copies && summary.lastCommittedIDLocal == nil)
        let copy = try Self.copyCommit(f, masterGlobal: "G-101", masterAsset: try await Self.asset(of: master.variantID, store), lr: 113, global: "G-113")
        let copies = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .copies, photos: [copy], skipped: [], lastIDLocal: 113
        ))
        #expect(copies.imported == 1)
        let copyRow = try await store.pool.read { db -> DetachedRow in
            DetachedRow(try Row.fetchOne(db, sql: "SELECT label, copy_of_variant = ?, baseline_revision = head_revision FROM variants WHERE variant_id = ?",
                                         arguments: [StoredValues.blob(master.variantID), StoredValues.blob(copy.variantID)])!)
        }
        #expect((copyRow[0] as String) == "Copy 1" && (copyRow[1] as Int64) == 1 && (copyRow[2] as Int64) == 1)

        summary = try await store.advanceLightroomPhase(Self.command(summary), to: .stacks)
        let stacks = try await store.commitLightroomStacks(LightroomStackChunk(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(),
            stacks: [LightroomStackCommit(stackID: StackID(), lrStackID: 400, collapsed: true, memberGlobalIDs: ["G-101", "G-113", "G-unknown"])],
            lastLRStackID: 400
        ))
        #expect(stacks.imported == 1 && stacks.skipped == 0)
        summary = try await store.finishLightroomImport(Self.command(summary))
        #expect(summary.jobState == "completed" && summary.phase == .finished && summary.importedVariants == 2)
        #expect(summary.skipped[.duplicateGlobalID] == 1 && summary.snapshots == 1 && summary.historyRows == 2 && summary.masksPending == 2)
        let info = try #require(try await store.lightroomVariantInfo(variant: master.variantID))
        #expect(info.history.map(\.name) == ["Import", "Exposure"] && info.offline && info.masksPending == 2)
        let report = try await store.lightroomReportRows(importID: f.importID, afterIDLocal: .min, limit: 10)
        #expect(report.map(\.row.fileName) == ["G-101.CR3", "G-101.CR3"], "file names only; a copy shows its master's original")
        let facts = try #require(try await store.lightroomResumeFacts(importID: f.importID))
        #expect(facts.stagedFolderName == nil, "a finished import has no staged copy")
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    /// Batch B1-I, decided work B (ADR-083, ADR-072).
    @Test("a Lightroom import job carries the import-defaults fact notNeeded from its first transaction; its photos are never pending targets with a count; cancel keeps the fact")
    func importDefaultsNotNeeded() async throws {
        let f = try await Self.started("b1i-defaults")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let fact = try await store.pool.read { db -> [String] in
            guard let row = try Row.fetchOne(db, sql: "SELECT parts, state FROM import_defaults_steps WHERE job_id = ?",
                                             arguments: [StoredValues.blob(f.jobID)]) else { return [] }
            let parts: String = row["parts"], state: String = row["state"]
            return [parts, state]
        }
        #expect(fact == ["lens,camera", "notNeeded"])
        #expect(try await store.pendingImportDefaultsSteps().isEmpty, "no step is ever started for a Lightroom import job")
        #expect(try await store.settleImportDefaultsStep(job: f.jobID) == .notNeeded)
        // The S03 photos' own import job: both pending and untouched before any of them is Lightroom state.
        let s03Job: JobID = try await store.pool.read { db in
            try StoredValues.entityID(try DatabaseValue.fetchOne(db, sql: "SELECT job_id FROM import_items WHERE state = 'imported' LIMIT 1")!,
                                      column: "job_id")
        }
        let before = try await store.importDefaultsPending(importedBy: s03Job)
        #expect(Set(before.variants) == Set(f.catalog.variants))
        #expect(before.untouchedCount == 2 && before.importedFromLightroom.isEmpty)
        let window = CommandID()
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: 0, commandID: window, pass: .masters,
            photos: [try Self.masterCommit(f, lr: 101, global: "G-101", hundredths: 35, snapshot: false)], skipped: [], lastIDLocal: 101
        ))
        // The predicate itself: a variant in the import map is "Lightroom state".
        let flagged = try await store.pool.read { db in
            let predicate = try ImportDefaultsTargetQueries.lightroomState(db)
            return try Int.fetchOne(db, sql: "SELECT count(*) FROM variants v WHERE \(predicate)") ?? -1
        }
        #expect(flagged == 1, "the imported master, not the two S03 photos of the catalog")
        // Follow-up round 2 (item 6; it used to assert that a job without import items has no pending photo, which cannot
        // fail): the predicate inside `importDefaultsPending`. Once a map row names one of the S03 job's photos, that
        // photo is reported as Lightroom state and is no longer counted untouched; the other one still is.
        try await store.editWrite("mark one S03 photo as Lightroom state") { db in
            try db.execute(sql: """
                INSERT INTO lightroom_import_map(lr_catalog_identity, lr_image_global_id, import_id, variant_id, command_id, lr_id_local, placement,
                    outcome, masks_pending, detail)
                VALUES(?, 'G-S03', ?, ?, ?, 900, 'newAsset', 'fully', 0, ?)
                """, arguments: [Self.identity.value, StoredValues.blob(f.importID), StoredValues.blob(f.catalog.variants[0]), StoredValues.blob(window),
                                 Data("{}".utf8)])
        }
        let after = try await store.importDefaultsPending(importedBy: s03Job)
        #expect(Set(after.variants) == Set(before.variants))
        #expect(after.importedFromLightroom == [f.catalog.variants[0]])
        #expect(after.untouchedCount == before.untouchedCount - 1, "the Lightroom photo is never counted untouched")
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        _ = try await store.cancelLightroomImport(Self.command(summary))
        #expect(try await S05.count(store, "import_defaults_steps", where: "state = 'notNeeded'") == 1, "a cancelled Lightroom import keeps its fact")
    }

    /// One more import of the synthetic catalog structure of ``started(_:historyMode:)`` (the same Lightroom collections,
    /// keywords and roots), with new IDs, another source SHA-256 and the given identity, roots and bindings.
    static func startAgain(
        _ store: GRDBCatalogStore, identity: LightroomCatalogIdentity, source: String, root1: LightroomRootDecision = .importOffline,
        bindings: [LightroomRootBinding] = []
    ) async throws -> (summary: LightroomImportSummary, collections: [Int64: CollectionID]) {
        let importID = LightroomImportID()
        let options = LightroomImportOptions(roots: [LightroomRootPlan(lrRootID: 1, decision: root1), LightroomRootPlan(lrRootID: 2, decision: .skip)],
                                             labelMapping: [])
        let intent = LightroomImportIntent(importID: importID, catalogFileName: "Synthetic.lrcat", identity: identity, databaseVersion: "1504001",
                                           cameraRawVersion: nil, sourceSHA256: try digest(Array(source.utf8)), openMode: .immutable, options: options)
        let intentBytes = try CanonicalJSON.encode(intent)
        let set = CollectionID(), manual = CollectionID(), smart = CollectionID(), never = CollectionID()
        let converted = Data(#"{"match":"all","rules":[{"field":"rating","op":">=","value":3}],"v":1}"#.utf8)
        let nothing = Data(#"{"match":"any","rules":[],"v":1}"#.utf8)
        let start = LightroomImportStart(
            commandID: CommandID(), jobID: JobID(), intent: intent, intentBytes: intentBytes, intentHash: try digest([UInt8](intentBytes)),
            stagedSHA256: try digest(Array(source.utf8)),
            roots: [LightroomRootRecord(id: 1, name: "RootA", absolutePath: "/Volumes/Old/RootA/", relativePathFromCatalog: nil, folderCount: 1, photoCount: 2),
                    LightroomRootRecord(id: 2, name: "RootB", absolutePath: "/Volumes/Old/RootB/", relativePathFromCatalog: "originals/RootB/", folderCount: 1,
                                        photoCount: 1)],
            bindings: bindings,
            collections: [
                LightroomCollectionCommit(lrID: 300, collectionID: set, kind: .set, parentLRID: nil, name: "Synthetic Set", source: "Lightroom",
                                          creationID: "com.adobe.ag.library.group", ruleBytes: nil, ruleStatus: nil, lrRule: nil),
                LightroomCollectionCommit(lrID: 301, collectionID: manual, kind: .manual, parentLRID: 300, name: "Synthetic Collection", source: "Lightroom",
                                          creationID: "com.adobe.ag.library.collection", ruleBytes: nil, ruleStatus: nil, lrRule: nil),
                LightroomCollectionCommit(lrID: 302, collectionID: smart, kind: .smart, parentLRID: 300, name: "Synthetic Smart", source: "Lightroom",
                                          creationID: "com.adobe.ag.library.smart_collection", ruleBytes: converted, ruleStatus: .converted,
                                          lrRule: Data("s = { }".utf8)),
                LightroomCollectionCommit(lrID: 303, collectionID: never, kind: .smart, parentLRID: nil, name: "Relative Dates", source: "Lightroom",
                                          creationID: "com.adobe.ag.library.smart_collection", ruleBytes: nothing, ruleStatus: .unsupported,
                                          lrRule: Data("s = { }".utf8)),
            ],
            keywords: [
                LightroomKeywordRecord(id: 201, parentID: nil, name: "Places", isPerson: false, includeOnExport: true, exportParents: true, exportSynonyms: true,
                                       synonyms: []),
                LightroomKeywordRecord(id: 202, parentID: 201, name: "Japan", isPerson: false, includeOnExport: true, exportParents: true, exportSynonyms: true,
                                       synonyms: ["Nippon"]),
                LightroomKeywordRecord(id: 204, parentID: nil, name: "Synthetic Person", isPerson: true, includeOnExport: false, exportParents: true,
                                       exportSynonyms: true, synonyms: []),
            ],
            notes: []
        )
        let summary = try await store.startLightroomImport(start, stagedFolderName: UUID().uuidString, sourceFolderBookmark: nil)
        return (summary, [300: set, 301: manual, 302: smart, 303: never])
    }

    static func keywordMap(_ store: GRDBCatalogStore, _ importID: LightroomImportID) async throws -> [Int64: [Data]] {
        try await store.pool.read { db in
            var map: [Int64: [Data]] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT lr_id_local, keyword_id, created FROM lightroom_keyword_map WHERE import_id = ?",
                                        arguments: [StoredValues.blob(importID)]) {
                let lr: Int64 = row["lr_id_local"], keyword: Data = row["keyword_id"], created: Int64 = row["created"]
                map[lr] = [keyword, Data([UInt8(created)])]
            }
            return map
        }
    }

    // Follow-up round 2 (item 1).
    @Test("re-import of the same catalog (the documented path when a changed catalog cannot resume: a new import) reuses its collections, keyword matches and folder; new photos join them; nothing is \"Name (2)\"; another catalog with equal names gets its own tree")
    func reimportOfTheSameCatalog() async throws {
        let f = try await Self.started("s23b-reimport")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        var first = try #require(try await store.lightroomImportSummary(importID: f.importID))
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: first.generation, commandID: CommandID(), pass: .masters,
            photos: [try Self.masterCommit(f, lr: 101, global: "G-101", hundredths: 0, snapshot: false)], skipped: [], lastIDLocal: 101
        ))
        // The catalog changed: Resume refuses it ("start a new import; photos already imported are skipped"). The user discards it.
        first = try await store.cancelLightroomImport(Self.command(first))
        _ = try await store.discardLightroomImport(Self.command(first))
        let collectionsBefore = try await S05.count(store, "collections")
        let keywordsBefore = try await S05.count(store, "keywords")
        let firstKeywords = try await Self.keywordMap(store, f.importID)

        // The new import of the changed catalog, which now binds root 1 to a folder.
        let folder = SourceRootID()
        let binding = LightroomRootBinding(lrRootID: 1, sourceRootID: folder, bookmark: Data([1]), volumeUUID: nil, displayName: "RootA")
        var (second, _) = try await Self.startAgain(store, identity: Self.identity, source: "catalog changed", root1: .useFolder, bindings: [binding])
        #expect(try await S05.count(store, "collections") == collectionsBefore, "no collection is created again")
        #expect(try await S05.count(store, "collection_origins") == 4, "the earlier import's origins stand for the tree")
        #expect(try await S05.count(store, "keywords") == keywordsBefore, "no keyword is created again")
        let secondKeywords = try await Self.keywordMap(store, second.importID)
        #expect(secondKeywords.mapValues { $0[0] } == firstKeywords.mapValues { $0[0] }, "each Lightroom keyword maps to the same keyword")
        #expect(secondKeywords.values.allSatisfy { $0[1] == Data([0]) }, "none is recorded as created by the new import")
        let suffixed = try await S05.count(store, "collections", where: "name LIKE '% (2)'")
        #expect(suffixed == 0)
        let secondImportID = second.importID  // a constant for the Sendable read closure
        let reused = try await store.pool.read { db -> String in
            try String(decoding: try Data.fetchOne(db, sql: "SELECT c.result FROM commands c JOIN lightroom_imports l ON l.start_command_id = c.command_id "
                                                           + "WHERE l.import_id = ?", arguments: [StoredValues.blob(secondImportID)])!, as: UTF8.self)
        }
        #expect(reused.contains(#""reused":{"#) && reused.contains(f.collections[301]!.description))
        // The already imported photo is skipped; a new one joins the collection the first import made.
        // Its folder is bound now (root 1: use the folder) but the file is not in it: the coordinator's report says why
        // (round-2 line; verifier V-L10), so the committed report does too.
        let newPhoto = try Self.masterCommit(f, lr: 102, global: "G-102", hundredths: 0, snapshot: false,
                                             notes: ["the original was not found in its folder; imported as offline"])
        let again = try Self.masterCommit(f, lr: 101, global: "G-101", hundredths: 0, snapshot: false)
        let ack = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: second.importID, jobID: second.jobID, generation: second.generation, commandID: CommandID(), pass: .masters,
            photos: [again, newPhoto], skipped: [], lastIDLocal: 102
        ))
        #expect(ack.imported == 1 && ack.skipped == 1)
        let joined = try await store.pool.read { db in
            try Data.fetchAll(db, sql: "SELECT collection_id FROM collection_members WHERE variant_id = ?", arguments: [StoredValues.blob(newPhoto.variantID)])
        }
        #expect(joined == [Data(f.collections[301]!.networkOrderBytes)], "the new photo is in the first import's manual collection")
        second = try await store.cancelLightroomImport(Self.command(second))

        // A third import of the same catalog into the same folder reuses the folder: no second source root.
        let roots = try await S05.count(store, "source_roots")
        let reusedBinding = LightroomRootBinding(lrRootID: 1, sourceRootID: folder, bookmark: Data([1]), volumeUUID: nil, displayName: "RootA", reused: true)
        let (third, _) = try await Self.startAgain(store, identity: Self.identity, source: "catalog changed again", root1: .useFolder, bindings: [reusedBinding])
        #expect(try await S05.count(store, "source_roots") == roots)
        #expect(try await store.lightroomResumeFacts(importID: third.importID)?.bindings.map(\.sourceRootID) == [folder])
        #expect(try await store.lightroomEarlierBindings(identity: Self.identity.value).map(\.sourceRootID) == [folder])
        _ = try await store.cancelLightroomImport(Self.command(third))

        // Another catalog with equal names: its own tree (unique names), and never another catalog's folder.
        let other = LightroomCatalogIdentity(value: "lr:ANOTHER-SYNTHETIC-CATALOG", source: .storeProvider)
        let stolen = await caughtPhotoErrorAsync {
            _ = try await Self.startAgain(store, identity: other, source: "another catalog", root1: .useFolder, bindings: [reusedBinding])
        }
        #expect(stolen?.code == .invalidInput, "a reused folder must be this catalog's own earlier binding")
        let (fourth, created) = try await Self.startAgain(store, identity: other, source: "another catalog")
        #expect(try await S05.count(store, "collection_origins") == 8)
        let names = try await store.pool.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM collections WHERE collection_id IN (?, ?)",
                                arguments: [StoredValues.blob(created[300]!), StoredValues.blob(created[303]!)]).sorted()
        }
        #expect(names == ["Relative Dates (2)", "Synthetic Set (2)"], "equal names at the top level are made unique")
        _ = try await store.cancelLightroomImport(Self.command(fourth))
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("Idempotent: a mapped photo in a later window is skipped as already imported, never a second variant")
    func idempotent() async throws {
        let f = try await Self.started("s23b-idempotent")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let first = try Self.masterCommit(f, lr: 101, global: "G-101", hundredths: 0, snapshot: false)
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [first], skipped: [], lastIDLocal: 101
        ))
        let again = try Self.masterCommit(f, lr: 102, global: "G-101", hundredths: 0, snapshot: false)
        let ack = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [again], skipped: [], lastIDLocal: 102
        ))
        #expect(ack.imported == 0 && ack.skipped == 1)
        #expect(try await S05.count(store, "lightroom_import_map") == 1)
        #expect(try await S05.count(store, "lightroom_import_skips", where: "reason = 'alreadyImported'") == 1)
        #expect(try await store.mappedVariants(identity: Self.identity.value, globalIDs: ["G-101", "G-x"]).keys.sorted() == ["G-101"])
        // A window that does not advance the resume key is refused.
        let stale = await caughtPhotoErrorAsync {
            _ = try await store.commitLightroomWindow(LightroomImportWindow(
                importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [], skipped: [], lastIDLocal: 50
            ))
        }
        #expect(stale?.code == .invalidInput)
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("All or nothing: a window whose second photo fails writes none of the first; the resume key does not move")
    func allOrNothing() async throws {
        let f = try await Self.started("s23b-atomic")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let good = try Self.masterCommit(f, lr: 101, global: "G-101", hundredths: 0, snapshot: false)
        // A virtual copy whose master is not imported: refused inside the transaction.
        let orphan = try Self.copyCommit(f, masterGlobal: "G-missing", masterAsset: AssetID(), lr: 113, global: "G-113")
        let failed = await caughtPhotoErrorAsync {
            _ = try await store.commitLightroomWindow(LightroomImportWindow(
                importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [good, orphan], skipped: [],
                lastIDLocal: 113
            ))
        }
        #expect(failed != nil)
        let mapRows = try await S05.count(store, "lightroom_import_map")
        let historyRows = try await S05.count(store, "lightroom_history")
        #expect(mapRows == 0 && historyRows == 0)
        #expect(try await store.lightroomImportSummary(importID: f.importID)?.lastCommittedIDLocal == nil)
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("Cancel keeps committed windows (ADR-050.4), bumps the generation and refuses the old one; resume continues; interrupted at open")
    func cancelResume() async throws {
        let f = try await Self.started("s23b-cancel")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        var summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let first = try Self.masterCommit(f, lr: 101, global: "G-101", hundredths: 0, snapshot: false)
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [first], skipped: [], lastIDLocal: 101
        ))
        let old = summary.generation
        summary = try await store.cancelLightroomImport(Self.command(summary))
        #expect(summary.jobState == "cancelled" && summary.generation == old + 1 && summary.importedVariants == 1)
        let late = await caughtPhotoErrorAsync {
            _ = try await store.commitLightroomWindow(LightroomImportWindow(
                importID: f.importID, jobID: f.jobID, generation: old, commandID: CommandID(), pass: .masters,
                photos: [try Self.masterCommit(f, lr: 102, global: "G-102", hundredths: 0, snapshot: false)], skipped: [], lastIDLocal: 102
            ))
        }
        #expect(late?.code == .cancelled, "nothing commits after Cancel")
        summary = try await store.resumeLightroomImport(Self.command(summary))
        #expect(summary.jobState == "running" && summary.lastCommittedIDLocal == 101)
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters,
            photos: [try Self.masterCommit(f, lr: 102, global: "G-102", hundredths: 0, snapshot: false)], skipped: [], lastIDLocal: 102
        ))
        // A crash leaves the job running; the next open marks it interrupted (one command).
        let marked = try await store.markInterruptedLightroomImports(commandID: CommandID())
        #expect(marked == [f.jobID])
        #expect(try await store.lightroomImportSummary(importID: f.importID)?.jobState == "interrupted")
        #expect(try await store.markInterruptedLightroomImports(commandID: CommandID()).isEmpty)
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    // Batch B1-I (orchestrator decision 4): Discard of an unfinished import.
    @Test("Discard ends a cancelled or interrupted import for good: committed photos stay, the staged copy's name is forgotten, no Resume, no late window; a replay changes nothing; a running or finished import has nothing to discard")
    func discard() async throws {
        let f = try await Self.started("s23b-discard")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        var summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters,
            photos: [try Self.masterCommit(f, lr: 101, global: "G-101", hundredths: 0, snapshot: false)], skipped: [], lastIDLocal: 101
        ))
        // A running import is cancelled (or interrupted) before it can be discarded.
        let running = await caughtPhotoErrorAsync { _ = try await store.discardLightroomImport(Self.command(summary)) }
        #expect(running?.code == .invalidInput)
        summary = try await store.cancelLightroomImport(Self.command(summary))
        #expect(summary.canResume && summary.canDiscard && !summary.discarded)
        let resumeFacts = try await store.lightroomResumeFacts(importID: f.importID)
        #expect(resumeFacts?.stagedFolderName != nil, "an unfinished import names its staged copy")
        let before = summary.generation
        let command = Self.command(summary)
        summary = try await store.discardLightroomImport(command)
        #expect(summary.discarded && !summary.canResume && !summary.canDiscard)
        #expect(summary.jobState == "cancelled" && summary.generation == before + 1 && summary.importedVariants == 1, "what was committed stays")
        let after = try await store.lightroomResumeFacts(importID: f.importID)
        #expect(after?.stagedFolderName == nil, "nothing keeps the staged copy")
        // The same command again is a replay; another discard, a resume and a late window are refused.
        let replayed = try await store.discardLightroomImport(command)
        #expect(replayed.generation == summary.generation && replayed.discarded)
        let again = await caughtPhotoErrorAsync { _ = try await store.discardLightroomImport(Self.command(summary)) }
        #expect(again?.code == .invalidInput)
        let resumed = await caughtPhotoErrorAsync { _ = try await store.resumeLightroomImport(Self.command(summary)) }
        #expect(resumed?.code == .invalidInput, "a discarded import never resumes")
        let late = await caughtPhotoErrorAsync {
            _ = try await store.commitLightroomWindow(LightroomImportWindow(
                importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters,
                photos: [try Self.masterCommit(f, lr: 102, global: "G-102", hundredths: 0, snapshot: false)], skipped: [], lastIDLocal: 102
            ))
        }
        #expect(late?.code == .cancelled, "nothing commits after Discard")
        let interrupted = try await store.markInterruptedLightroomImports(commandID: CommandID())
        #expect(interrupted.isEmpty, "a discarded import is not running")
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("Offline assets: the trigger refuses an offline row for an asset with a size or hash, and a hashed asset's size or hash never changes")
    func offlineTriggers() async throws {
        let f = try await Self.started("s23b-triggers")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let s03Asset = try await Self.asset(of: f.catalog.variants[0], store)
        let refused = await caughtPhotoErrorAsync {
            try await store.editWrite("insert a wrong offline row") { db in
                let root = try DatabaseValue.fetchOne(db, sql: "SELECT lr_root_id FROM lightroom_roots LIMIT 1")!
                try db.execute(sql: "INSERT INTO offline_originals(asset_id, lr_root_id, relative_path, file_name, state) VALUES(?, ?, 'a', 'a', 'offline')",
                               arguments: [StoredValues.blob(s03Asset), root])
            }
        }
        #expect(refused != nil)
        let changed = await caughtPhotoErrorAsync {
            try await store.editWrite("change a hashed asset") { db in
                try db.execute(sql: "UPDATE assets SET byte_length = byte_length + 1 WHERE asset_id = ?", arguments: [StoredValues.blob(s03Asset)])
            }
        }
        #expect(changed != nil)
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    static func asset(of variant: VariantID, _ store: GRDBCatalogStore) async throws -> AssetID {
        try await store.pool.read { db in
            try StoredValues.entityID(try DatabaseValue.fetchOne(db, sql: "SELECT asset_id FROM variants WHERE variant_id = ?",
                                                                  arguments: [StoredValues.blob(variant)])!, column: "asset_id")
        }
    }
}

extension EntityID {
    /// Lowercase hex of the 16 network-order bytes (SQL `x'…'` literals in tests).
    var hexBytes: String { networkOrderBytes.map { String(format: "%02x", $0) }.joined() }
}
