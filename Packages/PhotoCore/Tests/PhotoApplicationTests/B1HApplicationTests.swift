import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// Batch B1-H, decided work B (ADR-083 item 4): Reset returns to the state after the photo's
/// recorded import-defaults step when it has one, otherwise to its import baseline; a step that
/// cannot be read is never a guess (the baseline is used). One rule for every row: the Reset
/// source is that step's whole recipe. Against the in-memory store of S20a; the catalog query
/// that finds the step (`ImportDefaultsBaselineQueries`) is covered by the catalog tests and
/// the independent oracle (V100's Reset source).
@Suite("Batch B1-H application: Reset and the import-defaults step", .serialized)
struct B1HApplicationTests {
    static let asset = S05EditServiceTests.asset

    /// A recipe of the test asset at this Exposure (stands for "the baseline plus the import defaults").
    static func bytes(_ hundredths: Int) throws -> Data {
        try S22bResetToDefaultsTests.sidecarBaseline(hundredths: hundredths)
    }

    final class FakeImportDefaults: ImportDefaultsBaselineReading, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [VariantID: Data]
        private var failing = false
        private var asked: [[VariantID]] = []

        init(_ recipes: [VariantID: Data]) { stored = recipes }

        var calls: [[VariantID]] { lock.withLock { asked } }
        func fail(_ value: Bool) { lock.withLock { failing = value } }

        func importDefaultsRecipes(for variants: [VariantID]) async throws -> [VariantID: Data] {
            let (recipes, fails) = lock.withLock { () -> ([VariantID: Data], Bool) in
                asked.append(variants)
                return (stored, failing)
            }
            if fails { throw PhotoError(.resourceUnavailable, safeDiagnostic: "the batch tables cannot be read") }
            return recipes.filter { variants.contains($0.key) }
        }
    }

    @Test("The planner: Reset takes the import-defaults step's recipe when given one it can read, else the import baseline")
    func plannerResetSource() async throws {
        let digester = FakeDigester()
        let codec = S20aCodec()
        let edited = try Self.bytes(120)
        let head = DevelopHead(
            variantID: VariantID(), assetID: Self.asset, head: RevisionID(), generation: .initial, recipe: edited, recipeHash: FakeDigester.digest(edited),
            baselineRevision: RevisionID(), baselineRecipe: S05EditServiceTests.baselineBytes(), geometrySource: GeometrySourceSize(width: 6960, height: 4640)
        )
        func reset(_ step: Data?) async -> Int? {
            let plan = await SettingsChunkPlanner.plan(
                itemIndex: 0, head: head, source: .baseline, items: SettingsRegistry.current.allItemIDs, registry: .current, codec: codec,
                digester: digester, pins: FakePinResolver(version: "10"), importDefaultsRecipe: step
            )
            guard case .apply(let bytes, _) = plan.outcome else { return nil }
            return S20aCodec.hundredths(bytes)
        }
        #expect(await reset(try Self.bytes(30)) == 30, "the state after the import-defaults step")
        #expect(await reset(nil) == 0, "no step: the import baseline")
        #expect(await reset(Data("not a recipe".utf8)) == 0, "a step this build cannot read is not used")
        // A photo already at its step is unchanged by Reset (no revision).
        let atStep = DevelopHead(
            variantID: VariantID(), assetID: Self.asset, head: RevisionID(), generation: .initial, recipe: try Self.bytes(30),
            recipeHash: FakeDigester.digest(try Self.bytes(30)), baselineRevision: RevisionID(), baselineRecipe: S05EditServiceTests.baselineBytes()
        )
        let same = await SettingsChunkPlanner.plan(
            itemIndex: 0, head: atStep, source: .baseline, items: SettingsRegistry.current.allItemIDs, registry: .current, codec: codec,
            digester: digester, pins: FakePinResolver(version: "10"), importDefaultsRecipe: try Self.bytes(30)
        )
        #expect(same.outcome == .unchanged)
    }

    @MainActor
    @Test("Reset through the service reads the step once per chunk and returns to it; a failed read resets to the baseline; Paste never asks")
    func serviceReset() async throws {
        let store = FakeEditStore()
        let photo = VariantID()
        store.addVariant(photo, asset: Self.asset, recipe: S05EditServiceTests.baselineBytes())
        let other = VariantID()
        store.addVariant(other, asset: Self.asset, recipe: S05EditServiceTests.baselineBytes())
        let service = await S20aSyncServiceTests.ready(store)
        let reader = FakeImportDefaults([photo: try Self.bytes(30)])
        service.importDefaultsBaseline = reader
        await S20aSyncServiceTests.edit(service, store, photo, 120)
        await S20aSyncServiceTests.edit(service, store, other, 90)
        #expect(reader.calls.isEmpty, "an edit never reads the import-defaults step")

        let reset = DevelopBatchRequest(kind: .reset, items: service.settingsRegistry.allItemIDs, source: .baseline, targets: [photo, other], scope: .selection)
        _ = try #require(service.submitDevelopBatch(reset).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(store.exposure(photo) == 30 && store.headLabel(photo) == "Reset", "the photo with a step returns to it")
        #expect(store.exposure(other) == 0, "the photo without one returns to its import baseline")
        #expect(reader.calls.count == 1 && Set(reader.calls[0]) == [photo, other], "one read for the chunk's targets")

        // A failed read is never a guess.
        await S20aSyncServiceTests.edit(service, store, photo, 75)
        reader.fail(true)
        let again = DevelopBatchRequest(kind: .reset, items: service.settingsRegistry.allItemIDs, source: .baseline, targets: [photo], scope: .active)
        _ = try #require(service.submitDevelopBatch(again).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.exposure(photo) == 0 })

        // Reset to Defaults is neutral whatever the step says, and does not read it.
        reader.fail(false)
        await S20aSyncServiceTests.edit(service, store, photo, 60)
        let before = reader.calls.count
        let defaults = DevelopBatchRequest(kind: .resetToDefaults, items: service.settingsRegistry.allItemIDs, source: .defaults, targets: [photo], scope: .active)
        _ = try #require(service.submitDevelopBatch(defaults).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.exposure(photo) == 0 })
        #expect(store.headLabel(photo) == "Reset to Defaults" && reader.calls.count == before)
    }

    @Test("The import-defaults mode of the lens batch: its kind, its provider token, its lens flag, and the scope rule's names")
    func importDefaultsMode() throws {
        let job = JobID()
        let mode = LensDefaultsBatchJob.Mode.importDefaults(job: job, lens: true)
        #expect(mode.kind == .importDefaults && mode.provider == "defaults/import" && mode.isImportDefaults && mode.appliesLensDefaults)
        #expect(mode.importJob == job)
        let cameraOnly = LensDefaultsBatchJob.Mode.importDefaults(job: job, lens: false)
        #expect(cameraOnly.kind == .importDefaults && cameraOnly.isImportDefaults && !cameraOnly.appliesLensDefaults, "the lens part is off")
        #expect(LensDefaultsBatchJob.Mode.defaults.kind == .lensDefaults && LensDefaultsBatchJob.Mode.defaults.appliesLensDefaults
            && !LensDefaultsBatchJob.Mode.defaults.isImportDefaults && LensDefaultsBatchJob.Mode.defaults.importJob == nil)
        #expect(LensDefaultsBatchJob.Mode.update.kind == .lensUpdate && !LensDefaultsBatchJob.Mode.update.appliesLensDefaults)
        #expect(!LensDefaultsBatchJob.Mode.rule(id: "rule-a").appliesLensDefaults)
        #expect(ImportDefaultsScope.editedSinceImportReason == "importDefaultsEditedSinceImport")
        #expect(SidecarLensRule.skipReason == "sidecarLensSettings")

        // "Still exactly as imported" is the identity of the head and baseline revisions.
        let baseline = RevisionID()
        let bytes = S05EditServiceTests.baselineBytes()
        func head(_ head: RevisionID, _ recipe: Data, baseline: RevisionID?, _ baselineRecipe: Data?) -> DevelopHead {
            DevelopHead(variantID: VariantID(), assetID: Self.asset, head: head, generation: .initial, recipe: recipe, recipeHash: FakeDigester.digest(recipe),
                        baselineRevision: baseline, baselineRecipe: baselineRecipe)
        }
        #expect(ImportDefaultsScope.isUntouched(head(baseline, bytes, baseline: baseline, bytes)))
        #expect(!ImportDefaultsScope.isUntouched(head(RevisionID(), bytes, baseline: baseline, bytes)),
                "a later revision that restores the baseline's bytes (a Reset, a removed default) is not untouched")
        #expect(!ImportDefaultsScope.isUntouched(head(RevisionID(), try Self.bytes(30), baseline: baseline, bytes)))
        #expect(!ImportDefaultsScope.isUntouched(head(baseline, bytes, baseline: nil, nil)), "no recorded baseline: never a guess")
        #expect(!ImportDefaultsScope.isUntouched(head(baseline, try Self.bytes(30), baseline: baseline, bytes)), "a damaged history is not untouched")

        #expect(ImportDefaultsScope.removedReason == "importDefaultsPhotoRemoved")
        // The durable fact's parts and their stored tokens.
        #expect(ImportDefaultsParts(lens: false, camera: false) == nil, "no part: no fact")
        #expect(ImportDefaultsParts(lens: true, camera: false)?.token == "lens" && ImportDefaultsParts(lens: true, camera: true)?.token == "lens,camera")
        #expect(ImportDefaultsParts.tokens.allSatisfy { ImportDefaultsParts(token: $0)?.token == $0 } && ImportDefaultsParts(token: "other") == nil)
        #expect(ImportDefaultsStepState.allCases.map(\.rawValue) == ["pending", "finished", "notNeeded"])
    }

    // MARK: ADR-115 area review EF finding 14: an unresolved copied lens assignment is noted

    /// A Lensfun-style assignment (the PhotoDomain registry tests' shape).
    static func lensValues(key: String, mode: LensSelectionMode, scales: LensComponentScales) throws -> LensProfileValues {
        let reference = try LensProfileReference(calibAspect: 1.5, calibCrop: 1.6, key: key, mountRelation: .native, name: key,
                                                 source: .lensfun, sourceVersion: String(repeating: "0", count: 40))
        let resolution = try LensProfileResolution(distortion: .poly3(k1: -0.01), tca: nil, vignetting: .pa(k1: -0.2, k2: 0.05, k3: 0), flags: [],
                                                   imageCrop: 1.613, orientation: .up, realFocal: 50)
        let shot = try LensShotParameters(focalMM: 50, focalSource: .exif, fNumber: 2.8, apertureSource: .exif)
        return try LensProfileValues(enabled: true, profile: reference, resolved: resolution, scales: scales, selection: LensSelection(mode: mode), shot: shot)
    }

    final class NoMatchResolver: LensRecipeResolving, @unchecked Sendable {
        let answer: DevelopRecipe?
        init(_ answer: DevelopRecipe?) { self.answer = answer }
        func reresolved(_ recipe: DevelopRecipe, for variant: VariantID) async -> DevelopRecipe? { answer }
    }

    @Test("A copied hand-chosen lens assignment that cannot be resolved for the photo is kept and noted (lensUnresolved), never reported as copied")
    func unresolvedLensAssignmentIsNoted() async throws {
        let manual = try Self.lensValues(key: "Synthetic|Synthetic 75mm", mode: .manual, scales: try LensComponentScales(distortion: 120, tca: 80, vignetting: 60))
        let own = try Self.lensValues(key: "Synthetic|Synthetic 35mm", mode: .auto, scales: .defaults)
        let sourceRecipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero).with(lensProfile: manual).upgradedToCurrentGraph()
        let destination = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .zero).with(lensProfile: own).upgradedToCurrentGraph()
        let bytes = try RecipeEncoder.encode(destination)
        let head = DevelopHead(variantID: VariantID(), assetID: Self.asset, head: RevisionID(), generation: .initial, recipe: bytes,
                               recipeHash: FakeDigester.digest(bytes), baselineRevision: RevisionID(), baselineRecipe: S05EditServiceTests.baselineBytes())
        let frozen = SettingsSource(variantID: VariantID(), revisionID: RevisionID(), recipeHash: FakeDigester.digest(bytes), recipe: sourceRecipe,
                                    displayName: nil)
        func plan(_ lens: (any LensRecipeResolving)?) async -> DevelopTargetPlan {
            await SettingsChunkPlanner.plan(itemIndex: 0, head: head, source: .revision(frozen), items: [.lensProfileCorrections], registry: .current,
                                            codec: FakeRecipeCodec(), digester: FakeDigester(), pins: FakePinResolver(version: "10"), lens: lens)
        }
        let note = "\(SettingsItemID.lensProfileCorrections.rawValue):\(LensSettingsRows.unresolvedReason)"
        #expect(LensSettingsRows.unresolvedReason == "lensUnresolved")
        for resolver in [nil, NoMatchResolver(nil)] as [(any LensRecipeResolving)?] {
            let unresolved = await plan(resolver)
            #expect(unresolved.notes == [note], "the kept assignment is reported: \(unresolved.notes)")
            guard case .apply(let recipe, _) = unresolved.outcome else {
                Issue.record("the amounts still follow the source: \(unresolved.outcome)")
                continue
            }
            let lens = try FakeRecipeCodec().decode(recipe, ownerAssetID: Self.asset, context: .read).lensProfile
            #expect(lens.profile == own.profile && lens.selection == own.selection, "the photo kept its own assignment")
            #expect(lens.scales == manual.scales && lens.enabled, "the switch and amounts follow the source")
        }
        // Resolved for the photo: no note.
        let resolvedRecipe = destination.with(lensProfile: manual)
        let resolved = await plan(NoMatchResolver(resolvedRecipe))
        #expect(resolved.notes.isEmpty)
    }
}

