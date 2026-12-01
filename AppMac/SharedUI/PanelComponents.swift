import SwiftUI

/// Non-interactive panel section header (28 pt). S01 headers have no disclosure control
/// because no section has content yet; a header must not look collapsible when it is not.
struct PanelSectionHeader: View {
    let title: String
    var dimmed = false

    var body: some View {
        HStack {
            Text(title)
                .font(Theme.sectionHeaderFont)
                .foregroundStyle(dimmed ? .secondary : .primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: LayoutMetrics.sectionHeaderHeight)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A header followed by an honest empty-state line.
struct PanelSection: View {
    let title: String
    let emptyText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: title)
            Text(emptyText)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            Divider()
        }
    }
}

/// Centered secondary message for an empty region.
struct EmptyRegionMessage: View {
    let title: String
    let detail: String?

    init(_ title: String, detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(Theme.bodyFont.weight(.medium))
                .foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.tertiary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// Marks a layout region as an accessibility container with a stable identifier and a
    /// VoiceOver label. UI tests locate regions and measure their frames through this.
    func region(_ identifier: String, label: String) -> some View {
        accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(label)
    }
}
