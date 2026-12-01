import Foundation
import os
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// ExportCoordinator orchestration with in-memory fakes (S06 brief 6.2): T8 the unsupported gate
/// (the baseline is never rendered instead), T12 the safe points and hooks F–I (cancel at SP1–SP7,
/// interim admission, ≤ 1 item awaiting finalize, one heavy lease), T6's file-side reconciliation
/// table, disk full, collisions at the rename, Stop and Quit, and the row classifier.
@Suite("S06 export coordinator (fakes)", .serialized)
struct S06CoordinatorTests {
    struct Photo {
        let index: Int
        let variant: VariantID
        let revision: RevisionID
        let recipeHash: SHA256Digest
        let sourceHash: SHA256Digest
    }

    final class Harness: @unchecked Sendable {
        let gates: Gates
        let files: MemoryFileSystem
        let destination: MemoryDestination
        let memory: MemoryExportStore
        let renderer: FakeExportRenderer
        let sessions: CatalogSessionController
        let resolver: SourceRootResolver
        let coordinator: ExportCoordinator
        let sourceRoot: SourceRootID
        let rootID: OutputRootID
        let events = EventLog()
        /// S21a: what every fake encode was handed.
        let encoderLog = EncoderLog()

        /// A fresh harness, or (with `sharing`) a relaunch over the same catalog, files and destination.
        /// S21a: `formats` are the encoders this "build" has; `metadataReader` can be a recording one.
        init(sharing previous: Harness? = nil, formats: [ExportFormat] = [.jpeg, .tiff],
             metadataReader: any OutputMetadataReader = FakeOutputMetadataReader(), watermarkAssets: (any ExportAssetStore)? = nil,
             iptcNote: String? = nil, admission: (@Sendable (ExportItemDescriptor) -> ExportAdmission)? = nil,
             scheduler: WorkScheduler? = nil) {
            gates = previous?.gates ?? Gates()
            renderer = FakeExportRenderer(gates: gates)
            files = previous?.files ?? MemoryFileSystem()
            sourceRoot = previous?.sourceRoot ?? SourceRootID()
            rootID = previous?.rootID ?? OutputRootID()
            destination = previous?.destination ?? MemoryDestination(gates: gates)
            memory = previous?.memory ?? MemoryExportStore(gates: gates)
            sessions = CatalogSessionController(packageAccess: FakePackageAccess(log: CallLog()), storeFactory: ExportStoreFactory(memory: memory))
            resolver = SourceRootResolver(sessions: sessions, sourceAccess: FakeSourceAccess())
            coordinator = ExportCoordinator(
                sessions: sessions, resolver: resolver,
                services: ExportCoordinator.Services(
                    renderer: renderer, encoders: FakeEncoderRegistry(available: formats, log: encoderLog, iptcNote: iptcNote), inspector: FakeInspector(destination: destination, gates: gates),
                    metadataReader: metadataReader, files: destination, fileAccess: files, sourceAccess: FakeSourceAccess(),
                    digester: FakeDigester(), barriers: nil, software: "TruongRoom test", osBuild: "TEST", admission: admission,
                    scheduler: scheduler, watermarkAssets: watermarkAssets
                )
            )
        }

        func open() async throws {
            _ = try await sessions.createCatalog(at: URL(fileURLWithPath: "/fake/S06.trcat", isDirectory: true))
            await resolver.register(rootID: sourceRoot, url: URL(fileURLWithPath: "/src", isDirectory: true))
            let stream = await coordinator.events()
            let log = events
            Task { for await event in stream { log.append(event) } }
        }

        /// One imported photo with a Saved head at `hundredths` EV.
        func photo(_ index: Int, hundredths: Int = 0, availability: LocationAvailability = .available, recipeFailure: PhotoError? = nil,
                   artifacts: [AcceptedArtifactReference] = [], pinned: String? = nil, width: Int = 64, height: Int = 48,
                   metadata: PhotoMetadata = .unmarked, crop: CropValues = .identity) throws -> Photo {
            let data = Data("raw-\(index)-".utf8) + Data(repeating: UInt8(index), count: 32)
            files.put("/src/IMG_\(index).CR3", data)
            let asset = AssetID()
            let variant = VariantID()
            let revision = RevisionID()
            var recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: try ExposureValue(hundredths: hundredths),
                acceptedArtifacts: artifacts
            )
            if let pinned { recipe = recipe.pinning(providerID: "apple.cirawfilter", decoderVersion: pinned) }
            // INT-1: a crop (S16) on the head recipe, for the output-frame tests.
            if crop != .identity { recipe = recipe.with(crop: crop) }
            let bytes = try recipe.encoded()
            let recipeHash = FakeDigester.digest(bytes)
            let sourceHash = FakeDigester.digest(data)
            let decoded: DevelopRecipe? = recipeFailure == nil ? recipe : nil
            let record = DevelopSourceRecord(
                variantID: variant, assetID: asset, sourceHash: sourceHash, rootID: sourceRoot, relativePath: "IMG_\(index).CR3", orientation: 1,
                declaredWidth: width, declaredHeight: height, verifiedSize: Int64(data.count), verifiedModificationNanoseconds: 1,
                availability: availability, headRevisionID: revision, headRecipe: bytes, headRecipeHash: recipeHash, make: "Canon",
                model: "Canon EOS R7", recipe: decoded, recipeFailure: recipeFailure, metadata: metadata
            )
            memory.state.withLock { state in
                state.records[variant] = record
                state.frozen[revision] = FrozenRecipe(revisionID: revision, variantID: variant, assetID: asset, recipeHash: recipeHash,
                                                      recipe: decoded, failure: recipeFailure)
            }
            return Photo(index: index, variant: variant, revision: revision, recipeHash: recipeHash, sourceHash: sourceHash)
        }

