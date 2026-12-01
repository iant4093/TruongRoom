import PhotoApplication
import PhotoDomain
import SwiftUI

/// The Color Mixer panel (S10; documents 02/33: "HSL/Color | B&W").
///
/// - **Color treatment**: tabs Hue, Saturation, Luminance and All; each field has its eight band
///   rows (red … magenta), a target button (the Targeted Adjustment Tool for that field) and a
///   Reset that returns the field's eight values to 0 in one history step.
/// - **Black & White treatment**: the B&W mix (eight rows), its target button and Reset. The
///   Hue, Saturation and Luminance rows are not shown: their values are kept in the recipe but
///   do not change a Black & White photo, and a row that does nothing must not look like a
///   working control. The note says that they return with Color.
/// - No Option view on any row (document 28 defines none). No Point Color and no Calibration
///   (later scope, DV-L01).
///
/// Accessibility: the header is `develop.mixer.header` with the value
/// `treatment=<color|grayscale> tab=<hue|saturation|luminance|all> tat=<mode|off>`; tabs are
/// `develop.mixer.tab.<tab>`; per field `develop.mixer.target.<hue|sat|lum|gray>` and
/// `develop.mixer.reset.<…>`; rows `develop.mixer.<field>.<band>`; the note `develop.mixer.note`.
struct ColorMixerPanel: View {
    let develop: DevelopController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if develop.treatment == .grayscale {
                group(.gray)
                note("Black & White: the Hue, Saturation and Luminance values are kept and return with the Color treatment (V).",
                     identifier: "develop.mixer.treatmentNote")
            } else {
                tabBar
                ForEach(develop.mixerTab.fields, id: \.self) { field in
                    group(field)
                }
                if develop.mixer.gray.contains(where: { $0 != 0 }) {
                    note("A B&W mix is stored for this photo; it applies in the Black & White treatment (V).",
                         identifier: "develop.mixer.treatmentNote")
                }
            }
            if !develop.colorNote.isEmpty {
                Text(develop.colorNote)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("develop.mixer.note")
                    .accessibilityValue(develop.colorNote)
            }
        }
        .padding(.bottom, 6)
    }

    /// "Color Mixer" or "B&W", with the panel's state as its accessibility value.
    private var header: some View {
        HStack {
            Text(develop.treatment == .grayscale ? "B&W" : "Color Mixer")
                .font(Theme.sectionHeaderFont)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: LayoutMetrics.sectionHeaderHeight)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("develop.mixer.header")
        .accessibilityValue(
            "treatment=\(develop.treatment.rawValue) tab=\(develop.mixerTab.rawValue) tat=\(develop.targetedMode?.rawValue ?? "off")"
        )
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(MixerTab.allCases, id: \.self) { tab in
                Button(tab.label) { develop.setMixerTab(tab) }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(develop.mixerTab == tab ? Color.accentColor : nil)
                    .accessibilityIdentifier("develop.mixer.tab.\(tab.rawValue)")
                    .accessibilityLabel("\(tab.label) tab")
                    .accessibilityValue(develop.mixerTab == tab ? "selected" : "not selected")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    /// One field: its title, target button and Reset, then its eight band rows.
    private func group(_ field: MixerField) -> some View {
        let mode = TargetedMode(field: field)
        let targeting = develop.targetedMode == mode
        let hasValues = develop.mixer[field].contains(where: { $0 != 0 })
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(field.label)
                    .font(Theme.secondaryFont.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    develop.toggleTargeted(mode, source: "button")
                } label: {
                    Image(systemName: "scope")
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(targeting ? Color.accentColor : nil)
                .disabled(develop.activeVariant == nil)
                .help("\(mode.label) (⌥⇧⌘\(mode.key.uppercased())): drag up or down on the photo to change the colors under the pointer. "
                    + "Shift drags finely. Escape or ⌥⇧⌘N leaves the tool.")
                .accessibilityIdentifier("develop.mixer.target.\(field.token)")
                .accessibilityLabel(mode.label)
                .accessibilityValue(targeting ? "on" : "off")
                Button("Reset") { develop.resetMixerField(field, source: "button") }
                    .controlSize(.small)
                    .disabled(!hasValues || develop.treatmentDisabledReason != nil)
                    .help("\(ColorEditLabels.reset(field)): all eight values back to 0 (one history step)")
                    .accessibilityIdentifier("develop.mixer.reset.\(field.token)")
                    .accessibilityLabel(ColorEditLabels.reset(field))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            ForEach(HueBand.allCases, id: \.self) { band in
                HostedAppKitView(view: develop.row(for: .mixer(field, band)))
                    .frame(height: SliderRowView.rowHeight)
                    .id(field.controlID(band))
            }
        }
    }

    private func note(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(Theme.secondaryFont)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .accessibilityIdentifier(identifier)
    }
}
