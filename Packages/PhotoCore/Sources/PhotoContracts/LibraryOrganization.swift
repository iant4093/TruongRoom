import Foundation
import PhotoDomain

// Library organization on the catalog's durable command path (S19b; S19 brief sections 2.3, 4
// and 5.2; documents 21, 26, 30; ADR-048). Collections, membership and Remove from Catalog are
// `library_ops`: one op is split into chunks of ≤500 photos, each chunk one command and one
// writer transaction, exactly like an S05a batch. Chunk 0 inserts the `library_ops` row and, for
// an undoable op, pushes it on the generic Library undo list (`library_undo_entries`), which also
// holds S05a's batches: one ⌘Z list for everything (ADR-048 item 1).
//
// Unlike a batch, an op predicts nothing: the transaction decides each photo's outcome from the
// persisted state (`applied` or `unchanged`; undo/redo: `reverted`, `reapplied`, `skipped` or
// `conflict`) and records it. A retry with the same command ID and intent bytes returns the
// recorded outcome and changes nothing.

/// The `library_ops` row every chunk of one op carries (identical in every chunk).
public struct LibraryOpHeader: Sendable, Hashable {
    public let opID: LibraryOpID
    /// A ``LibraryOpKind`` value.
    public let kind: String
    public let payload: LibraryOpPayload
    /// The frozen number of photos (0 for a collection definition op and its undo/redo).
    public let targetCount: Int
    /// Undo/redo: the applied op acted on. Nil otherwise.
    public let sourceOpID: LibraryOpID?
    /// "Add to Quick Collection (3 Photos)"; undo/redo: "Undo Add to Quick Collection (3 Photos)".
    public let label: String

    public init(opID: LibraryOpID, kind: String, payload: LibraryOpPayload, targetCount: Int, sourceOpID: LibraryOpID?, label: String) {
        self.opID = opID
        self.kind = kind
        self.payload = payload
        self.targetCount = targetCount
        self.sourceOpID = sourceOpID
        self.label = label
    }

    public var chunkCount: Int { payload.chunks }
}

/// One photo of a chunk: its position in the op's frozen target list.
public struct LibraryOpTarget: Sendable, Hashable {
    public let itemIndex: Int
    public let variantID: VariantID
    /// S20c `variant.create`: `variantID` is the new copy, made from `copy.source` with these IDs.
    public let copy: VariantCopyRequest?

    public init(itemIndex: Int, variantID: VariantID, copy: VariantCopyRequest? = nil) {
        self.itemIndex = itemIndex
        self.variantID = variantID
        self.copy = copy
    }
}

/// One chunk of a Library op. `intent` is the exact sorted-key JSON it was first submitted with.
public struct LibraryOpChunk: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let header: LibraryOpHeader
    public let chunkIndex: Int
    public let targets: [LibraryOpTarget]

    public init(commandID: CommandID, intent: Data, header: LibraryOpHeader, chunkIndex: Int, targets: [LibraryOpTarget]) {
        self.commandID = commandID
        self.intent = intent
        self.header = header
        self.chunkIndex = chunkIndex
        self.targets = targets
    }

    public var commandKind: String { LibraryOpKind.commandKind(header.kind) }
}

/// Returned only after COMMIT, like ``EditAcknowledgement``.
public struct LibraryOpAcknowledgement: Sendable, Hashable {
    public let commandID: CommandID
    public let sequence: CommandSequence
    public let result: LibraryOpChunkResult
    /// True when the chunk was already recorded and its stored outcome was returned.
    public let replayed: Bool

    public init(commandID: CommandID, sequence: CommandSequence, result: LibraryOpChunkResult, replayed: Bool) {
        self.commandID = commandID
        self.sequence = sequence
        self.result = result
        self.replayed = replayed
    }
}

/// An applied op as the Library undo list shows it.
public struct LibraryOpSummary: Sendable, Hashable {
    public let opID: LibraryOpID
    public let kind: String
    public let payload: LibraryOpPayload
    public let label: String
    public let targetCount: Int
    /// Photos recorded by its committed chunks (< targetCount after a crash mid-op).
    public let itemCount: Int
    public let sequence: CommandSequence

    public init(opID: LibraryOpID, kind: String, payload: LibraryOpPayload, label: String, targetCount: Int, itemCount: Int, sequence: CommandSequence) {
        self.opID = opID
        self.kind = kind
        self.payload = payload
        self.label = label
        self.targetCount = targetCount
        self.itemCount = itemCount
        self.sequence = sequence
    }

