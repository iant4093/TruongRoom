import Foundation
import os
import PhotoContracts
import PhotoDomain

/// In-memory fakes for ImportCoordinator tests (document 25: fakes implement the same
/// contracts; they never satisfy real-app release tests — the real stack is covered by the
/// PhotoCatalog/PhotoFiles tests and the S03 real-use scenarios).

// MARK: Digests

/// A deterministic, non-cryptographic 32-byte digest (this target may not import CryptoKit).
struct FakeDigester: ContentDigester {
    func sha256(of data: Data) -> SHA256Digest { Self.digest(data) }

    static func digest(_ data: Data) -> SHA256Digest {
        var lanes: [UInt64] = [0xcbf2_9ce4_8422_2325, 0x1000_0000_01b3, 0x9E37_79B9_7F4A_7C15, 0xD6E8_FEB8_6659_FD93]
        for (index, byte) in data.enumerated() {
            let lane = index & 3
            lanes[lane] = (lanes[lane] ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 &+ UInt64(index)
        }
        var bytes: [UInt8] = []
        for lane in lanes {
            var value = lane ^ UInt64(data.count)
            for _ in 0..<8 {
                value ^= value >> 29; value = value &* 0xBF58_476D_1CE4_E5B9
                bytes.append(UInt8(truncatingIfNeeded: value >> 56))
            }
        }
        return try! SHA256Digest(bytes: bytes)
    }
}

// MARK: File system

/// An in-memory file tree keyed by absolute path, with injectable failures and a gate that
/// blocks reads so a test can cancel "mid-item".
final class MemoryFileSystem: ImportFileAccess {
    struct State {
        var files: [String: Data] = [:]
        var volumes: [String: String] = [:] // path prefix → volume id
        var diskFullFor: Set<String> = []
        var blockReadsOf: Set<String> = []
        /// Blocks a Copy transfer after its destination name was reserved (mid-transfer).
        var blockTransfersOf: Set<String> = []
        var transfersBlocked = 0
        var partialsCreated: [String] = []
        var partialsRemoved: [String] = []
        var readsStarted = 0
        var sourceWrites = 0
        /// Review B1 minor 19: a read of this path fails with this error (permission refused, I/O).
        var readFailures: [String: PhotoError] = [:]
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    func put(_ path: String, _ data: Data) { state.withLock { $0.files[path] = data } }
    func data(_ path: String) -> Data? { state.withLock { $0.files[path] } }
    func remove(_ path: String) { state.withLock { s in _ = s.files.removeValue(forKey: path) } }
    var allPaths: [String] { state.withLock { Array($0.files.keys).sorted() } }

    private func volume(_ path: String) -> String {
        state.withLock { s in s.volumes.first(where: { path.hasPrefix($0.key) })?.value ?? "internal" }
    }

    func preflight(sourceRoot: URL, destinationRoot: URL?, isCancelled: @escaping @Sendable () -> Bool) throws -> ImportPreflight {
        var counts: [ImportFileClass: Int] = [:]
        var raw: Int64 = 0
        var total: Int64 = 0
        try enumerate(sourceRoot: sourceRoot, chunkSize: 32, isCancelled: isCancelled) { chunk in
            for file in chunk {
                counts[file.fileClass, default: 0] += 1
                total += file.byteLength
                if file.fileClass == .raw { raw += file.byteLength }
            }
        }
        return ImportPreflight(countsByClass: counts, rawBytes: raw, totalBytes: total, destinationFreeBytes: 1 << 40,
                               sameVolume: destinationRoot.map { volume($0.path) == volume(sourceRoot.path) })
    }

    func enumerate(sourceRoot: URL, chunkSize: Int, isCancelled: @escaping @Sendable () -> Bool, deliver: ([DiscoveredFile]) throws -> Void) throws {
        let prefix = sourceRoot.path.hasSuffix("/") ? sourceRoot.path : sourceRoot.path + "/"
        let entries = state.withLock { s in s.files.filter { $0.key.hasPrefix(prefix) }.sorted { $0.key < $1.key } }
        var chunk: [DiscoveredFile] = []
        for (path, data) in entries {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "cancelled") }
            let relative = String(path.dropFirst(prefix.count))
            let name = (relative as NSString).lastPathComponent
            if name.hasPrefix(".") { continue }
            chunk.append(DiscoveredFile(
                relativePath: relative, byteLength: Int64(data.count), modificationNanoseconds: 1,
                fileClass: ImportFileClass.classify(fileName: name, isSymbolicLink: false, isPackage: false)
            ))
            if chunk.count == chunkSize { try deliver(chunk); chunk = [] }
        }
        if !chunk.isEmpty { try deliver(chunk) }
    }

