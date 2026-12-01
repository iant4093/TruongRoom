import Foundation
import os
import PhotoContracts
import PhotoDomain

/// In-memory fakes for ExportCoordinator tests (S06 T8, T12; T6's file side). They implement the
/// same contracts with the semantics the brief specifies (generation CAS at the accept point,
/// exclusive renames, own-temporary cleanup); the real SQLite store, files and imaging are
/// covered by the PhotoCatalog/PhotoFiles/PhotoImaging suites and the S06 real-use scenarios.

// MARK: Gates

/// Pauses a fake at a named point until the test releases it (deterministic "mid-item" cancels).
final class Gates: @unchecked Sendable {
    private let condition = NSCondition()
    private var armed: Set<String> = []
    private var reached: Set<String> = []
    private var released: Set<String> = []

    func arm(_ label: String) {
        condition.lock()
        armed.insert(label)
        condition.unlock()
    }

    /// Called by a fake on a worker thread.
    func pass(_ label: String) {
        condition.lock()
        defer { condition.unlock() }
        guard armed.contains(label) else { return }
        armed.remove(label)
        reached.insert(label)
        condition.broadcast()
        while !released.contains(label) { condition.wait() }
    }

    func waitUntilReached(_ label: String, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !reached.contains(label) {
            if !condition.wait(until: deadline) { return false }
        }
        return true
    }

    func release(_ label: String) {
        condition.lock()
        released.insert(label)
        condition.broadcast()
        condition.unlock()
    }
}

// MARK: Imaging

/// A fake render service: one "heavy lease" at a time on its own thread; render produces a small
/// deterministic raster and calls the safe points the real path calls (SP2, SP3.0…).
final class FakeExportRenderer: ExportRenderService, @unchecked Sendable {
    struct State {
        var renders = 0
        var activeLeases = 0
        var maximumConcurrentLeases = 0
        var admissions: [ExportAdmission] = []
        var inspection: (decodable: Bool, decoder: String) = (true, "8")
        var timeline: [String] = []
        /// S21a: every render request (the raster depth and the output color encoding asked for).
        var requests: [ExportRenderRequest] = []
    }

    /// The harness's gates (one set shared by every fake, so a test arms "provider" or "band1").
    let gates: Gates
    let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "fake.heavy")

    init(gates: Gates = Gates()) { self.gates = gates }
    let bands = 3

    func inspectForExport(_ source: RawSourceHandle) async throws -> SourceInspection {
        let facts = state.withLock { $0.inspection }
        let raw = RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: facts.decodable ? [facts.decoder] : [], defaultDecoderVersion: facts.decoder,
            nativeWidth: source.declaredWidth, nativeHeight: source.declaredHeight, providerOrientation: 1, cameraModelListed: true, controls: [],
            lensCorrection: LensCorrectionState(supported: false, enabled: false),
            decodability: facts.decodable ? .decodable : .unsupported(.noDecoderVersion)
        )
        guard facts.decodable else {
            return SourceInspection(inspection: raw, config: nil, configHash: nil, declaredSizeMismatch: false, orientationMismatch: false)
        }
        let config = DecodeConfig(sourceHash: source.sourceHash, inspection: raw, decoderSelection: "providerDefault", osRawIdentity: "TEST",
                                  orientation: source.orientation.rawValue)
        return SourceInspection(inspection: raw, config: config, configHash: FakeDigester.digest(Data([1])), declaredSizeMismatch: false,
                                orientationMismatch: false)
    }

    func admitExport(_ descriptor: ExportItemDescriptor) -> ExportAdmission {
        state.withLock { state in state.admissions.isEmpty ? .admitted : state.admissions.removeFirst() }
    }

    func withExportLease<T: Sendable>(_ body: @escaping @Sendable (any ExportLeaseContext) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                // B1-A lease 10: a test arms "lease" to hold the item where the heavy lane would make it wait.
                gates.pass("lease")
                state.withLock { state in
                    state.activeLeases += 1
                    state.maximumConcurrentLeases = max(state.maximumConcurrentLeases, state.activeLeases)
                    state.timeline.append("lease+")
                }
                let result = Result { try body(FakeLease(renderer: self)) }
                state.withLock { state in
                    state.activeLeases -= 1
                    state.timeline.append("lease-")
                }
                continuation.resume(with: result)
            }
        }
    }

    func endExportAdmission() {}

    var renders: Int { state.withLock { $0.renders } }

    final class FakeLease: ExportLeaseContext, @unchecked Sendable {
        let renderer: FakeExportRenderer
        init(renderer: FakeExportRenderer) { self.renderer = renderer }

        func render(_ request: ExportRenderRequest, safePoint: (ExportSafePoint) throws -> Void) throws -> ExportRenderOutcome {
            renderer.state.withLock { state in
                state.renders += 1
                state.requests.append(request)
            }
            renderer.gates.pass("provider")
            try safePoint(.afterProviderRender)
            for band in 0..<renderer.bands {
                renderer.gates.pass("band\(band)")
                try safePoint(.betweenBands(band))
            }
            renderer.gates.pass("rendered")
            let oriented = request.source.orientation.orientedSize(width: request.source.declaredWidth, height: request.source.declaredHeight)
            // S21b: like the real output stage, the fake gives the size the request's settings ask
            // for (the oriented size at original size) and refuses a size that cannot be applied.
            // INT-1: as the real stage, from the frame after the recipe's geometry node.
            let source = ExportFrame.size(request.recipe.values, orientedWidth: oriented.width, orientedHeight: oriented.height)
            let size: OutputPixelSize
            switch request.resize.outputSize(sourceWidth: source.width, sourceHeight: source.height) {
            case .success(let planned): size = planned
            case .failure(let refusal): throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: refusal.message)
            }
            let stage = OutputStagePlan(sourceSize: source, outputSize: size, sharpening: request.sharpening.parameters,
                                        watermark: request.watermark != nil)
            // S21c: a fake mark record (the real one is WatermarkRenderer's), so the coordinator's
            // provenance path is exercised.
            let mark = request.watermark.map { input in
                WatermarkProvenance(kind: input.spec.kind.rawValue, specHash: input.specHash, assetSHA256: input.spec.image?.sha256,
                                    rect: [1, 2, 3, 4], layerRect: [0, 1, 5, 6], markSize: [3, 4], rotation: input.spec.rotation,
                                    opacity: input.spec.opacity, fontPostScriptName: input.spec.kind == .text ? "FakeFont" : nil, fontVersion: nil,
                                    fontPixels: nil, textCharacters: input.text?.count, scaledToFit: false, drawn: input.text?.isEmpty != true,
                                    warnings: [])
            }
            let raster = try OutputRaster.allocate(width: size.width, height: size.height, bitsPerSample: request.bitDepth,
                                                   colorEncoding: request.colorEncoding)
            // Deterministic content: the EV and the source hash shape the bytes.
            let seed = UInt8(truncatingIfNeeded: request.recipe.exposure.hundredths &+ Int(request.source.sourceHash.bytes[0]))
            for index in 0..<raster.byteCount { raster.bytes[index] = seed &+ UInt8(truncatingIfNeeded: index) }
            return ExportRenderOutcome(
                raster: raster, providerID: "apple.cirawfilter", decoderVersion: request.inspection.config?.decoderVersion ?? "?", graphVersion: 1,
                providerMilliseconds: 1, graphMilliseconds: 1, bands: renderer.bands, surfaceBytes: 0, footprintAfterProvider: 0,
                renderPrecision: request.renderPrecision, footprintAtStart: 0,
                outputStage: stage.isIdentity ? nil : stage, outputStageMilliseconds: stage.isIdentity ? [:] : ["transform": 1],
                watermark: mark
            )
        }

        var lifetimeMaximumFootprint: Int { 0 }
    }
}