    /// "Add to Quick Collection (50 Photos)", or "… (50 Photos; applied to 20)" for a partial op.
    public var menuLabel: String {
        guard itemCount < targetCount else { return label }
        return label.hasSuffix(")") ? "\(label.dropLast()); applied to \(itemCount))" : "\(label) (applied to \(itemCount))"
    }
}

/// The top of one generic Library list: an S05a batch or a Library op.
public enum LibraryUndoEntry: Sendable, Hashable {
    case batch(BatchSummary)
    case op(LibraryOpSummary)

    public var menuLabel: String {
        switch self {
        case .batch(let batch): batch.menuLabel
        case .op(let op): op.menuLabel
        }
    }
}

/// The tops of the generic Library undo and redo lists (persisted; ADR-041/048).
public struct LibraryUndoTops: Sendable, Hashable {
    public let undo: LibraryUndoEntry?
    public let redo: LibraryUndoEntry?

    public init(undo: LibraryUndoEntry?, redo: LibraryUndoEntry?) {
        self.undo = undo
        self.redo = redo
    }

    public static let empty = LibraryUndoTops(undo: nil, redo: nil)
}

/// Collections, membership, Remove from Catalog and the generic Library undo list (PhotoCatalog
/// implements them on schema 8). Each commit runs in exactly one writer transaction and returns
/// only after COMMIT; replay and errors follow ``EditStore``.
public protocol CollectionStore: AnyObject, Sendable {
    func commitLibraryOpChunk(_ chunk: LibraryOpChunk) async throws -> LibraryOpAcknowledgement
    /// Collections with their counts, the quick and target collections, and the Catalog panel's
    /// counts, from one read snapshot.
    func collectionsSnapshot() async throws -> CollectionsSnapshot
    /// The tops of the generic Library lists (batches and ops).
    func libraryUndoTops() async throws -> LibraryUndoTops
    /// The photos of an op in item order, `limit` at a time from item index `from`.
    func libraryOpItems(_ opID: LibraryOpID, from: Int, limit: Int) async throws -> [LibraryOpItemOutcome]
    /// The members of a manual or quick collection that are in the catalog, in position order.
    func collectionMembers(_ id: CollectionID) async throws -> [VariantID]
    /// Which of `variants` are members of the collection (any count; read in bounded slices).
    func members(among variants: [VariantID], of id: CollectionID) async throws -> Set<VariantID>
}

// MARK: Folders

/// The begin command of a journaled folder operation: it inserts the `pending` journal row.
public struct FolderOpBegin: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let folderOpID: FolderOpID
    public let kind: FolderOpKind
    public let rootID: SourceRootID
    /// Empty for `create`.
    public let fromPath: String
    public let toPath: String

    public init(commandID: CommandID, intent: Data, folderOpID: FolderOpID, kind: FolderOpKind, rootID: SourceRootID, fromPath: String, toPath: String) {
        self.commandID = commandID
        self.intent = intent
        self.folderOpID = folderOpID
        self.kind = kind
        self.rootID = rootID
        self.fromPath = fromPath
        self.toPath = toPath
    }
}

/// The finish command of a folder operation: `completed` rewrites every catalogued location
/// under the old path in the same transaction; `rolledBack` and `conflict` change no location.
public struct FolderOpFinish: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let folderOpID: FolderOpID
    public let state: FolderOpState
    /// `completed` rename/move: exactly one rewrite per location under the old path.
    public let rewrites: [FolderLocationRewrite]
    /// S19d (schema 11): exactly one rewrite per sidecar under the old path.
    public let sidecarRewrites: [FolderSidecarRewrite]

    public init(
        commandID: CommandID, intent: Data, folderOpID: FolderOpID, state: FolderOpState, rewrites: [FolderLocationRewrite],
        sidecarRewrites: [FolderSidecarRewrite] = []
    ) {
        self.commandID = commandID
        self.intent = intent
        self.folderOpID = folderOpID
        self.state = state
        self.rewrites = rewrites
        self.sidecarRewrites = sidecarRewrites
    }
}

