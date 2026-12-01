import AppKit
import PhotoApplication
import PhotoDomain
import SwiftUI

/// The Color Grading panel (S12; documents 02/33; ADR-053 item 2: Hue / Saturation / Luminance
/// slider rows per range in Beta 1, wheels before R1).
///
/// - Four groups, Shadows, Midtones, Highlights and Global, each with a Hue (0…359°, wraps),
///   a Saturation (0…100) and a Luminance (−100…+100) row, then Balance (−100…+100) and
///   Blending (0…100, 50 for a photo that was never graded).
/// - Each group has a small swatch: the color of its hue number, filled more strongly as the
///   saturation rises and only outlined at saturation 0. The swatch names the hue; it is not a
///   control and not a wheel, and nothing in this panel looks like one.
/// - A group can be collapsed; its title line then reads its three values. Collapsing is panel
///   state: never an edit, never Saving….
/// - No Option view on any row (document 28 defines none for color grading).
/// - A hue, a Balance or a Blending is kept even while every Saturation and Luminance is 0; the
///   photo is unchanged then, and the note says so.
///
/// Accessibility: the header is `develop.grade.header` with the value
/// `shadows=<h>/<s>/<l> midtones=… highlights=… global=… balance=<b> blending=<b> tint=<on|off>`;
/// groups `develop.grade.group.<range>` (value `expanded` or `collapsed`); swatches
/// `develop.grade.swatch.<range>`; rows `develop.grade.<range>.<hue|sat|lum>`,
/// `develop.grade.balance`, `develop.grade.blending`; the note `develop.grade.note`.
struct ColorGradingPanel: View {
    let develop: DevelopController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ForEach(GradeRange.allCases, id: \.self) { range in
                group(range)
            }
            Divider().padding(.horizontal, 12).padding(.vertical, 3)
            ForEach([GradeField.balance, .blending], id: \.self) { field in
                HostedAppKitView(view: develop.row(for: .grade(field)))
                    .frame(height: SliderRowView.rowHeight)
                    .id(field.controlID)
            }
            if !develop.grade.isRecipeIdentity, develop.grade.isRenderIdentity {
                note("No tint is applied: every Saturation and Luminance is 0. The hues, Balance and Blending are kept.",
                     identifier: "develop.grade.note")
            }
            note("Color wheels arrive in a later build. These rows set the same values.", identifier: "develop.grade.wheelsNote")
        }
        .padding(.bottom, 6)
    }

    private var header: some View {
        HStack {
            Text("Color Grading")
                .font(Theme.sectionHeaderFont)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: LayoutMetrics.sectionHeaderHeight)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("develop.grade.header")
        .accessibilityValue(DevelopController.gradeSummary(develop.grade))
    }

    /// One range: its disclosure button, title, swatch and (when collapsed) values, then its rows.
    private func group(_ range: GradeRange) -> some View {
        let collapsed = develop.gradeCollapsed.contains(range)
        let values = develop.grade[range]
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    develop.toggleGradeGroup(range)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .frame(width: 10)
                        Text(range.label)
                            .font(Theme.secondaryFont.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(collapsed ? "Show the \(range.label) rows" : "Hide the \(range.label) rows (their values are kept)")
                .accessibilityIdentifier("develop.grade.group.\(range.rawValue)")
                .accessibilityLabel("\(range.label) color grading")
                .accessibilityValue(collapsed ? "collapsed" : "expanded")
                swatch(range, values: values)
                Spacer(minLength: 0)
                if collapsed {
                    Text(Self.collapsedText(values))
                        .font(Theme.secondaryFont.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .accessibilityIdentifier("develop.grade.summary.\(range.rawValue)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            if !collapsed {
                ForEach(GradeComponent.allCases, id: \.self) { component in
                    let field = GradeField.range(range, component)
                    HostedAppKitView(view: develop.row(for: .grade(field)))
                        .frame(height: SliderRowView.rowHeight)
                        .id(field.controlID)
                }
            }
        }
    }

    /// "220° · 20 · 0": hue, saturation and luminance of a collapsed group.
    static func collapsedText(_ values: GradeRangeValues) -> String {
        [GradeComponent.hue, .saturation, .luminance]
            .map { ColorGradeText.display(values[$0], of: .range(.shadows, $0)) }
            .joined(separator: " \u{00B7} ")
    }

    /// The hue's color: filled by the saturation, an outline alone at saturation 0. Not a control.
    private func swatch(_ range: GradeRange, values: GradeRangeValues) -> some View {
        let rgb = ColorGradeSwatch.sRGB(hue: values.hue)
        let color = Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue, opacity: 1)
        return Circle()
            .fill(color.opacity(ColorGradeSwatch.fill(saturation: values.saturation)))
            .overlay(Circle().strokeBorder(color, lineWidth: 1.5))
            .frame(width: 14, height: 14)
            .help("The color of the \(range.label) hue (\(values.hue)°). It shows the hue only; it is not a control.")
            .accessibilityElement()
            // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("develop.grade.swatch.\(range.rawValue)")
            .accessibilityLabel("\(range.label) tint color")
            .accessibilityValue(ColorGradeSwatch.description(hue: values.hue, saturation: values.saturation))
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

// MARK: - S12: the controller's side of the panel

/// Every color grading edit is a slider-row gesture, so it goes through the same durable path as
/// every other row (`DevelopController`'s gesture code: one checkpointed gesture, one revision,
/// one history step). What is here is display state only.
extension DevelopController {
    /// The color grading values shown.
    var grade: ColorGradeValues { values.colorGrade }

    /// The fourteen grading rows, made once by the controller's initializer (they join the S10
    /// color rows, so the gesture, key-routing and availability code handles them unchanged).
    static func gradeRowEntries() -> [(DevelopControl, SliderRowView)] {
        DevelopControl.gradeRows.map { control in (control, SliderRowView(configuration: .grade(control))) }
    }

    /// `{shadows: [h, s, l], midtones: […], highlights: […], global: […], balance, blending}` for the ledgers.
    static func gradeLedgerValue(_ grade: ColorGradeValues) -> JSONValue {
        var object: [String: Any] = ["balance": grade.balance, "blending": grade.blending]
        for range in GradeRange.allCases {
            object[range.rawValue] = [grade[range].hue, grade[range].saturation, grade[range].luminance]
        }
        return JSONValue(object)
    }

    /// `shadows=220/20/0 midtones=0/0/0 highlights=40/25/0 global=0/0/0 balance=20 blending=50 tint=on`.
    static func gradeSummary(_ grade: ColorGradeValues) -> String {
        let ranges = GradeRange.allCases.map { range in
            "\(range.rawValue)=\(grade[range].hue)/\(grade[range].saturation)/\(grade[range].luminance)"
        }
        return (ranges + ["balance=\(grade.balance)", "blending=\(grade.blending)", "tint=\(grade.isRenderIdentity ? "off" : "on")"])
            .joined(separator: " ")
    }

    /// Collapses or expands one range group. A live gesture ends with commit first (its row may
    /// leave the panel). Never an edit.
    func toggleGradeGroup(_ range: GradeRange) {
        endInteractionWithCommit()
        if gradeCollapsed.contains(range) {
            gradeCollapsed.remove(range)
        } else {
            gradeCollapsed.insert(range)
        }
        ledger?.record("gradeGroup", ["range": range.rawValue, "collapsed": gradeCollapsed.contains(range)])
    }

    /// `⌘4`: opens every collapsed group, then scrolls the adjustment stack so that the panel is
    /// in view (once the rows are back in the view, on the next turn of the main loop).
    func focusColorGradingPanel(source: String) {
        if !gradeCollapsed.isEmpty { gradeCollapsed = [] }
        ledger?.record("panelFocus", ["panel": DevelopPanel.colorGrading.rawValue, "source": source])
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let rows = DevelopControl.gradeRows.map { self.row(for: $0) }.filter { $0.superview != nil }
                if let last = rows.last { last.scrollToVisible(last.bounds) }
                if let first = rows.first {
                    first.scrollToVisible(first.bounds.insetBy(dx: 0, dy: -(LayoutMetrics.sectionHeaderHeight + 2 * SliderRowView.rowHeight)))
                }
            }
        }
    }
}

