import Foundation
import os
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// `SourceRootResolver` with in-memory fakes (alpha review finding R1): a failure that says nothing
/// about the folder (no catalog open yet, a catalog read that failed, a caller that was cancelled)
/// is never remembered; a bookmark that does not resolve is remembered for a short time only;
/// concurrent first calls share one resolution and one security scope.
///
/// Alpha follow-ups (review F3, F4, F11): a `reset()` during a resolution sends no waiter away with
/// an error (one extra round against the session open now, never more); a transient bookmark error
/// is classified once, by the resolver, for itself and its callers; two generations overlapping
/// for one root, the refreshed-bookmark write (only into a writable catalog; reset or register
/// while it waits), two different catalogs, and the generation break after the retry sleep.
@Suite("Source root resolver (fakes)", .serialized)
struct SourceRootResolverTests {
    /// Counts resolutions and scopes; paths in `failing` do not resolve; a path in `stale` resolves
    /// with a refreshed bookmark (its bytes are the path and `freshSuffix`, which resolves to the
    /// same folder and is not stale).
    final class RecordingSourceAccess: SourceAccess, @unchecked Sendable {
        static let freshSuffix = "#fresh"

        struct State {
            var resolveCalls = 0
            var begun = 0
            var ended = 0
            var failing: [String: PhotoError] = [:]
            var stale: Set<String> = []
            /// Errors thrown by the next resolves of any path, first to last (then `failing` applies).
            var failNext: [PhotoError] = []
        }

        let state = OSAllocatedUnfairLock(initialState: State())

        final class Scope: ScopedSourceAccess, @unchecked Sendable {
            let url: URL
            private let owner: RecordingSourceAccess
            private let active = OSAllocatedUnfairLock(initialState: true)
            init(url: URL, owner: RecordingSourceAccess) {
                self.url = url
                self.owner = owner
            }
            var didStartScope: Bool { true }
            func end() {
                let wasActive = active.withLock { value -> Bool in
                    defer { value = false }
                    return value
                }
                if wasActive { owner.state.withLock { $0.ended += 1 } }
            }
        }

        func makeBookmark(for url: URL, readOnly: Bool) throws -> SourceBookmark { SourceBookmark(data: Data(url.path.utf8), readOnly: readOnly) }
        func resolve(_ bookmark: SourceBookmark) throws -> ResolvedSourceBookmark {
            let stored = String(decoding: bookmark.data, as: UTF8.self)
            let fresh = stored.hasSuffix(Self.freshSuffix)
            let path = fresh ? String(stored.dropLast(Self.freshSuffix.count)) : stored
            let (failure, stale) = state.withLock { s -> (PhotoError?, Bool) in
                s.resolveCalls += 1
                if !s.failNext.isEmpty { return (s.failNext.removeFirst(), false) }
                return (s.failing[path], !fresh && s.stale.contains(path))
            }
            if let failure { throw failure }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            guard stale else { return ResolvedSourceBookmark(url: url, wasStale: false, refreshed: nil) }
            return ResolvedSourceBookmark(
                url: url, wasStale: true, refreshed: SourceBookmark(data: Data((path + Self.freshSuffix).utf8), readOnly: bookmark.readOnly)
            )
        }
        func beginScopedAccess(to url: URL) -> any ScopedSourceAccess {
            state.withLock { $0.begun += 1 }
            return Scope(url: url, owner: self)
        }
        func readOnlyFacts(of url: URL) throws -> SourceFileFacts { throw PhotoError(.unsupportedOperation, safeDiagnostic: "unused") }

        var resolveCalls: Int { state.withLock { $0.resolveCalls } }
        var activeScopes: Int { state.withLock { $0.begun - $0.ended } }
        var begun: Int { state.withLock { $0.begun } }
    }

    struct Harness {
        let sessions: CatalogSessionController
        let factory = ImportStoreFactory()
        let access = RecordingSourceAccess()
        let resolver: SourceRootResolver