/// Locate Missing Folder (S19 brief section 5.1 item 5): catalog-only, one transaction. Every
/// rewrite was validated by size and full SHA-256 against the file at its new place first.
public struct FolderRelocation: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let rootID: SourceRootID
    /// The whole root moved: its new bookmark, volume and display name. Nil when a folder inside
    /// the root moved.
    public let newRoot: NewRoot?
    public let rewrites: [FolderLocationRewrite]
    /// S19d: sidecars found at their new place with the recorded size and SHA-256.
    public let sidecarRewrites: [FolderSidecarRewrite]

    public struct NewRoot: Sendable, Hashable {
        public let bookmark: Data
        public let volumeUUID: String?
        public let displayName: String

        public init(bookmark: Data, volumeUUID: String?, displayName: String) {
            self.bookmark = bookmark
            self.volumeUUID = volumeUUID
            self.displayName = displayName
        }
    }

    public init(
        commandID: CommandID, intent: Data, rootID: SourceRootID, newRoot: NewRoot?, rewrites: [FolderLocationRewrite],
        sidecarRewrites: [FolderSidecarRewrite] = []
    ) {
        self.commandID = commandID
        self.intent = intent
        self.rootID = rootID
        self.newRoot = newRoot
        self.rewrites = rewrites
        self.sidecarRewrites = sidecarRewrites
    }
}

/// The recorded result of a folder command (`commands.result`).
public struct FolderCommandResult: Sendable, Hashable, Codable {
    public let folderOp: FolderOpID?
    public let state: FolderOpState?
    public let sequence: Int64
    /// Locations rewritten by this command.
    public let rewritten: Int

    public init(folderOp: FolderOpID?, state: FolderOpState?, sequence: Int64, rewritten: Int) {
        self.folderOp = folderOp
        self.state = state
        self.sequence = sequence
        self.rewritten = rewritten
    }
}

/// The Folders tree and the folder journal (PhotoCatalog implements them on schema 8).
public protocol FolderStore: AnyObject, Sendable {
    /// Every root that holds photos or in-app folders, with its tree and counts.
    func foldersSnapshot() async throws -> FoldersSnapshot
    /// Every catalogued location (primary or not) inside `folder` of `root` (`""`: the whole root).
    func folderLocations(root: SourceRootID, folder: String) async throws -> [FolderLocationRecord]
    func beginFolderOp(_ begin: FolderOpBegin) async throws -> FolderCommandResult
    func finishFolderOp(_ finish: FolderOpFinish) async throws -> FolderCommandResult
    /// Journal rows still `pending` (reconciled at open), oldest first.
    func pendingFolderOps() async throws -> [FolderOpRecord]
    func relocateFolder(_ relocation: FolderRelocation) async throws -> FolderCommandResult
    /// S19d (schema 11): every sidecar inside `folder` of `root` (`""`: the whole root).
    func folderSidecars(root: SourceRootID, folder: String) async throws -> [FolderSidecarRecord]
}

extension FolderStore {
    /// Stores before schema 11 have no sidecars.
    public func folderSidecars(root: SourceRootID, folder: String) async throws -> [FolderSidecarRecord] { [] }
}

/// What is at a path inside a root.
public enum FolderEntryState: String, Sendable, Hashable, Codable {
    case absent
    case folder
    /// A file, a symbolic link or anything else: never used, followed or replaced.
    case other
}

/// Why a folder operation was refused before anything changed.
public enum FolderOperationRefusal: Error, Sendable, Hashable {
    /// The root folder itself cannot be renamed or moved from inside the app: its parent is
    /// outside what the user granted (docs 26/34). Rename it in Finder, then Locate Missing Folder.
    case rootFolder
    case invalidName(FolderNameProblem)
    case unsafePath
    case sourceMissing
    case sourceNotAFolder
    case targetExists
    /// The folder that should receive it is not on disk.
    case targetParentMissing
    /// A folder cannot move into itself or one of its own subfolders.
    case intoItself
    /// A path component is a symbolic link: the app never follows links out of a root.
    case symbolicLink
    /// Source and target are on different volumes (rename(2) cannot move across volumes).
    case differentVolume
    /// The app has read access only: the user must choose the folder to allow changes.
    case needsWriteAccess
    /// An earlier folder operation in this root is not reconciled yet.
    case pendingOperation
    /// An import or export is running; folder changes wait for it.
    case busy(String)
    case readOnlyCatalog
    case rootUnavailable