/// Writes a recognizable header ("FAKE <format> <w>x<h> <depth>") plus the raster bytes (not a real
/// image format). S21a: any of the six formats; the settings are judged by ``ExportSettings/validate()``
/// like the real encoders, and the raster must be what the settings ask for.
struct FakeEncoder: ImageEncoder {
    let format: ExportFormat
    var log: EncoderLog?
    /// B1-J: the IPTC-IIM line the fake reports (the real JPEG and TIFF encoders compute theirs).
    var iptcNote: String?
    var formatID: String { format.rawValue }
    var identity: String { "fake.\(format.rawValue)" }
    var capabilities: EncoderCapabilities {
        EncoderCapabilities(bitDepths: Set(format.bitDepths), colorEncodings: [.icc], colorProfiles: [ExportSettings.srgbProfileID], alpha: false,
                            lossless: format.isAlwaysLossless, lossy: format.hasQuality, metadataContainers: [], writesOrientationBox: true,
                            maximumEffortAtFullResolution: nil, sinks: [.dataConsumer], metadataPolicies: Set(ExportMetadataPolicy.allCases))
    }

    func validate(_ settings: ExportSettings) throws(PhotoError) {
        guard settings.format == format else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "fake encoder refuses")
        }
        try settings.validate()
    }

    func estimate(width: Int, height: Int, settings: ExportSettings) -> (outputBytes: Int64, residentBytes: Int) {
        log?.appendEstimate(width: width, height: height)
        return (Int64(width * height * 3 * settings.rasterBitDepth / 8 + 64), 0)
    }

    func encode(_ raster: OutputRaster, metadata: OutputMetadata, settings: ExportSettings, sink: EncoderSink,
                isCancelled: @Sendable () -> Bool) throws -> EncodedFacts {
        try validate(settings)
        guard raster.bitsPerSample == settings.rasterBitDepth, raster.colorEncoding == settings.colorEncoding else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "the raster is not what the settings ask for")
        }
        if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "cancelled before encode") }
        guard case .consumer(let consumer) = sink else { throw PhotoError(.unsupportedOperation, safeDiagnostic: "consumer only") }
        log?.append(EncoderLog.Call(format: format, metadata: metadata, settings: settings, rasterBits: raster.bitsPerSample,
                                    rasterEncoding: raster.colorEncoding))
        let header = Data("FAKE \(format.rawValue) \(raster.width)x\(raster.height) \(settings.bitDepth)\n".utf8)
        _ = header.withUnsafeBytes { consumer.write($0) }
        _ = consumer.write(UnsafeRawBufferPointer(raster.bytes))
        if let error = consumer.firstError { throw error }
        return EncodedFacts(encoderIdentity: identity, chromaSubsampling: nil, milliseconds: 1, writtenFields: metadata.presentFieldNames,
                            colorTag: "fake-tag", effort: settings.effort, workerThreads: settings.effort == nil ? nil : 4, iptcNote: iptcNote)
    }
}

/// S21a: what each fake encode was handed (the metadata after the policy, the settings, the raster).
final class EncoderLog: @unchecked Sendable {
    struct Call: Sendable {
        let format: ExportFormat
        let metadata: OutputMetadata
        let settings: ExportSettings
        let rasterBits: Int
        let rasterEncoding: OutputColorEncoding
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    func append(_ call: Call) { lock.withLock { recorded.append(call) } }
    var calls: [Call] { lock.withLock { recorded } }
    /// S21b: the sizes the encoder was asked to estimate (the output size, after resize).
    private var estimated: [OutputPixelSize] = []
    func appendEstimate(width: Int, height: Int) { lock.withLock { estimated.append(OutputPixelSize(width: width, height: height)) } }
    var estimates: [OutputPixelSize] { lock.withLock { estimated } }
}

struct FakeEncoderRegistry: ImageEncoderRegistry {
    /// S06's two formats by default; S21a tests pass more, and name the formats this "build" lacks.
    var available: [ExportFormat] = [.jpeg, .tiff]
    var log: EncoderLog?
    var iptcNote: String?
    var formats: [ExportFormat] { available }
    func encoder(for format: ExportFormat) throws(PhotoError) -> any ImageEncoder {
        guard available.contains(format) else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: unavailableReason(for: format) ?? "no encoder")
        }
        return FakeEncoder(format: format, log: log, iptcNote: iptcNote)
    }
}

