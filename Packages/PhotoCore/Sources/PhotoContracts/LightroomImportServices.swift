import Foundation
import PhotoDomain

/// Contracts of the Lightroom catalog import commit (S23b; S23 brief sections 4–10; C23-8).
/// PhotoCatalog reads the staged private copy (``LightroomCatalogImportSource``) and writes our
/// catalog (``LightroomImportStore``); PhotoInterchange adapts Lightroom's develop settings, smart
/// rules and metadata packets (``LightroomInterchangeAdapting``); PhotoApplication orchestrates.
/// No operation here writes to, or opens SQLite on, a file the user chose.

/// The import reads of one staged catalog, beyond the preview's (S23a). Every method is
/// synchronous and blocking (a worker, never the main actor), bounded, and returns plain Domain
/// records.
public protocol LightroomCatalogImportSource: LightroomCatalogSource {
    /// The catalog identity, roots, folders, collections (with smart rules) and keywords (with
    /// synonyms): read once at Start. Lists are bounded (10,000 roots, 100,000 folders, 10,000
    /// collections, 100,000 keywords); a catalog over a bound is refused (`limitExceeded`), never cut.
    func catalogStructure() throws -> LightroomCatalogStructure

    /// The next page of `Adobe_images` rows of `pass` with `id_local > after`, ordered by
    /// `id_local`, each with everything the import commits for it. At most `limit` (≤32) rows,
    /// and fewer when their develop, snapshot and metadata texts together exceed `byteBudget`
    /// (always at least one row).
    func importPage(pass: LightroomPhotoPass, after idLocal: Int64, limit: Int, byteBudget: Int) throws -> [LightroomPhotoImportRecord]

    /// The rank of each photo of `images` in each of its collections: its index in the
    /// collection's order (`positionInCollection`, then `id_local`) over all members.
    func membershipRanks(images: [Int64]) throws -> [Int64: [Int64: Int64]]

    /// The next page of folder stacks with `id_local > after` (≤32), members in position order.
    func stackPage(after idLocal: Int64, limit: Int) throws -> [LightroomStackRecord]

    /// Follow-up round 2 (item 1, Resume with a folder that is not connected): how many `Adobe_images` rows the rest of
    /// the import still reads whose original lies under one of `roots`: the masters with `id_local > after` whose
    /// `rootFile` is in one of those roots, plus every virtual copy of such a master (copies follow their master in
    /// the copies pass). One bounded `COUNT`; 0 for a catalog without folders and roots.
    func remainingPhotoCount(underRoots roots: Set<Int64>, mastersAfter idLocal: Int64) throws -> Int
}

/// Opens a staged catalog for the import (implemented by PhotoCatalog's GRDB source factory).
public protocol LightroomCatalogImportSourceFactory: Sendable {
    func openForImport(_ staged: LightroomStagedCatalog) throws -> any LightroomCatalogImportSource
}

/// Lightroom → TruongRoom adaptation (implemented by PhotoInterchange over S22's classifier in
/// state-document mode, its field table and capability set; and the smart-rule converter).
/// Pure and non-blocking apart from bounded parsing; called off the main actor.
public protocol LightroomInterchangeAdapting: Sendable {
    /// "crs field table v… / crs-map/… / capabilities …": names what decided the outcomes.
    var identity: String { get }

    /// One develop-settings text (the photo's current settings or a snapshot), adapted for a photo
    /// of `cameraModel` (profile substitution is per destination). A parse failure is an
    /// ``LightroomPhotoOutcome/editsBlocked`` report with an empty delta, never a throw.
    func adaptDevelopSettings(_ lua: [UInt8], cameraModel: String?) -> LightroomDevelopAdaptation

    /// The same for a known destination photo (batch B1-I): its camera, whether it is a rendered
    /// file (kelvin white balance and provider noise reduction are RAW-only) and the decoder that
    /// will render it, when known (Luminance noise reduction: decoder 8 only; unknown at import,
    /// so a Luminance value is then reported as deferred, never written).
    func adaptDevelopSettings(_ lua: [UInt8], destination: PresetDestination) -> LightroomDevelopAdaptation

    /// One smart-collection rule text.
    func convertSmartRule(_ lua: [UInt8]) -> LightroomSmartRuleAdaptation

