import Foundation

/// INT-1: the frame an export's output stage receives (resize → output sharpening → watermark →
/// quantize). It is the **full graph output after geometry**: the oriented source size without a
/// geometry node, else the output frame O of the crop, straighten, quarter turns, flip,
/// perspective and (S17b, batch B1-H) the lens operations' distortion and lateral CA
/// (S16/S16b/S17b, ``GeometryPlan``).
///
/// Every size rule of the export works on this frame, as in Lightroom Classic (the dimensions of
/// Image Sizing refer to the cropped image): the resize targets (``ExportResizeSettings``), the
/// watermark placement (relative to the final output frame, after resize), the filename tokens
/// `{width}`/`{height}`, the preflight's "This photo: … → … px" and the disk estimate. The
/// renderer computes the same frame from the size the provider actually returns; the catalog's
/// declared size used before the render is a prediction.
public enum ExportFrame {
    /// The frame for a recipe's values on an oriented source of `orientedWidth × orientedHeight`
    /// pixels. A source of unknown size (≤ 0) is returned unchanged.
    public static func size(_ values: DevelopValues, orientedWidth: Int, orientedHeight: Int) -> OutputPixelSize {
        guard orientedWidth > 0, orientedHeight > 0, hasGeometry(values) else {
            return OutputPixelSize(width: orientedWidth, height: orientedHeight)
        }
        let plan = GeometryPlan(values: values, sourceWidth: orientedWidth, sourceHeight: orientedHeight)
        return OutputPixelSize(width: plan.outputWidth, height: plan.outputHeight)
    }

    /// The same for an optional recipe (a row whose head recipe could not be read: the oriented size).
    public static func size(_ recipe: DevelopRecipe?, orientedWidth: Int, orientedHeight: Int) -> OutputPixelSize {
        guard let recipe else { return OutputPixelSize(width: orientedWidth, height: orientedHeight) }
        return size(recipe.values, orientedWidth: orientedWidth, orientedHeight: orientedHeight)
    }

    /// Whether the graph has a geometry node (the export renders it in S16's output tiles).
    ///
    /// S17b/S17c (batch B1-H): a lens distortion or lateral-CA correction is part of the same
    /// node, so a lens-corrected photo without a crop is a geometry item too (the tile path, its
    /// need-book population and its tile intermediates in the estimate). A **pending** automatic
    /// CA (Remove Chromatic Aberration on, no estimate stored yet) counts as geometry: the export
    /// resolves the estimate before it renders (ADR-076 item 4) and then renders tiles when the
    /// estimate is accepted, so the estimate made before the render must not be the lower one.
    public static func hasGeometry(_ values: DevelopValues) -> Bool {
        !(values.crop.isRenderIdentity && values.perspective.isIdentity && values.lens.isGeometryIdentity) || values.caAuto.needsEstimate
    }
}