        var destinationValue: ExportDestination {
            ExportDestination(rootID: rootID, bookmark: Data("/dest".utf8), displayName: "dest")
        }

        @discardableResult
        func queue(_ photos: [Photo], format: ExportFormat = .jpeg, settings: ExportSettings? = nil) async throws -> ExportJobSummary {
            let request = ExportQueueRequest(
                settings: settings ?? ExportSettings(format: format), destination: destinationValue,
                targets: photos.map {
                    ExportQueueRequest.Target(variantID: $0.variant, revisionID: $0.revision, recipeHash: $0.recipeHash, sourceHash: $0.sourceHash,
                                              artifactHashes: [], stem: "IMG_\($0.index)", skipped: false)
                },
                recipeChoice: .currentSaved
            )
            return try await coordinator.enqueue(request, newRoot: NewOutputRoot(rootID: rootID, bookmark: Data("/dest".utf8), volumeUUID: "FAKE",
                                                                                  displayName: "dest"))
        }

        /// Waits until the job is no longer queued/running and the runner is idle.
        /// `timeout` is the EXPECTED bound and report-only (ADR-106: timing is report-only; the suite runs
        /// beside other builds on a shared Mac, ADR-081): a settle that takes longer prints one REPORT line
        /// with the measured duration. The wait FAILS only at `hangLimit`, so a job that never settles is
        /// still a failure, with its state.
        func settle(_ job: JobID, timeout: TimeInterval = 20, hangLimit: TimeInterval = 300) async throws {
            let start = Date()
            let limit = max(hangLimit, timeout)
            while true {
                let state = memory.job(job)?.state
                let running = await coordinator.isRunning
                let elapsed = Date().timeIntervalSince(start)
                if let state, state != .queued, state != .running, !running {
                    if elapsed > timeout {
                        print("REPORT settle: the export settled after \(String(format: "%.1f", elapsed)) s, over the expected \(Int(timeout)) s (report-only, ADR-106)")
                    }
                    return
                }
                guard elapsed < limit else {
                    throw PhotoError(.resourceUnavailable, safeDiagnostic: "export did not settle within \(Int(limit)) s: \(String(describing: state))")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func waitFor(timeout: TimeInterval = 10, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while !predicate() {
                guard Date() < deadline else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "condition not reached") }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        var finals: [String] { destination.names(in: "/dest").filter { !OutputNaming.isOwnPartialName($0) } }
    }

    final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [ExportEvent] = []
        func append(_ event: ExportEvent) { lock.withLock { events.append(event) } }
        var all: [ExportEvent] { lock.withLock { events } }
        var completed: [ExportItemRecord] {
            all.compactMap { if case .itemCompleted(let record) = $0 { return record } else { return nil } }
        }
        var stages: [ExportStage] { all.compactMap { if case .stage(_, _, let stage) = $0 { return stage } else { return nil } } }
    }

    // MARK: Happy path, one heavy lease, overlap with lane F

    @Test("Export N: every item renders, encodes, verifies, flushes and is renamed; one heavy lease; done only after the commit")
    func exportN() async throws {
        let h = Harness()
        try await h.open()
        let photos = try (0..<3).map { try h.photo($0, hundredths: $0 * 10) }
        let job = try await h.queue(photos).jobID
        try await h.settle(job)
        let items = h.memory.items(job)
        #expect(h.memory.job(job)?.state == .completed)
        #expect(items.map(\.state) == [.succeeded, .succeeded, .succeeded])
        #expect(h.finals == ["IMG_0.jpg", "IMG_1.jpg", "IMG_2.jpg"])
        #expect(h.destination.temporaries.isEmpty, "no partial file remains")
        for item in items {
            let data = try #require(h.destination.data("/dest/\(item.outputName)"))
            #expect(item.outputHash == FakeDigester.digest(data) && item.outputBytes == Int64(data.count) && item.outputWidth == 64)
        }
        try await h.waitFor { h.events.completed.count == 3 }
        #expect(Set(h.events.completed.map(\.itemID)) == [0, 1, 2] && h.events.completed.allSatisfy { $0.state == .succeeded })
        #expect(h.renderer.state.withLock { $0.maximumConcurrentLeases } == 1, "one heavy lease at a time (hook F)")
        #expect(await h.coordinator.finalizeHighWaterMark <= 2, "at most one item awaits finalize (hook I)")
        #expect(h.destination.state.withLock { $0.syncs } == 3, "a folder flush per rename")
    }

    @Test("Hook I: lane F's finalize overlaps the next item's heavy work; a third item waits at SP0 while one already awaits finalize")
    func finalizeOverlap() async throws {
        let h = Harness()
        try await h.open()
        let photos = try (0..<3).map { try h.photo($0) }
        h.gates.arm("flush")
        let job = try await h.queue(photos).jobID
        #expect(h.gates.waitUntilReached("flush"), "item 0 is in lane F")
        try await h.waitFor { h.renderer.renders == 2 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(h.renderer.renders == 2, "item 2 waits at SP0 while item 1 awaits finalize")
        h.gates.release("flush")
        try await h.settle(job)
        #expect(h.memory.items(job).allSatisfy { $0.state == .succeeded })
        #expect(await h.coordinator.finalizeHighWaterMark == 2)
        #expect(h.renderer.state.withLock { $0.maximumConcurrentLeases } == 1)
    }

    // MARK: T12 safe points (F, H)

    @Test("T12: a cancel reaching SP1…SP7 leaves no temporary and no succeeded row; after SP7 the item completes",
          arguments: ["read", "provider", "band1", "rendered", "verify", "flush", "accept", "promote"])
    func cancelAtSafePoint(_ label: String) async throws {
        let h = Harness()
        try await h.open()
        let photo = try h.photo(0)
        if label == "read" {
            h.files.state.withLock { $0.blockReadsOf.insert("/src/IMG_0.CR3") }
        } else {
            h.gates.arm(label)
        }
        let job = try await h.queue([photo]).jobID
        if label == "read" {
            try await h.waitFor { h.files.state.withLock { $0.readsStarted } > 0 }
        } else {
            #expect(h.gates.waitUntilReached(label), "reached \(label)")
        }
        let summary = try await h.coordinator.cancel(job)
        #expect(summary.state == .cancelled)
        if label == "read" {
            h.files.state.withLock { _ = $0.blockReadsOf.remove("/src/IMG_0.CR3") }
        } else {
            h.gates.release(label)
        }
        try await h.settle(job)
        try await Task.sleep(for: .milliseconds(50))
        #expect(h.destination.temporaries.isEmpty, "\(label): no partial")
        let item = try #require(h.memory.items(job).first)
        if label == "promote" {
            #expect(item.state == .succeeded && h.finals == ["IMG_0.jpg"], "past SP7 the item completes")
        } else {
            #expect(item.state == .cancelled && h.finals.isEmpty, "\(label): nothing under an image name, item \(item.state)")
        }
        if label == "read" { #expect(h.renderer.renders == 0, "cancelled before the provider render") }
        let acked = h.events.all.contains { if case .cancelAcknowledged = $0 { return true } else { return false } }
        #expect(acked, "cancel acknowledged separately from the actual stop")
    }

    @Test("T12 (G): the interim admission waits (\"Waiting for memory\") and never fails on time; a refused item fails resourceUnavailable")
    func admission() async throws {
        let h = Harness()
        try await h.open()
        let photos = try (0..<2).map { try h.photo($0) }
        h.renderer.state.withLock { $0.admissions = [.wait(footprintBytes: 3 << 30, estimateBytes: 1 << 30), .admitted,
                                                     .refused(PhotoError(.resourceUnavailable, safeDiagnostic: "too large"))] }
        let job = try await h.queue(photos).jobID
        try await h.settle(job, timeout: 30)
        let items = h.memory.items(job)
        #expect(items[0].state == .succeeded && items[1].state == .failed && items[1].outcomeCode == "resourceUnavailable")
        #expect(h.events.stages.contains(.waitingForMemory))
        #expect(h.memory.job(job)?.state == .completed, "a refused item does not stop the job")
    }

    // MARK: T8 the unsupported gate

    enum GateCase: String, CaseIterable, Sendable {
        case unknownOperation, acceptedArtifact, pinnedDecoderUnavailable, tierC, offline, changedSource, frozenHashMismatch
    }

    @Test("T8: every unsupported case blocks with its code and the baseline is never rendered instead", arguments: GateCase.allCases)
    func unsupportedGate(_ gateCase: GateCase) async throws {
        let h = Harness()
        try await h.open()
        var photo: Photo
        var expected: PhotoErrorCode
        switch gateCase {
        case .unknownOperation:
            photo = try h.photo(0, recipeFailure: PhotoError(.unsupportedOperation, safeDiagnostic: "operation dehaze is not supported"))
            expected = .unsupportedOperation
        case .acceptedArtifact:
            photo = try h.photo(0, artifacts: [AcceptedArtifactReference(hash: FakeDigester.digest(Data([9])), role: "mask", formatID: "pealpha",
                                                                         formatVersion: 1)])
            expected = .unsupportedOperation
        case .pinnedDecoderUnavailable:
            photo = try h.photo(0, pinned: "9")
            expected = .unsupportedOperation
        case .tierC:
            photo = try h.photo(0)
            h.renderer.state.withLock { $0.inspection = (false, "none") }
            expected = .unsupportedFormat
        case .offline:
            photo = try h.photo(0, availability: .offline)
            expected = .sourceUnavailable
        case .changedSource:
            photo = try h.photo(0)
            h.files.put("/src/IMG_0.CR3", Data("changed bytes".utf8))
            expected = .sourceUnavailable
        case .frozenHashMismatch:
            photo = try h.photo(0)
            photo = Photo(index: 0, variant: photo.variant, revision: photo.revision, recipeHash: FakeDigester.digest(Data([1, 2, 3])),
                          sourceHash: photo.sourceHash)
            expected = .integrityFailure
        }
        let job = try await h.queue([photo]).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .failed && item.outcomeCode == expected.rawValue, "\(gateCase): \(item.state) \(item.outcomeCode ?? "-")")
        #expect(h.renderer.renders == 0, "\(gateCase): nothing rendered")
        #expect(h.destination.names(in: "/dest").isEmpty, "\(gateCase): nothing written")
    }

    // MARK: Disk full, collisions, unsupported renames

    @Test("Disk full while writing: the item fails diskFull, the job stops with the rest pending, no partial; Retry finishes exactly the rest")
    func diskFull() async throws {
        let h = Harness()
        try await h.open()
        let photos = try (0..<3).map { try h.photo($0, hundredths: 0) }
        h.destination.state.withLock { $0.failWritesAfterBytes = 100 }
        let job = try await h.queue(photos, format: .tiff).jobID
        try await h.settle(job)
        #expect(h.memory.job(job)?.state == .failed && h.memory.job(job)?.errorCode == .diskFull)
        #expect(h.memory.items(job).map(\.state) == [.failed, .pending, .pending])
        #expect(h.destination.names(in: "/dest").isEmpty, "no partial and no final")
        let stopped = h.events.all.contains { if case .jobStopped(_, let error) = $0 { return error.code == .diskFull } else { return false } }
        #expect(stopped)
        h.destination.state.withLock { $0.failWritesAfterBytes = nil }
        _ = try await h.coordinator.retry(job)
        try await h.settle(job)
        #expect(h.memory.items(job).map(\.state) == [.succeeded, .succeeded, .succeeded] && h.finals == ["IMG_0.tif", "IMG_1.tif", "IMG_2.tif"])
    }

    @Test("A late ENOSPC at the flush is diskFull too; the temporary goes, nothing is accepted")
    func lateFlushFailure() async throws {
        let h = Harness()
        try await h.open()
        h.destination.state.withLock { $0.failFlush = PhotoError(.diskFull, safeDiagnostic: "flush export temporary fsync failed: ENOSPC (28)") }
        let job = try await h.queue([try h.photo(0), try h.photo(1)]).jobID
        try await h.settle(job)
        #expect(h.memory.job(job)?.errorCode == .diskFull && h.memory.items(job)[0].state == .failed)
        #expect(h.destination.names(in: "/dest").isEmpty)
    }

    @Test("EEXIST at the rename (a file created after preflight) takes the next suffix; the existing file is untouched")
    func renameRace() async throws {
        let h = Harness()
        try await h.open()
        h.gates.arm("flush")
        let job = try await h.queue([try h.photo(3)]).jobID
        #expect(h.gates.waitUntilReached("flush"))
        h.destination.put("/dest/img_3.JPG", Data("someone else".utf8))
        h.gates.release("flush")
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .succeeded && item.outputName == "IMG_3-2.jpg" && item.nameSuffix == 2)
        #expect(h.destination.data("/dest/img_3.JPG") == Data("someone else".utf8), "never overwritten")
    }

    @Test("A destination without exclusive rename fails the item unsupportedOperation; nothing appears under a final name")
    func renameUnsupported() async throws {
        let h = Harness()
        try await h.open()
        h.destination.state.withLock { $0.renameUnsupported = true }
        let job = try await h.queue([try h.photo(0)]).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .failed && item.outcomeCode == "unsupportedOperation" && item.outputHash == nil)
        #expect(h.destination.names(in: "/dest").isEmpty)
    }