/// The catalog side of the import-defaults step over the in-memory store (PhotoCatalog's
/// `ImportDefaultsTargetQueries` on the real one): which photos each import job added, which have
/// no import-defaults item yet, which batches stopped before their last target and were not
/// undone, and the durable fact of each job. (S18b's branch has a fake of the same shape under
/// another name; one of the two goes at its integration.)
final class B1HImportDefaultsCatalog: ImportDefaultsTargetReading, ImportDefaultsStepStore, @unchecked Sendable {
    let store: FakeEditStore
    private let lock = NSLock()
    private var imported: [(job: JobID, photos: [VariantID])] = []
    private var removed: Set<VariantID> = []
    private var asImported: Set<VariantID> = []
    private var facts: [JobID: (parts: ImportDefaultsParts, state: ImportDefaultsStepState)] = [:]

    init(_ store: FakeEditStore) { self.store = store }

    /// An import job that added these photos; `completed` records its fact as the completion does.
    func add(_ job: JobID, _ photos: [VariantID], completedAskingFor parts: ImportDefaultsParts? = ImportDefaultsParts(lens: false, camera: true)) {
        lock.withLock {
            imported.append((job, photos))
            if let parts { facts[job] = (parts, photos.isEmpty ? .notNeeded : .pending) }
        }
    }

