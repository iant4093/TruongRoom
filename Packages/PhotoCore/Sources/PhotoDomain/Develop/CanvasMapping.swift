import Foundation

/// **The one canvas ↔ source mapping** (S16 brief section 3): every on-canvas tool maps a device
/// point through it, so a click lands on the same source pixel with or without crop, straighten,
/// turns or flips (test G-10). Its users:
/// - Z / click-to-zoom (``normalizedShownPoint(canvasX:canvasY:)``: the 100 % center is normalized
///   in the shown frame, so ADR-039.2's "same relative position" carries over between photos);
/// - the white-balance picker (S08) and the targeted adjustment tool (S10/S11): canvas → the
///   source pixel the shown pixel was resampled from (``sourcePixel(canvasX:canvasY:)``);
/// - the crop overlay and future pins: source or T → canvas (the forward map).
///
/// **Frames.** The canvas shows either the recipe's output frame O (normal) or, in the crop tool,
/// the whole T frame with the turns and flip applied (``CropValues/toolView``). The shown frame is
/// fitted and centered (fit) or placed one pixel per device pixel around the view's normalized
/// center (100 %), exactly as ``ViewGeometry`` places frames. Device pixels are measured from the
/// canvas's top-left corner; all other coordinates are full-resolution pixels or fractions.
///
/// It is pure value math (PhotoDomain); S08's picker and S10's tool adopt it at integration
/// without depending on the renderer.
public struct CanvasSourceMapping: Sendable, Hashable {
    /// The crop values of the shown frame (the recipe's, or their tool view in the crop tool).
    public let shownCrop: CropValues
    /// S16b: the perspective of the shown frame (the crop tool shows the warped T frame too).
    public let perspective: PerspectiveValues
    public let plan: GeometryPlan
    public let view: ViewTransform
    public let showsCropTool: Bool

