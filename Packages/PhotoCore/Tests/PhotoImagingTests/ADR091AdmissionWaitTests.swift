import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// A scripted process footprint (ADR-091 item 5): tests that are not about memory give their
/// engine a fixed, small footprint, so residue from earlier tests in the same process can never
/// refuse their decodes; the admission tests below script it.
final class ScriptedFootprint: ProcessFootprintReader, @unchecked Sendable {
    private let bytes: Protected<Int>

    init(_ bytes: Int) {
        self.bytes = Protected(bytes)
    }

    /// 512 MiB: what tests that are not about memory report.
    static func small() -> ScriptedFootprint { ScriptedFootprint(512 << 20) }

    func set(_ value: Int) { bytes.withLock { $0 = value } }
    func physicalFootprint() -> Int { bytes.withLock { $0 } }
    func lifetimeMaximumFootprint() -> Int { physicalFootprint() }
    func kernelIntervalMaximumFootprint() -> Int { physicalFootprint() }
    func diskIO() -> (bytesRead: UInt64, bytesWritten: UInt64) { (0, 0) }
}

/// ADR-091 items 2, 4 and 5 on the engine: an active decode that does not fit after eviction
/// waits on the heavy lane (woken by a lease release, cancelled as usual, failing transiently at
/// the bound); a prefetch never waits; the refusal check adds the decode's own estimate; the
/// error carries the footprint at refusal. The engine's admission runs on its real lane with a
/// scripted footprint (no RAW decode is needed: `admit` is the lane job).
@Suite("ADR-091 imaging: memory admission waits on the lane", .serialized)
struct ADR091AdmissionWaitTests {
    static let gib = 1 << 30
    /// 30 MP: estimate 840 MB at 28 B per native pixel (not a large source).
    static let pixels = 30_000_000
    static let hash = TestDigester().sha256(of: Data("adr091".utf8))

