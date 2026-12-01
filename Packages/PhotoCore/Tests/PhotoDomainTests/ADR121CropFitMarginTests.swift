import Foundation
import PhotoDomain
import Testing

/// ADR-121 item 7 (Lightroom Classic): while the crop tool is open the fit leaves a margin around the frame, so the
/// handles on the frame's edge are wholly on the canvas. The margin is the view's `fitInset`: the fit **size** uses the
/// canvas less the inset on each side, and the frame stays centered on the whole canvas, so the canvas (which centers
/// fit frames on its drawable), the renderer's placement and the one canvas mapping agree.
@Suite("ADR-121 item 7: the crop tool's fit margin")
struct ADR121CropFitMarginTests {
    @Test("fitInset 0 is the old fit exactly; an inset shrinks the fit size and keeps the frame centered on the whole canvas")
    func mappingWithInset() {
        let plain = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1600, canvasPixelHeight: 1200)
        #expect(plain.fitInset == 0 && plain.fitCanvasWidth == 1600 && plain.fitCanvasHeight == 1200)
        let inset = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1600, canvasPixelHeight: 1200, fitInset: 40)
        #expect(inset.fitCanvasWidth == 1520 && inset.fitCanvasHeight == 1120)
        #expect(plain != inset, "another fit is another view (render requests and refine keys differ)")

        let crop = CropValues.identity
        let before = CanvasSourceMapping(crop: crop, sourceWidth: 6000, sourceHeight: 4000, view: plain, showsCropTool: true)
        let after = CanvasSourceMapping(crop: crop, sourceWidth: 6000, sourceHeight: 4000, view: inset, showsCropTool: true)
        // Without the inset a 3:2 frame fills the canvas width: its right edge is the canvas edge.
        #expect(abs(before.canvasPoint(frameX: 1, frameY: 0.5).x - 1600) <= 1, "integer fit sizes: within a pixel")
        // With it, every edge is the inset inside the canvas (within the integer fit size's pixel).
        let right = after.canvasPoint(frameX: 1, frameY: 0.5), left = after.canvasPoint(frameX: 0, frameY: 0.5)
        let top = after.canvasPoint(frameX: 0.5, frameY: 0), bottom = after.canvasPoint(frameX: 0.5, frameY: 1)
        #expect(right.x <= 1561 && left.x >= 39 && top.y >= 39 && bottom.y <= 1161)
        #expect(abs((left.x + right.x) / 2 - 800) <= 1 && abs((top.y + bottom.y) / 2 - 600) <= 1, "centered on the whole canvas")
        #expect(after.scale == ViewGeometry.fitScale(imageWidth: 6000, imageHeight: 4000, canvasWidth: 1520, canvasHeight: 1120))
        // Round trip canvas ↔ T through the inset mapping.
        let back = after.framePoint(canvasX: right.x, canvasY: right.y)
        #expect(abs(back.x - 1) < 1e-9 && abs(back.y - 0.5) < 1e-9)
        // The fit-mode point lookup (S08's picker) agrees with the mapping.
        let normalized = ViewGeometry.normalizedPoint(view: inset, canvasX: 800, canvasY: 600, imageWidth: 6000, imageHeight: 4000)
        #expect(normalized.map { abs($0.x - 0.5) < 0.01 && abs($0.y - 0.5) < 0.01 } == true)
        #expect(ViewGeometry.normalizedPoint(view: inset, canvasX: 20, canvasY: 600, imageWidth: 6000, imageHeight: 4000) == nil,
                "the margin is not on the photo")
    }

    @Test("An inset is ignored at 100 % and never leaves less than one pixel of frame")
    func bounds() {
        let full = ViewTransform(zoom: .actualPixels, center: .center, canvasPixelWidth: 1600, canvasPixelHeight: 1200, fitInset: 40)
        let mapping = CanvasSourceMapping(crop: .identity, sourceWidth: 6000, sourceHeight: 4000, view: full, showsCropTool: true)
        #expect(mapping.scale == 1, "100 % is one shown pixel per device pixel, inset or not")
        let tiny = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 10, canvasPixelHeight: 6, fitInset: 40)
        #expect(tiny.fitInset == 2 && tiny.fitCanvasHeight >= 1 && tiny.fitCanvasWidth >= 1)
    }
}
