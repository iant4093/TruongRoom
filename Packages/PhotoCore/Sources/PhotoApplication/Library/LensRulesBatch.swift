import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// "Apply Lens Defaults to Selected", "Apply Lens Rules to Selected", "Re-apply to N photos" and
/// "Update Lens Corrections to Current Database" (S17 brief sections 2, 3 and 9; ADR-054 item 4):
/// one undoable Library batch over a frozen selection, **resolved for each photo** (its own rule
/// or exact match, its own focal length, aperture and orientation), never a copy of one photo's
/// terms. Each photo changes only its `lensProfile` (row `lens.profileCorrections`); S17c: Apply
/// Lens Defaults (and the import-time run) also turns Remove Chromatic Aberration on (row
/// `lens.chromaticAberration`) for a photo that has no `caAuto` yet — Lightroom had it on for 450 of
/// the user's 450 photos (EXP-008; ADR-073) — and leaves a photo's own choice alone. Auto CA is
/// allowed on rendered files and decoder-corrected RAWs (C17-3: it measures the residual), so those
/// photos get the switch even when their profile is skipped.
///
/// Built like Auto Tone (each photo; S20a `AutoToneBatchJob`): one item per photo in the frozen
/// order, each committed as its own chunk of one `develop.lensDefaults` (or `develop.lensUpdate`)
/// batch; outcomes applied / unchanged / skipped (rendered file, no profile, unreadable recipe) /
/// conflict (the photo changed between its resolution and its commit); cancel stops before the
/// next photo; kill-safe (each item is one transaction; the batch is on the Library undo list).
/// It also runs after an import for the new photos when the lens-defaults preference is on (U-12,
/// U-13: photos already in the catalog keep their look).
///
/// **The import-defaults step (ADR-083 items 3 and 4; batch B1-H).** After an import this job runs
/// as ONE `develop.importDefaults` batch ("Apply Import Defaults", each photo's step "Import
/// Defaults"; one Library undo step): the **lens part** (this type: a rule, else the exact match,
/// and Remove Chromatic Aberration on) and, when S18b sets ``cameraPart``, the **camera part**
/// (the camera's default look) in the same revision of each photo. Its scope is
/// ``ImportDefaultsScope``: the photos the finished import job added that are still exactly as
/// imported. A photo whose sidecar stated a lens setting keeps the sidecar's choice (ADR-075
/// item 5, ``SidecarLensRule``). Reset returns to the state after this step
/// (``ImportDefaultsBaselineReading``); Reset to Defaults to neutral.
///
/// **An interrupted step goes on** (orchestrator rules 2026-10-11; a recorded exception to ADR-061
/// item 4). The request for the step is durable from the import's completion
/// (``ImportDefaultsStepRequest``, written in the transaction that completes the job), so a kill
/// before the step's first commit loses nothing: at the next catalog open a pending fact without
/// a batch starts the step. A quit, a kill or a catalog close during the step leaves its batch
/// with fewer items than its frozen count (``UnfinishedImportDefaults``); it goes on **as the same
/// batch** (the batch model takes a later chunk of an existing batch when its header is
/// identical), so the step stays ONE Library undo entry. Only when this build cannot rebuild the
/// stored header exactly do the remaining photos run as a second batch. A step undone in Library
/// is not continued. The user's Cancel records the photos not reached as skipped, so a cancelled
/// step is finished. Every target gets an item (a photo changed or removed since is `skipped`),
/// so a batch always reaches its frozen count and the fact is settled. A step that cannot start
/// because another batch is running starts when that batch ends (``resumeInterrupted``).
@MainActor
@Observable
public final class LensDefaultsBatchJob {
    public enum Mode: Sendable, Hashable {
        /// A rule first, then the exact match (Apply Lens Defaults; also at import).
        case defaults
        /// One rule by ID (Re-apply to N photos).
        case rule(id: String)
        /// Each photo's own profile re-resolved (Update Lens Corrections to Current Database).
        case update
        /// Assign Lens… to the selected photos: this candidate, resolved for each photo (its own
        /// focal length and aperture unless entered).
        case assign(candidateID: String, focalMM: Double?, fNumber: Double?)
        /// ADR-083 item 3: the import-defaults step of one finished import job, for the photos that
        /// job added and that are still as imported (``ImportDefaultsScope``). `lens`: whether the
        /// lens part runs (``defaults``'s rule; off when the lens-defaults preference is off and only
        /// the camera part, ``LensDefaultsBatchJob/cameraPart``, has something to apply). `camera`
        /// (S18b, batch B1-J): whether the camera part runs (the step's recorded parts; it also needs
        /// ``LensDefaultsBatchJob/cameraPart`` to be set).
        case importDefaults(job: JobID, lens: Bool, camera: Bool = true)

        var kind: DevelopBatchKind {
            switch self {
            case .update: .lensUpdate
            case .importDefaults: .importDefaults
            case .defaults, .rule, .assign: .lensDefaults
            }
        }

        /// The lens rule of Apply Lens Defaults (a rule first, then the exact match; Remove
        /// Chromatic Aberration on), which the import-defaults step shares.
        var appliesLensDefaults: Bool {
            switch self {
            case .defaults: true
            case .importDefaults(_, let lens, _): lens
            case .rule, .update, .assign: false
            }
        }

        /// S18b (batch B1-J): whether the camera part may run in this mode.
        var asksForCamera: Bool {
            if case .importDefaults(_, _, let camera) = self { return camera }
            return false
        }

        /// The import job of the import-defaults step, or nil for every other mode.
        var importJob: JobID? {
            if case .importDefaults(let job, _, _) = self { return job }
            return nil
        }

        var isImportDefaults: Bool { importJob != nil }

        var provider: String {
            switch self {
            case .importDefaults: "defaults/import"
            case .defaults: "lens/defaults"
            case .rule: "lens/rule"
            case .update: "lens/update"
            case .assign: "lens/assign"
            }
        }
    }

