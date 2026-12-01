import Foundation
import PhotoContracts
import PhotoDomain

/// The per-photo import report as CSV (S23 brief section 9; WF-22 "Save as CSV…"): one row per
/// imported variant, then one row per skipped reason and the import's notes. File names only:
/// folder paths never appear (C23-7). Text from the catalog is neutralized (control characters,
/// leading formula characters) and RFC 4180 quoted, as the preview's CSV.
public enum LightroomImportReportCSV {
    public static let header = [
        "lr_id_global", "file_name", "variant_label", "outcome", "applied", "substituted", "deferred", "masks_pending", "unsupported",
        "default_assumed", "unverified_mapping", "offline", "notes",
    ]

    public static func render(summary: LightroomImportSummary, rows: [LightroomReportRow]) -> String {
        var lines: [[String]] = [header]
        for row in rows {
            let report = row.report
            let masks = report.masksPending.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
            var notes = report.notes
            if let variantOf = report.variantOf { notes.insert("added as a variant of \(variantOf)", at: 0) }
            lines.append([
                row.lrGlobalID, row.fileName, row.variantLabel, report.outcome.rawValue, report.applied.joined(separator: "; "),
                report.substituted.joined(separator: "; "), report.deferred.joined(separator: "; "), masks, report.unsupported.joined(separator: "; "),
                report.defaultAssumed.joined(separator: "; "), report.unverifiedMapping.joined(separator: "; "), report.offline ? "yes" : "no",
                notes.joined(separator: "; "),
            ].map { LightroomPreviewCSV.untrusted($0) })
        }
        for (reason, count) in summary.skipped.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            lines.append(["", "", "", "skipped:" + reason.rawValue, "", "", "", "", "", "", "", "", "\(count) photos: " + LightroomImportProgressText.skipReason(reason)])
        }
        for note in summary.notes {
            lines.append(["", "", "", "note", "", "", "", "", "", "", "", "", LightroomPreviewCSV.untrusted(note)])
        }
        return lines.map { $0.map(LightroomPreviewCSV.field).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    public static func suggestedFileName(for summary: LightroomImportSummary) -> String {
        let base = (summary.intent.catalogFileName as NSString).deletingPathExtension
        return "\(base.isEmpty ? "Lightroom catalog" : base) import report.csv"
    }
}

/// Display text of the import's progress, outcomes and skip reasons (pure; unit-tested).
public enum LightroomImportProgressText {
    public static func skipReason(_ reason: LightroomSkipReason) -> String {
        switch reason {
        case .alreadyImported: "already imported from this Lightroom catalog"
        case .duplicateGlobalID: "the Lightroom catalog lists the same photo identity twice"
        case .missingGlobalID: "the photo has no Lightroom identity"
        case .rootSkipped: "its folder was skipped in the import options"
        case .noFileRecord: "Lightroom has no file record for it"
        case .notAPhoto: "not a photo TruongRoom imports (video, PSD …)"
        case .dimensionsUnknown: "offline, and Lightroom recorded no dimensions; import it once its folder is found"
        case .masterNotImported: "a virtual copy whose master was not imported"
        case .unreadableRow: "the Lightroom row could not be read"
        case .pathTooLong: "its path is longer than TruongRoom stores (4,096 characters, file name 1,024); not imported, never cut"
        }
    }

    public static func phase(_ phase: LightroomImportPhase) -> String {
        switch phase {
        case .masters: "Importing photos"
        case .copies: "Importing virtual copies"
        case .stacks: "Grouping stacks"
        case .finished: "Finished"
        }
    }

    public static func state(_ summary: LightroomImportSummary) -> String {
        switch summary.jobState {
        case "running": phase(summary.phase) + "…"
        case "completed": "Import complete"
        // A discarded import is a cancelled job that never resumes (pre-build review: it said "Resume continues").
        case "cancelled" where summary.discarded: "Import discarded: \(summary.importedVariants) photos stay imported. It will not resume."
        case "cancelled": "Import cancelled: \(summary.importedVariants) photos stay imported. Resume continues where it stopped."
        case "interrupted": "Import interrupted: \(summary.importedVariants) photos are imported. Resume continues where it stopped."
        case "failed": "Import failed"
        default: summary.jobState
        }
    }

    /// "Window k of n · m photos".
    public static func window(_ index: Int, of total: Int, photos: Int) -> String {
        "Window \(index) of \(max(index, total)) · \(photos) photos"
    }
}