    @Test("A second export of the same photos into the same folder gets -2 names; nothing is overwritten (WF-15)")
    func secondExportCreatesUnique() async throws {
        let h = Harness()
        try await h.open()
        let photos = try (0..<2).map { try h.photo($0) }
        let first = try await h.queue(photos).jobID
        try await h.settle(first)
        let second = try await h.queue(photos).jobID
        try await h.settle(second)
        #expect(h.finals == ["IMG_0-2.jpg", "IMG_0.jpg", "IMG_1-2.jpg", "IMG_1.jpg"])
    }

    // MARK: T6 the file side of reconciliation at open

    enum Leftover: String, CaseIterable, Sendable {
        case finalSameHash, finalOtherHash, tempVerifiedFinalAbsent, tempOtherHash, nothing
    }

    @Test("T6: a promoting row settles from a stat and a hash at open, then Resume removes the job's own temporaries and finishes",
          arguments: Leftover.allCases)
    func reconcile(_ leftover: Leftover) async throws {
        let h = Harness()
        try await h.open()
        let photo = try h.photo(0)
        h.gates.arm("promote")
        let job = try await h.queue([photo]).jobID
        #expect(h.gates.waitUntilReached("promote"), "the item is promoting")
        // Simulate the crash: take the verified temporary's bytes and lay out the leftover state.
        let temporaryPath = try #require(h.destination.temporaries.first)
        let bytes = try #require(h.destination.data(temporaryPath))
        h.destination.state.withLock { state in
            state.files[temporaryPath] = nil
            switch leftover {
            case .finalSameHash: state.files["/dest/IMG_0.jpg"] = bytes
            case .finalOtherHash: state.files["/dest/IMG_0.jpg"] = Data("other".utf8)
            case .tempVerifiedFinalAbsent: state.files[temporaryPath] = bytes
            case .tempOtherHash: state.files[temporaryPath] = Data("torn".utf8)
            case .nothing: break
            }
        }
        // The crashed process's coordinator stays blocked at the rename (it never runs again before
        // the end of the test); a fresh one opens the same catalog.
        let relaunched = Harness(sharing: h)
        try await relaunched.open()
        let jobs = await relaunched.coordinator.reconcileAfterOpen()
        let item = try #require(h.memory.items(job).first)
        switch leftover {
        case .finalSameHash, .tempVerifiedFinalAbsent:
            #expect(item.state == .succeeded, "\(leftover)")
            #expect(h.destination.data("/dest/IMG_0.jpg") == bytes)
        case .finalOtherHash, .tempOtherHash, .nothing:
            #expect(item.state == .pending && item.attempt == 1, "\(leftover): \(item.state)")
        }
        #expect(jobs.first?.state == .interrupted, "nothing resumes automatically (ADR-045 item 4)")
        _ = try await relaunched.coordinator.resume(job)
        try await relaunched.settle(job)
        #expect(h.destination.temporaries.isEmpty, "Resume removed the job's own temporaries")
        let final = try #require(h.memory.items(job).first)
        #expect(final.state == .succeeded)
        if leftover == .finalOtherHash {
            #expect(final.outputName == "IMG_0-2.jpg" && h.destination.data("/dest/IMG_0.jpg") == Data("other".utf8), "the foreign file stays")
        }
        h.gates.release("promote") // the dead process's thread unblocks; its item is no longer promoting
    }

