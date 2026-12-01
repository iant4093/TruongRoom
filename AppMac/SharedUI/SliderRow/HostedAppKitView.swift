import AppKit
import SwiftUI

/// Hosts a controller-owned AppKit view in SwiftUI (the slider row, the Develop canvas and
/// filmstrip). The same instance is re-parented on every SwiftUI rebuild and workspace
/// switch, so drawables, scroll positions and focus state survive (S04 brief section 6).
struct HostedAppKitView: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView {
        view.removeFromSuperview()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
