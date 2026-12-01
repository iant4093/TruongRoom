import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// S23c store tests (S23 brief sections 10 and 11; ADR-050.3/050.5, ADR-054.2; migration v14): the
/// migration and its golden; full-history settings and kept Lightroom media written with their photo
/// (and refused when they do not match); the offline presentation of the grid and Develop; relink
/// (size, hash and location filled once; the offline row moves to `relinked` only with its relink
/// row); merge on relink (variants re-created on the byte-identical photo with re-encoded recipes,
/// its edits and snapshots, history copied, the old variants tombstoned by a non-undoable op);
/// replays; the identity decided again in the transaction and recorded (batch B1-I follow-up round 2, decision 1);
/// a merge keeping the folder stack and the Quick Collection with its collapsed history reported (decision 2);
/// the live variants that *Remove Imported Photos…* removes; and the independent verifier
/// (V-L6, V-L15…V-L18 with every earlier check) after each scenario.
@Suite("S23c Lightroom relink, merges and kept media in the catalog", .serialized)
struct S23cLightroomRelinkStoreTests {
    typealias B = S23bLightroomImportStoreTests

    // MARK: Migration

    @Test("v13 → v14 on the populated v13 fixture: the contiguous identifiers, the newest golden, the relink store exists")
    func migrate() async throws {
        let workspace = try TestWorkspace("s23c-migrate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Copy")
        try loadFixture("v13-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let after = try await queue.read { db -> ([String], String, [Int64]) in
            (try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier"), try SchemaSnapshot.render(db),
             try Row.fetchOne(db, sql: "SELECT schema_version, min_reader, min_writer FROM catalog_info").map { [$0[0], $0[1], $0[2]] } ?? [])
        }
        try queue.close()
        #expect(after.0 == CurrentSchema.identifiers && after.0.contains("v13") && after.0.contains("v14"), "contiguous in merge order (batch B1-I)")
        #expect(after.1 == (try String(contentsOf: fixturesFolder.appending(path: "schema-v14.sql"), encoding: .utf8)))
        #expect(after.2 == [14, 1, 14])
        try JSONSerialization.data(withJSONObject: ["catalogID": "00112233-4455-6677-8899-aabbccddeeff", "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
        #expect(store.lightroomRelinkStore != nil && store.lightroomImportStore != nil)
        try await store.close()
    }

    @Test("A v14 step that fails leaves v13 as it was (no v14 table, no v14 trigger)")
    func failedMigration() async throws {
        let workspace = try TestWorkspace("s23c-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v13-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: CatalogSchema.production.migrations.filter { $0.version.rawValue <= 13 } + [
            CatalogSchema.v14Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        let before = try await queue.read { db in try SchemaSnapshot.render(db) }
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let after = try await queue.read { db -> (String, Bool) in (try SchemaSnapshot.render(db), try db.tableExists("lightroom_relinks")) }
        try queue.close()
        #expect(after.0 == before && !after.1 && !after.0.contains("retained_interchange_history_step"))
    }

    // MARK: Builders

    static func digest(_ text: String) throws -> SHA256Digest { try B.digest(Array(text.utf8)) }

    /// A promoted artifact file at its content address (the store refuses a row whose file is missing).
    static func promote(_ bytes: [UInt8], in paths: CatalogPackagePaths) throws -> SHA256Digest {
        let hash = try B.digest(bytes)
        let url = paths.promotedArtifactURL(hash)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try Data(bytes).write(to: url)
            // Promoted artifacts are read-only, as the artifact store leaves them (0444; verifier V40).
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path(percentEncoded: false))
        }
        return hash
    }

    /// The first window of an import: one offline master with full-history settings and kept media.
    static func importOfflineMaster(_ f: B.Fixture, global: String = "G-201", lr: Int64 = 201, media: Bool = true) async throws -> LightroomPhotoCommit {
        let store = f.catalog.store
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let base = try B.masterCommit(f, lr: lr, global: global, hundredths: 20, snapshot: true)
        let stepText = Array("s = { Exposure2012 = 0.35, }\n".utf8)
        let stepDigest = try B.digest(stepText)
        let history = [LightroomHistoryRow(position: 0, name: "Import", stepDate: "1.000", settingsSHA256: stepDigest),
                       LightroomHistoryRow(position: 1, name: "Exposure", stepDate: "2.000", settingsSHA256: nil)]
        let settings = [LightroomHistorySettingsCommit(position: 0, framed: Data(try LightroomBlob.deflate(stepText)), decodedSHA256: stepDigest,
                                                       decodedLength: stepText.count)]
        var kept: [LightroomMediaCommit] = []
        if media {
            let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xD9] + Array(global.utf8)
            let dng: [UInt8] = [0x49, 0x49, 42, 0] + Array(global.utf8)
            let previewHash = try promote(jpeg, in: f.catalog.paths)
            let smartHash = try promote(dng, in: f.catalog.paths)
            kept = [
                LightroomMediaCommit(kind: .lightroomPreview, artifact: LightroomMediaArtifact(hash: previewHash, byteLength: Int64(jpeg.count),
                                                                                                formatID: LightroomMediaFormats.previewFormatID, formatVersion: 1),
                                     width: 320, height: 213, longDimension: 320, lrFileUUID: nil),
                LightroomMediaCommit(kind: .smartPreview, artifact: LightroomMediaArtifact(hash: smartHash, byteLength: Int64(dng.count),
                                                                                            formatID: LightroomMediaFormats.smartPreviewFormatID, formatVersion: 1),
                                     width: 256, height: 171, longDimension: 256, lrFileUUID: "5A1E0000-0000-4000-8000-000000002001"),
            ]
        }
        let photo = LightroomPhotoCommit(
            commandID: base.commandID, lrIDLocal: base.lrIDLocal, lrGlobalID: base.lrGlobalID, placement: base.placement, variantID: base.variantID,
            revisionID: base.revisionID, historyEventID: base.historyEventID, recipe: base.recipe, recipeHash: base.recipeHash, pick: base.pick,
            rating: base.rating, colorLabel: base.colorLabel, fields: base.fields, lrKeywordIDs: base.lrKeywordIDs, memberships: base.memberships,
            history: history, snapshots: base.snapshots, retained: base.retained, outcome: base.outcome, reportJSON: base.reportJSON,
            historySettings: settings, media: kept
        )
        let ack = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [photo], skipped: [],
            lastIDLocal: lr
        ))
        #expect(ack.imported == 1)
        return photo
    }

    /// `B.masterCommit` records Lightroom's capture time 1_767_323_045_670 (floating local); a file read
    /// with the same second (another sub-second) proves it, any other second does not.
    static let sameSecond: Int64 = 1_767_323_045_120

    /// A window item with the found facts the identity is decided from (proven by default).
    static func item(
        _ asset: AssetID, _ file: LightroomOnlineOriginal, width: Int? = 6960, height: Int? = 4640, capture: Int64? = S23cLightroomRelinkStoreTests.sameSecond,
        camera: String? = nil, confirmed: Bool = false
    ) -> LightroomRelinkItem {
        LightroomRelinkItem(assetID: asset, file: file, metadataJSON: nil, foundWidth: width, foundHeight: height, foundCaptureTime: capture,
                            foundCameraModel: camera, confirmedMismatch: confirmed)
    }

    /// The recorded result of a command (strict JSON object).
    static func result(_ store: GRDBCatalogStore, kind: String) async throws -> [[String: Any]] {
        let blobs = try await store.pool.read { db in try Data.fetchAll(db, sql: "SELECT result FROM commands WHERE kind = ? ORDER BY sequence", arguments: [kind]) }
        return try blobs.map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    }

    static func root() -> LightroomRelinkRoot {
        LightroomRelinkRoot(sourceRootID: SourceRootID(), bookmark: Data("synthetic bookmark".utf8), volumeUUID: nil, displayName: "Located")
    }

    static func file(_ root: LightroomRelinkRoot, path: String, hash: SHA256Digest, key: String, size: Int64 = 4096) throws -> LightroomOnlineOriginal {
        LightroomOnlineOriginal(rootID: root.sourceRootID, relativePath: path, byteLength: size, modificationNanoseconds: 1, volumeUUID: nil,
                                locationKey: try digest(key), sourceHash: hash)
    }

    // MARK: Kept media and full history

    @Test("full-history settings and kept media are written with their photo; Develop and the grid see the offline photo and its proxy")
    func keptMediaAndHistory() async throws {
        let f = try await B.started("s23c-media", historyMode: .full)
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let photo = try await Self.importOfflineMaster(f)
        #expect(try await S05.count(store, "retained_interchange", where: "role = 'historyStepSettings' AND source = 'lightroomCatalog'") == 1)
        #expect(try await S05.count(store, "lightroom_previews") == 1)
        #expect(try await S05.count(store, "lightroom_smart_previews") == 1)
        #expect(try await S05.count(store, "artifacts", where: "format_id IN ('lr-preview-jpeg', 'lr-smart-preview-dng')") == 2)
        let info = try #require(try await store.lightroomVariantInfo(variant: photo.variantID))
        #expect(info.fullSettingsPositions == [0] && info.hasSmartPreview && info.offline && !info.mergedOnRelink)

        // The grid describes it although it has no location; Develop gets the proxy.
        let descriptor = try #require(try await store.variantDescriptors(for: [photo.variantID]).first)
        #expect(descriptor.availability == .offline && descriptor.lightroomOffline?.hasSmartPreview == true)
        #expect(descriptor.lightroomOffline?.preview?.formatID == LightroomMediaFormats.previewFormatID && descriptor.fileName == "G-201.CR3")
        let record = try #require(try await store.developSource(for: photo.variantID))
        #expect(record.availability == .offline && record.lightroomOffline?.hasProxy == true && record.lightroomOffline?.proxyWidth == 256)
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    /// ADR-115 area review finding 7 (S23c × S19a): an offline Lightroom original has no location row, so the Offline
    /// filter and the "original is offline" rule never matched it, a file-name search missed it and the File Name sort put
    /// it first (NULL), although the grid showed it offline with its name.
    @Test("an offline Lightroom photo matches the Offline filter and a file-name search, sorts by its own name, and stops matching once relinked")
    func offlineOriginalsInRulesAndSorts() async throws {
        let f = try await B.started("s23c-offline-rules", historyMode: .full)
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        // "Z-901.CR3" sorts after the two online photos (s05/IMG_0.CR3, IMG_1.CR3); a NULL name sorted first.
        let photo = try await Self.importOfflineMaster(f, global: "Z-901", lr: 201, media: false)
        let descriptor = try #require(try await store.variantDescriptors(for: [photo.variantID]).first)
        #expect(descriptor.availability == .offline && descriptor.fileName == "Z-901.CR3")
        func ids(_ rule: LibraryRule?, sort: LibrarySort = .standard) async throws -> [VariantID] {
            try await store.variantIDs(matching: LibraryQueryRequest(rule: rule, sort: sort)).variantIDs
        }
        let offline = LibraryRule(match: .all, rules: [.condition(.availability([.offline]))])
        #expect(try await ids(offline) == [photo.variantID], "Filter ▸ Offline shows the offline Lightroom photo")
        let online = LibraryRule(match: .none, rules: [.condition(.availability([.offline, .missing, .changed]))])
        let shownOnline = try await ids(online)
        #expect(!shownOnline.contains(photo.variantID))
        let named = LibraryRule(match: .all, rules: [.condition(.text(.contains, "z-901", scope: [.filename]))])
        #expect(try await ids(named) == [photo.variantID], "a file-name search finds it")
        // File Name sort: by the name the grid shows, both directions.
        let all = try await ids(nil)
        let names = Dictionary(uniqueKeysWithValues: try await store.variantDescriptors(for: all).map { ($0.variantID, $0.fileName) })
        for ascending in [true, false] {
            let sorted = try await ids(nil, sort: LibrarySort(key: .fileName, ascending: ascending))
            let shown = sorted.compactMap { names[$0]?.lowercased() }
            let expected = ascending ? shown.sorted() : Array(shown.sorted().reversed())
            #expect(shown.count == all.count && shown == expected, "\(ascending): \(shown)")
            #expect((ascending ? sorted.last : sorted.first) == photo.variantID)
        }
        // A smart collection "original is offline" counts it too.
        let smart = try await S19b.create(store, .smart, "Offline Originals", rule: offline)
        #expect(try await store.collectionsSnapshot().collection(smart)?.photoCount == 1)
        // Relinked: an ordinary location, so the offline rule no longer matches it.
        let asset = try await B.asset(of: photo.variantID, store)
        let root = Self.root()
        _ = try await store.commitLightroomRelink(LightroomRelinkWindow(commandID: CommandID(), root: root, items: [Self.item(
            asset, try Self.file(root, path: "2026/Z-901.CR3", hash: try Self.digest("Z-901 bytes"), key: "Z-901 place")
        )]))
        #expect(try await ids(offline).isEmpty)
        #expect(try await ids(named) == [photo.variantID], "found by the name of its location now")
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("finding 7: the offline-original fragments are whitelisted constants; values stay bound; without the table nothing changes")
    func offlineOriginalFragments() throws {
        let rule = LibraryRule(match: .all, rules: [.condition(.availability([.offline])), .condition(.text(.contains, "x' OR 1=1", scope: [.filename]))])
        let request = LibraryQueryRequest(rule: rule, sort: LibrarySort(key: .fileName))
        let with = try LibraryRuleCompiler.compile(request, schema: LibraryQuerySchema(hasOfflineOriginals: true))
        let parts = try S19aRuleCompilerTests.tokens(with.sql)
        let words = S19aRuleCompilerTests.allowedWords.union(["offline_originals", "o", "o.asset_id", "o.state", "o.file_name"])
        for literal in parts.literals { #expect(S19aRuleCompilerTests.allowedLiterals.union(["offline"]).contains(literal), "literal '\(literal)'") }
        for word in parts.words { #expect(words.contains(word), "word \(word)") }
        #expect(with.sql.filter { $0 == "?" }.count == with.arguments.count && !with.sql.contains("1=1"))
        #expect(with.sql.contains(LibraryRuleCompiler.availabilityWithOffline) && with.sql.contains(LibraryRuleCompiler.fileNameWithOffline))
        let without = try LibraryRuleCompiler.compile(request, schema: LibraryQuerySchema())
        #expect(!without.sql.contains("offline_originals"), "older catalogs compile exactly as before")
        #expect(with.arguments == without.arguments, "the same bound values in the same order")
    }

    @Test("kept history settings that do not match the step, and media without its file, refuse the whole window")
    func refusals() async throws {
        let f = try await B.started("s23c-refusals", historyMode: .full)
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let base = try B.masterCommit(f, lr: 301, global: "G-301", hundredths: 0, snapshot: false)
        let text = Array("s = { }\n".utf8)
        // The settings' hash is not the history step's.
        let mismatch = LightroomPhotoCommit(
            commandID: base.commandID, lrIDLocal: base.lrIDLocal, lrGlobalID: base.lrGlobalID, placement: base.placement, variantID: base.variantID,
            revisionID: base.revisionID, historyEventID: base.historyEventID, recipe: base.recipe, recipeHash: base.recipeHash, pick: base.pick,
            rating: base.rating, colorLabel: base.colorLabel, fields: base.fields, lrKeywordIDs: base.lrKeywordIDs, memberships: base.memberships,
            history: base.history, snapshots: base.snapshots, retained: base.retained, outcome: base.outcome, reportJSON: base.reportJSON,
            historySettings: [LightroomHistorySettingsCommit(position: 0, framed: Data(try LightroomBlob.deflate(text)), decodedSHA256: try B.digest(text),
                                                             decodedLength: text.count)]
        )
        let refused = await caughtPhotoErrorAsync {
            _ = try await store.commitLightroomWindow(LightroomImportWindow(
                importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [mismatch],
                skipped: [], lastIDLocal: 301
            ))
        }
        #expect(refused?.code == .invalidInput)
        // A preview whose artifact file is not in the package (review F2 rule).
        let missing = LightroomPhotoCommit(
            commandID: CommandID(), lrIDLocal: 302, lrGlobalID: "G-302", placement: base.placement, variantID: VariantID(),
            revisionID: RevisionID(), historyEventID: HistoryEventID(), recipe: base.recipe, recipeHash: base.recipeHash, pick: base.pick,
            rating: base.rating, colorLabel: base.colorLabel, fields: [:], lrKeywordIDs: [], memberships: [], history: [], snapshots: [], retained: [],
            outcome: base.outcome, reportJSON: base.reportJSON,
            media: [LightroomMediaCommit(kind: .lightroomPreview, artifact: LightroomMediaArtifact(hash: try Self.digest("absent"), byteLength: 10,
                                                                                                    formatID: LightroomMediaFormats.previewFormatID, formatVersion: 1),
                                         width: 320, height: 213, longDimension: 320, lrFileUUID: nil)]
        )
        let noFile = await caughtPhotoErrorAsync {
            _ = try await store.commitLightroomWindow(LightroomImportWindow(
                importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [missing],
                skipped: [], lastIDLocal: 302
            ))
        }
        #expect(noFile?.code == .integrityFailure)
        #expect(try await S05.count(store, "lightroom_import_map") == 0, "nothing of either window was written")
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    // MARK: Relink

    @Test("relink: size, hash and a primary location once; the offline row becomes relinked with its record; a replay and a second relink change nothing")
    func relink() async throws {
        let f = try await B.started("s23c-relink", historyMode: .full)
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let photo = try await Self.importOfflineMaster(f)
        let asset = try await B.asset(of: photo.variantID, store)
        let original = try #require(try await store.lightroomOfflineOriginal(asset: asset))
        #expect(original.fileName == "G-201.CR3" && original.width == 6960 && original.liveVariants == 1)
        let roots = try await store.lightroomOfflineRoots()
        #expect(roots.count == 1 && roots[0].offline == 1 && roots[0].lrName == "RootA")
        let root = Self.root()
        #expect(original.captureTime == 1_767_323_045_670 && original.cameraModel == nil, "Lightroom's capture time; no camera recorded offline")
        let window = LightroomRelinkWindow(commandID: CommandID(), root: root, items: [Self.item(
            asset, try Self.file(root, path: "2026/G-201.CR3", hash: try Self.digest("G-201 bytes"), key: "G-201 place")
        )])
        let ack = try await store.commitLightroomRelink(window)
        #expect(ack.results[asset] == .relinked && !ack.replayed && ack.mergedVariants.isEmpty)
        #expect(ack.report.count == 1 && ack.report.first?.decidedBy == .automatic && ack.report.first?.outcome == .relinked)
        let replay = try await store.commitLightroomRelink(window)
        #expect(replay.replayed && replay.sequence == ack.sequence && replay.results[asset] == .relinked)
        #expect(replay.report == ack.report, "the report is re-read from the recorded result")
        let recorded = try #require(try await Self.result(store, kind: "lightroom.relink").first)
        let item = try #require((recorded["items"] as? [[String: Any]])?.first)
        let identity = try #require(item["identity"] as? [String: Any])
        #expect(identity["decidedBy"] as? String == "automatic" && identity["captureTime"] as? String == "match" && identity["camera"] as? String == "notCompared")
        #expect((identity["catalogCapture"] as? NSNumber)?.int64Value == 1_767_323_045_670 && (identity["fileCapture"] as? NSNumber)?.int64Value == Self.sameSecond)
        #expect(item["merge"] is NSNull)
        let row = try await store.pool.read { db -> DetachedRow in
            DetachedRow(try Row.fetchOne(db, sql: """
                SELECT a.byte_length, hex(a.source_hash), o.state, o.relinked_sequence, r.outcome,
                       (SELECT count(*) FROM asset_locations l WHERE l.asset_id = a.asset_id AND l.is_primary = 1) AS locations
                FROM assets a JOIN offline_originals o ON o.asset_id = a.asset_id JOIN lightroom_relinks r ON r.asset_id = a.asset_id WHERE a.asset_id = ?
                """, arguments: [StoredValues.blob(asset)])!)
        }
        #expect((row[0] as Int64) == 4096 && (row[2] as String) == "relinked" && (row[3] as Int64) == ack.sequence.rawValue)
        #expect((row[4] as String) == "relinked" && (row[5] as Int64) == 1)
        // Online now: an ordinary descriptor and Develop record; no more offline presentation.
        let descriptor = try #require(try await store.variantDescriptors(for: [photo.variantID]).first)
        #expect(descriptor.lightroomOffline == nil && descriptor.availability == .available)
        let record = try #require(try await store.developSource(for: photo.variantID))
        #expect(record.lightroomOffline == nil && record.relativePath == "2026/G-201.CR3")
        // A second relink of the same asset is skipped (not offline any more).
        let again = try await store.commitLightroomRelink(LightroomRelinkWindow(commandID: CommandID(), root: root, items: window.items))
        #expect(again.results[asset] == .skipped)
        // The state machine: the offline row cannot be moved by hand.
        let manual = await caughtPhotoErrorAsync {
            try await store.editWrite("move an offline row by hand") { db in
                try db.execute(sql: "UPDATE offline_originals SET state = 'offline', relinked_sequence = NULL")
            }
        }
        #expect(manual != nil)
        #expect(try await store.lightroomOfflineRoots().first?.relinked == 1)
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("merge on relink (ADR-050.3): byte-identical to a catalogued photo, the variants are re-created there with re-encoded recipes; nothing is overwritten")
    func mergeOnRelink() async throws {
        let f = try await B.started("s23c-merge", historyMode: .full)
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let photo = try await Self.importOfflineMaster(f, media: false)
        let offlineAsset = try await B.asset(of: photo.variantID, store)
        // An edit made on the offline photo (on its proxy): no pin; the merge keeps it as the head.
        let edited = try S05.recipe(asset: offlineAsset, hundredths: 55, pinned: false)
        let editBytes = try RecipeEncoder.encode(edited)
        let edit = RevisionCommit(
            commandID: CommandID(), kind: EditCommandKind.exposure, intent: Data(#"{"proxy":true}"#.utf8), variantID: photo.variantID,
            baseRevisionID: photo.revisionID, expectedGeneration: try VariantGeneration(0), newRevisionID: RevisionID(), historyEventID: HistoryEventID(),
            action: .edit, label: "Exposure", recipe: editBytes, recipeHash: try B.digest([UInt8](editBytes)), completesGesture: nil,
            provenance: CommandProvenance(osRawIdentity: "27A1")
        )
        _ = try await store.commitRevision(edit)
        // The original turns out to be byte-identical to the catalog's first S03 photo.
        let existing = f.catalog.photos[0]
        let root = Self.root()
        let window = LightroomRelinkWindow(commandID: CommandID(), root: root, items: [Self.item(
            offlineAsset, try Self.file(root, path: "2026/G-201.CR3", hash: existing.sourceHash, key: "another place", size: existing.locationFacts.byteLength)
        )])
        let ack = try await store.commitLightroomRelink(window)
        #expect(ack.results[offlineAsset] == .merged)
        let new = try #require(ack.mergedVariants[photo.variantID])
        let facts = try await store.pool.read { db -> DetachedRow in
            DetachedRow(try Row.fetchOne(db, sql: """
                SELECT v.asset_id = ?, v.copy_of_variant = ?, v.generation, v.label,
                       (SELECT count(*) FROM removed_variants x JOIN library_ops o ON o.op_id = x.op_id
                        WHERE x.variant_id = ? AND o.kind = 'lightroom.relinkMerge') AS tombstoned,
                       (SELECT count(*) FROM library_undo_entries) AS undo,
                       (SELECT count(*) FROM lightroom_history WHERE variant_id = v.variant_id) AS history,
                       (SELECT count(*) FROM retained_interchange WHERE owner_id = v.variant_id AND role = 'historyStepSettings') AS settings,
                       (SELECT count(*) FROM snapshots WHERE variant_id = v.variant_id) AS snapshots,
                       (SELECT a.byte_length FROM assets a WHERE a.asset_id = ?) AS offline_bytes
                FROM variants v WHERE v.variant_id = ?
                """, arguments: [StoredValues.blob(existing.assetID), StoredValues.blob(existing.variantID), StoredValues.blob(photo.variantID),
                                 StoredValues.blob(offlineAsset), StoredValues.blob(new)])!)
        }
        #expect((facts[0] as Int64) == 1 && (facts[1] as Int64) == 1 && (facts[2] as Int64) == 1 && (facts[3] as String) == "Lightroom")
        #expect((facts[4] as Int64) == 1 && (facts[5] as Int64) == 0, "tombstoned by the merge op, which is not on the undo list")
        #expect((facts[6] as Int64) == 2 && (facts[7] as Int64) == 1 && (facts[8] as Int64) == 1 && (facts[9] as Int64) == 0)
        // The head is the re-encoded edit: same operations, the existing asset as its owner.
        let record = try #require(try await store.developSource(for: new))
        #expect(record.assetID == existing.assetID && record.recipe?.exposure == edited.exposure && record.recipe?.sourceAssetID == existing.assetID)
        // The old variant is untouched (dormant) and the import's map still names it.
        let old = try await store.pool.read { db -> DetachedRow in
            DetachedRow(try Row.fetchOne(db, sql: "SELECT v.head_revision = ?, (SELECT count(*) FROM lightroom_import_map m WHERE m.variant_id = v.variant_id) FROM variants v WHERE v.variant_id = ?",
                                         arguments: [StoredValues.blob(edit.newRevisionID), StoredValues.blob(photo.variantID)])!)
        }
        #expect((old[0] as Int64) == 1 && (old[1] as Int64) == 1)
        let info = try #require(try await store.lightroomVariantInfo(variant: new))
        #expect(info.mergedOnRelink && !info.offline && info.history.count == 2 && info.fullSettingsPositions == [0])
        // Remove Imported Photos removes the re-created variant, not the tombstoned one.
        #expect(try await store.lightroomImportLiveVariants(importID: f.importID) == [new])
        let roots = try await store.lightroomOfflineRoots()
        #expect(roots.first?.merged == 1 && roots.first?.offline == 0)
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("within one window, a second original with the first one's bytes merges into it; a file that is another photo's changed original is skipped")
    func windowOrderAndTakenLocation() async throws {
        let f = try await B.started("s23c-window", historyMode: .full)
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let first = try await Self.importOfflineMaster(f, global: "G-401", lr: 401, media: false)
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let second = try B.masterCommit(f, lr: 402, global: "G-402", hundredths: 0, snapshot: false)
        let third = try B.masterCommit(f, lr: 403, global: "G-403", hundredths: 0, snapshot: false)
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [second, third],
            skipped: [], lastIDLocal: 403
        ))
        let a1 = try await B.asset(of: first.variantID, store)
        let a2 = try await B.asset(of: second.variantID, store)
        let a3 = try await B.asset(of: third.variantID, store)
        let root = Self.root()
        let same = try Self.digest("same bytes")
        // The S03 photo 1's location, but other bytes: that file changed since it was imported.
        let taken = f.catalog.photos[1].locationFacts.locationKey
        // a1's size cannot be read (ticked: confirmed by the user); a2 and a3 are proven by name, size and capture time.
        let items = [
            Self.item(a1, try Self.file(root, path: "a/G-401.CR3", hash: same, key: "place 1"), width: nil, height: nil, confirmed: true),
            Self.item(a2, try Self.file(root, path: "a/G-402.CR3", hash: same, key: "place 2")),
            Self.item(a3, LightroomOnlineOriginal(rootID: root.sourceRootID, relativePath: "a/G-403.CR3", byteLength: 1, modificationNanoseconds: nil,
                                                  volumeUUID: nil, locationKey: taken, sourceHash: try Self.digest("changed"))),
        ]
        let ack = try await store.commitLightroomRelink(LightroomRelinkWindow(commandID: CommandID(), root: root, items: items))
        #expect(ack.results[a1] == .relinked && ack.results[a2] == .merged && ack.results[a3] == .skipped)
        #expect(try await S05.count(store, "lightroom_relinks", where: "confirmed_mismatch = 1") == 1)
        #expect(try await S05.count(store, "source_roots", where: "root_id = x'\(root.sourceRootID.hexBytes)'") == 1)
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("identity is decided again in the transaction: a capture time an hour off is skipped unless ticked; how each binding was decided is recorded")
    func identityDecidedAgain() async throws {
        let f = try await B.started("s23c-identity", historyMode: .full)
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let first = try await Self.importOfflineMaster(f, global: "G-801", lr: 801, media: false)
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let second = try B.masterCommit(f, lr: 802, global: "G-802", hundredths: 0, snapshot: false)
        let third = try B.masterCommit(f, lr: 803, global: "G-803", hundredths: 0, snapshot: false)
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [second, third],
            skipped: [], lastIDLocal: 803
        ))
        let a1 = try await B.asset(of: first.variantID, store)
        let a2 = try await B.asset(of: second.variantID, store)
        let a3 = try await B.asset(of: third.variantID, store)
        let root = Self.root()
        let hourLater = Self.sameSecond + 3_600_000
        // A caller that sends an unproven file without the user's tick: the transaction skips it all the same.
        let unticked = try await store.commitLightroomRelink(LightroomRelinkWindow(commandID: CommandID(), root: root, items: [
            Self.item(a1, try Self.file(root, path: "2026/G-801.CR3", hash: try Self.digest("801"), key: "801"), capture: hourLater),
            Self.item(a2, try Self.file(root, path: "2026/G-802.CR3", hash: try Self.digest("802"), key: "802"), capture: nil),
        ]))
        #expect(unticked.results[a1] == .skipped && unticked.results[a2] == .skipped)
        #expect(unticked.report.map(\.decidedBy) == [.notConfirmed, .notConfirmed])
        #expect(unticked.report.first?.evidence?.wholeHourShift == 1 && unticked.report.last?.evidence?.captureTime == .missingInFile)
        #expect(try await S05.count(store, "lightroom_relinks") == 0)
        #expect(try await S05.count(store, "offline_originals", where: "state = 'offline'") == 3)
        // Ticked: bound and recorded as the user's decision. A proven file sent with a tick stays automatic.
        let ticked = try await store.commitLightroomRelink(LightroomRelinkWindow(commandID: CommandID(), root: root, items: [
            Self.item(a1, try Self.file(root, path: "2026/G-801.CR3", hash: try Self.digest("801"), key: "801"), capture: hourLater, confirmed: true),
            Self.item(a3, try Self.file(root, path: "2026/G-803.CR3", hash: try Self.digest("803"), key: "803"), confirmed: true),
        ]))
        #expect(ticked.results[a1] == .relinked && ticked.results[a3] == .relinked)
        #expect(ticked.report.map(\.decidedBy) == [.user, .automatic])
        let line = try #require(ticked.report.first)
        #expect(LightroomRelinkText.reportLine(line) == "relinked · confirmed by you: capture time differs by exactly 1 hour")
        #expect(try await S05.count(store, "lightroom_relinks", where: "confirmed_mismatch = 1") == 1)
        #expect(try await S05.count(store, "lightroom_relinks", where: "confirmed_mismatch = 1 AND asset_id = x'\(a1.hexBytes)'") == 1)
        let windows = try await Self.result(store, kind: "lightroom.relink")
        let decided = windows.flatMap { ($0["items"] as? [[String: Any]]) ?? [] }.compactMap { ($0["identity"] as? [String: Any])?["decidedBy"] as? String }
        #expect(decided == ["notConfirmed", "notConfirmed", "user", "automatic"])
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("merge on relink keeps the folder stack (right after the old variant) and the Quick Collection; the collapsed history is reported")
    func mergeKeepsStackAndQuickCollection() async throws {
        let f = try await B.started("s23c-merge-keeps", historyMode: .full)
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let first = try await Self.importOfflineMaster(f, global: "G-601", lr: 601, media: false)
        var summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let second = try B.masterCommit(f, lr: 602, global: "G-602", hundredths: 0, snapshot: false)
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [second], skipped: [],
            lastIDLocal: 602
        ))
        summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        summary = try await store.advanceLightroomPhase(B.command(summary), to: .copies)
        summary = try await store.advanceLightroomPhase(B.command(summary), to: .stacks)
        let stack = StackID()
        _ = try await store.commitLightroomStacks(LightroomStackChunk(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(),
            stacks: [LightroomStackCommit(stackID: stack, lrStackID: 700, collapsed: false, memberGlobalIDs: ["G-601", "G-602"])], lastLRStackID: 700
        ))
        summary = try await store.finishLightroomImport(B.command(summary))
        _ = try await S19b.add(store, [first.variantID], to: CollectionID(), quick: true)
        // Two edits on the offline photo (on its proxy): two history steps that the merge collapses into one.
        let offlineAsset = try await B.asset(of: first.variantID, store)
        var base = first.revisionID
        for (generation, hundredths) in [(0, 30), (1, 55)] {
            let recipe = try RecipeEncoder.encode(try S05.recipe(asset: offlineAsset, hundredths: hundredths, pinned: false))
            let edit = RevisionCommit(
                commandID: CommandID(), kind: EditCommandKind.exposure, intent: Data(#"{"proxy":true}"#.utf8), variantID: first.variantID,
                baseRevisionID: base, expectedGeneration: try VariantGeneration(Int64(generation)), newRevisionID: RevisionID(),
                historyEventID: HistoryEventID(), action: .edit, label: "Exposure", recipe: recipe, recipeHash: try B.digest([UInt8](recipe)),
                completesGesture: nil, provenance: CommandProvenance(osRawIdentity: "27A1")
            )
            _ = try await store.commitRevision(edit)
            base = edit.newRevisionID
        }
        let existing = f.catalog.photos[0]
        let root = Self.root()
        let ack = try await store.commitLightroomRelink(LightroomRelinkWindow(commandID: CommandID(), root: root, items: [Self.item(
            offlineAsset, try Self.file(root, path: "2026/G-601.CR3", hash: existing.sourceHash, key: "elsewhere", size: existing.locationFacts.byteLength)
        )]))
        #expect(ack.results[offlineAsset] == .merged)
        let new = try #require(ack.mergedVariants[first.variantID])
        let rows = try await store.pool.read { db -> ([DatabaseValue], Int) in
            (try DatabaseValue.fetchAll(db, sql: "SELECT variant_id FROM stack_members WHERE stack_id = ? ORDER BY position",
                                        arguments: [StoredValues.blob(stack)]),
             try Int.fetchOne(db, sql: """
                SELECT count(*) FROM collection_members m JOIN collections c ON c.collection_id = m.collection_id WHERE c.kind = 'quick' AND m.variant_id = ?
                """, arguments: [StoredValues.blob(new)]) ?? 0)
        }
        #expect(rows.0 == [first.variantID, new, second.variantID].map { StoredValues.blob($0) }, "the old row stays (dormant); the new one follows it")
        #expect(rows.1 == 1, "the Quick Collection membership is kept")
        let variant = try #require(try await Self.result(store, kind: "lightroom.relink.variant").first)
        #expect(variant["stack"] as? String == stack.description && variant["stackPosition"] as? Int == 1 && variant["stackNotKept"] as? Bool == false)
        #expect((variant["collections"] as? Int ?? 0) >= 1)
        let line = try #require(ack.report.first)
        #expect(line.outcome == .merged && line.historySteps == 2 && line.editsKept && line.stackNotKept == 0 && line.decidedBy == .automatic)
        #expect(LightroomRelinkText.reportLine(line).contains("its 2 history steps made before the relink are collapsed into one step"))
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("v14 triggers: no Smart Preview row for an online photo, no relink row for one that is not offline")
    func triggers() async throws {
        let f = try await B.started("s23c-triggers")
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let online = f.catalog.photos[0]
        let hash = try Self.promote([0x49, 0x49, 42, 0, 1, 2], in: f.catalog.paths)
        // Batch B1-I follow-up round 2 (decision 3): each refusal must be the trigger's own. Any error used to
        // pass these assertions (the relink row also breaks its foreign key to offline_originals), so they
        // could not fail with the trigger gone; the SQLite message names the trigger's RAISE text.
        func refusal(_ body: @escaping @Sendable (Database) throws -> Void) async -> String? {
            do {
                try await store.pool.write { db in try body(db) }
                return nil
            } catch let error as DatabaseError {
                return error.message
            } catch {
                return "\(error)"
            }
        }
        let smart = await refusal { db in
            try db.execute(sql: "INSERT INTO artifacts(artifact_hash, byte_length, format_id, format_version, verified_at) VALUES(?, 6, 'lr-smart-preview-dng', 1, 0)",
                           arguments: [StoredValues.blob(hash)])
            try db.execute(sql: """
                INSERT INTO lightroom_smart_previews(asset_id, artifact_hash, width, height, lr_file_uuid, command_id)
                SELECT ?, ?, 1, 1, '5A1E0000-0000-4000-8000-000000002001', command_id FROM commands LIMIT 1
                """, arguments: [StoredValues.blob(online.assetID), StoredValues.blob(hash)])
        }
        #expect(smart == "a Smart Preview is kept only for an offline Lightroom original")
        let relink = await refusal { db in
            try db.execute(sql: """
                INSERT INTO lightroom_relinks(asset_id, command_id, outcome, source_hash, byte_length, location_id, merged_into, confirmed_mismatch)
                SELECT ?, command_id, 'relinked', ?, 1, ?, NULL, 0 FROM commands LIMIT 1
                """, arguments: [StoredValues.blob(online.assetID), StoredValues.blob(online.sourceHash), StoredValues.blob(online.locationID)])
        }
        #expect(relink == "only an offline Lightroom original is relinked")
        #expect(try await S05.count(store, "lightroom_smart_previews") == 0)
        #expect(try await S05.count(store, "lightroom_relinks") == 0)
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }

    @Test("Remove Imported Photos reads only live variants of the import, in Lightroom order")
    func liveVariants() async throws {
        let f = try await B.started("s23c-live", historyMode: .full)
        defer { f.catalog.workspace.remove() }
        let store = f.catalog.store
        let first = try await Self.importOfflineMaster(f, global: "G-501", lr: 501, media: false)
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let second = try B.masterCommit(f, lr: 502, global: "G-502", hundredths: 0, snapshot: false)
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [second],
            skipped: [], lastIDLocal: 502
        ))
        #expect(try await store.lightroomImportLiveVariants(importID: f.importID) == [first.variantID, second.variantID])
        // A photo removed from the catalog meanwhile is not removed twice.
        _ = try await S19b.removeFromCatalog(store, [first.variantID])
        #expect(try await store.lightroomImportLiveVariants(importID: f.importID) == [second.variantID])
        try await S20cVariantStoreTests.expectVerified(f.catalog)
    }
}
