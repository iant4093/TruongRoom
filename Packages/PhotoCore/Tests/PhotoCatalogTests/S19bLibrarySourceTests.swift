import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S19b sources (S19 brief sections 3.2 Q5/Q6 and 4; acceptance B2, B7): a collection, a smart
/// collection, the quick collection, the previous import and a folder as the grid's source, each
/// compared with a reference list built in the test (membership, job and path facts the test
/// itself wrote) and S19a's reference evaluator for the filter and the sort. Sources become SQL
/// only as whitelisted fragments with bound arguments; plans use the v8 indexes.
@Suite("S19b Library sources: collections, smart collections, folders, previous import", .serialized)
struct S19bLibrarySourceTests {
    static let sourceWords: Set<String> = [
        "collection_members", "m", "m.collection_id", "m.variant_id", "l.root_id", "removed_variants", "x", "x.variant_id", "EXISTS",
        "import_items", "i", "i.asset_id", "i.job_id", "i.state", "count",
        // Batch B1-H: a job's photos exclude the companions it attached (S19d).
        "i.outcome_detail",
    ]
    static let sourceLiterals: Set<String> = ["imported", "attachedSidecar"]

    /// The S19a whitelist plus the S19b source fragments' identifiers.
    static func expectWhitelisted(_ query: CompiledLibraryQuery, _ comment: Comment) throws {
        let parts = try S19aRuleCompilerTests.tokens(query.sql)
        for literal in parts.literals {
            #expect(S19aRuleCompilerTests.allowedLiterals.contains(literal) || sourceLiterals.contains(literal), "literal '\(literal)': \(comment)")
        }
        for word in parts.words {
            #expect(S19aRuleCompilerTests.allowedWords.contains(word) || sourceWords.contains(word), "word \(word): \(comment)")
        }
        #expect(parts.rest.allSatisfy { " ?(),=<>+*'0123456789".contains($0) }, "leftover: \(parts.rest): \(comment)")
        #expect(query.sql.filter { $0 == "?" }.count == query.arguments.count, "one placeholder per argument: \(comment)")
        #expect(!query.sql.contains(";") && !query.sql.contains("--") && !query.sql.contains("/*"), "\(comment)")
    }

    // MARK: Compiler

