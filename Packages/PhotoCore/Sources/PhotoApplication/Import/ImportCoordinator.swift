import Foundation
import os
import PhotoContracts
import PhotoDomain
import Synchronization

/// What the import sheet asks for.
public struct ImportRequest: Sendable, Hashable {
    public let mode: ImportMode
    public let source: URL
    /// Required for Copy; ignored for Add.
    public let destination: URL?
    public let duplicatePolicy: DuplicatePolicy
    /// S19d (Copy only): the folder layout and its folder name (`singleFolder`).
    public let copyLayout: CopyLayout
    public let layoutFolder: String?
    /// S19d (Copy only): the rename template, its Custom Text and start number.
    public let rename: ImportRenameSpec?
    /// S19d (Copy only): the folder that receives the second copy ("Imported on YYYY-MM-DD" inside it).
    public let secondCopyFolder: URL?
    /// S19d (Copy only): copy non-photo files alongside, verified, not catalogued (default on, U19-2).
    public let copyOtherFiles: Bool
    /// S19d: a metadata template and/or keywords applied at import.
    public let metadata: ImportMetadataSpec?
    /// S19d / S22c A17: a Fully supported preset's application, applied at import.
    public let preset: ImportPresetChoice?
    /// S19d: eject the source volume when the job completes.
    public let ejectWhenDone: Bool

    public init(
        mode: ImportMode, source: URL, destination: URL?, duplicatePolicy: DuplicatePolicy = .skipSuspectedDuplicates,
        copyLayout: CopyLayout = .byCaptureDate, layoutFolder: String? = nil, rename: ImportRenameSpec? = nil, secondCopyFolder: URL? = nil,
        copyOtherFiles: Bool = false, metadata: ImportMetadataSpec? = nil, preset: ImportPresetChoice? = nil, ejectWhenDone: Bool = false
    ) {
        self.mode = mode
        self.source = source
        self.destination = destination
        self.duplicatePolicy = duplicatePolicy
        self.copyLayout = copyLayout
        self.layoutFolder = layoutFolder
        self.rename = rename
        self.secondCopyFolder = secondCopyFolder
        self.copyOtherFiles = copyOtherFiles
        self.metadata = metadata
        self.preset = preset
        self.ejectWhenDone = ejectWhenDone
    }

    /// Copy layout (ADR-037 Q-5 by default); nil for Add.
    public var layout: CopyLayout? { mode == .copy ? copyLayout : nil }

    /// True when the request uses anything beyond S03's Add/Copy.
    public var hasOptions: Bool {
        (mode == .copy && (copyLayout != .byCaptureDate || rename != nil || secondCopyFolder != nil || copyOtherFiles))
            || metadata != nil || preset != nil || ejectWhenDone
    }
}

/// The develop preset chosen in the import sheet: S22's apply decision for a Fully supported
/// preset (``PresetApplyCoordinator/decide(preset:report:base:)`` returned `.apply`).
public struct ImportPresetChoice: Sendable, Hashable {
    public let application: PresetApplication

    public init(application: PresetApplication) throws(PhotoError) {
        guard application.mode == .full else {
            throw PhotoError(.invalidInput, safeDiagnostic: "only a Fully supported preset can be applied at import")
        }
        self.application = application
    }
}

/// Progress published to the UI. Counts are always re-derived from the catalog.
public enum ImportEvent: Sendable {
    case progress(ImportJobSummary)
    /// New assets were committed: the grid re-queries its ID list (debounced).
    case assetsCommitted(jobID: JobID, count: Int)
    /// The job reached a terminal or interrupted state.
    case finished(ImportJobSummary)
    case failed(jobID: JobID, error: PhotoError)
}

/// A cooperative cancellation signal readable from blocking worker code.
public final class CancellationToken: Sendable {
    private let flag = Atomic<Bool>(false)
    public init() {}
    public func cancel() { flag.store(true, ordering: .relaxed) }
    public var isCancelled: Bool { flag.load(ordering: .relaxed) }
}

