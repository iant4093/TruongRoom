import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for the S19a query tests: a real catalog created by the production factory, filled
/// through the production import, metadata-batch and edit paths with **varied** synthetic facts
/// (capture times with ties and unknowns, cameras, lenses, ISO, focal lengths, file types, mixed
/// case file names, flags, ratings, labels, edits, an undone edit, offline originals), and an
/// in-Swift reference evaluator of rules and sort orders that shares no code with the compiler.
/// Synthetic rows are a diagnostic (document 14): the real-use scenarios compare the app's
/// displayed list with the independent Python oracle (V94) on real photos.
enum S19a {
    static let baseCaptureTime: Int64 = 1_750_000_000_000
    /// The spacing of the fixture's five capture times (one day, in milliseconds).
    static let captureStep: Int64 = 86_400_000

    // MARK: Synthetic photo facts

    struct Facts {
        let relativePath: String
        let captureTime: Int64?
        let make: String?
        let model: String?
        let lens: String?
        let iso: Int?
        let focalLength: Double?
        let typeIdentifier: String
    }

    /// Canonically equivalent spellings (macOS file names are often decomposed): the same name
    /// precomposed (NFC) and decomposed (NFD).
    static let lumiereNFC = "Lumi\u{E8}re"
    static let lumiereNFD = "Lumie\u{300}re"
    static let objectifNFC = "Objectif Lumi\u{E8}re 50mm"
    static let objectifNFD = "Objectif Lumie\u{300}re 50mm"

    static func facts(_ index: Int) -> Facts {
        let name: String
        switch index % 4 {
        case 0: name = String(format: "IMG_%04d.CR3", index)
        case 1: name = String(format: "img_%04d.cr3", index)
        case 2 where index % 12 == 6: name = "\(lumiereNFC) \(index).CR3"
        case 2 where index % 12 == 10: name = "\(lumiereNFD) \(index).CR3"
        case 2: name = String(format: "DSC%04d.NEF", index)
        default: name = "Photo \(index).dng"
        }
        let models: [String?] = ["Canon EOS R7", "NIKON Z 6", nil]
        let lenses: [String?] = ["RF100-400mm F5.6-8 IS USM", "RF-S18-150mm F3.5-6.3 IS STM", nil, "NIKKOR Z 24-70mm f/4 S"]
        // Every seventh photo from 3 has the same lens in one of the two spellings.
        let lens: String? = index % 7 == 3 ? (index % 14 == 3 ? objectifNFC : objectifNFD) : lenses[index % 4]
        let isos: [Int?] = [100, 400, 3200, nil, 12800]
        let focals: [Double?] = [18, 35.5, 100, nil, 400, 24]
        return Facts(
            relativePath: "set\(index % 3)/\(name)",
            // Ties (five values) and unknown capture times (every seventh). Batch B1-E: the five values are a day apart (they
            // were a second apart), so the Date column has several values as countsAndRules requires; the order is unchanged.
            captureTime: index % 7 == 0 ? nil : baseCaptureTime + Int64(index % 5) * captureStep,
            // model nil and make set: the camera is the make; both nil: no camera.
            make: index % 6 == 5 ? nil : "Canon",
            model: models[index % 3], lens: lens, iso: isos[index % 5], focalLength: focals[index % 6],
            typeIdentifier: index % 5 == 0 ? "com.adobe.raw-image" : (index % 11 == 3 ? "public.jpeg" : "com.canon.cr3-raw-image")
        )
    }