    static func engine(_ footprint: ScriptedFootprint, waitSeconds: Double = 30, recheckSeconds: Double = 30) throws -> DevelopRenderEngine {
        var configuration = DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib)
        // ADR-106 raised the editing budget to 8 GiB; these mechanism tests keep their figures at 3 GiB.
        configuration.memoryBudgetBytes = ExportLimits.performancePhaseEditingBudgetBytes
        configuration.admissionWaitSeconds = waitSeconds
        configuration.admissionRecheckSeconds = recheckSeconds
        return try DevelopRenderEngine(configuration: configuration, digester: TestDigester(), diskCache: nil, footprint: footprint)
    }

    /// The phases the engine reported, in order.
    final class Phases: @unchecked Sendable {
        private let phases = Protected([MemoryAdmissionWait]())
        func attach(_ engine: DevelopRenderEngine) {
            _ = engine.addMemoryAdmissionObserver { [phases] wait in phases.withLock { $0.append(wait) } }
        }
        var all: [MemoryAdmissionWait] { phases.withLock { $0 } }
    }

    /// `admit` as the lane job of an active fit decode (as `materializeFit` runs it).
    static func admitOnLane(_ engine: DevelopRenderEngine, priority: DecodePriority = .activeFit, pixels: Int = pixels,
                            currentPriority: @escaping @Sendable () -> DecodePriority? = { nil }) -> Task<Bool, Error> {
        Task {
            try await engine.lane.run(priority: priority.rawValue) { isCancelled in
                try engine.admit(pixels: pixels, priority: priority, sourceHash: hash, isCancelled: isCancelled,
                                 currentPriority: currentPriority)
            }
        }
    }

    static func waitForWaiting(_ engine: DevelopRenderEngine) async throws {
        let deadline = Date().addingTimeInterval(10)
        while engine.statistics().admissionWaits == 0 {
            try #require(Date() < deadline, "the decode never started waiting")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("An active decode over the line waits on the lane and is admitted when a released lease lets it fit (woken, not polled)")
    func waitThenAdmit() async throws {
        let footprint = ScriptedFootprint(Int(2.9 * Double(Self.gib)))
        let engine = try Self.engine(footprint) // re-check every 30 s: only a wake can admit it in time
        defer { engine.shutdown() }
        let phases = Phases()
        phases.attach(engine)
        let started = Date()
        let admission = Self.admitOnLane(engine)
        try await Self.waitForWaiting(engine)
        footprint.set(Self.gib)
        engine.pinSurfaces(for: []) // a surface lease released
        let large = try await admission.value
        #expect(!large)
        #expect(Date().timeIntervalSince(started) < 5, "admitted by the wake, not by the 30 s re-check")
        let statistics = engine.statistics()
        #expect(statistics.admissionWaits == 1 && statistics.admissionWaitsAdmitted == 1 && statistics.admissionRefusals == 0)
        #expect(phases.all.map(\.phase) == [.waiting, .admitted])
        #expect(phases.all.allSatisfy { $0.sourceHash == Self.hash && $0.estimateBytes == Self.pixels * 28 })
        #expect(phases.all.map(\.sequence) == phases.all.map(\.sequence).sorted() && Set(phases.all.map(\.sequence)).count == 2)
    }

    @Test("Still over the line at the bound: a transient memoryAdmission error carrying the footprint at refusal; no spinning")
    func waitThenTransientFailure() async throws {
        let high = Int(2.9 * Double(Self.gib))
        let footprint = ScriptedFootprint(high)
        let engine = try Self.engine(footprint, waitSeconds: 0.4, recheckSeconds: 0.1)
        defer { engine.shutdown() }
        let phases = Phases()
        phases.attach(engine)
        let started = Date()
        let result = await Self.admitOnLane(engine).result
        let elapsed = Date().timeIntervalSince(started)
        guard case .failure(let failure) = result, let error = failure as? PhotoError else {
            Issue.record("expected a typed failure, got \(result)")
            return
        }
        #expect(error.code == .resourceUnavailable && error.retryability == .transient)
        let facts = try #require(error.memoryAdmission)
        #expect(facts.footprintBytes == high && facts.estimateBytes == Self.pixels * 28 && facts.budgetBytes == 3 << 30)
        #expect(error.safeDiagnostic.contains("TruongRoom memory limit") && error.safeDiagnostic.contains("\(high >> 20) MiB at refusal"))
        #expect(error.safeDiagnostic.contains("live malloc heap"))
        #expect(elapsed >= 0.4 && elapsed < 5, "bounded: \(elapsed) s")
        let statistics = engine.statistics()
        #expect(statistics.admissionWaits == 1 && statistics.admissionWaitTimeouts == 1 && statistics.admissionRefusals == 1)
        #expect(statistics.lastAdmissionFootprintBytes == high)
        #expect(phases.all.map(\.phase) == [.waiting, .timedOut])
    }

    @Test("A newer open or edit cancels the waiting decode at once; a decode demoted to prefetch stops waiting")
    func cancellationDuringWait() async throws {
        let footprint = ScriptedFootprint(Int(2.9 * Double(Self.gib)))
        let engine = try Self.engine(footprint)
        defer { engine.shutdown() }
        let phases = Phases()
        phases.attach(engine)
        let admission = Self.admitOnLane(engine)
        try await Self.waitForWaiting(engine)
        let cancelledAt = Date()
        admission.cancel()
        let result = await admission.result
        #expect(Date().timeIntervalSince(cancelledAt) < 5, "the cancel wakes the wait (re-check is 30 s)")
        if case .failure(let error) = result {
            #expect((error as? PhotoError)?.code == .cancelled)
        } else {
            Issue.record("a cancelled wait must not admit")
        }

        // Its last active caller left: the shared decode is demoted to prefetch and stops waiting.
        let priority = Protected<DecodePriority?>(.activeFit)
        let demoted = Self.admitOnLane(engine, currentPriority: { priority.withLock { $0 } })
        let deadline = Date().addingTimeInterval(10)
        while engine.statistics().admissionWaits < 2 {
            try #require(Date() < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        priority.withLock { $0 = .prefetch }
        engine.admissionWaiter.wake()
        let demotedResult = await demoted.result
        if case .failure(let error) = demotedResult {
            #expect((error as? PhotoError)?.code == .cancelled)
        } else {
            Issue.record("a demoted wait must not admit")
        }
        let statistics = engine.statistics()
        #expect(statistics.admissionWaitsCancelled == 2 && statistics.admissionWaitsAdmitted == 0 && statistics.admissionRefusals == 0)
        #expect(phases.all.map(\.phase) == [.waiting, .cancelled, .waiting, .cancelled])
    }

    @Test("A prefetch never waits: declined at once (quietly cancelled), as before")
    func prefetchNeverWaits() async throws {
        let footprint = ScriptedFootprint(Int(2.9 * Double(Self.gib)))
        let engine = try Self.engine(footprint)
        defer { engine.shutdown() }
        let started = Date()
        let result = await Self.admitOnLane(engine, priority: .prefetch).result
        #expect(Date().timeIntervalSince(started) < 5)
        if case .failure(let error) = result {
            #expect((error as? PhotoError)?.code == .cancelled)
        } else {
            Issue.record("an over-budget prefetch is declined")
        }
        let statistics = engine.statistics()
        #expect(statistics.admissionWaits == 0 && statistics.admissionDeclinedPrefetches == 1 && statistics.admissionRefusals == 0)
    }

    @Test("The refusal check adds the decode's own estimate (with the 512 MiB margin as its floor); callers that do not wait are refused at once")
    func estimateIsCounted() throws {
        let footprint = ScriptedFootprint(2 * Self.gib)
        let engine = try Self.engine(footprint)
        defer { engine.shutdown() }
        // 2 GiB + 45.7 MP × 28 B (1.28 GB) > 3 GiB: refused, though 2 GiB is under the old 2.5 GiB line.
        let big = PhotoErrorProbe.catching { _ = try engine.admit(pixels: 45_700_000, priority: .activeFit, waitsForMemory: false) }
        #expect(big?.memoryAdmission?.estimateBytes == 45_700_000 * 28 && big?.retryability == .transient)
        #expect(engine.statistics().admissionWaits == 0, "a caller that does not wait never waits")
        // 2 GiB + max(10 MP × 28 B, 512 MiB) ≤ 3 GiB: admitted.
        #expect(PhotoErrorProbe.catching { _ = try engine.admit(pixels: 10_000_000, priority: .activeFit, waitsForMemory: false) } == nil)
        // The S04 margin stays the floor of the check: a tiny estimate still needs 512 MiB left.
        #expect(engine.admissionFits(footprint: 2 * Self.gib, estimate: 1))
        #expect(!engine.admissionFits(footprint: Int(2.6 * Double(Self.gib)), estimate: 1))
        // The footprint at refusal is the one measured after the eviction.
        footprint.set(Int(2.6 * Double(Self.gib)))
        let refused = PhotoErrorProbe.catching { _ = try engine.admit(pixels: 45_700_000, priority: .activeFit, waitsForMemory: false) }
        #expect(refused?.memoryAdmission?.footprintBytes == Int(2.6 * Double(Self.gib)))
        #expect(engine.statistics().admissionRefusals == 2)
    }
}

/// The typed error a throwing call produced (nil when it returned).
enum PhotoErrorProbe {
    static func catching(_ body: () throws -> Void) -> PhotoError? {
        do {
            try body()
            return nil
        } catch {
            return error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "untyped error")
        }
    }
}
