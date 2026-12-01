import Foundation
import Metal
import PhotoContracts
import PhotoDomain

/// The key of one decode's clarity coefficients (analysis node v2, kind `.clarity`): the decode
/// configuration hash and the size of the surface analyzed (the fit surface, or a drag-preview or
/// background-preview surface, each analyzed from itself), the node version and the constants.
/// Exposure, tone and every later operation are not in it: the coefficients are
/// exposure-equivariant (operator sheet 0.8), so they re-run only when the decode changes.
struct ClarityAnalysisKey: Hashable, Sendable {
    let configHash: SHA256Digest
    let surfaceWidth: Int
    let surfaceHeight: Int
    let analysisVersion: Int
    let constants: DetailBandConstants
    /// S18a (analysis node v3): the SHA-256 of the look the coefficients were computed after; nil
    /// for Apple native. The coefficients re-run when the look changes, never on exposure or tone.
    let look: SHA256Digest?
    /// The route-B vignetting part of the v3 key (batch B1-J: S17b's vignetting joined the analysis
    /// input; ``AnalysisNode/vignettingKey(_:sourceWidth:sourceHeight:)``).
    let vignetting: String

    init(_ lease: SurfaceLease, look: CameraLookReference?, lens: LensCorrectionValues? = nil, constants: DetailBandConstants = .current) {
        configHash = lease.descriptor.sourceConfigHash
        surfaceWidth = lease.descriptor.width
        surfaceHeight = lease.descriptor.height
        analysisVersion = AnalysisNode.version
        self.constants = constants
        self.look = look?.sha256
        vignetting = AnalysisNode.vignettingKey(lens, sourceWidth: lease.fullWidth, sourceHeight: lease.fullHeight)
    }
}

/// The engine's clarity analysis state: an 8-entry LRU (about 8 MB each at 1024×683: two Float32
/// planes) and evidence counters for the phase-2 cost measurement. Reconstructible.
final class ClarityAnalysisStore: Sendable {
    static let capacity = 8

    struct Counts: Sendable {
        var computed = 0
        var hits = 0
        var lastMilliseconds = 0.0
        /// Exports whose fit surface was not in memory, so the export decoded one to analyze it.
        var exportFitDecodes = 0
        var lastExportMilliseconds = 0.0
    }

    private struct State {
        var entries: [ClarityAnalysisKey: (coefficients: ClarityCoefficients, lastUse: UInt64)] = [:]
        /// The last coefficients computed for a source's settled (fit) surface: what a provider drag
        /// preview of that source uses (see `inputClarity`).
        var latestBySource: [SHA256Digest: ClarityCoefficients] = [:]
        var tick: UInt64 = 0
        var counts = Counts()
    }

    private let state = Protected(State())

    func lookup(_ key: ClarityAnalysisKey) -> ClarityCoefficients? {
        state.withLock { state in
            guard var entry = state.entries[key] else { return nil }
            state.tick += 1
            state.counts.hits += 1
            entry.lastUse = state.tick
            state.entries[key] = entry
            return entry.coefficients
        }
    }

    func insert(_ coefficients: ClarityCoefficients, for key: ClarityAnalysisKey, milliseconds: Double) {
        state.withLock { state in
            state.tick += 1
            state.counts.computed += 1
            state.counts.lastMilliseconds = milliseconds
            state.entries[key] = (coefficients, state.tick)
            while state.entries.count > Self.capacity, let oldest = state.entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                state.entries[oldest.key] = nil
            }
        }
    }

    func noteSource(_ sourceHash: SHA256Digest, _ coefficients: ClarityCoefficients) {
        state.withLock { state in
            if state.latestBySource.count >= 64 { state.latestBySource.removeAll() }
            state.latestBySource[sourceHash] = coefficients
        }
    }

    func latest(for sourceHash: SHA256Digest, constants: DetailBandConstants = .current) -> ClarityCoefficients? {
        state.withLock { state in
            guard let coefficients = state.latestBySource[sourceHash], coefficients.constantsVersion == constants.version else { return nil }
            state.counts.hits += 1
            return coefficients
        }
    }

    func noteExport(milliseconds: Double, decodedFit: Bool) {
        state.withLock { state in
            state.counts.lastExportMilliseconds = milliseconds
            if decodedFit { state.counts.exportFitDecodes += 1 }
        }
    }

    func removeAll() {
        state.withLock { state in
            state.entries = [:]
            state.latestBySource = [:]
        }
    }

    var counts: Counts { state.withLock { $0.counts } }
    var entryCount: Int { state.withLock { $0.entries.count } }
}

