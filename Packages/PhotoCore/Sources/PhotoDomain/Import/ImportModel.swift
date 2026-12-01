import Foundation

/// How imported originals are referenced (documents 05/26: "referenced or copied by an
/// explicit Import choice"; S03 brief section 2.3).
public enum ImportMode: String, CaseIterable, Sendable, Hashable, Codable {
    /// Reference the originals where they are. Nothing is written into the source tree.
    case add
    /// Copy each original to a user-chosen destination, verify it, and reference the copy.
    case copy
}

/// What happens to a file whose bytes equal an asset already in the catalog (WF-02; the
/// default follows the user's answer to Q-4, ADR-037).
public enum DuplicatePolicy: String, CaseIterable, Sendable, Hashable, Codable {
    /// Default: skip and report suspected duplicates (identical SHA-256).
    case skipSuspectedDuplicates
    /// "Import identical files as separate photos": a new asset that shares `source_hash`
    /// with the other (the only route for disclosed-clone expansion, document 14).
    case importIdenticalAsSeparate
}

/// Copy destination folder layout. S03 had one layout, the user's default (ADR-037 Q-5):
/// `YYYY/YYYY-MM-DD/<original name>`, or `undated/<original name>` without a capture date.
/// S19d (S19 brief 5.3) adds the flat date folder, one named folder and the source's own folders.
public enum CopyLayout: String, CaseIterable, Sendable, Hashable, Codable {
    /// `YYYY/YYYY-MM-DD/<name>` (the default, ADR-037).
    case byCaptureDate
    /// `YYYY-MM-DD/<name>`.
    case byCaptureDateFlat
    /// Every file into one named folder (`ImportJobIntent.layoutFolder`).
    case singleFolder
    /// The file's folder relative to the import source (`a/b/<name>`).
    case keepSourceFolders

    /// The folder for undated files of the date layouts.
    public static let undatedFolder = "undated"

    /// The planned destination path relative to the destination root, before any
    /// collision suffix. `captureTime` is floating local milliseconds (C-9).
    public func relativePath(fileName: String, captureTime: Int64?) -> String {
        relativePath(fileName: fileName, captureTime: captureTime, sourceRelativePath: fileName, singleFolderName: nil)
    }

    /// The planned destination path for one file: `folder(…)/fileName` (or `fileName` when the
    /// folder is empty: a single folder without a name, or a file at the source's top level).
    public func relativePath(fileName: String, captureTime: Int64?, sourceRelativePath: String, singleFolderName: String?) -> String {
        let folder = folder(captureTime: captureTime, sourceRelativePath: sourceRelativePath, singleFolderName: singleFolderName)
        return folder.isEmpty ? fileName : "\(folder)/\(fileName)"
    }

    /// The destination folder of one file (no leading or trailing `/`; may be empty).
    public func folder(captureTime: Int64?, sourceRelativePath: String, singleFolderName: String?) -> String {
        switch self {
        case .byCaptureDate, .byCaptureDateFlat:
            guard let captureTime, let civil = FloatingCaptureTime.civilDate(milliseconds: captureTime) else {
                return Self.undatedFolder
            }
            let day = String(format: "%04d-%02d-%02d", civil.year, civil.month, civil.day)
            return self == .byCaptureDateFlat ? day : "\(String(format: "%04d", civil.year))/\(day)"
        case .singleFolder:
            return singleFolderName ?? ""
        case .keepSourceFolders:
            return (sourceRelativePath as NSString).deletingLastPathComponent
        }
    }
}

/// The class of a discovered file, decided from its extension before any bytes are read.
public enum ImportFileClass: String, CaseIterable, Sendable, Hashable, Codable {
    case raw
    /// JPEG/HEIC/TIFF/PNG…: since S19d-1 a standalone JPEG, HEIC/HEIF, TIFF or PNG imports as
    /// its own photo (ADR-037 item 4, ADR-047); the companion of a RAW and every other rendered
    /// format are reported `unsupported` with their reason.
    case rendered
    /// XMP (and Canon THM) sidecars: reported, never read or attached in S03 (S22).
    case sidecar
    /// Videos, audio, unknown files and packages: reported, never cataloged (WF-19).
    case other
    /// Symbolic links are never followed.
    case symlink

    /// Case-insensitive extension classification (the corpus mixes `.CR3` and `.cr3`).
    public static func classify(fileName: String, isSymbolicLink: Bool, isPackage: Bool) -> ImportFileClass {
        if isSymbolicLink { return .symlink }
        if isPackage { return .other }
        let ext = (fileName as NSString).pathExtension.lowercased()
        if rawExtensions.contains(ext) { return .raw }
        if renderedExtensions.contains(ext) { return .rendered }
        if sidecarExtensions.contains(ext) { return .sidecar }
        return .other
    }

    /// Camera RAW extensions accepted for the RAW gate (the ImageIO type check follows).
    public static let rawExtensions: Set<String> = [
        "3fr", "arw", "cr2", "cr3", "crw", "dcr", "dng", "erf", "fff", "gpr", "iiq", "kdc", "mef",
        "mos", "mrw", "nef", "nrw", "orf", "pef", "raf", "raw", "rw2", "rwl", "sr2", "srf", "srw", "x3f",
    ]
    public static let renderedExtensions: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "hif", "jpe", "jpeg", "jpg", "jxl", "png", "psd", "tif", "tiff", "webp",
    ]
    public static let sidecarExtensions: Set<String> = ["xmp", "thm"]
}

