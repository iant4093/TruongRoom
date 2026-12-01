import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// ADR-091 items 2–3 on the application side: the coordinator forwards the renderer's memory
/// waits of the active photo and reports a memory failure before the failed state; the one
/// re-open when pressure is back to normal (never a loop); the status texts.
@Suite("ADR-091 develop: memory wait events, the one re-open, status texts", .serialized)
struct ADR091MemoryAdmissionTests {
    typealias S04 = S04DevelopTests

    static func memoryError(footprint: Int = 2_900_000_000) -> PhotoError {
        PhotoError(.resourceUnavailable, detail: .memoryAdmission(footprintBytes: footprint, estimateBytes: 909_000_000, budgetBytes: 3 << 30),
                   retryability: .transient, safeDiagnostic: "TruongRoom memory limit: footprint 2765 MiB at refusal")
    }

    // MARK: The one re-open (item 3)

    @Test("A photo that failed for memory above normal is re-opened once when pressure is back to normal; never at warning; never twice")
    func reopenOnce() {
        let photo = VariantID()
        var rule = MemoryFailureReopen()
        // `#expect` cannot call a mutating member: each decision is taken first.
        func decide(_ level: MemoryPressureLevel, _ active: VariantID) -> Bool { rule.pressureChanged(level, active: active) }
        rule.userOpened(photo)
        let nothingFailed = decide(.normal, photo)
        #expect(!nothingFailed, "nothing failed: no re-open")
        let armedAtWarning = rule.failedForMemory(photo, level: .warning)
        #expect(armedAtWarning && rule.isArmed(for: photo))
        let atWarning = decide(.warning, photo)
        let atCritical = decide(.critical, photo)
        let otherPhoto = decide(.normal, VariantID())
        #expect(!atWarning && !atCritical)
        #expect(!otherPhoto, "another photo is active")
        let backToNormal = decide(.normal, photo)
        let again = decide(.normal, photo)
        #expect(backToNormal, "back to normal: re-open")
        #expect(!again, "once")
        // The re-open failed again (above normal): nothing is armed, so it cannot loop.
        let armedAfterReopen = rule.failedForMemory(photo, level: .critical)
        #expect(!armedAfterReopen && !rule.isArmed(for: photo))
        let afterNormal = decide(.normal, photo)
        #expect(!afterNormal)
        rule.userOpened(photo)
        let armedAfterUserOpen = rule.failedForMemory(photo, level: .warning)
        let afterUserOpen = decide(.normal, photo)
        #expect(armedAfterUserOpen && afterUserOpen, "a user open makes the one re-open available again")
    }

