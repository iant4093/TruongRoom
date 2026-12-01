import AppKit
import SwiftUI

/// Color and type tokens (documents 02 and 33). Selection and focus use the system
/// accent color; panels use native semantic colors so a later light appearance works.
enum Theme {
    /// Neutral canvas surround, sRGB gray 0.12 (document 33). Never photo-colored or translucent.
    static let canvasSurround = Color(.sRGB, red: 0.12, green: 0.12, blue: 0.12, opacity: 1)
    static let panelBackground = Color(nsColor: .windowBackgroundColor)
    static let contentBackground = Color(nsColor: .controlBackgroundColor)
    static let histogramBackground = Color(nsColor: .underPageBackgroundColor)
    static let separator = Color(nsColor: .separatorColor)

    static let bodyFont = Font.system(size: 13)
    static let secondaryFont = Font.system(size: 12)
    static let sectionHeaderFont = Font.system(size: 12, weight: .semibold)
}