    func remove(_ photo: VariantID) { lock.withLock { _ = removed.insert(photo) } }
    func state(_ job: JobID) -> ImportDefaultsStepState? { lock.withLock { facts[job]?.state } }
    /// Batch B1-I: sets a job's fact (a wrapper that settles by its own rule, `B1ILightroomStateCatalog`).
    @discardableResult
    func forceState(_ job: JobID, _ state: ImportDefaultsStepState) -> ImportDefaultsStepState {
        lock.withLock {
            if let fact = facts[job] { facts[job] = (fact.parts, state) }
            return state
        }
    }

    /// The apply-role import-defaults batches, oldest first, with their items and whether a Library undo or redo names them.
    func steps() -> [(header: BatchHeader, items: [BatchItemRecord], undone: Bool)] {
        store.withLock {
            store.batches.values.filter { $0.header.kind == DevelopBatchKind.importDefaults.rawValue && $0.header.role == .apply }
                .sorted { $0.firstSequence < $1.firstSequence }
                .map { batch in
                    (batch.header, store.batchItemRecords[batch.header.batchID] ?? [],
                     store.batches.values.contains { $0.header.sourceBatchID == batch.header.batchID })
                }
        }
    }

    /// Decision 4: photos whose import-time steps moved the head off the baseline and that no user command touched since.
    func treatAsImported(_ photos: [VariantID]) { lock.withLock { asImported.formUnion(photos) } }

    private func atBaseline(_ variant: VariantID) -> Bool {
        if lock.withLock({ asImported.contains(variant) }) { return true }
        // The catalog's import-state walk: metadata revisions (flags, ratings, labels) keep the state.
        return store.withLock { store.isAsImported(variant) }
    }

    func importDefaultsPending(importedBy job: JobID) async throws -> ImportDefaultsPending {
        let (photos, gone) = lock.withLock { (imported.first { $0.job == job }?.photos ?? [], removed) }
        let done = steps().reduce(into: Set<VariantID>()) { $0.formUnion($1.items.map(\.variantID)) }
        let variants = photos.filter { !done.contains($0) }
        return ImportDefaultsPending(variants: variants, untouchedCount: variants.filter { !gone.contains($0) && atBaseline($0) }.count,
                                     removed: gone.intersection(variants))
    }

    func unfinishedImportDefaults() async throws -> [UnfinishedImportDefaults] {
        let jobs = lock.withLock { imported }
        return steps().compactMap { step in
            guard !step.items.isEmpty, step.items.count < step.header.targetCount, !step.undone,
                  step.items.map(\.itemIndex).sorted() == Array(0..<step.items.count),
                  let job = jobs.first(where: { $0.photos.contains(step.items[0].variantID) })?.job
            else { return nil }
            return UnfinishedImportDefaults(batchID: step.header.batchID, importJob: job, value: step.header.value, scope: step.header.scope,
                                            label: step.header.label, targetCount: step.header.targetCount, chunkCount: step.header.chunkCount,
                                            itemCount: step.items.count)
        }
    }

    func pendingImportDefaultsSteps() async throws -> [ImportDefaultsStepRequest] {
        lock.withLock { imported.compactMap { entry in facts[entry.job].flatMap { $0.state == .pending ? ImportDefaultsStepRequest(importJob: entry.job, parts: $0.parts) : nil } } }
    }

    @discardableResult
    func settleImportDefaultsStep(job: JobID) async throws -> ImportDefaultsStepState? {
        guard let fact = lock.withLock({ facts[job] }) else { return nil }
        guard fact.state == .pending else { return fact.state }
        let photos = Set(lock.withLock { imported.first { $0.job == job }?.photos ?? [] })
        let ofJob = steps().filter { step in step.items.contains { photos.contains($0.variantID) } }
        if !ofJob.contains(where: \.undone) {
            if try await unfinishedImportDefaults().contains(where: { $0.importJob == job }) { return .pending }
            if try await importDefaultsPending(importedBy: job).untouchedCount > 0 { return .pending }
        }
        let state: ImportDefaultsStepState = ofJob.isEmpty ? .notNeeded : .finished
        lock.withLock { facts[job] = (fact.parts, state) }
        return state
    }

    func recordImportDefaultsStep(job: JobID, parts: ImportDefaultsParts) async throws {
        lock.withLock { if facts[job] == nil { facts[job] = (parts, .pending) } }
    }
}

/// The reads without the fact's store (a catalog older than schema 11, or a process that died before it settled).
final class B1HTargetsOnly: ImportDefaultsTargetReading, @unchecked Sendable {
    let catalog: B1HImportDefaultsCatalog
    init(_ catalog: B1HImportDefaultsCatalog) { self.catalog = catalog }
    func importDefaultsPending(importedBy job: JobID) async throws -> ImportDefaultsPending { try await catalog.importDefaultsPending(importedBy: job) }
    func unfinishedImportDefaults() async throws -> [UnfinishedImportDefaults] { try await catalog.unfinishedImportDefaults() }
}

/// Batch B1-H, decided work B (orchestrator rules 2026-10-11): the scope of the import-defaults
/// step, its durable fact and its continuation after a kill at the three points — after the
/// import's completion and before the first commit, in the middle of the step, and after the last
/// item before the fact is settled — at the command level (the real job and edit service over the
/// in-memory store). The camera-part seam stands for "the defaults": it sets Exposure to +0.30, so
/// the fake codec of these tests can read every revision; the lens part is off (`lens: false`).
@Suite("Batch B1-H application: the import-defaults step's scope, its durable fact and its continuation after a kill", .serialized)
struct B1HImportDefaultsStepTests {
    typealias Sync = S20aSyncServiceTests

    final class FakeLensResolver: LensCorrectionResolving, @unchecked Sendable {
        func assignment(for request: LensAssignmentRequest) async -> LensAssignmentResult { .notAssigned(.noProfile) }
        func assignOptions(for shot: LensShotIdentity, search: String, includeOtherMounts: Bool, limit: Int) async -> [LensAssignOption] { [] }
        func importProfiles(from urls: [URL]) async -> LensProfileImportReport { LensProfileImportReport(items: []) }
        func importedProfiles() async -> [ImportedLensProfileEntry] { [] }
        func removeImportedProfile(sha256: String) async throws(PhotoError) {}
        func rules() async -> LensRules { (try? LensRules(rules: []))! }
        func saveRules(_ rules: LensRules) async throws(PhotoError) {}
    }

    /// The job with a camera part that sets Exposure to +0.30 (`before` runs first, with the photo).
    @MainActor
    static func job(_ service: DurableEditController, delay: Duration? = nil, before: (@Sendable (VariantID) -> Void)? = nil) -> LensDefaultsBatchJob {
        let job = LensDefaultsBatchJob(edits: service, codec: S20aCodec(), digester: FakeDigester(), record: { _ in nil }, resolver: FakeLensResolver())
        job.cameraPartItems = [.exposure]
        job.cameraPart = { recipe, variant in
            before?(variant)
            if let delay { try? await Task.sleep(for: delay) }
            return (recipe.with(exposure: .clamping(hundredths: 30)), nil)
        }
        return job
    }

