import Foundation

/// Canvas geometry shared by the renderer, the canvas and tests (S04 brief section 4.4).
/// All coordinates are oriented full-resolution pixels with an upper-left origin, and
/// device pixels on the canvas.
public enum ViewGeometry {
    /// At 100%, frames cover the visible region plus this margin on each side, so a pan
    /// within the margin only shifts the frame; beyond it, a new region is requested.
    public static let panMargin = 512

    /// S17d: the halo, in pixels of the shown (output) frame at 100 %, of the neighbourhood operators
    /// that run **after** the geometry node. Defringe (OP-DEFRINGE-1) is the one such operator: its
    /// window radius of 3 source pixels plus 1 for the centered difference (`DefringeOperator.halo` at
    /// scale 1; a PhotoImaging test keeps the two equal).
    ///
    /// A 100 % frame of a region needs the source of this many shown pixels beyond the region on each
    /// side, clipped to the frame (``GeometryPlan/sourceRegion(forFrame:outputHalo:)``). On a surface
    /// that holds only a region of a very large photo the kernels mirror at the surface's border;
    /// with the halo inside the surface no pixel of the frame is computed from that mirror, so the
    /// frame equals the same pixels of the whole-frame render. The value does not depend on the
    /// recipe, so the canvas and the renderer always ask for the same region.
    public static let outputOperatorHalo = 4

    /// ADR-144 (ruling Q6): grain v5's blur-mix (Size > 30 and Amount > 0) reads `r_b = ⌈3σ_b⌉ + 1 ≤ 15` shown pixels of
    /// the previous output beyond each pixel at 100 % (`GrainV5Model.maximumBlurHalo`; a PhotoImaging test pins every
    /// setting's `r_b` at or below this bound).
    public static let grainV5BlurHaloBound = 15

    /// ADR-144: the recipe-aware 100 % region halo: ``outputOperatorHalo`` plus ``grainV5BlurHaloBound`` when the recipe's
    /// grain is version 5 with its blur-mix active (it runs after Defringe, so the two halos add). Every other recipe keeps
    /// ``outputOperatorHalo`` exactly. The canvas and the renderer both pass this for the recipe they show.
    public static func outputOperatorHalo(for values: DevelopValues) -> Int {
        let grain = values.grain
        let blurActive = grain.version == 5 && grain.amount > 0 && grain.size > 30
        return outputOperatorHalo + (blurActive ? grainV5BlurHaloBound : 0)
    }

    /// `region` widened by `halo` on each side and clipped to a frame of `frameWidth × frameHeight`.
    public static func regionWithOperatorHalo(_ region: PixelRect, frameWidth: Int, frameHeight: Int, halo: Int = outputOperatorHalo) -> PixelRect {
        guard !region.isEmpty, halo > 0 else { return region.intersection(PixelRect(x: 0, y: 0, width: frameWidth, height: frameHeight)) }
        return region.insetBy(-halo).intersection(PixelRect(x: 0, y: 0, width: frameWidth, height: frameHeight))
    }

    /// Device pixels per oriented full-resolution pixel in fit mode.
    public static func fitScale(imageWidth: Int, imageHeight: Int, canvasWidth: Int, canvasHeight: Int) -> Double {
        guard imageWidth > 0, imageHeight > 0 else { return 1 }
        return min(Double(canvasWidth) / Double(imageWidth), Double(canvasHeight) / Double(imageHeight))
    }