    func readFacts(of url: URL, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> SourceReadFacts {
        let path = url.path
        state.withLock { $0.readsStarted += 1 }
        while state.withLock({ $0.blockReadsOf.contains(path) }) {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "cancelled") }
            usleep(2_000)
        }
        if let failure = state.withLock({ $0.readFailures[path] }) { throw failure }
        guard let data = self.data(path) else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "missing")
        }
        return SourceReadFacts(
            byteLength: Int64(data.count), modificationNanoseconds: 1, volumeUUID: volume(path),
            locationKey: FakeDigester.digest(Data(("\(volume(path))\0" + path.lowercased()).utf8)),
            contentHash: hashContent ? FakeDigester.digest(data) : nil
        )
    }

    func occupancy(root: URL, relativePath: String) throws -> DestinationOccupancy {
        let target = root.appending(path: relativePath).path.lowercased()
        return state.withLock { s in
            if s.files.keys.contains(where: { $0.lowercased() == target }) { return .regularFile }
            // A folder exists while a file is inside it (review B1 minor 19: Synchronize Folder checks its root).
            return s.files.keys.contains(where: { $0.lowercased().hasPrefix(target + "/") }) ? .other : .absent
        }
    }

    func transfer(
        source: URL, expectedHash: SHA256Digest?, destinationRoot: URL, relativePath: String, partialName: String,
        allowClone: Bool, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> TransferResult {
        let facts = try readFacts(of: source, hashContent: true, isCancelled: isCancelled)
        if state.withLock({ $0.blockTransfersOf.contains(source.path) }) {
            state.withLock { $0.transfersBlocked += 1 }
            while state.withLock({ $0.blockTransfersOf.contains(source.path) }) {
                if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "cancelled") }
                usleep(2_000)
            }
        }
        let final = destinationRoot.appending(path: relativePath)
        let partial = final.deletingLastPathComponent().appending(path: partialName).path
        state.withLock { $0.partialsCreated.append(partial) }
        if isCancelled() {
            state.withLock { $0.partialsRemoved.append(partial) }
            throw PhotoError(.cancelled, safeDiagnostic: "cancelled")
        }
        if state.withLock({ $0.diskFullFor.contains(source.path) }) {
            state.withLock { $0.partialsRemoved.append(partial) }
            throw PhotoError(.diskFull, safeDiagnostic: "ENOSPC")
        }
        if let expectedHash, expectedHash != facts.contentHash {
            state.withLock { $0.partialsRemoved.append(partial) }
            throw PhotoError(.integrityFailure, detail: .transferVerificationFailed, safeDiagnostic: "mismatch")
        }
        guard try occupancy(root: destinationRoot, relativePath: relativePath) == .absent else {
            state.withLock { $0.partialsRemoved.append(partial) }
            throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "EEXIST")
        }
        put(final.path, data(source.path)!)
        let same = volume(source.path) == volume(destinationRoot.path)
        let finalFacts = try readFacts(of: final, hashContent: true, isCancelled: { false })
        return TransferResult(relativePath: relativePath, facts: finalFacts, method: allowClone && same ? .cloned : .copied)
    }

    func adoptExisting(destinationRoot: URL, relativePath: String, expectedHash: SHA256Digest, isCancelled: @escaping @Sendable () -> Bool) throws -> TransferResult? {
        let url = destinationRoot.appending(path: relativePath)
        guard data(url.path) != nil else { return nil }
        let facts = try readFacts(of: url, hashContent: true, isCancelled: isCancelled)
        return facts.contentHash == expectedHash ? TransferResult(relativePath: relativePath, facts: facts, method: .adopted) : nil
    }

    func removeOwnPartial(destinationRoot: URL, relativePath: String, partialName: String) throws -> Bool {
        guard ImportPaths.isOwnPartialName(partialName) else { throw PhotoError(.invalidInput, safeDiagnostic: "not own") }
        let partial = destinationRoot.appending(path: relativePath).deletingLastPathComponent().appending(path: partialName).path
        state.withLock { $0.partialsRemoved.append(partial) }
        return false
    }
}

/// Metadata from a table keyed by file name (capture times), unsupported for "bad" names.
struct FakeMetadataReader: SourceMetadataReader {
    let captureTimes: [String: Int64]

