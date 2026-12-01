import Foundation
import PhotoDomain

/// The CSV form of the Lightroom import preview report (S23a; WF-22: "The final report can be
/// exported as CSV"; the per-photo CSV of the import itself is S23b).
///
/// One table, RFC 4180 (CRLF, quoted when needed), UTF-8 without a byte order mark:
///
///     kind,key,name,count,text,detail
///     info,catalog,,,Synthetic.lrcat,
///     count,photos.total,,14,"Photos, including virtual copies",
///     count,edits.cameraProfile,Camera Faithful,5,…,
///     root,1,RootA,9,Located in “RootA”,folders=2;status=located;matched=6;checked=7;decision=useFolder
///     skipped,keywords,,,…,
///     outcome,partial,,12,Partial,
///
/// `key` is the stable machine key (``LightroomPreviewItem`` raw values); `text` is what the
/// preview shows. **No folder path is ever written**: a root row carries the root's name only
/// (S23 brief C23-7). Text that comes from the catalog and would start a spreadsheet formula
/// (`=`, `+`, `-`, `@`, tab, CR) is prefixed with an apostrophe.
public enum LightroomPreviewCSV {
    public static let header = ["kind", "key", "name", "count", "text", "detail"]

    public static func render(_ report: LightroomPreviewReport) -> String {
        var rows: [[String]] = [header]
        func info(_ key: String, _ value: String) { rows.append(["info", key, "", "", value, ""]) }
        info("catalog", untrusted(report.catalogFileName))
        info("catalogFormat", untrusted(report.version.databaseVersion ?? ""))
        info("cameraRawVersion", untrusted(report.version.cameraRawVersion ?? ""))
        info("openMode", report.openMode.rawValue)
        info("sourceUnchanged", report.sourceUnchanged ? "yes" : "no")
        for file in report.sourceFiles {
            rows.append(["info", "sourceSHA256", file.role.rawValue, "\(file.byteLength)", file.sha256.hex, ""])
        }
        info("classifier", report.classification?.classifierIdentity ?? "not evaluated")
        for entry in report.entries {
            rows.append([
                "count", entry.item.rawValue, untrusted(entry.name ?? ""), "\(entry.count)",
                untrusted(LightroomImportText.label(entry.item, name: entry.name)), "",
            ])
        }
        for root in report.roots {
            var detail = ["folders=\(root.root.folderCount)", "status=\(root.status.rawValue)"]
            if let matched = root.matchedFiles, let checked = root.checkedFiles {
                detail += ["matched=\(matched)", "checked=\(checked)"]
            }
            detail.append("decision=\(root.decision.rawValue)")
            rows.append([
                "root", "\(root.root.id)", untrusted(root.root.name), "\(root.root.photoCount)", untrusted(LightroomImportText.rootStatus(root)),
                detail.joined(separator: ";"),
            ])
        }
        for family in report.skippedFamilies {
            rows.append(["skipped", family.rawValue, "", "", LightroomImportText.familySkipped(family), ""])
        }
        if let classification = report.classification {
            for outcome in LightroomDevelopOutcome.allCases {
                rows.append(["outcome", outcome.rawValue, "", "\(classification.outcomes[outcome] ?? 0)", LightroomImportText.outcome(outcome), ""])
            }
            rows.append(["outcome", "unverifiedMappings", "", "\(classification.photosWithUnverifiedMappings)", "Photos with an unverified mapping", ""])
            rows.append(["outcome", "unknownFields", "", "\(classification.photosWithUnknownFields)", "Photos with fields the classifier does not know", ""])
        }
        return rows.map { $0.map(field).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    /// Text taken from the catalog: control characters become spaces, and a leading formula
    /// character is neutralized with an apostrophe.
    static func untrusted(_ text: String) -> String {
        var cleaned = String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F ? " " : scalar
        }))
        if let first = cleaned.unicodeScalars.first, ["=", "+", "-", "@"].contains(first) {
            cleaned = "'" + cleaned
        }
        return cleaned
    }

    /// RFC 4180 quoting.
    static func field(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// The suggested file name: "<catalog name> import preview.csv".
    public static func suggestedFileName(for report: LightroomPreviewReport) -> String {
        let base = (report.catalogFileName as NSString).deletingPathExtension
        let safe = base.isEmpty ? "Lightroom catalog" : base
        return "\(safe) import preview.csv"
    }
}