    static func edited(_ hundredths: Int) -> Data {
        try! RecipeEncoder.encode(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Sync.asset), exposure: .clamping(hundredths: hundredths)))
    }

    /// How many applied import-defaults items each photo has over every batch.
    static func appliedCounts(_ catalog: B1HImportDefaultsCatalog) -> [VariantID: Int] {
        var counts: [VariantID: Int] = [:]
        for step in catalog.steps() {
            for item in step.items where item.status == .applied { counts[item.variantID, default: 0] += 1 }
        }
        return counts
    }

    @MainActor
    @Test("Scope: the finished import's own pending photos; a photo edited or removed since gets a skipped item and is never changed; a second finish of the same job starts nothing")
    func scope() async throws {
        let store = FakeEditStore()
        let earlier = Sync.photos(store, 1)
        let photos = Sync.photos(store, 5)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        catalog.add(JobID(), earlier, completedAskingFor: nil)
        catalog.add(importJob, photos)
        store.forceHead(photos[1], recipe: Self.edited(-77)) // the user edited it while the import ran
        catalog.remove(photos[2])
        let job = Self.job(service)

        let batch = try #require(await job.startImportDefaults(job: importJob, lens: false, reader: catalog))
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        let header = try #require(store.header(of: batch))
        #expect(header.kind == "develop.importDefaults" && header.label == "Apply Import Defaults (5 Photos)" && header.targetCount == 5)
        let value = try CanonicalJSON.decode(DevelopBatchValue.self, from: Data(header.value.utf8))
        #expect(Set(value.items) == [.exposure] && value.source.provider == "defaults/import", "lens part off: the camera part's rows only")
        #expect(store.items(of: batch).map(\.variantID) == photos, "every pending photo gets an item: the batch reaches its frozen count")
        #expect(store.items(of: batch).map(\.status) == [.applied, .skipped, .skipped, .applied, .applied])
        #expect(store.allRecordedItems.filter { $0.status == .skipped }.map(\.reason)
            == [ImportDefaultsScope.editedSinceImportReason, ImportDefaultsScope.removedReason])
        #expect(photos.map { store.exposure($0) } == [30, -77, 0, 30, 30], "the edited photo and the removed photo are never changed")
        #expect(store.exposure(earlier[0]) == 0, "a photo of an earlier import is never a target")
        #expect([photos[0], photos[3], photos[4]].allSatisfy { store.headLabel($0) == "Import Defaults" })
        #expect(store.libraryLists.undo == [batch], "one Library undo entry")
        #expect(await S05EditServiceTests.waitUntil { catalog.state(importJob) == .finished }, "the fact is settled when the batch reached its count")

        // The same job finishes again (Retry Failed, a resumed import): every photo was reached.
        #expect(await job.startImportDefaults(job: importJob, lens: false, reader: catalog) == nil)
        #expect(catalog.steps().count == 1 && Self.appliedCounts(catalog).values.allSatisfy { $0 == 1 })

        // A job whose photos were all changed before the step ran starts no batch; its fact is settled as not needed.
        let changed = Sync.photos(store, 2)
        let other = JobID()
        catalog.add(other, changed)
        store.forceHead(changed[0], recipe: Self.edited(10))
        store.forceHead(changed[1], recipe: Self.edited(10))
        store.forceHead(changed[1], recipe: S05EditServiceTests.baselineBytes(), label: "Reset") // the baseline's bytes again: still not "as imported"
        #expect(await job.startImportDefaults(job: other, lens: false, reader: catalog) == nil)
        #expect(catalog.state(other) == .notNeeded && catalog.steps().count == 1)
        #expect(store.exposure(changed[1]) == 0 && store.headLabel(changed[1]) == "Reset")

        // A step with nothing to apply (lens part off, no camera part) starts no batch and settles the fact.
        let bare = LensDefaultsBatchJob(edits: service, codec: S20aCodec(), digester: FakeDigester(), record: { _ in nil }, resolver: FakeLensResolver())
        let fresh = Sync.photos(store, 1)
        let third = JobID()
        catalog.add(third, fresh)
        #expect(await bare.startImportDefaults(job: third, lens: false, reader: catalog) == nil)
        #expect(catalog.steps().count == 1 && store.exposure(fresh[0]) == 0)
    }

    @MainActor
    @Test("Kill point 1, after the import completed and before the step's first commit: the pending fact starts the step at the next open")
    func killBeforeTheFirstCommit() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 4)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        // The import's completion recorded the fact; the process died before the step committed anything.
        catalog.add(importJob, photos)
        #expect(catalog.state(importJob) == .pending && catalog.steps().isEmpty)
        #expect(try await catalog.unfinishedImportDefaults().isEmpty, "no batch says the step was started: only the fact does")

        let relaunched = Self.job(service)
        let batch = try #require(await relaunched.resumeInterrupted(lens: true, reader: catalog), "the fact alone starts the step")
        #expect(await S05EditServiceTests.waitUntil { !relaunched.isRunning && service.pendingCount == 0 })
        #expect(store.items(of: batch).count == 4 && photos.allSatisfy { store.exposure($0) == 30 })
        let value = try CanonicalJSON.decode(DevelopBatchValue.self, from: Data(try #require(store.header(of: batch)).value.utf8))
        #expect(Set(value.items) == [.exposure], "the step runs with the parts its fact recorded (no lens part), not with the preference now")
        #expect(await S05EditServiceTests.waitUntil { catalog.state(importJob) == .finished })
        #expect(Self.appliedCounts(catalog).count == 4 && Self.appliedCounts(catalog).values.allSatisfy { $0 == 1 })
        // Another open: nothing is pending, nothing starts.
        #expect(await relaunched.resumeInterrupted(lens: true, reader: catalog) == nil && catalog.steps().count == 1)
    }

    @MainActor
    @Test("Kill point 2, in the middle of the step: it goes on as the SAME batch and Library undo entry; a photo edited meanwhile gets a skipped item; every photo once")
    func killMidStep() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 12)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        catalog.add(importJob, photos)
        let job = Self.job(service, delay: .milliseconds(40))
        let batch = try #require(await job.startImportDefaults(job: importJob, lens: false, reader: catalog))
        #expect(await S05EditServiceTests.waitUntil { (job.progress?.done ?? 0) >= 3 })
        // The kill: the committed chunks are durable, the rest never ran.
        await job.stopForClose()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        let done = store.items(of: batch).count
        #expect(done >= 3 && done < 12, "committed \(done)")
        #expect(await service.interruptedDevelopBatch() == nil, "an import-defaults step goes on, so it is never reported as not resumed")
        #expect(catalog.state(importJob) == .pending, "an unfinished batch plus the pending fact")
        let unfinished = try await catalog.unfinishedImportDefaults()
        #expect(unfinished.map(\.batchID) == [batch] && unfinished.first?.itemCount == done && unfinished.first?.targetCount == 12)
        // Before the relaunch the user edits one of the photos the step had not reached.
        store.forceHead(photos[11], recipe: Self.edited(-40))

        // The next open: a new job object over the same catalog state.
        let relaunched = Self.job(service)
        let resumed = S05aBatchServiceTests.Box<[String]>([])
        relaunched.onEvent = { event in
            if case .resumed(let id, _, let after, let firstIndex) = event { resumed.value.append("\(id == after):\(firstIndex)") }
        }
        // Batch B1-J (S18b, ADR-083 addendum item 2): the step's own records — it went on from the item count the kill
        // left, and the import summary says it finished after a restart with the photos that got their defaults then.
        let started = S05aBatchServiceTests.Box<[Int?]>([])
        let note = S05aBatchServiceTests.Box<[String?]>([])
        relaunched.onImportDefaultsEvent = { event in
            switch event {
            case .started(_, let job, _, _, let resumedAt, _): if job == importJob { started.value.append(resumedAt) }
            case .finished(_, let job, _, _, _, _, let text, _, _): if job == importJob { note.value.append(text) }
            case .item: break
            }
        }
        #expect(await relaunched.resumeInterrupted(lens: false, reader: catalog) == batch, "the same batch goes on")
        #expect(resumed.value == ["true:\(done)"])
        #expect(await S05EditServiceTests.waitUntil { !relaunched.isRunning && service.pendingCount == 0 })
        #expect(started.value == [done])
        #expect(note.value == [CameraLookText.importDefaultsResumed(count: 11 - done)], "the photos applied after the restart")
        let items = store.items(of: batch)
        #expect(items.count == 12 && items.map(\.itemIndex) == Array(0..<12) && items.map(\.variantID) == photos, "it reached its frozen count")
        #expect(items.last?.status == .skipped && store.exposure(photos[11]) == -40, "the edited photo has its item and keeps the user's value")
        #expect(photos.prefix(11).allSatisfy { store.exposure($0) == 30 })
        let counts = Self.appliedCounts(catalog)
        #expect(counts.count == 11 && counts.values.allSatisfy { $0 == 1 } && counts[photos[11]] == nil, "every untouched photo exactly once")
        #expect(catalog.steps().count == 1 && store.libraryLists.undo == [batch], "one batch, one Library undo entry")
        #expect(await S05EditServiceTests.waitUntil { catalog.state(importJob) == .finished })
        #expect(try await catalog.unfinishedImportDefaults().isEmpty)
        #expect(await relaunched.resumeInterrupted(lens: false, reader: catalog) == nil && catalog.steps().count == 1)
    }

    @MainActor
    @Test("Kill point 3, after the last item and before the fact is settled: the next open settles it and applies nothing")
    func killBeforeTheFactIsSettled() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 4)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        catalog.add(importJob, photos)
        // The step runs to its last item through a reader that cannot settle: what a kill right after the last commit leaves.
        let job = Self.job(service)
        let batch = try #require(await job.startImportDefaults(job: importJob, lens: false, reader: B1HTargetsOnly(catalog)))
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        #expect(store.items(of: batch).count == 4 && catalog.state(importJob) == .pending, "a finished batch with the fact still pending")

        let relaunched = Self.job(service)
        #expect(await relaunched.resumeInterrupted(lens: false, reader: catalog) == nil, "nothing is left to run")
        #expect(catalog.state(importJob) == .finished && catalog.steps().count == 1)
        #expect(Self.appliedCounts(catalog).count == 4 && Self.appliedCounts(catalog).values.allSatisfy { $0 == 1 })
        #expect(photos.allSatisfy { store.exposure($0) == 30 } && store.libraryLists.undo == [batch])
    }

    @MainActor
    @Test("The user's Cancel is durable: the photos not reached are recorded skipped (cancelled), the batch reaches its count, the fact is settled and nothing goes on")
    func cancelledByTheUserIsNotContinued() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 12)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        catalog.add(importJob, photos)
        let job = Self.job(service, delay: .milliseconds(40))
        let batch = try #require(await job.startImportDefaults(job: importJob, lens: false, reader: catalog))
        #expect(await S05EditServiceTests.waitUntil { (job.progress?.done ?? 0) >= 3 })
        job.cancel()
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        let items = store.items(of: batch)
        #expect(items.count == 12, "every target has an item: the step is finished")
        let applied = items.filter { $0.status == .applied }.count
        #expect(applied >= 3 && applied < 12, "applied \(applied)")
        #expect(items.prefix(applied).allSatisfy { $0.status == .applied } && items.dropFirst(applied).allSatisfy { $0.status == .skipped })
        #expect(store.allRecordedItems.filter { $0.status == .skipped }.allSatisfy { $0.reason == SettingsSkipReason.cancelled.rawValue })
        #expect(photos.dropFirst(applied).allSatisfy { store.exposure($0) == 0 }, "photos after the cancel are not touched")
        #expect(service.developReport?.cancelled == true)
        #expect(await S05EditServiceTests.waitUntil { catalog.state(importJob) == .finished })
        #expect(try await catalog.unfinishedImportDefaults().isEmpty, "a cancelled step is not unfinished")
        #expect(await job.resumeInterrupted(lens: false, reader: catalog) == nil && catalog.steps().count == 1)
    }

    @MainActor
    @Test("A step undone in Library is not continued: its fact is settled at the next open and no photo is changed")
    func undoneStepIsNotContinued() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 12)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        catalog.add(importJob, photos)
        let job = Self.job(service, delay: .milliseconds(40))
        let batch = try #require(await job.startImportDefaults(job: importJob, lens: false, reader: catalog))
        #expect(await S05EditServiceTests.waitUntil { (job.progress?.done ?? 0) >= 3 })
        await job.stopForClose()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.undo?.batchID == batch })
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.libraryUndo.redo != nil })
        #expect(photos.allSatisfy { store.exposure($0) == 0 })
        #expect(try await catalog.unfinishedImportDefaults().isEmpty, "the undone batch is not an unfinished step")

        let relaunched = Self.job(service)
        #expect(await relaunched.resumeInterrupted(lens: false, reader: catalog) == nil)
        #expect(catalog.state(importJob) == .finished && catalog.steps().count == 1 && photos.allSatisfy { store.exposure($0) == 0 })
    }

    @MainActor
    @Test("A step that is pending while another batch runs starts when that batch ends, not at the next open")
    func startsWhenTheRunningBatchEnds() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 3)
        let others = Sync.photos(store, 6)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        catalog.add(importJob, photos)
        // Another streamed batch is running when the catalog opens (Auto Tone over other photos).
        let auto = AutoToneBatchJob(edits: service, codec: S20aCodec(), digester: FakeDigester())
        let provider = FakeAutoProvider()
        provider.delay = .milliseconds(40)
        for photo in others { provider.values[photo] = 15 }
        auto.register(provider)
        let running = try #require(auto.start(targets: others, scope: .selection))
        let job = Self.job(service)
        #expect(await job.resumeInterrupted(lens: false, reader: catalog) == nil, "it cannot start now")
        #expect(catalog.steps().isEmpty && catalog.state(importJob) == .pending)
        // No further call: the step starts by itself once Auto Tone has ended.
        #expect(await S05EditServiceTests.waitUntil(20) { catalog.state(importJob) == .finished })
        #expect(photos.allSatisfy { store.exposure($0) == 30 } && catalog.steps().count == 1)
        #expect(store.items(of: running).count == 6 && others.allSatisfy { store.exposure($0) == 15 }, "the other batch was not disturbed")
    }
}

