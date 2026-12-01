import PhotoDomain
import SwiftUI

/// Export ▸ Naming (S21d; filename template v2, S21 brief 5.3; ADR-052 item 4): a template menu
/// with Lightroom's stock names, the template text (tokens in braces, `{{ }}` for literal
/// braces), Custom Text and the start number when the template uses them, and an example. A
/// template the strict parser refuses shows why and blocks Queue Export; the last valid template
/// is never silently used. If the name exists: create a unique name (`-2`), never overwrite.
struct ExportNamingSection: View {
    @Bindable var export: ExportController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Naming")
            VStack(alignment: .leading, spacing: 6) {
                Menu(builtInTitle) {
                    ForEach(Array(FilenameTemplate.builtIns.enumerated()), id: \.offset) { _, entry in
                        Button(entry.name) { export.chooseBuiltInTemplate(entry.template) }
                    }
                }
                .accessibilityIdentifier("export.naming.template")
                .accessibilityValue(builtInTitle)
                TextField("Template", text: Binding(get: { export.templateText }, set: { export.setTemplateText($0) }))
                    .font(Theme.bodyFont.monospaced())
                    .disabled(export.presetLibrary == nil)
                    .help("Tokens: {originalStem} {originalNumber} {seq:3} {total} {date:YYYYMMDD} {time:HHmmss} {camera} {custom} {title} {preset} {width} {height} {variantSuffix}")
                    .accessibilityIdentifier("export.naming.templateText")
                    .accessibilityValue(export.templateText)
                if let problem = export.templateProblem {
                    Text(problem).font(Theme.secondaryFont).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("export.naming.problem")
                        .accessibilityValue(problem)
                }
                if export.naming.template.usesCustomText {
                    TextField("Custom Text", text: Binding(get: { export.naming.custom ?? "" }, set: { export.setCustomText($0) }))
                        .accessibilityIdentifier("export.naming.custom")
                }
                if export.naming.template.usesSequence {
                    HStack {
                        Text("Start number").font(Theme.secondaryFont)
                        TextField("1", text: Binding(get: { export.startText }, set: { export.setStartText($0) }))
                            .frame(width: 80)
                            .accessibilityIdentifier("export.naming.start")
                    }
                }
                Text("Example: \(export.namingExample)")
                    .font(Theme.secondaryFont).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .accessibilityIdentifier("export.naming.example")
                    .accessibilityValue(export.namingExample)
                Text("If the name exists: create a unique name (IMG_0042-2). Never overwrite.")
                    .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
    }

    /// The built-in name of the current template, or "Custom".
    private var builtInTitle: String {
        FilenameTemplate.builtIns.first { $0.template == export.naming.template }?.name ?? "Custom"
    }
}
