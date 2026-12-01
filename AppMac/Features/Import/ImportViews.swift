import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The import sheet (document 33): explicit Add/Copy, source chooser, destination only for
/// Copy, the duplicate policy summary, the S19d options (layout, rename, second copy, other files,
/// apply during import, eject), the estimated count/space, Start/Cancel. No culling step.
/// Synchronize Folder's "Show import dialog" uses the same sheet for one catalogued folder (Add).
struct ImportSheetView: View {
    @Bindable var imports: ImportController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(imports.syncTarget == nil ? "Import Photos" : "Synchronize Folder")
                .font(.headline)
            if let target = imports.syncTarget {
                Text("New files in “\(target.name)” are added where they are (nothing is copied, moved or renamed).")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("import.syncTarget")
                    .accessibilityValue(target.name)
            } else {
            Picker("Import method", selection: $imports.mode) {
                Text("Add").tag(ImportMode.add)
                Text("Copy").tag(ImportMode.copy)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("import.mode")
            .onChange(of: imports.mode) { imports.modeChanged() }

            Text(imports.mode == .add
                 ? "Add: photos stay where they are. TruongRoom only references them and never changes or moves them."
                 : "Copy: each photo is copied into the destination (organized and named as chosen below), flushed and verified by re-reading it before it is added. Every name is reserved before anything is copied. The originals are never changed or deleted.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("import.modeExplanation")

            folderRow(
                title: "Source", url: imports.source, placeholder: "No folder chosen",
                button: "Choose…", valueID: "import.sourceName", buttonID: "import.chooseSource"
            ) { imports.chooseSource() }

            if imports.mode == .copy {
                folderRow(
                    title: "Destination", url: imports.destination, placeholder: "No folder chosen",
                    button: "Choose…", valueID: "import.destinationName", buttonID: "import.chooseDestination"
                ) { imports.chooseDestination() }
            }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(imports.duplicatePolicyText)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("import.duplicatePolicy")
                    .accessibilityValue(imports.duplicatePolicyText)
                Toggle("Import identical files as separate photos", isOn: $imports.importIdenticalAsSeparate)
                    .accessibilityIdentifier("import.importIdentical")
            }

            ImportOptionsSection(imports: imports)

            if imports.syncTarget == nil {
                Text(imports.estimateText)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("import.estimate")
                    .accessibilityValue(imports.estimateText)
            }

            HStack {
                Spacer()
                Button("Cancel") { imports.dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("import.cancelSheet")
                Button(imports.syncTarget == nil ? "Start Import" : "Import New Files") { imports.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!imports.canStart)
                    .accessibilityIdentifier("import.start")
            }
        }
        .padding(20)
        .frame(width: 600)
    }

    private func folderRow(
        title: String, url: URL?, placeholder: String, button: String, valueID: String, buttonID: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .frame(width: 80, alignment: .leading)
            // Only the folder's name is shown (never a full path).
            Text(url?.lastPathComponent ?? placeholder)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(url == nil ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier(valueID)
                .accessibilityValue(url?.lastPathComponent ?? "")
            Button(button, action: action)
                .accessibilityIdentifier(buttonID)
        }
    }
}

/// The Library left panel's Import section: Import… and the current job with Cancel,
/// Resume/Discard (interrupted), Retry Failed and the report. Follow-up round 2 (app item 1): a Lightroom
/// import's progress and controls follow it here (``LightroomImportPanelView``), not only in its sheet.
struct ImportPanelView: View {
    let imports: ImportController
    let catalogSummary: CatalogSummary?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Import")
            VStack(alignment: .leading, spacing: 8) {
                Text(imports.statusText)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("import.status")
                    .accessibilityValue(imports.statusText)
                if let job = imports.currentJob, job.clonedCount > 0 {
                    Text("\(job.clonedCount) copies are APFS clones (same volume).")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.tertiary)
                        .accessibilityIdentifier("import.clonedNote")
                }
                if let sidecars = imports.sidecarStatusText {
                    Text(sidecars)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("import.sidecarStatus")
                        .accessibilityValue(sidecars)
                }
                if let eject = imports.ejectStatus {
                    Text(eject == "ejected" ? "The card was ejected." : "The card could not be ejected (\(eject)).")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("import.ejectStatus")
                        .accessibilityValue(eject)
                }
                // S18b: how many of this import's photos started with a camera look (absent when none did).
                if let note = imports.importDefaultsNoteText(for: imports.currentJob) {
                    Text(note)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("import.defaultsNote")
                        .accessibilityValue(note)
                }
                if let error = imports.lastError {
                    Text(error)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("import.error")
                }
                HStack(spacing: 6) {
                    if imports.canCancel {
                        Button("Cancel Import") { imports.cancelImport() }
                            .accessibilityIdentifier("import.cancel")
                    } else if imports.isInterrupted {
                        Button("Resume") { imports.resumeImport() }
                            .accessibilityIdentifier("import.resume")
                        Button("Discard") { imports.discardImport() }
                            .accessibilityIdentifier("import.discard")
                    } else {
                        Button("Import…") { imports.presentSheet() }
                            .disabled(!imports.canImport)
                            .accessibilityIdentifier("import.open")
                    }
                }
                HStack(spacing: 6) {
                    if imports.hasReport {
                        Button("Show Report") { imports.showReport() }
                            .accessibilityIdentifier("import.showReport")
                    }
                    if imports.hasFailures {
                        Button("Retry Failed") { imports.retryFailed() }
                            .accessibilityIdentifier("import.retryFailed")
                    }
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            Divider()
            if let lightroom = imports.lightroomImport {
                LightroomImportPanelView(controller: lightroom)
            }
        }
    }
}