/// Parses the fake header back (the "independent reopen" of the fakes).
final class FakeInspector: ExportOutputInspector, @unchecked Sendable {
    let destination: MemoryDestination
    let gates: Gates
    init(destination: MemoryDestination, gates: Gates) {
        self.destination = destination
        self.gates = gates
    }

    func inspect(fileAt url: URL) throws -> OutputInspection {
        gates.pass("verify")
        guard let data = destination.data(url.path) else { throw PhotoError(.integrityFailure, safeDiagnostic: "missing") }
        let line = String(decoding: data.prefix { $0 != 0x0A }, as: UTF8.self)
        let parts = line.split(separator: " ")
        guard parts.count == 4, parts[0] == "FAKE", let format = ExportFormat(rawValue: String(parts[1])), let depth = Int(parts[3]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "bad header")
        }
        let size = parts[2].split(separator: "x").compactMap { Int($0) }
        guard size.count == 2 else { throw PhotoError(.integrityFailure, safeDiagnostic: "bad header") }
        return OutputInspection(
            typeIdentifier: format.typeIdentifier, width: size[0], height: size[1], bitsPerComponent: depth > 8 ? 16 : 8,
            componentCount: 3, hasAlpha: false, colorSpaceName: "kCGColorSpaceSRGB", iccSHA256: FakeDigester.digest(Data("icc".utf8)),
            orientation: 1, hasGPS: false, hasMakerNote: false, imageCount: 1, fullyDecoded: true, streamBitDepth: depth,
            streamChroma: format == .avif ? "4:2:0" : nil, containerColor: "fake-container", containerHasICC: true,
            containerColorSpecified: true, containerRotation: 0
        )
    }
}

struct FakeOutputMetadataReader: OutputMetadataReader {
    func read(sourceAt url: URL, policy: ExportMetadataPolicy, software: String) -> OutputMetadata { .requiredOnly(software: software) }
}

/// S21a: a reader that records the metadata choice it was asked with and answers like the real
/// one in shape (location and serial numbers only under All supported without "Exclude location").
final class RecordingMetadataReader: OutputMetadataReader, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ExportMetadataSettings] = []
    var asked: [ExportMetadataSettings] { lock.withLock { recorded } }

    func read(sourceAt url: URL, policy: ExportMetadataPolicy, software: String) -> OutputMetadata {
        read(sourceAt: url, settings: ExportMetadataSettings(policy: policy), software: software)
    }

    func read(sourceAt url: URL, settings: ExportMetadataSettings, software: String) -> OutputMetadata {
        lock.withLock { recorded.append(settings) }
        var metadata = OutputMetadata.requiredOnly(software: software)
        guard settings.policy != .requiredOnly else { return metadata }
        metadata.copyright = "© Fake"
        metadata.model = "Canon EOS R7"
        guard settings.policy == .allSupported else { return metadata }
        var extended = OutputExtendedMetadata()
        extended.bodySerialNumber = "FAKE-SERIAL"
        if settings.includesLocation { extended.location = OutputLocation(latitude: 1.5, longitude: 2.5, altitude: nil) }
        metadata.extended = extended
        return metadata
    }
}

// MARK: Destination

/// An in-memory destination folder tree with exclusive renames (case-insensitive like APFS),
/// injectable ENOSPC/flush/rename failures and gates.
final class MemoryDestination: OutputFileAccess, @unchecked Sendable {
    struct State {
        var files: [String: Data] = [:]
        var available: Int64 = 1 << 40
        var failWritesAfterBytes: Int?
        var failFlush: PhotoError?
        var renameUnsupported = false
        var failSync: PhotoError?
        var syncs = 0
        var promotions: [String] = []
        var removedTemporaries: [String] = []
        var timeline: [String] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let gates: Gates

    init(gates: Gates) { self.gates = gates }

    func data(_ path: String) -> Data? { state.withLock { $0.files[path] } }
    func put(_ path: String, _ data: Data) { state.withLock { $0.files[path] = data } }
    func names(in folder: String) -> [String] {
        state.withLock { state in
            state.files.keys.filter { ($0 as NSString).deletingLastPathComponent == folder }.map { ($0 as NSString).lastPathComponent }.sorted()
        }
    }

    func destinationFacts(_ folder: URL) throws -> OutputDestinationFacts {
        OutputDestinationFacts(displayName: folder.lastPathComponent, volumeUUID: "FAKE", fileSystem: "apfs", isLocal: true, isReadOnly: false,
                               availableBytes: state.withLock { $0.available }, capacityBytes: 1 << 41)
    }

    func isInside(_ folder: URL, package: URL) -> Bool { folder.path == package.path || folder.path.hasPrefix(package.path + "/") }

    func existingNames(in folder: URL, limit: Int) throws -> [String] { names(in: folder.path) }

    func createTemporary(in folder: URL, name: String) throws -> any OutputTemporaryFile {
        guard OutputNaming.isOwnPartialName(name) else { throw PhotoError(.invalidInput, safeDiagnostic: "not ours") }
        let path = folder.appending(path: name).path
        try state.withLock { state in
            guard state.files[path] == nil else { throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "EEXIST") }
            state.files[path] = Data()
        }
        return MemoryTemporary(destination: self, folder: folder, name: name)
    }

    func digestTemporary(_ temporary: any OutputTemporaryFile) throws -> (digest: SHA256Digest, bytes: Int64) {
        guard let data = data(temporary.url.path) else { throw PhotoError(.sourceUnavailable, safeDiagnostic: "gone") }
        return (FakeDigester.digest(data), Int64(data.count))
    }

    func flushAndClose(_ temporary: any OutputTemporaryFile) throws {
        state.withLock { $0.timeline.append("flush \(temporary.name)") }
        gates.pass("flush")
        if let error = state.withLock({ $0.failFlush }) { throw error }
        if let error = temporary.firstError { throw error }
    }