    public enum Event: Sendable {
        case started(batchID: BatchID, mode: String, targets: [VariantID])
        case item(batchID: BatchID, index: Int, variantID: VariantID, status: String, reason: String?, recipeHash: SHA256Digest?, step: String?)
        case finished(batchID: BatchID, total: Int, committed: Int, cancelled: Bool, stopped: Bool)
        /// An interrupted import-defaults step goes on: `batchID` is the batch its items are added
        /// to (the interrupted batch `after` itself; another one only when its header could not
        /// be rebuilt), from item `firstIndex`.
        case resumed(batchID: BatchID, job: JobID, after: BatchID, firstIndex: Int)
    }

    /// The reasons a photo is skipped, as `SettingsSkipReason`-style tokens.
    public enum Skip: String, Sendable {
        case renderedFile = "lensRenderedFile"
        case noProfile = "lensNoProfile"
        case noRecord = "lensNoRecord"
        case notResolved = "lensNotResolved"
        /// The photo's own decoder corrects its lens (Tier B), or its decoder state is unknown now.
        case decoderCorrects = "lensDecoderCorrects"
        case notInspected = "lensNotInspected"
    }

    public private(set) var progress: DevelopBatchProgress?
    @ObservationIgnored public var onEvent: ((Event) -> Void)?
    /// The confirmed candidate IDs (app-wide preference) the matcher may use.
    @ObservationIgnored public var confirmedCandidateIDs: () -> Set<String> = { [] }
    /// The provider's own lens-correction state for a photo (its inspection); nil when it cannot be
    /// inspected now. Without this closure every RAW is treated as not corrected by its decoder
    /// (the kit: `lensCorrectionSupported = false` on the R7).
    @ObservationIgnored public var decoderLensState: (@Sendable (VariantID) async -> LensCorrectionState?)?
    /// ADR-075 item 5 (S22b × S17b): the variants among these whose sidecar stated a lens-correction
    /// setting. The import-defaults step leaves their lens settings as the sidecar wrote them
    /// (note `sidecarLensSettings` on the lens row). Nil: no photo is treated that way.
    @ObservationIgnored public var sidecarLensSettings: (@Sendable ([VariantID]) async -> Set<VariantID>)?
    /// Orchestrator decisions 2 and 4: the lens fields each photo's import-time steps stated (its
    /// sidecar, the import's preset step), per field. The import-defaults step fills only the
    /// fields they left untouched. Nil: the coarse ``sidecarLensSettings`` rule alone.
    @ObservationIgnored public var importStatedLens: (@Sendable ([VariantID]) async -> [VariantID: ImportStatedLensFields])?
    /// ADR-083 item 3, the seam for S18b: the camera part of the import-defaults step. Given the
    /// photo's recipe after the lens part, it returns the recipe with the camera's default look
    /// (or the same recipe) and, when it left the Profile row alone, that row's note. Nil: the
    /// step has its lens part only. Batch B1-J: the composition root sets it to S18b's
    /// ``ImportDefaultsCameraPart`` (S18b's own `ImportDefaultsBatchJob`, which duplicated this
    /// job's lens rule and resume code, was deleted at its integration).
    @ObservationIgnored public var cameraPart: (@Sendable (DevelopRecipe, VariantID) async -> (recipe: DevelopRecipe, note: SettingsItemNote?))?
    /// The rows the camera part may change (S18b: the Profile row), recorded in the batch's value.
    @ObservationIgnored public var cameraPartItems: [SettingsItemID] = []
    /// S18b (batch B1-J): called once before a run of the import-defaults step whose camera part
    /// runs, so the camera part freezes the camera defaults and the look catalog for that run
    /// (a change in Settings ▸ Camera Defaults during the step applies to the next step).
    @ObservationIgnored public var prepareCameraPart: (@MainActor () async -> Void)?
    /// S18b (batch B1-J): the name a look is shown under ("Faithful (matched)"), for the import
    /// summary's "N photos started with <look>". Nil, or nil for a look: its `id@version`.
    @ObservationIgnored public var lookDisplayName: (@Sendable (CameraLookReference) -> String?)?
    /// S18b (batch B1-J): the import-defaults step's own records — the import job it is for, the
    /// look the camera part selected per photo, and the note the import summary shows — beside
    /// ``onEvent`` (whose cases other consumers switch over exhaustively).
    @ObservationIgnored public var onImportDefaultsEvent: ((ImportDefaultsEvent) -> Void)?

    /// S18b (batch B1-J): what the import-defaults step reports beyond ``Event``.
    public enum ImportDefaultsEvent: Sendable {
        /// `resumedAt`: the items the batch already had when an interrupted step went on as the
        /// same batch (0: the rest of an interrupted step as a second batch; nil: a new step).
        case started(batchID: BatchID, importJob: JobID, mode: String, targets: Int, resumedAt: Int?, camera: Bool)
        /// `look`: the token (`id@version`) of the look the camera part selected for an applied
        /// photo, else nil; `lensStep` the lens part's step when it changed the photo.
        case item(batchID: BatchID, index: Int, variantID: VariantID, status: String, reason: String?, recipeHash: SHA256Digest?,
                  look: String?, lensStep: String?)
        /// `note`: "2 photos started with Faithful (matched)" (nil: none did), or for a step that
        /// went on after a restart "Import defaults finished after a restart: N photos".
        case finished(batchID: BatchID, importJob: JobID, total: Int, committed: Int, startedWithLook: Int, lookName: String?, note: String?,
                      cancelled: Bool, stopped: Bool)
    }
    @ObservationIgnored private let edits: DurableEditController
    @ObservationIgnored private let codec: any RecipeCodec
    @ObservationIgnored private let digester: any ContentDigester
    /// The photo's catalog record (its Exif lens identity and orientation) on the open catalog.
    @ObservationIgnored private let record: @Sendable (VariantID) async -> DevelopSourceRecord?
    @ObservationIgnored private let resolver: any LensCorrectionResolving
    @ObservationIgnored private var token: CancellationToken?
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The settings and the catalog reader of the last import-defaults request: what a step that
    /// follows another one (the next unfinished step, a pending fact) runs with.
    @ObservationIgnored private var followUp: (lens: Bool, camera: Bool, reader: any ImportDefaultsTargetReading)?
    /// Waits for a running batch to end, then asks again (one at a time).
    @ObservationIgnored private var deferredResume: Task<Void, Never>?

