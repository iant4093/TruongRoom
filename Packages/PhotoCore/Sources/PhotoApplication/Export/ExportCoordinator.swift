import Foundation
import os
import Synchronization
import PhotoContracts
import PhotoDomain

/// What Export publishes to the UI. Counts are always re-derived from the catalog.
public enum ExportEvent: Sendable {
    /// The queue's jobs (newest first) after any change.
    case jobs([ExportJobSummary])
    /// The running item's stage ("Waiting for memory", "Rendering", …): UI only.
    case stage(jobID: JobID, itemID: Int64, stage: ExportStage)
    /// `jobItemComplete` (docs/35): published only after the `succeeded` commit.
    case itemCompleted(ExportItemRecord)
    case itemFailed(jobID: JobID, itemID: Int64, code: PhotoErrorCode, detail: String)
    /// A job-level stop (disk full, destination unavailable, catalog failure) with its remedy.
    case jobStopped(ExportJobSummary, PhotoError)
    /// Cancel acknowledged (the command committed) after `milliseconds`; the actual stop is
    /// measured at the next safe point (`cancelReachedSafePoint`).
    case cancelAcknowledged(jobID: JobID, milliseconds: Double)
    case cancelReachedSafePoint(jobID: JobID, itemID: Int64?, safePoint: String, milliseconds: Double)
    /// The durable cancel could not be committed after its retries (review F3): the job's work has
    /// stopped, its row is not `cancelled`; the UI offers Retry.
    case cancelFailed(jobID: JobID, error: PhotoError)
    /// Instrumentation (review F1): the footprint when the item's render began and right after its
    /// provider render, measured in-process by the render engine.
    case itemFootprint(jobID: JobID, itemID: Int64, startBytes: Int, afterProviderBytes: Int)
    /// Launch reconciliation: how many jobs were left interrupted.
    case interruptedAtOpen(count: Int)
}

/// What Queue Export submits (built on the main actor from the draft, the preflight and the
/// review choice; S06 brief 2.1).
public struct ExportQueueRequest: Sendable {
    /// The camera RAW adapter's identifier: the provider of every photo before S19d-1.
    public static let cameraRawProviderID = "apple.cirawfilter"

    /// The provider that renders a recipe (S19d-1, ADR-047): the rendered-format provider for a
    /// rendered file's recipe, else the camera RAW adapter.
    public static func providerID(for recipe: DevelopRecipe?) -> String {
        if let config = recipe?.providerConfig, config.isRendered { return config.providerID ?? RenderedProviderIdentity.providerID }
        return cameraRawProviderID
    }

    public struct Target: Sendable, Hashable {
        public let variantID: VariantID
        public let revisionID: RevisionID
        public let recipeHash: SHA256Digest
        public let sourceHash: SHA256Digest
        public let artifactHashes: [SHA256Digest]
        public let stem: String
        public let skipped: Bool
        /// The provider in the item's dependency hash (job fingerprints include the provider ID).
        public let providerID: String

        public init(variantID: VariantID, revisionID: RevisionID, recipeHash: SHA256Digest, sourceHash: SHA256Digest,
                    artifactHashes: [SHA256Digest], stem: String, skipped: Bool, providerID: String = ExportQueueRequest.cameraRawProviderID) {
            self.providerID = providerID
            self.variantID = variantID
            self.revisionID = revisionID
            self.recipeHash = recipeHash
            self.sourceHash = sourceHash
            self.artifactHashes = artifactHashes
            self.stem = stem
            self.skipped = skipped
        }
    }

    public let commandID: CommandID
    public let jobID: JobID
    public let settings: ExportSettings
    public let destination: ExportDestination
    public let targets: [Target]
    public let recipeChoice: ExportRecipeChoice

    public init(commandID: CommandID = CommandID(), jobID: JobID = JobID(), settings: ExportSettings, destination: ExportDestination,
                targets: [Target], recipeChoice: ExportRecipeChoice) {
        self.commandID = commandID
        self.jobID = jobID
        self.settings = settings
        self.destination = destination
        self.targets = targets
        self.recipeChoice = recipeChoice
    }
}

/// The destination the user chose (no default until they pick one; remembered per catalog,
/// ADR-045 item 3). `bookmark` is app-scoped and read-write.
public struct ExportDestination: Sendable, Hashable {
    public let rootID: OutputRootID
    public let bookmark: Data
    public let displayName: String

    public init(rootID: OutputRootID, bookmark: Data, displayName: String) {
        self.rootID = rootID
        self.bookmark = bookmark
        self.displayName = displayName
    }
}