    func readMetadata(at url: URL) -> SourceMetadataResult {
        let name = url.lastPathComponent
        if name.contains("bad") { return .unsupported(.unreadable) }
        return .photo(SourceImageMetadata(
            width: 6960, height: 4640, orientation: 1, orientationInvalid: false,
            captureTime: captureTimes[name] ?? 1_782_052_623_000, captureOffset: nil, make: "Canon", model: "Canon EOS R7",
            // "nan" in the name: a value the metadata encoder deterministically rejects.
            lensModel: nil, lensMake: nil, focalLength: name.contains("nan") ? .nan : nil, fNumber: nil, exposureTime: nil, iso: nil,
            typeIdentifier: "com.canon.cr3-raw-image"
        ))
    }
}

final class FakeScope: ScopedSourceAccess {
    let url: URL
    init(url: URL) { self.url = url }
    var didStartScope: Bool { false }
    func end() {}
}

/// Bookmarks are the path bytes.
struct FakeSourceAccess: SourceAccess {
    func makeBookmark(for url: URL, readOnly: Bool) throws -> SourceBookmark { SourceBookmark(data: Data(url.path.utf8), readOnly: readOnly) }
    func resolve(_ bookmark: SourceBookmark) throws -> ResolvedSourceBookmark {
        ResolvedSourceBookmark(url: URL(fileURLWithPath: String(decoding: bookmark.data, as: UTF8.self), isDirectory: true), wasStale: false, refreshed: nil)
    }
    func beginScopedAccess(to url: URL) -> any ScopedSourceAccess { FakeScope(url: url) }
    func readOnlyFacts(of url: URL) throws -> SourceFileFacts { throw PhotoError(.unsupportedOperation, safeDiagnostic: "unused") }
}

// MARK: Catalog

/// A faithful in-memory model of the PhotoCatalog import store's semantics (state and
/// generation guards, idempotent commands, reservations keyed by NFC + case folding).
final class MemoryImportStore: ImportStore {
    struct Item {
        var ordinal: Int64
        var relativePath: String
        var size: Int64
        var mtime: Int64?
        var fileClass: ImportFileClass
        var state: ImportItemState = .pending
        var attempt = 0
        var commandID: CommandID
        var sourceHash: SHA256Digest?
        var sourceLocationKey: SHA256Digest?
        var assetID: AssetID?
        var matched: AssetID?
        var destinationRoot: SourceRootID?
        var destinationPath: String?
        var code: String?
        var detail: String?
        // S19d
        var phase = 0
        var pairKey: String?
        var note: String?
    }

    struct Job {
        var state: ImportJobState
        var generation: Int64
        var intent: ImportJobIntent
        var discoveryComplete = false
        var enqueue: Int64
        var items: [Item] = []
    }

    struct Asset {
        let byteLength: Int64
        let captureTime: Int64?
        let sourceHash: SHA256Digest
        let locationKey: SHA256Digest
        let relativePath: String
        let rootID: SourceRootID
        let variantID: VariantID
    }

