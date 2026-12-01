import AppKit
import PhotoApplication
import PhotoDomain
import SwiftUI

extension SliderRowConfiguration {
    /// One Presence row of OP-DETAIL-BAND-1 (S14; ADR-046 item 1: Lightroom's numbers −100…+100,
    /// default 0; +/− ±5, Shift ±20 on the selected row (ADR-085; ADR-098); brief section 7). No Option view (document 28 lists none
    /// for Texture or Clarity). The accessibility identifier is `develop.detail.<field>` and the
    /// value reads "+11".
    static func detailBand(_ field: DetailBandField) -> SliderRowConfiguration {
        var configuration = SliderRowConfiguration(
            controlID: field.controlID, label: field.label, minimum: DetailBandValues.range.lowerBound,
            maximum: DetailBandValues.range.upperBound, defaultValue: 0, step: DetailBandValues.keyboardStep,
            fineStep: DetailBandValues.fineStep, unit: "",
            format: { DetailBandValues.displayText($0) }, parse: { DetailBandValues.parse($0) }
        )
        configuration.hasDiagnostic = false
        // ADR-085: + and − step by 5; Shift by 20 (ADR-098 results item 1: Lightroom Classic; Clarity's plain 5
        // observed, its Shift step follows Contrast's 20).
        configuration.largeStep = SliderKeySteps.large(DetailBandValues.keyboardStep)
        return configuration
    }

    /// The Dehaze row (`develop.detail.dehaze`; ADR-130): Lightroom's numbers −100…+100, default 0, the
    /// same steps as Texture and Clarity; no Option view (document 28 lists none). Labelled "approximate —
    /// not matching Lightroom" by the note under it (``PresenceSection``).
    static var dehaze: SliderRowConfiguration {
        var configuration = SliderRowConfiguration(
            controlID: DehazeStatus.controlID, label: DehazeStatus.label, minimum: DehazeValues.range.lowerBound,
            maximum: DehazeValues.range.upperBound, defaultValue: 0, step: DehazeValues.keyboardStep,
            fineStep: DehazeValues.fineStep, unit: "", format: { DetailBandValues.displayText($0) }, parse: { DetailBandValues.parse($0) }
        )
        configuration.hasDiagnostic = false
        configuration.largeStep = SliderKeySteps.large(DehazeValues.keyboardStep)
        return configuration
    }
}

/// How the Presence rows are made (S14).
@MainActor
enum PresenceRows {
    static func make() -> [DevelopControl: SliderRowView] {
        var rows: [DevelopControl: SliderRowView] = [:]
        for control in DevelopControl.detailBandRows {
            guard case .detailBand(let field) = control else { continue }
            let row = SliderRowView(configuration: .detailBand(field))
            row.setAccessibilityLabel(field.label)
            row.enabledToolTip = PresenceStatusText.toolTip(field)
            rows[control] = row
        }
        // ADR-130: Dehaze, an ordinary row (its delegate is set with the others); the approximation is
        // named in its tooltip, its accessibility help and the note under it.
        let dehaze = SliderRowView(configuration: .dehaze)
        dehaze.setAccessibilityLabel(DehazeStatus.label)
        dehaze.enabledAccessibilityHelp = PresenceStatusText.dehazeLabel
        dehaze.enabledToolTip = PresenceStatusText.dehazeToolTip
        rows[.dehaze] = dehaze
        return rows
    }
}

/// The Treatment row at the top of the Basic panel (document 33: "Basic (Treatment Color | B&W,
/// WB, Tone, Presence)"): Color or Black & White. `V` toggles it. One history step per change;
/// the mixer values of both treatments are kept.
///
/// Accessibility: the row is `develop.treatment` with the value `color` or `grayscale`; the
/// buttons are `develop.treatment.color` and `develop.treatment.grayscale` (value `selected`).
struct TreatmentRow: View {
    let develop: DevelopController

    var body: some View {
        HStack(spacing: 6) {
            Text("Treatment")
                .font(Theme.secondaryFont.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            ForEach(MixerMode.allCases, id: \.self) { mode in
                button(mode)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("develop.treatment")
                .accessibilityLabel("Treatment")
                .accessibilityValue(develop.treatment.rawValue)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.treatment.group")
        .accessibilityLabel("Treatment")
    }

    private func button(_ mode: MixerMode) -> some View {
        let selected = develop.treatment == mode
        return Button(mode.label) { develop.setTreatment(mode, source: "button") }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .tint(selected ? Color.accentColor : nil)
            .disabled(develop.treatmentDisabledReason != nil)
            .help(develop.treatmentDisabledReason
                ?? "Treatment (V): Color, or Black & White with its own mixer. One history step; the mixer values of both are kept.")
            .accessibilityIdentifier("develop.treatment.\(mode.rawValue)")
            .accessibilityLabel("Treatment \(mode.label)")
            .accessibilityValue(selected ? "selected" : "not selected")
    }
}

/// The Presence group of the Basic panel (documents 02/33: after Tone, as in Lightroom): Texture,
/// Clarity, Dehaze (S14) and Vibrance, Saturation (S10), in Lightroom's order.
///
/// - Texture and Clarity are OP-DETAIL-BAND-1 v1, our own local operators after Apple's
///   rendering; no match with Lightroom is claimed (ADR-046.1), and their constants are not
///   frozen until E-DB has run.
/// - Dehaze (ADR-130) is card 5's approximation: the note directly under its row reads
///   "approximate — not matching Lightroom" (the panel's note style), and so do its tooltip and
///   accessibility help. It is never described as Lightroom-matched.
/// - At fit, while Texture or Clarity is not 0, a hint says the fit view is a reduced-resolution
///   preview (operator sheet 0.9: scaled radii).
struct PresenceSection: View {
    let develop: DevelopController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(PresenceStatusText.groupTitle)
                .font(Theme.secondaryFont.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .accessibilityIdentifier("develop.presence.header")
                .accessibilityAddTraits(.isHeader)
            ForEach(DevelopControl.detailBandRows, id: \.self) { control in
                HostedAppKitView(view: develop.row(for: control))
                    .frame(height: SliderRowView.rowHeight)
            }
            HostedAppKitView(view: develop.dehazeRow)
                .frame(height: SliderRowView.rowHeight)
            // ADR-130 item 1: the label, verbatim, under the row it qualifies.
            note(PresenceStatusText.dehazeLabel, identifier: "develop.detail.dehaze.note")
            // S10: Vibrance and Saturation.
            ForEach(PresenceField.displayOrder, id: \.self) { field in
                HostedAppKitView(view: develop.row(for: .presence(field)))
                    .frame(height: SliderRowView.rowHeight)
                    .id(field.controlID)
            }
            note(PresenceStatusText.note, identifier: "develop.presence.note")
            if develop.showsPresenceFitHint {
                note(PresenceStatusText.fitHint, identifier: "develop.presence.fitHint")
            }
        }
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
