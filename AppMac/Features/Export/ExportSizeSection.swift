import PhotoApplication
import PhotoDomain
import SwiftUI

/// Export ▸ Image Sizing (S21b; S21 brief 3.2; ADR-052 item 4): Original size or one of six resize
/// modes, the values with their unit, Don't enlarge (on by default) and the resolution written
/// into the file (240 ppi by default).
///
/// What the section promises is what the export does:
///
/// - the size of the selected photo's output is shown as the preflight computed it
///   ("6960 × 4640 → 2048 × 1365"), with the same rule the renderer applies;
/// - a typed value that is not a valid size is explained, the last valid settings stay in force
///   and Queue Export is disabled until the fields are valid;
/// - a size that cannot be applied to a photo (enlarging over 4×, a side over 16,384 px; no
///   megapixel limit, ADR-115 D-3) blocks that photo with its reason; the size is never silently reduced;
/// - controls that do not apply are disabled with a reason: Don't enlarge at original size, the
///   unit for megapixels and percentages.
///
/// Resizing is a Lanczos resample in linear light after all edits (OP-RESIZE-1); it is
/// conventional image processing, never described as AI.
struct ExportSizeSection: View {
    let export: ExportController

    var body: some View {
        let resize = export.settings.resize
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Image Sizing")
            VStack(alignment: .leading, spacing: 6) {
                Picker("Resize", selection: Binding(get: { export.settings.resize.mode }, set: { export.setResizeMode($0) })) {
                    ForEach(ExportResizeMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .accessibilityIdentifier("export.resize.mode")

                if resize.mode != .none {
                    valueField(title: export.sizeFieldTitle(second: false), text: export.sizeFields.a, identifier: "export.resize.a") {
                        export.setResizeText(a: $0)
                    }
                    if resize.mode.hasSecondValue {
                        valueField(title: export.sizeFieldTitle(second: true), text: export.sizeFields.b, identifier: "export.resize.b") {
                            export.setResizeText(b: $0)
                        }
                    }
                    if resize.mode.hasUnit {
                        Picker("Unit", selection: Binding(get: { export.settings.resize.unit }, set: { export.setResizeUnit($0) })) {
                            ForEach(ExportResizeUnit.allCases, id: \.self) { unit in
                                Text(unit.title).tag(unit)
                            }
                        }
                        .disabled(export.sizeFields.problem != nil)
                        .accessibilityIdentifier("export.resize.unit")
                    } else {
                        Text(resize.mode == .megapixels ? "Unit: megapixels (1 MP = 1,000,000 pixels)" : "Unit: percent of the original size")
                            .font(Theme.secondaryFont).foregroundStyle(.secondary)
                            .accessibilityIdentifier("export.resize.unit.fixed")
                    }
                }

                Toggle("Don't enlarge", isOn: Binding(get: { export.settings.resize.dontEnlarge }, set: { export.setDontEnlarge($0) }))
                    .disabled(resize.mode == .none || export.sizeFields.problem != nil)
                    .accessibilityIdentifier("export.resize.dontEnlarge")
                if resize.mode == .none {
                    note("Original size: nothing is resized, so there is nothing to enlarge.", identifier: "export.resize.dontEnlarge.note",
                         warning: false)
                } else if !resize.dontEnlarge {
                    note("Smaller photos are enlarged, up to 4× and 16,384 pixels a side. Beyond that a photo is not exported.",
                         identifier: "export.resize.enlarge.note", warning: false)
                } else {
                    note("A photo smaller than this size keeps its own size.", identifier: "export.resize.dontEnlarge.note", warning: false)
                }

                valueField(title: "Resolution", text: export.sizeFields.ppi, identifier: "export.resize.ppi", suffix: "pixels per inch") {
                    export.setResolutionText($0)
                }
                Text("Resolution is saved in the file for printing. It changes pixels only with sizes in inches or centimetres.")
                    .font(Theme.secondaryFont).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)

                if let problem = export.sizeFields.problem {
                    note(problem + ". The last valid size stays in use until this is fixed.", identifier: "export.resize.problem", warning: true)
                }
                resultLine
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
    }

    /// The selected photo's output size, as the preflight computed it, and how many photos the
    /// size cannot be applied to.
    @ViewBuilder private var resultLine: some View {
        let row = export.selectedRow.flatMap(export.row) ?? export.report.rows.first
        let refused = export.report.rows.filter { candidate in
            if case .resizeRefused = candidate.status { return !candidate.removed }
            return false
        }
        if let row {
            if case .resizeRefused(let reason) = row.status {
                note("This photo: \(reason).", identifier: "export.resize.result", warning: true,
                     value: "source=\(row.orientedWidth)x\(row.orientedHeight) output=refused")
            } else {
                // Plain strings: an interpolated literal handed to SwiftUI directly would be a localized
                // key and group the digits ("6,960").
                // INT-1: the size settings apply to the cropped frame (Lightroom: the dimensions refer to
                // the cropped image); a crop, turn or perspective is shown as its own step.
                let cropped = row.frameWidth != row.orientedWidth || row.frameHeight != row.orientedHeight
                let start = cropped
                    ? "\(row.orientedWidth) × \(row.orientedHeight), cropped \(row.frameWidth) × \(row.frameHeight)"
                    : "\(row.orientedWidth) × \(row.orientedHeight)"
                let changed = row.outputWidth != row.frameWidth || row.outputHeight != row.frameHeight
                let line: String = changed
                    ? "This photo: \(start) → \(row.outputWidth) × \(row.outputHeight) px"
                    : "This photo: \(start) px (not resized)"
                let value: String = "source=\(row.orientedWidth)x\(row.orientedHeight) output=\(row.outputWidth)x\(row.outputHeight) "
                    + "frame=\(row.frameWidth)x\(row.frameHeight)"
                Text(verbatim: line)
                    .font(Theme.secondaryFont.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("export.resize.result")
                    .accessibilityValue(Text(verbatim: value))
            }
        }
        if !refused.isEmpty {
            note("\(refused.count) photo\(refused.count == 1 ? "" : "s") can't be exported at this size. Change the size or remove "
                 + "\(refused.count == 1 ? "it" : "them") from the draft.", identifier: "export.resize.refusedCount", warning: true)
        }
    }

    private func valueField(title: String, text: String, identifier: String, suffix: String? = nil,
                            onChange: @escaping (String) -> Void) -> some View {
        HStack(spacing: 6) {
            Text(title).font(Theme.bodyFont)
            Spacer(minLength: 4)
            TextField(title, text: Binding(get: { text }, set: { onChange($0) }))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 84)
                .accessibilityIdentifier(identifier)
                .accessibilityLabel(title)
            if let suffix {
                Text(suffix).font(Theme.secondaryFont).foregroundStyle(.secondary)
            }
        }
    }

    private func note(_ text: String, identifier: String, warning: Bool, value: String? = nil) -> some View {
        Label(text, systemImage: warning ? "exclamationmark.triangle" : "info.circle")
            .font(Theme.secondaryFont)
            .foregroundStyle(warning ? Color.orange : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(value ?? text)
    }
}
