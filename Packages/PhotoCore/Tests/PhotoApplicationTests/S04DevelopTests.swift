import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// S04 application rules: the presenter's exact-match rule (C1), one intent per gesture and
/// the in-memory sink (D4-1/ADR-039), the coverage label (D1 text), prefetch neighbors, and
/// the coordinator's admission and pre-decode checks (A6 changed original, offline,
/// unknown recipe, Tier C) against a fake renderer. The real renderer's stale-frame
/// behavior under random delays is C2 (Tests/AppIntegrationTests).
@Suite("S04 develop: presenter rule, gestures, sink, status text, coordinator", .serialized)
struct S04DevelopTests {
    // MARK: C1 presenter decision table

    static let variantA = VariantID()
    static let variantB = VariantID()
    static let recipe1 = FakeDigester.digest(Data("recipe-1".utf8))
    static let recipe2 = FakeDigester.digest(Data("recipe-2".utf8))

    static func frame(_ variant: VariantID = variantA, gen: Int64 = 5, recipe: SHA256Digest? = recipe1,
                      diag: DiagnosticKind = .none, display: String = "P3", quality: RenderQuality = .fit) -> FrameIdentity {
        FrameIdentity(variantID: variant, generation: gen, recipeHash: recipe, diagnostic: diag, displaySpaceID: display, quality: quality)
    }

    static func state(_ variant: VariantID? = variantA, gen: Int64 = 5, recipe: SHA256Digest? = recipe1,
                      diag: DiagnosticKind = .none, display: String = "P3") -> PresentationState {
        PresentationState(variantID: variant, generation: gen, recipeHash: recipe, diagnostic: diag, displaySpaceID: display)
    }

