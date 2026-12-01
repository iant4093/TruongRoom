import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S19c reads and migration v9 (dispatched as v10; S19 brief sections 2.1, 2.4, 3.2 and 6.1): the panel summary
/// (mixed values, the file's values as fallback), keywords a file declares at import, the Keyword
/// List counts, autocomplete through the lookup index, keyword rules and the title, caption and
/// keywords text scopes in the Library query with their plans, and the v7 → v9 migration
/// (golden schema, populated fixture, injected failure, the verified-backup path).
@Suite("S19c queries and migration v9", .serialized)
struct S19cQueryAndMigrationTests {
    static func plan(_ store: GRDBCatalogStore, _ sql: String, _ arguments: StatementArguments = StatementArguments()) async throws -> String {
        try await store.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments).map { row -> String in row["detail"] }.joined(separator: " | ")
        }
    }

    // MARK: Summary and the file's values

    @Test("The panel summary: one value, mixed values, the file's value as fallback (\"from file\"), an explicit value over it")
    func summaryAndFileFallback() async throws {
        let c = try await S19c.catalog("s19c-summary", embedded: [
            EmbeddedDescriptive(fields: [.title: "Golden hour", .creator: "A. Photographer", .copyright: "© A. Photographer"]),
            EmbeddedDescriptive(fields: [.creator: "A. Photographer"]),
            nil,
        ])
        defer { c.workspace.remove() }
        let (a, b, plain) = (c.variants[0], c.variants[1], c.variants[2])
        // The stored asset metadata: version 2 only where the file declares something.
        let versions = try await c.store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT metadata FROM assets ORDER BY capture_time").map { row -> Int in
                let object = try JSONSerialization.jsonObject(with: row["metadata"] as Data) as? [String: Any]
                return object?["v"] as? Int ?? 0
            }
        }
        #expect(versions == [2, 2, 1])

        var summary = try await c.store.descriptiveSummary(for: [a])
        #expect(summary.photoCount == 1)
        #expect(summary.state(.title) == .same(DescriptiveValue(text: "Golden hour", source: .file)))
        #expect(summary.state(.caption) == .same(DescriptiveValue(text: "", source: .unset)))
        summary = try await c.store.descriptiveSummary(for: [a, b])
        #expect(summary.state(.creator) == .same(DescriptiveValue(text: "A. Photographer", source: .file)), "the same file value on both")
        #expect(summary.state(.title) == .mixed && summary.state(.copyright) == .mixed)
        summary = try await c.store.descriptiveSummary(for: c.variants)
        #expect(summary.photoCount == 3 && summary.state(.creator) == .mixed)

        // A caption on all three; an explicit title on photo A hides the file's.
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.caption: "Series"]), c.variants, step: "Caption")
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.title: "My title"]), [a], step: "Title")
        summary = try await c.store.descriptiveSummary(for: c.variants)
        #expect(summary.state(.caption) == .same(DescriptiveValue(text: "Series", source: .catalog)))
        summary = try await c.store.descriptiveSummary(for: [a])
        #expect(summary.state(.title) == .same(DescriptiveValue(text: "My title", source: .catalog)))
        // Setting B's creator to the same text as A's file value: shown as one value, without "from file".
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.creator: "A. Photographer"]), [b], step: "Creator")
        summary = try await c.store.descriptiveSummary(for: [a, b])
        #expect(summary.state(.creator) == .same(DescriptiveValue(text: "A. Photographer", source: .catalog)))
        // Clear on A: back to the file's title.
        _ = try await S19c.commit(c.store, try DescriptivePatch(clear: [.title]), [a], step: "Title from File")
        #expect(try await c.store.descriptiveSummary(for: [a]).state(.title) == .same(DescriptiveValue(text: "Golden hour", source: .file)))
        #expect(try await c.store.descriptiveSummary(for: []).photoCount == 0)
        _ = plain
        try await S19c.expectVerified(c)
    }

    @Test("Keywords a file declares become root keywords of the import baseline (by lookup key, shared between photos); the mirror holds them")
    func importBaselineKeywords() async throws {
        let c = try await S19c.catalog("s19c-import-keywords", embedded: [
            EmbeddedDescriptive(fields: [.caption: "From the card"], keywords: ["Travel", "travel", "Kyōto", "  "]),
            EmbeddedDescriptive(keywords: ["TRAVEL", "Family"]),
            nil,
        ])
        defer { c.workspace.remove() }
        let tree = try await S19c.tree(c.store)
        #expect(tree.rows.map(\.entry.keyword.name).sorted() == ["Family", "Kyōto", "Travel"], "one keyword per lookup key, first spelling kept")
        let travel = try #require(tree.child(of: nil, named: "travel")).id
        let first = try #require(try await S19c.heads(c.store, [c.variants[0]])[c.variants[0]])
        #expect(first.generation == .initial && first.set.fields.isEmpty, "a baseline carries keywords only; the caption stays the file's")
        #expect(first.set.keywords.count == 2 && first.set.keywords.contains(travel))
        #expect(try await S19c.mirror(c.store, c.variants[0]) == Set(first.set.keywords))
        #expect(try await S19c.mirror(c.store, c.variants[1]).contains(travel), "the second photo reuses the keyword")
        #expect(try await S19c.set(c.store, c.variants[2]).isEmpty)
        #expect(tree.entry(travel)?.directCount == 2)
        #expect(try await c.store.descriptiveSummary(for: [c.variants[0]]).state(.caption) == .same(DescriptiveValue(text: "From the card", source: .file)))
        // An undoable removal later is an ordinary descriptive step on top of the baseline.
        _ = try await S19c.commit(c.store, try DescriptivePatch(removeKeywords: [travel]), [c.variants[0]], step: "Remove Keyword Travel")
        #expect(try await S19c.tree(c.store).entry(travel)?.directCount == 1)
        try await S19c.expectVerified(c)
    }

    // MARK: Keyword List, autocomplete and rules

    @Test("Autocomplete reads the lookup index by prefix (NFC, case folded); tombstones never appear")
    func suggestions() async throws {
        let c = try await S05.catalog("s19c-suggest", photos: 1)
        defer { c.workspace.remove() }
        let places = try await S19c.create(c.store, "Places")
        _ = try await S19c.create(c.store, "Kyōto", parent: places)
        _ = try await S19c.create(c.store, "KYOTO Station")
        _ = try await S19c.create(c.store, "Kyushu")
        let gone = try await S19c.create(c.store, "Kyrgyzstan")
        _ = try await S19c.commit(c.store, try await S19c.deleteChunks(c.store, gone))
        #expect(try await c.store.keywordSuggestions(prefix: "ky", limit: 8).map(\.name) == ["KYOTO Station", "Kyushu", "Kyōto"])
        #expect(try await c.store.keywordSuggestions(prefix: "KYO\u{304}", limit: 8).map(\.name) == ["Kyōto"], "a decomposed prefix is normalized")
        #expect(try await c.store.keywordSuggestions(prefix: "ky", limit: 1).count == 1)
        #expect(try await c.store.keywordSuggestions(prefix: "  ", limit: 8).isEmpty)
        #expect(try await c.store.keywordSuggestions(prefix: "zz", limit: 8).isEmpty)
        let plan = try await Self.plan(c.store, DescriptiveQueries.suggestionsSQL, ["ky", "ky\u{10FFFF}", 8])
        #expect(plan.contains("SEARCH keywords USING INDEX keywords_lookup (lookup>? AND lookup<?)"), "autocomplete plan: \(plan)")
        try await S19c.expectVerified(c)
    }

    @Test("Keyword rules in the Library query: anyOf (with descendants), allOf, noneOf, empty; tombstones match nothing; the mirror lookup is a key search (Q4)")
    func keywordRules() async throws {
        let c = try await S05.catalog("s19c-rules", photos: 5)
        defer { c.workspace.remove() }
        let places = try await S19c.create(c.store, "Places")
        let japan = try await S19c.create(c.store, "Japan", parent: places)
        let kyoto = try await S19c.create(c.store, "Kyoto", parent: japan)
        let travel = try await S19c.create(c.store, "Travel")
        let dead = try await S19c.create(c.store, "Dead")
        // Photo 0: Kyoto; 1: Travel; 2: Kyoto, Travel and Dead; 3: Dead only; 4: nothing.
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [kyoto]), [c.variants[0], c.variants[2]])
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [travel]), [c.variants[1], c.variants[2]])
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [dead]), [c.variants[2], c.variants[3]])
        _ = try await S19c.commit(c.store, try await S19c.deleteChunks(c.store, dead))
        // Develop ⌘Z on photo 3 puts the tombstone back on its head; it must still match nothing.
        let head = try #require(try await S05a.heads(c.store, [c.variants[3]])[c.variants[3]])
        let parent = try #require(try await c.store.revisionRecord(head.head)?.parentRevisionID)
        _ = try await c.store.moveHead(try S05.move(c, photo: 3, .undo, from: head.head, to: parent, generation: head.generation.rawValue))

        func matching(_ condition: LibraryKeywordCondition) async throws -> Set<VariantID> {
            Set(try await c.store.variantIDs(matching: LibraryQueryRequest(rule: LibraryRule(match: .all, rules: [.condition(.keyword(condition))]))).variantIDs)
        }
        let v = c.variants
        #expect(try await matching(.anyOf([places])) == [v[0], v[2]], "a parent has its descendants' photos")
        #expect(try await matching(.anyOf([japan, travel])) == [v[0], v[1], v[2]])
        #expect(try await matching(.allOf([japan, travel])) == [v[2]])
        #expect(try await matching(.noneOf([places])) == [v[1], v[3], v[4]])
        #expect(try await matching(.anyOf([dead])).isEmpty, "a tombstoned keyword is had by no photo")
        #expect(try await matching(.empty(true)) == [v[3], v[4]], "only a tombstone on the head counts as no keyword")
        #expect(try await matching(.empty(false)) == [v[0], v[1], v[2]])
        let combined = LibraryRule(match: .all, rules: [.condition(.keyword(.anyOf([travel]))), .condition(.rating(.atMost, try Rating(5)))])
        let result = try await c.store.variantIDs(matching: LibraryQueryRequest(rule: combined))
        #expect(Set(result.variantIDs) == [v[1], v[2]] && result.totalCount == 5)
        #expect(combined.dependsOnHeadState)

        // The codec round trip and the plan.
        let codec = StrictLibraryRuleCodec()
        let rule = LibraryRule(match: .any, rules: [.condition(.keyword(.allOf([kyoto, travel]))), .condition(.keyword(.empty(true)))])
        #expect(try codec.decode(try codec.encode(rule), context: .read) == rule)
        let alias = Data(#"{"match":"all","rules":[{"field":"keyword","op":"notEmpty","value":true}],"v":1}"#.utf8)
        #expect(try codec.decode(alias, context: .read) == LibraryRule(match: .all, rules: [.condition(.keyword(.empty(false)))]))
        let request = LibraryQueryRequest(rule: LibraryRule(match: .all, rules: [.condition(.keyword(.anyOf([places])))]))
        let query = try LibraryRuleCompiler.compile(request, schema: LibraryQuerySchema(hasKeywords: true))
        #expect(query.arguments == [.blob(Data(places.networkOrderBytes))], "the ID is a bound 16-byte value, never text in the statement")
        let plan = try await Self.plan(c.store, query.sql, GRDBCatalogStore.statementArguments(query.arguments))
        #expect(plan.contains("SEARCH vk USING PRIMARY KEY (variant_id=? AND keyword_id=?)") && plan.contains("keywords_parent"), "Q4 plan: \(plan)")
        #expect(plan.contains("assets_capture") && !plan.contains("TEMP B-TREE FOR ORDER BY"), "the default order keeps its index: \(plan)")
        // A catalog without the keyword tables: no photo has a keyword.
        let none = try LibraryRuleCompiler.compile(request, schema: LibraryQuerySchema())
        #expect(none.arguments.isEmpty && none.sql.contains("WHERE (ifnull(0, 0))"))
        try await S19c.expectVerified(c)
    }

    @Test("Text over title, caption and keywords: the catalog's value else the file's (an explicitly empty value hides it), keyword names with their descendants' photos, never a tombstone; bound text only")
    func textScopes() async throws {
        let c = try await S19c.catalog("s19c-text", embedded: [
            nil,
            EmbeddedDescriptive(fields: [.title: "File Title"]),
            EmbeddedDescriptive(fields: [.caption: "Harbor at dusk"]),
            nil,
        ])
        defer { c.workspace.remove() }
        let v = c.variants
        let places = try await S19c.create(c.store, "Places")
        let kyoto = try await S19c.create(c.store, "Kyoto", parent: try await S19c.create(c.store, "Japan", parent: places))
        let travel = try await S19c.create(c.store, "Travel")
        let dead = try await S19c.create(c.store, "Dead")
        // Photo 0: a catalog title and Kyoto; 1: the file's title and Travel; 2: the file's caption hidden by an
        // explicitly empty one, Kyoto, Travel and a keyword deleted later; 3: nothing.
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.title: "Kyoto trip"], addKeywords: [kyoto]), [v[0]])
        _ = try await S19c.commit(c.store, try DescriptivePatch(addKeywords: [travel]), [v[1]])
        _ = try await S19c.commit(c.store, try DescriptivePatch(set: [.caption: ""], addKeywords: [kyoto, travel, dead]), [v[2]])
        _ = try await S19c.commit(c.store, try await S19c.deleteChunks(c.store, dead))

        func matching(_ match: LibraryTextMatch, _ text: String, _ scope: Set<LibraryTextScope>) async throws -> Set<VariantID> {
            let rule = LibraryRule(match: .all, rules: [.condition(.text(match, text, scope: scope))])
            return Set(try await c.store.variantIDs(matching: LibraryQueryRequest(rule: rule)).variantIDs)
        }
        #expect(try await matching(.contains, "KYOTO", [.title]) == [v[0]])
        #expect(try await matching(.startsWith, "file", [.title]) == [v[1]], "the file's title when the catalog sets none")
        #expect(try await matching(.contains, "harbor", [.caption]).isEmpty, "an explicitly empty caption hides the file's")
        #expect(try await matching(.contains, "apa", [.keywords]) == [v[0], v[2]], "a parent's name matches its descendants' photos")
        #expect(try await matching(.startsWith, "tra", [.keywords]) == [v[1], v[2]])
        #expect(try await matching(.contains, "dead", [.keywords]).isEmpty, "a tombstoned keyword matches nothing")
        #expect(try await matching(.contains, "kyoto", Set(LibraryTextScope.allCases)) == [v[0], v[2]], "the filter bar's scopes")
        #expect(LibraryRule(match: .all, rules: [.condition(.text(.contains, "kyoto", scope: [.keywords]))]).dependsOnHeadState)
        #expect(!LibraryRule(match: .all, rules: [.condition(.text(.contains, "kyoto", scope: [.filename]))]).dependsOnHeadState)
        // A rename changes what the keyword text matches without a head move.
        let renamed = try await S19c.change(c.store, travel, kind: DescriptiveBatchKind.keywordRename, label: "Rename Keyword Travel to Trips") {
            $0.attributes.name = "Trips"
        }
        _ = try await c.store.commitKeywordDefinition(renamed)
        #expect(try await matching(.startsWith, "tra", [.keywords]).isEmpty)
        #expect(try await matching(.contains, "trips", [.keywords]) == [v[1], v[2]])
        // The text is only ever a bound argument. Without the S19c tables a title is the file's and no photo has a keyword.
        let hostile = "x' OR 1 --"
        let request = LibraryQueryRequest(rule: LibraryRule(match: .all, rules: [.condition(.text(.contains, hostile, scope: [.title, .keywords]))]))
        let query = try LibraryRuleCompiler.compile(request, schema: LibraryQuerySchema(hasKeywords: true))
        // Batch B1-E (S19a x S19c): a text field is matched in both canonical forms (S19a: NFC and NFD, one argument each;
        // equal here), the keyword names once; the text is never in the statement.
        #expect(query.arguments == [.text(hostile), .text(hostile), .text(hostile)] && !query.sql.contains(hostile))
        let older = try LibraryRuleCompiler.compile(request, schema: LibraryQuerySchema())
        #expect(older.arguments == [.text(hostile), .text(hostile)] && !older.sql.contains("descriptive_sets") && !older.sql.contains("variant_keywords"))
        #expect(try await matching(.contains, hostile, [.title, .keywords]).isEmpty)
        try await S19c.expectVerified(c)
    }

    // MARK: Migration v9

    @Test("A v7 catalog is refused writable (migrationRequiresBackup) with its bytes unchanged; read-only shows it without keywords or descriptive metadata")
    func v7RefusedWritable() async throws {
        let workspace = try TestWorkspace("s19c-v7-gate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("V7 Populated")
        try loadFixture("v7-populated.sql", into: paths)
        let before = try databaseHashes(paths)
        let factory = GRDBCatalogStoreFactory()
        let error = await caughtPhotoErrorAsync { _ = try await factory.openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(error?.code == .unsupportedOperation && error?.detail == .migrationRequiresBackup)
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"], "refused catalog bytes unchanged")

        let store = try #require(try await factory.openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil) as? GRDBCatalogStore)
        #expect(store.summary.schemaVersion.rawValue == 7)
        #expect(store.librarySupport == .supported && store.batchStore != nil && store.descriptiveStore == nil, "no v9 tables: no keywords or metadata panel")
        let ids = try await store.variantIDsInDisplayOrder()
        #expect(ids.count == 3)
        let keywordListIsEmpty = try await store.keywordList().isEmpty
        let summarizedPhotos = try await store.descriptiveSummary(for: ids).photoCount
        #expect(keywordListIsEmpty && summarizedPhotos == 0)
        // A keyword rule on a catalog without keywords matches nothing (and reads no missing table).
        let rule = LibraryRule(match: .all, rules: [.condition(.keyword(.empty(false)))])
        #expect(try await store.variantIDs(matching: LibraryQueryRequest(rule: rule)).variantIDs.isEmpty)
        try await store.close()
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"])
    }

    @Test("The migrator runs v7 → v9 on a copy: rows intact, every revision's set NULL, an empty mirror, the current golden schema; the verifier passes; it then takes keywords")
    func migrateCopy() async throws {
        let workspace = try TestWorkspace("s19c-v7-migrate")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("Copy")
        try loadFixture("v7-populated.sql", into: paths)
        let tables = ["assets", "variants", "revisions", "history_events", "commands", "import_items", "asset_locations", "redo_entries",
                      "snapshots", "batches", "batch_items", "library_undo_entries", "jobs", "backup_manifests"]
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        let rowsBefore = try await queue.read { db in try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 } }
        let revisionsBefore = try await queue.read { db in
            try Row.fetchAll(db, sql: "SELECT revision_id, recipe_hash, pick, rating, color_label FROM revisions ORDER BY revision_id")
                .map { Array($0.databaseValues) }
        }
        try CatalogSchema.production.makeMigrator(bootstrap: nil).migrate(queue)
        let after = try await queue.read { db -> ([Int], [[DatabaseValue]], Int, Int, [String], String, [Int64], Int) in
            let rows = try tables.map { try Int.fetchOne(db, sql: "SELECT count(*) FROM \($0)") ?? -1 }
            let revisions = try Row.fetchAll(db, sql: "SELECT revision_id, recipe_hash, pick, rating, color_label FROM revisions ORDER BY revision_id")
                .map { Array($0.databaseValues) }
            let withSet = try Int.fetchOne(db, sql: "SELECT count(*) FROM revisions WHERE descriptive_hash IS NOT NULL") ?? -1
            let newRows = try Int.fetchOne(db, sql: """
                SELECT (SELECT count(*) FROM keywords) + (SELECT count(*) FROM descriptive_sets) + (SELECT count(*) FROM variant_keywords)
                     + (SELECT count(*) FROM metadata_templates) + (SELECT count(*) FROM definition_ops)
                """) ?? -1
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let versions = try Row.fetchOne(db, sql: "SELECT schema_version, min_reader, min_writer FROM catalog_info").map {
                [$0[0] as Int64, $0[1] as Int64, $0[2] as Int64]
            } ?? []
            return (rows, revisions, withSet, newRows, applied, try SchemaSnapshot.render(db), versions,
                    try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count)
        }
        try queue.close()
        #expect(after.0 == rowsBefore, "every v7 row is intact")
        #expect(after.1 == revisionsBefore, "recipe hashes, flags, ratings and labels unchanged")
        #expect(after.2 == 0 && after.3 == 0, "every existing revision has the empty set; the new tables are empty")
        #expect(after.4 == CurrentSchema.identifiers && after.6 == CurrentSchema.versionRecord)
        let golden = try String(contentsOf: fixturesFolder.appending(path: CurrentSchema.goldenName), encoding: .utf8)
        #expect(after.5 == golden, "the migrated schema equals the current golden schema")
        #expect(after.7 == 0)
        try S05bCatalogTests.manifest(paths)
        let verification = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        // The synthetic backup row of the populated fixtures fails V52 by construction (since S05b).
        #expect(Set(verification.failed).subtracting(["V52-backup-rows"]).isEmpty, "verifier: \(verification.failed) \(verification.output.prefix(800))")

        // The migrated copy opens writable and takes a keyword and a caption on the rated photo.
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
        #expect(store.descriptiveStore != nil)
        let rated = try VariantID(string: "50000000-0000-4000-8000-000000000003")
        let draft = KeywordDraft(parentID: nil, name: "Migrated")
        let ack = try await store.commitDescriptiveChunk(try await S19c.setChunk(
            store, try DescriptivePatch(set: [.caption: "After the upgrade"], addKeywords: [draft.id]), [rated], create: [draft]
        ))
        #expect(ack.result.items.first?.status == .applied)
        #expect(try await S19c.heads(store, [rated])[rated]?.metadata.rating.stars == 3, "the fixture's rating was copied")
        try await store.close()
        let again = try S05.verify(paths, extra: CurrentSchema.verifierArguments)
        #expect(Set(again.failed).subtracting(["V52-backup-rows"]).isEmpty, "verifier after a descriptive step: \(again.failed) \(again.output.prefix(800))")
    }

    @Test("A v9 step that fails leaves the catalog at v8 (S19b's step committed), with no S19c tables and no descriptive_hash column")
    func failedMigrationLeavesV7() async throws {
        let workspace = try TestWorkspace("s19c-v7-fail")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("Fail")
        try loadFixture("v7-populated.sql", into: paths)
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        struct InjectedFailure: Error {}
        let failing = CatalogSchema(migrations: [
            CatalogSchema.v1Migration(), CatalogSchema.v2Migration(), CatalogSchema.v3Migration(), CatalogSchema.v4Migration(),
            CatalogSchema.v5Migration(), CatalogSchema.v6Migration(), CatalogSchema.v7Migration(), CatalogSchema.v8Migration(),
            CatalogSchema.v9Migration(failureInjection: { _ in throw InjectedFailure() }),
        ])
        #expect(throws: (any Error).self) { try failing.makeMigrator(bootstrap: nil).migrate(queue) }
        let state = try await queue.read { db -> (Int64, [String], Int, [String]) in
            let schema = try Int64.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
            let newTables = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM sqlite_master WHERE name IN ('keywords', 'descriptive_sets', 'variant_keywords', 'metadata_templates', 'definition_ops')"
            ) ?? -1
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(revisions)").map { $0["name"] as String }
            return (schema, applied, newTables, columns)
        }
        try queue.close()
        // Rehearsal: each migration is its own transaction, so S19b's v8 (before S19c's v9) stays applied.
        #expect(state.0 == 8 && state.1 == ["v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8"] && state.2 == 0)
        #expect(!state.3.contains("descriptive_hash"), "ALTER TABLE rolled back")
    }

    @Test("The verified-backup migration of v7-populated reaches the current schema; a version record that disagrees with the applied migrations is an integrity failure")
    func maintenanceMigrateV7() async throws {
        let workspace = try TestWorkspace("s19c-v7-maintenance")
        defer { workspace.remove() }
        let (paths, lease) = try workspace.makePackage("V7 Populated")
        try loadFixture("v7-populated.sql", into: paths)
        try S05bCatalogTests.manifest(paths)
        let maintenance = GRDBCatalogMaintenance()
        let facts = try await maintenance.inspect(paths)
        #expect(facts.state == .pendingMigration && facts.schemaVersion == 7 && facts.currentVersion == Int64(CurrentSchema.version))
        let backupID = BackupID()
        let record = PreMigrationRecord(
            backupID: backupID, setName: BackupSetName(createdAt: Date(), backupID: backupID), destinationDisplay: "Backup Disk",
            sourceSequence: 13, sourceSchemaVersion: 7,  // rehearsal: S19b's v7 fixture ends at sequence 13
            databaseBytes: 4096, databaseSHA256: try S05bCatalogTests.digest(1),
            manifestSHA256: try S05bCatalogTests.digest(2), artifactCount: 0, artifactBytes: 0,
            startedAt: Date(timeIntervalSince1970: 1_759_300_000), finishedAt: Date(timeIntervalSince1970: 1_759_300_010)
        )
        let result = try await maintenance.migrate(paths, lease: lease, backup: record)
        #expect(result.fromVersion == 7 && result.toVersion == Int64(CurrentSchema.version))
        let store = try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease)
        #expect(store.summary.schemaVersion.rawValue == CurrentSchema.version && store.descriptiveStore != nil)
        try await store.close()

        // Rehearsal: versions are contiguous now (8 is S19b's). A record of schema 8 with v9 applied disagrees
        // with its applied migrations: damaged, never "pending".
        let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
        try await queue.write { db in try db.execute(sql: "UPDATE catalog_info SET schema_version = 8, min_writer = 8") }
        try queue.close()
        let damaged = await caughtPhotoErrorAsync { _ = try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) }
        #expect(damaged?.code == .integrityFailure)
    }
}
