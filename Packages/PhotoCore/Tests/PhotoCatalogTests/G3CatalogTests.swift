import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// G3 catalog half: the Domain registry and the decoder's structural table are the same table,
/// the strict codec refuses every operation whose slot is not available (unsupported at read,
/// invalid at write; never skipped), graph-1/2/3 bytes are all read and none is rewritten.
@Suite("G3 catalog: registry/decoder parity, the availability gate, graph 1/2/3 bytes")
struct G3CatalogTests {
    struct Golden: Decodable {
        struct Reserved: Decodable {
            let kind: String
            let bytes: String
            let codec: String
        }

        let asset: String
        let reserved: [Reserved]
        let recipes: [S09CatalogTests.Golden.Fixture]
    }

    struct Seeds: Decodable {
        struct Seed: Decodable {
            let codec: String
        }

        let asset: String
        let seeds: [String: Seed]
    }

    static func golden() throws -> Golden {
        try JSONDecoder().decode(Golden.self, from: S09CatalogTests.fixture("recipes/g3-golden.json"))
    }

    // MARK: One table

    @Test("Parity: PhotoParsers' RecipeOperationTable and PhotoDomain's GraphRegistry agree row by row")
    func tableParity() {
        #expect(RecipeOperationTable.entries.count == GraphRegistry.entries.count && GraphRegistry.entries.count == 20)
        for (parser, domain) in zip(RecipeOperationTable.entries, GraphRegistry.entries) {
            #expect(parser.id == domain.kind.operationID, "\(parser.id)")
            #expect(parser.order == domain.canonicalOrder, "\(parser.id)")
            #expect(parser.firstGraphVersion == Int64(domain.firstGraphVersion), "\(parser.id)")
        }
        #expect(RecipeOperationTable.graphVersions == Set(GraphRegistry.readableGraphVersions.map { Int64($0) }))
        #expect(RecipeDecoder.supportedGraphVersions.max() == Int64(DevelopRecipe.currentGraphVersion))
        // An available slot must be readable: its kind has a parameter parser. (The reverse is
        // allowed: a parser may merge while its slot is still switched off.)
        for kind in GraphRegistry.availableKinds {
            #expect(RecipeDecoder.parsedOperationVersions[kind.operationID] != nil, "\(kind) is available but has no parser")
        }
        for id in RecipeDecoder.parsedOperationVersions.keys {
            #expect(GraphRegistry.entry(operationID: id) != nil, "\(id) has a parser but no registry row")
        }
    }

    // MARK: The availability gate