    func promote(_ temporary: any OutputTemporaryFile, to finalName: String) throws -> OutputPromotion {
        gates.pass("promote")
        return try rename(folder: temporary.folder.path, from: temporary.name, to: finalName)
    }

    func promoteLeftover(temporaryName: String, to finalName: String, in folder: URL) throws -> OutputPromotion {
        try rename(folder: folder.path, from: temporaryName, to: finalName)
    }

    private func rename(folder: String, from: String, to: String) throws -> OutputPromotion {
        guard !OutputNaming.isRefusedFinalName(to) else { throw PhotoError(.invalidInput, safeDiagnostic: "refused") }
        return state.withLock { state in
            if state.renameUnsupported { return .unsupported }
            let target = OutputNaming.collisionKey(to)
            let taken = state.files.keys.contains {
                ($0 as NSString).deletingLastPathComponent == folder && OutputNaming.collisionKey(($0 as NSString).lastPathComponent) == target
            }
            if taken { return .nameTaken }
            let source = folder + "/" + from
            guard let data = state.files.removeValue(forKey: source) else { return .unsupported }
            state.files[folder + "/" + to] = data
            state.promotions.append(to)
            state.timeline.append("promote \(to)")
            return .promoted
        }
    }

    func syncFolder(_ folder: URL) throws {
        try state.withLock { state in
            state.syncs += 1
            if let error = state.failSync { throw error }
        }
    }

    func discard(_ temporary: any OutputTemporaryFile) {
        let path = temporary.url.path
        state.withLock { state in
            if state.files.removeValue(forKey: path) != nil { state.removedTemporaries.append(temporary.name) }
        }
    }

    func removeOwnTemporaries(in folder: URL, tokens: Set<UUID>) throws -> Int {
        state.withLock { state in
            let doomed = state.files.keys.filter {
                ($0 as NSString).deletingLastPathComponent == folder.path
                    && OutputNaming.partialToken(($0 as NSString).lastPathComponent).map { tokens.contains($0.token) } == true
            }
            for path in doomed { state.files[path] = nil }
            return doomed.count
        }
    }

    func fileFacts(name: String, in folder: URL) throws -> (digest: SHA256Digest, bytes: Int64)? {
        data(folder.appending(path: name).path).map { (FakeDigester.digest($0), Int64($0.count)) }
    }

    var temporaries: [String] {
        state.withLock { Array($0.files.keys).filter { OutputNaming.isOwnPartialName(($0 as NSString).lastPathComponent) }.sorted() }
    }

    final class MemoryTemporary: OutputTemporaryFile, @unchecked Sendable {
        let destination: MemoryDestination
        let folder: URL
        let name: String
        private let errorBox = OSAllocatedUnfairLock<PhotoError?>(initialState: nil)

        init(destination: MemoryDestination, folder: URL, name: String) {
            self.destination = destination
            self.folder = folder
            self.name = name
        }

        var url: URL { folder.appending(path: name) }
        var firstError: PhotoError? { errorBox.withLock { $0 } }
        var bytesWritten: Int64 { Int64(destination.data(url.path)?.count ?? 0) }

        func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
            guard firstError == nil else { return false }
            let path = url.path
            let ok = destination.state.withLockUnchecked { state -> Bool in
                let current = state.files[path]?.count ?? 0
                if let limit = state.failWritesAfterBytes, current + bytes.count > limit { return false }
                state.files[path, default: Data()].append(contentsOf: bytes)
                return true
            }
            if !ok { errorBox.withLock { $0 = PhotoError(.diskFull, safeDiagnostic: "write export temporary failed: ENOSPC (28)") } }
            return ok
        }
    }
}

// MARK: Catalog

/// A faithful in-memory model of the PhotoCatalog export store (state and generation guards,
/// the accept-point CAS, reservations keyed by NFC + case folding, idempotent commands).
final class MemoryExportStore: ExportStore, DevelopQuery, @unchecked Sendable {
    struct Job {
        var intent: ExportJobIntent
        var state: ExportJobState
        var generation: Int64
        var sequence: Int64
        var errorCode: PhotoErrorCode?
        var retries = 0
        var items: [ExportItemRecord]
    }

    struct State {
        var jobs: [JobID: Job] = [:]
        var commands: [CommandID: Data] = [:]
        var roots: [OutputRootID: OutputRootRecord] = [:]
        var sequence: Int64 = 0
        var records: [VariantID: DevelopSourceRecord] = [:]
        var frozen: [RevisionID: FrozenRecipe] = [:]
        var commandKinds: [String] = []
        /// Injected: `beginExportJob` throws this (counted in `beginAttempts`).
        var failBegin: PhotoError?
        var beginAttempts = 0
        /// Injected: the next `failCancels` cancel commits throw `databaseFailure`.
        var failCancels = 0
        var cancelAttempts = 0
        /// S21a: the provenance bytes recorded at the accept point, by item ID (one job per test).
        var provenance: [Int64: Data] = [:]
        /// Batch B1-G: "same folder as original" grant rows by source root (their rows are in `roots` too).
        var grants: [SourceRootID: OutputRootRecord] = [:]
        /// Batch B1-G: every relocation asked for (item, new location), in order.
        var relocations: [(itemID: Int64, location: ExportOutputLocation)] = []
        /// S21e: the descriptive metadata of a revision (absent: the catalog sets nothing there).
        var descriptives: [RevisionID: FrozenDescriptive] = [:]
        /// S21e, injected: `frozenDescriptives` throws this (a damaged stored set).
        var failDescriptives: PhotoError?
        var descriptiveReads: [[FrozenRevisionKey]] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    /// Called at the start of every re-queueing command (retry, retry item, resume), outside the lock.
    let requeueObserver = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)
    private func observeRequeue(_ kind: String) { requeueObserver.withLock { $0 }?(kind) }
    let gates: Gates

    init(gates: Gates) { self.gates = gates }

