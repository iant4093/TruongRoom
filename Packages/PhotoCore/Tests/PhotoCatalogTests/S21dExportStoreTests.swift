import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// S21d store tests (S21 brief 6.2 T21-12, T21-13; D3, D5, D7, D8) on migration v6 with the S21
/// amendment — no migration: a fan-out job's items carry their own root and subfolder; names are
/// reserved per `<subpath>/<name>`; "same folder as original" grants are one row per source root,
/// revocable in place; exported outputs are recognised for Synchronize Folder. Plus the strict
/// preset codec (T21-10 mapping half).
@Suite("S21d export store: locations, fan-out names, grants, exported files, preset codec", .serialized)
struct S21dExportStoreTests {
    static let rootA = try! OutputRootID(string: "0e000000-0000-4000-8000-0000000000a1")

    static func plan(_ catalog: S05.Catalog, photo: Int, config: Int, stem: String, root: OutputRootID?, subpath: String?, skipped: Bool = false,
                     format: ExportFormat = .jpeg) -> ExportItemPlan {
        let registration = catalog.photos[photo]
        return ExportItemPlan(
            variantID: registration.variantID, revisionID: registration.revisionID, recipeHash: registration.recipeHash,
            sourceHash: registration.sourceHash, dependencyHash: S03.digest(seed: 900 + photo), configIndex: config,
            settingsHash: S03.digest(seed: 800 + config), stem: stem, fileExtension: format.fileExtension, skipped: skipped,
            outputRootID: root, outputSubpath: subpath
        )
    }

    static func enqueue(_ catalog: S05.Catalog, plans: [ExportItemPlan], configs: [ExportJobConfig], targets: Int, primary: OutputRootID,
                        newRoots: [NewOutputRoot], occupied: ExportOccupiedNames = ExportOccupiedNames()) async throws -> ExportEnqueueResult {
        let job = JobID()
        let intent = ExportJobIntent(jobID: job, configs: configs, targetCount: targets, outputCount: plans.filter { !$0.skipped }.count,
                                     targetManifestHash: S03.digest(seed: 700), recipeChoice: .currentSaved)
        let bytes = try CanonicalJSON.encode(intent)
        return try await catalog.store.enqueueExport(ExportEnqueue(
            commandID: CommandID(), jobID: job, intent: intent, intentBytes: bytes, intentHash: try S03.sha256(bytes, workspace: catalog.workspace),
            rootID: primary, newRoot: nil, items: plans, occupiedKeys: [], additionalNewRoots: newRoots, occupiedByLocation: occupied
        ))
    }

    static func config(_ index: Int, mode: ExportDestinationMode, root: OutputRootID?, subfolder: String? = nil) -> ExportJobConfig {
        ExportJobConfig(
            index: index, preset: ExportJobPresetReference(id: "00000001-0000-4000-8000-00000000000\(index)", name: "P\(index)"),
            settings: .jpegDefault, destination: ExportJobDestination(mode: mode, rootID: root, name: root == nil ? nil : "A", subfolder: subfolder),
            naming: ExportJobNaming(template: "{originalStem}{variantSuffix}", custom: nil, start: 1)
        )
    }

    static func grant(_ catalog: S05.Catalog, bookmark: [UInt8] = [9, 9]) async throws -> OutputRootRecord {
        try await catalog.store.recordSourceFolderGrant(SourceFolderGrant(
            sourceRootID: catalog.photos[0].locationRootID, bookmark: Data(bookmark), volumeUUID: "TEST-VOLUME", displayName: "Card"
        ))
    }

