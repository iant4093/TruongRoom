import CoreGraphics
import Foundation
import PhotoDomain

/// The camera-preview tier with geometry (S16 brief section 3, "Thumbnails"): until the rendered
/// thumbnail of a head exists, the grid shows the camera's embedded JPEG with the head's crop
/// rectangle, straighten angle, quarter turns and flip applied, so a rotated or cropped photo
/// never appears as the unrotated, uncropped frame.
///
/// It is a **labeled approximation** (``label``), not the geometry node: Core Graphics draws the
/// already display-encoded JPEG through the plan's affine map with its own interpolation, the
/// embedded preview's framing can differ slightly from the RAW's, and uncovered areas are filled
/// with display white. The rendered preview replaces it once it has been built.
/// S16b: a perspective (Transform) is **not** drawn here (Core Graphics draws affine maps); such a
/// photo shows its crop (or the whole camera preview) until its rendered thumbnail exists, always
/// under the same label (the grid descriptor's `hasPerspective` asks for it).
public enum GeometryPreviewApproximation {
    /// The grid cell's state text for such a thumbnail (never color alone).
    public static let label = "camera preview, crop approximated"

    /// `image` (upright, the whole frame) with `crop` applied; `image` itself when the crop
    /// changes no pixel; nil when the bitmap cannot be created.
    public static func apply(_ crop: CropValues, to image: CGImage) -> CGImage? {
        guard !crop.isRenderIdentity else { return image }
        let plan = GeometryPlan(crop: crop, sourceWidth: image.width, sourceHeight: image.height)
        let affine = plan.affine
        let determinant = affine.determinant
        guard determinant != 0, determinant.isFinite, plan.outputWidth >= 1, plan.outputHeight >= 1 else { return nil }
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: plan.outputWidth, height: plan.outputHeight, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: plan.outputWidth, height: plan.outputHeight))
        context.interpolationQuality = .high
        context.concatenate(drawTransform(affine, sourceHeight: Double(image.height), outputHeight: Double(plan.outputHeight)))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    /// The Core Graphics transform (user space of the drawn image → the output bitmap, both with
    /// a lower-left origin) of the plan's forward map `q = c_O + M⁻¹·(p − c_S)` in y-down pixels.
    static func drawTransform(_ affine: GeometryAffine, sourceHeight h: Double, outputHeight: Double) -> CGAffineTransform {
        let det = affine.determinant
        // M⁻¹ = [[a, b], [c, d]].
        let a = affine.m11 / det, b = -affine.m01 / det, c = -affine.m10 / det, d = affine.m00 / det
        let sx = affine.sourceCenter.x, sy = affine.sourceCenter.y
        let ox = affine.outputCenter.x, oy = affine.outputCenter.y
        // p = (u, h − v); device = (q.x, outputHeight − q.y).
        return CGAffineTransform(
            a: a, b: -c, c: -b, d: d,
            tx: ox - a * sx + b * (h - sy),
            ty: outputHeight - oy + c * sx - d * (h - sy)
        )
    }
}
