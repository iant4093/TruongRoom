import CoreGraphics
import CoreImage
import Foundation
import PhotoDomain
import Testing
@testable import PhotoImaging

/// The resample part of Tests/Fixtures/geometry/perspective-fixtures.json (make_perspective_fixtures.py,
/// from the independent oracle's perspective mode).
struct S16bImagingFixtures: Decodable {
    struct Perspective: Decodable {
        let aspect: Double
        let horizontal: Double
        let rotate: Double
        let scale: Double
        let vertical: Double
        let x: Double
        let y: Double
        /// ADR-099.3: absent is version 1.
        let version: Int?

        var values: PerspectiveValues {
            get throws {
                func tenths(_ value: Double) -> Int { Int((value * 10).rounded(.toNearestOrAwayFromZero)) }
                return try PerspectiveValues(vertical: Int(vertical), horizontal: Int(horizontal), rotateTenths: tenths(rotate), aspect: Int(aspect),
                                             scale: Int(scale), xTenths: tenths(x), yTenths: tenths(y), version: version ?? 1)
            }
        }
    }

    struct Resample: Decodable {
        let name: String
        let crop: S16ImagingFixtures.Crop
        let perspective: Perspective
        let sourceWidth: Int
        let sourceHeight: Int
        let source: [Double]
        let width: Int
        let height: Int
        let opaque: Bool
        let color: [Double]
        let alpha: [Double]
        let composed: [Double]

        var raster: GeometryRaster { GeometryRaster(width: sourceWidth, height: sourceHeight, channels: 3, samples: source) }

        var values: DevelopValues {
            get throws { DevelopValues(crop: try crop.values, perspective: try perspective.values) }
        }

        var plan: GeometryPlan {
            get throws { GeometryPlan(crop: try crop.values, perspective: try perspective.values, sourceWidth: sourceWidth, sourceHeight: sourceHeight) }
        }
    }

    let resample: [Resample]

    static func load(filePath: String = #filePath) throws -> S16bImagingFixtures {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/geometry/perspective-fixtures.json")
        return try JSONDecoder().decode(S16bImagingFixtures.self, from: Data(contentsOf: url))
    }
}

/// S16b imaging: hook 4 of the one geometry resample. CPU half: the Float64 reference against the
/// oracle (color, coverage, fill behind the camera, compose), the float32 kernel statements
/// against the Float64 map (the G-5 precision argument under a homography), the graph slot and
/// preflight, and the export tiles' source regions. GPU half (needs the kernel library): the node
/// against the CPU reference with S16's G-5 rule, and the 100 % region path equal to the export
/// tile path.
@Suite("S16b imaging: perspective in the geometry node (CPU reference, kernel statements, GPU)", .serialized)
struct S16bPerspectiveImagingTests {
    let fixtures = try! S16bImagingFixtures.load()

    // MARK: CPU

    @Test("The CPU reference equals the oracle under a homography: color (≤ 1e-9 where covered), coverage (≤ 1e-9), fill, compose")
    func referenceAgainstOracle() throws {
        #expect(fixtures.resample.count >= 6)
        for fixture in fixtures.resample {
            let plan = try fixture.plan
            let output = GeometryReference.resample(fixture.raster, plan: plan)
            #expect(output.color.width == fixture.width && output.color.height == fixture.height, "\(fixture.name)")
            #expect(plan.isOpaque == fixture.opaque, "\(fixture.name)")
            var worstColor = 0.0, worstAlpha = 0.0
            for pixel in 0..<(fixture.width * fixture.height) {
                worstAlpha = max(worstAlpha, abs(output.alpha[pixel] - fixture.alpha[pixel]))
                // RGB under coverage 0 is never read downstream (G-7); the oracle writes 0 there only behind the camera.
                guard fixture.alpha[pixel] > 0 else { continue }
                for channel in 0..<3 {
                    worstColor = max(worstColor, abs(output.color.samples[pixel * 3 + channel] - fixture.color[pixel * 3 + channel]))
                }
            }
            #expect(worstColor <= 1e-9 && worstAlpha <= 1e-9, "\(fixture.name): color \(worstColor), alpha \(worstAlpha)")
            let composed = GeometryReference.composed(output)
            for index in 0..<fixture.composed.count {
                #expect(abs(composed.samples[index] - fixture.composed[index]) <= 1e-9, "\(fixture.name) composed \(index)")
            }
        }
    }

