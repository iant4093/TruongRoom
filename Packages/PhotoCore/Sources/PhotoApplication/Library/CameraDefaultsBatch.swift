import Foundation
import Observation
import PhotoContracts
import PhotoDomain

// S18b (S18 brief section 6; ADR-083 item 3, which amends ADR-073), as integrated in batch B1-J.
//
// **The camera part of the one import-defaults step.** After an import the camera's default look
// is applied in the batch's single `develop.importDefaults` step ("Apply Import Defaults", one
// Library undo step, one history step per photo "Import Defaults"), which `LensDefaultsBatchJob`
// runs with its lens part. That job owns the scope (``ImportDefaultsScope``: the photos the
// finished job added that are still in their import state), the durable fact, the resume as the
// same batch, the Lightroom skip and Reset (ADR-083 item 4). S18b supplies only the camera part,
// ``ImportDefaultsCameraPart``, through the job's seam `cameraPart` / `cameraPartItems =
// [.cameraProfile]`. (S18b's own `ImportDefaultsBatchJob`, which repeated the lens rule and the
// resume code, its contract types and its catalog reads were deleted at the integration.)
//
// **Apply Camera Default to Selected** (`develop.cameraDefaults`, step "Camera Default") stays its
// own Library batch over a frozen selection: ``CameraDefaultsBatchJob``, the camera part only.

extension ImportDefaultsScope {
    /// "2 photos started with Faithful (matched)" for the import report, one clause per look in
    /// name order; nil when no photo started with a look (the report then says nothing).
    public static func note(startedWith counts: [String: Int]) -> String? {
        let clauses = counts.filter { $0.value > 0 }.sorted { $0.key < $1.key }.map { CameraLookText.importReport(count: $0.value, lookName: $0.key) }
        return clauses.isEmpty ? nil : clauses.joined(separator: " · ")
    }
}

/// What the camera part decided for one photo.
public struct CameraPartDecision: Sendable {
    /// The recipe with the default look selected, or the input recipe.
    public let recipe: DevelopRecipe
    /// The look selected (nil: the profile was left alone).
    public let look: CameraLookDescriptor?
    /// Why the profile was left alone (a `CameraDefaultDecision` reason or a
    /// `CameraLookInapplicableReason` token); nil when a look was selected or the photo already had it.
    public let reason: String?
}

/// The camera part: a look is selected only when it applies to the photo (its own make and
/// model, provider and source kind; ADR-083 addendum item 5); a photo that already has that look
/// is unchanged; nothing is substituted.
public enum CameraPartRule {
    public static func decide(_ recipe: DevelopRecipe, record: DevelopSourceRecord?, defaults: CameraDefaults,
                              catalog: CameraLookCatalogSnapshot) -> CameraPartDecision {
        guard let record else { return CameraPartDecision(recipe: recipe, look: nil, reason: CameraDefaultDecision.noRecordReason) }
        switch CameraDefaultsPlanner.decision(defaults: defaults, looks: catalog.looks, make: record.make, model: record.model,
                                              providerID: recipe.providerConfig.providerID, isRendered: recipe.providerConfig.isRendered) {
        case .apply(let descriptor):
            let looked = recipe.with(cameraLook: CameraLookValues(look: descriptor.reference))
            return CameraPartDecision(recipe: looked, look: looked == recipe ? nil : descriptor, reason: nil)
        case .noDefault:
            return CameraPartDecision(recipe: recipe, look: nil, reason: CameraDefaultDecision.noDefaultReason)
        case .unavailable(let reason):
            return CameraPartDecision(recipe: recipe, look: nil, reason: reason)
        }
    }

    /// Whether these defaults ask for the camera part at all (a look set for some camera, or new
    /// photos starting with their camera's look by default, U18-8: off).
    public static func isWanted(_ defaults: CameraDefaults) -> Bool {
        CameraLookText.newPhotosStartWithLookByDefault || defaults.entries.contains { $0.lookID != nil }
    }
}

/// **The camera part of the import-defaults step** (batch B1-J). `LensDefaultsBatchJob` calls
/// ``prepare(_:)`` once before a run (the camera defaults and the look catalog are frozen for that
/// run, as S18b froze them per batch) and ``apply(_:to:)`` for each photo, after the lens part,
/// in the same recipe.
///
/// **Field precedence** (orchestrator decision 4 of batch B1-H, extended to the Profile row): a
/// camera profile stated by an import-time step — a sidecar or the import's preset — wins; the
/// default fills the Profile row only when no import-time step stated it. A look already in the
/// import state is such a statement. An explicit "Apple native" from a sidecar or preset is
/// stated through ``importStatedProfile``, the seam S18c fills when it maps `crs:CameraProfile`
/// and `crs:Look` (FT-241, FT-243) and the Profile row of native presets; until then nothing at
/// import can state it, and the seam is nil.
public final class ImportDefaultsCameraPart: @unchecked Sendable {
    private let record: @Sendable (VariantID) async -> DevelopSourceRecord?
    private let looks: any CameraLookCatalogProviding
    private let lock = NSLock()
    private var frozen: (defaults: CameraDefaults, catalog: CameraLookCatalogSnapshot)?
    /// S18c's seam: whether an import-time step of the photo stated its profile (nil: none can yet).
    public var importStatedProfile: (@Sendable (VariantID) async -> Bool)?

