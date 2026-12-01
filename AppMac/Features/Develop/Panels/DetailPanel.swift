import AppKit
import PhotoApplication
import PhotoDomain
import SwiftUI

extension SliderRowConfiguration {
    /// One Sharpening row (S13; ADR-046 item 1: Lightroom's numbers; ADR-058 item 1: Amount starts
    /// at 0, on top of Apple's own sharpening). Amount 0…150, Radius 0.5…3.0 px (the row's integer
    /// is tenths of a pixel; the value reads "1.0"), Detail and Masking 0…100. +/− ±5, Shift ±20 (Radius ±1.0 px) on the selected row (ADR-085; ADR-098)
    /// (Radius ±0.5 and ±0.1 px). Every row has an Option view (document 28 DIAG-02). The
    /// accessibility identifier is `develop.sharpen.<field>`.
    static func sharpen(_ field: SharpenField) -> SliderRowConfiguration {
        var configuration = SliderRowConfiguration(
            controlID: field.controlID, label: field.label, minimum: field.range.lowerBound, maximum: field.range.upperBound,
            defaultValue: field.defaultValue, step: field.keyboardStep, fineStep: field.fineStep, unit: field == .radius ? "pixels" : "",
            format: { SharpenValues.displayText(field, $0) }, parse: { SharpenValues.parse(field, $0) }
        )
        configuration.hasDiagnostic = true
        // ADR-085: + and − step by 5 (Radius: 0.5 px); Shift by 20 (ADR-098 results item 1: Lightroom's 4× on a
        // 5-unit row; not observed on Sharpening, unverified), and by 1.0 px on Radius, whose whole range is 2.5 px
        // (its documented 2× ratio kept; unverified).
        configuration.largeStep = field == .radius ? SliderKeySteps.sharpenRadiusLargeStepTenths : SliderKeySteps.large(field.keyboardStep)
        return configuration
    }

    /// One Noise Reduction row (S13): 0…100, Lightroom's defaults 0 / 50 / 0 / 25 / 50 / 50, +/−
    /// ±5, Shift ±20 on the selected row (ADR-085; ADR-098), no Option view (document 28 lists none). The accessibility identifier is
    /// `develop.noise.<field>`.
    static func noiseReduction(_ field: NoiseReductionField) -> SliderRowConfiguration {
        var configuration = SliderRowConfiguration(
            controlID: field.controlID, label: field.label, minimum: NoiseReductionValues.range.lowerBound,
            maximum: NoiseReductionValues.range.upperBound, defaultValue: field.defaultValue, step: NoiseReductionValues.keyboardStep,
            fineStep: NoiseReductionValues.fineStep, unit: "",
            format: { NoiseReductionValues.displayText($0) }, parse: { NoiseReductionValues.parse($0) }
        )
        configuration.hasDiagnostic = false
        // ADR-085: + and − step by 5; Shift by 20 (ADR-098 results item 1: Lightroom's 4× on a 5-unit row; not
        // observed on Noise Reduction, unverified).
        configuration.largeStep = SliderKeySteps.large(NoiseReductionValues.keyboardStep)
        return configuration
    }

    /// The configuration of a Detail panel row; nil for a control of another panel.
    static func detail(_ control: DevelopControl) -> SliderRowConfiguration? {
        switch control {
        case .sharpen(let field): SliderRowConfiguration.sharpen(field)
        case .noiseReduction(let field): SliderRowConfiguration.noiseReduction(field)
        case .exposure, .tone, .whiteBalance, .detailBand, .dehaze, .presence, .mixer, .parametric, .grade, .vignette, .grain, .perspective, .lensScale,
             .lensManual, .defringe: nil
        }
    }
}

/// How the Detail panel's AppKit rows are made (S13). The visible label is Lightroom's short one
/// ("Amount", "Detail"); the accessibility label is the full name ("Sharpening Amount", "Color
/// Noise Reduction Detail"), because two rows are called "Detail".
@MainActor
enum DetailRows {
    static func make() -> [DevelopControl: SliderRowView] {
        var rows: [DevelopControl: SliderRowView] = [:]
        for control in DevelopControl.detailPanel {
            guard let configuration = SliderRowConfiguration.detail(control) else { continue }
            let row = SliderRowView(configuration: configuration)
            row.setAccessibilityLabel(control.label)
            switch control {
            case .sharpen(let field):
                row.enabledToolTip = DetailStatusText.sharpenToolTip(field)
            case .noiseReduction(let field):
                row.enabledToolTip = DetailStatusText.noiseReductionToolTip(field)
                // Luminance Detail, Color Detail and Color Smoothness have no method in this build:
                // visibly unavailable, with why (never a working-looking row that does nothing).
                if let reason = field.unavailableReason { row.setUnavailable(reason: reason) }
            case .exposure, .tone, .whiteBalance, .detailBand, .dehaze, .presence, .mixer, .parametric, .grade, .vignette, .grain, .perspective, .lensScale,
                 .lensManual, .defringe:
                break
            }
            rows[control] = row
        }
        return rows
    }
}

/// The Detail panel (S13; documents 02/33: after Color Grading, before Lens Corrections):
/// "Sharpening" with Amount, Radius, Detail and Masking, then "Noise Reduction" with Luminance,
/// Detail, Contrast, Color, Detail and Smoothness, as in Lightroom.
///
/// - Sharpening is ours, added on top of Apple's built-in RAW sharpening, which is absent at fit
///   scale (ADR-058 item 1): the note under the rows says so.
/// - Noise Reduction is the RAW decoder's own (never called AI or Denoise). Luminance Detail,
///   Color Detail and Color Smoothness are unavailable in this build; Luminance is unavailable
///   for a photo whose decoder is not 8 (ADR-060 item 2). An unavailable row shows "—" and its reason.
/// - At fit, a hint says to zoom to 100 % to judge either.
struct DetailPanel: View {
    let develop: DevelopController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: DetailStatusText.panelTitle)
                .accessibilityIdentifier("develop.detail.header")
            groupTitle(DetailStatusText.sharpeningTitle, identifier: "develop.detail.sharpening")
            ForEach(DevelopControl.sharpenRows, id: \.self) { row($0) }
            note(DetailStatusText.sharpeningNote, identifier: "develop.detail.sharpeningNote")
            Divider().padding(.horizontal, 12).padding(.vertical, 3)
            groupTitle(DetailStatusText.noiseReductionTitle, identifier: "develop.detail.noiseReduction")
            ForEach(DevelopControl.noiseReductionRows, id: \.self) { row($0) }
            note(develop.noiseReductionNoteText, identifier: "develop.detail.noiseNote")
            if develop.activeVariant != nil, !develop.zoomIsActualPixels {
                note(DetailStatusText.fitHint, identifier: "develop.detail.fitHint")
            }
        }
        .padding(.bottom, 6)
    }

    private func row(_ control: DevelopControl) -> some View {
        HostedAppKitView(view: develop.row(for: control))
            .frame(height: SliderRowView.rowHeight)
    }

    private func groupTitle(_ title: String, identifier: String) -> some View {
        Text(title)
            .font(Theme.secondaryFont.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .accessibilityIdentifier(identifier)
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(Theme.secondaryFont)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 3)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }
}
