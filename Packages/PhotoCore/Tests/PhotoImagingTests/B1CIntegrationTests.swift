import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// Batch B1-C integration (S16, S16b, S17a on batches B1-A and B1-B): the geometry slot against
/// the stages on both sides of it.
/// - S15 × S16/S16b: the frame the post-crop vignette and grain get after a geometry node (the
///   G-9 checks on a frame built from a real plan, not from typed numbers);
/// - S13 × S16/S16b: what the sharpening mask statistic is keyed on;
/// - S09b × S16 (ADR-063): the refined fit frame's size, its fill and the tiles it is read in.
@Suite("Batch B1-C integration: geometry with the effects frame, the sharpening statistic and refine on settle", .serialized)
struct B1CIntegrationTests {
    static let r7 = (width: 6960, height: 4640)

    /// S16's straighten example (brief section 2): θ = 1.72° on an R7 frame, the inscribed 3:2 crop.
    static func straightened(turns: Int = 0, flip: Bool = false) throws -> CropValues {
        try CropValues(left: 21_335, top: 21_335, right: 978_665, bottom: 978_665, angleHundredths: 172, aspect: .original,
                       dihedral: .turns(turns, flipH: flip))
    }

    // MARK: S15 × S16/S16b: the effects frame of a geometry plan

    @Test("The grain lattice coordinate of an output pixel is the straightened-frame point the resample reads there: 8 turns and flips, full resolution and the fit surface")
    func latticeFollowsTheResample() throws {
        var worst = 0.0, worstRounded = 0.0
        for element in DihedralTransform.allCases {
            let crop = try Self.straightened(turns: element.quarterTurns, flip: element.flipH)
            let plan = GeometryPlan(crop: crop, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
            for surface in [(width: Self.r7.width, height: Self.r7.height), (width: 2560, height: 1707)] {
                let output = plan.surfaceOutputSize(surfaceWidth: surface.width, surfaceHeight: surface.height)
                let frame = EffectsFrame(plan: plan, outputWidth: output.width, outputHeight: output.height)
                #expect(frame.isValid && frame.outputWidth == output.width && frame.originX == 0 && frame.originY == 0)
                // The frame with the rounded pixel size of K instead (what the lattice must not use).
                let rounded = EffectsFrame(
                    sourceWidth: plan.sourceWidth, sourceHeight: plan.sourceHeight, frameX: frame.frameX, frameY: frame.frameY,
                    frameWidth: Double(plan.cropWidth), frameHeight: Double(plan.cropHeight), angle: frame.angle, dihedral: frame.dihedral,
                    outputWidth: output.width, outputHeight: output.height
                )
                let affine = plan.affine(surfaceWidth: surface.width, surfaceHeight: surface.height)
                let sx = Double(Self.r7.width) / Double(surface.width), sy = Double(Self.r7.height) / Double(surface.height)
                let pixels = [(0, 0), (1, 0), (0, 1), (17, 5), (output.width - 1, output.height - 1), (output.width / 2, output.height / 3)]
                for (i, j) in pixels {
                    // Where the resample reads the surface for this output pixel, in full-resolution source pixels…
                    let read = affine.source(GeometryPoint(x: Double(i) + 0.5, y: Double(j) + 0.5))
                    // …and that point in the straightened frame T: q = R(−θ)·(p_S − c) + c (S16 brief section 3).
                    let expected = frame.latticePoint(ofSource: (x: read.x * sx, y: read.y * sy))
                    let lattice = frame.latticePoint(i: i, j: j)
                    worst = max(worst, abs(lattice.x - expected.x), abs(lattice.y - expected.y))
                    let other = rounded.latticePoint(i: i, j: j)
                    worstRounded = max(worstRounded, abs(other.x - expected.x), abs(other.y - expected.y))
                }
            }
        }
        #expect(worst <= 1e-8, "the lattice follows the resample: \(worst) px")
        #expect(worstRounded >= 0.01, "the rounded crop size would move the lattice against the photo: \(worstRounded) px")
    }

    @Test("S15's G-9 frame is the frame of S16's straighten example; Rotate joins the angle; a homography leaves the frame alone")
    func g9FrameIsThePlans() throws {
        let crop = try Self.straightened(turns: 1, flip: true)
        let plan = GeometryPlan(crop: crop, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        let frame = EffectsFrame(plan: plan, outputWidth: plan.outputWidth, outputHeight: plan.outputHeight)
        let g9 = S15EffectsOperatorTests.g9Frame(turns: 1, flip: true)
        #expect(abs(frame.frameX - g9.frameX) < 1e-3 && abs(frame.frameY - g9.frameY) < 1e-3)
        // S15 typed the brief's closed-form rectangle (6663.015 × 4442.010); the recipe stores its edges in millionths.
        #expect(abs(frame.frameWidth - g9.frameWidth) < 5e-3 && abs(frame.frameHeight - g9.frameHeight) < 5e-3)
        #expect(frame.angle == 1.72 && frame.dihedral == g9.dihedral)
        #expect(frame.outputWidth == g9.outputWidth && frame.outputHeight == g9.outputHeight)
        #expect(frame.cropPixelWidth == 6663 && frame.cropPixelHeight == 4442 && frame.sourceWidth == 6960 && frame.sourceHeight == 4640)
        // The vignette is defined on the output frame: the turned frame's sides are exchanged.
        #expect(abs(frame.vignetteWidth - 4442.01) < 5e-3 && abs(frame.vignetteHeight - 6663.015) < 5e-3)
        // The lattice step is one source pixel at full resolution (to the rounding of K's size).
        #expect(abs(frame.stepX - 1) < 1e-5 && abs(frame.stepY - 1) < 1e-5)

        // S16b: the perspective's Rotate is part of step 3's angle (tenths of a degree)…
        // (version 1 adds the slider value; version 2, ADR-099.3, subtracts it: Lightroom's Rotate turns the other way).
        for (version, expected) in [(1, 3.22), (2, 0.22)] {
            let rotate = try PerspectiveValues(rotateTenths: 15, version: version)
            let rotated = GeometryPlan(crop: crop, perspective: rotate, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
            let rotatedFrame = EffectsFrame(plan: rotated, outputWidth: rotated.outputWidth, outputHeight: rotated.outputHeight)
            #expect(abs(rotatedFrame.angle - expected) < 1e-12, "v\(version)")
            #expect(abs(rotatedFrame.angle * Double.pi / 180 - rotated.angleRadians) < 1e-12)
        }
        // …and a homography acts between T and S: the lattice in T is the same (grain is never warped).
        let warp = PerspectiveValues.identity.with(.vertical, 40).with(.horizontal, -25)
        let warped = GeometryPlan(crop: crop, perspective: warp, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        let warpedFrame = EffectsFrame(plan: warped, outputWidth: warped.outputWidth, outputHeight: warped.outputHeight)
        #expect(warpedFrame == frame)
    }

    @Test("The graph's geometry slot sits between sharpening and the two crop-relative stages")
    func slotOrder() {
        #expect(GraphSlot.sharpen < GraphSlot.geometry && GraphSlot.geometry < GraphSlot.postCropVignette && GraphSlot.geometry < GraphSlot.grain)
        var values = DevelopValues.identity
        values.crop = CropValues.identity.rotated(clockwise: true)
        #expect(DevelopGraph.nodes(values).count == 1, "a turn alone is one geometry node")
        #expect(PhotoImagingKernels.kernelVersion >= 5, "the geometry kernels arrived with version 5 (batch B1-C)")
    }

    // MARK: S13 × S16/S16b: the sharpening mask statistic

    @Test("A crop, an angle, a turn, a flip or a Transform value does not change the mask statistic's key (the statistic is the pre-geometry frame's)")
    func geometryDoesNotKeyTheStatistic() throws {
        let base = B1BIntegrationTests.sharpened
        var cropped = base
        cropped.crop = try Self.straightened(turns: 1, flip: true)
        var warped = base
        warped.perspective = PerspectiveValues.identity.with(.vertical, 20).with(.rotate, 15)
        var both = cropped
        both.perspective = warped.perspective
        for values in [cropped, warped, both] {
            #expect(B1BIntegrationTests.key(values) == B1BIntegrationTests.key(base))
        }
        // An operation before the sharpen stage still gives its own statistic, cropped or not.
        var toned = cropped
        toned.exposure = .clamping(hundredths: 50)
        #expect(B1BIntegrationTests.key(toned) != B1BIntegrationTests.key(cropped))
    }

    @Test("The sharpening views of a turned photo have the shown frame's shape: Masking, Radius and Detail go through the photo's geometry node, Amount is the final frame in gray",
          .enabled(if: photoImagingMetallib != nil))
    func sharpeningViewsFollowTheGeometry() async throws {
        let engine = try S09bFitRefinementTests.engine()
        defer { engine.shutdown() }
        let source = S09bFitRefinementTests.source(0xC3)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        var values = B1BIntegrationTests.sharpened
        values.crop = CropValues.identity.rotated(clockwise: true)
        let plain = try await engine.render(S09bFitRefinementTests.request(source, recipe: "turned-sharp", values: values, canvas: (320, 320)))
        // 426 × 640 fitted in 320 × 320: 213 × 320.
        #expect(plain.imageWidth == 426 && plain.imageHeight == 640 && plain.texture.width == 213 && plain.texture.height == 320)
        for view in SharpenDiagnosticView.allCases {
            let request = S09bFitRefinementTests.request(
                source, recipe: "turned-sharp", values: values, canvas: (320, 320),
                diagnostic: .sharpening(view, controlID: "sharpen.masking", gestureID: UUID())
            )
            let frame = try await engine.render(request)
            #expect(frame.imageWidth == 426 && frame.imageHeight == 640, "\(view.rawValue): the shown frame, not the source's")
            #expect(frame.texture.width == plain.texture.width && frame.texture.height == plain.texture.height, "\(view.rawValue)")
        }
    }

    // MARK: S09b × S16 (ADR-063): the refined fit frame

    @Test("A band read in side-by-side parts (the export's output tiles) gives the refined frame of the band read whole, bit for bit")
    func tiledBandsEqualWholeBands() async throws {
        let width = 203, height = 157, toWidth = 61, toHeight = 47
        let source = S09bViewResamplerTests.noise(width: width, height: height, seed: 31)
        let image = Pixels.image(source, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let working = try DevelopGraph.apply(DevelopValues(exposure: .clamping(hundredths: 37)), to: image)
        let engine = try S09bFitRefinementTests.engine(bandRows: 64)
        defer { engine.shutdown() }
        let whole = try await engine.resampleToView(working, sourceWidth: width, sourceHeight: height, width: toWidth, height: toHeight,
                                                    retaining: nil)
        // The export's tiling of this output with 64-pixel tiles: 3 bands of 4 tiles (the last ones narrower and shorter).
        var bands: [RefineBand] = []
        for tiles in GeometryExportTiling.bands(outputWidth: width, outputHeight: height, tile: 64, bandRows: 64) {
            let first = try #require(tiles.first)
            let parts = tiles.map { RefineBandPart(x: $0.x, width: $0.width, image: UncheckedCIImage(working)) }
            bands.append(RefineBand(row: first.y, rows: first.height, parts: parts))
        }
        #expect(bands.count == 3 && bands[0].parts.count == 4 && bands[2].rows == 29 && bands[0].parts[3].width == 11)
        let tiled = try await engine.resampleToView(bands: bands, sourceWidth: width, sourceHeight: height, width: toWidth, height: toHeight,
                                                    retaining: nil)
        #expect(tiled.bands == 3 && whole.bands == 3)
        #expect(tiled.pixels == whole.pixels, "the parts of a band land in their own columns")
    }

    @Test("A refined fit frame has the shown frame's size: a quarter turn exchanges the sides, and the refined frame replaces the fast one without a jump",
          .enabled(if: photoImagingMetallib != nil))
    func refinedFrameHasTheShownSize() async throws {
        let engine = try S09bFitRefinementTests.engine()
        defer { engine.shutdown() }
        let source = S09bFitRefinementTests.source(0xC1)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let turned = DevelopValues(crop: CropValues.identity.rotated(clockwise: true))
        let request = S09bFitRefinementTests.request(source, recipe: "turned", values: turned, canvas: (320, 320))
        let fast = try await engine.render(request)
        // 426 × 640 fitted in 320 × 320: 213 × 320.
        #expect(fast.tier == .fast && fast.texture.width == 213 && fast.texture.height == 320)
        #expect(fast.imageWidth == 426 && fast.imageHeight == 640)
        let located = try #require(engine.refinedKey(for: request, tier: .full))
        #expect(located.shownWidth == 426 && located.shownHeight == 640, "the frame the view shows")
        #expect(located.fullWidth == 640 && located.fullHeight == 426, "the source the refinement decodes")
        #expect(located.key.width == fast.texture.width && located.key.height == fast.texture.height)
        #expect(engine.cacheRefinedFrameForTesting(request, tier: .full, value: 0.25))
        let refined = try await engine.render(request)
        #expect(refined.tier == .full && refined.identity == fast.identity)
        #expect(refined.texture.width == fast.texture.width && refined.texture.height == fast.texture.height)
        #expect(refined.imageWidth == fast.imageWidth && refined.imageHeight == fast.imageHeight && refined.displayScale == fast.displayScale)
        // Uncropped, nothing changed: the frame has the source's shape.
        let plain = S09bFitRefinementTests.request(source, recipe: "plain", canvas: (320, 320))
        let plainKey = try #require(engine.refinedKey(for: plain, tier: .full))
        #expect(plainKey.key.width == 320 && plainKey.key.height == 213 && plainKey.shownWidth == 640 && plainKey.shownHeight == 426)
    }

    @Test("With fill in the frame, a clipping map or the J overlay is not answered from the refined frame (it would mark the fill as clipped); without fill it is",
          .enabled(if: photoImagingMetallib != nil))
    func fillIsNeverMarkedThroughTheRefinedFrame() async throws {
        let engine = try S09bFitRefinementTests.engine()
        defer { engine.shutdown() }
        let source = S09bFitRefinementTests.source(0xC2)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        // 10° with Constrain off: the corners of the frame are fill.
        let tilted = DevelopValues(crop: try CropValues(angleHundredths: 1000, constrain: false))
        let plain = S09bFitRefinementTests.request(source, recipe: "tilted", values: tilted)
        #expect(engine.cacheRefinedFrameForTesting(plain, tier: .full, value: 0.25))
        let shown = try await engine.renderRefinedIfCached(plain, started: 0)
        #expect(shown?.tier == .full, "the settled view itself is the refined frame")
        let overlay = S09bFitRefinementTests.request(source, recipe: "tilted", values: tilted, clipIndicators: true)
        let overlayFromCache = try await engine.renderRefinedIfCached(overlay, started: 0) != nil
        #expect(!overlayFromCache, "J on a frame with fill takes the fast path")
        let map = S09bFitRefinementTests.request(source, recipe: "tilted", values: tilted,
                                                 diagnostic: .highlightClipping(controlID: "tone.highlights", gestureID: UUID()))
        let mapFromCache = try await engine.renderRefinedIfCached(map, started: 0) != nil
        #expect(!mapFromCache, "the Option map on a frame with fill takes the fast path")
        // A quarter turn covers every output pixel: display state goes on top of the refined frame as before.
        let turned = DevelopValues(crop: CropValues.identity.rotated(clockwise: true))
        let turnedPlain = S09bFitRefinementTests.request(source, recipe: "turned", values: turned)
        #expect(engine.cacheRefinedFrameForTesting(turnedPlain, tier: .full, value: 0.25))
        let turnedOverlay = S09bFitRefinementTests.request(source, recipe: "turned", values: turned, clipIndicators: true)
        let turnedFromCache = try await engine.renderRefinedIfCached(turnedOverlay, started: 0) != nil
        #expect(turnedFromCache)
    }
}