    // MARK: Stop and Quit

    @Test("Stop and Quit: the running item stops at its next safe point; the job is left interrupted with its items pending")
    func stopForClose() async throws {
        let h = Harness()
        try await h.open()
        h.gates.arm("band1")
        let job = try await h.queue([try h.photo(0), try h.photo(1)]).jobID
        #expect(h.gates.waitUntilReached("band1"))
        async let stopped: Void = h.coordinator.stopForClose()
        try await Task.sleep(for: .milliseconds(50))
        h.gates.release("band1")
        await stopped
        #expect(h.memory.job(job)?.state == .interrupted)
        #expect(h.memory.items(job).map(\.state) == [.pending, .pending])
        #expect(h.destination.names(in: "/dest").isEmpty)
        // The next launch announces the job Stop and Quit already marked (ADR-045 item 4).
        let relaunched = Harness(sharing: h)
        try await relaunched.open()
        _ = await relaunched.coordinator.reconcileAfterOpen()
        try await relaunched.waitFor {
            relaunched.events.all.contains { if case .interruptedAtOpen(let count) = $0 { return count == 1 } else { return false } }
        }
    }

    // MARK: Review fixes (R2, R7, R8, R9)

    @Test("R2: a cancel takes effect at once while lane F flushes (no actor wait); the stop names its item; durable after cancel()")
    func cancelWhileFlushing() async throws {
        let h = Harness()
        try await h.open()
        h.gates.arm("flush")
        let job = try await h.queue([try h.photo(0), try h.photo(1), try h.photo(2)], format: .tiff).jobID
        #expect(h.gates.waitUntilReached("flush"))
        #expect(h.coordinator.laneFState == (finalizing: true, flushing: true), "lane F holds item 0 in its flush")
        #expect(h.coordinator.requestCancel(job), "the running job's token is cancelled without the actor")
        #expect(!h.coordinator.requestCancel(JobID()), "another job is not touched")
        let summary = try await h.coordinator.cancel(job)
        #expect(summary.state == .cancelled)
        h.gates.release("flush")
        try await h.settle(job)
        try await Task.sleep(for: .milliseconds(50))
        #expect(h.destination.temporaries.isEmpty && h.finals.isEmpty, "the flushed item stops at SP6; nothing under a final name")
        let stops = h.events.all.compactMap { event -> Int64?? in
            if case .cancelReachedSafePoint(_, let item, _, _) = event { return .some(item) } else { return nil }
        }
        #expect(!stops.isEmpty && stops.allSatisfy { $0 != nil }, "every cancel stop names its item: \(stops)")
        #expect(h.coordinator.laneFState == (finalizing: false, flushing: false))
    }