/// Batch B1-H, orchestrator decisions 2 and 4: the import-defaults step is made on the **import
/// state** (the baseline, then the import's own preset and metadata steps), and a lens field an
/// import-time step stated wins over the default — a sidecar or preset that switches the profile
/// corrections on gets the photo's own matched profile and keeps its switch and amounts.
@Suite("Batch B1-H application: import defaults on the import state; stated lens fields win", .serialized)
struct B1HImportStateTests {
    typealias Sync = S20aSyncServiceTests
    typealias Step = B1HImportDefaultsStepTests

    /// Resolves the fixture assignment for every photo, or nothing.
    final class Resolver: LensCorrectionResolving, @unchecked Sendable {
        let assignment: LensAssignment?
        init(_ assignment: LensAssignment?) { self.assignment = assignment }
        func assignment(for request: LensAssignmentRequest) async -> LensAssignmentResult {
            assignment.map { .assigned($0, step: .defaults) } ?? .notAssigned(.noProfile)
        }
        func assignOptions(for shot: LensShotIdentity, search: String, includeOtherMounts: Bool, limit: Int) async -> [LensAssignOption] { [] }
        func importProfiles(from urls: [URL]) async -> LensProfileImportReport { LensProfileImportReport(items: []) }
        func importedProfiles() async -> [ImportedLensProfileEntry] { [] }
        func removeImportedProfile(sha256: String) async throws(PhotoError) {}
        func rules() async -> LensRules { (try? LensRules(rules: []))! }
        func saveRules(_ rules: LensRules) async throws(PhotoError) {}
    }