/// **Where Clarity's coefficients come from** (S14; operator sheet 0.8, S89 2.0.1):
/// - a fit render, a histogram, a sample and a background preview: the analysis of the surface
///   they render (the fit surface; a background preview's own decode);
/// - a provider drag preview (already a labeled approximation): the coefficients of the source's
///   last settled surface (a white balance or noise-reduction drag tick would otherwise recompute
///   the analysis on every tick); its own reduced surface only when the source has none yet;
/// - a 100 % render: the **fit** surface of the same decode configuration (the analysis is of the
///   fit-scale surface for preview and export alike);
/// - an export: the same fit surface's analysis; when the fit surface of that configuration is not
///   in memory, the export decodes it on its own lease, analyzes it and drops it (cost recorded:
///   `clarityExportFitDecodes`; phase 2 measures it).
///
/// The analysis runs on the heavy lane (CPU, Float64 accumulation), once per decode and surface
/// size; the render that first needs it waits for it (the previous frame stays on screen). It is
/// never computed for Texture alone, nor when Clarity is 0.
extension DevelopRenderEngine {
    /// The clarity coefficients of a whole CPU-readable surface: found in the store, else computed
    /// on the heavy lane.
    func clarityCoefficients(for lease: SurfaceLease, look: CameraLookReference?, lens: LensCorrectionValues? = nil) async throws -> ClarityCoefficients {
        let key = ClarityAnalysisKey(lease, look: look, lens: lens)
        if let cached = clarityAnalysis.lookup(key) { return cached }
        let started = MetalRenderContext.now()
        let constants = key.constants
        // S18a: the look's tables (the exact bytes the recipe names); a look this copy does not have
        // throws `missingProfile` here, before any analysis.
        let lookTables = try look.map { reference in try cameraLooks.tables(for: reference) }
        let coefficients: ClarityCoefficients = try await lane.run(priority: DecodePriority.activeFit.rawValue) { _ in
            let interval = Self.decodeSignposts.beginInterval("clarityAnalysis")
            defer { Self.decodeSignposts.endInterval("clarityAnalysis", interval) }
            // Analysis node v3: A3 = Look(Vig(A0)); with no look this is A0 itself (byte-identical to v2).
            let analyzed = ToneAnalysis.analysisInput(ToneAnalysis.make(surface: lease.texture), look: lookTables, vignetting: lens,
                                                      sourceWidth: lease.fullWidth, sourceHeight: lease.fullHeight)
            guard let clarity = AnalysisNode.make(analyzed, kinds: [.tone, .clarity], constants: constants).clarity else {
                throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the clarity analysis could not be computed")
            }
            return clarity
        }
        clarityAnalysis.insert(coefficients, for: key, milliseconds: (MetalRenderContext.now() - started) * 1000)
        return coefficients
    }

    /// The clarity coefficients of one render request's input (nil when Clarity is 0): the fit
    /// surface's for a fit or 100 % input (recorded as the source's latest), the source's latest for a
    /// provider drag preview (computed from the drag surface only when there is none).
    func inputClarity(_ request: RenderRequest, input: Input) async throws -> ClarityCoefficients? {
        guard request.values.detailBand.needsClarityAnalysis else { return nil }
        if input.isFull { return try await fitClarityIfNeeded(request) }
        if input.isDragPreview {
            if let latest = clarityAnalysis.latest(for: request.source.sourceHash) { return latest }
            return try await clarityCoefficients(for: input.lease, look: request.values.cameraLook.look, lens: request.values.lens)
        }
        let coefficients = try await clarityCoefficients(for: input.lease, look: request.values.cameraLook.look, lens: request.values.lens)
        clarityAnalysis.noteSource(request.source.sourceHash, coefficients)
        return coefficients
    }

