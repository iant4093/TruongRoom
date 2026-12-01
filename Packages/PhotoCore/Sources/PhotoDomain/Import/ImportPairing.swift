import Foundation

/// RAW + JPEG/HEIF (and XMP/THM) companions (S19 brief 5.4; ADR-037 item 4; ADR-048 item 2; WF-02
/// docs/15:16). Replaces S19d-1's interim rule (any same-stem RAW sibling made a rendered file a
/// reported, non-imported companion).
///
/// - **Pair key** = the folder plus the stem, each NFC + case folded (the default APFS volume is
///   case- and normalization-insensitive), so `IMG_1.CR3` and `img_1.jpg` in one folder pair, and
///   a stem in another folder never does.
/// - A JPEG/HEIF, XMP or THM is a **companion candidate** (`phase` 1): it is processed after every
///   RAW of the job (phase 0), when the RAW's outcome is known.
/// - **Exactly one RAW** with the key in the job: the candidate attaches to that RAW's asset.
///   **Two or more** (`IMG_1.CR3` and `IMG_1.CR2`): ambiguous, never guessed — a JPEG/HEIF then
///   imports as its own photo with the note `ambiguousPair`; an XMP/THM is reported.
///   **None** in the job: a JPEG/HEIF imports as its own photo (a standalone rendered file); an
///   XMP/THM attaches to a RAW the catalog already holds at the same folder and stem (Synchronize
///   Folder finding a new sidecar), else it is reported (or copied alongside).
/// - A RAW that turns up after its JPEG was imported standalone is reported, not merged.
public enum ImportPairing {
    /// Extensions of files that can be a RAW's companion.
    public static let renderedCompanionExtensions: Set<String> = ["jpg", "jpeg", "jpe", "heic", "heif", "hif"]

    /// The pair key of a file, or nil for a name without a stem or extension.
    public static func pairKey(relativePath: String) -> String? {
        let path = relativePath as NSString
        let fileName = path.lastPathComponent
        let stem = (fileName as NSString).deletingPathExtension
        guard !stem.isEmpty, stem != fileName else { return nil }
        let folder = path.deletingLastPathComponent
        return ImportPaths.destinationKey(folder) + "/" + ImportPaths.destinationKey(stem)
    }