/// Per-item outcome (document 33: import failure rows distinguish unsupported,
/// unavailable, duplicate and transfer error; S03 brief section 2.5).
public enum ImportItemState: String, CaseIterable, Sendable, Hashable, Codable {
    case pending
    case imported
    case alreadyImported
    case duplicate
    case unsupported
    case unavailable
    case transferError
    case failed
    case cancelled

    /// Items that "Retry Failed" returns to `pending`.
    public var isRetryable: Bool {
        self == .transferError || self == .unavailable || self == .failed
    }

    /// Succeeded-skipped classes (document 17 count identity).
    public var isSkipped: Bool {
        self == .alreadyImported || self == .duplicate || self == .unsupported
    }
}

/// Persisted job state (S03 brief section 3.1).
public enum ImportJobState: String, CaseIterable, Sendable, Hashable, Codable {
    case discovering
    case running
    /// The app stopped (quit or crash) while the job was active; Resume or Discard (C-8).
    case interrupted
    case cancelled
    case completed
    case failed

    public var isActive: Bool { self == .discovering || self == .running }
    public var isTerminal: Bool { self == .cancelled || self == .completed || self == .failed }
}

/// Outcome counts derived by query from item states, never kept as mutable counters
/// (document 17: total = pending + running + succeeded + failed + cancelled).
public struct ImportOutcomeCounts: Sendable, Hashable, Codable {
    public var byState: [ImportItemState: Int]

    public init(byState: [ImportItemState: Int] = [:]) {
        self.byState = byState
    }

    public subscript(state: ImportItemState) -> Int { byState[state] ?? 0 }

    public var total: Int { byState.values.reduce(0, +) }
    public var pending: Int { self[.pending] }
    /// Imported plus succeeded-skipped (already imported, duplicate, unsupported).
    public var succeeded: Int { self[.imported] + self[.alreadyImported] + self[.duplicate] + self[.unsupported] }
    public var failed: Int { self[.unavailable] + self[.transferError] + self[.failed] }
    public var cancelled: Int { self[.cancelled] }
    /// Items with a final outcome.
    public var processed: Int { total - pending }
    /// The document 17 identity (running is always 0 at a committed boundary).
    public var reconciles: Bool { total == pending + succeeded + failed + cancelled }
}

/// A job's immutable description plus its current state and counts.
public struct ImportJobSummary: Sendable, Hashable {
    public let jobID: JobID
    public let state: ImportJobState
    public let generation: Int64
    public let mode: ImportMode
    public let duplicatePolicy: DuplicatePolicy
    public let discoveryComplete: Bool
    public let counts: ImportOutcomeCounts
    /// Display name of the source folder (last path component only; never a full path).
    public let sourceName: String
    /// Items that were copied by an APFS clone (same-volume Copy; C-10 disclosure).
    public let clonedCount: Int

    public init(
        jobID: JobID, state: ImportJobState, generation: Int64, mode: ImportMode, duplicatePolicy: DuplicatePolicy,
        discoveryComplete: Bool, counts: ImportOutcomeCounts, sourceName: String, clonedCount: Int
    ) {
        self.jobID = jobID
        self.state = state
        self.generation = generation
        self.mode = mode
        self.duplicatePolicy = duplicatePolicy
        self.discoveryComplete = discoveryComplete
        self.counts = counts
        self.sourceName = sourceName
        self.clonedCount = clonedCount
    }
}

/// The outcome code an **imported** item carries when the report has something to say about it
/// (ADR-098 results item 8). Imported items otherwise have no outcome code.
public enum ImportNoteCode: String, Sendable, Hashable, CaseIterable {
    /// A RAW Apple's RAW engine on this Mac cannot decode (it declares no image size; Lightroom imports
    /// such files with its own decoder): catalogued as an Unsupported RAW, shown but not editable.
    case unsupportedRAW
}

/// One row of the import report (non-imported items and their reasons, and imported items with a
/// note: ``ImportNoteCode``).
public struct ImportReportRow: Sendable, Hashable, Identifiable {
    public let ordinal: Int64
    public let relativePath: String
    public let fileClass: ImportFileClass
    public let state: ImportItemState
    public let outcomeCode: String?
    public let outcomeDetail: String?
    /// S19d: `import_items.options_note` (an ambiguous pair, a skipped preset …).
    public let optionsNote: String?
    /// S19d: the second copy's state, when the job makes one.
    public let secondCopyState: ImportSecondCopyState?
    /// S19d: where a Copy placed the file (renamed, companion, copied alongside), relative to the
    /// destination folder.
    public let destinationRelativePath: String?

    public var id: Int64 { ordinal }

    public init(
        ordinal: Int64, relativePath: String, fileClass: ImportFileClass, state: ImportItemState,
        outcomeCode: String?, outcomeDetail: String?, optionsNote: String? = nil, secondCopyState: ImportSecondCopyState? = nil,
        destinationRelativePath: String? = nil
    ) {
        self.ordinal = ordinal
        self.relativePath = relativePath
        self.fileClass = fileClass
        self.state = state
        self.outcomeCode = outcomeCode
        self.outcomeDetail = outcomeDetail
        self.optionsNote = optionsNote
        self.secondCopyState = secondCopyState
        self.destinationRelativePath = destinationRelativePath
    }
}
