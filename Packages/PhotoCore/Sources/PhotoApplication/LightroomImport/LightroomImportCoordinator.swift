import Foundation
import PhotoContracts
import PhotoDomain

/// What the preview sheet asks the import for (S23 brief sections 7 and 10).
public struct LightroomImportRequest: Sendable {
    /// The chosen `.lrcat`, inside the folder the user granted.
    public let catalogURL: URL
    /// That folder (for a read-only bookmark, so a resume after a restart can stage again).
    public let catalogFolder: URL
    public let options: LightroomImportOptions
    /// The folders of roots to read originals from (found next to the catalog, at the recorded
    /// path, or located by the user), by Lightroom root `id_local`.
    public let rootFolders: [Int64: URL]
    /// The catalog's SHA-256 when the preview read it: the import refuses a catalog that changed
    /// since (the user must preview again).
    public let previewedSHA256: SHA256Digest?

    public init(catalogURL: URL, catalogFolder: URL, options: LightroomImportOptions, rootFolders: [Int64: URL], previewedSHA256: SHA256Digest?) {
        self.catalogURL = catalogURL
        self.catalogFolder = catalogFolder
        self.options = options
        self.rootFolders = rootFolders
        self.previewedSHA256 = previewedSHA256
    }
}

/// Progress published to the UI; counts are re-derived from the catalog at every window.
public enum LightroomImportEvent: Sendable {
    case progress(LightroomImportProgress)
    /// A window committed photos: the grid re-queries (debounced).
    case committed(importID: LightroomImportID, photos: Int)
    case finished(LightroomImportSummary)
    case failed(importID: LightroomImportID?, error: PhotoError)
}

public struct LightroomImportProgress: Sendable, Hashable {
    public let importID: LightroomImportID
    public let phase: LightroomImportPhase
    public let window: Int
    public let windows: Int
    public let photosDone: Int
    public let photosTotal: Int

    public init(importID: LightroomImportID, phase: LightroomImportPhase, window: Int, windows: Int, photosDone: Int, photosTotal: Int) {
        self.importID = importID
        self.phase = phase
        self.window = window
        self.windows = windows
        self.photosDone = photosDone
        self.photosTotal = photosTotal
    }
}