    @Test("C1: exact match presents; each mismatched field rejects with its reason")
    func exactMatch() {
        let current = Self.state()
        #expect(PresentationRule.decide(Self.frame(), current: current, onScreen: nil) == .present)
        #expect(PresentationRule.decide(Self.frame(Self.variantB), current: current, onScreen: nil) == .reject(.wrongVariant))
        #expect(PresentationRule.decide(Self.frame(gen: 4), current: current, onScreen: nil) == .reject(.staleGeneration))
        #expect(PresentationRule.decide(Self.frame(gen: 6), current: current, onScreen: nil) == .reject(.staleGeneration), "a future generation is not current either")
        #expect(PresentationRule.decide(Self.frame(recipe: Self.recipe2), current: current, onScreen: nil) == .reject(.wrongRecipe))
        let diagnostic = DiagnosticKind.highlightClipping(controlID: "exposure", gestureID: UUID())
        #expect(PresentationRule.decide(Self.frame(diag: diagnostic), current: current, onScreen: nil) == .reject(.wrongDiagnostic))
        #expect(PresentationRule.decide(Self.frame(), current: Self.state(diag: diagnostic), onScreen: nil) == .reject(.wrongDiagnostic),
                "a normal frame never replaces a requested map")
        #expect(PresentationRule.decide(Self.frame(display: "sRGB"), current: current, onScreen: nil) == .reject(.wrongDisplaySpace))
    }

    @Test("C1: lower quality never replaces higher of the same identity; any quality replaces a stale identity")
    func qualityOrder() {
        let current = Self.state()
        let full = Self.frame(quality: .full)
        #expect(PresentationRule.decide(Self.frame(quality: .fit), current: current, onScreen: full) == .reject(.lowerQuality))
        #expect(PresentationRule.decide(Self.frame(quality: .full), current: current, onScreen: Self.frame(quality: .fit)) == .present)
        #expect(PresentationRule.decide(Self.frame(quality: .fit), current: current, onScreen: Self.frame(quality: .fit)) == .present,
                "same quality: the newer render of the same identity may replace")
        let staleFull = Self.frame(recipe: Self.recipe2, quality: .full)
        #expect(PresentationRule.decide(Self.frame(quality: .fit), current: current, onScreen: staleFull) == .present,
                "the on-screen frame renders an older recipe")
    }

    @Test("C1: placeholders show only until a render of the same photo and generation is on screen")
    func placeholders() {
        let current = Self.state()
        let embedded = Self.frame(recipe: nil, quality: .embedded)
        let cached = Self.frame(recipe: nil, quality: .cached)
        #expect(PresentationRule.decide(embedded, current: current, onScreen: nil) == .present)
        #expect(PresentationRule.decide(cached, current: current, onScreen: embedded) == .present)
        #expect(PresentationRule.decide(embedded, current: current, onScreen: cached) == .reject(.lowerQuality))
        #expect(PresentationRule.decide(embedded, current: current, onScreen: Self.frame(quality: .fit)) == .reject(.lowerQuality))
        #expect(PresentationRule.decide(embedded, current: current, onScreen: Self.frame(Self.variantB, quality: .full)) == .present,
                "the previous photo's render does not block the new photo's placeholder")
        #expect(PresentationRule.decide(Self.frame(gen: 4, recipe: nil, quality: .embedded), current: current, onScreen: nil) == .reject(.staleGeneration))
    }

    @Test("C1: out-of-order completions: of any permutation of results, only exact matches present, highest quality last")
    func outOfOrder() {
        let current = Self.state(gen: 7, recipe: Self.recipe2)
        let results = [
            Self.frame(gen: 6, recipe: Self.recipe1, quality: .fit),
            Self.frame(gen: 7, recipe: Self.recipe1, quality: .fit),
            Self.frame(gen: 7, recipe: Self.recipe2, quality: .fit),
            Self.frame(gen: 7, recipe: Self.recipe2, quality: .full),
            Self.frame(Self.variantB, gen: 7, recipe: Self.recipe2, quality: .full),
        ]
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var onScreen: FrameIdentity?
            for result in results.shuffled(using: &generator) {
                if PresentationRule.decide(result, current: current, onScreen: onScreen) == .present { onScreen = result }
            }
            #expect(onScreen == Self.frame(gen: 7, recipe: Self.recipe2, quality: .full))
        }
    }

    // MARK: Gestures and the sink

    @Test("One intent per gesture; none when the value ends where it began; Escape restores and emits none")
    func gestures() {
        var tracker = ExposureGestureTracker()
        let variant = VariantID()
        let head = RevisionID()
        let one = ExposureValue.clamping(hundredths: 100)
        let begun = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, value: .zero)
        #expect(begun.ended == nil)
        for step in [10, 50, 100] { tracker.update(.clamping(hundredths: step)) }
        let intent = tracker.end()
        #expect(intent?.before == .zero && intent?.after == one && intent?.gestureID == begun.gesture.id && intent?.kind == .pointer)
        #expect(tracker.end() == nil, "ended once")

        _ = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, value: one)
        tracker.update(.clamping(hundredths: 110))
        tracker.update(one)
        #expect(tracker.end() == nil, "back to the starting value: no intent")

        _ = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, value: one)
        tracker.update(.clamping(hundredths: 250))
        #expect(tracker.cancel() == one, "Escape restores the starting value")
        #expect(tracker.active == nil)

        _ = tracker.begin(kind: .keyboard, variantID: variant, baseHeadRevisionID: head, value: .zero)
        tracker.update(.clamping(hundredths: 10))
        let second = tracker.begin(kind: .pointer, variantID: variant, baseHeadRevisionID: head, value: .clamping(hundredths: 10))
        #expect(second.ended?.after == .clamping(hundredths: 10), "a stray gesture ends with its intent")
    }

    // MARK: D1 coverage text

    static func record(model: String?, availability: LocationAvailability = .available, sourceHash: SHA256Digest? = recipe1,
                       headRecipe: Data? = nil, assetID: AssetID = AssetID(), verifiedSize: Int64 = 1000,
                       volumeUUID: String? = nil) -> DevelopSourceRecord {
        let recipe = headRecipe ?? (try! RecipeEncoder.encode(BaselineRecipe(sourceAssetID: assetID)))
        // A custom head stands for bytes the strict decoder rejected (S05): no decoded recipe.
        let decoded: DevelopRecipe? = headRecipe == nil
            ? DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: assetID), exposure: .zero) : nil
        return DevelopSourceRecord(
            variantID: VariantID(), assetID: assetID, sourceHash: sourceHash, rootID: SourceRootID(), relativePath: "a/IMG_1.CR3",
            orientation: 6, declaredWidth: 6960, declaredHeight: 4640, verifiedSize: verifiedSize, verifiedModificationNanoseconds: 42,
            availability: availability, headRevisionID: RevisionID(), headRecipe: recipe,
            headRecipeHash: FakeDigester.digest(recipe), make: "Canon", model: model, volumeUUID: volumeUUID,
            recipe: decoded
        )
    }

    static func inspection(decodable: Bool = true, lens: LensCorrectionState = LensCorrectionState(supported: false, enabled: false)) -> SourceInspection {
        let raw = RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: decodable ? ["8", "7"] : [], defaultDecoderVersion: decodable ? "8" : "none",
            nativeWidth: 6960, nativeHeight: 4640, providerOrientation: 1, cameraModelListed: true, controls: [],
            lensCorrection: lens, decodability: decodable ? .decodable : .unsupported(.noDecoderVersion)
        )
        let config = decodable ? DecodeConfig(sourceHash: recipe1, inspection: raw, decoderSelection: "providerDefault", osRawIdentity: "26A434", orientation: 6) : nil
        return SourceInspection(inspection: raw, config: config, configHash: decodable ? recipe2 : nil, declaredSizeMismatch: false, orientationMismatch: true)
    }

    @Test("D1: coverage label for the R7, a Tier B body, Tier C, changed, offline and missing originals")
    func coverageText() {
        let r7 = DevelopStatusText.coverage(state: .decodable, inspection: Self.inspection(), record: Self.record(model: "Canon EOS R7"))
        #expect(r7.contains("Apple RAW decoder 8") && r7.contains("Apple native color") && !r7.contains("(no camera profile)"))
        #expect(r7.contains("Lens corrections: none applied (unknown)") && r7.contains("Tier A camera — qualification incomplete"))
        let tierB = DevelopStatusText.coverage(
            state: .decodable, inspection: Self.inspection(lens: LensCorrectionState(supported: true, enabled: true)),
            record: Self.record(model: "ILCE-7M3")
        )
        #expect(tierB.contains("Decoded (camera not qualified)") && tierB.contains("applied by the Apple decoder (components unknown)"))
        let tierC = DevelopStatusText.coverage(state: .unsupported(.noDecoderVersion), inspection: Self.inspection(decodable: false), record: nil)
        #expect(tierC.hasPrefix("Unsupported RAW: macOS ") && tierC.contains("can't decode this file"))
        #expect(DevelopStatusText.coverage(state: .changed, inspection: nil, record: nil).hasPrefix("Original changed since import — not rendered"))
        #expect(DevelopStatusText.coverage(state: .offline, inspection: nil, record: nil).hasPrefix("Original offline — not rendered"))
        #expect(DevelopStatusText.coverage(state: .missing, inspection: nil, record: nil).hasPrefix("Original missing — not rendered"))
        for text in [r7, tierB, tierC] {
            #expect(text.contains("Camera/profile coverage incomplete"), "\(text)")
        }
        #expect(DevelopStatusText.unsupportedPreview.hasPrefix("Camera preview — this RAW can't be decoded by macOS "))
        let details = DevelopStatusText.coverageDetails(inspection: Self.inspection(), record: Self.record(model: "Canon EOS R7"))
        #expect(details.contains { $0.hasPrefix("Orientation differs: file header 6, decoder 1") })
        #expect(details.contains { $0.contains("resolved at render time") })
    }

    @Test("Preview labels: camera preview, cached preview, Updating 100%…, SDR highlight clipping")
    func previewLabels() {
        #expect(DevelopStatusText.previewLabel(quality: .embedded, state: .loading, zoom: .fit, diagnostic: false, updatingFull: false) == DevelopStatusText.cameraPreview)
        #expect(DevelopStatusText.previewLabel(quality: .cached, state: .loading, zoom: .fit, diagnostic: false, updatingFull: false) == "Cached preview")
        #expect(DevelopStatusText.previewLabel(quality: .fit, state: .decodable, zoom: .actualPixels, diagnostic: false, updatingFull: true) == "Updating 100%…")
        #expect(DevelopStatusText.previewLabel(quality: .full, state: .decodable, zoom: .actualPixels, diagnostic: false, updatingFull: false) == "")
        #expect(DevelopStatusText.previewLabel(quality: .fit, state: .decodable, zoom: .fit, diagnostic: true, updatingFull: false).hasPrefix("SDR highlight clipping"))
        #expect(DevelopStatusText.previewLabel(quality: .embedded, state: .unsupported(.emptyOutput), zoom: .fit, diagnostic: false, updatingFull: false)
                == DevelopStatusText.unsupportedPreview)
    }

    @Test("Prefetch neighbors: next then previous in displayed order")
    func neighbors() {
        let ids = (0..<4).map { _ in VariantID() }
        let order = DisplayedOrder(ids: ids, generation: 1)
        #expect(PrefetchPolicy.neighbors(of: ids[1], in: order) == [ids[2], ids[0]])
        #expect(PrefetchPolicy.neighbors(of: ids[0], in: order) == [ids[1]])
        #expect(PrefetchPolicy.neighbors(of: ids[3], in: order) == [ids[2]])
        #expect(PrefetchPolicy.neighbors(of: VariantID(), in: order).isEmpty)
    }

    // MARK: Coordinator with a fake renderer

    @Test("A6: a changed original (size differs) is never inspected or decoded; offline and unknown recipes too")
    func preDecodeChecks() async throws {
        let service = FakeRenderService()
        let files = FactsFileAccess(size: 1001, mtime: 42)
        let events = EventLog()
        let coordinator = DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: files,
            deliver: { event in events.append(event) }
        )
        let changed = Self.record(model: "Canon EOS R7", verifiedSize: 1000)
        await coordinator.open(changed, context: Self.context(generation: 1))
        try await events.waitFor { $0.states.contains { $0.1 == .changed } }
        #expect(service.calls.withLock { $0.inspect } == 0 && service.calls.withLock { $0.materialize } == 0)
        #expect(service.calls.withLock { $0.embedded } == 0, "a changed file's embedded preview is not shown either")

        let offlineCoordinator = DevelopRenderCoordinator(
            service: service, resolve: { _, _ in throw PhotoError(.sourceUnavailable, safeDiagnostic: "offline") },
            fileAccess: files, deliver: { event in events.append(event) }
        )
        await offlineCoordinator.open(Self.record(model: "Canon EOS R7", verifiedSize: 1001), context: Self.context(generation: 2))
        try await events.waitFor { $0.states.contains { $0.1 == .offline } }

        let sameSize = FactsFileAccess(size: 1000, mtime: 42)
        let unknown = DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: sameSize,
            deliver: { event in events.append(event) }
        )
        await unknown.open(Self.record(model: "Canon EOS R7", headRecipe: Data(#"{"future":true}"#.utf8)), context: Self.context(generation: 3))
        try await events.waitFor { $0.states.contains { $0.1 == .unknownRecipe } }
        #expect(service.calls.withLock { $0.inspect } == 0)
    }

    @Test("RU-7: an unreadable file is missing inside a reachable root, offline when the root is absent or on another volume")
    func missingVersusOffline() async throws {
        let service = FakeRenderService()
        let events = EventLog()
        let root = FileManager.default.temporaryDirectory.appending(path: "s04-missing-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = try #require(try root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        func coordinator(_ base: URL) -> DevelopRenderCoordinator {
            DevelopRenderCoordinator(
                service: service, resolve: { _, path in base.appending(path: path, directoryHint: .notDirectory) },
                fileAccess: UnreadableFileAccess(), deliver: { event in events.append(event) }
            )
        }
        let inRoot = Self.record(model: "Canon EOS R7", volumeUUID: volume)
        // Each coordinator is kept alive until its state arrives.
        let first = coordinator(root)
        await first.open(inRoot, context: Self.context(generation: 1))
        try await events.waitFor { $0.states.contains { $0.0 == inRoot.variantID && $0.1 == .missing } }
        let otherVolume = Self.record(model: "Canon EOS R7", volumeUUID: "ANOTHER-VOLUME")
        let second = coordinator(root)
        await second.open(otherVolume, context: Self.context(generation: 2))
        try await events.waitFor { $0.states.contains { $0.0 == otherVolume.variantID && $0.1 == .offline } }
        let absentRoot = Self.record(model: "Canon EOS R7", volumeUUID: volume)
        let third = coordinator(root.appending(path: "detached", directoryHint: .isDirectory))
        await third.open(absentRoot, context: Self.context(generation: 3))
        try await events.waitFor { $0.states.contains { $0.0 == absentRoot.variantID && $0.1 == .offline } }
        withExtendedLifetime((first, second, third)) {}
        #expect(service.calls.withLock { $0.inspect } == 0)
    }

    @Test("S04 review: a file changed or taken offline after its first open is re-checked before every decode (never a false Unsupported)")
    func recheckedAfterFirstOpen() async throws {
        let service = FakeRenderService()
        let events = EventLog()
        let files = MutableFactsFileAccess(size: 1000, mtime: 42)
        let root = FileManager.default.temporaryDirectory.appending(path: "s04-recheck-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = try #require(try root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let resolved = Protected(0)
        let coordinator = DevelopRenderCoordinator(
            service: service, resolve: { _, path in resolved.withLock { $0 += 1 }; return root.appending(path: path, directoryHint: .notDirectory) },
            fileAccess: files, deliver: { event in events.append(event) }
        )
        let record = Self.record(model: "Canon EOS R7", volumeUUID: volume)
        await coordinator.open(record, context: Self.context(generation: 1))
        try await events.waitFor { $0.states.contains { $0.0 == record.variantID && $0.1 == .decodable } }
        let decodesBefore = service.calls.withLock { $0.materialize }
        // Changed after the first open: the next open reports it, no decode.
        files.size.withLock { $0 = 1001 }
        await coordinator.open(record, context: Self.context(generation: 2))
        try await events.waitFor { $0.states.contains { $0.0 == record.variantID && $0.1 == .changed } }
        #expect(service.calls.withLock { $0.materialize } == decodesBefore, "no decode of a changed file")
        // Back to the imported size, then the file disappears: missing (root present, same volume).
        files.size.withLock { $0 = 1000 }
        files.unreadable.withLock { $0 = true }
        await coordinator.open(record, context: Self.context(generation: 3))
        try await events.waitFor { $0.states.contains { $0.0 == record.variantID && $0.1 == .missing } }
        #expect(resolved.withLock { $0 } == 1, "the resolved URL is cached; only the file checks repeat")
        #expect(!events.snapshot().states.contains { if case .unsupported = $0.1 { return true }; return false })
    }

    @Test("Tier C: inspection says unsupported → explicit state, embedded preview requested, no fit decode")
    func tierC() async throws {
        let service = FakeRenderService(decodable: false)
        let events = EventLog()
        let coordinator = DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
            deliver: { event in events.append(event) }
        )
        await coordinator.open(Self.record(model: "Canon PowerShot S100V"), context: Self.context(generation: 1))
        try await events.waitFor { log in log.states.contains { if case .unsupported = $0.1 { return true }; return false } }
        #expect(service.calls.withLock { $0.embedded } == 1 && service.calls.withLock { $0.materialize } == 0)
    }

    @Test("Admission: one render in flight and one pending; newer replaces pending; an older request never overtakes")
    func renderAdmission() async throws {
        let service = FakeRenderService()
        service.holdRenders.withLock { $0 = true }
        let events = EventLog()
        let coordinator = DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
            deliver: { event in events.append(event) }
        )
        let requests = (1...5).map { Self.request(sequence: UInt64($0)) }
        await coordinator.render(requests[0])
        try await waitUntil { service.calls.withLock { $0.renderStarted.count } == 1 }
        await coordinator.render(requests[1])
        await coordinator.render(requests[3])
        await coordinator.render(requests[2]) // arrives late: older than the pending one
        try await events.waitFor { $0.superseded.count == 2 }
        #expect(Set(events.snapshot().superseded) == [requests[1].requestID, requests[2].requestID])
        service.holdRenders.withLock { $0 = false }
        try await waitUntil { service.calls.withLock { $0.renderStarted.count } == 2 }
        #expect(service.calls.withLock { $0.renderStarted } == [requests[0].requestID, requests[3].requestID])
        await coordinator.render(requests[2])
        try await events.waitFor { $0.superseded.count == 3 }
        #expect(service.calls.withLock { $0.renderStarted.count } == 2, "a request older than one already started is dropped")
        await coordinator.render(requests[4])
        try await waitUntil { service.calls.withLock { $0.renderStarted.count } == 3 }
    }

    @Test("Prefetch: neighbors decode after the idle delay at prefetch priority; a gesture pause stops new prefetch")
    func prefetch() async throws {
        let service = FakeRenderService()
        let events = EventLog()
        let coordinator = DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
            deliver: { event in events.append(event) }
        )
        await coordinator.open(Self.record(model: "Canon EOS R7"), context: Self.context(generation: 1))
        try await events.waitFor { $0.fitReady > 0 }
        await coordinator.setPaused(.gesture, true)
        let neighbors = (0..<2).map { index in
            Self.record(model: "Canon EOS R7", sourceHash: FakeDigester.digest(Data("neighbor-\(index)".utf8)))
        }
        await coordinator.setNeighbors(neighbors)
        try await Task.sleep(for: .milliseconds(600))
        #expect(service.calls.withLock { $0.prefetchMaterialize } == 0, "paused during a gesture")
        await coordinator.setPaused(.gesture, false)
        try await events.waitFor(timeout: 5) { $0.prefetched == 2 }
        #expect(service.calls.withLock { $0.prefetchMaterialize } == 2)
        #expect(service.calls.withLock { $0.pinned.last?.count } == 3, "active plus two neighbors are leased")
    }

    // MARK: Helpers

    static func context(generation: Int64) -> DevelopOpenContext {
        DevelopOpenContext(
            generation: generation, values: .identity,
            view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1600, canvasPixelHeight: 1000),
            display: .sRGBFallback, catalogID: CatalogID(), inputTimestamp: nil
        )
    }

    static func request(sequence: UInt64) -> RenderRequest {
        RenderRequest(
            variantID: variantA, generation: 1, sequence: sequence,
            source: RawSourceHandle(url: URL(fileURLWithPath: "/fake/a.CR3"), sourceHash: recipe1, orientation: .up, declaredWidth: 10, declaredHeight: 10, cameraModel: nil),
            values: DevelopValues(exposure: .clamping(hundredths: Int(sequence))), recipeHash: recipe1, quality: .fit,
            view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 100, canvasPixelHeight: 100),
            region: nil, diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil
        )
    }
}

