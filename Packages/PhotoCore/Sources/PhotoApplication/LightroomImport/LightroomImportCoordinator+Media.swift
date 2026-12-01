import Foundation
import PhotoContracts
import PhotoDomain

/// S23c services for the Lightroom media an import keeps for offline originals (ADR-054.2).
public struct LightroomMediaServices: Sendable {
    public let files: any LightroomMediaFiles
    public let previews: any LightroomPreviewsDatabaseFactory
    public let validator: any LightroomMediaValidating
    /// E-SP per file; nil (tests) keeps a structurally valid Smart Preview without asking the decoder.
    public let decodeCheck: (any SmartPreviewDecodeCheck)?
    /// The open catalog package's artifact store.
    public let artifacts: @Sendable (CatalogPackagePaths) -> any ArtifactStoring

    public init(
        files: any LightroomMediaFiles, previews: any LightroomPreviewsDatabaseFactory, validator: any LightroomMediaValidating,
        decodeCheck: (any SmartPreviewDecodeCheck)?, artifacts: @escaping @Sendable (CatalogPackagePaths) -> any ArtifactStoring
    ) {
        self.files = files
        self.previews = previews
        self.validator = validator
        self.decodeCheck = decodeCheck
        self.artifacts = artifacts
    }
}

/// Fixed phrases of the per-photo and import reports about kept media (never values or paths).
public enum LightroomMediaReportText {
    public static let previewKept = "Lightroom’s preview is kept as the grid thumbnail (marked “Lightroom preview”)"
    public static let previewMissing = "no Lightroom preview was found for this offline photo"
    public static let previewUnreadable = "the Lightroom preview could not be read; the grid shows a placeholder"
    public static let smartPreviewKept = "the Smart Preview is kept as a labelled proxy (edits run on it; export waits for the original)"
    public static let smartPreviewMissing = "a Smart Preview is recorded but its file is missing"
    public static let smartPreviewNotUsable = "Smart Preview present but not usable"
    public static let previewsAbsent = "the catalog has no Lightroom previews next to it"
    public static let previewsBusy = "Lightroom previews were not read: Lightroom may be running"
    public static let previewsUnreadable = "Lightroom previews could not be read"
    public static let mediaNotSupported = "Lightroom previews and Smart Previews are not read by this build"

    /// Follow-up round 2 (item 4): `previews.db` is not staged onto a volume without room for it and the catalog copy's
    /// margin; the import's note says how much free space that needs, in the units the app shows sizes in elsewhere.
    public static func previewsNoSpace(neededBytes: Int64) -> String {
        "not enough free space to read Lightroom's previews (needs \(ByteCountFormatter.string(fromByteCount: neededBytes, countStyle: .file)))"
    }

    /// The import's note for each reason the Lightroom previews are not used.
    public static func previewsNote(for reason: LightroomPreviewsUnavailable) -> String {
        switch reason {
        case .absent: previewsAbsent
        case .busy: previewsBusy
        case .unreadable: previewsUnreadable
        case .insufficientSpace(let needed): previewsNoSpace(neededBytes: needed)
        }
    }
}

/// What reading one Smart Preview gave.
enum SmartPreviewRead: Sendable {
    case missing
    case notUsable
    case staged(StagedArtifact, LightroomMediaFacts)
}

extension LightroomImportCoordinator {
    /// Where an import reads Lightroom's previews and Smart Previews (open for the run).
    struct MediaContext: Sendable {
        let catalogFolder: URL
        let catalogFileName: String
        let previews: (any LightroomPreviewsDatabase)?
        let stagedPreviews: LightroomStagedPreviews?
        let hasSmartPreviewsFolder: Bool
        let artifacts: any ArtifactStoring
        let services: LightroomMediaServices
        let scope: (any ScopedSourceAccess)?
        /// Import-level notes (once, at Start).
        let notes: [String]
    }

    /// Stages and opens `previews.db` and looks for the Smart Previews folder, when the options keep
    /// media for offline originals. Every failure is a note, never a failed import.
    func openMedia(
        catalogFolder: URL, catalogFileName: String, staged: LightroomStagedCatalog, options: LightroomImportOptions, token: CancellationToken
    ) async -> MediaContext? {
        guard options.keepLightroomMedia else { return nil }
        guard let media = services.media, let paths = await sessions.currentPaths else {
            return nil
        }
        let scope = services.sourceAccess.beginScopedAccess(to: catalogFolder)
        let worker = BlockingWorker(label: "app.truongroom.lightroom-media")
        // A staged copy left by an earlier run of this job is replaced (the source may have changed).
        if let placeholder = try? SHA256Digest(bytes: [UInt8](repeating: 0, count: SHA256Digest.byteCount)) {
            media.files.removeStagedPreviews(LightroomStagedPreviews(
                databaseURL: staged.folder.appending(path: "previews.db", directoryHint: .notDirectory), byteLength: 0, sha256: placeholder
            ))
        }
        let opened = try? await worker.run { () throws -> (LightroomStagedPreviews?, (any LightroomPreviewsDatabase)?, String?, Bool) in
            let smart = media.files.hasSmartPreviewsFolder(catalogFolder: catalogFolder, catalogFileName: catalogFileName)
            switch try media.files.stagePreviewsDatabase(catalogFolder: catalogFolder, catalogFileName: catalogFileName, into: staged.folder,
                                                         isCancelled: { token.isCancelled }) {
            case .failure(let reason): return (nil, nil, LightroomMediaReportText.previewsNote(for: reason), smart)
            case .success(let stagedPreviews):
                do {
                    return (stagedPreviews, try media.previews.open(stagedPreviews), nil, smart)
                } catch {
                    media.files.removeStagedPreviews(stagedPreviews)
                    return (nil, nil, LightroomMediaReportText.previewsUnreadable, smart)
                }
            }
        }
        return MediaContext(
            catalogFolder: catalogFolder, catalogFileName: catalogFileName, previews: opened?.1, stagedPreviews: opened?.0,
            hasSmartPreviewsFolder: opened?.3 ?? false, artifacts: media.artifacts(paths), services: media, scope: scope,
            notes: [opened?.2 ?? (opened == nil ? LightroomMediaReportText.previewsUnreadable : nil)].compactMap { $0 }
        )
    }

