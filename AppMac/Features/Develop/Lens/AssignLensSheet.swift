import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Assign Lens… (S17 brief section 9 item 2): search every source (the bundled Lensfun database,
/// imported LCPs), "Show other mounts" on automatically when the file has no lens data, one row per
/// profile with its mount, source, components, calibrated ranges and calibration sensor; rows that
/// fail the crop gate are disabled with the reason. The shot values (focal prefilled from a prime's
/// calibration; the aperture from the profile's calibrated f-numbers or typed) are recorded as
/// `manual`. Apply to: this photo, the selected photos (each resolved for itself), or a new rule
/// for photos of this camera with no lens data.
@MainActor
@Observable
final class LensAssignSheetModel: Identifiable {
    let id = UUID()
    let shot: LensShotIdentity
    let cameraName: String
    var query = ""
    var includeOtherMounts = false
    private(set) var options: [LensAssignOption] = []
    private(set) var searching = false
    var selectedID: String?
    var focalText = ""
    var apertureText = ""
    var scope: LensAssignScope = .thisPhoto
    @ObservationIgnored private weak var panel: LensPanelModel?
    @ObservationIgnored private var serial = 0

    init(panel: LensPanelModel, shot: LensShotIdentity, cameraName: String) {
        self.panel = panel
        self.shot = shot
        self.cameraName = cameraName
        apertureText = shot.fNumber.map { LensAssignSheetModel.format($0) } ?? ""
        focalText = shot.focalLength.map { LensAssignSheetModel.format($0) } ?? ""
    }

    var selected: LensAssignOption? { options.first { $0.id == selectedID } }

    func search() {
        serial += 1
        let mine = serial
        searching = true
        let query = query, others = includeOtherMounts
        Task { [weak self] in
            guard let self, let panel = self.panel else { return }
            let found = await panel.assignOptions(search: query, includeOtherMounts: others)
            guard self.serial == mine else { return }
            self.options = found
            self.searching = false
        }
    }

    /// A row was chosen: a prime's calibrated focal length fills an empty focal field.
    func choose(_ option: LensAssignOption) {
        selectedID = option.id
        if focalText.isEmpty, let range = option.focalRange, range.lowerBound == range.upperBound {
            focalText = Self.format(range.lowerBound)
        }
    }

    var applyDisabledReason: String? {
        guard let selected else { return "Choose a lens profile" }
        if let reason = selected.disabledReason { return reason }
        if !focalText.isEmpty, Double(focalText).map({ LensValueLimits.focalRange.contains($0) }) != true { return "Type a focal length in mm" }
        if !apertureText.isEmpty, LensCommands.fNumber(from: apertureText) == nil { return "Type an f-number such as 1.2" }
        return nil
    }

    func apply() {
        guard applyDisabledReason == nil, let selected, let panel else { return NSSound.beep() }
        panel.assign(selected, focal: focalText.isEmpty ? nil : Double(focalText),
                     fNumber: apertureText.isEmpty ? nil : LensCommands.fNumber(from: apertureText), scope: scope)
        panel.assignSheet = nil
    }

    func cancel() { panel?.assignSheet = nil }

    static func format(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }
}

struct AssignLensSheet: View {
    @Bindable var model: LensAssignSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Assign Lens").font(.headline)
            HStack {
                TextField("Search lens profiles", text: $model.query)
                    .onSubmit { model.search() }
                    .accessibilityIdentifier("develop.lens.assign.search")
                Toggle("Show other mounts", isOn: Binding(get: { model.includeOtherMounts }, set: { model.includeOtherMounts = $0; model.search() }))
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("develop.lens.assign.otherMounts")
            }
            List(selection: Binding(get: { model.selectedID }, set: { id in
                if let option = model.options.first(where: { $0.id == id }) { model.choose(option) }
            })) {
                ForEach(Array(model.options.enumerated()), id: \.element.id) { index, option in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.candidate.model.isEmpty ? option.candidate.id : option.candidate.model)
                        Text(Self.detail(option)).font(.caption).foregroundStyle(.secondary)
                        if let reason = option.disabledReason { Text(reason).font(.caption).foregroundStyle(.orange) }
                    }
                    .tag(option.id)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("develop.lens.assign.row.\(index)")
                    .accessibilityValue(option.id)
                }
            }
            .frame(minHeight: 220)
            .overlay { if model.searching { ProgressView().controlSize(.small) } }
            HStack(spacing: 12) {
                LabeledContent("Focal (mm)") {
                    TextField("", text: $model.focalText).frame(width: 60).accessibilityIdentifier("develop.lens.assign.focal")
                }
                LabeledContent("Aperture f/") {
                    HStack(spacing: 4) {
                        TextField("", text: $model.apertureText).frame(width: 60).accessibilityIdentifier("develop.lens.assign.aperture")
                        if let apertures = model.selected?.apertures, !apertures.isEmpty {
                            Menu("Calibrated") {
                                ForEach(apertures, id: \.self) { value in
                                    Button("f/\(LensAssignSheetModel.format(value))") { model.apertureText = LensAssignSheetModel.format(value) }
                                }
                            }
                            .fixedSize()
                            .accessibilityIdentifier("develop.lens.assign.calibratedApertures")
                        }
                    }
                }
                Text("Focus: far").foregroundStyle(.secondary)
            }
            Picker("Apply to", selection: $model.scope) {
                Text("This photo").tag(LensAssignScope.thisPhoto)
                Text("Selected photos").tag(LensAssignScope.selected)
                Text("All photos from \(model.cameraName) with no lens data (create rule)").tag(LensAssignScope.createRule)
            }
            .pickerStyle(.radioGroup)
            .accessibilityIdentifier("develop.lens.assign.scope")
            Text("Labels: user-assigned · unqualified. Other-mount profiles are marked \"other mount\". The lens name is never written into exported files.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("develop.lens.assign.cancel")
                Button("Assign") { model.apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.applyDisabledReason != nil)
                    .help(model.applyDisabledReason ?? "Assign this profile")
                    .accessibilityIdentifier("develop.lens.assign.apply")
            }
        }
        .padding(16)
        .frame(width: 620)
        // As every sheet root: contain the children first, or SwiftUI gives every child the root's identifier (S21d
        // campaign scan; the watermark sheet's aaa9b243).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.lens.assign.sheet")
    }

    static func detail(_ option: LensAssignOption) -> String {
        let c = option.candidate.components
        let components = [c.distortion ? "D" : nil, c.chromaticAberration ? "T" : nil, c.vignetting ? "V" : nil].compactMap { $0 }.joined()
        let focal = option.focalRange.map { $0.lowerBound == $0.upperBound ? "\(LensAssignSheetModel.format($0.lowerBound)) mm"
            : "\(LensAssignSheetModel.format($0.lowerBound))–\(LensAssignSheetModel.format($0.upperBound)) mm" } ?? "focal not recorded"
        let apertures = option.apertures.isEmpty ? "" : " · f/\(LensAssignSheetModel.format(option.apertures.min() ?? 0))–\(LensAssignSheetModel.format(option.apertures.max() ?? 0))"
        return "\(option.calibrationText) · \(components.isEmpty ? "no data" : components) · \(focal)\(apertures)"
    }
}
