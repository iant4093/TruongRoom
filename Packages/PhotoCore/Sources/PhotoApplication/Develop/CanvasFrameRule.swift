import Foundation
import PhotoDomain

/// Which photo's pixels may stay on a canvas (ADR-115 review, area E/F finding 6). A canvas never
/// shows another photo's frame under the active photo's name and flag/rating/label target:
/// - when the canvas is given another photo, the frame on screen leaves at once (the new photo's
///   placeholder or render replaces an empty canvas, never the previous photo);
/// - an original that changed or went away mid-session shows no frame at all (S04);
/// - any other state that cannot render (unsupported, failed, an unknown recipe, an unavailable
///   decoder) keeps a frame only when it is **this** photo's (its labeled preview, or the last valid
///   frame of a failed render).
///
/// Hosts: Develop's canvas (`DevelopController`); the Library loupe and Develop's Before pane
/// (`PhotoViewerController`, `BeforeAfterController`, S20d).
public enum CanvasFrameRule {
    /// True when the frame on screen (`onScreen`, its variant; nil for an empty canvas) must leave the
    /// canvas now that `active` is the photo shown, in `state` (nil: the photo was just given, no
    /// state is known yet).
    public static func mustClear(onScreen: VariantID?, active: VariantID?, state: DevelopSourceState?) -> Bool {
        guard let onScreen else { return false }
        guard onScreen == active else { return true }
        switch state {
        case .changed?, .offline?, .missing?: return true
        default: return false
        }
    }

    // MARK: No blank canvas between photos (orchestrator, 2026-11-02; Lightroom's behaviour)

    /// The photo's own preview the canvas can show at once, before any placeholder or render of it
    /// arrives: its grid thumbnail held in memory (any size, scaled up, labeled "Loading…").
    public enum Thumbnail: Sendable, Hashable {
        /// A rendered preview of the photo's Saved head (the disk preview cache's, S04).
        case rendered
        /// Its camera preview (with an approximated crop) or, for a rendered file, its file preview.
        case cameraOrFile
    }

    /// What the canvas shows the moment it is given `active`.
    public enum PhotoChange: Sendable, Hashable {
        /// `active`'s own frame is already on screen: it stays.
        case keepFrame
        /// Another photo's frame (if any) leaves, and `active`'s thumbnail shows until its first
        /// placeholder or render replaces it.
        case showThumbnail
        /// Another photo's frame (if any) leaves; `active` has no preview in memory: empty until its
        /// placeholder arrives (the only case with an empty canvas).
        case blank
    }

    /// Lightroom shows the new photo's existing preview straight away, labeled "Loading…", and refines
    /// it; it never shows an empty canvas when a preview exists and never the previous photo. Order:
    /// the photo's own grid thumbnail (this function) → its cached preview or its camera/file preview
    /// (``DevelopRenderCoordinator``'s placeholders, ``placeholderReplacesThumbnail(_:thumbnail:)``)
    /// → its render. Never another photo's frame (``mustClear(onScreen:active:state:)``).
    public static func onPhotoChange(onScreen: VariantID?, active: VariantID?, thumbnail: Thumbnail?) -> PhotoChange {
        guard let active else { return .blank }
        if onScreen == active { return .keepFrame }
        return thumbnail == nil ? .blank : .showThumbnail
    }

    /// Whether a placeholder of the photo replaces its thumbnail on screen. A rendered preview of the
    /// Saved head is closer to the photo as edited than the camera's (or file's) own preview, so that
    /// one does not replace it; a cached preview (full size, the same head) and any render do.
    public static func placeholderReplacesThumbnail(_ quality: RenderQuality, thumbnail: Thumbnail) -> Bool {
        !(quality == .embedded && thumbnail == .rendered)
    }
}
