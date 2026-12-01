import Foundation
import PhotoContracts
import PhotoDomain
import Synchronization

/// What Synchronize Folder found, before anything changes (the dialog shows it).
public struct FolderSyncPlan: Sendable, Identifiable {
    public let id: UUID
    public let rootID: SourceRootID
    /// The folder below the root (`""`: the root itself).
    public let folder: String
    /// The folder's display name.
    public let folderName: String
    public let summary: FolderSyncSummary
    /// The availability changes, grouped by photo (an asset's master variant).
    let marks: [VariantID: [SyncMark]]
    /// Photos whose original is missing now ("Remove missing photos", off by default): every
    /// primary location absent on disk, newly missing or already marked missing by an earlier
    /// Synchronize (review B1 major 3). The marks to write are ``marks``, a separate list.
    public let missingVariants: [VariantID]
    /// The live virtual copies of ``missingVariants`` when the folder was scanned (review B1 major 4):
    /// named in the dialog; ``FolderSyncCoordinator/apply(_:choice:showImportDialog:)`` reads them again.
    public let missingCopies: [VariantID]

    /// The relative paths of new files that are exports of this catalog (D8): listed, never imported.
    public var exportedExamples: [String] { summary.examples["exported"] ?? [] }
    public var markCount: Int { marks.values.reduce(0) { $0 + $1.count } }
}

/// The choices of the Synchronize Folder dialog (ADR-048 item 3).
public struct FolderSyncChoice: Sendable, Hashable {
    /// Import the new photos and companions (directly, with the last Add settings).
    public var importNew: Bool
    /// Mark missing, changed and returned files (on by default; availability only).
    public var markFiles: Bool
    /// "Remove missing photos from catalog": off by default; a separate, undoable Library command.
    public var removeMissing: Bool
    public var duplicatePolicy: DuplicatePolicy
    public var metadata: ImportMetadataSpec?
    public var preset: ImportPresetChoice?

    public init(
        importNew: Bool = true, markFiles: Bool = true, removeMissing: Bool = false, duplicatePolicy: DuplicatePolicy = .skipSuspectedDuplicates,
        metadata: ImportMetadataSpec? = nil, preset: ImportPresetChoice? = nil
    ) {
        self.importNew = importNew
        self.markFiles = markFiles
        self.removeMissing = removeMissing
        self.duplicatePolicy = duplicatePolicy
        self.metadata = metadata
        self.preset = preset
    }
}

/// What applying a plan did.
public struct FolderSyncResult: Sendable, Hashable {
    /// The `folder.syncMark` op (nil when nothing changed availability).
    public let markOp: LibraryOpID?
    public let marked: Int
    /// The import job of the new files (nil when nothing was imported or the user chose the dialog).
    public let importJob: JobID?
    /// The photos to remove from the catalog when the user asked for it (the Library's Remove from
    /// Catalog command runs them, one undoable op): the missing photos and, review B1 major 4, their
    /// live virtual copies (read when the plan is applied), as Remove from Catalog expands them (U20-7).
    public let removeVariants: [VariantID]
    /// Of ``removeVariants``: how many are virtual copies.
    public let removeCopies: Int
}