    @Test("T21-13 / D5: items carry root and subfolder; two configurations writing one name into one folder get -2 in item order")
    func fanOutNames() async throws {
        let catalog = try await S05.catalog("s21d-fanout", photos: 2)
        defer { catalog.workspace.remove() }
        let grant = try await Self.grant(catalog)
        // 2 targets × 3 configurations: config 0 and 1 both write {stem}.jpg into folder A (root);
        // config 2 writes beside the original (the grant), in the original's folder.
        var plans: [ExportItemPlan] = []
        for photo in 0..<2 {
            plans.append(Self.plan(catalog, photo: photo, config: 0, stem: "IMG_\(photo)", root: Self.rootA, subpath: nil))
            plans.append(Self.plan(catalog, photo: photo, config: 1, stem: "IMG_\(photo)", root: Self.rootA, subpath: nil))
            plans.append(Self.plan(catalog, photo: photo, config: 2, stem: "IMG_\(photo)", root: grant.rootID, subpath: "s05/Web"))
        }
        let occupied = ExportOccupiedNames([ExportOutputLocation(rootID: Self.rootA, subpath: nil): [OutputNaming.collisionKey("img_1.JPG")]])
        let result = try await Self.enqueue(
            catalog, plans: plans,
            configs: [Self.config(0, mode: .specific, root: Self.rootA), Self.config(1, mode: .specific, root: Self.rootA),
                      Self.config(2, mode: .sameAsOriginal, root: nil, subfolder: "Web")],
            targets: 2, primary: Self.rootA, newRoots: [S06.newRoot(Self.rootA, name: "A")], occupied: occupied
        )
        #expect(result.summary.counts.total == 6 && result.summary.configCount == 3 && result.summary.destinationName == "3 presets")
        let items = try await S06.items(catalog, result.summary.jobID)
        #expect(items.map(\.configIndex) == [0, 1, 2, 0, 1, 2] && items.map(\.itemID) == [0, 1, 2, 3, 4, 5], "item = target × configs + config")
        #expect(items.map(\.outputName) == ["IMG_0.jpg", "IMG_0-2.jpg", "IMG_0.jpg", "IMG_1-2.jpg", "IMG_1-3.jpg", "IMG_1.jpg"],
                "same folder: -2 in item order; the listing of folder A holds img_1.JPG; the subfolder beside the originals is separate")
        #expect(items.map(\.outputSubpath) == [nil, nil, "s05/Web", nil, nil, "s05/Web"])
        #expect(items[2].outputRootID == grant.rootID && items[0].outputRootID == Self.rootA)
        let locations = Set(try await catalog.store.exportLocations(job: result.summary.jobID))
        #expect(locations == [ExportOutputLocation(rootID: Self.rootA, subpath: nil), ExportOutputLocation(rootID: grant.rootID, subpath: "s05/Web")])
        // Reservations are per <subpath>/<name>.
        let reserved = try await catalog.store.reservedOutputKeys(location: ExportOutputLocation(rootID: grant.rootID, subpath: "s05/Web"),
                                                                    names: ["IMG_0.jpg", "IMG_9.jpg"])
        #expect(reserved == [OutputNaming.collisionKey("IMG_0.jpg", subpath: "s05/Web")])
        // An unsafe subfolder never reaches the catalog.
        let unsafe = await caughtPhotoErrorAsync {
            _ = try await Self.enqueue(catalog, plans: [Self.plan(catalog, photo: 0, config: 0, stem: "x", root: Self.rootA, subpath: "../up")],
                                       configs: [Self.config(0, mode: .specific, root: Self.rootA)], targets: 1, primary: Self.rootA, newRoots: [])
        }
        #expect(unsafe?.code == .invalidInput)
    }

    @Test("D3: one grant row per source root; granting again replaces the bookmark in place; revoke keeps the row; enqueue refuses a revoked grant")
    func grants() async throws {
        let catalog = try await S05.catalog("s21d-grants", photos: 1)
        defer { catalog.workspace.remove() }
        let source = catalog.photos[0].locationRootID
        #expect(try await catalog.store.sourceFolderGrant(sourceRoot: source) == nil)
        let first = try await Self.grant(catalog, bookmark: [1, 1])
        #expect(first.kind == .sourceFolder && first.sourceRootID == source && !first.isRevoked)
        let second = try await Self.grant(catalog, bookmark: [2, 2])
        #expect(second.rootID == first.rootID && second.bookmark == Data([2, 2]), "the same row, a new bookmark")
        #expect(try await S05.count(catalog.store, "output_roots", where: "kind = 'sourceFolder'") == 1)
        #expect(try await catalog.store.revokeSourceFolderGrant(sourceRoot: source))
        #expect(try await catalog.store.revokeSourceFolderGrant(sourceRoot: source) == false, "nothing left to revoke")
        let revoked = try #require(try await catalog.store.sourceFolderGrant(sourceRoot: source))
        #expect(revoked.isRevoked && revoked.bookmark == OutputRootRecord.revokedBookmark)
        let refused = await caughtPhotoErrorAsync {
            _ = try await Self.enqueue(catalog, plans: [Self.plan(catalog, photo: 0, config: 0, stem: "x", root: revoked.rootID, subpath: nil)],
                                       configs: [Self.config(0, mode: .sameAsOriginal, root: nil)], targets: 1, primary: revoked.rootID, newRoots: [])
        }
        #expect(refused?.code == .permissionDenied)
        let regranted = try await Self.grant(catalog, bookmark: [3, 3])
        #expect(regranted.rootID == first.rootID && !regranted.isRevoked)
        #expect(try await S05.count(catalog.store, "commands", where: "kind LIKE 'export.%SourceFolder'") == 4, "three grants and one revoke")
        let roots = try await catalog.store.outputRoots(limit: 10)
        #expect(roots.map(\.kind) == [.sourceFolder])
        let unknown = await caughtPhotoErrorAsync {
            _ = try await catalog.store.recordSourceFolderGrant(SourceFolderGrant(sourceRootID: SourceRootID(), bookmark: Data([1]),
                                                                                  volumeUUID: nil, displayName: "X"))
        }
        #expect(unknown?.code == .invalidInput, "only a source root of this catalog")
    }

    @Test("S21d phase-2 fix: a folder name with combining marks is stored within the table's 255 code points (whole characters), never refused by the table")
    func grantNameCountsCodePoints() async throws {
        let catalog = try await S05.catalog("s21d-grant-name", photos: 1)
        defer { catalog.workspace.remove() }
        // 200 characters, 400 code points: under the old 255-character cut the table's check failed.
        let name = String(repeating: "e\u{301}", count: 200)
        let recorded = try await catalog.store.recordSourceFolderGrant(SourceFolderGrant(
            sourceRootID: catalog.photos[0].locationRootID, bookmark: Data([7]), volumeUUID: nil, displayName: name
        ))
        #expect(recorded.displayName == String(repeating: "e\u{301}", count: 127))
        #expect(recorded.displayName.unicodeScalars.count == 254)
    }

    @Test("D8 / V115: a succeeded output is recognised by name, size and hash (in its folder for a grant); anything else is a new photo")
    func exportedOutputs() async throws {
        let catalog = try await S05.catalog("s21d-exported", photos: 2)
        defer { catalog.workspace.remove() }
        let grant = try await Self.grant(catalog)
        let plans = [Self.plan(catalog, photo: 0, config: 0, stem: "IMG_0", root: grant.rootID, subpath: "s05"),
                     Self.plan(catalog, photo: 1, config: 0, stem: "IMG_1", root: grant.rootID, subpath: "s05")]
        let job = try await Self.enqueue(catalog, plans: plans, configs: [Self.config(0, mode: .sameAsOriginal, root: nil)], targets: 2,
                                         primary: grant.rootID, newRoots: []).summary.jobID
        let generation = try await catalog.store.beginExportJob(job)
        #expect(try await catalog.store.acceptExportOutput(job: job, generation: generation, itemID: 0, attempt: 0, facts: S06.facts(41)))
        _ = try await catalog.store.completeExportOutput(job: job, itemID: 0, note: nil)
        let source = catalog.photos[0].locationRootID
        let candidates = [
            ExportedFileCandidate(sourceRootID: source, relativePath: "s05/img_0.JPG", byteCount: 1000, contentHash: S03.digest(seed: 41)),
            ExportedFileCandidate(sourceRootID: source, relativePath: "other/IMG_0.jpg", byteCount: 1000, contentHash: S03.digest(seed: 41)),
            ExportedFileCandidate(sourceRootID: source, relativePath: "s05/IMG_0.jpg", byteCount: 999, contentHash: S03.digest(seed: 41)),
            ExportedFileCandidate(sourceRootID: source, relativePath: "s05/IMG_1.jpg", byteCount: 1000, contentHash: S03.digest(seed: 42)),
        ]
        #expect(try await catalog.store.exportedOutputMatches(candidates) == [true, false, false, false],
                "same folder, name (case-insensitive), size and hash; another folder, size or a pending item is a new photo")
        #expect(try await catalog.store.exportedOutputMatches([]) == [])
    }

    // MARK: Codec (T21-10 mapping)

    static func seed(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/fuzz-seeds/export-preset/\(name)")
        return try Data(contentsOf: url)
    }

    @Test("T21-10: the codec maps the seeds; crafted settings decode as stored and validate() refuses them; newer files are unsupported")
    func codecSeeds() throws {
        let codec = StrictExportPresetCodec()
        for name in ["01-jpeg-web.json", "02-avif-same-folder.json", "03-jxl-lossless-subfolder.json", "04-tiff16-sequence.json",
                     "05-unicode-name.json", "06-png-all-metadata.json", "07-v1-template.json"] {
            let bytes = try Self.seed(name)
            let preset = try codec.decode(bytes)
            #expect(preset.settings.validationFailure() == nil, "\(name): \(preset.settings.validationProblem ?? "")")
            #expect(try preset.canonicalBytes() == bytes, "\(name) re-encodes to its own bytes")
            #expect(try codec.encode(preset) == bytes)
        }
        let effort = try codec.decode(try Self.seed("09-jxl-effort-9.json"))
        #expect(effort.settings.effort == 9 && effort.settings.validationFailure()?.code == .invalidInput,
                "a crafted effort 9 is kept as stored and refused by validate (never reaches an encoder)")
        let avif = try codec.decode(try Self.seed("10-avif-lossless.json"))
        #expect(avif.settings.validationFailure()?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try codec.decode(try Self.seed("08-newer-schema.json")) }?.code == .unsupportedOperation)
        #expect(caughtPhotoError { _ = try codec.decode(try Self.seed("11-bad-template.json")) }?.code == .integrityFailure)
        #expect(caughtPhotoError { _ = try codec.decode(Data("{".utf8)) }?.code == .integrityFailure)
        let v1 = try codec.decode(try Self.seed("07-v1-template.json"))
        #expect(v1.naming.template.version == 1 && v1.naming.template.text == "{originalNumber}_{camera}")
    }

    @Test("Batch B1-D: a preset carrying a watermark keeps its frozen spec (S21 brief 5.2) through the codec; the S21a shape without a spec is refused")
    func codecWatermarkSpec() throws {
        let codec = StrictExportPresetCodec()
        let base = try codec.decode(try Self.seed("01-jpeg-web.json"))
        let logo = WatermarkImageReference(sha256: String(repeating: "a", count: 64), width: 400, height: 120, format: .png)
        for spec in [WatermarkSpec.defaultTextSpec, WatermarkSpec.defaultImageSpec(logo)] {
            let reference = ExportWatermarkReference(id: "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6", specHash: String(repeating: "b", count: 64), spec: spec)
            let preset = ExportPreset(id: base.id, name: base.name, group: base.group, settings: base.settings.with(watermark: reference),
                                      destination: base.destination, naming: base.naming)
            let bytes = try preset.canonicalBytes()
            let decoded = try codec.decode(bytes)
            #expect(decoded.settings.watermark == reference, "\(spec.kind): the frozen spec, its hash and the asset hash come back")
            #expect(try codec.encode(decoded) == bytes, "\(spec.kind): re-encodes to its own bytes")
            // The reference shape S21d was written against (S21a: no spec) is not a settings schema 2 watermark.
            var text = String(decoding: bytes, as: UTF8.self)
            let specJSON = String(decoding: try spec.canonicalBytes(), as: UTF8.self)
            #expect(text.contains("\"spec\":\(specJSON),"))
            text = text.replacingOccurrences(of: "\"spec\":\(specJSON),", with: "")
            #expect(caughtPhotoError { _ = try codec.decode(Data(text.utf8)) }?.code == .integrityFailure, "\(spec.kind): no spec")
        }
        // The fuzz seeds (Tests/Fuzz/make_export_preset_seeds.py) carry the same two shapes.
        let seed = try Self.seed("13-watermark-text.json")
        let withMark = try codec.decode(seed)
        let reencoded = try codec.encode(withMark)
        #expect(withMark.settings.watermark?.spec == .defaultTextSpec)
        #expect(reencoded == seed, "the seed is in the canonical shape the app writes")
        #expect(caughtPhotoError { _ = try codec.decode(try Self.seed("14-watermark-without-spec.json")) }?.code == .integrityFailure)
    }

    @Test("T21-11: the parser's token table and the Domain's agree for every version; templates map and refuse alike")
    func tokenTablesAgree() throws {
        for version in 0...3 {
            #expect(FilenameTemplateParser.tokenNames(version: version) == FilenameTemplate.Token.names(version: version), "version \(version)")
        }
        let codec = StrictExportPresetCodec()
        let template = try codec.template("{date:YYYYMMDD}-{{x}}-{seq:3,7}", version: 2)
        #expect(template.text == "{date:YYYYMMDD}-{{x}}-{seq:3,7}" && template.segments.count == 3)
        #expect(caughtPhotoError { _ = try codec.template("{preset}", version: 1) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try codec.template("{originalStem}", version: 9) }?.code == .unsupportedOperation)
        #expect(caughtPhotoError { _ = try codec.template("a/b", version: 2) }?.code == .invalidInput)
        // Escaped braces are canonical text: a file holding them is read.
        let bytes = try Self.seed("01-jpeg-web.json")
        let stored = #""template":"{originalStem}{variantSuffix}""#
        let seedText = String(decoding: bytes, as: UTF8.self)
        #expect(seedText.contains(stored), "the seed holds the default template")
        let respelled = seedText.replacingOccurrences(of: stored, with: #""template":"{originalStem}{variantSuffix}{{}}""#)
        #expect(caughtPhotoError { _ = try codec.decode(Data(respelled.utf8)) } == nil, "escaped braces are canonical text")
        // S21d phase-2 fix: non-canonical template text in a file (an alternate spelling of a token)
        // is refused. The grammar has one spelling per template, so each of these is a file that was
        // not written by this app: a leading zero, an empty argument list, another letter case.
        for alternate in ["{seq:03}{originalStem}", "{originalStem:}{variantSuffix}", "{date:yyyymmdd}-{originalStem}"] {
            let file = seedText.replacingOccurrences(of: stored, with: "\"template\":\"\(alternate)\"")
            #expect(file != seedText)
            #expect(caughtPhotoError { _ = try codec.decode(Data(file.utf8)) }?.code == .integrityFailure, "\(alternate)")
        }
    }
}
