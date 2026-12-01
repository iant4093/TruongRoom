import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The Presets section of the Develop left panel (S22a; document 33: left navigation, presets,
/// snapshots, history). It lists only presets the user imported (ADR-018: the app ships none).
///
/// Every row states its compatibility in words ("Partially supported · no setting available in
/// this build", "Needs adaptive masks"), never by color alone. A row that cannot be applied
/// still opens its capability report.
struct PresetsPanelView: View {
    @Bindable var panel: PresetsPanelController
    /// The enclosing left-panel scroll view, so the keyboard row stays visible.
    var scrollProxy: ScrollViewProxy?
    /// The list has keyboard focus: ↑/↓ move between rows (each previews at once), Return
    /// applies, Esc ends the preview (Develop's key router), Tab or a click elsewhere leaves.
    @FocusState private var listFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            content
            importStatus
            noticeRow
            Divider()
        }
        .sheet(item: $panel.reportSheet) { sheet in
            PresetCapabilityReportSheet(sheet: sheet) { panel.reportSheet = nil }
        }
        .sheet(item: $panel.supportedOnlyPrompt) { prompt in
            PresetSupportedOnlySheet(prompt: prompt, apply: { panel.confirmSupportedOnly(prompt) }, cancel: { panel.supportedOnlyPrompt = nil })
        }
        .sheet(isPresented: importSheetShown) { importSheet }
        // S22c: New Preset…, Update with Current Settings… and Export… sheets.
        .background {
            if let dialogs = panel.dialogs { PresetDialogsHost(dialogs: dialogs) }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("Presets")
                .font(Theme.sectionHeaderFont)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            // S22c: New Preset… (also Develop ▸ New Preset… ⌘⇧N).
            if let dialogs = panel.dialogs {
                Button {
                    dialogs.newPreset()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(.borderless)
                .disabled(dialogs.newPresetBlockedReason != nil)
                .help(dialogs.newPresetBlockedReason ?? "New Preset from the open photo's settings (⌘⇧N)")
                .accessibilityIdentifier("presets.new")
                .accessibilityLabel("New Preset")
            }
            Button {
                panel.importWithPanel()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .disabled(panel.library.importBlockedReason != nil)
            .help(panel.library.importBlockedReason ?? "Import Lightroom-format .xmp develop presets or .zip preset packs")
            .accessibilityIdentifier("presets.import")
            .accessibilityLabel("Import Develop Presets")
        }
        .padding(.horizontal, 12)
        .frame(height: LayoutMetrics.sectionHeaderHeight)
    }

    @ViewBuilder
    private var content: some View {
        if let failure = panel.library.loadFailure {
            message(failure, identifier: "presets.loadFailure")
        } else if !panel.library.isLoaded {
            message("Loading presets…", identifier: "presets.loading")
        } else if panel.groups.isEmpty {
            message("No presets imported. Use + to import Lightroom-format .xmp presets or a .zip pack.", identifier: "presets.empty")
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(panel.groups.enumerated()), id: \.element.id) { index, group in
                    Text(group.name)
                        .font(Theme.secondaryFont.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        // A click on a group title gives the list keyboard focus without applying anything.
                        .onTapGesture { listFocused = true }
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("presets.groupHeader.\(index)")
                    ForEach(group.presets) { preset in
                        PresetRowView(panel: panel, preset: preset, inFavorites: group.isFavorites) { listFocused = true }
                            .id(PresetsPanelController.RowKey(presetID: preset.presetID, inFavorites: group.isFavorites))
                    }
                }
            }
            .padding(.bottom, 6)
            .focusable()
            .focused($listFocused)
            .onKeyPress(.downArrow) {
                panel.moveKeyboardRow(by: 1)
                return .handled
            }
            .onKeyPress(.upArrow) {
                panel.moveKeyboardRow(by: -1)
                return .handled
            }
            .onKeyPress(.return) {
                guard panel.keyboardRow != nil else { return .ignored }
                panel.activateKeyboardRow()
                return .handled
            }
            .onChange(of: listFocused) { _, focused in panel.listFocusChanged(focused) }
            .onChange(of: panel.keyboardRow) { _, row in
                if let row { scrollProxy?.scrollTo(row) }
            }
            // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
            // a static-text fact behind the group, under the group's identifier.
            .background {
                Color.clear
                    .accessibilityElement()
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityIdentifier("presets.list")
                    .accessibilityValue(
                        "presets=\(panel.library.snapshot.visible.count) sequence=\(panel.library.snapshot.sequence) focused=\(listFocused)" as String
                    )
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("presets.list.group")
        }
    }

    private func message(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(Theme.secondaryFont)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }

    @ViewBuilder
    private var importStatus: some View {
        switch panel.library.phase {
        case .preparing:
            status("Reading presets…")
        case .committing:
            status("Importing presets…")
        default:
            EmptyView()
        }
    }

    private func status(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text).font(Theme.secondaryFont)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("presets.importStatus")
        .accessibilityValue(text)
    }

    @ViewBuilder
    private var noticeRow: some View {
        if let notice = panel.notice {
            VStack(alignment: .leading, spacing: 4) {
                Text(notice)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("presets.notice")
                    .accessibilityValue(notice)
                HStack(spacing: 10) {
                    if let preset = panel.noticePreset {
                        Button("Show Report…") { panel.showReport(for: preset) }
                            .accessibilityIdentifier("presets.notice.report")
                    }
                    Button("Dismiss") { panel.dismissNotice() }
                        .accessibilityIdentifier("presets.notice.dismiss")
                }
                .buttonStyle(.link)
                .font(Theme.secondaryFont)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.12))
        }
    }

    // MARK: Import sheets

    private var importSheetShown: Binding<Bool> {
        Binding(
            get: {
                switch panel.library.phase {
                case .awaitingChoices, .finished, .failed: true
                case .idle, .preparing, .committing: false
                }
            },
            set: { shown in
                guard !shown else { return }
                switch panel.library.phase {
                case .awaitingChoices: Task { await panel.library.cancelImport() }
                case .finished, .failed: panel.library.dismissResult()
                default: break
                }
            }
        )
    }

    @ViewBuilder
    private var importSheet: some View {
        switch panel.library.phase {
        case .awaitingChoices(let plan):
            PresetDuplicateSheet(library: panel.library, plan: plan)
        case .finished(let report):
            PresetImportReportSheet(report: report, saveCSV: { panel.saveReportCSV(report) }, done: { panel.library.dismissResult() })
        case .failed(let text):
            PresetImportFailureSheet(text: text) { panel.library.dismissResult() }
        default:
            EmptyView()
        }
    }
}

