import Foundation
import PhotoDomain

/// Pause / Resume / Cancel / Retry of one preview-build job, as ledger commands.
public struct PreviewBuildCommand: Sendable, Hashable {
    public let commandID: CommandID
    public let jobID: JobID

    public init(commandID: CommandID = CommandID(), jobID: JobID) {
        self.commandID = commandID
        self.jobID = jobID
    }
}

/// Creating a preview-build job (one `previewBuild.create` command). For an import scope the
/// store returns the existing job of that import if there is one (`UNIQUE(import_job_id)`); a
/// `completed` one is queued again (more chunks committed), a `cancelled` one stays cancelled
/// (never resurrected, docs/17:33).
public struct PreviewBuildCreate: Sendable {
    public let commandID: CommandID
    public let intent: PreviewBuildIntent
    public let intentBytes: Data
    public let intentHash: SHA256Digest
    /// The frozen selection (selection scope only), in order.
    public let selection: [VariantID]

    public init(commandID: CommandID = CommandID(), intent: PreviewBuildIntent, intentBytes: Data, intentHash: SHA256Digest,
                selection: [VariantID]) {
        self.commandID = commandID
        self.intent = intent
        self.intentBytes = intentBytes
        self.intentHash = intentHash
        self.selection = selection
    }
}

/// Preview-build intent persistence (migration v7; PhotoCatalog). No per-item rows: progress is
/// counted from the cache (S07 brief section 3).
public protocol PreviewBuildStore: AnyObject, Sendable {
    func createPreviewBuildJob(_ request: PreviewBuildCreate) async throws -> PreviewBuildJobSummary
    func previewBuildJob(_ job: JobID) async throws -> PreviewBuildJobSummary?
    func previewBuildJob(forImport importJob: JobID) async throws -> PreviewBuildJobSummary?
    /// Jobs in these states, FIFO by `enqueue_sequence`.
    func previewBuildJobs(states: Set<PreviewBuildJobState>, limit: Int) async throws -> [PreviewBuildJobSummary]
    /// `queued`/`interrupted`/`running` → `running`; returns the generation.
    func beginPreviewBuildJob(_ job: JobID) async throws -> Int64
    /// The scope after `cursor` (keyset `(ordinal, variant)`), at most 32 entries.
    func previewScope(job: JobID, after cursor: PreviewScopeEntry?, limit: Int) async throws -> [PreviewScopeEntry]
    /// Scope members now (an import scope grows while its import runs).
    func previewScopeCount(job: JobID) async throws -> Int
    /// Whether the scope can still grow (its import is `discovering` or `running`).
    func previewScopeIsOpen(job: JobID) async throws -> Bool
    /// `running` → `completed` at `generation` (false: the generation moved; nothing changed).
    func completePreviewBuildJob(_ job: JobID, generation: Int64) async throws -> Bool
    /// `running` → `failed` with `code` (the cache is full) at `generation`.
    func stopPreviewBuildJob(_ job: JobID, generation: Int64, code: String) async throws -> Bool
    /// Terminal intent: generation + 1, `cancelled`.
    func cancelPreviewBuildJob(_ command: PreviewBuildCommand) async throws -> PreviewBuildJobSummary
    /// The user's Pause/Resume (persisted; a paused job stays paused across launches).
    func setPreviewBuildPaused(_ command: PreviewBuildCommand, paused: Bool) async throws -> PreviewBuildJobSummary
    /// `failed` → `queued`, generation + 1 (after the user freed cache space).
    func retryPreviewBuildJob(_ command: PreviewBuildCommand) async throws -> PreviewBuildJobSummary
    /// At a clean close: `queued`/`running` preview jobs → `interrupted` (generation + 1).
    func interruptPreviewBuildJobs() async throws -> [JobID]
    /// More scope arrived (a resumed import committed chunks) after the job completed:
    /// `completed` → `queued`, generation + 1. False when the job was not completed.
    func reopenPreviewBuildJob(_ job: JobID) async throws -> Bool
}

/// One preview item's decoded surface, held between the decode and encode stages (never in the
/// fit LRU, so bulk work never evicts the user's surfaces; S07 brief section 3).
public protocol PreviewSurface: AnyObject, Sendable {
    var byteCount: Int { get }
}

