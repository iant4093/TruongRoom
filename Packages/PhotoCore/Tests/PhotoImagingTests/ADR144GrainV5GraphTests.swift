import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
@_spi(Testing) import PhotoDomain
import PhotoParsers
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 packet P4b: grain version 5 through the graph (`GrainValues` version 5 under ``ProcessBump2``'s test switch):
/// - Develop vs export through `DevelopGraph.apply` (bit-identical, else ΔE00 ≤ 0.1);
/// - the declared export halo of a v5 blur recipe (r_b) covers Core Image's region of interest of every tile;
/// - the tiled export's window step (ROI walk + declared halo, placed in the whole frame, as `renderTiledOutput`): 512-row
///   bands and odd 61x97 tiles equal the whole-frame render bit for bit, for 30/47/65, 100/100/100 (blur-mix) and 15/18/36;
/// - a 100 % region rendered from a window with the recipe-aware halo (``ViewGeometry/outputOperatorHalo(for:)``) equals
///   the same pixels of the whole-frame render;
/// - re-import (encode → decode → encode) gives the same recipe bytes and the same render; Amount 0 adds no node;
/// - L-REG: version-1 and version-4 recipes compile to the same nodes and render the same bytes with the switch on and
///   off, and never reach grain v5.
@Suite("ADR-144 grain v5 (graph): Develop vs export, declared halo, tiled export, 100 % region halo, re-import, Amount 0, L-REG", .serialized)
struct ADR144GrainV5GraphTests {
    static let seed = GrainSeed.lightroomLike
    static var renderContext: MetalRenderContext { S04ExposureAndKernelTests.renderContext }

    /// Grain v5 values (built with the switch on, as the decoder would with it on).
    static func v5(_ amount: Int, _ size: Int, _ roughness: Int) throws -> GrainValues {
        try ProcessBump2.$testOverride.withValue(true) {
            try GrainValues(amount: amount, size: size, roughness: roughness, seed: seed, version: 5)
        }
    }

    static func values(_ grain: GrainValues, exposure: Int = 20) throws -> DevelopValues {
        DevelopValues(exposure: try ExposureValue(hundredths: exposure), presence: try PresenceValues(saturation: 10, vibrance: 15, version: 1), grain: grain)
    }

    static func kernels() throws -> PhotoImagingKernels {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        try #require(kernels.grainV5?.field != nil, "grain v5 kernels and compute pipelines")
        return kernels
    }

    static func apply(_ values: DevelopValues, _ image: CIImage, frame: EffectsFrame? = nil, kernels: PhotoImagingKernels) throws -> CIImage {
        try ProcessBump2.$testOverride.withValue(true) { try DevelopGraph.apply(values, to: image, kernels: kernels, frame: frame) }
    }

    // MARK: Develop vs export

    @Test("Develop vs export through DevelopGraph.apply (exposure, presence v1, grain v5 30/47/65, 15/18/36, 100/100/100): bit-identical, else max ΔE00 ≤ 0.1",
          .enabled(if: photoImagingMetallib != nil))
    func developVersusExport() throws {
        let kernels = try Self.kernels()
        let width = 320, height = 240
        let image = ADR144GrainV5GPUTests.image(ADR144GrainV5GPUTests.texture(width: width, height: height), width: width, height: height)
        var rows: [[String: Any]] = []
        for grain in [try Self.v5(30, 47, 65), try Self.v5(15, 18, 36), try Self.v5(100, 100, 100)] {
            let values = try Self.values(grain)
            #expect(DevelopGraph.nodes(values).contains(.grain(grain)))
            let output = try Self.apply(values, image, kernels: kernels)
            let exported = ADR144GrainV5GPUTests.render(output, Self.renderContext.exportGraphContext)
            let developed = ADR144GrainV5GPUTests.render(output, Self.renderContext.graphContext)
            let differing = zip(exported, developed).filter { $0.bitPattern != $1.bitPattern }.count
            var worst = 0.0
            if differing > 0 {
                for index in 0..<(width * height) {
                    let e = (Double(exported[index * 4]), Double(exported[index * 4 + 1]), Double(exported[index * 4 + 2]))
                    let d = (Double(developed[index * 4]), Double(developed[index * 4 + 1]), Double(developed[index * 4 + 2]))
                    worst = max(worst, ADR143HalfPrecisionTests.deltaE00(e, d))
                }
            }
            #expect(differing == 0 || worst <= 0.1, "\(grain): \(differing) values differ, max ΔE00 \(worst)")
            #expect(exported.allSatisfy { $0.isFinite })
            rows.append(["grain": "\(grain.amount)/\(grain.size)/\(grain.roughness)", "differingValues": differing, "maxDeltaE00": worst])
        }
        writeADR144GrainEvidence("graph-develop-vs-export.json", ["cases": rows])
    }

    // MARK: Declared halo

    @Test("declaredExportHalo of a v5 recipe: + r_b with the blur-mix (30/47/65: 5; 50/100/50: 15), 0 without (15/18/36, Amount 0); covers Core Image's region of interest of interior, edge and corner tiles",
          .enabled(if: photoImagingMetallib != nil))
    func declaredHalo() throws {
        let kernels = try Self.kernels()
        let width = 3000, height = 2000
        let full = PixelRect(x: 0, y: 0, width: width, height: height)
        var rows: [[String: Any]] = []
        for (grain, expected) in [(try Self.v5(30, 47, 65), 5), (try Self.v5(50, 100, 50), 15), (try Self.v5(15, 18, 36), 0), (try Self.v5(0, 100, 50), 0),
                                  (try Self.v5(1, 31, 0), GrainV5Model(amount: 1, size: 31, roughness: 0).blurHalo)] {
            let values = try Self.values(grain)
            let declared = DevelopRenderEngine.declaredExportHalo(values, imageWidth: width, imageHeight: height)
            #expect(declared == expected, "\(grain): declared \(declared)")
            #expect(declared == GrainV5Model(amount: grain.amount, size: grain.size, roughness: grain.roughness).blurHalo)
            // With sharpening before it, the halos add (each operator reads its halo of the previous output).
            var sharpened = values
            sharpened.sharpen = try SharpenValues(amount: 80, radiusTenths: 10, detail: 25, masking: 0)
            #expect(DevelopRenderEngine.declaredExportHalo(sharpened, imageWidth: width, imageHeight: height)
                == expected + SharpenOperator(sharpened.sharpen, scale: 1).halo)
            for tile in [PixelRect(x: 1000, y: 700, width: 512, height: 512), PixelRect(x: 0, y: 0, width: width, height: 512),
                         PixelRect(x: 0, y: 1536, width: width, height: 464), PixelRect(x: 2744, y: 1700, width: 256, height: 300)] {
                let found = try ExportWindows.window(for: tile, imageWidth: width, imageHeight: height, declaredHalo: 0) { source in
                    try Self.apply(values, source, kernels: kernels)
                }
                let allowed = tile.insetBy(-declared).intersection(full)
                if let roi = found.regionOfInterest {
                    #expect(allowed.contains(roi), "\(grain) \(tile): ROI \(roi) beyond the declared halo \(declared)")
                    rows.append(["grain": "\(grain.amount)/\(grain.size)/\(grain.roughness)", "tile": "\(tile)", "declared": declared, "roi": "\(roi)"])
                }
            }
        }
        writeADR144GrainEvidence("graph-declared-halo.json", ["rows": rows])
    }

    // MARK: Tiled export

    /// The tiled export's per-tile step (``DevelopRenderEngine``'s `renderTiledOutput` with windows of one whole-frame surface,
    /// `tiledFromSurface`): the window is Core Image's region-of-interest walk united with the tile widened by the declared
    /// halo (``ExportWindows/window(for:imageWidth:imageHeight:outputHeight:declaredHalo:graph:)``), cut from the surface,
    /// placed in the whole frame (``ExportWindows/placed(_:window:imageWidth:imageHeight:)``), and the graph runs with the
    /// whole frame (`EffectsFrame.whole`), as the renderer does. The engine-level export cannot render version 5 before the
    /// switch ships (its preflight runs outside the test's task-local switch; see the P4b report).
    static func tiledRender(_ values: DevelopValues, source: [Double], width: Int, height: Int, rows: Int, columns: Int,
                            kernels: PhotoImagingKernels) throws -> (pixels: [Float], tiles: Int, widestWindowMargin: Int) {
        let declared = DevelopRenderEngine.declaredExportHalo(values, imageWidth: width, imageHeight: height)
        let frame = EffectsFrame.whole(imageWidth: width, imageHeight: height)
        var out = [Float](repeating: .nan, count: width * height * 4)
        var tiles = 0, margin = 0
        var top = 0
        while top < height {
            let h = min(rows, height - top)
            var left = 0
            while left < width {
                let w = min(columns, width - left)
                let tile = PixelRect(x: left, y: top, width: w, height: h)
                let window = try ExportWindows.window(for: tile, imageWidth: width, imageHeight: height, declaredHalo: declared) { proxy in
                    try Self.apply(values, proxy, frame: frame, kernels: kernels)
                }.window
                margin = max(margin, tile.x - window.x, tile.y - window.y)
                var part: [Double] = []
                for row in window.y..<(window.y + window.height) { part += source[((row * width + window.x) * 3)..<((row * width + window.x + window.width) * 3)] }
                let placed = ExportWindows.placed(ADR144GrainV5GPUTests.image(part, width: window.width, height: window.height), window: window,
                                                  imageWidth: width, imageHeight: height)
                let output = try Self.apply(values, placed, frame: frame, kernels: kernels)
                let pixels = ADR144GrainV5GPUTests.render(output, Self.renderContext.exportGraphContext, bounds: ExportWindows.ciRect(tile, imageHeight: height))
                for row in 0..<h { for k in 0..<(w * 4) { out[((top + row) * width + left) * 4 + k] = pixels[row * w * 4 + k] } }
                tiles += 1
                left += w
            }
            top += h
        }
        return (out, tiles, margin)
    }

    @Test("Tiled export (the renderer's window step: ROI walk + declared halo, placed in the whole frame): 512-row bands and odd 61x97 tiles equal the whole-frame render bit for bit for 30/47/65, 100/100/100 and 15/18/36",
          .enabled(if: photoImagingMetallib != nil))
    func tiledExport() throws {
        let kernels = try Self.kernels()
        let width = 1_100, height = 820
        let source = ADR144GrainV5GPUTests.texture(width: width, height: height)
        let image = ADR144GrainV5GPUTests.image(source, width: width, height: height)
        let frame = EffectsFrame.whole(imageWidth: width, imageHeight: height)
        var rows: [[String: Any]] = []
        for grain in [try Self.v5(30, 47, 65), try Self.v5(100, 100, 100), try Self.v5(15, 18, 36)] {
            let values = try Self.values(grain)
            let whole = ADR144GrainV5GPUTests.render(try Self.apply(values, image, frame: frame, kernels: kernels), Self.renderContext.exportGraphContext)
            for (label, bandRows, columns) in [("bands512", 512, width), ("tiles61x97", 61, 97)] {
                let tiled = try Self.tiledRender(values, source: source, width: width, height: height, rows: bandRows, columns: columns, kernels: kernels)
                let differing = zip(tiled.pixels, whole).filter { $0.bitPattern != $1.bitPattern }.count
                #expect(differing == 0, "\(grain) \(label): \(differing) values differ")
                let blurHalo = GrainV5Model(amount: grain.amount, size: grain.size, roughness: grain.roughness).blurHalo
                #expect(tiled.widestWindowMargin >= blurHalo, "\(grain) \(label): windows reach r_b")
                rows.append(["grain": "\(grain.amount)/\(grain.size)/\(grain.roughness)", "route": label, "tiles": tiled.tiles,
                             "windowMargin": tiled.widestWindowMargin, "differing": differing])
            }
        }
        writeADR144GrainEvidence("graph-tiled-export.json", ["source": "synthetic 1100x820", "rows": rows])
    }

    // MARK: 100 % region

    @Test("100 % region: a window with the recipe-aware halo (4 + 15 with the blur-mix) renders the same pixels as the whole frame, interior and at the frame's corner; the old constant halo (4) would not",
          .enabled(if: photoImagingMetallib != nil))
    func regionHalo() throws {
        let kernels = try Self.kernels()
        let width = 600, height = 400
        let source = ADR144GrainV5GPUTests.texture(width: width, height: height)
        let image = ADR144GrainV5GPUTests.image(source, width: width, height: height)
        let context = Self.renderContext.exportGraphContext
        var rows: [[String: Any]] = []
        for grain in [try Self.v5(30, 47, 65), try Self.v5(100, 100, 100), try Self.v5(15, 18, 36)] {
            let values = try Self.values(grain)
            let haloForRecipe = ViewGeometry.outputOperatorHalo(for: values)
            #expect(haloForRecipe == (grain.size > 30 ? 19 : 4))
            let whole = ADR144GrainV5GPUTests.render(try Self.apply(values, image, frame: .whole(imageWidth: width, imageHeight: height), kernels: kernels), context)
            let plan = GeometryPlan(values: values, sourceWidth: width, sourceHeight: height)
            for shown in [PixelRect(x: 217, y: 131, width: 160, height: 90), PixelRect(x: 0, y: 0, width: 75, height: 50),
                          PixelRect(x: 541, y: 333, width: 59, height: 67)] {
                func renderRegion(halo: Int) throws -> [Float] {
                    let needed = plan.sourceRegion(forFrame: shown, outputHalo: halo)
                    var part: [Double] = []
                    for row in needed.y..<(needed.y + needed.height) {
                        part += source[((row * width + needed.x) * 3)..<((row * width + needed.x + needed.width) * 3)]
                    }
                    let window = ADR144GrainV5GPUTests.image(part, width: needed.width, height: needed.height)
                    // The engine's frame of a region surface (EffectsFrame.buffer with the region's origin).
                    let frame = EffectsFrame(sourceWidth: width, sourceHeight: height, outputWidth: width, outputHeight: height,
                                             originX: needed.x, originY: needed.y)
                    let output = try Self.apply(values, window, frame: frame, kernels: kernels)
                    let bounds = CGRect(x: shown.x - needed.x, y: needed.height - (shown.y - needed.y) - shown.height, width: shown.width, height: shown.height)
                    return ADR144GrainV5GPUTests.render(output, context, bounds: bounds)
                }
                var expected: [Float] = []
                for row in shown.y..<(shown.y + shown.height) { expected += whole[((row * width + shown.x) * 4)..<((row * width + shown.x + shown.width) * 4)] }
                let aware = try renderRegion(halo: haloForRecipe)
                #expect(aware.map(\.bitPattern) == expected.map(\.bitPattern), "\(grain) \(shown): the recipe-aware halo")
                let constant = try renderRegion(halo: ViewGeometry.outputOperatorHalo)
                let differing = zip(constant, expected).filter { $0.bitPattern != $1.bitPattern }.count
                rows.append(["grain": "\(grain.amount)/\(grain.size)/\(grain.roughness)", "shown": "\(shown)", "halo": haloForRecipe,
                             "identical": aware.map(\.bitPattern) == expected.map(\.bitPattern), "differingWithConstantHalo4": differing])
            }
        }
        // The blur cases need the larger halo somewhere (an interior region with halo 4 reads beyond its window).
        #expect(rows.contains { ($0["halo"] as? Int) == 19 && (($0["differingWithConstantHalo4"] as? Int) ?? 0) > 0 })
        writeADR144GrainEvidence("graph-region-halo.json", ["rows": rows])
    }

    // MARK: Re-import, Amount 0

    static func recipe(_ values: DevelopValues, asset: AssetID) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: asset, providerConfig: BaselineRecipe(sourceAssetID: asset).providerConfig, exposure: values.exposure,
                      basicTone: values.basicTone, presence: values.presence, colorMixer: values.colorMixer, toneCurve: values.toneCurve,
                      colorGrade: values.colorGrade, postCropVignette: values.postCropVignette, grain: values.grain,
                      graphVersion: DevelopRecipe.currentGraphVersion, sharpen: values.sharpen,
                      detailBand: values.detailBand, crop: values.crop, perspective: values.perspective, lensProfile: values.lensProfile,
                      lensManual: values.lensManual, caAuto: values.caAuto, cameraLook: values.cameraLook, defringe: values.defringe)
    }

    @Test("Re-import: encode → decode → encode gives identical recipe bytes (grain version 5 kept) and the decoded recipe renders identical bytes; a virtual copy too",
          .enabled(if: photoImagingMetallib != nil))
    func reimport() throws {
        let kernels = try Self.kernels()
        let width = 200, height = 160
        let image = ADR144GrainV5GPUTests.image(ADR144GrainV5GPUTests.texture(width: width, height: height), width: width, height: height)
        for grain in [try Self.v5(30, 47, 65), try Self.v5(15, 18, 36)] {
            try ProcessBump2.$testOverride.withValue(true) {
                let asset = AssetID()
                let values = try Self.values(grain)
                let first = try Self.recipe(values, asset: asset).encoded()
                let parsed = try RecipeDecoder.decode([UInt8](first))
                var decodedGrain: GrainValues?
                for operation in parsed.operations {
                    if case .grain(let amount, let size, let roughness, let seed, let version) = operation {
                        #expect(version == 5 && amount == grain.amount && size == grain.size && roughness == grain.roughness && seed == Self.seed)
                        decodedGrain = try GrainValues(amount: amount, size: size, roughness: roughness, seed: seed, version: version)
                    }
                }
                let reimported = try #require(decodedGrain)
                var again = values
                again.grain = reimported
                let second = try Self.recipe(again, asset: asset).encoded()
                #expect(second == first, "\(grain): recipe bytes")
                let a = ADR144GrainV5GPUTests.render(try Self.apply(values, image, kernels: kernels), Self.renderContext.exportGraphContext)
                let b = ADR144GrainV5GPUTests.render(try Self.apply(again, image, kernels: kernels), Self.renderContext.exportGraphContext)
                let copy = ADR144GrainV5GPUTests.render(try Self.apply(try Self.values(try Self.v5(grain.amount, grain.size, grain.roughness)), image,
                                                                       kernels: kernels), Self.renderContext.exportGraphContext)
                #expect(a.map(\.bitPattern) == b.map(\.bitPattern) && a.map(\.bitPattern) == copy.map(\.bitPattern), "\(grain): rendered bytes")
            }
        }
    }

    @Test("Amount 0: a version-5 grain adds no node; the graph's output equals the graph without grain bit for bit",
          .enabled(if: photoImagingMetallib != nil))
    func amountZero() throws {
        let kernels = try Self.kernels()
        let width = 64, height = 48
        let image = ADR144GrainV5GPUTests.image(ADR144GrainV5GPUTests.texture(width: width, height: height), width: width, height: height)
        let zero = try Self.v5(0, 100, 50)
        #expect(zero.version == 5)
        let values = try Self.values(zero)
        #expect(!DevelopGraph.nodes(values).contains { if case .grain = $0 { true } else { false } })
        var without = values
        without.grain = GrainValues.identity
        let a = ADR144GrainV5GPUTests.render(try Self.apply(values, image, kernels: kernels), Self.renderContext.exportGraphContext)
        let b = ADR144GrainV5GPUTests.render(try Self.apply(without, image, kernels: kernels), Self.renderContext.exportGraphContext)
        #expect(a.map(\.bitPattern) == b.map(\.bitPattern))
        let bare = try ProcessBump2.$testOverride.withValue(true) { try DevelopGraph.apply(DevelopValues(grain: zero), to: image, kernels: kernels) }
        #expect(ADR144GrainV5GPUTests.render(bare, Self.renderContext.exportGraphContext).map(\.bitPattern)
            == ADR144GrainV5GPUTests.render(image, Self.renderContext.exportGraphContext).map(\.bitPattern), "grain alone at Amount 0 is the input")
    }

    // MARK: L-REG

    @Test("L-REG: version-1 and version-4 grain recipes compile to the same nodes and render the same bytes with the switch on and off, and never reach grain v5",
          .enabled(if: photoImagingMetallib != nil))
    func legacyRecipes() throws {
        let kernels = try Self.kernels()
        let width = 160, height = 120
        let image = ADR144GrainV5GPUTests.image(ADR144GrainV5GPUTests.texture(width: width, height: height), width: width, height: height)
        let frame = EffectsFrame.whole(imageWidth: width, imageHeight: height)
        for grain in [try GrainValues(amount: 25, size: 20, roughness: 38, seed: 1_653_368_407, version: 1),
                      try GrainValues(amount: 30, size: 47, roughness: 65, seed: Self.seed, version: 4),
                      try GrainValues(amount: 15, size: 18, roughness: 36, seed: Self.seed, version: 4)] {
            let values = try Self.values(grain)
            let nodesOff = ProcessBump2.$testOverride.withValue(false) { DevelopGraph.nodes(values) }
            let nodesOn = ProcessBump2.$testOverride.withValue(true) { DevelopGraph.nodes(values) }
            #expect(nodesOff == nodesOn && nodesOn.contains(.grain(grain)))
            let before = GrainFieldV5Processor.statistics.withLock { $0.gpu + $0.cpu }
            let off = try ProcessBump2.$testOverride.withValue(false) { try DevelopGraph.apply(values, to: image, kernels: kernels, frame: frame) }
            let on = try ProcessBump2.$testOverride.withValue(true) { try DevelopGraph.apply(values, to: image, kernels: kernels, frame: frame) }
            for context in [Self.renderContext.exportGraphContext, Self.renderContext.graphContext] {
                #expect(ADR144GrainV5GPUTests.render(off, context).map(\.bitPattern) == ADR144GrainV5GPUTests.render(on, context).map(\.bitPattern),
                        "v\(grain.version) \(grain.amount)/\(grain.size)/\(grain.roughness)")
            }
            #expect(GrainFieldV5Processor.statistics.withLock { $0.gpu + $0.cpu } == before, "v\(grain.version) never runs the v5 field")
            #expect(DevelopRenderEngine.declaredExportHalo(values, imageWidth: width, imageHeight: height) == 0, "v1/v4 grain is pointwise")
            #expect(ViewGeometry.outputOperatorHalo(for: values) == ViewGeometry.outputOperatorHalo)
        }
    }
}
