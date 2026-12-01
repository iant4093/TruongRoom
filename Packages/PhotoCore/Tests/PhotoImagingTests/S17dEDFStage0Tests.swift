import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
import PhotoParsers
@_spi(Testing) @testable import PhotoImaging

// =====================================================================================================================
// E-DF STAGE 0 (TestWork/plans-2026-10-17/E-DF-protocol.md §3.1; S17d, OP-DEFRINGE-1 v1). TEST-ONLY, OPT-IN.
//
// Skipped unless `TR_EDF_STAGE0_MANIFEST` names a JSON file
//     {"output": "<lab>/stage0", "gitCommit": "<sha>", "inputs": [{"id": "C1-47255", "path": "<file>", "role": "F-a"}, …]}
// For each input it stores the DEFRINGE STAGE INPUT (every graph node before the defringe slot: post-geometry, extended
// linear Rec.2020, Float32, no clamping) at render scale s = 1 and at the fast fit scale (s = 2560 / long edge), as
// 1024 × 1024 tiles of raw little-endian Float32 RGB (`tile_<tx>_<ty>.f32`, 12 B per pixel, row-major, top-left origin)
// with a `frame.json`. It computes NO defringe output: the recipe's defringe operation is identity and the graph is cut
// `before: .defringe`. Nothing of a real photo's defringe output is computed, stored or inspected here.
//
// The decode is the export renderer's (ExportRenderer.swift `renderForExport`): the engine's export inspection, the
// pending automatic CA resolved by `exportAutoCAValues` (the selected arm, computed on the As-Shot decode), the
// graph preflight, the provider's `fullResolutionImage` rendered whole-frame into an RGBA32Float surface through an
// ephemeral float32 provider context (`.fullFloat`, the 16-bit export precision of ADR-079), the export local context,
// then either full-width 512-row bands (no geometry node) or S16's 512 × 512 output tiles with the geometry map
// evaluated at each tile's centre (`GeometryExportTiling`), rendered through `exportGraphContext` (float32).
//
// The lens part is the import-defaults step's (`LensRulesBatch.lensPart`, mode `.importDefaults(lens: true)`), re-coded
// here because PhotoApplicationTests cannot reach PhotoImaging (deviation recorded in the lab's predeclared-stage0.md):
// no rule (no library), no confirmed candidates; a rendered file or a decoder that corrects its own lens gets Remove
// Chromatic Aberration only; otherwise the app's resolver (`LensProfileProvider`, the committed Lensfun database from
// `TR_LENS_DATABASE`) is asked for `.defaults`; an assignment is written with the switch on, plus Remove CA on (pending)
// for a photo holding no CA choice (`LensCADefaults.applied`). Everything else is the import baseline.
//
// `TR_EDF_STAGE0_M8` (report only, protocol §4 M8): a stored frame folder; the GPU defringe node at purple amount 20
// (default windows) and at 20/20 is timed on that full-resolution stage input in 512-row bands through the export graph
// context. Its output pixels are rendered into a GPU band texture and DISCARDED (never read back, saved or inspected).
// =====================================================================================================================

struct EDFStage0Failure: Error, CustomStringConvertible {
    let description: String
}

/// The run's manifest (written by the lab, never committed).
struct EDFStage0Manifest: Decodable {
    struct Input: Decodable {
        let id: String
        let path: String
        let role: String
    }

    let output: String
    let gitCommit: String?
    let inputs: [Input]
}

/// Samples this process's physical footprint every 20 ms (the peak per file) and enforces the watchdog.
final class EDFFootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak = 0
    private var running = true
    private var thread: Thread?

    init() {
        let thread = Thread { [weak self] in
            while let self, self.isRunning {
                let now = MetalRenderContext.physicalFootprint()
                self.lock.lock()
                self.peak = max(self.peak, now)
                self.lock.unlock()
                usleep(20_000)
            }
        }
        thread.qualityOfService = .utility
        self.thread = thread
        thread.start()
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// The peak since the last reset, and starts a new window at the current footprint.
    func takePeak() -> Int {
        let now = MetalRenderContext.physicalFootprint()
        lock.lock()
        defer { lock.unlock() }
        let value = max(peak, now)
        peak = now
        return value
    }

    func currentPeak() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return max(peak, MetalRenderContext.physicalFootprint())
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }
}

/// Protocol §1 watchdog: abort on free space < 15 GiB, footprint > 6 GiB or swap growth > 6 GiB.
struct EDFWatchdog {
    static let gib = 1 << 30
    let volume: URL
    let swapAtStart: Int64
    let sampler: EDFFootprintSampler