/// Runs export jobs (S06 brief sections 2–4): one export job at a time, FIFO; items in keyset
/// windows of ≤ 32; per item the heavy lease (render → quantize → encode → verify) and then lane
/// F's finalize (flush, accept point, exclusive rename, folder flush, `succeeded` commit), which
/// overlaps the next item's heavy work with at most one item awaiting finalize (hook I).
///
/// Safe points (hooks F and H): SP0 (item boundary: admission, pause, cancel) … SP7 (the accept
/// point's generation CAS, authoritative). A cancelled item never leaves a file under an image
/// name; its own temporary is removed. A crash leaves the job to be marked `interrupted` at the
/// next open; nothing resumes automatically (ADR-045 item 4).
///
/// It never touches SQL or concrete services: the catalog goes through ``ExportStore``, files
/// through ``OutputFileAccess``, pixels through ``ExportRenderService`` and ``ImageEncoder``.
public actor ExportCoordinator {
    public struct Services: Sendable {
        public let renderer: any ExportRenderService
        public let encoders: any ImageEncoderRegistry
        public let inspector: any ExportOutputInspector
        public let metadataReader: any OutputMetadataReader
        public let files: any OutputFileAccess
        public let fileAccess: any ImportFileAccess
        public let sourceAccess: any SourceAccess
        public let digester: any ContentDigester
        public let barriers: (any FaultBarrierHook)?
        /// "TruongRoom <version>" (the Software tag).
        public let software: String
        public let osBuild: String
        /// S07 replaces the interim admission with its `HeavyAdmissionPolicy` here (C6-8): the
        /// composition root passes the scheduler's item-boundary decision (critical pressure →
        /// "Waiting for memory"; otherwise the interim eviction and fit test).
        public let admission: (@Sendable (ExportItemDescriptor) -> ExportAdmission)?
        /// S07: the shared lane F for finalize (hook I); nil → a lane of its own (tests).
        public let fileLane: FileLane?
        /// S07: cancel acknowledgement vs native stop, job progress and the "exports first" hold.
        public let scheduler: WorkScheduler?
        /// S21c: the export asset store image watermarks are read from, by hash (nil: image
        /// watermarks fail with "watermark image missing").
        public let watermarkAssets: (any ExportAssetStore)?
        /// S21d: subfolders (`mkdirat`, no symlinks) and folder identity for write grants; nil →
        /// subfolders and "same folder as original" are refused with a reason (test doubles).
        public let rootAccess: (any OutputRootAccessing)?

        public init(
            renderer: any ExportRenderService, encoders: any ImageEncoderRegistry, inspector: any ExportOutputInspector,
            metadataReader: any OutputMetadataReader, files: any OutputFileAccess, fileAccess: any ImportFileAccess,
            sourceAccess: any SourceAccess, digester: any ContentDigester, barriers: (any FaultBarrierHook)?, software: String,
            osBuild: String, admission: (@Sendable (ExportItemDescriptor) -> ExportAdmission)? = nil, fileLane: FileLane? = nil,
            scheduler: WorkScheduler? = nil, watermarkAssets: (any ExportAssetStore)? = nil, rootAccess: (any OutputRootAccessing)? = nil
        ) {
            self.watermarkAssets = watermarkAssets
            self.rootAccess = rootAccess
            self.renderer = renderer
            self.encoders = encoders
            self.inspector = inspector
            self.metadataReader = metadataReader
            self.files = files
            self.fileAccess = fileAccess
            self.sourceAccess = sourceAccess
            self.digester = digester
            self.barriers = barriers
            self.software = software
            self.osBuild = osBuild
            self.admission = admission
            self.fileLane = fileLane
            self.scheduler = scheduler
        }
    }

    /// Why the current job's token was cancelled.
    enum StopReason: Sendable { case userCancel, close }

    struct RunningJob {
        let jobID: JobID
        let generation: Int64
        let token: CancellationToken
        var stopReason: StopReason?
        var cancelRequestedAt: Double?
    }

    /// The outcome of one item's heavy part.
    enum ItemOutcome {
        case handedOff
        case failed
        case cancelled
        case stopJob(PhotoError)
    }

    /// Everything lane F needs to finish one item.
    struct FinalizeWork: Sendable {
        let item: ExportItemRecord
        let generation: Int64
        let token: CancellationToken
        let folder: URL
        let temporary: any OutputTemporaryFile
        let facts: ExportOutputFacts
        /// S21e: what the completed item's note says besides durability (catalog values not written;
        /// batch B1-J: and what the file's IPTC-IIM left out).
        var note: String?
    }

    let sessions: CatalogSessionController
    let resolver: SourceRootResolver
    let services: Services
    /// Lane F (S07 C7-10): flush, rename and folder flush; outside the heavy lease. S07: the one
    /// shared lane F (class `io.exportFinalize`).
    private let fileLane: FileLaneClient
    /// Source checks and listings (light I/O).
    let ioWorker = BlockingWorker(label: "app.truongroom.export.io")
    private let signposter = OSSignposter(subsystem: "app.truongroom.TruongRoom", category: "export")
    private var continuations: [UUID: AsyncStream<ExportEvent>.Continuation] = [:]
    private var runner: Task<Void, Never>?
    private var kickRequested = false
    private var current: RunningJob?
    private var finalizeTail: Task<Void, Never>?
    private var finalizeInFlight = 0
    /// A job-stopping failure reported by lane F (disk full at fsync, catalog failure).
    private var finalizeStop: PhotoError?
    private var closing = false
    /// Folder URLs resolved this session, with their security scope.
    var folders: [OutputRootID: (url: URL, scope: any ScopedSourceAccess)] = [:]
    /// S21d: subfolders prepared (created or found) this session, by location.
    var preparedLocations: [ExportOutputLocation: URL] = [:]
    /// S21d: preset folders (by bookmark bytes) matched to a recorded or new `output_roots` row.
    var resolvedFolderReferences: [Data: ExportDestination] = [:]
    /// S21d: the root ID a read-write source root's grant row will get when it is first recorded.
    var provisionalGrants: [SourceRootID: OutputRootID] = [:]

    /// The running job and its token, readable without the actor (review R2): a user cancel
    /// takes effect at once, even while the actor awaits a finalize or a catalog write.
    private nonisolated let runningToken = Mutex<(job: JobID, token: CancellationToken)?>(nil)
    /// When the user asked to cancel the running job (set without the actor, so an item that
    /// stops before `cancel(_:)` reaches the actor still reports where it stopped).
    private nonisolated let cancelRequestTimes = Mutex<[JobID: Double]>([:])
    /// Lane F activity, readable without the actor (instrumentation for the cancel ack, R2).
    private nonisolated let laneFItems = Atomic<Int>(0)
    private nonisolated let laneFFlushing = Atomic<Bool>(false)

    /// Whether lane F holds an item / is flushing an output right now (instrumentation).
    public nonisolated var laneFState: (finalizing: Bool, flushing: Bool) {
        (laneFItems.load(ordering: .relaxed) > 0, laneFFlushing.load(ordering: .relaxed))
    }

    /// Instrumentation: the most items awaiting finalize at once (hook I: at most one).
    public private(set) var finalizeHighWaterMark = 0

    public init(sessions: CatalogSessionController, resolver: SourceRootResolver, services: Services) {
        self.sessions = sessions
        self.resolver = resolver
        self.services = services
        fileLane = FileLaneClient(
            lane: services.fileLane ?? FileLane(label: "app.truongroom.export.finalize", defaultClass: .fileExportFinalize),
            jobClass: .fileExportFinalize
        )
    }

    // MARK: Events

    public func events() -> AsyncStream<ExportEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: ExportEvent.self, bufferingPolicy: .bufferingNewest(256))
        let id = UUID()
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(id) }
        }
        return stream
    }

    private func removeContinuation(_ id: UUID) {
        continuations[id] = nil
    }

    private func publish(_ event: ExportEvent) {
        for continuation in continuations.values { continuation.yield(event) }
    }

    /// A publisher usable from the heavy lane (continuations are thread-safe).
    private func stagePublisher() -> @Sendable (ExportEvent) -> Void {
        let targets = Array(continuations.values)
        return { event in for continuation in targets { continuation.yield(event) } }
    }

    func publishJobs() async {
        guard let store = await sessions.currentStore?.exportStore else { return }
        if let jobs = try? await store.recentExportJobs(limit: 20) {
            publish(.jobs(jobs))
            if let scheduler = services.scheduler {
                for job in jobs.prefix(4) { scheduler.reportJob(.exportJob(job)) }
            }
        }
    }

    public var isRunning: Bool { current != nil }
    public var runningJobID: JobID? { current?.jobID }

    // MARK: Store access

    func exportStore() async throws -> any ExportStore {
        guard let store = await sessions.currentStore?.exportStore else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot record exports")
        }
        return store
    }

    func writableExportStore() async throws -> any ExportStore {
        try await sessions.requireWritableSession(for: "export")
        return try await exportStore()
    }

    // MARK: Destinations

    /// The destination folder of `root` with its security scope held for the session. A root the
    /// catalog does not record yet (chosen, remembered per catalog, but never queued) resolves from
    /// the destination's own bookmark (`bookmark`).
    func folder(for root: OutputRootID, store: any ExportStore, bookmark: Data? = nil) async throws -> URL {
        if let known = folders[root] { return known.url }
        let record = try await store.outputRoot(id: root)
        guard let data = record?.bookmark ?? bookmark else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "the export destination is not in the catalog")
        }
        // S21d: a revoked "same folder as original" grant is never written into (a root the catalog
        // does not record yet has no grant row to revoke).
        guard record?.isRevoked != true else {
            throw PhotoError(.permissionDenied, safeDiagnostic: "write permission for this original's folder was revoked; grant it again")
        }
        let resolved: ResolvedSourceBookmark
        do {
            resolved = try services.sourceAccess.resolve(SourceBookmark(data: data, readOnly: false))
        } catch {
            throw PhotoError(.permissionDenied, safeDiagnostic: "the export destination folder is unavailable")
        }
        let scope = services.sourceAccess.beginScopedAccess(to: resolved.url)
        if let refreshed = resolved.refreshed, record != nil {
            try? await store.updateOutputRootBookmark(id: root, bookmark: refreshed.data)
        }
        folders[root] = (resolved.url, scope)
        return resolved.url
    }

    /// A folder the user just chose in a panel (accessible to this process already).
    public func register(_ destination: ExportDestination, url: URL) {
        if let existing = folders[destination.rootID] { existing.scope.end() }
        folders[destination.rootID] = (url, services.sourceAccess.beginScopedAccess(to: url))
    }

    /// Facts of a chosen folder, the refusal (if any) and whether it is inside the catalog.
    public func qualify(folder: URL, catalogPackage: URL?) async throws -> OutputDestinationFacts {
        let files = services.files
        return try await ioWorker.run {
            let facts = try files.destinationFacts(folder)
            if let catalogPackage, files.isInside(folder, package: catalogPackage) {
                throw PhotoError(.unsupportedOperation, safeDiagnostic: "Export can't write into the catalog; choose another folder.")
            }
            return facts
        }
    }

    func occupiedKeys(_ folder: URL) async throws -> Set<String> {
        let files = services.files
        return try await ioWorker.run {
            Set(try files.existingNames(in: folder, limit: 200_000).map(OutputNaming.collisionKey))
        }
    }

    // MARK: Preflight

    /// Classifies the draft rows, predicts names and sizes and checks the destination
    /// (S06 brief 3.6, 4.2, 4.3). `unsaved` comes from the durable edit service; at most
    /// `inspectionLimit` rows are inspected on the heavy lane (Tier C → "Unsupported RAW"); the
    /// rest are classified without inspection and fail at render if undecodable.
    public func preflight(
        draft: ExportDraft, settings: ExportSettings, destination: ExportDestination?, unsaved: Set<VariantID>, inspectionLimit: Int = 64
    ) async -> ExportPreflightReport {
        guard let query = await sessions.currentStore?.developQuery else { return .empty }
        let store = await sessions.currentStore?.exportStore
        var folder: URL?
        var facts: OutputDestinationFacts?
        var occupied: Set<String> = []
        var refusal: String?
        if let destination, let store {
            do {
                let url = try await self.folder(for: destination.rootID, store: store, bookmark: destination.bookmark)
                folder = url
                facts = try await qualify(folder: url, catalogPackage: await sessions.currentPackageURL)
                refusal = facts?.refusal
                occupied = try await occupiedKeys(url)
            } catch {
                refusal = (error as? PhotoError)?.code == .unsupportedOperation
                    ? (error as? PhotoError)?.safeDiagnostic : "The destination folder is unavailable; choose it again."
            }
        } else if let destination {
            // Not yet recorded in the catalog: the folder registered from the panel.
            if let known = folders[destination.rootID] {
                folder = known.url
                facts = try? await qualify(folder: known.url, catalogPackage: await sessions.currentPackageURL)
                refusal = facts?.refusal
                occupied = (try? await occupiedKeys(known.url)) ?? []
            }
        }
        _ = folder
        var rows: [ExportPreflightRow] = []
        var assigned: Set<String> = []
        var inspected = 0
        for target in draft.targets {
            let record = try? await query.developSource(for: target.variantID)
            // The catalog's availability is what import verified; the original may have gone since.
            // A bounded stat (no hash) comes first, so a missing or moved original shows Offline or
            // Changed, never "Unsupported RAW" from inspecting a file that is not there (S06 real use).
            var reachable: ExportRowStatus?
            if let record, record.availability == .available, !target.removed, inspected < inspectionLimit {
                reachable = await reachability(record)
            }
            var inspection: SourceInspection?
            if reachable == nil, let record, inspected < inspectionLimit, record.availability == .available, !target.removed,
               let handle = await handle(for: record) {
                inspected += 1
                inspection = try? await services.renderer.inspectForExport(handle)
            }
            var status = ExportRowClassifier.status(
                record: record, frozen: nil, capturedRecipeHash: target.capturedRecipeHash, unsaved: unsaved.contains(target.variantID),
                inspection: inspection
            )
            if !status.isBlocking || status == .unsupportedRAW, let reachable {
                status = reachable
            }
            let relative = record?.relativePath ?? ""
            // S20c: a virtual copy exports as `{originalStem}-{variantLabel}` (document 32).
            let stem = OutputNaming.variantStem(
                originalStem: OutputNaming.originalStem(ofRelativePath: relative), variantLabel: record?.variantLabel ?? ""
            )
            let orientation = ExifOrientation(normalizing: record?.orientation ?? 1)
            let size = orientation.orientedSize(width: record?.declaredWidth ?? 0, height: record?.declaredHeight ?? 0)
            // S21b: the output size under the panel's size settings; a size that cannot be applied
            // to this photo blocks its row with the reason (never a silently smaller output).
            // ADR-128: so does an AVIF output with an odd edge (never resized or padded to fit).
            // INT-1: the size rule applies to the frame after the head recipe's crop, turns and
            // perspective (Lightroom: the dimensions refer to the cropped image).
            let frame = ExportFrame.size(record?.recipe, orientedWidth: size.width, orientedHeight: size.height)
            var outputSize = frame
            if !status.isBlocking, !target.removed, frame.width > 0, frame.height > 0 {
                switch settings.outputSize(sourceWidth: frame.width, sourceHeight: frame.height) {
                case .success(let planned): outputSize = planned
                case .failure(let refusal): status = .resizeRefused(refusal.message)
                }
            }
            var predicted: String?
            if !target.removed, record != nil {
                var reservedKeys: Set<String> = []
                if let store, let destination {
                    let candidates = (1...8).map {
                        OutputNaming.collisionKey(OutputNaming.candidate(stem: stem, suffix: $0, fileExtension: settings.format.fileExtension))
                    }
                    reservedKeys = (try? await store.reservedOutputKeys(root: destination.rootID, keys: candidates)) ?? []
                }
                let allocation = OutputNaming.allocate(stem: stem, fileExtension: settings.format.fileExtension) { key in
                    occupied.contains(key) || assigned.contains(key) || reservedKeys.contains(key)
                }
                if let allocation {
                    predicted = allocation.name
                    assigned.insert(OutputNaming.collisionKey(allocation.name))
                }
            }
            rows.append(ExportPreflightRow(
                variantID: target.variantID, fileName: (relative as NSString).lastPathComponent, status: status, removed: target.removed,
                headRevisionID: record?.headRevisionID, headRecipeHash: record?.headRecipeHash, sourceHash: record?.sourceHash,
                artifactHashes: record?.recipe?.acceptedArtifacts.map(\.hash) ?? [], stem: stem, predictedName: predicted,
                orientedWidth: size.width, orientedHeight: size.height,
                estimatedBytes: ExportItemDescriptor.outputEstimateBytes(width: outputSize.width, height: outputSize.height, settings: settings),
                outputWidth: outputSize.width, outputHeight: outputSize.height, sourceRootID: record?.rootID, relativePath: record?.relativePath,
                providerID: ExportQueueRequest.providerID(for: record?.recipe), frame: frame
            ))
        }
        return ExportPreflightReport(
            rows: rows, destinationAvailableBytes: facts?.availableBytes,
            destinationReserveBytes: facts.map { ExportLimits.reserveBytes(volumeCapacity: $0.capacityBytes) } ?? 0, destinationRefusal: refusal
        )
    }

    // MARK: Commands

    /// `export.enqueue`: one transaction records the job and every item with its final name
    /// (resolved from one bounded listing of the destination plus the catalog's reservations);
    /// then the runner starts if idle. A retry with the same command ID returns the recorded job.
    public func enqueue(_ request: ExportQueueRequest, newRoot: NewOutputRoot?) async throws -> ExportJobSummary {
        let store = try await writableExportStore()
        let encoder = try services.encoders.encoder(for: request.settings.format)
        try encoder.validate(request.settings)
        guard !request.targets.isEmpty, request.targets.count <= ExportLimits.maximumOutputsPerJob else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an export job holds 1…\(ExportLimits.maximumOutputsPerJob) outputs")
        }
        let folder: URL
        if let known = folders[request.destination.rootID] {
            folder = known.url
        } else {
            folder = try await self.folder(for: request.destination.rootID, store: store, bookmark: request.destination.bookmark)
        }
        let occupied = try await occupiedKeys(folder)
        let settingsHash = try ExportHashing.settingsHash(request.settings, digester: services.digester)
        var plans: [ExportItemPlan] = []
        var manifest: [ExportManifestEntry] = []
        for target in request.targets {
            let dependency = try ExportHashing.dependencyHash(
                recipeHash: target.recipeHash, sourceHash: target.sourceHash, artifactHashes: target.artifactHashes,
                providerID: target.providerID, graphVersion: DevelopRecipe.currentGraphVersion, digester: services.digester
            )
            plans.append(ExportItemPlan(
                variantID: target.variantID, revisionID: target.revisionID, recipeHash: target.recipeHash, sourceHash: target.sourceHash,
                dependencyHash: dependency, settingsHash: settingsHash, stem: target.stem, fileExtension: request.settings.format.fileExtension,
                skipped: target.skipped
            ))
            manifest.append(ExportManifestEntry(variantID: target.variantID, recipeHash: target.recipeHash))
        }
        let intent = ExportJobIntent(
            jobID: request.jobID, settings: request.settings, destinationRootID: request.destination.rootID,
            destinationName: request.destination.displayName, targetCount: request.targets.count,
            outputCount: request.targets.filter { !$0.skipped }.count,
            targetManifestHash: try ExportHashing.manifestHash(manifest, digester: services.digester), recipeChoice: request.recipeChoice
        )
        let intentBytes = try CanonicalJSON.encode(intent)
        let result = try await store.enqueueExport(ExportEnqueue(
            commandID: request.commandID, jobID: request.jobID, intent: intent, intentBytes: intentBytes,
            intentHash: services.digester.sha256(of: intentBytes), rootID: request.destination.rootID, newRoot: newRoot, items: plans,
            occupiedKeys: occupied
        ))
        if let barriers = services.barriers { try? await fileLane.run { barriers.reach(.x1) } }
        await publishJobs()
        kick()
        return result.summary
    }

    /// The in-memory half of a user cancel (review R2): the running job's token is cancelled at
    /// once, without waiting for the actor (which may be awaiting lane F's flush). The durable
    /// `cancel(_:)` follows; the UI says "Cancelled" only after it commits.
    @discardableResult
    public nonisolated func requestCancel(_ job: JobID) -> Bool {
        let requested = Self.now()
        return runningToken.withLock { running in
            guard let running, running.job == job else { return false }
            cancelRequestTimes.withLock { $0[job] = $0[job] ?? requested }
            running.token.cancel()
            return true
        }
    }

    /// Terminal intent (<250 ms ack, docs/14:116): the command commits at once; the running item
    /// stops at its next safe point (logged separately).
    public func cancel(_ job: JobID, requestedAt: Double? = nil) async throws -> ExportJobSummary {
        let started = Self.now()
        services.scheduler?.noteCancelRequested(kind: "export", job: job)
        if current?.jobID == job {
            current?.stopReason = .userCancel
            current?.cancelRequestedAt = requestedAt ?? started
            current?.token.cancel()
        }
        // The same command (idempotent) is retried on a failed commit (review F3); a cancel that
        // still cannot be saved is reported, never left as a silent "Cancelling…".
        let command = ExportJobCommand(jobID: job)
        var attempt = 0
        while true {
            do {
                let summary = try await writableExportStore().cancelExportJob(command)
                publish(.cancelAcknowledged(jobID: job, milliseconds: (Self.now() - started) * 1000))
                services.scheduler?.noteCancelAcked(kind: "export", job: job, milliseconds: (Self.now() - started) * 1000)
                await publishJobs()
                return summary
            } catch {
                attempt += 1
                let typed = error as? PhotoError ?? PhotoError(.databaseFailure, safeDiagnostic: "the cancel could not be saved")
                guard attempt < Self.cancelCommitAttempts, typed.code != .invalidInput else {
                    publish(.cancelFailed(jobID: job, error: typed))
                    await publishJobs()
                    throw typed
                }
                try? await Task.sleep(for: .milliseconds(200 * attempt))
            }
        }
    }

    /// How often the durable cancel is tried before it is reported as failed (review F3).
    static let cancelCommitAttempts = 3

    /// Failed and cancelled items run again with the same names unless they now collide; the
    /// job is queued again (WF-15: succeeded items never rerun).
    public func retry(_ job: JobID) async throws -> ExportJobSummary {
        let store = try await writableExportStore()
        guard try await store.exportJobSummary(job: job) != nil else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such export job")
        }
        // Review R8: the job's own temporaries go before its items are pending again.
        await removeTemporaries(job: job, store: store)
        // S21d: one listing per folder of the job (names are kept unless they now collide there).
        let result = try await store.retryExportJob(ExportJobCommand(jobID: job), occupied: try await occupiedNames(job: job, store: store))
        await publishJobs()
        kick()
        return result
    }

    public func retryItem(_ job: JobID, itemID: Int64) async throws -> ExportJobSummary {
        let store = try await writableExportStore()
        guard try await store.exportJobSummary(job: job) != nil else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such export job")
        }
        await removeTemporaries(job: job, store: store, onlyItem: itemID)
        let result = try await store.retryExportItem(ExportJobCommand(jobID: job), itemID: itemID,
                                                     occupied: try await occupiedNames(job: job, store: store))
        await publishJobs()
        kick()
        return result
    }

    /// Interrupted → queued: the job's own temporaries are removed first, then the pending items run.
    public func resume(_ job: JobID) async throws -> ExportJobSummary {
        let store = try await writableExportStore()
        await removeTemporaries(job: job, store: store)
        let summary = try await store.resumeExportJob(ExportJobCommand(jobID: job))
        await publishJobs()
        kick()
        return summary
    }

    public func discard(_ job: JobID) async throws -> ExportJobSummary {
        let store = try await writableExportStore()
        let summary = try await store.discardExportJob(ExportJobCommand(jobID: job))
        await removeTemporaries(job: job, store: store)
        await publishJobs()
        return summary
    }

    /// Removes this job's own `.partial` files (by item token) from its destination folders. Lane F
    /// is drained first, so no in-flight finalize still owns one; a `promoting` item's temporary is
    /// kept (the next open settles it).
    private func removeTemporaries(job: JobID, store: any ExportStore, onlyItem: Int64? = nil) async {
        await finalizeTail?.value
        var tokens: [ExportOutputLocation: Set<UUID>] = [:]
        var after: Int64?
        while let items = try? await store.exportItems(job: job, after: after, limit: 1000), !items.isEmpty {
            for item in items where item.state != .promoting && (onlyItem == nil || item.itemID == onlyItem) {
                tokens[item.location, default: []].insert(item.itemToken)
            }
            after = items.last?.itemID
        }
        let files = services.files
        // S21d: each folder of the job (a subfolder that was never made holds nothing).
        for (location, owned) in tokens {
            guard let folder = try? await self.folder(for: location, create: false, store: store) else { continue }
            _ = try? await ioWorker.run { try files.removeOwnTemporaries(in: folder, tokens: owned) }
        }
    }

    /// The output file (when `itemName` is given) or the job's destination folder, for Reveal
    /// in Finder (its result is on the user checklist; XCUITest cannot observe Finder).
    public func revealURL(job: JobID, itemName: String?) async -> URL? {
        guard let store = try? await exportStore(), let location = try? await store.exportLocations(job: job).first,
              let folder = try? await self.folder(for: location, create: false, store: store)
        else { return nil }
        guard let itemName else { return folder }
        return folder.appending(path: itemName, directoryHint: .notDirectory)
    }

    /// S21d: the output of one item (Reveal in Finder per row), in its own folder.
    ///
    /// Batch B1-H: the item's **present** record is read first. A Library folder rename or move
    /// rewrites the stored location of the items written beside that folder's originals (in the
    /// folder command's own transaction), and a row shown since before the rename still holds
    /// the old folder; revealing from the row's copy would open a path that no longer exists.
    public func revealURL(item: ExportItemRecord) async -> URL? {
        guard let store = try? await exportStore() else { return nil }
        let present = (try? await store.exportItems(job: item.jobID, after: item.itemID - 1, limit: 1))?.first { $0.itemID == item.itemID } ?? item
        guard let folder = try? await self.folder(for: present.location, create: false, store: store) else { return nil }
        return present.state == .succeeded ? folder.appending(path: present.outputName, directoryHint: .notDirectory) : folder
    }

    // MARK: Open, close, quit

    /// After a writable catalog opens: running/queued export jobs become `interrupted` (one
    /// reconcile command), and only the ≤ 1 `promoting` item per job is settled from a stat and a
    /// hash (C6-10). No export work starts at launch (U6-6).
    public func reconcileAfterOpen() async -> [ExportJobSummary] {
        for entry in folders.values { entry.scope.end() }
        folders = [:]
        preparedLocations = [:]
        resolvedFolderReferences = [:]
        provisionalGrants = [:]
        closing = false
        guard let store = await sessions.currentStore?.exportStore else { return [] }
        if await sessions.currentSummary?.mode.isWritable == true {
            _ = try? await store.markInterruptedExportJobs(commandID: CommandID())
            for item in (try? await store.promotingExportItems()) ?? [] {
                await settlePromoting(item, store: store)
            }
        }
        let jobs = (try? await store.recentExportJobs(limit: 20)) ?? []
        // Every interrupted job is announced at open: the ones a crash left running and the ones
        // "Stop and Quit" already marked (ADR-045 item 4: "Interrupted" with Resume at next launch).
        let interrupted = jobs.filter { $0.state == .interrupted }.count
        if interrupted > 0 { publish(.interruptedAtOpen(count: interrupted)) }
        publish(.jobs(jobs))
        return jobs
    }

    private func settlePromoting(_ item: ExportItemRecord, store: any ExportStore) async {
        guard let expected = item.outputHash, let folder = try? await self.folder(for: item.location, create: false, store: store) else { return }
        let files = services.files
        let resolution: PromotingResolution = (try? await ioWorker.run { () -> PromotingResolution in
            if let final = try files.fileFacts(name: item.outputName, in: folder) {
                return final.digest == expected ? .succeeded : .pending
            }
            if let temp = try files.fileFacts(name: item.partialName, in: folder), temp.digest == expected {
                if try files.promoteLeftover(temporaryName: item.partialName, to: item.outputName, in: folder) == .promoted {
                    try files.syncFolder(folder)
                    return .succeeded
                }
            }
            return .pending
        }) ?? .pending
        try? await store.resolvePromotingItem(job: item.jobID, itemID: item.itemID, resolution: resolution)
    }

    /// "Stop and Quit" / catalog close: the running item stops at its next safe point (an item
    /// past SP7 completes), lane F drains, and the job is left `interrupted` with its pending
    /// items for Resume. Finished files stay.
    public func stopForClose() async {
        closing = true
        if current != nil {
            current?.stopReason = .close
            // The running item reports where it stopped (its footprint window ends there, not at
            // the Stop and Quit click: its provider render cannot be interrupted).
            if current?.cancelRequestedAt == nil { current?.cancelRequestedAt = Self.now() }
            current?.token.cancel()
        }
        await runner?.value
        await finalizeTail?.value
        if await sessions.currentSummary?.mode.isWritable == true, let store = await sessions.currentStore?.exportStore {
            _ = try? await store.markInterruptedExportJobs(commandID: CommandID())
        }
        services.renderer.endExportAdmission()
        for entry in folders.values { entry.scope.end() }
        folders = [:]
        preparedLocations = [:]
        resolvedFolderReferences = [:]
        provisionalGrants = [:]
    }

    // MARK: Runner

    /// Starts the runner if idle (FIFO; one export job at a time).
    public func kick() {
        kickRequested = true
        guard runner == nil, !closing else { return }
        runner = Task { await self.runQueue() }
    }

    private func runQueue() async {
        while !closing {
            kickRequested = false
            guard let store = try? await writableExportStore(), let job = try? await store.nextQueuedExportJob() else {
                if kickRequested { continue }
                break
            }
            // A job that cannot even start (its `queued` → `running` write failed) would be picked
            // again at once: stop the runner instead of spinning; the next kick retries.
            guard await runJob(job, store: store) else { break }
        }
        services.renderer.endExportAdmission()
        runner = nil
    }

    /// False when the job could not be started (nothing ran).
    @discardableResult
    private func runJob(_ job: JobID, store: any ExportStore) async -> Bool {
        let generation: Int64
        do {
            generation = try await store.beginExportJob(job)
        } catch {
            return false
        }
        let token = CancellationToken()
        current = RunningJob(jobID: job, generation: generation, token: token)
        runningToken.withLock { $0 = (job, token) }
        // ADR-044 item 2: exports run before preview building (a hold while this job runs).
        services.scheduler?.setExportJobRunning(job.description, running: true)
        defer {
            current = nil
            runningToken.withLock { $0 = nil }
            cancelRequestTimes.withLock { _ = $0.removeValue(forKey: job) }
            services.scheduler?.setExportJobRunning(job.description, running: false)
        }
        finalizeStop = nil
        await publishJobs()
        let jobInterval = signposter.beginInterval("job")
        defer { signposter.endInterval("job", jobInterval) }

        // S21d: every frozen configuration is validated with its encoder before any item runs
        // (a crafted preset never reaches an encoder); folders are resolved per item location.
        var configurations: [(settings: ExportSettings, encoder: any ImageEncoder, destination: ExportJobDestination)] = []
        do {
            guard let intent = try await store.exportJobIntent(job: job) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the export job intent is missing")
            }
            for config in intent.configs {
                let encoder = try services.encoders.encoder(for: config.settings.format)
                try encoder.validate(config.settings)
                configurations.append((config.settings, encoder, config.destination))
            }
        } catch {
            let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "the export job could not start")
            await stop(job: job, generation: generation, error: typed, store: store)
            return true
        }
        var qualified: [OutputRootID: PhotoError?] = [:]

        var inFlight: Set<Int64> = []
        var after: Int64?
        passes: while true {
            if token.isCancelled { break }
            let window: [ExportItemRecord]
            do {
                window = try await store.pendingExportItems(job: job, after: after, limit: ExportLimits.windowSize)
                    .filter { !inFlight.contains($0.itemID) }
            } catch {
                await stop(job: job, generation: generation, error: error as? PhotoError ?? PhotoError(.databaseFailure, safeDiagnostic: "export window read failed"),
                           store: store)
                return true
            }
            if window.isEmpty {
                await finalizeTail?.value
                inFlight = []
                if let stopError = finalizeStop {
                    await stop(job: job, generation: generation, error: stopError, store: store)
                    return true
                }
                if after == nil { break passes }
                // A new pass picks up items that became pending meanwhile (a single-row Retry).
                after = nil
                let remaining = (try? await store.pendingExportItems(job: job, after: nil, limit: 1)) ?? []
                if remaining.isEmpty { break passes }
                continue
            }
            for item in window {
                if token.isCancelled { break passes }
                if let stopError = finalizeStop {
                    await finalizeTail?.value
                    await stop(job: job, generation: generation, error: stopError, store: store)
                    return true
                }
                inFlight.insert(item.itemID)
                guard configurations.indices.contains(item.configIndex) else {
                    _ = await fail(item, generation: generation,
                                   error: PhotoError(.integrityFailure, safeDiagnostic: "the item names a configuration the job does not have"),
                                   store: store, stopsJob: false)
                    after = item.itemID
                    continue
                }
                let configuration = configurations[item.configIndex]
                // Batch B1-G (batch B1-E decision 5): a "same folder as original" item follows its
                // original. Its folder was frozen at Queue Export; the original may be elsewhere
                // now (a folder renamed or moved in the Library while this job was interrupted). The
                // item is moved to the original's present folder before anything is created or
                // rendered; one whose folder cannot be resolved fails with its reason. Nothing is
                // ever written to the path the original had at Queue.
                var item = item
                if configuration.destination.mode == .sameAsOriginal {
                    let resolved: ExportRunLocation
                    do {
                        resolved = try await runLocation(of: item, destination: configuration.destination, store: store)
                    } catch {
                        // The original's present place could not be read: the item fails as any item whose
                        // catalog read fails (never written on the strength of the frozen folder).
                        let typed = error as? PhotoError ?? PhotoError(.databaseFailure, safeDiagnostic: "catalog read failed")
                        let outcome = await fail(item, generation: generation, error: typed, store: store)
                        after = item.itemID
                        if case .stopJob(let stopError) = outcome {
                            await finalizeTail?.value
                            await stop(job: job, generation: generation, error: stopError, store: store)
                            return true
                        }
                        continue
                    }
                    switch resolved {
                    case .frozen:
                        break
                    case .moved(let location):
                        do {
                            let occupied = ExportOccupiedNames([location: try await listing(at: location, store: store)])
                            item = try await store.relocateExportItem(
                                job: job, generation: generation, itemID: item.itemID, attempt: item.attempt, location: location, occupied: occupied
                            )
                            await publishJobs()
                        } catch {
                            let typed = error as? PhotoError
                                ?? PhotoError(.ioFailure, safeDiagnostic: "the export item could not be moved to its original's folder")
                            _ = await fail(item, generation: generation, error: typed, store: store, stopsJob: false)
                            after = item.itemID
                            continue
                        }
                    case .refused(let refusal):
                        // `permissionDenied` with `stopsJob: false` stores the grant remedy; the other
                        // reasons are stored as they read.
                        let error = refusal == .noGrant
                            ? PhotoError(.permissionDenied, safeDiagnostic: refusal.message)
                            : PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: refusal.message)
                        _ = await fail(item, generation: generation, error: error, store: store, stopsJob: false)
                        after = item.itemID
                        continue
                    }
                }
                // The item's folder: its root (qualified once per job) and its subfolder, created
                // at the first item that needs it. A chosen folder that fails stops the job (S06);
                // a "same folder as original" grant that fails refuses only its own items.
                let folder: URL
                do {
                    let root = try await self.folder(for: ExportOutputLocation(rootID: item.outputRootID, subpath: nil), create: false, store: store)
                    if qualified[item.outputRootID] == nil {
                        let facts = try await qualify(folder: root, catalogPackage: await sessions.currentPackageURL)
                        let refusal: PhotoError? = facts.refusal.map { PhotoError(.permissionDenied, safeDiagnostic: $0) }
                        qualified[item.outputRootID] = .some(refusal)
                    }
                    if let refusal = qualified[item.outputRootID] ?? nil { throw refusal }
                    folder = try await self.folder(for: item.location, create: true, store: store)
                } catch {
                    let typed = error as? PhotoError ?? PhotoError(.permissionDenied, safeDiagnostic: "the export destination folder is unavailable")
                    let isGrant = (try? await store.outputRoot(id: item.outputRootID))?.kind == .sourceFolder
                    guard isGrant else {
                        // S06: a chosen folder that is unavailable stops the job; its items stay pending.
                        await finalizeTail?.value
                        await stop(job: job, generation: generation, error: typed, store: store)
                        return true  // rehearsal: runJob returns Bool since S07 (as the other stop paths)
                    }
                    _ = await fail(item, generation: generation, error: typed, store: store, stopsJob: false)
                    after = item.itemID
                    continue
                }
                let outcome = await process(item, generation: generation, token: token, settings: configuration.settings,
                                            encoder: configuration.encoder, folder: folder, store: store)
                after = item.itemID
                if case .stopJob(let error) = outcome {
                    await finalizeTail?.value
                    await stop(job: job, generation: generation, error: error, store: store)
                    return true
                }
            }
        }
        await finalizeTail?.value
        if token.isCancelled {
            await publishJobs()
            return true
        }
        if let stopError = finalizeStop {
            await stop(job: job, generation: generation, error: stopError, store: store)
            return true
        }
        _ = try? await store.completeExportJob(job: job, generation: generation)
        await publishJobs()
        return true
    }

    /// Batch B1-G: where a "same folder as original" item goes now (``DestinationPlanner/runLocation``):
    /// the photo's present source root and relative path, and that root's grant row. A catalog read
    /// that fails throws: the frozen folder is never used on a guess.
    private func runLocation(of item: ExportItemRecord, destination: ExportJobDestination, store: any ExportStore) async throws -> ExportRunLocation {
        let record = try await sessions.currentStore?.developQuery?.developSource(for: item.variantID)
        var grant: OutputRootID?
        if let record { grant = try await store.sourceFolderGrant(sourceRoot: record.rootID)?.rootID }
        return DestinationPlanner.runLocation(
            destination: destination, frozen: item.location, originalRootID: record?.rootID, originalRelativePath: record?.relativePath,
            grant: grant
        )
    }

    private func stop(job: JobID, generation: Int64, error: PhotoError, store: any ExportStore) async {
        let code = ExportStopReason.stopsJob(error.code) ? error.code : .ioFailure
        if let summary = try? await store.stopExportJob(job: job, generation: generation, code: code) {
            publish(.jobStopped(summary, error))
        }
        await publishJobs()
    }

    // MARK: One item (SP0 … SP5 under the heavy lease, then lane F)

    struct LeaseResult: Sendable {
        let temporary: any OutputTemporaryFile
        let digest: SHA256Digest
        let bytes: Int64
        let width: Int
        let height: Int
        let inspection: OutputInspection
        let encoded: EncodedFacts
        let decoderVersion: String
        let providerID: String
        let graphVersion: UInt32
        let providerMilliseconds: Int
        let graphMilliseconds: Int
        let encodeMilliseconds: Int
        let verifyMilliseconds: Int
        let footprintAtStart: Int
        let footprintAfterProvider: Int
        /// S21b: what the output stage did (nil: the S06 path) and how long its parts took.
        let outputStage: OutputStagePlan?
        let outputStageMilliseconds: [String: Int]
        /// S21c: the mark drawn.
        let watermark: WatermarkProvenance?
        /// ADR-102: the path the render took (recorded in the provenance).
        var renderPath: ExportRenderPath = .wholeFrame
        /// ADR-140: `sceneTap/1` or `sceneStage/oracle` (nil without a scene-stage node).
        var sceneStage: String?
    }

    private func process(
        _ item: ExportItemRecord, generation: Int64, token: CancellationToken, settings: ExportSettings, encoder: any ImageEncoder,
        folder: URL, store: any ExportStore
    ) async -> ItemOutcome {
        let interval = signposter.beginInterval("item")
        defer { signposter.endInterval("item", interval) }
        let job = item.jobID
        let publisher = stagePublisher()
        func stage(_ value: ExportStage) { publisher(.stage(jobID: job, itemID: item.itemID, stage: value)) }

        // SP0: item boundary. At most one item awaits finalize (hook I).
        while finalizeInFlight > 1 {
            await finalizeTail?.value
        }
        if token.isCancelled { return reachedSafePoint(.itemBoundary, item: item.itemID) }

        // Frozen inputs and the §3.6 gate: the baseline is never rendered instead.
        let record: DevelopSourceRecord?
        let frozen: FrozenRecipe?
        // S21e: the descriptive metadata of the item's frozen revision (title, caption, creator,
        // copyright, location text, keywords). It is read here, with the frozen recipe, so an edit
        // made in the Library after Queue Export never reaches a queued item; a set that cannot be
        // read fails the item (the file's own values are never exported in its place).
        let frozenDescriptive: FrozenDescriptive?
        do {
            record = try await sessions.currentStore?.developQuery?.developSource(for: item.variantID)
            frozen = try await store.frozenRecipe(revisionID: item.revisionID, variantID: item.variantID)
        } catch {
            return await fail(item, generation: generation, error: error as? PhotoError ?? PhotoError(.databaseFailure, safeDiagnostic: "catalog read failed"), store: store)
        }
        do {
            frozenDescriptive = try await store.frozenDescriptives(
                [FrozenRevisionKey(revisionID: item.revisionID, variantID: item.variantID)]
            ).first
        } catch {
            return await fail(item, generation: generation, error: Self.descriptiveReadFailure(error), store: store)
        }
        guard let record, let frozen else {
            return await fail(item, generation: generation, error: PhotoError(.sourceUnavailable, safeDiagnostic: "the photo is no longer in the catalog"), store: store)
        }
        guard frozen.recipeHash == item.recipeHash else {
            return await fail(item, generation: generation, error: PhotoError(.integrityFailure, safeDiagnostic: "the frozen recipe hash does not match"), store: store)
        }
        guard let recipe = frozen.recipe else {
            return await fail(item, generation: generation, error: PhotoError(.unsupportedOperation, safeDiagnostic: frozen.failure?.safeDiagnostic ?? "unsupported edit"), store: store)
        }
        guard recipe.acceptedArtifacts.isEmpty else {
            return await fail(item, generation: generation, error: PhotoError(.unsupportedOperation, safeDiagnostic: "the edit has an accepted artifact this build cannot apply"), store: store)
        }
        guard record.availability == .available else {
            return await fail(item, generation: generation, error: PhotoError(.sourceUnavailable, safeDiagnostic: "the original is \(record.availability.rawValue)"), store: store)
        }

        // Admission at SP0 (interim, or S07's policy): wait, never fail on time; the user can cancel.
        let orientation = ExifOrientation(normalizing: record.orientation)
        let oriented = orientation.orientedSize(width: record.declaredWidth, height: record.declaredHeight)
        // S21b: the output size of this photo under the frozen size settings. A size that cannot be
        // applied (ADR-128: an odd AVIF edge too) fails the item with its reason; the encoder's
        // estimates are for the output size.
        // INT-1: the frozen recipe's geometry node gives the frame the size rule applies to (the
        // renderer recomputes it from the size the provider returns).
        let geometryFrame: OutputPixelSize? = ExportFrame.hasGeometry(recipe.values)
            ? ExportFrame.size(recipe.values, orientedWidth: oriented.width, orientedHeight: oriented.height) : nil
        let frame = geometryFrame ?? OutputPixelSize(width: oriented.width, height: oriented.height)
        var outputSize = frame
        if frame.width > 0, frame.height > 0 {
            switch settings.outputSize(sourceWidth: frame.width, sourceHeight: frame.height) {
            case .success(let planned):
                outputSize = planned
            case .failure(let refusal):
                return await fail(item, generation: generation,
                                  error: PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: refusal.message), store: store)
            }
        }
        let estimate = encoder.estimate(width: outputSize.width, height: outputSize.height, settings: settings)
        let descriptor = ExportItemDescriptor(
            jobID: job, itemID: item.itemID, attempt: item.attempt, width: oriented.width, height: oriented.height, settings: settings,
            encoderIdentity: encoder.identity, encoderResidentBytes: estimate.residentBytes, outputEstimateBytes: estimate.outputBytes,
            cameraModel: record.model, renderedSource: recipe.providerConfig.isRendered,
            geometryFrame: oriented.width > 0 && oriented.height > 0 ? geometryFrame : nil,
            // ADR-140: a recipe with a scene-stage node decodes the scene tap X₀ too (one more surface in the estimate).
            sceneSurface: ExportItemDescriptor.needsSceneSurface(recipe.values),
            // ADR-144: grain v5's float32 field, lattice and blur intermediate (seeds until A-H6).
            grainV5: ExportItemDescriptor.grainV5Load(recipe.values)
        )
        let renderer = services.renderer
        let admit: @Sendable (ExportItemDescriptor) -> ExportAdmission = services.admission ?? { renderer.admitExport($0) }
        admission: while true {
            switch admit(descriptor) {
            case .admitted: break admission
            case .refused(let error):
                return await fail(item, generation: generation, error: error, store: store)
            case .wait:
                stage(.waitingForMemory)
                try? await Task.sleep(for: .seconds(ExportLimits.admissionRetrySeconds))
                if token.isCancelled { return reachedSafePoint(.itemBoundary, item: item.itemID) }
            }
        }

        // Source recheck and re-hash (= source_hash), before the provider render.
        stage(.checkingSource)
        let url: URL
        do {
            url = try await resolver.fileURL(rootID: record.rootID, relativePath: record.relativePath)
        } catch {
            return await fail(item, generation: generation, error: PhotoError(.sourceUnavailable, safeDiagnostic: "the original's folder is unavailable"), store: store)
        }
        let fileAccess = services.fileAccess
        let facts: SourceReadFacts
        do {
            facts = try await ioWorker.run { try fileAccess.readFacts(of: url, hashContent: true, isCancelled: { token.isCancelled }) }
        } catch {
            if token.isCancelled { return reachedSafePoint(.afterSourceCheck, item: item.itemID) }
            return await fail(item, generation: generation, error: PhotoError(.sourceUnavailable, safeDiagnostic: "the original cannot be read"), store: store)
        }
        if facts.byteLength != record.verifiedSize
            || (record.verifiedModificationNanoseconds != nil && facts.modificationNanoseconds != record.verifiedModificationNanoseconds)
            || facts.contentHash != item.sourceHash {
            return await fail(item, generation: generation, error: PhotoError(.sourceUnavailable, safeDiagnostic: "the original changed since import"), store: store)
        }
        // S04b: the handle carries the frozen recipe's decoder pin: the export renders with exactly
        // the decoder Develop renders that recipe with (never another one).
        let handle = RawSourceHandle(
            url: url, sourceHash: item.sourceHash, orientation: orientation, declaredWidth: record.declaredWidth,
            declaredHeight: record.declaredHeight, cameraModel: record.model, decoderPin: DecoderPin(recipe.providerConfig),
            builtInLensCorrection: recipe.providerConfig.builtInLensCorrection?.enabled
        )
        let inspection: SourceInspection
        do {
            inspection = try await services.renderer.inspectForExport(handle)
        } catch {
            return await fail(item, generation: generation, error: error as? PhotoError ?? PhotoError(.unsupportedFormat, safeDiagnostic: "inspection failed"), store: store)
        }
        // S04b: a pinned decoder this Mac no longer offers: refused with that reason (the photo needs
        // the explicit decoder update first), never exported with another decoder.
        if inspection.inspection.decodability.isDecodable, let unavailable = inspection.unavailableDecoder {
            return await fail(item, generation: generation,
                              error: PhotoError(.unsupportedOperation, safeDiagnostic: "RAW decoder \(unavailable) unavailable"), store: store)
        }
        guard inspection.inspection.decodability.isDecodable, let config = inspection.config else {
            // S19d-1: a rendered file states its own reason (CMYK, alpha channel, size…).
            var diagnostic = "this RAW cannot be decoded on this Mac"
            if case .unsupported(let reason) = inspection.inspection.decodability, let text = RenderedStatusText.reason(reason) {
                diagnostic = "unsupported file: \(text)"
            }
            return await fail(item, generation: generation, error: PhotoError(.unsupportedFormat, safeDiagnostic: diagnostic), store: store)
        }
        // S19d-1: the recipe and the provider that inspected the file must be of the same kind.
        if recipe.providerConfig.isRendered != inspection.inspection.isRenderedSource {
            return await fail(item, generation: generation,
                              error: PhotoError(.integrityFailure, safeDiagnostic: Self.providerKindMismatchDiagnostic), store: store)
        }
        if recipe.providerConfig.isPinned,
           recipe.providerConfig.providerID != config.providerID || recipe.providerConfig.decoderVersion != config.decoderVersion {
            return await fail(item, generation: generation,
                              error: PhotoError(.unsupportedOperation, safeDiagnostic: "RAW decoder \(recipe.providerConfig.decoderVersion ?? "?") unavailable"),
                              store: store)
        }
        let metadataReader = services.metadataReader
        let software = services.software
        let metadataSettings = settings.metadata
        var sourceMetadata = (try? await ioWorker.run { metadataReader.read(sourceAt: url, settings: metadataSettings, software: software) })
            ?? OutputMetadata.requiredOnly(software: software)
        // S21e (C19-16): the effective values. Each field the policy admits and the frozen revision
        // sets in the catalog replaces the original's; a photo the catalog sets nothing for keeps
        // `sourceMetadata` exactly (so its output is what it was before).
        let catalogDescriptive = frozenDescriptive?.exportDescriptive ?? .none
        sourceMetadata = sourceMetadata.applying(catalogDescriptive, settings: metadataSettings)
        // All supported metadata with "ratings and labels": the photo's current rating and color
        // label (flags are never exported; ratings never change a recipe or settings hash, ADR-041).
        if metadataSettings.policy == .allSupported, metadataSettings.ratingLabel {
            var extended = sourceMetadata.extended ?? OutputExtendedMetadata()
            if record.metadata.rating.stars > 0 { extended.rating = record.metadata.rating.stars }
            if record.metadata.colorLabel != ColorLabel.none { extended.label = record.metadata.colorLabel.displayName }
            sourceMetadata.extended = extended
        }
        let metadata = sourceMetadata
        // S21e: metadata that cannot fit one XMP packet (1 MiB; the keyword and text bounds keep every
        // catalog's values far below it) fails the item here, before anything is rendered or
        // promoted: never an output that silently lacks its packet.
        if metadata.estimatedXMPPacketBytes > ExportDescriptiveLimits.maximumXMPPacketBytes {
            return await fail(item, generation: generation, error: OutputMetadata.metadataTooLarge, store: store)
        }
        // S21c: the job's frozen watermark: its spec hash checked, its tokens resolved for this
        // photo, its image read from the asset store by hash and verified. A missing image fails
        // the item ("watermark image missing"); nothing is ever drawn from a changed file.
        var watermarkInput: WatermarkRenderInput?
        if let reference = settings.watermark {
            switch await prepareWatermark(reference, sourceURL: url, metadata: metadata, policy: metadataSettings.policy,
                                          descriptive: catalogDescriptive) {
            case .success(let input): watermarkInput = input
            case .failure(let error): return await fail(item, generation: generation, error: error, store: store)
            }
        }
        if token.isCancelled { return reachedSafePoint(.afterSourceCheck, item: item.itemID) } // SP1

        // S07: with the scheduler, the boundary is asked again right before the lease. Memory pressure
        // may have risen during the source check, and the heavy lane admits no export at critical
        // pressure (nor an unobserved item at warning): the item waits here, where the row says
        // "Waiting for memory", instead of inside the lane behind another stage's text.
        if services.scheduler != nil {
            prelease: while true {
                switch admit(descriptor) {
                case .admitted: break prelease
                case .refused(let error):
                    return await fail(item, generation: generation, error: error, store: store)
                case .wait:
                    stage(.waitingForMemory)
                    try? await Task.sleep(for: .seconds(ExportLimits.admissionRetrySeconds))
                    if token.isCancelled { return reachedSafePoint(.afterSourceCheck, item: item.itemID) }
                }
            }
        }

        // The heavy lease: render (SP2, SP3.k) → SP4 → encode → verify. The raster is rendered in
        // the output encoding the settings ask for (a 10-bit output gets a 16-bit raster).
        let request = ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: settings.rasterBitDepth,
                                          colorEncoding: settings.colorEncoding, resize: settings.resize, sharpening: settings.sharpening,
                                          watermark: watermarkInput)
        let files = services.files
        let inspector = services.inspector
        let partialName = item.partialName
        let signposter = self.signposter
        let result: LeaseResult
        // B1-A lease 10 (ADR-091 item 3: "Waiting for memory…" while waiting): an item admitted at SP0
        // can still wait in the heavy lane (the footprint rose between the boundary and the lane); while
        // the lane declines it for memory the row says so instead of keeping "Checking source". The
        // lease's start ends the watch under the same lock, so the row never goes back after
        // "Rendering".
        let leaseStarted = OSAllocatedUnfairLock(initialState: (started: false, waitingShown: false))
        let waitWatcher: Task<Void, Never>? = services.scheduler.map { scheduler in
            Task { [publisher] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(ExportLimits.laneWaitPollMilliseconds))
                    let waiting = scheduler.exportWaitingForMemory
                    let stop = leaseStarted.withLock { watch -> Bool in
                        if watch.started { return true }
                        if waiting != watch.waitingShown {
                            watch.waitingShown = waiting
                            publisher(.stage(jobID: job, itemID: item.itemID, stage: waiting ? .waitingForMemory : .checkingSource))
                        }
                        return false
                    }
                    if stop { return }
                }
            }
        }
        defer { waitWatcher?.cancel() }
        do {
            result = try await services.renderer.withExportLease(for: descriptor) { lease -> LeaseResult in
                func check(_ point: ExportSafePoint) throws {
                    if token.isCancelled { throw SafePointStop(point: point) }
                }
                leaseStarted.withLock { watch in
                    watch.started = true
                    publisher(.stage(jobID: job, itemID: item.itemID, stage: .rendering))
                }
                let renderInterval = signposter.beginInterval("render")
                var outcome: ExportRenderOutcome? = try lease.render(request) { point in try check(point) }
                signposter.endInterval("render", renderInterval)
                try check(.beforeEncode)
                publisher(.stage(jobID: job, itemID: item.itemID, stage: .encoding))
                let temporary = try files.createTemporary(in: folder, name: partialName)
                do {
                    let encodeInterval = signposter.beginInterval("encode")
                    let rendered = outcome!
                    let encoded = try encoder.encode(rendered.raster, metadata: metadata, settings: settings, sink: .consumer(temporary),
                                                     isCancelled: { token.isCancelled })
                    signposter.endInterval("encode", encodeInterval)
                    let width = rendered.raster.width
                    let height = rendered.raster.height
                    let provider = (rendered.providerID, rendered.decoderVersion, rendered.graphVersion, rendered.providerMilliseconds,
                                    rendered.graphMilliseconds)
                    let footprints = (rendered.footprintAtStart, rendered.footprintAfterProvider)
                    let stage = (rendered.outputStage, rendered.outputStageMilliseconds, rendered.watermark)
                    let renderPath = rendered.renderPath
                    let sceneStage = rendered.sceneStage
                    outcome = nil // the raster is released before verification
                    publisher(.stage(jobID: job, itemID: item.itemID, stage: .verifying))
                    let verifyStart = Self.now()
                    let verifyInterval = signposter.beginInterval("verify")
                    if let error = temporary.firstError { throw error }
                    let digest = try files.digestTemporary(temporary)
                    let reopened = try inspector.inspect(fileAt: temporary.url)
                    signposter.endInterval("verify", verifyInterval)
                    if let failed = reopened.failedCheck(expectedWidth: width, expectedHeight: height, settings: settings) {
                        throw PhotoError(.integrityFailure, safeDiagnostic: failed)
                    }
                    guard digest.bytes == temporary.bytesWritten else {
                        throw PhotoError(.integrityFailure, safeDiagnostic: "the reopened output has \(digest.bytes) bytes, \(temporary.bytesWritten) were written")
                    }
                    return LeaseResult(
                        temporary: temporary, digest: digest.digest, bytes: digest.bytes, width: width, height: height, inspection: reopened,
                        encoded: encoded, decoderVersion: provider.1, providerID: provider.0, graphVersion: provider.2,
                        providerMilliseconds: provider.3, graphMilliseconds: provider.4, encodeMilliseconds: encoded.milliseconds,
                        verifyMilliseconds: Int((Self.now() - verifyStart) * 1000), footprintAtStart: footprints.0,
                        footprintAfterProvider: footprints.1, outputStage: stage.0, outputStageMilliseconds: stage.1,
                        watermark: stage.2, renderPath: renderPath, sceneStage: sceneStage
                    )
                } catch {
                    files.discard(temporary)
                    throw error
                }
            }
        } catch let stop as SafePointStop {
            return reachedSafePoint(stop.point, item: item.itemID)
        } catch {
            if token.isCancelled { return reachedSafePoint(.afterVerify, item: item.itemID) }
            let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "export render failed")
            return await fail(item, generation: generation, error: typed, store: store)
        }

        // SP5: the heavy lease is released.
        publish(.itemFootprint(jobID: job, itemID: item.itemID, startBytes: result.footprintAtStart, afterProviderBytes: result.footprintAfterProvider))
        if token.isCancelled {
            files.discard(result.temporary)
            return reachedSafePoint(.afterVerify, item: item.itemID)
        }
        if let barriers = services.barriers { try? await fileLane.run { barriers.reach(.x2) } }
        var stageMilliseconds = [
            "provider": result.providerMilliseconds, "graph": result.graphMilliseconds, "encode": result.encodeMilliseconds,
            "verify": result.verifyMilliseconds,
        ]
        for (name, value) in result.outputStageMilliseconds { stageMilliseconds[name] = value }
        let provenance = ExportProvenance(
            providerID: result.providerID, decoderVersion: result.decoderVersion, decoderSelection: recipe.providerConfig.decoderSelection,
            osBuild: services.osBuild, graphVersion: result.graphVersion, encoder: result.encoded.encoderIdentity,
            iccSHA256: result.inspection.iccSHA256?.hex,
            chromaSubsampling: result.encoded.chromaSubsampling ?? result.inspection.streamChroma,
            renderPath: result.renderPath.rawValue,
            stageMilliseconds: stageMilliseconds,
            format: settings.format.rawValue, colorEncoding: settings.colorEncoding.rawValue,
            transferCurve: settings.colorEncoding.transferCurve,
            colorTag: result.encoded.colorTag, containerColor: result.inspection.containerColor,
            embeddedICCSHA256: result.encoded.embeddedICCSHA256,
            streamBitDepth: result.inspection.effectiveBitDepth, lossless: settings.lossless, effort: result.encoded.effort,
            workerThreads: result.encoded.workerThreads, metadataPolicy: settings.metadata.policy.canonicalName,
            outputOperators: result.outputStage?.operators,
            sourceSize: result.outputStage.map { [$0.sourceSize.width, $0.sourceSize.height] }, ppi: settings.resize.ppi,
            watermark: result.watermark,
            catalogMetadata: metadata.catalogProvenance(descriptiveHash: frozenDescriptive?.descriptiveHash,
                                                        digest: { services.digester.sha256(of: $0) }),
            iptcNote: result.encoded.iptcNote,
            sceneStage: result.sceneStage
        )
        let provenanceBytes = (try? CanonicalJSON.encode(provenance)) ?? Data("{}".utf8)
        let outputFacts = ExportOutputFacts(
            outputHash: result.digest, byteCount: result.bytes, width: result.width, height: result.height, bitDepth: settings.bitDepth,
            provenance: provenanceBytes
        )
        submitFinalize(FinalizeWork(item: item, generation: generation, token: token, folder: folder, temporary: result.temporary, facts: outputFacts,
                                    note: ExportNotWrittenNote.text(metadata.catalogNotWritten, iptc: result.encoded.iptcNote)))
        return .handedOff
    }

    struct SafePointStop: Error { let point: ExportSafePoint }

    /// Records where a cancelled item actually stopped (cancel ack vs actual stop, docs/14:116).
    private func reachedSafePoint(_ point: ExportSafePoint, item: Int64?) -> ItemOutcome {
        if let running = current,
           let requested = running.cancelRequestedAt ?? cancelRequestTimes.withLock({ $0[running.jobID] }) {
            publish(.cancelReachedSafePoint(jobID: running.jobID, itemID: item, safePoint: point.description,
                                            milliseconds: (Self.now() - requested) * 1000))
            services.scheduler?.noteNativeDone(kind: "export", job: running.jobID, safePoint: point.description,
                                               milliseconds: (Self.now() - requested) * 1000)
        }
        return .cancelled
    }

    /// Per-item failure; a stopping code (`diskFull`, `permissionDenied`, `databaseFailure`) stops
    /// the job with the rest pending.
    /// S21d: `stopsJob` false keeps a stopping code per item (a "same folder as original" grant
    /// that is missing or revoked refuses only its own photos, with the reason).
    private func fail(_ item: ExportItemRecord, generation: Int64, error: PhotoError, store: any ExportStore, stopsJob: Bool? = nil) async
        -> ItemOutcome {
        if error.code == .cancelled { return reachedSafePoint(.afterVerify, item: item.itemID) }
        let detail = stopsJob == false && error.code == .permissionDenied
            ? "No permission to save beside this original. Grant it in Destination, then Retry." : Self.remedy(error)
        _ = try? await store.failExportItem(
            job: item.jobID, generation: generation, itemID: item.itemID, attempt: item.attempt, code: error.code, detail: detail
        )
        publish(.itemFailed(jobID: item.jobID, itemID: item.itemID, code: error.code, detail: detail))
        await publishJobs()
        return (stopsJob ?? ExportStopReason.stopsJob(error.code)) ? .stopJob(error) : .failed
    }

    /// Stored on a succeeded row whose folder could not be flushed after the rename (review R7).
    public static let folderSyncNote = "Saved, but the folder could not be flushed: the file name may not survive a power loss."

    /// S19d-1: the diagnostic of a recipe whose provider kind (rendered or camera RAW) does not
    /// match the provider that inspected the file.
    static let providerKindMismatchDiagnostic = "the recipe's provider kind does not match the file"

    /// The user-facing error and remedy stored on a failed row (no paths, docs/34).
    static func remedy(_ error: PhotoError) -> String {
        switch error.code {
        case .diskFull: "The destination disk is full. Free space, then Retry."
        case .permissionDenied: "The destination folder can't be written. Choose it again, then Retry."
        case .sourceUnavailable where error.safeDiagnostic == WatermarkErrors.imageMissing:
            "The watermark image is missing from TruongRoom's export assets. Choose the image again in Edit Watermarks…, then queue the export again."
        case .sourceUnavailable: "The original is offline, missing or changed. Reconnect it, then Retry."
        case .unsupportedFormat:
            error.safeDiagnostic.hasPrefix("unsupported file: ")
                ? "This file can't be exported: \(error.safeDiagnostic.dropFirst("unsupported file: ".count))."
                : "This RAW can't be decoded on this Mac."
        case .unsupportedOperation: error.safeDiagnostic
        case .resourceUnavailable: error.safeDiagnostic
        case .integrityFailure where error.safeDiagnostic == Self.descriptiveUnreadableDiagnostic:
            // S21e: the frozen revision's descriptive set is damaged; nothing was written, and it is
            // not a file that "did not verify".
            Self.descriptiveUnreadableRemedy
        case .integrityFailure:
            // S19d-1: a recipe/provider kind mismatch is not a write failure, and Retry cannot fix it.
            error.safeDiagnostic == Self.providerKindMismatchDiagnostic
                ? "The catalog's edit and the original disagree (camera RAW versus rendered file); it was not exported."
                : "The written file did not verify; nothing was saved under its name. Retry."
        case .invalidInput where error.safeDiagnostic == ExportDescriptiveLimits.metadataTooLargeReason:
            // S21e: the photo's keywords and text do not fit one XMP packet; Retry cannot fix it.
            Self.metadataTooLargeRemedy
        case .ioFailure where error.safeDiagnostic.hasPrefix(ExportDescriptiveLimits.metadataNotWrittenReasonPrefix):
            // S21e: a value could not be set in the file's metadata; no file was saved without it.
            Self.metadataNotWrittenRemedy(field: String(error.safeDiagnostic.dropFirst(ExportDescriptiveLimits.metadataNotWrittenReasonPrefix.count)))
        default: "Export failed (\(error.code.rawValue)). Retry."
        }
    }

    public static let metadataTooLargeRemedy = "Metadata too large to write: this photo's keywords and text do not fit the file's "
        + "metadata. Shorten them in the Library, then queue the export again."

    /// S21e: the diagnostic of an item whose frozen revision names descriptive metadata that cannot be
    /// read (the set is not stored, does not hash to its key or does not decode).
    static let descriptiveUnreadableDiagnostic = "the photo's catalog metadata could not be read"
    public static let descriptiveUnreadableRemedy = "This photo's catalog metadata could not be read. Open the catalog's Library, "
        + "check the photo, then queue the export again."

    /// The error an item fails with when its frozen descriptive metadata cannot be read: a damaged
    /// set keeps its code (`integrityFailure`) and gets the diagnostic the remedy names; a catalog
    /// that could not be read at all stays a database failure.
    static func descriptiveReadFailure(_ error: any Error) -> PhotoError {
        guard let typed = error as? PhotoError else { return PhotoError(.databaseFailure, safeDiagnostic: "catalog read failed") }
        switch typed.code {
        case .databaseFailure, .cancelled, .staleGeneration, .resourceUnavailable: return typed
        default: return PhotoError(.integrityFailure, safeDiagnostic: descriptiveUnreadableDiagnostic)
        }
    }

    /// "Metadata could not be written (Title): no file was saved. Retry."
    public static func metadataNotWrittenRemedy(field: String) -> String {
        "Metadata could not be written (\(field)): no file was saved without it. Retry."
    }

    // MARK: Lane F (hook I)

    private func submitFinalize(_ work: FinalizeWork) {
        finalizeInFlight += 1
        laneFItems.add(1, ordering: .relaxed)
        finalizeHighWaterMark = max(finalizeHighWaterMark, finalizeInFlight)
        let previous = finalizeTail
        finalizeTail = Task {
            await previous?.value
            await self.finalize(work)
        }
    }

    private func finalize(_ work: FinalizeWork) async {
        defer {
            finalizeInFlight -= 1
            laneFItems.subtract(1, ordering: .relaxed)
        }
        let interval = signposter.beginInterval("finalize")
        defer { signposter.endInterval("finalize", interval) }
        let item = work.item
        publish(.stage(jobID: item.jobID, itemID: item.itemID, stage: .saving))
        let files = services.files
        let temporary = work.temporary
        guard let store = try? await exportStore() else {
            files.discard(temporary)
            return
        }
        // fsync + F_FULLFSYNC + close (APFS can report ENOSPC late).
        do {
            try await fileLane.run { [self] in
                laneFFlushing.store(true, ordering: .relaxed)
                defer { laneFFlushing.store(false, ordering: .relaxed) }
                try files.flushAndClose(temporary)
            }
        } catch {
            files.discard(temporary)
            let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "flush failed")
            _ = try? await store.failExportItem(job: item.jobID, generation: work.generation, itemID: item.itemID, attempt: item.attempt,
                                                code: typed.code, detail: Self.remedy(typed))
            publish(.itemFailed(jobID: item.jobID, itemID: item.itemID, code: typed.code, detail: Self.remedy(typed)))
            if ExportStopReason.stopsJob(typed.code) { finalizeStop = typed }
            return
        }
        // SP6, then SP7: the accept point (generation CAS).
        if work.token.isCancelled {
            files.discard(temporary)
            _ = reachedSafePoint(.beforeAcceptPoint, item: item.itemID)
            return
        }
        let accepted: Bool
        do {
            accepted = try await store.acceptExportOutput(job: item.jobID, generation: work.generation, itemID: item.itemID,
                                                          attempt: item.attempt, facts: work.facts)
        } catch {
            // Catalog volume full or another database failure: the temp goes; the item stays pending.
            files.discard(temporary)
            finalizeStop = error as? PhotoError ?? PhotoError(.databaseFailure, safeDiagnostic: "the accept point failed")
            return
        }
        guard accepted else {
            files.discard(temporary)
            _ = reachedSafePoint(.acceptPoint, item: item.itemID)
            return
        }
        if let barriers = services.barriers { try? await fileLane.run { barriers.reach(.x3) } }
        // The exclusive rename; EEXIST takes the next suffix (never an overwrite).
        var name = item.outputName
        do {
            renaming: while true {
                let target = name
                switch try await fileLane.run({ try files.promote(temporary, to: target) }) {
                case .promoted:
                    break renaming
                case .nameTaken:
                    let occupied = ExportOccupiedNames([item.location: try await occupiedKeys(work.folder)])
                    name = try await store.reallocateExportName(job: item.jobID, itemID: item.itemID, occupied: occupied)
                case .unsupported:
                    files.discard(temporary)
                    let detail = "This disk format can't guarantee safe export names; export to an APFS folder."
                    try? await store.failPromotingItem(job: item.jobID, itemID: item.itemID, code: .unsupportedOperation, detail: detail)
                    publish(.itemFailed(jobID: item.jobID, itemID: item.itemID, code: .unsupportedOperation, detail: detail))
                    return
                }
            }
        } catch {
            files.discard(temporary)
            let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "rename failed")
            try? await store.failPromotingItem(job: item.jobID, itemID: item.itemID, code: typed.code, detail: Self.remedy(typed))
            publish(.itemFailed(jobID: item.jobID, itemID: item.itemID, code: typed.code, detail: Self.remedy(typed)))
            if ExportStopReason.stopsJob(typed.code) { finalizeStop = typed }
            return
        }
        // The file now has its final name. A failed folder flush cannot undo that, so the row
        // follows the file (review R7): succeeded, with a weaker-durability note.
        var durabilityNote: String?
        do {
            try await fileLane.run { try files.syncFolder(work.folder) }
        } catch {
            durabilityNote = Self.folderSyncNote
        }
        if let barriers = services.barriers { try? await fileLane.run { barriers.reach(.x4) } }
        do {
            // The item's note (`outcome_detail` of a succeeded row): durability first, then S21e's
            // "Not written: …" for catalog values over a bound and B1-J's "IPTC …; full … in XMP."
            let notes = [durabilityNote, work.note].compactMap { $0 }
            let record = try await store.completeExportOutput(job: item.jobID, itemID: item.itemID,
                                                              note: notes.isEmpty ? nil : notes.joined(separator: " "))
            if let barriers = services.barriers { try? await fileLane.run { barriers.reach(.x5) } }
            publish(.itemCompleted(record))
            await publishJobs()
        } catch {
            // The final file is verified and flushed; the promoting row reconciles at the next open.
            finalizeStop = error as? PhotoError ?? PhotoError(.databaseFailure, safeDiagnostic: "the succeeded commit failed")
        }
    }

    // MARK: Helpers

    /// Offline (unreachable or unreadable), Changed (size or time differs) or nil when the original
    /// is there as imported. Never hashes (preflight stays light).
    private func reachability(_ record: DevelopSourceRecord) async -> ExportRowStatus? {
        guard let url = try? await resolver.fileURL(rootID: record.rootID, relativePath: record.relativePath) else { return .offline }
        let fileAccess = services.fileAccess
        guard let facts = try? await ioWorker.run({ try fileAccess.readFacts(of: url, hashContent: false, isCancelled: { false }) }) else {
            return .offline
        }
        if facts.byteLength != record.verifiedSize
            || (record.verifiedModificationNanoseconds != nil && facts.modificationNanoseconds != record.verifiedModificationNanoseconds) {
            return .changed
        }
        return nil
    }

    private func handle(for record: DevelopSourceRecord) async -> RawSourceHandle? {
        guard let sourceHash = record.sourceHash,
              let url = try? await resolver.fileURL(rootID: record.rootID, relativePath: record.relativePath)
        else { return nil }
        // S04b: the head recipe's decoder pin (the preflight inspects what an export would render).
        return RawSourceHandle(
            url: url, sourceHash: sourceHash, orientation: ExifOrientation(normalizing: record.orientation),
            declaredWidth: record.declaredWidth, declaredHeight: record.declaredHeight, cameraModel: record.model,
            decoderPin: DecoderPin(record.recipe?.providerConfig),
            builtInLensCorrection: record.recipe?.providerConfig.builtInLensCorrection?.enabled
        )
    }

    static let providerID = "apple.cirawfilter"

    // MARK: S21c watermark

    /// The frozen watermark of one item made ready to draw (see `process`).
    private func prepareWatermark(
        _ reference: ExportWatermarkReference, sourceURL: URL, metadata: OutputMetadata, policy: ExportMetadataPolicy,
        descriptive: ExportDescriptive
    ) async -> Result<WatermarkRenderInput, PhotoError> {
        if let problem = reference.validationProblem() {
            return .failure(PhotoError(.invalidInput, safeDiagnostic: "export settings field watermark.\(problem.field): \(problem.reason)"))
        }
        let digester = services.digester
        guard reference.verifySpecHash({ digester.sha256(of: $0).hex }) else {
            return .failure(PhotoError(.integrityFailure, safeDiagnostic: "the frozen watermark does not match its hash"))
        }
        var text: String?
        if reference.spec.kind == .text {
            var source = metadata
            // The tokens need the original's copyright and capture date even when the file's
            // metadata policy writes none of them (they are drawn, not embedded).
            if !reference.spec.tokens.isEmpty, policy == .requiredOnly {
                let reader = services.metadataReader
                let software = services.software
                source = (try? await ioWorker.run {
                    reader.read(sourceAt: sourceURL, settings: .defaults(for: .copyrightAndCapture), software: software)
                }) ?? metadata
            }
            text = reference.spec.resolvedText(Self.watermarkTokenValues(source, descriptive: descriptive))
        }
        var bytes: Data?
        if let image = reference.spec.image {
            guard let assets = services.watermarkAssets else {
                return .failure(PhotoError(.sourceUnavailable, safeDiagnostic: WatermarkErrors.imageMissing))
            }
            do {
                bytes = try await ioWorker.run { try assets.read(sha256: image.sha256) }
            } catch {
                let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "the watermark image could not be read")
                return .failure(typed)
            }
        }
        return .success(WatermarkRenderInput(spec: reference.spec, specHash: reference.specHash, text: text, imageBytes: bytes))
    }

    /// `{year}` from the original's capture date; `{copyright}` is the effective copyright (S21e,
    /// C19-16): the catalog's value at the photo's revision, else the original's own. An explicitly
    /// empty catalog value draws nothing for the token.
    static func watermarkTokenValues(_ metadata: OutputMetadata, descriptive: ExportDescriptive = .none) -> WatermarkTokenValues {
        WatermarkTokenValues(year: WatermarkTokenValues.year(fromCaptureDate: metadata.dateTimeOriginal),
                             copyright: descriptive.effectiveText(.copyright, embedded: metadata.copyright))
    }

    /// The token values of one draft photo, for the placement preview (light: one metadata read).
    public func watermarkTokens(for variantID: VariantID) async -> WatermarkTokenValues {
        guard let record = try? await sessions.currentStore?.developQuery?.developSource(for: variantID),
              let url = try? await resolver.fileURL(rootID: record.rootID, relativePath: record.relativePath)
        else { return .empty }
        let reader = services.metadataReader
        let software = services.software
        // S21e: the preview shows what an export queued now would draw: the Saved head's catalog copyright.
        var descriptive = ExportDescriptive.none
        if let head = try? await sessions.currentStore?.descriptiveStore?.descriptiveHeads(for: [variantID]).first {
            descriptive = ExportDescriptive(overrides: head.set.fields, keywords: .empty)
        }
        let metadata = (try? await ioWorker.run {
            reader.read(sourceAt: url, settings: .defaults(for: .copyrightAndCapture), software: software)
        }) ?? OutputMetadata.requiredOnly(software: software)
        return Self.watermarkTokenValues(metadata, descriptive: descriptive)
    }

    static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
}