/// Per-outcome counts and every non-imported file with its reason (document 33: failure
/// rows distinguish unsupported, unavailable, duplicate and transfer error).
///
/// S19d campaign (lease 12, orchestrator-approved): the sheet never exceeds its screen and Close
/// is always inside it. The summary, counts and sidecar section (``ImportReportSummary``) scroll
/// in a region that takes what the rows list and Close leave; the sheet's height is capped by
/// ``sheetHeight(hasSidecars:available:)`` (before, with a sidecar summary the content outgrew the
/// fixed 820 pt frame and Close was clipped).
struct ImportReportView: View {
    let imports: ImportController
    /// The content height of the sheet; nil is the uncapped preferred height.
    let height: CGFloat?

    init(imports: ImportController, height: CGFloat? = nil) {
        self.imports = imports
        self.height = height
    }

    /// What the fixed parts take below and around the scrolling summary: padding, the title, the
    /// rows header and truncation note, the rows list's minimum, Close and the spacing between.
    static let fixedPartsHeight: CGFloat = 340
    static let rowsMinimumHeight: CGFloat = 140
    /// The parent window's title bar and toolbar, the sheet's own title bar and a margin.
    static let screenMargin: CGFloat = 110
    static let smallestHeight: CGFloat = 420

    /// The sheet's content height: 560 pt (820 pt with a sidecar summary), never more than the
    /// screen height available (`visibleFrame` less ``screenMargin``).
    static func sheetHeight(hasSidecars: Bool, available: CGFloat?) -> CGFloat {
        let preferred: CGFloat = hasSidecars ? 820 : 560
        guard let available else { return preferred }
        return max(smallestHeight, min(preferred, available - screenMargin))
    }

    @State private var summaryHeight: CGFloat = 0

    var body: some View {
        let total = height ?? Self.sheetHeight(hasSidecars: imports.sidecarSummary != nil, available: nil)
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Report").font(.headline)
            ScrollView {
                ImportReportSummary(imports: imports)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { summaryHeight = $0 }
            }
            .frame(height: min(summaryHeight, max(60, total - Self.fixedPartsHeight)))
            .accessibilityIdentifier("import.report.upper")
            Text("Files not imported, companions and notes").font(Theme.sectionHeaderFont)
            if let note = imports.reportTruncationNote {
                Text(note)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("import.report.truncated")
            }
            List(imports.reportRows) { row in
                HStack {
                    Text(row.relativePath).lineLimit(1).truncationMode(.middle)
                    if let destination = row.destinationRelativePath, destination != row.relativePath {
                        Text("→ \(destination)").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(ImportOutcomeText.state(row.state, code: row.outcomeCode)).foregroundStyle(.secondary)
                    if let reason = ImportOutcomeText.reason(code: row.outcomeCode, detail: row.outcomeDetail) {
                        Text(reason).foregroundStyle(.tertiary)
                    }
                    if let note = ImportOutcomeText.note(row.optionsNote) {
                        Text(note).foregroundStyle(.tertiary)
                    }
                    if let copy = ImportOutcomeText.secondCopy(row.secondCopyState) {
                        Text(copy).foregroundStyle(row.secondCopyState == .verified ? Color.secondary : Color.orange)
                    }
                }
                .font(Theme.secondaryFont)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("import.report.row.\(row.ordinal)")
            }
            .frame(minHeight: Self.rowsMinimumHeight)
            .accessibilityIdentifier("import.report.rows")
            HStack {
                Spacer()
                Button("Close") { imports.closeReport() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("import.report.close")
            }
        }
        .padding(20)
        .frame(width: 720, height: total)
    }

    static func title(_ state: ImportItemState) -> String {
        ImportOutcomeText.state(state)
    }
}

/// The upper part of the import report: the job's summary and counts, the clone note and the
/// sidecar section (S22b). It scrolls inside ``ImportReportView``.
struct ImportReportSummary: View {
    let imports: ImportController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let job = imports.reportJob {
                Text("Source “\(job.sourceName)” · \(job.mode == .add ? "Add" : "Copy") · \(job.state.rawValue)")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("import.report.summary")
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    ForEach(ImportItemState.allCases, id: \.self) { state in
                        GridRow {
                            Text(ImportReportView.title(state))
                            Text("\(job.counts[state])")
                                .monospacedDigit()
                                .accessibilityIdentifier("import.report.\(state.rawValue)")
                                .accessibilityValue("\(job.counts[state])")
                        }
                    }
                    GridRow {
                        Text("Total").bold()
                        Text("\(job.counts.total)").monospacedDigit().bold()
                            .accessibilityIdentifier("import.report.total")
                            .accessibilityValue("\(job.counts.total)")
                    }
                }
                .font(Theme.secondaryFont)
                if job.clonedCount > 0 {
                    Text("\(job.clonedCount) of the copies are APFS clones on the same volume: independent files that share storage until changed.")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("import.report.cloned")
                }
                if let note = imports.importDefaultsNoteText(for: job) {
                    Text(note)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("import.report.defaultsNote")
                        .accessibilityValue(note)
                }
            }
            // S22b: the one sidecar summary of this import (ADR-049.3).
            ImportSidecarSection(imports: imports)
        }
    }
}