    static func recipe(_ lens: LensProfileValues) throws -> Data {
        try RecipeEncoder.encode(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Sync.asset), exposure: .zero).with(lensProfile: lens).upgradedToCurrentGraph())
    }

    static func lens(_ store: FakeEditStore, _ variant: VariantID) throws -> LensProfileValues {
        try FakeRecipeCodec().decode(try #require(store.headRecipe(variant)), ownerAssetID: Sync.asset, context: .read).lensProfile
    }

    @MainActor
    @Test("The step is made on top of an import-time step (the import's preset or metadata step); a user edit after it still excludes the photo")
    func appliesOnTheImportState() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 3)
        let service = await Sync.ready(store)
        // The import's preset step moved photos 0 and 1 off their baselines (Exposure +0.50); the user then edited photo 1.
        let preset = store.forceHead(photos[0], recipe: Step.edited(50), label: "Import: Preset Warm")
        store.markImportState(photos[0])
        store.forceHead(photos[1], recipe: Step.edited(50), label: "Import: Preset Warm")
        store.markImportState(photos[1])
        store.forceHead(photos[1], recipe: Step.edited(-20))
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        catalog.add(importJob, photos)
        catalog.treatAsImported([photos[0]])
        let job = LensDefaultsBatchJob(edits: service, codec: S20aCodec(), digester: FakeDigester(), record: { _ in nil },
                                       resolver: B1HImportDefaultsStepTests.FakeLensResolver())
        job.cameraPartItems = [.exposure]
        // "The defaults" add +0.30 to what the import state holds, so the order is visible in the result.
        job.cameraPart = { recipe, _ in (recipe.with(exposure: .clamping(hundredths: recipe.exposure.hundredths + 30)), nil) }
        let batch = try #require(await job.startImportDefaults(job: importJob, lens: false, reader: catalog))
        #expect(await S05EditServiceTests.waitUntil { !job.isRunning && service.pendingCount == 0 })
        let items = store.items(of: batch)
        #expect(items.map(\.status) == [.applied, .skipped, .applied])
        #expect(items[0].beforeRevision == preset, "made on the import's preset step, not on the baseline")
        #expect(photos.map { store.exposure($0) } == [80, -20, 30], "baseline → import preset → import defaults; the edited photo is kept")
        #expect(store.allRecordedItems.first { $0.status == .skipped }?.reason == ImportDefaultsScope.editedSinceImportReason)
        // The scope rule itself: the catalog's word wins over the revision identity.
        let head = try #require(try await store.developHeads(for: [photos[1]]).first)
        #expect(head.asImported == false && !ImportDefaultsScope.isUntouched(head))
    }

    @MainActor
    @Test("A stated lens switch wins: on without a profile gets the photo's own profile and keeps switch and amounts; off stays off; none available is said; unstated photos get the default")
    func statedLensFieldsWin() async throws {
        let store = FakeEditStore()
        let requested = LensProfileValues.identity.with(enabled: true).with(.distortion, 80) // a sidecar's LensProfileEnable=1 and its amount
        let photos = [VariantID(), VariantID(), VariantID()]
        store.addVariant(photos[0], asset: Sync.asset, recipe: try Self.recipe(requested))
        store.addVariant(photos[1], asset: Sync.asset, recipe: S05EditServiceTests.baselineBytes()) // its sidecar says "off"
        store.addVariant(photos[2], asset: Sync.asset, recipe: S05EditServiceTests.baselineBytes()) // nothing stated
        let service = await Sync.ready(store)
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        catalog.add(importJob, photos, completedAskingFor: ImportDefaultsParts(lens: true, camera: false))
        let assignment = try S17bLensCommandsTests.assignment()
        // Every photo's CA switch is "stated" here so the fake codec's recipes hold no caAuto operation.
        let stated: [VariantID: ImportStatedLensFields] = [
            photos[0]: ImportStatedLensFields(enable: true, chromaticAberration: true),
            photos[1]: ImportStatedLensFields(enable: true, chromaticAberration: true),
            photos[2]: ImportStatedLensFields(enable: false, chromaticAberration: true),
        ]
        func job(_ resolver: Resolver) -> LensDefaultsBatchJob {
            let job = LensDefaultsBatchJob(
                edits: service, codec: FakeRecipeCodec(), digester: FakeDigester(),
                record: { variant in try? INT2LibraryTurnTests.record(store, variant) }, resolver: resolver
            )
            job.importStatedLens = { _ in stated }
            return job
        }
        let step = job(Resolver(assignment))
        let batch = try #require(await step.startImportDefaults(job: importJob, lens: true, reader: catalog))
        #expect(await S05EditServiceTests.waitUntil { !step.isRunning && service.pendingCount == 0 })
        #expect(store.items(of: batch).map(\.status) == [.applied, .skipped, .applied])
        let own = try Self.lens(store, photos[0])
        #expect(own.profile == assignment.profile && own.enabled && own.scales[.distortion] == 80, "its own profile; the stated switch and amount kept")
        #expect(try Self.lens(store, photos[1]) == .identity, "a stated off is never switched on and gets no profile")
        #expect(store.allRecordedItems.first { $0.status == .skipped }?.reason == SidecarLensRule.skipReason)
        let filled = try Self.lens(store, photos[2])
        #expect(filled.profile == assignment.profile && filled.enabled, "nothing stated: the default assigns and switches on")

        // No profile of ours matches: the stated switch stays stored and the item says so.
        let lonely = VariantID()
        store.addVariant(lonely, asset: Sync.asset, recipe: try Self.recipe(requested))
        let second = JobID()
        catalog.add(second, [lonely], completedAskingFor: ImportDefaultsParts(lens: true, camera: false))
        let none = job(Resolver(nil))
        none.importStatedLens = { _ in [lonely: ImportStatedLensFields(enable: true, chromaticAberration: true)] }
        let other = try #require(await none.startImportDefaults(job: second, lens: true, reader: catalog))
        #expect(await S05EditServiceTests.waitUntil { !none.isRunning && service.pendingCount == 0 })
        #expect(store.items(of: other).map(\.status) == [.skipped])
        #expect(store.allRecordedItems.last?.reason == SidecarLensRule.profileUnavailableReason)
        #expect(try Self.lens(store, lonely) == requested, "the switch is stored as the sidecar stated it")
        #expect(SidecarLensRule.text(for: SidecarLensRule.profileUnavailableReason) == "lens profile requested by the sidecar, none available")
        // The batch report shows words, not the token.
        func shown(_ reason: String) -> String {
            DevelopBatchReport.Row(itemIndex: 0, variantID: lonely, status: .skipped, reason: reason, notes: []).reasonText
        }
        #expect(shown(SidecarLensRule.profileUnavailableReason) == "lens profile requested by the sidecar, none available")
        #expect(shown(ImportDefaultsScope.editedSinceImportReason) == "developed since import; the import defaults were not applied over it")
        #expect(shown(ImportDefaultsScope.removedReason) == "removed from the catalog before the import defaults reached it")
        #expect(shown("someOtherToken") == "someOtherToken")
    }
}

/// Batch B1-H, orchestrator correction of 2026-10-12: only commands that change the develop recipe
/// make a photo "edited since import". People flag, rate, label and keyword right after an import,
/// often while the step still runs; those photos still get their defaults. A Library rotate is a
/// develop batch and does count. An edit followed by an undo back to the import state does not.
@Suite("Batch B1-H application: rating and labelling do not block import defaults; develop changes do", .serialized)
struct B1HImportStateCommandsTests {
    typealias Sync = S20aSyncServiceTests
    typealias Step = B1HImportDefaultsStepTests

