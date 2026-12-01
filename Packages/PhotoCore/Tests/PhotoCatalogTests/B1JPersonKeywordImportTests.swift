import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// Batch B1-J (privacy): person and ordinary keywords are distinct keyword types, as in Lightroom. A Lightroom person
/// keyword whose name an existing ordinary keyword has is never merged into it (Remove person info would then write the
/// person's name): it is imported as its own person keyword "Name (2)", the user's keyword is unchanged, and the import's
/// notes count the case. The reverse, an ordinary Lightroom keyword whose name is a person keyword here, is matched to
/// the person keyword (exports leave it out with the people). The export of the imported photo with Remove person info
/// carries no part of the person's name; the independent verifier (V83, V-L14, V-L20 …) passes.
@Suite("B1-J Lightroom person keywords stay person keywords", .serialized)
struct B1JPersonKeywordImportTests {
    static let person = "Synthetic Person"

    /// The S23b store tests' synthetic start (the same collections and roots), with these keywords.
    static func start(_ catalog: S05.Catalog, keywords: [LightroomKeywordRecord]) async throws -> S23bLightroomImportStoreTests.Fixture {
        let importID = LightroomImportID()
        let jobID = JobID()
        let options = LightroomImportOptions(roots: [LightroomRootPlan(lrRootID: 1, decision: .importOffline)], labelMapping: [],
                                             historyMode: .namesAndDates)
        let intent = LightroomImportIntent(importID: importID, catalogFileName: "Synthetic.lrcat", identity: S23bLightroomImportStoreTests.identity,
                                           databaseVersion: "1504001", cameraRawVersion: "18.0.0",
                                           sourceSHA256: try S23bLightroomImportStoreTests.digest(Array("b1j catalog".utf8)), openMode: .immutable,
                                           options: options)
        let intentBytes = try CanonicalJSON.encode(intent)
        let set = CollectionID(), manual = CollectionID(), smart = CollectionID()
        let converted = Data(#"{"match":"all","rules":[{"field":"rating","op":">=","value":3}],"v":1}"#.utf8)
        let start = LightroomImportStart(
            commandID: CommandID(), jobID: jobID, intent: intent, intentBytes: intentBytes,
            intentHash: try S23bLightroomImportStoreTests.digest([UInt8](intentBytes)),
            stagedSHA256: try S23bLightroomImportStoreTests.digest(Array("b1j catalog".utf8)),
            roots: [LightroomRootRecord(id: 1, name: "RootA", absolutePath: "/Volumes/Old/RootA/", relativePathFromCatalog: nil, folderCount: 1,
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
            ],
            keywords: keywords, notes: []
        )
        _ = try await catalog.store.startLightroomImport(start, stagedFolderName: UUID().uuidString, sourceFolderBookmark: nil)
        return S23bLightroomImportStoreTests.Fixture(catalog: catalog, importID: importID, jobID: jobID, collections: [300: set, 301: manual, 302: smart])
    }

    static func record(_ id: Int64, _ name: String, parent: Int64? = nil, person: Bool) -> LightroomKeywordRecord {
        LightroomKeywordRecord(id: id, parentID: parent, name: name, isPerson: person, includeOnExport: true, exportParents: true, exportSynonyms: true,
                               synonyms: [])
    }

    static func keywordRow(_ store: GRDBCatalogStore, _ condition: String) async throws -> [DetachedRow] {
        try await store.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT keyword_id, name, is_person, parent_id FROM keywords WHERE \(condition)").map { DetachedRow($0) }
        }
    }

    @Test("a Lightroom person keyword named like the user's ordinary keyword becomes its own person keyword \"Name (2)\"; the user's keyword is unchanged; an ordinary Lightroom keyword named like a person keyword is matched to it; notes count both; Remove person info leaves the name out of the export")
    func personKeywordKeptApart() async throws {
        let catalog = try await S05.catalog("b1j-person-keyword", photos: 1)
        defer { catalog.workspace.remove() }
        let store = catalog.store
        // The user's own keywords: an ordinary keyword with the person's name, and a person keyword "Places".
        let ordinary = try await S19c.create(store, Self.person)
        let places = try await S19c.create(store, "Places")
        _ = try await store.commitKeywordDefinition(try await S19c.change(
            store, places, kind: DescriptiveBatchKind.keywordEdit, label: DescriptiveLabels.keywordEdit("Places")
        ) { $0.attributes.isPerson = true })
        let keywordsBefore = try await S05.count(store, "keywords")

        // Lightroom: Places > Japan (ordinary), and the person keyword twice under the same name (one kept-apart keyword).
        let f = try await Self.start(catalog, keywords: [
            Self.record(201, "Places", person: false), Self.record(202, "Japan", parent: 201, person: false),
            Self.record(204, Self.person, person: true), Self.record(205, Self.person, person: true),
        ])
        #expect(try await S05.count(store, "keywords") == keywordsBefore + 2, "Japan and the kept-apart person keyword are created")
        let mine = try #require(try await Self.keywordRow(store, "keyword_id = x'\(ordinary.hexBytes)'").first)
        #expect((mine["name"] as String) == Self.person && (mine["is_person"] as Int64) == 0, "the user's ordinary keyword is unchanged")
        let apart = try #require(try await Self.keywordRow(store, "name = '\(Self.person) (2)' AND parent_id IS NULL").first)
        #expect((apart["is_person"] as Int64) == 1, "a person keyword at the Lightroom keyword's level")
        let apartID: Data = apart["keyword_id"]
        #expect(apartID != Data(ordinary.networkOrderBytes))
        #expect(try await S05.count(store, "keywords", where: "is_person = 1 AND name = 'Places'") == 1, "the person keyword Places is unchanged")

        let map = try await S23bLightroomImportStoreTests.keywordMap(store, f.importID)
        #expect(map[204] == [apartID, Data([1])] && map[205] == [apartID, Data([0])], "both Lightroom person keywords are on the kept-apart one")
        #expect(map[201]?[0] == Data(places.networkOrderBytes) && map[201]?[1] == Data([0]), "the ordinary Places is matched to the person keyword")
        let (result, notes) = try await store.pool.read { db -> (String, String) in
            let row = try #require(try Row.fetchOne(db, sql: "SELECT c.result, l.notes FROM commands c JOIN lightroom_imports l "
                                                    + "ON l.start_command_id = c.command_id WHERE l.import_id = ?", arguments: [StoredValues.blob(f.importID)]))
            let resultBytes: Data = row["result"], noteBytes: Data = row["notes"]
            return (String(decoding: resultBytes, as: UTF8.self), String(decoding: noteBytes, as: UTF8.self))
        }
        #expect(result.contains(#""personKeywords":[204,205]"#), "\(result)")
        #expect(result.contains(#""isPerson":true,"keyword":""#) && result.contains(#""name":"Synthetic Person (2)""#))
        #expect(notes.contains("1 Lightroom person keywords have the name of an existing keyword that is not a person keyword"), "\(notes)")
        #expect(notes.contains("1 Lightroom keywords that are not person keywords were matched to existing person keywords"), "\(notes)")
        #expect(!notes.contains("were matched to existing keywords that are not person keywords"), "the B1-I merge no longer happens")

