import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// The intents of folder commands (sorted-key JSON). Relative folder paths are catalog data (the
/// catalog stores them in `asset_locations`); no absolute path ever appears.
enum FolderIntents {
    struct Begin: Encodable {
        let action: String
        let folderOp: FolderOpID
        let from: String
        let root: SourceRootID
        let to: String
    }

    struct Finish: Encodable {
        let action = "folder.finish"
        let folderOp: FolderOpID
        let rewrites: Int
        /// SHA-256 over the rewrite list (location ID, new key, new path, in order).
        let rewritesDigest: String
        let state: FolderOpState
        /// S19d: the sidecars that move too (omitted when there are none, so the bytes of a folder
        /// without sidecars are S19b's).
        var sidecarRewrites: Int? = nil
        var sidecarRewritesDigest: String? = nil
    }

    struct Relocate: Encodable {
        let action = "folder.relocate"
        let folder: String
        let newFolder: String?
        let newRoot: Bool
        let relocation: String
        let rewrites: Int
        let rewritesDigest: String
        let root: SourceRootID
        var sidecarRewrites: Int? = nil
        var sidecarRewritesDigest: String? = nil
    }

    /// S19d: SHA-256 over the sidecar rewrite list (sidecar ID, new key, new path, in order).
    static func digest(_ rewrites: [FolderSidecarRewrite], digester: any ContentDigester) -> String {
        var data = Data()
        for rewrite in rewrites {
            data.append(contentsOf: rewrite.sidecarID.networkOrderBytes)
            data.append(contentsOf: rewrite.locationKey.bytes)
            data.append(contentsOf: Array(rewrite.relativePath.utf8))
            data.append(0)
        }
        return digester.sha256(of: data).hex
    }

    static func digest(_ rewrites: [FolderLocationRewrite], digester: any ContentDigester) -> String {
        var data = Data()
        for rewrite in rewrites {
            data.append(contentsOf: rewrite.locationID.networkOrderBytes)
            data.append(contentsOf: rewrite.locationKey.bytes)
            data.append(contentsOf: Array(rewrite.relativePath.utf8))
            data.append(0)
        }
        return digester.sha256(of: data).hex
    }
}

/// What an in-app folder command did.
public enum FolderCommandOutcome: Sendable, Hashable {
    /// Disk and catalog both name the new path (`relativePath` of the folder).
    case completed(String)
    /// Nothing changed; the reason says why.
    case refused(FolderOperationRefusal)
    /// Something failed after the journal row was written. The journal was reconciled to a final
    /// state when possible; the message says what the user should know.
    case failed(String)
}

/// What Locate Missing Folder found at the chosen place, before anything changes.
public struct RelocationPlan: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let rootID: SourceRootID
    /// The missing folder (relative to the root; `""`: the root folder itself).
    public let folder: String
    /// Where its files are now, inside the same root; nil when the whole root moved.
    public let newFolder: String?
    /// The display name of the chosen folder.
    public let chosenName: String
    public let total: Int
    /// Files found at the new place with the recorded size and SHA-256.
    public let matched: Int
    /// The first files not found there, and how many in all.
    public let missingExamples: [String]
    public let missingCount: Int
    /// The first files found with another size or content, and how many in all.
    public let differentExamples: [String]
    public let differentCount: Int
    let rewrites: [FolderLocationRewrite]
    /// S19d: sidecars found at the new place with their recorded size and SHA-256.
    var sidecarRewrites: [FolderSidecarRewrite] = []
    let newRoot: FolderRelocation.NewRoot?
    let chosenURL: URL

    public var isComplete: Bool { matched == total }
}

/// The Folders panel on the main actor (S19b; S19 brief sections 4 and 5.1–5.2): the tree with
/// counts, the journaled rename, move and new subfolder, the reconciliation of an interrupted
/// operation at open, and Locate Missing Folder.
///
/// A folder command is three steps, each durable before the next (see ``FolderJournalRule``):
/// the `pending` journal row, the disk step (an exclusive rename or mkdir, off the main actor),
/// then the catalog step in one transaction. A crash anywhere is reconciled at the next open from
/// the journal row and what the disk shows; nothing is deleted, merged or guessed.
///
/// Everything stays inside a catalogued root. A root imported with Add is read-only for the app
/// until the user chooses it once (``grantWriteAccess(root:chosen:)``); the root folder itself is
/// never renamed from here (its parent was never granted).
@MainActor
@Observable
public final class FoldersController {
    public struct Services: Sendable {
        public let files: any FolderFileAccess
        public let sourceAccess: any SourceAccess
        public let digester: any ContentDigester
        public let barriers: (any FaultBarrierHook)?

