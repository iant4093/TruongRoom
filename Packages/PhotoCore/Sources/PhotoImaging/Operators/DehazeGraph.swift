import CoreGraphics
import CoreImage
import Foundation
import PhotoContracts
import PhotoDomain

/// One Dehaze render's request to ``DehazeProcessor`` (an argument of the processor kernel; equal requests give equal
/// pixels, so Core Image may reuse a result only for an equal request).
final class DehazeRequest: NSObject, @unchecked Sendable {
    let operation: DehazeOperator
    /// The input image's extent (the region of interest is clipped to it; its edges are mirrored).
    let extent: CGRect
    /// The local frame's extent (``LocalFilterFrame/extent``) and its top-left in the frame: Core Image point
    /// (x, y) is frame pixel (originX + x − frameExtent.minX, originY + frameExtent.maxY − y) (top-down rows). In the
    /// tiled export the input is a window placed inside the frame's extent.
    let frameExtent: CGRect
    let originX: Int
    let originY: Int
    let radius: Int

    init(operation: DehazeOperator, extent: CGRect, frameExtent: CGRect, originX: Int, originY: Int) {
        self.operation = operation
        self.extent = extent
        self.frameExtent = frameExtent
        self.originX = originX
        self.originY = originY
        radius = operation.dependencyRadius
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? DehazeRequest else { return false }
        return operation.values == other.operation.values && operation.analysis.id == other.operation.analysis.id
            && operation.frameWidth == other.operation.frameWidth && operation.frameHeight == other.operation.frameHeight
            && extent == other.extent && frameExtent == other.frameExtent && originX == other.originX && originY == other.originY
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(operation.values)
        hasher.combine(operation.analysis.id)
        hasher.combine(operation.frameWidth)
        hasher.combine(operation.frameHeight)
        hasher.combine(originX)
        hasher.combine(originY)
        return hasher.finalize()
    }
}

/// **The render path of `dehaze` v1** (ADR-130): the CPU Float64 operator (``DehazeOperator``) behind a Core Image
/// processor kernel, so preview and export run the same code in the one graph (orchestrator decision Q3: CPU,
/// banded; a later Metal port gets its own kernel version). The region of interest is the output rectangle widened by
/// the detail term's dependency radius and clipped to the working image, whose edges are mirrored (exact at the
/// frame's borders, as every local operator here). The output is computed in bands of ``bandRows`` rows, each from a
/// window of its rows ± the radius, so the transient memory is bounded by the band, not by the region.
final class DehazeProcessor: CIImageProcessorKernel {
    static let requestKey = "request"
    static let bandRows = 512
    /// Regions processed (diagnostics; tests check that the processor ran).
    static let regions = Protected(0)