    static func swapUsed() -> Int64 {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return -1 }
        return Int64(usage.xsu_used)
    }

    static func freeBytes(_ url: URL) -> Int64 {
        var stats = statfs()
        guard statfs(url.path(percentEncoded: false), &stats) == 0 else { return -1 }
        return Int64(stats.f_bavail) * Int64(stats.f_bsize)
    }

    func check(_ place: String) throws {
        let free = Self.freeBytes(volume)
        if free >= 0, free < Int64(15 * Self.gib) {
            throw EDFStage0Failure(description: "WATCHDOG at \(place): free disk \(free) B < 15 GiB")
        }
        let footprint = sampler.currentPeak()
        if footprint > 6 * Self.gib {
            throw EDFStage0Failure(description: "WATCHDOG at \(place): footprint \(footprint) B > 6 GiB")
        }
        let swap = Self.swapUsed()
        if swap >= 0, swapAtStart >= 0, swap - swapAtStart > Int64(6 * Self.gib) {
            throw EDFStage0Failure(description: "WATCHDOG at \(place): swap grew by \(swap - swapAtStart) B > 6 GiB")
        }
    }

    var state: [String: Any] {
        ["freeDiskBytes": Self.freeBytes(volume), "swapUsedBytes": Self.swapUsed(), "swapAtStartBytes": swapAtStart,
         "footprintBytes": MetalRenderContext.physicalFootprint()]
    }
}

/// Collects a frame's rows and writes them as 1024 × 1024 tiles of Float32 RGB.
final class EDFTileWriter {
    static let tile = 1024
    let folder: URL
    let width: Int
    let height: Int
    /// 1024 rows × width × RGB Float32.
    private let strip: UnsafeMutablePointer<Float>
    private var stripTop = 0
    private(set) var tilesWritten = 0
    private(set) var bytesWritten = 0
    // Statistics of what was stored (not of any defringe output).
    private(set) var nonFinite = 0
    private(set) var negative = 0
    private(set) var alphaBelowOne = 0
    /// 1 where the stored pixel's alpha (the geometry node's coverage) is not 1: `alpha_not_one.u8`, written only when any.
    private var coverage: [UInt8]
    private(set) var alphaMinimum: Float = .infinity
    private(set) var alphaMaximum: Float = -.infinity
    private(set) var minimum: [Float] = [.infinity, .infinity, .infinity]
    private(set) var maximum: [Float] = [-.infinity, -.infinity, -.infinity]

    init(folder: URL, width: Int, height: Int) throws {
        self.folder = folder
        self.width = width
        self.height = height
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        coverage = [UInt8](repeating: 0, count: width * height)
        strip = .allocate(capacity: Self.tile * width * 3)
        strip.initialize(repeating: .nan, count: Self.tile * width * 3)
    }

    deinit { strip.deallocate() }

    /// RGBA Float32 rows `[top, top + rows)` and columns `[left, left + columns)` (top-down, `rowBytes` per row).
    func put(rgba: UnsafeRawPointer, rowBytes: Int, left: Int, top: Int, columns: Int, rows: Int) throws {
        precondition(top >= stripTop && top + rows <= stripTop + Self.tile, "rows outside the current strip")
        for row in 0..<rows {
            let source = (rgba + row * rowBytes).assumingMemoryBound(to: Float.self)
            let destination = strip + ((top - stripTop + row) * width + left) * 3
            for x in 0..<columns {
                let r = source[x * 4], g = source[x * 4 + 1], b = source[x * 4 + 2], a = source[x * 4 + 3]
                destination[x * 3] = r
                destination[x * 3 + 1] = g
                destination[x * 3 + 2] = b
                if !(r.isFinite && g.isFinite && b.isFinite) { nonFinite += 1 }
                if r < 0 || g < 0 || b < 0 { negative += 1 }
                alphaMinimum = min(alphaMinimum, a)
                alphaMaximum = max(alphaMaximum, a)
                if !(a == 1) {
                    alphaBelowOne += 1
                    coverage[(top + row) * width + left + x] = 1
                }
                if r.isFinite { minimum[0] = min(minimum[0], r); maximum[0] = max(maximum[0], r) }
                if g.isFinite { minimum[1] = min(minimum[1], g); maximum[1] = max(maximum[1], g) }
                if b.isFinite { minimum[2] = min(minimum[2], b); maximum[2] = max(maximum[2], b) }
            }
        }
    }

    /// Writes the strip's tiles once rows `[stripTop, end)` are complete, and starts the next strip.
    func flush(through end: Int) throws {
        let rows = end - stripTop
        guard rows > 0 else { return }
        let ty = stripTop / Self.tile
        var left = 0
        var tx = 0
        while left < width {
            let columns = min(Self.tile, width - left)
            var data = Data(count: columns * rows * 12)
            data.withUnsafeMutableBytes { raw in
                let out = raw.baseAddress!.assumingMemoryBound(to: Float.self)
                for row in 0..<rows {
                    (out + row * columns * 3).update(from: strip + (row * width + left) * 3, count: columns * 3)
                }
            }
            let url = folder.appending(path: "tile_\(tx)_\(ty).f32")
            try data.write(to: url, options: .atomic)
            tilesWritten += 1
            bytesWritten += data.count
            left += columns
            tx += 1
        }
        stripTop = end
        strip.update(repeating: .nan, count: Self.tile * width * 3)
    }

