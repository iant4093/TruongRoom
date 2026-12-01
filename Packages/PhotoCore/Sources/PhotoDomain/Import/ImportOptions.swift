import Foundation

// Import options (S19d; S19 brief sections 5.3–5.6; WF-18/WF-19; ADR-037, ADR-048 items 2–3).
// Everything an import job does beyond S03's Add/Copy is frozen in its intent
// (`ImportJobIntent`, version 2): the rename template text and version, the folder layout, the
// second-copy folder, whether other files are copied alongside, the metadata template body and
// typed keywords, and the develop preset's identity. A resumed job (after a crash) reads exactly
// these values; nothing is re-read from a template, preset or preference that may have changed.

// MARK: Rename

/// The rename at import (Copy only; Add never renames, S19 brief 5.3). The template is S21d's one
/// engine (`FilenameTemplate`, version 1: `{originalStem}`, `{originalNumber}`, `{seq:N[,start]}`,
/// `{date:…}`, `{time:HHmmss}`, `{camera}`, `{custom}`); its canonical text and version are frozen.
public struct ImportRenameSpec: Sendable, Hashable, Codable {
    /// The canonical template text (`FilenameTemplate.text`).
    public let template: String
    /// Always ``FilenameTemplate/importVersion`` (1) in this build.
    public let templateVersion: Int
    /// The Custom Text field (`{custom}`), nil when the template does not use it.
    public let custom: String?
    /// The start number of `{seq}` without its own start (1 by default).
    public let start: Int

    public init(template: FilenameTemplate, custom: String?, start: Int = 1) throws(PhotoError) {
        guard template.version == FilenameTemplate.importVersion else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an import rename uses filename template version \(FilenameTemplate.importVersion)")
        }
        guard (0...FilenameTemplate.maximumSequenceStart).contains(start) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the start number is out of range")
        }
        if template.usesCustomText {
            guard let custom, !custom.trimmingCharacters(in: .whitespaces).isEmpty, custom.utf8.count <= 255 else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the template needs Custom Text")
            }
        }
        self.template = template.text
        templateVersion = template.version
        self.custom = template.usesCustomText ? custom : nil
        self.start = start
    }
}

/// Renders the destination file name of one renamed photo (S19 brief 5.3): the template's
/// sanitized stem (NFC; `/ : NUL` and controls → `_`; no leading dot; at most 255 UTF-8 bytes
/// with the suffix and extension) plus the original extension **as written**. Collisions use the
/// engine's one policy (`-2`, `-3`, …; never an overwrite). A stem that renders to nothing is
/// refused (`emptyStem`), never replaced silently.
public enum ImportRenamePlanner {
    /// The `attempt`-th candidate name (1 = plain).
    public static func fileName(
        template: FilenameTemplate, originalFileName: String, captureTime: Int64?, camera: String?, custom: String?,
        sequenceIndex: Int, start: Int, attempt: Int
    ) -> Result<String, FilenameTemplate.RenderProblem> {
        let values = FilenameTemplate.Values(
            originalFileName: originalFileName, captureTime: captureTime, camera: camera, custom: custom, sequenceIndex: sequenceIndex,
            sequenceStart: start
        )
        switch template.stem(values) {
        case .failure(let problem):
            return .failure(problem)
        case .success(let stem):
            let ext = (originalFileName as NSString).pathExtension
            guard !ext.isEmpty else {
                // A file without an extension keeps none: the suffix goes on the stem itself.
                let suffixed = attempt > 1 ? "\(stem)-\(attempt)" : stem
                return .success(String(OutputNaming.candidate(stem: suffixed, suffix: 1, fileExtension: "x").dropLast(2)))
            }
            return .success(FilenameTemplate.candidate(stem: stem, suffix: attempt, fileExtension: ext))
        }
    }
}

// MARK: Folders

/// The validation of a folder name the user types (the single-folder layout).
public enum ImportFolderName {
    /// The stored spelling (NFC, trimmed), or nil when it cannot name one folder: empty, `.` or
    /// `..`, a leading dot, `/`, `:`, a control character, or over 255 UTF-8 bytes.
    public static func normalized(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !name.isEmpty, name.utf8.count <= 255, !name.hasPrefix("."),
              !name.unicodeScalars.contains(where: FilenameTemplate.isForbiddenLiteral)
        else { return nil }
        return name
    }
}

