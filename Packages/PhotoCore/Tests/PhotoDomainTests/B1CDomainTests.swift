import Foundation
import Testing
@testable import PhotoDomain

/// Batch B1-C integration (S16, S16b, S17a on batches B1-A and B1-B), the pure value rules:
/// - the one size of the frame a render shows (the fast frame, the refined fit frame of ADR-063
///   and the export all use it);
/// - the white balance selector (S08) and the targeted adjustment tool (S10, S11) on the one
///   canvas ↔ source mapping (S16 brief section 3; G-10).
@Suite("Batch B1-C integration: the shown frame's size and the canvas tools on the one canvas mapping")
struct B1CDomainTests {
    static let r7 = (width: 6960, height: 4640)

    /// S16's straighten example (brief section 2): θ = 1.72° on an R7 frame, the inscribed 3:2 crop.
    static func straightened(turns: Int = 0, flip: Bool = false) throws -> CropValues {
        try CropValues(left: 21_335, top: 21_335, right: 978_665, bottom: 978_665, angleHundredths: 172, aspect: .original,
                       dihedral: .turns(turns, flipH: flip))
    }

    @Test("The shown size: the source without a geometry node; the output frame with one (a quarter turn exchanges the sides, a crop narrows them)")
    func shownSize() throws {
        let identity = GeometryPlan.shownSize(crop: .identity, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height)
        #expect(identity.width == 6960 && identity.height == 4640)
        // Recipe state that renders nothing (Constrain on, an aspect) is not a geometry node.
        let flagOnly = GeometryPlan.shownSize(crop: try CropValues(constrain: true), sourceWidth: 6960, sourceHeight: 4640)
        #expect(flagOnly.width == 6960 && flagOnly.height == 4640)
        let turned = GeometryPlan.shownSize(crop: CropValues.identity.rotated(clockwise: true), sourceWidth: 6960, sourceHeight: 4640)
        #expect(turned.width == 4640 && turned.height == 6960)
        let cropped = GeometryPlan.shownSize(crop: try Self.straightened(), sourceWidth: 6960, sourceHeight: 4640)
        #expect(cropped.width == 6663 && cropped.height == 4442)
        let both = GeometryPlan.shownSize(crop: try Self.straightened(turns: 3, flip: true), sourceWidth: 6960, sourceHeight: 4640)
        #expect(both.width == 4442 && both.height == 6663)
        // S16b: a perspective alone keeps the frame's size (it warps inside it).
        let warped = GeometryPlan.shownSize(crop: .identity, perspective: PerspectiveValues.identity.with(.vertical, 20),
                                            sourceWidth: 6960, sourceHeight: 4640)
        #expect(warped.width == 6960 && warped.height == 4640)
        // It is the plan's own output size: what the fast frame and the export use.
        let plan = GeometryPlan(crop: try Self.straightened(turns: 1), sourceWidth: 6960, sourceHeight: 4640)
        let same = GeometryPlan.shownSize(crop: plan.crop, sourceWidth: 6960, sourceHeight: 4640)
        #expect(same.width == plan.outputWidth && same.height == plan.outputHeight)
        // The fit frame of a turned photo has the turned shape (the refined frame's size).
        let fit = ViewGeometry.fitFrameSize(imageWidth: turned.width, imageHeight: turned.height, canvasWidth: 1800, canvasHeight: 1400)
        #expect(fit.height == 1400 && fit.width == 933)
    }

