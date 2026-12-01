import PhotoApplication
import PhotoDomain
import SwiftUI

extension SliderRowConfiguration {
    /// One region row of the parametric curve (S11; Lightroom's numbers, −100…+100, default 0;
    /// arrows ±5, Shift+arrow ±1). No Option view (document 28 defines none for curve rows). The
    /// row shows the region ("Highlights"); its full name ("Curve Highlights") is the
    /// accessibility label and the Reset item, because the Basic panel has rows of the same short
    /// name. The accessibility identifier is `develop.curve.param.highlights`.
    static func parametric(_ field: ParametricField) -> SliderRowConfiguration {
        var configuration = SliderRowConfiguration(
            controlID: field.controlID, label: field.label, minimum: ParametricCurveValues.minimum, maximum: ParametricCurveValues.maximum,
            defaultValue: field.defaultValue, step: ParametricCurveValues.keyboardStep, fineStep: ParametricCurveValues.fineStep, unit: "",
            format: { BasicToneValues.displayText($0) }, parse: { BasicToneValues.parse($0) }
        )
        configuration.hasDiagnostic = false
        configuration.fullLabel = field.historyLabel
        // ADR-085: + and − step by 5 on the selected row; Shift by 20 (ADR-098 results item 1: Lightroom's 4× on a
        // 5-unit row; not observed on the region rows, unverified).
        configuration.largeStep = SliderKeySteps.large(ParametricCurveValues.keyboardStep)
        return configuration
    }
}

/// The Tone Curve panel (S11; documents 02/33; S10–S15 brief section 7).
///
/// - **Point curve**: the channel popup (RGB, Red, Green, Blue), the target button (the Targeted
///   Adjustment Tool in the tone curve mode, `⌥⇧⌘T`: it moves points of the RGB curve whatever
///   channel the popup shows), Reset (the shown channel's curve back to the diagonal, one history
///   step) and the curve editor with its Input and Output fields.
/// - **Region**: the three split handles under the plot and the four rows Highlights, Lights,
///   Darks and Shadows of the parametric curve. It is applied before the RGB curve; with a region
///   value set, the editor draws the combined curve dashed.
/// - No curve presets are offered: none is bundled (ADR-018), and curves from imported presets
///   arrive with preset import (S22).
/// - No Option view on any control (document 28 defines none).
///
/// Accessibility: the header is `develop.curve.header` with the value
/// `channel=<master|red|green|blue> tat=<on|off> points=<n>`; the popup `develop.curve.channel`;
/// the target button `develop.curve.target`; Reset `develop.curve.reset`; the editor
/// `develop.curve.editor` with its points `develop.curve.point.<i>` and fields
/// `develop.curve.input` / `develop.curve.output`; the splits `develop.curve.split.<shadow|midtone|highlight>`;
/// the rows `develop.curve.param.<region>`; the note `develop.curve.note`.
struct ToneCurvePanel: View {
    let develop: DevelopController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            controls
            HostedAppKitView(view: develop.curveEditor)
                .frame(height: CurveEditorView.preferredHeight)
                .id("curve.editor")
            HostedAppKitView(view: develop.curveSplitBar)
                .frame(height: CurveSplitBarView.barHeight)
                .id("curve.splits")
            Text("Region")
                .font(Theme.secondaryFont.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .accessibilityAddTraits(.isHeader)
            ForEach(ParametricField.regions, id: \.self) { field in
                HostedAppKitView(view: develop.row(for: .parametric(field)))
                    .frame(height: SliderRowView.rowHeight)
                    .id(field.controlID)
            }
            if !develop.curveNote.isEmpty {
                Text(develop.curveNote)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("develop.curve.note")
                    .accessibilityValue(develop.curveNote)
            }
        }
        .padding(.bottom, 6)
    }

    /// "Tone Curve", with the panel's state as its accessibility value.
    private var header: some View {
        HStack {
            Text("Tone Curve")
                .font(Theme.sectionHeaderFont)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: LayoutMetrics.sectionHeaderHeight)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("develop.curve.header")
        .accessibilityValue(
            "channel=\(develop.curveChannel.rawValue) tat=\(develop.targetedMode == .toneCurve ? "on" : "off") "
                + "points=\(develop.toneCurve[develop.curveChannel].count)"
        )
    }

    /// The channel popup, the target button and Reset.
    private var controls: some View {
        let channel = develop.curveChannel
        let targeting = develop.targetedMode == .toneCurve
        return HStack(spacing: 6) {
            Picker("Channel", selection: Binding(get: { develop.curveChannel }, set: { develop.setCurveChannel($0, source: "popup") })) {
                ForEach(CurveKind.allCases, id: \.self) { kind in
                    Text(kind.channelLabel).tag(kind)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .help("The curve shown: RGB (all three channels), or one channel's own curve applied after it")
            .accessibilityIdentifier("develop.curve.channel")
            .accessibilityLabel("Curve channel")
            .accessibilityValue(channel.channelLabel)
            Spacer(minLength: 0)
            Button {
                develop.toggleTargeted(.toneCurve, source: "button")
            } label: {
                Image(systemName: "scope")
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .tint(targeting ? Color.accentColor : nil)
            .disabled(develop.activeVariant == nil)
            .help("\(TargetedMode.toneCurve.label) (⌥⇧⌘T): drag up or down on the photo to raise or lower the RGB curve at the tone "
                + "under the pointer. Shift drags finely. Escape or ⌥⇧⌘N leaves the tool.")
            .accessibilityIdentifier("develop.curve.target")
            .accessibilityLabel(TargetedMode.toneCurve.label)
            .accessibilityValue(targeting ? "on" : "off")
            Button("Reset") { develop.resetCurve(channel, source: "button") }
                .controlSize(.small)
                .disabled(develop.toneCurve.isIdentity(channel) || develop.curveDisabledReason != nil)
                .help("Reset \(channel.historyLabel): back to the diagonal (one history step)")
                .accessibilityIdentifier("develop.curve.reset")
                .accessibilityLabel("Reset \(channel.historyLabel)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}