    /// Batch B1-H (C21-16 test hook): the root-relative paths of files this catalog "exported".
    private let exportedPaths = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    func markExported(_ relativePath: String) { exportedPaths.withLock { _ = $0.insert(relativePath) } }
    func exportedOutputMatches(_ candidates: [ExportedFileCandidate]) async throws -> [Bool] {
        let marked = exportedPaths.withLock { $0 }
        return candidates.map { marked.contains($0.relativePath) }
    }

    // DevelopQuery
    func developSource(for variantID: VariantID) async throws -> DevelopSourceRecord? { state.withLock { $0.records[variantID] } }

    private func summary(_ id: JobID, _ job: Job) -> ExportJobSummary {
        var counts: [ExportItemState: Int] = [:]
        for item in job.items { counts[item.state, default: 0] += 1 }
        return ExportJobSummary(
            jobID: id, state: job.state, generation: job.generation, enqueueSequence: job.sequence, format: job.intent.format,
            destinationRootID: job.intent.destinationRootID, destinationName: job.intent.destinationName, targetCount: job.items.count,
            counts: ExportItemCounts(byState: counts), errorCode: job.errorCode, retryCount: job.retries
        )
    }

    private func requireJob(_ state: State, _ id: JobID) throws -> Job {
        guard let job = state.jobs[id] else { throw PhotoError(.invalidInput, safeDiagnostic: "no such export job") }
        return job
    }

    private static func reserved(_ state: State, root: OutputRootID, key: String, except: (JobID, Int64)?) -> Bool {
        for (jobID, job) in state.jobs {
            for item in job.items where item.outputRootID == root && [.pending, .promoting, .failed].contains(item.state) {
                if let except, except.0 == jobID, except.1 == item.itemID { continue }
                if OutputNaming.collisionKey(item.outputName) == key { return true }
            }
        }
        return false
    }

    private static func allocate(_ state: State, root: OutputRootID, stem: String, ext: String, occupied: Set<String>, assigned: Set<String>,
                                 after: Int?, except: (JobID, Int64)?) -> (String, Int?) {
        var n = (after ?? 0) + 1
        while true {
            let name = OutputNaming.candidate(stem: stem, suffix: n, fileExtension: ext)
            let key = OutputNaming.collisionKey(name)
            if !occupied.contains(key) && !assigned.contains(key) && !reserved(state, root: root, key: key, except: except) {
                return (name, n > 1 ? n : nil)
            }
            n += 1
        }
    }

    enum FactsChange { case keep, set(ExportOutputFacts), clear }

    private static func record(_ item: ExportItemRecord, state: ExportItemState? = nil, attempt: Int? = nil, name: String? = nil,
                               suffix: Int?? = nil, facts: FactsChange = .keep, code: String?? = nil, detail: String?? = nil,
                               root: OutputRootID? = nil) -> ExportItemRecord {
        var hash = item.outputHash
        var bytes = item.outputBytes
        var width = item.outputWidth
        var height = item.outputHeight
        switch facts {
        case .keep: break
        case .set(let new):
            hash = new.outputHash
            bytes = new.byteCount
            width = new.width
            height = new.height
        case .clear:
            hash = nil
            bytes = nil
            width = nil
            height = nil
        }
        return ExportItemRecord(
            jobID: item.jobID, itemID: item.itemID, itemToken: item.itemToken, variantID: item.variantID, revisionID: item.revisionID,
            recipeHash: item.recipeHash, sourceHash: item.sourceHash, dependencyHash: item.dependencyHash, configIndex: item.configIndex,
            settingsHash: item.settingsHash, outputRootID: root ?? item.outputRootID, outputName: name ?? item.outputName,
            nameSuffix: suffix ?? item.nameSuffix, state: state ?? item.state, attempt: attempt ?? item.attempt,
            outputHash: hash, outputBytes: bytes, outputWidth: width, outputHeight: height,
            outcomeCode: code ?? item.outcomeCode, outcomeDetail: detail ?? item.outcomeDetail
        )
    }

    func enqueueExport(_ request: ExportEnqueue) async throws -> ExportEnqueueResult {
        try state.withLock { state in
            if let recorded = state.commands[request.commandID] {
                guard recorded == request.intentBytes else { throw PhotoError(.invalidInput, safeDiagnostic: "command reused") }
                return ExportEnqueueResult(summary: summary(request.jobID, try requireJob(state, request.jobID)), replayed: true)
            }
            state.commands[request.commandID] = request.intentBytes
            state.commandKinds.append("export.enqueue")
            state.sequence += 1
            if let root = request.newRoot {
                state.roots[root.rootID] = OutputRootRecord(rootID: root.rootID, bookmark: root.bookmark, volumeUUID: root.volumeUUID,
                                                            displayName: root.displayName)
            }
            guard state.roots[request.rootID] != nil else { throw PhotoError(.invalidInput, safeDiagnostic: "no root") }
            var assigned: Set<String> = []
            var items: [ExportItemRecord] = []
            for (index, plan) in request.items.enumerated() {
                var name = OutputNaming.candidate(stem: plan.stem, suffix: 1, fileExtension: plan.fileExtension)
                var suffix: Int?
                if !plan.skipped {
                    (name, suffix) = Self.allocate(state, root: request.rootID, stem: plan.stem, ext: plan.fileExtension, occupied: request.occupiedKeys,
                                                   assigned: assigned, after: nil, except: nil)
                    assigned.insert(OutputNaming.collisionKey(name))
                }
                items.append(ExportItemRecord(
                    jobID: request.jobID, itemID: Int64(index), itemToken: plan.itemToken, variantID: plan.variantID, revisionID: plan.revisionID,
                    recipeHash: plan.recipeHash, sourceHash: plan.sourceHash, dependencyHash: plan.dependencyHash, configIndex: plan.configIndex,
                    settingsHash: plan.settingsHash, outputRootID: request.rootID, outputName: name, nameSuffix: suffix,
                    state: plan.skipped ? .skipped : .pending, attempt: 0, outputHash: nil, outputBytes: nil, outputWidth: nil, outputHeight: nil,
                    outcomeCode: nil, outcomeDetail: nil
                ))
            }
            let job = Job(intent: request.intent, state: .queued, generation: 0, sequence: state.sequence, items: items)
            state.jobs[request.jobID] = job
            return ExportEnqueueResult(summary: summary(request.jobID, job), replayed: false)
        }
    }

