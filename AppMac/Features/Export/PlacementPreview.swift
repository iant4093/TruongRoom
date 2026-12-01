import AppKit
import PhotoDomain
import SwiftUI

/// The Export centre pane's watermark placement preview (S21c; S21 brief section 4): the selected
/// photo's cached preview with the chosen mark composited by PhotoImaging with the export's own
/// layer and composite code, shown in an `NSImageView` (color-managed; no Core Image or Metal in
/// AppMac). It is labeled "Preview, not the exported file" and says which preview it is drawn on.
/// Develop never shows a watermark.
struct PlacementPreview: View {
    let export: ExportController
    let watermarks: WatermarkSectionController

    var body: some View {
        if export.settings.watermark != nil {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Watermark placement").font(Theme.sectionHeaderFont)
                    Text(verbatim: label)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.tertiary)
                        .accessibilityIdentifier("export.watermark.preview.label")
                    Spacer(minLength: 0)
                }
                if let image = watermarks.previewImage {
                    PreviewImageView(image: image)
                        .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 260)
                        .accessibilityElement()
                        // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                        .accessibilityAddTraits(.isImage)
                        .accessibilityIdentifier("export.watermark.preview")
                        .accessibilityLabel("Watermark placement preview")
                        .accessibilityValue(Text(verbatim: "image=\(image.width)x\(image.height) source=\(watermarks.previewSource)"))
                } else {
                    Text(verbatim: watermarks.previewProblem ?? "Preparing the preview…")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                        .accessibilityIdentifier("export.watermark.preview")
                        .accessibilityValue(Text(verbatim: "image=none problem=\(watermarks.previewProblem ?? "pending")"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .onAppear { watermarks.refreshPreview() }
        }
    }

    private var label: String {
        "Preview, not the exported file" + (watermarks.previewSource.isEmpty ? "" : " (on the \(watermarks.previewSource))")
    }
}

/// A color-managed, aspect-fit image view.
struct PreviewImageView: NSViewRepresentable {
    let image: CGImage

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.imageAlignment = .alignCenter
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        view.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