    /// The sidecar kind a file would have as a companion, or nil when it can never be one.
    public static func companionKind(fileName: String, fileClass: ImportFileClass) -> ImportSidecarKind? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch fileClass {
        case .rendered: return renderedCompanionExtensions.contains(ext) ? .rendered : nil
        case .sidecar: return ext == "xmp" ? .xmp : (ext == "thm" ? .thm : nil)
        case .raw, .other, .symlink: return nil
        }
    }

    /// The processing phase: 1 for companion candidates (after every RAW), else 0.
    public static func phase(fileName: String, fileClass: ImportFileClass) -> Int {
        companionKind(fileName: fileName, fileClass: fileClass) == nil ? 0 : 1
    }

    /// One item of the job with the same pair key.
    public struct Member: Sendable, Hashable {
        public let ordinal: Int64
        public let fileClass: ImportFileClass
        public let state: ImportItemState
        public let assetID: AssetID?
        public let matchedAssetID: AssetID?
        public let destinationRelativePath: String?

        public init(
            ordinal: Int64, fileClass: ImportFileClass, state: ImportItemState, assetID: AssetID?, matchedAssetID: AssetID?,
            destinationRelativePath: String?
        ) {
            self.ordinal = ordinal
            self.fileClass = fileClass
            self.state = state
            self.assetID = assetID
            self.matchedAssetID = matchedAssetID
            self.destinationRelativePath = destinationRelativePath
        }
    }

    /// What a companion candidate does.
    public enum Decision: Sendable, Hashable {
        /// Attach to this asset; `destinationFolderAndStem` is the RAW's new folder and stem for a
        /// Copy (`2026/2026-10-03/20261003-0042`), nil for Add.
        case attach(asset: AssetID, rawOrdinal: Int64, destinationStem: String?)
        /// The RAW is still pending or failed: retried together (`failed`, rawNotImported).
        case rawNotImported(rawOrdinal: Int64)
        /// The RAW was a duplicate or already in the catalog: the companion is skipped too.
        case rawSkipped(rawOrdinal: Int64, matched: AssetID?)
        /// The RAW is not a supported photo (an unknown camera, an unreadable file): a JPEG/HEIF
        /// then imports as its own photo, so the shot is not lost.
        case rawUnsupported(rawOrdinal: Int64)
        /// Two or more RAWs share the key.
        case ambiguous(rawCount: Int)
        /// No RAW with the key in this job.
        case noRaw
    }

    /// A file's own facts for pairing a companion with one of several RAWs of the same stem
    /// (batch B1-H, orchestrator decision 8): the camera model and the capture time in
    /// milliseconds, as the file's metadata states them.
    public struct Facts: Sendable, Hashable {
        public let model: String?
        public let captureTime: Int64?

        public init(model: String?, captureTime: Int64?) {
            self.model = model
            self.captureTime = captureTime
        }
    }

    /// Decision 8: which of several RAWs with the companion's stem (`IMG_1.CR3` and `IMG_1.DNG`
    /// beside `IMG_1.JPG`) the companion belongs to. **No guessing:** a RAW matches when it has the
    /// same camera model (trimmed, case-insensitive) and the same capture time to the second; when
    /// several match and the companion states a sub-second, the same milliseconds decide. Exactly
    /// one match pairs; none, several, or a companion without a model or capture time pairs with
    /// nothing (the caller imports it as its own photo and the report says why).
    public static func match(companion: Facts, raws: [(asset: AssetID, facts: Facts)]) -> AssetID? {
        func key(_ model: String?) -> String? {
            let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        func second(_ milliseconds: Int64) -> Int64 { Int64((Double(milliseconds) / 1000).rounded(.down)) }
        guard let model = key(companion.model), let time = companion.captureTime else { return nil }
        let sameSecond = raws.filter { raw in
            guard key(raw.facts.model) == model, let other = raw.facts.captureTime else { return false }
            return second(other) == second(time)
        }
        if sameSecond.count == 1 { return sameSecond[0].asset }
        guard sameSecond.count > 1, time != second(time) * 1000 else { return nil }
        let sameInstant = sameSecond.filter { $0.facts.captureTime == time }
        return sameInstant.count == 1 ? sameInstant[0].asset : nil
    }

    /// The decision for a candidate from the job's members with its pair key (the candidate
    /// itself may be among them; only RAW members count).
    public static func decide(members: [Member]) -> Decision {
        let raws = members.filter { $0.fileClass == .raw }
        guard raws.count == 1, let raw = raws.first else {
            return raws.isEmpty ? .noRaw : .ambiguous(rawCount: raws.count)
        }
        switch raw.state {
        case .imported:
            guard let asset = raw.assetID else { return .rawNotImported(rawOrdinal: raw.ordinal) }
            let stem = raw.destinationRelativePath.map { ($0 as NSString).deletingPathExtension }
            return .attach(asset: asset, rawOrdinal: raw.ordinal, destinationStem: stem)
        case .alreadyImported, .duplicate:
            return .rawSkipped(rawOrdinal: raw.ordinal, matched: raw.matchedAssetID)
        case .unsupported:
            return .rawUnsupported(rawOrdinal: raw.ordinal)
        case .pending, .unavailable, .transferError, .failed, .cancelled:
            return .rawNotImported(rawOrdinal: raw.ordinal)
        }
    }

    /// A Copy companion's destination: the RAW's new folder and stem plus the companion's own
    /// extension as written (`…/20261003-0042.CR3` + `IMG_0042.JPG` → `…/20261003-0042.JPG`).
    /// `attempt` > 1 adds ` (n)` like any other collision (never an overwrite).
    public static func companionPath(rawDestinationStem: String, companionFileName: String, attempt: Int) -> String {
        let ext = (companionFileName as NSString).pathExtension
        let planned = ext.isEmpty ? rawDestinationStem : "\(rawDestinationStem).\(ext)"
        return ImportPaths.candidate(planned, attempt: attempt)
    }

    /// The relative paths a RAW sibling of `relativePath` could have in the same folder: the same
    /// stem with every camera RAW extension in lower and upper case (a case-insensitive volume
    /// answers either spelling; a case-sensitive one needs both). The candidate's own extension
    /// case comes first.
    public static func rawSiblingCandidates(of relativePath: String) -> [String] {
        let path = relativePath as NSString
        let directory = path.deletingLastPathComponent
        let fileName = path.lastPathComponent
        let stem = (fileName as NSString).deletingPathExtension
        guard !stem.isEmpty, stem != fileName else { return [] }
        let ownExtension = (fileName as NSString).pathExtension
        let upperFirst = ownExtension == ownExtension.uppercased() && ownExtension != ownExtension.lowercased()
        var candidates: [String] = []
        for ext in ImportFileClass.rawExtensions.sorted() {
            for spelling in upperFirst ? [ext.uppercased(), ext] : [ext, ext.uppercased()] {
                let name = "\(stem).\(spelling)"
                candidates.append(directory.isEmpty ? name : "\(directory)/\(name)")
            }
        }
        return candidates
    }
}
