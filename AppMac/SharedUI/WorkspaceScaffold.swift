import SwiftUI

/// Accessibility identifier and VoiceOver label for one layout region.
struct RegionID {
    let identifier: String
    let label: String
}

/// Fixed Lightroom-style region layout shared by all three workspaces (documents 02/33):
/// left panel, center, right panel, and a full-width bottom strip, separated by 1 pt lines.
/// Region identifiers are applied after sizing, so each accessibility frame is the region.
struct WorkspaceScaffold<Left: View, Center: View, Right: View, Bottom: View>: View {
    let leftWidth: CGFloat
    let rightWidth: CGFloat
    let bottomHeight: CGFloat
    let leftID: RegionID
    let centerID: RegionID
    let rightID: RegionID
    let bottomID: RegionID
    @ViewBuilder let left: () -> Left
    @ViewBuilder let center: () -> Center
    @ViewBuilder let right: () -> Right
    @ViewBuilder let bottom: () -> Bottom

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                left()
                    .frame(width: leftWidth)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(Theme.panelBackground)
                    .region(leftID.identifier, label: leftID.label)
                verticalSeparator
                center()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .region(centerID.identifier, label: centerID.label)
                verticalSeparator
                right()
                    .frame(width: rightWidth)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(Theme.panelBackground)
                    .region(rightID.identifier, label: rightID.label)
            }
            Rectangle()
                .fill(Theme.separator)
                .frame(height: LayoutMetrics.separatorThickness)
                .accessibilityHidden(true)
            bottom()
                .frame(maxWidth: .infinity)
                .frame(height: bottomHeight)
                .background(Theme.panelBackground)
                .region(bottomID.identifier, label: bottomID.label)
        }
    }

    private var verticalSeparator: some View {
        Rectangle()
            .fill(Theme.separator)
            .frame(width: LayoutMetrics.separatorThickness)
            .accessibilityHidden(true)
    }
}
