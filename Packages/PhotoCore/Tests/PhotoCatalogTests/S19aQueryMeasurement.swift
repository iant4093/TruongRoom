import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// The candidate DDL of the S05a C5a-11 question (S19 brief section 3.3): how the grid reads the
/// head state of 10,000 variants. **Not a migration**: nothing here is registered; the harness
/// applies it to disposable copies only. If measurement demands an index, it becomes migration
/// **v8** (the next free number after v7 in this base; the orchestrator renumbers at integration).
enum S19aCandidates {
    /// (I) Covering indexes. `revisions_state` covers the head lookup by the composite key the
    /// query joins on; `revisions_variant_hash` replaces `revisions_variant` (same prefix, so
    /// the S05 history queries keep their plans) and covers the baseline hash of "Edited".
    ///
    /// Observed while preparing this harness (SQLite 3.54.0, python sqlite3 on the golden v7
    /// schema): the planner does **not** pick `revisions_state` by itself. It keeps the UNIQUE
    /// constraint's automatic index on (revision_id, variant_id) and then reads the table row, so
    /// the index alone changes nothing. (I) therefore names the index in the statement
    /// (`INDEXED BY`); adopting it means the compiler emits ``indexedJoin`` when the index exists.
    static let indexDDL = """
        CREATE INDEX revisions_state ON revisions(revision_id, variant_id, pick, rating, color_label, recipe_hash, sequence);
        DROP INDEX revisions_variant;
        CREATE INDEX revisions_variant_hash ON revisions(variant_id, sequence, recipe_hash);
        """

    /// (M) A mirror of each variant's head state. In production `CatalogSequencing.advanceHead`
    /// and the import registration would maintain it in their own transactions (verifier
    /// equality V85); the trigger stands in for that, so the write overhead can be measured
    /// through the unchanged production commands.
    static let mirrorDDL = """
        CREATE TABLE variant_state(
         variant_id BLOB PRIMARY KEY NOT NULL REFERENCES variants(variant_id),
         pick INTEGER NOT NULL, rating INTEGER NOT NULL, color_label TEXT NOT NULL,
         recipe_hash BLOB NOT NULL, sequence INTEGER NOT NULL,
         baseline_hash BLOB NOT NULL, added_sequence INTEGER NOT NULL
        ) WITHOUT ROWID;
        INSERT INTO variant_state
         SELECT v.variant_id, r.pick, r.rating, r.color_label, r.recipe_hash, r.sequence,
          (SELECT b.recipe_hash FROM revisions b WHERE b.variant_id = v.variant_id ORDER BY b.sequence LIMIT 1),
          (SELECT b.sequence FROM revisions b WHERE b.variant_id = v.variant_id ORDER BY b.sequence LIMIT 1)
         FROM variants v JOIN revisions r ON r.revision_id = v.head_revision;
        CREATE TRIGGER variant_state_head AFTER UPDATE OF head_revision ON variants BEGIN
         UPDATE variant_state SET (pick, rating, color_label, recipe_hash, sequence) =
          (SELECT r.pick, r.rating, r.color_label, r.recipe_hash, r.sequence FROM revisions r WHERE r.revision_id = NEW.head_revision)
         WHERE variant_id = NEW.variant_id;
        END;
        """
    static let mirrorJoin = " LEFT JOIN variant_state r ON r.variant_id = v.variant_id"
    static let indexedJoin = " LEFT JOIN revisions r INDEXED BY revisions_state ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id"

    /// The production statement with the head join naming the covering index.
    static func indexSQL(_ sql: String) -> String {
        sql.replacingOccurrences(of: LibraryRuleCompiler.joinHead, with: indexedJoin)
    }