/// One preset row: click applies (or explains), hover previews, the star marks a favorite, the
/// info button opens the capability report; Rename and Delete are in the context menu.
struct PresetRowView: View {
    let panel: PresetsPanelController
    let preset: PresetRecord
    let inFavorites: Bool
    /// Gives the list keyboard focus (a clicked row becomes the keyboard row).
    let focusList: () -> Void
    @FocusState private var focused: Bool

    private var identifier: String { (inFavorites ? "presets.favoriteRow." : "presets.row.") + preset.presetID.description }
    private var isKeyboardRow: Bool { panel.isKeyboardRow(preset, inFavorites: inFavorites) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Button {
                panel.setKeyboardRow(preset, inFavorites: inFavorites)
                focusList()
                panel.clicked(preset)
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(preset.name)
                        .font(Theme.secondaryFont)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(panel.statusText(of: preset))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .help(panel.statusText(of: preset))
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(preset.name + ", " + panel.statusText(of: preset))
            .accessibilityValue(panel.accessibilityValue(of: preset) + (isKeyboardRow ? " keyboard=row" : ""))
            if !inFavorites {
                Button {
                    panel.toggleFavorite(preset)
                } label: {
                    Image(systemName: preset.favorite ? "star.fill" : "star")
                }
                .buttonStyle(.borderless)
                .help(preset.favorite ? "Remove from Favorites" : "Add to Favorites")
                .accessibilityIdentifier("presets.favorite." + preset.presetID.description)
                .accessibilityLabel(preset.favorite ? "Remove \(preset.name) from Favorites" : "Add \(preset.name) to Favorites")
                Button {
                    panel.showReport(for: preset)
                } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.borderless)
                .help("Show what this build applies from this preset")
                .accessibilityIdentifier("presets.report." + preset.presetID.description)
                .accessibilityLabel("Capability report of \(preset.name)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .background(panel.previewedPresetID == preset.presetID ? Color.accentColor.opacity(0.18) : Color.clear)
        .overlay {
            // The keyboard row is outlined (not color only: its accessibility value says so too).
            if isKeyboardRow {
                RoundedRectangle(cornerRadius: 3).stroke(Color.accentColor, lineWidth: 1).allowsHitTesting(false)
            }
        }
        .onHover { inside in panel.rowHover(preset, inside: inside) }
        .onChange(of: focused) { _, isFocused in panel.rowFocus(preset, focused: isFocused) }
        .contextMenu {
            Button("Show Capability Report…") { panel.showReport(for: preset) }
            Button(preset.favorite ? "Remove from Favorites" : "Add to Favorites") { panel.toggleFavorite(preset) }
            Divider()
            // S22c: a native version from the open photo's checked settings; Lightroom-format export.
            if let dialogs = panel.dialogs {
                Button("Update with Current Settings…") { dialogs.update(preset) }
                    .disabled(dialogs.newPresetBlockedReason != nil)
                Button("Export…") { dialogs.export(preset) }
                Divider()
            }
            Button("Rename…") { panel.rename(preset) }
            Button("Delete…") { panel.delete(preset) }
        }
    }
}

/// The capability report of one preset (S22 brief sections 4.2 and 5): the outcome, every field
/// with what this build does with it and why, the local corrections, and the labels "unverified
/// mapping" and "default assumed". Structural only: settings mapped, never a look claim.
struct PresetCapabilityReportSheet: View {
    let sheet: PresetsPanelController.ReportSheet
    let close: () -> Void

    private var report: PresetCompatibilityReport { sheet.report }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(sheet.preset.name)
                .font(.headline)
                .accessibilityIdentifier("presetReport.name")
            Text(report.outcome.badge + " " + sheet.scope)
                .font(Theme.bodyFont.weight(.medium))
                .accessibilityIdentifier("presetReport.outcome")
                .accessibilityValue(report.outcome.rawValue)
            Text(summaryLine)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("presetReport.counts")
                .accessibilityValue(countsValue)
            notes
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(report.fields) { field in fieldRow(field) }
                    ForEach(report.corrections) { correction in correctionRow(correction) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 180, maxHeight: 360)
            .accessibilityIdentifier("presetReport.fields")
            Text("Settings are mapped by structure. This is not a claim that the result looks as it does in Lightroom.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("presetReport.disclaimer")
            HStack {
                Spacer()
                Button("Close", action: close)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("presetReport.close")
            }
        }
        .padding(16)
        .frame(width: 620)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("presetReport.sheet")
    }

    private var summaryLine: String {
        let counts = report.counts
        var parts = [
            "\(counts.supported) applied", "\(counts.substituted) substituted", "\(counts.deferred) deferred",
            "\(counts.unsupported) unsupported", "\(counts.unknown) unknown",
        ]
        if !report.corrections.isEmpty { parts.append("\(report.corrections.count) local corrections listed") }
        if report.unverifiedMappingCount > 0 { parts.append("\(report.unverifiedMappingCount) unverified mapping") }
        if report.defaultAssumedCount > 0 { parts.append("\(report.defaultAssumedCount) default assumed") }
        return parts.joined(separator: " · ")
    }

    private var countsValue: String {
        let counts = report.counts
        return "supported=\(counts.supported) substituted=\(counts.substituted) deferred=\(counts.deferred) unsupported=\(counts.unsupported) "
            + "unknown=\(counts.unknown) invalid=\(counts.invalid) inert=\(counts.inert) metadata=\(counts.metadata) "
            + "applicable=\(report.applicableCount) corrections=\(report.corrections.count) "
            + "unverifiedMapping=\(report.unverifiedMappingCount) defaultAssumed=\(report.defaultAssumedCount)"
    }

    @ViewBuilder
    private var notes: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(report.warnings, id: \.self) { warning in
                Text(warning.text)
                    .accessibilityIdentifier("presetReport.warning." + warning.rawValue)
            }
            ForEach(Array(report.reasons.enumerated()), id: \.offset) { _, reason in
                Text(reason)
            }
            if let block = report.applyBlockedReason {
                Text(block)
                    .accessibilityIdentifier("presetReport.blocked")
                    .accessibilityValue(block)
            }
        }
        .font(Theme.secondaryFont)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func fieldRow(_ field: PresetFieldReport) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(field.name)
                .frame(width: 190, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(field.lexical ?? "")
                .frame(width: 70, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(Self.outcomeText(field))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("presetReport.field." + field.name)
        .accessibilityValue("outcome=\(field.outcome.rawValue) unverifiedMapping=\(field.unverifiedMapping) slice=\(field.slice ?? "") reason=\(field.reason)" as String)
    }

    static func outcomeText(_ field: PresetFieldReport) -> String {
        var text = field.outcome.rawValue
        if !field.reason.isEmpty { text += ": " + field.reason }
        if field.unverifiedMapping { text += " · unverified mapping" }
        if field.defaultAssumed { text += " · default assumed" }
        return text
    }

    private func correctionRow(_ correction: PresetCorrectionReport) -> some View {
        let selectors = correction.selectors.isEmpty ? "" : " (" + correction.selectors.joined(separator: ", ") + ")"
        return Text("Local correction \(correction.index)\(selectors): \(correction.outcome.rawValue): \(correction.reason)")
            .font(.system(size: 11))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("presetReport.correction.\(correction.index)")
            .accessibilityValue("outcome=\(correction.outcome.rawValue) adaptive=\(correction.adaptive)" as String)
    }
}

/// "Apply supported settings only": what will be applied and, by name and reason, what is left
/// out (document 32). The preset stays labeled partial afterwards.
struct PresetSupportedOnlySheet: View {
    let prompt: PresetsPanelController.SupportedOnlyPrompt
    let apply: () -> Void
    let cancel: () -> Void