    @Test("Uncropped, the canvas mapping picks what S08's own conversion picks: the same source pixel at 100 %, within one device pixel at fit")
    func mappingAgreesWithThePickerUncropped() throws {
        // 100 %: the viewport's origin plus the click (S08: at the center of that source pixel).
        let full = ViewTransform(zoom: .actualPixels, center: NormalizedPoint(x: 0.37, y: 0.61), canvasPixelWidth: 1800, canvasPixelHeight: 1400)
        let mapping = CanvasSourceMapping(crop: .identity, sourceWidth: 6000, sourceHeight: 4000, view: full)
        for (x, y) in [(10.7, 20.2), (0.5, 0.5), (899.5, 700.25), (1799.9, 1399.9)] {
            let ours = try #require(mapping.normalizedSourcePoint(canvasX: x, canvasY: y))
            let picker = try #require(ViewGeometry.normalizedPoint(view: full, canvasX: x, canvasY: y, imageWidth: 6000, imageHeight: 4000))
            #expect(Int((ours.x * 6000).rounded(.down)) == Int((picker.x * 6000).rounded(.down)), "\(x), \(y)")
            #expect(Int((ours.y * 4000).rounded(.down)) == Int((picker.y * 4000).rounded(.down)), "\(x), \(y)")
        }
        // Fit, with a frame whose size is rounded down (6960 × 4640 in 1731 × 1077: 1615 × 1077).
        let fit = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1731, canvasPixelHeight: 1077)
        let fitted = CanvasSourceMapping(crop: .identity, sourceWidth: 6960, sourceHeight: 4640, view: fit)
        let frame = ViewGeometry.fitFrameSize(imageWidth: 6960, imageHeight: 4640, canvasWidth: 1731, canvasHeight: 1077)
        #expect(frame.width == 1615 && frame.height == 1077)
        for (x, y) in [(58.0, 0.0), (400.5, 300.25), (865.0, 538.0), (1600.0, 1000.0), (1672.0, 1076.0)] {
            let ours = try #require(fitted.normalizedSourcePoint(canvasX: x, canvasY: y))
            let picker = try #require(ViewGeometry.normalizedPoint(view: fit, canvasX: x, canvasY: y, imageWidth: 6960, imageHeight: 4640))
            #expect(abs(ours.x - picker.x) * Double(frame.width) <= 1 && abs(ours.y - picker.y) * Double(frame.height) <= 1, "\(x), \(y)")
        }
        // Beside the photo there is nothing to pick, as before.
        #expect(fitted.normalizedSourcePoint(canvasX: 10, canvasY: 500) == nil)
        #expect(fitted.normalizedSourcePoint(canvasX: 1725, canvasY: 500) == nil)
    }

    @Test("With a crop, an angle and a turn the canvas tools sample the source pixel the clicked pixel was resampled from (G-10), not the same fraction of the uncropped photo")
    func mappingFollowsTheGeometry() throws {
        let view = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1800, canvasPixelHeight: 1400)
        // A quarter turn clockwise: the shown frame is 4640 × 6960; its top-right corner is the source's top-left.
        let turned = CanvasSourceMapping(crop: CropValues.identity.rotated(clockwise: true), sourceWidth: 6960, sourceHeight: 4640, view: view)
        #expect(turned.shownWidth == 4640 && turned.shownHeight == 6960)
        let origin = turned.frameOrigin, scale = turned.scale
        let nearTopRight = try #require(turned.normalizedSourcePoint(canvasX: origin.x + (4640 - 10) * scale, canvasY: origin.y + 10 * scale))
        #expect(abs(nearTopRight.x * 6960 - 10) < 1e-6 && abs(nearTopRight.y * 4640 - 10) < 1e-6)
        // S08's own conversion on the source size would have put that click elsewhere (the defect this replaces).
        let naive = ViewGeometry.normalizedPoint(view: view, canvasX: origin.x + (4640 - 10) * scale, canvasY: origin.y + 10 * scale,
                                                 imageWidth: 6960, imageHeight: 4640)
        #expect(naive == nil || abs((naive?.x ?? 0) - nearTopRight.x) > 0.1)

        // The straightened crop: the center of the frame is the center of the photo; every canvas
        // point of the frame is the plan's own source point (the pixel the resample read).
        let crop = try Self.straightened(turns: 1, flip: true)
        let mapping = CanvasSourceMapping(crop: crop, sourceWidth: 6960, sourceHeight: 4640, view: view)
        let middle = mapping.canvasPoint(shown: GeometryPoint(x: Double(mapping.shownWidth) / 2, y: Double(mapping.shownHeight) / 2))
        let center = try #require(mapping.normalizedSourcePoint(canvasX: middle.x, canvasY: middle.y))
        #expect(abs(center.x - 0.5) < 1e-9 && abs(center.y - 0.5) < 1e-9)
        for (fx, fy) in [(0.1, 0.1), (0.9, 0.2), (0.33, 0.77), (0.5, 0.95)] {
            let shown = GeometryPoint(x: fx * Double(mapping.shownWidth), y: fy * Double(mapping.shownHeight))
            let canvas = mapping.canvasPoint(shown: shown)
            let sampled = try #require(mapping.normalizedSourcePoint(canvasX: canvas.x, canvasY: canvas.y))
            let read = mapping.plan.sourcePoint(output: shown)
            #expect(abs(sampled.x * 6960 - read.x) < 1e-6 && abs(sampled.y * 4640 - read.y) < 1e-6, "\(fx), \(fy)")
            // And the forward map brings the source pixel back under the pointer (overlays, pins).
            let back = try #require(mapping.canvasPoint(source: read))
            #expect(abs(back.x - canvas.x) < 1e-6 && abs(back.y - canvas.y) < 1e-6)
        }
        // S16b: through a perspective as well.
        let warped = CanvasSourceMapping(crop: crop, perspective: PerspectiveValues.identity.with(.vertical, 30), sourceWidth: 6960,
                                         sourceHeight: 4640, view: view)
        let shown = GeometryPoint(x: 0.4 * Double(warped.shownWidth), y: 0.6 * Double(warped.shownHeight))
        let canvas = warped.canvasPoint(shown: shown)
        let sampled = try #require(warped.normalizedSourcePoint(canvasX: canvas.x, canvasY: canvas.y))
        let read = warped.plan.sourcePoint(output: shown)
        #expect(abs(sampled.x * 6960 - read.x) < 1e-6 && abs(sampled.y * 4640 - read.y) < 1e-6)
        // Fill is not the photo: with Constrain off and 10°, the frame's corner shows nothing to sample.
        let tilted = CanvasSourceMapping(crop: try CropValues(angleHundredths: 1000, constrain: false), sourceWidth: 6960, sourceHeight: 4640,
                                         view: view)
        let corner = tilted.canvasPoint(shown: GeometryPoint(x: 2, y: 2))
        #expect(tilted.normalizedSourcePoint(canvasX: corner.x, canvasY: corner.y) == nil)
    }
}