/// Polls `condition` (up to `timeout` seconds).
func waitUntil(timeout: Double = 5, _ condition: @Sendable () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "condition not met in time") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Events the coordinator delivered, in order.
final class EventLog: Sendable {
    struct Snapshot {
        var states: [(VariantID, DevelopSourceState)] = []
        var superseded: [UUID] = []
        var fitReady = 0
        var prefetched = 0
        var failures: [UUID] = []
    }

    private let log = Protected(Snapshot())

    func append(_ event: DevelopEvent) {
        log.withLock { log in
            switch event {
            case let .sourceState(variant, _, state, _, _): log.states.append((variant, state))
            case .superseded(let request): log.superseded.append(request.requestID)
            case .fitReady: log.fitReady += 1
            case .prefetched: log.prefetched += 1
            case let .renderFailed(request, _): log.failures.append(request.requestID)
            default: break
            }
        }
    }

    func snapshot() -> Snapshot { log.withLock { $0 } }

    func waitFor(timeout: Double = 5, _ condition: @escaping @Sendable (Snapshot) -> Bool) async throws {
        try await waitUntil(timeout: timeout) { condition(self.snapshot()) }
    }
}

/// A minimal lock box for test fakes.
final class Protected<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    init(_ state: State) {
        self.state = state
    }

    func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}