    var body: some View {
        let report = prompt.report
        VStack(alignment: .leading, spacing: 10) {
            Text("Apply supported settings only?")
                .font(.headline)
            Text("“\(prompt.preset.name)” is \(report.outcome.badge.lowercased()) in this build. \(report.applicableCount) of \(report.counts.settings) settings will be applied. These are left out:")
                .font(Theme.secondaryFont)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("presetPartial.summary")
                .accessibilityValue("applicable=\(report.applicableCount) settings=\(report.counts.settings) omitted=\(report.omittedFields.count) corrections=\(report.corrections.count)")
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(report.omittedFields) { field in
                        Text(field.name + ": " + PresetCapabilityReportSheet.outcomeText(field))
                            .accessibilityIdentifier("presetPartial.omitted." + field.name)
                    }
                    ForEach(report.corrections) { correction in
                        Text("Local correction \(correction.index): \(correction.reason)")
                            .accessibilityIdentifier("presetPartial.correction.\(correction.index)")
                    }
                    ForEach(report.warnings, id: \.self) { warning in
                        Text(warning.text)
                    }
                }
                .font(.system(size: 11))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 280)
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("presetPartial.cancel")
                Button("Apply Supported Settings Only", action: apply)
                    .accessibilityIdentifier("presetPartial.apply")
            }
        }
        .padding(16)
        .frame(width: 520)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("presetPartial.sheet")
    }
}

