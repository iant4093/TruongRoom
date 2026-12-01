import AppKit
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Edit Watermarks… (S21c; S21 brief section 4): the list of saved watermarks (and files that could
/// not be read, left unchanged), a Text / Image choice, the fields of OP-WATERMARK-1 v1, a live
/// preview drawn by the export's own code, and Save / Save As / Delete.
///
/// Options that do not apply are visibly unavailable with the reason: font, weight, color and
/// shadow belong to text marks; an image mark needs an image (PNG or JPEG, copied into the app);
/// a font family that is not installed cannot be saved. Defaults are ADR-052 item 4's:
/// "© {year} {copyright}", the system font, 3 % of the short edge, white at 60 %, bottom right,
/// 2 % inset; a logo at 15 %. Nothing is imported from Lightroom (its Watermarks folder is
/// empty, observed) and no watermark is bundled.
struct WatermarkEditorSheet: View {
    @Bindable var watermarks: WatermarkSectionController

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            list
                .frame(width: 210)
            Divider()
            if let draft = watermarks.editor {
                editor(draft)
            }
        }
        .frame(width: 900, height: 620)
        // As every sheet root: a containing element first, or SwiftUI gives every child the root's identifier and
        // XCUITest cannot find new.text, new.image, name or save (S21c campaign r1).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watermark.editor")
        .alert("Delete this watermark?", isPresented: Binding(get: { watermarks.pendingDelete != nil },
                                                             set: { if !$0 { watermarks.pendingDelete = nil } })) {
            Button("Delete", role: .destructive) { watermarks.confirmDelete() }
                .accessibilityIdentifier("watermark.delete.confirm")
            Button("Cancel", role: .cancel) { watermarks.pendingDelete = nil }
                .accessibilityIdentifier("watermark.delete.cancel")
        } message: {
            Text(verbatim: watermarks.deleteConsequence)
        }
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Watermarks")
            List(selection: Binding(get: { watermarks.editor?.recordID }, set: { id in if let id { watermarks.edit(id) } })) {
                ForEach(watermarks.records) { record in
                    Label(record.name, systemImage: record.spec.kind == .text ? "textformat" : "photo")
                        .tag(Optional(record.id))
                        .accessibilityIdentifier("watermark.editor.item.\(record.name)")
                }
                ForEach(watermarks.unreadable) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Couldn't be read", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(verbatim: entry.problem ?? "").font(Theme.secondaryFont).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("watermark.editor.unreadable")
                }
            }
            .listStyle(.sidebar)
            .accessibilityIdentifier("watermark.editor.list")
            HStack {
                Button("New Text") { watermarks.newText() }.accessibilityIdentifier("watermark.editor.new.text")
                Button("New Image…") { watermarks.newImage() }.accessibilityIdentifier("watermark.editor.new.image")
            }
            .padding(8)
            Button("Reveal in Finder") { watermarks.revealFolder() }
                .buttonStyle(.borderless)
                .padding(.horizontal, 8).padding(.bottom, 8)
                .accessibilityIdentifier("watermark.editor.reveal")
        }
    }

    // MARK: Editor

    private func editor(_ draft: WatermarkEditorDraft) -> some View {
        let spec = draft.spec
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if let image = watermarks.editorPreview {
                        PreviewImageView(image: image)
                            .frame(width: 380, height: 260)
                            .accessibilityElement()
                            // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                            .accessibilityAddTraits(.isImage)
                            .accessibilityIdentifier("watermark.editor.preview")
                            .accessibilityValue(Text(verbatim: "image=\(image.width)x\(image.height)"))
                    } else {
                        Rectangle().fill(Color.gray.opacity(0.2)).frame(width: 380, height: 260)
                            .accessibilityIdentifier("watermark.editor.preview")
                            .accessibilityValue("image=none")
                    }
                    Text("Preview, not the exported file: drawn by the export's own placement code on the selected photo's preview.")
                        .font(Theme.secondaryFont).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                        .frame(width: 380, alignment: .leading)
                }
                fields(draft, spec: spec)
            }
            if let problem = draft.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(Theme.secondaryFont).foregroundStyle(.orange)
                    .accessibilityIdentifier("watermark.editor.problem")
            }
            if let message = watermarks.editorMessage {
                Text(verbatim: message).font(Theme.secondaryFont).foregroundStyle(.secondary)
                    .accessibilityIdentifier("watermark.editor.message")
                    .accessibilityValue(Text(verbatim: message))
            }
            Spacer(minLength: 0)
            HStack {
                Button("Delete…") { watermarks.requestDelete() }
                    .disabled(draft.recordID == nil)
                    .accessibilityIdentifier("watermark.editor.delete")
                Spacer()
                Button("Save As…") { watermarks.saveAs() }.accessibilityIdentifier("watermark.editor.saveAs")
                Button("Save") { watermarks.save() }.accessibilityIdentifier("watermark.editor.save")
                Button("Done") { watermarks.closeEditor() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("watermark.editor.done")
            }
        }
        .padding(14)
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("watermark.editor.form")
                .accessibilityValue(Text(verbatim: watermarks.editorAccessibilityValue))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watermark.editor.form.group")
    }

    private func fields(_ draft: WatermarkEditorDraft, spec: WatermarkSpec) -> some View {
        Form {
            TextField("Name", text: Binding(get: { draft.name }, set: { watermarks.setName($0) }))
                .accessibilityIdentifier("watermark.editor.name")
            Picker("Type", selection: Binding(get: { spec.kind }, set: { watermarks.setKind($0) })) {
                ForEach(WatermarkKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("watermark.editor.kind")

            if spec.kind == .text {
                TextField("Text", text: Binding(get: { spec.text ?? "" }, set: { watermarks.setText($0) }))
                    .accessibilityIdentifier("watermark.editor.text")
                Text("Tokens: {year} is the capture year, {copyright} the photo's copyright notice.")
                    .font(Theme.secondaryFont).foregroundStyle(.tertiary)
                Picker("Font", selection: Binding(get: { spec.fontFamily ?? "" },
                                                  set: { value in watermarks.update { $0.with(fontFamily: .some(value.isEmpty ? nil : value)) } })) {
                    Text("System").tag("")
                    ForEach(watermarks.fontFamilies, id: \.self) { Text($0).tag($0) }
                }
                .accessibilityIdentifier("watermark.editor.font")
                Picker("Weight", selection: Binding(get: { spec.fontWeight }, set: { value in watermarks.update { $0.with(fontWeight: value) } })) {
                    ForEach(WatermarkFontWeight.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("watermark.editor.weight")
                Text(verbatim: watermarks.editorFaceName.map { "Face used: \($0)" } ?? "This font is not installed on this Mac")
                    .font(Theme.secondaryFont).foregroundStyle(watermarks.editorFaceName == nil ? Color.orange : Color.secondary)
                    .accessibilityIdentifier("watermark.editor.face")
                HStack {
                    TextField("Color", text: Binding(get: { draft.colorText }, set: { watermarks.setNumber(\.colorText, $0) }))
                        .frame(width: 90)
                        .accessibilityIdentifier("watermark.editor.color")
                    ColorPicker("", selection: Binding(get: { Color(nsColor: Self.nsColor(spec.color)) },
                                                       set: { watermarks.setColor(Self.watermarkColor($0)) }), supportsOpacity: false)
                        .labelsHidden()
                        .accessibilityIdentifier("watermark.editor.colorWell")
                }
                Toggle("Shadow", isOn: Binding(get: { spec.shadow }, set: { value in watermarks.update { $0.with(shadow: value) } }))
                    .accessibilityIdentifier("watermark.editor.shadow")
            } else {
                HStack {
                    Text(verbatim: spec.image.map { "\($0.width) × \($0.height) \($0.format == .png ? "PNG" : "JPEG")" } ?? "No image chosen")
                        .accessibilityIdentifier("watermark.editor.imageInfo")
                    Button("Choose Image…") { watermarks.chooseImage(forNew: false) }
                        .accessibilityIdentifier("watermark.editor.chooseImage")
                }
                Text("Font, color and shadow apply to text watermarks only.")
                    .font(Theme.secondaryFont).foregroundStyle(.tertiary)
                    .accessibilityIdentifier("watermark.editor.textOnlyNote")
            }

            numberField(spec.kind == .text ? "Size (% of short edge, text height)" : "Size (% of short edge, image long edge)",
                        text: draft.sizeText, identifier: "watermark.editor.size", field: \.sizeText)
            numberField("Opacity (%)", text: draft.opacityText, identifier: "watermark.editor.opacity", field: \.opacityText)
            anchorGrid(spec.anchor)
            numberField("Horizontal inset (%)", text: draft.insetXText, identifier: "watermark.editor.insetX", field: \.insetXText)
            numberField("Vertical inset (%)", text: draft.insetYText, identifier: "watermark.editor.insetY", field: \.insetYText)
            Picker("Rotation", selection: Binding(get: { spec.rotation }, set: { value in watermarks.update { $0.with(rotation: value) } })) {
                ForEach(WatermarkLimits.rotations, id: \.self) { Text(verbatim: "\($0)°").tag($0) }
            }
            .accessibilityIdentifier("watermark.editor.rotation")
        }
        .formStyle(.grouped)
        .frame(minWidth: 280)
    }

    private func numberField(_ title: String, text: String, identifier: String, field: WritableKeyPath<WatermarkEditorDraft, String>) -> some View {
        TextField(title, text: Binding(get: { text }, set: { watermarks.setNumber(field, $0) }))
            .multilineTextAlignment(.trailing)
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(title)
    }

    /// The nine anchors as a 3 × 3 grid of buttons (the chosen one is filled).
    private func anchorGrid(_ current: WatermarkAnchor) -> some View {
        let rows: [[WatermarkAnchor]] = [[.topLeft, .top, .topRight], [.left, .center, .right], [.bottomLeft, .bottom, .bottomRight]]
        return HStack(alignment: .top) {
            Text("Anchor")
            Spacer()
            Grid(horizontalSpacing: 2, verticalSpacing: 2) {
                ForEach(0..<3, id: \.self) { row in
                    GridRow {
                        ForEach(rows[row], id: \.self) { anchor in
                            Button {
                                watermarks.update { $0.with(anchor: anchor) }
                            } label: {
                                Image(systemName: anchor == current ? "square.fill" : "square")
                            }
                            .buttonStyle(.borderless)
                            .help(anchor.title)
                            .accessibilityLabel(anchor.title)
                            .accessibilityValue(anchor == current ? "selected" : "")
                            .accessibilityIdentifier("watermark.editor.anchor.\(anchor.rawValue)")
                        }
                    }
                }
            }
        }
    }

    static func nsColor(_ color: WatermarkColor) -> NSColor {
        NSColor(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255, blue: CGFloat(color.blue) / 255, alpha: 1)
    }

    /// A picked color as 8-bit sRGB (out-of-gamut values are clipped).
    static func watermarkColor(_ color: Color) -> WatermarkColor {
        let converted = NSColor(color).usingColorSpace(.sRGB) ?? .white
        func channel(_ value: CGFloat) -> Int { Int((min(1, max(0, value)) * 255).rounded()) }
        return WatermarkColor(red: channel(converted.redComponent), green: channel(converted.greenComponent), blue: channel(converted.blueComponent))
    }
}