        public init(files: any FolderFileAccess, sourceAccess: any SourceAccess, digester: any ContentDigester, barriers: (any FaultBarrierHook)? = nil) {
            self.files = files
            self.sourceAccess = sourceAccess
            self.digester = digester
            self.barriers = barriers
        }
    }

    /// Ledger events for UI-test evidence (the app writes them only under the UI-test guard).
    public enum Event: Sendable {
        case began(opID: FolderOpID, kind: String, sequence: Int64)
        case diskDone(opID: FolderOpID, kind: String)
        case finished(opID: FolderOpID, kind: String, state: String, sequence: Int64, rewritten: Int, reconciled: Bool)
        case refused(kind: String, reason: String)
        case failed(opID: FolderOpID?, kind: String, code: PhotoErrorCode, diagnostic: String)
        case relocated(root: SourceRootID, sequence: Int64, rewritten: Int, newRoot: Bool)
    }

    /// How many folders of a root are checked on disk per refresh (a larger tree shows the rest
    /// without a "missing" mark until it is opened as a source).
    public nonisolated static let maximumCheckedFolders = 5000

    // MARK: Observable state

    public private(set) var snapshot = FoldersSnapshot.empty
    /// Roots whose folder could not be reached (an unmounted volume, a deleted folder).
    public private(set) var unavailableRoots: Set<SourceRootID> = []
    /// Folders the catalog names that are not on disk now.
    public private(set) var missingFolders: [SourceRootID: Set<String>] = [:]
    /// "Renaming folder…" while a command runs.
    public private(set) var busy: String?
    public private(set) var notice: String?
    /// `idle`, `completed op=<uuid> seq=<n> rewritten=<n>`, `rolledBack op=…`, `conflict op=…`,
    /// `refused <reason>` or `failed <code>` (the UI tests read it).
    public private(set) var lastOutcome = "idle"
    public private(set) var isWritable = false
    public private(set) var revision = 0
    /// The open catalog's tree was read at least once (a restored source can be checked).
    public private(set) var isLoaded = false
    /// Locate Missing Folder: files checked so far, of how many.
    public private(set) var relocationProgress: (checked: Int, total: Int)?

    // MARK: Callbacks

    @ObservationIgnored public var onEvent: ((Event) -> Void)?
    /// Catalogued paths changed (the grid's descriptors and Develop's source are read again).
    @ObservationIgnored public var onLocationsChanged: (() -> Void)?
    /// What else is running that reads the folders ("An import"), or nil.
    @ObservationIgnored public var activity: (() -> String?)?

    // MARK: Private state

    @ObservationIgnored private let services: Services
    @ObservationIgnored private let resolver: SourceRootResolver
    @ObservationIgnored private let worker = BlockingWorker(label: "app.truongroom.folders")
    @ObservationIgnored private var store: (any FolderStore)?
    @ObservationIgnored private var epoch = 0
    /// Folders the user chose in this session to allow changes inside a read-only root.
    @ObservationIgnored private var grants: [SourceRootID: URL] = [:]
    @ObservationIgnored private let relocationCancelled = LockedState(false)
    @ObservationIgnored private var working = false
    @ObservationIgnored private var refreshScheduled = false

    public init(services: Services, resolver: SourceRootResolver) {
        self.services = services
        self.resolver = resolver
    }

    // MARK: Catalog lifecycle

    /// The open catalog changed. A writable catalog first reconciles journal rows a crash left
    /// `pending`, then shows the tree.
    public func catalogChanged(store: (any FolderStore)?, writable: Bool) {
        epoch += 1
        self.store = store
        isWritable = writable && store != nil
        snapshot = .empty
        unavailableRoots = []
        missingFolders = [:]
        grants = [:]
        busy = nil
        notice = nil
        lastOutcome = "idle"
        relocationProgress = nil
        working = false
        isLoaded = false
        revision += 1
        guard store != nil else { return }
        let epoch = self.epoch
        Task { [weak self] in
            guard let self else { return }
            if self.isWritable { await self.reconcilePending(epoch: epoch) }
            await self.reload(epoch: epoch)
        }
    }