/// The same external preset UUID with other contents is already in the library: the user chooses
/// per file. Nothing is registered until Import.
struct PresetDuplicateSheet: View {
    @Bindable var library: PresetImportCoordinator
    let plan: PresetImportPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Some presets are already in your library with different contents")
                .font(.headline)
            Text("Choose what to do with each. Nothing is imported until you choose Import.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
            ForEach(plan.membersNeedingChoice) { member in
                choiceRow(member)
            }
            HStack {
                Spacer()
                Button("Cancel") { Task { await library.cancelImport() } }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("presetDuplicate.cancel")
                Button("Import") { Task { await library.commitChoices() } }
                    .disabled(!library.choicesComplete)
                    .accessibilityIdentifier("presetDuplicate.import")
            }
        }
        .padding(16)
        .frame(width: 560)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("presetDuplicate.sheet")
    }

    private func choiceRow(_ member: PresetImportMember) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("“\(member.name)” (\(member.fileName))")
                .font(Theme.secondaryFont.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            if case .earlierVersion = member.duplicate {
                // ADR-121 item 5: why Keep Both is not offered here.
                Text("This file is an earlier version of the preset: Replace makes it current again (later versions are kept).")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("presetDuplicate.\(member.index).earlierVersion")
            }
            HStack(spacing: 8) {
                ForEach(member.offeredChoices, id: \.self) { choice in
                    Button(choice.title) { library.choices[member.index] = choice }
                        .accessibilityIdentifier("presetDuplicate.\(member.index).\(choice.rawValue)")
                        .accessibilityValue(library.choices[member.index] == choice ? "chosen" : "not chosen")
                        .fontWeight(library.choices[member.index] == choice ? .semibold : .regular)
                }
                Text(library.choices[member.index].map { "Chosen: \($0.title)" } ?? "No choice yet")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("presetDuplicate.\(member.index).state")
            }
        }
    }
}