    /// S17b: `lens` (the lens operations' distortion and lateral CA) is part of the shown frame's map,
    /// so a canvas point maps through the corrected geometry (the forward map uses Newton iteration).
    public init(
        crop: CropValues, perspective: PerspectiveValues = .identity, lens: LensCorrectionValues = .identity, sourceWidth: Int, sourceHeight: Int,
        view: ViewTransform, showsCropTool: Bool = false
    ) {
        shownCrop = showsCropTool ? crop.toolView : crop
        self.perspective = perspective
        plan = GeometryPlan(crop: shownCrop, perspective: perspective, lens: lens, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        self.view = view
        self.showsCropTool = showsCropTool
    }

    /// The shown frame's full-resolution size (O, or T with the turns in the crop tool).
    public var shownWidth: Int { plan.outputWidth }
    public var shownHeight: Int { plan.outputHeight }

    /// Device pixels per shown pixel (fit: the fit scale; 100 %: 1).
    public var scale: Double {
        view.zoom == .fit
            ? ViewGeometry.fitScale(imageWidth: shownWidth, imageHeight: shownHeight, canvasWidth: view.fitCanvasWidth,
                                    canvasHeight: view.fitCanvasHeight)
            : 1
    }

    /// The canvas position (device pixels) of the shown frame's top-left corner.
    public var frameOrigin: GeometryPoint {
        switch view.zoom {
        case .fit:
            // ADR-121 item 7: the fit size inside the crop tool's inset; centered on the whole canvas.
            let size = ViewGeometry.fitFrameSize(imageWidth: shownWidth, imageHeight: shownHeight, canvasWidth: view.fitCanvasWidth,
                                                 canvasHeight: view.fitCanvasHeight)
            return GeometryPoint(x: Double(view.canvasPixelWidth - size.width) / 2, y: Double(view.canvasPixelHeight - size.height) / 2)
        case .actualPixels:
            let origin = ViewGeometry.viewportOrigin(center: view.center, imageWidth: shownWidth, imageHeight: shownHeight,
                                                     canvasWidth: view.canvasPixelWidth, canvasHeight: view.canvasPixelHeight)
            return GeometryPoint(x: Double(-origin.x), y: Double(-origin.y))
        }
    }

    // MARK: Canvas ↔ shown frame

    /// The shown-frame point (full-resolution pixels) under a canvas point; nil outside the frame.
    public func shownPoint(canvasX: Double, canvasY: Double) -> GeometryPoint? {
        let origin = frameOrigin, scale = self.scale
        let point = GeometryPoint(x: (canvasX - origin.x) / scale, y: (canvasY - origin.y) / scale)
        guard point.x >= 0, point.y >= 0, point.x <= Double(shownWidth), point.y <= Double(shownHeight) else { return nil }
        return point
    }

    public func canvasPoint(shown: GeometryPoint) -> GeometryPoint {
        let origin = frameOrigin, scale = self.scale
        return GeometryPoint(x: origin.x + shown.x * scale, y: origin.y + shown.y * scale)
    }

    /// Z or a click in fit: the normalized shown point under the canvas point, clamped (the 100 %
    /// center; the same rule as ``ViewGeometry/normalizedPointInFit(canvasX:canvasY:imageWidth:imageHeight:canvasWidth:canvasHeight:)``
    /// on the shown frame).
    public func normalizedShownPoint(canvasX: Double, canvasY: Double) -> NormalizedPoint {
        let origin = frameOrigin, scale = self.scale
        return NormalizedPoint(x: (canvasX - origin.x) / scale / Double(shownWidth), y: (canvasY - origin.y) / scale / Double(shownHeight))
            .clamped()
    }

    // MARK: Canvas ↔ source

    /// The source point (full-resolution S pixels) the shown pixel under a canvas point was
    /// resampled from; nil outside the frame or where nothing of the photo is shown (fill).
    public func sourcePoint(canvasX: Double, canvasY: Double) -> GeometryPoint? {
        guard let shown = shownPoint(canvasX: canvasX, canvasY: canvasY) else { return nil }
        let source = plan.sourcePoint(output: shown)
        guard source.x >= 0, source.y >= 0, source.x < Double(plan.sourceWidth), source.y < Double(plan.sourceHeight) else { return nil }
        return source
    }

    /// The source point under a canvas point without the bounds test (the straighten line may
    /// start or end outside the photo). Not finite where a perspective puts it behind the camera.
    public func unclampedSourcePoint(canvasX: Double, canvasY: Double) -> GeometryPoint {
        let origin = frameOrigin, scale = self.scale
        return plan.sourcePoint(output: GeometryPoint(x: (canvasX - origin.x) / scale, y: (canvasY - origin.y) / scale))
    }

    /// The level line's point under a canvas point, unclamped: the point of S′ (steps 1–3, before
    /// the homography; S itself without a perspective). The straighten tool measures its line
    /// here, because the angle it sets acts on S′ (S16b; ``CropEditing/straighten(from:to:in:sourceWidth:sourceHeight:perspective:)``).
    public func levelPoint(canvasX: Double, canvasY: Double) -> GeometryPoint {
        let origin = frameOrigin, scale = self.scale
        return plan.affine.source(GeometryPoint(x: (canvasX - origin.x) / scale, y: (canvasY - origin.y) / scale))
    }

    /// The integer source pixel for a sampler (WB picker, TAT): the pixel whose area contains
    /// the source point.
    public func sourcePixel(canvasX: Double, canvasY: Double) -> (x: Int, y: Int)? {
        sourcePoint(canvasX: canvasX, canvasY: canvasY).map { (Int($0.x.rounded(.down)), Int($0.y.rounded(.down))) }
    }

    /// The source point normalized by W and H (0…1, upper-left origin).
    public func normalizedSourcePoint(canvasX: Double, canvasY: Double) -> NormalizedPoint? {
        sourcePoint(canvasX: canvasX, canvasY: canvasY).map {
            NormalizedPoint(x: $0.x / Double(plan.sourceWidth), y: $0.y / Double(plan.sourceHeight))
        }
    }

    /// The forward map: where a source point appears on the canvas; nil when it is not invertible.
    public func canvasPoint(source: GeometryPoint) -> GeometryPoint? {
        plan.outputPoint(source: source).map { canvasPoint(shown: $0) }
    }

    // MARK: Crop tool (T fractions)

    /// In the crop tool: the T point (fractions of W and H) under a canvas point, unclamped (a
    /// handle may be dragged past the frame; the crop rules clamp).
    public func framePoint(canvasX: Double, canvasY: Double) -> (x: Double, y: Double) {
        let origin = frameOrigin, scale = self.scale
        let ox = ((canvasX - origin.x) / scale) / Double(shownWidth) - 0.5
        let oy = ((canvasY - origin.y) / scale) / Double(shownHeight) - 0.5
        let k = shownCrop.dihedral.matrix.transposed.applied(toX: ox, y: oy)
        return (k.x + 0.5, k.y + 0.5)
    }

    /// In the crop tool: the canvas point of a T point (fractions).
    public func canvasPoint(frameX: Double, frameY: Double) -> GeometryPoint {
        let o = shownCrop.dihedral.matrix.applied(toX: frameX - 0.5, y: frameY - 0.5)
        return canvasPoint(shown: GeometryPoint(x: (o.x + 0.5) * Double(shownWidth), y: (o.y + 0.5) * Double(shownHeight)))
    }

    /// In the crop tool: a crop rectangle as the canvas rectangle it covers (device pixels).
    public func canvasRect(_ rect: CropRect) -> (x: Double, y: Double, width: Double, height: Double) {
        let a = canvasPoint(frameX: rect.left, frameY: rect.top), b = canvasPoint(frameX: rect.right, frameY: rect.bottom)
        return (min(a.x, b.x), min(a.y, b.y), abs(b.x - a.x), abs(b.y - a.y))
    }

    /// The source rectangle (full-resolution S pixels, clamped) a 100 % view needs for the shown
    /// region `shown` (pixels of the shown frame): what the renderer must materialize.
    public func sourceRegion(forShown shown: PixelRect, halo: Int = 0) -> PixelRect {
        plan.isRenderIdentity ? shown.intersection(PixelRect(x: 0, y: 0, width: plan.sourceWidth, height: plan.sourceHeight))
            : plan.sourceBounds(ofOutput: shown, halo: halo)
    }
}