    @Test("A memory failure while pressure is already normal arms nothing and promises no retry")
    func failureAtNormalArmsNothing() {
        let photo = VariantID()
        var rule = MemoryFailureReopen()
        rule.userOpened(photo)
        let armed = rule.failedForMemory(photo, level: .normal)
        #expect(!armed && !rule.isArmed(for: photo))
        // No change to normal can come; any later event re-opens nothing.
        let atNormal = rule.pressureChanged(.normal, active: photo)
        #expect(!atNormal)
        let text = DevelopStatusText.coverage(state: .failed(.resourceUnavailable), inspection: nil, record: nil,
                                              memoryFailure: ADR091MemoryAdmissionTests.memoryError(), memoryRetryArmed: rule.isArmed(for: photo))
        #expect(text.hasPrefix("Not rendered: TruongRoom's own memory limit for editing (3.0 GB; 2.7 GB in use) was reached — open the photo again to retry"),
                "\(text)")
        #expect(!text.contains("tries again") && !text.contains("other apps"))
    }

    // MARK: Status texts (item 3)

    @Test("The failure names TruongRoom's own memory limit (never 'close other apps'); the retry is promised only when armed")
    func statusTexts() {
        let armed = DevelopStatusText.coverage(state: .failed(.resourceUnavailable), inspection: nil, record: nil,
                                               memoryFailure: Self.memoryError(), memoryRetryArmed: true)
        #expect(armed.contains("TruongRoom's own memory limit") && armed.contains("3.0 GB") && armed.contains("2.7 GB in use"), "\(armed)")
        #expect(armed.contains("tries again once when memory pressure is back to normal"))
        let unarmed = DevelopStatusText.coverage(state: .failed(.resourceUnavailable), inspection: nil, record: nil,
                                                 memoryFailure: Self.memoryError())
        #expect(unarmed.contains("open the photo again to retry") && !unarmed.contains("tries again"), "\(unarmed)")
        for text in [armed, unarmed] { #expect(!text.contains("other apps")) }
        let other = DevelopStatusText.coverage(state: .failed(.resourceUnavailable), inspection: nil, record: nil)
        #expect(other.hasPrefix("Not rendered: a render resource is unavailable") && !other.contains("other apps"), "\(other)")
        #expect(DevelopStatusText.waitingForMemory == "Waiting for memory…")
    }

    // MARK: The coordinator (items 2–3)

    @Test("The coordinator forwards the active photo's memory waits (newest only) and reports a memory failure before the failed state")
    func coordinatorEvents() async throws {
        let service = MemoryWaitRenderService()
        let log = OrderedEvents()
        let coordinator = DevelopRenderCoordinator(
            service: service, resolve: { _, path in URL(fileURLWithPath: "/fake/\(path)") }, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
            deliver: { event in log.append(event) }
        )
        let record = S04.record(model: "Canon EOS R7")
        await coordinator.open(record, context: S04.context(generation: 1))
        try await waitUntil { service.hasObserver }
        // The renderer reports a wait of this photo's decode, a stale report, and one for another source.
        service.report(MemoryAdmissionWait(sourceHash: record.sourceHash, phase: .waiting, footprintBytes: 1, estimateBytes: 2, sequence: 5))
        try await waitUntil { log.snapshot().contains { $0 == "wait:waiting" } }
        service.report(MemoryAdmissionWait(sourceHash: record.sourceHash, phase: .admitted, footprintBytes: 1, estimateBytes: 2, sequence: 4))
        service.report(MemoryAdmissionWait(sourceHash: S04.recipe2, phase: .admitted, footprintBytes: 1, estimateBytes: 2, sequence: 6))
        try await Task.sleep(for: .milliseconds(50))
        #expect(log.snapshot().filter { $0.hasPrefix("wait:") } == ["wait:waiting"], "older and other-source reports are not forwarded")
        // The decode ends at the bound: the memory failure precedes the failed state.
        service.release(throwing: Self.memoryError())
        try await waitUntil { log.snapshot().contains("state:failed") }
        let tail = log.snapshot().filter { $0 == "memoryFailed" || $0 == "state:failed" }
        #expect(tail == ["memoryFailed", "state:failed"])
    }

    @Test("Batch B1-G: coordinators sharing one renderer (Develop, Loupe, Before) each keep their memory-wait registration")
    func sharedRendererKeepsEveryObserver() async throws {
        let service = MemoryWaitRenderService()
        let developLog = OrderedEvents()
        let loupeLog = OrderedEvents()
        let resolve: DevelopRenderCoordinator.Resolve = { _, path in URL(fileURLWithPath: "/fake/\(path)") }
        let develop = DevelopRenderCoordinator(service: service, resolve: resolve, fileAccess: FactsFileAccess(size: 1000, mtime: 42),
                                               deliver: { event in developLog.append(event) })
        var loupe: DevelopRenderCoordinator? = DevelopRenderCoordinator(
            service: service, resolve: resolve, fileAccess: FactsFileAccess(size: 1000, mtime: 42), deliver: { event in loupeLog.append(event) }
        )
        let record = S04.record(model: "Canon EOS R7")
        await develop.open(record, context: S04.context(generation: 1))
        try await waitUntil { service.observerCount == 1 }
        await loupe?.open(record, context: S04.context(generation: 1))
        try await waitUntil { service.observerCount == 2 }
        service.report(MemoryAdmissionWait(sourceHash: record.sourceHash, phase: .waiting, footprintBytes: 1, estimateBytes: 2, sequence: 7))
        try await waitUntil { developLog.snapshot().contains("wait:waiting") && loupeLog.snapshot().contains("wait:waiting") }
        // The held decodes finish; a coordinator that goes away removes only its own registration.
        service.release(throwing: nil)
        loupe = nil
        try await waitUntil { service.observerCount == 1 }
        service.report(MemoryAdmissionWait(sourceHash: record.sourceHash, phase: .admitted, footprintBytes: 1, estimateBytes: 2, sequence: 8))
        try await waitUntil { developLog.snapshot().contains("wait:admitted") }
        #expect(!loupeLog.snapshot().contains("wait:admitted"))
        _ = develop
    }
}

/// The coordinator's events as short strings, in delivery order.
final class OrderedEvents: Sendable {
    private let events = Protected([String]())

    func append(_ event: DevelopEvent) {
        let name: String? = switch event {
        case let .memoryWait(_, _, wait): "wait:\(wait.phase.rawValue)"
        case .memoryFailed: "memoryFailed"
        case let .sourceState(_, _, state, _, _): "state:\(state.ledgerName)"
        default: nil
        }
        if let name { events.withLock { $0.append(name) } }
    }

    func snapshot() -> [String] { events.withLock { $0 } }
}

/// A renderer whose active fit decode is held until the test releases it, and which reports
/// memory waits through the ADR-091 observer.
final class MemoryWaitRenderService: DevelopRenderService, @unchecked Sendable {
    private let observers = Protected([UUID: @Sendable (MemoryAdmissionWait) -> Void]())
    private let outcome = Protected<PhotoError??>(nil)

    var hasObserver: Bool { observers.withLock { !$0.isEmpty } }
    var observerCount: Int { observers.withLock { $0.count } }
    func report(_ wait: MemoryAdmissionWait) { for observer in observers.withLock({ Array($0.values) }) { observer(wait) } }
    func release(throwing error: PhotoError?) { outcome.withLock { $0 = .some(error) } }

    func addMemoryAdmissionObserver(_ observer: @escaping @Sendable (MemoryAdmissionWait) -> Void) -> UUID {
        let id = UUID()
        observers.withLock { $0[id] = observer }
        return id
    }

    func removeMemoryAdmissionObserver(_ id: UUID) {
        observers.withLock { $0[id] = nil }
    }

    func inspect(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection {
        S04DevelopTests.inspection()
    }

    func cachedInspection(for source: RawSourceHandle) -> SourceInspection? { nil }

    func materializeFit(_ source: RawSourceHandle, inspection: SourceInspection, priority: DecodePriority) async throws -> BufferDescriptor {
        guard priority != .prefetch else { throw PhotoError(.cancelled, safeDiagnostic: "no prefetch here") }
        while true {
            if let result = outcome.withLock({ $0 }) {
                if let error = result { throw error }
                break
            }
            try await Task.sleep(for: .milliseconds(5))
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
        throw PhotoError(.cancelled, safeDiagnostic: "fake renderer produces no frames")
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