/// The import report (S22 brief section 4.2): one row per file with what happened and why, and
/// Save Report as CSV….
struct PresetImportReportSheet: View {
    let report: PresetImportReport
    let saveCSV: () -> Void
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(report.headline)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("presetImport.headline")
                .accessibilityValue(report.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(report.rows) { row in rowView(row) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 140, maxHeight: 340)
            Text("Compatibility is structural: settings mapped, not a claim that the result looks as it does in Lightroom.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Save Report as CSV…", action: saveCSV)
                    .accessibilityIdentifier("presetImport.saveCSV")
                Spacer()
                Button("Done", action: done)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("presetImport.done")
            }
        }
        .padding(16)
        .frame(width: 620)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("presetImport.sheet")
    }

    private func rowView(_ row: PresetImportRow) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(Self.title(row))
                .font(Theme.secondaryFont.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(Self.detail(row))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("presetImport.row.\(row.index)")
        .accessibilityValue("action=\(row.action.rawValue) outcome=\(row.summary?.outcome.rawValue ?? "none") file=\(row.fileName)")
    }

    static func title(_ row: PresetImportRow) -> String {
        let source = row.origin == .zipPack && row.fileName != row.unitFileName ? "\(row.unitFileName) › \(row.fileName)" : row.fileName
        return row.name.isEmpty ? source : "\(row.name) (\(source))"
    }

    static func detail(_ row: PresetImportRow) -> String {
        var parts = [row.action.text]
        if let summary = row.summary { parts.append(summary.listText) }
        if !row.reason.isEmpty { parts.append(row.reason) }
        return parts.joined(separator: " · ")
    }
}

struct PresetImportFailureSheet: View {
    let text: String
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("The presets were not imported")
                .font(.headline)
            Text(text)
                .font(Theme.secondaryFont)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("presetImport.failure")
                .accessibilityValue(text)
            HStack {
                Spacer()
                Button("OK", action: done)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("presetImport.failure.ok")
            }
        }
        .padding(16)
        .frame(width: 420)
    }
}