    @Test("The registry gate: an available kind passes; any other id is unsupported at read and invalid at write")
    func registryGate() {
        for entry in GraphRegistry.entries {
            let read = caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: entry.kind.operationID, context: .read) }
            let write = caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: entry.kind.operationID, context: .write) }
            if entry.isAvailable {
                #expect(read == nil && write == nil, "\(entry.kind)")
            } else {
                #expect(read?.code == .unsupportedOperation && write?.code == .invalidInput, "\(entry.kind)")
                #expect(read?.safeDiagnostic == "recipe needs a newer build: operation \(entry.kind.operationID) is not available in this build")
            }
        }
        let undeclared = caughtPhotoError { try StrictRecipeCodec.requireAvailable(operationID: "pointColor", context: .read) }
        #expect(undeclared?.code == .unsupportedOperation)
    }

    @Test("Every reserved kind's golden recipe: unsupported at read (bytes kept, never rendered), invalid at write")
    func reservedGoldens() throws {
        let golden = try Self.golden()
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        // ADR-130: no kind is reserved any more (dehaze v1 ships approximate); the loop below checks none.
        #expect(golden.reserved.count == GraphRegistry.entries.filter { !$0.isAvailable }.count && golden.reserved.isEmpty,
                "S08 made whiteBalance available; S13 noiseReduction and sharpen; S14 detailBand; S10 presence and colorMixer; S11 toneCurve; S12 colorGrade; S15 postCropVignette and grain; S16 crop; S16b perspective; S17b lensProfile and lensManual; S17c caAuto; S18a cameraLook; S17d defringe; ADR-130 dehaze")
        #expect(golden.reserved.map(\.kind) == GraphRegistry.entries.filter { !$0.isAvailable }.map(\.kind.operationID))
        for reserved in golden.reserved {
            let bytes = Data(reserved.bytes.utf8)
            let read = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
            #expect(read?.code == .unsupportedOperation && reserved.codec == "unsupported", "\(reserved.kind)")
            #expect(read?.safeDiagnostic.contains("operation \(reserved.kind) version 1 is not available in this build") == true, "\(reserved.kind)")
            let write = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }
            #expect(write?.code == .invalidInput, "\(reserved.kind): the app can never store one")
        }
    }

    @Test("Every G3 fuzz seed maps to its listed codec outcome at read (ok, unsupported, integrity)")
    func seedOutcomes() throws {
        let expectations = try JSONDecoder().decode(Seeds.self, from: S09CatalogTests.fixture("recipes/g3-seed-expect.json"))
        let asset = try AssetID(string: expectations.asset)
        let codec = StrictRecipeCodec()
        #expect(expectations.seeds.count == 31)
        for (name, seed) in expectations.seeds.sorted(by: { $0.key < $1.key }) {
            let bytes = try S09CatalogTests.fixture("fuzz-seeds/recipe/\(name)")
            let error = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .read) }
            switch seed.codec {
            case "ok": #expect(error == nil, "\(name)")
            case "unsupported": #expect(error?.code == .unsupportedOperation, "\(name)")
            case "integrity": #expect(error?.code == .integrityFailure, "\(name)")
            default: Issue.record("\(name): unknown expectation \(seed.codec)")
            }
            // At write nothing but a clean recipe is accepted.
            let write = caughtPhotoError { _ = try codec.decode(bytes, ownerAssetID: asset, context: .write) }
            #expect((write == nil) == (seed.codec == "ok"), "\(name)")
            if seed.codec != "ok" { #expect(write?.code == .invalidInput, "\(name)") }
        }
    }

    // MARK: Graph versions

    @Test("U-REC (graph 3): golden graph-3 recipes decode to their values, re-encode to their bytes and pass the write gate")
    func goldenGraphThree() throws {
        let golden = try Self.golden()
        let asset = try AssetID(string: golden.asset)
        let codec = StrictRecipeCodec()
        for fixture in golden.recipes {
            let bytes = Data(fixture.bytes.utf8)
            #expect(fixture.codec == "ok", "\(fixture.name)")
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            #expect(recipe.graphVersion == 3 && recipe.exposure.hundredths == fixture.exposureHundredths, "\(fixture.name)")
            #expect(recipe.basicTone == fixture.tone.values && recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            #expect(try RecipeEncoder.encode(recipe) == bytes, "\(fixture.name): decode → re-encode is the identity")
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name)")
        }
    }

    @Test("Graph 1 and 2 bytes are still read, keep their version, and are never rewritten; an edit of them writes graph 3")
    func olderGraphsAreKept() throws {
        let stored = try JSONDecoder().decode(S09CatalogTests.Golden.self, from: S09CatalogTests.fixture("recipes/s09-golden.json"))
        let asset = try AssetID(string: stored.asset)
        let codec = StrictRecipeCodec()
        var seen = Set<UInt32>()
        for fixture in stored.fixtures where fixture.codec == "ok" {
            let bytes = Data(fixture.bytes.utf8)
            let recipe = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            seen.insert(recipe.graphVersion)
            #expect(recipe.graphVersion == fixture.graphVersion && fixture.graphVersion < 3, "\(fixture.name)")
            // A metadata revision copies its base's recipe: the same bytes pass the write gate unchanged.
            #expect(try codec.encodeForWrite(recipe) == bytes, "\(fixture.name): stored bytes are not rewritten")
            // An edit upgrades to the current graph and changes nothing else.
            let upgraded = recipe.upgradedToCurrentGraph()
            let written = try codec.encodeForWrite(upgraded)
            #expect(upgraded.graphVersion == 3 && upgraded.operations == recipe.operations, "\(fixture.name)")
            let expected = fixture.bytes.replacingOccurrences(of: #""graphVersion":\#(fixture.graphVersion)"#, with: #""graphVersion":3"#)
            #expect(String(decoding: written, as: UTF8.self) == expected, "\(fixture.name): only the version number differs")
        }
        #expect(seen == [1, 2])
    }

    @Test("The independent verifier's graph-v3 rules (V33 parser, V76, V77) agree with the fixtures")
    func verifierSelfCheck() throws {
        let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/g3_selfcheck.py").path(percentEncoded: false)
        let result = try runProcess("/usr/bin/python3", [script])
        #expect(result.status == 0 && result.output.contains(#""result": "PASS""#), "\(result.output.prefix(2000))")
    }

    @Test("The write gate enforces the graph a recipe claims: a graph-2 operation in a graph-1 recipe is refused")
    func writeGateGraph() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let tone = try BasicToneValues(contrast: 12)
        let v1 = try S05.recipe(asset: asset, hundredths: 10).with(basicTone: tone)
        #expect(v1.graphVersion == 1 && v1.disallowedOperationKinds == [.basicTone])
        #expect(caughtPhotoError { _ = try codec.encodeForWrite(v1) }?.code == .invalidInput)
        let v3 = v1.upgradedToCurrentGraph()
        #expect(v3.disallowedOperationKinds.isEmpty)
        let bytes = try codec.encodeForWrite(v3)
        #expect(try codec.decode(bytes, ownerAssetID: asset, context: .read) == v3)
    }
}