    /// The production statement rewritten to read the mirror: the head join becomes the mirror
    /// join and the two first-revision subqueries become mirror columns. Everything else, and
    /// every bound argument, is unchanged, so the three variants answer the same question.
    static func mirrorSQL(_ sql: String) -> String {
        var result = sql.replacingOccurrences(of: LibraryRuleCompiler.joinHead, with: mirrorJoin)
        let readsFirstRevision = result.contains(LibraryRuleCompiler.firstRevisionHash) || result.contains(LibraryRuleCompiler.firstRevisionSequence)
        if readsFirstRevision, !result.contains(mirrorJoin) {
            result = result.replacingOccurrences(of: LibraryRuleCompiler.selectFrom, with: LibraryRuleCompiler.selectFrom + mirrorJoin)
        }
        return result
            .replacingOccurrences(of: LibraryRuleCompiler.firstRevisionHash, with: "r.baseline_hash")
            .replacingOccurrences(of: LibraryRuleCompiler.firstRevisionSequence, with: "r.added_sequence")
    }
}

/// S19a C5a-11 measurement harness (S19 brief section 3.3). A diagnostic, never a qualification
/// by itself (document 14): it runs only with `TR_S19A_MEASURE=1`, through
/// `Scripts/measure-library-queries.sh`, under the heavy lease in phase 2.
///
/// - Without `TR_S19A_MEASURE_PACKAGE` it builds a **synthetic** fixture through the production
///   import, metadata-batch and edit commands: `TR_S19A_MEASURE_VARIANTS` variants (10,000),
///   about `TR_S19A_MEASURE_REVISIONS` revisions (300,000) and, for `TR_S19A_MEASURE_LARGE_PERCENT`
///   of the variants (50), a head recipe of 0.5–16 KB, which pushes the head row's flag, rating
///   and label onto SQLite overflow pages (they follow the recipe BLOB in the row).
/// - With `TR_S19A_MEASURE_PACKAGE=<a catalog package>` it measures a **copy** of that catalog
///   (the real RU-9 clone catalog: the decision input of the predeclared rule). The given
///   package is only read by the copy.
///
/// It measures the grid's query cases as (J) the current schema, (I) the covering indexes and
/// (M) the mirror on three copies, checks that all three return the same IDs, records each
/// plan, and times a 500-photo metadata batch on each copy. The JSON goes to
/// `TR_S19A_MEASURE_OUT`. Predeclared rule: no migration unless (J) misses the reader budget;
/// then (I) if its p95 is ≤ 25 ms for every Q2/Q3/Q10 case, otherwise (M).
@Suite("S19a C5a-11 query measurement (diagnostic; set TR_S19A_MEASURE=1)", .serialized)
struct S19aQueryMeasurement {
    static let environment = ProcessInfo.processInfo.environment
    static let enabled = environment["TR_S19A_MEASURE"] == "1"
    static let adoptionThresholdMs = 25.0
    static let readerBudgetMs = 50.0

    static func setting(_ name: String, _ fallback: Int) -> Int {
        environment[name].flatMap(Int.init) ?? fallback
    }

    struct Case {
        let id: String
        /// True for the Q2/Q3/Q10 cases the predeclared rule is about (they read the head state).
        let decides: Bool
        let request: LibraryQueryRequest
    }

