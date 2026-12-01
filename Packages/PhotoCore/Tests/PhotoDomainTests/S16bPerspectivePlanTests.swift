import Foundation
import PhotoDomain
import Testing

/// S16b domain, geometry half: the homography composed into the one geometry map, against the
/// independent oracle's perspective fixtures (Tests/Fixtures/geometry/perspective-fixtures.json,
/// from s16_oracle.py): the inverse map, fill behind the camera, coverage and opacity, the
/// analytic forward map and its round trip (≤ 0.05 px, docs/29), the keystone, constrain with a
/// warp (the general-warp solver, G-8 under S16b), the canvas mapping and the level line.
@Suite("S16b domain: perspective plan against the oracle, round trip, keystone, constrain")
struct S16bPerspectivePlanTests {
    let fixtures = try! S16bPerspectiveFixtures.load()

    @Test("Steps 1–4 map every fixture point where the oracle does (≤ 1e-6 px); fill and coverage agree; opacity agrees")
    func points() throws {
        #expect(fixtures.points.count >= 7)
        var compared = 0, filled = 0
        for fixture in fixtures.points {
            let plan = GeometryPlan(crop: try fixture.crop.values, perspective: try fixture.perspective.values, sourceWidth: fixture.sourceWidth,
                                    sourceHeight: fixture.sourceHeight)
            #expect([plan.outputWidth, plan.outputHeight] == fixture.outputSize, "\(fixture.name)")
            #expect(plan.isOpaque == fixture.opaque, "\(fixture.name)")
            #expect(!plan.isRenderIdentity, "\(fixture.name)")
            for point in fixture.points {
                let q = GeometryPoint(x: point.output[0], y: point.output[1])
                let source = plan.sourcePoint(output: q)
                if let expected = point.source {
                    #expect(abs(source.x - expected[0]) <= 1e-6 && abs(source.y - expected[1]) <= 1e-6, "\(fixture.name) at \(q): \(source) vs \(expected)")
                    compared += 1
                } else {
                    #expect(!source.x.isFinite, "\(fixture.name) at \(q): fill behind the camera")
                    filled += 1
                }
                // Coverage at the pixel whose center is nearest to the sample point is not the
                // sample point's; compare through the plan's own projective distance instead.
                if let matrix = plan.projective {
                    let distance = GeometryPlan.projectiveCoverageDistance(output: q, matrix: matrix, surfaceWidth: Double(fixture.sourceWidth),
                                                                           surfaceHeight: Double(fixture.sourceHeight))
                    let coverage = plan.isOpaque ? 1 : min(max(0.5 + distance, 0), 1)
                    #expect(abs(coverage - point.coverage) <= 1e-6, "\(fixture.name) at \(q): coverage \(coverage) vs \(point.coverage)")
                }
            }
        }
        #expect(compared > 200)
        _ = filled
    }

    @Test("Rotate alone has no homography: it is exactly the crop angle plus Rotate in step 3 (S16's affine map)")
    func rotateOnly() throws {
        // Version 1 (OP-PERSPECTIVE-1): Rotate adds to the crop angle (version 2 subtracts it: LRPPerspectiveV2Tests).
        let plan = GeometryPlan(crop: try CropValues(angleHundredths: -300), perspective: try PerspectiveValues(rotateTenths: -75, version: 1),
                                sourceWidth: 6960, sourceHeight: 4640)
        #expect(plan.projective == nil && plan.hooks.isIdentity)
        let same = GeometryPlan(crop: try CropValues(angleHundredths: -1050), sourceWidth: 6960, sourceHeight: 4640)
        for (x, y) in [(0.5, 0.5), (3000.5, 2000.5), (6959.5, 4639.5)] {
            let a = plan.sourcePoint(output: GeometryPoint(x: x, y: y)), b = same.sourcePoint(output: GeometryPoint(x: x, y: y))
            #expect(abs(a.x - b.x) <= 1e-9 && abs(a.y - b.y) <= 1e-9)
        }
        #expect(abs(plan.angleRadians - (-10.5 * .pi / 180)) < 1e-12)
    }