    /// The skip note of a Profile row an import-time step stated.
    public static let statedAtImportReason = CameraDefaultDecision.statedAtImportReason

    public init(record: @escaping @Sendable (VariantID) async -> DevelopSourceRecord?, looks: any CameraLookCatalogProviding) {
        self.record = record
        self.looks = looks
    }

    /// Freezes the camera defaults and the look catalog for the next run of the step.
    public func prepare(_ defaults: CameraDefaults) async {
        let catalog = await looks.catalog()
        lock.withLock { frozen = (defaults, catalog) }
    }

    /// The camera part for one photo: the recipe with its camera's default look, or the same
    /// recipe and the Profile row's note.
    public func apply(_ recipe: DevelopRecipe, to variant: VariantID) async -> (recipe: DevelopRecipe, note: SettingsItemNote?) {
        let snapshot = lock.withLock { frozen }
        if recipe.cameraLook.look != nil { return (recipe, CameraLookSettingsRows.note(reason: Self.statedAtImportReason)) }
        if let importStatedProfile, await importStatedProfile(variant) { return (recipe, CameraLookSettingsRows.note(reason: Self.statedAtImportReason)) }
        guard let snapshot else { return (recipe, CameraLookSettingsRows.note(reason: CameraDefaultDecision.noDefaultReason)) }
        let decision = CameraPartRule.decide(recipe, record: await record(variant), defaults: snapshot.defaults, catalog: snapshot.catalog)
        return (decision.recipe, decision.reason.map { CameraLookSettingsRows.note(reason: $0) })
    }

    /// The name a look is shown under, from the frozen catalog (nil: not in it).
    public func displayName(of reference: CameraLookReference) -> String? {
        lock.withLock { frozen }?.catalog.looks.first { $0.reference == reference }?.displayName
    }
}

/// "Apply Camera Default to Selected" (S18b): **one** undoable Library batch over a frozen
/// selection (`develop.cameraDefaults`), **one history step per photo** ("Camera Default"), each
/// photo given its own camera's default look or skipped with the reason (no default for this
/// camera, a rendered file, a look this copy does not have, no catalog record, an unreadable
/// recipe); conflict when the photo changed between its plan and its commit. Built like
/// `LensDefaultsBatchJob` (one item per chunk of a streamed batch); cancel stops before the next
/// photo; each item is one transaction, so a kill leaves whole steps (not resumed: ADR-061 item 4).
@MainActor
@Observable
public final class CameraDefaultsBatchJob {
    public enum Event: Sendable {
        case started(batchID: BatchID, mode: String, targets: [VariantID])
        /// `look`: the token of the look selected for an applied photo (nil: none).
        case item(batchID: BatchID, index: Int, variantID: VariantID, status: String, reason: String?, recipeHash: SHA256Digest?, look: String?)
        case finished(batchID: BatchID, total: Int, committed: Int, startedWithLook: Int, lookName: String?, cancelled: Bool, stopped: Bool)
    }

    public static let provider = "defaults/camera"

    public private(set) var progress: DevelopBatchProgress?
    @ObservationIgnored public var onEvent: ((Event) -> Void)?
    /// The app-wide camera defaults at the moment a batch starts (frozen for the batch).
    @ObservationIgnored public var cameraDefaults: () -> CameraDefaults = { .none }
    @ObservationIgnored private let edits: DurableEditController
    @ObservationIgnored private let codec: any RecipeCodec
    @ObservationIgnored private let digester: any ContentDigester
    @ObservationIgnored private let record: @Sendable (VariantID) async -> DevelopSourceRecord?
    @ObservationIgnored private let looks: any CameraLookCatalogProviding
    @ObservationIgnored private var token: CancellationToken?
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(edits: DurableEditController, codec: any RecipeCodec, digester: any ContentDigester,
                record: @escaping @Sendable (VariantID) async -> DevelopSourceRecord?, looks: any CameraLookCatalogProviding) {
        self.edits = edits
        self.codec = codec
        self.digester = digester
        self.record = record
        self.looks = looks
    }

    public var isRunning: Bool { progress != nil }

    public var unavailableReason: String? {
        if progress != nil { return "Camera defaults are still being applied" }
        if edits.streamedBatch != nil { return "Another batch is still running" }
        return edits.developBlockedReason
    }