    struct State {
        var jobs: [JobID: Job] = [:]
        /// Batch B1-H: the import-defaults facts recorded at completion.
        var importDefaultsSteps: [JobID: (parts: ImportDefaultsParts, state: ImportDefaultsStepState)] = [:]
        /// Batch B1-H: assets whose photo a test removed from the catalog.
        var removedAssets: Set<AssetID> = []
        /// Review B1 major 3: the stored availability of an asset's primary location (absent: available).
        var availability: [AssetID: LocationAvailability] = [:]
        var assets: [AssetID: Asset] = [:]
        var commands: [CommandID: (kind: String, intent: Data, result: ImportRegistrationResult?, sequence: Int64)] = [:]
        var sequence: Int64 = 0
        var roots: [SourceRootID: SourceRootRecord] = [:]
        var commits = 0
        var kinds: [String] = []
        // S19d (S19dFakes.swift answers the ImportOptionsStore reads from these).
        var outputRoots: [OutputRootID: OutputRootRecord] = [:]
        var secondCopies: [JobID: [Int64: SecondCopyReservation]] = [:]
        var sidecars: [SidecarAttachment] = []
        var registrations: [ImportRegistration] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    private func guardJob(_ s: State, _ job: JobID, _ generation: Int64, _ states: Set<ImportJobState>) throws {
        guard let row = s.jobs[job] else { throw PhotoError(.invalidInput, safeDiagnostic: "no job") }
        if row.state == .cancelled { throw PhotoError(.cancelled, safeDiagnostic: "cancelled") }
        if row.generation != generation { throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale") }
        guard states.contains(row.state) else { throw PhotoError(.invalidInput, safeDiagnostic: "state \(row.state)") }
    }

    private func command(_ s: inout State, _ id: CommandID, _ kind: String, _ intent: Data) throws -> Bool {
        if let existing = s.commands[id] {
            guard existing.kind == kind, existing.intent == intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused") }
            return false
        }
        s.sequence += 1
        s.commands[id] = (kind, intent, nil, s.sequence)
        s.kinds.append(kind)
        return true
    }

    private func summary(_ s: State, _ job: JobID) -> ImportJobSummary? {
        guard let row = s.jobs[job] else { return nil }
        var counts: [ImportItemState: Int] = [:]
        for item in row.items { counts[item.state, default: 0] += 1 }
        return ImportJobSummary(
            jobID: job, state: row.state, generation: row.generation, mode: row.intent.mode,
            duplicatePolicy: row.intent.duplicatePolicy, discoveryComplete: row.discoveryComplete,
            counts: ImportOutcomeCounts(byState: counts), sourceName: row.intent.sourceName,
            clonedCount: row.items.filter { $0.state == .imported && $0.detail == "cloned" }.count
        )
    }

    func startImportJob(_ start: ImportJobStart) async throws {
        try state.withLock { s in
            guard try command(&s, start.commandID, "import.start", start.intentBytes) else { return }
            for root in start.roots { s.roots[root.rootID] = root }
            for root in start.outputRoots where s.outputRoots[root.rootID] == nil { s.outputRoots[root.rootID] = root }
            s.jobs[start.jobID] = Job(state: .discovering, generation: 0, intent: start.intent, enqueue: s.sequence)
        }
    }

    func appendDiscoveredItems(job: JobID, generation: Int64, items: [NewImportItem]) async throws -> Int {
        guard items.count <= ImportLimits.windowSize else { throw PhotoError(.invalidInput, safeDiagnostic: "window") }
        return try state.withLock { s in
            try guardJob(s, job, generation, [.discovering])
            var inserted = 0
            for item in items where !s.jobs[job]!.items.contains(where: { $0.relativePath == item.file.relativePath }) {
                let ordinal = Int64(s.jobs[job]!.items.count)
                var row = Item(
                    ordinal: ordinal, relativePath: item.file.relativePath, size: item.file.byteLength,
                    mtime: item.file.modificationNanoseconds, fileClass: item.file.fileClass, commandID: item.commandID
                )
                row.phase = item.phase
                row.pairKey = item.pairKey
                s.jobs[job]!.items.append(row)
                inserted += 1
            }
            return inserted
        }
    }

    func finishDiscovery(job: JobID, generation: Int64) async throws {
        try state.withLock { s in
            try guardJob(s, job, generation, [.discovering])
            s.jobs[job]!.state = .running
            s.jobs[job]!.discoveryComplete = true
        }
    }

    func pendingItems(job: JobID, after ordinal: Int64?, limit: Int) async throws -> [PendingImportItem] {
        state.withLock { s in
            (s.jobs[job]?.items ?? []).filter { $0.state == .pending && $0.ordinal > (ordinal ?? -1) }.prefix(min(limit, 32)).map {
                PendingImportItem(
                    ordinal: $0.ordinal, relativePath: $0.relativePath, discoveredSize: $0.size,
                    discoveredModificationNanoseconds: $0.mtime, fileClass: $0.fileClass, commandID: $0.commandID,
                    attempt: $0.attempt, destinationRootID: $0.destinationRoot, destinationRelativePath: $0.destinationPath
                )
            }
        }
    }

    func reserveDestination(job: JobID, generation: Int64, ordinal: Int64, rootID: SourceRootID, relativePath: String) async throws -> Bool {
        let key = ImportPaths.destinationKey(relativePath)
        return try state.withLock { s in
            try guardJob(s, job, generation, [.running])
            for (otherJob, row) in s.jobs {
                for item in row.items where item.destinationRoot == rootID && item.destinationPath.map(ImportPaths.destinationKey) == key {
                    return otherJob == job && item.ordinal == ordinal
                }
            }
            guard let index = s.jobs[job]!.items.firstIndex(where: { $0.ordinal == ordinal && $0.state == .pending }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "not pending")
            }
            s.jobs[job]!.items[index].destinationRoot = rootID
            s.jobs[job]!.items[index].destinationPath = relativePath
            return true
        }
    }

    func reservationHolder(rootID: SourceRootID, relativePath: String) async throws -> ReservationHolder? {
        let key = ImportPaths.destinationKey(relativePath)
        return state.withLock { s in
            for (job, row) in s.jobs {
                for item in row.items where item.destinationRoot == rootID && item.destinationPath.map(ImportPaths.destinationKey) == key {
                    return ReservationHolder(jobID: job, ordinal: item.ordinal, state: item.state, sourceHash: item.sourceHash)
                }
            }
            return nil
        }
    }

