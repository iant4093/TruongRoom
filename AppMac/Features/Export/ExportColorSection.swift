import PhotoDomain
import SwiftUI

/// Export ▸ Color (S21a; ADR-038 item 1, ADR-052 item 1; S21 brief 2.3): sRGB, Display P3,
/// Adobe RGB (1998), Rec. 2020 and, for 16-bit TIFF, PNG and JPEG XL only, ProPhoto RGB. A space
/// the current format and depth cannot write is disabled with its reason. The notes say exactly
/// what is written where that is not obvious:
///
/// - **sRGB AVIF and sRGB HEIC** have no color profile: macOS writes them as "unspecified", which
///   readers treat as sRGB by convention (their default here is Display P3, which is tagged with a
///   profile; ADR-038 item 1, ADR-089 item 1 for HEIC: the same words for both);
/// - **Rec. 2020** uses a gamma 2.4 transfer curve (as decoded by macOS; ADR-110), except in JPEG XL,
///   where it uses the sRGB curve because macOS decodes the BT.709 variant too bright (C21-12).
struct ExportColorSection: View {
    let export: ExportController

    static let sRGBAVIFNote = sRGBUnspecifiedNote("AVIF")
    static let sRGBHEICNote = sRGBUnspecifiedNote("HEIC")

    /// The one wording for every format that writes sRGB as "unspecified" (ADR-089: HEIC says what AVIF says).
    static func sRGBUnspecifiedNote(_ format: String) -> String {
        "An sRGB \(format) carries no color profile: macOS writes it as “unspecified”, which apps treat as sRGB "
            + "by convention. Display P3 is saved with a profile."
    }

    var body: some View {
        let settings = export.settings
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Color")
            VStack(alignment: .leading, spacing: 6) {
                Picker("Color space", selection: Binding(get: { export.settings.colorSpace }, set: { export.setColorSpace($0) })) {
                    ForEach(ExportColorSpace.allCases, id: \.self) { space in
                        let refusal = settings.format.refusal(colorSpace: space, bitDepth: settings.bitDepth)
                        Text(refusal == nil ? space.title : "\(space.title) (\(refusal ?? ""))")
                            .tag(space)
                            .selectionDisabled(refusal != nil)
                    }
                }
                .accessibilityIdentifier("export.colorSpace")
                if let text = note(settings) {
                    Label(text, systemImage: "info.circle")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("export.color.note")
                        .accessibilityValue(text)
                }
                Text("Colors outside the chosen space are clipped.")
                    .font(Theme.secondaryFont).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
    }

    private func note(_ settings: ExportSettings) -> String? {
        switch (settings.format, settings.colorSpace) {
        case (.avif, .srgb):
            return Self.sRGBAVIFNote
        case (.heic, .srgb):
            return Self.sRGBHEICNote
        case (.jxl, .rec2020):
            return "Rec. 2020 primaries with the sRGB transfer curve (macOS shows the BT.709 variant of JPEG XL too bright)."
        case (_, .rec2020):
            return "Rec. 2020 primaries with a gamma 2.4 transfer curve (as decoded by macOS)."
        case (.avif, .displayP3), (.heic, .displayP3):
            return "Saved with the Display P3 color profile."
        default:
            return nil
        }
    }
}