/// Runs Lightroom catalog imports (S23b; S23 brief section 7; ADR-050.4):
///
/// 1. **Start**: stage a private copy of the catalog inside the TruongRoom catalog's `staging/`
///    (the staged copy lives for the job: resume needs it), open it read-only (ADR-057), read the
///    structure, plan collections and keywords, then the phase-0 command (job, import row, roots,
///    collections, keywords) in one transaction.
/// 2. **Windows** of ≤32 photos, masters then virtual copies: everything is computed outside the
///    transaction (parse, adapter, file hashes, recipes), then one writer transaction per window.
/// 3. **Stacks** in chunks of ≤32, then **finish** (the job completes, the staged copy is removed).
///
/// **Cancel** stops at the next window boundary: committed windows stay, the job is `cancelled`,
/// and Resume continues after the last committed `id_local`. A crash leaves the job `running`; the
/// next open marks it `interrupted` (no automatic I/O at launch, like S03's C-8). Resume uses the
/// staged copy if it is still there; otherwise it stages again from the bookmark of the
/// catalog's folder and requires the same SHA-256 (a changed catalog is refused: start a new
/// import, which skips the photos already imported). A second import of the same catalog creates
/// nothing new: every photo is "already imported" (idempotency key: catalog identity + `id_global`).
///
/// It never touches SQL or concrete services, and never writes to the Lightroom catalog or its
/// folder: the source is only staged (copied with hashes) and stat'ed.
public actor LightroomImportCoordinator {
    public struct Services: Sendable {
        public let staging: any LightroomSourceStaging
        public let sources: any LightroomCatalogImportSourceFactory
        public let adapter: any LightroomInterchangeAdapting
        public let fileAccess: any ImportFileAccess
        public let metadataReader: any SourceMetadataReader
        public let digester: any ContentDigester
        public let sourceAccess: any SourceAccess
        /// S23c: Lightroom previews and Smart Previews for offline originals (ADR-054.2); nil keeps
        /// none (the report says so).
        public let media: LightroomMediaServices?
        /// Batch B1-I: the write-time gate of every imported recipe (the strict codec the catalog
        /// decodes with). Nil only in unit tests with fake stores.
        public let recipeCodec: (any RecipeCodec)?
        /// ADR-144 F1: `sysctl kern.osversion`, the provenance recorded with a decoder pin made at import.
        public let osRawIdentity: @Sendable () -> String?

        public init(
            staging: any LightroomSourceStaging, sources: any LightroomCatalogImportSourceFactory, adapter: any LightroomInterchangeAdapting,
            fileAccess: any ImportFileAccess, metadataReader: any SourceMetadataReader, digester: any ContentDigester, sourceAccess: any SourceAccess,
            media: LightroomMediaServices? = nil, recipeCodec: (any RecipeCodec)? = nil, osRawIdentity: @escaping @Sendable () -> String? = { nil }
        ) {
            self.recipeCodec = recipeCodec
            self.osRawIdentity = osRawIdentity
            self.staging = staging
            self.sources = sources
            self.adapter = adapter
            self.fileAccess = fileAccess
            self.metadataReader = metadataReader
            self.digester = digester
            self.sourceAccess = sourceAccess
            self.media = media
        }
    }

    /// Develop, snapshot, history and metadata texts read per page at most (the page holds fewer
    /// photos when their texts are larger; always at least one).
    public static let pageByteBudget = 48 << 20

    /// The bound of the job's and the start command's intent (`lightroom_imports` stores the options under the same).
    public static let maximumIntentBytes = 65_536

    private struct Active {
        let importID: LightroomImportID
        let token: CancellationToken
        let task: Task<Void, Never>
    }

    /// Internal (not private) since S23c: the media extension (LightroomImportCoordinator+Media.swift) reads them.
    let sessions: CatalogSessionController
    let services: Services
    private let worker = BlockingWorker(label: "app.truongroom.lightroom-import")
    private var active: Active?
    /// Batch B1-I: starts and resumes that are staging or opening a copy right now (not yet `active`):
    /// the abandoned-staging sweep never runs beside them.
    private var stagingInFlight = 0
    /// Orchestrator decision 10 (batch B1-H, adopted for Lightroom state at the B1-I merge): the resolver of the
    /// decoder that renders an online RAW, the one the import's sidecar and preset steps use. Nil (unit tests, the
    /// durability host): the decoder stays unknown and Luminance noise reduction is listed, never written.
    private var configuredPins: (any ImportDecoderPinning)?

    public func configure(pins: (any ImportDecoderPinning)?) { configuredPins = pins }

    /// Orchestrator decision 1 (the rule of a sidecar, B1-H decision 2): the matcher of a photo's own lens profile
    /// (PhotoImaging's provider over the bundled database, the imported profiles and the rule book), and the
    /// candidates the user confirmed in Lens Corrections. Nil (unit tests, the durability host): no profile is
    /// assigned at import and the report says that none is available.
    private var lensResolver: (any LensCorrectionResolving)?
    private var confirmedLensCandidates: (@MainActor @Sendable () -> Set<String>)?

    public func configure(lens: (any LensCorrectionResolving)?, confirmedCandidateIDs: (@MainActor @Sendable () -> Set<String>)? = nil) {
        lensResolver = lens
        confirmedLensCandidates = confirmedCandidateIDs
    }

    /// The profile part of one photo's imported state, for settings whose lens switch is on. Assigned
    /// only for an online RAW whose decoder is known not to correct the lens itself (never a double
    /// correction) and that has a match of ours (a rule, else the exact match, as Lens Defaults);
    /// otherwise the switch and amounts stay stored and the note says why. An offline original and a
    /// virtual copy are decided when the original is online (`deferred`).
    private func lensProfilePart(
        kind: SourceMediaKind, source: (url: URL, hash: SHA256Digest, metadata: SourceImageMetadata)?, orientation: Int,
        builtIn: BuiltInLensCorrection? = nil
    ) async -> (assignment: LensAssignment?, note: String, deferred: Bool) {
        typealias Words = LightroomImportPlanner.LensProfile
        guard kind == .raw else { return (nil, Words.renderedFile, false) }
        guard let source else { return (nil, Words.whenOnline, true) }
        guard let lensResolver else { return (nil, Words.noneAvailable, false) }
        // ADR-115 area review GJ M-4: the original is online here, so an unreadable decoder lens state is said as such and
        // is not deferred (relinking never applies to an online photo).
        guard let pins = configuredPins,
              let state = await pins.decoderLensCorrection(forFile: source.url, sourceHash: source.hash, metadata: source.metadata)
        else { return (nil, Words.decoderLensUnknown, false) }
        // ADR-101.4: the state the photo will decode with (its recorded built-in correction; a Sony E/FE file is off) says
        // which components the built-in correction covers; the profile is assigned without them (its vignetting applies).
        let covered = BuiltInLensProfileRule.covered(decoder: state, recorded: builtIn)
        let confirmed = await confirmedLensCandidates?() ?? []
        let result = await lensResolver.assignment(for: LensAssignmentRequest(
            shot: LightroomImportPlanner.lensShot(source.metadata), orientation: ExifOrientation(normalizing: orientation),
            confirmedCandidateIDs: confirmed, mode: .defaults
        ))
        guard case .assigned(let resolved, _) = result else { return (nil, Words.noneAvailable, false) }
        // Nothing of the profile is left without the built-in correction's components: the decoder corrects the lens.
        guard let assignment = BuiltInLensProfileRule.profilePart(resolved, covered: covered) else { return (nil, Words.decoderCorrects, false) }
        return (assignment, Words.assigned, false)
    }
    private var continuations: [UUID: AsyncStream<LightroomImportEvent>.Continuation] = [:]

    public init(sessions: CatalogSessionController, services: Services) {
        self.sessions = sessions
        self.services = services
    }

    // MARK: Events

    public func events() -> AsyncStream<LightroomImportEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: LightroomImportEvent.self, bufferingPolicy: .bufferingNewest(128))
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

    private func publish(_ event: LightroomImportEvent) {
        for continuation in continuations.values { continuation.yield(event) }
    }

    public var activeImportID: LightroomImportID? { active?.importID }

    // MARK: Commands

    private func writableStore() async throws -> any LightroomImportStore {
        try await sessions.requireWritableSession(for: "Lightroom import")
        guard let store = await sessions.currentStore?.lightroomImportStore else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot record Lightroom imports")
        }
        return store
    }

    /// `lightroom.import.start`: stages, plans and commits phase 0, then runs the windows.
    public func start(_ request: LightroomImportRequest) async throws -> LightroomImportID {
        guard active == nil else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "a Lightroom import is already running")
        }
        stagingInFlight += 1
        defer { stagingInFlight -= 1 }
        let store = try await writableStore()
        guard let stagingRoot = await sessions.currentPaths?.stagingURL else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no catalog is open")
        }
        let services = self.services
        let token = CancellationToken()
        // Stage into the catalog package, open, check and read the structure (blocking: worker).
        let opened = try await worker.run { () throws -> OpenedSource in
            let staged = try services.staging.stage(catalog: request.catalogURL, stagingRoot: stagingRoot, isCancelled: { token.isCancelled })
            do {
                let source = try services.sources.openForImport(staged)
                do {
                    guard try source.passesIntegrityCheck() else {
                        throw PhotoError(.integrityFailure, detail: .lightroomSource(.damaged), safeDiagnostic: "the staged Lightroom catalog failed quick_check")
                    }
                    return OpenedSource(staged: staged, source: source, structure: try source.catalogStructure())
                } catch {
                    source.close()
                    throw error
                }
            } catch {
                services.staging.removeStaging(staged)
                throw error
            }
        }
        var keepStaged = false
        defer {
            if !keepStaged {
                opened.source.close()
                services.staging.removeStaging(opened.staged)
            }
        }
        guard let catalogFile = opened.staged.sourceFiles.first(where: { $0.role == .catalog }) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the staged Lightroom catalog has no source hash")
        }
        if let previewed = request.previewedSHA256, previewed != catalogFile.sha256 {
            throw PhotoError(.invalidInput, detail: .lightroomSource(.changedWhileCopying),
                             safeDiagnostic: "the Lightroom catalog changed since the preview; preview it again")
        }
        let structure = opened.structure
        let plan = LightroomImportPlanner.planStructure(structure, adapter: services.adapter)
        // S23c: Lightroom previews / Smart Previews next to the catalog (read-only; previews.db staged).
        let media = await openMedia(catalogFolder: request.catalogFolder, catalogFileName: opened.staged.catalogFileName, staged: opened.staged,
                                    options: request.options, token: token)
        var mediaHandedOff = false
        defer { if !mediaHandedOff { closeMedia(media) } }

        // Every root of the catalog with its decision (follow-up round 2, item 3): recorded as `lightroom_roots` rows,
        // sealed in the intent by count and SHA-256, so the intent stays small for any number of roots.
        let rootPlans = LightroomImportPlanner.effectiveRootPlans(structure.roots, options: request.options)
        var options = request.options
        options.roots = rootPlans
        let rootSeal = LightroomRootPlanSeal(count: rootPlans.count, sha256: services.digester.sha256(of: try LightroomRootPlan.canonicalBytes(rootPlans)))

        // Bindings: a read-only bookmark of each folder to read originals from. A re-import of the same Lightroom
        // catalog reuses an earlier import's binding of a root to the same folder (follow-up round 2, item 1).
        var earlierBindings: [LightroomRootBinding] = []
        if LightroomReimport.sharesStructure(structure.identity) {
            earlierBindings = try await store.lightroomEarlierBindings(identity: structure.identity.value)
        }
        let sourceAccess = services.sourceAccess
        let bindings = try LightroomImportPlanner.bindings(
            plans: rootPlans, folders: request.rootFolders, earlier: earlierBindings,
            sameFolder: { earlier, folder in
                guard let resolved = try? sourceAccess.resolve(SourceBookmark(data: earlier.bookmark, readOnly: true)) else { return false }
                return LightroomImportPlanner.sameFolder(resolved.url, folder)
            },
            make: { lrRootID, folder in
                LightroomRootBinding(
                    lrRootID: lrRootID, sourceRootID: SourceRootID(), bookmark: try sourceAccess.makeBookmark(for: folder, readOnly: true).data,
                    volumeUUID: try? folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
                    displayName: LightroomStoredText.prefix(folder.lastPathComponent, maximumScalars: 255)
                )
            }
        )
        let catalogBookmark = try? services.sourceAccess.makeBookmark(for: request.catalogFolder, readOnly: true).data
        let importID = LightroomImportID()
        let intent = LightroomImportIntent(
            importID: importID, catalogFileName: opened.staged.catalogFileName, identity: structure.identity,
            databaseVersion: opened.source.version.databaseVersion ?? "unknown", cameraRawVersion: opened.source.version.cameraRawVersion,
            sourceSHA256: catalogFile.sha256, openMode: opened.staged.openMode, options: options, rootPlan: rootSeal
        )
        let intentBytes = try CanonicalJSON.encode(intent)
        // What is left in the intent is bounded by the user's own choices (label texts mapped in the preview); a
        // refusal names them here rather than as a failed CHECK inside the Start transaction.
        guard intentBytes.count <= Self.maximumIntentBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the import options are too large to record (\(options.labelMapping.count) mapped label texts); map fewer label texts")
        }
        var notes = plan.notes
        if structure.identity.source != .storeProvider {
            notes.insert("the catalog has no stored identity; photos are matched by their Lightroom identity and this catalog’s first photo", at: 0)
        }
        if opened.staged.openMode == .withWriteAheadLog { notes.insert("unsaved Lightroom changes were included", at: 0) }
        notes += media?.notes ?? []
        let summary = try await store.startLightroomImport(LightroomImportStart(
            commandID: CommandID(), jobID: JobID(), intent: intent, intentBytes: intentBytes, intentHash: services.digester.sha256(of: intentBytes),
            stagedSHA256: catalogFile.sha256, roots: structure.roots, bindings: bindings, collections: plan.collections, keywords: plan.keywords,
            notes: notes
        ), stagedFolderName: opened.staged.folder.deletingLastPathComponent().lastPathComponent, sourceFolderBookmark: catalogBookmark)
        keepStaged = true
        let roots = Dictionary(bindings.compactMap { binding in request.rootFolders[binding.lrRootID].map { (binding.lrRootID, (binding.sourceRootID, $0)) } },
                               uniquingKeysWith: { first, _ in first })
        mediaHandedOff = true
        launch(summary: summary, store: store, opened: opened, rootFolders: roots, decisions: options.decisions, token: token, media: media)
        return importID
    }

    /// Cancel (ADR-050.4): the runner stops at the next window boundary; committed windows stay.
    public func cancel(importID: LightroomImportID) async throws -> LightroomImportSummary {
        let store = try await writableStore()
        if let active, active.importID == importID {
            active.token.cancel()
            _ = await active.task.value
        }
        guard let summary = try await store.lightroomImportSummary(importID: importID) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such Lightroom import")
        }
        guard summary.jobState == "running" || summary.jobState == "interrupted" else { return summary }
        let cancelled = try await store.cancelLightroomImport(LightroomImportCommand(
            commandID: CommandID(), importID: importID, jobID: summary.jobID, generation: summary.generation
        ))
        publish(.finished(cancelled))
        return cancelled
    }

    /// Batch B1-I (orchestrator decision 4): Discard of an unfinished import, as S03's import jobs offer it. A
    /// running import is stopped at its window boundary first. The discard is committed (the import never
    /// resumes), then its staged copy of the Lightroom catalog is removed at once; a kill between the two leaves
    /// a copy no import names, which the sweep at the next open removes. The photos its committed windows
    /// imported stay (whole photos only; Remove Imported Photos… removes them). Only this app's own staging
    /// folder inside the catalog package is touched: never the Lightroom catalog or its folder.
    @discardableResult
    public func discard(importID: LightroomImportID) async throws -> LightroomImportSummary {
        let store = try await writableStore()
        if let active, active.importID == importID {
            active.token.cancel()
            _ = await active.task.value
        }
        guard var summary = try await store.lightroomImportSummary(importID: importID) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such Lightroom import")
        }
        if summary.discarded { return summary }
        // A runner stopped above (or one that is gone) leaves the job `running`: the cancel is recorded first, as
        // Cancel does, so the discard below finds a cancelled import (pre-build review, batch B1-I).
        if summary.jobState == "running", active == nil {
            summary = try await store.cancelLightroomImport(LightroomImportCommand(
                commandID: CommandID(), importID: importID, jobID: summary.jobID, generation: summary.generation
            ))
        }
        guard summary.canDiscard else {
            throw PhotoError(.invalidInput, safeDiagnostic: "this Lightroom import is \(summary.jobState); there is nothing to discard")
        }
        // Read before the command forgets it.
        let stagedName = (try? await store.lightroomResumeFacts(importID: importID))?.stagedFolderName
        let discarded = try await store.discardLightroomImport(LightroomImportCommand(
            commandID: CommandID(), importID: importID, jobID: summary.jobID, generation: summary.generation
        ))
        if let stagedName, let stagingRoot = await sessions.currentPaths?.stagingURL {
            let staging = services.staging
            _ = try? await worker.run { staging.removeDiscardedStaging(in: stagingRoot, runFolderName: stagedName) }
        }
        publish(.finished(discarded))
        return discarded
    }

    /// Resume an interrupted or cancelled import (generation + 1).
    ///
    /// Follow-up round 2 (item 1): a root to read originals from whose bookmark no longer resolves is never imported as
    /// offline silently. While the masters phase still has photos of such a folder to read (N > 0, counted on the staged
    /// copy), Resume changes nothing and returns ``LightroomResumeOutcome/foldersNotConnected(_:)``: connect the folder and
    /// Resume again, or Resume with the choice's ``LightroomResumeFolderChoice/continuePolicy`` to import them as offline
    /// (each such photo's report says so). The staged copy is kept either way.
    public func resume(importID: LightroomImportID, folders: LightroomResumeFolderPolicy = .stopWhenNotConnected) async throws -> LightroomResumeOutcome {
        guard active == nil else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "a Lightroom import is already running")
        }
        stagingInFlight += 1
        defer { stagingInFlight -= 1 }
        let store = try await writableStore()
        guard let summary = try await store.lightroomImportSummary(importID: importID), summary.canResume,
              let facts = try await store.lightroomResumeFacts(importID: importID),
              let stagingRoot = await sessions.currentPaths?.stagingURL
        else { throw PhotoError(.invalidInput, safeDiagnostic: "this Lightroom import cannot be resumed") }
        let services = self.services
        let token = CancellationToken()
        let opened = try await worker.run { () throws -> OpenedSource in
            try Self.reopen(summary: summary, facts: facts, stagingRoot: stagingRoot, services: services, token: token)
        }
        do {
            if let name = opened.stagedFolderNameIfNew {
                try await store.setLightroomStagedFolder(importID: importID, folderName: name)
            }
            guard opened.structure.identity == summary.intent.identity else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the staged copy is not the catalog this import started from")
            }
        } catch {
            opened.source.close()
            services.staging.removeStaging(opened.staged)
            throw error
        }
        var roots: [Int64: (SourceRootID, URL)] = [:]
        for binding in facts.bindings {
            if let resolved = try? services.sourceAccess.resolve(SourceBookmark(data: binding.bookmark, readOnly: true)) {
                roots[binding.lrRootID] = (binding.sourceRootID, resolved.url)
            }
        }
        // The roots' decisions from their rows (follow-up round 2, item 3); an import from before kept them in its intent.
        let decisions = facts.decisions.isEmpty ? summary.intent.options.decisions : facts.decisions
        // Follow-up round 2 (item 1): a folder to read originals from that is not connected stops Resume with a choice.
        let unconnected = LightroomImportPlanner.unconnectedFolders(
            decisions: decisions, bindings: facts.bindings, resolved: Set(roots.keys),
            rootNames: Dictionary(opened.structure.roots.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        )
        var offlineByChoice: Set<Int64> = []
        if !unconnected.isEmpty {
            let ids = Set(unconnected.map(\.lrRootID))
            var remaining = 0
            // Only the masters phase reads originals; a later phase has nothing to make offline.
            if summary.phase == .masters {
                let source = opened.source
                let after = summary.lastCommittedIDLocal ?? Int64.min
                do {
                    remaining = try await worker.run { try source.remainingPhotoCount(underRoots: ids, mastersAfter: after) }
                } catch {
                    opened.source.close()
                    throw error
                }
            }
            switch LightroomImportPlanner.resumeFolderStep(unconnected: ids, remaining: remaining, policy: folders) {
            case .proceed(let chosen):
                offlineByChoice = chosen
            case .ask:
                // Nothing was changed: the job stays as it was and the staged copy stays for the next Resume.
                opened.source.close()
                return .foldersNotConnected(LightroomResumeFolderChoice(importID: importID, folders: unconnected, remainingPhotos: remaining))
            }
        }
        // S23c: the catalog's folder again (its bookmark) for the Lightroom previews and Smart Previews.
        var media: MediaContext?
        if summary.intent.options.keepLightroomMedia, let bookmark = facts.sourceFolderBookmark,
           let folder = try? services.sourceAccess.resolve(SourceBookmark(data: bookmark, readOnly: true)).url {
            media = await openMedia(catalogFolder: folder, catalogFileName: summary.intent.catalogFileName, staged: opened.staged,
                                    options: summary.intent.options, token: token)
        }
        let resumed: LightroomImportSummary
        do {
            resumed = try await store.resumeLightroomImport(LightroomImportCommand(
                commandID: CommandID(), importID: importID, jobID: summary.jobID, generation: summary.generation
            ))
        } catch {
            closeMedia(media)
            opened.source.close()
            throw error
        }
        publish(.progress(LightroomImportProgress(
            importID: importID, phase: resumed.phase, window: 0, windows: 0, photosDone: resumed.importedVariants, photosTotal: opened.structure.photoCount
        )))
        launch(summary: resumed, store: store, opened: opened, rootFolders: roots, decisions: decisions, token: token, media: media,
               offlineByChoice: offlineByChoice)
        return .resumed
    }

    /// After a catalog opens: imports left running by a crash become `interrupted`.
    public func reconcileAfterOpen() async -> [LightroomImportSummary] {
        guard let store = await sessions.currentStore?.lightroomImportStore else { return [] }
        if await sessions.currentSummary?.mode.isWritable == true {
            _ = try? await store.markInterruptedLightroomImports(commandID: CommandID())
            await removeAbandonedStaging(store: store)
        }
        return (try? await store.lightroomImports(limit: 20)) ?? []
    }

    /// Imports read to decide which staged copies are still needed; a catalog with more keeps every copy.
    /// 100 is what the store's listing returns at most (`LightroomQueries.imports`): with a larger number here
    /// the listing would be cut at 100 while this bound was never reached, and the copy of an older unfinished
    /// import (not in the listing) would be swept (pre-build review, batch B1-I).
    static let maximumImportsForStagingSweep = 100
    /// A staged copy younger than this is never swept (an import may be staging it).
    static let abandonedStagingGrace: TimeInterval = 15 * 60

    /// Batch B1-I (decided work F): a kill can leave a staged copy of a Lightroom catalog that no
    /// import names: between the staging and the phase-0 commit, or between the finish commit and
    /// the copy's removal. S05's staging sweep does not remove it (a staged copy is `<uuid>/lr/…`,
    /// and that sweep removes only folders of plain files). So after a catalog opens writable, the
    /// staged copies that no unfinished import names are removed. An import that is running,
    /// interrupted or cancelled keeps its copy (Resume reads it; if it is gone Resume stages again
    /// and requires the same SHA-256). When anything about the imports cannot be read, nothing is
    /// removed. Only this app's own files inside the catalog's `staging/` are ever removed.
    private func removeAbandonedStaging(store: any LightroomImportStore) async {
        guard let stagingRoot = await sessions.currentPaths?.stagingURL,
              let imports = try? await store.lightroomImports(limit: Self.maximumImportsForStagingSweep),
              imports.count < Self.maximumImportsForStagingSweep
        else { return }
        var keep = Set<String>()
        for summary in imports where summary.jobState != "completed" {
            let facts: LightroomImportResumeFacts?
            do {
                facts = try await store.lightroomResumeFacts(importID: summary.importID)
            } catch {
                return
            }
            if let name = facts?.stagedFolderName { keep.insert(name) }
        }
        // Checked last, with no suspension before the sweep is queued on the worker a start or resume stages on.
        guard active == nil, stagingInFlight == 0 else { return }
        let staging = services.staging
        let names = keep
        _ = try? await worker.run { staging.removeAbandonedStaging(in: stagingRoot, keeping: names, olderThan: Self.abandonedStagingGrace) }
    }

    /// Before the catalog closes: stop cooperatively; the import becomes `interrupted`.
    public func stopForClose() async {
        if let active {
            active.token.cancel()
            _ = await active.task.value
        }
        if await sessions.currentSummary?.mode.isWritable == true, let store = await sessions.currentStore?.lightroomImportStore {
            _ = try? await store.markInterruptedLightroomImports(commandID: CommandID())
        }
    }

    public func summary(importID: LightroomImportID) async throws -> LightroomImportSummary? {
        try await sessions.currentStore?.lightroomImportStore?.lightroomImportSummary(importID: importID)
    }

    public func recentImports(limit: Int = 20) async throws -> [LightroomImportSummary] {
        try await sessions.currentStore?.lightroomImportStore?.lightroomImports(limit: limit) ?? []
    }

    /// The whole report as CSV (rows read in pages of 500).
    public func reportCSV(importID: LightroomImportID) async throws -> String {
        guard let store = await sessions.currentStore?.lightroomImportStore, let summary = try await store.lightroomImportSummary(importID: importID) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such Lightroom import")
        }
        var rows: [LightroomReportRow] = []
        var after = Int64.min
        while true {
            let page = try await store.lightroomReportRows(importID: importID, afterIDLocal: after, limit: 500)
            guard let last = page.last else { break }
            rows += page.map(\.row)
            after = last.idLocal
        }
        return LightroomImportReportCSV.render(summary: summary, rows: rows)
    }

    // MARK: The runner

    struct OpenedSource: Sendable {
        let staged: LightroomStagedCatalog
        let source: any LightroomCatalogImportSource
        let structure: LightroomCatalogStructure
        /// Set when the copy had to be staged again (resume).
        var stagedFolderNameIfNew: String?
    }

    /// The staged copy of an import: the one it left, if it is still whole, else a new one from
    /// the bookmark of the catalog's folder, which must hash to the import's source SHA-256.
    static func reopen(
        summary: LightroomImportSummary, facts: LightroomImportResumeFacts, stagingRoot: URL, services: Services, token: CancellationToken
    ) throws -> OpenedSource {
        // The name comes from the catalog's own row. It is used as a path component (and the copy under it is
        // opened by SQLite and later removed) only when it is what staging makes: a UUID, never `..` or a path.
        if let name = facts.stagedFolderName, UUID(uuidString: name) != nil {
            let folder = stagingRoot.appending(path: name, directoryHint: .isDirectory).appending(path: "lr", directoryHint: .isDirectory)
            let catalog = folder.appending(path: "catalog.lrcat", directoryHint: .notDirectory)
            let candidate = LightroomStagedCatalog(
                folder: folder, catalogURL: catalog, openMode: summary.intent.openMode, catalogFileName: summary.intent.catalogFileName, sourceFiles: []
            )
            if let files = try? services.staging.currentSourceFiles(catalog: catalog, like: candidate, isCancelled: { token.isCancelled }),
               files.first(where: { $0.role == .catalog })?.sha256 == summary.intent.sourceSHA256 {
                let staged = LightroomStagedCatalog(
                    folder: folder, catalogURL: catalog, openMode: summary.intent.openMode, catalogFileName: summary.intent.catalogFileName, sourceFiles: files
                )
                let source = try services.sources.openForImport(staged)
                do {
                    return OpenedSource(staged: staged, source: source, structure: try source.catalogStructure(), stagedFolderNameIfNew: nil)
                } catch {
                    source.close()
                    throw error
                }
            }
        }
        guard let bookmark = facts.sourceFolderBookmark else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "the staged copy is gone and the Lightroom catalog's folder is not known")
        }
        let resolved = try services.sourceAccess.resolve(SourceBookmark(data: bookmark, readOnly: true))
        let scope = services.sourceAccess.beginScopedAccess(to: resolved.url)
        defer { scope.end() }
        let catalog = resolved.url.appending(path: facts.sourceCatalogFileName, directoryHint: .notDirectory)
        let staged = try services.staging.stage(catalog: catalog, stagingRoot: stagingRoot, isCancelled: { token.isCancelled })
        guard staged.sourceFiles.first(where: { $0.role == .catalog })?.sha256 == summary.intent.sourceSHA256 else {
            services.staging.removeStaging(staged)
            throw PhotoError(.invalidInput, detail: .lightroomSource(.changedWhileCopying),
                             safeDiagnostic: "the Lightroom catalog changed since this import started; start a new import (photos already imported are skipped)")
        }
        do {
            let source = try services.sources.openForImport(staged)
            do {
                return OpenedSource(
                    staged: staged, source: source, structure: try source.catalogStructure(),
                    stagedFolderNameIfNew: staged.folder.deletingLastPathComponent().lastPathComponent
                )
            } catch {
                source.close()
                throw error
            }
        } catch {
            services.staging.removeStaging(staged)
            throw error
        }
    }

    private func launch(
        summary: LightroomImportSummary, store: any LightroomImportStore, opened: OpenedSource, rootFolders: [Int64: (SourceRootID, URL)],
        decisions: [Int64: LightroomRootDecision], token: CancellationToken, media: MediaContext? = nil, offlineByChoice: Set<Int64> = []
    ) {
        let importID = summary.importID
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(summary: summary, store: store, opened: opened, rootFolders: rootFolders, decisions: decisions, token: token, media: media,
                           offlineByChoice: offlineByChoice)
        }
        active = Active(importID: importID, token: token, task: task)
    }

    private func finishActive() {
        active = nil
    }

    private func run(
        summary initial: LightroomImportSummary, store: any LightroomImportStore, opened: OpenedSource, rootFolders: [Int64: (SourceRootID, URL)],
        decisions: [Int64: LightroomRootDecision], token: CancellationToken, media: MediaContext? = nil, offlineByChoice: Set<Int64> = []
    ) async {
        let services = self.services
        var scopes: [any ScopedSourceAccess] = []
        for (_, url) in rootFolders.values { scopes.append(services.sourceAccess.beginScopedAccess(to: url)) }
        var completed = false
        defer {
            for scope in scopes { scope.end() }
            closeMedia(media)
            opened.source.close()
            if completed { services.staging.removeStaging(opened.staged) }
        }
        var summary = initial
        do {
            let context = WindowContext(
                importID: summary.importID, jobID: summary.jobID, identity: summary.intent.identity.value, labels: summary.intent.options.labels,
                options: summary.intent.options, decisions: decisions, rootFolders: rootFolders.mapValues { RootFolder(sourceRootID: $0.0, url: $0.1) },
                media: media, offlineByChoice: offlineByChoice
            )
            let keepHistory = summary.intent.options.historyMode == .full
            let windows = max(1, (opened.structure.photoCount + LightroomImportLimits.windowSize - 1) / LightroomImportLimits.windowSize)
            var window = 0
            for pass in [LightroomPhotoPass.masters, .copies] {
                let phase: LightroomImportPhase = pass == .masters ? .masters : .copies
                if summary.phase == .masters, pass == .copies {
                    summary = try await store.advanceLightroomPhase(command(summary), to: .copies)
                }
                guard summary.phase == phase else { continue }
                var after = summary.lastCommittedIDLocal ?? Int64.min
                while true {
                    if token.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "Lightroom import stopped at a window boundary") }
                    let source = opened.source
                    let budget = Self.pageByteBudget
                    let cursor = after
                    let page = try await worker.run { () throws -> [LightroomPhotoImportRecord] in
                        // S23c: the full-history option reads each step's settings text too.
                        if keepHistory, let mediaSource = source as? any LightroomCatalogMediaSource {
                            return try mediaSource.importPage(pass: pass, after: cursor, limit: LightroomImportLimits.windowSize, byteBudget: budget,
                                                              keepingHistorySettings: true)
                        }
                        return try source.importPage(pass: pass, after: cursor, limit: LightroomImportLimits.windowSize, byteBudget: budget)
                    }
                    guard let last = page.last else { break }
                    let built = try await buildWindow(page: page, pass: pass, context: context, generation: summary.generation, source: source, store: store, token: token)
                    let acknowledgement: LightroomWindowAcknowledgement
                    do {
                        acknowledgement = try await store.commitLightroomWindow(LightroomImportWindow(
                            importID: summary.importID, jobID: summary.jobID, generation: summary.generation, commandID: CommandID(), pass: pass,
                            photos: built.photos, skipped: built.skipped, lastIDLocal: last.id
                        ))
                    } catch {
                        discardMediaStaging(built.photos, media: media)
                        throw error
                    }
                    discardMediaStaging(built.photos, media: media)
                    after = last.id
                    window += 1
                    if acknowledgement.imported > 0 { publish(.committed(importID: summary.importID, photos: acknowledgement.imported)) }
                    let current = try await store.lightroomImportSummary(importID: summary.importID) ?? summary
                    summary = current
                    publish(.progress(LightroomImportProgress(
                        importID: summary.importID, phase: phase, window: window, windows: windows, photosDone: current.importedVariants + current.skippedTotal,
                        photosTotal: opened.structure.photoCount
                    )))
                }
            }
            if summary.phase == .copies {
                summary = try await store.advanceLightroomPhase(command(summary), to: .stacks)
            }
            if summary.phase == .stacks {
                var after = summary.lastCommittedStackID ?? Int64.min
                while true {
                    if token.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "Lightroom import stopped at a window boundary") }
                    let source = opened.source
                    let cursor = after
                    let page = try await worker.run { try source.stackPage(after: cursor, limit: LightroomImportLimits.windowSize) }
                    guard let last = page.last else { break }
                    _ = try await store.commitLightroomStacks(LightroomStackChunk(
                        importID: summary.importID, jobID: summary.jobID, generation: summary.generation, commandID: CommandID(),
                        stacks: page.map { LightroomStackCommit(stackID: StackID(), lrStackID: $0.id, collapsed: $0.collapsed, memberGlobalIDs: $0.memberGlobalIDs) },
                        lastLRStackID: last.id
                    ))
                    after = last.id
                    publish(.progress(LightroomImportProgress(
                        importID: summary.importID, phase: .stacks, window: window, windows: windows, photosDone: summary.importedVariants + summary.skippedTotal,
                        photosTotal: opened.structure.photoCount
                    )))
                }
                summary = try await store.finishLightroomImport(command(summary))
                completed = true
            }
            publish(.finished(summary))
        } catch {
            let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "Lightroom import failed: \(type(of: error))")
            if typed.code == .cancelled {
                // Cancel (or close) stopped the runner at a window boundary; the cancel command
                // (which publishes the cancelled summary) or the close records the state.
            } else {
                // The runner is gone, so the job must not stay `running` (pre-build review, batch B1-I): Resume and
                // Discard are offered for an interrupted import only, and the next open would mark it anyway.
                // Committed windows stay; Resume retries from the last one.
                _ = try? await store.markInterruptedLightroomImports(commandID: CommandID())
                publish(.failed(importID: summary.importID, error: typed))
            }
        }
        finishActive()
    }

    private func command(_ summary: LightroomImportSummary) -> LightroomImportCommand {
        LightroomImportCommand(commandID: CommandID(), importID: summary.importID, jobID: summary.jobID, generation: summary.generation)
    }

    // MARK: Building a window

    struct RootFolder: Sendable {
        let sourceRootID: SourceRootID
        let url: URL
    }

    struct WindowContext: Sendable {
        let importID: LightroomImportID
        let jobID: JobID
        let identity: String
        let labels: [String: ColorLabel]
        /// The options as recorded (without the root plan; follow-up round 2, item 3).
        let options: LightroomImportOptions
        /// Every root's decision (`lightroom_roots`); a root without one imports offline.
        let decisions: [Int64: LightroomRootDecision]
        let rootFolders: [Int64: RootFolder]
        /// S23c: where Lightroom's previews and Smart Previews are read from (nil: none kept).
        let media: MediaContext?
        /// Follow-up round 2 (item 1): roots whose folder was not connected at Resume and whose remaining photos the user
        /// chose to import as offline (empty at Start).
        let offlineByChoice: Set<Int64>
    }

    struct BuiltWindow: Sendable {
        let photos: [LightroomPhotoCommit]
        let skipped: [LightroomSkippedPhoto]
    }

    private func buildWindow(
        page: [LightroomPhotoImportRecord], pass: LightroomPhotoPass, context: WindowContext, generation: Int64,
        source: any LightroomCatalogImportSource, store: any LightroomImportStore, token: CancellationToken
    ) async throws -> BuiltWindow {
        let services = self.services
        var lookups = page.compactMap(\.globalID) + page.compactMap(\.masterGlobalID)
        lookups = Array(Set(lookups))
        let mapped = try await store.mappedVariants(identity: context.identity, globalIDs: lookups)
        let ranks = try await worker.run { try source.membershipRanks(images: page.map(\.id)) }
        // S23c: the page's media facts (file id_global, Smart Preview record) and Lightroom previews.
        let pageIDs = page.map(\.id)
        let mediaFacts: [Int64: LightroomImageMediaFacts] = context.media == nil ? [:] : ((try? await worker.run {
            try (source as? any LightroomCatalogMediaSource)?.lightroomMediaFacts(images: pageIDs) ?? [:]
        }) ?? [:])
        let previewEntries: [Int64: LightroomPreviewEntryRecord] = context.media?.previews == nil ? [:] : ((try? await worker.run {
            try context.media?.previews?.entries(imageIDs: pageIDs) ?? [:]
        }) ?? [:])
        var photos: [LightroomPhotoCommit] = []
        var skipped: [LightroomSkippedPhoto] = []
        var seenGlobals = Set<String>()
        var plannedOriginals: [SHA256Digest: (AssetID, String, LightroomAssetFrame?)] = [:]
        for record in page {
            if token.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "Lightroom import stopped") }
            // An identity the map and skip rows can hold exactly (1 … 64 scalars); anything else is no identity.
            let usableGlobal = record.globalID.flatMap { LightroomStoredText.fits($0, maximumScalars: 64) ? $0 : nil }
            func skip(_ reason: LightroomSkipReason) { skipped.append(LightroomSkippedPhoto(lrIDLocal: record.id, lrGlobalID: usableGlobal, reason: reason)) }
            guard let global = usableGlobal else { skip(.missingGlobalID); continue }
            guard seenGlobals.insert(global).inserted else { skip(.duplicateGlobalID); continue }
            if mapped[global] != nil { skip(.alreadyImported); continue }

            var report = LightroomPhotoReport(outcome: .fully)
            let variantID = VariantID()
            let placement: LightroomVariantPlacement
            let assetID: AssetID
            var kind = SourceMediaKind.raw
            var cameraModel: String?
            // ADR-129 item 6 (S23 virtual-copy frame): the size and orientation of the asset a virtual copy or a variant
            // is placed on, as that asset was placed (its master's frame); a new asset's comes from its placement. It
            // gives the photo's frame below (`geometrySource`).
            var placedOn: LightroomAssetFrame?
            // The online RAW this window read (file, content hash, metadata): what the decoder resolver needs.
            var pinSource: (url: URL, hash: SHA256Digest, metadata: SourceImageMetadata)?
            // The master a virtual copy is placed on, and its imported state (the copies pass only).
            var copyMaster: LightroomMappedVariant?
            var copyMasterFacts: LightroomMasterLensFacts?
            var copyMasterRecipe: DevelopRecipe?
            // ADR-147 item 1: a variant of the catalogued asset this photo is placed on (its original resolves the decoder).
            var cataloguedVariant: VariantID?
            if pass == .copies {
                guard let masterGlobal = record.masterGlobalID, let master = mapped[masterGlobal] else { skip(.masterNotImported); continue }
                assetID = master.assetID
                copyMaster = master
                // ADR-129 item 6: the copy shares its master's file, so Lightroom keeps its crop and Transform in the same
                // sensor frame: it takes them through the frame its master's asset was placed with, as its master did.
                placedOn = try? await store.lightroomAssetFrame(assetID: master.assetID)
                placement = .virtualCopy(masterGlobalID: masterGlobal, preferredLabel: record.copyName ?? "")
                // Follow-up round 2 (item 3): the copy renders like its master, so the master's recipe (its provider kind)
                // decides RAW or rendered, never Lightroom's `fileFormat`. Read once; the lens rule below reuses it. A
                // master whose imported state cannot be read: Lightroom's file format decides, and the report says so.
                copyMasterFacts = try? await store.lightroomMasterLensFacts(variantID: master.variantID)
                copyMasterRecipe = copyMasterFacts.flatMap { facts in
                    try? services.recipeCodec?.decode(facts.baselineRecipe, ownerAssetID: master.assetID, context: .read)
                }
                let decided = LightroomImportPlanner.copyKind(masterRecipe: copyMasterRecipe, fileFormat: record.fileFormat)
                kind = decided.kind
                if let note = decided.note { report.note(note) }
                // Item 1: a copy of a master imported as offline by the Resume choice says so too (first, as its master's).
                if let line = LightroomImportPlanner.copyNotConnectedLine(masterReport: copyMasterFacts?.report) {
                    report.notes = LightroomPhotoReport.bounded([line] + report.notes)
                }
            } else {
                guard let file = record.file else { skip(.noFileRecord); continue }
                guard let type = LightroomFieldMapping.fileType(record.fileFormat) else { skip(.notAPhoto); continue }
                let decision = context.decisions[file.rootID] ?? .importOffline
                if decision == .skip { skip(.rootSkipped); continue }
                // Follow-up round 2 (item 4): a path is stored exactly or not at all. A relative path over 4,096 or a
                // file name over 1,024 scalars is not imported (pathTooLong), never recorded cut.
                guard LightroomOriginalPath.isStorable(file) else { skip(.pathTooLong); continue }
                kind = type.kind
                let orientation = LightroomFieldMapping.orientation(record.orientation)
                if let orientation, !orientation.verified { report.note("the Lightroom orientation mapping for this photo is unverified") }
                if orientation == nil { report.note("the Lightroom orientation is unknown; the file's (or none) is used") }
                let capture = LightroomCaptureTime.milliseconds(record.captureTime)
                // Online when its root is bound and the file is there; otherwise offline.
                var online: (LightroomOnlineOriginal, SourceImageMetadata?)?
                if decision == .useFolder, let root = context.rootFolders[file.rootID], ImportPaths.isSafeRelativePath(file.relativePath) {
                    let url = root.url.appending(path: file.relativePath, directoryHint: .notDirectory)
                    online = try? await worker.run { () throws -> (LightroomOnlineOriginal, SourceImageMetadata?) in
                        let facts = try services.fileAccess.readFacts(of: url, hashContent: true, isCancelled: { token.isCancelled })
                        guard let hash = facts.contentHash else { throw PhotoError(.integrityFailure, safeDiagnostic: "no content hash") }
                        var metadata: SourceImageMetadata?
                        if case .photo(let read) = services.metadataReader.readMetadata(at: url) { metadata = read }
                        return (LightroomOnlineOriginal(
                            rootID: root.sourceRootID, relativePath: file.relativePath, byteLength: facts.byteLength,
                            modificationNanoseconds: facts.modificationNanoseconds, volumeUUID: facts.volumeUUID, locationKey: facts.locationKey, sourceHash: hash
                        ), metadata)
                    }
                    if online == nil { report.note("the original was not found in its folder; imported as offline") }
                }
                // ADR-115 area review GJ M-1: a path that is not a safe relative path is never looked up; never silently offline.
                if let line = LightroomImportPlanner.unsafePathLine(
                    decision: decision, connected: context.rootFolders[file.rootID] != nil, relativePath: file.relativePath
                ) {
                    report.note(line)
                }
                // Follow-up round 2 (item 1): a folder to use that is not connected (Resume): never silent. First among the
                // notes, so the stored form's bound never leaves it out before other notes (a copy reads it).
                if let line = LightroomImportPlanner.notConnectedLine(
                    rootID: file.rootID, decision: decision, connected: context.rootFolders[file.rootID] != nil, offlineByChoice: context.offlineByChoice
                ) {
                    report.notes = LightroomPhotoReport.bounded([line] + report.notes)
                }
                if let (original, metadata) = online {
                    cameraModel = metadata?.model
                    if let metadata, let root = context.rootFolders[file.rootID] {
                        pinSource = (root.url.appending(path: file.relativePath, directoryHint: .notDirectory), original.sourceHash, metadata)
                    }
                    if let existing = try await store.existingAsset(locationKey: original.locationKey, sourceHash: original.sourceHash) {
                        assetID = existing.assetID
                        cataloguedVariant = try? await store.lightroomAssetVariant(assetID: existing.assetID)
                        placedOn = try? await store.lightroomAssetFrame(assetID: existing.assetID)
                        report.variantOf = existing.fileName
                        placement = .existingAsset(assetID: existing.assetID, preferredLabel: "Lightroom", fileName: existing.fileName)
                        if let metadata { kind = metadata.mediaKind }
                    } else if let earlier = plannedOriginals[original.sourceHash] ?? plannedOriginals[original.locationKey] {
                        assetID = earlier.0
                        report.variantOf = earlier.1
                        placedOn = earlier.2
                        placement = .existingAsset(assetID: earlier.0, preferredLabel: "Lightroom", fileName: earlier.1)
                        if let metadata { kind = metadata.mediaKind }
                    } else {
                        let newAsset = AssetID()
                        assetID = newAsset
                        let width = metadata?.width ?? record.width ?? 0
                        let height = metadata?.height ?? record.height ?? 0
                        guard width > 0, height > 0 else { skip(.dimensionsUnknown); continue }
                        if let metadata { kind = metadata.mediaKind }
                        let metadataJSON = try metadata.map { try AssetMetadataEncoding.encode($0, originalFileName: file.fileName) }
                            ?? LightroomImportPlanner.offlineMetadataJSON(width: width, height: height, typeIdentifier: type.typeIdentifier, fileName: file.fileName)
                        let placedOrientation = orientation?.value ?? metadata?.orientation ?? 1
                        placement = .newAsset(
                            assetID: newAsset, original: .online(original), width: width, height: height,
                            orientation: placedOrientation, captureTime: capture ?? metadata?.captureTime, metadataJSON: metadataJSON
                        )
                        let frame = LightroomAssetFrame(width: width, height: height, orientation: placedOrientation)
                        plannedOriginals[original.sourceHash] = (newAsset, file.fileName, frame)
                        plannedOriginals[original.locationKey] = (newAsset, file.fileName, frame)
                    }
                } else {
                    guard let width = record.width, let height = record.height else { skip(.dimensionsUnknown); continue }
                    let newAsset = AssetID()
                    assetID = newAsset
                    report.offline = true
                    placement = .newAsset(
                        assetID: newAsset, original: .offline(lrRootID: file.rootID, relativePath: file.relativePath, fileName: file.fileName, md5: file.md5),
                        width: width, height: height, orientation: orientation?.value ?? 1, captureTime: capture,
                        metadataJSON: try LightroomImportPlanner.offlineMetadataJSON(width: width, height: height, typeIdentifier: type.typeIdentifier, fileName: file.fileName)
                    )
                }
            }

            // Batch B1-I, ADR-129 item 6: the photo's declared size in its displayed orientation and the orientation that
            // shows Lightroom's unrotated sensor frame as S (crs-map/7 H5): a crop and the Transform are taken from that
            // frame, and a Constrain crop is refitted to the imported Transform with it. One rule for every placement
            // (LightroomImportPlanner.geometrySource(for:placedOn:)): a virtual copy or a variant gets the frame of the asset
            // it is placed on, so its crop is turned exactly as its master's. Unknown (that asset could not be read): its
            // numbers are kept as Lightroom wrote them, and the report says so.
            let geometrySource = LightroomImportPlanner.geometrySource(for: placement, placedOn: placedOn)
            if geometrySource == nil, LightroomAssetFrame(newAsset: placement) == nil {
                report.note(LightroomImportPlanner.placedFrameUnknownNote)
            }

            // Develop settings → baseline recipe (outside the transaction; blocking parse on the worker).
            // Batch B1-I (decided work A): the one state-document path of presets and sidecars, for this
            // destination: its camera, RAW or rendered file, and the decoder that will render it.
            // Luminance noise reduction follows the rule of a manual edit (orchestrator decision 10, as the
            // sidecar step): first adapted with the decoder unknown, which lists it and never writes it; when
            // the settings state it and the RAW is online, the photo's own decoder is resolved and the
            // settings are adapted again: applied with decoder 8, and then the baseline is pinned to it;
            // otherwise reported with the reason. An offline original, a virtual copy and a rendered file
            // resolve nothing.
            let adapter = services.adapter
            let develop = record.develop
            let unknownDecoder = PresetDestination(cameraModel: cameraModel, isRenderedFile: kind != .raw, renderingDecoder: nil)
            var adaptation: LightroomDevelopAdaptation? = try await worker.run {
                guard case .bytes(let lua) = develop else { return nil }
                return adapter.adaptDevelopSettings(lua, destination: unknownDecoder)
            }
            // ADR-144 F1 (D4-2): imported Lightroom settings are an edit revision, so a camera RAW's decoder is resolved
            // exactly as for a first edit, whenever the photo brings settings (its own or a snapshot's): an online
            // original's own inspection (the import's resolver, the same instance and cache as a develop batch); a
            // virtual copy renders from its master's decode, so it takes the master's pin (ADR-115 G-J SF-3), else the
            // resolver's pin for the master's catalogued original. An offline original resolves nothing (its revisions
            // record `baselinePinUnresolved`). Decision 10's Luminance is then adapted again for the known decoder.
            var pin: DecoderPin?
            var knownDecoder: PresetDestination?
            let bringsSettings: Bool = {
                if case .bytes = develop { return true }
                return record.snapshots.contains { if case .bytes = $0.settings { return true } else { return false } }
            }()
            let pins = configuredPins
            let source = pinSource
            let masterVariant = copyMaster?.variantID ?? cataloguedVariant
            pin = await LightroomImportPlanner.importDecoderPin(
                kind: kind, bringsSettings: bringsSettings, isCopy: copyMaster != nil, masterRecipe: copyMasterRecipe,
                onCataloguedAsset: cataloguedVariant != nil,
                masterDecision: {
                    guard let masterVariant, let resolver = pins as? any DecoderPinResolving else { return nil }
                    return await resolver.pinDecision(for: masterVariant)
                },
                filePin: {
                    guard let pins, let source else { return nil }
                    return await pins.decoderPin(forFile: source.url, sourceHash: source.hash, metadata: source.metadata)
                }
            )
            if let resolved = pin, case .bytes(let lua) = develop, let first = adaptation,
               first.report.deferred.contains(where: { $0.hasPrefix(LightroomImportPlanner.luminanceFieldName) }) {
                let known = PresetDestination(cameraModel: cameraModel, isRenderedFile: false, renderingDecoder: resolved.decoderVersion)
                let again: LightroomDevelopAdaptation = try await worker.run { adapter.adaptDevelopSettings(lua, destination: known) }
                adaptation = again
                knownDecoder = known
            }
            let destination = knownDecoder ?? unknownDecoder
            let baselinePin = pin
            // ADR-101: the built-in lens correction this Lightroom edit records — the current policy on the online
            // file's own facts (with Lightroom's lens profile name); a virtual copy takes its master's. An offline
            // original has no file to read: nothing is recorded (its decoder default renders) until it is updated.
            let builtIn: BuiltInLensCorrection?
            if kind != .raw {
                builtIn = nil
            } else if copyMaster != nil {
                builtIn = copyMasterRecipe?.providerConfig.builtInLensCorrection
            } else if let metadata = pinSource?.metadata {
                builtIn = ImportCoordinator.builtInLensCorrection(for: metadata, lightroomLensProfileName: adaptation?.lightroomLensProfileName)
            } else {
                builtIn = nil
            }
            // Orchestrator decision 1: Lightroom's lens switch is on, so the photo's own matched profile is part of
            // its imported state (not of the import-defaults step, which never runs on Lightroom state).
            var lensPart: (assignment: LensAssignment?, note: String, deferred: Bool)?
            if let adapted = adaptation, case .integer(1)? = adapted.delta.settings[PresetFieldTable.lensEnablePath] {
                if copyMaster != nil {
                    // A virtual copy reuses its master's match (the same file); no file is read in its window. A master
                    // whose imported state could not be read is not taken for one without a match (item 3).
                    if copyMasterRecipe == nil {
                        lensPart = (nil, LightroomImportPlanner.LensProfile.masterUnreadable, false)
                    } else {
                        lensPart = kind == .raw
                            ? LightroomImportPlanner.copyLensPart(masterRecipe: copyMasterRecipe, masterReport: copyMasterFacts?.report)
                            : (nil, LightroomImportPlanner.LensProfile.renderedFile, false)
                    }
                } else {
                    lensPart = await lensProfilePart(kind: kind, source: pinSource, orientation: pinSource?.metadata.orientation ?? 1, builtIn: builtIn)
                }
            }
            let baselineLens = lensPart?.assignment
            var delta = PresetRecipeDelta.empty
            switch develop {
            case .absent:
                report = merge(report, into: LightroomImportPlanner.noSettingsReport)
            case .unreadable(let failure):
                report.outcome = .editsBlocked
                report.note("the develop settings could not be read (\(failure)); organization is imported, the baseline is neutral")
            case .bytes:
                if let adaptation {
                    report = merge(report, into: adaptation.report)
                    delta = adaptation.delta
                }
                // What waits for the original (the record a relink reads, with the retained settings; decision 2).
                if let lensPart {
                    report.note(lensPart.note)
                    if lensPart.deferred {
                        // First, so neither the 64-entry cap nor the stored form's bound ever leaves it out (a relink reads it).
                        report.deferred = LightroomPhotoReport.bounded([LightroomImportPlanner.LensProfile.deferredEntry] + report.deferred)
                    }
                    if lensPart.assignment == nil, report.outcome == .fully || report.outcome == .fullyWithSubstitutions { report.outcome = .partial }
                }
                if report.offline, kind == .raw, report.deferred.contains(where: { $0.hasPrefix(LightroomImportPlanner.luminanceFieldName) }) {
                    report.note(LightroomImportPlanner.LensProfile.luminanceWhenOnline)
                }
            }
            // ADR-115 area review G-J SF-1 (ADR-101 items 1 and 5): an offline RAW has no file to resolve its built-in lens
            // correction from, so none is recorded yet; that decision waits for the original like the profile match and
            // Luminance (``LightroomPhotoReport/waitsForOriginal``, the relink sheet's count), never silently left to the
            // decoder's default. A virtual copy of such a master waits with it. Whatever the develop settings say.
            if LightroomImportPlanner.builtInLensWaits(
                kind: kind, builtIn: builtIn, offline: report.offline, isCopy: copyMaster != nil, masterReport: copyMasterFacts?.report
            ) {
                report.deferred = LightroomPhotoReport.bounded([LightroomPhotoReport.builtInLensWaitingEntry] + report.deferred)
                report.note(LightroomImportPlanner.LensProfile.builtInWhenOnline)
            }
            let codec = services.recipeCodec
            let recipeBytes: Data
            var baselineBuilt: LightroomImportPlanner.BaselineBuild?
            switch LightroomImportPlanner.baselineBuild(
                assetID: assetID, variantID: variantID, kind: kind, delta: delta, source: geometrySource, codec: codec, pin: baselinePin,
                lens: baselineLens, builtInLensCorrection: builtIn
            ) {
            case .success(let built):
                recipeBytes = built.bytes
                baselineBuilt = built
            case .failure:
                // One photo's settings must never stop the import: the neutral baseline, said in its report.
                report = LightroomImportPlanner.refusedByRecipeGate(report)
                recipeBytes = try LightroomImportPlanner.baselineBytes(
                    assetID: assetID, variantID: variantID, kind: kind, delta: .empty, source: nil, codec: codec, builtInLensCorrection: builtIn
                ).get()
            }

            // Metadata, organization, history, snapshots, retained bytes.
            let packetBytes = record.metadataPacket.bytes
            let packet = try await worker.run { packetBytes.map { adapter.readMetadataPacket($0) } ?? LightroomMetadataPacketFields.none }
            let (pick, rating, label) = LightroomImportPlanner.metadata(of: record, labels: context.labels, report: &report)
            let fields = LightroomImportPlanner.fields(of: record, packet: packet, report: &report)
            let history = LightroomImportPlanner.history(of: record, report: &report)
            var retained: [LightroomRetainedBytes] = []
            if case .bytes(let lua) = develop {
                retained.append(try retain(lua, owner: variantID.uuid, role: .developSettings))
            }
            if let packetBytes {
                retained.append(try retain(packetBytes, owner: variantID.uuid, role: .metadataPacket))
            }
            var snapshots: [LightroomSnapshotCommit] = []
            for (index, snapshot) in record.snapshots.enumerated() {
                guard case .bytes(let lua) = snapshot.settings else {
                    report.note("a Lightroom snapshot could not be read and was not imported")
                    continue
                }
                let snapshotAdaptation = try await worker.run { adapter.adaptDevelopSettings(lua, destination: destination) }
                guard snapshotAdaptation.report.outcome != .editsBlocked else {
                    report.note("a Lightroom snapshot could not be read and was not imported")
                    continue
                }
                // Follow-up round 2 (item 2): what the snapshot leaves unapplied (masks, spots, Luminance with the decoder
                // unknown, other deferred fields), in fixed lines like the photo's own; added once the snapshot is imported.
                let snapshotLines = LightroomImportPlanner.snapshotLines(snapshotAdaptation.report, photoOffline: report.offline)
                // The snapshot's state through the same builder and gate as the baseline (its variant's grain seed). ADR-144
                // F1: pinned like the baseline when it holds settings, and always when the baseline is pinned (a child keeps
                // its parent's pin, V146).
                guard case .success(let snapshotBuilt) = LightroomImportPlanner.baselineBuild(
                    assetID: assetID, variantID: variantID, kind: kind, delta: snapshotAdaptation.delta, source: geometrySource, codec: codec,
                    pin: baselinePin, lens: baselineLens, builtInLensCorrection: builtIn, keepPin: baselineBuilt?.pin != nil
                ) else {
                    report.note("a Lightroom snapshot's settings could not be written by this build and was not imported")
                    continue
                }
                let snapshotID = SnapshotID()
                let rawName = (snapshot.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let name = SnapshotNames.normalized(rawName) ?? "Lightroom snapshot \(index + 1)"
                if snapshot.locked { report.note("a locked Lightroom snapshot was imported as an ordinary snapshot") }
                for line in snapshotLines { report.note(line) }
                let snapshotRecipe = snapshotBuilt.bytes
                var snapshotCommit = LightroomSnapshotCommit(
                    commandID: CommandID(), snapshotID: snapshotID, revisionID: RevisionID(), name: name, recipe: snapshotRecipe,
                    recipeHash: services.digester.sha256(of: snapshotRecipe), lrSnapshotID: snapshot.id
                )
                snapshotCommit.pin = snapshotBuilt.pin.map { ImportBaselinePin(providerID: $0.providerID, decoderVersion: $0.decoderVersion) }
                snapshotCommit.pinUnresolved = snapshotBuilt.needsPin && snapshotBuilt.pin == nil
                snapshots.append(snapshotCommit)
                retained.append(try retain(lua, owner: snapshotID.uuid, role: .snapshotSettings))
            }
            // S23c: the full history's settings texts, and the media kept for an offline original.
            let photoCommand = CommandID()
            let historySettings = context.options.historyMode == .full ? LightroomImportPlanner.historySettings(of: record) : []
            var media: [LightroomMediaCommit] = []
            if let mediaContext = context.media {
                let offline: Bool
                switch placement {
                case .newAsset(_, let original, _, _, _, _, _):
                    if case .offline = original { offline = true } else { offline = false }
                case .virtualCopy:
                    offline = (try? await sessions.currentStore?.lightroomRelinkStore?.lightroomOfflineOriginal(asset: assetID)) != nil
                case .existingAsset:
                    offline = false
                }
                if offline {
                    media = await keptMedia(
                        record: record, isMaster: pass == .masters, facts: mediaFacts[record.id], preview: previewEntries[record.id], context: mediaContext,
                        commandID: photoCommand, report: &report, token: token
                    )
                }
            }
            var photo = LightroomPhotoCommit(
                commandID: photoCommand, lrIDLocal: record.id, lrGlobalID: global, placement: placement, variantID: variantID, revisionID: RevisionID(),
                historyEventID: HistoryEventID(), recipe: recipeBytes, recipeHash: services.digester.sha256(of: recipeBytes), pick: pick, rating: rating,
                colorLabel: label, fields: fields, lrKeywordIDs: record.keywordIDs, memberships: LightroomImportPlanner.memberships(of: record, ranks: ranks[record.id] ?? [:]),
                history: history, snapshots: snapshots, retained: retained, outcome: report.outcome,
                // The stored form, bounded before the transaction (follow-up round 2, item 2: whole entries, then "+N more").
                reportJSON: try report.storageBounded().json,
                historySettings: historySettings, media: media
            )
            // ADR-144 F1: the pin facts in the commands' intents and the OS RAW identity in the photo's result.
            photo.baselinePin = baselineBuilt?.pin.map { ImportBaselinePin(providerID: $0.providerID, decoderVersion: $0.decoderVersion) }
            photo.baselinePinUnresolved = baselineBuilt.map { $0.needsPin && $0.pin == nil } ?? false
            if photo.baselinePin != nil || snapshots.contains(where: { $0.pin != nil }) { photo.osRawIdentity = services.osRawIdentity() }
            photos.append(photo)
        }
        return BuiltWindow(photos: photos, skipped: skipped)
    }

    /// The adapter's report with the notes and flags gathered before it (offline, orientation, variant of).
    private func merge(_ early: LightroomPhotoReport, into adapted: LightroomPhotoReport) -> LightroomPhotoReport {
        var merged = adapted
        merged.offline = early.offline || adapted.offline
        merged.variantOf = early.variantOf ?? adapted.variantOf
        merged.notes = LightroomPhotoReport.bounded(early.notes + adapted.notes)
        return merged
    }

    private func retain(_ bytes: [UInt8], owner: UUID, role: LightroomRetainedBytes.Role) throws -> LightroomRetainedBytes {
        let decoded = Data(bytes)
        return LightroomRetainedBytes(
            ownerID: owner, role: role, framed: try services.adapter.frame(bytes), decodedSHA256: services.digester.sha256(of: decoded),
            decodedLength: bytes.count
        )
    }
}