/// A renderer that records calls and never produces frames (this target may not import
/// Metal): renders suspend while `holdRenders` is set, then fail with `cancelled`.
final class FakeRenderService: DevelopRenderService {
    struct Calls {
        var inspect = 0
        var materialize = 0
        var prefetchMaterialize = 0
        var embedded = 0
        var renderStarted: [UUID] = []
        var pinned: [Set<SHA256Digest>] = []
    }

    let calls = Protected(Calls())
    let holdRenders = Protected(false)
    let decodable: Bool
    private let surfaces = Protected(Set<SHA256Digest>())

    init(decodable: Bool = true) {
        self.decodable = decodable
    }

    func inspect(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection {
        calls.withLock { $0.inspect += 1 }
        return S04DevelopTests.inspection(decodable: decodable)
    }

    func cachedInspection(for source: RawSourceHandle) -> SourceInspection? { nil }

    func materializeFit(_ source: RawSourceHandle, inspection: SourceInspection, priority: DecodePriority) async throws -> BufferDescriptor {
        calls.withLock { calls in
            if priority == .prefetch { calls.prefetchMaterialize += 1 } else { calls.materialize += 1 }
        }
        return BufferDescriptor(width: 2560, height: 1706, bytesPerRow: 2560 * 8, sourceConfigHash: S04DevelopTests.recipe2,
                                resolutionScale: 2.71875, storageOwner: "fake")
    }

    func hasFitSurface(for source: RawSourceHandle) -> Bool { false }

    func materializeFull(_ source: RawSourceHandle, inspection: SourceInspection, visible: PixelRect) async throws -> FullResolutionStatus {
        FullResolutionStatus(region: visible, bandsDone: 1, bandsTotal: 1, visibleReady: true, visibleSeconds: 0)
    }

    func fullResolutionStatus() -> FullResolutionStatus? { nil }
    func releaseFullResolution() {}

    func render(_ request: RenderRequest) async throws -> PresentationFrame {
        calls.withLock { $0.renderStarted.append(request.requestID) }
        while holdRenders.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        throw PhotoError(.cancelled, safeDiagnostic: "fake renderer produces no frames")
    }

    func renderEmbeddedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? {
        calls.withLock { $0.embedded += 1 }
        return nil
    }

    func renderCachedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? { nil }
    func storeRenderedPreviews(source: RawSourceHandle, inspection: SourceInspection, headRecipeHash: SHA256Digest, values: DevelopValues, catalogID: CatalogID?) {}

    func pinSurfaces(for sourceHashes: Set<SHA256Digest>) {
        calls.withLock { $0.pinned.append(sourceHashes) }
    }

    func handleMemoryPressure(_ level: MemoryPressureLevel) {}
    func sample(_ frame: PresentationFrame, request: RenderRequest, points: [NormalizedPoint]) async -> FrameSamples? { nil }
    func statistics() -> RenderStatistics { RenderStatistics() }
    func resetSession() {}
}

/// File facts only (every other import operation is refused).
/// Facts that a test can change between opens (size, or unreadable as a vanished file).
final class MutableFactsFileAccess: ImportFileAccess, @unchecked Sendable {
    let size: Protected<Int64>
    let mtime: Int64?
    let unreadable = Protected(false)