    func takeOverReservation(from holder: ReservationHolder, toJob job: JobID, generation: Int64, ordinal: Int64) async throws -> Bool {
        try state.withLock { s in
            try guardJob(s, job, generation, [.running])
            guard let from = s.jobs[holder.jobID]?.items.firstIndex(where: { $0.ordinal == holder.ordinal }) else { return false }
            let item = s.jobs[holder.jobID]!.items[from]
            let holderJobState = s.jobs[holder.jobID]!.state
            guard item.state != .imported, !(item.state == .pending && !holderJobState.isTerminal) else { return false }
            s.jobs[holder.jobID]!.items[from].destinationRoot = nil
            s.jobs[holder.jobID]!.items[from].destinationPath = nil
            guard let to = s.jobs[job]!.items.firstIndex(where: { $0.ordinal == ordinal && $0.state == .pending }) else { return false }
            s.jobs[job]!.items[to].destinationRoot = item.destinationRoot
            s.jobs[job]!.items[to].destinationPath = item.destinationPath
            return true
        }
    }

    func clearReservation(job: JobID, generation: Int64, ordinal: Int64) async throws {
        try state.withLock { s in
            try guardJob(s, job, generation, [.running])
            if let index = s.jobs[job]!.items.firstIndex(where: { $0.ordinal == ordinal && $0.state == .pending }) {
                s.jobs[job]!.items[index].destinationRoot = nil
                s.jobs[job]!.items[index].destinationPath = nil
            }
        }
    }