    func closeMedia(_ media: MediaContext?) {
        guard let media else { return }
        media.previews?.close()
        if let staged = media.stagedPreviews { media.services.files.removeStagedPreviews(staged) }
        media.scope?.end()
    }

    /// The staging folders of a window's photo commands (their artifacts are promoted, or were
    /// abandoned when a Smart Preview did not decode). A folder that is not there is fine.
    func discardMediaStaging(_ photos: [LightroomPhotoCommit], media: MediaContext?) {
        guard let media else { return }
        for photo in photos {
            try? media.artifacts.discardStaging(commandID: photo.commandID)
        }
    }

    /// The Lightroom preview (masters and virtual copies) and the Smart Preview (masters) of one
    /// offline photo, each read with its bound, validated, staged and promoted before the window's
    /// transaction (the S05 artifact order). A failure is a report note; nothing is kept then.
    func keptMedia(
        record: LightroomPhotoImportRecord, isMaster: Bool, facts: LightroomImageMediaFacts?, preview: LightroomPreviewEntryRecord?,
        context: MediaContext, commandID: CommandID, report: inout LightroomPhotoReport, token: CancellationToken
    ) async -> [LightroomMediaCommit] {
        let worker = BlockingWorker(label: "app.truongroom.lightroom-media")
        let files = context.services.files
        let validator = context.services.validator
        let artifacts = context.artifacts
        let folder = context.catalogFolder
        let catalogName = context.catalogFileName
        var kept: [LightroomMediaCommit] = []

        // Lightroom's own preview: the grid thumbnail of an offline photo (U23-4).
        if let preview, let level = preview.preferredLevel(),
           let path = LightroomMediaPaths.previewLevelPath(uuid: preview.uuid, digest: preview.digest, longDimension: level.longDimension) {
            let codec = validator.previewCodec
            let staged = try? await worker.run { () throws -> (StagedArtifact, LightroomMediaFacts) in
                let bytes = try files.readPreviewLevel(catalogFolder: folder, catalogFileName: catalogName, relativePath: path)
                let facts = try validator.previewFacts(bytes, expectedLongEdge: level.longDimension)
                return (try artifacts.stage(bytes, commandID: commandID, ordinal: 0, codec: codec), facts)
            }
            if let staged, let promoted = try? await worker.run({ try artifacts.promote(staged.0) }) {
                let facts = staged.1
                kept.append(LightroomMediaCommit(
                    kind: .lightroomPreview,
                    artifact: LightroomMediaArtifact(hash: promoted.hash, byteLength: promoted.byteLength, formatID: promoted.formatID, formatVersion: promoted.formatVersion),
                    width: facts.width, height: facts.height, longDimension: facts.longEdge, lrFileUUID: preview.uuid
                ))
                report.note(LightroomMediaReportText.previewKept)
            } else {
                report.note(LightroomMediaReportText.previewUnreadable)
            }
        } else if context.previews != nil {
            report.note(LightroomMediaReportText.previewMissing)
        }

        // The Smart Preview of a master's file: the labelled proxy (U23-3; E-SP per file).
        if isMaster, let facts, facts.hasSmartPreviewRecord, let uuid = facts.fileGlobalID {
            guard context.hasSmartPreviewsFolder, let path = LightroomMediaPaths.smartPreviewPath(uuid: uuid) else {
                report.note(LightroomMediaReportText.smartPreviewMissing)
                return kept
            }
            let codec = validator.smartPreviewCodec
            let decodeCheck = context.services.decodeCheck
            let read = (try? await worker.run { () -> SmartPreviewRead in
                do {
                    guard let bytes = try files.readSmartPreview(catalogFolder: folder, catalogFileName: catalogName, relativePath: path) else { return .missing }
                    let facts = try validator.smartPreviewFacts(bytes)
                    let artifact = try artifacts.stage(bytes, commandID: commandID, ordinal: 1, codec: codec)
                    if let decodeCheck, decodeCheck.decodedSize(of: artifact.stagingURL) == nil { return .notUsable }
                    return .staged(artifact, facts)
                } catch {
                    return .notUsable
                }
            }) ?? .notUsable
            switch read {
            case .staged(let artifact, let smartFacts):
                if let promoted = try? await worker.run({ try artifacts.promote(artifact) }) {
                    kept.append(LightroomMediaCommit(
                        kind: .smartPreview,
                        artifact: LightroomMediaArtifact(hash: promoted.hash, byteLength: promoted.byteLength, formatID: promoted.formatID,
                                                         formatVersion: promoted.formatVersion),
                        width: smartFacts.width, height: smartFacts.height, longDimension: smartFacts.longEdge, lrFileUUID: uuid
                    ))
                    report.note(LightroomMediaReportText.smartPreviewKept)
                } else {
                    report.note(LightroomMediaReportText.smartPreviewNotUsable)
                }
            case .missing:
                report.note(LightroomMediaReportText.smartPreviewMissing)
            case .notUsable:
                report.note(LightroomMediaReportText.smartPreviewNotUsable)
            }
        }
        return kept
    }
}
