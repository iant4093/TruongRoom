import PhotoApplication
import PhotoDomain
import SwiftUI

extension SliderRowConfiguration {
    /// One Basic tone row (S09; ADR-046 item 1: Lightroom's numbers, −100…+100, default 0;
    /// +/− ±5, Shift ±20 on the selected row (ADR-085; ADR-098: Lightroom's steps)). The accessibility identifier is `develop.tone.<field>` and
    /// the value reads "+24".
    static func tone(_ field: ToneField) -> SliderRowConfiguration {
        var configuration = SliderRowConfiguration(
            controlID: field.controlID, label: field.label, minimum: BasicToneValues.minimum, maximum: BasicToneValues.maximum,
            defaultValue: 0, step: BasicToneValues.keyboardStep, fineStep: BasicToneValues.fineStep, unit: "",
            format: { BasicToneValues.displayText($0) }, parse: { BasicToneValues.parse($0) }
        )
        configuration.hasDiagnostic = field.isAvailable && DevelopControl.tone(field).clippingDiagnostic != nil
        // ADR-085: + and − step by 5; Shift by 20 (ADR-098 results item 1: Lightroom Classic, observed on Contrast).
        configuration.largeStep = SliderKeySteps.large(BasicToneValues.keyboardStep)
        return configuration
    }

    /// The tooltip of an enabled tone row (what Option shows on it, if anything).
    static func toneToolTip(_ field: ToneField) -> String {
        let option: String
        switch DevelopControl.tone(field).clippingDiagnostic {
        case .highlight?: option = " Hold Option for highlight clipping."
        case .shadow?: option = " Hold Option for shadow clipping."
        case nil: option = ""
        }
        return "Drag, or click the row and press + or − (steps of 5; Shift for 20).\(option) Double-click the label or thumb to reset."
    }
}