    @Test("R2: an item that stops on the in-memory cancel, before cancel() reaches the actor, still reports its stop")
    func stopReportedBeforeDurableCancel() async throws {
        let h = Harness()
        try await h.open()
        h.gates.arm("band1")
        let job = try await h.queue([try h.photo(0), try h.photo(1)]).jobID
        #expect(h.gates.waitUntilReached("band1"))
        #expect(h.coordinator.requestCancel(job))
        h.gates.release("band1")
        try await h.waitFor {
            h.events.all.contains { if case .cancelReachedSafePoint(_, let item, _, _) = $0 { return item == 0 } else { return false } }
        }
        _ = try await h.coordinator.cancel(job)
        try await h.settle(job)
        #expect(h.memory.job(job)?.state == .cancelled)
    }

    @Test("F3: a failed cancel commit is retried with the same command; one that keeps failing is reported (cancelFailed) and thrown")
    func cancelCommitFailure() async throws {
        let h = Harness()
        try await h.open()
        h.gates.arm("band1")
        let job = try await h.queue([try h.photo(0), try h.photo(1)]).jobID
        #expect(h.gates.waitUntilReached("band1"))
        // Two failures, then the third attempt commits.
        h.memory.state.withLock { $0.failCancels = 2 }
        let summary = try await h.coordinator.cancel(job)
        #expect(summary.state == .cancelled && h.memory.state.withLock { $0.cancelAttempts } == 3)
        #expect(!h.events.all.contains { if case .cancelFailed = $0 { return true } else { return false } })
        h.gates.release("band1")
        try await h.settle(job)

        // A commit that keeps failing: reported and thrown; the job's work has stopped, its row is not cancelled.
        h.gates.arm("rendered") // another gate: "band1" was already reached once above
        let second = try await h.queue([try h.photo(2), try h.photo(3)]).jobID
        #expect(h.gates.waitUntilReached("rendered"))
        h.memory.state.withLock { $0.failCancels = 10 }
        await #expect(throws: PhotoError.self) { _ = try await h.coordinator.cancel(second) }
        try await h.waitFor { h.events.all.contains { if case .cancelFailed(let failed, _) = $0 { return failed == second } else { return false } } }
        #expect(h.memory.job(second)?.state == .running, "not cancelled durably")
        h.gates.release("rendered")
        try await h.waitFor { h.events.all.contains { if case .cancelReachedSafePoint(let stopped, _, _, _) = $0 { return stopped == second } else { return false } } }
        // Retry Cancel (the banner's action) commits once the catalog can be written again.
        h.memory.state.withLock { $0.failCancels = 0 }
        #expect(try await h.coordinator.cancel(second).state == .cancelled)
        try await h.settle(second)
    }