    @Test("Rotate alone takes S16's affine path (no projective uniforms); identity perspective adds no node")
    func graphSlot() throws {
        let crop = try CropValues(angleHundredths: 172)
        let rotate = PerspectiveValues.identity.with(.rotate, 15)
        #expect(DevelopGraph.nodes(DevelopValues(perspective: rotate)) == [.geometry(.identity, perspective: rotate)])
        #expect(DevelopGraph.nodes(DevelopValues(crop: crop)) == [.geometry(crop)], "S16's node is unchanged")
        #expect(DevelopGraph.nodes(DevelopValues(perspective: .identity)).isEmpty, "identity is an exact bypass")
        let warped = PerspectiveValues.identity.with(.vertical, -30)
        let compiled = DevelopGraph.compile(DevelopValues(exposure: .clamping(hundredths: 37), crop: crop, perspective: warped))
        #expect(compiled[GraphSlot.geometry.rawValue].node == .geometry(crop, perspective: warped))
        // Preflight: a perspective without the geometry kernels is refused before any work.
        let error = caughtPhotoError { try DevelopGraph.preflight(DevelopValues(perspective: warped), kernels: nil) }
        #expect(error?.code == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(), kernels: nil) } == nil)
    }

    @Test("Kernel statements in float32 under a homography stay within 2e-3 px of the Float64 map over a 7,000 px output; fill agrees")
    func kernelPrecision() throws {
        let crop = try CropValues(left: 50_000, top: 40_000, right: 950_000, bottom: 960_000, angleHundredths: 172, aspect: .free)
        let perspective = try PerspectiveValues(vertical: -60, horizontal: 35, rotateTenths: 25, aspect: 20, scale: 120, xTenths: -125, yTenths: 80,
                                                version: 1)
        let plan = GeometryPlan(crop: crop, perspective: perspective, sourceWidth: 6960, sourceHeight: 4640)
        let matrix = try #require(plan.projective)
        var worst = 0.0, compared = 0
        for tile in GeometryExportTiling.bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight).flatMap({ $0 }).enumerated()
            where tile.offset % 7 == 0 {
            let anchor = GeometryExportTiling.anchor(of: tile.element)
            let uniforms = GeometryKernelUniforms(projective: matrix, anchor: anchor, outputWidth: plan.outputWidth, outputHeight: plan.outputHeight,
                                                  surfaceWidth: 6960, surfaceHeight: 4640, imageOriginX: 0, imageOriginY: 0, imageHeight: 4640,
                                                  opaque: plan.isOpaque)
            for (dx, dy) in [(0, 0), (tile.element.width - 1, 0), (0, tile.element.height - 1), (tile.element.width - 1, tile.element.height - 1)] {
                let x = Double(tile.element.x + dx) + 0.5, y = Double(tile.element.y + dy) + 0.5
                let exact = GeometryPlan.projectiveSource(output: GeometryPoint(x: x, y: y), matrix: matrix)
                let kernel = uniforms.projectiveKernelSample(outputX: Float(x), outputY: Float(y))
                #expect((exact == nil) == (kernel == nil), "fill agrees at \(x),\(y)")
                guard let exact, let kernel else { continue }
                let kx = Double(kernel.tapX) + Double(kernel.fx) + 0.5, ky = Double(kernel.tapY) + Double(kernel.fy) + 0.5
                worst = max(worst, max(abs(kx - exact.x), abs(ky - exact.y)))
                compared += 1
            }
        }
        writeS16Evidence("s16b-kernel-precision.json", ["worstPx": worst, "compared": compared])
        #expect(compared > 50 && worst <= 2e-3, "worst \(worst) px over \(compared) points")
        // Double-float homography (batch B1-C): a few float32 ulps of one pixel (measured 1.1e-7; was 4.3e-5).
        #expect(worst <= 1e-6, "worst \(worst) px over \(compared) points")
    }

    @Test("Behind the camera: the uniforms pick an anchor in front, or mark the whole output as fill")
    func anchorChoice() throws {
        let plan = GeometryPlan(crop: CropValues.identity.with(constrain: false),
                                perspective: try PerspectiveValues(vertical: 100, horizontal: 100, scale: 50, xTenths: -1000, yTenths: 1000, version: 1),
                                sourceWidth: 120, sourceHeight: 90)
        let matrix = try #require(plan.projective)
        // The top-left corner is behind the camera (the oracle agrees: w < 0 there).
        #expect(matrix.homogeneous(GeometryPoint(x: 0.5, y: 0.5)).w < 0)
        let uniforms = GeometryKernelUniforms(projective: matrix, anchor: GeometryPoint(x: 0, y: 0), outputWidth: 120, outputHeight: 90,
                                              surfaceWidth: 120, surfaceHeight: 90, imageOriginX: 0, imageOriginY: 0, imageHeight: 90, opaque: false)
        #expect(uniforms.persp[3] == 1 && uniforms.persp[2] > 1e-3 && uniforms.extra[3] == 0, "another anchor in front was chosen")
        let reference = GeometryReference.resample(s16Texture(width: 120, height: 90), plan: plan)
        for (x, y) in [(0, 0), (60, 45), (119, 89), (5, 80)] {
            let kernel = uniforms.projectiveKernelSample(outputX: Float(x) + 0.5, outputY: Float(y) + 0.5)
            let alpha = reference.alpha[y * 120 + x]
            #expect(abs(Double(kernel?.alpha ?? 0) - alpha) <= 1e-3, "\(x),\(y): kernel \(kernel?.alpha ?? 0) vs reference \(alpha)")
        }
    }

    @Test("Export tiles under a warp read their source boxes (taps included), never less; an unbounded tile reads everything")
    func tileRegions() throws {
        let plan = GeometryPlan(crop: try CropValues(angleHundredths: -1300), perspective: try PerspectiveValues(vertical: 45, horizontal: -30),
                                sourceWidth: 2000, sourceHeight: 1500)
        for band in GeometryExportTiling.bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight, tile: 256) {
            for tile in band {
                let bounds = plan.sourceBounds(ofOutput: tile, halo: 2)
                for (dx, dy) in [(0, 0), (tile.width - 1, tile.height - 1), (tile.width / 2, 0), (0, tile.height / 2)] {
                    let source = plan.sourcePoint(output: GeometryPoint(x: Double(tile.x + dx) + 0.5, y: Double(tile.y + dy) + 0.5))
                    guard source.x.isFinite else { continue }
                    let tapX = Int((source.x - 0.5).rounded(.down)), tapY = Int((source.y - 0.5).rounded(.down))
                    for (tx, ty) in [(tapX - 1, tapY - 1), (tapX + 2, tapY + 2)] {
                        let cx = min(max(tx, 0), 1999), cy = min(max(ty, 0), 1499)
                        #expect(bounds.contains(PixelRect(x: cx, y: cy, width: 1, height: 1)), "tile \(tile) misses tap \(cx),\(cy)")
                    }
                }
            }
        }
        // Regression (batch B1-C, first compile round): the last column tile of the top band maps above the image;
        // its taps read row 0, which an intersection of the unclamped box with the source had dropped. Every
        // pixel of that tile, every tap, clamped as the kernel clamps.
        let failing = PixelRect(x: 1792, y: 0, width: 208, height: 512)
        #expect(plan.outputWidth == 2000 && GeometryExportTiling.bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight, tile: 256).first?.last == failing)
        for halo in [0, 2] {
            let bounds = plan.sourceBounds(ofOutput: failing, halo: halo)
            var missed = 0, clampedTaps = 0, taps = 0
            for y in failing.y..<failing.maxY {
                for x in failing.x..<failing.maxX {
                    let source = plan.sourcePoint(output: GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
                    guard source.x.isFinite, source.y.isFinite else { continue }
                    let tapX = (source.x - 0.5).rounded(.down), tapY = (source.y - 0.5).rounded(.down)
                    for dy in -1...2 {
                        for dx in -1...2 {
                            let cx = Int(min(max(tapX + Double(dx), 0), 1999)), cy = Int(min(max(tapY + Double(dy), 0), 1499))
                            taps += 1
                            if Double(cx) != tapX + Double(dx) || Double(cy) != tapY + Double(dy) { clampedTaps += 1 }
                            if !bounds.contains(PixelRect(x: cx, y: cy, width: 1, height: 1)) { missed += 1 }
                        }
                    }
                }
            }
            #expect(missed == 0 && clampedTaps > 0 && taps > 1_000_000, "halo \(halo): \(missed) of \(taps) taps outside \(bounds); \(clampedTaps) clamped")
            #expect(bounds.y == 0 && !bounds.isEmpty, "the clamped edge row is in the box: \(bounds)")
        }
        // A rectangle whose preimage is wholly outside the source still reads the nearest edge texels.
        let outside = GeometryPlan(crop: try CropValues(left: 0, top: 0, right: 100_000, bottom: 100_000, angleHundredths: 4500, aspect: .free, constrain: false),
                                   sourceWidth: 400, sourceHeight: 300)
        let corner = outside.sourceBounds(ofOutput: PixelRect(x: 0, y: 0, width: 4, height: 4))
        #expect(!corner.isEmpty && PixelRect(x: 0, y: 0, width: 400, height: 300).contains(corner), "\(corner)")
        let estimate = GeometryExportTiling.estimate(plan: plan, bitDepth: 16, halo: 2)
        writeS16Evidence("s16b-export-estimate.json", ["graphPhaseBytes": estimate.graphPhaseBytes, "largestTileSource": "\(estimate.largestTileSource)"])
        #expect(estimate.largestTileSource.width > 0)
    }

    // MARK: GPU

    @Test("G-5 under a homography: the GPU node equals the CPU reference (S16's tolerance rule); coverage within 1e-3; fill is 0",
          .enabled(if: photoImagingMetallib != nil))
    func gpuAgainstReference() throws {
        let kernels = try S16GeometryKernelTests.kernels()
        var rows: [[String: Any]] = []
        for fixture in fixtures.resample {
            let plan = try fixture.plan
            let reference = GeometryReference.resample(fixture.raster, plan: plan)
            let staged = try DevelopGraph.applyStages(try fixture.values, to: S16GeometryKernelTests.image(fixture.raster), surface: nil, anchor: nil,
                                                      kernels: kernels)
            let whole = PixelRect(x: 0, y: 0, width: fixture.width, height: fixture.height)
            let rgba = S16GeometryKernelTests.render(staged.image, rect: whole, outputHeight: fixture.height)
            // The brief's G-5 tolerance alone (2⁻¹¹ relative + one half-float ulp), no position allowance: since batch
            // B1-C's lease pass the kernel evaluates the homography in double-float (position within 1e-6 px).
            var worstColor = 0.0, worstAlpha = 0.0, beyondBrief = 0
            for pixel in 0..<(fixture.width * fixture.height) {
                let alpha = reference.alpha[pixel]
                worstAlpha = max(worstAlpha, abs(Double(rgba[pixel * 4 + 3]) - alpha))
                #expect(rgba[pixel * 4].isFinite && rgba[pixel * 4 + 3].isFinite, "\(fixture.name): never a NaN")
                guard alpha > 0 else { continue }
                for channel in 0..<3 {
                    let expected = reference.color.samples[pixel * 3 + channel]
                    let difference = abs(Double(rgba[pixel * 4 + channel]) - expected)
                    worstColor = max(worstColor, difference)
                    let brief = S16GeometryKernelTests.briefTolerance(expected)
                    if difference > brief { beyondBrief += 1 }
                }
            }
            var records: [[String: Any]] = []
            if beyondBrief > 0, let matrix = plan.projective(surfaceWidth: fixture.raster.width, surfaceHeight: fixture.raster.height) {
                // The node's own uniforms (anchor: the output center, as applyGeometry chooses without one).
                let uniforms = GeometryKernelUniforms(
                    projective: matrix, anchor: GeometryPoint(x: Double(fixture.width / 2), y: Double(fixture.height / 2)), outputWidth: fixture.width,
                    outputHeight: fixture.height, surfaceWidth: fixture.raster.width, surfaceHeight: fixture.raster.height, imageOriginX: 0,
                    imageOriginY: 0, imageHeight: fixture.raster.height, opaque: plan.isOpaque)
                records = S16GeometryKernelTests.beyondBriefRecords(
                    rgba, reference: reference, source: fixture.raster, rect: whole, path: "whole output",
                    exact: { GeometryPlan.projectiveSource(output: $0, matrix: matrix) },
                    kernel: { x, y in uniforms.projectiveKernelSample(outputX: x, outputY: y).map { ($0.tapX, $0.tapY, $0.fx, $0.fy) } })
            }
            rows.append(["name": fixture.name, "worstColor": worstColor, "worstAlpha": worstAlpha, "beyondBrief": beyondBrief,
                         "beyondBriefSamples": records])
            #expect(worstAlpha <= 1e-3, "\(fixture.name): alpha \(worstAlpha)")
            #expect(beyondBrief == 0, "\(fixture.name): \(beyondBrief) sample(s) beyond 2⁻¹¹ relative + one half-float ulp: \(records)")
        }
        writeS16Evidence("s16b-gpu-vs-reference.json", rows)
    }

    @Test("G-5 second half under a homography: the 100 % region path equals the export tile path",
          .enabled(if: photoImagingMetallib != nil))
    func tileEqualsRegion() throws {
        let kernels = try S16GeometryKernelTests.kernels()
        let source = s16Texture(width: 300, height: 200)
        let crop = try CropValues(left: 30_000, top: 50_000, right: 970_000, bottom: 950_000, angleHundredths: 250, aspect: .free)
        let values = DevelopValues(crop: crop, perspective: try PerspectiveValues(vertical: -35, horizontal: 20, scale: 110))
        let plan = GeometryPlan(crop: crop, perspective: values.perspective, sourceWidth: 300, sourceHeight: 200)
        let wholeImage = S16GeometryKernelTests.image(source)
        var worst: Float = 0
        for tile in GeometryExportTiling.bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight, tile: 96).flatMap({ $0 }) {
            let anchor = GeometryExportTiling.anchor(of: tile)
            let export = try DevelopGraph.applyStages(values, to: wholeImage, surface: nil, anchor: anchor, kernels: kernels)
            let bounds = plan.sourceBounds(ofOutput: tile, halo: 2)
            let surface = GeometrySurface(sourceWidth: 300, sourceHeight: 200, surfaceWidth: 300, surfaceHeight: 200, originX: bounds.x,
                                          originY: bounds.y, imageWidth: bounds.width, imageHeight: bounds.height)
            let region = try DevelopGraph.applyStages(values, to: S16GeometryKernelTests.image(source, region: bounds), surface: surface,
                                                      anchor: anchor, kernels: kernels)
            let a = S16GeometryKernelTests.render(export.image, rect: tile, outputHeight: plan.outputHeight)
            let b = S16GeometryKernelTests.render(region.image, rect: tile, outputHeight: plan.outputHeight)
            for index in a.indices { worst = max(worst, abs(a[index] - b[index])) }
        }
        #expect(worst == 0, "the same map, anchor and kernel read the same texels: \(worst)")
    }

    @Test("Tile versus whole under a warp: the tile that maps above the image (clamped taps) renders the same from its source box",
          .enabled(if: photoImagingMetallib != nil))
    func clampedTileEqualsWhole() throws {
        let kernels = try S16GeometryKernelTests.kernels()
        let source = s16Texture(width: 2000, height: 1500)
        let crop = try CropValues(angleHundredths: -1300)
        let values = DevelopValues(crop: crop, perspective: try PerspectiveValues(vertical: 45, horizontal: -30))
        let plan = GeometryPlan(crop: crop, perspective: values.perspective, sourceWidth: 2000, sourceHeight: 1500)
        let wholeImage = S16GeometryKernelTests.image(source)
        var worst: Float = 0, compared = 0, covered = 0
        // The regression tile, its neighbor, and the other three corner tiles of the output.
        let bands = GeometryExportTiling.bands(outputWidth: plan.outputWidth, outputHeight: plan.outputHeight)
        let tiles = [PixelRect(x: 1792, y: 0, width: 208, height: 512), bands[0][bands[0].count - 2], bands[0][0],
                     bands[bands.count - 1][0], bands[bands.count - 1][bands[0].count - 1]]
        for tile in tiles {
            let anchor = GeometryExportTiling.anchor(of: tile)
            let export = try DevelopGraph.applyStages(values, to: wholeImage, surface: nil, anchor: anchor, kernels: kernels)
            let bounds = plan.sourceBounds(ofOutput: tile, halo: 2)
            #expect(!bounds.isEmpty, "\(tile)")
            let surface = GeometrySurface(sourceWidth: 2000, sourceHeight: 1500, surfaceWidth: 2000, surfaceHeight: 1500, originX: bounds.x,
                                          originY: bounds.y, imageWidth: bounds.width, imageHeight: bounds.height)
            let region = try DevelopGraph.applyStages(values, to: S16GeometryKernelTests.image(source, region: bounds), surface: surface,
                                                      anchor: anchor, kernels: kernels)
            let a = S16GeometryKernelTests.render(export.image, rect: tile, outputHeight: plan.outputHeight)
            let b = S16GeometryKernelTests.render(region.image, rect: tile, outputHeight: plan.outputHeight)
            #expect(a.count == b.count && a.count == tile.width * tile.height * 4)
            for index in a.indices {
                worst = max(worst, abs(a[index] - b[index]))
                if index % 4 == 3, a[index] > 0 { covered += 1 }
            }
            compared += a.count
        }
        #expect(worst == 0 && compared > 0 && covered > 0, "worst \(worst) over \(compared) values (\(covered) covered pixels)")
    }
}
