import Foundation
import os
import Testing
import PhotoApplication
import PhotoContracts
@_spi(Testing) import PhotoDomain

/// ADR-144 packet P4b: the grain v5 export admission seed (``ExportItemDescriptor/GrainV5ExportLoad``) is applied on the
/// ExportCoordinator path: the descriptor the admission sees carries the recipe's load (field and blur for Size > 30, field
/// only otherwise, none for versions 1/4 and Amount 0), and the load raises the whole-frame and tiled estimates.
@Suite("ADR-144 grain v5 export admission (coordinator path)", .serialized)
struct ADR144GrainV5AdmissionTests {
    /// One imported photo whose Saved head carries `grain` (the harness's `photo`, with a grain operation).
    static func photo(_ h: S06CoordinatorTests.Harness, _ index: Int, grain: GrainValues, width: Int) throws -> S06CoordinatorTests.Photo {
        let data = Data("raw-\(index)-".utf8) + Data(repeating: UInt8(index), count: 32)
        h.files.put("/src/IMG_\(index).CR3", data)
        let asset = AssetID(), variant = VariantID(), revision = RevisionID()
        let recipe = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: try ExposureValue(hundredths: 0), grain: grain)
        let bytes = try ProcessBump2.$testOverride.withValue(true) { try recipe.encoded() }
        let recipeHash = FakeDigester.digest(bytes)
        let sourceHash = FakeDigester.digest(data)
        let record = DevelopSourceRecord(
            variantID: variant, assetID: asset, sourceHash: sourceHash, rootID: h.sourceRoot, relativePath: "IMG_\(index).CR3", orientation: 1,
            declaredWidth: width, declaredHeight: 48, verifiedSize: Int64(data.count), verifiedModificationNanoseconds: 1,
            availability: .available, headRevisionID: revision, headRecipe: bytes, headRecipeHash: recipeHash, make: "Canon",
            model: "Canon EOS R7", recipe: recipe, recipeFailure: nil, metadata: .unmarked
        )
        h.memory.state.withLock { state in
            state.records[variant] = record
            state.frozen[revision] = FrozenRecipe(revisionID: revision, variantID: variant, assetID: asset, recipeHash: recipeHash, recipe: recipe, failure: nil)
        }
        return S06CoordinatorTests.Photo(index: index, variant: variant, revision: revision, recipeHash: recipeHash, sourceHash: sourceHash)
    }

    @Test("The coordinator hands admission a descriptor with the recipe's grain v5 load (30/47/65: field and blur; 15/18/36: field; v4 and Amount 0: none)")
    func coordinatorAppliesLoad() async throws {
        let seen = OSAllocatedUnfairLock(initialState: [Int: ExportItemDescriptor.GrainV5ExportLoad]())
        let h = S06CoordinatorTests.Harness(admission: { item in
            seen.withLock { $0[item.width] = item.grainV5 }
            return .admitted
        })
        try await h.open()
        let cases: [(GrainValues, ExportItemDescriptor.GrainV5ExportLoad)] = try ProcessBump2.$testOverride.withValue(true) {
            [(try GrainValues(amount: 30, size: 47, roughness: 65, seed: GrainSeed.lightroomLike, version: 5), .fieldAndBlur),
             (try GrainValues(amount: 15, size: 18, roughness: 36, seed: GrainSeed.lightroomLike, version: 5), .field),
             (try GrainValues(amount: 0, size: 47, roughness: 65, seed: GrainSeed.lightroomLike, version: 5), .none),
             (try GrainValues(amount: 30, size: 47, roughness: 65, seed: GrainSeed.lightroomLike, version: 4), .none)]
        }
        // The declared width identifies the item at admission.
        var photos: [S06CoordinatorTests.Photo] = []
        for (index, entry) in cases.enumerated() { photos.append(try Self.photo(h, index, grain: entry.0, width: 64 + 2 * index)) }
        let job = try await ProcessBump2.$testOverride.withValue(true) { try await h.queue(photos, format: .tiff).jobID }
        try await ProcessBump2.$testOverride.withValue(true) { try await h.settle(job, timeout: 30) }
        let loads = seen.withLock { $0 }
        for (index, entry) in cases.enumerated() {
            #expect(loads[64 + 2 * index] == entry.1, "item \(index): \(String(describing: loads[64 + 2 * index])) for \(entry.0)")
        }
    }

    @Test("The load enters the estimates: the tiled estimate rises with it; the whole-frame estimate never falls (its graph phase gains the seed, below the provider phase for an R7)")
    func loadRaisesEstimates() {
        func item(_ load: ExportItemDescriptor.GrainV5ExportLoad) -> ExportItemDescriptor {
            ExportItemDescriptor(jobID: JobID(), itemID: 1, attempt: 0, width: 6960, height: 4640, format: .tiff, encoderIdentity: "t",
                                 encoderResidentBytes: 0, outputEstimateBytes: 0, cameraModel: "Canon EOS R7", grainV5: load)
        }
        let none = item(.none), field = item(.field), blur = item(.fieldAndBlur)
        #expect(ExportItemDescriptor.GrainV5ExportLoad.none.bytesPerPixel == 0 && field.grainV5 == .field && blur.grainV5 == .fieldAndBlur)
        #expect(none.tiledEstimate.residentBytes < field.tiledEstimate.residentBytes
            && field.tiledEstimate.residentBytes < blur.tiledEstimate.residentBytes)
        #expect(none.wholeFrameEstimate.residentBytes <= field.wholeFrameEstimate.residentBytes
            && field.wholeFrameEstimate.residentBytes <= blur.wholeFrameEstimate.residentBytes)
        // The graph phase itself grows by exactly the seed (the static estimate with the load, against the provider phase).
        let pixels = 6960 * 4640
        let graphNone = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 0,
                                                      geometryFrame: OutputPixelSize(width: 6960, height: 4640))
        let graphBlur = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 0,
                                                      geometryFrame: OutputPixelSize(width: 6960, height: 4640), grainV5: .fieldAndBlur)
        #expect(graphBlur.residentBytes >= graphNone.residentBytes && graphBlur.residentBytes - graphNone.residentBytes <= 28 * pixels)
    }
}
