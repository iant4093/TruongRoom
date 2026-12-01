import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// Batch B1-A's independent review (tip 9a0ab55c), should-fix items on the application layer:
/// 1 Auto Tone drops a result whose white balance changed meanwhile; 3 a failed re-render never
/// relabels a refined frame as a newer request's; 4 the refinement runner's commands keep their
/// order; 5 a white balance patch needs its companion; 6 decoder-upgrade refusals name their
/// cause; 7 a failed checkpoint delete is reported.
@Suite("B1-A review fixes: application layer", .serialized)
struct B1AReviewFixTests {
    // MARK: 1. Auto Tone (C-8)

    @Test("Auto Tone applies its result only to the same open, photo and white balance it analysed, with no gesture running")
    func autoToneDropsAChangedWhiteBalance() {
        let variant = VariantID()
        var asShot = ProviderOverrides.none
        var custom = ProviderOverrides.none
        custom[.neutralTemperature] = 5300
        custom[.neutralTint] = 16
        let run = AutoToneRun(openSerial: 4, variant: variant, overrides: asShot, look: .identity)
        #expect(run.accepts(openSerial: 4, activeVariant: variant, gestureActive: false, overrides: asShot, look: .identity))
        // The white balance shown changed while the analysis ran: the result is of another decode.
        #expect(!run.accepts(openSerial: 4, activeVariant: variant, gestureActive: false, overrides: custom, look: .identity))
        asShot[.colorNoiseReductionAmount] = 40
        #expect(!run.accepts(openSerial: 4, activeVariant: variant, gestureActive: false, overrides: asShot, look: .identity),
                "a provider noise-reduction change is another decode too")
        // The guards that were there before still hold.
        #expect(!run.accepts(openSerial: 5, activeVariant: variant, gestureActive: false, overrides: .none, look: .identity))
        #expect(!run.accepts(openSerial: 4, activeVariant: VariantID(), gestureActive: false, overrides: .none, look: .identity))
        #expect(!run.accepts(openSerial: 4, activeVariant: nil, gestureActive: false, overrides: .none, look: .identity))
        #expect(!run.accepts(openSerial: 4, activeVariant: variant, gestureActive: true, overrides: .none, look: .identity))
        let started = AutoToneRun(openSerial: 1, variant: variant, overrides: custom, look: .identity)
        #expect(started.accepts(openSerial: 1, activeVariant: variant, gestureActive: false, overrides: custom, look: .identity))
    }

    @Test("Lease 12: Auto Tone drops a result when the camera look / profile changed during the analysis (as for white balance)")
    func autoToneDropsAChangedCameraLook() throws {
        let variant = VariantID()
        let lookA = CameraLookValues(look: try CameraLookReference(id: "test.synthetic.a", version: 1,
                                                                   sha256: SHA256Digest(bytes: [UInt8](repeating: 0x5E, count: 32))))
        let lookB = CameraLookValues(look: try CameraLookReference(id: "test.synthetic.b", version: 1,
                                                                   sha256: SHA256Digest(bytes: [UInt8](repeating: 0x6F, count: 32))))
        let run = AutoToneRun(openSerial: 2, variant: variant, overrides: .none, look: lookA)
        #expect(run.dropReason(openSerial: 2, activeVariant: variant, gestureActive: false, overrides: .none, look: lookA) == nil)
        #expect(run.accepts(openSerial: 2, activeVariant: variant, gestureActive: false, overrides: .none, look: lookA))
        #expect(run.dropReason(openSerial: 2, activeVariant: variant, gestureActive: false, overrides: .none, look: lookB) == .cameraLookChanged)
        #expect(run.dropReason(openSerial: 2, activeVariant: variant, gestureActive: false, overrides: .none, look: .identity) == .cameraLookChanged,
                "back to Apple native is another look too")
        let native = AutoToneRun(openSerial: 2, variant: variant, overrides: .none, look: .identity)
        #expect(!native.accepts(openSerial: 2, activeVariant: variant, gestureActive: false, overrides: .none, look: lookA))
        var custom = ProviderOverrides.none
        custom[.neutralTemperature] = 5300
        #expect(run.dropReason(openSerial: 2, activeVariant: variant, gestureActive: false, overrides: custom, look: lookB) == .providerOverridesChanged,
                "a white balance change is named first")
        #expect(run.dropReason(openSerial: 3, activeVariant: variant, gestureActive: false, overrides: .none, look: lookB) == .photoOrGesture)
    }

    // MARK: 3. A failed re-render keeps the refined frame with its own request

    static func frame(for request: RenderRequest) throws -> PresentationFrame {
        // The dependency rules keep Metal out of this test target: the blank texture comes from PhotoContracts.
        let texture = try #require(PresentationFrame.blankTexture(width: 4, height: 4), "a Metal device")
        return PresentationFrame(
            identity: FrameIdentity(variantID: request.variantID, generation: request.generation, recipeHash: request.recipeHash,
                                    diagnostic: request.diagnostic, displaySpaceID: request.display.identifier, quality: .fit,
                                    clipIndicators: request.clipIndicators),
            requestID: request.requestID, texture: texture, placement: .centered, imageWidth: 4, imageHeight: 4, displayScale: 1,
            inputTimestamp: nil, completedTimestamp: 0, renderMilliseconds: 0, approximation: nil, tier: .full, recycle: nil
        )
    }

    /// The runner's `finished` deliveries: (request, frame's request) pairs.
    final class Finished: Sendable {
        let entries = Protected([(request: UUID, frame: UUID?)]())
    }

    static func runner(_ service: RefineFakeService) -> (FitRefineRunner, Finished) {
        let finished = Finished()
        let runner = FitRefineRunner(service: service, deliver: { event in
            if case let .finished(request, outcome) = event {
                finished.entries.withLock { $0.append((request.requestID, outcome.frame?.requestID)) }
            }
        })
        return (runner, finished)
    }

    @Test("A newer request of the same view whose re-render fails gets nothing: the refined frame is delivered with the request it was rendered for",
          .enabled(if: PresentationFrame.hasMetalDevice))
    func failedRerenderKeepsTheOriginalPair() async throws {
        let service = RefineFakeService()
        let (runner, finished) = Self.runner(service)
        let first = S09bFitRefineRunnerTests.request(sequence: 1)
        service.state.withLock { $0.frame = try? Self.frame(for: first) }
        await runner.note(first, settled: true)
        try await waitUntil { service.state.withLock { $0.started.count } == 1 }
        let toggled = S09bFitRefineRunnerTests.request(sequence: 2, clipIndicators: true)
        await runner.note(toggled, settled: true)
        service.release()  // the fake's render throws: the re-render for `toggled` fails
        try await waitUntil { finished.entries.withLock { $0.count } == 1 }
        let entry = try #require(finished.entries.withLock { $0.first })
        #expect(service.state.withLock { $0.renders } == [toggled.requestID], "the re-render was tried")
        #expect(entry.request == first.requestID && entry.frame == first.requestID,
                "never the old frame under the newer request (it would pass the presentation rule as that request's)")
    }

    @Test("A newer request whose re-render succeeds gets its own frame", .enabled(if: PresentationFrame.hasMetalDevice))
    func successfulRerenderIsTheNewerRequests() async throws {
        let service = RefineFakeService()
        let (runner, finished) = Self.runner(service)
        let first = S09bFitRefineRunnerTests.request(sequence: 1)
        let toggled = S09bFitRefineRunnerTests.request(sequence: 2, clipIndicators: true)
        service.state.withLock { state in
            state.frame = try? Self.frame(for: first)
            state.renderFrames = [toggled.requestID: try? Self.frame(for: toggled)].compactMapValues { $0 }
        }
        await runner.note(first, settled: true)
        try await waitUntil { service.state.withLock { $0.started.count } == 1 }
        await runner.note(toggled, settled: true)
        service.release()
        try await waitUntil { finished.entries.withLock { $0.count } == 1 }
        let entry = try #require(finished.entries.withLock { $0.first })
        #expect(entry.request == toggled.requestID && entry.frame == toggled.requestID)
    }

    // MARK: 4. One ordered channel

    @Test("send(): a cancel sent right after a settle is handled after it — the refinement it started is stopped, never left running")
    func cancelNeverOvertakesAnEarlierNote() async throws {
        for round in 0..<20 {
            let service = RefineFakeService()
            let events = S09bFitRefineRunnerTests.Events()
            let runner = FitRefineRunner(service: service, deliver: { event in
                if case .finished(let request, _) = event { events.entries.withLock { $0.append(("finished", request.requestID)) } }
            })
            // As the controller sends them, back to back from the main actor, without awaiting.
            runner.send(.note(S09bFitRefineRunnerTests.request(sequence: 1), settled: true))
            runner.send(.cancel)
            try await Task.sleep(for: .milliseconds(30))
            #expect(!(await runner.snapshot().running), "round \(round): the cancel came last, so nothing runs")
            service.release()
            try await Task.sleep(for: .milliseconds(10))
            #expect(events.kinds.isEmpty, "round \(round): no refinement finished after the cancel")
            #expect(service.state.withLock { $0.finished }.isEmpty)
        }
    }

    @Test("send(): note, cancel, settle and cancel keep their order; the last settled request is the one refined")
    func commandsKeepTheirOrder() async throws {
        let service = RefineFakeService()
        let events = S09bFitRefineRunnerTests.Events()
        let runner = FitRefineRunner(service: service, deliver: { event in
            if case .finished(let request, _) = event { events.entries.withLock { $0.append(("finished", request.requestID)) } }
        })
        let a = S09bFitRefineRunnerTests.request(sequence: 1, recipe: 1)
        let b = S09bFitRefineRunnerTests.request(sequence: 2, recipe: 2)
        let c = S09bFitRefineRunnerTests.request(sequence: 3, recipe: 3)
        runner.send(.note(a, settled: true))
        runner.send(.cancel)
        runner.send(.settle(b))
        runner.send(.cancel)
        runner.send(.note(c, settled: true))
        try await waitUntil { service.state.withLock { $0.started }.contains(c.requestID) }
        service.release()
        try await waitUntil { !events.kinds.isEmpty }
        try await Task.sleep(for: .milliseconds(20))
        #expect(events.requests("finished") == [c.requestID], "only the request sent last finishes")
        #expect(service.state.withLock { $0.peakRunning } == 1)
    }

    // MARK: 5. A white balance patch needs its companion

    @Test("Labels are named without a patch; a white balance patch or gesture without its companion traps (never 2000 K)")
    func whiteBalanceNeedsItsCompanion() async {
        #expect(DevelopControl.whiteBalance(.temperature).label == "Temperature" && DevelopControl.whiteBalance(.tint).label == "Tint")
        let all = DevelopControl.basicPanel + DevelopControl.whiteBalancePanel + DevelopControl.detailPanel + DevelopControl.presenceRows
        for control in all where !control.needsCompanion {
            #expect(control.label == control.patch(0).historyLabel, "\(control.controlID)")
        }
        #expect(DevelopControl.whiteBalance(.temperature).needsCompanion && !DevelopControl.exposure.needsCompanion)
        await #expect(processExitsWith: .failure) {
            _ = DevelopControl.whiteBalance(.temperature).patch(6200)
        }
        await #expect(processExitsWith: .failure) {
            _ = DevelopControl.whiteBalance(.tint).patch(10, companion: nil)
        }
        await #expect(processExitsWith: .failure) {
            var tracker = SliderGestureTracker()
            _ = tracker.begin(kind: .pointer, variantID: VariantID(), baseHeadRevisionID: RevisionID(), control: .whiteBalance(.tint), value: 16)
        }
    }

    @Test("Lease 12 (S16b integration): a gesture's patch with the source keeps the white balance companion, the grain seed and the source")
    func gesturePatchWithSourceKeepsEverything() throws {
        let variant = VariantID()
        let source = GeometrySourceSize(width: 6000, height: 4000)
        let tint = SliderEditIntent(variantID: variant, baseHeadRevisionID: RevisionID(), gestureID: GestureID(), kind: .text,
                                    control: .whiteBalance(.tint), before: 0, after: 25, companion: 6472)
        #expect(tint.patch(source: source) == .setWhiteBalance(.clamping(mode: .custom, temperature: 6472, tint: 25), .tint),
                "Tint +25 keeps the shown 6472 K (S08 RU-5 stored 2000 K / tint 0 before)")
        let temperature = SliderEditIntent(variantID: variant, baseHeadRevisionID: RevisionID(), gestureID: GestureID(), kind: .text,
                                           control: .whiteBalance(.temperature), before: 6472, after: 4200, companion: 25)
        #expect(temperature.patch(source: source) == .setWhiteBalance(.clamping(mode: .custom, temperature: 4200, tint: 25), .temperature))
        let grain = SliderEditIntent(variantID: variant, baseHeadRevisionID: RevisionID(), gestureID: GestureID(), kind: .pointer,
                                     control: .grain(.amount), before: 0, after: 30)
        #expect(grain.patch(source: source) == .setGrain(.amount, GrainValues.clamp(30), seed: GrainSeed.newOperation(for: variant)),
                "a grain gesture keeps the new-operation seed (S15, ADR-103)")
        for field in PerspectiveField.allCases {
            let row = SliderEditIntent(variantID: variant, baseHeadRevisionID: RevisionID(), gestureID: GestureID(), kind: .pointer,
                                       control: .perspective(field), before: 0, after: 10)
            #expect(row.patch(source: source) == DevelopControl.perspective(field).patch(10, source: source), "\(field)")
        }
        // The live gesture's checkpoint patch is built the same way.
        var tracker = SliderGestureTracker()
        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: RevisionID(), control: .whiteBalance(.tint), value: 0,
                          companion: 6472)
        tracker.update(22)
        let live = try #require(tracker.active)
        #expect(live.patch(source: source) == .setWhiteBalance(.clamping(mode: .custom, temperature: 6472, tint: 22), .tint))
    }

    // MARK: 6. Decoder-upgrade refusals name their cause

    /// A batch store that cannot upgrade decoders (an older catalog format).
    final class MetadataOnlyStore: BatchStore {
        let base: FakeEditStore
        init(_ base: FakeEditStore) { self.base = base }
        func commitMetadataChunk(_ chunk: MetadataSetChunk) async throws -> BatchChunkAcknowledgement { try await base.commitMetadataChunk(chunk) }
        func commitBatchMoveChunk(_ chunk: BatchMoveChunk) async throws -> BatchChunkAcknowledgement { try await base.commitBatchMoveChunk(chunk) }
        func metadataHeads(for variants: [VariantID]) async throws -> [VariantMetadataHead] { try await base.metadataHeads(for: variants) }
        func libraryUndoState() async throws -> LibraryUndoState { try await base.libraryUndoState() }
        func batchItems(_ batchID: BatchID) async throws -> [BatchItemRecord] { try await base.batchItems(batchID) }
    }

    @MainActor
    @Test("Decoder-upgrade refusals: read-only, no upgrade store, recovering, no targets — each named for its own cause")
    func decoderUpgradeRefusals() async throws {
        let store = FakeEditStore()
        let (variant, _) = S04bDecoderUpgradeTests.photo(store, pin: "8")
        let request = S04bDecoderUpgradeTests.request(variant, from: "8", to: "9")
        let services = DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester())

        let readOnly = DurableEditController(services: services)
        readOnly.catalogChanged(store: store, writable: false, batchStore: store)
        #expect(readOnly.upgradeDecoder([request], scope: .active) == .refused(reason: "notWritable"))

        // Before: "noDecoderUpgrades" only when the catalog was writable — and "notWritable" for a writable one still recovering.
        let older = DurableEditController(services: services)
        older.catalogChanged(store: store, writable: true, batchStore: MetadataOnlyStore(store))
        #expect(older.upgradeDecoder([request], scope: .active) == .refused(reason: "noDecoderUpgrades"))

        let recovering = DurableEditController(services: services)
        recovering.catalogChanged(store: store, writable: true, batchStore: store)
        #expect(!recovering.isReady, "launch recovery runs first")
        #expect(recovering.upgradeDecoder([request], scope: .active) == .refused(reason: "recovering"), "was: notWritable")
        #expect(await S05EditServiceTests.waitUntil { recovering.isReady })
        #expect(recovering.upgradeDecoder([], scope: .selection) == .refused(reason: "noTargets"))
        #expect(recovering.decoderUpgradeRefusal(targets: BatchLimits.maximumTargets + 1) == "tooManyTargets", "was: notWritable")
        #expect(recovering.decoderUpgradeRefusal(targets: 1) == nil)
    }

    // MARK: 7. A failed checkpoint delete is reported

    @MainActor
    @Test("Escape whose checkpoint delete fails reports it (checkpointDeleteFailed with the store's code); it is never swallowed")
    func failedCheckpointDeleteIsReported() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05EditServiceTests.asset, recipe: S05EditServiceTests.baselineBytes())
        let clock = TestClock()
        let service = DurableEditController(services: DurableEditController.Services(
            codec: FakeRecipeCodec(), digester: FakeDigester(), now: { clock.now }
        ))
        var failures: [(GestureID, VariantID, String)] = []
        service.onEvent = { event in
            if case let .checkpointDeleteFailed(gesture, variant, code) = event { failures.append((gesture, variant, code)) }
        }
        service.catalogChanged(store: store, writable: true)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        service.prepare(S05EditServiceTests.record(variant, head: baseline))
        let gesture = S05EditServiceTests.gesture()
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 30), pin: gesture.pin)
        clock.advance(1.1)
        service.gestureChanged(gesture.gestureID, variantID: variant, exposure: .clamping(hundredths: 31), pin: gesture.pin)
        #expect(await S05EditServiceTests.waitUntil { store.checkpointCount == 1 })
        store.withLock { store.checkpointDeleteFailure = PhotoError(.diskFull, safeDiagnostic: "full") }
        service.gestureCancelled(gesture.gestureID)
        #expect(await S05EditServiceTests.waitUntil { !failures.isEmpty })
        #expect(failures.count == 1 && failures[0].0 == gesture.gestureID && failures[0].1 == variant && failures[0].2 == "diskFull")
        #expect(store.checkpointCount == 1, "the checkpoint is still there (it may come back at the next launch)")
    }
}