/// Synchronize Folder (WF-20; S19 brief 5.1; ADR-048 item 3; D7, D8).
///
/// 1. **Scan** (bounded windows; nothing changes): the folder's files on disk against the
///    catalogued files (primary locations and sidecars) under the same folder. New photos, new
///    companions, other files and links are counted; new photo candidates are hashed and checked
///    against this catalog's succeeded exports (``ExportedFileFilter``, one call before the
///    dialog counts them): an export is listed as "Exported by TruongRoom", never offered.
///    Catalogued files are missing, changed (size or time; never re-hashed silently) or back.
/// 2. **Apply**: the marks are one `folder.syncMark` Library op (availability only, V91); then the
///    import job of the new files (``ImportCoordinator/startSync(rootID:folder:duplicatePolicy:metadata:preset:)``);
///    "Remove missing photos" returns the variants for the Library's Remove from Catalog command.
/// Edits, ratings, keywords and memberships are never touched.
///
/// Review B1 (ADR-115): a catalogued file is missing only when the disk says "no such file" (or not
/// a regular file); any other read failure leaves it unreadable and undecided (minor 19). The root
/// is checked again after the scan and before the plan is applied: a root that went away is refused
/// with nothing changed (minor 19). Every absent primary file is a missing photo, even when an earlier
/// Synchronize already marked it (major 3); removing missing photos takes their live virtual copies
/// with them (major 4).
public actor FolderSyncCoordinator {
    public static let catalogPage = 500

    private let sessions: CatalogSessionController
    private let resolver: SourceRootResolver
    private let imports: ImportCoordinator
    private let fileAccess: any ImportFileAccess
    private let barriers: (any FaultBarrierHook)?
    private let worker: FileLaneClient

    public init(
        sessions: CatalogSessionController, resolver: SourceRootResolver, imports: ImportCoordinator, fileAccess: any ImportFileAccess,
        barriers: (any FaultBarrierHook)? = nil, fileLane: FileLane? = nil
    ) {
        self.sessions = sessions
        self.resolver = resolver
        self.imports = imports
        self.fileAccess = fileAccess
        self.barriers = barriers
        worker = FileLaneClient(lane: fileLane ?? FileLane(label: "app.truongroom.folder-sync", defaultClass: .fileImport), jobClass: .fileImport)
    }

    // MARK: Scan

    public func scan(rootID: SourceRootID, folder: String, token: CancellationToken) async throws -> FolderSyncPlan {
        guard folder.isEmpty || ImportPaths.isSafeRelativePath(folder) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the folder to synchronize is not a safe relative path")
        }
        guard let store = await sessions.currentStore, let importStore = store.importStore, let options = store.importOptionsStore else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot synchronize folders")
        }
        guard let root = try await importStore.sourceRoot(id: rootID) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the folder's root is not in the catalog")
        }
        let rootURL = try await resolver.url(for: rootID)
        let folderURL = folder.isEmpty ? rootURL : rootURL.appending(path: folder, directoryHint: .isDirectory)
        let exports = store.exportStore
        let access = fileAccess
        // Everything runs on the file lane in bounded windows: ≤32 files from disk, ≤500 catalogued
        // files per page; the catalog is asked through the blocking bridge (S03's discovery
        // pattern), so memory holds one window plus the counts and the marks.
        let scanned = try await worker.run { () throws -> Scanned in
            var result = Scanned()
            var newRawKeys: Set<String> = []
            var missingSeen: Set<VariantID> = []
            var companionCandidates: [(path: String, key: String, cataloguedRaw: Bool)] = []
            try access.enumerate(sourceRoot: folderURL, chunkSize: ImportLimits.windowSize, isCancelled: { token.isCancelled }) { chunk in
                let files = chunk.map {
                    DiscoveredFile(
                        relativePath: FolderSyncDiff.rootRelative($0.relativePath, inFolder: folder), byteLength: $0.byteLength,
                        modificationNanoseconds: $0.modificationNanoseconds, fileClass: $0.fileClass
                    )
                }
                let known = try Self.blocking { try await options.cataloguedKeys(rootID: rootID, among: files.map(\.relativePath)) }
                var candidates: [ExportedFileCandidate] = []
                for file in files where !known.contains(FolderSyncDiff.key(file.relativePath)) {
                    let name = (file.relativePath as NSString).lastPathComponent
                    switch file.fileClass {
                    case .symlink:
                        result.summary.symbolicLinks += 1
                        result.summary.note(file.relativePath, as: "symbolicLinks")
                    case .other:
                        result.summary.nonPhotos += 1
                        result.summary.note(file.relativePath, as: "nonPhotos")
                    case .raw, .rendered, .sidecar:
                        if file.fileClass == .raw, let key = ImportPairing.pairKey(relativePath: file.relativePath) { newRawKeys.insert(key) }
                        if ImportPairing.companionKind(fileName: name, fileClass: file.fileClass) != nil,
                           let key = ImportPairing.pairKey(relativePath: file.relativePath) {
                            // Batch B1-H (S21d × S19d): an export written beside its original ("same folder
                            // as original": IMG_1.jpg beside IMG_1.CR3) has a companion's name. It is this
                            // catalog's own export (D8), never a companion: listed as exported, not offered.
                            if file.fileClass == .rendered, let exports {
                                let url = rootURL.appending(path: file.relativePath, directoryHint: .notDirectory)
                                if let facts = try? access.readFacts(of: url, hashContent: true, isCancelled: { token.isCancelled }),
                                   let hash = facts.contentHash {
                                    let candidate = ExportedFileCandidate(
                                        sourceRootID: rootID, relativePath: file.relativePath, byteCount: facts.byteLength, contentHash: hash
                                    )
                                    let isExport = try Self.blocking { try await !ExportedFileFilter(store: exports).partition([candidate]).exported.isEmpty }
                                    if isExport {
                                        result.summary.exported += 1
                                        result.summary.note(file.relativePath, as: "exported")
                                        continue
                                    }
                                }
                            }
                            let siblings = ImportPairing.rawSiblingCandidates(of: file.relativePath)
                            let known = try Self.blocking { try await options.cataloguedRawSiblings(rootID: rootID, candidates: siblings) }
                            // Batch B1-H (decision 3): the companion of a photo that was removed from the catalog
                            // is listed as such; it is not attached and not offered as a photo. (With several
                            // RAWs of the stem the import decides by the files' metadata, decision 8.)
                            if !known.isEmpty, known.allSatisfy(\.removed), !newRawKeys.contains(key) {
                                result.summary.removedPhotoCompanions += 1
                                result.summary.note(file.relativePath, as: "removedPhotoCompanions")
                                continue
                            }
                            companionCandidates.append((file.relativePath, key, !known.isEmpty))
                            continue
                        }
                        if file.fileClass == .sidecar {
                            result.summary.nonPhotos += 1
                            result.summary.note(file.relativePath, as: "nonPhotos")
                            continue
                        }
                        // A new photo: hashed once for the exported-file check (D8).
                        let url = rootURL.appending(path: file.relativePath, directoryHint: .notDirectory)
                        if exports != nil, let facts = try? access.readFacts(of: url, hashContent: true, isCancelled: { token.isCancelled }),
                           let hash = facts.contentHash {
                            candidates.append(ExportedFileCandidate(
                                sourceRootID: rootID, relativePath: file.relativePath, byteCount: facts.byteLength, contentHash: hash
                            ))
                        } else {
                            result.summary.newPhotos += 1
                            result.summary.note(file.relativePath, as: "newPhotos")
                        }
                    }
                }
                if let exports, !candidates.isEmpty {
                    let window = candidates
                    let split = try Self.blocking { try await ExportedFileFilter(store: exports).partition(window) }
                    result.summary.newPhotos += split.newPhotos.count
                    for candidate in split.newPhotos { result.summary.note(candidate.relativePath, as: "newPhotos") }
                    result.summary.exported += split.exported.count
                    for candidate in split.exported { result.summary.note(candidate.relativePath, as: "exported") }
                }
            }
            for candidate in companionCandidates {
                if candidate.cataloguedRaw || newRawKeys.contains(candidate.key) {
                    result.summary.newCompanions += 1
                    result.summary.note(candidate.path, as: "newCompanions")
                } else if ImportPairing.companionKind(fileName: (candidate.path as NSString).lastPathComponent, fileClass: .rendered) != nil {
                    result.summary.newPhotos += 1
                    result.summary.note(candidate.path, as: "newPhotos")
                } else {
                    result.summary.nonPhotos += 1
                    result.summary.note(candidate.path, as: "nonPhotos")
                }
            }

            // Catalog → disk: every catalogued file under the folder, in pages of ≤500.
            var after: String?
            while true {
                if token.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "synchronization cancelled") }
                let cursor = after
                let page = try Self.blocking {
                    try await options.syncCatalogEntries(rootID: rootID, folder: folder, after: cursor, limit: Self.catalogPage)
                }
                guard !page.isEmpty else { break }
                for entry in page {
                    let url = rootURL.appending(path: entry.relativePath, directoryHint: .notDirectory)
                    let disk: FolderSyncDiff.DiskState
                    do {
                        let facts = try access.readFacts(of: url, hashContent: false, isCancelled: { token.isCancelled })
                        disk = .file(size: facts.byteLength, modificationNanoseconds: facts.modificationNanoseconds)
                    } catch let error as PhotoError where error.code == .cancelled {
                        throw error
                    } catch let error as PhotoError {
                        // Review B1 minor 19: only "no such file" is absent; permission, I/O and other
                        // failures are unreadable (never missing, never removed).
                        disk = FolderSyncDiff.diskState(readError: error)
                    } catch {
                        disk = .unreadable
                    }
                    guard let current = FolderSyncDiff.currentAvailability(for: entry, disk: disk) else {
                        result.summary.unreadable += 1
                        result.summary.note(entry.relativePath, as: "unreadable")
                        continue
                    }
                    // Review B1 major 3: a mark is written only when the availability changes, but a file
                    // already marked missing is still a missing photo (Remove missing photos needs it).
                    let needsMark = current != entry.availability
                    if needsMark {
                        result.marks[entry.variantID, default: []].append(SyncMark(reference: entry.reference, before: entry.availability, after: current))
                    }
                    switch current {
                    case .missing:
                        result.summary.missing += 1
                        result.summary.note(entry.relativePath, as: "missing")
                        if !needsMark { result.summary.alreadyMissing += 1 }
                        if !entry.isSidecar, missingSeen.insert(entry.variantID).inserted { result.missingVariants.append(entry.variantID) }
                    case .changed:
                        guard needsMark else { break }
                        result.summary.changed += 1
                        result.summary.note(entry.relativePath, as: "changed")
                    case .available:
                        guard needsMark else { break }
                        result.summary.restored += 1
                        result.summary.note(entry.relativePath, as: "restored")
                    case .offline:
                        break
                    }
                }
                after = page.last?.relativePath
                if page.count < Self.catalogPage { break }
            }
            // Review B1 minor 19: a volume that went away during the scan answers "no such file" for
            // every remaining file. Such a scan is refused here, never shown as missing photos.
            guard Self.rootIsReachable(access, rootURL: rootURL) else { throw Self.rootUnavailable() }
            return result
        }
        // Review B1 major 4: the missing photos' live virtual copies, named in the dialog.
        var missingCopies: [VariantID] = []
        if !scanned.missingVariants.isEmpty, let variants = store.variantStackStore {
            missingCopies = try await variants.liveCopies(ofMasters: scanned.missingVariants)
        }
        let name = folder.isEmpty ? root.displayName : (folder as NSString).lastPathComponent
        return FolderSyncPlan(
            id: UUID(), rootID: rootID, folder: folder, folderName: name, summary: scanned.summary, marks: scanned.marks,
            missingVariants: scanned.missingVariants, missingCopies: missingCopies
        )
    }

    /// Review B1 minor 19: the root folder is still where it was resolved (a folder there, not "no
    /// such file"). A disconnected volume's root is absent, so its files are never taken as missing.
    static func rootIsReachable(_ access: any ImportFileAccess, rootURL: URL) -> Bool {
        let name = rootURL.lastPathComponent
        guard ImportPaths.isSafeRelativePath(name) else { return false }
        return (try? access.occupancy(root: rootURL.deletingLastPathComponent(), relativePath: name)) == .other
    }

    static let rootUnavailableDiagnostic = "the synchronized folder's root is no longer reachable; nothing was changed"

    /// The refusal when the root went away (the dialog says to reconnect the volume; nothing changed).
    static func rootUnavailable() -> PhotoError {
        PhotoError(.sourceUnavailable, safeDiagnostic: rootUnavailableDiagnostic)
    }

    /// True for the refusal of a scan or an apply whose root went away: it is thrown before anything
    /// changes, so the dialog can say that nothing was changed (review B1 minor 19).
    public static func isRootUnavailable(_ error: any Error) -> Bool {
        guard let typed = error as? PhotoError else { return false }
        return typed.code == .sourceUnavailable && typed.safeDiagnostic == rootUnavailableDiagnostic
    }

    /// The scan's accumulated answer (built on the file lane).
    struct Scanned: Sendable {
        var summary = FolderSyncSummary()
        var marks: [VariantID: [SyncMark]] = [:]
        var missingVariants: [VariantID] = []
    }

    /// One async catalog step from blocking file-lane code (S03's discovery bridge).
    static func blocking<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let box = Mutex<T?>(nil)
        try BlockingBridge.wait {
            let value = try await body()
            box.withLock { $0 = value }
        }
        guard let value = box.withLock({ $0 }) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a catalog step returned nothing")
        }
        return value
    }

    // MARK: Apply

    struct MarkIntent: Encodable {
        struct Item: Encodable {
            let index: Int
            let variant: VariantID
        }

        struct Mark: Encodable {
            let after: LocationAvailability
            let before: LocationAvailability
            let id: UUID
            let item: Int
            let kind: String
        }

        let action = LibraryOpKind.folderSyncMark
        let chunk: LibraryOpIntents.Chunk
        let folder: String
        let items: [Item]
        let label: String
        let marks: [Mark]
        let op: LibraryOpID
        let payload: LibraryOpPayload
        let root: SourceRootID
        let targetCount: Int
    }

    /// The `folder.syncMark` op's chunks (≤500 photos each, one header).
    static func markChunks(_ plan: FolderSyncPlan, opID: LibraryOpID) throws(PhotoError) -> [LibraryOpChunk] {
        let variants = plan.marks.keys.sorted { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }
        guard !variants.isEmpty else { return [] }
        let size = LibraryOpLimits.maximumChunkSize
        let count = (variants.count + size - 1) / size
        var payload = LibraryOpPayload(chunks: count)
        payload.chunks = count
        let label = LibraryOpLabels.bounded("Synchronize Folder \(LibraryOpLabels.quoted(plan.folderName)) (\(plan.markCount) \(plan.markCount == 1 ? "file" : "files"))")
        let header = LibraryOpHeader(opID: opID, kind: LibraryOpKind.folderSyncMark, payload: payload, targetCount: variants.count, sourceOpID: nil, label: label)
        var chunks: [LibraryOpChunk] = []
        for index in 0..<count {
            let slice = Array(variants.enumerated())[(index * size)..<min((index + 1) * size, variants.count)]
            var marks: [MarkIntent.Mark] = []
            for (offset, variant) in slice {
                for mark in plan.marks[variant] ?? [] {
                    marks.append(MarkIntent.Mark(after: mark.after, before: mark.before, id: mark.id, item: offset, kind: mark.kind))
                }
            }
            let intent = try CanonicalJSON.encode(MarkIntent(
                chunk: .init(count: count, index: index), folder: plan.folder,
                items: slice.map { MarkIntent.Item(index: $0.offset, variant: $0.element) }, label: label, marks: marks, op: opID, payload: payload,
                root: plan.rootID, targetCount: variants.count
            ))
            chunks.append(LibraryOpChunk(
                commandID: CommandID(), intent: intent, header: header, chunkIndex: index,
                targets: slice.map { LibraryOpTarget(itemIndex: $0.offset, variantID: $0.element) }
            ))
        }
        return chunks
    }

    /// Applies a confirmed plan: the marks (one op), then the import of the new files unless
    /// `showImportDialog` (the app opens the import sheet for this folder instead).
    public func apply(_ plan: FolderSyncPlan, choice: FolderSyncChoice, showImportDialog: Bool) async throws -> FolderSyncResult {
        try await sessions.requireWritableSession(for: "synchronize")
        guard let store = await sessions.currentStore, let collections = store.collectionStore else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot synchronize folders")
        }
        // Review B1 minor 19: the root is checked again before anything changes. A volume that was
        // disconnected after the scan is refused: no mark is written and no photo is removed.
        let rootURL = try await resolver.url(for: plan.rootID)
        let access = fileAccess
        guard try await worker.run({ Self.rootIsReachable(access, rootURL: rootURL) }) else { throw Self.rootUnavailable() }
        // Review B1 major 4: Remove missing photos takes the masters' live virtual copies with them,
        // read now (a copy made after the scan goes too), before any mark is written, so a failed
        // read changes nothing.
        var removeVariants: [VariantID] = []
        var removeCopies = 0
        if choice.removeMissing, !plan.missingVariants.isEmpty {
            var copies: [VariantID] = []
            if let variants = store.variantStackStore {
                copies = try await variants.liveCopies(ofMasters: plan.missingVariants)
            }
            removeVariants = plan.missingVariants + copies
            removeCopies = copies.count
        }
        var markOp: LibraryOpID?
        let opID = LibraryOpID()
        let chunks = choice.markFiles ? try Self.markChunks(plan, opID: opID) : []
        for chunk in chunks {
            barriers?.reach(.l1)
            _ = try await collections.commitLibraryOpChunk(chunk)
            barriers?.reach(.l3)
            markOp = opID
        }
        if let barriers { _ = try? await worker.run { barriers.reach(.s2) } }
        var job: JobID?
        if choice.importNew, !showImportDialog, plan.summary.newPhotos + plan.summary.newCompanions > 0 {
            job = try await imports.startSync(
                rootID: plan.rootID, folder: plan.folder, duplicatePolicy: choice.duplicatePolicy, metadata: choice.metadata, preset: choice.preset
            )
        }
        return FolderSyncResult(
            markOp: markOp, marked: choice.markFiles ? plan.markCount : 0, importJob: job,
            removeVariants: removeVariants, removeCopies: removeCopies
        )
    }
}