    /// A batch that goes on: the stored batch's own descriptor (nil: its header could not be
    /// rebuilt, the rest runs as a new batch) and the index of its next item.
    struct Continuation: Sendable {
        let descriptor: DevelopBatchDescriptor?
        let firstIndex: Int
        let after: BatchID
    }

    public init(edits: DurableEditController, codec: any RecipeCodec, digester: any ContentDigester,
                record: @escaping @Sendable (VariantID) async -> DevelopSourceRecord?, resolver: any LensCorrectionResolving) {
        self.edits = edits
        self.codec = codec
        self.digester = digester
        self.record = record
        self.resolver = resolver
    }

    public var isRunning: Bool { progress != nil }

    public var unavailableReason: String? {
        if progress != nil { return "Lens defaults are still being applied" }
        if edits.streamedBatch != nil { return "Another batch is still running" }
        return edits.developBlockedReason
    }

    /// The rows a batch of this mode may change (recorded in the batch's value).
    func rows(of mode: Mode) -> [SettingsItemID] {
        switch mode {
        case .defaults: [.lensProfileCorrections, .lensChromaticAberration]
        case .rule, .update, .assign: [.lensProfileCorrections]
        case .importDefaults(_, let lens, let camera):
            (lens ? [.lensProfileCorrections, .lensChromaticAberration] : []) + (camera && cameraPart != nil ? cameraPartItems : [])
        }
    }

    @discardableResult
    public func start(_ mode: Mode, targets frozen: [VariantID], scope: BatchScope) -> BatchID? {
        start(mode, targets: frozen, scope: scope, continuation: nil, reader: nil)
    }

    private func start(
        _ mode: Mode, targets frozen: [VariantID], scope: BatchScope, continuation: Continuation?, reader: (any ImportDefaultsTargetReading)?
    ) -> BatchID? {
        let targets = MetadataCommandPlanner.distinct(frozen)
        // A step with nothing to apply (lens part off and no camera part) starts no batch.
        guard unavailableReason == nil, !targets.isEmpty, targets.count <= BatchLimits.maximumTargets, !rows(of: mode).isEmpty else { return nil }
        let descriptor: DevelopBatchDescriptor
        if let stored = continuation?.descriptor {
            descriptor = stored
        } else {
            do {
                descriptor = try DevelopBatchDescriptor(
                    kind: mode.kind, items: Set(rows(of: mode)),
                    source: DevelopBatchValue.Source(kind: DevelopBatchValue.Source.autoKind, provider: mode.provider), scope: scope,
                    targetCount: targets.count, chunkCount: targets.count, allItems: false
                )
            } catch {
                return nil
            }
        }
        let token = CancellationToken()
        self.token = token
        closing = false
        progress = DevelopBatchProgress(commandID: CommandID(), batchID: descriptor.batchID, kind: mode.kind, phase: .running, total: targets.count)
        edits.setStreamedBatch(descriptor.batchID, name: mode.kind.reportName)
        edits.publishDevelopReport(nil)
        onEvent?(.started(batchID: descriptor.batchID, mode: mode.provider, targets: targets))
        if let continuation, let job = mode.importJob {
            onEvent?(.resumed(batchID: descriptor.batchID, job: job, after: continuation.after,
                              firstIndex: continuation.descriptor == nil ? 0 : continuation.firstIndex))
        }
        if let job = mode.importJob {
            onImportDefaultsEvent?(.started(batchID: descriptor.batchID, importJob: job, mode: mode.provider, targets: targets.count,
                                            resumedAt: continuation.map { $0.descriptor == nil ? 0 : $0.firstIndex },
                                            camera: rows(of: mode).contains { cameraPartItems.contains($0) }))
        }
        task = Task { [weak self] in
            await self?.run(descriptor, mode: mode, targets: targets, token: token, continuation: continuation, reader: reader)
        }
        return descriptor.batchID
    }

    /// ADR-083 item 3: the import-defaults step of one finished import job (``ImportDefaultsScope``;
    /// the signature is S18b's). An earlier step of the job that stopped goes on first. Otherwise
    /// the job's pending photos are the targets, when at least one of them is still as imported;
    /// when none is, nothing starts and the job's durable fact is settled. Nil also when a batch
    /// cannot start now: the fact stays pending and the step starts when the running batch ends.
    /// `camera` (S18b, batch B1-J): whether the camera part runs (Settings ▸ Camera Defaults has a
    /// look for a camera); it is recorded in the job's fact with the lens part.
    @discardableResult
    public func startImportDefaults(job: JobID, lens: Bool, camera: Bool = true, reader: any ImportDefaultsTargetReading) async -> BatchID? {
        followUp = (lens, camera, reader)
        let steps = reader as? any ImportDefaultsStepStore
        if let unfinished = (try? await reader.unfinishedImportDefaults())?.first(where: { $0.importJob == job }) {
            if let batch = await resume(unfinished, lens: lens, camera: camera, reader: reader) { return batch }
            deferUntilIdle()
            return nil
        }
        let mode = Mode.importDefaults(job: job, lens: lens, camera: camera)
        guard let pending = try? await reader.importDefaultsPending(importedBy: job), pending.untouchedCount > 0, !rows(of: mode).isEmpty else {
            // Nothing to do for this job (it added nothing the step may change, or the settings make the step a no-op).
            _ = try? await steps?.settleImportDefaultsStep(job: job)
            return nil
        }
        // A job that never completed (cancelled after it added photos) has no fact yet: the step records it first.
        if let parts = ImportDefaultsParts(lens: lens, camera: camera && cameraPart != nil) {
            try? await steps?.recordImportDefaultsStep(job: job, parts: parts)
        }
        guard let batch = start(mode, targets: pending.variants, scope: .selection, continuation: nil, reader: reader) else {
            deferUntilIdle()
            return nil
        }
        return batch
    }