    /// The descriptive fields of one decoded `Adobe_AdditionalMetadata` XMP packet.
    func readMetadataPacket(_ xmp: [UInt8]) -> LightroomMetadataPacketFields

    /// Length + zlib framing of retained bytes (Lightroom's own framing; inline storage).
    func frame(_ decoded: [UInt8]) throws -> Data
}

extension LightroomImportStore {
    /// A store that keeps no earlier bindings (test fakes): every bound folder is recorded anew.
    public func lightroomEarlierBindings(identity: String) async throws -> [LightroomRootBinding] { [] }
    /// A store that knows no catalogued variants (test fakes): an existing asset's original is not resolved through it.
    public func lightroomAssetVariant(assetID: AssetID) async throws -> VariantID? { nil }
}

extension LightroomInterchangeAdapting {
    /// An adapter that knows only the camera (test fakes) adapts for it.
    public func adaptDevelopSettings(_ lua: [UInt8], destination: PresetDestination) -> LightroomDevelopAdaptation {
        adaptDevelopSettings(lua, cameraModel: destination.cameraModel)
    }
}

/// A job-state command of one import (cancel, resume, finish, interrupt).
public struct LightroomImportCommand: Sendable, Hashable {
    public let commandID: CommandID
    public let importID: LightroomImportID
    public let jobID: JobID
    /// The generation the caller last saw (a stale one is refused).
    public let generation: Int64

    public init(commandID: CommandID, importID: LightroomImportID, jobID: JobID, generation: Int64) {
        self.commandID = commandID
        self.importID = importID
        self.jobID = jobID
        self.generation = generation
    }
}

/// An imported Lightroom photo as the catalog knows it (idempotency and copies' masters).
public struct LightroomMappedVariant: Sendable, Hashable {
    public let variantID: VariantID
    public let assetID: AssetID

    public init(variantID: VariantID, assetID: AssetID) {
        self.variantID = variantID
        self.assetID = assetID
    }
}

/// Batch B1-I (virtual copies and the lens profile): what a virtual copy's window reads of its master,
/// which shares the copy's file: the master's imported baseline recipe and its per-photo report.
public struct LightroomMasterLensFacts: Sendable, Hashable {
    public let baselineRecipe: Data
    public let report: LightroomPhotoReport

    public init(baselineRecipe: Data, report: LightroomPhotoReport) {
        self.baselineRecipe = baselineRecipe
        self.report = report
    }
}

/// The import's own record of where its staged copy and roots are (resume).
public struct LightroomImportResumeFacts: Sendable, Hashable {
    /// The folder name of the staged copy inside the package's `staging/` (nil once removed).
    public let stagedFolderName: String?
    /// A read-only bookmark of the Lightroom catalog's folder (to stage again on resume).
    public let sourceFolderBookmark: Data?
    public let sourceCatalogFileName: String
    public let bindings: [LightroomRootBinding]
    /// Follow-up round 2 (item 3): every Lightroom root's decision, from its `lightroom_roots` row (the options and the
    /// intent no longer list them). Empty for an import whose rows hold none (then the intent's own list decides).
    public let decisions: [Int64: LightroomRootDecision]

    public init(
        stagedFolderName: String?, sourceFolderBookmark: Data?, sourceCatalogFileName: String, bindings: [LightroomRootBinding],
        decisions: [Int64: LightroomRootDecision] = [:]
    ) {
        self.decisions = decisions
        self.stagedFolderName = stagedFolderName
        self.sourceFolderBookmark = sourceFolderBookmark
        self.sourceCatalogFileName = sourceCatalogFileName
        self.bindings = bindings
    }
}

/// Persistence of Lightroom imports (implemented by PhotoCatalog; migration v13). Every write is
/// one writer transaction through the S05 command ledger, with the S05 error mapping; a retried
/// command with the same ID and intent returns its recorded result.
public protocol LightroomImportStore: AnyObject, Sendable {
    /// Phase 0: the `jobs` row (kind `lightroomImport`, running), the `lightroom_imports` row,
    /// roots (`source_roots` for bound folders, `lightroom_roots` for every Lightroom root),
    /// collections with their origins, and keywords: one transaction.
    func startLightroomImport(_ start: LightroomImportStart, stagedFolderName: String, sourceFolderBookmark: Data?) async throws -> LightroomImportSummary

