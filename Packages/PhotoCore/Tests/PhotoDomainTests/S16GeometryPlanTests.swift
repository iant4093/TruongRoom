import Foundation
import PhotoDomain
import Testing

/// S16 geometry value math against the independent oracle's fixtures
/// (Tests/Fixtures/geometry/geometry-fixtures.json, from Tests/IndependentVerifier/s16_oracle.py):
/// the inverse map (G-2), output sizes, coverage and the opaque rule (G-7, domain half), exact
/// dihedral placement (G-4), source regions for export tiles (C16-11) and the forward map.
@Suite("S16 domain: geometry plan, inverse and forward map, coverage, regions")
struct S16GeometryPlanTests {
    let fixtures = try! S16GeometryFixtures.load()

    @Test("G-2 F-ROT: a positive angle turns the content counterclockwise; the mapped point equals the oracle's")
    func rotationFixture() throws {
        let fixture = fixtures.analytic.frot
        let plan = GeometryPlan(crop: try fixture.crop.values, sourceWidth: fixture.width, sourceHeight: fixture.height)
        let source = plan.sourcePoint(output: GeometryPoint(x: fixture.output[0], y: fixture.output[1]))
        #expect(abs(source.x - fixture.source[0]) < 1e-9 && abs(source.y - fixture.source[1]) < 1e-9, "\(source)")
        // The right middle of the output shows source content from below the middle row: the
        // content went up on the right, which is counterclockwise on screen.
        #expect(source.y > Double(fixture.height) / 2 + 50 && source.x < Double(fixture.width))
        #expect(!plan.isOpaque && plan.outputWidth == fixture.width && plan.outputHeight == fixture.height)
    }

    @Test("G-2: crop and output sizes (rounding half away from zero, the locked-aspect rule, odd turns exchange)")
    func sizes() throws {
        #expect(fixtures.analytic.sizes.count >= 7)
        for fixture in fixtures.analytic.sizes {
            let crop = try fixture.crop.values
            let size = GeometryPlan.cropSize(crop, sourceWidth: fixture.sourceWidth, sourceHeight: fixture.sourceHeight)
            #expect([size.width, size.height] == fixture.cropSize, "\(crop)")
            let plan = GeometryPlan(crop: crop, sourceWidth: fixture.sourceWidth, sourceHeight: fixture.sourceHeight)
            #expect([plan.outputWidth, plan.outputHeight] == fixture.outputSize, "\(crop)")
            #expect([plan.cropWidth, plan.cropHeight] == fixture.cropSize)
            let whole = plan.surfaceOutputSize(surfaceWidth: fixture.sourceWidth, surfaceHeight: fixture.sourceHeight)
            #expect(whole.width == plan.outputWidth && whole.height == plan.outputHeight)
        }
    }