        // The photo carries Japan and the kept-apart person keyword, never the user's ordinary one.
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        let master = try S23bLightroomImportStoreTests.masterCommit(f, lr: 101, global: "G-101", hundredths: 0, snapshot: false)
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [master], skipped: [],
            lastIDLocal: 101
        ))
        #expect(try await S05.count(store, "variant_keywords", where: "variant_id = x'\(master.variantID.hexBytes)' AND keyword_id = x'\(ordinary.hexBytes)'") == 0)
        #expect(try await S05.count(store, "variant_keywords", where: "variant_id = x'\(master.variantID.hexBytes)'") == 2)

        // Export: what the photo's frozen revision writes with and without Remove person info.
        let frozen = try #require(try await store.frozenDescriptives([FrozenRevisionKey(revisionID: master.revisionID, variantID: master.variantID)]).first)
        let keywords = ExportMetadataSettings.defaults(for: .allSupported).with(keywords: true)
        #expect(keywords.removePersonInfo, "on by default where keywords are written")
        let removed = frozen.exportDescriptive.keywords(for: keywords)
        for text in removed.flat + removed.hierarchical + removed.computedFlat + removed.computedHierarchical {
            #expect(!text.localizedCaseInsensitiveContains(Self.person), "the person's name is written: \(text)")
            #expect(!text.localizedCaseInsensitiveContains("Places"), "a person keyword (Places) is written: \(text)")
        }
        #expect(removed.flat == ["Japan"] && removed.hierarchical == ["Japan"] && removed.personKeywordsLeftOut == 2)
        let kept = frozen.exportDescriptive.keywords(for: keywords.with(removePersonInfo: false))
        #expect(Set(kept.flat) == ["Japan", "Places", "\(Self.person) (2)"] && kept.personKeywordsLeftOut == 0)
        try await S20cVariantStoreTests.expectVerified(catalog)
    }

    @Test("without a name clash a Lightroom person keyword is created under its own name as a person keyword, listed in the start's personKeywords, with no note")
    func noClash() async throws {
        let catalog = try await S05.catalog("b1j-person-keyword-plain", photos: 1)
        defer { catalog.workspace.remove() }
        let f = try await Self.start(catalog, keywords: [Self.record(201, "Places", person: false), Self.record(204, Self.person, person: true)])
        let result = try await catalog.store.pool.read { db -> String in
            String(decoding: try Data.fetchOne(db, sql: "SELECT c.result FROM commands c JOIN lightroom_imports l ON l.start_command_id = c.command_id "
                                                     + "WHERE l.import_id = ?", arguments: [StoredValues.blob(f.importID)])!, as: UTF8.self)
        }
        #expect(result.contains(#""personKeywords":[204]"#), "\(result)")
        #expect(try await S05.count(catalog.store, "keywords", where: "name = '\(Self.person)' AND is_person = 1") == 1)
        #expect(try await S05.count(catalog.store, "keywords", where: "name LIKE '% (2)'") == 0)
        let notes = try await catalog.store.pool.read { db in
            String(decoding: try Data.fetchOne(db, sql: "SELECT notes FROM lightroom_imports WHERE import_id = ?", arguments: [StoredValues.blob(f.importID)])!,
                   as: UTF8.self)
        }
        #expect(!notes.contains("person keyword"), "\(notes)")
        try await S20cVariantStoreTests.expectVerified(catalog)
    }
}