extension SliderRowConfiguration {
    /// One S12 row (Lightroom's numbers): a hue 0…359 shown as "215°" (arrow keys wrap), a
    /// saturation 0…100, a luminance −100…+100, the Balance −100…+100 or the Blending 0…100
    /// (default 50). Arrows ±5, Shift+arrow ±1. No Option view (document 28 defines none). The
    /// visible label is short ("Hue"); the full name ("Shadows Hue") is the accessibility label
    /// and the Reset item. The accessibility identifier is `develop.grade.shadows.hue`.
    static func grade(_ control: DevelopControl) -> SliderRowConfiguration {
        guard case .grade(let field) = control else { return .color(control) }
        var configuration = SliderRowConfiguration(
            controlID: field.controlID, label: field.rowLabel, minimum: field.minimum, maximum: field.maximum,
            defaultValue: field.defaultValue, step: ColorGradeValues.keyboardStep, fineStep: ColorGradeValues.fineStep, unit: "",
            format: { ColorGradeText.display($0, of: field) }, parse: { ColorGradeText.parse($0, of: field) }
        )
        configuration.hasDiagnostic = false
        configuration.fullLabel = field.label
        configuration.wraps = field.wraps
        // ADR-085: + and − step by 5 (5° on a hue, which wraps) on the selected row; Shift by 20 (20° on a hue;
        // ADR-098 results item 1: Lightroom's 4× on a 5-unit row; not observed on Color Grading, unverified).
        configuration.largeStep = SliderKeySteps.large(ColorGradeValues.keyboardStep)
        return configuration
    }

    static func gradeToolTip(_ control: DevelopControl) -> String {
        if case .grade(let field) = control, field.wraps {
            return "Drag, or click the row and press + or − (steps of 5°; Shift for 20°; the hue wraps from 359° to 0°). Double-click the label or thumb to reset."
        }
        return colorToolTip
    }
}
