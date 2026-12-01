import AppKit
import PhotoApplication
import PhotoDomain
import SwiftUI

/// Develop's canvas region with the before/after layouts (S20d; document 02 keymap; document 33:
/// "Before/after labels name baseline/snapshot/current revision"):
/// - off: the After canvas alone (the S04 canvas, unchanged);
/// - `\`: the Before canvas over the After canvas (same size, so the same frame geometry);
/// - Y / ⌥Y: Before | After side by side, or Before above After, each half the area;
/// - ⇧Y: the Before canvas over the After canvas, showing the part left of the divider.
/// Each pane is labeled with its role and source, never by color alone.
struct BeforeAfterCanvasArea: View {
    let develop: DevelopController

    var body: some View {
        let beforeAfter = develop.beforeAfter
        Group {
            switch beforeAfter.mode {
            case .off:
                HostedAppKitView(view: develop.canvas)
            case .beforeOnly:
                ZStack {
                    HostedAppKitView(view: develop.canvas)
                    beforePane(beforeAfter)
                }
            case .leftRight:
                HStack(spacing: 2) {
                    beforePane(beforeAfter)
                    afterPane
                }
            case .topBottom:
                VStack(spacing: 2) {
                    beforePane(beforeAfter)
                    afterPane
                }
            case .split:
                ZStack {
                    afterPane
                    beforePane(beforeAfter)
                    GeometryReader { geometry in
                        Rectangle()
                            .fill(Color.white.opacity(0.8))
                            .frame(width: 1)
                            .position(x: geometry.size.width * BeforeAfterController.splitFraction, y: geometry.size.height / 2)
                            .frame(height: geometry.size.height)
                            .accessibilityHidden(true)
                    }
                    .allowsHitTesting(false)
                }
            }
        }
        .overlay(alignment: .topLeading) {
            // The comparison's state for the UI tests (no visible text).
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("develop.beforeAfter")
                .accessibilityLabel("Before and After")
                .accessibilityValue(beforeAfter.accessibilityValue)
        }
    }

    /// The Before canvas with its label (bottom left, the role and source) and its state line.
    @ViewBuilder
    private func beforePane(_ beforeAfter: BeforeAfterController) -> some View {
        let viewer = beforeAfter.viewer
        ZStack(alignment: .bottomLeading) {
            HostedAppKitView(view: viewer.canvas)
            VStack(alignment: .leading, spacing: 4) {
                if let reason = beforeAfter.unavailableReason {
                    paneNote(reason, identifier: "develop.before.state")
                } else if !viewer.previewLabel.isEmpty {
                    paneNote(viewer.previewLabel, identifier: "develop.before.state")
                }
                paneLabel(beforeAfter.beforeLabel, identifier: "develop.before.label",
                          help: beforeAfter.cropSubstituted ? ViewerStatusText.cropSubstitutedNote : nil)
            }
            .padding(8)
            .allowsHitTesting(false)
        }
    }

    private var afterPane: some View {
        ZStack(alignment: .bottomTrailing) {
            HostedAppKitView(view: develop.canvas)
            paneLabel(ViewerStatusText.afterLabel, identifier: "develop.after.label", help: nil)
                .padding(8)
                .allowsHitTesting(false)
        }
    }

    private func paneLabel(_ text: String, identifier: String, help: String?) -> some View {
        Text(text)
            .font(Theme.secondaryFont.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(.white)
            .help(help ?? "")
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(text)
            .accessibilityValue(help == nil ? text : "\(text); \(help ?? "")")
    }

    private func paneNote(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(Theme.secondaryFont)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(.white)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }
}