    func commitImportResults(job: JobID, generation: Int64, results: [ImportItemResult]) async throws -> [RegistrationAcknowledgement] {
        guard results.count <= ImportLimits.windowSize else { throw PhotoError(.invalidInput, safeDiagnostic: "window") }
        return try state.withLock { s in
            try guardJob(s, job, generation, [.running])
            var copy = s
            var acks: [RegistrationAcknowledgement] = []
            for result in results.sorted(by: { $0.ordinal < $1.ordinal }) {
                guard let index = copy.jobs[job]!.items.firstIndex(where: { $0.ordinal == result.ordinal }) else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "no item")
                }
                switch result {
                case .imported(let r):
                    if let existing = copy.commands[r.commandID] {
                        guard existing.intent == r.intentBytes, let recorded = existing.result else { throw PhotoError(.invalidInput, safeDiagnostic: "reused") }
                        acks.append(RegistrationAcknowledgement(ordinal: r.ordinal, result: recorded, sequence: try CommandSequence(existing.sequence), replayed: true))
                        continue
                    }
                    guard copy.jobs[job]!.items[index].state == .pending else { throw PhotoError(.invalidInput, safeDiagnostic: "not pending") }
                    if let existing = copy.assets.first(where: { $0.value.locationKey == r.locationFacts.locationKey })?.key {
                        copy.jobs[job]!.items[index].state = .alreadyImported
                        copy.jobs[job]!.items[index].matched = existing
                        continue
                    }
                    copy.sequence += 1
                    let recorded = ImportRegistrationResult(assetID: r.assetID, variantID: r.variantID, revisionID: r.revisionID)
                    copy.commands[r.commandID] = ("import.registerAsset", r.intentBytes, recorded, copy.sequence)
                    copy.kinds.append("import.registerAsset")
                    copy.assets[r.assetID] = Asset(
                        byteLength: r.locationFacts.byteLength, captureTime: r.metadata.captureTime, sourceHash: r.sourceHash,
                        locationKey: r.locationFacts.locationKey, relativePath: r.locationRelativePath, rootID: r.locationRootID,
                        variantID: r.variantID
                    )
                    copy.jobs[job]!.items[index].state = .imported
                    copy.jobs[job]!.items[index].assetID = r.assetID
                    copy.jobs[job]!.items[index].sourceHash = r.sourceHash
                    copy.jobs[job]!.items[index].sourceLocationKey = r.sourceLocationKey
                    copy.jobs[job]!.items[index].detail = r.transferDetail
                    copy.jobs[job]!.items[index].note = r.optionsNote
                    copy.registrations.append(r)
                    if let second = r.secondCopy { Self.record(second, job: job, ordinal: r.ordinal, in: &copy) }
                    acks.append(RegistrationAcknowledgement(ordinal: r.ordinal, result: recorded, sequence: try CommandSequence(copy.sequence), replayed: false))
                case .outcome(let o):
                    guard copy.jobs[job]!.items[index].state == .pending else { continue }
                    copy.jobs[job]!.items[index].state = o.state
                    copy.jobs[job]!.items[index].code = o.code
                    copy.jobs[job]!.items[index].detail = o.detail
                    copy.jobs[job]!.items[index].matched = o.matchedAssetID
                    copy.jobs[job]!.items[index].note = o.optionsNote
                    if let hash = o.sourceHash { copy.jobs[job]!.items[index].sourceHash = hash }
                    if let key = o.sourceLocationKey { copy.jobs[job]!.items[index].sourceLocationKey = key }
                    if let second = o.secondCopy { Self.record(second, job: job, ordinal: o.ordinal, in: &copy) }
                case .attachedSidecar(let a):
                    // S19d: a companion attached to its RAW's asset (one command, one sidecar).
                    if copy.commands[a.commandID] != nil { continue }
                    guard copy.jobs[job]!.items[index].state == .pending, copy.assets[a.assetID] != nil else {
                        throw PhotoError(.invalidInput, safeDiagnostic: "not pending, or the RAW is not in the catalog")
                    }
                    copy.sequence += 1
                    copy.commands[a.commandID] = ("import.attachSidecar", a.intentBytes, nil, copy.sequence)
                    copy.kinds.append("import.attachSidecar")
                    copy.sidecars.append(a)
                    copy.jobs[job]!.items[index].state = .imported
                    copy.jobs[job]!.items[index].assetID = a.assetID
                    copy.jobs[job]!.items[index].sourceHash = a.sourceHash
                    copy.jobs[job]!.items[index].sourceLocationKey = a.sourceLocationKey
                    copy.jobs[job]!.items[index].detail = ImportOutcomeDetail.attachedSidecar
                    if let second = a.secondCopy { Self.record(second, job: job, ordinal: a.ordinal, in: &copy) }
                }
            }
            copy.commits += 1
            s = copy
            return acks
        }
    }

    func assetForLocation(key: SHA256Digest) async throws -> AssetID? {
        state.withLock { s in s.assets.first(where: { $0.value.locationKey == key })?.key }
    }

    func assetImported(fromSourceLocation key: SHA256Digest, sourceHash: SHA256Digest) async throws -> AssetID? {
        state.withLock { s in
            s.jobs.values.flatMap(\.items).first { $0.state == .imported && $0.sourceLocationKey == key && $0.sourceHash == sourceHash }?.assetID
        }
    }

    func hasFingerprintCandidate(byteLength: Int64, captureTime: Int64?) async throws -> Bool {
        state.withLock { s in s.assets.values.contains { $0.byteLength == byteLength && $0.captureTime == captureTime } }
    }

    func duplicateAsset(byteLength: Int64, captureTime: Int64?, sourceHash: SHA256Digest) async throws -> AssetID? {
        state.withLock { s in
            s.assets.filter { $0.value.byteLength == byteLength && $0.value.captureTime == captureTime && $0.value.sourceHash == sourceHash }
                .keys.min { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }
        }
    }

    func hasImportedSourceLocation(key: SHA256Digest) async throws -> Bool {
        state.withLock { s in s.jobs.values.flatMap(\.items).contains { $0.state == .imported && $0.sourceLocationKey == key } }
    }

    func completeImportJob(job: JobID, generation: Int64, importDefaults: ImportDefaultsParts?) async throws {
        try state.withLock { s in
            try guardJob(s, job, generation, [.running])
            guard !s.jobs[job]!.items.contains(where: { $0.state == .pending }) else { throw PhotoError(.invalidInput, safeDiagnostic: "pending") }
            s.jobs[job]!.state = .completed
            // Batch B1-H: the pending fact, with the completion (`notNeeded` when the job added no photo).
            if let importDefaults {
                let added = s.jobs[job]!.items.contains { $0.state == .imported && $0.detail != ImportOutcomeDetail.attachedSidecar }
                s.importDefaultsSteps[job] = (importDefaults, added ? .pending : .notNeeded)
            } else if let earlier = s.importDefaultsSteps[job], earlier.state == .pending {
                // Completed without asking (the preference is off at a retry): the earlier fact is settled.
                s.importDefaultsSteps[job] = (earlier.parts, .notNeeded)
            }
        }
    }

    /// Batch B1-H: the import-defaults facts recorded at completion.
    var importDefaultsSteps: [JobID: (parts: ImportDefaultsParts, state: ImportDefaultsStepState)] { state.withLock { $0.importDefaultsSteps } }

    static func record(_ outcome: SecondCopyOutcome, job: JobID, ordinal: Int64, in s: inout State) {
        guard let existing = s.secondCopies[job]?[ordinal] else { return }
        let state: ImportSecondCopyState
        switch outcome {
        case .verified: state = .verified
        case .failed: state = .failed
        }
        s.secondCopies[job]![ordinal] = SecondCopyReservation(outputRootID: existing.outputRootID, relativePath: existing.relativePath, state: state)
    }

    func cancelImportJob(_ c: ImportJobCommand) async throws -> ImportJobSummary {
        try state.withLock { s in
            guard let row = s.jobs[c.jobID] else { throw PhotoError(.invalidInput, safeDiagnostic: "no job") }
            if try command(&s, c.commandID, "import.cancel", Data(c.jobID.description.utf8)), !row.state.isTerminal {
                s.jobs[c.jobID]!.state = .cancelled
                s.jobs[c.jobID]!.generation += 1
                for index in s.jobs[c.jobID]!.items.indices where s.jobs[c.jobID]!.items[index].state == .pending {
                    s.jobs[c.jobID]!.items[index].state = .cancelled
                }
            }
            return summary(s, c.jobID)!
        }
    }

    func markInterruptedJobs(commandID: CommandID) async throws -> [JobID] {
        state.withLock { s in
            let active = s.jobs.filter { $0.value.state.isActive }.map(\.key)
            guard !active.isEmpty else { return [] }
            s.sequence += 1
            s.kinds.append("import.reconcile")
            for job in active {
                s.jobs[job]!.state = .interrupted
                s.jobs[job]!.generation += 1
            }
            return active
        }
    }

    func resumeImportJob(_ c: ImportJobCommand) async throws -> ImportJobSummary {
        try state.withLock { s in
            guard s.jobs[c.jobID]?.state == .interrupted else { throw PhotoError(.invalidInput, safeDiagnostic: "not interrupted") }
            _ = try command(&s, c.commandID, "import.resume", Data(c.jobID.description.utf8))
            s.jobs[c.jobID]!.generation += 1
            s.jobs[c.jobID]!.state = s.jobs[c.jobID]!.discoveryComplete ? .running : .discovering
            return summary(s, c.jobID)!
        }
    }

    func retryFailedItems(_ c: ImportJobCommand) async throws -> (summary: ImportJobSummary, retried: Int) {
        try state.withLock { s in
            guard s.jobs[c.jobID]?.state.isTerminal == true else { throw PhotoError(.invalidInput, safeDiagnostic: "not finished") }
            _ = try command(&s, c.commandID, "import.retryFailed", Data(c.jobID.description.utf8))
            var retried = 0
            for index in s.jobs[c.jobID]!.items.indices where s.jobs[c.jobID]!.items[index].state.isRetryable {
                s.jobs[c.jobID]!.items[index].state = .pending
                s.jobs[c.jobID]!.items[index].attempt += 1
                s.jobs[c.jobID]!.items[index].code = nil
                s.jobs[c.jobID]!.items[index].detail = nil
                retried += 1
            }
            if retried > 0 {
                s.jobs[c.jobID]!.state = .running
                s.jobs[c.jobID]!.generation += 1
            }
            return (summary(s, c.jobID)!, retried)
        }
    }

    func importJobSummary(job: JobID) async throws -> ImportJobSummary? { state.withLock { summary($0, job) } }
    func importJobIntent(job: JobID) async throws -> ImportJobIntent? { state.withLock { $0.jobs[job]?.intent } }
    func recentImportJobs(limit: Int) async throws -> [ImportJobSummary] {
        state.withLock { s in s.jobs.sorted { $0.value.enqueue > $1.value.enqueue }.prefix(limit).compactMap { summary(s, $0.key) } }
    }
    func importReportRows(job: JobID, limit: Int) async throws -> [ImportReportRow] {
        state.withLock { s in
            (s.jobs[job]?.items ?? []).filter { $0.state != .imported }.prefix(limit).map {
                ImportReportRow(ordinal: $0.ordinal, relativePath: $0.relativePath, fileClass: $0.fileClass, state: $0.state, outcomeCode: $0.code, outcomeDetail: $0.detail)
            }
        }
    }
    /// Runs before every `sourceRoot(id:)` read (SourceRootResolverTests: a busy catalog, a read
    /// that waits at a gate, the real store's "a cancelled task's read throws `cancelled`").
    let sourceRootHook = OSAllocatedUnfairLock<(@Sendable (SourceRootID) async throws -> Void)?>(initialState: nil)
    func sourceRoot(id: SourceRootID) async throws -> SourceRootRecord? {
        if let hook = sourceRootHook.withLock({ $0 }) { try await hook(id) }
        return state.withLock { $0.roots[id] }
    }
    func sourceRoots(role: SourceRootRole) async throws -> [SourceRootRecord] {
        state.withLock { s in s.roots.values.filter { $0.role == role }.sorted { $0.displayName < $1.displayName } }
    }
    var rootCount: Int { state.withLock { $0.roots.count } }
    /// Runs inside every `updateSourceRootBookmark`, before the write (SourceRootResolverTests: a
    /// refreshed bookmark's write that waits at a gate, or fails). The writes made are recorded.
    let bookmarkUpdateHook = OSAllocatedUnfairLock<(@Sendable (SourceRootID) async throws -> Void)?>(initialState: nil)
    let bookmarkUpdates = OSAllocatedUnfairLock<[Data]>(initialState: [])
    func updateSourceRootBookmark(id: SourceRootID, bookmark: Data) async throws {
        if let hook = bookmarkUpdateHook.withLock({ $0 }) { try await hook(id) }
        bookmarkUpdates.withLock { $0.append(bookmark) }
        state.withLock { s in
            guard let old = s.roots[id] else { return }
            s.roots[id] = SourceRootRecord(
                rootID: old.rootID, role: old.role, bookmark: bookmark, readOnly: old.readOnly, volumeUUID: old.volumeUUID,
                displayName: old.displayName
            )
        }
    }

    // Test inspection
    func items(_ job: JobID) -> [Item] { state.withLock { $0.jobs[job]?.items ?? [] } }
    var assetCount: Int { state.withLock { $0.assets.count } }
    var assets: [MemoryImportStore.Asset] { state.withLock { Array($0.assets.values) } }
    var commits: Int { state.withLock { $0.commits } }
    var commandKinds: [String] { state.withLock { $0.kinds } }
}