    init(size: Int64, mtime: Int64?) {
        self.size = Protected(size)
        self.mtime = mtime
    }

    func readFacts(of url: URL, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> SourceReadFacts {
        if unreadable.withLock({ $0 }) { throw PhotoError(.sourceUnavailable, safeDiagnostic: "no such file") }
        return SourceReadFacts(byteLength: size.withLock { $0 }, modificationNanoseconds: mtime, volumeUUID: "TEST",
                               locationKey: FakeDigester.digest(Data(url.path.utf8)), contentHash: nil)
    }

    private func refused() -> PhotoError { PhotoError(.unsupportedOperation, safeDiagnostic: "not used by Develop") }
    func preflight(sourceRoot: URL, destinationRoot: URL?, isCancelled: @escaping @Sendable () -> Bool) throws -> ImportPreflight { throw refused() }
    func enumerate(sourceRoot: URL, chunkSize: Int, isCancelled: @escaping @Sendable () -> Bool, deliver: ([DiscoveredFile]) throws -> Void) throws { throw refused() }
    func occupancy(root: URL, relativePath: String) throws -> DestinationOccupancy { throw refused() }
    func transfer(source: URL, expectedHash: SHA256Digest?, destinationRoot: URL, relativePath: String, partialName: String, allowClone: Bool,
                  isCancelled: @escaping @Sendable () -> Bool) throws -> TransferResult { throw refused() }
    func adoptExisting(destinationRoot: URL, relativePath: String, expectedHash: SHA256Digest, isCancelled: @escaping @Sendable () -> Bool) throws -> TransferResult? { throw refused() }
    func removeOwnPartial(destinationRoot: URL, relativePath: String, partialName: String) throws -> Bool { throw refused() }
}

/// Every read fails as a vanished file does.
struct UnreadableFileAccess: ImportFileAccess {
    func readFacts(of url: URL, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> SourceReadFacts {
        throw PhotoError(.sourceUnavailable, safeDiagnostic: "no such file")
    }

    private func refused() -> PhotoError { PhotoError(.unsupportedOperation, safeDiagnostic: "not used by Develop") }
    func preflight(sourceRoot: URL, destinationRoot: URL?, isCancelled: @escaping @Sendable () -> Bool) throws -> ImportPreflight { throw refused() }
    func enumerate(sourceRoot: URL, chunkSize: Int, isCancelled: @escaping @Sendable () -> Bool, deliver: ([DiscoveredFile]) throws -> Void) throws { throw refused() }
    func occupancy(root: URL, relativePath: String) throws -> DestinationOccupancy { throw refused() }
    func transfer(source: URL, expectedHash: SHA256Digest?, destinationRoot: URL, relativePath: String, partialName: String, allowClone: Bool,
                  isCancelled: @escaping @Sendable () -> Bool) throws -> TransferResult { throw refused() }
    func adoptExisting(destinationRoot: URL, relativePath: String, expectedHash: SHA256Digest, isCancelled: @escaping @Sendable () -> Bool) throws -> TransferResult? { throw refused() }
    func removeOwnPartial(destinationRoot: URL, relativePath: String, partialName: String) throws -> Bool { throw refused() }
}

struct FactsFileAccess: ImportFileAccess {
    let size: Int64
    let mtime: Int64?