    override class var outputFormat: CIFormat { .RGBAf }
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAf }
    override class var synchronizeInputs: Bool { true }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        guard let request = arguments?[requestKey] as? DehazeRequest else { return outputRect }
        let radius = CGFloat(request.radius)
        let widened = outputRect.insetBy(dx: -radius, dy: -radius).intersection(request.extent)
        return widened.isNull ? outputRect : widened
    }

    override class func process(with inputs: [any CIImageProcessorInput]?, arguments: [String: Any]?, output: any CIImageProcessorOutput) throws {
        guard let request = arguments?[requestKey] as? DehazeRequest, let input = inputs?.first else {
            throw PhotoError(.invalidInput, safeDiagnostic: "Dehaze was asked for without its request")
        }
        regions.withLock { $0 += 1 }
        let inRegion = input.region.integral, outRegion = output.region.integral
        let width = Int(inRegion.width), height = Int(inRegion.height)
        let outWidth = Int(outRegion.width), outHeight = Int(outRegion.height)
        guard width > 0, height > 0, outWidth > 0, outHeight > 0 else { return }
        // Buffers are top-down: row 0 is the region's top (maxY).
        let top = Int(inRegion.maxY - outRegion.maxY), left = Int(outRegion.minX - inRegion.minX)
        guard top >= 0, left >= 0, top + outHeight <= height, left + outWidth <= width else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the Dehaze input does not cover its output")
        }
        let originX = request.originX + Int(inRegion.minX - request.frameExtent.minX)
        let originY = request.originY + Int(request.frameExtent.maxY - inRegion.maxY)
        let radius = request.radius
        let inBytes = input.bytesPerRow, outBytes = output.bytesPerRow
        let inBase = input.baseAddress, outBase = output.baseAddress
        var bandStart = top
        while bandStart < top + outHeight {
            let bandEnd = min(bandStart + bandRows, top + outHeight)
            let low = max(0, bandStart - radius), high = min(height, bandEnd + radius)
            var window = [Double](repeating: 0, count: (high - low) * width * 3)
            for row in low..<high {
                let source = inBase.advanced(by: row * inBytes).assumingMemoryBound(to: Float.self)
                let base = (row - low) * width * 3
                for column in 0..<width {
                    window[base + 3 * column] = Double(source[4 * column])
                    window[base + 3 * column + 1] = Double(source[4 * column + 1])
                    window[base + 3 * column + 2] = Double(source[4 * column + 2])
                }
            }
            let result = try request.operation.apply(rgb: window, width: width, height: high - low, originX: originX, originY: originY + low,
                                                     rows: (bandStart - low)..<(bandEnd - low))
            for row in bandStart..<bandEnd {
                let source = inBase.advanced(by: row * inBytes).assumingMemoryBound(to: Float.self)
                let target = outBase.advanced(by: (row - top) * outBytes).assumingMemoryBound(to: Float.self)
                let resultBase = (row - bandStart) * width * 3
                for column in 0..<outWidth {
                    let from = resultBase + 3 * (left + column)
                    target[4 * column] = Float(result.rgb[from])
                    target[4 * column + 1] = Float(result.rgb[from + 1])
                    target[4 * column + 2] = Float(result.rgb[from + 2])
                    target[4 * column + 3] = source[4 * (left + column) + 3]
                }
            }
            bandStart = bandEnd
        }
    }
}

extension DevelopGraph {
    static let dehazeAnalysisMissing = "Dehaze needs its frame and the analysis fields of its own input"

    /// `dehaze` v1 on the slot input (after exposure, before detailBand: graph v3's declared slot; orchestrator
    /// decision Q2 for ADR-130). `local` gives the frame and the analysis fields (``LocalFilterContext/dehaze``),
    /// computed by the caller from the same slot input; without them the node refuses (`invalidInput`), so a caller
    /// can never render Dehaze with another photo's or another exposure's fields by leaving them out.
    static func applyDehaze(_ values: DehazeValues, to image: CIImage, local: LocalFilterContext?) throws(PhotoError) -> CIImage {
        guard let local, let analysis = local.dehaze else {
            throw PhotoError(.invalidInput, safeDiagnostic: dehazeAnalysisMissing)
        }
        guard !image.extent.isInfinite, !image.extent.isEmpty else {
            throw PhotoError(.invalidInput, safeDiagnostic: "Dehaze needs a working image with a finite extent")
        }
        let frame = local.frame
        let operation = try DehazeOperator(values, analysis: analysis, frameWidth: frame.frameWidth, frameHeight: frame.frameHeight)
        let request = DehazeRequest(operation: operation, extent: image.extent, frameExtent: frame.extent, originX: frame.originX,
                                    originY: frame.originY)
        do {
            return try DehazeProcessor.apply(withExtent: image.extent, inputs: [image], arguments: [DehazeProcessor.requestKey: request])
        } catch {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the Dehaze stage could not be applied")
        }
    }
}

// MARK: - Analysis fields (cache and engine)

/// The key of one Dehaze analysis: the **whole slot-input identity** (orchestrator, ADR-130 Q2 follow-up): the decode
/// configuration and the analyzed surface's size (the fit surface, as Clarity's), the analysis node version, the look,
/// the route-B vignetting, the exposure (Dehaze's fields are not exposure-equivariant: h moves with exposure) and the
/// operator version. Nothing after the slot is in it.
struct DehazeAnalysisKey: Hashable, Sendable {
    let configHash: SHA256Digest
    let surfaceWidth: Int
    let surfaceHeight: Int
    let analysisVersion: Int
    let look: SHA256Digest?
    let vignetting: String
    let exposureHundredths: Int
    let version: Int

    init(_ lease: SurfaceLease, values: DevelopValues) {
        configHash = lease.descriptor.sourceConfigHash
        surfaceWidth = lease.descriptor.width
        surfaceHeight = lease.descriptor.height
        analysisVersion = AnalysisNode.version
        look = values.cameraLook.look?.sha256
        vignetting = AnalysisNode.vignettingKey(values.lens, sourceWidth: lease.fullWidth, sourceHeight: lease.fullHeight)
        exposureHundredths = values.exposure.hundredths
        version = DehazeConstants.version
    }
}