    @discardableResult
    public func start(targets frozen: [VariantID], scope: BatchScope) -> BatchID? {
        let targets = MetadataCommandPlanner.distinct(frozen)
        guard unavailableReason == nil, !targets.isEmpty, targets.count <= BatchLimits.maximumTargets else { return nil }
        let descriptor: DevelopBatchDescriptor
        do {
            descriptor = try DevelopBatchDescriptor(
                kind: .cameraDefaults, items: [.cameraProfile],
                source: DevelopBatchValue.Source(kind: DevelopBatchValue.Source.autoKind, provider: Self.provider), scope: scope,
                targetCount: targets.count, chunkCount: targets.count, allItems: false
            )
        } catch {
            return nil
        }
        let token = CancellationToken()
        self.token = token
        closing = false
        progress = DevelopBatchProgress(commandID: CommandID(), batchID: descriptor.batchID, kind: .cameraDefaults, phase: .running, total: targets.count)
        edits.setStreamedBatch(descriptor.batchID, name: DevelopBatchKind.cameraDefaults.reportName)
        edits.publishDevelopReport(nil)
        onEvent?(.started(batchID: descriptor.batchID, mode: Self.provider, targets: targets))
        let defaults = cameraDefaults()
        task = Task { [weak self] in
            await self?.run(descriptor, targets: targets, token: token, defaults: defaults)
        }
        return descriptor.batchID
    }

    public func cancel() {
        guard let token, progress != nil else { return }
        token.cancel()
        progress?.phase = .cancelling
    }

    public func stopForClose() async {
        guard progress != nil else { return }
        closing = true
        token?.cancel()
        await task?.value
    }

    private func run(_ descriptor: DevelopBatchDescriptor, targets: [VariantID], token: CancellationToken, defaults: CameraDefaults) async {
        let catalog = await looks.catalog()
        var committed: [BatchItemOutcome] = []
        var stopped = false
        var startedWithLook = 0
        var lookName: String?
        for (index, variant) in targets.enumerated() {
            if token.isCancelled { break }
            guard let head = await edits.settledDevelopHead(for: variant) else {
                stopped = true
                break
            }
            let (item, look) = await plan(head, defaults: defaults, catalog: catalog)
            if token.isCancelled { break }
            let outcomes = await edits.commitDevelopItems(
                descriptor, items: [(itemIndex: index, variantID: variant)], firstChunkIndex: index,
                planner: PrecomputedChunkPlanner(items: [variant: item]), announcing: index == 0 ? targets : nil,
                final: index == descriptor.targetCount - 1
            )
            guard let outcomes else {
                stopped = true
                break
            }
            committed += outcomes
            progress?.add(outcomes)
            for outcome in outcomes {
                let applied = outcome.status == .applied
                if applied, let look {
                    startedWithLook += 1
                    lookName = look.displayName
                }
                onEvent?(.item(batchID: descriptor.batchID, index: outcome.itemIndex, variantID: outcome.variantID, status: outcome.status.rawValue,
                               reason: outcome.reason, recipeHash: outcome.recipeHash, look: applied ? look?.reference.token : nil))
            }
        }
        let cancelled = token.isCancelled
        let report = DevelopBatchReport(batchID: descriptor.batchID, kind: .cameraDefaults, label: descriptor.label, total: targets.count, items: committed,
                                        cancelled: cancelled, stopped: stopped && !cancelled)
        progress = nil
        self.token = nil
        task = nil
        edits.setStreamedBatch(nil)
        if !closing { edits.publishDevelopReport(report) }
        onEvent?(.finished(batchID: descriptor.batchID, total: targets.count, committed: committed.count, startedWithLook: startedWithLook,
                           lookName: lookName, cancelled: cancelled, stopped: stopped))
    }

    /// One photo's outcome before its commit: its own camera's default look, or skipped with the reason.
    private func plan(_ head: DevelopHead, defaults: CameraDefaults, catalog: CameraLookCatalogSnapshot) async -> (PrecomputedChunkPlanner.Item, CameraLookDescriptor?) {
        func skip(_ reason: String) -> (PrecomputedChunkPlanner.Item, CameraLookDescriptor?) {
            (PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: .skip(reason: reason)), nil)
        }
        let recipe: DevelopRecipe
        do {
            recipe = try codec.decode(head.recipe, ownerAssetID: head.assetID, context: .read)
        } catch {
            return skip(SettingsChunkPlanner.needsNewerBuild(error) ? SettingsSkipReason.destinationNeedsNewerBuild.rawValue
                : SettingsSkipReason.destinationUnreadable.rawValue)
        }
        let decision = CameraPartRule.decide(recipe, record: await record(head.variantID), defaults: defaults, catalog: catalog)
        if decision.recipe == recipe {
            // Skipped with the reason (no default, rendered file, look unavailable, no record), else already as the default says.
            if let reason = decision.reason { return skip(reason) }
            return (PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: .unchanged), nil)
        }
        // A never-edited photo's first edit pins its own decoder (D4-2), inside `finish`.
        let planned = await SettingsChunkPlanner.finish(itemIndex: 0, recipe: decision.recipe.upgradedToCurrentGraph(), head: head, notes: [],
                                                        codec: codec, digester: digester, pins: edits.pinResolver)
        return (PrecomputedChunkPlanner.Item(basedOn: head.head, outcome: planned.outcome, notes: planned.notes), decision.look)
    }
}
