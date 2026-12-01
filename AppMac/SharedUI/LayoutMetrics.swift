import CoreGraphics

/// Window and region dimensions from document 33 ("Shared window and sizing").
///
/// Sidebar widths are fixed in S01. User resizing (left 180–300, right 280–420) and
/// per-window persistence of panel sizes arrive with the first slice that needs them.
enum LayoutMetrics {
    /// Default window frame, including the unified toolbar.
    static let defaultWindowSize = CGSize(width: 1440, height: 900)
    /// Smallest content size (below the toolbar) that keeps every required region visible
    /// with a center ≥ 480 pt. The SwiftUI root reports it and AppKit derives the window's
    /// minimum frame from it.
    static let minimumContentSize = CGSize(width: 1100, height: 640)

    /// Content widths below this use the compact (1280×800) sidebar widths.
    static let compactWidthThreshold: CGFloat = 1360

    static let filmstripHeight: CGFloat = 100
    static let exportSummaryHeight: CGFloat = 44
    static let sectionHeaderHeight: CGFloat = 28
    static let histogramHeight: CGFloat = 120
    static let separatorThickness: CGFloat = 1

    /// Library and Develop sidebars: left 220 / right 300, or left 200 / right 300 at 1280×800.
    static func sidebarWidths(forContentWidth width: CGFloat) -> (left: CGFloat, right: CGFloat) {
        width < compactWidthThreshold ? (200, 300) : (220, 300)
    }

    /// Export: source list 240, settings 320 (document 33 Export wireframe).
    static let exportSourceListWidth: CGFloat = 240
    static let exportSettingsWidth: CGFloat = 320
}