    @Test("Identity is the identity map; a pure turn or flip is an exact permutation of pixel centers (no resampling error)")
    func exactDihedral() throws {
        let identity = GeometryPlan(crop: .identity, sourceWidth: 6960, sourceHeight: 4640)
        #expect(identity.isRenderIdentity && identity.isOpaque && identity.outputWidth == 6960 && identity.outputHeight == 4640)
        let affine = identity.affine
        #expect(affine.m00 == 1 && affine.m01 == 0 && affine.m10 == 0 && affine.m11 == 1 && affine.determinant == 1)
        #expect(identity.sourcePoint(output: GeometryPoint(x: 123.5, y: 4567.5)) == GeometryPoint(x: 123.5, y: 4567.5))
        for element in DihedralTransform.allCases {
            for (width, height) in [(5, 3), (6960, 4640), (4640, 6960), (1, 7)] {
                let plan = GeometryPlan(crop: CropValues.identity.with(dihedral: element), sourceWidth: width, sourceHeight: height)
                let size = element.outputSize(width: width, height: height)
                #expect(plan.outputWidth == size.width && plan.outputHeight == size.height && plan.isOpaque, "\(element) \(width)x\(height)")
                let matrix = plan.affine
                #expect([matrix.m00, matrix.m01, matrix.m10, matrix.m11].allSatisfy { $0 == 0 || abs($0) == 1 }, "\(element): \(matrix)")
                let pixels = [(0, 0), (size.width - 1, 0), (0, size.height - 1), (size.width - 1, size.height - 1), (size.width / 2, size.height / 3)]
                for (x, y) in pixels {
                    let source = plan.sourcePoint(output: GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
                    let expected = element.sourcePixel(outputX: x, outputY: y, width: width, height: height)
                    #expect(source.x == Double(expected.x) + 0.5 && source.y == Double(expected.y) + 0.5, "\(element) \(width)x\(height) at \(x),\(y)")
                    #expect(plan.coverage(outputX: x, outputY: y) == 1)
                }
            }
        }
    }

    @Test("G-7 (domain half): coverage of every output pixel and the opaque rule equal the oracle's")
    func coverage() throws {
        #expect(fixtures.resample.count >= 11)
        var opaque = 0, ramped = 0
        for fixture in fixtures.resample {
            let plan = GeometryPlan(crop: try fixture.crop.values, sourceWidth: fixture.sourceWidth, sourceHeight: fixture.sourceHeight)
            #expect(plan.outputWidth == fixture.width && plan.outputHeight == fixture.height, "\(fixture.name)")
            #expect(plan.isOpaque == fixture.opaque, "\(fixture.name)")
            opaque += plan.isOpaque ? 1 : 0
            for y in 0..<fixture.height {
                for x in 0..<fixture.width {
                    let expected = fixture.alpha[y * fixture.width + x]
                    #expect(abs(plan.coverage(outputX: x, outputY: y) - expected) < 1e-9, "\(fixture.name) at \(x),\(y)")
                    ramped += expected > 0 && expected < 1 ? 1 : 0
                }
            }
        }
        #expect(opaque >= 5 && opaque < fixtures.resample.count && ramped > 0, "the fixtures cover opaque outputs, fill and the ramp")
    }

    @Test("A constrained straighten is opaque: no fill and no ramp anywhere, at any render scale")
    func constrainedIsOpaque() throws {
        for (width, height) in [(6960, 4640), (4640, 6960), (1000, 1000), (37, 23)] {
            for angle in [1, 50, 172, -1300, 3000, 4500, -4500] {
                let crop = CropEditing.setAngle(angle, in: CropValues.identity.with(constrain: true), sourceWidth: width, sourceHeight: height)
                let plan = GeometryPlan(crop: crop, sourceWidth: width, sourceHeight: height)
                #expect(plan.isOpaque, "\(width)x\(height) at \(angle)")
                #expect(plan.coverage(outputX: 0, outputY: 0) == 1 && plan.coverage(outputX: plan.outputWidth - 1, outputY: plan.outputHeight - 1) == 1)
            }
        }
        let unconstrained = GeometryPlan(crop: try CropValues(angleHundredths: 172, constrain: false), sourceWidth: 6960, sourceHeight: 4640)
        #expect(!unconstrained.isOpaque && unconstrained.coverage(outputX: 0, outputY: 0) == 0)
        #expect(unconstrained.coverage(outputX: 3480, outputY: 2320) == 1)
    }

    @Test("A surface at another scale maps to the same source positions; the edge scale is one output pixel")
    func surfaceScale() throws {
        let plan = GeometryPlan(crop: try CropValues(angleHundredths: 1000, constrain: false), sourceWidth: 1000, sourceHeight: 500)
        let full = plan.affine
        let half = plan.affine(surfaceWidth: 500, surfaceHeight: 250)
        let size = plan.surfaceOutputSize(surfaceWidth: 500, surfaceHeight: 250)
        #expect(size.width == 500 && size.height == 250)
        for (x, y) in [(0.5, 0.5), (999.5, 249.5), (12.25, 480.75), (500, 250)] {
            let a = full.source(GeometryPoint(x: x, y: y)), b = half.source(GeometryPoint(x: x / 2, y: y / 2))
            #expect(abs(a.x - 2 * b.x) < 1e-9 && abs(a.y - 2 * b.y) < 1e-9)
        }
        #expect(abs(full.edgeScaleX - 1) < 1e-12 && abs(full.edgeScaleY - 1) < 1e-12 && abs(half.edgeScaleX - 1) < 1e-12)
        // Coverage is measured in output pixels: half a pixel inside the edge is fully covered at both scales.
        let inside = GeometryPlan.coverage(source: GeometryPoint(x: 0.5, y: 100), affine: half, surfaceWidth: 500, surfaceHeight: 250)
        let onEdge = GeometryPlan.coverage(source: GeometryPoint(x: 0, y: 100), affine: half, surfaceWidth: 500, surfaceHeight: 250)
        let outside = GeometryPlan.coverage(source: GeometryPoint(x: -0.5, y: 100), affine: half, surfaceWidth: 500, surfaceHeight: 250)
        #expect(abs(inside - 1) < 1e-12 && abs(onEdge - 0.5) < 1e-12 && abs(outside) < 1e-12)
        // Outside a corner the smaller of the two edge distances decides.
        let corner = GeometryPlan.coverage(source: GeometryPoint(x: 0.25, y: -0.25), affine: full, surfaceWidth: 1000, surfaceHeight: 500)
        #expect(abs(corner - 0.25) < 1e-12)
    }

    @Test("Export tiling (C16-11): a tile's source bounds hold every Catmull-Rom tap of its pixels, and no more than the rotated tile needs")
    func sourceBounds() throws {
        let identity = GeometryPlan(crop: .identity, sourceWidth: 6960, sourceHeight: 4640)
        #expect(identity.sourceBounds(ofOutput: PixelRect(x: 0, y: 0, width: 6960, height: 4640)) == PixelRect(x: 0, y: 0, width: 6960, height: 4640))
        #expect(identity.sourceBounds(ofOutput: PixelRect(x: 5, y: 5, width: 0, height: 9)).isEmpty)
        #expect(identity.sourceBounds(ofOutput: PixelRect(x: 100, y: 200, width: 10, height: 20)) == PixelRect(x: 99, y: 199, width: 13, height: 23),
                "one texel before the first pixel and two after the last")
        let crops = [
            try CropValues(left: 100_000, top: 150_000, right: 800_000, bottom: 900_000, angleHundredths: 172, aspect: .free, dihedral: .turns(1)),
            try CropValues(angleHundredths: -1300, dihedral: .turns(2, flipH: true), constrain: false),
            try CropValues(left: 200_000, top: 200_000, right: 600_000, bottom: 700_000, angleHundredths: 4500, aspect: .free, constrain: false),
        ]
        for crop in crops {
            let plan = GeometryPlan(crop: crop, sourceWidth: 6960, sourceHeight: 4640)
            let tile = PixelRect(x: 512, y: 1024, width: 512, height: 512).intersection(PixelRect(x: 0, y: 0, width: plan.outputWidth, height: plan.outputHeight))
            let bounds = plan.sourceBounds(ofOutput: tile)
            let whole = PixelRect(x: 0, y: 0, width: 6960, height: 4640)
            #expect(whole.contains(bounds))
            var checked = 0
            for y in Array(stride(from: tile.y, to: tile.maxY, by: 7)) + [tile.maxY - 1] {
                for x in Array(stride(from: tile.x, to: tile.maxX, by: 7)) + [tile.maxX - 1] {
                    let point = plan.sourcePoint(output: GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
                    let baseX = Int((point.x - 0.5).rounded(.down)), baseY = Int((point.y - 0.5).rounded(.down))
                    for tap in -1...2 {
                        let tx = min(max(baseX + tap, 0), 6959), ty = min(max(baseY + tap, 0), 4639)
                        // A tap clamped from outside the source reads the edge texel, which the bounds hold
                        // whenever the tile reaches that edge; taps inside must be inside the bounds.
                        if baseX + tap == tx { #expect(tx >= bounds.x && tx < bounds.maxX, "\(crop) x tap at \(x),\(y)") }
                        if baseY + tap == ty { #expect(ty >= bounds.y && ty < bounds.maxY, "\(crop) y tap at \(x),\(y)") }
                    }
                    checked += 1
                }
            }
            #expect(checked > 5000)
            // The bounding box of a 512 px tile turned by θ, at this crop's scale, plus the four taps.
            let scale = max(plan.affine.edgeScaleX, plan.affine.edgeScaleY)
            let limit = Int((512 * scale * (abs(cos(crop.angleRadians)) + abs(sin(crop.angleRadians)))).rounded(.up)) + 6
            #expect(bounds.width <= limit && bounds.height <= limit, "\(crop): \(bounds)")
            let haloed = plan.sourceBounds(ofOutput: tile, halo: 8)
            #expect(haloed.contains(bounds) && haloed.width <= bounds.width + 16 && haloed.height <= bounds.height + 16)
        }
    }

    @Test("Forward map: the analytic inverse returns the output point; Newton inverts a lens-like map within 30 iterations")
    func forwardMap() throws {
        var random = G3Random(seed: 0x5116)
        let crops = [
            CropValues.identity, try CropValues(angleHundredths: 172, constrain: false),
            try CropValues(left: 100_000, top: 150_000, right: 800_000, bottom: 900_000, angleHundredths: -1300, aspect: .free, dihedral: .turns(3, flipH: true)),
            try CropValues(dihedral: .turns(1)),
        ]
        for crop in crops {
            let plan = GeometryPlan(crop: crop, sourceWidth: 6960, sourceHeight: 4640)
            for _ in 0..<50 {
                let output = GeometryPoint(x: Double.random(in: 0...Double(plan.outputWidth), using: &random),
                                           y: Double.random(in: 0...Double(plan.outputHeight), using: &random))
                let back = try #require(plan.outputPoint(source: plan.sourcePoint(output: output)))
                #expect(abs(back.x - output.x) < 1e-7 && abs(back.y - output.y) < 1e-7, "\(crop)")
            }
        }
        // A radial map like a lens model's (S17 fills the hook; the iteration is tested here).
        let lens: (GeometryPoint) -> GeometryPoint = { point in
            let dx = point.x - 500, dy = point.y - 500
            let factor = 1 + 1e-7 * (dx * dx + dy * dy)
            return GeometryPoint(x: 500 + dx * factor, y: 500 + dy * factor)
        }
        for known in [GeometryPoint(x: 900, y: 120), GeometryPoint(x: 500, y: 500), GeometryPoint(x: 3, y: 997)] {
            let target = lens(known)
            let solved = try #require(GeometryForwardMap.invert(target: target, start: target, map: lens))
            #expect(abs(solved.point.x - known.x) < 1e-4 && abs(solved.point.y - known.y) < 1e-4)
            #expect(solved.iterations <= GeometryForwardMap.maximumIterations)
            let residual = lens(solved.point)
            #expect(((residual.x - target.x) * (residual.x - target.x) + (residual.y - target.y) * (residual.y - target.y)).squareRoot() <= 1e-6)
        }
        let start = GeometryPoint(x: 4, y: 5)
        #expect(GeometryForwardMap.invert(target: start, start: start) { $0 }?.iterations == 0)
        #expect(GeometryForwardMap.invert(target: GeometryPoint(x: 2, y: 2), start: start) { _ in GeometryPoint(x: 1, y: 1) } == nil, "a singular map")
        #expect(GeometryForwardMap.invert(target: start, start: start) { _ in GeometryPoint(x: .nan, y: 0) } == nil, "a non-finite map")
        #expect(GeometryLensHooks.identity.isIdentity, "S16 hooks are the identity")
        let point = GeometryPoint(x: 12.5, y: -3)
        #expect(GeometryLensHooks.identity.distorted(point) == point && GeometryLensHooks.identity.inversePerspective(point) == point)
        #expect(GeometryLensHooks.identity.channelPoints(green: point).red == point && GeometryLensHooks.identity.channelPoints(green: point).blue == point)
    }
}