    /// At catalog open (and after a batch that was in the way): an interrupted import-defaults step
    /// goes on, the oldest first; then every import job whose step is recorded pending and has no
    /// batch yet starts its step. One step at a time: the next follows when it ends. `lens` is the
    /// preference now (`camera` the camera defaults now); a step that is continued or was recorded
    /// pending keeps its own parts. Returns the batch that is now running, or nil.
    @discardableResult
    public func resumeInterrupted(lens: Bool, camera: Bool = true, reader: any ImportDefaultsTargetReading) async -> BatchID? {
        followUp = (lens, camera, reader)
        // Launch recovery first (ADR-040 item 2): no batch starts while unfinished edits are restored.
        await edits.waitUntilReady()
        var waiting = false
        for step in (try? await reader.unfinishedImportDefaults()) ?? [] {
            if let batch = await resume(step, lens: lens, camera: camera, reader: reader) { return batch }
            waiting = waiting || unavailableReason != nil
        }
        if let steps = reader as? any ImportDefaultsStepStore {
            for request in (try? await steps.pendingImportDefaultsSteps()) ?? [] {
                // Settled when nothing is left to do (also a step that was undone in Library: it is not continued).
                if let state = try? await steps.settleImportDefaultsStep(job: request.importJob), state != .pending { continue }
                guard unavailableReason == nil else {
                    waiting = true
                    break
                }
                guard let pending = try? await reader.importDefaultsPending(importedBy: request.importJob), pending.untouchedCount > 0 else { continue }
                // The fact's own parts (S18b: `request.parts.camera` — a fact written without the camera part never gets it).
                let mode = Mode.importDefaults(job: request.importJob, lens: request.parts.lens, camera: request.parts.camera)
                if let batch = start(mode, targets: pending.variants, scope: .selection, continuation: nil, reader: reader) { return batch }
            }
        }
        if waiting { deferUntilIdle() }
        return nil
    }

