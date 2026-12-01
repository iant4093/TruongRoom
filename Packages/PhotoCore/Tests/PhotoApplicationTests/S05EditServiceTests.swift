import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// T17 (committer), T18 (checkpoint cadence) and the main-actor facade (S05 brief sections
/// 2–3) against an in-memory store with the S05 semantics.
@Suite("S05 durable command path: committer, cadence, facade", .serialized)
struct S05EditServiceTests {
    static let asset = AssetID()

    static func baselineBytes(_ asset: AssetID = asset) -> Data {
        try! RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset))
    }

    static func record(_ variant: VariantID, head: RevisionID, asset: AssetID = asset, generation: Int64 = 0) -> DevelopSourceRecord {
        let bytes = baselineBytes(asset)
        return DevelopSourceRecord(
            variantID: variant, assetID: asset, sourceHash: nil, rootID: SourceRootID(), relativePath: "a.CR3", orientation: 1,
            declaredWidth: 10, declaredHeight: 10, verifiedSize: 1, verifiedModificationNanoseconds: nil, availability: .available,
            headRevisionID: head, headRecipe: bytes, headRecipeHash: FakeDigester.digest(bytes), make: nil, model: nil,
            generation: try! VariantGeneration(generation), recipe: DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        )
    }

    @MainActor
    static func service(_ store: FakeEditStore) -> DurableEditController {
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), osRawIdentity: { "26A434" }
        ))
        service.catalogChanged(store: store, writable: true)
        return service
    }

    @MainActor
    static func waitUntil(_ timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    static func gesture(_ kind: EditGestureKind = .pointer) -> GestureReference {
        GestureReference(gestureID: GestureID(), kind: kind, pin: DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9"))
    }

    // MARK: T17 committer

    @Test("T17: FIFO, bound 16, halt on failure (later commands not attempted), retry by the same IDs")
    func committer() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        var head = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let reports = ReportLog()
        let committer = EditCommitter(store: store, barriers: nil) { id, result in reports.append(id, result) }
        var commits: [RevisionCommit] = []
        for index in 0..<3 {
            let new = RevisionID()
            let bytes = try RecipeEncoder.encode(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .clamping(hundredths: 10 * (index + 1))))
            commits.append(RevisionCommit(
                commandID: CommandID(), kind: EditCommandKind.exposure, intent: Data("intent-\(index)".utf8), variantID: variant,
                baseRevisionID: head, expectedGeneration: try VariantGeneration(Int64(index)), newRevisionID: new,
                historyEventID: HistoryEventID(), action: .edit, label: "Exposure", recipe: bytes, recipeHash: FakeDigester.digest(bytes)
            ))
            head = new
        }
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 1)]
        store.closeGate()
        for commit in commits { #expect(await committer.enqueue(.revision(commit))) }
        // The first is in flight at the gate; fill the queue to its bound.
        for _ in 0..<(EditCommitter.capacity - 3) {
            #expect(await committer.enqueue(.revision(commits[0])))
        }
        #expect(await committer.enqueue(.revision(commits[0])) == false, "admission past 16 is refused")
        _ = await committer.dropAll() // keeps only the in-flight command
        for commit in commits.dropFirst() { #expect(await committer.enqueue(.revision(commit))) }
        store.openGate()
        #expect(await Self.waitUntilAsync { reports.count >= 1 })
        #expect(reports.first?.1.failureCode == .diskFull)
        #expect(await committer.isHalted)
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.attempts == [commits[0].commandID], "later commands are not attempted while halted")
        await committer.retry()
        #expect(await Self.waitUntilAsync { reports.count == 4 })
        #expect(store.attempts == [commits[0].commandID, commits[0].commandID, commits[1].commandID, commits[2].commandID],
                "retry resubmits the failed command (same ID) then the held ones in order")
        #expect(store.head(variant)?.0 == commits[2].newRevisionID && store.head(variant)?.1 == 3)
    }

    static func waitUntilAsync(_ timeout: Double = 5, _ condition: @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: T18 cadence

    @Test("T18: no checkpoint before 1 s; at most one per second; latest value wins; constant motion keeps checkpointing")
    func cadence() {
        var cadence = CheckpointCadence(startedAt: 100)
        #expect(cadence.nextDue == nil, "nothing changed yet")
        cadence.valueChanged()
        #expect(cadence.nextDue == 101 && !cadence.isDue(at: 100.9) && cadence.isDue(at: 101))
        var writes: [Double] = []
        var time = 100.0
        // Constant motion: a change every 16 ms for 5 s; the writer finishes each write at once.
        while time < 105 {
            cadence.valueChanged()
            if cadence.isDue(at: time) {
                let version = cadence.beginWrite(at: time)
                #expect(cadence.nextDue == nil, "one slot: never queued behind an in-flight write")
                cadence.endWrite(version: version)
                writes.append(time)
            }
            time += 0.016
        }
        #expect(writes.count >= 4 && writes.count <= 5, "\(writes)")
        #expect(writes.first.map { $0 >= 101 } == true)
        for (earlier, later) in zip(writes, writes.dropFirst()) { #expect(later - earlier >= 1.0) }
        // No change since the last write: nothing is due.
        let version = cadence.beginWrite(at: time)
        cadence.endWrite(version: version)
        #expect(cadence.nextDue == nil)
    }

    // MARK: Facade

    @MainActor
    @Test("Submit: Saving… then Saved naming the exact revision; a second gesture queues on the predicted head")
    func submitAndSaved() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let service = Self.service(store)
        #expect(await Self.waitUntil { service.isReady })
        service.prepare(Self.record(variant, head: baseline))
        #expect(service.saveState == .nothingToSave)
        store.closeGate()
        let first = try #require(service.submit(.setExposure(.clamping(hundredths: 37)), to: variant, gesture: Self.gesture()))
        let second = try #require(service.submit(.setExposure(.clamping(hundredths: 50)), to: variant, gesture: Self.gesture()))
        #expect(service.saveState == .saving(pending: 2, waitingForDisk: false))
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Exposure"))
        #expect(service.redoStep(for: variant).enabled == false)
        store.openGate()
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        guard case .saved(let sequence, let revision) = service.saveState else {
            Issue.record("not saved: \(service.saveState)")
            return
        }
        #expect(revision == second.newRevisionID)
        #expect(service.saveState.accessibilityValue == "saved seq=\(sequence.rawValue) rev=\(revision)")
        #expect(store.head(variant)?.0 == second.newRevisionID && store.head(variant)?.1 == 2, "the second queued on the first (predicted)")
        #expect(first.newRevisionID != nil)
        // The first edit pinned the decoder; the recipe is exposure-only otherwise.
        let saved = String(decoding: store.recipe(second.newRevisionID!) ?? Data(), as: UTF8.self)
        #expect(saved.contains(#""decoderSelection":"pinned""#) && saved.contains(#""ev":0.5"#))
    }

    @MainActor
    @Test("Undo/redo wait for the variant's pending commands, move to parent(head) and back; a new edit clears redo")
    func undoRedo() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let service = Self.service(store)
        #expect(await Self.waitUntil { service.isReady })
        service.prepare(Self.record(variant, head: baseline))
        let shown = ShownLog()
        service.onPredictedHeadChanged = { _, recipe in shown.values.append(recipe.exposure.hundredths) }
        let edit = try #require(service.submit(.setExposure(.clamping(hundredths: 20)), to: variant, gesture: Self.gesture()))
        service.undo(variant)
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == baseline, "undo returned to the baseline after the edit was saved")
        #expect(shown.values == [0])
        service.redo(variant)
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == edit.newRevisionID)
        service.undo(variant)
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        _ = service.submit(.setExposure(.clamping(hundredths: -10)), to: variant, gesture: Self.gesture())
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        let state = try await store.historyState(for: variant)
        #expect(state.redo == nil && state.undo?.target == baseline, "a new edit branches from the baseline and clears redo")
        #expect(await Self.waitUntil { service.redoStep(for: variant).enabled == false })
    }

    @MainActor
    @Test("A failure halts: banner, edits refused, Retry by the same IDs saves exactly once; Discard returns to the saved head")
    func failureRetryDiscard() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let service = Self.service(store)
        #expect(await Self.waitUntil { service.isReady })
        service.prepare(Self.record(variant, head: baseline))
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 1)]
        let ticket = try #require(service.submit(.setExposure(.clamping(hundredths: 30)), to: variant, gesture: Self.gesture()))
        #expect(await Self.waitUntil { service.failure != nil })
        #expect(service.failure?.code == .diskFull && service.failure?.canRetry == true)
        #expect(service.saveState == .failed(code: .diskFull, pending: 1))
        #expect(service.submit(.setExposure(.clamping(hundredths: 40)), to: variant, gesture: Self.gesture()) == nil, "no new edits until resolved")
        #expect(service.undoStep(for: variant).enabled == false)
        service.retryFailed()
        #expect(await Self.waitUntil { service.pendingCount == 0 && service.saveState.isSaved })
        #expect(store.head(variant)?.0 == ticket.newRevisionID)
        #expect(store.attempts.filter { $0 == ticket.commandID }.count == 2, "the same command ID was attempted twice, saved once")

        // A second failure, discarded: back to the acknowledged head, nothing Saved falsely.
        store.failures = [(PhotoError(.ioFailure, retryability: .permanent, safeDiagnostic: "injected EIO fsync"), 1)]
        let shown = ShownLog()
        service.onPredictedHeadChanged = { _, recipe in shown.values.append(recipe.exposure.hundredths) }
        _ = service.submit(.setExposure(.clamping(hundredths: 90)), to: variant, gesture: Self.gesture())
        #expect(await Self.waitUntil { service.failure != nil })
        #expect(service.failure?.canRetry == false, "a permanent I/O failure offers Discard only")
        await service.discardFailed(preserveRecovery: false)
        #expect(service.failure == nil && service.pendingCount == 0)
        #expect(shown.values.last == 30, "the slider returns to the last acknowledged value")
        #expect(store.head(variant)?.0 == ticket.newRevisionID)
    }

    @MainActor
    @Test("Backpressure: at 16 pending the 17th gesture is refused with 'Saving… waiting for disk'")
    func backpressure() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let service = Self.service(store)
        #expect(await Self.waitUntil { service.isReady })
        service.prepare(Self.record(variant, head: baseline))
        store.closeGate()
        for index in 0..<EditCommitter.capacity {
            #expect(service.submit(.setExposure(.clamping(hundredths: index + 1)), to: variant, gesture: Self.gesture()) != nil)
        }
        #expect(service.editBlockedReason == "Saving… waiting for disk")
        #expect(service.submit(.setExposure(.clamping(hundredths: 99)), to: variant, gesture: Self.gesture()) == nil)
        #expect(service.saveState == .saving(pending: 16, waitingForDisk: true))
        store.openGate()
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.1 == 16, "every accepted gesture is one revision; none merged")
        #expect(await service.drain(timeout: .seconds(1)) == .drained)
    }

    @MainActor
    @Test("Launch recovery: a checkpoint on the head becomes a 'Recovered' revision; a stale one is discarded; ready after")
    func launchRecovery() async throws {
        let store = FakeEditStore()
        let fresh = VariantID()
        let staleVariant = VariantID()
        let freshHead = store.addVariant(fresh, asset: Self.asset, recipe: Self.baselineBytes())
        let staleAsset = AssetID()
        let staleHead = store.addVariant(staleVariant, asset: staleAsset, recipe: Self.baselineBytes(staleAsset))
        let bytes = try RecipeEncoder.encode(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .clamping(hundredths: 77)))
        _ = try await store.writeCheckpoint(GestureCheckpoint(
            gestureID: GestureID(), variantID: fresh, baseRevisionID: freshHead, baseGeneration: .initial, checkpointSequence: 1,
            recipe: bytes, recipeHash: FakeDigester.digest(bytes), recordedAtMilliseconds: 0
        ))
        let staleBytes = try RecipeEncoder.encode(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: staleAsset), exposure: .clamping(hundredths: 5)))
        _ = try await store.writeCheckpoint(GestureCheckpoint(
            gestureID: GestureID(), variantID: staleVariant, baseRevisionID: staleHead, baseGeneration: .initial, checkpointSequence: 1,
            recipe: staleBytes, recipeHash: FakeDigester.digest(staleBytes), recordedAtMilliseconds: 0
        ))
        // The stale variant moved on after its checkpoint was written.
        let move = RevisionID()
        _ = try await store.commitRevision(RevisionCommit(
            commandID: CommandID(), kind: EditCommandKind.exposure, intent: Data("x".utf8), variantID: staleVariant, baseRevisionID: staleHead,
            expectedGeneration: .initial, newRevisionID: move, historyEventID: HistoryEventID(), action: .edit, label: "Exposure",
            recipe: staleBytes, recipeHash: FakeDigester.digest(staleBytes)
        ))
        _ = try await store.writeCheckpoint(GestureCheckpoint(
            gestureID: GestureID(), variantID: staleVariant, baseRevisionID: staleHead, baseGeneration: .initial, checkpointSequence: 1,
            recipe: staleBytes, recipeHash: FakeDigester.digest(staleBytes), recordedAtMilliseconds: 0
        ))
        let service = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester()))
        service.catalogWillChange()
        #expect(!service.isReady)
        service.catalogChanged(store: store, writable: true)
        #expect(await Self.waitUntil { service.isReady })
        #expect(service.recoveryNotice == "Recovered 1 unfinished edit")
        let state = try await store.historyState(for: fresh)
        #expect(state.undo?.target == freshHead && state.undo?.label == "Recovered Exposure (not saved before quit)", "⌘Z removes it")
        #expect(store.checkpointCount == 0, "the recovered and the stale checkpoint are both gone")
        #expect(service.saveState.isSaved, "Saved only after the recovery command was acknowledged")
    }

    @MainActor
    @Test("Checkpoints: written 1 s into a gesture while it changes; the final commit removes it; Escape deletes it")
    func gestureCheckpoints() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let clock = TestClock()
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }
        ))
        service.catalogChanged(store: store, writable: true)
        #expect(await Self.waitUntil { service.isReady })
        service.prepare(Self.record(variant, head: baseline))
        let gesture = Self.gesture()
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 10), pin: gesture.pin)
        #expect(service.saveState == .saving(pending: 0, waitingForDisk: false), "Saving… while a gesture changes the value")
        try await Task.sleep(for: .milliseconds(300))
        #expect(store.checkpointCount == 0, "no checkpoint before 1 s")
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 20), pin: gesture.pin)
        #expect(await Self.waitUntil { store.checkpointCount == 1 })
        _ = service.submit(.setExposure(.clamping(hundredths: 20)), to: variant, gesture: gesture)
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        #expect(store.checkpointCount == 0, "the final commit removed the checkpoint")

        let cancelled = Self.gesture()
        service.gestureChanged(cancelled.gestureID, variantID: variant, exposure: .clamping(hundredths: 30), pin: cancelled.pin)
        clock.advance(1.1)
        service.gestureChanged(cancelled.gestureID, variantID: variant, exposure: .clamping(hundredths: 31), pin: cancelled.pin)
        #expect(await Self.waitUntil { store.checkpointCount == 1 })
        service.gestureCancelled(cancelled.gestureID)
        #expect(await Self.waitUntil { store.checkpointCount == 0 }, "Escape removes the gesture's checkpoint")
    }

    /// A controller on `store` with one prepared variant, as after a launch.
    @MainActor
    private static func launched(on store: FakeEditStore, variant: VariantID, head: RevisionID, clock: TestClock) async -> DurableEditController {
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }
        ))
        service.catalogChanged(store: store, writable: true)
        _ = await waitUntil { service.isReady }
        service.prepare(record(variant, head: head))
        return service
    }

    @MainActor
    @Test("Escape while the gesture's first checkpoint write is in flight: the checkpoint is deleted once the write lands; nothing is recovered at the next launch")
    func escapeRacesTheFirstCheckpointWrite() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let clock = TestClock()
        let service = await Self.launched(on: store, variant: variant, head: baseline, clock: clock)
        // The first checkpoint write reaches the store and is held open there.
        store.checkpointWriteGate.close()
        let gesture = Self.gesture()
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 30), pin: gesture.pin)
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 31), pin: gesture.pin)
        #expect(await Self.waitUntil { store.checkpointWriteGate.waiting == 1 }, "the first write is in flight")
        #expect(store.checkpointCount == 0 && store.completedCheckpointWrites == 0)
        // Escape arrives before the write is acknowledged. It does not wait for the write.
        service.gestureCancelled(gesture.gestureID)
        #expect(service.saveState == .nothingToSave, "the cancelled gesture leaves nothing to save; Escape did not wait for the write")
        #expect(store.completedCheckpointDeletes == 0, "nothing is deleted before the write has landed")
        // The write completes; the delete is chained after it.
        store.checkpointWriteGate.open()
        #expect(await Self.waitUntil { store.completedCheckpointWrites == 1 && store.completedCheckpointDeletes == 1 }, "the delete followed the write")
        #expect(store.checkpointCount == 0, "the store holds no checkpoint of the cancelled gesture")
        // "Relaunch": a new controller on the same store finds nothing to recover.
        let relaunched = await Self.launched(on: store, variant: variant, head: baseline, clock: clock)
        #expect(relaunched.recoveryNotice == nil)
        let state = try await store.historyState(for: variant)
        #expect(state.head == baseline && state.undo == nil, "no 'Recovered' step: the cancelled edit did not come back")
        // A later gesture on the same photo checkpoints and commits as before.
        let next = Self.gesture()
        service.gestureChanged(next.gestureID, variantID: variant, exposure: .clamping(hundredths: 40), pin: next.pin)
        clock.advance(1.1)
        service.gestureChanged(next.gestureID, variantID: variant, exposure: .clamping(hundredths: 41), pin: next.pin)
        #expect(await Self.waitUntil { store.checkpointCount == 1 })
        _ = service.submit(.setExposure(.clamping(hundredths: 41)), to: variant, gesture: next)
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        #expect(store.checkpointCount == 0, "the final commit removed its checkpoint")
    }

    @MainActor
    @Test("Escape after the checkpoint write was acknowledged (as before): deleted; nothing is recovered at the next launch")
    func escapeAfterAnAcknowledgedCheckpoint() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let clock = TestClock()
        let service = await Self.launched(on: store, variant: variant, head: baseline, clock: clock)
        let gesture = Self.gesture()
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 30), pin: gesture.pin)
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 31), pin: gesture.pin)
        #expect(await Self.waitUntil { store.completedCheckpointWrites == 1 && store.checkpointCount == 1 })
        try await Task.sleep(for: .milliseconds(50)) // the acknowledgement has reached the controller
        service.gestureCancelled(gesture.gestureID)
        #expect(await Self.waitUntil { store.completedCheckpointDeletes == 1 })
        #expect(store.checkpointCount == 0)
        let relaunched = await Self.launched(on: store, variant: variant, head: baseline, clock: clock)
        #expect(relaunched.recoveryNotice == nil)
        #expect(try await store.historyState(for: variant).head == baseline)
    }

    @MainActor
    @Test("A kill between the in-flight write's completion and the delete: the next launch recovers the checkpointed value as an undoable 'Recovered' step (the stated window)")
    func killBetweenTheWriteAndTheDelete() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let clock = TestClock()
        let service = await Self.launched(on: store, variant: variant, head: baseline, clock: clock)
        store.checkpointWriteGate.close()
        store.checkpointDeleteGate.close()
        let gesture = Self.gesture()
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 30), pin: gesture.pin)
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 31), pin: gesture.pin)
        #expect(await Self.waitUntil { store.checkpointWriteGate.waiting == 1 })
        service.gestureCancelled(gesture.gestureID)
        // The write lands; the process dies before its delete does (the delete never passes its gate
        // in this "process").
        store.checkpointWriteGate.open()
        #expect(await Self.waitUntil { store.completedCheckpointWrites == 1 && store.checkpointDeleteGate.waiting == 1 })
        #expect(store.checkpointCount == 1, "the durable state in the window: the last checkpoint of the cancelled gesture")
        // The next launch cannot tell this from a kill an instant before Escape: it recovers the
        // checkpointed value as one step that ⌘Z removes. (No stale or foreign value; nothing is lost.)
        let relaunched = await Self.launched(on: store, variant: variant, head: baseline, clock: clock)
        #expect(await Self.waitUntil { relaunched.recoveryNotice != nil })
        #expect(relaunched.recoveryNotice == "Recovered 1 unfinished edit")
        let state = try await store.historyState(for: variant)
        #expect(state.head != baseline && state.undo?.target == baseline, "one recovered step on top of the baseline; ⌘Z removes it")
        #expect(state.undo?.label == "Recovered Exposure (not saved before quit)")
        // The dead process's delete, had it run after all, removes nothing that is still there.
        store.checkpointDeleteGate.open()
        #expect(await Self.waitUntil { store.completedCheckpointDeletes == 1 })
        #expect(store.checkpointCount == 0)
        #expect(try await store.historyState(for: variant).head == state.head)
    }

    @MainActor
    @Test("Keep for Recovery: the kept checkpoint is never lost; edits on that photo wait; it becomes 'Recovered' once writes succeed")
    func keptRecoveryIsRestored() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let other = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let otherBaseline = store.addVariant(other, asset: Self.asset, recipe: Self.baselineBytes())
        let clock = TestClock()
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }
        ))
        service.keptRestoreInterval = 0.05
        service.catalogChanged(store: store, writable: true)
        #expect(await Self.waitUntil { service.isReady })
        service.prepare(Self.record(variant, head: baseline))
        service.prepare(Self.record(other, head: otherBaseline))
        // A gesture writes a checkpoint, then the volume fills: the final commit and the first
        // restore attempts fail.
        let gesture = Self.gesture()
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 10), pin: gesture.pin)
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: -100), pin: gesture.pin)
        #expect(await Self.waitUntil { store.checkpointCount == 1 })
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 4)]
        _ = service.submit(.setExposure(.clamping(hundredths: -100)), to: variant, gesture: gesture)
        #expect(await Self.waitUntil { service.failure != nil })
        #expect(service.failure?.canKeepForRecovery == true)
        await service.discardFailed(preserveRecovery: true)
        #expect(service.keptForRecovery == [variant])
        #expect(service.editBlockedReason(for: variant) != nil, "the photo with a kept edit waits")
        #expect(service.editBlockedReason(for: other) == nil, "other photos stay editable")
        // Nothing on that photo can supersede or stale the kept checkpoint.
        let blocked = Self.gesture()
        service.gestureChanged(blocked.gestureID, variantID: variant, exposure: .clamping(hundredths: 50), pin: blocked.pin)
        #expect(service.submit(.setExposure(.clamping(hundredths: 50)), to: variant, gesture: blocked) == nil)
        #expect(service.undoStep(for: variant).enabled == false)
        #expect(store.checkpointCount == 1, "the kept checkpoint is still there")
        // Writes succeed again (the injected failures run out): it becomes a Recovered revision.
        #expect(await Self.waitUntil { service.keptForRecovery.isEmpty })
        let head = try await store.historyState(for: variant)
        #expect(head.head != baseline, "the head moved to the recovered revision")
        #expect(head.undo?.label == "Recovered Exposure (kept after a save failure)", "restored in the same session: no 'before quit'")
        #expect(store.checkpointCount == 0)
        #expect(service.recoveryNotice == "Recovered 1 kept edit")
        #expect(service.predictedRecipe(for: variant)?.exposure.hundredths == -100)
        #expect(service.editBlockedReason(for: variant) == nil, "editable again")
    }

    @MainActor
    @Test("Every edit revision pins its decoder: a gesture on an unpinned head without a resolved pin is refused")
    func editsAlwaysPinTheDecoder() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: Self.asset, recipe: Self.baselineBytes())
        let service = Self.service(store)
        #expect(await Self.waitUntil { service.isReady })
        service.prepare(Self.record(variant, head: baseline))
        let unpinned = GestureReference(gestureID: GestureID(), kind: .pointer, pin: nil)
        #expect(service.submit(.setExposure(.clamping(hundredths: 25)), to: variant, gesture: unpinned) == nil,
                "no unpinned edit revision is ever written")
        #expect(service.pendingCount == 0 && store.attempts.isEmpty)
        let pinned = try #require(service.submit(.setExposure(.clamping(hundredths: 25)), to: variant, gesture: Self.gesture()))
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        let recipe = try #require(service.predictedRecipe(for: variant))
        #expect(recipe.providerConfig.isPinned && recipe.providerConfig.decoderVersion == "9")
        #expect(store.head(variant)?.0 == pinned.newRevisionID)
        // Once pinned, later gestures inherit the pin even without one of their own.
        #expect(service.submit(.setExposure(.clamping(hundredths: 40)), to: variant, gesture: unpinned) != nil)
        #expect(await Self.waitUntil { service.pendingCount == 0 })
        #expect(service.predictedRecipe(for: variant)?.providerConfig.decoderVersion == "9")
    }
}

/// A manually advanced monotonic clock (seconds).
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double = 1000

    var now: Double {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ seconds: Double) {
        lock.lock()
        value += seconds
        lock.unlock()
    }
}

@MainActor
final class ShownLog {
    var values: [Int] = []
}

/// Committer reports, recorded on the main actor.
final class ReportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(CommandID, Result<EditAcknowledgement, PhotoError>)] = []

    @MainActor func append(_ id: CommandID, _ result: Result<EditAcknowledgement, PhotoError>) {
        lock.lock()
        entries.append((id, result))
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    var first: (CommandID, Result<EditAcknowledgement, PhotoError>)? {
        lock.lock()
        defer { lock.unlock() }
        return entries.first
    }
}

extension Result where Failure == PhotoError {
    var failureCode: PhotoErrorCode? {
        if case .failure(let error) = self { return error.code }
        return nil
    }
}