/// A writable schema-2 catalog store exposing the memory import store (S19d: and its import-options
/// side when the factory says so; without it the coordinator keeps S19d-1's interim companion rule).
final class ImportCatalogStore: CatalogStore {
    let summary: CatalogSummary
    let memory = MemoryImportStore()
    let withOptions: Bool
    init(summary: CatalogSummary, withOptions: Bool = false) {
        self.summary = summary
        self.withOptions = withOptions
    }
    /// Batch B1-H: an export store for the exported-file rule (D8); nil unless a test sets one.
    let exports = OSAllocatedUnfairLock<MemoryExportStore?>(initialState: nil)
    /// Review B1 majors 3 and 4: a Library store (the sync-mark op and the virtual copies of
    /// Synchronize Folder's apply); nil unless a test sets one.
    let library = OSAllocatedUnfairLock<FakeVariantStackStore?>(initialState: nil)
    var collectionStore: (any CollectionStore)? { library.withLock { $0 } }
    var variantStackStore: (any VariantStackStore)? { library.withLock { $0 } }
    var importStore: (any ImportStore)? { memory }
    var importOptionsStore: (any ImportOptionsStore)? { withOptions ? memory : nil }
    var exportStore: (any ExportStore)? { exports.withLock { $0 } }
    /// ADR-144 F1: a sidecar store (the S22b reads); nil unless a test sets one.
    let sidecars = OSAllocatedUnfairLock<(any SidecarReadStore)?>(initialState: nil)
    var sidecarStore: (any SidecarReadStore)? { sidecars.withLock { $0 } }
    func durabilityAudit() async throws -> CatalogDurabilityAudit {
        CatalogDurabilityAudit(connections: [], maximumReaderCount: 4, sqliteVersion: "fake", compileOptions: [])
    }
    func close() async throws {}
}

final class ImportStoreFactory: CatalogStoreFactory {
    let stores = OSAllocatedUnfairLock<[ImportCatalogStore]>(initialState: [])
    /// S19d: stores that also answer the import-options reads (schema 11 behavior).
    let withOptions: Bool

    init(withOptions: Bool = false) {
        self.withOptions = withOptions
    }

    func createCatalog(in paths: CatalogPackagePaths, catalogID: CatalogID, lease: any CatalogWriterLease) async throws -> any CatalogStore {
        let store = ImportCatalogStore(summary: CatalogSummary(
            catalogID: catalogID, displayName: paths.displayName, schemaVersion: try CatalogSchemaVersion(withOptions ? 11 : 2),
            committedSequence: .initial, mode: .writable
        ), withOptions: withOptions)
        stores.withLock { $0.append(store) }
        return store
    }

    func openCatalog(in paths: CatalogPackagePaths, request: CatalogOpenRequest, lease: (any CatalogWriterLease)?) async throws -> any CatalogStore {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "not used")
    }
}