/// The second copy (WF-18; ADR-048 item 3): every file this Copy job writes to its destination is
/// also written, independently verified, below `<chosen folder>/Imported on YYYY-MM-DD/` with the
/// same relative path. It is never an asset location and never becomes the original.
public struct ImportSecondCopySpec: Sendable, Hashable, Codable {
    /// S06's `output_roots` row of the chosen folder (C19-8: `source_roots.role` is a closed CHECK).
    public let outputRootID: OutputRootID
    /// "Imported on YYYY-MM-DD", the local date the job started (frozen).
    public let folder: String

    public init(outputRootID: OutputRootID, folder: String) throws(PhotoError) {
        guard ImportFolderName.normalized(folder) == folder else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the second-copy folder name is not valid")
        }
        self.outputRootID = outputRootID
        self.folder = folder
    }

    /// "Imported on 2026-10-03" (Lightroom-like, unverified; U19-5).
    public static func folderName(year: Int, month: Int, day: Int) -> String {
        String(format: "Imported on %04d-%02d-%02d", year, month, day)
    }

    /// The folder name for `date` in `calendar` (the user's local date when the job starts).
    public static func folderName(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return folderName(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    /// The second copy's path below the output root: `<folder>/<destination relative path>`.
    public func relativePath(forDestination relativePath: String) -> String {
        "\(folder)/\(relativePath)"
    }
}

// MARK: Apply during import

/// A metadata template frozen into the intent: its identity and version for the report, and the
/// body's values (fields set, keywords added) the import applies.
public struct ImportTemplateSpec: Sendable, Hashable, Codable {
    public let id: MetadataTemplateID
    public let name: String
    public let version: Int
    public let bodyHash: SHA256Digest
    /// Field raw value → stored text (`DescriptiveField`).
    public let fields: [String: String]
    public let keywords: [KeywordID]

    public init(template: MetadataTemplate) {
        id = template.id
        name = template.name
        version = template.version
        bodyHash = template.bodyHash
        fields = Dictionary(uniqueKeysWithValues: template.body.fields.map { ($0.key.rawValue, $0.value) })
        keywords = template.body.keywords
    }

    /// The typed fields; `invalidInput` (a damaged intent) for an unknown field or text not in
    /// its stored form.
    public func typedFields() throws(PhotoError) -> [DescriptiveField: String] {
        var result: [DescriptiveField: String] = [:]
        for (key, value) in fields {
            guard let field = DescriptiveField(rawValue: key), DescriptiveText.isValid(value, for: field) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the import's frozen template has a field this build cannot read")
            }
            result[field] = value
        }
        return result
    }
}

/// Metadata applied at import (S19 brief 5.3): a template and/or typed keywords, applied as one
/// normal history step "Import: …" after the baseline (WF-18).
public struct ImportMetadataSpec: Sendable, Hashable, Codable {
    public let template: ImportTemplateSpec?
    /// Typed keyword paths (`Parent > Child`), each from the root, as `KeywordEntryParser` reads
    /// them. Missing keywords are created by the first photo's step.
    public let keywords: [[String]]

    public init(template: ImportTemplateSpec?, keywords: [[String]]) throws(PhotoError) {
        guard template != nil || !keywords.isEmpty else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no template and no keywords to apply")
        }
        guard keywords.count <= KeywordEntryParser.maximumEntries,
              keywords.allSatisfy({ !$0.isEmpty && $0.count <= KeywordTree.maximumDepth && $0.allSatisfy(KeywordName.isValid) })
        else { throw PhotoError(.invalidInput, safeDiagnostic: "the keywords to apply are not valid keyword paths") }
        self.template = template
        self.keywords = keywords
    }

    /// The history label: "Import: Template ©Ian", "Import: Keywords", or both.
    public var label: String {
        var parts: [String] = []
        if let template { parts.append("Template \(template.name)") }
        if !keywords.isEmpty { parts.append("Keywords") }
        return ImportOptionLabels.bounded("Import: " + parts.joined(separator: " and "))
    }
}

/// The develop preset applied at import (S22c A17; docs/33:30): only a **Fully supported** preset
/// is offered. The application (the S22 decision for that version under this build's capability
/// set) is re-derived on resume and must hash to `applicationHash`; otherwise the preset is not
/// applied to the remaining photos and the report says so.
public struct ImportPresetSpec: Sendable, Hashable, Codable {
    public let presetID: PresetID
    public let versionID: PresetVersionID
    public let name: String
    public let sourceHash: SHA256Digest
    public let capabilityHash: SHA256Digest
    /// SHA-256 of the canonical JSON of the `PresetApplication` frozen at start.
    public let applicationHash: SHA256Digest