/// What one item asks the renderer to write.
public struct PreviewWriteRequest: Sendable {
    public let keys: [RenderedPreviewKey]
    /// The head recipe's operation values (G3: the one carrier; a built preview carries every
    /// operation of its recipe).
    public let values: DevelopValues
    /// Previews created at or after this time are protected from this write's eviction.
    public let protectCreatedSince: Date
    /// Checked right before each file is written: false (cancelled, generation moved) → nothing
    /// is written (Q8-2: no result commits after its generation changed).
    public let isCurrent: @Sendable () -> Bool

    public init(keys: [RenderedPreviewKey], values: DevelopValues, protectCreatedSince: Date,
                isCurrent: @escaping @Sendable () -> Bool) {
        self.keys = keys
        self.values = values
        self.protectCreatedSince = protectCreatedSince
        self.isCurrent = isCurrent
    }
}

/// The outcome of the encode-and-write stage.
public enum PreviewWriteOutcome: Sendable, Hashable {
    /// Bytes written per key, in key order (a key that already existed reports 0).
    case written([Int])
    /// Stopped before writing: the next write would have needed the eviction of a leased preview
    /// or one this job created (`protectCreatedSince`). Nothing was evicted or written.
    case cacheFull(cacheBytes: Int64, quotaBytes: Int64, neededBytes: Int64)
    /// `isCurrent` returned false: nothing was written.
    case discarded
    /// A preview file could not be written (I/O error; the temporary was removed). Nothing is
    /// counted as built: the item is reported as skipped and built again by a later job.
    case writeFailed
}

/// The imaging side of preview building (implemented by PhotoImaging's render engine). Each stage
/// is a separate step so the coordinator can hold the job between them (S07 brief section 3:
/// the hold is checked between decode, graph and encode).
public protocol PreviewBuildRenderService: AnyObject, Sendable {
    /// The cache key of a built preview (the head recipe hash, never a revision ID; docs/17:54).
    func previewKey(catalogID: CatalogID?, sourceHash: SHA256Digest, recipeHash: SHA256Digest, longEdge: Int) -> RenderedPreviewKey
    /// S19d-1 (ADR-047): the key under the provider the head recipe names, so a rendered file's
    /// previews are keyed by the rendered provider. Services with one provider use the key above.
    func previewKey(
        catalogID: CatalogID?, sourceHash: SHA256Digest, recipeHash: SHA256Digest, longEdge: Int, providerConfig: RecipeProviderConfig
    ) -> RenderedPreviewKey
    func previewExists(_ key: RenderedPreviewKey) -> Bool
    /// Provider inspection on the heavy lane at `bulk.previewBuild` (cached per source).
    func inspectForPreview(_ source: RawSourceHandle, requestKey: String) async throws -> SourceInspection
    /// The fit decode at `longEdge` on the heavy lane at `bulk.previewBuild`, through a
    /// short-lived provider context (docs/20:24). Not inserted in the fit LRU.
    func decodeForPreview(_ source: RawSourceHandle, inspection: SourceInspection, longEdge: Int, requestKey: String) async throws
        -> any PreviewSurface
    /// The graph (the head's operation values) and HEIC encode of every key's size, then an awaited write
    /// on the single cache writer (never dropped; at most one pending write).
    func encodeAndStorePreviews(_ surface: any PreviewSurface, request: PreviewWriteRequest) async throws -> PreviewWriteOutcome
    /// Bytes in the preview cache and its quota.
    func previewCacheUsage() -> (bytes: Int64, quota: Int64)
    /// S08: `inspection` with a recipe's provider overrides applied (the decode of a built
    /// preview uses the head's white balance). Throws `unsupportedOperation` when the provider
    /// cannot apply one: the item is then blocked, never built without it.
    func resolvedInspection(_ inspection: SourceInspection, overrides: ProviderOverrides) throws -> SourceInspection
}

extension PreviewBuildRenderService {
    public func resolvedInspection(_ inspection: SourceInspection, overrides: ProviderOverrides) throws -> SourceInspection {
        guard overrides.isEmpty else {
            throw overrides.refusedBy(DecodeConfig.overrideUnsupportedDiagnostic)
        }
        return inspection
    }
}

extension PreviewBuildRenderService {
    public func previewKey(
        catalogID: CatalogID?, sourceHash: SHA256Digest, recipeHash: SHA256Digest, longEdge: Int, providerConfig: RecipeProviderConfig
    ) -> RenderedPreviewKey {
        previewKey(catalogID: catalogID, sourceHash: sourceHash, recipeHash: recipeHash, longEdge: longEdge)
    }
}