    public var message: String {
        switch self {
        case .rootFolder:
            "This is the folder you chose at import. Rename or move it in Finder, then use Locate Missing Folder… here."
        case .invalidName(let problem): problem.message
        case .unsafePath: "That folder path cannot be used."
        case .sourceMissing: "The folder is missing on disk. Use Locate Missing Folder… instead."
        case .sourceNotAFolder: "That is not a folder."
        case .targetExists: "Something with that name already exists there. Nothing was changed."
        case .targetParentMissing: "The destination folder is missing on disk. Nothing was changed."
        case .intoItself: "A folder cannot be moved into itself."
        case .symbolicLink: "The path contains a symbolic link. TruongRoom does not change folders through links."
        case .differentVolume: "The destination is on another volume. Folders move only inside their own root."
        case .needsWriteAccess: "TruongRoom can only read this folder. Choose it to allow changes inside it."
        case .pendingOperation: "An earlier folder change in this root is still being checked. Try again in a moment."
        case .busy(let what): "\(what) is running. Try again when it has finished."
        case .readOnlyCatalog: "This catalog is open read-only."
        case .rootUnavailable: "The folder's volume is not available."
        }
    }
}

/// Facts about one file at its new place (Locate Missing Folder, and the key rewrite of a rename).
public struct FolderFileFacts: Sendable, Hashable {
    public let byteLength: Int64
    public let locationKey: SHA256Digest
    public let volumeUUID: String?
    /// The content's SHA-256, when it was hashed.
    public let contentHash: SHA256Digest?

    public init(byteLength: Int64, locationKey: SHA256Digest, volumeUUID: String?, contentHash: SHA256Digest?) {
        self.byteLength = byteLength
        self.locationKey = locationKey
        self.volumeUUID = volumeUUID
        self.contentHash = contentHash
    }
}

/// File-system work of the Folders panel (implemented by PhotoFiles). Blocking calls: never on
/// the main actor. Everything is confined to one root folder: paths are walked component by
/// component without following symbolic links, nothing is ever deleted, overwritten or merged,
/// and a rename is exclusive (`RENAME_EXCL`) on one volume.
public protocol FolderFileAccess: Sendable {
    /// What is at `relativePath` inside `root` (`""`: the root itself).
    func entryState(root: URL, relativePath: String) throws -> FolderEntryState
    /// Like ``entryState(root:relativePath:)``, but the last component must be stored on disk with
    /// exactly these bytes: a folder reached only through a case- or normalization-insensitive
    /// lookup is `.absent`. Reconciling a journaled case-only rename needs it (on a
    /// case-insensitive volume both spellings "exist" before and after the rename).
    func exactEntryState(root: URL, relativePath: String) throws -> FolderEntryState
    /// Checks a rename or move without changing anything; nil when it may proceed.
    func preflightRename(root: URL, from: String, to: String) -> FolderOperationRefusal?
    /// Renames `from` to `to` exclusively and flushes both parent folders. `afterRename` runs
    /// after rename(2) returned and before the flushes (the pause-only fault barrier F1).
    func rename(root: URL, from: String, to: String, afterRename: () -> Void) throws
    /// Checks a new subfolder without changing anything; nil when it may proceed.
    func preflightCreate(root: URL, relativePath: String) -> FolderOperationRefusal?
    /// Creates one new, empty folder (its parent must exist) and flushes the parent.
    func createFolder(root: URL, relativePath: String, afterCreate: () -> Void) throws
    /// Size and location key of the file at `relativePath` (opened read-only, no link followed),
    /// with its SHA-256 when `hashContent`; nil when no regular file is there.
    func fileFacts(root: URL, relativePath: String, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> FolderFileFacts?
    /// The location key a file at `relativePath` would have, derived from the root's on-disk path
    /// (for a catalogued file that is not on disk now).
    func derivedLocationKey(root: URL, relativePath: String) throws -> SHA256Digest
    /// `inner` relative to `outer` when it is `outer` or inside it (by file identity), else nil.
    func relativePath(of inner: URL, inside outer: URL) -> String?
    func isSameFolder(_ a: URL, _ b: URL) -> Bool
    func volumeUUID(of url: URL) -> String?
}

extension FolderFileAccess {
    /// A case- and normalization-sensitive implementation (test fakes) needs nothing more.
    public func exactEntryState(root: URL, relativePath: String) throws -> FolderEntryState {
        try entryState(root: root, relativePath: relativePath)
    }
}