    /// Re-reads the tree (after an import, a Remove from Catalog or a folder command).
    public func refresh() {
        let epoch = self.epoch
        Task { [weak self] in await self?.reload(epoch: epoch) }
    }

    /// A debounced ``refresh()`` (import chunks arrive in bursts): at most one re-read per second.
    public func scheduleRefresh() {
        guard !refreshScheduled, store != nil else { return }
        refreshScheduled = true
        let epoch = self.epoch
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            self.refreshScheduled = false
            await self.reload(epoch: epoch)
        }
    }

    public func dismissNotice() {
        notice = nil
    }

    /// Shows a note in the panel (a refused Locate Missing Folder, for example).
    public func showNotice(_ text: String) {
        notice = text
    }

    /// The folder's URL for Show in Finder and as a panel's starting folder, or nil when its root
    /// cannot be reached.
    public func folderURL(root rootID: SourceRootID, path: String) async -> URL? {
        guard FolderPaths.isValidFolderPath(path), let url = try? await resolver.url(for: rootID) else { return nil }
        return path.isEmpty ? url : url.appending(path: path, directoryHint: .isDirectory)
    }

    /// Waits for a running folder command (catalog close, quit). False when the timeout passed.
    public func drain(timeout: Duration = .seconds(120)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while working {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    private func reload(epoch: Int) async {
        guard let store, epoch == self.epoch else { return }
        guard let read = try? await store.foldersSnapshot(), epoch == self.epoch else { return }
        snapshot = read
        isLoaded = true
        revision += 1
        // Which roots and folders are on disk now (off the main actor; bounded per root).
        var unavailable = Set<SourceRootID>()
        var missing: [SourceRootID: Set<String>] = [:]
        let files = services.files
        for root in read.roots {
            guard let url = try? await resolver.url(for: root.rootID) else {
                unavailable.insert(root.rootID)
                continue
            }
            let paths = Array(root.tree.allPaths.prefix(Self.maximumCheckedFolders))
            let absent = (try? await worker.run { () -> [String] in
                var result: [String] = []
                for path in paths where (try? files.entryState(root: url, relativePath: path)) != .folder { result.append(path) }
                return result
            }) ?? []
            guard epoch == self.epoch else { return }
            if absent.contains("") {
                unavailable.insert(root.rootID)
            } else if !absent.isEmpty {
                missing[root.rootID] = Set(absent)
            }
        }
        guard epoch == self.epoch else { return }
        unavailableRoots = unavailable
        missingFolders = missing
        revision += 1
    }

    // MARK: Write access

    /// True when a folder command in this root first needs the user to choose the root folder.
    public func needsWriteGrant(_ rootID: SourceRootID) -> Bool {
        guard let root = snapshot.root(rootID) else { return false }
        return root.readOnly && grants[rootID] == nil
    }

    /// The user chose a folder in a panel to allow changes inside a root: accepted only when it
    /// is that root's folder itself.
    public func grantWriteAccess(root rootID: SourceRootID, chosen: URL) async -> Bool {
        guard let url = try? await resolver.url(for: rootID) else { return false }
        let files = services.files
        let same = (try? await worker.run { files.isSameFolder(chosen, url) }) ?? false
        if same { grants[rootID] = chosen }
        return same
    }

    private func operatingURL(_ rootID: SourceRootID) async -> Result<URL, FolderOperationRefusal> {
        guard let root = snapshot.root(rootID) else { return .failure(.rootUnavailable) }
        if let granted = grants[rootID] { return .success(granted) }
        guard !root.readOnly else { return .failure(.needsWriteAccess) }
        guard let url = try? await resolver.url(for: rootID) else { return .failure(.rootUnavailable) }
        return .success(url)
    }

    // MARK: Commands

    /// Renames a folder in place (the same parent).
    public func rename(root: SourceRootID, path: String, to rawName: String) async -> FolderCommandOutcome {
        guard !path.isEmpty else { return refuse(.rename, .rootFolder) }
        switch FolderPaths.validatedName(rawName) {
        case .failure(let problem):
            return refuse(.rename, .invalidName(problem))
        case .success(let name):
            let target = FolderPaths.join(FolderPaths.parent(of: path), name)
            guard !target.utf8.elementsEqual(path.utf8) else { return .completed(path) }
            // ADR-115 area review finding 20: the typed name is trimmed and made NFC, so the stored
            // name is compared the same way. An NFD-stored name (a folder made in Finder) or one
            // with a trailing space, confirmed unchanged, is not renamed on disk. A case-only
            // change still differs here and is renamed.
            if case .success(let stored) = FolderPaths.validatedName(FolderPaths.lastComponent(of: path)),
               stored.utf8.elementsEqual(name.utf8) {
                return .completed(path)
            }
            return await perform(.rename, root: root, from: path, to: target)
        }
    }

    /// Moves a folder under another folder of the same root (`""`: the root folder).
    public func move(root: SourceRootID, path: String, toParent parent: String) async -> FolderCommandOutcome {
        guard !path.isEmpty else { return refuse(.move, .rootFolder) }
        guard FolderPaths.isValidFolderPath(parent) else { return refuse(.move, .unsafePath) }
        guard !FolderPaths.isSameOrInside(parent, folder: path) else { return refuse(.move, .intoItself) }
        let target = FolderPaths.join(parent, FolderPaths.lastComponent(of: path))
        guard !target.utf8.elementsEqual(path.utf8) else { return .completed(path) }
        return await perform(.move, root: root, from: path, to: target)
    }

    /// Creates a new, empty subfolder of `parent` (`""`: directly in the root folder).
    public func newSubfolder(root: SourceRootID, parent: String, name rawName: String) async -> FolderCommandOutcome {
        guard FolderPaths.isValidFolderPath(parent) else { return refuse(.create, .unsafePath) }
        switch FolderPaths.validatedName(rawName) {
        case .failure(let problem): return refuse(.create, .invalidName(problem))
        case .success(let name): return await perform(.create, root: root, from: "", to: FolderPaths.join(parent, name))
        }
    }

    private func refuse(_ kind: FolderOpKind, _ refusal: FolderOperationRefusal) -> FolderCommandOutcome {
        onEvent?(.refused(kind: kind.commandKind, reason: Self.reasonName(refusal)))
        lastOutcome = "refused \(Self.reasonName(refusal))"
        return .refused(refusal)
    }

    /// A short, path-free name of a refusal (ledgers, `lastOutcome`, the test host).
    public nonisolated static func reasonName(_ refusal: FolderOperationRefusal) -> String {
        switch refusal {
        case .rootFolder: "rootFolder"
        case .invalidName: "invalidName"
        case .unsafePath: "unsafePath"
        case .sourceMissing: "sourceMissing"
        case .sourceNotAFolder: "sourceNotAFolder"
        case .targetExists: "targetExists"
        case .targetParentMissing: "targetParentMissing"
        case .intoItself: "intoItself"
        case .symbolicLink: "symbolicLink"
        case .differentVolume: "differentVolume"
        case .needsWriteAccess: "needsWriteAccess"
        case .pendingOperation: "pendingOperation"
        case .busy: "busy"
        case .readOnlyCatalog: "readOnlyCatalog"
        case .rootUnavailable: "rootUnavailable"
        }
    }

    private func perform(_ kind: FolderOpKind, root rootID: SourceRootID, from: String, to: String) async -> FolderCommandOutcome {
        guard let store, isWritable else { return refuse(kind, .readOnlyCatalog) }
        if let what = activity?() { return refuse(kind, .busy(what)) }
        guard !working else { return refuse(kind, .busy("Another folder change")) }
        let epoch = self.epoch
        working = true
        busy = kind == .create ? "Creating folder…" : (kind == .rename ? "Renaming folder…" : "Moving folder…")
        defer {
            if epoch == self.epoch {
                working = false
                busy = nil
            }
        }
        let url: URL
        switch await operatingURL(rootID) {
        case .failure(let refusal): return refuse(kind, refusal)
        case .success(let value): url = value
        }
        guard let pending = try? await store.pendingFolderOps(), !pending.contains(where: { $0.rootID == rootID }) else {
            return refuse(kind, .pendingOperation)
        }
        let files = services.files
        let barriers = services.barriers
        // Checked on disk before the journal row exists: a refusal here changes nothing.
        let checked: FolderOperationRefusal?
        do {
            checked = try await worker.run { () -> FolderOperationRefusal? in
                kind == .create ? files.preflightCreate(root: url, relativePath: to) : files.preflightRename(root: url, from: from, to: to)
            }
        } catch {
            return refuse(kind, .rootUnavailable)
        }
        if let checked { return refuse(kind, checked) }

        // 1. The journal row.
        let opID = FolderOpID()
        do {
            let intent = try CanonicalJSON.encode(FolderIntents.Begin(action: kind.commandKind, folderOp: opID, from: from, root: rootID, to: to))
            let begun = try await store.beginFolderOp(FolderOpBegin(
                commandID: CommandID(), intent: intent, folderOpID: opID, kind: kind, rootID: rootID, fromPath: from, toPath: to
            ))
            onEvent?(.began(opID: opID, kind: kind.commandKind, sequence: begun.sequence))
        } catch {
            return failed(kind, opID: nil, error, message: "The folder was not changed: the catalog could not record the change.")
        }
        let op = FolderOpRecord(id: opID, kind: kind, rootID: rootID, fromPath: from, toPath: to, state: .pending, affectedCount: 0, sequence: 0)

        // 2. The disk step (off the main actor). F0 before it, F1 right after rename(2) or mkdir.
        let stepHappened = LockedState(false)
        do {
            try await worker.run {
                barriers?.reach(.f0)
                if kind == .create {
                    try files.createFolder(root: url, relativePath: to, afterCreate: {
                        stepHappened.withLock { $0 = true }
                        barriers?.reach(.f1)
                    })
                } else {
                    try files.rename(root: url, from: from, to: to, afterRename: {
                        stepHappened.withLock { $0 = true }
                        barriers?.reach(.f1)
                    })
                }
            }
            onEvent?(.diskDone(opID: opID, kind: kind.commandKind))
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.ioFailure, safeDiagnostic: "folder disk step failed")
            // A step that failed before rename(2) or mkdir returned changed nothing: the row is
            // `rolledBack`, whatever else is on disk (a target someone else made is not ours).
            // After it returned (a failed flush), the disk decides.
            let state = await reconcile(op, url: url, reconciled: false, known: stepHappened.withLock { $0 } ? nil : .rolledBack)
            if state == .completed {
                // The rename happened and the catalog followed; only the folder's flush failed.
                await reload(epoch: epoch)
                onLocationsChanged?()
                notice = "The folder was changed, but the disk did not confirm it (\(typed.code.rawValue)). Check it after the next restart."
                return .completed(to)
            }
            if typed.code == .permissionDenied, state == .rolledBack {
                grants[rootID] = nil
                return refuse(kind, .needsWriteAccess)
            }
            if typed.detail == .targetExists, state == .rolledBack { return refuse(kind, .targetExists) }
            return failed(kind, opID: opID, typed, message: state == .rolledBack
                ? "The folder was not changed (\(typed.code.rawValue))."
                : "The folder change could not be finished; nothing was removed. Check the folder in Finder.")
        }

        // 3. The catalog step.
        let state = await reconcile(op, url: url, reconciled: false)
        if let barriers { _ = try? await worker.run { barriers.reach(.f3) } }
        await reload(epoch: epoch)
        if state == .completed {
            onLocationsChanged?()
            return .completed(to)
        }
        notice = "The folder changed on disk, but the catalog could not follow yet. It is finished at the next start."
        return .failed(notice ?? "")
    }

    private func failed(_ kind: FolderOpKind, opID: FolderOpID?, _ error: any Error, message: String) -> FolderCommandOutcome {
        let typed = (error as? PhotoError) ?? PhotoError(.ioFailure, safeDiagnostic: "folder command failed")
        onEvent?(.failed(opID: opID, kind: kind.commandKind, code: typed.code, diagnostic: typed.safeDiagnostic))
        lastOutcome = "failed \(typed.code.rawValue)"
        notice = message
        return .failed(message)
    }

    // MARK: Reconciliation

    /// Journal rows a crash left `pending` (at most one per root), settled before the tree shows.
    private func reconcilePending(epoch: Int) async {
        guard let store, let pending = try? await store.pendingFolderOps(), epoch == self.epoch else { return }
        var settled = false
        for op in pending {
            guard epoch == self.epoch else { return }
            // Read access is enough: the disk is only looked at, and the catalog follows it.
            guard let url = try? await resolver.url(for: op.rootID) else {
                notice = "A folder change was interrupted and its volume is not available. It is checked again at the next start."
                continue
            }
            let state = await reconcile(op, url: url, reconciled: true)
            settled = settled || state != nil
            if state == .conflict {
                notice = "A folder change was interrupted and could not be finished: both the old and the new folder exist, or neither. "
                    + "Nothing was touched. Check the folder in Finder, then use Locate Missing Folder… if photos show as missing."
            }
        }
        if settled { onLocationsChanged?() }
    }

    /// Looks at the disk, decides (``FolderJournalRule``; or takes `known`, when this process
    /// saw the disk step fail before it changed anything) and commits the journal row's final
    /// state with the catalog step. Returns the state, or nil when the catalog could not be written
    /// (the row stays `pending` and is reconciled at the next open).
    private func reconcile(_ op: FolderOpRecord, url: URL, reconciled: Bool, known: FolderOpState? = nil) async -> FolderOpState? {
        guard let store else { return nil }
        let files = services.files
        do {
            let decision: FolderOpState
            if let known {
                decision = known
            } else {
                let disk = try await worker.run { () -> FolderDiskState in
                    // Exact spellings: on a case-insensitive volume a case-only rename ("trip" to
                    // "Trip") would otherwise show both paths before and after it (a conflict).
                    let to = try files.exactEntryState(root: url, relativePath: op.toPath) == .folder
                    let from = try op.kind == .create ? false : files.exactEntryState(root: url, relativePath: op.fromPath) == .folder
                    return FolderDiskState(fromExists: from, toExists: to)
                }
                decision = FolderJournalRule.decide(op.kind, disk: disk)
            }
            var rewrites: [FolderLocationRewrite] = []
            var sidecarRewrites: [FolderSidecarRewrite] = []
            if decision == .completed, op.kind != .create {
                let locations = try await store.folderLocations(root: op.rootID, folder: op.fromPath)
                rewrites = try await worker.run {
                    try locations.map { location in
                        guard let path = FolderPaths.rewritten(location.relativePath, from: op.fromPath, to: op.toPath) else {
                            throw PhotoError(.integrityFailure, safeDiagnostic: "a location is not inside the renamed folder")
                        }
                        // The key of the file as the volume reports it now; a file that is not on
                        // disk gets the key derived from the root's path.
                        let key = try files.fileFacts(root: url, relativePath: path, hashContent: false, isCancelled: { false })?.locationKey
                            ?? files.derivedLocationKey(root: url, relativePath: path)
                        return FolderLocationRewrite(locationID: location.locationID, relativePath: path, locationKey: key)
                    }
                }
                // S19d: the sidecars (RAW companions, XMP/THM) under the folder move with it.
                let sidecars = try await store.folderSidecars(root: op.rootID, folder: op.fromPath)
                sidecarRewrites = try await worker.run {
                    try sidecars.map { sidecar in
                        guard let path = FolderPaths.rewritten(sidecar.relativePath, from: op.fromPath, to: op.toPath) else {
                            throw PhotoError(.integrityFailure, safeDiagnostic: "a sidecar is not inside the renamed folder")
                        }
                        let key = try files.fileFacts(root: url, relativePath: path, hashContent: false, isCancelled: { false })?.locationKey
                            ?? files.derivedLocationKey(root: url, relativePath: path)
                        return FolderSidecarRewrite(sidecarID: sidecar.sidecarID, relativePath: path, locationKey: key)
                    }
                }
            }
            var finishIntent = FolderIntents.Finish(
                folderOp: op.id, rewrites: rewrites.count, rewritesDigest: FolderIntents.digest(rewrites, digester: services.digester), state: decision
            )
            if !sidecarRewrites.isEmpty {
                finishIntent.sidecarRewrites = sidecarRewrites.count
                finishIntent.sidecarRewritesDigest = FolderIntents.digest(sidecarRewrites, digester: services.digester)
            }
            let intent = try CanonicalJSON.encode(finishIntent)
            let result = try await store.finishFolderOp(FolderOpFinish(
                commandID: CommandID(), intent: intent, folderOpID: op.id, state: decision, rewrites: rewrites, sidecarRewrites: sidecarRewrites
            ))
            onEvent?(.finished(opID: op.id, kind: op.kind.commandKind, state: decision.rawValue, sequence: result.sequence, rewritten: result.rewritten,
                               reconciled: reconciled))
            lastOutcome = "\(decision.rawValue) op=\(op.id) seq=\(result.sequence) rewritten=\(result.rewritten)"
            return decision
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.ioFailure, safeDiagnostic: "folder reconciliation failed")
            onEvent?(.failed(opID: op.id, kind: op.kind.commandKind, code: typed.code, diagnostic: typed.safeDiagnostic))
            lastOutcome = "failed \(typed.code.rawValue)"
            return nil
        }
    }

    // MARK: Locate Missing Folder

    /// Checks the chosen folder against the catalog, changing nothing: every catalogued file of
    /// the missing folder must be at the same relative place there with the recorded size and
    /// full SHA-256 (document 30: a location never changes identity without hash validation).
    /// Returns the plan to confirm, or the reason the chosen folder cannot be used.
    public func planRelocation(root rootID: SourceRootID, folder: String, chosen: URL) async -> Validated<RelocationPlan> {
        guard let store, isWritable else { return .refused(FolderOperationRefusal.readOnlyCatalog.message) }
        guard let root = snapshot.root(rootID), FolderPaths.isValidFolderPath(folder) else { return .refused("That folder is no longer in the catalog.") }
        if let what = activity?() { return .refused(FolderOperationRefusal.busy(what).message) }
        guard !working else { return .refused(FolderOperationRefusal.busy("Another folder change").message) }
        let epoch = self.epoch
        working = true
        relocationCancelled.withLock { $0 = false }
        defer {
            if epoch == self.epoch {
                working = false
                relocationProgress = nil
            }
        }
        let files = services.files
        var newFolder: String?
        var newRoot: FolderRelocation.NewRoot?
        if folder.isEmpty {
            // The whole root moved or was renamed: the chosen folder becomes the root.
            guard (try? await worker.run { try files.entryState(root: chosen, relativePath: "") }) == .folder else {
                return .refused("Choose a folder.")
            }
            guard let bookmark = try? services.sourceAccess.makeBookmark(for: chosen, readOnly: root.readOnly) else {
                return .refused("TruongRoom could not keep access to that folder.")
            }
            let volume = try? await worker.run { files.volumeUUID(of: chosen) }
            newRoot = FolderRelocation.NewRoot(bookmark: bookmark.data, volumeUUID: volume ?? nil, displayName: chosen.lastPathComponent)
        } else {
            guard let url = try? await resolver.url(for: rootID) else { return .refused(FolderOperationRefusal.rootUnavailable.message) }
            let relative = try? await worker.run { files.relativePath(of: chosen, inside: url) }
            guard let inside = relative ?? nil, !inside.isEmpty else {
                return .refused("Choose a folder inside “\(root.displayName)”. To move photos somewhere else, locate the root folder instead.")
            }
            guard !inside.utf8.elementsEqual(folder.utf8) else { return .refused("That is the folder the catalog already expects.") }
            newFolder = inside
        }
        guard let locations = try? await store.folderLocations(root: rootID, folder: folder), epoch == self.epoch else {
            return .refused("The catalog could not be read.")
        }
        // Files are looked up under the chosen folder (the root moved) or under the root.
        let base: URL
        if folder.isEmpty {
            base = chosen
        } else if let url = try? await resolver.url(for: rootID) {
            base = url
        } else {
            return .refused(FolderOperationRefusal.rootUnavailable.message)
        }
        var rewrites: [FolderLocationRewrite] = []
        var missing: [String] = []
        var different: [String] = []
        var missingCount = 0
        var differentCount = 0
        let cancelled = relocationCancelled
        relocationProgress = (0, locations.count)
        for (index, location) in locations.enumerated() {
            guard epoch == self.epoch else { return .refused("The catalog was closed.") }
            if cancelled.withLock({ $0 }) { return .refused("Cancelled. Nothing was changed.") }
            guard let path = newFolder.map({ FolderPaths.rewritten(location.relativePath, from: folder, to: $0) }) ?? location.relativePath else { continue }
            let facts = try? await worker.run {
                try files.fileFacts(root: base, relativePath: path, hashContent: true, isCancelled: { cancelled.withLock { $0 } })
            }
            let name = FolderPaths.lastComponent(of: location.relativePath)
            if let found = facts ?? nil {
                if found.byteLength == location.verifiedSize, found.contentHash == location.verifiedHash {
                    rewrites.append(FolderLocationRewrite(locationID: location.locationID, relativePath: path, locationKey: found.locationKey))
                } else {
                    differentCount += 1
                    if different.count < 20 { different.append(name) }
                }
            } else {
                missingCount += 1
                if missing.count < 20 { missing.append(name) }
            }
            relocationProgress = (index + 1, locations.count)
        }
        if cancelled.withLock({ $0 }) { return .refused("Cancelled. Nothing was changed.") }
        guard !rewrites.isEmpty else {
            return .refused("None of the \(locations.count) catalogued photos of this folder were found there with the same content. Nothing was changed.")
        }
        // S19d: sidecars are relocated only when found with their recorded size and SHA-256; the
        // others keep their (missing) path and are listed by the next Synchronize Folder.
        var sidecarRewrites: [FolderSidecarRewrite] = []
        for sidecar in (try? await store.folderSidecars(root: rootID, folder: folder)) ?? [] {
            if cancelled.withLock({ $0 }) { return .refused("Cancelled. Nothing was changed.") }
            guard let path = newFolder.map({ FolderPaths.rewritten(sidecar.relativePath, from: folder, to: $0) }) ?? sidecar.relativePath else { continue }
            let facts = try? await worker.run {
                try files.fileFacts(root: base, relativePath: path, hashContent: true, isCancelled: { cancelled.withLock { $0 } })
            }
            if let found = facts ?? nil, found.byteLength == sidecar.verifiedSize, found.contentHash == sidecar.verifiedHash {
                sidecarRewrites.append(FolderSidecarRewrite(sidecarID: sidecar.sidecarID, relativePath: path, locationKey: found.locationKey))
            }
        }
        var plan = RelocationPlan(
            id: UUID(), rootID: rootID, folder: folder, newFolder: newFolder, chosenName: chosen.lastPathComponent, total: locations.count,
            matched: rewrites.count, missingExamples: missing, missingCount: missingCount, differentExamples: different,
            differentCount: differentCount, rewrites: rewrites, newRoot: newRoot, chosenURL: chosen
        )
        plan.sidecarRewrites = sidecarRewrites
        return .ok(plan)
    }

    /// Stops a running ``planRelocation(root:folder:chosen:)`` at the next file.
    public func cancelRelocation() {
        relocationCancelled.withLock { $0 = true }
    }

    /// Applies a confirmed plan: one command, one transaction. Files that did not match keep
    /// their old (missing) location.
    public func applyRelocation(_ plan: RelocationPlan) async -> FolderCommandOutcome {
        guard let store, isWritable else { return .refused(.readOnlyCatalog) }
        guard !working else { return .refused(.busy("Another folder change")) }
        let epoch = self.epoch
        working = true
        busy = "Updating the catalog…"
        defer {
            if epoch == self.epoch {
                working = false
                busy = nil
            }
        }
        do {
            var relocate = FolderIntents.Relocate(
                folder: plan.folder, newFolder: plan.newFolder, newRoot: plan.newRoot != nil, relocation: plan.id.uuidString.lowercased(),
                rewrites: plan.rewrites.count, rewritesDigest: FolderIntents.digest(plan.rewrites, digester: services.digester), root: plan.rootID
            )
            if !plan.sidecarRewrites.isEmpty {
                relocate.sidecarRewrites = plan.sidecarRewrites.count
                relocate.sidecarRewritesDigest = FolderIntents.digest(plan.sidecarRewrites, digester: services.digester)
            }
            let intent = try CanonicalJSON.encode(relocate)
            let result = try await store.relocateFolder(FolderRelocation(
                commandID: CommandID(), intent: intent, rootID: plan.rootID, newRoot: plan.newRoot, rewrites: plan.rewrites,
                sidecarRewrites: plan.sidecarRewrites
            ))
            if plan.newRoot != nil {
                // The root's folder is the chosen one from now on (this session through the
                // panel's grant, later sessions through the stored bookmark).
                await resolver.register(rootID: plan.rootID, url: plan.chosenURL)
                grants[plan.rootID] = nil
            }
            onEvent?(.relocated(root: plan.rootID, sequence: result.sequence, rewritten: result.rewritten, newRoot: plan.newRoot != nil))
            lastOutcome = "relocated seq=\(result.sequence) rewritten=\(result.rewritten)"
            await reload(epoch: epoch)
            onLocationsChanged?()
            return .completed(plan.newFolder ?? plan.folder)
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, safeDiagnostic: "relocation failed")
            onEvent?(.failed(opID: nil, kind: FolderOpKind.relocateCommandKind, code: typed.code, diagnostic: typed.safeDiagnostic))
            lastOutcome = "failed \(typed.code.rawValue)"
            let message = typed.code == .integrityFailure
                ? "The catalog already holds photos at that place. Nothing was changed."
                : "The catalog could not be updated (\(typed.code.rawValue)). Nothing was changed."
            notice = message
            return .failed(message)
        }
    }
}