    @Test("R7: a folder flush that fails after the rename leaves the row succeeded (with a durability note), matching the file")
    func folderSyncFailureAfterRename() async throws {
        let h = Harness()
        try await h.open()
        h.destination.state.withLock { $0.failSync = PhotoError(.ioFailure, safeDiagnostic: "fsync folder: EIO") }
        let job = try await h.queue([try h.photo(0)]).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(h.finals == ["IMG_0.jpg"], "the file has its final name")
        #expect(item.state == .succeeded, "the row follows the file on disk")
        #expect(item.outcomeDetail == ExportCoordinator.folderSyncNote)
        #expect(h.memory.job(job)?.state == .completed)
    }

    @Test("R8: Retry, Retry item and Resume remove the job's own temporaries before its items are pending again")
    func temporariesGoBeforeRequeue() async throws {
        let h = Harness()
        try await h.open()
        let photos = try (0..<2).map { try h.photo($0) }
        h.destination.state.withLock { $0.failWritesAfterBytes = 100 }
        let job = try await h.queue(photos, format: .tiff).jobID
        try await h.settle(job)
        #expect(h.memory.job(job)?.state == .failed)
        // A temporary left by a crash of an earlier attempt (the item's own token).
        let item = try #require(h.memory.items(job).first)
        h.destination.put("/dest/\(item.partialName)", Data("left".utf8))
        let seen = OSAllocatedUnfairLock(initialState: [(String, Int)]())
        let destination = h.destination
        h.memory.requeueObserver.withLock { $0 = { kind in seen.withLock { $0.append((kind, destination.temporaries.count)) } } }
        h.destination.state.withLock { $0.failWritesAfterBytes = nil }
        _ = try await h.coordinator.retry(job)
        try await h.settle(job)
        let observed = seen.withLock { $0 }
        #expect(observed.first?.0 == "retry" && observed.first?.1 == 0, "no temporary was left when Retry re-queued: \(observed)")
        #expect(h.memory.items(job).map(\.state) == [.succeeded, .succeeded])
    }

