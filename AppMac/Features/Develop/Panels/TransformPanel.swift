import PhotoApplication
import PhotoDomain
import SwiftUI

extension SliderRowConfiguration {
    /// One Transform row (S16b; Lightroom's labels and ranges, FT-192…198): Vertical, Horizontal,
    /// Aspect −100…+100; Rotate −10.0…+10.0°; Scale 50…150; X/Y Offset −100.0…+100.0. Integer
    /// units are the stored units (tenths for Rotate and the offsets). Accessibility identifier
    /// `develop.transform.<field>`, value "+12", "+1.5°", "100". No Option diagnostic (document 28:
    /// no Transform map is defined, so none is offered).
    static func transform(_ field: PerspectiveField) -> SliderRowConfiguration {
        var configuration = SliderRowConfiguration(
            controlID: field.controlID, label: field.label, minimum: field.minimum, maximum: field.maximum, defaultValue: field.defaultValue,
            step: field.keyboardStep, fineStep: field.fineStep, unit: "",
            format: { field.displayText($0) }, parse: { field.parse($0) }
        )
        configuration.hasDiagnostic = false
        // ADR-085: + and − step by the row's step; Shift by `largeKeyboardStep` (ADR-098 results item 1: 4× on a
        // 5-unit row; Rotate 2.5°; not observed on Transform rows, unverified).
        configuration.largeStep = field.largeKeyboardStep
        return configuration
    }

    /// The tooltip of a Transform row.
    static func transformToolTip(_ field: PerspectiveField) -> String {
        let text: (Int) -> String = { field.displayText($0).replacingOccurrences(of: "+", with: "") }
        return "Drag, or click the row and press + or − (steps of \(text(field.keyboardStep)); Shift for "
            + "\(text(field.largeKeyboardStep))). Double-click the label or thumb to reset. "
            + "Candidate model: the result is not checked against Lightroom yet."
    }
}

/// The Transform panel (S16b; documents 02/33: after Lens Corrections in the right column).
///
/// - **Upright** (Auto, Guided, Level, Vertical, Full) is not in this build (DV-L07): one
///   visibly unavailable line with the reason, never buttons that do nothing.
/// - **Constrain Crop** is the crop's per-photo Constrain flag, shared with the crop tool's
///   Constrain to Image (ADR-067; FT-159), off by default as in Lightroom: off, a Transform change
///   keeps the crop and uncovered areas fill with white; turning it on is one "Constrain Crop"
///   step that refits the crop, and every later Transform change refits it too.
/// - The seven sliders are ordinary Develop rows: one history step per gesture (Saving…/Saved,
///   checkpoints, ⌘Z) through the durable command path, like Basic.
/// - **Reset Transform** puts every slider back in one step.
/// While the crop tool is open the rows and buttons wait (one gesture at a time).
struct TransformPanelView: View {
    let develop: DevelopController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Upright")
                    .font(Theme.secondaryFont.weight(.medium))
                    .foregroundStyle(.tertiary)
                Text("not available in this build")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .help("Automatic and guided Upright (Auto, Guided, Level, Vertical, Full) arrive in a later build. Use the sliders below.")
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("develop.transform.upright")
            .accessibilityLabel("Upright")
            .accessibilityValue("unavailable")
            Toggle("Constrain Crop", isOn: Binding(get: { develop.constrainCrop }, set: { develop.setConstrainCrop($0, source: "transformPanel") }))
                .toggleStyle(.checkbox)
                .font(Theme.secondaryFont)
                .padding(.horizontal, 12)
                .disabled(develop.transformBlockedReason != nil)
                .help(develop.transformBlockedReason
                    ?? "Off (the default): uncovered areas are filled with white. On: the crop shrinks to keep white fill out of the photo, now and after each Transform change. The same setting as the crop tool's Constrain to Image.")
                .accessibilityIdentifier("develop.transform.constrain")
                .accessibilityValue(develop.constrainCrop ? "on" : "off")
            ForEach(PerspectiveField.displayOrder, id: \.self) { field in
                HostedAppKitView(view: develop.row(for: .perspective(field)))
                    .frame(height: SliderRowView.rowHeight)
            }
            HStack(spacing: 8) {
                Button("Reset Transform") { develop.resetTransform(source: "button") }
                    .disabled(!develop.hasTransform || develop.transformBlockedReason != nil)
                    .help(develop.transformBlockedReason ?? "Put every Transform slider back to its default (one step)")
                    .accessibilityIdentifier("develop.transform.reset")
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.top, 2)
            Text(develop.transformNote.isEmpty
                ? "Manual perspective (candidate): slider directions and strength are not yet checked against Lightroom."
                : develop.transformNote)
                .font(Theme.secondaryFont)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .accessibilityIdentifier("develop.transform.note")
                .accessibilityValue(develop.transformNote)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.transform.panel")
    }
}