    func readFacts(of url: URL, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> SourceReadFacts {
        SourceReadFacts(byteLength: size, modificationNanoseconds: mtime, volumeUUID: "TEST", locationKey: FakeDigester.digest(Data(url.path.utf8)), contentHash: nil)
    }

    private func refused() -> PhotoError { PhotoError(.unsupportedOperation, safeDiagnostic: "not used by Develop") }
    func preflight(sourceRoot: URL, destinationRoot: URL?, isCancelled: @escaping @Sendable () -> Bool) throws -> ImportPreflight { throw refused() }
    func enumerate(sourceRoot: URL, chunkSize: Int, isCancelled: @escaping @Sendable () -> Bool, deliver: ([DiscoveredFile]) throws -> Void) throws { throw refused() }
    func occupancy(root: URL, relativePath: String) throws -> DestinationOccupancy { throw refused() }
    func transfer(source: URL, expectedHash: SHA256Digest?, destinationRoot: URL, relativePath: String, partialName: String, allowClone: Bool,
                  isCancelled: @escaping @Sendable () -> Bool) throws -> TransferResult { throw refused() }
    func adoptExisting(destinationRoot: URL, relativePath: String, expectedHash: SHA256Digest, isCancelled: @escaping @Sendable () -> Bool) throws -> TransferResult? { throw refused() }
    func removeOwnPartial(destinationRoot: URL, relativePath: String, partialName: String) throws -> Bool { throw refused() }
}