/// The Basic panel's rows (S09; documents 02/33: familiar order): Exposure, Contrast, a
/// separator, Highlights, Shadows, Whites, Blacks, with the Auto button on the Tone header.
///
/// - S08: the white balance section (WhiteBalancePanel.swift: the "WB:" menu, the selector,
///   Auto, Temperature and Tint) sits above Tone, as in Lightroom.
/// - Highlights and Shadows are ordinary rows since S09b (ADR-063 item 3), with the Option
///   clipping maps document 28 gives them. The note below says what they are (one curve for
///   the whole photo) and claims nothing about any other application's rendering.
struct BasicPanelView: View {
    let develop: DevelopController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // S18b: the camera profile, at the top of the Basic panel where Lightroom Classic shows its
            // Profile row (recalled, unverified; on the keymap/reference pass list).
            ProfileRowView(develop: develop)
            Divider().padding(.horizontal, 12).padding(.vertical, 3)
            WhiteBalancePanelView(develop: develop)
            Divider().padding(.horizontal, 12).padding(.vertical, 3)
            toneHeader
            row(.exposure)
            row(.tone(.contrast))
            Divider().padding(.horizontal, 12).padding(.vertical, 3)
            row(.tone(.highlights))
            row(.tone(.shadows))
            row(.tone(.whites))
            row(.tone(.blacks))
            Text(DevelopStatusText.toneMethodNote)
                .font(Theme.secondaryFont)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .accessibilityIdentifier("develop.tone.methodNote")
            // S14: Presence (Texture, Clarity, Dehaze — approximate, ADR-130; Vibrance, Saturation), after Tone as in Lightroom.
            Divider().padding(.horizontal, 12).padding(.vertical, 3)
            PresenceSection(develop: develop)
            Text("White balance presets (Daylight, Cloudy…) and the other Basic controls arrive in later builds.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .accessibilityIdentifier("develop.basic.note")
        }
    }

    private func row(_ control: DevelopControl) -> some View {
        HostedAppKitView(view: develop.row(for: control))
            .frame(height: SliderRowView.rowHeight)
    }

    /// "Tone" with the Auto button (`⌘U`); a note line appears under it when Auto has something
    /// to say ("Auto Tone: no change").
    private var toneHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text("Tone")
                    .font(Theme.secondaryFont.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Auto") { develop.autoTone(source: "button") }
                    .controlSize(.small)
                    .disabled(develop.autoToneDisabledReason != nil)
                    .help(develop.autoToneDisabledReason
                        ?? "Auto Tone (⌘U): sets Exposure, Highlights, Shadows, Whites and Blacks from this photo. Contrast is set to 0.")
                    .accessibilityIdentifier("develop.tone.auto")
                    .accessibilityLabel("Auto Tone")
                    .accessibilityValue(develop.autoToneRunning ? "running" : (develop.autoToneDisabledReason == nil ? "ready" : "unavailable"))
            }
            if !develop.toneNote.isEmpty {
                Text(develop.toneNote)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("develop.tone.note")
                    .accessibilityValue(develop.toneNote)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

/// The histogram (S09, D4-10; operator sheet section 4): 256 bins per channel of the presented
/// frame's final graph output in sRGB, drawn overlapped, with the two clipping triangles.
///
/// - The left triangle lights when any channel of any sample is ≤ 0 (shadow clipping), the
///   right one when any is ≥ 1 (highlight clipping); the lit color names the clipping channels
///   (white when all three clip). Clicking either toggles the persistent indicators (`J`).
/// - The label states the domain: "SDR output (sRGB)".
/// - Accessibility value (on the graph area, identifier `develop.histogram`):
///   `hist=<frame> samples=<n> clipHi=<RGB|none> clipLo=<…> indicators=<on|off>`;
///   `hist` is the first 8 characters of the request ID of the frame it was computed for (the
///   canvas value's `frame=`).
struct HistogramView: View {
    let develop: DevelopController

    var body: some View {
        let data = develop.histogram
        ZStack(alignment: .top) {
            // The graph area is ONE accessibility leaf that carries the histogram's identifier, label and
            // value. (B1-A real use: on the enclosing container — an accessibility group — the value was
            // not readable: XCUITest found "develop.histogram" as a Group with an empty value, so nothing
            // could read `hist=… indicators=…`. A leaf with the static-text trait exposes it, like the
            // save state's text does.)
            ZStack(alignment: .top) {
                Theme.histogramBackground
                if let data {
                    Canvas { context, size in
                        Self.draw(data, in: &context, size: size)
                    }
                    .padding(.top, 14)
                } else {
                    Text(develop.activeVariant == nil ? DevelopStatusText.histogramPending : "Histogram: waiting for the rendered photo")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier("develop.histogram")
            .accessibilityLabel("Histogram, \(DevelopStatusText.histogramDomain)")
            .accessibilityValue(Self.accessibilityValue(data, frame: develop.histogramFrame, indicators: develop.clipIndicatorsOn))
            HStack(alignment: .top, spacing: 0) {
                triangle(lit: data?.hasShadowClipping == true, color: Self.triangleColor(data?.shadowClipped), shadow: true)
                Spacer(minLength: 0)
                Text(DevelopStatusText.histogramDomain)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
                    .accessibilityIdentifier("develop.histogram.domain")
                Spacer(minLength: 0)
                triangle(lit: data?.hasHighlightClipping == true, color: Self.triangleColor(data?.highlightClipped), shadow: false)
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)
        }
        .frame(height: LayoutMetrics.histogramHeight)
        .accessibilityElement(children: .contain)
    }

    static func accessibilityValue(_ data: HistogramData?, frame: String, indicators: Bool) -> String {
        guard let data else { return "hist=none indicators=\(indicators ? "on" : "off")" }
        return [
            "hist=\(frame)", "samples=\(data.sampleCount)", "clipHi=\(HistogramData.channelNames(data.highlightClipped))",
            "clipLo=\(HistogramData.channelNames(data.shadowClipped))", "indicators=\(indicators ? "on" : "off")",
        ].joined(separator: " ")
    }

    /// The lit triangle's color: the clipping channels mixed (R+G yellow, all three white).
    static func triangleColor(_ counts: [Int]?) -> Color {
        guard let counts, counts.count == 3 else { return .white }
        return Color(.sRGB, red: counts[0] > 0 ? 1 : 0, green: counts[1] > 0 ? 1 : 0, blue: counts[2] > 0 ? 1 : 0, opacity: 1)
    }

    private func triangle(lit: Bool, color: Color, shadow: Bool) -> some View {
        Button {
            develop.toggleClipIndicators(source: shadow ? "shadowTriangle" : "highlightTriangle")
        } label: {
            ClipTriangle(pointsLeft: shadow)
                .fill(lit ? color : Color.gray.opacity(0.35))
                .overlay(ClipTriangle(pointsLeft: shadow).stroke(develop.clipIndicatorsOn ? Color.white : Color.clear, lineWidth: 1))
                .frame(width: 12, height: 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help((shadow ? "Shadow clipping" : "Highlight clipping") + (lit ? " present" : ": none")
            + ". Click (or press J) to show clipped areas on the photo: red for highlights, blue for shadows.")
        .accessibilityIdentifier(shadow ? "develop.histogram.shadowClip" : "develop.histogram.highlightClip")
        .accessibilityLabel(shadow ? "Shadow clipping indicator" : "Highlight clipping indicator")
        .accessibilityValue(lit ? "lit" : "off")
    }

    /// Three overlapped channel areas (additive, like Lightroom), scaled to the tallest interior
    /// bin; the end bins (0 and 255) are excluded from the scale so a clipped spike does not
    /// flatten the rest.
    static func draw(_ data: HistogramData, in context: inout GraphicsContext, size: CGSize) {
        let channels: [([Int], Color)] = [
            (data.red, Color(.sRGB, red: 1, green: 0.15, blue: 0.15, opacity: 0.75)),
            (data.green, Color(.sRGB, red: 0.15, green: 1, blue: 0.15, opacity: 0.75)),
            (data.blue, Color(.sRGB, red: 0.25, green: 0.4, blue: 1, opacity: 0.75)),
        ]
        var peak = 1
        for (bins, _) in channels where bins.count == HistogramData.binCount {
            peak = max(peak, bins[1..<(HistogramData.binCount - 1)].max() ?? 1)
        }
        context.blendMode = .plusLighter
        for (bins, color) in channels where bins.count == HistogramData.binCount {
            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height))
            for (index, count) in bins.enumerated() {
                let x = size.width * CGFloat(index) / CGFloat(HistogramData.binCount - 1)
                let height = min(1, CGFloat(count) / CGFloat(peak)) * size.height
                path.addLine(to: CGPoint(x: x, y: size.height - height))
            }
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()
            context.fill(path, with: .color(color))
        }
    }
}

/// A small corner triangle (pointing to the histogram's left or right end).
struct ClipTriangle: Shape {
    let pointsLeft: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if pointsLeft {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        } else {
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
        path.closeSubpath()
        return path
    }
}