    @Test("R9: an unrecorded destination resolves from its own bookmark (its existing files take part in naming)")
    func unrecordedDestinationResolvesFromBookmark() async throws {
        let h = Harness()
        try await h.open()
        let photo = try h.photo(0)
        h.destination.put("/dest/IMG_0.jpg", Data("existing".utf8))
        var draft = ExportDraft()
        draft.replace(with: [photo.variant])
        let fresh = ExportDestination(rootID: OutputRootID(), bookmark: Data("/dest".utf8), displayName: "dest")
        let report = await h.coordinator.preflight(draft: draft, settings: .jpegDefault, destination: fresh, unsaved: [])
        #expect(report.destinationRefusal == nil)
        #expect(report.destinationAvailableBytes != nil, "the folder's facts were read through the bookmark")
        #expect(report.rows.first?.predictedName == "IMG_0-2.jpg", "the existing file was listed in the resolved folder")
    }

    @Test("R9: a job that cannot start stops the runner (no spin); the next kick retries and the queue runs")
    func queueStopsWhenAJobCannotStart() async throws {
        let h = Harness()
        try await h.open()
        h.memory.state.withLock { $0.failBegin = PhotoError(.databaseFailure, safeDiagnostic: "disk I/O error") }
        let job = try await h.queue([try h.photo(0)]).jobID
        try await Task.sleep(for: .milliseconds(300))
        #expect(h.memory.state.withLock { $0.beginAttempts } == 1, "one attempt, then the runner stopped")
        #expect(h.memory.job(job)?.state == .queued)
        h.memory.state.withLock { $0.failBegin = nil }
        await h.coordinator.kick()
        try await h.settle(job)
        #expect(h.memory.job(job)?.state == .completed)
    }

    // MARK: Preflight reachability (S06 real use)

    @Test("Preflight: an original that is gone shows Offline, never Unsupported RAW from inspecting a missing file")
    func preflightMissingOriginalIsOffline() async throws {
        let h = Harness()
        try await h.open()
        let present = try h.photo(0)
        let gone = try h.photo(1)
        h.files.remove("/src/IMG_1.CR3")
        // A provider asked to inspect a missing file reports it undecodable; the stat must come first.
        h.renderer.state.withLock { $0.inspection = (false, "none") }
        var draft = ExportDraft()
        draft.replace(with: [present.variant, gone.variant])
        let report = await h.coordinator.preflight(draft: draft, settings: .jpegDefault, destination: h.destinationValue, unsaved: [])
        #expect(report.rows.first { $0.variantID == gone.variant }?.status == .offline)
        #expect(report.rows.first { $0.variantID == present.variant }?.status == .unsupportedRAW, "a reachable but undecodable original")
    }

    // MARK: Row classification (preflight)

