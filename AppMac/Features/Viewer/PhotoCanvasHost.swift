import AppKit
import PhotoDomain

/// What a photo canvas (``DevelopCanvasView``) reports to the viewer that owns it (S20d; S20 brief
/// section 6.1 "one viewer, three hosts"): Develop's controller, the Library loupe's viewer and the
/// Before pane's viewer. The canvas only blits; the host decides zoom, pan and what to render.
@MainActor
protocol PhotoCanvasHost: AnyObject {
    /// The window's screen color space may have changed (the canvas moved to a window).
    func updateDisplaySpace()
    func canvasDrawableSizeChanged(width: Int, height: Int)
    /// A click without a drag: Fit ↔ 100 % at that point (device pixels from the canvas's top-left).
    func canvasClicked(atDevicePoint point: CGPoint, timestamp: TimeInterval)
    /// A drag at 100 % pans by these device pixels.
    func canvasPanned(deviceDeltaX dx: CGFloat, deltaY dy: CGFloat, timestamp: TimeInterval)
    func canvasPanEnded()
    /// The cursor (open hand at 100 %).
    var zoomIsActualPixels: Bool { get }
}

/// Develop's canvas host conformance: the methods are the S04 ones, unchanged (extraction only).
extension DevelopController: PhotoCanvasHost {}

/// The one full-resolution surface of the render service (S20d): Develop and the Library loupe both
/// materialize it at 100 %, never at the same time (only the visible workspace's viewer renders).
/// The last viewer that entered 100 % holds the claim; a viewer that becomes visible again at 100 %
/// without the claim materializes its own photo's surface again before showing a 100 % frame, so a
/// frame is never rendered from another photo's (or another decode's) full-resolution surface.
@MainActor
final class FullResolutionClaim {
    enum Owner: String, Sendable {
        case develop
        case loupe
    }

    private(set) var owner: Owner?

    func claim(_ owner: Owner) {
        self.owner = owner
    }

    func release(_ owner: Owner) {
        if self.owner == owner { self.owner = nil }
    }

    func isHeld(by owner: Owner) -> Bool {
        self.owner == owner
    }
}