    /// A step that could not start because another batch is running starts when that batch ends
    /// (not at the next catalog open). One waiter at a time; it ends with the catalog.
    private func deferUntilIdle() {
        guard deferredResume == nil, let followUp, !closing else { return }
        deferredResume = Task { [weak self] in
            while let self, !Task.isCancelled, self.unavailableReason != nil {
                guard self.edits.isDevelopBatchRunning || self.progress != nil else { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard let self, !Task.isCancelled else { return }
            self.deferredResume = nil
            guard self.unavailableReason == nil else { return }
            await self.resumeInterrupted(lens: followUp.lens, camera: followUp.camera, reader: followUp.reader)
        }
    }

    /// The stored batch's descriptor rebuilt by this build, or nil when it would not be identical
    /// to the stored row (the store refuses a later chunk whose header differs from its batch).
    nonisolated static func continuationDescriptor(_ unfinished: UnfinishedImportDefaults) -> DevelopBatchDescriptor? {
        guard let value = try? CanonicalJSON.decode(DevelopBatchValue.self, from: Data(unfinished.value.utf8)),
              let descriptor = try? DevelopBatchDescriptor(
                  batchID: unfinished.batchID, kind: .importDefaults, items: Set(value.items), source: value.source, scope: unfinished.scope,
                  targetCount: unfinished.targetCount, chunkCount: unfinished.chunkCount, allItems: false
              ),
              descriptor.value == unfinished.value, descriptor.label == unfinished.label, unfinished.chunkCount == unfinished.targetCount
        else { return nil }
        return descriptor
    }

    /// Continues one interrupted step: the job's pending photos become the next items of its batch
    /// (at most as many as the batch still lacks). Nil when nothing is pending or a batch cannot
    /// start now.
    private func resume(_ unfinished: UnfinishedImportDefaults, lens: Bool, camera: Bool, reader: any ImportDefaultsTargetReading) async -> BatchID? {
        let missing = unfinished.targetCount - unfinished.itemCount
        guard missing > 0, unavailableReason == nil,
              let pending = try? await reader.importDefaultsPending(importedBy: unfinished.importJob), !pending.variants.isEmpty
        else { return nil }
        if let descriptor = Self.continuationDescriptor(unfinished) {
            // The step goes on as it was frozen: the lens part runs when the batch recorded the lens row, the
            // camera part when it recorded the camera part's rows (S18b: the Profile row).
            let mode = Mode.importDefaults(job: unfinished.importJob, lens: descriptor.items.contains(.lensProfileCorrections),
                                           camera: !cameraPartItems.isEmpty && cameraPartItems.allSatisfy { descriptor.items.contains($0) })
            return start(mode, targets: Array(pending.variants.prefix(missing)), scope: unfinished.scope,
                         continuation: Continuation(descriptor: descriptor, firstIndex: unfinished.itemCount, after: unfinished.batchID), reader: reader)
        }
        // Another build wrote the batch and its header cannot be rebuilt here: the rest runs as a second batch.
        guard pending.untouchedCount > 0 else { return nil }
        return start(.importDefaults(job: unfinished.importJob, lens: lens, camera: camera), targets: pending.variants, scope: .selection,
                     continuation: Continuation(descriptor: nil, firstIndex: 0, after: unfinished.batchID), reader: reader)
    }

    public func cancel() {
        guard let token, progress != nil else { return }
        token.cancel()
        progress?.phase = .cancelling
    }

    public func stopForClose() async {
        deferredResume?.cancel()
        deferredResume = nil
        followUp = nil
        guard progress != nil else { return }
        closing = true
        token?.cancel()
        await task?.value
    }

    private func run(
        _ descriptor: DevelopBatchDescriptor, mode: Mode, targets: [VariantID], token: CancellationToken,
        continuation: Continuation? = nil, reader: (any ImportDefaultsTargetReading)? = nil
    ) async {
        var committed: [BatchItemOutcome] = []
        var stopped = false
        // A continued batch adds its items after the ones it has; a new batch announces its targets with its first.
        let firstIndex = continuation?.descriptor == nil ? 0 : (continuation?.firstIndex ?? 0)
        let announces = continuation?.descriptor == nil
        /// The offset in `targets` of the first target without a committed item.
        var next = 0
        // ADR-075 item 5: read once per run (the import wrote the sidecar rows before it finished).
        var sidecarLens: Set<VariantID> = []
        if mode.isImportDefaults, let sidecarLensSettings { sidecarLens = await sidecarLensSettings(targets) }
        var statedLens: [VariantID: ImportStatedLensFields]? = nil
        if mode.isImportDefaults, let importStatedLens { statedLens = await importStatedLens(targets) }
        // S18b (batch B1-J): the camera part freezes the camera defaults and the look catalog for this run;
        // the import summary counts the photos that started with a look, per look name.
        let runsCamera = mode.isImportDefaults && rows(of: mode).contains { cameraPartItems.contains($0) }
        if runsCamera { await prepareCameraPart?() }
        var startedByLook: [String: Int] = [:]
        var startedWithLook = 0
        var lastLookName: String?
        // The photos removed from the catalog since the targets were frozen: re-read every read
        // window; such a photo gets a skipped item (it is never changed, and the batch still
        // reaches its frozen count). The head identity is checked on each photo's settled head in
        // `plan`, and the commit refuses a head that moved after that (`basedOn`).
        var removed: Set<VariantID> = []
        // Batch B1-I: the photos whose import-time state came from a Lightroom catalog import (same read).
        var fromLightroom: Set<VariantID> = []
        for (offset, variant) in targets.enumerated() {
            let index = firstIndex + offset
            if token.isCancelled { break }
            if let job = mode.importJob, let reader, offset % DevelopBatchLimits.readWindow == 0 {
                let pending = try? await reader.importDefaultsPending(importedBy: job)
                removed = pending?.removed ?? removed
                fromLightroom = pending?.importedFromLightroom ?? fromLightroom
            }
            guard let head = await edits.settledDevelopHead(for: variant) else {
                stopped = true
                break
            }
            let (item, step, look) = await plan(head, mode: mode, sidecarStatesLens: sidecarLens.contains(variant), removed: removed.contains(variant),
                                                stated: statedLens.map { $0[variant] ?? ImportStatedLensFields() },
                                                importedFromLightroom: fromLightroom.contains(variant))
            if token.isCancelled { break }
            let outcomes = await edits.commitDevelopItems(
                descriptor, items: [(itemIndex: index, variantID: variant)], firstChunkIndex: index,
                planner: PrecomputedChunkPlanner(items: [variant: item]), announcing: announces && offset == 0 ? targets : nil,
                final: index == descriptor.targetCount - 1
            )
            guard let outcomes else {
                stopped = true
                break
            }
            committed += outcomes
            next = offset + 1
            progress?.add(outcomes)
            for outcome in outcomes {
                onEvent?(.item(batchID: descriptor.batchID, index: outcome.itemIndex, variantID: outcome.variantID, status: outcome.status.rawValue,
                               reason: outcome.reason, recipeHash: outcome.recipeHash, step: step?.rawValue))
                let applied = outcome.status == .applied
                if applied, let look {
                    let name = lookDisplayName?(look) ?? look.token
                    startedByLook[name, default: 0] += 1
                    startedWithLook += 1
                    lastLookName = name
                }
                if mode.isImportDefaults {
                    onImportDefaultsEvent?(.item(batchID: descriptor.batchID, index: outcome.itemIndex, variantID: outcome.variantID,
                                                 status: outcome.status.rawValue, reason: outcome.reason, recipeHash: outcome.recipeHash,
                                                 look: applied ? look?.token : nil, lensStep: applied ? step?.rawValue : nil))
                }
            }
        }
        let cancelled = token.isCancelled
        // The user's Cancel of an import-defaults step is made durable with the batch's own rows:
        // the photos it had not reached are recorded `skipped: cancelled` (no photo is read or
        // touched), so the batch reaches its frozen count and the step is finished. A stop for a
        // catalog close or a quit records nothing: that step goes on at the next open. A step
        // cancelled before its first item has no batch and nothing to record.
        if cancelled, !closing, !stopped, mode.isImportDefaults, firstIndex + next > 0 {
            while next < targets.count, !closing {
                let index = firstIndex + next
                let outcomes = await edits.commitDevelopItems(
                    descriptor, items: [(itemIndex: index, variantID: targets[next])], firstChunkIndex: index,
                    planner: CancelledChunkPlanner(), announcing: nil, final: index == descriptor.targetCount - 1
                )
                guard let outcomes else {
                    stopped = true
                    break
                }
                committed += outcomes
                next += 1
                progress?.add(outcomes)
                for outcome in outcomes {
                    onEvent?(.item(batchID: descriptor.batchID, index: outcome.itemIndex, variantID: outcome.variantID, status: outcome.status.rawValue,
                                   reason: outcome.reason, recipeHash: outcome.recipeHash, step: nil))
                }
            }
        }
        let report = DevelopBatchReport(batchID: descriptor.batchID, kind: mode.kind, label: descriptor.label, total: targets.count, items: committed,
                                        cancelled: cancelled, stopped: stopped && !cancelled)
        progress = nil
        self.token = nil
        task = nil
        edits.setStreamedBatch(nil)
        if !closing { edits.publishDevelopReport(report) }
        onEvent?(.finished(batchID: descriptor.batchID, total: targets.count, committed: committed.count, cancelled: cancelled, stopped: stopped))
        if let job = mode.importJob {
            // S18b (ADR-083 addendum item 2): a step that went on after a restart says so, with the photos that got
            // their defaults now (a continuation that was itself stopped says nothing: it goes on at the next open);
            // a new step names the photos that started with a look (nothing when none did).
            let note: String? = continuation != nil
                ? (stopped || cancelled ? nil : CameraLookText.importDefaultsResumed(count: committed.filter { $0.status == .applied }.count))
                : ImportDefaultsScope.note(startedWith: startedByLook)
            onImportDefaultsEvent?(.finished(batchID: descriptor.batchID, importJob: job, total: targets.count, committed: committed.count,
                                             startedWithLook: startedWithLook, lookName: lastLookName, note: note, cancelled: cancelled,
                                             stopped: stopped))
        }
        // A step that reached every target: its job's fact is settled when nothing is left for the
        // job; then the next unfinished step or pending fact follows (also the photos a retried
        // job added since). A stopped step is not followed here: it goes on at the next open.
        if let job = mode.importJob, next == targets.count, !stopped, !closing, let reader {
            _ = try? await (reader as? any ImportDefaultsStepStore)?.settleImportDefaultsStep(job: job)
            if let followUp {
                Task { [weak self] in
                    guard let self else { return }
                    await self.resumeInterrupted(lens: followUp.lens, camera: followUp.camera, reader: followUp.reader)
                }
            }
        }
    }

    /// One photo's outcome before its commit: its lens resolved for it, merged into its own head;
    /// in the import-defaults step followed by the camera part (S18b) in the same recipe. The third
    /// value is the look the camera part selected for this photo (nil: it left the profile alone).
    private func plan(
        _ head: DevelopHead, mode: Mode, sidecarStatesLens: Bool = false, removed: Bool = false, stated: ImportStatedLensFields? = nil,
        importedFromLightroom: Bool = false
    ) async -> (PrecomputedChunkPlanner.Item, LensAssignStep?, CameraLookReference?) {
        func skip(_ reason: String) -> (PrecomputedChunkPlanner.Item, LensAssignStep?, CameraLookReference?) {
            (PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: .skip(reason: reason)), nil, nil)
        }
        // The import-defaults step is made on a photo that is still exactly as imported, checked on
        // the settled head right before its commit: a photo removed from the catalog since, or one
        // that has moved on (the user's edit, a Reset), gets a skipped item and is never changed.
        if mode.isImportDefaults, removed { return skip(ImportDefaultsScope.removedReason) }
        // Batch B1-I (ADR-083, ADR-072): a photo whose develop state is Lightroom's is never given the lens
        // or camera defaults on top of it, whether or not it was edited since.
        if mode.isImportDefaults, importedFromLightroom { return skip(ImportDefaultsScope.importedFromLightroomReason) }
        if mode.isImportDefaults, !ImportDefaultsScope.isUntouched(head) { return skip(ImportDefaultsScope.editedSinceImportReason) }
        let recipe: DevelopRecipe
        do {
            recipe = try codec.decode(head.recipe, ownerAssetID: head.assetID, context: .read)
        } catch {
            return skip(SettingsChunkPlanner.needsNewerBuild(error) ? SettingsSkipReason.destinationNeedsNewerBuild.rawValue
                : SettingsSkipReason.destinationUnreadable.rawValue)
        }
        let lens = await lensPart(recipe, head: head, mode: mode, sidecarStatesLens: sidecarStatesLens, stated: stated)
        if let reason = lens.stop { return skip(reason) }
        var merged = lens.recipe
        var notes = lens.notes
        // ADR-083 item 3: the camera part, in the same revision (S18b sets it; nil: lens part only).
        var cameraNote: SettingsItemNote?
        var look: CameraLookReference?
        if mode.isImportDefaults, mode.asksForCamera, let cameraPart {
            let camera = await cameraPart(merged, head.variantID)
            if camera.recipe.cameraLook != merged.cameraLook { look = camera.recipe.cameraLook.look }
            merged = camera.recipe
            if let note = camera.note {
                notes.append(note)
                cameraNote = note
            }
        }
        if merged == recipe {
            // Nothing to write: the lens part's own reason when it was skipped; with the lens part off,
            // the camera part's reason (S18b: "no camera default is set for this camera"); else unchanged.
            if let reason = lens.skipped { return skip(reason) }
            if case .importDefaults(_, false, _) = mode, let cameraNote { return skip(cameraNote.reason) }
            return (PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: .unchanged, notes: notes.map(\.description)), lens.step, nil)
        }
        let plan = await SettingsChunkPlanner.finish(itemIndex: 0, recipe: merged.upgradedToCurrentGraph(), head: head, notes: notes, codec: codec,
                                                     digester: digester, pins: edits.pinResolver)
        return (PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: plan.outcome, notes: plan.notes), lens.step ?? (lens.skipped != nil ? .defaults : nil),
                look)
    }

    /// What the lens part made of one photo's recipe.
    private struct LensPart {
        /// The recipe after the lens part (the input recipe when nothing changed).
        var recipe: DevelopRecipe
        /// Notes on rows the lens part left alone (the profile row with its reason).
        var notes: [SettingsItemNote] = []
        var step: LensAssignStep?
        /// The reason the profile part was skipped (the Remove Chromatic Aberration default may still
        /// have been applied); nil when the profile part ran.
        var skipped: String?
        /// A reason that stops the whole item (nothing may be written for this photo now).
        var stop: String?
    }

    /// The lens part: a rule or the exact match resolved for this photo and, in Apply Lens Defaults
    /// and the import-defaults step, Remove Chromatic Aberration on for a photo that holds no choice.
    private func lensPart(
        _ recipe: DevelopRecipe, head: DevelopHead, mode: Mode, sidecarStatesLens: Bool, stated: ImportStatedLensFields? = nil
    ) async -> LensPart {
        // The import-defaults step with its lens part off (the preference): the camera part only.
        if case .importDefaults(_, false, _) = mode { return LensPart(recipe: recipe) }
        let kept = LensPart(recipe: recipe, notes: [SettingsItemNote(item: .lensProfileCorrections, reason: SidecarLensRule.skipReason)],
                            skipped: SidecarLensRule.skipReason)
        // Orchestrator decisions 2 and 4 (amend ADR-075 item 5): a field an import-time step stated
        // (the sidecar, the import's preset) wins; the default fills only what they left untouched.
        // Without per-field records (`importStatedLens` not set) a sidecar that states any lens
        // setting keeps all of them, as before.
        let fields: ImportStatedLensFields
        if let stated {
            fields = stated
        } else if sidecarStatesLens {
            return kept
        } else {
            fields = ImportStatedLensFields()
        }
        // The switch was stated. Off: nothing is assigned. On without a profile (a sidecar's or a
        // preset's `LensProfileEnable` names no profile of ours): the photo gets its own matched
        // profile below and keeps the stated switch and amounts.
        let fillsProfileOnly = fields.enable
        if fillsProfileOnly, !(recipe.lensProfile.enabled && recipe.lensProfile.profile == nil), fields.chromaticAberration || !mode.appliesLensDefaults {
            return kept
        }
        // S17c: Apply Lens Defaults also switches Remove Chromatic Aberration on (pending: each photo's
        // own estimate is made in Develop or at export), unless the photo already holds a choice or an
        // import-time step stated one.
        let withCA = mode.appliesLensDefaults && !fields.chromaticAberration ? LensCADefaults.applied(to: recipe) : recipe
        // The CA switch alone, when the profile part is skipped for `reason`.
        func caOnly(_ reason: String) -> LensPart {
            LensPart(recipe: withCA, notes: withCA != recipe || fillsProfileOnly ? [SettingsItemNote(item: .lensProfileCorrections, reason: reason)] : [],
                     step: withCA != recipe ? .defaults : nil, skipped: reason)
        }
        if fillsProfileOnly, !(recipe.lensProfile.enabled && recipe.lensProfile.profile == nil) { return caOnly(SidecarLensRule.skipReason) }
        // A rendered file may have been corrected by its camera: never corrected twice (section 7).
        if recipe.providerConfig.isRendered { return caOnly(Skip.renderedFile.rawValue) }
        // ADR-101.4: per component, the built-in correction or the profile. The state the photo decodes with (its
        // recorded built-in correction — a Sony E/FE file records off, so its profile applies normally — else the
        // decoder's default) says which components the built-in correction covers (distortion and lateral CA); the
        // profile is assigned without them, so its vignetting still applies.
        var covered: Set<LensComponent> = []
        if mode != .update || recipe.lensProfile.enabled, let decoderLensState {
            guard let state = await decoderLensState(head.variantID) else {
                // Unknown now: the import-defaults step still applies its other parts; a lens batch waits.
                return mode.isImportDefaults ? caOnly(Skip.notInspected.rawValue) : LensPart(recipe: recipe, stop: Skip.notInspected.rawValue)
            }
            covered = BuiltInLensProfileRule.covered(decoder: state, recorded: recipe.providerConfig.builtInLensCorrection)
        }
        guard let record = await self.record(head.variantID) else {
            return mode.isImportDefaults ? caOnly(Skip.noRecord.rawValue) : LensPart(recipe: recipe, stop: Skip.noRecord.rawValue)
        }
        let orientation = ExifOrientation(normalizing: record.orientation)
        let requestMode: LensAssignmentMode
        switch mode {
        case .defaults, .importDefaults: requestMode = .defaults
        case .rule(let id): requestMode = .rule(id: id)
        case .assign(let id, let focal, let fNumber): requestMode = .candidate(id: id, focalMM: focal, fNumber: fNumber, distanceM: nil)
        case .update:
            guard recipe.lensProfile.profile != nil else { return LensPart(recipe: recipe, stop: Skip.noProfile.rawValue) }
            requestMode = .reresolve(recipe.lensProfile, fNumber: nil, focalMM: nil)
        }
        let result = await resolver.assignment(for: LensAssignmentRequest(
            shot: record.lensShot, orientation: orientation, confirmedCandidateIDs: confirmedCandidateIDs(), mode: requestMode
        ))
        guard case .assigned(let resolved, let step) = result else {
            // The stated switch stays stored; the item says that no profile of ours matches.
            return caOnly(fillsProfileOnly ? SidecarLensRule.profileUnavailableReason : Skip.noProfile.rawValue)
        }
        // Nothing of the profile is left once the built-in correction's components are removed (no vignetting
        // data): the photo keeps its look, and the item says that its decoder corrects the lens.
        guard let assignment = BuiltInLensProfileRule.profilePart(resolved, covered: covered) else { return caOnly(Skip.decoderCorrects.rawValue) }
        // A stated switch (and its amounts) is kept; otherwise Lens Defaults turns the corrections on.
        let enable: Bool? = fillsProfileOnly || step == .update ? nil : true
        return LensPart(recipe: withCA.with(lensProfile: recipe.lensProfile.with(assignment, enable: enable)), step: step)
    }
}

