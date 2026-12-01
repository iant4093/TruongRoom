import AppKit
import Metal
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

extension SliderRowConfiguration {
    /// The Temperature row (S08; ADR-046: 2000–50000 K, Lightroom's range; no pixel match
    /// claimed): the track is linear in mired, +/− on the selected row move ±2 mired (≈ ±50 K at 5000 K; ADR-085/ADR-098: Shift takes four steps, ≈ 200 K; the fine step below is the arrows-style row's), Shift
    /// ±0.4 mired (≈ ±10 K), at least 1 K. The value reads "5275" and its accessibility value
    /// "5275 kelvin". The default marker is the photo's As-Shot value (set per photo).
    static let temperature: SliderRowConfiguration = {
        var configuration = SliderRowConfiguration(
            controlID: WhiteBalanceField.temperature.controlID, label: WhiteBalanceField.temperature.label,
            minimum: WhiteBalanceSetting.temperatureRange.lowerBound, maximum: WhiteBalanceSetting.temperatureRange.upperBound,
            defaultValue: 5000, step: 50, fineStep: 10, unit: "kelvin",
            format: { WhiteBalanceSetting.temperatureText($0) }, parse: { WhiteBalanceSetting.parseTemperature($0) }
        )
        configuration.hasDiagnostic = false
        // ADR-085: + and − move 2 mired (about 50 K at 5000 K); Shift takes four such steps (8 mired, about
        // 200 K at 5000 K: Lightroom Classic's observed 50 / 200 K, ADR-098 results item 1). `largeStep / step` is the count.
        configuration.largeStep = SliderKeySteps.temperatureLargeStepCount * configuration.step
        configuration.mapping = SliderValueMapping(
            position: { WhiteBalanceScale.position(kelvin: $0) },
            value: { WhiteBalanceScale.kelvin(position: $0) },
            step: { value, direction, fine in WhiteBalanceScale.stepped(kelvin: value, direction: direction, fine: fine) }
        )
        // Blue (cooler) → yellow (warmer), as Lightroom (U-6; to be verified).
        configuration.trackColors = [SliderTrackColor(red: 0.20, green: 0.45, blue: 0.95), SliderTrackColor(red: 0.85, green: 0.85, blue: 0.85),
                                     SliderTrackColor(red: 0.95, green: 0.80, blue: 0.15)]
        return configuration
    }()

    /// The Tint row (S08): −150…+150, linear, +/− ±5, Shift ±20 on the selected row (ADR-085; ADR-098: Lightroom's steps; ADR-046 item 2). The value
    /// reads "+16"; + is magenta on the provider's scale (E-WB-API), as in Lightroom.
    static let tint: SliderRowConfiguration = {
        var configuration = SliderRowConfiguration(
            controlID: WhiteBalanceField.tint.controlID, label: WhiteBalanceField.tint.label,
            minimum: WhiteBalanceSetting.tintRange.lowerBound, maximum: WhiteBalanceSetting.tintRange.upperBound,
            defaultValue: 0, step: WhiteBalanceSetting.tintKeyboardStep, fineStep: WhiteBalanceSetting.tintFineStep, unit: "",
            format: { WhiteBalanceSetting.tintText($0) }, parse: { WhiteBalanceSetting.parseTint($0) }
        )
        configuration.hasDiagnostic = false
        // ADR-085: + and − step by 5; Shift by 20 (ADR-098 results item 1: Lightroom Classic, observed).
        configuration.largeStep = SliderKeySteps.large(WhiteBalanceSetting.tintKeyboardStep)
        // Green → magenta (U-6; to be verified).
        configuration.trackColors = [SliderTrackColor(red: 0.25, green: 0.75, blue: 0.30), SliderTrackColor(red: 0.85, green: 0.85, blue: 0.85),
                                     SliderTrackColor(red: 0.85, green: 0.30, blue: 0.80)]
        return configuration
    }()

    static func whiteBalance(_ field: WhiteBalanceField) -> SliderRowConfiguration {
        field == .temperature ? temperature : tint
    }

    /// The tooltip of an enabled white-balance row (no Option view: document 28 lists none).
    static func whiteBalanceToolTip(_ field: WhiteBalanceField) -> String {
        switch field {
        case .temperature:
            "Drag, or click the row and press + or − (about 50 K; Shift about 200 K). Kelvin on Apple's RAW scale. Double-click the label or thumb to return to As Shot."
        case .tint:
            "Drag, or click the row and press + or − (steps of 5; Shift for 20). + is magenta, − is green, on Apple's RAW scale. Double-click the label or thumb to return to As Shot."
        }
    }
}