/// The engine's Dehaze analyses: a 4-entry LRU (about 22 MB each at 1024×683: four Float64 planes) and counters.
/// Reconstructible.
final class DehazeAnalysisStore: Sendable {
    static let capacity = 4

    struct Counts: Sendable {
        var computed = 0
        var hits = 0
        var lastMilliseconds = 0.0
        var exportFitDecodes = 0
    }

    private struct State {
        var entries: [DehazeAnalysisKey: (analysis: DehazeAnalysis, lastUse: UInt64)] = [:]
        /// The last analysis of a source's settled surface per exposure: what a provider drag preview uses.
        var latestBySource: [SHA256Digest: (exposure: Int, analysis: DehazeAnalysis)] = [:]
        var tick: UInt64 = 0
        var counts = Counts()
    }

    private let state = Protected(State())

    func lookup(_ key: DehazeAnalysisKey) -> DehazeAnalysis? {
        state.withLock { state in
            guard var entry = state.entries[key] else { return nil }
            state.tick += 1
            state.counts.hits += 1
            entry.lastUse = state.tick
            state.entries[key] = entry
            return entry.analysis
        }
    }

    func insert(_ analysis: DehazeAnalysis, for key: DehazeAnalysisKey, milliseconds: Double) {
        state.withLock { state in
            state.tick += 1
            state.counts.computed += 1
            state.counts.lastMilliseconds = milliseconds
            state.entries[key] = (analysis, state.tick)
            while state.entries.count > Self.capacity, let oldest = state.entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                state.entries[oldest.key] = nil
            }
        }
    }

    func noteSource(_ sourceHash: SHA256Digest, exposure: Int, _ analysis: DehazeAnalysis) {
        state.withLock { state in
            if state.latestBySource.count >= 16 { state.latestBySource.removeAll() }
            state.latestBySource[sourceHash] = (exposure, analysis)
        }
    }

    func latest(for sourceHash: SHA256Digest, exposure: Int) -> DehazeAnalysis? {
        state.withLock { state in
            guard let entry = state.latestBySource[sourceHash], entry.exposure == exposure else { return nil }
            state.counts.hits += 1
            return entry.analysis
        }
    }

    func noteExportDecode() { state.withLock { $0.counts.exportFitDecodes += 1 } }

    func removeAll() {
        state.withLock { state in
            state.entries = [:]
            state.latestBySource = [:]
        }
    }

    var counts: Counts { state.withLock { $0.counts } }
}

/// **Where Dehaze's analysis fields come from** (as Clarity's coefficients, ``ClarityAnalysisStore``): the analysis
/// node's 1024-px image of the **fit** surface of the decode configuration, A3 = Look(Vig(A0)), times the recipe's
/// exposure gain — the dehaze slot's own input at analysis scale. Preview (fit, 100 %, drag previews, histogram,
/// samples) and export read the same fields; an export whose fit surface is not in memory decodes it on its own lease.
/// Declared approximation: the lab's I_a is the 1024-px area downsample of the full-resolution slot input; here it is
/// that of the fit surface (the provider's own downscale), shared by preview and export.
extension DevelopRenderEngine {
    func dehazeAnalysis(for lease: SurfaceLease, values: DevelopValues) async throws -> DehazeAnalysis {
        let key = DehazeAnalysisKey(lease, values: values)
        if let cached = dehazeAnalysisStore.lookup(key) { return cached }
        let started = MetalRenderContext.now()
        let lookTables = try values.cameraLook.look.map { reference in try cameraLooks.tables(for: reference) }
        let lens = values.lens
        let exposure = values.exposure
        let analysis: DehazeAnalysis = try await lane.run(priority: DecodePriority.activeFit.rawValue) { _ in
            let analyzed = ToneAnalysis.analysisInput(ToneAnalysis.make(surface: lease.texture), look: lookTables, vignetting: lens,
                                                      sourceWidth: lease.fullWidth, sourceHeight: lease.fullHeight)
            return DehazeAnalysis.make(tone: analyzed, exposure: exposure)
        }
        dehazeAnalysisStore.insert(analysis, for: key, milliseconds: (MetalRenderContext.now() - started) * 1000)
        return analysis
    }