    func outputRoot(id: OutputRootID) async throws -> OutputRootRecord? { state.withLock { $0.roots[id] } }

    // Batch B1-G: "same folder as original" grants and the move of a pending item to its original's
    // present folder. This store keeps no subfolders, so only grant roots themselves are locations.
    func sourceFolderGrant(sourceRoot: SourceRootID) async throws -> OutputRootRecord? { state.withLock { $0.grants[sourceRoot] } }

    /// Records a grant row for `sourceRoot` whose folder is `path` (the fake bookmark is the path).
    @discardableResult
    func grant(_ sourceRoot: SourceRootID, path: String) -> OutputRootRecord {
        let record = OutputRootRecord(rootID: OutputRootID(), bookmark: Data(path.utf8), volumeUUID: "FAKE",
                                      displayName: (path as NSString).lastPathComponent, kind: .sourceFolder, sourceRootID: sourceRoot)
        state.withLock { state in
            state.grants[sourceRoot] = record
            state.roots[record.rootID] = record
        }
        return record
    }

    func relocateExportItem(
        job: JobID, generation: Int64, itemID: Int64, attempt: Int, location: ExportOutputLocation, occupied: ExportOccupiedNames
    ) async throws -> ExportItemRecord {
        try state.withLock { state in
            state.relocations.append((itemID, location))
            guard location.subpath == nil else { throw PhotoError(.unsupportedOperation, safeDiagnostic: "the memory store keeps no subfolders") }
            guard let current = state.jobs[job], current.state == .running, current.generation == generation,
                  let index = current.items.firstIndex(where: { $0.itemID == itemID }), current.items[index].state == .pending,
                  current.items[index].attempt == attempt
            else { throw PhotoError(.invalidInput, safeDiagnostic: "export item is not a pending item of this run") }
            guard state.roots[current.items[index].outputRootID]?.kind == .sourceFolder, state.roots[location.rootID]?.kind == .sourceFolder else {
                throw PhotoError(.invalidInput, safeDiagnostic: "only an item saved beside its original can follow it to another folder")
            }
            let item = current.items[index]
            let stem = (item.outputName as NSString).deletingPathExtension
            let base = item.nameSuffix.map { stem.hasSuffix("-\($0)") ? String(stem.dropLast("-\($0)".count)) : stem } ?? stem
            let (name, suffix) = Self.allocate(state, root: location.rootID, stem: base, ext: (item.outputName as NSString).pathExtension,
                                               occupied: occupied.keys(at: location), assigned: [], after: nil, except: (job, itemID))
            let moved = Self.record(item, name: name, suffix: .some(suffix), root: location.rootID)
            state.jobs[job]!.items[index] = moved
            return moved
        }
    }
    func updateOutputRootBookmark(id: OutputRootID, bookmark: Data) async throws {}
    func reservedOutputKeys(root: OutputRootID, keys: [String]) async throws -> Set<String> {
        state.withLock { state in Set(keys.filter { Self.reserved(state, root: root, key: $0, except: nil) }) }
    }

    func nextQueuedExportJob() async throws -> JobID? {
        state.withLock { state in state.jobs.filter { $0.value.state == .queued }.min { $0.value.sequence < $1.value.sequence }?.key }
    }

    func beginExportJob(_ job: JobID) async throws -> Int64 {
        try state.withLock { state in
            state.beginAttempts += 1
            if let error = state.failBegin { throw error }
            guard state.jobs[job]?.state == .queued else { throw PhotoError(.invalidInput, safeDiagnostic: "not queued") }
            state.jobs[job]?.state = .running
            return state.jobs[job]!.generation
        }
    }

    func exportJobState(_ job: JobID) async throws -> (state: ExportJobState, generation: Int64)? {
        state.withLock { $0.jobs[job].map { ($0.state, $0.generation) } }
    }

    func pendingExportItems(job: JobID, after itemID: Int64?, limit: Int) async throws -> [ExportItemRecord] {
        state.withLock { state in
            Array((state.jobs[job]?.items ?? []).filter { $0.state == .pending && $0.itemID > (itemID ?? -1) }.prefix(min(limit, 32)))
        }
    }

    func acceptExportOutput(job: JobID, generation: Int64, itemID: Int64, attempt: Int, facts: ExportOutputFacts) async throws -> Bool {
        gates.pass("accept")
        return state.withLock { state in
            guard let current = state.jobs[job], current.state == .running, current.generation == generation,
                  let index = current.items.firstIndex(where: { $0.itemID == itemID }), current.items[index].state == .pending,
                  current.items[index].attempt == attempt
            else { return false }
            state.jobs[job]!.items[index] = Self.record(current.items[index], state: .promoting, facts: .set(facts))
            state.provenance[itemID] = facts.provenance
            return true
        }
    }