    static func cases() throws -> [Case] {
        func rule(_ conditions: LibraryCondition...) -> LibraryRule {
            LibraryRule(match: .all, rules: conditions.map { .condition($0) })
        }
        let three = LibraryCondition.rating(.atLeast, try Rating(3))
        let combined = LibraryRule(match: .all, rules: [
            .condition(three), .condition(.colorLabel([.red])),
            .group(LibraryRule(match: .any, rules: [.condition(.pick(.picked)), .condition(.pick(.rejected))])),
        ])
        func sort(_ key: LibrarySortKey, _ ascending: Bool = true) -> LibrarySort { LibrarySort(key: key, ascending: ascending) }
        return [
            Case(id: "Q1 default order", decides: false, request: .standard),
            Case(id: "Q2 rating >= 3", decides: true, request: LibraryQueryRequest(rule: rule(three))),
            Case(id: "Q2 pick == picked", decides: true, request: LibraryQueryRequest(rule: rule(.pick(.picked)))),
            Case(id: "Q2 colorLabel in red", decides: true, request: LibraryQueryRequest(rule: rule(.colorLabel([.red])))),
            Case(id: "Q2 rating >= 3 and red and (picked or rejected)", decides: true, request: LibraryQueryRequest(rule: combined)),
            Case(id: "Q3 edited", decides: true, request: LibraryQueryRequest(rule: rule(.edited(true)))),
            Case(id: "Q3 unedited", decides: true, request: LibraryQueryRequest(rule: rule(.edited(false)))),
            Case(id: "Q10 sort rating", decides: true, request: LibraryQueryRequest(sort: sort(.rating, false))),
            Case(id: "Q10 sort pick", decides: true, request: LibraryQueryRequest(sort: sort(.pick))),
            Case(id: "Q10 sort colorLabel", decides: true, request: LibraryQueryRequest(sort: sort(.colorLabel))),
            Case(id: "Q10 sort editOrder", decides: true, request: LibraryQueryRequest(sort: sort(.editOrder, false))),
            Case(id: "Q10 sort addedOrder", decides: true, request: LibraryQueryRequest(sort: sort(.addedOrder))),
            Case(id: "Q2+Q10 rating >= 3 sorted by editOrder", decides: true, request: LibraryQueryRequest(rule: rule(three), sort: sort(.editOrder, false))),
            Case(id: "reference: sort fileName", decides: false, request: LibraryQueryRequest(sort: sort(.fileName))),
            Case(id: "reference: sort fileType", decides: false, request: LibraryQueryRequest(sort: sort(.fileType))),
            Case(id: "reference: text contains", decides: false,
                 request: LibraryQueryRequest(rule: rule(.text(.contains, "img_00", scope: [.camera, .filename, .lens])))),
        ]
    }