    @MainActor
    @Test("Rated during the step, labelled and flagged before it: still defaulted, the marks kept; a Library rotate and a standing edit are skipped; an undone edit is as imported")
    func metadataCommandsDoNotBlockDefaults() async throws {
        let store = FakeEditStore()
        let photos = Sync.photos(store, 6)
        let service = await Sync.ready(store)
        let importJob = JobID()
        let catalog = B1HImportDefaultsCatalog(store)
        catalog.add(importJob, photos)

        // Before the step: photo 1 is labelled and flagged; photo 2 is turned in Library (a develop batch);
        // photo 3 is edited in Develop and the edit stands; photo 4 is edited and the edit is undone.
        _ = service.setMetadata(.colorLabel(.red), on: [photos[1]], scope: .active)
        _ = service.setMetadata(.pick(.picked), on: [photos[1]], scope: .active)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        // What a Library rotate leaves: one `edit` revision of a develop batch item (the fake codec of this
        // service cannot write a crop, so the revision is put there directly; that `develop.rotateRight` is not
        // a metadata-only kind is the catalog predicate's part, checked against the fixture in the light lane).
        store.forceHead(photos[2], recipe: Step.edited(1), label: "Rotate Right")
        await Sync.edit(service, store, photos[3], 45)
        await Sync.edit(service, store, photos[4], 45)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        service.prepare(Sync.record(store, photos[4]))
        service.undo(photos[4])
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.exposure(photos[4]) == 0 })

        let heads = Dictionary(uniqueKeysWithValues: try await store.developHeads(for: photos).map { ($0.variantID, $0) })
        #expect(heads[photos[0]]?.asImported == true && heads[photos[1]]?.asImported == true, "a label and a flag keep the import state")
        #expect(heads[photos[3]]?.asImported == false, "a standing Develop edit does not")
        #expect(heads[photos[4]]?.asImported == true, "an edit that was undone is not on the way from the head to the baseline")
        #expect(heads[photos[2]]?.asImported == false, "a Library rotate is a develop change")

        // While the first photo is planned, the user rates photo 5. The camera-part stand-in adds +0.30 to
        // whatever the photo holds.
        let job = Step.job(service)
        job.cameraPart = { recipe, variant in
            if variant == photos[0] { await MainActor.run { _ = service.setMetadata(.rating(try! Rating(4)), on: [photos[5]], scope: .active) } }
            return (recipe.with(exposure: .clamping(hundredths: recipe.exposure.hundredths + 30)), nil)
        }
        let batch = try #require(await job.startImportDefaults(job: importJob, lens: false, reader: catalog))
        #expect(await S05EditServiceTests.waitUntil(10) { !job.isRunning && service.pendingCount == 0 })
        let items = store.items(of: batch)
        #expect(items.map(\.variantID) == photos)
        #expect(items.map(\.status) == [.applied, .applied, .skipped, .skipped, .applied, .applied], "\(items.map(\.status))")
        #expect(store.exposure(photos[1]) == 30 && store.metadata(photos[1])?.colorLabel == .red && store.metadata(photos[1])?.pick == .picked,
                "labelled and flagged before the step: defaulted, and the marks are kept")
        #expect(store.exposure(photos[5]) == 30 && store.metadata(photos[5])?.rating.stars == 4, "rated while the step ran: still defaulted")
        #expect(store.exposure(photos[3]) == 45 && store.exposure(photos[2]) == 1, "the standing edit and the turned photo are never written over")
        #expect(store.exposure(photos[4]) == 30, "the undone edit left the photo as imported")
        #expect(store.allRecordedItems.filter { $0.status == .skipped }.allSatisfy { $0.reason == ImportDefaultsScope.editedSinceImportReason })
        #expect(await S05EditServiceTests.waitUntil { catalog.state(importJob) == .finished })
    }
}

/// Batch B1-H, decided work F (S21d × S19d): an export written beside its original by "same folder
/// as original" has the name of a companion of that RAW (IMG_0001.jpg beside IMG_0001.CR3).
/// Synchronize Folder lists it as this catalog's export (D8) and never attaches it as a rendered
/// sidecar; a camera JPEG found beside its RAW still attaches.
@Suite("Batch B1-H application: Synchronize Folder and exports written beside their originals", .serialized)
struct B1HSyncExportTests {
    @Test("The scan counts an export beside its RAW as exported, not as a companion; the sync job reports it and attaches only the real companion")
    func exportBesideItsOriginalIsNotACompanion() async throws {
        let h = S19dImportOptionsTests.Harness()
        let store = try await h.open()
        let catalog = try #require(h.factory.stores.withLock { $0.last })
        let exports = MemoryExportStore(gates: Gates())
        catalog.exports.withLock { $0 = exports }
        h.put("/photos/a/IMG_0001.CR3", "raw 1")
        h.put("/photos/a/IMG_0002.CR3", "raw 2")
        _ = try await h.run(ImportRequest(mode: .add, source: S19dImportOptionsTests.url("/photos"), destination: nil))
        #expect(store.assetCount == 2)
        let root = try #require(try await store.sourceRoots(role: .addSource).first)
        h.put("/photos/a/IMG_0001.jpg", "the export of IMG_0001, written beside it")
        h.put("/photos/a/IMG_0002.JPG", "a camera JPEG found later")
        exports.markExported("a/IMG_0001.jpg")

        let sync = FolderSyncCoordinator(sessions: h.sessions, resolver: SourceRootResolver(sessions: h.sessions, sourceAccess: FakeSourceAccess()),
                                         imports: h.coordinator, fileAccess: h.files)
        let plan = try await sync.scan(rootID: root.rootID, folder: "a", token: CancellationToken())
        #expect(plan.summary.exported == 1 && plan.exportedExamples == ["a/IMG_0001.jpg"], "\(plan.summary)")
        #expect(plan.summary.newCompanions == 1 && plan.summary.newPhotos == 0, "\(plan.summary)")

        let job = try await h.coordinator.startSync(rootID: root.rootID, folder: "a")
        try await h.waitIdle()
        let items = store.items(job)
        let export = try #require(items.first { $0.relativePath == "a/IMG_0001.jpg" })
        #expect(export.state == .unsupported && export.detail == ImportOutcomeDetail.exportedByTruongRoom, "never attached, never a photo")
        #expect(items.first { $0.relativePath == "a/IMG_0002.JPG" }?.detail == ImportOutcomeDetail.attachedSidecar)
        #expect(store.assetCount == 2, "no photo was added")
    }

    @Test("Decision 6: a regular Add import never attaches this catalog's export as a companion either; a camera JPEG still attaches")
    func regularImportNeverAttachesAnExport() async throws {
        let h = S19dImportOptionsTests.Harness()
        let store = try await h.open()
        let catalog = try #require(h.factory.stores.withLock { $0.last })
        let exports = MemoryExportStore(gates: Gates())
        catalog.exports.withLock { $0 = exports }
        h.put("/photos/a/IMG_0001.CR3", "raw 1")
        h.put("/photos/a/IMG_0001.jpg", "this catalog's export of another photo, found beside a RAW of that name")
        h.put("/photos/a/IMG_0002.CR3", "raw 2")
        h.put("/photos/a/IMG_0002.JPG", "the camera's JPEG")
        exports.markExported("a/IMG_0001.jpg")
        let job = try await h.run(ImportRequest(mode: .add, source: S19dImportOptionsTests.url("/photos"), destination: nil))
        let items = store.items(job)
        let export = try #require(items.first { $0.relativePath == "a/IMG_0001.jpg" })
        #expect(export.state == .unsupported && export.detail == ImportOutcomeDetail.exportedByTruongRoom)
        #expect(items.first { $0.relativePath == "a/IMG_0002.JPG" }?.detail == ImportOutcomeDetail.attachedSidecar)
        #expect(store.assetCount == 2)
    }
}