        init(resolver make: (CatalogSessionController, RecordingSourceAccess) -> SourceRootResolver = { SourceRootResolver(sessions: $0, sourceAccess: $1) }) {
            sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: CallLog()), storeFactory: factory)
            resolver = make(sessions, access)
        }

        func open() async throws -> MemoryImportStore {
            _ = try await sessions.createCatalog(at: URL(fileURLWithPath: "/fake/R1.trcat", isDirectory: true))
            return try #require(factory.stores.withLock { $0.last }).memory
        }

        /// A root in the catalog whose bookmark is its path.
        func addRoot(_ store: MemoryImportStore, path: String) -> SourceRootID {
            let id = SourceRootID()
            store.state.withLock {
                $0.roots[id] = SourceRootRecord(rootID: id, role: .addSource, bookmark: Data(path.utf8), readOnly: true, volumeUUID: "TEST", displayName: "src")
            }
            return id
        }
    }

    static func caught(_ body: () async throws -> Void) async -> PhotoError? {
        do {
            try await body()
            return nil
        } catch {
            return error as? PhotoError ?? PhotoError(.invalidInput, safeDiagnostic: "not a PhotoError: \(type(of: error))")
        }
    }

    /// The real catalog store's rule (PhotoCatalogTests pins it): a read made by a cancelled task
    /// throws `cancelled`.
    static let cancelAwareRead: @Sendable (SourceRootID) async throws -> Void = { _ in
        if Task.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "read source root cancelled before commit") }
    }

    @Test("R1: a caller cancelled during the first resolution does not take the root offline for the session")
    func cancelledCallerDoesNotPoisonTheRoot() async throws {
        let h = Harness()
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/b")
        store.sourceRootHook.withLock { $0 = Self.cancelAwareRead }
        // Develop's neighbor prefetch, cancelled by the next arrow key while it resolves the root.
        let prefetch = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try? await h.resolver.url(for: root)
        }
        _ = await prefetch.value
        // The photo the user then opens, and every later one of that folder.
        let url = try await h.resolver.url(for: root)
        #expect(url.path == "/photos/b")
        #expect(await h.resolver.isUnavailable(root) == false)
        let file = try await h.resolver.fileURL(rootID: root, relativePath: "2026/IMG_0001.CR3")
        #expect(file.path == "/photos/b/2026/IMG_0001.CR3")
        #expect(h.access.activeScopes == 1, "one security scope for the root")
    }

    /// A clock the test moves.
    final class TestClock: Sendable {
        private let base = ContinuousClock.now
        private let offset = OSAllocatedUnfairLock(initialState: Duration.zero)
        var now: ContinuousClock.Instant { base + offset.withLock { $0 } }
        func advance(_ duration: Duration) { offset.withLock { $0 += duration } }
    }

    /// Blocks reads until released, and says when the first one arrived.
    final class Gate: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (arrived: 0, open: false))
        var arrived: Int { state.withLock { $0.arrived } }
        func release() { state.withLock { $0.open = true } }
        func wait() async {
            state.withLock { $0.arrived += 1 }
            while !state.withLock({ $0.open }) { try? await Task.sleep(for: .milliseconds(1)) }
        }
        func waitUntilArrived(_ count: Int = 1) async {
            while arrived < count { try? await Task.sleep(for: .milliseconds(1)) }
        }
    }

    static func fastResolver(clock: TestClock? = nil) -> (CatalogSessionController, RecordingSourceAccess) -> SourceRootResolver {
        let now: @Sendable () -> ContinuousClock.Instant
        if let clock {
            now = { clock.now }
        } else {
            now = { ContinuousClock.now }
        }
        return { (sessions: CatalogSessionController, access: RecordingSourceAccess) -> SourceRootResolver in
            SourceRootResolver(
                sessions: sessions, sourceAccess: access, failureRecheckInterval: .seconds(10), transientRetryDelay: .milliseconds(1),
                now: now
            )
        }
    }

    @Test("A catalog read that fails once is tried again within the same call")
    func transientReadFailureIsRetriedAtOnce() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/a")
        let reads = OSAllocatedUnfairLock(initialState: 0)
        store.sourceRootHook.withLock {
            $0 = { _ in
                let count = reads.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 { throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "read source root failed: SQLite 5") }
            }
        }
        let url = try await h.resolver.url(for: root)
        #expect(url.path == "/photos/a")
        #expect(reads.withLock { $0 } == 2)
        #expect(h.access.resolveCalls == 1 && h.access.activeScopes == 1)
    }

    @Test("A catalog read that keeps failing throws a transient error and is not remembered: the next call succeeds")
    func transientFailureThenSuccess() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/a")
        let failing = OSAllocatedUnfairLock(initialState: true)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        store.sourceRootHook.withLock {
            $0 = { _ in
                reads.withLock { $0 += 1 }
                if failing.withLock({ $0 }) { throw PhotoError(.databaseFailure, safeDiagnostic: "read source root failed: SQLite 9") }
            }
        }
        let error = await Self.caught { _ = try await h.resolver.url(for: root) }
        #expect(error?.code == .resourceUnavailable && error?.retryability == .transient, "not `sourceUnavailable`: nothing is known about the folder")
        #expect(reads.withLock { $0 } == SourceRootResolver.transientAttempts)
        #expect(h.access.resolveCalls == 0, "the bookmark was never reached")
        #expect(await h.resolver.isUnavailable(root) == false)
        // A second failing call reads the catalog again (nothing was remembered).
        _ = await Self.caught { _ = try await h.resolver.url(for: root) }
        #expect(reads.withLock { $0 } == 2 * SourceRootResolver.transientAttempts)
        failing.withLock { $0 = false }
        let url = try await h.resolver.url(for: root)
        #expect(url.path == "/photos/a")
        #expect(h.access.begun == 1 && h.access.activeScopes == 1)
    }

    @Test("No open catalog is a transient failure; the root resolves once the catalog is open")
    func noCatalogIsTransient() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let root = SourceRootID()
        let error = await Self.caught { _ = try await h.resolver.url(for: root) }
        #expect(error?.code == .resourceUnavailable && error?.retryability == .transient)
        #expect(await h.resolver.isUnavailable(root) == false)
        let store = try await h.open()
        store.state.withLock {
            $0.roots[root] = SourceRootRecord(rootID: root, role: .addSource, bookmark: Data("/photos/late".utf8), readOnly: true, volumeUUID: nil, displayName: "late")
        }
        #expect(try await h.resolver.url(for: root).path == "/photos/late")
    }

    @Test("A bookmark that does not resolve is remembered (one round trip, not one per thumbnail) and checked again after the interval")
    func definitiveFailureIsRememberedThenRechecked() async throws {
        let clock = TestClock()
        let h = Harness(resolver: Self.fastResolver(clock: clock))
        let store = try await h.open()
        let root = h.addRoot(store, path: "/Volumes/Card/DCIM")
        let offline = PhotoError(.sourceUnavailable, safeDiagnostic: "resolve bookmark failed: file not found")
        h.access.state.withLock { $0.failing["/Volumes/Card/DCIM"] = offline }

        let first = await Self.caught { _ = try await h.resolver.url(for: root) }
        #expect(first?.code == .sourceUnavailable && first?.retryability == .afterUserAction)
        #expect(h.access.resolveCalls == 1, "a definitive answer is not retried at once")
        #expect(await h.resolver.isUnavailable(root))
        for _ in 0..<50 {
            let again = await Self.caught { _ = try await h.resolver.fileURL(rootID: root, relativePath: "100CANON/IMG_0001.CR3") }
            #expect(again?.code == .sourceUnavailable)
        }
        #expect(h.access.resolveCalls == 1, "50 thumbnails of an offline folder cost no bookmark round trip")
        #expect(h.access.begun == 0, "no scope for a folder that did not resolve")

        // Still offline after the interval: one more round trip, remembered again.
        clock.advance(.seconds(11))
        #expect(await h.resolver.isUnavailable(root) == false)
        _ = await Self.caught { _ = try await h.resolver.url(for: root) }
        _ = await Self.caught { _ = try await h.resolver.url(for: root) }
        #expect(h.access.resolveCalls == 2)

        // The disk comes back: found without a relaunch, at the first call after the interval.
        h.access.state.withLock { $0.failing = [:] }
        let early = await Self.caught { _ = try await h.resolver.url(for: root) }
        #expect(early?.code == .sourceUnavailable, "inside the interval the remembered answer stands")
        clock.advance(.seconds(11))
        #expect(try await h.resolver.url(for: root).path == "/Volumes/Card/DCIM")
        #expect(h.access.resolveCalls == 3 && h.access.activeScopes == 1)
        #expect(await h.resolver.isUnavailable(root) == false)
    }

    @Test("A root the open catalog does not have is a definitive failure")
    func unknownRootIsDefinitive() async throws {
        let h = Harness(resolver: Self.fastResolver())
        _ = try await h.open()
        let root = SourceRootID()
        let error = await Self.caught { _ = try await h.resolver.url(for: root) }
        #expect(error?.code == .sourceUnavailable)
        #expect(await h.resolver.isUnavailable(root))
        #expect(h.access.resolveCalls == 0)
    }

    @Test("Concurrent first calls share one resolution: one bookmark round trip, one scope, none leaked")
    func concurrentFirstCalls() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/a")
        let gate = Gate()
        store.sourceRootHook.withLock { $0 = { _ in await gate.wait() } }
        let callers = (0..<12).map { index in
            Task { () -> String? in
                // Every third caller is cancelled while it waits (a superseded prefetch).
                if index % 3 == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                return try? await h.resolver.fileURL(rootID: root, relativePath: "IMG_\(index).CR3").path
            }
        }
        await gate.waitUntilArrived()
        try await Task.sleep(for: .milliseconds(20)) // the other callers reach the resolver and wait on the same task
        gate.release()
        var paths: [String?] = []
        for caller in callers { paths.append(await caller.value) }
        #expect(paths == (0..<12).map { "/photos/a/IMG_\($0).CR3" }, "every caller, cancelled or not, got its URL")
        #expect(gate.arrived == 1, "one catalog read")
        #expect(h.access.resolveCalls == 1 && h.access.begun == 1 && h.access.activeScopes == 1)
        await h.resolver.reset()
        #expect(h.access.activeScopes == 0, "reset ends the scope")
    }

    @Test("Registering a folder after a failure clears the failure; a resolution still in flight yields to it and ends its scope")
    func registerAfterFailureAndDuringResolution() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/Volumes/Card/DCIM")
        h.access.state.withLock { $0.failing["/Volumes/Card/DCIM"] = PhotoError(.sourceUnavailable, safeDiagnostic: "resolve bookmark failed") }
        #expect(await Self.caught { _ = try await h.resolver.url(for: root) }?.code == .sourceUnavailable)
        // The user picks the folder in the import panel.
        await h.resolver.register(rootID: root, url: URL(fileURLWithPath: "/Volumes/Card/DCIM", isDirectory: true))
        #expect(await h.resolver.isUnavailable(root) == false)
        #expect(try await h.resolver.url(for: root).path == "/Volumes/Card/DCIM")
        #expect(h.access.resolveCalls == 1, "a registered folder needs no bookmark")

        // A second root: registered while its first resolution waits on the catalog.
        let other = h.addRoot(store, path: "/photos/bookmark-path")
        let gate = Gate()
        store.sourceRootHook.withLock { $0 = { _ in await gate.wait() } }
        let resolving = Task { try await h.resolver.url(for: other) }
        await gate.waitUntilArrived()
        await h.resolver.register(rootID: other, url: URL(fileURLWithPath: "/photos/panel-path", isDirectory: true))
        gate.release()
        #expect(try await resolving.value.path == "/photos/panel-path", "the registered folder wins")
        #expect(try await h.resolver.url(for: other).path == "/photos/panel-path")
        #expect(h.access.activeScopes == 0, "the scope the resolution began was ended")
    }

    @Test("F3: a reset during a resolution sends no waiter away: the old answer is dropped and its scope ended, and the waiter is answered from the session open now")
    func resetDuringResolution() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/a")
        let gate = Gate()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        store.sourceRootHook.withLock {
            $0 = { _ in
                let first = reads.withLock { value -> Bool in
                    value += 1
                    return value == 1
                }
                if first { await gate.wait() }
            }
        }
        // The first thumbnail (or Develop open) after the catalog opened, and a second caller on the same task.
        let resolving = Task { try await h.resolver.url(for: root) }
        await gate.waitUntilArrived()
        let second = Task { try await h.resolver.fileURL(rootID: root, relativePath: "IMG_0002.CR3") }
        try await Task.sleep(for: .milliseconds(20))
        await h.resolver.reset() // `reconcileAfterOpen` runs right after a catalog opens
        gate.release()
        // Before F3 both waiters got a transient error here ("the catalog closed or changed").
        #expect(try await resolving.value.path == "/photos/a")
        #expect(try await second.value.path == "/photos/a/IMG_0002.CR3")
        #expect(reads.withLock { $0 } == 2, "the old session's read, and ONE read for the round both waiters share")
        #expect(h.access.begun == 2 && h.access.activeScopes == 1, "the scope begun for the old session was ended; one scope is open")
        #expect(await h.resolver.isUnavailable(root) == false)
        #expect(try await h.resolver.url(for: root).path == "/photos/a")
        #expect(h.access.begun == 2, "stored: no third resolution")
    }

    @Test("F3: the extra round is bounded to one: a second reset during it gives the waiter a transient error, and nothing is remembered")
    func secondResetDuringTheExtraRound() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/a")
        let first = Gate(), second = Gate()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        store.sourceRootHook.withLock {
            $0 = { _ in
                let count = reads.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 { await first.wait() }
                if count == 2 { await second.wait() }
            }
        }
        let resolving = Task { try await h.resolver.url(for: root) }
        await first.waitUntilArrived()
        await h.resolver.reset()
        first.release()
        await second.waitUntilArrived() // the waiter's one extra round is reading the catalog
        await h.resolver.reset()
        second.release()
        let error = await Self.caught { _ = try await resolving.value }
        #expect(error?.code == .resourceUnavailable && error?.retryability == .transient)
        #expect(error.map { SourceRootResolver.isTransient($0) } == true)
        #expect(reads.withLock { $0 } == 2, "no third round was started for this caller")
        #expect(h.access.begun == 2 && h.access.activeScopes == 0, "both old sessions' scopes were ended")
        #expect(await h.resolver.isUnavailable(root) == false)
        // The caller asks again itself and is answered.
        #expect(try await h.resolver.url(for: root).path == "/photos/a")
        #expect(reads.withLock { $0 } == 3 && h.access.activeScopes == 1)
    }

    @Test("F3: a reset because the catalog closed and none opened: the extra round finds no catalog and the waiter gets a transient error")
    func resetBecauseTheCatalogClosed() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/a")
        let gate = Gate()
        store.sourceRootHook.withLock { $0 = { _ in await gate.wait() } }
        let resolving = Task { try await h.resolver.url(for: root) }
        await gate.waitUntilArrived()
        try await h.sessions.closeCatalog()
        await h.resolver.reset()
        gate.release()
        let error = await Self.caught { _ = try await resolving.value }
        #expect(error?.code == .resourceUnavailable && error?.retryability == .transient)
        #expect(error?.safeDiagnostic == "no catalog is open to read the source root from")
        #expect(h.access.activeScopes == 0)
        #expect(await h.resolver.isUnavailable(root) == false)
    }

    @Test("F11: two generations overlap for one root, the old one finishing last: it stores nothing over the new answer and ends its own scope")
    func twoGenerationsOldFinishesLast() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/a")
        let gate = Gate()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        store.sourceRootHook.withLock {
            $0 = { _ in
                let first = reads.withLock { value -> Bool in
                    value += 1
                    return value == 1
                }
                if first { await gate.wait() }
            }
        }
        let old = Task { try await h.resolver.url(for: root) } // generation 0, waits in its catalog read
        await gate.waitUntilArrived()
        await h.resolver.reset()
        // Generation 1 resolves the same root to the end while generation 0 is still reading.
        #expect(try await h.resolver.url(for: root).path == "/photos/a")
        #expect(h.access.begun == 1 && h.access.activeScopes == 1)
        gate.release()
        #expect(try await old.value.path == "/photos/a", "the old waiter is answered from the entry generation 1 stored")
        #expect(reads.withLock { $0 } == 2, "no third read: the extra round found the stored answer")
        #expect(h.access.begun == 2 && h.access.activeScopes == 1, "generation 0 began a scope and ended it; generation 1's is the one open")
        #expect(h.access.resolveCalls == 2)
        await h.resolver.reset()
        #expect(h.access.activeScopes == 0, "the scope left is the one the resolver tracks")
    }

    @Test("F11: two generations overlap for one root, the old one finishing first: it does not remove the new resolution, and its waiter joins it")
    func twoGenerationsOldFinishesFirst() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/a")
        let oldGate = Gate(), newGate = Gate()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        store.sourceRootHook.withLock {
            $0 = { _ in
                let count = reads.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 { await oldGate.wait() }
                if count == 2 { await newGate.wait() }
            }
        }
        let old = Task { try await h.resolver.url(for: root) }
        await oldGate.waitUntilArrived()
        await h.resolver.reset()
        let newer = Task { try await h.resolver.url(for: root) } // generation 1's resolution, in flight
        await newGate.waitUntilArrived()
        oldGate.release() // generation 0 finishes while generation 1 is still reading
        try await Task.sleep(for: .milliseconds(30)) // its waiter goes into the extra round and joins generation 1's task
        #expect(reads.withLock { $0 } == 2, "the old waiter started no resolution of its own: generation 1's task was still registered")
        newGate.release()
        #expect(try await newer.value.path == "/photos/a")
        #expect(try await old.value.path == "/photos/a")
        #expect(reads.withLock { $0 } == 2)
        #expect(h.access.begun == 2 && h.access.activeScopes == 1)
    }

    @Test("F11: the generation break after the retry sleep: an old session's resolution reads nothing more once the catalog changed")
    func generationBreakAfterTheSleep() async throws {
        // A long retry delay, so the reset lands inside the sleep between attempt 1 and attempt 2.
        let h = Harness(resolver: { sessions, access in
            SourceRootResolver(sessions: sessions, sourceAccess: access, failureRecheckInterval: .seconds(10), transientRetryDelay: .milliseconds(300))
        })
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/a")
        let reads = OSAllocatedUnfairLock(initialState: 0)
        store.sourceRootHook.withLock {
            $0 = { _ in
                let first = reads.withLock { value -> Bool in
                    value += 1
                    return value == 1
                }
                if first { throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "read source root failed: SQLite 5") }
            }
        }
        let resolving = Task { try await h.resolver.url(for: root) }
        while reads.withLock({ $0 }) < 1 { try await Task.sleep(for: .milliseconds(1)) }
        try await Task.sleep(for: .milliseconds(20)) // the old resolution is in its retry sleep
        await h.resolver.reset()
        // The waiter's extra round reads once and succeeds. Without the break the old resolution would read
        // again after its sleep (3 reads), resolve the bookmark and begin a scope only to end it (2 scopes begun).
        #expect(try await resolving.value.path == "/photos/a")
        try await Task.sleep(for: .milliseconds(400)) // well past the old resolution's sleep
        #expect(reads.withLock { $0 } == 2, "attempt 1 of the old session and the one read of the extra round")
        #expect(h.access.resolveCalls == 1 && h.access.begun == 1 && h.access.activeScopes == 1)
    }

    /// A catalog store factory whose catalogs open in `mode`.
    final class ModeStoreFactory: CatalogStoreFactory {
        let stores = OSAllocatedUnfairLock<[ImportCatalogStore]>(initialState: [])
        let mode: CatalogAccessMode
        init(mode: CatalogAccessMode) { self.mode = mode }

        func createCatalog(in paths: CatalogPackagePaths, catalogID: CatalogID, lease: any CatalogWriterLease) async throws -> any CatalogStore {
            let store = ImportCatalogStore(summary: CatalogSummary(
                catalogID: catalogID, displayName: paths.displayName, schemaVersion: try CatalogSchemaVersion(2),
                committedSequence: .initial, mode: mode
            ))
            stores.withLock { $0.append(store) }
            return store
        }

        func openCatalog(in paths: CatalogPackagePaths, request: CatalogOpenRequest, lease: (any CatalogWriterLease)?) async throws -> any CatalogStore {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "not used")
        }
    }

    @Test("F11: a stale bookmark that was refreshed is stored again in a writable catalog, once, and never in a read-only one")
    func refreshedBookmarkIsWrittenOnlyWhenWritable() async throws {
        // Writable.
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/moved")
        h.access.state.withLock { $0.stale = ["/photos/moved"] }
        #expect(try await h.resolver.url(for: root).path == "/photos/moved")
        #expect(store.bookmarkUpdates.withLock { $0 } == [Data("/photos/moved#fresh".utf8)])
        #expect(store.state.withLock { $0.roots[root]?.bookmark } == Data("/photos/moved#fresh".utf8))
        #expect(h.access.begun == 1 && h.access.activeScopes == 1)
        // The next session resolves the stored, refreshed bookmark: not stale, no second write.
        await h.resolver.reset()
        #expect(try await h.resolver.url(for: root).path == "/photos/moved")
        #expect(store.bookmarkUpdates.withLock { $0.count } == 1)

        // A failed write does not fail the resolution (the folder was reached).
        let other = h.addRoot(store, path: "/photos/other")
        h.access.state.withLock { _ = $0.stale.insert("/photos/other") }
        store.bookmarkUpdateHook.withLock { $0 = { _ in throw PhotoError(.databaseFailure, safeDiagnostic: "update source root bookmark failed: SQLite 5") } }
        #expect(try await h.resolver.url(for: other).path == "/photos/other")
        #expect(store.bookmarkUpdates.withLock { $0.count } == 1, "the failed write stored nothing")

        // Read-only: the folder resolves, nothing is written.
        let factory = ModeStoreFactory(mode: .readOnly(.openInAnotherProcess))
        let sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: CallLog()), storeFactory: factory)
        let access = RecordingSourceAccess()
        let resolver = SourceRootResolver(sessions: sessions, sourceAccess: access)
        _ = try await sessions.createCatalog(at: URL(fileURLWithPath: "/fake/ReadOnly.trcat", isDirectory: true))
        let readOnly = try #require(factory.stores.withLock { $0.last }).memory
        let id = SourceRootID()
        readOnly.state.withLock {
            $0.roots[id] = SourceRootRecord(rootID: id, role: .addSource, bookmark: Data("/photos/moved".utf8), readOnly: true, volumeUUID: "TEST", displayName: "moved")
        }
        access.state.withLock { $0.stale = ["/photos/moved"] }
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        readOnly.bookmarkUpdateHook.withLock { $0 = { _ in attempts.withLock { $0 += 1 } } }
        #expect(try await resolver.url(for: id).path == "/photos/moved")
        #expect(attempts.withLock { $0 } == 0, "no write was attempted on a read-only catalog")
        #expect(readOnly.bookmarkUpdates.withLock { $0.isEmpty })
        #expect(readOnly.state.withLock { $0.roots[id]?.bookmark } == Data("/photos/moved".utf8))
        #expect(access.begun == 1 && access.activeScopes == 1)
    }

    @Test("F11: a reset while the refreshed bookmark is being written: the answer is not stored, the scope is ended, the waiter is answered from the new session")
    func resetDuringTheRefreshedBookmarkWrite() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/moved")
        h.access.state.withLock { $0.stale = ["/photos/moved"] }
        let gate = Gate()
        store.bookmarkUpdateHook.withLock { $0 = { _ in await gate.wait() } }
        let resolving = Task { try await h.resolver.url(for: root) }
        await gate.waitUntilArrived() // the bookmark resolved, the scope is begun, the write waits
        #expect(h.access.begun == 1 && h.access.activeScopes == 1)
        await h.resolver.reset()
        #expect(h.access.activeScopes == 1, "the resolver does not know the in-flight scope yet; the resolution ends it itself")
        gate.release()
        #expect(try await resolving.value.path == "/photos/moved")
        #expect(h.access.begun == 2 && h.access.activeScopes == 1, "the old session's scope was ended; the new session's is open")
        // The old session's write did land (the store was still there); the new session read the refreshed bytes.
        #expect(store.bookmarkUpdates.withLock { $0 } == [Data("/photos/moved#fresh".utf8)])
        #expect(h.access.resolveCalls == 2)
        await h.resolver.reset()
        #expect(h.access.activeScopes == 0)
    }

    @Test("F11: a folder registered while the refreshed bookmark is being written wins, and the resolution's scope is ended")
    func registerDuringTheRefreshedBookmarkWrite() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/photos/bookmark-path")
        h.access.state.withLock { $0.stale = ["/photos/bookmark-path"] }
        let gate = Gate()
        store.bookmarkUpdateHook.withLock { $0 = { _ in await gate.wait() } }
        let resolving = Task { try await h.resolver.url(for: root) }
        await gate.waitUntilArrived()
        await h.resolver.register(rootID: root, url: URL(fileURLWithPath: "/photos/panel-path", isDirectory: true))
        // A caller arriving now is answered from the registered folder at once, without waiting for the write.
        #expect(try await h.resolver.url(for: root).path == "/photos/panel-path")
        gate.release()
        #expect(try await resolving.value.path == "/photos/panel-path", "the registered folder wins")
        #expect(h.access.begun == 1 && h.access.activeScopes == 0, "the scope the resolution began was ended; a registered folder has none")
        #expect(try await h.resolver.url(for: root).path == "/photos/panel-path")
        #expect(h.access.resolveCalls == 1)
    }

    @Test("F11: two different catalogs: nothing of the first one answers for the second, stored, remembered or in flight")
    func twoDifferentCatalogs() async throws {
        let clock = TestClock()
        let h = Harness(resolver: Self.fastResolver(clock: clock))
        let a = try await h.open()
        let shared = h.addRoot(a, path: "/photos/catalog-a")   // the same root ID exists in both catalogs
        let onlyInA = h.addRoot(a, path: "/photos/only-a")
        let offlineInA = h.addRoot(a, path: "/Volumes/Card/DCIM")
        h.access.state.withLock { $0.failing["/Volumes/Card/DCIM"] = PhotoError(.sourceUnavailable, safeDiagnostic: "resolve bookmark failed") }
        #expect(try await h.resolver.url(for: shared).path == "/photos/catalog-a")
        #expect(try await h.resolver.url(for: onlyInA).path == "/photos/only-a")
        #expect(await Self.caught { _ = try await h.resolver.url(for: offlineInA) }?.code == .sourceUnavailable)
        #expect(await h.resolver.isUnavailable(offlineInA))
        #expect(h.access.activeScopes == 2)
        // A resolution of catalog A that is still reading when catalog B opens.
        let slow = h.addRoot(a, path: "/photos/slow-a")
        let gate = Gate()
        a.sourceRootHook.withLock { $0 = { id in if id == slow { await gate.wait() } } }
        let inFlight = Task { try await h.resolver.url(for: slow) }
        await gate.waitUntilArrived()

        // The user opens another catalog.
        _ = try await h.sessions.createCatalog(at: URL(fileURLWithPath: "/fake/Second.trcat", isDirectory: true))
        await h.resolver.reset()
        let b = try #require(h.factory.stores.withLock { $0.last }).memory
        #expect(b !== a)
        #expect(h.access.activeScopes == 0, "catalog A's scopes were ended")
        b.state.withLock {
            $0.roots[shared] = SourceRootRecord(rootID: shared, role: .addSource, bookmark: Data("/photos/catalog-b".utf8), readOnly: true, volumeUUID: "TEST", displayName: "b")
            $0.roots[offlineInA] = SourceRootRecord(rootID: offlineInA, role: .addSource, bookmark: Data("/photos/online-in-b".utf8), readOnly: true, volumeUUID: "TEST", displayName: "b2")
        }
        #expect(try await h.resolver.url(for: shared).path == "/photos/catalog-b", "catalog B's bookmark, not catalog A's stored answer")
        #expect(await h.resolver.isUnavailable(offlineInA) == false, "catalog A's remembered failure is gone")
        #expect(try await h.resolver.url(for: offlineInA).path == "/photos/online-in-b")
        let missing = await Self.caught { _ = try await h.resolver.url(for: onlyInA) }
        #expect(missing?.code == .sourceUnavailable && missing?.safeDiagnostic == "source root is not in the open catalog")
        #expect(missing.map { SourceRootResolver.isTransient($0) } == false)

        // Catalog A's read finishes now: its answer ("/photos/slow-a") reaches nobody; the waiter is answered by catalog B.
        gate.release()
        let late = await Self.caught { _ = try await inFlight.value }
        #expect(late?.code == .sourceUnavailable && late?.safeDiagnostic == "source root is not in the open catalog")
        #expect(h.access.activeScopes == 2, "catalog B's two roots; the scope catalog A's late resolution began was ended")
        b.state.withLock {
            $0.roots[slow] = SourceRootRecord(rootID: slow, role: .addSource, bookmark: Data("/photos/slow-b".utf8), readOnly: true, volumeUUID: "TEST", displayName: "b3")
        }
        clock.advance(.seconds(11))
        #expect(try await h.resolver.url(for: slow).path == "/photos/slow-b")
    }

    @Test("F4: a transient bookmark error is not an answer about the folder: tried again at once, never remembered, and classified once for resolver and caller")
    func transientBookmarkErrorIsRetriedAndNotRemembered() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/Volumes/NAS/Photos")
        // What `POSIXErrorMapping` makes of EBUSY: `resourceUnavailable`, transient by default.
        let busy = PhotoError(.resourceUnavailable, safeDiagnostic: "resolve bookmark failed: EBUSY (16)")
        #expect(busy.retryability == .transient)

        // Busy once: the same call tries again and succeeds.
        h.access.state.withLock { $0.failNext = [busy] }
        #expect(try await h.resolver.url(for: root).path == "/Volumes/NAS/Photos")
        #expect(h.access.resolveCalls == 2 && h.access.begun == 1)
        await h.resolver.reset()

        // Busy through every attempt: thrown as it is, classified transient, not remembered.
        h.access.state.withLock { $0.failNext = Array(repeating: busy, count: SourceRootResolver.transientAttempts) }
        let error = await Self.caught { _ = try await h.resolver.fileURL(rootID: root, relativePath: "2026/IMG_0001.CR3") }
        #expect(error?.code == .resourceUnavailable && error?.safeDiagnostic == "resolve bookmark failed: EBUSY (16)")
        #expect(error.map { SourceRootResolver.isTransient($0) } == true, "the caller (the thumbnail loader) asks again; it does not show 'offline'")
        #expect(await h.resolver.isUnavailable(root) == false, "before F4 this was remembered as offline for 10 s")
        #expect(h.access.resolveCalls == 2 + SourceRootResolver.transientAttempts)
        // The very next call resolves (nothing was remembered, no interval to wait for).
        #expect(try await h.resolver.url(for: root).path == "/Volumes/NAS/Photos")
        #expect(h.access.activeScopes == 1)
    }

    @Test("F4: the classification: answers about the folder and refused requests are not transient")
    func classification() async throws {
        let h = Harness(resolver: Self.fastResolver())
        let store = try await h.open()
        let root = h.addRoot(store, path: "/Volumes/Card/DCIM")
        h.access.state.withLock { $0.failing["/Volumes/Card/DCIM"] = PhotoError(.permissionDenied, safeDiagnostic: "resolve bookmark failed: EACCES (13)") }
        let denied = await Self.caught { _ = try await h.resolver.url(for: root) }
        #expect(denied?.code == .permissionDenied && denied.map { SourceRootResolver.isTransient($0) } == false)
        #expect(await h.resolver.isUnavailable(root), "an answer about the folder is remembered")
        #expect(h.access.resolveCalls == 1, "and not retried at once")
        let unsafe = await Self.caught { _ = try await h.resolver.fileURL(rootID: root, relativePath: "../outside.CR3") }
        #expect(unsafe?.code == .invalidInput && unsafe.map { SourceRootResolver.isTransient($0) } == false)
        // An error that is not a PhotoError is an answer about the folder (as before).
        struct Odd: Error {}
        #expect(SourceRootResolver.isTransient(Odd()) == false)
        #expect(SourceRootResolver.isTransient(CancellationError()) == false)
        #expect(SourceRootResolver.isTransient(PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "no catalog is open")))
        #expect(SourceRootResolver.isTransient(PhotoError(.sourceUnavailable, safeDiagnostic: "source root is not in the open catalog")) == false)
    }
}