/// Runs import jobs (S03 brief section 2): discovery persisted in chunks of ≤32, then
/// processing in keyset windows of ≤32 pending items on **one** bounded I/O worker; per
/// item: read-only facts → already-imported → metadata (ImageIO) → hash → duplicate policy
/// → Copy reservation/transfer → registration, committed in chunks of ≤32 items or
/// ≤250 ms. Cancel is a generation-bumping command; a crash leaves the job to be marked
/// `interrupted` at the next open (no automatic I/O at launch, C-8).
///
/// S19d (schema 11) adds, all frozen in the job's intent (`ImportJobIntent` v2):
/// - **Pairing**: JPEG/HEIF/XMP/THM companion candidates are processed after every RAW
///   (phase 1); a candidate with exactly one RAW of its folder and stem attaches to that RAW's
///   asset as a sidecar (``ImportPairing``); two RAWs are never guessed.
/// - **Rename and layouts** (Copy): S21d's template engine, version 1; every destination name is
///   reserved before any byte is written (WF-18).
/// - **Other files** (Copy): copied alongside, verified, never catalogued (WF-19).
/// - **Second copy** (Copy): every file the job writes is also written below
///   `<folder>/Imported on YYYY-MM-DD/`, independently re-read, never an asset location.
/// - **Apply during import**: a Fully supported develop preset and a metadata template/keywords,
///   each one normal history step after the baseline, committed with the registration.
/// - **Synchronize Folder** (WF-20): an Add job in an existing root, restricted to the files of
///   one folder the catalog does not name yet; exports of this catalog are never offered (D8).
///
/// It never touches SQL or concrete services: the catalog goes through ``ImportStore``, files
/// through ``ImportFileAccess``, metadata through ``SourceMetadataReader``.
public actor ImportCoordinator {
    public struct Services: Sendable {
        public let fileAccess: any ImportFileAccess
        public let metadataReader: any SourceMetadataReader
        public let digester: any ContentDigester
        public let sourceAccess: any SourceAccess
        /// S19d: parses a frozen rename template (S21d's strict parser, through the preset codec).
        public let templateCodec: (any ExportPresetCodec)?
        /// S19d: decodes and re-encodes the baseline for the preset step (the write-time gate).
        public let recipeCodec: (any RecipeCodec)?
        /// S19d: the decoder pin of a RAW for the preset step (every edit revision pins it).
        public let pins: (any ImportDecoderPinning)?
        /// S19d: re-derives a frozen preset's application when a job resumes.
        public let presets: (any ImportPresetResolving)?
        /// S19d: pause-only fault barriers I1/I2 (UI-test launches only).
        public let barriers: (any FaultBarrierHook)?
        /// `sysctl kern.osversion` for the preset step's provenance.
        public let osRawIdentity: @Sendable () -> String?
        /// The local calendar: the second copy's "Imported on" date and the date folder of a
        /// non-photo file (its modification time).
        public let calendar: Calendar
        public let now: @Sendable () -> Date
        /// Batch B1-H: the parts of the import-defaults step the user's settings ask for when an
        /// import completes (nil: none). They are recorded with the job's completion, in one
        /// transaction, as the durable fact that the step is pending.
        public let importDefaults: @Sendable () -> ImportDefaultsParts?

        public init(
            fileAccess: any ImportFileAccess, metadataReader: any SourceMetadataReader, digester: any ContentDigester,
            sourceAccess: any SourceAccess, templateCodec: (any ExportPresetCodec)? = nil, recipeCodec: (any RecipeCodec)? = nil,
            pins: (any ImportDecoderPinning)? = nil, presets: (any ImportPresetResolving)? = nil, barriers: (any FaultBarrierHook)? = nil,
            osRawIdentity: @escaping @Sendable () -> String? = { nil }, calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() },
            importDefaults: @escaping @Sendable () -> ImportDefaultsParts? = { nil }
        ) {
            self.fileAccess = fileAccess
            self.metadataReader = metadataReader
            self.digester = digester
            self.sourceAccess = sourceAccess
            self.templateCodec = templateCodec
            self.recipeCodec = recipeCodec
            self.pins = pins
            self.presets = presets
            self.barriers = barriers
            self.osRawIdentity = osRawIdentity
            self.calendar = calendar
            self.now = now
            self.importDefaults = importDefaults
        }
    }

    /// Commit a chunk after this many results or this much time (brief 2.1: starting
    /// values to measure).
    public static let commitItemLimit = ImportLimits.windowSize
    public static let commitInterval: Duration = .milliseconds(250)
    /// How long cancel/close waits for the worker to stop before committing the cancel.
    public static let stopTimeout: Duration = .seconds(10)

    struct ActiveJob {
        let jobID: JobID
        let token: CancellationToken
        let task: Task<Void, Never>
    }

    let sessions: CatalogSessionController
    let resolver: SourceRootResolver
    let services: Services
    /// S07 (C-11): the one shared lane F, class `io.import` (never the heavy lease, C7-2).
    let worker: FileLaneClient
    /// S07: critical pressure pauses import between items; job progress for the metrics.
    let scheduler: WorkScheduler?
    let signposter = OSSignposter(subsystem: "app.truongroom.TruongRoom", category: "import")
    var active: ActiveJob?
    var continuations: [UUID: AsyncStream<ImportEvent>.Continuation] = [:]
    /// S19d: preset applications chosen in this process, by job (a resumed job re-derives it).
    var presetApplications: [JobID: PresetApplication] = [:]
    /// S19d: services the composition root creates after the coordinator (the decoder pin needs
    /// the renderer; the preset resolver needs the preset library). ``configureOptions(pins:presets:)``.
    var configuredPins: (any ImportDecoderPinning)?
    var configuredPresets: (any ImportPresetResolving)?
    /// S22b: the sidecar adapter and file reader (``configureSidecars(adapter:files:)``).
    var sidecarAdapter: (any SidecarInterchangeAdapting)?
    var sidecarFiles: (any SidecarFileReading)?
    var pinning: (any ImportDecoderPinning)? { services.pins ?? configuredPins }
    var presetResolver: (any ImportPresetResolving)? { services.presets ?? configuredPresets }

    /// S19d: the decoder pin and preset resolver of the preset step (set once by the app).
    public func configureOptions(pins: (any ImportDecoderPinning)?, presets: (any ImportPresetResolving)?) {
        configuredPins = pins
        configuredPresets = presets
    }

    /// S19d: the outcome of "Eject when done" of the last job that asked for it.
    public internal(set) var lastEject: (job: JobID, outcome: String)?
    /// S19d: called on the main actor's behalf when a job that asked for it completes; the app
    /// ejects the volume (AppKit) and reports the outcome back through ``recordEject(job:outcome:)``.
    var ejectHandler: (@Sendable (URL) async -> String)?

    /// Instrumentation (brief I10): the most item descriptors (pending window + uncommitted
    /// results) held in memory at once during this process.
    public private(set) var descriptorHighWaterMark = 0

    public init(
        sessions: CatalogSessionController, resolver: SourceRootResolver, services: Services, fileLane: FileLane? = nil,
        scheduler: WorkScheduler? = nil
    ) {
        self.sessions = sessions
        self.resolver = resolver
        self.services = services
        worker = FileLaneClient(lane: fileLane ?? FileLane(label: "app.truongroom.import-io", defaultClass: .fileImport), jobClass: .fileImport)
        self.scheduler = scheduler
    }

    /// S19d: the app's eject action (NSWorkspace lives in AppMac). Without it "Eject when done"
    /// is reported as not available, never silently skipped.
    public func setEjectHandler(_ handler: (@Sendable (URL) async -> String)?) {
        ejectHandler = handler
    }

    // MARK: Events

    public func events() -> AsyncStream<ImportEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: ImportEvent.self, bufferingPolicy: .bufferingNewest(128))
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

    func publish(_ event: ImportEvent) {
        for continuation in continuations.values { continuation.yield(event) }
        if let scheduler {
            switch event {
            case .progress(let summary), .finished(let summary): scheduler.reportJob(.importJob(summary))
            case .assetsCommitted, .failed: break
            }
        }
    }

    public var activeJobID: JobID? { active?.jobID }

    // MARK: Commands

    /// The sheet's estimate (count per class, bytes, destination free space). Persists nothing.
    public func preflight(source: URL, destination: URL?, token: CancellationToken) async throws -> ImportPreflight {
        let access = services.fileAccess
        return try await worker.run {
            try access.preflight(sourceRoot: source, destinationRoot: destination, isCancelled: { token.isCancelled })
        }
    }

    /// `import.start`: persists the job and its roots, then starts discovery and processing.
    public func start(_ request: ImportRequest) async throws -> JobID {
        guard active == nil else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "an import is already running")
        }
        try await sessions.requireWritableSession(for: "import")
        guard let store = await sessions.currentStore?.importStore else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot record imports")
        }
        let optionsStore = await sessions.currentStore?.importOptionsStore
        if request.hasOptions, optionsStore == nil {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot record import options")
        }
        let source = request.source.standardizedFileURL
        var destination: URL?
        if request.mode == .copy {
            guard let chosen = request.destination?.standardizedFileURL else {
                throw PhotoError(.invalidInput, safeDiagnostic: "Copy import needs a destination folder")
            }
            // Never write into the source tree, and never read a source that contains the
            // destination (document 25: refuse equal/nested output), whatever the spelling.
            try Self.requireSeparate(source: source, destination: chosen)
            destination = chosen
        }
        // S19d: the options only Copy has, and the second copy's folder.
        var secondCopyFolder: URL?
        if request.mode == .copy {
            if request.copyLayout == .singleFolder {
                guard let name = request.layoutFolder, ImportFolderName.normalized(name) == name else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "the folder name of the single-folder layout is not valid")
                }
            }
            if let folder = request.secondCopyFolder?.standardizedFileURL, let destination {
                try Self.requireSeparate(source: source, destination: folder)
                if FolderIdentity.same(folder, destination) || FolderIdentity.contains(destination, folder) || FolderIdentity.contains(folder, destination) {
                    throw PhotoError(.invalidInput, safeDiagnostic: "the second copy must go to another folder than the destination")
                }
                secondCopyFolder = folder
            }
        }

        let sourceRoot = SourceRootRecord(
            rootID: SourceRootID(), role: request.mode == .add ? .addSource : .copySource,
            bookmark: try services.sourceAccess.makeBookmark(for: source, readOnly: true).data, readOnly: true,
            volumeUUID: Self.volumeUUID(source), displayName: Self.displayName(source)
        )
        var roots = [sourceRoot]
        var destinationRoot: SourceRootRecord?
        if let destination {
            // One root per destination folder across imports, so reservations, collision
            // names and adoption of a verified file left by an interrupted import all see
            // the earlier imports' names (review MUST-FIX 1).
            if let existing = try await existingDestinationRoot(for: destination, store: store) {
                destinationRoot = existing
            } else {
                let record = SourceRootRecord(
                    rootID: SourceRootID(), role: .copyDestination,
                    bookmark: try services.sourceAccess.makeBookmark(for: destination, readOnly: false).data, readOnly: false,
                    volumeUUID: Self.volumeUUID(destination), displayName: Self.displayName(destination)
                )
                roots.append(record)
                destinationRoot = record
            }
        }
        var outputRoots: [OutputRootRecord] = []
        var secondCopy: ImportSecondCopySpec?
        if let secondCopyFolder, let optionsStore {
            let root: OutputRootRecord
            if let existing = try await existingOutputRoot(for: secondCopyFolder, store: optionsStore) {
                root = existing
            } else {
                root = OutputRootRecord(
                    rootID: OutputRootID(), bookmark: try services.sourceAccess.makeBookmark(for: secondCopyFolder, readOnly: false).data,
                    volumeUUID: Self.volumeUUID(secondCopyFolder), displayName: String(Self.displayName(secondCopyFolder).prefix(255))
                )
                outputRoots.append(root)
            }
            secondCopy = try ImportSecondCopySpec(
                outputRootID: root.rootID, folder: ImportSecondCopySpec.folderName(for: services.now(), calendar: services.calendar)
            )
        }
        let presetSpec = try request.preset.map { choice in
            ImportPresetSpec(
                presetID: choice.application.presetID, versionID: choice.application.versionID, name: choice.application.name,
                sourceHash: choice.application.sourceHash, capabilityHash: choice.application.capabilityHash,
                applicationHash: services.digester.sha256(of: try CanonicalJSON.encode(choice.application))
            )
        }
        let copy = request.mode == .copy
        let intent = ImportJobIntent(
            mode: request.mode, duplicatePolicy: request.duplicatePolicy, layout: request.layout,
            sourceRootID: sourceRoot.rootID, destinationRootID: destinationRoot?.rootID, sourceName: sourceRoot.displayName,
            layoutFolder: copy && request.copyLayout == .singleFolder ? request.layoutFolder : nil, rename: copy ? request.rename : nil,
            secondCopy: secondCopy, copyOtherFiles: copy && request.copyOtherFiles ? true : nil, metadata: request.metadata, preset: presetSpec,
            ejectWhenDone: request.ejectWhenDone ? true : nil
        )
        let intentBytes = try CanonicalJSON.encode(intent)
        let jobID = JobID()
        try await store.startImportJob(ImportJobStart(
            jobID: jobID, commandID: CommandID(), intent: intent, intentBytes: intentBytes,
            intentHash: services.digester.sha256(of: intentBytes), roots: roots, outputRoots: outputRoots
        ))
        await resolver.register(rootID: sourceRoot.rootID, url: source)
        if let destination, let destinationRoot { await resolver.register(rootID: destinationRoot.rootID, url: destination) }
        if let choice = request.preset { presetApplications[jobID] = choice.application }
        if let secondCopyFolder { secondCopyURLs[jobID] = secondCopyFolder }
        launch(jobID, store: store)
        return jobID
    }

    /// S19d: second-copy folders chosen in this process (a resumed job resolves the bookmark).
    var secondCopyURLs: [JobID: URL] = [:]

    /// `import.cancel`: stops the worker cooperatively (its finished items commit), then
    /// the terminal, generation-bumping cancel command closes every pending item. Items
    /// already committed stay imported (C-7). No source is ever deleted.
    public func cancel(job: JobID) async throws -> ImportJobSummary {
        let store = try await writableImportStore()
        await stopActive(job)
        await removeLeftoverPartials(job: job, store: store)
        let summary = try await store.cancelImportJob(ImportJobCommand(jobID: job))
        publish(.finished(summary))
        return summary
    }

    /// A crash can leave a pending item's own `.partial` beside its reserved name (the kill
    /// landed mid-transfer). Resume removes it before retrying the item; Cancel and Discard
    /// remove it here, so a discarded import leaves no partial behind (S03 RU-4b finding).
    /// Only this job's own partial names are touched, never a final file; best effort.
    /// S19d: the same for the second copy's reserved names.
    private func removeLeftoverPartials(job: JobID, store: any ImportStore) async {
        guard let intent = try? await store.importJobIntent(job: job), let rootID = intent.destinationRootID,
              let root = try? await resolver.url(for: rootID) else { return }
        let access = services.fileAccess
        let optionsStore = await sessions.currentStore?.importOptionsStore
        let secondRoot = await secondCopyRootURL(job: job, intent: intent)
        var after: Int64?
        while let page = try? await store.pendingItems(job: job, after: after, limit: 32), !page.isEmpty {
            for item in page where item.destinationRootID == rootID {
                guard let relativePath = item.destinationRelativePath else { continue }
                let partialName = ImportPaths.partialName(commandID: item.commandID)
                _ = try? await worker.run {
                    try access.removeOwnPartial(destinationRoot: root, relativePath: relativePath, partialName: partialName)
                }
                if let secondRoot, let reservation = try? await optionsStore?.secondCopyReservation(job: job, ordinal: item.ordinal) {
                    let path = reservation.relativePath
                    _ = try? await worker.run {
                        try access.removeOwnPartial(destinationRoot: secondRoot, relativePath: path, partialName: partialName)
                    }
                }
            }
            after = page.last?.ordinal
        }
    }

    /// Resume an interrupted job (re-validates the roots, bumps the generation).
    public func resume(job: JobID) async throws {
        guard active == nil else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "an import is already running")
        }
        let store = try await writableImportStore()
        let summary = try await store.resumeImportJob(ImportJobCommand(jobID: job))
        publish(.progress(summary))
        launch(job, store: store)
    }

    /// "Discard remaining" of an interrupted job: the cancel command.
    public func discard(job: JobID) async throws -> ImportJobSummary {
        try await cancel(job: job)
    }

    /// "Retry failed": transferError/unavailable/failed items return to pending with the
    /// same command IDs (safe: no command row exists for them).
    public func retryFailed(job: JobID) async throws {
        guard active == nil else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "an import is already running")
        }
        let store = try await writableImportStore()
        let (summary, retried) = try await store.retryFailedItems(ImportJobCommand(jobID: job))
        publish(.progress(summary))
        if retried > 0 { launch(job, store: store) }
    }

    /// After a catalog opens: jobs left active by a crash or forced quit become
    /// `interrupted` (one reconcile command). No import I/O starts at launch (C-8).
    public func reconcileAfterOpen() async -> [ImportJobSummary] {
        await resolver.reset()
        presetApplications = [:]
        secondCopyURLs = [:]
        guard let store = await sessions.currentStore?.importStore else { return [] }
        if await sessions.currentSummary?.mode.isWritable == true {
            _ = try? await store.markInterruptedJobs(commandID: CommandID())
        }
        return (try? await store.recentImportJobs(limit: 20)) ?? []
    }

    /// Before the catalog closes (quit, open another): stop the worker cooperatively and
    /// mark the unfinished job `interrupted` so the next launch offers Resume/Discard.
    public func stopForClose() async {
        if let active { await stopActive(active.jobID) }
        if await sessions.currentSummary?.mode.isWritable == true, let store = await sessions.currentStore?.importStore {
            _ = try? await store.markInterruptedJobs(commandID: CommandID())
        }
        await resolver.reset()
    }

    public func summary(job: JobID) async throws -> ImportJobSummary? {
        try await sessions.currentStore?.importStore?.importJobSummary(job: job)
    }

    public func recentJobs(limit: Int = 20) async throws -> [ImportJobSummary] {
        try await sessions.currentStore?.importStore?.recentImportJobs(limit: limit) ?? []
    }

    public func reportRows(job: JobID, limit: Int = 2000) async throws -> [ImportReportRow] {
        try await sessions.currentStore?.importStore?.importReportRows(job: job, limit: limit) ?? []
    }

    public func intent(job: JobID) async throws -> ImportJobIntent? {
        try await sessions.currentStore?.importStore?.importJobIntent(job: job)
    }

    // MARK: Worker lifecycle

    func writableImportStore() async throws -> any ImportStore {
        try await sessions.requireWritableSession(for: "import")
        guard let store = await sessions.currentStore?.importStore else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot record imports")
        }
        return store
    }

    func launch(_ job: JobID, store: any ImportStore) {
        let token = CancellationToken()
        let task = Task { await self.run(job, store: store, token: token) }
        active = ActiveJob(jobID: job, token: token, task: task)
    }

    private func stopActive(_ job: JobID) async {
        guard let running = active, running.jobID == job else { return }
        running.token.cancel()
        let task = running.task
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(for: Self.stopTimeout) }
            await group.next()
            group.cancelAll()
        }
        if active?.jobID == job { active = nil }
    }

    private func finished(_ job: JobID) {
        if active?.jobID == job { active = nil }
    }

    private func noteDescriptors(_ count: Int) {
        descriptorHighWaterMark = max(descriptorHighWaterMark, count)
    }

    // MARK: Run

    private func run(_ job: JobID, store: any ImportStore, token: CancellationToken) async {
        defer { finished(job) }
        var scope: (any ScopedSourceAccess)?
        defer { scope?.end() }
        do {
            guard let summary = try await store.importJobSummary(job: job), let intent = try await store.importJobIntent(job: job) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "import job row is missing")
            }
            let sourceRoot = try await resolver.url(for: intent.sourceRootID)
            var destinationRoot: URL?
            if let destinationID = intent.destinationRootID {
                destinationRoot = try await resolver.url(for: destinationID)
            }
            let generation = summary.generation
            let optionsStore = await sessions.currentStore?.importOptionsStore
            if intent.v > ImportJobIntent.currentVersion, optionsStore == nil {
                throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot record import options")
            }
            if summary.state == .discovering {
                if intent.isFolderSync {
                    try await discoverSync(job, generation: generation, intent: intent, sourceRoot: sourceRoot, store: store, token: token)
                } else {
                    try await discover(job, generation: generation, sourceRoot: sourceRoot, store: store, token: token)
                }
                if token.isCancelled { return }
                try await store.finishDiscovery(job: job, generation: generation)
            }
            if let refreshed = try await store.importJobSummary(job: job) { publish(.progress(refreshed)) }
            let options = try await prepareOptions(job: job, intent: intent)
            var secondCopyRoot: URL?
            if intent.secondCopy != nil {
                secondCopyRoot = await secondCopyRootURL(job: job, intent: intent)
                if let secondCopyRoot { scope = services.sourceAccess.beginScopedAccess(to: secondCopyRoot) }
            }
            let context = JobContext(
                job: job, generation: generation, intent: intent, sourceRoot: sourceRoot, destinationRoot: destinationRoot,
                store: store, optionsStore: optionsStore, token: token, options: options, secondCopyRoot: secondCopyRoot,
                sidecarStore: await sessions.currentStore?.sidecarStore, caseSensitiveSource: Self.isCaseSensitiveVolume(sourceRoot)
            )
            let completed = try await process(context)
            if completed {
                // Batch B1-H: the request for the import-defaults step is recorded with the completion.
                try await store.completeImportJob(job: job, generation: generation, importDefaults: services.importDefaults())
            }
            if let final = try await store.importJobSummary(job: job) {
                publish(completed ? .finished(final) : .progress(final))
            }
            if completed, intent.ejectWhenDone == true {
                await eject(job: job, sourceRoot: sourceRoot)
            }
        } catch let error as PhotoError where error.code == .cancelled || error.code == .staleGeneration {
            // Stopped by cancel or close; the command that stopped it publishes the summary.
        } catch {
            let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "import failed: \(type(of: error))")
            // Leave the job resumable rather than half-running: mark it interrupted.
            _ = try? await store.markInterruptedJobs(commandID: CommandID())
            publish(.failed(jobID: job, error: typed))
            if let final = try? await store.importJobSummary(job: job) { publish(.finished(final)) }
        }
    }

    /// Discovery: lazy enumeration on the I/O worker, persisted in chunks of ≤32 items with
    /// their command IDs. Re-running it is idempotent (UNIQUE(job_id, relative_path)).
    private func discover(_ job: JobID, generation: Int64, sourceRoot: URL, store: any ImportStore, token: CancellationToken) async throws {
        let access = services.fileAccess
        let interval = signposter.beginInterval("discovery")
        defer { signposter.endInterval("discovery", interval) }
        try await worker.run {
            try access.enumerate(sourceRoot: sourceRoot, chunkSize: ImportLimits.windowSize, isCancelled: { token.isCancelled }) { chunk in
                let items = chunk.map { NewImportItem(file: $0, commandID: CommandID()) }
                // The worker thread waits for the chunk's transaction: memory stays O(chunk).
                try BlockingBridge.wait {
                    _ = try await store.appendDiscoveredItems(job: job, generation: generation, items: items)
                }
            }
        }
    }

    // MARK: Processing

    struct JobContext: Sendable {
        let job: JobID
        let generation: Int64
        let intent: ImportJobIntent
        let sourceRoot: URL
        let destinationRoot: URL?
        let store: any ImportStore
        let optionsStore: (any ImportOptionsStore)?
        let token: CancellationToken
        let options: PreparedOptions
        /// The second copy's chosen folder (the "Imported on …" folder is inside it).
        let secondCopyRoot: URL?
        /// S22b: sidecar reads (schema 12), or nil (sidecars are then only tracked as companions).
        var sidecarStore: (any SidecarReadStore)? = nil
        /// S22b: the source volume distinguishes letter case (a sidecar's stem must then match exactly).
        var caseSensitiveSource = false
    }

    /// Uncommitted results of the current chunk, for duplicates within one chunk.
    struct ChunkState {
        var hashes: [SHA256Digest: AssetID] = [:]
        var locationKeys: [SHA256Digest: AssetID] = [:]
        var fingerprints: Set<Fingerprint> = []

        mutating func note(_ registration: ImportRegistration) {
            hashes[registration.sourceHash] = hashes[registration.sourceHash] ?? registration.assetID
            locationKeys[registration.locationFacts.locationKey] = registration.assetID
            locationKeys[registration.sourceLocationKey] = registration.assetID
            fingerprints.insert(Fingerprint(byteLength: registration.locationFacts.byteLength, captureTime: registration.metadata.captureTime))
        }
    }

    struct Fingerprint: Hashable {
        let byteLength: Int64
        let captureTime: Int64?
    }

    /// Uncommitted results of the current window.
    struct Pending {
        var results: [ImportItemResult] = []
        var chunk = ChunkState()
        var started: ContinuousClock.Instant?
    }

    /// Commits the pending results (one writer transaction) and publishes progress.
    private func flush(_ pending: inout Pending, _ c: JobContext) async throws {
        guard !pending.results.isEmpty else { return }
        let batch = pending.results
        pending = Pending()
        let interval = signposter.beginInterval("commit", "\(batch.count) items")
        let acknowledgements = try await c.store.commitImportResults(job: c.job, generation: c.generation, results: batch)
        signposter.endInterval("commit", interval)
        let fresh = acknowledgements.filter { !$0.replayed }.count
        if fresh > 0 { publish(.assetsCommitted(jobID: c.job, count: fresh)) }
        if let summary = try await c.store.importJobSummary(job: c.job) { publish(.progress(summary)) }
    }

    /// The next window of pending items in processing order (schema 11: phase, then ordinal).
    private func window(_ c: JobContext, afterPosition position: ImportItemPosition?) async throws -> [PendingImportItem] {
        if let options = c.optionsStore {
            return try await options.pendingItems(job: c.job, afterPosition: position, limit: ImportLimits.windowSize)
        }
        return try await c.store.pendingItems(job: c.job, after: position?.ordinal, limit: ImportLimits.windowSize)
    }

    /// Returns true when every pending item was processed; false when stopped by cancel.
    private func process(_ c: JobContext) async throws -> Bool {
        var after: ImportItemPosition?
        var pending = Pending()
        let clock = ContinuousClock()

        while true {
            if c.token.isCancelled {
                try await flush(&pending, c)
                return false
            }
            let window = try await window(c, afterPosition: after)
            if window.isEmpty {
                try await flush(&pending, c)
                return true
            }
            // Results always belong to the current window (it is flushed below), so at most
            // one window of ≤32 item descriptors is in memory.
            noteDescriptors(window.count)
            for item in window {
                if c.token.isCancelled { break }
                // S07 brief 2.5: at critical memory pressure import pauses between items.
                if let scheduler { await scheduler.waitForFileAdmission(.fileImport, isCancelled: { c.token.isCancelled }) }
                if c.token.isCancelled { break }
                // S19d: a companion is decided from its RAW's committed outcome, so the RAWs'
                // results are committed before the first companion candidate is looked at.
                if item.phase > (after?.phase ?? 0) { try await flush(&pending, c) }
                after = item.position
                let interval = signposter.beginInterval("item")
                let result: ImportItemResult
                do {
                    result = try await processItem(item, c, chunk: pending.chunk)
                } catch let error as PhotoError where error.code == .cancelled {
                    signposter.endInterval("item", interval)
                    break
                } catch let error as PhotoError where error.code != .staleGeneration {
                    // A deterministic per-item failure (for example an encoding or catalog
                    // lookup error) is recorded as this item's `failed` outcome, so Resume
                    // cannot loop on the same item forever (review N3/N4). Retry Failed
                    // returns it to pending.
                    result = .outcome(ImportItemOutcome(
                        ordinal: item.ordinal, state: .failed, code: error.code.rawValue, detail: Self.detailName(error)
                    ))
                }
                signposter.endInterval("item", interval)
                if case .imported(let registration) = result { pending.chunk.note(registration) }
                pending.results.append(result)
                if pending.started == nil { pending.started = clock.now }
                if pending.results.count >= Self.commitItemLimit || (pending.started.map { clock.now - $0 >= Self.commitInterval } ?? false) {
                    try await flush(&pending, c)
                }
            }
            try await flush(&pending, c)
        }
    }

    func outcome(
        _ item: PendingImportItem, _ state: ImportItemState, _ code: String?, _ detail: String?, hash: SHA256Digest? = nil,
        locationKey: SHA256Digest? = nil, matched: AssetID? = nil, note: String? = nil, secondCopy: SecondCopyOutcome? = nil
    ) -> ImportItemResult {
        .outcome(ImportItemOutcome(
            ordinal: item.ordinal, state: state, code: code, detail: detail, sourceHash: hash, sourceLocationKey: locationKey, matchedAssetID: matched,
            secondCopy: secondCopy, optionsNote: note
        ))
    }

    private func processItem(_ item: PendingImportItem, _ c: JobContext, chunk: ChunkState) async throws -> ImportItemResult {
        guard ImportPaths.isSafeRelativePath(item.relativePath) else {
            return outcome(item, .unsupported, PhotoErrorCode.invalidInput.rawValue, "unsafeRelativePath")
        }
        let fileName = (item.relativePath as NSString).lastPathComponent
        var note: String?
        switch item.fileClass {
        case .raw:
            break
        case .rendered:
            // S19d: a JPEG/HEIF candidate is decided by its pair (ADR-037 item 4).
            if ImportPairing.companionKind(fileName: fileName, fileClass: .rendered) != nil {
                switch try await companionDecision(item, c) {
                case .attach(let target):
                    return try await attachCompanion(item, c, to: target, kind: .rendered)
                case .settled(let result):
                    return result
                case .standalone(let pairNote):
                    note = pairNote
                }
            }
        case .sidecar:
            if ImportPairing.companionKind(fileName: fileName, fileClass: .sidecar) != nil {
                switch try await companionDecision(item, c) {
                case .attach(let target):
                    return try await attachCompanion(item, c, to: target, kind: ImportPairing.companionKind(fileName: fileName, fileClass: .sidecar) ?? .xmp)
                case .settled(let result):
                    return result
                case .standalone(let pairNote):
                    if c.intent.copiesOtherFiles { return try await copyAlongside(item, c, note: pairNote) }
                    return outcome(item, .unsupported, PhotoErrorCode.unsupportedFormat.rawValue, UnsupportedReason.sidecar.rawValue, note: pairNote)
                }
            }
            if c.intent.copiesOtherFiles { return try await copyAlongside(item, c, note: nil) }
            return outcome(item, .unsupported, PhotoErrorCode.unsupportedFormat.rawValue, UnsupportedReason.sidecar.rawValue)
        case .symlink:
            return outcome(item, .unsupported, PhotoErrorCode.unsupportedFormat.rawValue, UnsupportedReason.symbolicLink.rawValue)
        case .other:
            if c.intent.copiesOtherFiles { return try await copyAlongside(item, c, note: nil) }
            return outcome(item, .unsupported, PhotoErrorCode.unsupportedFormat.rawValue, UnsupportedReason.notAPhoto.rawValue)
        }
        return try await processPhoto(item, c, chunk: chunk, note: note)
    }

    /// A RAW or a standalone rendered file (S03's path plus the S19d options).
    private func processPhoto(_ item: PendingImportItem, _ c: JobContext, chunk: ChunkState, note: String?) async throws -> ImportItemResult {
        let sourceURL = c.sourceRoot.appending(path: item.relativePath, directoryHint: .notDirectory)
        let access = services.fileAccess
        let reader = services.metadataReader
        let token = c.token

        // (a) Read-only open: location key, size and time; re-checked against discovery.
        let facts: SourceReadFacts
        do {
            facts = try await worker.run { try access.readFacts(of: sourceURL, hashContent: false, isCancelled: { token.isCancelled }) }
        } catch let error as PhotoError where error.code != .cancelled {
            return outcome(item, error.code == .unsupportedFormat ? .unsupported : .unavailable, error.code.rawValue, Self.detailName(error))
        }
        guard facts.byteLength == item.discoveredSize,
              item.discoveredModificationNanoseconds == nil || facts.modificationNanoseconds == item.discoveredModificationNanoseconds
        else {
            return outcome(item, .unavailable, PhotoErrorCode.sourceUnavailable.rawValue, "changedDuringImport", locationKey: facts.locationKey)
        }

        // (b) The same original seen again (Add: its location is in the catalog).
        if c.intent.mode == .add {
            if let existing = try await c.store.assetForLocation(key: facts.locationKey) ?? chunk.locationKeys[facts.locationKey] {
                return outcome(item, .alreadyImported, nil, "alreadyInCatalog", locationKey: facts.locationKey, matched: existing)
            }
        } else if let existing = chunk.locationKeys[facts.locationKey] {
            return outcome(item, .alreadyImported, nil, "alreadyInCatalog", locationKey: facts.locationKey, matched: existing)
        }

        // (c) Metadata through ImageIO (headers only).
        let metadataResult = try await worker.run { reader.readMetadata(at: sourceURL) }
        let metadata: SourceImageMetadata
        switch metadataResult {
        case .unsupported(let reason):
            return outcome(item, .unsupported, PhotoErrorCode.unsupportedFormat.rawValue, reason.rawValue, locationKey: facts.locationKey, note: note)
        case .photo(let value):
            metadata = value
        }

        // (d) Hash when needed: Add always (it is the asset's source hash); Copy when an
        // earlier import used this source location or the size/capture prefilter matches.
        var source = SourceHash(url: sourceURL, facts: facts, token: token)
        do {
            if c.intent.mode == .add {
                let digest = try await hash(&source)
                // S19d (D8): Synchronize Folder never offers an export of this catalog as a photo.
                if c.intent.isFolderSync, try await isExportOfThisCatalog(c, relativePath: item.relativePath, size: facts.byteLength, hash: digest) {
                    return outcome(item, .unsupported, nil, ImportOutcomeDetail.exportedByTruongRoom, hash: digest, locationKey: facts.locationKey)
                }
            } else if try await c.store.hasImportedSourceLocation(key: facts.locationKey) {
                let digest = try await hash(&source)
                if let existing = try await c.store.assetImported(fromSourceLocation: facts.locationKey, sourceHash: digest) {
                    return outcome(item, .alreadyImported, nil, "alreadyInCatalog", hash: digest, locationKey: facts.locationKey, matched: existing)
                }
            }

            // (e) Duplicate policy: size/capture prefilter, then full SHA-256 equality.
            if c.intent.duplicatePolicy == .skipSuspectedDuplicates {
                let fingerprint = Fingerprint(byteLength: facts.byteLength, captureTime: metadata.captureTime)
                var candidate = chunk.fingerprints.contains(fingerprint)
                if !candidate {
                    candidate = try await c.store.hasFingerprintCandidate(byteLength: facts.byteLength, captureTime: metadata.captureTime)
                }
                if candidate {
                    let digest = try await hash(&source)
                    let committed = try await c.store.duplicateAsset(byteLength: facts.byteLength, captureTime: metadata.captureTime, sourceHash: digest)
                    if let matched = committed ?? chunk.hashes[digest] {
                        return outcome(item, .duplicate, nil, "duplicateContent", hash: digest, locationKey: facts.locationKey, matched: matched)
                    }
                }
            }
        } catch let error as PhotoError where error.code != .cancelled {
            // Reading the source can leave it unavailable; a catalog lookup failure is the
            // item's `failed` outcome (review N4).
            return outcome(item, Self.isSourceProblem(error) ? .unavailable : .failed, error.code.rawValue, Self.detailName(error),
                           hash: source.digest, locationKey: facts.locationKey)
        }

        // (f) Location: the original (Add) or its verified copy (Copy), then its second copy.
        let location: (rootID: SourceRootID, relativePath: String, facts: SourceReadFacts, detail: String)
        let finalHash: SHA256Digest
        var secondCopy: SecondCopyOutcome?
        switch c.intent.mode {
        case .add:
            finalHash = try await hash(&source)
            location = (c.intent.sourceRootID, item.relativePath, facts, "referenced")
        case .copy:
            let planner = PhotoNamePlanner(item: item, metadata: metadata)
            switch try await copy(item, c, plan: planner, source: &source) {
            case .failed(let result):
                return result
            case .done(let transfer, let destinationRootID):
                guard let digest = transfer.facts.contentHash else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "transfer returned no verified hash")
                }
                finalHash = digest
                location = (destinationRootID, transfer.relativePath, transfer.facts, transfer.method.rawValue)
                secondCopy = try await makeSecondCopy(item, c, of: transfer)
            }
        }

        // (g) Registration: IDs, baseline recipe bytes + hash, metadata JSON, intent.
        let assetID = AssetID()
        // The baseline names its provider by what ImageIO read: camera RAW (`providerDefault`)
        // or a rendered file (`{"provider":"imageio-rendered","version":1}`; S19d-1, ADR-047).
        // ADR-101: a camera RAW's baseline records its built-in lens correction, resolved once here by the
        // current EmbeddedLensPolicy from the file's own facts.
        var recipe = try RecipeEncoder.encode(BaselineRecipe(
            sourceAssetID: assetID,
            providerConfig: RecipeProviderConfig.baseline(for: metadata.mediaKind, builtInLensCorrection: Self.builtInLensCorrection(for: metadata))
        ))
        // S22b: a RAW's sidecar, read once here; its settings become the import baseline.
        let variantID = VariantID()
        let sidecar = try await sidecarStep(item, c, assetID: assetID, variantID: variantID, metadata: metadata, rawURL: sourceURL, rawHash: finalHash)
        if let bytes = sidecar?.recipe { recipe = bytes }
        let fileName = (item.relativePath as NSString).lastPathComponent
        // ADR-144 F1 (D4-2): the intent names the pin a sidecar baseline records (as an edit's intent does), or
        // that its decoder could not be resolved; the result records the OS RAW identity (`baselineProvenance`).
        let intent = ImportRegistrationIntent(
            jobID: c.job, ordinal: item.ordinal, mode: c.intent.mode, sourceHash: finalHash, locationKey: location.facts.locationKey,
            sidecarHash: sidecar?.record.report.sidecarSHA256,
            baselinePin: sidecar?.pin.map { ImportBaselinePin(providerID: $0.providerID, decoderVersion: $0.decoderVersion) },
            baselinePinUnresolved: sidecar?.pinUnresolved == true ? true : nil
        )
        var registration = ImportRegistration(
            ordinal: item.ordinal, commandID: item.commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent),
            assetID: assetID, variantID: variantID, revisionID: RevisionID(), historyEventID: HistoryEventID(),
            locationID: AssetLocationID(), locationRootID: location.rootID, locationRelativePath: location.relativePath,
            locationFacts: location.facts, sourceHash: finalHash, sourceLocationKey: facts.locationKey, metadata: metadata,
            metadataJSON: try AssetMetadataEncoding.encode(metadata, originalFileName: fileName), recipe: recipe,
            recipeHash: services.digester.sha256(of: recipe), transferDetail: location.detail
        )
        registration.secondCopy = secondCopy
        registration.sidecarRead = sidecar?.record
        if sidecar?.pin != nil { registration.baselineProvenance = CommandProvenance(osRawIdentity: services.osRawIdentity()) }
        var notes: [String] = note.map { [$0] } ?? []
        // S19d: the steps applied at import (the preset first, on the baseline; then the metadata).
        if c.intent.preset != nil {
            switch await presetStep(c, registration: registration, sourceURL: sourceURL) {
            case .step(let commit): registration.presetStep = commit
            case .stepWithNote(let commit, let fieldNote):
                // Decision 10: the step was made; one field was left out for this photo and the report says which.
                registration.presetStep = commit
                notes.append(fieldNote)
            case .skipped(let reason): notes.append(ImportOutcomeDetail.presetSkippedPrefix + reason)
            }
        }
        if let spec = c.intent.metadata {
            registration.metadataStep = ImportMetadataStep(
                commandID: CommandID(), revisionID: RevisionID(), historyEventID: HistoryEventID(), jobID: c.job, ordinal: item.ordinal, spec: spec
            )
        }
        registration.optionsNote = notes.isEmpty ? nil : notes.joined(separator: ";")
        // ADR-098 results item 8: a RAW Apple's RAW engine declares no size for (Lightroom imports it with its
        // own decoder) is catalogued as an Unsupported RAW, visible but not editable; the report says why.
        registration.noteCode = Self.noteCode(for: metadata)
        return .imported(registration)
    }

    /// ADR-101: the built-in lens correction a new RAW's baseline records — the current ``EmbeddedLensPolicy``
    /// on its make, model and in-file facts (and, for a Lightroom edit, the lens profile name it states). nil
    /// for a rendered file (it has no decoder lens correction).
    public static func builtInLensCorrection(for metadata: SourceImageMetadata, lightroomLensProfileName: String? = nil) -> BuiltInLensCorrection? {
        guard metadata.mediaKind == .raw else { return nil }
        return EmbeddedLensPolicy.resolve(EmbeddedLensPolicy.Input(
            make: metadata.make, model: metadata.model, facts: metadata.embeddedLens ?? EmbeddedLensFacts(),
            lightroomLensProfileName: lightroomLensProfileName
        )).recorded
    }

    /// The import report's note for an imported photo (ADR-098 item 8), or nil.
    static func noteCode(for metadata: SourceImageMetadata) -> ImportNoteCode? {
        metadata.mediaKind == .raw && metadata.sizeSource.appleCannotDecode ? .unsupportedRAW : nil
    }

    /// The source's SHA-256, read at most once per item (lazily).
    struct SourceHash {
        let url: URL
        let facts: SourceReadFacts
        let token: CancellationToken
        var digest: SHA256Digest?
    }

    func hash(_ source: inout SourceHash) async throws -> SHA256Digest {
        if let digest = source.digest { return digest }
        let access = services.fileAccess
        let url = source.url
        let token = source.token
        let hashed = try await worker.run { try access.readFacts(of: url, hashContent: true, isCancelled: { token.isCancelled }) }
        guard hashed.byteLength == source.facts.byteLength, hashed.locationKey == source.facts.locationKey, let digest = hashed.contentHash else {
            throw PhotoError(.sourceUnavailable, detail: .changedDuringImport, safeDiagnostic: "source changed while importing")
        }
        source.digest = digest
        return digest
    }

    enum CopyOutcome {
        case done(TransferResult, SourceRootID)
        case failed(ImportItemResult)
    }

    /// How a Copy item's destination names are planned: the `attempt`-th candidate (1 = plain),
    /// or nil when no candidate can exist (a template that renders an empty name).
    struct NamePlanner: Sendable {
        let candidate: @Sendable (_ attempt: Int) -> String?
        /// Why there is no name (an empty rendered stem), for the report.
        let refusal: String?
        /// ADR-129 (S19d): a companion candidate that became its own photo (or is copied alongside)
        /// skips `<stem>.<ext>` wherever a RAW of this job was copied as `<stem>.<RAW ext>`: that
        /// name belongs to the RAW's companion, which may come later in the job and has no other.
        var avoidsCompanionNames = false
        /// The report's detail when every candidate is taken (never "appeared": nothing raced).
        var exhaustedDetail = "noFreeDestinationName"
    }

    /// A photo's names: the layout folder, then the template's name (or the original name).
    struct PhotoNamePlanner {
        let item: PendingImportItem
        let metadata: SourceImageMetadata
    }

    /// Copy: reserve the destination name first (WF-18), adopt a verified file an
    /// interrupted attempt left at a reserved name, else transfer with verification.
    private func copy(
        _ item: PendingImportItem, _ c: JobContext, plan: PhotoNamePlanner, source: inout SourceHash
    ) async throws -> CopyOutcome {
        var names: NamePlanner
        do {
            names = try await photoNames(plan, c)
            names.avoidsCompanionNames = item.phase == 1
        } catch let error as PhotoError where error.code != .cancelled && error.code != .staleGeneration {
            return .failed(.outcome(ImportItemOutcome(
                ordinal: item.ordinal, state: .transferError, code: error.code.rawValue, detail: Self.detailName(error), sourceHash: source.digest
            )))
        }
        if let refusal = names.refusal {
            return .failed(outcome(item, .failed, PhotoErrorCode.invalidInput.rawValue, refusal, hash: source.digest))
        }
        return try await transferReserved(item, c, names: names, source: &source, allowClone: true)
    }

    /// The reservation and verified transfer of any Copy item (photo, companion, other file):
    /// reserve the destination name first (WF-18), adopt a verified file an interrupted attempt
    /// left at a reserved name, else transfer with verification.
    func transferReserved(
        _ item: PendingImportItem, _ c: JobContext, names: NamePlanner, source: inout SourceHash, allowClone: Bool
    ) async throws -> CopyOutcome {
        let sourceURL = source.url
        let knownHash = source.digest
        guard let destinationRoot = c.destinationRoot, let destinationRootID = c.intent.destinationRootID else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "Copy job has no destination root")
        }
        let access = services.fileAccess
        let token = c.token
        let partialName = ImportPaths.partialName(commandID: item.commandID)
        func transferError(_ error: PhotoError) -> CopyOutcome {
            .failed(.outcome(ImportItemOutcome(
                ordinal: item.ordinal, state: .transferError, code: error.code.rawValue, detail: Self.detailName(error),
                sourceHash: knownHash
            )))
        }

        var reserved: String?
        do {
            if let existing = item.destinationRelativePath, item.destinationRootID == destinationRootID {
                // Resume/retry of this item: its own partial is removed; a complete file at
                // its reserved name is adopted only when it holds the source's bytes.
                _ = try await worker.run { try access.removeOwnPartial(destinationRoot: destinationRoot, relativePath: existing, partialName: partialName) }
                let occupied = try await worker.run { try access.occupancy(root: destinationRoot, relativePath: existing) }
                if occupied == .regularFile {
                    let digest = try await hash(&source)
                    if let adopted = try await worker.run({ try access.adoptExisting(destinationRoot: destinationRoot, relativePath: existing, expectedHash: digest, isCancelled: { token.isCancelled }) }) {
                        return .done(adopted, destinationRootID)
                    }
                    // Not ours: never touched. Release the name so Retry picks a fresh one.
                    try await c.store.clearReservation(job: c.job, generation: c.generation, ordinal: item.ordinal)
                    return .failed(.outcome(ImportItemOutcome(
                        ordinal: item.ordinal, state: .transferError, code: PhotoErrorCode.invalidInput.rawValue,
                        detail: "unexpectedFileAtReservation", sourceHash: digest
                    )))
                }
                if occupied == .absent { reserved = existing }
            }
            if reserved == nil {
                attempts: for attempt in 1...999 {
                    guard let candidate = names.candidate(attempt) else { break attempts }
                    if let holder = try await c.store.reservationHolder(rootID: destinationRootID, relativePath: candidate) {
                        if holder.jobID == c.job && holder.ordinal == item.ordinal {
                            reserved = candidate
                            break attempts
                        }
                        if holder.state != .imported && holder.state != .unsupported {
                            let holderOccupancy = try await worker.run { try access.occupancy(root: destinationRoot, relativePath: candidate) }
                            if holderOccupancy == .regularFile {
                                // An earlier cancelled or interrupted attempt of the same original may
                                // have left its verified copy here: adopt it instead of copying again.
                                let digest = try await hash(&source)
                                if holder.sourceHash == nil || holder.sourceHash == digest,
                                   let adopted = try await worker.run({ try access.adoptExisting(destinationRoot: destinationRoot, relativePath: candidate, expectedHash: digest, isCancelled: { token.isCancelled }) }),
                                   try await c.store.takeOverReservation(from: holder, toJob: c.job, generation: c.generation, ordinal: item.ordinal) {
                                    return .done(adopted, destinationRootID)
                                }
                            } else if holderOccupancy == .absent,
                                      !(try await isCompanionName(candidate, of: names, c, rootID: destinationRootID)),
                                      try await c.store.takeOverReservation(from: holder, toJob: c.job, generation: c.generation, ordinal: item.ordinal) {
                                // Nothing was ever written at a name held by a cancelled, failed or
                                // discarded item (it stopped mid-transfer): the name is free again, so
                                // a restart does not drift to " (2)" (S03 RU-3/RU-4b finding). The
                                // store refuses imported holders and pending items of live jobs; the
                                // transfer still renames with RENAME_EXCL, so nothing is overwritten.
                                reserved = candidate
                                break attempts
                            }
                        }
                        continue attempts
                    }
                    let occupied = try await worker.run { try access.occupancy(root: destinationRoot, relativePath: candidate) }
                    guard occupied == .absent else { continue attempts } // never overwrite
                    if try await isCompanionName(candidate, of: names, c, rootID: destinationRootID) { continue attempts }
                    if try await c.store.reserveDestination(
                        job: c.job, generation: c.generation, ordinal: item.ordinal, rootID: destinationRootID, relativePath: candidate
                    ) {
                        reserved = candidate
                        break attempts
                    }
                }
            }
        } catch let error as PhotoError where error.code != .cancelled && error.code != .staleGeneration {
            return transferError(error)
        }
        guard let reserved else {
            // Every candidate is taken (ADR-129: not a file that "appeared"; that is targetExists at the rename).
            return .failed(.outcome(ImportItemOutcome(
                ordinal: item.ordinal, state: .transferError, code: PhotoErrorCode.invalidInput.rawValue, detail: names.exhaustedDetail,
                sourceHash: knownHash
            )))
        }
        let expected = source.digest
        do {
            let result = try await worker.run {
                try access.transfer(
                    source: sourceURL, expectedHash: expected, destinationRoot: destinationRoot, relativePath: reserved,
                    partialName: partialName, allowClone: allowClone, isCancelled: { token.isCancelled }
                )
            }
            return .done(result, destinationRootID)
        } catch let error as PhotoError where error.code != .cancelled {
            return transferError(error)
        }
    }

    /// ADR-129 (S19d): true when `names` avoids companion names and `candidate` (`<stem>.<ext>`) has
    /// the stem a RAW of this job was copied to (any RAW extension, the destination key's case
    /// folding): the name is left to that RAW's companion.
    private func isCompanionName(_ candidate: String, of names: NamePlanner, _ c: JobContext, rootID: SourceRootID) async throws -> Bool {
        guard names.avoidsCompanionNames else { return false }
        var keys = Set<String>()
        for raw in ImportPairing.rawSiblingCandidates(of: candidate) where keys.insert(ImportPaths.destinationKey(raw)).inserted {
            if let holder = try await c.store.reservationHolder(rootID: rootID, relativePath: raw), holder.jobID == c.job { return true }
        }
        return false
    }

    // MARK: Helpers

    /// Refuses a Copy whose source and destination overlap in either direction.
    public static func requireSeparate(source: URL, destination: URL) throws {
        if FolderIdentity.same(source, destination) {
            throw PhotoError(.invalidInput, safeDiagnostic: "the Copy destination must not be the source folder")
        }
        if FolderIdentity.contains(source, destination) {
            throw PhotoError(.invalidInput, safeDiagnostic: "the Copy destination must not be inside the source folder")
        }
        if FolderIdentity.contains(destination, source) {
            throw PhotoError(.invalidInput, safeDiagnostic: "the source folder must not be inside the Copy destination")
        }
    }

    /// The catalog's existing Copy destination root for the same folder, if any.
    private func existingDestinationRoot(for destination: URL, store: any ImportStore) async throws -> SourceRootRecord? {
        for record in try await store.sourceRoots(role: .copyDestination) {
            guard let url = try? await resolver.url(for: record.rootID) else { continue }
            if FolderIdentity.same(url, destination) { return record }
        }
        return nil
    }

    /// Errors that mean the original could not be read as discovered.
    static func isSourceProblem(_ error: PhotoError) -> Bool {
        switch error.code {
        case .sourceUnavailable, .permissionDenied, .ioFailure: true
        default: false
        }
    }

    static func detailName(_ error: PhotoError) -> String? {
        guard let detail = error.detail else { return nil }
        return switch detail {
        case .changedDuringImport: "changedDuringImport"
        case .transferVerificationFailed: "transferVerificationFailed"
        case .duplicateContent: "duplicateContent"
        case .alreadyInCatalog: "alreadyInCatalog"
        case .staleBookmark: "staleBookmark"
        case .targetExists: "targetExists"
        default: String(describing: detail)
        }
    }

    static func volumeUUID(_ url: URL) -> String? {
        try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    static func displayName(_ url: URL) -> String {
        let name = url.lastPathComponent
        return name.isEmpty ? "/" : name
    }
}

/// Lets blocking worker code wait for one async step (a catalog write) without leaving the
/// worker thread, so discovery keeps exactly one chunk in memory.
enum BlockingBridge {
    private final class Outcome: Sendable {
        let error = Mutex<(any Error)?>(nil)
    }

    static func wait(_ body: @escaping @Sendable () async throws -> Void) throws {
        let done = DispatchSemaphore(value: 0)
        let outcome = Outcome()
        Task.detached {
            do {
                try await body()
            } catch {
                outcome.error.withLock { $0 = error }
            }
            done.signal()
        }
        done.wait()
        if let error = outcome.error.withLock({ $0 }) { throw error }
    }
}