    func reallocateExportName(job: JobID, itemID: Int64, occupiedKeys: Set<String>) async throws -> String {
        try state.withLock { state in
            guard let index = state.jobs[job]?.items.firstIndex(where: { $0.itemID == itemID }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "no item")
            }
            let item = state.jobs[job]!.items[index]
            let ext = (item.outputName as NSString).pathExtension
            var stem = (item.outputName as NSString).deletingPathExtension
            if let suffix = item.nameSuffix { stem = String(stem.dropLast("-\(suffix)".count)) }
            let (name, suffix) = Self.allocate(state, root: item.outputRootID, stem: stem, ext: ext,
                                               occupied: occupiedKeys.union([OutputNaming.collisionKey(item.outputName)]), assigned: [],
                                               after: item.nameSuffix ?? 1, except: (job, itemID))
            state.jobs[job]!.items[index] = Self.record(item, name: name, suffix: .some(suffix))
            return name
        }
    }

    func completeExportOutput(job: JobID, itemID: Int64, note: String?) async throws -> ExportItemRecord {
        try state.withLock { state in
            guard let index = state.jobs[job]?.items.firstIndex(where: { $0.itemID == itemID }), state.jobs[job]!.items[index].state == .promoting else {
                throw PhotoError(.invalidInput, safeDiagnostic: "not promoting")
            }
            state.jobs[job]!.items[index] = Self.record(state.jobs[job]!.items[index], state: .succeeded, detail: .some(note))
            return state.jobs[job]!.items[index]
        }
    }

    func failPromotingItem(job: JobID, itemID: Int64, code: PhotoErrorCode, detail: String) async throws {
        state.withLock { state in
            guard let index = state.jobs[job]?.items.firstIndex(where: { $0.itemID == itemID }), state.jobs[job]!.items[index].state == .promoting else { return }
            state.jobs[job]!.items[index] = Self.record(state.jobs[job]!.items[index], state: .failed, facts: .clear, code: .some(code.rawValue))
        }
    }

    func failExportItem(job: JobID, generation: Int64, itemID: Int64, attempt: Int, code: PhotoErrorCode, detail: String) async throws -> Bool {
        state.withLock { state in
            guard let current = state.jobs[job], current.state == .running, current.generation == generation,
                  let index = current.items.firstIndex(where: { $0.itemID == itemID }), current.items[index].state == .pending,
                  current.items[index].attempt == attempt
            else { return false }
            // As the real store (ExportJobStore.failExportItem): the item keeps its remedy text as outcome_detail.
            state.jobs[job]!.items[index] = Self.record(current.items[index], state: .failed, code: .some(code.rawValue), detail: .some(String(detail.prefix(512))))
            return true
        }
    }

    func stopExportJob(job: JobID, generation: Int64, code: PhotoErrorCode) async throws -> ExportJobSummary {
        try state.withLock { state in
            if state.jobs[job]?.state == .running, state.jobs[job]?.generation == generation {
                state.jobs[job]?.state = .failed
                state.jobs[job]?.errorCode = code
            }
            return summary(job, try requireJob(state, job))
        }
    }

    func completeExportJob(job: JobID, generation: Int64) async throws -> ExportJobSummary {
        try state.withLock { state in
            let current = try requireJob(state, job)
            guard !current.items.contains(where: { $0.state == .pending || $0.state == .promoting }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "open items")
            }
            if current.state == .running, current.generation == generation { state.jobs[job]?.state = .completed }
            return summary(job, try requireJob(state, job))
        }
    }

    private func close(_ command: ExportJobCommand, kind: String, allowed: Set<ExportJobState>) throws -> ExportJobSummary {
        try state.withLock { state in
            if state.commands[command.commandID] == nil {
                let current = try requireJob(state, command.jobID)
                if allowed.contains(current.state) {
                    state.commands[command.commandID] = Data(kind.utf8)
                    state.commandKinds.append(kind)
                    state.jobs[command.jobID]!.state = .cancelled
                    state.jobs[command.jobID]!.generation += 1
                    state.jobs[command.jobID]!.items = current.items.map { $0.state == .pending ? Self.record($0, state: .cancelled, code: .some("cancelled")) : $0 }
                }
            }
            return summary(command.jobID, try requireJob(state, command.jobID))
        }
    }

    func cancelExportJob(_ command: ExportJobCommand) async throws -> ExportJobSummary {
        gates.pass("cancel")
        let fail = state.withLock { state -> Bool in
            state.cancelAttempts += 1
            guard state.failCancels > 0 else { return false }
            state.failCancels -= 1
            return true
        }
        if fail { throw PhotoError(.databaseFailure, safeDiagnostic: "disk I/O error") }
        return try close(command, kind: "export.cancel", allowed: [.queued, .running, .interrupted, .failed])
    }

    func discardExportJob(_ command: ExportJobCommand) async throws -> ExportJobSummary {
        try close(command, kind: "export.discard", allowed: [.queued, .interrupted, .failed])
    }

    private static func reopen(_ state: State, _ item: ExportItemRecord, occupied: Set<String>) -> ExportItemRecord {
        let key = OutputNaming.collisionKey(item.outputName)
        var name = item.outputName
        var suffix = item.nameSuffix
        if occupied.contains(key) || reserved(state, root: item.outputRootID, key: key, except: (item.jobID, item.itemID)) {
            let ext = (item.outputName as NSString).pathExtension
            var stem = (item.outputName as NSString).deletingPathExtension
            if let s = item.nameSuffix { stem = String(stem.dropLast("-\(s)".count)) }
            (name, suffix) = allocate(state, root: item.outputRootID, stem: stem, ext: ext, occupied: occupied.union([key]), assigned: [],
                                      after: item.nameSuffix ?? 1, except: (item.jobID, item.itemID))
        }
        return record(item, state: .pending, attempt: item.attempt + 1, name: name, suffix: .some(suffix), code: .some(nil))
    }

    func retryExportJob(_ command: ExportJobCommand, occupiedKeys: Set<String>) async throws -> ExportJobSummary {
        observeRequeue("retry")
        return try state.withLock { state in
            let current = try requireJob(state, command.jobID)
            guard [.failed, .cancelled, .completed].contains(current.state) else { throw PhotoError(.invalidInput, safeDiagnostic: "not stopped") }
            state.commandKinds.append("export.retry")
            for index in current.items.indices where [.failed, .cancelled].contains(current.items[index].state) {
                state.jobs[command.jobID]!.items[index] = Self.reopen(state, state.jobs[command.jobID]!.items[index], occupied: occupiedKeys)
            }
            if state.jobs[command.jobID]!.items.contains(where: { $0.state == .pending }) {
                state.jobs[command.jobID]!.state = .queued
                state.jobs[command.jobID]!.generation += 1
                state.jobs[command.jobID]!.retries += 1
                state.jobs[command.jobID]!.errorCode = nil
            }
            return summary(command.jobID, try requireJob(state, command.jobID))
        }
    }

    func retryExportItem(_ command: ExportJobCommand, itemID: Int64, occupiedKeys: Set<String>) async throws -> ExportJobSummary {
        observeRequeue("retryItem")
        return try state.withLock { state in
            let current = try requireJob(state, command.jobID)
            guard let index = current.items.firstIndex(where: { $0.itemID == itemID && $0.state == .failed }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "not failed")
            }
            state.jobs[command.jobID]!.items[index] = Self.reopen(state, current.items[index], occupied: occupiedKeys)
            if [.failed, .cancelled, .completed].contains(current.state) {
                state.jobs[command.jobID]!.state = .queued
                state.jobs[command.jobID]!.generation += 1
                state.jobs[command.jobID]!.retries += 1
            }
            return summary(command.jobID, try requireJob(state, command.jobID))
        }
    }

    func markInterruptedExportJobs(commandID: CommandID) async throws -> [JobID] {
        state.withLock { state in
            let ids = state.jobs.filter { $0.value.state == .queued || $0.value.state == .running }.sorted { $0.value.sequence < $1.value.sequence }.map(\.key)
            for id in ids {
                state.jobs[id]!.state = .interrupted
                state.jobs[id]!.generation += 1
            }
            if !ids.isEmpty { state.commandKinds.append("export.reconcile") }
            return ids
        }
    }

    func resumeExportJob(_ command: ExportJobCommand) async throws -> ExportJobSummary {
        observeRequeue("resume")
        return try state.withLock { state in
            guard state.jobs[command.jobID]?.state == .interrupted else { throw PhotoError(.invalidInput, safeDiagnostic: "not interrupted") }
            state.jobs[command.jobID]!.state = .queued
            state.jobs[command.jobID]!.generation += 1
            state.commandKinds.append("export.resume")
            return summary(command.jobID, try requireJob(state, command.jobID))
        }
    }

    func promotingExportItems() async throws -> [ExportItemRecord] {
        state.withLock { state in state.jobs.values.flatMap { $0.items.filter { $0.state == .promoting } } }
    }

    func resolvePromotingItem(job: JobID, itemID: Int64, resolution: PromotingResolution) async throws {
        state.withLock { state in
            guard let index = state.jobs[job]?.items.firstIndex(where: { $0.itemID == itemID }), state.jobs[job]!.items[index].state == .promoting else { return }
            let item = state.jobs[job]!.items[index]
            switch resolution {
            case .succeeded: state.jobs[job]!.items[index] = Self.record(item, state: .succeeded)
            case .pending: state.jobs[job]!.items[index] = Self.record(item, state: .pending, attempt: item.attempt + 1, facts: .clear)
            }
        }
    }

    func exportJobSummary(job: JobID) async throws -> ExportJobSummary? {
        state.withLock { state in state.jobs[job].map { summary(job, $0) } }
    }

    func recentExportJobs(limit: Int) async throws -> [ExportJobSummary] {
        state.withLock { state in state.jobs.sorted { $0.value.sequence > $1.value.sequence }.prefix(limit).map { summary($0.key, $0.value) } }
    }

    func exportItems(job: JobID, after itemID: Int64?, limit: Int) async throws -> [ExportItemRecord] {
        state.withLock { state in Array((state.jobs[job]?.items ?? []).filter { $0.itemID > (itemID ?? -1) }.prefix(limit)) }
    }

    func exportJobIntent(job: JobID) async throws -> ExportJobIntent? { state.withLock { $0.jobs[job]?.intent } }

    func frozenRecipe(revisionID: RevisionID, variantID: VariantID) async throws -> FrozenRecipe? { state.withLock { $0.frozen[revisionID] } }

    /// S21e: like the catalog, a revision is answered only for the variant it belongs to.
    func frozenDescriptives(_ revisions: [FrozenRevisionKey]) async throws -> [FrozenDescriptive] {
        try state.withLock { state in
            state.descriptiveReads.append(revisions)
            if let failure = state.failDescriptives { throw failure }
            return revisions.compactMap { key in state.descriptives[key.revisionID].flatMap { $0.variantID == key.variantID ? $0 : nil } }
        }
    }

    // Test inspection
    func items(_ job: JobID) -> [ExportItemRecord] { state.withLock { $0.jobs[job]?.items ?? [] } }
    func job(_ id: JobID) -> Job? { state.withLock { $0.jobs[id] } }
}