/// UI-test-only switches of S08 (honored only under the UI-test guard, like `TRLatencyExperiment`):
/// - `-TRWhiteBalancePickerUnderTest YES`: the picker's phase-2 acceptance run may use the picker
///   while ``WhiteBalanceFeatures/pickerQualified`` is still false;
/// - `-TRProviderDragArm A|A2|A2d`: the E-WB-DRAG measurement selects the drag arm in the Release
///   app without a code change.
struct WhiteBalanceTestOptions: Sendable, Hashable {
    var pickerUnderTest = false
    var dragStrategy: ProviderDragStrategy?

    /// `defaults`: tests only; a launch reads its own arguments (never the persistent preferences, B1-A review item 9).
    static func fromLaunchArguments(uiTestSuite: String?, defaults: UserDefaults? = nil) -> WhiteBalanceTestOptions {
        guard uiTestSuite != nil else { return WhiteBalanceTestOptions() }
        let defaults = LaunchArguments.of(defaults)
        var options = WhiteBalanceTestOptions()
        options.pickerUnderTest = defaults.bool(forKey: "TRWhiteBalancePickerUnderTest")
        if let name = defaults.string(forKey: "TRProviderDragArm"), let arm = ProviderDragStrategy.Arm(rawValue: name) {
            options.dragStrategy = ProviderDragStrategy(arm: arm)
        }
        return options
    }
}