    /// The clarity coefficients a render of `values` on `lease` needs (nil when Clarity is 0).
    func clarityIfNeeded(_ values: DevelopValues, lease: SurfaceLease) async throws -> ClarityCoefficients? {
        guard values.detailBand.needsClarityAnalysis else { return nil }
        return try await clarityCoefficients(for: lease, look: values.cameraLook.look, lens: values.lens)
    }

    /// The same without computing anything: `.some(nil)` when none is needed, nil when a needed
    /// set is not in the store (a caller that cannot wait then does not render).
    func cachedClarity(_ values: DevelopValues, lease: SurfaceLease) -> ClarityCoefficients?? {
        guard values.detailBand.needsClarityAnalysis else { return .some(nil) }
        guard let cached = clarityAnalysis.lookup(ClarityAnalysisKey(lease, look: values.cameraLook.look, lens: values.lens)) else { return nil }
        return .some(cached)
    }

    /// For a 100 % render: the coefficients of the fit surface of the request's decode
    /// configuration (nil when Clarity is 0). The fit surface must be materialized (it always is
    /// before a 100 % surface exists; if it was evicted, the render fails transiently and is asked
    /// again after the next materialization).
    func fitClarityIfNeeded(_ request: RenderRequest) async throws -> ClarityCoefficients? {
        guard request.values.detailBand.needsClarityAnalysis else { return nil }
        guard let fit = fitCache.lookup(fitKey(request.source, overrides: request.values.providerOverrides)) else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the fit surface is not materialized")
        }
        let coefficients = try await clarityCoefficients(for: fit.lease, look: request.values.cameraLook.look, lens: request.values.lens)
        clarityAnalysis.noteSource(request.source.sourceHash, coefficients)
        return coefficients
    }

    /// For an export (blocking; heavy lane only, inside the export lease): the coefficients of the
    /// fit surface of the export's resolved decode configuration (nil when Clarity is 0). Never an
    /// estimate, never the full-resolution surface's own analysis (which would differ from the one
    /// Develop shows).
    func exportClarity(values: DevelopValues, source: RawSourceHandle, inspection: SourceInspection,
                       isCancelled: @Sendable () -> Bool) throws -> ClarityCoefficients? {
        guard values.detailBand.needsClarityAnalysis else { return nil }
        guard let config = inspection.config, let configHash = inspection.configHash else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        let started = MetalRenderContext.now()
        let lease: SurfaceLease
        let decoded: Bool
        if let fit = fitCache.lookup(Self.fitKey(source, configHash: configHash)) {
            lease = fit.lease
            decoded = false
        } else {
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            // S19d-1: the provider that made this decode configuration (a rendered file's fit
            // surface comes from the rendered provider, never from the RAW adapter).
            guard let provider = registry.provider(id: config.providerID) else {
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider is registered for this decode configuration")
            }
            let interval = Self.decodeSignposts.beginInterval("clarityExportFitDecode")
            defer { Self.decodeSignposts.endInterval("clarityExportFitDecode", interval) }
            lease = try provider.decodeFit(source, config: config, configHash: configHash, longEdge: configuration.fitLongEdge,
                                           ephemeralContext: true)
            decoded = true
        }
        let key = ClarityAnalysisKey(lease, look: values.cameraLook.look, lens: values.lens)
        if let cached = clarityAnalysis.lookup(key) {
            clarityAnalysis.noteExport(milliseconds: (MetalRenderContext.now() - started) * 1000, decodedFit: decoded)
            return cached
        }
        // Analysis node v3: the same A3 = Look(Vig(A0)) as Develop's (preview and export agree by construction).
        let lookTables = try values.cameraLook.look.map { reference in try cameraLooks.tables(for: reference) }
        let analyzed = ToneAnalysis.analysisInput(ToneAnalysis.make(surface: lease.texture), look: lookTables, vignetting: values.lens,
                                                  sourceWidth: lease.fullWidth, sourceHeight: lease.fullHeight)
        guard let clarity = AnalysisNode.make(analyzed, kinds: [.tone, .clarity], constants: key.constants).clarity else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the clarity analysis could not be computed")
        }
        let milliseconds = (MetalRenderContext.now() - started) * 1000
        clarityAnalysis.insert(clarity, for: key, milliseconds: milliseconds)
        clarityAnalysis.noteExport(milliseconds: milliseconds, decodedFit: decoded)
        return clarity
    }
}
