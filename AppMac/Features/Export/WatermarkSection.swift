import PhotoApplication
import PhotoDomain
import SwiftUI

/// Export ▸ Watermark (S21c; OP-WATERMARK-1; ADR-052 item 4): None or a saved watermark, Edit
/// Watermarks…, where the mark goes on the selected photo's output, and warnings over the draft.
///
/// What the section shows is what the export does:
/// - the placement line is computed by the export's own placement code at the photo's output size
///   (after Image Sizing);
/// - "very small", "scaled down to fit" and "empty text" are counted over the draft's photos
///   (warnings, never blocking);
/// - a chosen watermark that was deleted, or whose image is missing, blocks Queue Export with the
///   reason; there is no default watermark and nothing is bundled.
///
/// A watermark is drawn into exported files only: never in Develop, a preview cache or a recipe.
struct WatermarkSection: View {
    let export: ExportController
    @Bindable var watermarks: WatermarkSectionController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Watermark")
            VStack(alignment: .leading, spacing: 6) {
                Picker("Watermark", selection: Binding(get: { export.settings.watermark?.id ?? "" },
                                                       set: { watermarks.choose($0.isEmpty ? nil : $0) })) {
                    Text("None").tag("")
                    ForEach(watermarks.records) { record in
                        Text(record.name).tag(record.id)
                    }
                    if let chosen = export.settings.watermark, watermarks.chosenRecord == nil {
                        Text("Missing watermark").tag(chosen.id)
                    }
                }
                .accessibilityIdentifier("export.watermark.choice")

                Text(verbatim: summary)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("export.watermark.value")
                    .accessibilityValue(Text(verbatim: watermarks.accessibilityValue))

                HStack {
                    Button("Edit Watermarks…") { watermarks.openEditor() }
                        .accessibilityIdentifier("export.watermark.edit")
                    Spacer(minLength: 0)
                }

                if let reason = watermarks.queueBlockReason {
                    note(reason, identifier: "export.watermark.blocked", warning: true)
                }
                if let line = watermarks.placementLine {
                    Text(verbatim: line)
                        .font(Theme.secondaryFont.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("export.watermark.placement")
                        .accessibilityValue(Text(verbatim: watermarks.placementValue ?? line))
                }
                ForEach(Array(watermarks.warningLines.enumerated()), id: \.offset) { index, line in
                    note(line, identifier: "export.watermark.warning.\(index)", warning: true)
                }
                if !watermarks.unreadable.isEmpty {
                    note("\(watermarks.unreadable.count) watermark file\(watermarks.unreadable.count == 1 ? "" : "s") couldn't be read "
                         + "and \(watermarks.unreadable.count == 1 ? "is" : "are") left unchanged. Edit Watermarks… lists \(watermarks.unreadable.count == 1 ? "it" : "them").",
                         identifier: "export.watermark.unreadable", warning: true)
                }
                if export.settings.watermark == nil {
                    Text("No watermark. Watermarks are drawn into exported files only, never in Develop.")
                        .font(Theme.secondaryFont).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
        .onAppear { watermarks.reload() }
        .onChange(of: export.report) { watermarks.exportStateChanged() }
        .onChange(of: export.settings) { watermarks.exportStateChanged() }
        .onChange(of: export.selectedRow) { watermarks.exportStateChanged() }
        .sheet(isPresented: Binding(get: { watermarks.editor != nil }, set: { if !$0 { watermarks.closeEditor() } })) {
            WatermarkEditorSheet(watermarks: watermarks)
        }
    }

    private var summary: String {
        guard let chosen = export.settings.watermark else { return "None" }
        return (watermarks.chosenRecord?.name ?? "Missing watermark") + ": " + chosen.spec.summary
            + " · opacity \(chosen.spec.opacity) %" + (chosen.spec.rotation == 0 ? "" : " · rotated \(chosen.spec.rotation)°")
    }

    private func note(_ text: String, identifier: String, warning: Bool) -> some View {
        Label(text, systemImage: warning ? "exclamationmark.triangle" : "info.circle")
            .font(Theme.secondaryFont)
            .foregroundStyle(warning ? Color.orange : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }
}
