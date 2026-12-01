import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI
import UniformTypeIdentifiers

/// S22b (WF-21; ADR-049.3): the one sidecar summary of an import, shown in the Import Report sheet,
/// and its one CSV ("Save Sidecar Report as CSV…"). The counts come from the catalog's
/// `sidecar_reads` rows, never from this process's memory; the CSV has exactly the columns of the
/// S22 brief section 9 item 8, file names only.
extension ImportController {
    func loadSidecarReport(job: JobID) async {
        sidecarNotice = nil
        do {
            sidecarSummary = try await coordinator.sidecarSummary(job: job)
            sidecarRows = try await coordinator.sidecarReportRows(job: job)
        } catch {
            sidecarSummary = nil
            sidecarRows = []
            sidecarNotice = "The sidecar report could not be read: " + Self.message(for: error)
        }
        if let summary = sidecarSummary {
            onLedger?("importSidecars", [
                "job": job.description, "found": summary.sidecarsFound,
                "outcomes": Dictionary(uniqueKeysWithValues: summary.byOutcome.map { ($0.key.rawValue, $0.value) }),
                "notApplied": summary.notAppliedByReason, "defaultAssumedFields": summary.defaultAssumedByField.count,
                "unverifiedMappingFields": summary.unverifiedMappingByField.count, "localCorrections": summary.localCorrections,
                "lensSettings": summary.photosWithLensSettings, "copyMismatches": summary.copyMismatches,
            ])
        }
    }

    /// The panel's line under the import status, or nil when the import read no sidecar.
    var sidecarStatusText: String? {
        guard let summary = sidecarSummary, summary.sidecarsFound > 0 else { return nil }
        let applied = summary.count(.fully) + summary.count(.fullyWithSubstitutions) + summary.count(.partial)
        return "\(summary.sidecarsFound) sidecar\(summary.sidecarsFound == 1 ? "" : "s") read · settings applied to \(applied)"
    }

    func saveSidecarCSV() {
        guard let job = reportJob ?? currentJob, let sheet = reportWindow ?? window else { return }
        let panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("import.sidecarCSVPanel")
        panel.title = "Save Sidecar Report as CSV"
        panel.prompt = "Save"
        panel.nameFieldStringValue = SidecarImportReportCSV.suggestedFileName(sourceName: job.sourceName)
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        UITestPanels.prepare(panel)
        panel.beginSheetModal(for: sheet) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return }
                self.sidecarCSVTask?.cancel()
                self.sidecarCSVTask = Task {
                    do {
                        guard let csv = try await self.coordinator.sidecarCSV(job: job.jobID) else {
                            self.sidecarNotice = "This import read no sidecar."
                            return
                        }
                        let data = Data(csv.utf8)
                        try data.write(to: url, options: .atomic)
                        self.sidecarNotice = "Saved “\(url.lastPathComponent)”."
                        self.onLedger?("importSidecarCSV", ["job": job.jobID.description, "bytes": data.count, "fileName": url.lastPathComponent])
                    } catch {
                        self.sidecarNotice = "The CSV could not be saved there. Choose another folder."
                    }
                }
            }
        }
    }
}

/// The Import Report sheet's sidecar section (counts, reasons, per-field aggregates, the first
/// rows and Save as CSV).
struct ImportSidecarSection: View {
    let imports: ImportController

    var body: some View {
        if let summary = imports.sidecarSummary {
            VStack(alignment: .leading, spacing: 6) {
                Text("Sidecars (.xmp)").font(Theme.sectionHeaderFont)
                ForEach(Array(summary.lines.enumerated()), id: \.offset) { index, line in
                    Text(line)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(index == 0 ? .primary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("import.sidecars.line.\(index)")
                }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 2) {
                    ForEach(SidecarOutcome.allCases, id: \.self) { outcome in
                        GridRow {
                            Text(outcome.title)
                            Text("\(summary.count(outcome))").monospacedDigit()
                                .accessibilityIdentifier("import.sidecars.\(outcome.rawValue)")
                                .accessibilityValue("\(summary.count(outcome))")
                        }
                    }
                }
                .font(Theme.secondaryFont)
                // S22b campaign: a containing element first, or every count cell takes this identifier.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("import.sidecars.counts")
                .accessibilityValue("\(summary.sidecarsFound)")
                List(imports.sidecarRows, id: \.variantID) { row in
                    HStack {
                        Text(row.fileName).lineLimit(1).truncationMode(.middle)
                        Text(row.sidecarFileName).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Spacer()
                        Text(row.outcome.title).foregroundStyle(.secondary)
                        if !row.errorColumn.isEmpty {
                            Text(row.errorColumn).foregroundStyle(.tertiary)
                        }
                    }
                    .font(Theme.secondaryFont)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("import.sidecars.row.\(row.variantID)")
                }
                .frame(minHeight: 120)
                .accessibilityIdentifier("import.sidecars.rows")
                HStack {
                    Button("Save Sidecar Report as CSV…") { imports.saveSidecarCSV() }
                        .accessibilityIdentifier("import.sidecars.saveCSV")
                    if let notice = imports.sidecarNotice {
                        Text(notice).font(Theme.secondaryFont).foregroundStyle(.secondary)
                            .accessibilityIdentifier("import.sidecars.notice")
                    }
                }
            }
            // S22b campaign: as every sheet section root, a containing element first, or SwiftUI gives every child the
            // section's identifier and XCUITest finds no count, line, Save or notice.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("import.sidecars")
        }
    }
}
