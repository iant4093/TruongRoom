import PhotoDomain
import SwiftUI

/// Export ▸ Output Sharpening (S21b; S21 brief 3.3; ADR-052 item 4: off by default): None, or
/// Screen, Matte paper or Glossy paper, each at Low, Standard or High.
///
/// It is an unsharp mask on the photo's luminance, applied to the exported file after resizing,
/// at the output's own resolution (OP-OUTPUT-SHARPEN-1). It is separate from the sharpening in
/// Develop, never appears in Develop or in a preview, and is conventional image processing: it is
/// never described as AI. The numbers are version 1 and may be tuned after hands-on review; a
/// change gets a new operator version, so earlier exports stay explainable.
///
/// The amount has no effect without a medium, so it is disabled, with the reason, while None is
/// chosen.
struct ExportSharpeningSection: View {
    let export: ExportController

    var body: some View {
        let sharpening = export.settings.sharpening
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Output Sharpening")
            VStack(alignment: .leading, spacing: 6) {
                Picker("Sharpen for", selection: Binding(get: { export.settings.sharpening.medium }, set: { export.setSharpeningMedium($0) })) {
                    ForEach(Self.media, id: \.self) { medium in
                        Text(medium.title).tag(medium)
                    }
                }
                .accessibilityIdentifier("export.sharpen.medium")

                Picker("Amount", selection: Binding(get: { export.settings.sharpening.amount }, set: { export.setSharpeningAmount($0) })) {
                    ForEach(ExportSharpeningAmount.allCases, id: \.self) { amount in
                        Text(amount.title).tag(amount)
                    }
                }
                .disabled(sharpening.medium == .none)
                .accessibilityIdentifier("export.sharpen.amount")

                if let parameters = sharpening.parameters {
                    note("Sharpens the exported file after resizing: radius \(Self.number(parameters.sigma)) px, "
                         + "amount \(Self.number(parameters.amount)). Develop and previews do not show it.",
                         identifier: "export.sharpen.note")
                } else {
                    note("No output sharpening. Choose Screen or a paper to set an amount.", identifier: "export.sharpen.note")
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
    }

    /// Menu order: None, Screen, Matte paper, Glossy paper (as in Lightroom).
    static let media: [ExportSharpeningMedium] = [.none, .screen, .matte, .glossy]

    static func number(_ value: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func note(_ text: String, identifier: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(Theme.secondaryFont)
            .foregroundStyle(Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }
}