    static func sha256(_ data: Data) throws -> SHA256Digest {
        try SHA256Digest(bytes: ParserSHA256.digest([UInt8](data)))
    }

    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
    }

    // MARK: Synthetic fixture (production commands only)

    /// Imports `count` synthetic photos in one job (32 per transaction, as the app does).
    static func importPhotos(_ store: GRDBCatalogStore, count: Int) async throws -> [(variant: VariantID, asset: AssetID)] {
        let job = try await S03.startJob(store, name: "measure")
        var start = 0
        while start < count {
            let size = min(32, count - start)
            _ = try await store.appendDiscoveredItems(job: job.id, generation: 0, items: S03.discovered((start..<(start + size)).map { S19a.facts($0).relativePath }))
            start += size
        }
        try await store.finishDiscovery(job: job.id, generation: 0)
        var photos: [(variant: VariantID, asset: AssetID)] = []
        var after: Int64?
        while true {
            let items = try await store.pendingItems(job: job.id, after: after, limit: 32)
            guard let last = items.last else { break }
            after = last.ordinal
            var chunk: [ImportItemResult] = []
            for item in items {
                let index = Int(item.ordinal)
                let facts = S19a.facts(index)
                let assetID = AssetID()
                // As S19a.registration since batch B1-E: a rendered type has the rendered baseline (S19d-1, ADR-047).
                let rendered = facts.typeIdentifier == "public.jpeg"
                let recipe = try RecipeEncoder.encode(rendered ? BaselineRecipe(sourceAssetID: assetID, providerConfig: .rendered())
                                                               : BaselineRecipe(sourceAssetID: assetID))
                let hash = S03.digest(seed: index + 100_000)
                let key = S03.digest(seed: index + 500_000)
                let intent = ImportRegistrationIntent(jobID: job.id, ordinal: item.ordinal, mode: job.intent.mode, sourceHash: hash, locationKey: key)
                let metadata = SourceImageMetadata(
                    width: 6960, height: 4640, orientation: 1, orientationInvalid: false, captureTime: facts.captureTime, captureOffset: nil,
                    make: facts.make, model: facts.model, lensModel: facts.lens, lensMake: nil, focalLength: facts.focalLength, fNumber: 5.6,
                    exposureTime: 0.0025, iso: facts.iso, typeIdentifier: facts.typeIdentifier, mediaKind: rendered ? .rendered : .raw
                )
                let registration = ImportRegistration(
                    ordinal: item.ordinal, commandID: item.commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent),
                    assetID: assetID, variantID: VariantID(), revisionID: RevisionID(), historyEventID: HistoryEventID(),
                    locationID: AssetLocationID(), locationRootID: job.source.rootID, locationRelativePath: item.relativePath,
                    locationFacts: SourceReadFacts(byteLength: 1000 + Int64(index), modificationNanoseconds: 1, volumeUUID: "TEST-VOLUME", locationKey: key, contentHash: hash),
                    sourceHash: hash, sourceLocationKey: key, metadata: metadata,
                    metadataJSON: try AssetMetadataEncoding.encode(metadata, originalFileName: (item.relativePath as NSString).lastPathComponent),
                    recipe: recipe, recipeHash: try sha256(recipe), transferDetail: "referenced"
                )
                photos.append((registration.variantID, assetID))
                chunk.append(.imported(registration))
            }
            _ = try await store.commitImportResults(job: job.id, generation: 0, results: chunk)
        }
        try await store.completeImportJob(job: job.id, generation: 0)
        return photos
    }

    /// Flag, rating and label batches over pseudo-random halves of the catalog until about
    /// `revisions` revisions exist, then an Exposure edit with a 0.5–16 KB recipe on
    /// `largePercent` of the variants (their head row then overflows its page).
    static func addHistory(_ store: GRDBCatalogStore, photos: [(variant: VariantID, asset: AssetID)], revisions: Int, largePercent: Int) async throws -> [Int] {
        let labels: [ColorLabel] = [.red, .yellow, .green, .blue, .purple, .none]
        let picks: [Pick] = [.picked, .rejected, .unflagged]
        let large = photos.indices.filter { $0 % 100 < largePercent }
        let batches = max(0, (revisions - photos.count - large.count) / max(1, photos.count / 2))
        for batch in 0..<batches {
            let targets = photos.indices
                .filter { (((UInt64($0) &+ 1) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(batch) &* 0xBF58_476D_1CE4_E5B9) >> 40) % 2 == 0 }
                .map { photos[$0].variant }
            let value: MetadataValue = switch batch % 3 {
            case 0: .rating(Rating.all[1 + (batch / 3) % 5])
            case 1: .pick(picks[(batch / 3) % 3])
            default: .colorLabel(labels[(batch / 3) % 6])
            }
            for chunk in try await S05a.setChunks(store, value, targets, size: 500) {
                _ = try await store.commitMetadataChunk(chunk)
            }
        }
        var sizes: [Int] = []
        for slice in stride(from: 0, to: large.count, by: 500).map({ Array(large[$0..<min($0 + 500, large.count)]) }) {
            let heads = try await S05a.heads(store, slice.map { photos[$0].variant })
            for index in slice {
                let head = try #require(heads[photos[index].variant])
                // 4…128 padding references of about 125 bytes each: 0.5–16 KB of recipe.
                let references = 4 + (index &* 2_654_435_761) % 125
                let artifacts = (0..<references).map { CommittedArtifact(hash: S03.digest(seed: $0 + 9_000_000), byteLength: 1024, formatID: "test.padding", formatVersion: 1, role: "padding") }
                let recipe = DevelopRecipe(
                    sourceAssetID: photos[index].asset, providerConfig: .pinned(providerID: S05.pin.providerID, decoderVersion: S05.pin.decoderVersion),
                    exposure: try ExposureValue(hundredths: 10 + index % 300),
                    acceptedArtifacts: artifacts.map { AcceptedArtifactReference(hash: $0.hash, role: $0.role, formatID: $0.formatID, formatVersion: $0.formatVersion) }
                )
                let bytes = try RecipeEncoder.encode(recipe)
                sizes.append(bytes.count)
                let revision = RevisionID()
                let intent = try CanonicalJSON.encode(S05.EditIntent(
                    base: head.head, expectedGeneration: head.generation.rawValue, hundredths: 10 + index % 300, newRevision: revision,
                    variant: photos[index].variant
                ))
                _ = try await store.commitRevision(RevisionCommit(
                    commandID: CommandID(), kind: EditCommandKind.exposure, intent: intent, variantID: photos[index].variant,
                    baseRevisionID: head.head, expectedGeneration: head.generation, newRevisionID: revision, historyEventID: HistoryEventID(),
                    action: .edit, label: "Exposure", recipe: bytes, recipeHash: try sha256(bytes), artifacts: artifacts
                ))
            }
        }
        return sizes
    }

    // MARK: Measurement

    struct Timing {
        let rows: Int
        let digest: String
        let p50: Double
        let p95: Double
        let maximum: Double
        let plan: String
    }

    static func measure(_ queue: DatabaseQueue, sql: String, arguments: StatementArguments, iterations: Int) async throws -> Timing {
        let plan = try await queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments).map { row -> String in row["detail"] }.joined(separator: " | ")
        }
        var samples: [Double] = []
        var ids: [Data] = []
        let clock = ContinuousClock()
        for iteration in 0..<(iterations + 3) {
            let start = clock.now
            ids = try await queue.read { db in try Data.fetchAll(db, sql: sql, arguments: arguments) }
            // The first three runs warm the page cache and the statement cache.
            if iteration >= 3 { samples.append(milliseconds(clock.now - start)) }
        }
        samples.sort()
        var joined = Data(capacity: ids.count * 16)
        for id in ids { joined.append(id) }
        return Timing(rows: ids.count, digest: try sha256(joined).hex, p50: percentile(samples, 0.5), p95: percentile(samples, 0.95),
                      maximum: samples.last ?? 0, plan: plan)
    }

    /// Five 500-photo rating batches through the production store (each changes every target);
    /// the median commit time in milliseconds, or the reason it could not be measured.
    static func writeOverhead(_ package: URL) async -> [String: Any] {
        do {
            let paths = try CatalogPackagePaths(packageURL: package)
            let lease = try TestLease(paths: paths)
            defer { lease.release() }
            let store = try #require(try await GRDBCatalogStoreFactory().openCatalog(in: paths, request: .writable, lease: lease) as? GRDBCatalogStore)
            let targets = Array(try await store.variantIDsInDisplayOrder().prefix(500))
            guard !targets.isEmpty else { return ["measured": false, "reason": "no photos"] }
            var samples: [Double] = []
            let clock = ContinuousClock()
            // 5, then 4/5 alternating: from the second batch on every target changes.
            for (index, stars) in [5, 4, 5, 4, 5, 4].enumerated() {
                let chunk = try await S05a.setChunk(store, .rating(try Rating(stars)), targets)
                let start = clock.now
                let acknowledgement = try await store.commitMetadataChunk(chunk)
                let elapsed = milliseconds(clock.now - start)
                let applied = acknowledgement.result.items.filter { $0.status == .applied }.count
                if index > 0, applied == targets.count { samples.append(elapsed) }
            }
            try await store.close()
            samples.sort()
            return ["measured": true, "targets": targets.count, "batches": samples.count, "medianMs": percentile(samples, 0.5), "maxMs": samples.last ?? 0]
        } catch {
            return ["measured": false, "reason": "\(((error as Any) as? PhotoError)?.code.rawValue ?? "error")"]
        }
    }

    @Test("C5a-11: plain join (J), covering indexes (I) and mirror (M) at catalog scale; same IDs, recorded plans and timings",
          .enabled(if: enabled), .timeLimit(.minutes(60)))
    func measure() async throws {
        let workspace = try TestWorkspace("s19a-measure")
        let iterations = Self.setting("TR_S19A_MEASURE_ITERATIONS", 40)
        var source: [String: Any] = [:]
        let base = workspace.url("J.trcat", directory: true)
        if let given = Self.environment["TR_S19A_MEASURE_PACKAGE"], !given.isEmpty {
            // A copy of the given catalog (APFS clone); the given package is never opened.
            try FileManager.default.copyItem(at: URL(fileURLWithPath: given, isDirectory: true), to: base)
            source = ["kind": "copy of a given catalog (the RU-9 clone catalog is the decision input; C2-scale, not C2 qualification)"]
        } else {
            let variants = Self.setting("TR_S19A_MEASURE_VARIANTS", 10_000)
            let revisions = Self.setting("TR_S19A_MEASURE_REVISIONS", 300_000)
            let largePercent = min(100, max(0, Self.setting("TR_S19A_MEASURE_LARGE_PERCENT", 50)))
            let (paths, lease) = try workspace.makePackage("J")
            let store = try await createCatalog(in: paths, lease: lease)
            let clock = ContinuousClock()
            let start = clock.now
            let photos = try await Self.importPhotos(store, count: variants)
            let sizes = try await Self.addHistory(store, photos: photos, revisions: revisions, largePercent: largePercent).sorted()
            try await store.close()
            lease.release()
            source = [
                "kind": "SYNTHETIC diagnostic fixture built through the production import, metadata.set and edit commands (never qualifying)",
                "requestedVariants": variants, "requestedRevisions": revisions, "largeRecipePercent": largePercent,
                "largeRecipeBytes": ["count": sizes.count, "min": sizes.first ?? 0, "median": sizes.isEmpty ? 0 : sizes[sizes.count / 2], "max": sizes.last ?? 0],
                "buildSeconds": Self.milliseconds(clock.now - start) / 1000,
            ]
        }
        // Three copies: J as it is, I with the covering indexes, M with the mirror.
        var packages: [String: URL] = ["J": base]
        for (name, ddl) in [("I", S19aCandidates.indexDDL), ("M", S19aCandidates.mirrorDDL)] {
            let copy = workspace.url("\(name).trcat", directory: true)
            try FileManager.default.copyItem(at: base, to: copy)
            let queue = try DatabaseQueue(path: copy.appending(path: "catalog.sqlite").path(percentEncoded: false))
            try await queue.write { db in try db.execute(sql: ddl) }
            try await queue.writeWithoutTransaction { db in _ = try db.checkpoint(.truncate) }
            try queue.close()
            packages[name] = copy
        }

        var facts: [String: Any] = [:]
        var results: [[String: Any]] = []
        let factNames = ["variants", "revisions", "headRowsOver4000Bytes", "pageSize", "pageCount", "schemaVersion"]
        var worst: [String: Double] = ["J": 0, "I": 0, "M": 0]
        var plansAsExpected = true
        let cases = try Self.cases()
        var queues: [String: DatabaseQueue] = [:]
        for (name, package) in packages {
            queues[name] = try DatabaseQueue(path: package.appending(path: "catalog.sqlite").path(percentEncoded: false))
        }
        if let queue = queues["J"] {
            let version = try await queue.read { db in try String.fetchOne(db, sql: "SELECT sqlite_version()") ?? "unknown" }
            let counts = try await queue.read { db in
                [
                    try Int.fetchOne(db, sql: "SELECT count(*) FROM variants") ?? -1,
                    try Int.fetchOne(db, sql: "SELECT count(*) FROM revisions") ?? -1,
                    try Int.fetchOne(db, sql: """
                        SELECT count(*) FROM variants v JOIN revisions r ON r.revision_id = v.head_revision WHERE length(r.recipe) > 4000
                        """) ?? -1,
                    try Int.fetchOne(db, sql: "PRAGMA page_size") ?? -1,
                    try Int.fetchOne(db, sql: "PRAGMA page_count") ?? -1,
                    try Int.fetchOne(db, sql: "SELECT schema_version FROM catalog_info") ?? -1,
                ]
            }
            facts["sqliteVersion"] = version
            for (name, value) in zip(factNames, counts) { facts[name] = value }
        }
        for measured in cases {
            let query = try LibraryRuleCompiler.compile(measured.request, schema: LibraryQuerySchema())
            let arguments = GRDBCatalogStore.statementArguments(query.arguments)
            var entry: [String: Any] = ["case": measured.id, "decides": measured.decides]
            var digests = Set<String>()
            for name in ["J", "I", "M"] {
                let queue = try #require(queues[name])
                let sql = switch name {
                case "I": S19aCandidates.indexSQL(query.sql)
                case "M": S19aCandidates.mirrorSQL(query.sql)
                default: query.sql
                }
                let timing = try await Self.measure(queue, sql: sql, arguments: arguments, iterations: iterations)
                digests.insert("\(timing.rows):\(timing.digest)")
                entry[name] = ["rows": timing.rows, "p50Ms": timing.p50, "p95Ms": timing.p95, "maxMs": timing.maximum, "plan": timing.plan]
                if measured.decides { worst[name] = max(worst[name] ?? 0, timing.p95) }
                if name == "I", measured.id.hasPrefix("Q2"), !timing.plan.contains("COVERING INDEX revisions_state") { plansAsExpected = false }
                if name == "I", measured.id.hasPrefix("Q3"), !timing.plan.contains("COVERING INDEX revisions_variant_hash") { plansAsExpected = false }
                if name == "M", measured.decides, timing.plan.contains("revisions") { plansAsExpected = false }
            }
            #expect(digests.count == 1, "J, I and M return the same IDs in the same order: \(measured.id)")
            if measured.id == "Q2 rating >= 3", let queue = queues["I"] {
                // What the planner does with the index present but not named (see S19aCandidates).
                let unhinted = query.sql
                entry["I planner's own choice without INDEXED BY"] = try await queue.read { db in
                    try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + unhinted, arguments: arguments).map { row -> String in row["detail"] }
                        .joined(separator: " | ")
                }
            }
            results.append(entry)
        }
        for queue in queues.values { try queue.close() }
        #expect(plansAsExpected, "(I) reads its covering indexes and (M) never reads revisions for the deciding cases")

        var writes: [String: Any] = [:]
        for name in ["J", "I", "M"] {
            writes[name] = await Self.writeOverhead(try #require(packages[name]))
        }
        let worstJ = worst["J"] ?? 0
        let worstI = worst["I"] ?? 0
        let worstM = worst["M"] ?? 0
        let verdict: String
        if worstJ <= Self.readerBudgetMs {
            verdict = "no migration demanded: (J) meets the \(Int(Self.readerBudgetMs)) ms reader budget in every deciding case"
        } else if worstI <= Self.adoptionThresholdMs {
            verdict = "adopt (I) the covering indexes as migration v8: its worst p95 is within \(Int(Self.adoptionThresholdMs)) ms"
        } else {
            verdict = "adopt (M) the mirror as migration v8: (I) misses \(Int(Self.adoptionThresholdMs)) ms in some deciding case"
        }
        let report: [String: Any] = [
            "schemaVersion": 1, "tool": "Packages/PhotoCore/Tests/PhotoCatalogTests/S19aQueryMeasurement.swift",
            "question": "S05a C5a-11: how the grid reads head state at catalog scale",
            "source": source, "facts": facts, "iterationsPerCase": iterations,
            "testBuild": Self.environment["TR_S19A_MEASURE_BUILD"] ?? "debug (swift test default)",
            "method": "warm reads (three discarded runs) of the production compiler's statement on a plain connection to each copy; "
                + "(I) names the covering index in the head join (INDEXED BY); (M) rewrites the head join and the first-revision "
                + "subqueries to the mirror; wall time of the whole ID fetch",
            "candidateDDL": ["I": S19aCandidates.indexDDL, "M": S19aCandidates.mirrorDDL],
            "candidateJoins": ["I": S19aCandidates.indexedJoin, "M": S19aCandidates.mirrorJoin],
            "cases": results, "worstDecidingP95Ms": ["J": worstJ, "I": worstI, "M": worstM],
            "writeOverhead500PhotoBatch": writes,
            "predeclaredRule": "No migration unless measurement demands one. If (J) misses the reader budget (50 ms p95, S19 brief 3.4): "
                + "the covering index if its p95 is <= 25 ms for every Q2/Q3/Q10 case, otherwise the mirror. The decision is made on the real "
                + "RU-9 clone catalog; a synthetic fixture is a diagnostic.",
            "verdictByTheRule": verdict,
            "migrationNumberIfNeeded": 8,
        ]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        // Outside the disposable workspace, which is removed below.
        let fallback = repositoryRoot.appending(path: "TestWork/S19a/s19a-query-measurement.json")
        let output = Self.environment["TR_S19A_MEASURE_OUT"].map { URL(fileURLWithPath: $0) } ?? fallback
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: output, options: .atomic)
        print("S19a measurement: \(verdict); worst deciding p95 ms J=\(worstJ) I=\(worstI) M=\(worstM); report at \(output.lastPathComponent)")
        if Self.environment["TR_S19A_MEASURE_KEEP"] != "1" { workspace.remove() }
    }
}
