import PhotoApplication
import PhotoDomain
import SwiftUI

/// The result sheet of Import LCP… (S17 brief section 8): imported N, duplicates M, rejected K with
/// typed reasons, one line per file (its own name only; never a path). Each file is all or nothing.
/// Imported profiles are copied into TruongRoom's own folder and used on this Mac only: never
/// bundled, committed, uploaded or synced (ADR-031 item 5).
struct LCPImportReportView: View {
    let report: LensProfileImportReport
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Import Lens Profiles").font(.headline)
            Text(report.summary)
                .accessibilityIdentifier("develop.lens.importReport.summary")
                .accessibilityValue("imported=\(report.importedCount) duplicates=\(report.duplicateCount) rejected=\(report.rejectedCount)")
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(report.items.enumerated()), id: \.offset) { index, item in
                        Text(Self.line(item))
                            .font(.system(size: 11))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("develop.lens.importReport.item.\(index)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 260)
            Text("Imported profiles are used on this Mac only and are labeled \"\(LensStatusText.adobeImportedLabel)\" and unqualified. Settings ▸ Lens Profiles… lists and removes them.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("OK", action: done)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("develop.lens.importReport.ok")
            }
        }
        .padding(16)
        .frame(width: 520)
        // As every sheet root: contain the children first, or SwiftUI gives every child the root's identifier (S17b
        // campaign; the Assign Lens sheet's 77457119).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.lens.importReport")
    }

    static func line(_ item: LensProfileImportReport.Item) -> String {
        switch item.outcome {
        case .imported(let entry): "Imported: \(item.fileName) — \(entry.displayName) (\(entry.subProfileCount) sub-profiles)"
        case .duplicate: "Already imported: \(item.fileName)"
        case .rejected(let reason, let detail): "Rejected: \(item.fileName) — \(reason.text)\(detail.isEmpty ? "" : " (\(detail))")"
        }
    }
}