    @Test("Without a perspective the plan is S16's, bit for bit (identity hooks, the same affine)")
    func s16Unchanged() throws {
        let crop = try CropValues(left: 21_335, top: 21_335, right: 978_665, bottom: 978_665, angleHundredths: 172, dihedral: .turns(1))
        let plan = GeometryPlan(crop: crop, sourceWidth: 6960, sourceHeight: 4640)
        let explicit = GeometryPlan(crop: crop, perspective: .identity, sourceWidth: 6960, sourceHeight: 4640)
        #expect(plan == explicit && plan.hooks.isIdentity && plan.projective == nil && plan.perspective.isIdentity)
        #expect(plan.affine == GeometryPlan.affine(crop: crop, sourceWidth: 6960, sourceHeight: 4640, surfaceWidth: 6960, surfaceHeight: 4640,
                                                   outputWidth: Double(plan.outputWidth), outputHeight: Double(plan.outputHeight)))
        #expect(GeometryPlan(crop: .identity, perspective: .identity, sourceWidth: 10, sourceHeight: 10).isRenderIdentity)
        #expect(!GeometryPlan(crop: .identity, perspective: PerspectiveValues.identity.with(.aspect, 1), sourceWidth: 10, sourceHeight: 10).isRenderIdentity)
    }

    @Test("Analytic forward map: the oracle's pairs, and the round trip source → output → source within 0.05 px (docs/29)")
    func roundTrip() throws {
        var worst = 0.0
        for set in fixtures.roundTrip {
            let plan = GeometryPlan(crop: .identity, perspective: try set.perspective.values, sourceWidth: set.sourceWidth, sourceHeight: set.sourceHeight)
            for pair in set.pairs {
                let source = GeometryPoint(x: pair.source[0], y: pair.source[1])
                let output = try #require(plan.outputPoint(source: source), "\(set.perspective) \(source)")
                #expect(abs(output.x - pair.output[0]) <= 1e-6 && abs(output.y - pair.output[1]) <= 1e-6, "\(output) vs \(pair.output)")
                let back = plan.sourcePoint(output: output)
                worst = max(worst, ((back.x - source.x) * (back.x - source.x) + (back.y - source.y) * (back.y - source.y)).squareRoot())
            }
        }
        // With a crop, turns and a flip as well (internal consistency of the whole chain).
        let crop = try CropValues(left: 100_000, top: 120_000, right: 850_000, bottom: 900_000, angleHundredths: 172, aspect: .free,
                                  dihedral: .turns(3, flipH: true))
        let plan = GeometryPlan(crop: crop, perspective: try PerspectiveValues(vertical: -60, horizontal: 35, rotateTenths: 25, aspect: 20, scale: 120,
                                                                                xTenths: -125, yTenths: 80, version: 1), sourceWidth: 6960,
                                sourceHeight: 4640)
        for x in stride(from: 0.5, to: Double(plan.outputWidth), by: 397) {
            for y in stride(from: 0.5, to: Double(plan.outputHeight), by: 411) {
                let source = plan.sourcePoint(output: GeometryPoint(x: x, y: y))
                guard source.x.isFinite else { continue }
                let output = try #require(plan.outputPoint(source: source))
                worst = max(worst, ((output.x - x) * (output.x - x) + (output.y - y) * (output.y - y)).squareRoot())
            }
        }
        #expect(worst <= 0.05, "worst round trip \(worst) px")
    }

    @Test("Keystone: the corrected frame's top/bottom width ratio is the oracle's and monotone in Vertical (−100 widens the top)")
    func keystone() throws {
        var previous = Double.infinity
        for row in fixtures.keystone {
            let h = PerspectiveHomography(PerspectiveValues.identity.with(.vertical, row.vertical), sourceWidth: 6960, sourceHeight: 4640)
            let ratio: Double
            if let h {
                let tl = try #require(h.correctedPoint(source: GeometryPoint(x: 0, y: 0)))
                let tr = try #require(h.correctedPoint(source: GeometryPoint(x: 6960, y: 0)))
                let bl = try #require(h.correctedPoint(source: GeometryPoint(x: 0, y: 4640)))
                let br = try #require(h.correctedPoint(source: GeometryPoint(x: 6960, y: 4640)))
                ratio = (tr.x - tl.x) / (br.x - bl.x)
            } else {
                ratio = 1
            }
            #expect(abs(ratio - row.ratio) <= 1e-9, "Vertical \(row.vertical): \(ratio) vs \(row.ratio)")
            #expect(ratio < previous, "monotone")
            previous = ratio
        }
        #expect(fixtures.keystone.first?.ratio ?? 0 > 1 && fixtures.keystone.last?.ratio ?? 2 < 1)
    }

    @Test("E-PERSP analytic fixture: the homography equals the rotated-ray closed form (independent of the matrices)")
    func closedForm() throws {
        let width = 6960.0, height = 4640.0
        let f = (width * width + height * height).squareRoot() / 2
        for (vertical, horizontal) in [(-100, 0), (40, -70), (0, 100)] {
            let values = try PerspectiveValues(vertical: vertical, horizontal: horizontal)
            let h = try #require(PerspectiveHomography(values, sourceWidth: 6960, sourceHeight: 4640))
            let alpha = -Double(vertical) / 100 * 25 * .pi / 180, beta = Double(horizontal) / 100 * 25 * .pi / 180
            for (px, py) in [(100.0, 200.0), (3480.0, 2320.0), (6900.0, 4500.0)] {
                var x = (px - width / 2) / f, y = (py - height / 2) / f, z = 1.0
                (x, z) = (cos(beta) * x + sin(beta) * z, -sin(beta) * x + cos(beta) * z)
                (y, z) = (cos(alpha) * y - sin(alpha) * z, sin(alpha) * y + cos(alpha) * z)
                let expected = GeometryPoint(x: width / 2 + f * x / z, y: height / 2 + f * y / z)
                let corrected = try #require(h.correctedPoint(source: GeometryPoint(x: px, y: py)))
                #expect(abs(corrected.x - expected.x) <= 1e-6 && abs(corrected.y - expected.y) <= 1e-6, "\(vertical),\(horizontal) at \(px),\(py)")
                let back = try #require(h.sourcePoint(corrected: corrected))
                #expect(abs(back.x - px) <= 1e-6 && abs(back.y - py) <= 1e-6)
            }
            // H · H⁻¹ = I.
            let product = h.forward.multiplied(by: h.inverse)
            for row in 0..<3 { for column in 0..<3 { #expect(abs(product[row, column] - (row == column ? 1 : 0)) <= 1e-12) } }
        }
    }

    @Test("Behind the camera is fill: no NaN reaches a position, the bounds or the coverage")
    func behindCamera() throws {
        let plan = GeometryPlan(crop: CropValues.identity.with(constrain: false),
                                perspective: try PerspectiveValues(vertical: 100, horizontal: 100, scale: 50, xTenths: -1000, yTenths: 1000, version: 1),
                                sourceWidth: 120, sourceHeight: 90)
        let matrix = try #require(plan.projective)
        var behind = 0
        for x in 0..<120 {
            for y in 0..<90 {
                let q = GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                if GeometryPlan.projectiveSource(output: q, matrix: matrix) == nil {
                    behind += 1
                    #expect(plan.coverage(outputX: x, outputY: y) == 0)
                    #expect(GeometryPlan.projectiveCoverageDistance(output: q, matrix: matrix, surfaceWidth: 120, surfaceHeight: 90) == -.infinity)
                }
                let coverage = plan.coverage(outputX: x, outputY: y)
                #expect(coverage.isFinite && coverage >= 0 && coverage <= 1)
            }
        }
        #expect(behind > 0, "this extreme case puts part of the output behind the camera")
        #expect(!plan.isOpaque)
        let whole = PixelRect(x: 0, y: 0, width: 120, height: 90)
        #expect(plan.sourceBounds(ofOutput: whole) == whole, "an unbounded preimage reads the whole source")
    }

    // MARK: Constrain (G-8 under a warp)

    @Test("G-8 with a warp: the general-warp solver's largest centered 3:2 rectangle is valid and equals the oracle's within 1e-4")
    func constrainAgainstOracle() throws {
        for fixture in fixtures.constrain {
            let perspective = try fixture.perspective.values
            let frame = CropFrame(sourceWidth: fixture.sourceWidth, sourceHeight: fixture.sourceHeight, angleHundredths: 0, perspective: perspective)
            let w = Double(fixture.sourceWidth), h = Double(fixture.sourceHeight)
            let solved = try CropConstraint.largestGeneral(aspect: fixture.aspect, centerX: w / 2, centerY: h / 2, sourceWidth: w, sourceHeight: h) {
                frame.sourcePoint(x: $0.x / w, y: $0.y / h)
            }
            #expect(abs(solved.halfHeight - fixture.halfHeight) / fixture.halfHeight <= 1e-4, "\(perspective): \(solved.halfHeight) vs \(fixture.halfHeight)")
            let rect = CropRect(left: 0.5 - solved.halfWidth / w, top: 0.5 - solved.halfHeight / h, right: 0.5 + solved.halfWidth / w,
                                bottom: 0.5 + solved.halfHeight / h)
            #expect(frame.isValid(rect), "the solved rectangle is valid: \(perspective)")
        }
    }

    @Test("Constrain on refits under a warp: shrink about the center keeping the aspect; an invalid center moves toward the photo")
    func constrainEditing() throws {
        let width = 6960, height = 4640
        // Shrink about the center.
        let perspective = PerspectiveValues.identity.with(.vertical, -40)
        let on = CropValues.identity.with(constrain: true) // ADR-067: off by default
        let resolved = CropEditing.resolved(on, sourceWidth: width, sourceHeight: height, perspective: perspective)
        let rect = resolved.rect
        let frame = CropFrame(resolved, sourceWidth: width, sourceHeight: height, perspective: perspective)
        #expect(frame.isValid(rect) && abs(rect.centerX - 0.5) < 1e-5 && abs(rect.centerY - 0.5) < 1e-5)
        #expect(abs(frame.pixelAspect(rect) - 1.5) < 1e-3, "the aspect is kept")
        // An offset of X 100 puts the frame's center on the photo's left edge: the center moves.
        let shifted = PerspectiveValues.identity.with(.x, 1000)
        let moved = CropEditing.resolved(on, sourceWidth: width, sourceHeight: height, perspective: shifted)
        let movedFrame = CropFrame(moved, sourceWidth: width, sourceHeight: height, perspective: shifted)
        #expect(movedFrame.isValid(moved.rect) && moved.rect.centerX > 0.5, "\(moved.rect)")
        let anchor = try #require(CropConstraint.validAnchor(frame: movedFrame))
        #expect(anchor.x > 0.5 && anchor.x < 1 && abs(anchor.y - 0.5) < 1e-9)
        // Constrain off never changes the rectangle.
        let free = CropValues.identity.with(constrain: false)
        #expect(CropEditing.resolved(free, sourceWidth: width, sourceHeight: height, perspective: perspective) == free)
        // A valid rectangle is kept.
        #expect(CropEditing.resolved(resolved, sourceWidth: width, sourceHeight: height, perspective: perspective) == resolved)
        // Handle drags clamp at the warped boundary.
        let dragged = CropEditing.drag(.topLeft, from: rect, to: (0, 0), crop: resolved, sourceWidth: width, sourceHeight: height,
                                       perspective: perspective)
        #expect(frame.isValid(dragged))
    }

    @Test("The crop session runs under the head's warp: entry refit, aspect, reset; the level line acts in S′ and subtracts Rotate")
    func straightenUnderRotate() throws {
        // Version 1's Rotate adds to step 3's angle (ADR-099.3 keeps it); version 2's is checked in LRPPerspectiveV2Tests.
        let perspective = try PerspectiveValues(rotateTenths: 20, version: 1)
        // A line at +1.72° in S′ is leveled by a total angle of 1.72°, so the crop angle is 1.72 − 2.0.
        let leveled = CropEditing.straighten(from: GeometryPoint(x: 0, y: 0), to: GeometryPoint(x: 1000, y: 30), in: .identity, sourceWidth: 6960,
                                             sourceHeight: 4640, perspective: perspective)
        #expect(leveled.angleHundredths == 172 - 200)
        let plan = GeometryPlan(crop: leveled, perspective: perspective, sourceWidth: 6960, sourceHeight: 4640)
        #expect(abs(plan.angleRadians - 1.72 * .pi / 180) < 1e-12)
        // The canvas mapping's level point is S′ (no homography), its source point goes through it.
        let warped = PerspectiveValues.identity.with(.vertical, -30)
        let view = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1600, canvasPixelHeight: 1200)
        let mapping = CanvasSourceMapping(crop: .identity, perspective: warped, sourceWidth: 6960, sourceHeight: 4640, view: view)
        let level = mapping.levelPoint(canvasX: 800, canvasY: 300)
        let source = try #require(mapping.sourcePoint(canvasX: 800, canvasY: 300))
        #expect(level != source, "a homography separates S′ from S")
        let back = try #require(mapping.canvasPoint(source: source))
        #expect(abs(back.x - 800) < 1e-6 && abs(back.y - 300) < 1e-6, "G-10 under a warp: the forward map lands on the same canvas point")
    }
}