    /// The fields a render of `values` on the whole surface `lease` needs (nil when Dehaze is 0).
    func dehazeIfNeeded(_ values: DevelopValues, lease: SurfaceLease) async throws -> DehazeAnalysis? {
        guard !values.dehaze.isRenderIdentity else { return nil }
        return try await dehazeAnalysis(for: lease, values: values)
    }

    /// The same without computing anything: `.some(nil)` when none is needed, nil when needed and not in the store.
    func cachedDehaze(_ values: DevelopValues, lease: SurfaceLease) -> DehazeAnalysis?? {
        guard !values.dehaze.isRenderIdentity else { return .some(nil) }
        guard let cached = dehazeAnalysisStore.lookup(DehazeAnalysisKey(lease, values: values)) else { return nil }
        return .some(cached)
    }

    /// The fields of one render request's input: the fit surface's for a fit or 100 % input (recorded as the source's
    /// latest), the source's latest at this exposure for a provider drag preview (its own surface only when none).
    func inputDehaze(_ request: RenderRequest, input: Input) async throws -> DehazeAnalysis? {
        guard !request.values.dehaze.isRenderIdentity else { return nil }
        if input.isFull { return try await fitDehazeIfNeeded(request) }
        let exposure = request.values.exposure.hundredths
        if input.isDragPreview {
            if let latest = dehazeAnalysisStore.latest(for: request.source.sourceHash, exposure: exposure) { return latest }
            return try await dehazeAnalysis(for: input.lease, values: request.values)
        }
        let analysis = try await dehazeAnalysis(for: input.lease, values: request.values)
        dehazeAnalysisStore.noteSource(request.source.sourceHash, exposure: exposure, analysis)
        return analysis
    }

    /// For a 100 % render: the fields of the fit surface of the request's decode configuration (nil when Dehaze is 0).
    func fitDehazeIfNeeded(_ request: RenderRequest) async throws -> DehazeAnalysis? {
        guard !request.values.dehaze.isRenderIdentity else { return nil }
        guard let fit = fitCache.lookup(fitKey(request.source, overrides: request.values.providerOverrides)) else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the fit surface is not materialized")
        }
        let analysis = try await dehazeAnalysis(for: fit.lease, values: request.values)
        dehazeAnalysisStore.noteSource(request.source.sourceHash, exposure: request.values.exposure.hundredths, analysis)
        return analysis
    }

    /// For an export (blocking; heavy lane only, inside the export lease): the fields of the fit surface of the
    /// export's resolved decode configuration (nil when Dehaze is 0), never of the full-resolution surface (which would
    /// differ from what Develop shows).
    func exportDehaze(values: DevelopValues, source: RawSourceHandle, inspection: SourceInspection,
                      isCancelled: @Sendable () -> Bool) throws -> DehazeAnalysis? {
        guard !values.dehaze.isRenderIdentity else { return nil }
        guard let config = inspection.config, let configHash = inspection.configHash else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        let started = MetalRenderContext.now()
        let lease: SurfaceLease
        if let fit = fitCache.lookup(Self.fitKey(source, configHash: configHash)) {
            lease = fit.lease
        } else {
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            guard let provider = registry.provider(id: config.providerID) else {
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider is registered for this decode configuration")
            }
            lease = try provider.decodeFit(source, config: config, configHash: configHash, longEdge: configuration.fitLongEdge,
                                           ephemeralContext: true)
            dehazeAnalysisStore.noteExportDecode()
        }
        let key = DehazeAnalysisKey(lease, values: values)
        if let cached = dehazeAnalysisStore.lookup(key) { return cached }
        let lookTables = try values.cameraLook.look.map { reference in try cameraLooks.tables(for: reference) }
        let analyzed = ToneAnalysis.analysisInput(ToneAnalysis.make(surface: lease.texture), look: lookTables, vignetting: values.lens,
                                                  sourceWidth: lease.fullWidth, sourceHeight: lease.fullHeight)
        let analysis = DehazeAnalysis.make(tone: analyzed, exposure: values.exposure)
        dehazeAnalysisStore.insert(analysis, for: key, milliseconds: (MetalRenderContext.now() - started) * 1000)
        return analysis
    }
}
