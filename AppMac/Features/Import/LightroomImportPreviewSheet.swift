import PhotoApplication
import PhotoDomain
import SwiftUI

/// The Lightroom import preview sheet (S23a; WF-22; document 33: unsupported states are
/// explicit). Progress while the private copy is read, then the report: counts per family, the
/// root folders with their status, Locate… and a per-root choice, what is not imported, and
/// Save Report as CSV…. S23b: the custom-label mapping and Import (enabled with a writable
/// catalog open; otherwise the sheet says why).
struct LightroomImportPreviewSheet: View {
    @Bindable var controller: LightroomImportPreviewController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .padding(20)
        .frame(minWidth: 720, idealWidth: 760, minHeight: 520, idealHeight: 640)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Import from Lightroom: Preview")
                .font(.headline)
            Text(controller.catalogName)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("lrPreview.catalogName")
                .accessibilityValue(controller.catalogName)
            Text(LightroomImportText.previewNote)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("lrPreview.note")
        }
    }

    @ViewBuilder private var content: some View {
        switch controller.phase {
        case .idle:
            Spacer()
        case .running(let text):
            VStack(spacing: 12) {
                Spacer()
                ProgressView()
                Text(text)
                    .font(Theme.secondaryFont)
                    .accessibilityIdentifier("lrPreview.progress")
                    .accessibilityValue(text)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Text("This catalog was not read")
                    .font(Theme.sectionHeaderFont)
                Text(message)
                    .font(Theme.bodyFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("lrPreview.message")
                    .accessibilityValue(message)
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .ready:
            if let report = controller.report {
                LightroomPreviewReportView(controller: controller, report: report)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            // One value with the phase, for VoiceOver users and the real-use scenarios.
            Text(controller.statusText)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .accessibilityIdentifier("lrPreview.status")
                .accessibilityValue(controller.statusValue)
            if let saved = controller.savedReportName {
                Text("Report saved as “\(saved)”")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("lrPreview.savedReport")
                    .accessibilityValue(saved)
            }
            Spacer()
            if controller.phase == .ready {
                Button("Save Report as CSV…") { controller.saveReport() }
                    .accessibilityIdentifier("lrPreview.saveCSV")
                Button("Import") { controller.startImport() }
                    .disabled(!controller.canImport)
                    .help(controller.canImport ? "Import into the open catalog" : LightroomImportReportText.previewNeedsCatalog)
                    .accessibilityIdentifier("lrPreview.import")
            }
            Button(isRunning ? "Cancel" : "Close") { controller.close() }
                .keyboardShortcut(isRunning ? .cancelAction : .defaultAction)
                .accessibilityIdentifier("lrPreview.close")
        }
    }

    private var isRunning: Bool {
        if case .running = controller.phase { return true }
        return false
    }
}

/// The report: notes, counts per family, root folders, and what is not imported.
struct LightroomPreviewReportView: View {
    let controller: LightroomImportPreviewController
    let report: LightroomPreviewReport

    /// "Not imported" is shown last, under its own heading.
    private var countedFamilies: [LightroomPreviewFamily] {
        LightroomPreviewFamily.allCases.filter { $0 != .unsupported }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                notes
                ForEach(countedFamilies, id: \.self) { family in
                    familySection(family)
                    if family == .folders { rootsSection }
                    if family == .photos { labelSection }
                }
                notImported
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 8)
        }
        .accessibilityIdentifier("lrPreview.report")
        // Every count in one value (`key=count;…`): readable without scrolling.
        .overlay(alignment: .topTrailing) {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("lrPreview.summary")
                .accessibilityLabel("All counts")
                .accessibilityValue(controller.summaryValue)
        }
    }

    @ViewBuilder private var notes: some View {
        VStack(alignment: .leading, spacing: 6) {
            let format = report.version.databaseVersion ?? "unknown"
            Text("Catalog format \(format)" + (report.version.cameraRawVersion.map { " · Camera Raw \($0)" } ?? ""))
                .font(Theme.secondaryFont)
                .accessibilityIdentifier("lrPreview.format")
                .accessibilityValue(format)
            // S23b: the import exists; the note says what it brings, or why it is not offered.
            Text(controller.canImport ? LightroomImportReportText.previewImportNote : LightroomImportReportText.previewNeedsCatalog)
                .font(Theme.secondaryFont)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("lrPreview.importNote")
                .accessibilityValue(controller.canImport ? "available" : "needsCatalog")
            if report.openMode == .withWriteAheadLog {
                noteLine(LightroomImportText.unsavedChangesIncluded, identifier: "lrPreview.unsavedIncluded", warning: false)
            }
            if !report.sourceUnchanged {
                noteLine(LightroomImportText.sourceChanged, identifier: "lrPreview.sourceChanged", warning: true)
            }
            ForEach(report.skippedFamilies, id: \.self) { family in
                noteLine(LightroomImportText.familySkipped(family), identifier: "lrPreview.skipped.\(family.rawValue)", warning: true)
            }
            if let notice = controller.notice {
                noteLine(notice, identifier: "lrPreview.notice", warning: true)
            }
            // S23c: the import's two options (ADR-050.5 full history, off by default; ADR-054.2
            // Lightroom previews and Smart Previews for offline photos, on by default).
            if controller.canImport {
                Toggle(isOn: Binding(get: { controller.keepFullHistory }, set: { controller.keepFullHistory = $0 })) {
                    Text("Keep full Lightroom history (the settings of every step, read-only; names and dates are always kept)")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                .font(Theme.secondaryFont)
                .accessibilityIdentifier("lrPreview.option.fullHistory")
                .accessibilityValue(controller.keepFullHistory ? "on" : "off")
                Toggle(isOn: Binding(get: { controller.keepLightroomMedia }, set: { controller.keepLightroomMedia = $0 })) {
                    Text("For photos whose originals are not on this Mac, keep Lightroom’s preview as the thumbnail and its Smart Preview "
                         + "(about 1–2 MB each) to edit until the original is relinked")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                .font(Theme.secondaryFont)
                .accessibilityIdentifier("lrPreview.option.media")
                .accessibilityValue(controller.keepLightroomMedia ? "on" : "off")
            }
        }
    }

    private func noteLine(_ text: String, identifier: String, warning: Bool) -> some View {
        Text(text)
            .font(Theme.secondaryFont)
            .foregroundStyle(warning ? Color.orange : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }

    @ViewBuilder private func familySection(_ family: LightroomPreviewFamily) -> some View {
        let entries = report.entries(in: family)
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(LightroomImportText.familyTitle(family))
                    .font(Theme.sectionHeaderFont)
                    .accessibilityAddTraits(.isHeader)
                if family == .edits { classificationNote }
                if family == .masks {
                    Text(LightroomImportText.masksNote)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                countRows(entries)
            }
        }
    }

    private func countRows(_ entries: [LightroomPreviewEntry]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 3) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                GridRow {
                    Text("\(entry.count)")
                        .monospacedDigit()
                        .gridColumnAlignment(.trailing)
                        .accessibilityIdentifier("lrPreview.count." + entry.item.rawValue + (entry.name.map { "|\($0)" } ?? ""))
                        .accessibilityValue("\(entry.count)")
                    Text(LightroomImportText.label(entry.item, name: entry.name))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(Theme.secondaryFont)
    }

    @ViewBuilder private var classificationNote: some View {
        if let classification = report.classification {
            VStack(alignment: .leading, spacing: 2) {
                Text("Develop settings by compatibility (\(classification.classifierIdentity)). Settings are mapped by name; the look may differ from Lightroom’s.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(LightroomDevelopOutcome.allCases, id: \.self) { outcome in
                    Text("\(classification.outcomes[outcome] ?? 0)  \(LightroomImportText.outcome(outcome))")
                        .font(Theme.secondaryFont)
                        .monospacedDigit()
                        .accessibilityIdentifier("lrPreview.outcome.\(outcome.rawValue)")
                        .accessibilityValue("\(classification.outcomes[outcome] ?? 0)")
                }
            }
        } else {
            Text(LightroomImportText.classifierNotJoined)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("lrPreview.classifierNotEvaluated")
        }
    }

    @ViewBuilder private var rootsSection: some View {
        if !report.roots.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Photo folders")
                    .font(Theme.sectionHeaderFont)
                    .accessibilityAddTraits(.isHeader)
                Text("Folders that are not on this Mac can be located, imported as offline (relink later) or skipped. Import uses these choices.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(report.roots) { root in
                    rootRow(root)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("lrPreview.roots")
        }
    }

    private func rootRow(_ root: LightroomRootPreview) -> some View {
        let status = LightroomImportText.rootStatus(root)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(root.root.name.isEmpty ? "Unnamed folder" : root.root.name)
                    .font(Theme.bodyFont.weight(.medium))
                    .lineLimit(1)
                Text("\(root.root.photoCount) photos")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                if controller.locatingRoot == root.id {
                    ProgressView().controlSize(.small)
                }
                Button("Locate…") { controller.locate(rootID: root.id) }
                    .disabled(controller.locatingRoot != nil)
                    .accessibilityIdentifier("lrPreview.root.\(root.id).locate")
                Picker("Choice for \(root.root.name)", selection: Binding(
                    get: { root.decision },
                    set: { controller.setDecision($0, for: root.id) }
                )) {
                    // "Use this folder" is offered only once a folder is found or located.
                    ForEach(LightroomRootDecision.allCases.filter { $0 != .useFolder || root.status != .notFound }, id: \.self) { decision in
                        Text(LightroomImportText.decision(decision))
                            .tag(decision)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("lrPreview.root.\(root.id).decision")
                .accessibilityValue(root.decision.rawValue)
            }
            // The other machine's path appears here only (never in logs or the CSV report).
            Text(root.root.absolutePath)
                .font(Theme.secondaryFont)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(status)
                .font(Theme.secondaryFont)
                .foregroundStyle(root.status == .notFound ? Color.orange : Color.secondary)
                .accessibilityIdentifier("lrPreview.root.\(root.id).status")
                .accessibilityValue("\(root.status.rawValue) matched=\(root.matchedFiles ?? -1) checked=\(root.checkedFiles ?? -1) decision=\(root.decision.rawValue)")
        }
        .controlSize(.small)
        .padding(.vertical, 2)
    }

    /// S23b (ADR-050.1): each custom label text and the slot it becomes.
    @ViewBuilder private var labelSection: some View {
        let labels = controller.customLabels
        if !labels.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Custom color labels")
                    .font(Theme.sectionHeaderFont)
                    .accessibilityAddTraits(.isHeader)
                Text(LightroomImportReportText.labelMappingNote)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(labels.enumerated()), id: \.offset) { index, text in
                    HStack(spacing: 8) {
                        Text(text)
                            .font(Theme.bodyFont)
                            .lineLimit(1)
                        Spacer()
                        Picker("Label for \(text)", selection: Binding(
                            get: { controller.labelMapping[text] ?? ColorLabel.none },
                            set: { controller.setLabel($0, for: text) }
                        )) {
                            ForEach(ColorLabel.allCases, id: \.self) { label in
                                Text(label.displayName).tag(label)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityIdentifier("lrPreview.label.\(index)")
                        .accessibilityValue((controller.labelMapping[text] ?? ColorLabel.none).rawValue)
                    }
                    .controlSize(.small)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("lrPreview.labels")
        }
    }

    @ViewBuilder private var notImported: some View {
        let entries = report.entries(in: .unsupported)
        VStack(alignment: .leading, spacing: 4) {
            Text(LightroomImportText.familyTitle(.unsupported))
                .font(Theme.sectionHeaderFont)
                .accessibilityAddTraits(.isHeader)
            if entries.isEmpty {
                Text("Nothing in this catalog is left out.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("lrPreview.nothingLeftOut")
            } else {
                Text("These are in the Lightroom catalog and are not brought over.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                countRows(entries)
            }
        }
    }
}