    public init(
        presetID: PresetID, versionID: PresetVersionID, name: String, sourceHash: SHA256Digest, capabilityHash: SHA256Digest,
        applicationHash: SHA256Digest
    ) {
        self.presetID = presetID
        self.versionID = versionID
        self.name = name
        self.sourceHash = sourceHash
        self.capabilityHash = capabilityHash
        self.applicationHash = applicationHash
    }

    /// "Import: Preset Name" (S22 brief section 9; within the 256-byte label bound).
    public var label: String { ImportOptionLabels.bounded("Import: Preset \(name)") }
}

/// Where an import job came from.
public enum ImportOrigin: String, Sendable, Hashable, Codable {
    /// The import sheet.
    case sheet
    /// Synchronize Folder (WF-20): an Add job in an existing root, restricted to one folder.
    case folderSync
}

/// History labels of import option steps.
public enum ImportOptionLabels {
    /// At most 256 UTF-8 bytes (the `history_events.label` and command label bounds).
    public static func bounded(_ label: String) -> String {
        guard label.utf8.count > 256 else { return label }
        var shown = label
        while (shown + "…").utf8.count > 256, !shown.isEmpty { shown.removeLast() }
        return shown + "…"
    }
}

// MARK: Outcomes

/// `import_items.outcome_detail` and `options_note` tokens written by S19d (open tokens; the
/// report and the verifier read them).
public enum ImportOutcomeDetail {
    /// A JPEG/HEIF/XMP/THM companion attached to its RAW (`state='imported'`, `asset_id` = the
    /// RAW's asset; an `asset_sidecars` row).
    public static let attachedSidecar = "attachedSidecar"
    /// Batch B1-H (orchestrator decision 3): a companion found beside a RAW that was removed from
    /// the catalog. It is not attached and not imported as something else (`state='unsupported'`,
    /// `matched_asset_id` = the removed photo's asset).
    public static let belongsToRemovedPhoto = "belongsToRemovedPhoto"
    /// A non-photo file copied verified into the destination, not catalogued (WF-19;
    /// `state='unsupported'`, destination columns set).
    public static let copiedAlongside = "copiedAlongside"
    /// The companion's RAW was not imported (it failed or was cancelled): retried with it.
    public static let rawNotImported = "rawNotImported"
    /// A companion whose RAW was a duplicate or already in the catalog: nothing new to attach.
    public static let companionOfSkippedRaw = "companionOfSkippedRaw"
    /// `options_note`: the companion's RAW is not a supported photo, so the JPEG/HEIF imported as
    /// its own photo.
    public static let rawUnsupported = "rawUnsupported"
    /// A file copied alongside by an earlier import of the same card (same place, same bytes).
    public static let copiedAlongsideEarlier = "copiedAlongsideEarlier"
    /// Synchronize Folder: a file that is an export of this catalog (C21-16, D8): never a new photo.
    public static let exportedByTruongRoom = "exportedByTruongRoom"

    // `options_note` tokens.
    /// Two or more RAWs share the stem in that folder: the file imported as its own photo.
    public static let ambiguousPair = "ambiguousPair"
    /// The preset was not applied to this photo: `presetSkipped:<reason>`.
    public static let presetSkippedPrefix = "presetSkipped:"
    /// Keywords of the template that were deleted from the catalog since: `templateKeywordsDropped:<n>`.
    public static let templateKeywordsDroppedPrefix = "templateKeywordsDropped:"
}

/// The kind of an `asset_sidecars` row.
public enum ImportSidecarKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// The JPEG or HEIF of a RAW+JPEG/HEIF pair (ADR-037 item 4; ADR-048 item 2).
    case rendered
    /// An XMP sidecar: tracked and copied, **not read** (S22b reads them).
    case xmp
    /// A Canon THM thumbnail: tracked and copied, not read.
    case thm
}

/// The state of an `import_second_copies` row.
public enum ImportSecondCopyState: String, Sendable, Hashable, Codable, CaseIterable {
    case pending
    case verified
    case failed
    case cancelled
}