/// The white balance part of the Basic panel (S08; documents 02/33, familiar placement): "WB:"
/// with the mode menu (As Shot | Auto | Custom), the white balance selector (eyedropper, `W`) and
/// the Auto button, then the Temperature and Tint rows, and a note line.
///
/// - "Custom" is a state, not a command: it is checked after any manual change or pick, and its
///   item is disabled (it does nothing by itself).
/// - Auto white balance is visible and disabled with its reason until it passes E-AWB and the
///   user's review (ADR-046 item 4).
/// - The selector is enabled only when ``WhiteBalanceFeatures/pickerQualified`` (or the UI-test
///   acceptance run); otherwise disabled with its reason.
/// - On a file whose decoder has no kelvin white balance (rendered files) every control is
///   disabled, the rows show "—", and the note says why.
struct WhiteBalancePanelView: View {
    let develop: DevelopController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            row(.whiteBalance(.temperature))
            row(.whiteBalance(.tint))
            if let note = develop.whiteBalanceNoteText {
                Text(note)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 2)
                    .accessibilityIdentifier("develop.wb.note")
                    .accessibilityValue(note)
            }
        }
    }

    private func row(_ control: DevelopControl) -> some View {
        HostedAppKitView(view: develop.row(for: control))
            .frame(height: SliderRowView.rowHeight)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("WB:")
                .font(Theme.secondaryFont.weight(.medium))
                .foregroundStyle(.secondary)
            Menu {
                Button {
                    develop.selectWhiteBalanceMode(.asShot, source: "menu")
                } label: {
                    if develop.whiteBalancePopupMode == .asShot { Label("As Shot", systemImage: "checkmark") } else { Text("As Shot") }
                }
                .accessibilityIdentifier("develop.wb.mode.asShot")
                Button {
                    develop.autoWhiteBalance(source: "popup")
                } label: {
                    if develop.whiteBalancePopupMode == .auto { Label("Auto", systemImage: "checkmark") } else { Text("Auto") }
                }
                .disabled(develop.autoWhiteBalanceDisabledReason != nil)
                .help(develop.autoWhiteBalanceDisabledReason ?? "Auto white balance (⇧⌘U)")
                .accessibilityIdentifier("develop.wb.mode.auto")
                Button {} label: {
                    if develop.whiteBalancePopupMode == .custom { Label("Custom", systemImage: "checkmark") } else { Text("Custom") }
                }
                .disabled(true)
                .help("Custom is set by changing Temperature or Tint, or with the white balance selector")
                .accessibilityIdentifier("develop.wb.mode.custom")
            } label: {
                Text(develop.whiteBalancePopupMode.title)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(develop.whiteBalanceDisabledReason != nil)
            .help(develop.whiteBalanceDisabledReason ?? "White balance mode")
            .accessibilityIdentifier("develop.wb.mode")
            .accessibilityLabel("White balance")
            .accessibilityValue(develop.whiteBalancePopupMode.title)
            Spacer(minLength: 0)
            Button {
                develop.toggleWhiteBalancePicker(source: "button")
            } label: {
                Image(systemName: "eyedropper")
            }
            .buttonStyle(.borderless)
            .disabled(develop.whiteBalancePickerDisabledReason != nil && !develop.whiteBalancePickerActive)
            .help(develop.whiteBalancePickerDisabledReason
                ?? (develop.whiteBalancePickerActive ? "Click a neutral gray or white area of the photo; Escape or W to cancel"
                    : "White Balance Selector (W): click a neutral gray or white area of the photo"))
            .accessibilityIdentifier("develop.wb.picker")
            .accessibilityLabel("White Balance Selector")
            .accessibilityValue(develop.whiteBalancePickerActive ? "active" : (develop.whiteBalancePickerDisabledReason == nil ? "ready" : "unavailable"))
            Button("Auto") { develop.autoWhiteBalance(source: "button") }
                .controlSize(.small)
                .disabled(develop.autoWhiteBalanceDisabledReason != nil)
                .help(develop.autoWhiteBalanceDisabledReason ?? "Auto White Balance (⇧⌘U)")
                .accessibilityIdentifier("develop.wb.auto")
                .accessibilityLabel("Auto White Balance")
                .accessibilityValue(develop.autoWhiteBalanceDisabledReason == nil ? "ready" : "unavailable")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

/// The white balance selector's loupe (operator sheet 1.3, proposed: "an eyedropper cursor and a
/// 5×5-cell loupe"): 5×5 cells of the **displayed** pixels around the pointer, magnified next to
/// it, while the selector is active. It reads the presented frame's texture (5×5 pixels; no GPU
/// wait: the frame's command buffer completed before it was handed out) and draws CALayers;
/// display state only.
@MainActor
final class WhiteBalanceLoupe {
    static let cells = 5
    static let cellPoints: CGFloat = 9

    let layer = CALayer()
    private var cellLayers: [CALayer] = []

    init() {
        layer.isHidden = true
        layer.borderColor = NSColor.white.cgColor
        layer.borderWidth = 1
        layer.zPosition = 10
        layer.frame = CGRect(x: 0, y: 0, width: Self.cellPoints * CGFloat(Self.cells), height: Self.cellPoints * CGFloat(Self.cells))
        for index in 0..<(Self.cells * Self.cells) {
            let cell = CALayer()
            let column = index % Self.cells
            let row = index / Self.cells
            // Layer coordinates are bottom-up: row 0 (the top of the patch) is the highest cell.
            cell.frame = CGRect(x: CGFloat(column) * Self.cellPoints, y: CGFloat(Self.cells - 1 - row) * Self.cellPoints,
                                width: Self.cellPoints, height: Self.cellPoints)
            if row == Self.cells / 2, column == Self.cells / 2 {
                cell.borderColor = NSColor.black.cgColor
                cell.borderWidth = 1
            }
            layer.addSublayer(cell)
            cellLayers.append(cell)
        }
    }

    func hide() {
        layer.isHidden = true
    }

    /// Shows the loupe with the frame's pixels around `devicePixel` (frame texture coordinates,
    /// top-down), next to `viewPoint` (the canvas layer's coordinates), in `colorSpace`.
    func show(frame: PresentationFrame, devicePixel: (x: Int, y: Int), viewPoint: CGPoint, colorSpace: CGColorSpace) {
        let texture = frame.texture
        let half = Self.cells / 2
        let x0 = devicePixel.x - half
        let y0 = devicePixel.y - half
        guard x0 >= 0, y0 >= 0, x0 + Self.cells <= texture.width, y0 + Self.cells <= texture.height else { return hide() }
        var pixels = [Float16](repeating: 0, count: Self.cells * Self.cells * 4)
        pixels.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: Self.cells * 8, from: MTLRegionMake2D(x0, y0, Self.cells, Self.cells), mipmapLevel: 0)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, cell) in cellLayers.enumerated() {
            let components: [CGFloat] = [CGFloat(pixels[index * 4]), CGFloat(pixels[index * 4 + 1]), CGFloat(pixels[index * 4 + 2]), 1]
                .map { min(max($0, 0), 1) }
            cell.backgroundColor = CGColor(colorSpace: colorSpace, components: components)
        }
        layer.frame.origin = CGPoint(x: viewPoint.x + 16, y: viewPoint.y + 16)
        layer.isHidden = false
        CATransaction.commit()
    }
}
