import PhotoApplication
import PhotoDomain
import SwiftUI

/// The Library loupe in the Library's center region (S20d; document 33 "Space temporary loupe… G
/// returns grid"). It lies over the grid, which stays in place underneath (selection and scroll
/// kept). A header names the photo and says that the Saved settings are shown; Fit / 100 % buttons
/// mirror `Z`; the label over the photo says what kind of frame is on screen (camera preview,
/// cached preview, updating 100 %), never shown as the accurate rendering when it is not.
struct LibraryLoupeView: View {
    let loupe: LibraryLoupeController

    var body: some View {
        let viewer = loupe.viewer
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(loupe.fileName.isEmpty ? "No photo" : loupe.fileName)
                    .font(Theme.secondaryFont.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(ViewerStatusText.loupeSavedOnly)
                    .accessibilityIdentifier("library.loupe.fileName")
                    .accessibilityValue(loupe.displayedVariant?.description ?? "none")
                Text("Saved settings")
                    .foregroundStyle(.secondary)
                    .help(ViewerStatusText.loupeSavedOnly)
                    .accessibilityIdentifier("library.loupe.savedNote")
                Spacer(minLength: 0)
                Button("Fit") { viewer.setZoom(.fit, center: .center, timestamp: nil) }
                    .disabled(viewer.zoom == .fit)
                    .accessibilityIdentifier("library.loupe.zoomFit")
                    .help("Fit (Z or Space toggles)")
                Button("100%") { viewer.setZoom(.actualPixels, center: .center, timestamp: nil) }
                    .disabled(!viewer.zoomAllowed || viewer.zoom == .actualPixels)
                    .accessibilityIdentifier("library.loupe.zoom100")
                    .help("100%: one image pixel per display pixel (Lightroom 1:1 on Retina unverified). Z or Space toggles")
                Button("Grid") { loupe.close(source: "button") }
                    .accessibilityIdentifier("library.loupe.grid")
                    .help("Back to the grid (G)")
            }
            .font(Theme.secondaryFont)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Theme.panelBackground)
            ZStack(alignment: .top) {
                Theme.canvasSurround
                HostedAppKitView(view: viewer.canvas)
                if !viewer.previewLabel.isEmpty {
                    Text(viewer.previewLabel)
                        .font(Theme.secondaryFont.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.white)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("library.loupe.previewState")
                        .accessibilityValue(viewer.previewLabel)
                }
            }
        }
        .overlay(alignment: .topLeading) {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("library.loupe.state")
                .accessibilityLabel("Loupe")
                .accessibilityValue(loupe.accessibilityValue)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.loupe")
    }
}
