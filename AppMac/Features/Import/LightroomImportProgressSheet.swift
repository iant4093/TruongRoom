import PhotoApplication
import PhotoDomain
import SwiftUI

/// The Lightroom import sheet (S23b; WF-22; document 33: unsupported states explicit): progress
/// by window while it runs (Cancel stops at the next window; what is committed stays, ADR-050.4),
/// then the report: totals, outcomes, what was skipped and why, masks kept but not applied, notes,
/// Save Report as CSV…, and Resume when the import was cancelled or interrupted.
///
/// Follow-up round 2 (app item 1): while the sheet is shown it blocks the window (a window-modal sheet), so it never says
/// the Library can be used meanwhile; it offers Hide instead, and the Library's Import panel
/// (``LightroomImportPanelView``) carries the import on with the same controls.
struct LightroomImportProgressSheet: View {
    /// Batch B1-I (Discard): what Discard does to the catalog, in plain words (the confirmation and the sheet).
    static let discardWords = "Photos already imported stay in the catalog. To remove them, use Remove Imported Photos…"
    /// What the running sheet says about Hide (never that the window can be used while the sheet is shown).
    static let hideNote = "To use the Library while this import runs, choose Hide. The import goes on; its progress, Cancel and Resume are in the Library's Import panel."
    @State private var confirmingDiscard = false

