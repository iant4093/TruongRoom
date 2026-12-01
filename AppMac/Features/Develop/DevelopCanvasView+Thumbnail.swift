import AppKit
import PhotoDomain

/// The photo's own grid thumbnail over an empty canvas (orchestrator decision, 2026-11-02, following
/// Lightroom: the new photo's existing preview shows straight away, labeled "Loading…", and is refined).
/// A canvas given another photo never goes blank when that photo has a thumbnail in memory, and never
/// keeps the previous photo's frame (``CanvasFrameRule``).
///
/// The thumbnail is a layer-backed subview over the Metal drawable, scaled up aspect-fit to the
/// canvas (an approximation of the fit frame's placement, never presented as a render). It never takes
/// the pointer and is not an accessibility element; the host's canvas value names it (`quality=thumbnail`).
/// The first presented frame (``DevelopCanvasView/show(_:)``) removes it.
@MainActor
final class CanvasThumbnailOverlay: NSView {
    private(set) var variantID: VariantID?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.clear.cgColor
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ image: CGImage?, variant: VariantID?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
        variantID = image == nil ? nil : variant
        isHidden = image == nil
    }
}

extension DevelopCanvasView {
    private var thumbnailOverlay: CanvasThumbnailOverlay? {
        subviews.lazy.compactMap { $0 as? CanvasThumbnailOverlay }.first
    }

    /// The photo whose thumbnail is on the canvas now (nil when none is).
    var thumbnailVariant: VariantID? { thumbnailOverlay?.variantID }

    /// Shows `image` (the grid thumbnail of `variant`) over the empty canvas, or removes it (nil).
    func showThumbnail(_ image: CGImage?, of variant: VariantID?) {
        if image == nil, thumbnailOverlay == nil { return }
        let overlay = thumbnailOverlay ?? {
            let made = CanvasThumbnailOverlay(frame: bounds)
            addSubview(made)
            return made
        }()
        overlay.frame = bounds
        overlay.show(image, variant: variant)
    }
}
