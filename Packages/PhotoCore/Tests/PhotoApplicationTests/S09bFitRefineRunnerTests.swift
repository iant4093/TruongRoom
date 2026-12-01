import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// A render service whose `refineFit` is held open until released, so the tests can observe the
/// runner while a refinement is in flight. By default it produces no frames: outcomes carry a report
/// only (B1-A review item 3's tests give it frames).
final class RefineFakeService: DevelopRenderService {
    struct State {
        var hold = true
        var started: [UUID] = []
        var finished: [UUID] = []
        var cancelledInService: [UUID] = []
        var running = 0
        var peakRunning = 0
        var renders: [UUID] = []
        var failure: PhotoError?
        var tier = RenderTier.full
        var policies: [FitRefinePolicy] = []
        /// B1-A review item 3: the frame `refineFit` returns (nil: a report only) and the frames `render`
        /// returns per request (a request without one throws, as before).
        var frame: PresentationFrame?
        var renderFrames: [UUID: PresentationFrame] = [:]
    }

    let state = Protected(State())

    func release() { state.withLock { $0.hold = false } }
    func holdAgain() { state.withLock { $0.hold = true } }

    func refineFit(_ request: RenderRequest, policy: FitRefinePolicy) async throws -> FitRefineOutcome {
        state.withLock { state in
            state.started.append(request.requestID)
            state.policies.append(policy)
            state.running += 1
            state.peakRunning = max(state.peakRunning, state.running)
        }
        defer { state.withLock { $0.running -= 1 } }
        // One "band" every 2 ms: cancellation is seen at the next band.
        while state.withLock({ $0.hold }) {
            if Task.isCancelled {
                state.withLock { $0.cancelledInService.append(request.requestID) }
                throw PhotoError(.cancelled, safeDiagnostic: "fake refinement cancelled")
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        if let failure = state.withLock({ $0.failure }) { throw failure }
        state.withLock { $0.finished.append(request.requestID) }
        let (tier, frame) = state.withLock { ($0.tier, $0.frame) }
        return FitRefineOutcome(frame: frame, report: FitRefineReport(
            tier: tier, attempts: [FitRefineAttempt(tier: tier, outcome: "rendered", seconds: 0.01)], seconds: 0.01, width: 100, height: 100,
            bands: 1, footprintBytes: 0
        ))
    }

    func inspect(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection {
        S04DevelopTests.inspection(decodable: true)
    }
    func cachedInspection(for source: RawSourceHandle) -> SourceInspection? { nil }
    func materializeFit(_ source: RawSourceHandle, inspection: SourceInspection, priority: DecodePriority) async throws -> BufferDescriptor {
        BufferDescriptor(width: 10, height: 10, bytesPerRow: 80, sourceConfigHash: S04DevelopTests.recipe2, resolutionScale: 1, storageOwner: "fake")
    }
    func hasFitSurface(for source: RawSourceHandle) -> Bool { true }
    func materializeFull(_ source: RawSourceHandle, inspection: SourceInspection, visible: PixelRect) async throws -> FullResolutionStatus {
        FullResolutionStatus(region: visible, bandsDone: 1, bandsTotal: 1, visibleReady: true, visibleSeconds: 0)
    }
    func fullResolutionStatus() -> FullResolutionStatus? { nil }
    func releaseFullResolution() {}
    func render(_ request: RenderRequest) async throws -> PresentationFrame {
        let frame = state.withLock { state -> PresentationFrame? in
            state.renders.append(request.requestID)
            return state.renderFrames[request.requestID]
        }
        guard let frame else { throw PhotoError(.cancelled, safeDiagnostic: "fake renderer produces no frames") }
        return frame
    }
    func renderEmbeddedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? { nil }
    func renderCachedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? { nil }
    func storeRenderedPreviews(source: RawSourceHandle, inspection: SourceInspection, headRecipeHash: SHA256Digest, values: DevelopValues, catalogID: CatalogID?) {}
    func pinSurfaces(for sourceHashes: Set<SHA256Digest>) {}
    func handleMemoryPressure(_ level: MemoryPressureLevel) {}
    func sample(_ frame: PresentationFrame, request: RenderRequest, points: [NormalizedPoint]) async -> FrameSamples? { nil }
    func statistics() -> RenderStatistics { RenderStatistics() }
    func resetSession() {}
}

/// S09b (ADR-063 item 1): the refinement runner. A settled fit request is refined; the next
/// gesture tick, another photo or another view size cancels it; two never run at once; an older
/// request never replaces a newer one; a refinement that is not admitted ends without a frame.
@Suite("S09b application: refine on settle (the runner)", .serialized)
struct S09bFitRefineRunnerTests {
    /// What the runner delivered, in order: "started", "finished:<tier>", "cancelled", "failed:<code>", each with the request.
    final class Events: Sendable {
        let entries = Protected([(kind: String, request: UUID)]())
        var kinds: [String] { entries.withLock { $0.map(\.kind) } }
        func requests(_ kind: String) -> [UUID] { entries.withLock { $0.filter { $0.kind.hasPrefix(kind) }.map(\.request) } }
    }

    static func make(policy: FitRefinePolicy = .seed) -> (FitRefineRunner, RefineFakeService, Events) {
        let service = RefineFakeService()
        let events = Events()
        let runner = FitRefineRunner(service: service, policy: policy, deliver: { event in
            switch event {
            case .started(let request): events.entries.withLock { $0.append(("started", request.requestID)) }
            case .finished(let request, let outcome):
                events.entries.withLock { $0.append(("finished:\(outcome.report.tier.rawValue)", request.requestID)) }
            case .cancelled(let request, _): events.entries.withLock { $0.append(("cancelled", request.requestID)) }
            case .failed(let request, let error): events.entries.withLock { $0.append(("failed:\(error.code.rawValue)", request.requestID)) }
            }
        })
        return (runner, service, events)
    }

    static let source = RawSourceHandle(url: URL(fileURLWithPath: "/fake/s09b.CR3"), sourceHash: S04DevelopTests.recipe1, orientation: .up,
                                        declaredWidth: 6960, declaredHeight: 4640, cameraModel: nil)

    /// A fit request: `recipe` selects the recipe hash (one byte), `sequence` the issue order.
    static func request(
        sequence: UInt64, recipe: UInt8 = 1, generation: Int64 = 1, canvas: (Int, Int) = (1600, 1000), zoom: ZoomLevel = .fit,
        variant: VariantID = S04DevelopTests.variantA, clipIndicators: Bool = false
    ) -> RenderRequest {
        RenderRequest(
            variantID: variant, generation: generation, sequence: sequence, source: source,
            values: DevelopValues(exposure: .clamping(hundredths: Int(recipe))),
            recipeHash: (try? SHA256Digest(bytes: [UInt8](repeating: recipe, count: 32))) ?? S04DevelopTests.recipe1, quality: .fit,
            view: ViewTransform(zoom: zoom, center: .center, canvasPixelWidth: canvas.0, canvasPixelHeight: canvas.1),
            region: nil, diagnostic: .none, clipIndicators: clipIndicators, display: .sRGBFallback, inputTimestamp: nil
        )
    }

    @Test("A settled fit request is refined once: started, then finished with the tier; the policy reaches the service")
    func settledRequestIsRefined() async throws {
        let (runner, service, events) = Self.make()
        let request = Self.request(sequence: 1)
        await runner.note(request, settled: true)
        try await waitUntil { service.state.withLock { $0.started.count } == 1 }
        #expect(await runner.snapshot().running)
        service.release()
        try await waitUntil { events.kinds.count == 2 }
        #expect(events.kinds == ["started", "finished:full"] && events.requests("finished") == [request.requestID])
        let snapshot = await runner.snapshot()
        #expect(!snapshot.running && snapshot.started == 1 && snapshot.finished == 1 && snapshot.cancelled == 0 && snapshot.peakConcurrent == 1)
        #expect(service.state.withLock { $0.policies } == [.seed])
        // The fake produced no frame, so nothing was rendered for a newer request either.
        #expect(service.state.withLock { $0.renders }.isEmpty)
    }

    @Test("A gesture tick (not settled) starts nothing and cancels the running refinement; the service sees the cancel at its next band")
    func gestureCancels() async throws {
        let (runner, service, events) = Self.make()
        // Ticks of a drag: nothing starts.
        await runner.note(Self.request(sequence: 1, recipe: 1), settled: false)
        await runner.note(Self.request(sequence: 2, recipe: 2), settled: false)
        #expect(await runner.snapshot().started == 0 && service.state.withLock { $0.started }.isEmpty)
        // The gesture ends on the last request: refine it.
        let settled = Self.request(sequence: 2, recipe: 2)
        await runner.settle(settled)
        try await waitUntil { service.state.withLock { $0.started.count } == 1 }
        // The next gesture's first tick: another recipe.
        await runner.note(Self.request(sequence: 3, recipe: 3), settled: false)
        try await waitUntil { events.kinds.contains("cancelled") }
        #expect(service.state.withLock { $0.cancelledInService } == [settled.requestID], "stopped inside the service")
        #expect(events.kinds == ["started", "cancelled"])
        let snapshot = await runner.snapshot()
        #expect(!snapshot.running && snapshot.cancelled == 1 && snapshot.finished == 0)
    }

    @Test("Never two at once: settling again and again while one runs leaves at most one refinement inside the service")
    func neverTwoAtOnce() async throws {
        let (runner, service, events) = Self.make()
        for index in 1...6 {
            await runner.note(Self.request(sequence: UInt64(index), recipe: UInt8(index)), settled: true)
            if index % 2 == 0 { try await Task.sleep(for: .milliseconds(6)) }
        }
        service.release()
        try await waitUntil { events.kinds.contains { $0.hasPrefix("finished") } }
        let last = Self.request(sequence: 6, recipe: 6)
        #expect(service.state.withLock { $0.peakRunning } == 1, "the next one waits for the cancelled one to return")
        #expect(await runner.snapshot().peakConcurrent == 1)
        #expect(service.state.withLock { $0.finished.count } == 1, "only the newest settled request finishes")
        #expect(events.kinds.last == "finished:full")
        #expect(service.state.withLock { $0.policies.count } <= 6 && last.recipeHash != Self.request(sequence: 1).recipeHash)
        // Every refinement that entered the service and did not finish was told to stop.
        let state = service.state.withLock { $0 }
        #expect(state.started.count == state.finished.count + state.cancelledInService.count)
    }

    @Test("The same recipe and view again (a J toggle, a re-issue) keeps the refinement running; the newest request is the one reported")
    func sameViewKeepsRunning() async throws {
        let (runner, service, events) = Self.make()
        let first = Self.request(sequence: 1)
        await runner.note(first, settled: true)
        try await waitUntil { service.state.withLock { $0.started.count } == 1 }
        let toggled = Self.request(sequence: 2, clipIndicators: true)
        await runner.note(toggled, settled: true)
        await runner.note(Self.request(sequence: 3, clipIndicators: true), settled: false) // even a tick of the same recipe
        try await Task.sleep(for: .milliseconds(20))
        #expect(service.state.withLock { $0.started.count } == 1 && service.state.withLock { $0.cancelledInService }.isEmpty)
        service.release()
        try await waitUntil { events.kinds.count == 2 }
        #expect(events.kinds == ["started", "finished:full"])
        #expect(events.requests("finished").first != first.requestID, "delivered for the newest request of that recipe and view")
        #expect(FitRefineRunner.Key(first) == FitRefineRunner.Key(toggled))
    }

    @Test("Another view size, generation, photo or zoom is another refinement: the running one is cancelled; 100 % is never refined")
    func otherViewCancels() async throws {
        let base = Self.request(sequence: 1)
        #expect(FitRefineRunner.Key(base) != FitRefineRunner.Key(Self.request(sequence: 1, canvas: (1601, 1000))))
        #expect(FitRefineRunner.Key(base) != FitRefineRunner.Key(Self.request(sequence: 1, generation: 2)))
        #expect(FitRefineRunner.Key(base) != FitRefineRunner.Key(Self.request(sequence: 1, variant: S04DevelopTests.variantB)))
        #expect(FitRefineRunner.Key(base) != FitRefineRunner.Key(Self.request(sequence: 1, recipe: 2)))
        #expect(FitRefineRunner.Key(Self.request(sequence: 1, zoom: .actualPixels)) == nil)

        let (runner, service, events) = Self.make()
        await runner.note(base, settled: true)
        try await waitUntil { service.state.withLock { $0.started.count } == 1 }
        // A resize: settled, another frame size → cancel, then refine the new size.
        let resized = Self.request(sequence: 2, generation: 2, canvas: (1200, 800))
        await runner.note(resized, settled: true)
        try await waitUntil { service.state.withLock { $0.started.count } == 2 }
        #expect(service.state.withLock { $0.cancelledInService } == [base.requestID])
        // Zooming to 100 %: cancels and starts nothing.
        await runner.note(Self.request(sequence: 3, generation: 3, zoom: .actualPixels), settled: true)
        try await waitUntil { service.state.withLock { $0.cancelledInService.count } == 2 }
        try await Task.sleep(for: .milliseconds(20))
        let stillRunning = await runner.snapshot().running
        #expect(service.state.withLock { $0.started.count } == 2 && !stillRunning)
        #expect(events.kinds.filter { $0 == "cancelled" }.count == 2 && !events.kinds.contains { $0.hasPrefix("finished") })
    }

    @Test("Notes can arrive out of order: an older request neither cancels nor replaces a newer one")
    func outOfOrderNotes() async throws {
        let (runner, service, events) = Self.make()
        let newest = Self.request(sequence: 10, recipe: 5)
        await runner.settle(newest)
        try await waitUntil { service.state.withLock { $0.started.count } == 1 }
        // A tick issued earlier arrives late: ignored.
        await runner.note(Self.request(sequence: 9, recipe: 4), settled: false)
        await runner.note(Self.request(sequence: 3, recipe: 3), settled: true)
        try await Task.sleep(for: .milliseconds(20))
        #expect(service.state.withLock { $0.cancelledInService }.isEmpty && service.state.withLock { $0.started.count } == 1)
        service.release()
        try await waitUntil { events.kinds.count == 2 }
        #expect(events.requests("finished") == [newest.requestID])
    }

    @Test("cancel(): another photo or a reset stops the refinement; a disabled policy starts none and stops a running one")
    func cancelAndDisable() async throws {
        let (runner, service, events) = Self.make()
        await runner.note(Self.request(sequence: 1), settled: true)
        try await waitUntil { service.state.withLock { $0.started.count } == 1 }
        await runner.cancel()
        try await waitUntil { events.kinds.contains("cancelled") }
        #expect(!(await runner.snapshot().running))
        await runner.note(Self.request(sequence: 2, recipe: 2), settled: true)
        try await waitUntil { service.state.withLock { $0.started.count } == 2 }
        await runner.setPolicy(.disabled)
        try await waitUntil { service.state.withLock { $0.cancelledInService.count } == 2 }
        await runner.note(Self.request(sequence: 3, recipe: 3), settled: true)
        try await Task.sleep(for: .milliseconds(20))
        #expect(service.state.withLock { $0.started.count } == 2, "refinement is off")
        let (off, offService, _) = Self.make(policy: .disabled)
        await off.note(Self.request(sequence: 1), settled: true)
        try await Task.sleep(for: .milliseconds(20))
        #expect(offService.state.withLock { $0.started }.isEmpty)
    }

    @Test("Honest outcomes: no finer tier → finished with the fast tier and no frame; a failure is reported as a failure, never as a frame")
    func outcomes() async throws {
        let (runner, service, events) = Self.make()
        service.state.withLock { $0.tier = .fast }
        service.release()
        let kept = Self.request(sequence: 1)
        await runner.note(kept, settled: true)
        try await waitUntil { events.kinds.count == 2 }
        #expect(events.kinds == ["started", "finished:fast"], "the fast frame stays, labeled")
        service.state.withLock { $0.failure = PhotoError(.resourceUnavailable, safeDiagnostic: "no memory") }
        await runner.note(Self.request(sequence: 2, recipe: 2), settled: true)
        try await waitUntil { events.kinds.count == 4 }
        #expect(events.kinds.suffix(2) == ["started", "failed:resourceUnavailable"])
        let snapshot = await runner.snapshot()
        #expect(snapshot.finished == 1 && snapshot.failed == 1 && snapshot.cancelled == 0 && !snapshot.running)
    }
}

/// S09 unit pre-build review, phase-2 item 1: the tiers take part in the presentation rule.
@Suite("S09b application: tier precedence in the presentation rule")
struct S09bPresentationTierTests {
    static let variant = VariantID()
    static let recipe = FakeDigester.digest(Data("recipe".utf8))
    static let other = FakeDigester.digest(Data("other".utf8))

    static func frame(recipe: SHA256Digest = recipe, quality: RenderQuality = .fit, generation: Int64 = 7, clip: Bool = false,
                      diagnostic: DiagnosticKind = .none, approximation: FrameApproximation = .none) -> FrameIdentity {
        FrameIdentity(variantID: variant, generation: generation, recipeHash: recipe, diagnostic: diagnostic, displaySpaceID: "sRGB",
                      quality: quality, clipIndicators: clip, approximation: approximation)
    }

    static func state(recipe: SHA256Digest = recipe, generation: Int64 = 7, clip: Bool = false) -> PresentationState {
        PresentationState(variantID: variant, generation: generation, recipeHash: recipe, diagnostic: .none, displaySpaceID: "sRGB",
                          clipIndicators: clip)
    }

    @Test("A late fast frame of the same state never replaces the refined frame; a finer or equal tier does")
    func lateFastFrame() {
        let current = Self.state()
        for refined in [RenderTier.fit2x, .full] {
            #expect(PresentationRule.decide(Self.frame(), current: current, onScreen: Self.frame(), tier: .fast, onScreenTier: refined)
                == .reject(.lowerTier), "a fast frame after the \(refined.rawValue) frame of the same recipe and view")
            #expect(PresentationRule.decide(Self.frame(), current: current, onScreen: Self.frame(), tier: refined, onScreenTier: .fast)
                == .present, "the refined frame replaces the fast one")
            #expect(PresentationRule.decide(Self.frame(), current: current, onScreen: Self.frame(), tier: refined, onScreenTier: refined)
                == .present, "the same tier again (a re-issue with the cached refined frame)")
        }
        #expect(PresentationRule.decide(Self.frame(), current: current, onScreen: Self.frame(), tier: .fit2x, onScreenTier: .full)
            == .reject(.lowerTier))
        #expect(PresentationRule.decide(Self.frame(), current: current, onScreen: Self.frame(), tier: .full, onScreenTier: .fit2x) == .present)
        #expect(PresentationRule.decide(Self.frame(), current: current, onScreen: Self.frame()) == .present,
                "without tiers the rule is unchanged (both fast)")
    }

    @Test("Tier precedence holds only within one state: another recipe, generation, indicator state or no frame on screen presents the fast frame")
    func onlyWithinOneState() {
        // The next gesture tick: the state moved to another recipe; the refined frame on screen is of the old one.
        #expect(PresentationRule.decide(Self.frame(recipe: Self.other), current: Self.state(recipe: Self.other), onScreen: Self.frame(),
                                        tier: .fast, onScreenTier: .full) == .present)
        // A resize or a zoom is a new presentation generation.
        #expect(PresentationRule.decide(Self.frame(generation: 8), current: Self.state(generation: 8), onScreen: Self.frame(),
                                        tier: .fast, onScreenTier: .full) == .present)
        // The clipping indicators were switched on: the frame on screen no longer matches the state.
        #expect(PresentationRule.decide(Self.frame(clip: true), current: Self.state(clip: true), onScreen: Self.frame(),
                                        tier: .fast, onScreenTier: .full) == .present)
        #expect(PresentationRule.decide(Self.frame(), current: Self.state(), onScreen: nil, tier: .fast, onScreenTier: .full) == .present)
        // The earlier rules still decide first.
        #expect(PresentationRule.decide(Self.frame(recipe: Self.other), current: Self.state(), onScreen: Self.frame(),
                                        tier: .full, onScreenTier: .fast) == .reject(.wrongRecipe), "a refined frame of another recipe is never shown")
        #expect(PresentationRule.decide(Self.frame(generation: 6), current: Self.state(), onScreen: nil, tier: .full, onScreenTier: .fast)
            == .reject(.staleGeneration))
        #expect(PresentationRule.decide(Self.frame(approximation: .scale), current: Self.state(), onScreen: Self.frame(),
                                        tier: .fast, onScreenTier: .full) == .reject(.lowerQuality))
        // A 100 % frame (higher quality) replaces a refined fit frame; tiers compare within one quality.
        #expect(PresentationRule.decide(Self.frame(quality: .full), current: Self.state(), onScreen: Self.frame(),
                                        tier: .fast, onScreenTier: .full) == .present)
        #expect(FrameRejection.allCases.contains(.lowerTier))
    }
}