/// S17b: the per-photo lens commands of Develop (the panel's Enable switch, Assign Lens…, the
/// aperture field). Each builds one `edit.lens` patch from the predicted head and a resolution.
public enum LensCommands {
    /// The patch of an assignment result, or nil when nothing was assigned (the reason is shown).
    public static func patch(for result: LensAssignmentResult, source: GeometrySourceSize?) -> EditPatch? {
        guard case .assigned(let assignment, let step) = result else { return nil }
        return .lens(.assign(assignment, step, source: source))
    }

    /// Enable Profile Corrections.
    public static func setEnabled(_ on: Bool, source: GeometrySourceSize?) -> EditPatch {
        .lens(.setEnabled(on, source: source))
    }

    /// S17c: Remove Chromatic Aberration, with the photo's estimate when Develop already has it.
    public static func setRemoveChromaticAberration(_ on: Bool, estimate: CAAutoResolution?) -> EditPatch {
        .lens(.setCAAuto(on, estimate: on ? estimate : nil))
    }

    /// Parses an aperture the user typed ("1.2", "f/1.2", "F1.2"); nil when it is not a usable f-number.
    public static func fNumber(from text: String) -> Double? {
        var trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        if trimmed.hasPrefix("f/") { trimmed.removeFirst(2) } else if trimmed.hasPrefix("f") { trimmed.removeFirst() }
        guard let value = Double(trimmed), value.isFinite, LensValueLimits.fNumberRange.contains(value) else { return nil }
        return (value * 100).rounded() / 100
    }
}