    /// Writes `alpha_not_one.u8` (width × height bytes, row-major, 1 where alpha ≠ 1) when any pixel's alpha is not 1.
    func writeCoverage() throws {
        guard alphaBelowOne > 0 else { return }
        try Data(coverage).write(to: folder.appending(path: "alpha_not_one.u8"), options: .atomic)
    }

    var statistics: [String: Any] {
        ["nonFinitePixels": nonFinite, "pixelsWithANegativeChannel": negative, "pixelsWithAlphaNotOne": alphaBelowOne,
         "alphaMinimum": Double(alphaMinimum), "alphaMaximum": Double(alphaMaximum),
         "channelMinimum": minimum.map(Double.init), "channelMaximum": maximum.map(Double.init),
         "tiles": tilesWritten, "bytes": bytesWritten]
    }
}

@Suite("S17d E-DF stage 0: defringe stage input at s = 1 and fit, stored as Float32 tiles (opt-in, lab only)", .serialized)
struct S17dEDFStage0Tests {
    static let manifestURL: URL? = ProcessInfo.processInfo.environment["TR_EDF_STAGE0_MANIFEST"].flatMap {
        $0.isEmpty ? nil : URL(fileURLWithPath: $0)
    }
    static let m8Frame: URL? = ProcessInfo.processInfo.environment["TR_EDF_STAGE0_M8"].flatMap {
        $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
    }
    static let enabled = manifestURL != nil && photoImagingMetallib != nil
    static let m8Enabled = m8Frame != nil && photoImagingMetallib != nil
    static let fitLongEdge = 2560

    static func sha256(_ url: URL) throws -> String {
        // PhotoParsers' digest (PhotoImagingTests may not import CryptoKit); the file is mapped, not copied.
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return data.withUnsafeBytes { ParserSHA256.digest($0) }.map { String(format: "%02x", $0) }.joined()
    }

    static func json(_ value: Double) -> Any { value.isFinite ? value : String(describing: value) }