    @Bindable var controller: LightroomImportController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Import from Lightroom")
                    .font(.headline)
                if let summary = controller.summary {
                    Text(summary.intent.catalogFileName)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("lrImport.catalogName")
                        .accessibilityValue(summary.intent.catalogFileName)
                }
                Text(LightroomImportReportText.sheetNote)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            content
            Divider()
            footer
        }
        .padding(20)
        .frame(minWidth: 640, idealWidth: 700, minHeight: 420, idealHeight: 560)
        .overlay(alignment: .topTrailing) {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("lrImport.summary")
                .accessibilityLabel("Import counts")
                .accessibilityValue(controller.summaryValue)
        }
    }

    @ViewBuilder private var content: some View {
        switch controller.phase {
        case .idle:
            Spacer()
        case .running:
            VStack(spacing: 12) {
                Spacer()
                ProgressView()
                Text(controller.statusText)
                    .font(Theme.secondaryFont)
                    .monospacedDigit()
                    .accessibilityIdentifier("lrImport.progress")
                    .accessibilityValue(controller.statusText)
                if let summary = controller.summary {
                    Text("\(summary.importedVariants) photos imported so far.")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                }
                Text(Self.hideNote)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("lrImport.hideNote")
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Text("The import stopped")
                    .font(Theme.sectionHeaderFont)
                Text(message)
                    .font(Theme.bodyFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("lrImport.message")
                    .accessibilityValue(message)
                if let summary = controller.summary, summary.importedVariants > 0 {
                    Text(summary.discarded
                        ? "This import was discarded and will not resume. " + Self.discardWords
                        : "\(summary.importedVariants) photos committed before it stopped stay imported; Resume continues after them.")
                        .accessibilityIdentifier("lrImport.committedNote")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        case .finished:
            if let choice = controller.folderChoice {
                folderChoice(choice)
            }
            if let summary = controller.summary {
                LightroomImportReportView(summary: summary)
            }
        }
    }

    /// Follow-up round 2 (item 1): Resume stopped because a folder to read originals from is not connected. Two ways
    /// on: connect it and Resume, or continue and import the remaining photos of it as offline (explicit; each such
    /// photo's report says so). The Library's Import panel shows the same choice (``LightroomFolderChoiceView``).
    private func folderChoice(_ choice: LightroomResumeFolderChoice) -> some View {
        LightroomFolderChoiceView(controller: controller, choice: choice, idPrefix: "lrImport.folderChoice", presenting: true)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(controller.statusText)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .accessibilityIdentifier("lrImport.status")
                .accessibilityValue(controller.statusValue)
            if let saved = controller.savedReportName {
                Text("Report saved as “\(saved)”")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("lrImport.savedReport")
                    .accessibilityValue(saved)
            }
            if let notice = controller.notice {
                Text(notice)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("lrImport.notice")
                    .accessibilityValue(notice)
            }
            Spacer()
            if controller.isRunning {
                // Cancel is live once Start (or Resume) returned the running job (follow-up round 2, app item 1).
                Button("Cancel") { controller.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(!controller.canCancel)
                    .accessibilityIdentifier("lrImport.cancel")
                Button("Hide") { controller.hideSheet() }
                    .keyboardShortcut(.defaultAction)
                    .help("Hides this window; the import goes on. The Library's Import panel shows its progress, Cancel and Resume.")
                    .accessibilityIdentifier("lrImport.hide")
            } else {
                if controller.summary != nil {
                    Button("Save Report as CSV…") { controller.saveReport() }
                        .accessibilityIdentifier("lrImport.saveCSV")
                }
                // S23c (ADR-050.4): the committed photos can be removed again as one Library undo step.
                if controller.canRemoveImported {
                    Button("Remove Imported Photos…") { controller.removeImportedPhotos() }
                        .help("Removes this import's photos from the catalog (one undo step). Files and the Lightroom catalog are not touched.")
                        .accessibilityIdentifier("lrImport.removeImported")
                }
                // Batch B1-I: Resume / Discard for an unfinished import, as S03's import jobs offer them.
                if controller.canDiscard {
                    LightroomDiscardControls(controller: controller, confirming: $confirmingDiscard, idPrefix: "lrImport.discard")
                }
                if controller.summary?.canResume == true || (controller.resumable != nil && controller.phase != .idle) {
                    Button("Resume") { controller.resume() }
                        .disabled(!controller.canResume && controller.summary?.canResume != true)
                        .accessibilityIdentifier("lrImport.resume")
                }
                Button("Close") { controller.closeSheet() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("lrImport.close")
            }
        }
    }
}

/// The import's report: totals, outcomes, skipped reasons, masks pending and notes.
struct LightroomImportReportView: View {
    let summary: LightroomImportSummary

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                section("Imported") {
                    row("\(summary.importedVariants)", "photos and virtual copies", id: "imported")
                    row("\(summary.offlineAssets)", "originals not on this Mac (shown as offline; relink later)", id: "offline")
                    row("\(summary.collections)", "collections and sets", id: "collections")
                    row("\(summary.keywords)", "keywords", id: "keywords")
                    row("\(summary.stacks)", "stacks", id: "stacks")
                    row("\(summary.snapshots)", "snapshots", id: "snapshots")
                    row("\(summary.historyRows)", summary.intent.options.historyMode == .full
                        ? "Lightroom history steps (names, dates and settings, read-only)" : "Lightroom history steps (names and dates, read-only)",
                        id: "history")
                }
                section("Develop settings") {
                    Text(LightroomImportReportText.developNote)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(LightroomPhotoOutcome.allCases, id: \.self) { outcome in
                        row("\(summary.outcomes[outcome] ?? 0)", outcome.displayName, id: "outcome.\(outcome.rawValue)")
                    }
                    if summary.masksPending > 0 {
                        row("\(summary.masksPending)", LightroomImportReportText.masksPending, id: "masks")
                    }
                }
                if !summary.skipped.isEmpty {
                    section("Not imported") {
                        ForEach(summary.skipped.sorted { $0.key.rawValue < $1.key.rawValue }, id: \.key) { reason, count in
                            row("\(count)", LightroomImportProgressText.skipReason(reason), id: "skipped.\(reason.rawValue)")
                        }
                    }
                }
                if !summary.notes.isEmpty {
                    section("Notes") {
                        ForEach(Array(summary.notes.enumerated()), id: \.offset) { index, note in
                            Text(note)
                                .font(Theme.secondaryFont)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("lrImport.note.\(index)")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("lrImport.report")
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(Theme.sectionHeaderFont)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func row(_ count: String, _ label: String, id: String) -> some View {
        HStack(spacing: 12) {
            Text(count)
                .monospacedDigit()
                .frame(minWidth: 48, alignment: .trailing)
                .accessibilityIdentifier("lrImport.count.\(id)")
                .accessibilityValue(count)
            Text(label)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Theme.secondaryFont)
    }
}

// MARK: Follow-up round 2 (app item 1): the import in the Library's Import panel

/// Discard… and its confirmation (the same words wherever the import is shown). `idPrefix` is `lrImport.discard` in the
/// sheet and `lrImport.panel.discard` in the Library's Import panel: `<prefix>`, `<prefix>.words`, `<prefix>.keep`,
/// `<prefix>.confirm`.
struct LightroomDiscardControls: View {
    let controller: LightroomImportController
    @Binding var confirming: Bool
    let idPrefix: String

    var body: some View {
        if confirming {
            // The confirmation in place (plain words; nothing in our catalog is removed).
            Text(LightroomImportProgressSheet.discardWords)
                .font(Theme.secondaryFont)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(idPrefix + ".words")
                .accessibilityValue(LightroomImportProgressSheet.discardWords)
            Button("Keep") { confirming = false }
                .accessibilityIdentifier(idPrefix + ".keep")
            Button("Discard Import") {
                confirming = false
                controller.discard()
            }
            .accessibilityIdentifier(idPrefix + ".confirm")
        } else {
            Button("Discard…") { confirming = true }
                .help("Ends this import for good and removes its working copy of the Lightroom catalog. " + LightroomImportProgressSheet.discardWords)
                .accessibilityIdentifier(idPrefix)
        }
    }
}

/// The folder-not-connected choice (follow-up round 2, item 1) wherever the import is shown: `idPrefix` is
/// `lrImport.folderChoice` in the sheet and `lrImport.panel.folderChoice` in the Library's Import panel
/// (`<prefix>`, `<prefix>.message`, `<prefix>.resume`, `<prefix>.continueOffline`). From the panel the resumed import
/// goes on there (`presenting` false); from the sheet, in the sheet.
struct LightroomFolderChoiceView: View {
    let controller: LightroomImportController
    let choice: LightroomResumeFolderChoice
    let idPrefix: String
    let presenting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(choice.message)
                .font(presenting ? Theme.bodyFont : Theme.secondaryFont)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(idPrefix + ".message")
                .accessibilityValue(choice.message)
            Text(choice.connectAdvice)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            let buttons = Group {
                Button("Resume") { controller.resume(presenting: presenting) }
                    .accessibilityIdentifier(idPrefix + ".resume")
                Button(choice.continueTitle) { controller.continueResumeOffline(presenting: presenting) }
                    .help(LightroomResumeText.continueHelp)
                    .accessibilityIdentifier(idPrefix + ".continueOffline")
                    .accessibilityValue(choice.continueTitle)
            }
            if presenting {
                HStack(spacing: 10) { buttons }
            } else {
                // The narrow panel: one button per line.
                VStack(alignment: .leading, spacing: 6) { buttons }
            }
        }
        .padding(presenting ? 10 : 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
        // a static-text fact behind the group, under the group's identifier.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier(idPrefix)
                .accessibilityValue(choice.accessibilityValue)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(idPrefix + ".group")
    }
}

/// The Lightroom import in the Library's left panel, under Import (the place S03's import jobs show progress with
/// Cancel, Resume and Discard). Shown while an import runs, once it stopped (until Done), and for a resumable import.
/// The window is free meanwhile: this is not a sheet. Identifiers (distinct from the sheet's, which may be on screen
/// at the same time): `lrImport.panel` (value = the status), `lrImport.panel.status`, `lrImport.panel.progress`,
/// `lrImport.panel.cancel`, `lrImport.panel.show`, `lrImport.panel.resume`, `lrImport.panel.discard…`,
/// `lrImport.panel.folderChoice…`, `lrImport.panel.done`.
struct LightroomImportPanelView: View {
    let controller: LightroomImportController
    @State private var confirmingDiscard = false

    /// The panel's status: the controller's, or `resumable` for an import kept from an earlier session.
    var statusValue: String {
        controller.phase == .idle && controller.resumable != nil ? "resumable" : controller.statusValue
    }

    var body: some View {
        if controller.hasPanelContent {
            VStack(alignment: .leading, spacing: 0) {
                PanelSectionHeader(title: "Lightroom Import")
                VStack(alignment: .leading, spacing: 8) {
                    if let summary = controller.summary ?? controller.resumable {
                        Text(summary.intent.catalogFileName)
                            .font(Theme.secondaryFont)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .accessibilityIdentifier("lrImport.panel.catalogName")
                    }
                    Text(statusText)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("lrImport.panel.status")
                        .accessibilityValue(statusValue)
                    if controller.isRunning {
                        ProgressView()
                            .progressViewStyle(.linear)
                        Text(controller.statusText)
                            .font(Theme.secondaryFont)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("lrImport.panel.progress")
                            .accessibilityValue(controller.statusText)
                    }
                    if let notice = controller.notice {
                        Text(notice)
                            .font(Theme.secondaryFont)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("lrImport.panel.notice")
                    }
                    if let choice = controller.folderChoice {
                        LightroomFolderChoiceView(controller: controller, choice: choice, idPrefix: "lrImport.panel.folderChoice", presenting: false)
                    }
                    buttons
                }
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
                Divider()
            }
            // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
            // a static-text fact behind the group, under the group's identifier.
            .background {
                Color.clear
                    .accessibilityElement()
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityIdentifier("lrImport.panel")
                    .accessibilityValue(statusValue)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("lrImport.panel.group")
        }
    }

    private var statusText: String {
        if controller.phase == .idle, controller.resumable != nil {
            return "An unfinished Lightroom import can be resumed."
        }
        if controller.isRunning {
            return controller.cancelRequested ? "Stopping after the current window…" : "Importing from Lightroom."
        }
        return controller.statusText
    }

    @ViewBuilder private var buttons: some View {
        if controller.isRunning {
            HStack(spacing: 6) {
                Button("Cancel") { controller.cancel() }
                    .disabled(!controller.canCancel)
                    .accessibilityIdentifier("lrImport.panel.cancel")
                if !controller.sheetShown {
                    Button("Show") { controller.showSheet() }
                        .accessibilityIdentifier("lrImport.panel.show")
                }
            }
        } else {
            HStack(spacing: 6) {
                if controller.folderChoice == nil, controller.canResume || controller.summary?.canResume == true {
                    Button("Resume") { controller.resume(presenting: false) }
                        .disabled(!controller.canResume && controller.summary?.canResume != true)
                        .accessibilityIdentifier("lrImport.panel.resume")
                }
                if !controller.sheetShown {
                    Button(controller.phase == .idle ? "Show" : "Show Report") { controller.showSheet() }
                        .accessibilityIdentifier("lrImport.panel.show")
                }
            }
            if controller.canDiscard {
                VStack(alignment: .leading, spacing: 6) {
                    LightroomDiscardControls(controller: controller, confirming: $confirmingDiscard, idPrefix: "lrImport.panel.discard")
                }
            }
            if controller.phase != .idle, !controller.sheetShown {
                Button("Done") { controller.closeSheet() }
                    .help("Puts the import's report away. An unfinished import stays resumable (File ▸ Resume Lightroom Import…).")
                    .accessibilityIdentifier("lrImport.panel.done")
            }
        }
    }
}