    /// The fit frame's size in device pixels (never 0).
    public static func fitFrameSize(imageWidth: Int, imageHeight: Int, canvasWidth: Int, canvasHeight: Int) -> (width: Int, height: Int) {
        let scale = fitScale(imageWidth: imageWidth, imageHeight: imageHeight, canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        return (max(1, Int((Double(imageWidth) * scale).rounded(.down))), max(1, Int((Double(imageHeight) * scale).rounded(.down))))
    }

    /// At 100%: the full-resolution position of the canvas's top-left corner. When the image
    /// is narrower (shorter) than the canvas it is centered; otherwise the viewport is kept
    /// inside the image.
    public static func viewportOrigin(center: NormalizedPoint, imageWidth: Int, imageHeight: Int, canvasWidth: Int, canvasHeight: Int) -> (x: Int, y: Int) {
        func axis(_ normalized: Double, image: Int, canvas: Int) -> Int {
            if image <= canvas { return -((canvas - image) / 2) }
            let wanted = Int((normalized * Double(image)).rounded()) - canvas / 2
            return min(max(wanted, 0), image - canvas)
        }
        return (axis(center.x, image: imageWidth, canvas: canvasWidth), axis(center.y, image: imageHeight, canvas: canvasHeight))
    }

    /// At 100%: the visible part of the image.
    public static func visibleRect(view: ViewTransform, imageWidth: Int, imageHeight: Int) -> PixelRect {
        let origin = viewportOrigin(center: view.center, imageWidth: imageWidth, imageHeight: imageHeight,
                                    canvasWidth: view.canvasPixelWidth, canvasHeight: view.canvasPixelHeight)
        return PixelRect(x: origin.x, y: origin.y, width: view.canvasPixelWidth, height: view.canvasPixelHeight)
            .intersection(PixelRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
    }

    /// At 100%: the region a frame covers (visible ± margin, clamped to the image).
    public static func requestRegion(view: ViewTransform, imageWidth: Int, imageHeight: Int, margin: Int = panMargin) -> PixelRect {
        let visible = visibleRect(view: view, imageWidth: imageWidth, imageHeight: imageHeight)
        return PixelRect(x: visible.x - margin, y: visible.y - margin, width: visible.width + 2 * margin, height: visible.height + 2 * margin)
            .intersection(PixelRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
    }

    /// The normalized source point under a canvas point (device pixels from the canvas's
    /// top-left) in fit mode: used to enter 100% at the clicked point.
    public static func normalizedPointInFit(canvasX: Double, canvasY: Double, imageWidth: Int, imageHeight: Int, canvasWidth: Int, canvasHeight: Int) -> NormalizedPoint {
        let frame = fitFrameSize(imageWidth: imageWidth, imageHeight: imageHeight, canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        let left = Double(canvasWidth - frame.width) / 2
        let top = Double(canvasHeight - frame.height) / 2
        return NormalizedPoint(x: (canvasX - left) / Double(frame.width), y: (canvasY - top) / Double(frame.height)).clamped()
    }

    /// S08 (the white balance selector): the normalized source point under a canvas point
    /// (device pixels from the canvas's top-left) for the current view, or nil when the point is
    /// not on the photo. Fit: the centered fit frame; 100%: the viewport origin plus the point,
    /// at the center of the source pixel it falls in.
    public static func normalizedPoint(view: ViewTransform, canvasX: Double, canvasY: Double, imageWidth: Int, imageHeight: Int) -> NormalizedPoint? {
        guard imageWidth > 0, imageHeight > 0 else { return nil }
        switch view.zoom {
        case .fit:
            // ADR-121 item 7: fitted inside the inset, centered on the whole canvas.
            let frame = fitFrameSize(imageWidth: imageWidth, imageHeight: imageHeight, canvasWidth: view.fitCanvasWidth,
                                     canvasHeight: view.fitCanvasHeight)
            let left = Double((view.canvasPixelWidth - frame.width) / 2)
            let top = Double((view.canvasPixelHeight - frame.height) / 2)
            let x = canvasX - left
            let y = canvasY - top
            guard x >= 0, y >= 0, x < Double(frame.width), y < Double(frame.height) else { return nil }
            return NormalizedPoint(x: x / Double(frame.width), y: y / Double(frame.height))
        case .actualPixels:
            let origin = viewportOrigin(center: view.center, imageWidth: imageWidth, imageHeight: imageHeight,
                                        canvasWidth: view.canvasPixelWidth, canvasHeight: view.canvasPixelHeight)
            let x = (Double(origin.x) + canvasX).rounded(.down)
            let y = (Double(origin.y) + canvasY).rounded(.down)
            guard x >= 0, y >= 0, x < Double(imageWidth), y < Double(imageHeight) else { return nil }
            return NormalizedPoint(x: (x + 0.5) / Double(imageWidth), y: (y + 0.5) / Double(imageHeight))
        }
    }

    /// The center after panning by a device-pixel delta at 100% (drag right moves the
    /// image right, so the center moves left), clamped to the image.
    public static func panned(center: NormalizedPoint, deltaX: Double, deltaY: Double, imageWidth: Int, imageHeight: Int) -> NormalizedPoint {
        NormalizedPoint(x: center.x - deltaX / Double(max(1, imageWidth)), y: center.y - deltaY / Double(max(1, imageHeight))).clamped()
    }

    /// The fixed normalized sample points of the frame ledgers (3 × 3 grid).
    public static let samplePoints: [NormalizedPoint] = [0.2, 0.5, 0.8].flatMap { y in
        [0.2, 0.5, 0.8].map { x in NormalizedPoint(x: x, y: y) }
    }
}