    static func write(_ object: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    /// Renders `rect` (Core Image coordinates) of `image` as RGBA Float32 linear Rec.2020 into `pointer`; NaN first.
    static func render(_ image: CIImage, context: CIContext, rect: CGRect, into pointer: UnsafeMutableRawPointer, rowBytes: Int) {
        _ = pointer.initializeMemory(as: UInt32.self, repeating: 0x7FC0_0000, count: rowBytes / 4 * Int(rect.height))
        context.render(image, toBitmap: pointer, rowBytes: rowBytes, bounds: rect, format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
    }

    // MARK: The import-defaults lens part (LensRulesBatch.lensPart, re-coded; see the header)

    struct LensOutcome {
        var recipe: DevelopRecipe
        var record: [String: Any]
    }

    static func importDefaultsLens(
        _ baseline: DevelopRecipe, metadata: SourceImageMetadata, inspection: SourceInspection, resolver: LensProfileProvider
    ) async -> LensOutcome {
        // LensCADefaults.applied (PhotoApplication): Remove Chromatic Aberration on, pending, for a photo without a choice.
        let withCA = baseline.caAuto.isRecipeIdentity ? baseline.with(caAuto: .defaultForNewPhotos) : baseline
        // SourceDecoderPinResolver: a rendered source counts as corrected by its camera.
        let state = inspection.inspection.isRenderedSource ? LensCorrectionState(supported: true, enabled: true) : inspection.inspection.lensCorrection
        var record: [String: Any] = ["decoderLensCorrection": ["supported": state.supported, "enabled": state.enabled],
                                     "removeChromaticAberration": "on (pending; resolved by exportAutoCAValues)"]
        if baseline.providerConfig.isRendered {
            record["profile"] = "not assigned: lensRenderedFile"
            return LensOutcome(recipe: withCA, record: record)
        }
        if state.supported, state.enabled {
            record["profile"] = "not assigned: lensDecoderCorrects"
            return LensOutcome(recipe: withCA, record: record)
        }
        // DevelopSourceRecord.lensShot from the import's metadata (as LightroomImportPlanner.lensShot).
        let shot = LensShotIdentity(
            cameraMake: metadata.make, cameraModel: metadata.model, lensModel: metadata.lensModel, focalLength: metadata.focalLength,
            fNumber: metadata.fNumber, imageWidth: metadata.width, imageHeight: metadata.height
        )
        let result = await resolver.assignment(for: LensAssignmentRequest(
            shot: shot, orientation: ExifOrientation(normalizing: metadata.orientation), confirmedCandidateIDs: [], mode: .defaults
        ))
        switch result {
        case .assigned(let assignment, let step):
            record["profile"] = "assigned (step \(step))"
            record["profileKey"] = assignment.profile.key
            record["profileReference"] = String(describing: assignment.profile)
            record["profileResolved"] = assignment.resolved.map { String(describing: $0) } ?? "nil"
            record["profileShot"] = String(describing: assignment.shot)
            return LensOutcome(recipe: withCA.with(lensProfile: baseline.lensProfile.with(assignment, enable: true)), record: record)
        case .notAssigned(let reason):
            record["profile"] = "not assigned: lensNoProfile (\(reason))"
            return LensOutcome(recipe: withCA, record: record)
        case .unavailable(let error):
            record["profile"] = "not assigned: database unavailable (\(error))"
            return LensOutcome(recipe: withCA, record: record)
        }
    }

    // MARK: Stage 0

    @Test("E-DF stage 0: every manifest input's defringe stage input (s = 1 and fit) stored as Float32 tiles; inputs unchanged",
          .enabled(if: S17dEDFStage0Tests.enabled, "needs TR_EDF_STAGE0_MANIFEST and the kernel library (lab run only)"))
    func stage0() async throws {
        let manifestURL = try #require(Self.manifestURL)
        let manifest = try JSONDecoder().decode(EDFStage0Manifest.self, from: Data(contentsOf: manifestURL))
        let output = URL(fileURLWithPath: manifest.output, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let sampler = EDFFootprintSampler()
        defer { sampler.stop() }
        let watchdog = EDFWatchdog(volume: output, swapAtStart: EDFWatchdog.swapUsed(), sampler: sampler)
        try watchdog.check("start")
        let runStart = MetalRenderContext.now()
        let footprintAtStart = MetalRenderContext.physicalFootprint()

        let engine = try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                             digester: TestDigester(), diskCache: nil)
        defer { engine.shutdown() }
        let kernels = try #require(engine.kernels, "the kernel library loads")
        let context = engine.context
        let resources = try S17Lens.bundleLikeResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let resolver = LensProfileProvider(resources: resources)
        let databaseStatus = await resolver.databaseStatus()
        try #require(databaseStatus.isAvailable, "the committed Lensfun database loads: \(databaseStatus)")

        var rows: [[String: Any]] = []
        var failures: [String] = []
        for input in manifest.inputs {
            let fileStart = MetalRenderContext.now()
            _ = sampler.takePeak()
            let url = URL(fileURLWithPath: input.path)
            let folder = output.appending(path: input.id, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let shaBefore = try Self.sha256(url)
            var record: [String: Any] = ["id": input.id, "role": input.role, "inputSha256Before": shaBefore,
                                         "gitCommit": manifest.gitCommit ?? "unknown", "inputBytes": (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1]
            print("E-DF stage 0 \(input.id): start")
            do {
                try await Self.stageInput(input, url: url, folder: folder, sha: shaBefore, engine: engine, kernels: kernels, context: context,
                                          resolver: resolver, watchdog: watchdog, record: &record)
            } catch let failure as EDFStage0Failure where failure.description.hasPrefix("WATCHDOG") {
                record["status"] = "aborted"
                record["reason"] = failure.description
                try? Self.write(record, to: folder.appending(path: "frame.json"))
                throw failure
            } catch let excluded as EDFExcluded {
                record["status"] = "excluded"
                record["reason"] = excluded.reason
                print("E-DF stage 0 \(input.id): EXCLUDED (\(excluded.reason))")
            } catch {
                record["status"] = "failed"
                record["reason"] = String(describing: error)
                failures.append("\(input.id): \(error)")
                print("E-DF stage 0 \(input.id): FAILED \(error)")
            }
            context.exportGraphContext.clearCaches()
            context.graphContext.clearCaches()
            context.providerContext.clearCaches()
            let shaAfter = try Self.sha256(url)
            record["inputSha256After"] = shaAfter
            record["inputUnchanged"] = shaAfter == shaBefore
            if shaAfter != shaBefore { failures.append("\(input.id): input changed (\(shaBefore) -> \(shaAfter))") }
            record["peakFootprintBytes"] = sampler.takePeak()
            record["footprintAfterFileBytes"] = MetalRenderContext.physicalFootprint()
            record["lifetimeMaximumFootprintSoFarBytes"] = MetalRenderContext.lifetimeMaximumFootprint()
            record["fileSeconds"] = MetalRenderContext.now() - fileStart
            record["watchdog"] = watchdog.state
            try Self.write(record, to: folder.appending(path: "frame.json"))
            rows.append(record)
            print("E-DF stage 0 \(input.id): \(record["status"] ?? "?") in \(String(format: "%.1f", MetalRenderContext.now() - fileStart)) s, "
                  + "peak footprint \(record["peakFootprintBytes"] ?? 0) B")
            try Self.write(["files": rows, "note": "written after each file"], to: output.appending(path: "stage0-run.json"))
            try watchdog.check("after \(input.id)")
        }
        let summary: [String: Any] = [
            "files": rows, "seconds": MetalRenderContext.now() - runStart, "footprintAtStartBytes": footprintAtStart,
            "lifetimeMaximumFootprintBytes": MetalRenderContext.lifetimeMaximumFootprint(),
            "footprintTool": "proc_pid_rusage RUSAGE_INFO_V4 ri_phys_footprint sampled every 20 ms (per file) and ri_lifetime_max_phys_footprint (process)",
            "lensDatabase": String(describing: databaseStatus), "gitCommit": manifest.gitCommit ?? "unknown",
            "timing": "measured under shared load (ADR-081)", "failures": failures,
        ]
        try Self.write(summary, to: output.appending(path: "stage0-run.json"))
        #expect(failures.isEmpty, "\(failures)")
    }

    struct EDFExcluded: Error {
        let reason: String
    }

    static func stageInput(
        _ input: EDFStage0Manifest.Input, url: URL, folder: URL, sha: String, engine: DevelopRenderEngine, kernels: PhotoImagingKernels,
        context: MetalRenderContext, resolver: LensProfileProvider, watchdog: EDFWatchdog, record: inout [String: Any]
    ) async throws {
        guard case .photo(let metadata) = ImageIOMetadataReader().readMetadata(at: url) else {
            throw EDFExcluded(reason: "provider cannot decode (the import metadata reader reads no photo)")
        }
        record["camera"] = ["make": metadata.make ?? "nil", "model": metadata.model ?? "nil"]
        record["lensModel"] = metadata.lensModel ?? "nil"
        record["lensMake"] = metadata.lensMake ?? "nil"
        record["focalLength"] = metadata.focalLength.map { $0 as Any } ?? "nil"
        record["fNumber"] = metadata.fNumber.map { $0 as Any } ?? "nil"
        record["iso"] = metadata.iso.map { $0 as Any } ?? "nil"
        record["metadataSize"] = [metadata.width, metadata.height]
        record["exifOrientation"] = metadata.orientation
        let handle = RawSourceHandle(
            url: url, sourceHash: try SHA256Digest(hex: sha), orientation: ExifOrientation(normalizing: metadata.orientation),
            declaredWidth: metadata.width, declaredHeight: metadata.height, cameraModel: metadata.model
        )
        let inspection = try await engine.inspectForExport(handle)
        guard inspection.inspection.decodability.isDecodable, let config = inspection.config, let configHash = inspection.configHash else {
            throw EDFExcluded(reason: "provider cannot decode (\(inspection.inspection.decodability))")
        }
        record["providerID"] = config.providerID
        record["decoderVersion"] = config.decoderVersion
        record["defaultDecoderVersion"] = inspection.inspection.defaultDecoderVersion
        record["osRawIdentity"] = String(describing: OSRawIdentity.current)

        // The import baseline, then the import-defaults lens part.
        let baseline = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero)
        let lens = await importDefaultsLens(baseline, metadata: metadata, inspection: inspection, resolver: resolver)
        record["lens"] = lens.record
        let recipeValues = lens.recipe.values
        try LensCorrectionGuard.check(recipeValues, inspection: inspection.inspection)
        let caStart = MetalRenderContext.now()
        let values = try engine.exportAutoCAValues(recipeValues, source: handle, inspection: inspection, isCancelled: { false })
        record["caEstimateSeconds"] = MetalRenderContext.now() - caStart
        var ca: [String: Any] = ["caAuto": String(describing: values.caAuto)]
        if let estimate = engine.cachedAutoCAEstimate(for: handle) {
            ca["arm"] = estimate.arm.rawValue
            ca["status"] = String(describing: estimate.resolution.status)
            ca["c1R"] = estimate.resolution.c1R
            ca["c3R"] = estimate.resolution.c3R
            ca["c1B"] = estimate.resolution.c1B
            ca["c3B"] = estimate.resolution.c3B
            ca["confidentTiles"] = estimate.confidentTiles
            ca["residualRMS"] = estimate.residualRMS
            ca["estimateMilliseconds"] = estimate.milliseconds
        } else {
            ca["estimate"] = "none in the store"
        }
        record["removeChromaticAberration"] = ca
        try #require(values.defringe.isRenderIdentity, "the stage input recipe has no defringe operation")
        try DevelopGraph.preflight(values, kernels: kernels, kernelError: engine.kernelError, looks: nil)
        let nodes = DevelopGraph.compile(values).filter { $0.node != nil }.map { "\($0.slot)" }
        record["graphNodes"] = nodes
        record["graphVersion"] = DevelopGraph.version
        let clarity = try engine.exportClarity(values: values, source: handle, inspection: inspection, isCancelled: { false })
        try watchdog.check("\(input.id) before decode")

        // 1. Whole-frame provider render into an RGBA32Float surface (float32 provider context).
        guard let provider = engine.registry.provider(id: config.providerID) else {
            throw EDFExcluded(reason: "provider cannot decode (no provider registered for \(config.providerID))")
        }
        let decodeStart = MetalRenderContext.now()
        let full = try provider.fullResolutionImage(handle, config: config)
        let width = Int(full.extent.width), height = Int(full.extent.height)
        record["sourceSize"] = [width, height]
        var surface: (any MTLTexture)? = try context.makeFloatTexture(width: width, height: height)
        defer {
            _ = surface?.setPurgeableState(.empty)
            surface = nil
        }
        try autoreleasepool {
            try context.renderProviderFloat(full, into: surface!, context: context.makeEphemeralProviderContext(precision: .fullFloat))
        }
        record["providerSeconds"] = MetalRenderContext.now() - decodeStart
        record["footprintAfterProviderBytes"] = MetalRenderContext.physicalFootprint()
        try watchdog.check("\(input.id) after decode")

        // 2. The stage input at s = 1 (the export's bands or geometry tiles), cut before the defringe slot.
        let graphStart = MetalRenderContext.now()
        let local = try autoreleasepool {
            try engine.exportLocalContext(values: values, image: context.topDownImage(surface!), clarity: clarity, isCancelled: { false })
        }
        let plan = GeometryPlan(values: values, sourceWidth: width, sourceHeight: height)
        let frameWidth = plan.isRenderIdentity ? width : plan.outputWidth
        let frameHeight = plan.isRenderIdentity ? height : plan.outputHeight
        record["geometryNode"] = !plan.isRenderIdentity
        record["geometryPlanOpaque"] = plan.isOpaque
        let writer = try EDFTileWriter(folder: folder, width: frameWidth, height: frameHeight)
        let bandRows = ExportLimits.bandRows
        var renders = 0
        if plan.isRenderIdentity {
            let stage = try DevelopGraph.apply(
                values, to: context.topDownImage(surface!), execution: engine.configuration.exposureExecution, kernels: kernels, local: local,
                before: .defringe, frame: EffectsFrame.whole(imageWidth: width, imageHeight: height), storeGrainField: false, looks: nil
            )
            let rowBytes = width * 16
            let band = UnsafeMutableRawPointer.allocate(byteCount: rowBytes * bandRows, alignment: 64)
            defer { band.deallocate() }
            var row = 0
            while row < height {
                let rows = min(bandRows, height - row)
                try autoreleasepool {
                    Self.render(stage, context: context.exportGraphContext, rect: CGRect(x: 0, y: height - row - rows, width: width, height: rows),
                                into: band, rowBytes: rowBytes)
                    try writer.put(rgba: band, rowBytes: rowBytes, left: 0, top: row, columns: width, rows: rows)
                }
                renders += 1
                row += rows
                if row % EDFTileWriter.tile == 0 || row == height { try writer.flush(through: row) }
                try watchdog.check("\(input.id) band \(renders)")
            }
        } else {
            let sourceImage = context.topDownImage(surface!)
            let geometrySurface = GeometrySurface.whole(imageWidth: plan.sourceWidth, imageHeight: plan.sourceHeight)
            let tileBytes = GeometryExportTiling.tileSize * 16
            let tileBuffer = UnsafeMutableRawPointer.allocate(byteCount: tileBytes * bandRows, alignment: 64)
            defer { tileBuffer.deallocate() }
            for tiles in GeometryExportTiling.bands(outputWidth: frameWidth, outputHeight: frameHeight) {
                guard let first = tiles.first else { continue }
                for tile in tiles {
                    try autoreleasepool {
                        // The export's tile graph (exportGeometryTile) cut before the defringe slot, without the final compose.
                        let staged = try DevelopGraph.applyStages(
                            values, to: sourceImage, surface: geometrySurface, anchor: GeometryExportTiling.anchor(of: tile),
                            execution: engine.configuration.exposureExecution, kernels: kernels, local: local, before: .defringe,
                            storeGrainField: false, looks: nil
                        )
                        let rect = CGRect(x: tile.x, y: frameHeight - tile.maxY, width: tile.width, height: tile.height)
                        Self.render(staged.image, context: context.exportGraphContext, rect: rect, into: tileBuffer, rowBytes: tile.width * 16)
                        try writer.put(rgba: tileBuffer, rowBytes: tile.width * 16, left: tile.x, top: tile.y, columns: tile.width, rows: tile.height)
                    }
                    renders += 1
                }
                let end = first.y + first.height
                if end % EDFTileWriter.tile == 0 || end == frameHeight { try writer.flush(through: end) }
                try watchdog.check("\(input.id) band at row \(first.y)")
            }
        }
        record["stageSeconds"] = MetalRenderContext.now() - graphStart
        record["stageRenders"] = renders
        record["frame"] = [
            "width": frameWidth, "height": frameHeight, "tileSize": EDFTileWriter.tile, "tileNaming": "tile_<tx>_<ty>.f32 (tx column, ty row; origin top-left)",
            "pixelFormat": "raw little-endian Float32, 3 channels per pixel (R, G, B), row-major, 12 bytes per pixel; edge tiles smaller",
            "channelOrder": "RGB", "colourSpace": "extended linear Rec.2020 (D65), scene-referred, no clamping",
            "renderScale": 1.0, "renderPath": plan.isRenderIdentity
                ? "full-width \(bandRows)-row bands (no geometry node), exportGraphContext (float32)"
                : "S16 export tiles \(GeometryExportTiling.tileSize)x\(GeometryExportTiling.tileSize) in \(bandRows)-row bands, geometry map anchored at each tile centre, exportGraphContext (float32)",
            "graphCut": "DevelopGraph before: .defringe (stage input; no compose over the fill)",
            "providerPrecision": "fullFloat (RGBA32Float surface, ephemeral float32 provider context)",
            "statistics": writer.statistics,
            "coverageFile": "alpha_not_one.u8 (width x height bytes, 1 where the stage input's alpha is not 1; written only when any)",
        ] as [String: Any]
        try writer.writeCoverage()
        let fullFrameStatistics = writer.statistics
        record["fullFramePixelsWithAlphaNotOne"] = fullFrameStatistics["pixelsWithAlphaNotOne"] ?? 0
        try watchdog.check("\(input.id) after stage")
        _ = surface?.setPurgeableState(.empty)
        surface = nil
        context.exportGraphContext.clearCaches()

        // 3. The fast fit-scale stage input (report only): the fit surface (2560 px long edge) and Develop's half-float
        // graph context, the geometry map at the output centre (as the fit frame's `stagedGraph`).
        let fitStart = MetalRenderContext.now()
        try autoreleasepool {
            let lease = try provider.decodeFit(handle, config: config, configHash: configHash, longEdge: Self.fitLongEdge, ephemeralContext: true)
            let fitWidth = lease.descriptor.width, fitHeight = lease.descriptor.height
            let image = context.topDownImage(lease.texture)
            let staged = try DevelopGraph.applyStages(
                values, to: image,
                surface: GeometrySurface.whole(imageWidth: fitWidth, imageHeight: fitHeight, sourceWidth: width, sourceHeight: height), anchor: nil,
                execution: engine.configuration.exposureExecution, kernels: kernels, local: nil, before: .defringe,
                frame: EffectsFrame.whole(imageWidth: fitWidth, imageHeight: fitHeight, sourceWidth: width, sourceHeight: height),
                storeGrainField: false, looks: nil
            )
            let outWidth = staged.outputSize?.width ?? fitWidth, outHeight = staged.outputSize?.height ?? fitHeight
            let fitWriter = try EDFTileWriter(folder: folder.appending(path: "fit", directoryHint: .isDirectory), width: outWidth, height: outHeight)
            let rowBytes = outWidth * 16
            let band = UnsafeMutableRawPointer.allocate(byteCount: rowBytes * bandRows, alignment: 64)
            defer { band.deallocate() }
            var row = 0
            while row < outHeight {
                let rows = min(bandRows, outHeight - row)
                Self.render(staged.image, context: context.graphContext, rect: CGRect(x: 0, y: outHeight - row - rows, width: outWidth, height: rows),
                            into: band, rowBytes: rowBytes)
                try fitWriter.put(rgba: band, rowBytes: rowBytes, left: 0, top: row, columns: outWidth, rows: rows)
                row += rows
                if row % EDFTileWriter.tile == 0 || row == outHeight { try fitWriter.flush(through: row) }
            }
            try fitWriter.writeCoverage()
            record["fit"] = [
                "width": outWidth, "height": outHeight, "surfaceSize": [fitWidth, fitHeight], "tileSize": EDFTileWriter.tile,
                "renderScale": Double(max(fitWidth, fitHeight)) / Double(max(width, height)),
                "renderPath": "provider decodeFit(longEdge: \(Self.fitLongEdge), ephemeral context; RGBA16Float surface), graphContext (half-float intermediates), geometry map at the output centre",
                "graphCut": "DevelopGraph before: .defringe", "colourSpace": "extended linear Rec.2020 (D65), no clamping",
                "statistics": fitWriter.statistics, "seconds": MetalRenderContext.now() - fitStart,
            ] as [String: Any]
            _ = lease.texture.setPurgeableState(.empty)
        }
        context.graphContext.clearCaches()
        record["status"] = "stored"
    }

    // MARK: M8 (report only): the GPU defringe node's time on one stored full-resolution stage input

    @Test("E-DF M8 (report only): the GPU defringe node at purple 20 (defaults) and 20/20 on a stored s = 1 stage input; output discarded",
          .enabled(if: S17dEDFStage0Tests.m8Enabled, "needs TR_EDF_STAGE0_M8 and the kernel library (lab run only)"))
    func m8DefringeCost() throws {
        let folder = try #require(Self.m8Frame)
        let frameRecord = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "frame.json"))) as? [String: Any])
        let frame = try #require(frameRecord["frame"] as? [String: Any])
        let width = try #require(frame["width"] as? Int), height = try #require(frame["height"] as? Int)
        let tile = try #require(frame["tileSize"] as? Int)
        let engine = try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                             digester: TestDigester(), diskCache: nil)
        defer { engine.shutdown() }
        let kernels = try #require(engine.kernels)
        let context = engine.context
        let sampler = EDFFootprintSampler()
        defer { sampler.stop() }
        let footprintBeforeLoad = MetalRenderContext.physicalFootprint()

        // The stored stage input as an RGBA32Float shared texture (alpha 1).
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        let texture = try #require(context.device.makeTexture(descriptor: descriptor))
        defer { _ = texture.setPurgeableState(.empty) }
        var rgba = [Float](repeating: 1, count: tile * tile * 4)
        var ty = 0
        while ty * tile < height {
            var tx = 0
            while tx * tile < width {
                let columns = min(tile, width - tx * tile), rows = min(tile, height - ty * tile)
                let data = try Data(contentsOf: folder.appending(path: "tile_\(tx)_\(ty).f32"))
                try #require(data.count == columns * rows * 12, "tile \(tx),\(ty) size")
                data.withUnsafeBytes { raw in
                    let rgb = raw.bindMemory(to: Float.self)
                    for p in 0..<(columns * rows) {
                        rgba[p * 4] = rgb[p * 3]
                        rgba[p * 4 + 1] = rgb[p * 3 + 1]
                        rgba[p * 4 + 2] = rgb[p * 3 + 2]
                        rgba[p * 4 + 3] = 1
                    }
                }
                rgba.withUnsafeBytes { raw in
                    texture.replace(region: MTLRegionMake2D(tx * tile, ty * tile, columns, rows), mipmapLevel: 0,
                                    withBytes: raw.baseAddress!, bytesPerRow: columns * 16)
                }
                tx += 1
            }
            ty += 1
        }
        let input = context.topDownImage(texture)
        let effects = EffectsFrame.whole(imageWidth: width, imageHeight: height)
        let band = try context.makeFloatTexture(width: width, height: ExportLimits.bandRows)
        defer { _ = band.setPurgeableState(.empty) }
        let footprintAfterLoad = MetalRenderContext.physicalFootprint()

        /// Renders `image` in 512-row bands into the GPU band texture (never read back); wall seconds and footprint.
        func timeBands(_ image: CIImage) throws -> [String: Any] {
            _ = sampler.takePeak()
            let before = MetalRenderContext.physicalFootprint()
            let start = MetalRenderContext.now()
            var row = 0
            var bands = 0
            while row < height {
                let rows = min(ExportLimits.bandRows, height - row)
                try autoreleasepool {
                    try context.renderExportTile(image, outputHeight: height, tile: PixelRect(x: 0, y: row, width: width, height: rows), band: band,
                                                 colorSpace: ExportBandSpace(colorSpace: WorkingSpaces.linearRec2020, clamped: false))
                }
                row += rows
                bands += 1
            }
            let seconds = MetalRenderContext.now() - start
            let peak = sampler.takePeak()
            context.exportGraphContext.clearCaches()
            return ["seconds": seconds, "bands": bands, "footprintBeforeBytes": before, "peakFootprintBytes": peak,
                    "peakAboveBeforeBytes": peak - before]
        }

        var results: [String: Any] = [:]
        // Warm-up (kernel compilation and pipeline caches), not reported as a measurement.
        results["warmUpIdentity"] = try timeBands(input)
        results["warmUpPurple20"] = try timeBands(try DevelopGraph.applyDefringe(try DefringeValues(purpleAmount: 20), to: input, frame: effects, kernels: kernels))
        var runs: [[String: Any]] = []
        for repetition in 0..<3 {
            var identity = try timeBands(input)
            identity["case"] = "identity (stage input only, no defringe node)"
            identity["repetition"] = repetition
            var purple = try timeBands(try DevelopGraph.applyDefringe(try DefringeValues(purpleAmount: 20), to: input, frame: effects, kernels: kernels))
            purple["case"] = "purple 20, default windows (purple 30-70, green 40-60), green 0"
            purple["repetition"] = repetition
            var both = try timeBands(try DevelopGraph.applyDefringe(try DefringeValues(purpleAmount: 20, greenAmount: 20), to: input, frame: effects,
                                                                     kernels: kernels))
            both["case"] = "purple 20 and green 20, default windows"
            both["repetition"] = repetition
            runs += [identity, purple, both]
        }
        results["runs"] = runs
        results["frame"] = folder.lastPathComponent
        results["size"] = [width, height]
        results["megapixels"] = Double(width * height) / 1e6
        results["footprintBeforeLoadBytes"] = footprintBeforeLoad
        results["footprintAfterLoadBytes"] = footprintAfterLoad
        results["lifetimeMaximumFootprintBytes"] = MetalRenderContext.lifetimeMaximumFootprint()
        results["path"] = "stored s = 1 stage input in a shared RGBA32Float texture -> DevelopGraph.applyDefringe (scale 1) -> 512-row full-width bands via renderExportTile (exportGraphContext, float32, unclamped) into one GPU band texture; output never read back"
        results["timing"] = "measured under shared load (ADR-081); wall time per whole frame"
        results["outputPixels"] = "discarded: rendered into a GPU band texture that is never read, saved or inspected"
        try Self.write(results, to: folder.deletingLastPathComponent().appending(path: "M8-\(folder.lastPathComponent).json"))
        print("E-DF M8 \(folder.lastPathComponent): \(runs.map { "\($0["case"] ?? ""): \($0["seconds"] ?? "")" })")
    }
}