/// Batch B1-H, decided work G (S19d × S15): a preset chosen at import is frozen once for the job;
/// each photo's step takes that photo's own grain seed, as a Develop apply does. Without the seed
/// the preset's grain was dropped while the step was still recorded.
@Suite("Batch B1-H application: a preset at import seeds grain for each photo", .serialized)
struct B1HImportPresetGrainTests {
    @Test("The import preset step of each photo carries that photo's derived grain seed")
    func grainSeededPerPhoto() async throws {
        let h = S19dImportOptionsTests.Harness()
        let store = try await h.open()
        h.put("/card/IMG_0001.CR3", "raw 1")
        h.put("/card/IMG_0002.CR3", "raw 2")
        let application = PresetApplication(
            presetID: PresetID(), versionID: PresetVersionID(), sourceHash: FakeDigester.digest(Data("preset".utf8)),
            capabilityHash: FakeDigester.digest(Data("capability".utf8)), tableVersion: "test", mode: .full, name: "Grainy", appliedRowIDs: ["FT-148"],
            delta: PresetRecipeDelta(settings: [PresetFieldTable.grainPath(.amount): .integer(25)])
        )
        _ = try await h.run(ImportRequest(mode: .add, source: S19dImportOptionsTests.url("/card"), destination: nil,
                                          preset: try ImportPresetChoice(application: application)))
        let registrations = store.registrationRows
        #expect(registrations.count == 2)
        var seeds: Set<UInt32> = []
        for registration in registrations {
            let step = try #require(registration.presetStep, "\(registration.locationRelativePath): \(registration.optionsNote ?? "no note")")
            let seed = GrainSeed.newOperation(for: registration.variantID)
            seeds.insert(seed)
            let intent = String(decoding: step.intent, as: UTF8.self)
            #expect(intent.contains("\"seed\":\(seed)"), "the step's preset names the new-operation seed: \(intent)")
        }
        #expect(seeds == [GrainSeed.lightroomLike], "ADR-103: two photos, one fixed seed (Lightroom's rule)")
    }
}

/// Batch B1-H, orchestrator decisions 3 and 8: a companion never attaches to a photo that was
/// removed from the catalog, and among several RAWs of one stem the companion's own metadata
/// decides (same camera model and capture time), never a guess.
@Suite("Batch B1-H application: companions of removed photos and of two RAWs with one stem", .serialized)
struct B1HCompanionPairingTests {
    typealias S19d = S19dImportOptionsTests

    @Test("Decision 8, the rule: one RAW of the same model and capture second pairs; none or several do not; a sub-second decides between two")
    func matchRule() {
        let cr3 = AssetID(), dng = AssetID()
        func facts(_ model: String?, _ time: Int64?) -> ImportPairing.Facts { ImportPairing.Facts(model: model, captureTime: time) }
        let raws = [(asset: cr3, facts: facts("Canon EOS R7", 1_782_052_623_250)), (asset: dng, facts: facts("Canon EOS R7", 1_782_052_700_000))]
        #expect(ImportPairing.match(companion: facts(" canon eos r7 ", 1_782_052_623_900), raws: raws) == cr3, "the same second, model compared loosely")
        #expect(ImportPairing.match(companion: facts("Canon EOS R10", 1_782_052_623_250), raws: raws) == nil, "another camera")
        #expect(ImportPairing.match(companion: facts("Canon EOS R7", 1_782_052_999_000), raws: raws) == nil, "another time")
        #expect(ImportPairing.match(companion: facts(nil, 1_782_052_623_250), raws: raws) == nil && ImportPairing.match(companion: facts("Canon EOS R7", nil), raws: raws) == nil)
        let burst = [(asset: cr3, facts: facts("Canon EOS R7", 1_782_052_623_250)), (asset: dng, facts: facts("Canon EOS R7", 1_782_052_623_750))]
        #expect(ImportPairing.match(companion: facts("Canon EOS R7", 1_782_052_623_750), raws: burst) == dng, "two in one second: the sub-second decides")
        #expect(ImportPairing.match(companion: facts("Canon EOS R7", 1_782_052_623_000), raws: burst) == nil, "no sub-second stated: no guess")
        #expect(ImportPairing.match(companion: facts("Canon EOS R7", 1_782_052_623_500), raws: burst) == nil, "a sub-second neither RAW has")
    }

    @Test("Decision 8 at import: IMG_1.JPG beside IMG_1.CR3 and IMG_1.DNG attaches to the RAW of its capture time; with two RAWs of that time it is its own photo, with the note")
    func twoRawsOneStem() async throws {
        let h = S19d.Harness(captureTimes: [
            "IMG_1.CR3": 1_782_052_623_000, "IMG_1.DNG": 1_782_052_700_000, "IMG_1.JPG": 1_782_052_623_000,
            "IMG_2.CR3": 1_782_053_000_000, "IMG_2.DNG": 1_782_053_000_000, "IMG_2.JPG": 1_782_053_000_000,
        ])
        let store = try await h.open()
        for name in ["IMG_1.CR3", "IMG_1.DNG", "IMG_1.JPG", "IMG_2.CR3", "IMG_2.DNG", "IMG_2.JPG"] { h.put("/card/\(name)", "bytes of \(name)") }
        let job = try await h.run(ImportRequest(mode: .add, source: S19d.url("/card"), destination: nil))
        let items = store.items(job)
        let paired = try #require(items.first { $0.relativePath == "IMG_1.JPG" })
        let raw = try #require(items.first { $0.relativePath == "IMG_1.CR3" })
        #expect(paired.detail == ImportOutcomeDetail.attachedSidecar && paired.assetID == raw.assetID, "attached to the RAW taken at its time")
        let own = try #require(items.first { $0.relativePath == "IMG_2.JPG" })
        #expect(own.state == .imported && own.detail != ImportOutcomeDetail.attachedSidecar && own.note == ImportOutcomeDetail.ambiguousPair,
                "two RAWs match: no guess; its own photo, and the report says why")
        #expect(store.assetCount == 5)
    }

    @Test("Decision 3: a companion of a photo removed from the catalog is listed by the scan and reported by the sync job; never attached, never a photo")
    func companionOfARemovedPhoto() async throws {
        let h = S19d.Harness()
        let store = try await h.open()
        h.put("/photos/a/IMG_0001.CR3", "raw 1")
        h.put("/photos/a/IMG_0002.CR3", "raw 2")
        _ = try await h.run(ImportRequest(mode: .add, source: S19d.url("/photos"), destination: nil))
        let root = try #require(try await store.sourceRoots(role: .addSource).first)
        store.markRemoved(relativePath: "a/IMG_0001.CR3")
        h.put("/photos/a/IMG_0001.JPG", "found later beside the removed photo's RAW")
        h.put("/photos/a/IMG_0002.JPG", "found later beside a photo that is still in the catalog")
        let sync = FolderSyncCoordinator(sessions: h.sessions, resolver: SourceRootResolver(sessions: h.sessions, sourceAccess: FakeSourceAccess()),
                                         imports: h.coordinator, fileAccess: h.files)
        let plan = try await sync.scan(rootID: root.rootID, folder: "a", token: CancellationToken())
        #expect(plan.summary.removedPhotoCompanions == 1 && plan.summary.newCompanions == 1 && plan.summary.newPhotos == 0, "\(plan.summary)")
        let job = try await h.coordinator.startSync(rootID: root.rootID, folder: "a")
        try await h.waitIdle()
        let items = store.items(job)
        let orphan = try #require(items.first { $0.relativePath == "a/IMG_0001.JPG" })
        #expect(orphan.state == .unsupported && orphan.detail == ImportOutcomeDetail.belongsToRemovedPhoto)
        #expect(items.first { $0.relativePath == "a/IMG_0002.JPG" }?.detail == ImportOutcomeDetail.attachedSidecar)
        #expect(store.assetCount == 2, "nothing was imported as a photo")
        #expect(ImportOutcomeText.reason(code: nil, detail: ImportOutcomeDetail.belongsToRemovedPhoto)
            == "Belongs to a photo that was removed from the catalog; not imported")
    }
}
