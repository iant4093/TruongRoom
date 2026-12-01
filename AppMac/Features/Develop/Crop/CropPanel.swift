import PhotoApplication
import PhotoDomain
import SwiftUI

/// The tool strip under the histogram (documents 02/33: Crop · Heal · Mask) and, while the crop
/// tool is open, its fixed controls beside the canvas (S16 brief section 4). Nothing here moves
/// the canvas or the filmstrip.
///
/// Heal and Mask are later slices: they are shown unavailable with the reason, never as working
/// buttons.
struct DevelopToolStrip: View {
    let develop: DevelopController

    var body: some View {
        let crop = develop.cropTool
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    develop.toggleCropTool(source: "button")
                } label: {
                    Label("Crop", systemImage: "crop")
                }
                .buttonStyle(.bordered)
                .tint(crop.isActive ? Color.accentColor : nil)
                .disabled(!crop.isActive && develop.cropToolBlockedReason != nil)
                .help(develop.cropToolBlockedReason ?? "Crop and straighten (R). Return or R applies, Esc cancels.")
                .accessibilityIdentifier("develop.crop.tool")
                .accessibilityLabel("Crop tool")
                .accessibilityValue(crop.isActive ? "open" : (develop.cropToolBlockedReason == nil ? "closed" : "unavailable"))
                Button { } label: { Label("Heal", systemImage: "bandage") }
                    .buttonStyle(.bordered)
                    .disabled(true)
                    .help("Heal is not available in this build")
                    .accessibilityIdentifier("develop.heal.tool")
                    .accessibilityValue("unavailable")
                Button { } label: { Label("Mask", systemImage: "circle.dashed") }
                    .buttonStyle(.bordered)
                    .disabled(true)
                    .help("Masks are not available in this build")
                    .accessibilityIdentifier("develop.mask.tool")
                    .accessibilityValue("unavailable")
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .labelStyle(.titleOnly)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            if crop.isActive {
                CropPanelView(develop: develop)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.toolStrip")
    }
}

/// The crop controls: aspect menu and lock, the Angle row, the level tool, Constrain to Image,
/// Reset and Done.
struct CropPanelView: View {
    let develop: DevelopController
    @State private var showCustom = false
    @State private var customWidth = ""
    @State private var customHeight = ""

    var body: some View {
        let crop = develop.cropTool
        let current = crop.current ?? .identity
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Aspect")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                Menu(crop.aspectText) {
                    ForEach(CropAspectPreset.allCases, id: \.self) { preset in
                        Button(preset.label) { crop.setAspect(preset) }
                    }
                    Divider()
                    Button("Custom…") { showCustom = true }
                }
                .fixedSize()
                .accessibilityIdentifier("develop.crop.aspect")
                .accessibilityLabel("Crop aspect")
                .accessibilityValue(crop.aspectText)
                .popover(isPresented: $showCustom) { customAspect }
                Button {
                    crop.toggleLock()
                } label: {
                    Image(systemName: current.aspect.isLocked ? "lock.fill" : "lock.open")
                }
                .buttonStyle(.borderless)
                .help(current.aspect.isLocked ? "Aspect locked (A unlocks). X turns it by 90°." : "Aspect free (A locks it to the current shape; Shift-A uses the previous crop's aspect)")
                .accessibilityIdentifier("develop.crop.lock")
                .accessibilityLabel("Aspect lock")
                .accessibilityValue(current.aspect.isLocked ? "locked" : "unlocked")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            HStack(spacing: 4) {
                HostedAppKitView(view: crop.angleRow)
                    .frame(height: SliderRowView.rowHeight)
                Button {
                    crop.toggleStraightenTool()
                } label: {
                    Image(systemName: "level")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(crop.straightenArmed ? Color.accentColor : Color.secondary)
                .help("Straighten: drag a line along something that should be level or upright (or ⌘-drag on the photo)")
                .accessibilityIdentifier("develop.crop.straighten")
                .accessibilityLabel("Straighten tool")
                .accessibilityValue(crop.straightenArmed ? "armed" : "off")
                .padding(.trailing, 10)
            }
            Toggle("Constrain to Image", isOn: Binding(get: { current.constrain }, set: { crop.setConstrain($0) }))
                .toggleStyle(.checkbox)
                .font(Theme.secondaryFont)
                .padding(.horizontal, 12)
                .help("Keep the crop inside the photo (off by default, as in Lightroom; the same setting as Transform's Constrain Crop). Off: uncovered areas are filled with white.")
                .accessibilityIdentifier("develop.crop.constrain")
            HStack(spacing: 8) {
                Button("Reset Crop") { develop.resetCrop(source: "button") }
                    .disabled(current == current.frameReset)
                    .help("Reset the crop, the angle, the rotation and the flip (⌥⌘R)")
                    .accessibilityIdentifier("develop.crop.reset")
                Spacer(minLength: 0)
                Button("Cancel") { crop.cancel(source: "button") }
                    .help("Leave the crop as it was (Esc)")
                    .accessibilityIdentifier("develop.crop.cancel")
                // No key equivalent here: Return is routed by the key router only while no text field
                // is being edited, so typing an angle and pressing Return never closes the tool.
                Button("Done") { crop.commit(source: "button") }
                    .help("Apply the crop (Return or R)")
                    .accessibilityIdentifier("develop.crop.done")
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            Text(crop.note.isEmpty ? "O changes the guides. Drag outside the frame to turn the photo." : crop.note)
                .font(Theme.secondaryFont)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                .accessibilityIdentifier("develop.crop.note")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.crop.panel")
    }

    /// Custom…: two whole numbers (1…9999), reduced when stored.
    private var customAspect: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Custom aspect").font(Theme.secondaryFont.weight(.medium))
            HStack(spacing: 6) {
                TextField("Width", text: $customWidth)
                    .frame(width: 64)
                    .accessibilityIdentifier("develop.crop.custom.width")
                Text("×")
                TextField("Height", text: $customHeight)
                    .frame(width: 64)
                    .accessibilityIdentifier("develop.crop.custom.height")
            }
            HStack {
                Spacer(minLength: 0)
                Button("Cancel") { showCustom = false }
                Button("Use") {
                    if let width = Int(customWidth.trimmingCharacters(in: .whitespaces)),
                       let height = Int(customHeight.trimmingCharacters(in: .whitespaces)),
                       develop.cropTool.setCustomAspect(width: width, height: height) {
                        showCustom = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("develop.crop.custom.use")
            }
        }
        .padding(12)
        .frame(width: 220)
    }
}
