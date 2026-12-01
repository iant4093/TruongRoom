import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The develop-batch bar above every workspace (S20 brief sections 2.3–2.4; ST-05):
///
/// - while a Paste / Sync / Reset batch or a per-photo Auto Tone job runs: exact progress
///   ("Syncing 4,500 of 10,000"), Pause / Resume (fixed-source batches) and Cancel. Navigation,
///   filtering and your own edits keep working (edits are saved between chunks, and at once
///   while the batch is paused); the frozen set never changes;
/// - a second batch asked for meanwhile: a line says another batch is running (never dropped
///   silently); after a catalog close, quit or crash during a batch (read from the catalog at the
///   next open): "applied to N of M; interrupted by a catalog close, quit or crash; not resumed";
/// - after it: the nonmodal report line ("Sync finished: 47 applied, 2 skipped, 1 unchanged")
///   with Details… when a photo was skipped, kept or not run. A clean report leaves by itself.
///
/// Nothing here is modal, and nothing is shown by color alone.
struct DevelopBatchBar: View {
    let sync: SyncSettingsController

    var body: some View {
        VStack(spacing: 0) {
            if let label = sync.testProviderLabel {
                Text(label)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
                    .accessibilityIdentifier("developBatch.testProvider")
                    .accessibilityValue(label)
            }
            if let progress = sync.progress {
                progressRow(progress)
            } else if let report = sync.edits.developReport {
                reportRow(report)
            }
            if let notice = sync.notice {
                noteRow(notice, glyph: "hourglass", identifier: "developBatch.notice", dismiss: nil)
            }
            if let interrupted = sync.interruptedNotice {
                noteRow(interrupted, glyph: "exclamationmark.circle", identifier: "developBatch.interrupted") { sync.dismissInterruptedNotice() }
            }
        }
    }

    /// A one-line note: "another batch is running", or how far an interrupted batch got.
    private func noteRow(_ text: String, glyph: String, identifier: String, dismiss: (() -> Void)?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: glyph)
                .accessibilityHidden(true)
            Text(text)
                .font(Theme.secondaryFont.weight(.medium))
                .accessibilityIdentifier(identifier)
                .accessibilityLabel(text)
                .accessibilityValue(text)
            Spacer(minLength: 8)
            if let dismiss {
                Button("Dismiss") { dismiss() }
                    .accessibilityIdentifier("\(identifier).dismiss")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.16))
        .accessibilityElement(children: .contain)
    }

    private func progressRow(_ progress: DevelopBatchProgress) -> some View {
        HStack(spacing: 10) {
            ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                .frame(width: 120)
                .accessibilityHidden(true)
            Text(progress.text)
                .font(Theme.secondaryFont.weight(.medium))
                .monospacedDigit()
                .accessibilityIdentifier("developBatch.progress")
                .accessibilityLabel(progress.text)
                .accessibilityValue(progress.accessibilityValue)
            Spacer(minLength: 8)
            if sync.canPause {
                Button("Pause") { sync.pause() }
                    .help("Pause after the photos being saved now. Your own edits are still saved while it is paused.")
                    .accessibilityIdentifier("developBatch.pause")
            }
            if sync.canResume {
                Button("Resume") { sync.resume() }
                    .accessibilityIdentifier("developBatch.resume")
            }
            if sync.canCancel {
                Button("Cancel") { sync.cancel() }
                    .help("Stop here. Photos already changed stay changed; Undo in Library reverts them together.")
                    .accessibilityIdentifier("developBatch.cancel")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("developBatch.bar")
    }

    private func reportRow(_ report: DevelopBatchReport) -> some View {
        HStack(spacing: 10) {
            Image(systemName: report.needsAttention ? "exclamationmark.circle" : "checkmark.circle")
                .accessibilityHidden(true)
            Text(report.summary)
                .font(Theme.secondaryFont.weight(.medium))
                .monospacedDigit()
                .accessibilityIdentifier("developBatch.report")
                .accessibilityLabel(report.summary)
                .accessibilityValue(report.accessibilityValue)
            Spacer(minLength: 8)
            if report.needsAttention {
                Button("Details…") { sync.showReportDetails(report) }
                    .accessibilityIdentifier("developBatch.report.details")
            }
            Button("Dismiss") { sync.dismissReport() }
                .accessibilityIdentifier("developBatch.report.dismiss")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(report.needsAttention ? Color.orange.opacity(0.16) : Color.accentColor.opacity(0.10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("developBatch.reportBar")
    }
}

/// The report's details: every photo that was skipped, kept (changed since) or only partly
/// changed, with its outcome and reason. Photos are named by file name when the Library has it.
struct SyncReportSheet: View {
    let report: DevelopBatchReport
    /// The file name of a photo, when its descriptor is cached.
    let name: (VariantID) -> String?
    let onCopyCSV: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(report.summary)
                .font(.headline)
                .accessibilityIdentifier("syncReport.summary")
                .accessibilityValue(report.accessibilityValue)
            Text(report.label)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
            if !report.reasonCounts.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(report.reasonLines, id: \.self) { line in
                        Text(line)
                            .font(Theme.secondaryFont)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("syncReport.reasons")
            }
            if report.notRun > 0 {
                Text("\(report.notRun == 1 ? "1 photo was" : "\(report.notRun) photos were") not reached and \(report.notRun == 1 ? "is" : "are") unchanged.")
                    .font(Theme.secondaryFont)
                    .accessibilityIdentifier("syncReport.notRun")
            }
            Table(report.rows) {
                TableColumn("Photo") { row in
                    Text(name(row.variantID) ?? "Photo \(row.variantID.description.prefix(8))")
                }
                TableColumn("Outcome") { row in
                    Text(Self.outcomeText(row.status))
                }
                .width(min: 90, ideal: 110)
                TableColumn("Reason") { row in
                    Text(row.reasonText)
                }
            }
            .frame(minHeight: 140, maxHeight: 320)
            .accessibilityIdentifier("syncReport.table")
            if report.omittedRows > 0 {
                Text("\(report.omittedRows) more photos are not listed here.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Copy as CSV") { onCopyCSV() }
                    .help("Copies the listed rows as text (photo IDs, outcome, reason)")
                    .accessibilityIdentifier("syncReport.copyCSV")
                Spacer()
                Button("Done") { onDone() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("syncReport.done")
            }
        }
        .padding(16)
        .frame(width: 560)
    }

    static func outcomeText(_ status: BatchItemStatus) -> String {
        switch status {
        case .applied: "Changed"
        case .unchanged: "Unchanged"
        case .skipped: "Skipped"
        case .conflict: "Kept (changed since)"
        case .reverted: "Reverted"
        case .reapplied: "Reapplied"
        }
    }
}