    /// Imported photos of this catalog identity among `globalIDs` (any earlier import included).
    func mappedVariants(identity: String, globalIDs: [String]) async throws -> [String: LightroomMappedVariant]

    /// Follow-up round 2 (item 1): the folder bindings earlier imports of this catalog identity made (one per
    /// Lightroom root, the most recent import's; only `source_roots` rows that still exist). A new import of the same
    /// catalog reuses one when the user chose the same folder for that root.
    func lightroomEarlierBindings(identity: String) async throws -> [LightroomRootBinding]

    /// An asset already in the catalog whose primary location has this key, or whose content
    /// has this hash (ADR-050.3), with its original's file name.
    func existingAsset(locationKey: SHA256Digest, sourceHash: SHA256Digest) async throws -> (assetID: AssetID, fileName: String)?
    /// Batch B1-I: the imported baseline and report of a master a virtual copy is placed on (nil: not an imported Lightroom photo).
    func lightroomMasterLensFacts(variantID: VariantID) async throws -> LightroomMasterLensFacts?
    /// ADR-129 item 6: the size and orientation an asset was placed with (nil: no such asset), the frame a virtual copy on
    /// it, or a variant of it, takes Lightroom's crop and Transform numbers through (its master's).
    func lightroomAssetFrame(assetID: AssetID) async throws -> LightroomAssetFrame?
    /// ADR-144 F1 (ADR-147 item 1): a variant of an asset already in the catalog (its first, by creation), through which the
    /// decoder resolver reads that asset's catalogued original (nil: no such asset).
    func lightroomAssetVariant(assetID: AssetID) async throws -> VariantID?

    /// One window: every photo's command, asset/variant, baseline revision, history event,
    /// descriptive set, keyword links, memberships, snapshots, Lightroom history rows, retained
    /// bytes and map row, the skips, and the import's resume key. All or nothing.
    func commitLightroomWindow(_ window: LightroomImportWindow) async throws -> LightroomWindowAcknowledgement

    /// One chunk of folder stacks (phase 2), all or nothing.
    func commitLightroomStacks(_ chunk: LightroomStackChunk) async throws -> LightroomWindowAcknowledgement

    /// Records the phase change between passes (masters → copies → stacks) without a window.
    func advanceLightroomPhase(_ command: LightroomImportCommand, to phase: LightroomImportPhase) async throws -> LightroomImportSummary

    /// Every photo, copy and stack is in: the job is `completed` and the staged copy's folder
    /// name is cleared (the caller removes the files).
    func finishLightroomImport(_ command: LightroomImportCommand) async throws -> LightroomImportSummary

    /// Cancel (ADR-050.4): committed windows stay; the job is `cancelled`; a re-run resumes.
    func cancelLightroomImport(_ command: LightroomImportCommand) async throws -> LightroomImportSummary

    /// `interrupted` or `cancelled` → `running` at the next generation.
    func resumeLightroomImport(_ command: LightroomImportCommand) async throws -> LightroomImportSummary
    /// Batch B1-I: Discard of an interrupted or cancelled import (it never resumes; its staged copy's name is forgotten).
    func discardLightroomImport(_ command: LightroomImportCommand) async throws -> LightroomImportSummary

    /// At open: every `running` Lightroom import becomes `interrupted` (no automatic I/O).
    func markInterruptedLightroomImports(commandID: CommandID) async throws -> [JobID]

    /// The staged copy is gone and must be staged again (resume after a sweep or a restart).
    func setLightroomStagedFolder(importID: LightroomImportID, folderName: String?) async throws

    func lightroomImportSummary(importID: LightroomImportID) async throws -> LightroomImportSummary?
    func lightroomImports(limit: Int) async throws -> [LightroomImportSummary]
    func lightroomResumeFacts(importID: LightroomImportID) async throws -> LightroomImportResumeFacts?

    /// Report rows of one import in Lightroom `id_local` order (keyset paging).
    func lightroomReportRows(importID: LightroomImportID, afterIDLocal: Int64, limit: Int) async throws -> [(idLocal: Int64, row: LightroomReportRow)]

    /// The read-only Lightroom history and import facts of one variant (nil: not imported).
    func lightroomVariantInfo(variant: VariantID) async throws -> LightroomVariantImportInfo?
}
