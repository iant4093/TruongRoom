import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// The synthetic Lightroom catalogs, generated once per test process by the committed generator
/// (Tests/Fixtures/lrcat/make_synthetic_lrcat.py; generated files are build outputs in TestWork).
/// Each catalog's `.expect.json` is the generator's own oracle, computed from its data model.
enum LightroomFixtures {
    static let built: (folder: URL?, log: String) = build()

    static func build() -> (folder: URL?, log: String) {
        let parent = repositoryRoot.appending(path: "TestWork/S23a/package-tests", directoryHint: .isDirectory)
        let folder = parent.appending(path: "fixtures-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            // Fixture folders of earlier test processes (older than a day) are removed.
            for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path(percentEncoded: false))) ?? [] where name.hasPrefix("fixtures-") {
                let old = parent.appending(path: name, directoryHint: .isDirectory)
                let modified = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                if modified < Date().addingTimeInterval(-86_400) { try? FileManager.default.removeItem(at: old) }
            }
            let generator = repositoryRoot.appending(path: "Tests/Fixtures/lrcat/make_synthetic_lrcat.py").path(percentEncoded: false)
            let result = try runProcess("/usr/bin/python3", ["-B", generator, "--out", folder.path(percentEncoded: false), "--photos", "100"])
            return (result.status == 0 ? folder : nil, result.output)
        } catch {
            return (nil, "\(error)")
        }
    }

    static func folder() throws -> URL {
        try #require(built.folder, "the synthetic catalog generator failed: \(built.log)")
    }

    static func catalog(_ relative: String) throws -> URL {
        try folder().appending(path: relative, directoryHint: .notDirectory)
    }

    static func expectation(_ relative: String) throws -> [String: Any] {
        let url = try catalog(relative + ".expect.json")
        return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// A test-local stand-in for PhotoFiles' staging (PhotoCatalogTests may not import
    /// PhotoFiles): copies the catalog, and its write-ahead log when it has a non-empty one, into
    /// `<workspace>/<name>/lr/`.
    static func stage(_ catalog: URL, in workspace: TestWorkspace, name: String = "staged", includeWAL: Bool = true) throws -> LightroomStagedCatalog {
        let folder = workspace.url("\(name)/lr", directory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let staged = folder.appending(path: "catalog.lrcat")
        try FileManager.default.copyItem(at: catalog, to: staged)
        let wal = URL(fileURLWithPath: catalog.path(percentEncoded: false) + "-wal")
        let walSize = (try? wal.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        var mode = LightroomStagedOpenMode.immutable
        if includeWAL, walSize > 0 {
            try FileManager.default.copyItem(at: wal, to: URL(fileURLWithPath: staged.path(percentEncoded: false) + "-wal"))
            mode = .withWriteAheadLog
        }
        return LightroomStagedCatalog(folder: folder, catalogURL: staged, openMode: mode, catalogFileName: catalog.lastPathComponent, sourceFiles: [])
    }

    /// The develop and mask counts of a page scan, with the same keys as the preview (an
    /// independent aggregation in the test: the app's own is `LightroomDevelopTally`).
    static func developCounts(_ source: any LightroomCatalogSource) throws -> (counts: [String: Int], ids: [Int64], pages: Int) {
        var counts: [String: Int] = [:]
        var ids: [Int64] = []
        var pages = 0
        var after = Int64.min
        func bump(_ key: String, _ amount: Int = 1) { counts[key, default: 0] += amount }
        while true {
            let page = try source.photoPage(after: after, limit: 32)
            guard let last = page.last else { break }
            #expect(page.count <= 32)
            pages += 1
            for record in page {
                #expect(record.id > after, "ascending id_local")
                ids.append(record.id)
                switch record.develop {
                case .absent: bump("edits.withoutSettings")
                case .blocked: bump("edits.blocked")
                case .parsed(let facts):
                    bump("edits.withSettings")
                    if let version = facts.processVersion.flatMap({ Double($0) }) {
                        if version < 6.7 { bump("edits.legacyProcess") } else if facts.processVersion != "15.4" { bump("edits.otherProcess") }
                    } else {
                        bump("edits.unknownProcess")
                    }
                    if let profile = facts.cameraProfile { bump("edits.cameraProfile|\(profile)") }
                    if let look = facts.lookName { bump("edits.look|\(look)") }
                    if facts.lensProfileByName { bump("edits.lensProfile") }
                    if facts.hasAppliedPresetRecord { bump("edits.presetRecord") }
                    if !facts.masks.isEmpty { bump("masks.photos") }
                    if facts.masks.contains(where: { $0.shape == .aiSelection }) { bump("masks.photosAI") }
                    for mask in facts.masks {
                        switch mask.shape {
                        case .radialGradient: bump("masks.radial")
                        case .linearGradient: bump("masks.linear")
                        case .brush: bump("masks.brush")
                        case .range: bump("masks.range")
                        case .unknown: bump("masks.unknown")
                        case .aiSelection:
                            bump("masks.ai")
                            bump("masks.aiKind|" + LightroomImportText.aiSelectionName(subType: mask.subType, subCategory: mask.subCategory, inverted: mask.inverted))
                        }
                    }
                }
            }
            after = last.id
        }
        return (counts, ids, pages)
    }

    static func key(_ entry: LightroomPreviewEntry) -> String {
        entry.name.map { "\(entry.item.rawValue)|\($0)" } ?? entry.item.rawValue
    }

    /// Compares the reader's counts with the generator's expectation: every expected key equals,
    /// and no unexpected key is non-zero.
    static func compare(_ source: any LightroomCatalogSource, with expectation: [String: Any], sourceLocation: SourceLocation = #_sourceLocation) throws {
        let expected = try #require(expectation["entries"] as? [String: Int], sourceLocation: sourceLocation)
        var actual: [String: Int] = [:]
        for entry in try source.organizationCounts() { actual[key(entry), default: 0] += entry.count }
        for (key, value) in try developCounts(source).counts { actual[key, default: 0] += value }
        for (key, value) in expected.sorted(by: { $0.key < $1.key }) {
            #expect(actual[key] ?? 0 == value, "\(key): reader \(actual[key] ?? 0), generator \(value)", sourceLocation: sourceLocation)
        }
        for (key, value) in actual.sorted(by: { $0.key < $1.key }) where expected[key] == nil {
            #expect(value == 0, "unexpected non-zero count \(key) = \(value)", sourceLocation: sourceLocation)
        }
    }
}

/// S23a: the read-only, hardened, streaming reader of staged Lightroom catalogs (A3, A4, A6
/// for the preview, A11 counts). Synthetic catalogs only; the user's catalog copy is the
/// local-only run of Scripts/test-s23a-local.sh.
@Suite("S23a Lightroom catalog reader", .serialized)
struct S23aLightroomReaderTests {
    let factory = GRDBLightroomCatalogSourceFactory()

    func refusal(_ error: PhotoError?) -> LightroomSourceRefusal? {
        if case .lightroomSource(let refusal)? = error?.detail { return refusal }
        return nil
    }

    func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).sorted()
    }

    // MARK: Supported versions

    @Test("Both supported versions: counts, roots, files and develop pages equal the generator's oracle; the staged copy is unchanged",
          arguments: [("standard-1504001/Synthetic.lrcat", "1504001"), ("standard-1400000/Synthetic14.lrcat", "1400000")])
    func standard(_ relative: String, _ version: String) throws {
        let workspace = try TestWorkspace("s23a-reader-standard")
        defer { workspace.remove() }
        let expectation = try LightroomFixtures.expectation(relative)
        let staged = try LightroomFixtures.stage(try LightroomFixtures.catalog(relative), in: workspace)
        let before = try sha256(of: staged.catalogURL)
        let source = try factory.open(staged)
        #expect(source.version.databaseVersion == version && source.version.cameraRawVersion == "18.0.0")
        #expect(source.version.isSupported && source.skippedFamilies.isEmpty)
        #expect(try source.passesIntegrityCheck())
        try LightroomFixtures.compare(source, with: expectation)

        let roots = try source.roots()
        let expectedRoots = try #require(expectation["roots"] as? [[String: Any]])
        #expect(roots.count == expectedRoots.count)
        for (root, expected) in zip(roots, expectedRoots) {
            #expect(root.id == (expected["id"] as? Int).map { Int64($0) } && root.name == expected["name"] as? String)
            #expect(root.photoCount == expected["photos"] as? Int && root.folderCount == expected["folders"] as? Int)
            #expect(root.relativePathFromCatalog == expected["relativePathFromCatalog"] as? String)
            #expect(root.absolutePath.hasPrefix("/Volumes/OldMachineDisk/"))
            // Files of the root, paged.
            var files: [String] = []
            var after = Int64.min
            while true {
                let page = try source.filePage(inRoot: root.id, after: after, limit: 3)
                guard let last = page.last else { break }
                #expect(page.count <= 3)
                files += page.map(\.relativePath)
                after = last.id
            }
            #expect(files.sorted() == expected["files"] as? [String])
        }
        #expect(try source.filePage(inRoot: 999, after: .min, limit: 32).isEmpty)

        source.close()
        source.close()
        #expect(names(in: staged.folder) == ["catalog.lrcat"], "an immutable open creates no -wal, -shm or journal")
        #expect(try sha256(of: staged.catalogURL) == before)
    }

    @Test("History steps: framed and text steps decode and parse; a corrupt step is reported, never fatal")
    func history() throws {
        let workspace = try TestWorkspace("s23a-reader-history")
        defer { workspace.remove() }
        let source = try factory.open(try LightroomFixtures.stage(try LightroomFixtures.catalog("standard-1504001/Synthetic.lrcat"), in: workspace))
        defer { source.close() }
        let steps = try source.historySteps(forImage: 101)
        #expect(steps.map(\.name) == ["Import", "Exposure", "Corrupt"])
        #expect(steps.map { $0.settingsSHA256 != nil } == [true, true, false])
        #expect(steps[2].failureKind != nil && steps[0].failureKind == nil)
        #expect(steps[0].settingsSHA256 != steps[1].settingsSHA256)
        #expect(steps.map(\.dateCreated) == [1, 2, 3])
        let text = try source.historySteps(forImage: 102)
        #expect(text.count == 1 && text[0].settingsSHA256 != nil, "a step stored as text parses too")
        #expect(try source.historySteps(forImage: 106).isEmpty)
    }

    // MARK: Write-ahead log

    @Test("A staged write-ahead log is applied: rows that exist only in the log are read, and the staged bytes stay as copied")
    func writeAheadLog() throws {
        let workspace = try TestWorkspace("s23a-reader-wal")
        defer { workspace.remove() }
        let expectation = try LightroomFixtures.expectation("wal/Wal.lrcat")
        let catalog = try LightroomFixtures.catalog("wal/Wal.lrcat")
        let staged = try LightroomFixtures.stage(catalog, in: workspace)
        #expect(staged.openMode == .withWriteAheadLog)
        let walURL = URL(fileURLWithPath: staged.catalogURL.path(percentEncoded: false) + "-wal")
        let before = [try sha256(of: staged.catalogURL), try sha256(of: walURL)]
        let source = try factory.open(staged)
        #expect(try source.passesIntegrityCheck())
        try LightroomFixtures.compare(source, with: expectation)
        source.close()
        #expect([try sha256(of: staged.catalogURL), try sha256(of: walURL)] == before, "a read-only connection never checkpoints")
        #expect(Set(names(in: staged.folder)).isSubset(of: ["catalog.lrcat", "catalog.lrcat-wal", "catalog.lrcat-shm"]))

        // Why the rule exists: the same catalog without its log, opened immutable, is stale.
        let walOnly = try #require(expectation["walOnly"] as? [String: Int])
        let stale = try factory.open(try LightroomFixtures.stage(catalog, in: workspace, name: "stale", includeWAL: false))
        defer { stale.close() }
        let total = try stale.organizationCounts().first { $0.item == .photosTotal }?.count
        #expect(total == walOnly["photosTotalWithoutWal"])
        #expect((expectation["entries"] as? [String: Int])?["photos.total"] == (total ?? 0) + (walOnly["photos"] ?? 0))
    }

    // MARK: Refusals

    @Test("Any other catalog version is refused with its number", arguments: ["unsupported-version/Synthetic13.lrcat"])
    func unsupportedVersion(_ relative: String) throws {
        let workspace = try TestWorkspace("s23a-reader-version")
        defer { workspace.remove() }
        let staged = try LightroomFixtures.stage(try LightroomFixtures.catalog(relative), in: workspace)
        let error = caughtPhotoError { _ = try factory.open(staged) }
        #expect(error?.code == .unsupportedFormat)
        #expect(refusal(error) == .unsupportedVersion(found: "1300000"))
        #expect(LightroomImportText.refusal(.unsupportedVersion(found: "1300000")).contains("1300000"))
        #expect(names(in: staged.folder) == ["catalog.lrcat"])
    }

    @Test("The version gate: only 1400000 and 1504001; text from an untrusted file never reaches a message")
    func versionGate() {
        #expect(LightroomCatalogVersion.supportedDatabaseVersions == [1_400_000, 1_504_001])
        for (text, supported) in [("1400000", true), ("1504001", true), ("1504001.0", true), ("1504000", false), ("1500000", false), ("1300000", false),
                                  ("1604001", false), ("", false), ("15", false), ("1504001 ", false), ("0x16F3C1", false), ("１５０４００１", false)] {
            #expect(LightroomCatalogVersion(databaseVersion: text, cameraRawVersion: nil).isSupported == supported, "\(text)")
        }
        #expect(!LightroomCatalogVersion(databaseVersion: nil, cameraRawVersion: nil).isSupported)
        #expect(GRDBLightroomCatalogSourceFactory.displayableVersion("1300000") == "1300000")
        #expect(GRDBLightroomCatalogSourceFactory.displayableVersion("13.0") == "13.0")
        #expect(GRDBLightroomCatalogSourceFactory.displayableVersion("<b>evil</b>") == nil)
        #expect(GRDBLightroomCatalogSourceFactory.displayableVersion(String(repeating: "9", count: 17)) == nil)
        #expect(GRDBLightroomCatalogSourceFactory.displayableVersion(nil) == nil)
    }

    @Test("Not a database, not a Lightroom catalog, and a damaged catalog are typed refusals")
    func notACatalog() throws {
        let workspace = try TestWorkspace("s23a-reader-refusals")
        defer { workspace.remove() }
        let text = try LightroomFixtures.stage(try LightroomFixtures.catalog("not-sqlite/NotACatalog.lrcat"), in: workspace, name: "text")
        let textError = caughtPhotoError { _ = try factory.open(text) }
        #expect(textError?.code == .unsupportedFormat && refusal(textError) == .notADatabase)

        let other = try LightroomFixtures.stage(try LightroomFixtures.catalog("not-lightroom/Other.lrcat"), in: workspace, name: "other")
        let otherError = caughtPhotoError { _ = try factory.open(other) }
        #expect(otherError?.code == .unsupportedFormat && refusal(otherError) == .notALightroomCatalog)

        // Half a catalog: refused at open, or the integrity check fails; never read as if whole.
        let half = try LightroomFixtures.stage(try LightroomFixtures.catalog("truncated-half/TruncatedHalf.lrcat"), in: workspace, name: "half")
        var damaged = false
        do {
            let source = try factory.open(half)
            defer { source.close() }
            damaged = try !source.passesIntegrityCheck()
        } catch let error as PhotoError {
            damaged = refusal(error) == .damaged || refusal(error) == .notADatabase
        }
        #expect(damaged)
        let missing = LightroomStagedCatalog(folder: workspace.url("none/lr", directory: true), catalogURL: workspace.url("none/lr/catalog.lrcat"),
                                             openMode: .immutable, catalogFileName: "x", sourceFiles: [])
        #expect(caughtPhotoError { _ = try factory.open(missing) } != nil)
    }

    // MARK: Schema drift and hostile values

    @Test("A missing required column skips its family and reports it; the other families still read")
    func missingColumn() throws {
        let workspace = try TestWorkspace("s23a-reader-missing")
        defer { workspace.remove() }
        let relative = "missing-column/MissingColumn.lrcat"
        let source = try factory.open(try LightroomFixtures.stage(try LightroomFixtures.catalog(relative), in: workspace))
        defer { source.close() }
        #expect(source.skippedFamilies == [.keywords, .stacks])
        let entries = try source.organizationCounts()
        #expect(!entries.contains { $0.item.family == .keywords || $0.item.family == .stacks })
        try LightroomFixtures.compare(source, with: try LightroomFixtures.expectation(relative))
    }

    @Test("Values of unexpected storage classes never trap and are never guessed; a view named like a table is not read")
    func wrongTypes() throws {
        let workspace = try TestWorkspace("s23a-reader-types")
        defer { workspace.remove() }
        let relative = "wrong-types/WrongTypes.lrcat"
        let expectation = try LightroomFixtures.expectation(relative)
        let source = try factory.open(try LightroomFixtures.stage(try LightroomFixtures.catalog(relative), in: workspace))
        defer { source.close() }
        #expect(source.version.databaseVersion == "1504001", "a version stored as a real")
        #expect(source.version.cameraRawVersion == nil, "a version stored as a blob is not text")
        try LightroomFixtures.compare(source, with: expectation)
        #expect(try LightroomFixtures.developCounts(source).ids == (expectation["pagedPhotos"] as? [Int])?.map { Int64($0) })
        let entries = try source.organizationCounts()
        #expect(!entries.contains { $0.item == .unsupportedFaces }, "a view is never read as a table")
        let roots = try source.roots()
        #expect(roots.count == 1 && roots[0].id == 1 && roots[0].name == "" && roots[0].absolutePath == "" && roots[0].relativePathFromCatalog == nil)
        #expect(roots[0].photoCount == 6 && roots[0].folderCount == 1)
        let files = try source.filePage(inRoot: 1, after: .min, limit: 32)
        #expect(files.map(\.relativePath) == ["SYN_TYPES"], "a non-text folder path or extension reads as empty; a non-text name is skipped")
        let steps = try source.historySteps(forImage: 1)
        #expect(steps.count == 1 && steps[0].name == nil && steps[0].dateCreated == nil && steps[0].failureKind == "malformed")
    }

    @Test("A develop text over the 8 MiB parser bound blocks that photo's edits only; it is never copied out of SQLite")
    func oversized() throws {
        let workspace = try TestWorkspace("s23a-reader-oversized")
        defer { workspace.remove() }
        let source = try factory.open(try LightroomFixtures.stage(try LightroomFixtures.catalog("oversized/Oversized.lrcat"), in: workspace))
        defer { source.close() }
        let page = try source.photoPage(after: .min, limit: 32)
        #expect(page.map(\.id) == [101, 102])
        #expect(page[0].develop == .blocked(kind: "limitExceeded"))
        if case .parsed = page[1].develop {} else { Issue.record("the second photo's settings parse") }
    }

    @Test("Paging: at most 32 photos per page whatever limit is asked, ascending, complete")
    func paging() throws {
        let workspace = try TestWorkspace("s23a-reader-paging")
        defer { workspace.remove() }
        let relative = "many/Many.lrcat"
        let source = try factory.open(try LightroomFixtures.stage(try LightroomFixtures.catalog(relative), in: workspace))
        defer { source.close() }
        #expect(try source.photoPage(after: .min, limit: 1000).count == 32)
        #expect(try source.photoPage(after: .min, limit: 0).count == 1)
        #expect(try source.photoPage(after: .min, limit: -5).count == 1)
        #expect(try source.filePage(inRoot: 1, after: .min, limit: 1000).count == 32)
        let scan = try LightroomFixtures.developCounts(source)
        #expect(scan.ids.count == 100 && scan.ids == scan.ids.sorted() && Set(scan.ids).count == 100)
        #expect(scan.pages == 4, "100 photos in pages of 32")
        try LightroomFixtures.compare(source, with: try LightroomFixtures.expectation(relative))
        #expect(try source.photoPage(after: scan.ids.last ?? 0, limit: 32).isEmpty)
    }

    // MARK: Hardening

    @Test("The connection is hardened and cannot write; a path with URI characters opens immutable")
    func hardening() throws {
        let workspace = try TestWorkspace("s23a-reader-hardening we ird?#%25dir")
        defer { workspace.remove() }
        let staged = try LightroomFixtures.stage(try LightroomFixtures.catalog("standard-1504001/Synthetic.lrcat"), in: workspace)
        let opened = try factory.open(staged)
        defer { opened.close() }
        let source = try #require(opened as? GRDBLightroomCatalogSource)
        #expect(try source.hardeningStateForTesting() == [
            "trusted_schema": 0, "cell_size_check": 1, "query_only": 1,
            "defensive": 1, "lengthLimit": Int64(UntrustedSQLiteHardening.maximumValueLength),
        ], "ADR-057: SQLITE_DBCONFIG_DEFENSIVE and the 64 MiB value limit are in effect too")
        let error = caughtPhotoError { try source.attemptWriteForTesting() }
        #expect(error != nil, "a write to the staged copy fails")
        #expect(names(in: staged.folder) == ["catalog.lrcat"])
        #expect(try source.organizationCounts().first { $0.item == .photosTotal }?.count == 15)

        let uri = GRDBLightroomCatalogSourceFactory.immutableURI(path: "/a b/c?d#e%f/é.lrcat")
        #expect(uri == "file:/a%20b/c%3Fd%23e%25f/%C3%A9.lrcat?immutable=1")
    }

    @Test("ADR-057 shim on any connection (as S05b restore will use it): defensive mode ignores writable_schema; values over the limit are refused")
    func untrustedHardeningShim() throws {
        let workspace = try TestWorkspace("s23a-reader-shim")
        defer { workspace.remove() }
        var configuration = Configuration()
        configuration.prepareDatabase { db in try UntrustedSQLiteHardening.apply(db, maximumValueLength: 4096) }
        let queue = try DatabaseQueue(path: workspace.url("shim.sqlite").path(percentEncoded: false), configuration: configuration)
        defer { try? queue.close() }
        let state = try queue.read { db in UntrustedSQLiteHardening.state(db) }
        #expect(state.defensive == 1 && state.lengthLimit == 4096)
        // Defensive mode: `writable_schema` cannot be turned on, so the schema cannot be forged.
        let writable = try queue.writeWithoutTransaction { db -> Int64? in
            try db.execute(sql: "PRAGMA writable_schema = ON")
            return try Int64.fetchOne(db, sql: "PRAGMA writable_schema")
        }
        #expect(writable == 0)
        // The length limit: a value above it is refused (SQLITE_TOOBIG), one at it is not.
        #expect(try queue.read { db in try Int64.fetchOne(db, sql: "SELECT length(zeroblob(4096))") } == 4096)
        #expect(throws: DatabaseError.self) {
            _ = try queue.read { db in try Int64.fetchOne(db, sql: "SELECT length(zeroblob(4097))") }
        }
        // A plain connection has no length limit of ours (the shim is what sets it). Defensive mode is the system SQLite's
        // default on macOS 27.0.1 (SQLite 3.54.0 opens with SQLITE_DBCONFIG_DEFENSIVE = 1, measured in batch B1-F), so a plain
        // connection's value is not asserted; the shim turns it on explicitly and reads it back whatever the default is.
        let plain = try DatabaseQueue(path: workspace.url("plain.sqlite").path(percentEncoded: false))
        defer { try? plain.close() }
        let plainState = try plain.read { db in UntrustedSQLiteHardening.state(db) }
        #expect(plainState.lengthLimit > 4096)
        #expect(plainState.defensive != -1, "the setting can be read")
        #expect(UntrustedSQLiteHardening.maximumValueLength == 64 << 20)
    }

    @Test("Only contract tables are read: the schema reader ignores views, virtual tables and unknown tables")
    func schemaReading() throws {
        let workspace = try TestWorkspace("s23a-reader-schema")
        defer { workspace.remove() }
        let path = workspace.url("schema.sqlite").path(percentEncoded: false)
        let queue = try DatabaseQueue(path: path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: """
                CREATE TABLE Adobe_variablesTable (name, value);
                CREATE TABLE Adobe_images (id_local INTEGER PRIMARY KEY, id_global, rootFile, captureTime, orientation, fileFormat, rating, pick);
                CREATE TABLE Unknown_table (x);
                CREATE VIEW AgLibraryKeyword AS SELECT 1 AS id_local, 2 AS id_global, 'n' AS name, 3 AS parent;
                CREATE VIRTUAL TABLE AgLibraryFace USING fts5(image);
                """)
        }
        let schema = try queue.read { db in try LightroomSchema.read(db) }
        try queue.close()
        #expect(schema.has("Adobe_variablesTable") && schema.has("Adobe_images", "rootFile"))
        #expect(!schema.has("AgLibraryKeyword"), "a view")
        #expect(!schema.has("AgLibraryFace"), "a virtual table")
        #expect(!schema.has("Unknown_table"))
        #expect(schema.supports(.catalogIdentity) && schema.supports(.images))
        #expect(!schema.supports(.ratingsFlagsLabels), "colorLabels is missing")
        #expect(!schema.supports(.keywords) && !schema.supports(.foldersAndRoots))
        #expect(schema.column("Adobe_images", "masterImage") == "NULL")
        #expect(schema.column("Adobe_images", "rootFile", qualifier: "i") == "i.\"rootFile\"")
    }

    @Test("The reader's SQL names its columns: no SELECT * and no source-schema view or trigger")
    func sourceRules() throws {
        let folder = repositoryRoot.appending(path: "Packages/PhotoCore/Sources/PhotoCatalog/LightroomSource", directoryHint: .isDirectory)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) where name.hasSuffix(".swift") {
            let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
            #expect(!text.contains("SELECT *"), "\(name)")
            for statement in ["INSERT ", "UPDATE ", "DELETE ", "ATTACH ", "DROP ", "ALTER "] {
                #expect(!text.contains("\"" + statement) && !text.contains("\n" + statement), "\(name) contains \(statement)")
            }
        }
    }
}