/// S17b: the app's ``LensRecipeResolving`` for Paste and Sync: the copied assignment re-resolved
/// for the destination photo (its catalog record gives the camera and orientation).
public final class LensRecipeResolver: LensRecipeResolving, @unchecked Sendable {
    private let record: @Sendable (VariantID) async -> DevelopSourceRecord?
    private let resolver: any LensCorrectionResolving

    public init(record: @escaping @Sendable (VariantID) async -> DevelopSourceRecord?, resolver: any LensCorrectionResolving) {
        self.record = record
        self.resolver = resolver
    }

    public func reresolved(_ recipe: DevelopRecipe, for variant: VariantID) async -> DevelopRecipe? {
        guard recipe.lensProfile.profile != nil, let record = await record(variant) else { return nil }
        let result = await resolver.assignment(for: LensAssignmentRequest(
            shot: record.lensShot, orientation: ExifOrientation(normalizing: record.orientation),
            mode: .reresolve(recipe.lensProfile, fNumber: nil, focalMM: nil)
        ))
        guard case .assigned(let assignment, _) = result else { return nil }
        return recipe.with(lensProfile: recipe.lensProfile.with(assignment, enable: nil))
    }
}

/// S17c: Remove Chromatic Aberration in Apply Lens Defaults (and the import-time run): on, estimate
/// pending, for a photo that holds no `caAuto` yet; a photo's own choice (on or off) is kept.
public enum LensCADefaults {
    public static func applied(to recipe: DevelopRecipe) -> DevelopRecipe {
        recipe.caAuto.isRecipeIdentity ? recipe.with(caAuto: .defaultForNewPhotos) : recipe
    }
}

