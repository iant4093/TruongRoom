import Foundation
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// ImportCoordinator orchestration with in-memory fakes (S03 brief I5, I7, I8, I10 and
/// Copy adoption). The real SQLite store and file system are covered by PhotoCatalogTests /
/// PhotoFilesTests and by the S03 real-use scenarios.
@Suite("S03 import coordinator (fakes)", .serialized)
struct S03ImportCoordinatorTests {
    struct Harness {
        let files = MemoryFileSystem()
        let sessions: CatalogSessionController
        let factory = ImportStoreFactory()
        let coordinator: ImportCoordinator
        let resolver: SourceRootResolver

        init(captureTimes: [String: Int64] = [:]) {
            let log = CallLog()
            sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: log), storeFactory: factory)
            resolver = SourceRootResolver(sessions: sessions, sourceAccess: FakeSourceAccess())
            coordinator = ImportCoordinator(
                sessions: sessions, resolver: resolver,
                services: ImportCoordinator.Services(
                    fileAccess: files, metadataReader: FakeMetadataReader(captureTimes: captureTimes),
                    digester: FakeDigester(), sourceAccess: FakeSourceAccess()
                )
            )
        }

        func open() async throws -> MemoryImportStore {
            _ = try await sessions.createCatalog(at: URL(fileURLWithPath: "/fake/S03.trcat", isDirectory: true))
            return try #require(factory.stores.withLock { $0.last }).memory
        }

        /// Writes `count` distinct RAW files (and any extras) under `folder`.
        func card(_ folder: String, count: Int, prefix: String = "IMG_", seed: Int = 0, extras: [String] = []) {
            for index in 0..<count {
                files.put("\(folder)/\(prefix)\(String(format: "%04d", index)).CR3", Data("raw-\(seed)-\(index)-".utf8) + Data(repeating: UInt8(index % 251), count: 64))
            }
            for extra in extras { files.put("\(folder)/\(extra)", Data("extra \(extra)".utf8)) }
        }

        func waitIdle(timeout: TimeInterval = 20) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while await coordinator.activeJobID != nil {
                guard Date() < deadline else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "import did not finish") }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func run(_ request: ImportRequest) async throws -> JobID {
            let job = try await coordinator.start(request)
            try await waitIdle()
            return job
        }
    }

    private func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    @Test("Add: RAW files imported; rendered, sidecar and other files reported unsupported; counts reconcile")
    func addImport() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/card/DCIM", count: 40, extras: ["IMG_0001.JPG", "IMG_0001.xmp", "clip.MOV", "bad_file.CR3"])
        let preflight = try await h.coordinator.preflight(source: url("/card"), destination: nil, token: CancellationToken())
        #expect(preflight.rawCount == 41 && preflight.fileCount == 44)
        let job = try await h.run(ImportRequest(mode: .add, source: url("/card"), destination: nil))
        let summary = try #require(try await store.importJobSummary(job: job))
        #expect(summary.state == .completed)
        #expect(summary.counts[.imported] == 40)
        #expect(summary.counts[.unsupported] == 4, "the RAW's JPG companion, XMP, MOV and an unreadable RAW")
        #expect(summary.counts.reconciles && summary.counts.pending == 0)
        #expect(store.assetCount == 40)
        let rows = try await h.coordinator.reportRows(job: job)
        // S19d-1: IMG_0001.JPG sits beside IMG_0001.CR3, so it is that RAW's companion: reported, never a second asset.
        #expect(Set(rows.compactMap(\.outcomeDetail)) == ["rawCompanion:JPEG:IMG_0001.CR3", "sidecar", "notAPhoto", "unreadable"])
        #expect(store.commandKinds.first == "import.start")
        #expect(h.files.state.withLock { $0.sourceWrites } == 0)
    }

    @Test("I10: a 1,000-item job never holds more than 32 item descriptors in memory")
    func boundedDescriptors() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/big", count: 1000)
        let job = try await h.run(ImportRequest(mode: .add, source: url("/big"), destination: nil))
        #expect(try await store.importJobSummary(job: job)?.counts[.imported] == 1000)
        let highWater = await h.coordinator.descriptorHighWaterMark
        #expect(highWater <= 32 && highWater > 0, "high-water mark \(highWater)")
        #expect(store.commits >= 1000 / 32, "chunked commits: \(store.commits)")
    }

    @Test("I7: same folder again → alreadyImported; identical bytes elsewhere → duplicate; the option imports them separately")
    func duplicatePolicy() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/a", count: 10)
        let first = try await h.run(ImportRequest(mode: .add, source: url("/a"), destination: nil))
        #expect(try await store.importJobSummary(job: first)?.counts[.imported] == 10)

        let again = try await h.run(ImportRequest(mode: .add, source: url("/a"), destination: nil))
        let againSummary = try #require(try await store.importJobSummary(job: again))
        #expect(againSummary.counts[.alreadyImported] == 10 && againSummary.counts[.imported] == 0)

        h.card("/clones", count: 10) // byte-identical to /a
        let clones = try await h.run(ImportRequest(mode: .add, source: url("/clones"), destination: nil))
        let cloneSummary = try #require(try await store.importJobSummary(job: clones))
        #expect(cloneSummary.counts[.duplicate] == 10 && cloneSummary.counts[.imported] == 0)
        #expect(store.assetCount == 10)
        #expect(try await store.items(clones).allSatisfy { $0.matched != nil })

        let separate = try await h.run(ImportRequest(mode: .add, source: url("/clones"), destination: nil, duplicatePolicy: .importIdenticalAsSeparate))
        let separateSummary = try #require(try await store.importJobSummary(job: separate))
        #expect(separateSummary.counts[.imported] == 10)
        #expect(store.assetCount == 20)
        #expect(Set(store.assets.map(\.sourceHash)).count == 10, "20 assets, 10 distinct contents")

        h.card("/twice", count: 3, seed: 9)
        h.card("/twice/copy", count: 3, seed: 9) // identical bytes inside one import
        let within = try await h.run(ImportRequest(mode: .add, source: url("/twice"), destination: nil))
        let withinSummary = try #require(try await store.importJobSummary(job: within))
        #expect(withinSummary.counts[.imported] == 3 && withinSummary.counts[.duplicate] == 3)
    }

    @Test("Copy: YYYY/YYYY-MM-DD/<name>; existing names and identical basenames get (2); sources unchanged; clones disclosed")
    func copyLayoutAndCollisions() async throws {
        let time = try #require(FloatingCaptureTime.parse(dateTimeOriginal: "2026:06:21 14:37:03"))
        let h = Harness(captureTimes: ["IMG_0000.CR3": time, "IMG_0001.CR3": time])
        let store = try await h.open()
        h.card("/card/A", count: 2)
        h.card("/card/B", count: 1, seed: 5) // another IMG_0000.CR3 with other bytes
        h.files.put("/dest/2026/2026-06-21/IMG_0001.CR3", Data("someone else's file".utf8))
        let sourcesBefore = h.files.allPaths.filter { $0.hasPrefix("/card") }.map { h.files.data($0) }
        let job = try await h.run(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        let summary = try #require(try await store.importJobSummary(job: job))
        #expect(summary.counts[.imported] == 3, "\(summary.counts)")
        let destination = h.files.allPaths.filter { $0.hasPrefix("/dest") }
        #expect(destination.contains("/dest/2026/2026-06-21/IMG_0000.CR3"))
        #expect(destination.contains("/dest/2026/2026-06-21/IMG_0000 (2).CR3"), "identical basename from another folder")
        #expect(destination.contains("/dest/2026/2026-06-21/IMG_0001 (2).CR3"), "an existing file is never replaced")
        #expect(h.files.data("/dest/2026/2026-06-21/IMG_0001.CR3") == Data("someone else's file".utf8))
        #expect(h.files.allPaths.filter { $0.hasPrefix("/card") }.map { h.files.data($0) } == sourcesBefore)
        #expect(summary.clonedCount == 3, "same fake volume: clones, disclosed")
        #expect(store.assets.allSatisfy { $0.relativePath.hasPrefix("2026/2026-06-21/") })
    }

    @Test("I5: cancel mid-item stops the worker; finished items commit; the rest are cancelled; restart → alreadyImported, no duplicates")
    func cancelAndRestart() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/card", count: 12)
        // Block the 6th file so the job is "mid-item" when cancelled.
        h.files.state.withLock { $0.blockReadsOf = ["/card/IMG_0005.CR3"] }
        let job = try await h.coordinator.start(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        // Items 0–4 are transferred (their results may still be uncommitted in the chunk).
        let deadline = Date().addingTimeInterval(10)
        while h.files.state.withLock({ $0.partialsCreated.count }) < 5, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let cancelled = try await h.coordinator.cancel(job: job)
        #expect(cancelled.state == .cancelled)
        #expect(cancelled.counts[.imported] == 5)
        #expect(cancelled.counts[.cancelled] == 7)
        #expect(cancelled.counts.reconciles)
        #expect(await h.coordinator.activeJobID == nil)
        let createdPartials = h.files.state.withLock { $0.partialsCreated }
        #expect(createdPartials.count == 5, "no transfer started for the blocked item")

        h.files.state.withLock { $0.blockReadsOf = [] }
        let restart = try await h.run(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        let restartSummary = try #require(try await store.importJobSummary(job: restart))
        #expect(restartSummary.counts[.alreadyImported] == 5)
        #expect(restartSummary.counts[.imported] == 7)
        #expect(restartSummary.counts[.duplicate] == 0)
        #expect(store.assetCount == 12)
        #expect(!h.files.allPaths.contains { $0.contains(" (2)") }, "no second copies")
    }

    @Test("I6: a crash after copy+rename but before commit → Resume adopts the verified file (no (2), no duplicate asset)")
    func resumeAdoptsReservedFile() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/card", count: 4)
        let job = try await h.run(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        #expect(try await store.importJobSummary(job: job)?.counts[.imported] == 4)

        // A second card whose first item was copied and renamed when the app died: its
        // reservation and final file exist, but no registration committed.
        h.card("/card2", count: 3, prefix: "DSC_", seed: 7)
        h.files.state.withLock { $0.blockReadsOf = ["/card2/DSC_0000.CR3"] }
        let crashed = try await h.coordinator.start(ImportRequest(mode: .copy, source: url("/card2"), destination: url("/dest")))
        let deadline = Date().addingTimeInterval(10)
        while try await store.items(crashed).count < 3 || h.files.state.withLock({ $0.readsStarted }) == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await h.coordinator.stopForClose() // stands in for the crash: the job is left interrupted
        #expect(try await store.importJobSummary(job: crashed)?.state == .interrupted)
        let items = store.items(crashed)
        let root = try #require(try await store.importJobIntent(job: crashed)?.destinationRootID)
        let planned = CopyLayout.byCaptureDate.relativePath(fileName: "DSC_0000.CR3", captureTime: 1_782_052_623_000)
        store.state.withLock { s in
            s.jobs[crashed]!.items[0].destinationRoot = root
            s.jobs[crashed]!.items[0].destinationPath = planned
        }
        h.files.put("/dest/\(planned)", h.files.data("/card2/DSC_0000.CR3")!)
        #expect(items.allSatisfy { $0.state == .pending })

        h.files.state.withLock { $0.blockReadsOf = [] }
        try await h.coordinator.resume(job: crashed)
        try await h.waitIdle()
        let summary = try #require(try await store.importJobSummary(job: crashed))
        #expect(summary.state == .completed && summary.counts[.imported] == 3)
        #expect(store.items(crashed).first?.detail == "adopted")
        #expect(!h.files.allPaths.contains { $0.contains(" (2)") })
        #expect(store.assetCount == 7)
    }

    @Test("Transfer errors are per item; Retry Failed re-runs only them with the same command IDs")
    func transferErrorAndRetry() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/card", count: 5)
        h.files.state.withLock { $0.diskFullFor = ["/card/IMG_0002.CR3"] }
        let job = try await h.run(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        let summary = try #require(try await store.importJobSummary(job: job))
        #expect(summary.counts[.imported] == 4 && summary.counts[.transferError] == 1)
        let failed = try #require(store.items(job).first { $0.state == .transferError })
        #expect(failed.code == "diskFull")
        h.files.state.withLock { $0.diskFullFor = [] }
        try await h.coordinator.retryFailed(job: job)
        try await h.waitIdle()
        let retried = try #require(try await store.importJobSummary(job: job))
        #expect(retried.counts[.imported] == 5 && retried.state == .completed)
        #expect(store.items(job).first { $0.ordinal == failed.ordinal }?.commandID == failed.commandID)
        #expect(store.items(job).first { $0.ordinal == failed.ordinal }?.attempt == 1)
    }

    @Test("MUST-FIX 1: a verified copy left by a discarded import is adopted by the next import to the same folder")
    func discardedImportLeavesNoUncataloguedCopy() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/card", count: 4)
        // First import: discovery done, then it stops before any item finishes (the crash).
        h.files.state.withLock { $0.blockReadsOf = ["/card/IMG_0000.CR3"] }
        let first = try await h.coordinator.start(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        let deadline = Date().addingTimeInterval(10)
        while store.items(first).count < 4, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        await h.coordinator.stopForClose()
        // The crash window: IMG_0000 was copied, verified and renamed to its reserved name,
        // but its registration never committed.
        let root = try #require(try await store.importJobIntent(job: first)?.destinationRootID)
        let planned = CopyLayout.byCaptureDate.relativePath(fileName: "IMG_0000.CR3", captureTime: 1_782_052_623_000)
        store.state.withLock { s in
            s.jobs[first]!.items[0].destinationRoot = root
            s.jobs[first]!.items[0].destinationPath = planned
        }
        h.files.put("/dest/\(planned)", h.files.data("/card/IMG_0000.CR3")!)
        h.files.state.withLock { $0.blockReadsOf = [] }
        // The user discards the interrupted import and imports the card again.
        let discarded = try await h.coordinator.discard(job: first)
        #expect(discarded.state == .cancelled)
        let second = try await h.run(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        let summary = try #require(try await store.importJobSummary(job: second))
        #expect(summary.counts[.imported] == 4)
        #expect(try await store.importJobIntent(job: second)?.destinationRootID == root, "the destination root is reused")
        #expect(try await store.sourceRoots(role: .copyDestination).count == 1)
        #expect(store.items(second).first { $0.relativePath == "IMG_0000.CR3" }?.detail == "adopted")
        let destinationFiles = h.files.allPaths.filter { $0.hasPrefix("/dest/") }
        #expect(!destinationFiles.contains { $0.contains(" (2)") }, "no second copy: \(destinationFiles)")
        let catalogued = Set(store.assets.map { "/dest/\($0.relativePath)" })
        #expect(Set(destinationFiles) == catalogued, "every destination file is catalogued")
    }

    @Test("RU-3 finding: an item cancelled mid-transfer keeps no claim on its name; the restart copies it there, no (2)")
    func cancelledMidTransferReleasesName() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/card", count: 4)
        h.files.state.withLock { $0.blockTransfersOf = ["/card/IMG_0000.CR3"] }
        let first = try await h.coordinator.start(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        let deadline = Date().addingTimeInterval(10)
        while h.files.state.withLock({ $0.transfersBlocked }) == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let cancelled = try await h.coordinator.cancel(job: first)
        #expect(cancelled.counts[.cancelled] >= 1)
        h.files.state.withLock { $0.blockTransfersOf = [] }
        let second = try await h.run(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        let summary = try #require(try await store.importJobSummary(job: second))
        #expect(summary.counts[.imported] + summary.counts[.alreadyImported] == 4)
        let planned = CopyLayout.byCaptureDate.relativePath(fileName: "IMG_0000.CR3", captureTime: 1_782_052_623_000)
        let destinationFiles = h.files.allPaths.filter { $0.hasPrefix("/dest/") }
        #expect(!destinationFiles.contains { $0.contains(" (2)") }, "no second name: \(destinationFiles)")
        #expect(destinationFiles.contains("/dest/\(planned)"), "the cancelled item's planned name is used")
        #expect(Set(destinationFiles) == Set(store.assets.map { "/dest/\($0.relativePath)" }), "every destination file is catalogued")
    }

    @Test("RU-4b finding: a discarded import's reservation with no file behind it is released to the next import, no (2)")
    func discardedReservationWithoutFileIsReused() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/card", count: 4)
        h.files.state.withLock { $0.blockTransfersOf = ["/card/IMG_0001.CR3"] }
        let first = try await h.coordinator.start(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        let deadline = Date().addingTimeInterval(10)
        while h.files.state.withLock({ $0.transfersBlocked }) == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        await h.coordinator.stopForClose() // the crash: IMG_0001 reserved, its transfer never finished
        #expect(try await store.importJobSummary(job: first)?.state == .interrupted)
        h.files.state.withLock { $0.blockTransfersOf = [] }
        let heldItem = try #require(store.items(first).first { $0.relativePath == "IMG_0001.CR3" })
        let heldPath = try #require(heldItem.destinationPath)
        let leftover = URL(fileURLWithPath: "/dest").appending(path: heldPath).deletingLastPathComponent()
            .appending(path: ImportPaths.partialName(commandID: heldItem.commandID)).path
        _ = try await h.coordinator.discard(job: first)
        #expect(h.files.state.withLock { $0.partialsRemoved }.contains(leftover), "Discard removes the crashed transfer's own partial")
        let second = try await h.run(ImportRequest(mode: .copy, source: url("/card"), destination: url("/dest")))
        let summary = try #require(try await store.importJobSummary(job: second))
        #expect(summary.counts[.imported] + summary.counts[.alreadyImported] == 4)
        let destinationFiles = h.files.allPaths.filter { $0.hasPrefix("/dest/") }
        #expect(!destinationFiles.contains { $0.contains(" (2)") }, "no second name: \(destinationFiles)")
        #expect(Set(destinationFiles) == Set(store.assets.map { "/dest/\($0.relativePath)" }), "every destination file is catalogued")
    }

    @Test("MUST-FIX 2: overlapping source and destination are refused in both directions and when equal")
    func overlapRefusedBothWays() async throws {
        let h = Harness()
        _ = try await h.open()
        h.card("/photos/card", count: 2)
        for (source, destination) in [("/photos/card", "/photos/card/out"), ("/photos/card", "/photos"), ("/photos/card", "/photos/card/")] {
            let error = await caughtPhotoErrorAsync {
                _ = try await h.coordinator.start(ImportRequest(mode: .copy, source: url(source), destination: url(destination)))
            }
            #expect(error?.code == .invalidInput, "\(source) → \(destination)")
        }
        #expect(h.files.allPaths.allSatisfy { $0.hasPrefix("/photos/card/IMG_") }, "nothing was written")
    }

    @Test("N3/N4: a deterministic per-item error is that item's `failed` outcome; the job completes and Resume cannot loop")
    func deterministicFailureIsPerItem() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/card", count: 3, extras: ["IMG_nan.CR3"])
        let job = try await h.run(ImportRequest(mode: .add, source: url("/card"), destination: nil))
        let summary = try #require(try await store.importJobSummary(job: job))
        #expect(summary.state == .completed, "not interrupted")
        #expect(summary.counts[.imported] == 3 && summary.counts[.failed] == 1)
        #expect(store.items(job).first { $0.relativePath == "IMG_nan.CR3" }?.code == "invalidInput")
    }

    @Test("A file that vanished after discovery is unavailable; a Copy destination inside the source is refused")
    func unavailableAndRefusals() async throws {
        let h = Harness()
        let store = try await h.open()
        h.card("/card", count: 3)
        h.files.state.withLock { $0.blockReadsOf = ["/card/IMG_0000.CR3"] }
        let job = try await h.coordinator.start(ImportRequest(mode: .add, source: url("/card"), destination: nil))
        let deadline = Date().addingTimeInterval(10)
        while try await store.items(job).count < 3, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        h.files.remove("/card/IMG_0001.CR3")
        h.files.state.withLock { $0.blockReadsOf = [] }
        try await h.waitIdle()
        let summary = try #require(try await store.importJobSummary(job: job))
        #expect(summary.counts[.imported] == 2 && summary.counts[.unavailable] == 1)

        let nested = await caughtPhotoErrorAsync {
            _ = try await h.coordinator.start(ImportRequest(mode: .copy, source: url("/card"), destination: url("/card/out")))
        }
        #expect(nested?.code == .invalidInput)
        let missingDestination = await caughtPhotoErrorAsync {
            _ = try await h.coordinator.start(ImportRequest(mode: .copy, source: url("/card"), destination: nil))
        }
        #expect(missingDestination?.code == .invalidInput)
    }
}
