import PhotoApplication
import PhotoDomain
import SwiftUI

/// The Effects panel (S15; documents 02/33: the last adjustment panel).
///
/// - **Post-Crop Vignetting**: Amount, Midpoint, Roundness, Feather, Highlights. The style is
///   Highlight Priority, the only one this build renders (ADR-053 item 4). Color Priority and
///   Paint Overlay are listed as **not supported**: they are not controls, and nothing here can
///   select them. A photo whose recipe carries one is reported as not rendered by Develop.
///   Highlights applies to a darkening vignette only: its row is disabled, with the reason,
///   while Amount is 0 or positive (the stored value is kept).
/// - **Grain**: Amount, Size, Roughness. Size and Roughness are disabled, with the reason, while
///   Amount is 0 (the stored values are kept). The grain pattern comes from a seed stored with
///   the photo's edit, so the fit view, 100% and export show the same grain; the fit view shows
///   it reduced (a declared approximation), which the note says while grain is on.
/// - No Option view on any row (document 28 defines none for these controls).
///
/// Accessibility: the header is `develop.effects.header` with the value
/// `vignette=<amount,midpoint,roundness,feather,highlights> grain=<amount,size,roughness> seed=<n|none>`;
/// rows are `develop.vignette.<field>` and `develop.grain.<field>`; the style line is
/// `develop.vignette.style` (value `highlightPriority`), the unsupported styles
/// `develop.vignette.style.colorPriority` and `develop.vignette.style.paintOverlay` (value
/// `unsupported`); the notes `develop.vignette.note` and `develop.grain.note`.
struct EffectsPanel: View {
    let develop: DevelopController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            groupTitle("Post-Crop Vignetting")
            styleLines
            ForEach(VignetteField.displayOrder, id: \.self) { field in
                HostedAppKitView(view: develop.row(for: .vignette(field)))
                    .frame(height: SliderRowView.rowHeight)
                    .id(field.controlID)
            }
            if !develop.vignette.highlightsApplies {
                note(VignetteValues.highlightsDisabledReason + ".", identifier: "develop.vignette.note")
            }
            Divider().padding(.horizontal, 12).padding(.vertical, 3)
            groupTitle("Grain")
            ForEach(GrainField.displayOrder, id: \.self) { field in
                HostedAppKitView(view: develop.row(for: .grain(field)))
                    .frame(height: SliderRowView.rowHeight)
                    .id(field.controlID)
            }
            note(develop.grain.shapeRowsApply
                ? "Grain is exact at 100% and in exports. The fit view shows it reduced."
                : GrainValues.inactiveRowReason + ".",
                identifier: "develop.grain.note")
        }
        .padding(.bottom, 6)
    }

    private var header: some View {
        HStack {
            Text("Effects")
                .font(Theme.sectionHeaderFont)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: LayoutMetrics.sectionHeaderHeight)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("develop.effects.header")
        .accessibilityValue(develop.effectsAccessibilityValue)
    }

    private func groupTitle(_ title: String) -> some View {
        Text(title)
            .font(Theme.secondaryFont.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .accessibilityAddTraits(.isHeader)
    }

    /// "Style  Highlight Priority", then the two styles this build cannot render, named as such.
    private var styleLines: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text("Style")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(VignetteStyle.highlightPriority.label)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("develop.vignette.style")
            .accessibilityLabel("Vignette style")
            .accessibilityValue(VignetteStyle.highlightPriority.rawValue)
            ForEach(VignetteStyle.unsupported, id: \.self) { style in
                Text("\(style.label): not supported in this build")
                    .foregroundStyle(.tertiary)
                    .accessibilityIdentifier("develop.vignette.style.\(style.rawValue)")
                    .accessibilityLabel("\(style.label) vignette style")
                    .accessibilityValue("unsupported")
            }
        }
        .font(Theme.secondaryFont)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private func note(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(Theme.secondaryFont)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }
}

extension SliderRowConfiguration {
    /// One S15 row: a post-crop vignette field or a grain field (Lightroom's numbers; arrows ±5,
    /// Shift+arrow ±1; double-click resets to the field's default). No Option view. The row shows
    /// its short title ("Amount"); its full name ("Vignette Amount", "Grain Size") is the
    /// accessibility label, the Reset item and the history step. The accessibility identifier is
    /// `develop.vignette.amount` or `develop.grain.size`; the value reads "−30" or "25".
    static func effect(_ control: DevelopControl) -> SliderRowConfiguration {
        let range = control.effectRange ?? (minimum: 0, maximum: 100, defaultValue: 0)
        var configuration = SliderRowConfiguration(
            controlID: control.controlID, label: control.effectRowLabel ?? control.label, minimum: range.minimum, maximum: range.maximum,
            defaultValue: range.defaultValue, step: GrainValues.keyboardStep, fineStep: GrainValues.fineStep, unit: "",
            format: { control.effectDisplayText($0) }, parse: { VignetteValues.parse($0) }
        )
        configuration.hasDiagnostic = false
        configuration.fullLabel = control.label
        // ADR-085: + and − step by 5 on the selected row; Shift by 20 (ADR-098 results item 1: Lightroom's 4× on a
        // 5-unit row; not observed on Effects, unverified).
        configuration.largeStep = SliderKeySteps.large(GrainValues.keyboardStep)
        return configuration
    }
}

extension DevelopController {
    /// The post-crop vignette values shown.
    var vignette: VignetteValues { values.postCropVignette }
    /// The grain values shown (with the stored seed, once the photo has grain).
    var grain: GrainValues { values.grain }

    /// `[amount, midpoint, roundness, feather, highlights]` for the ledgers.
    static func vignetteLedgerValue(_ vignette: VignetteValues) -> [Int] {
        VignetteField.displayOrder.map { vignette[$0] }
    }

    /// `{amount, size, roughness, seed}` for the ledgers (seed −1: none).
    static func grainLedgerValue(_ grain: GrainValues) -> JSONValue {
        let object: [String: Any] = [
            "amount": grain.amount, "size": grain.size, "roughness": grain.roughness, "seed": grain.seed.map { Int($0) } ?? -1,
        ]
        return JSONValue(object)
    }

    /// The Effects header's accessibility value (the real-use scenarios read it).
    var effectsAccessibilityValue: String {
        let vignetteText = Self.vignetteLedgerValue(vignette).map(String.init).joined(separator: ",")
        let grainText = GrainField.displayOrder.map { String(grain[$0]) }.joined(separator: ",")
        return "vignette=\(vignetteText) grain=\(grainText) seed=\(grain.seed.map(String.init) ?? "none")"
    }
}