    @Test("Preflight rows: ready, edited since added (a recipe change), never for a rating-only change; not saved, offline, unsupported")
    func classifier() throws {
        let h = Harness()
        let photo = try h.photo(0, hundredths: 20)
        let record = try #require(h.memory.state.withLock { $0.records[photo.variant] })
        #expect(ExportRowClassifier.status(record: record, frozen: nil, capturedRecipeHash: record.headRecipeHash, unsaved: false, inspection: nil) == .ready)
        #expect(ExportRowClassifier.status(record: record, frozen: nil, capturedRecipeHash: FakeDigester.digest(Data([7])), unsaved: false,
                                           inspection: nil) == .editedSinceAdded)
        #expect(ExportRowClassifier.status(record: record, frozen: nil, capturedRecipeHash: record.headRecipeHash, unsaved: true, inspection: nil) == .notSaved)
        let offline = try h.photo(1, availability: .offline)
        #expect(ExportRowClassifier.status(record: h.memory.state.withLock { $0.records[offline.variant] }, frozen: nil, capturedRecipeHash: nil,
                                           unsaved: false, inspection: nil) == .offline)
        let unknown = try h.photo(2, recipeFailure: PhotoError(.unsupportedOperation, safeDiagnostic: "x"))
        if case .unsupportedEdit = ExportRowClassifier.status(record: h.memory.state.withLock { $0.records[unknown.variant] }, frozen: nil,
                                                               capturedRecipeHash: nil, unsaved: false, inspection: nil) {} else {
            Issue.record("unknown operation must be an unsupported edit")
        }
        // ADR-102: medium format is exportable (tiled); "Too large" only when no path fits.
        let big = try h.photo(3, width: 11_648, height: 8_736)
        #expect(ExportRowClassifier.status(record: h.memory.state.withLock { $0.records[big.variant] }, frozen: nil, capturedRecipeHash: nil,
                                           unsaved: false, inspection: nil) == .ready)
        let huge = try h.photo(4, width: 70_000, height: 100)
        #expect(ExportRowClassifier.status(record: h.memory.state.withLock { $0.records[huge.variant] }, frozen: nil, capturedRecipeHash: nil,
                                           unsaved: false, inspection: nil) == .tooLarge)
        #expect(ExportRowClassifier.status(record: nil, frozen: nil, capturedRecipeHash: nil, unsaved: false, inspection: nil) == .missing)
        #expect(ExportRowStatus.notSaved.title == "Not saved: Retry or Discard in Develop" && ExportRowStatus.notSaved.isBlocking)
        #expect(!ExportRowStatus.editedSinceAdded.isBlocking)
    }

    @Test("Preflight report: summary text, issues, disk shortfall against free space minus the reserve, and the queue block reasons")
    func report() throws {
        let h = Harness()
        let photo = try h.photo(0)
        func row(_ status: ExportRowStatus, removed: Bool = false, bytes: Int64 = 14_000_000) -> ExportPreflightRow {
            ExportPreflightRow(variantID: VariantID(), fileName: "IMG_0.CR3", status: status, removed: removed, headRevisionID: photo.revision,
                               headRecipeHash: photo.recipeHash, sourceHash: photo.sourceHash, artifactHashes: [], stem: "IMG_0",
                               predictedName: "IMG_0.jpg", orientedWidth: 6960, orientedHeight: 4640, estimatedBytes: bytes)
        }
        let report = ExportPreflightReport(rows: [row(.ready), row(.offline), row(.unsupportedRAW, removed: true)],
                                           destinationAvailableBytes: 10_000_000_000, destinationReserveBytes: 1 << 30, destinationRefusal: nil)
        #expect(report.targetCount == 3 && report.outputCount == 2 && report.issues.count == 1)
        #expect(report.summaryText.hasPrefix("3 targets · 2 outputs · ≈") && report.summaryText.hasSuffix("1 issue"))
        #expect(report.queueBlockReason(hasDestination: true)?.contains("cannot be exported") == true)
        #expect(report.queueBlockReason(hasDestination: false) == "Choose a destination folder")
        let full = ExportPreflightReport(rows: [row(.ready, bytes: 9_500_000_000)], destinationAvailableBytes: 10_000_000_000,
                                         destinationReserveBytes: 1 << 30, destinationRefusal: nil)
        #expect(full.diskShortfall != nil && full.queueBlockReason(hasDestination: true)?.hasPrefix("Not enough space") == true)
        let ok = ExportPreflightReport(rows: [row(.ready)], destinationAvailableBytes: 10_000_000_000, destinationReserveBytes: 1 << 30,
                                       destinationRefusal: nil)
        #expect(ok.queueBlockReason(hasDestination: true) == nil)
    }
}