/// A writable schema-6 catalog store exposing the memory export store and its develop query.
final class ExportCatalogStore: CatalogStore {
    let summary: CatalogSummary
    let memory: MemoryExportStore
    init(summary: CatalogSummary, memory: MemoryExportStore) {
        self.summary = summary
        self.memory = memory
    }
    var exportStore: (any ExportStore)? { memory }
    var developQuery: (any DevelopQuery)? { memory }
    func durabilityAudit() async throws -> CatalogDurabilityAudit {
        CatalogDurabilityAudit(connections: [], maximumReaderCount: 4, sqliteVersion: "fake", compileOptions: [])
    }
    func close() async throws {}
}

final class ExportStoreFactory: CatalogStoreFactory {
    let memory: MemoryExportStore
    init(memory: MemoryExportStore) { self.memory = memory }

    func createCatalog(in paths: CatalogPackagePaths, catalogID: CatalogID, lease: any CatalogWriterLease) async throws -> any CatalogStore {
        ExportCatalogStore(summary: CatalogSummary(
            catalogID: catalogID, displayName: paths.displayName, schemaVersion: try CatalogSchemaVersion(6), committedSequence: .initial,
            mode: .writable
        ), memory: memory)
    }

    func openCatalog(in paths: CatalogPackagePaths, request: CatalogOpenRequest, lease: (any CatalogWriterLease)?) async throws -> any CatalogStore {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "not used")
    }
}