    @Test("Sources compile to whitelisted fragments; every ID, path bound and position is a bound argument, in textual order")
    func compiledSources() throws {
        let schema = LibraryQuerySchema(hasTombstones: true)
        let collection = CollectionID()
        let root = SourceRootID()
        let job = JobID()
        let rule = S19b.rule(.rating(.atLeast, try Rating(3)), .text(.contains, "img", scope: [.filename]))
        let ruleOnly = try LibraryRuleCompiler.compile(LibraryQueryRequest(rule: rule), schema: LibraryQuerySchema())
        let hostile = "a'b\" OR 1=1 --"
        let sources: [(ResolvedLibrarySource, [LibrarySQLArgument])] = [
            (.all, []),
            (.nothing, []),
            (.members(collection), [.blob(Data(collection.networkOrderBytes))]),
            (.smart(S19b.rule(.pick(.picked))), [.integer(1)]),
            (.folder(root: root, path: "", includeSubfolders: true), [.blob(Data(root.networkOrderBytes))]),
            (.folder(root: root, path: "", includeSubfolders: false), [.blob(Data(root.networkOrderBytes)), .integer(1)]),
            (.folder(root: root, path: "trip/day1", includeSubfolders: true),
             [.blob(Data(root.networkOrderBytes)), .text("trip/day1/"), .text("trip/day10")]),
            // The direct-child position counts characters as SQLite's substr does: "é/x" is 3.
            (.folder(root: root, path: "é/x", includeSubfolders: false),
             [.blob(Data(root.networkOrderBytes)), .text("é/x/"), .text("é/x0"), .integer(5)]),
            (.folder(root: root, path: hostile, includeSubfolders: false),
             [.blob(Data(root.networkOrderBytes)), .text(hostile + "/"), .text(hostile + "0"), .integer(Int64(hostile.unicodeScalars.count + 2))]),
            (.importJob(job), [.blob(Data(job.networkOrderBytes))]),
            // A collection set: its collections' IDs, then each smart rule's arguments, in that order.
            (.union(members: [collection, CollectionID(uuid: UUID(uuid: (1, 2, 3, 4, 5, 6, 0x40, 8, 0x80, 10, 11, 12, 13, 14, 15, 16)))],
                    smart: [S19b.rule(.pick(.picked)), S19b.rule(.rating(.atLeast, try Rating(4)))]),
             [.blob(Data(collection.networkOrderBytes)), .blob(Data([1, 2, 3, 4, 5, 6, 0x40, 8, 0x80, 10, 11, 12, 13, 14, 15, 16])), .integer(1), .integer(4)]),
            (.union(members: [], smart: []), []),
        ]
        for (source, expected) in sources {
            for sort in [LibrarySort.standard, LibrarySort(key: .fileName, ascending: false), LibrarySort(key: .rating)] {
                let plain = try LibraryRuleCompiler.compile(LibraryQueryRequest(sort: sort), source: source, schema: schema)
                #expect(plain.arguments == expected, "\(source)")
                try Self.expectWhitelisted(plain, "\(source) \(sort)")
                #expect(plain.sql.contains(LibraryRuleCompiler.notRemoved), "tombstones are excluded from every source: \(source)")
                #expect(!plain.sql.contains("1=1") && !plain.sql.contains("trip") && !plain.sql.contains("é"), "no path text in SQL: \(plain.sql)")
                // The filter rule is ANDed after the source: its arguments follow the source's.
                let filtered = try LibraryRuleCompiler.compile(LibraryQueryRequest(rule: rule, sort: sort), source: source, schema: schema)
                #expect(Array(filtered.arguments.prefix(expected.count)) == expected)
                #expect(Array(filtered.arguments.dropFirst(expected.count)) == ruleOnly.arguments, "\(source)")
                try Self.expectWhitelisted(filtered, "\(source) filtered \(sort)")
            }
            let total = try LibraryRuleCompiler.compileTotal(source, schema: schema)
            #expect(total.arguments == expected && total.sql.hasPrefix("SELECT count(*)") && !total.sql.contains("ORDER BY"), "\(source)")
            try Self.expectWhitelisted(total, "\(source) total")
        }
        // The default request on a schema 8 catalog is the S03 order query plus the tombstone probe.
        #expect(try LibraryRuleCompiler.compile(.standard, source: .all, schema: schema).sql
            == "SELECT v.variant_id FROM assets a CROSS JOIN variants v ON v.asset_id = a.asset_id WHERE "
            + "NOT EXISTS(SELECT 1 FROM removed_variants x WHERE x.variant_id = v.variant_id) ORDER BY a.capture_time, a.asset_id, v.variant_id")
        #expect(try LibraryRuleCompiler.compile(.standard, source: .members(collection), schema: schema).sql.hasPrefix(
            "SELECT v.variant_id FROM collection_members m JOIN variants v ON v.variant_id = m.variant_id JOIN assets a ON a.asset_id = v.asset_id WHERE m.collection_id = ? AND NOT EXISTS("
        ))
        // A folder path that is not a safe relative path never compiles.
        for path in ["../x", "a//b", "/a", "a/", "a/./b", "a\u{0}b"] {
            #expect(caughtPhotoError {
                _ = try LibraryRuleCompiler.compile(.standard, source: .folder(root: root, path: path, includeSubfolders: true), schema: schema)
            }?.code == .invalidInput, "\(path)")
        }
        // Stored values of sources (window state): stable text, never SQL.
        #expect(LibrarySource.collection(collection).storedValue == "collection:\(collection)")
        #expect(LibrarySource.folder(root: root, path: "trip/day1", includeSubfolders: false).storedValue == "folder:\(root):direct:trip/day1")
    }

    @Test("A large collection set compiles to shallow OR groups: every term is there once, parentheses balance, SQLite accepts it")
    func largeUnion() async throws {
        let members = (0..<300).map { _ in CollectionID() }
        let smart = (0..<70).map { S19b.rule(.rating(.atLeast, try! Rating($0 % 6))) }
        let query = try LibraryRuleCompiler.compile(.standard, source: .union(members: members, smart: smart), schema: LibraryQuerySchema(hasTombstones: true))
        #expect(query.arguments.count == 370 && query.sql.filter { $0 == "?" }.count == 370)
        #expect(query.sql.filter { $0 == "(" }.count == query.sql.filter { $0 == ")" }.count)
        #expect(query.sql.components(separatedBy: " OR ").count == 71, "one IN term for the 300 collections and one term per smart rule")
        try Self.expectWhitelisted(query, "large union")
        let c = try await S19a.catalog("s19b-large-union", photos: 2)
        defer { c.workspace.remove() }
        let plan = try await c.store.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + query.sql, arguments: GRDBCatalogStore.statementArguments(query.arguments)).count
        }
        #expect(plan > 0, "SQLite prepares it (expression depth and variable limits hold)")
        try await c.store.close()
    }

    /// ADR-115 area review finding 10a: the delete bound (1,000 collections) was also the read
    /// bound, and the snapshot resolved every set with `try`, so one large set made the whole
    /// Collections panel fail to load.
    @Test("A set holding more than 1,000 collections loads in the panel with its count and shows its photos; a set above the read bound shows no count, the panel still loads")
    func largeSetsDoNotFailThePanel() async throws {
        let c = try await S19a.catalog("s19b-large-set", photos: 4)
        defer { c.workspace.remove() }
        let big = try await S19b.create(c.store, .set, "Big")
        let holder = try await S19b.create(c.store, .manual, "Holder", parent: big, variants: [c.variants[1], c.variants[2]])
        let huge = try await S19b.create(c.store, .set, "Huge")
        // Empty collections inside, written directly (thousands of create commands add nothing to what is tested).
        func fill(_ parent: CollectionID, count: Int, prefix: String) async throws {
            try await c.store.pool.write { db in
                let sequence = try Int64.fetchOne(db, sql: "SELECT max(created_sequence) FROM collections") ?? 1
                for index in 0..<count {
                    let name = "\(prefix) \(index)"
                    try db.execute(
                        sql: "INSERT INTO collections(collection_id, kind, parent_id, name, name_key, created_sequence) VALUES(?, 'manual', ?, ?, ?, ?)",
                        arguments: [Data(CollectionID().networkOrderBytes), Data(parent.networkOrderBytes), name, CollectionName.key(name), sequence]
                    )
                }
            }
        }
        try await fill(big, count: 1_200, prefix: "Day")
        try await fill(huge, count: LibrarySourceResolver.maximumSetCollections + 1, prefix: "Frame")
        let snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.collection(big)?.photoCount == 2 && snapshot.collection(holder)?.photoCount == 2)
        #expect(snapshot.collection(huge) != nil && snapshot.collection(huge)?.photoCount == nil, "no count, but the panel loads")
        #expect(snapshot.allPhotographsCount == 4)
        let shown = try await c.store.variantIDs(matching: LibraryQueryRequest(source: .collection(big))).variantIDs
        #expect(Set(shown) == [c.variants[1], c.variants[2]])
        // Deleting a set is still bounded by one delete's payload (unchanged).
        await #expect(throws: PhotoError.self) {
            try await c.store.pool.read { db in _ = try CollectionRows.liveSubtree(db, of: big) }
        }
        try await c.store.close()
    }

    // MARK: Results

    @Test("B7: a collection set shows the distinct union of every live collection and smart collection inside it, at any depth")
    func collectionSetsAreUnions() async throws {
        let c = try await S19a.catalog("s19b-set-sources", photos: 30)
        defer { c.workspace.remove() }
        try await S19a.mark(c)
        let index = Dictionary(uniqueKeysWithValues: c.variants.enumerated().map { ($0.element, $0.offset) })
        let outer = try await S19b.create(c.store, .set, "Outer")
        let inner = try await S19b.create(c.store, .set, "Inner", parent: outer)
        let empty = try await S19b.create(c.store, .set, "Empty", parent: outer)
        let a = try await S19b.create(c.store, .manual, "A", parent: outer, variants: Array(c.variants[0..<6]))
        _ = try await S19b.create(c.store, .manual, "B", parent: inner, variants: Array(c.variants[4..<10]))
        let fives = S19b.rule(.rating(.atLeast, try Rating(5)))
        let smart = try await S19b.create(c.store, .smart, "Fives", parent: inner, rule: fives)
        let unreadable = try await S19b.create(c.store, .smart, "Newer", parent: inner, rule: S19b.rule(.pick(.picked)))
        let gone = try await S19b.create(c.store, .manual, "Gone", parent: outer, variants: Array(c.variants[20..<25]))
        var delete = LibraryOpPayload(collection: gone)
        delete.deleted = [gone]
        try await S19b.commit(c.store, LibraryOpKind.collectionDelete, delete)
        // A rule from a newer build adds nothing (never partly evaluated).
        let newer = Data(#"{"match":"all","rules":[{"field":"collection","op":"in","value":["0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"]}],"v":1}"#.utf8)
        let newerHash = Data(try S03.sha256(newer, workspace: c.workspace).bytes)
        try await c.store.pool.write { db in
            try db.execute(sql: "UPDATE collections SET rule = ?, rule_hash = ? WHERE collection_id = ?",
                           arguments: [newer, newerHash, Data(unreadable.networkOrderBytes)])
        }
        let rows = try await S19a.rows(c.store)
        func expectedRows(_ ids: Set<VariantID>, smart: Bool) -> [S19a.Row] {
            rows.filter { ids.contains($0.variant) || (smart && S19a.matches(fives, $0)) }
        }
        let outerRows = expectedRows(Set(c.variants[0..<10]), smart: true)
        let innerRows = expectedRows(Set(c.variants[4..<10]), smart: true)
        #expect(outerRows.count > 10 && outerRows.count < 30, "the smart rule adds photos and overlaps are counted once")
        for (source, members, rule) in [
            (outer, outerRows, nil as LibraryRule?), (outer, outerRows, S19b.rule(.pick(.picked))), (inner, innerRows, nil),
            (empty, [S19a.Row](), nil), (gone, [S19a.Row](), nil),
        ] {
            for sort in [LibrarySort.standard, LibrarySort(key: .fileName, ascending: false)] {
                let result = try await c.store.variantIDs(matching: LibraryQueryRequest(source: .collection(source), rule: rule, sort: sort))
                #expect(result.variantIDs == S19a.expected(LibraryQueryRequest(rule: rule, sort: sort), members), "\(source) \(sort.storedValue)")
                #expect(result.totalCount == (rule == nil ? result.variantIDs.count : members.count))
            }
        }
        var snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.collection(outer)?.photoCount == outerRows.count && snapshot.collection(inner)?.photoCount == innerRows.count)
        #expect(snapshot.collection(empty)?.photoCount == 0 && snapshot.collection(a)?.photoCount == 6)
        #expect(snapshot.collection(smart)?.photoCount == rows.filter { S19a.matches(fives, $0) }.count)
        // Removed photos leave the set; a collection moved out of the set takes its photos along.
        _ = try await S19b.removeFromCatalog(c.store, [c.variants[0]])
        var move = LibraryOpPayload(collection: a)
        move.beforeParent = outer
        try await S19b.commit(c.store, LibraryOpKind.collectionMove, move)
        let after = expectedRows(Set(c.variants[6..<10]).union(c.variants[4..<6]), smart: true).filter { $0.variant != c.variants[0] }
        #expect(try await c.store.variantIDs(matching: LibraryQueryRequest(source: .collection(outer))).variantIDs
            == S19a.expected(.standard, after))
        snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.collection(outer)?.photoCount == after.count)
        #expect(index.count == 30)
        try await c.store.close()
    }

    @Test("B1/B2: each source shows exactly its photos, filtered and sorted like All Photographs; the total is the source's size")
    func sourcesAgainstReference() async throws {
        let c = try await S19a.catalog("s19b-sources", photos: 70)
        defer { c.workspace.remove() }
        try await S19a.mark(c)
        let index = Dictionary(uniqueKeysWithValues: c.variants.enumerated().map { ($0.element, $0.offset) })
        let manualMembers = c.variants.enumerated().filter { $0.offset % 4 == 1 || $0.offset > 60 }.map(\.element)
        let manual = try await S19b.create(c.store, .manual, "Fours", variants: manualMembers.reversed())
        let quick = CollectionID()
        _ = try await S19b.add(c.store, [c.variants[69], c.variants[2], c.variants[40]], to: quick, quick: true)
        let smartRule = LibraryRule(match: .any, rules: [.condition(.rating(.atLeast, try Rating(5))), .condition(.colorLabel([.blue, .purple]))])
        let smart = try await S19b.create(c.store, .smart, "Fives or Cool", rule: smartRule)
        let set = try await S19b.create(c.store, .set, "A Set")
        let rows = try await S19a.rows(c.store)
        let root0 = S19b.root(c, photo: 0)
        let root1 = S19b.root(c, photo: 32)
        #expect(root0 != root1 && S19b.root(c, photo: 31) == root0 && S19b.root(c, photo: 64) != root1, "three import jobs, three roots")

        let cases: [(LibrarySource, (S19a.Row) -> Bool)] = [
            (.allPhotographs, { _ in true }),
            (.collection(manual), { manualMembers.contains($0.variant) }),
            (.quickCollection, { [c.variants[69], c.variants[2], c.variants[40]].contains($0.variant) }),
            (.collection(quick), { [c.variants[69], c.variants[2], c.variants[40]].contains($0.variant) }),
            (.collection(smart), { S19a.matches(smartRule, $0) }),
            (.collection(set), { _ in false }),
            (.collection(CollectionID()), { _ in false }),
            (.previousImport, { (index[$0.variant] ?? 0) >= 64 }),
            (.folder(root: root0, path: "", includeSubfolders: true), { (index[$0.variant] ?? 99) < 32 }),
            (.folder(root: root0, path: "", includeSubfolders: false), { _ in false }),
            (.folder(root: root0, path: "set1", includeSubfolders: false), { (index[$0.variant] ?? 99) < 32 && (index[$0.variant] ?? 0) % 3 == 1 }),
            (.folder(root: root1, path: "set1", includeSubfolders: true), { (32..<64).contains(index[$0.variant] ?? 0) && (index[$0.variant] ?? 0) % 3 == 1 }),
            (.folder(root: root1, path: "set", includeSubfolders: true), { _ in false }),
            (.folder(root: SourceRootID(), path: "set1", includeSubfolders: true), { _ in false }),
            (.folder(root: root0, path: "../set1", includeSubfolders: true), { _ in false }),
        ]
        let filters: [LibraryRule?] = [
            nil, S19b.rule(.pick(.picked)), S19b.rule(.text(.contains, "img", scope: [.filename]), .edited(false)),
            LibraryRule(match: .none, rules: [.condition(.rating(.atLeast, try Rating(3)))]),
        ]
        let sorts = [LibrarySort.standard, LibrarySort(key: .fileName), LibrarySort(key: .rating, ascending: false), LibrarySort(key: .addedOrder)]
        for (source, inSource) in cases {
            let members = rows.filter(inSource)
            for rule in filters {
                for sort in sorts {
                    let request = LibraryQueryRequest(source: source, rule: rule, sort: sort)
                    let result = try await c.store.variantIDs(matching: request)
                    let expected = S19a.expected(LibraryQueryRequest(rule: rule, sort: sort), members)
                    #expect(result.variantIDs == expected, "\(source.storedValue) rule \(String(describing: rule)) sort \(sort.storedValue)")
                    #expect(result.totalCount == (rule == nil ? expected.count : members.count), "\(source.storedValue): the total is the source before the filter")
                }
            }
        }
        // The panels' counts are the same numbers.
        let snapshot = try await c.store.collectionsSnapshot()
        #expect(snapshot.allPhotographsCount == 70 && snapshot.previousImportCount == 6 && snapshot.quickCount == 3)
        #expect(snapshot.collection(manual)?.photoCount == manualMembers.count)
        #expect(snapshot.collection(smart)?.photoCount == rows.filter { S19a.matches(smartRule, $0) }.count)
        let folders = try await c.store.foldersSnapshot()
        #expect(folders.roots.count == 3 && folders.roots.map(\.tree.totalCount).sorted() == [6, 32, 32])
        try await c.store.close()
    }

    @Test("B7: a folder shows its own photos or its whole subtree; a sibling whose name starts the same is not inside; names are exact bytes")
    func nestedFolders() async throws {
        let paths = [
            "top.CR3", "trip/a.CR3", "trip/b.CR3", "trip/day1/c.CR3", "trip/day1/raw/d.CR3", "trip/day10/e.CR3", "trip2/f.CR3", "trip.old/g.CR3",
            "Trip/h.CR3", "é/x/i.CR3", "é/j.CR3", "trip/day1/c (2).CR3", "a'b/k.CR3", "100%/l_.CR3",
        ]
        let c = try await S19b.catalog("s19b-folders", paths: paths)
        defer { c.workspace.remove() }
        let root = S19b.root(c, photo: 0)
        func names(_ folder: String, recursive: Bool) async throws -> [String] {
            let ids = try await c.store.variantIDs(matching: LibraryQueryRequest(source: .folder(root: root, path: folder, includeSubfolders: recursive))).variantIDs
            return try await c.store.variantDescriptors(for: ids).map(\.relativePath).sorted()
        }
        #expect(try await names("", recursive: true) == paths.sorted())
        #expect(try await names("", recursive: false) == ["top.CR3"])
        #expect(try await names("trip", recursive: false) == ["trip/a.CR3", "trip/b.CR3"])
        #expect(try await names("trip", recursive: true)
            == ["trip/a.CR3", "trip/b.CR3", "trip/day1/c (2).CR3", "trip/day1/c.CR3", "trip/day1/raw/d.CR3", "trip/day10/e.CR3"])
        #expect(try await names("trip/day1", recursive: true) == ["trip/day1/c (2).CR3", "trip/day1/c.CR3", "trip/day1/raw/d.CR3"])
        #expect(try await names("trip/day1", recursive: false) == ["trip/day1/c (2).CR3", "trip/day1/c.CR3"])
        #expect(try await names("trip/day1/raw", recursive: false) == ["trip/day1/raw/d.CR3"])
        #expect(try await names("Trip", recursive: true) == ["Trip/h.CR3"], "folder names are exact: Trip is not trip")
        #expect(try await names("é", recursive: true) == ["é/j.CR3", "é/x/i.CR3"])
        #expect(try await names("é", recursive: false) == ["é/j.CR3"])
        #expect(try await names("é/x", recursive: false) == ["é/x/i.CR3"])
        #expect(try await names("a'b", recursive: false) == ["a'b/k.CR3"], "a quote in a folder name is data")
        #expect(try await names("100%", recursive: true) == ["100%/l_.CR3"], "no wildcard matching")
        #expect(try await names("10_%", recursive: true).isEmpty)
        #expect(try await names("trip/day", recursive: true).isEmpty, "a name prefix is not a folder")
        #expect(try await names("top.CR3", recursive: true).isEmpty, "a file is not a folder")

        // The tree the panel shows: direct and total counts, children in name order.
        let snapshot = try await c.store.foldersSnapshot()
        let tree = try #require(snapshot.roots.first?.tree)
        #expect(snapshot.roots.count == 1 && tree.directCount == 1 && tree.totalCount == paths.count)
        let trip = try #require(tree.children.first { $0.path == "trip" })
        #expect(trip.directCount == 2 && trip.totalCount == 6 && trip.children.map(\.path) == ["trip/day1", "trip/day10"])
        #expect(trip.children.first?.children.map(\.path) == ["trip/day1/raw"] && trip.children.first?.totalCount == 3)
        #expect(Set(tree.children.map(\.path)) == Set(["trip", "trip2", "trip.old", "Trip", "é", "a'b", "100%"]))
        // Locations of a folder (what a rename rewrites): every location under it, by path.
        #expect(try await c.store.folderLocations(root: root, folder: "trip/day1").map(\.relativePath)
            == ["trip/day1/c (2).CR3", "trip/day1/c.CR3", "trip/day1/raw/d.CR3"])
        #expect(try await c.store.folderLocations(root: root, folder: "").count == paths.count)
        #expect(try await c.store.folderLocations(root: root, folder: "../trip").isEmpty)
        try await c.store.close()
    }

    // MARK: Plans

    @Test("Plans (S19 brief 3.2 Q5/Q6): members and folder locations are searched by their indexes; the tombstone filter is a key probe")
    func plans() async throws {
        let c = try await S19a.catalog("s19b-plans", photos: 64)
        defer { c.workspace.remove() }
        let collection = try await S19b.create(c.store, .manual, "Plan", variants: Array(c.variants[0..<40]))
        _ = try await S19b.removeFromCatalog(c.store, [c.variants[3]])
        let root = S19b.root(c, photo: 0)
        let job = try #require(try await c.store.pool.read { db in try LibrarySourceResolver.previousImportJob(db) })
        func plan(_ source: ResolvedLibrarySource, _ request: LibraryQueryRequest = .standard, total: Bool = false) async throws -> String {
            try await c.store.pool.read { db in
                let schema = try GRDBCatalogStore.querySchema(db, metadataColumns: true)
                let query = try total ? LibraryRuleCompiler.compileTotal(source, schema: schema) : LibraryRuleCompiler.compile(request, source: source, schema: schema)
                return try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + query.sql, arguments: GRDBCatalogStore.statementArguments(query.arguments))
                    .map { row -> String in row["detail"] }.joined(separator: " | ")
            }
        }
        // Q1 on schema 8: still index-ordered; the tombstone probe is by primary key.
        let q1 = try await plan(.all)
        #expect(q1.contains("assets_capture") && q1.contains("variants_asset") && !q1.contains("TEMP B-TREE FOR ORDER BY"), "Q1: \(q1)")
        #expect(q1.contains("SEARCH x USING PRIMARY KEY") && !q1.contains("SCAN x"), "tombstones: \(q1)")
        // Q5: the collection's members drive the join; variants and assets by their keys.
        let q5 = try await plan(.members(collection))
        #expect(q5.contains("SEARCH m USING") && !q5.contains("SCAN m") && !q5.contains("SCAN v") && !q5.contains("SCAN a"), "Q5: \(q5)")
        let q5filtered = try await plan(.members(collection), LibraryQueryRequest(rule: S19b.rule(.rating(.atLeast, try Rating(3)))))
        #expect(q5filtered.contains("SEARCH m USING") && q5filtered.contains("SEARCH r USING INDEX") && !q5filtered.contains("SCAN r"), "Q5 filtered: \(q5filtered)")
        // Q6: the folder's primary locations by (root_id, relative_path).
        for recursive in [true, false] {
            let q6 = try await plan(.folder(root: root, path: "set1", includeSubfolders: recursive))
            #expect(q6.contains("SEARCH l USING") && q6.contains("asset_locations_folder") && !q6.contains("SCAN l") && !q6.contains("SCAN a"),
                    "Q6 recursive \(recursive): \(q6)")
        }
        let wholeRoot = try await plan(.folder(root: root, path: "", includeSubfolders: true))
        #expect(wholeRoot.contains("SEARCH l USING") && !wholeRoot.contains("SCAN l"), "whole root: \(wholeRoot)")
        // Previous Import: the job's items by their key.
        let previous = try await plan(.importJob(job))
        #expect(!previous.contains("SCAN i") && !previous.contains("SCAN v"), "previous import: \(previous)")
        // Counts of the panels.
        for source in [ResolvedLibrarySource.all, .members(collection), .folder(root: root, path: "set1", includeSubfolders: true), .importJob(job)] {
            let detail = try await plan(source, total: true)
            #expect(!detail.contains("SCAN m") && !detail.contains("SCAN l") && !detail.contains("SCAN x") && !detail.contains("SCAN r"), "\(source): \(detail)")
        }
        try await c.store.close()
    }

    // MARK: Older schema

    @Test("A schema 7 catalog (read-only, no v8 tables) shows All Photographs, Previous Import and folders; collection sources are empty; no stores")
    func olderSchema() async throws {
        let workspace = try TestWorkspace("s19b-v7")
        defer { workspace.remove() }
        let (paths, _) = try workspace.makePackage("V7 Populated")
        try loadFixture("v7-populated.sql", into: paths)
        let before = try databaseHashes(paths)
        let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .readOnly(.migrationPending), lease: nil) as? GRDBCatalogStore)
        #expect(store.summary.schemaVersion.rawValue == 7 && store.librarySupport == .supported)
        #expect(store.collectionStore == nil && store.folderStore == nil, "no v8 tables: no collections, no folder operations")
        let all = try await store.variantIDsInDisplayOrder()
        #expect(all.count == 3)
        #expect(try await store.variantIDs(matching: .standard).variantIDs == all)
        #expect(try await store.variantIDs(matching: LibraryQueryRequest(source: .quickCollection)).variantIDs.isEmpty)
        #expect(try await store.variantIDs(matching: LibraryQueryRequest(source: .collection(CollectionID()))).variantIDs.isEmpty)
        let previous = try await store.variantIDs(matching: LibraryQueryRequest(source: .previousImport)).variantIDs
        #expect(Set(previous).isSubset(of: Set(all)) && !previous.isEmpty)
        let descriptors = try await store.variantDescriptors(for: all)
        let first = try #require(descriptors.first)
        let inRoot = try await store.variantIDs(matching: LibraryQueryRequest(source: .folder(root: first.rootID, path: "", includeSubfolders: true))).variantIDs
        #expect(Set(inRoot) == Set(descriptors.filter { $0.rootID == first.rootID }.map(\.variantID)))
        #expect(try await store.collectionsSnapshot() == .empty)
        #expect(try await store.foldersSnapshot() == .empty)
        #expect(try await store.libraryUndoTops() == .empty)
        // The batch-only Library lists of an older catalog still read (one batch on the redo list).
        let state = try await store.libraryUndoState()
        #expect(state.undo != nil && state.redo != nil, "v7-populated holds one batch on each list")
        try await store.close()
        #expect(try databaseHashes(paths)["catalog.sqlite"] == before["catalog.sqlite"], "reading never changes a read-only catalog")
    }
}