    static func registration(_ item: PendingImportItem, job: S03.Job, workspace: TestWorkspace, index: Int) throws -> ImportRegistration {
        let photo = facts(index)
        let assetID = AssetID()
        // Batch B1-E (S19a x S19d-1): a photo whose recorded ImageIO type is a rendered one (public.jpeg here) is a rendered
        // photo since S19d-1: its baseline names the rendered provider (ADR-047), as the import writes it; V23 checks the pair.
        let rendered = photo.typeIdentifier == "public.jpeg"
        let recipe = try RecipeEncoder.encode(rendered ? BaselineRecipe(sourceAssetID: assetID, providerConfig: .rendered())
                                                       : BaselineRecipe(sourceAssetID: assetID))
        let hash = S03.digest(seed: index + 100_000)
        let key = S03.digest(seed: index + 500_000)
        let intent = ImportRegistrationIntent(jobID: job.id, ordinal: item.ordinal, mode: job.intent.mode, sourceHash: hash, locationKey: key)
        let metadata = SourceImageMetadata(
            width: 6960, height: 4640, orientation: 1, orientationInvalid: false, captureTime: photo.captureTime, captureOffset: nil,
            make: photo.make, model: photo.model, lensModel: photo.lens, lensMake: nil, focalLength: photo.focalLength, fNumber: 5.6,
            exposureTime: 0.0025, iso: photo.iso, typeIdentifier: photo.typeIdentifier, mediaKind: rendered ? .rendered : .raw
        )
        return ImportRegistration(
            ordinal: item.ordinal, commandID: item.commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent),
            assetID: assetID, variantID: VariantID(), revisionID: RevisionID(), historyEventID: HistoryEventID(),
            locationID: AssetLocationID(), locationRootID: job.source.rootID, locationRelativePath: item.relativePath,
            locationFacts: SourceReadFacts(byteLength: 1000 + Int64(index), modificationNanoseconds: 1, volumeUUID: "TEST-VOLUME", locationKey: key, contentHash: hash),
            sourceHash: hash, sourceLocationKey: key, metadata: metadata,
            metadataJSON: try AssetMetadataEncoding.encode(metadata, originalFileName: (item.relativePath as NSString).lastPathComponent),
            recipe: recipe, recipeHash: try S03.sha256(recipe, workspace: workspace), transferDetail: "referenced"
        )
    }

    /// A new catalog with `count` photos imported in jobs of 32 (the production import path).
    /// `photos[i]` has the facts of index `i`.
    static func catalog(_ name: String, photos count: Int) async throws -> S05.Catalog {
        let workspace = try TestWorkspace(name)
        let (paths, lease) = try workspace.makePackage()
        let catalogID = CatalogID()
        let store = try await createCatalog(in: paths, lease: lease, id: catalogID)
        try JSONSerialization.data(withJSONObject: ["catalogID": catalogID.description, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        var registrations: [ImportRegistration] = []
        var first = 0
        while first < count {
            let size = min(32, count - first)
            let job = try await S03.startJob(store, name: "source\(first / 32)", workspace: workspace)
            let items = try await S03.discoverAndRun(store, job, paths: (first..<(first + size)).map { facts($0).relativePath })
            #expect(items.count == size)
            var chunk: [ImportRegistration] = []
            for item in items { chunk.append(try registration(item, job: job, workspace: workspace, index: first + Int(item.ordinal))) }
            _ = try await store.commitImportResults(job: job.id, generation: 0, results: chunk.map { .imported($0) })
            try await store.completeImportJob(job: job.id, generation: 0)
            registrations += chunk
            first += size
        }
        return S05.Catalog(workspace: workspace, paths: paths, lease: lease, store: store, photos: registrations)
    }

    /// The recipe of an Exposure edit of photo `index`: nil for a camera RAW photo (S05.edit's own, pinned), and for a rendered
    /// one (public.jpeg) the rendered provider's recipe, as Develop writes it (S19d-1: a variant never mixes provider kinds,
    /// V33; batch B1-E).
    static func editRecipe(_ c: S05.Catalog, index: Int, hundredths: Int) throws -> Data? {
        guard facts(index).typeIdentifier == "public.jpeg" else { return nil }
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: c.photos[index].assetID, providerConfig: .rendered()), exposure: .zero)
        return try RecipeEncoder.encode(base.with(exposure: try ExposureValue(hundredths: hundredths)))
    }

    /// Flags, ratings, labels, edits, one undone edit and offline originals, all through the
    /// production commands (except availability, which only a later slice's command changes).
    static func mark(_ c: S05.Catalog) async throws {
        let indices = Array(c.photos.indices)
        func variants(_ predicate: (Int) -> Bool) -> [VariantID] { indices.filter(predicate).map { c.variants[$0] } }
        func set(_ value: MetadataValue, _ targets: [VariantID]) async throws {
            guard !targets.isEmpty else { return }
            _ = try await c.store.commitMetadataChunk(try await S05a.setChunk(c.store, value, targets))
        }
        try await set(.rating(try Rating(3)), variants { $0 % 2 == 0 })
        try await set(.rating(try Rating(5)), variants { $0 % 10 == 0 })
        try await set(.rating(try Rating(1)), variants { $0 % 9 == 4 })
        try await set(.pick(.picked), variants { $0 % 3 == 0 })
        try await set(.pick(.rejected), variants { $0 % 8 == 1 })
        try await set(.colorLabel(.red), variants { $0 % 4 == 0 })
        try await set(.colorLabel(.blue), variants { $0 % 9 == 0 })
        try await set(.colorLabel(.purple), variants { $0 % 13 == 5 })
        // Exposure edits (the head recipe differs from the baseline): every fifth photo from 2.
        for index in indices where index % 5 == 2 {
            let head = try #require(try await S05a.heads(c.store, [c.variants[index]])[c.variants[index]])
            _ = try await c.store.commitRevision(try S05.edit(c, photo: index, base: head.head, generation: head.generation.rawValue, hundredths: 10 + index % 40,
                                                              recipeBytes: try editRecipe(c, index: index, hundredths: 10 + index % 40)))
        }
        // One edit undone again: the head is the pre-edit revision, so the photo is unedited.
        if let index = indices.first(where: { $0 % 5 == 3 }) {
            let head = try #require(try await S05a.heads(c.store, [c.variants[index]])[c.variants[index]])
            let edit = try await c.store.commitRevision(try S05.edit(c, photo: index, base: head.head, generation: head.generation.rawValue, hundredths: 50,
                                                                     recipeBytes: try editRecipe(c, index: index, hundredths: 50)))
            _ = try await c.store.moveHead(try S05.move(c, photo: index, .undo, from: edit.revisionID, to: head.head, generation: edit.generation.rawValue))
        }
        // A flag after an edit keeps the photo edited (the metadata revision copies the recipe).
        if let index = indices.first(where: { $0 % 5 == 2 }) {
            try await set(.pick(.picked), [c.variants[index]])
        }
        let offline = variants { $0 % 6 == 1 }.map { S05a.blobLiteral($0) }.joined(separator: ",")
        let missing = variants { $0 % 17 == 2 }.map { S05a.blobLiteral($0) }.joined(separator: ",")
        try await c.store.pool.write { db in
            for (state, list) in [("offline", offline), ("missing", missing)] where !list.isEmpty {
                try db.execute(sql: """
                    UPDATE asset_locations SET availability = '\(state)'
                    WHERE asset_id IN (SELECT asset_id FROM variants WHERE variant_id IN (\(list)))
                    """)
            }
        }
    }

    // MARK: Reference evaluator (test-side; shares nothing with LibraryRuleCompiler)

    struct Row {
        let variant: VariantID
        let variantBytes: [UInt8]
        let assetBytes: [UInt8]
        let captureTime: Int64?
        let camera: String?
        let lens: String?
        let iso: Int?
        let focalLength: Double?
        let fileType: LibraryFileType
        let fileName: String
        let availability: LocationAvailability
        let pick: Int
        let rating: Int
        let label: ColorLabel
        let edited: Bool
        let headSequence: Int64
        let firstSequence: Int64
    }

    /// Every variant's facts, read with plain test-side SQL (columns only; no rule logic).
    static func rows(_ store: GRDBCatalogStore) async throws -> [Row] {
        try await store.pool.read { db in
            try GRDB.Row.fetchAll(db, sql: """
                SELECT v.variant_id, a.asset_id, a.capture_time, a.metadata, l.relative_path, l.availability,
                       r.pick, r.rating, r.color_label, r.recipe_hash, r.sequence,
                       (SELECT b.recipe_hash FROM revisions b WHERE b.variant_id = v.variant_id AND b.parent_revision IS NULL) AS base_hash,
                       (SELECT min(b.sequence) FROM revisions b WHERE b.variant_id = v.variant_id) AS first_sequence
                FROM variants v JOIN assets a ON a.asset_id = v.asset_id
                JOIN asset_locations l ON l.asset_id = a.asset_id AND l.is_primary = 1
                JOIN revisions r ON r.revision_id = v.head_revision
                """).map { row in
                let metadata = try JSONSerialization.jsonObject(with: row["metadata"] as Data) as? [String: Any] ?? [:]
                let type: LibraryFileType = switch (metadata["typeIdentifier"] as? String) ?? "" {
                case "com.adobe.raw-image": .dng
                case "public.jpeg": .jpeg
                case "public.heic", "public.heif": .heif
                case "public.tiff": .tiff
                case "public.png": .png
                default: .raw
                }
                let variant: Data = row["variant_id"]
                let asset: Data = row["asset_id"]
                let path: String = row["relative_path"]
                let head: Data = row["recipe_hash"]
                let base: Data = row["base_hash"]
                return Row(
                    variant: try VariantID(networkOrderBytes: variant), variantBytes: [UInt8](variant), assetBytes: [UInt8](asset),
                    captureTime: row["capture_time"], camera: (metadata["model"] as? String) ?? (metadata["make"] as? String),
                    lens: metadata["lensModel"] as? String, iso: metadata["iso"] as? Int, focalLength: (metadata["focalLength"] as? NSNumber)?.doubleValue,
                    fileType: type, fileName: String(path.split(separator: "/").last ?? ""),
                    availability: LocationAvailability(rawValue: row["availability"]) ?? .missing,
                    pick: row["pick"], rating: row["rating"], label: ColorLabel(rawValue: row["color_label"]) ?? .none,
                    edited: head != base, headSequence: row["sequence"], firstSequence: row["first_sequence"]
                )
            }
        }
    }

    static func asciiLower(_ text: String) -> [UInt8] {
        text.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }
    }

    /// The position of `needle` in `haystack` (bytes), or nil.
    static func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, needle.count <= haystack.count else { return nil }
        for start in 0...(haystack.count - needle.count) where Array(haystack[start..<(start + needle.count)]) == needle { return start }
        return nil
    }

    /// The bytes of a user text's NFC and NFD forms: a stored value matches either (canonically
    /// equivalent spellings are equal; a value mixing both forms inside itself is not matched).
    static func forms(_ text: String) -> [[UInt8]] {
        [Array(text.precomposedStringWithCanonicalMapping.utf8), Array(text.decomposedStringWithCanonicalMapping.utf8)]
    }

    static func matches(_ condition: LibraryCondition, _ row: Row) -> Bool {
        func name(_ value: String?, _ condition: LibraryNameCondition) -> Bool {
            guard let value else {
                if case .empty(let empty) = condition { return empty }
                return false
            }
            let bytes = Array(value.utf8)
            switch condition {
            case .equals(let text): return forms(text).contains(bytes)
            case .anyOf(let texts): return texts.contains { forms($0).contains(bytes) }
            case .empty(let empty): return !empty
            }
        }
        switch condition {
        case .pick(let pick): return row.pick == pick.rawValue
        case .rating(.equal, let rating): return row.rating == rating.stars
        case .rating(.atLeast, let rating): return row.rating >= rating.stars
        case .rating(.atMost, let rating): return row.rating <= rating.stars
        case .colorLabel(let labels): return labels.contains(row.label)
        case .edited(let edited): return row.edited == edited
        // S20c: the S19a measurement catalogs have masters only.
        case .virtualCopy(let copy): return !copy
        case .availability(let values): return values.contains(row.availability)
        case .fileType(let types): return types.contains(row.fileType)
        case .camera(let condition): return name(row.camera, condition)
        case .lens(let condition): return name(row.lens, condition)
        case .iso(let lower, let upper): return row.iso.map { $0 >= lower && $0 <= upper } ?? false
        case .focalLength(let lower, let upper): return row.focalLength.map { $0 >= lower && $0 <= upper } ?? false
        case .captureTime(let lower, let upper): return row.captureTime.map { $0 >= lower && $0 <= upper } ?? false
        case .text(let match, let text, let scope):
            let needles = forms(text).map { $0.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 } }
            for candidate in scope {
                let value: String? = switch candidate {
                case .camera: row.camera
                case .filename: row.fileName
                case .lens: row.lens
                // S19c: these reference rows declare no title, caption or keyword (S19cTextScopeTests covers them).
                case .title, .caption, .keywords: nil
                }
                guard let value else { continue }
                for needle in needles {
                    guard let position = find(needle, in: asciiLower(value)) else { continue }
                    if match == .contains || position == 0 { return true }
                }
            }
            return false
        // S19c: these reference rows carry no keywords (the keyword rules have their own tests).
        case .keyword(.anyOf), .keyword(.allOf): return false
        case .keyword(.noneOf): return true
        case .keyword(.empty(let empty)): return empty
        }
    }

    static func matches(_ rule: LibraryRule, _ row: Row) -> Bool {
        let results = rule.rules.map { node -> Bool in
            switch node {
            case .condition(let condition): matches(condition, row)
            case .group(let nested): matches(nested, row)
            }
        }
        switch rule.match {
        case .all: return results.allSatisfy { $0 }
        case .any: return results.contains(true)
        case .none: return !results.contains(true)
        }
    }

    /// -1, 0 or 1; nil (unknown) sorts first.
    static func compare<T: Comparable>(_ a: T?, _ b: T?) -> Int {
        switch (a, b) {
        case (nil, nil): 0
        case (nil, _): -1
        case (_, nil): 1
        case (let a?, let b?): a < b ? -1 : (a > b ? 1 : 0)
        }
    }

    static func compareBytes(_ a: [UInt8], _ b: [UInt8]) -> Int {
        a.lexicographicallyPrecedes(b) ? -1 : (b.lexicographicallyPrecedes(a) ? 1 : 0)
    }

    static let labelRank: [ColorLabel: Int] = [.none: 0, .red: 1, .yellow: 2, .green: 3, .blue: 4, .purple: 5]

    /// The expected displayed order of a request.
    static func expected(_ request: LibraryQueryRequest, _ rows: [Row]) -> [VariantID] {
        let kept = rows.filter { row in request.rule.map { matches($0, row) } ?? true }
        let sorted = kept.sorted { a, b in
            var keys: [Int] = []
            switch request.sort.key {
            case .captureTime: break
            case .addedOrder: keys.append(compare(a.firstSequence, b.firstSequence))
            case .editOrder: keys.append(compare(a.headSequence, b.headSequence))
            case .fileName:
                keys.append(compareBytes(asciiLower(a.fileName), asciiLower(b.fileName)))
                keys.append(compareBytes(Array(a.fileName.utf8), Array(b.fileName.utf8)))
            case .fileType: keys.append(compareBytes(Array(a.fileType.rawValue.utf8), Array(b.fileType.rawValue.utf8)))
            case .rating: keys.append(compare(a.rating, b.rating))
            case .pick: keys.append(compare(a.pick, b.pick))
            case .colorLabel: keys.append(compare(labelRank[a.label], labelRank[b.label]))
            }
            keys.append(compare(a.captureTime, b.captureTime))
            keys.append(compareBytes(a.assetBytes, b.assetBytes))
            keys.append(compareBytes(a.variantBytes, b.variantBytes))
            return (keys.first { $0 != 0 } ?? 0) < 0
        }
        let ids = sorted.map(\.variant)
        return request.sort.ascending ? ids : ids.reversed()
    }

    // MARK: Seeded random rules

    static func randomCondition(_ rng: inout SeededGenerator) -> LibraryCondition {
        func pick<T>(_ values: [T]) -> T { values[Int(rng.next() % UInt64(values.count))] }
        func subset<T: Hashable>(_ values: [T]) -> Set<T> {
            var result = Set<T>()
            for value in values where rng.next() % 2 == 0 { result.insert(value) }
            if result.isEmpty { result.insert(pick(values)) }
            return result
        }
        let names = ["Canon EOS R7", "NIKON Z 6", "Canon", "canon eos r7", "RF100-400mm F5.6-8 IS USM", "NIKKOR Z 24-70mm f/4 S", "Nothing",
                     objectifNFC, objectifNFD]
        let texts = ["img", "IMG_00", "dsc", ".cr3", "canon", "RF", "z 24", "Photo ", "0042", "1", "é", "%", "_", "set", lumiereNFC, lumiereNFD,
                     "LUMI\u{C8}RE", "objectif lumie\u{300}"]
        switch rng.next() % 14 {
        case 0: return .pick(pick(Pick.allCases))
        case 1: return .rating(pick(LibraryRatingComparison.allCases), Rating.all[Int(rng.next() % 6)])
        case 2: return .colorLabel(subset(ColorLabel.allCases))
        case 3: return .edited(rng.next() % 2 == 0)
        case 4: return .availability(subset(LocationAvailability.allCases))
        case 5: return .fileType(subset(LibraryFileType.allCases))
        case 6: return .camera(.equals(pick(names)))
        case 7: return .camera(rng.next() % 2 == 0 ? .anyOf(subset(names)) : .empty(rng.next() % 2 == 0))
        case 8: return .lens(rng.next() % 2 == 0 ? .equals(pick(names)) : .empty(rng.next() % 2 == 0))
        case 9:
            let lower = Int(rng.next() % 4000)
            return .iso(lower: lower, upper: lower + Int(rng.next() % 13000))
        case 10:
            let lower = Double(rng.next() % 120) / 2
            return .focalLength(lower: lower, upper: lower + Double(rng.next() % 800) / 2)
        case 11:
            let lower = baseCaptureTime + Int64(rng.next() % 5) * captureStep - captureStep / 2
            return .captureTime(lower: lower, upper: lower + Int64(rng.next() % 4) * captureStep)
        case 12: return .text(.contains, pick(texts), scope: subset(LibraryTextScope.allCases))
        default: return .text(.startsWith, pick(texts), scope: subset(LibraryTextScope.allCases))
        }
    }

    static func randomRule(_ rng: inout SeededGenerator, depth: Int = 1) -> LibraryRule {
        var nodes: [LibraryRuleNode] = []
        let count = Int(rng.next() % 4) + (depth == 1 ? 1 : 0)
        for _ in 0..<count {
            if depth < 3, rng.next() % 4 == 0 {
                nodes.append(.group(randomRule(&rng, depth: depth + 1)))
            } else {
                nodes.append(.condition(randomCondition(&rng)))
            }
        }
        return LibraryRule(match: LibraryRuleMatch.allCases[Int(rng.next() % 3)], rules: nodes)
    }
}

/// SplitMix64 (fixed seeds make every failure reproducible).
struct SeededGenerator {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
