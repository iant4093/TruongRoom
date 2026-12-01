import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S19d-1 (ADR-047) in the catalog: a rendered (JPEG/HEIC/TIFF/PNG) asset's baseline recipe
/// names the rendered provider, the strict codec reads and writes it, an edit keeps it, and
/// the independent verifier accepts exactly that shape for exactly those file types. No
/// migration: the schema is unchanged.
@Suite("S19d-1 catalog: rendered baseline recipe, strict codec, verifier", .serialized)
struct S19d1CatalogTests {
    /// A registration like `S03.registration`, for a rendered file of ImageIO type `type`.
    static func registration(
        _ item: PendingImportItem, job: S03.Job, workspace: TestWorkspace, type: String = "public.jpeg",
        providerConfig: RecipeProviderConfig = .rendered()
    ) throws -> ImportRegistration {
        let assetID = AssetID()
        let recipe = try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: assetID, providerConfig: providerConfig))
        let hash = S03.digest(seed: Int(item.ordinal) + 7000)
        let key = S03.digest(seed: Int(item.ordinal) + 9000)
        let intent = ImportRegistrationIntent(jobID: job.id, ordinal: item.ordinal, mode: job.intent.mode, sourceHash: hash, locationKey: key)
        let metadata = SourceImageMetadata(
            width: 6000, height: 4000, orientation: 6, orientationInvalid: false, captureTime: nil, captureOffset: nil, make: nil,
            model: nil, lensModel: nil, lensMake: nil, focalLength: nil, fNumber: nil, exposureTime: nil, iso: nil, typeIdentifier: type,
            mediaKind: .rendered
        )
        return ImportRegistration(
            ordinal: item.ordinal, commandID: item.commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent),
            assetID: assetID, variantID: VariantID(), revisionID: RevisionID(), historyEventID: HistoryEventID(),
            locationID: AssetLocationID(), locationRootID: job.source.rootID, locationRelativePath: item.relativePath,
            locationFacts: SourceReadFacts(byteLength: 1000, modificationNanoseconds: 1, volumeUUID: "TEST-VOLUME", locationKey: key, contentHash: hash),
            sourceHash: hash, sourceLocationKey: key, metadata: metadata,
            metadataJSON: try AssetMetadataEncoding.encode(metadata, originalFileName: (item.relativePath as NSString).lastPathComponent),
            recipe: recipe, recipeHash: try S03.sha256(recipe, workspace: workspace), transferDetail: "referenced"
        )
    }

    /// A catalog with one RAW photo and one rendered photo (index 1), imported through the
    /// production registration path.
    static func catalog(_ name: String, renderedType: String = "public.jpeg") async throws -> S05.Catalog {
        let workspace = try TestWorkspace(name)
        let (paths, lease) = try workspace.makePackage()
        let catalogID = CatalogID()
        let store = try await createCatalog(in: paths, lease: lease, id: catalogID)
        try JSONSerialization.data(withJSONObject: ["catalogID": catalogID.description, "format": "app.truongroom.catalog", "layoutVersion": 1])
            .write(to: paths.manifestURL)
        let job = try await S03.startJob(store, workspace: workspace)
        let items = try await S03.discoverAndRun(store, job, paths: ["s19d1/IMG_0.CR3", "s19d1/standalone.jpg"])
        let registrations = [
            try S03.registration(items[0], job: job, workspace: workspace),
            try registration(items[1], job: job, workspace: workspace, type: renderedType),
        ]
        _ = try await store.commitImportResults(job: job.id, generation: 0, results: registrations.map { .imported($0) })
        try await store.completeImportJob(job: job.id, generation: 0)
        return S05.Catalog(workspace: workspace, paths: paths, lease: lease, store: store, photos: registrations)
    }

    func code(_ body: () throws -> Void) -> PhotoErrorCode? {
        do {
            try body()
            return nil
        } catch {
            return (error as? PhotoError)?.code
        }
    }

    @Test("StrictRecipeCodec: a rendered recipe survives the write gate and a read; a newer provider version blocks rendering; mixed shapes are rejected")
    func codec() throws {
        let codec = StrictRecipeCodec()
        let asset = AssetID()
        let baseline = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset, providerConfig: .rendered()), exposure: .zero)
        let edited = baseline.with(exposure: try ExposureValue(hundredths: 100)).pinning(providerID: "imageio-rendered", decoderVersion: "1")
        for recipe in [baseline, edited] {
            let bytes = try codec.encodeForWrite(recipe)
            #expect(String(decoding: bytes, as: UTF8.self).contains(#""providerConfig":{"provider":"imageio-rendered","version":1}"#))
            let decoded = try codec.decode(bytes, ownerAssetID: asset, context: .read)
            #expect(decoded == recipe && decoded.providerConfig.isRendered && !decoded.providerConfig.isPinned)
        }
        let text = String(decoding: try codec.encodeForWrite(baseline), as: UTF8.self)
        let newer = Data(text.replacingOccurrences(of: #""provider":"imageio-rendered","version":1"#, with: #""provider":"imageio-rendered","version":2"#).utf8)
        #expect(code { _ = try codec.decode(newer, ownerAssetID: asset, context: .read) } == .unsupportedOperation, "needs a newer build")
        #expect(code { _ = try codec.decode(newer, ownerAssetID: asset, context: .write) } == .invalidInput)
        let other = Data(text.replacingOccurrences(of: "imageio-rendered", with: "some-other-provider").utf8)
        #expect(code { _ = try codec.decode(other, ownerAssetID: asset, context: .read) } == .unsupportedOperation)
        let mixed = Data(text.replacingOccurrences(of: #""version":1}"#, with: #""version":1,"kind":"cameraRaw"}"#).utf8)
        #expect(code { _ = try codec.decode(mixed, ownerAssetID: asset, context: .read) } == .integrityFailure)
    }

    @Test("A rendered asset: the Develop query returns its rendered recipe; an edit keeps the provider; the verifier passes (V23, V33)")
    func renderedAsset() async throws {
        let c = try await Self.catalog("s19d1-rendered")
        defer { c.workspace.remove() }
        let query = try #require(c.store.developQuery)
        let raw = try #require(try await query.developSource(for: c.photos[0].variantID))
        #expect(raw.recipe?.providerConfig.isRendered == false && raw.recipe?.providerConfig.needsDecoderPin == true)
        let rendered = try #require(try await query.developSource(for: c.photos[1].variantID))
        #expect(rendered.recipe == DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: rendered.assetID, providerConfig: .rendered()), exposure: .zero))
        #expect(rendered.recipeFailure == nil && rendered.orientation == 6 && rendered.relativePath == "s19d1/standalone.jpg")
        #expect(String(decoding: rendered.headRecipe, as: UTF8.self).contains(#""providerConfig":{"provider":"imageio-rendered","version":1}"#))

        // Exposure +1 on the rendered photo through the production commit (the strict write gate).
        let head = try #require(rendered.recipe)
        let bytes = try StrictRecipeCodec().encodeForWrite(head.with(exposure: try ExposureValue(hundredths: 100)))
        let commit = try S05.edit(c, photo: 1, base: rendered.headRevisionID, generation: 0, hundredths: 100, recipeBytes: bytes)
        let outcome = try await c.store.commitRevision(commit)
        #expect(!outcome.replayed && outcome.generation.rawValue == 1)
        let after = try #require(try await query.developSource(for: c.photos[1].variantID))
        #expect(after.recipe?.providerConfig == .rendered() && after.recipe?.exposure.hundredths == 100)
        #expect(after.headRecipe == bytes)

        // The grid descriptor of the rendered photo (no schema change: the same columns).
        let descriptor = try #require(try await c.store.variantDescriptors(for: [c.photos[1].variantID]).first)
        #expect(descriptor.fileName == "standalone.jpg" && descriptor.headRecipeHash == after.headRecipeHash)
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(verification.passed, "verifier: \(verification.failed) \(verification.output.suffix(600))")
    }

    @Test("The verifier rejects a rendered baseline on a RAW-typed asset (V23), so the provider kind always matches the file type")
    func verifierRejectsMismatch() async throws {
        let c = try await Self.catalog("s19d1-mismatch", renderedType: "com.canon.cr3-raw-image")
        defer { c.workspace.remove() }
        try await c.store.close()
        let verification = try S05.verify(c.paths)
        #expect(!verification.passed && verification.failed.contains("V23-recipes"), "\(verification.failed)")
    }
}