/// **The scope of the one import-defaults step** (ADR-083 item 3; orchestrator rules 2026-10-11). One
/// rule for the lens part and the camera part:
///
/// 1. **The finished import's own photos.** The targets are the photos import job J added that the
///    step has not reached (`ImportDefaultsTargetReading.importDefaultsPending(importedBy:)`); a
///    job that added nothing starts no batch, and a photo of an earlier import is never a target.
/// 2. **Still exactly as imported.** A photo is changed only while its head revision **is** its
///    baseline revision (identity: a later revision that restores the baseline's bytes — a Reset,
///    the user removing the default — never gets the default again) and it is not removed, checked
///    on the settled head right before the photo's commit (``isUntouched(_:)``). Any other target
///    gets a `skipped` item (``editedSinceImportReason``, ``removedReason``) and is never changed.
/// 3. **Once per photo.** A photo is in at most one item of an import-defaults batch, ever.
///
/// Consequences: an import that adds nothing does nothing; a default the user removed is never
/// applied again; nothing is applied twice; a job that finishes twice (Retry Failed, a resumed
/// job) reaches only the photos it had not reached; every batch reaches its frozen count.
/// (S18b's branch declares this type with the same members plus its import note; that copy
/// becomes an extension at its integration.)
public enum ImportDefaultsScope {
    /// The skip reason of a photo that is no longer exactly as imported.
    public static let editedSinceImportReason = "importDefaultsEditedSinceImport"
    /// The skip reason of a photo that was removed from the catalog before the step reached it.
    public static let removedReason = "importDefaultsPhotoRemoved"
    /// The skip reason of a photo whose import-time state came from a Lightroom catalog import
    /// (batch B1-I): its develop state is Lightroom's; Reset returns to it (ADR-072 for virtual
    /// copies) and Reset to Defaults to neutral. The durable fact of a Lightroom import job is
    /// `notNeeded` from its first transaction, so no step is ever started for such a job.
    public static let importedFromLightroomReason = "importedFromLightroom"

    /// The batch report's words for the step's own reasons (nil for a token it does not own).
    public static func text(for reason: String) -> String? {
        switch reason {
        case editedSinceImportReason: "developed since import; the import defaults were not applied over it"
        case removedReason: "removed from the catalog before the import defaults reached it"
        default: nil
        }
    }

    /// True while the photo is exactly as its import left it. The revision identity is the rule;
    /// the bytes are compared as well so a damaged history (no baseline, or a head that claims to
    /// be the baseline with other bytes) is never treated as untouched.
    ///
    /// Orchestrator decision 4 (corrected 2026-10-12): "as imported" is the **import state** — the
    /// baseline (with a sidecar's settings), then the import's own preset and metadata steps, with
    /// **no develop-changing user command standing since**. Flags, ratings, colour labels,
    /// keywords, title and caption do not count (people rate while the step runs); a Develop edit,
    /// a develop batch (a Library rotate or flip is one) and a decoder upgrade do; an edit that was
    /// undone does not. The catalog says so from the commands' own records
    /// (``DevelopHead/asImported``); the step is then made on top of whatever kept the state.
    public static func isUntouched(_ head: DevelopHead) -> Bool {
        if let asImported = head.asImported { return asImported }
        guard let baseline = head.baselineRevision, let bytes = head.baselineRecipe else { return false }
        return head.head == baseline && head.recipe == bytes
    }
}

/// ADR-083 item 4 (batch B1-H): reads each photo's recorded import-defaults step from the open catalog for Reset. The
/// composition root supplies the lookup (the catalog store changes with the open catalog); a catalog without the
/// batch tables, or no open catalog, has no such step and Reset goes to the import baseline. (S18b's branch
/// declares the same type; that copy is deleted at its integration.)
public final class ImportDefaultsBaselineReader: ImportDefaultsBaselineReading, @unchecked Sendable {
    private let read: @Sendable ([VariantID]) async throws -> [VariantID: Data]

    public init(read: @escaping @Sendable ([VariantID]) async throws -> [VariantID: Data]) {
        self.read = read
    }

    public func importDefaultsRecipes(for variants: [VariantID]) async throws -> [VariantID: Data] {
        try await read(variants)
    }
}
