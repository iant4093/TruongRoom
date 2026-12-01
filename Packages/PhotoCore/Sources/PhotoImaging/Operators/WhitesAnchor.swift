import Foundation
import Metal
import PhotoContracts
import PhotoDomain

/// The Whites anchor `a` of one render (ADR-144, basicTone version 2; declared approximation D-W1, ruling Q4): a
/// log2 luminance, resolved for the render's Exposure, Highlights, Shadows and Contrast from the analysis node's
/// ``WhitesAnchorBlocks``. It rides in ``LocalFilterContext/whitesAnchor`` to the T10 Whites stage, so every path that
/// renders the photo (fit, 100 %, every export tile, the Option-key views) reads the one scalar.
public struct WhitesAnchor: Sendable, Hashable {
    /// `a` (log2 units): numpy-linear p99 of `log2 max(Y_PP, 2⁻¹⁶)` over the blocks.
    public let value: Double
    /// The values it was resolved for (the T10 executor refuses a mismatch).
    public let exposureHundredths: Int
    public let highlights: Int
    public let shadows: Int
    public let contrast: Int
    /// Blocks of the grid (diagnostics).
    public let blockCount: Int

    public init(value: Double, exposureHundredths: Int, highlights: Int, shadows: Int, contrast: Int, blockCount: Int) {
        self.value = value
        self.exposureHundredths = exposureHundredths
        self.highlights = highlights
        self.shadows = shadows
        self.contrast = contrast
        self.blockCount = blockCount
    }
}

/// **The Whites anchor's blocks** (analysis kind ``AnalysisCoefficientKind/whitesAnchor``; PLAN §3.2, D-W1): the
/// analysis image (``ToneAnalysisImage``: 1024 px, after the look, before exposure) area-reduced to
/// ``longEdgeBlocks`` blocks on the long edge (short edge proportional, rounded; at most the analysis image's own size),
/// block means in Float64, kept as each block's ProPhoto Y (`M2020_XYZ50` row 1 · mean) and v1's Rec.2020 Y.
///
/// Per render, ``anchor(exposure:tone:)``: block × 2^EV; when any of Highlights, Shadows, Contrast ≠ 0, v1's
/// luminance map on the block means (`Y_PP · max(T(Y_c), 0)/Y_c + min(T(Y_c), 0)·Σ row₁`, `Y_c = max(Y₂₀₂₀, 2⁻²⁰)`;
/// declared: H/S/C on block means); `log2 max(Y_PP, 2⁻¹⁶)`; numpy-linear p99 over all blocks (no clip mask).
/// Declared and ignored: sceneStage, dehaze, detailBand (between exposure and basicTone), and the crop (the whole
/// oriented source, as the lab). Reconstructible, never authoritative; about 0.9 MB at 290 × 193.
public final class WhitesAnchorBlocks: Sendable {
    /// The block rule's version (part of the store key).
    public static let ruleVersion = 1
    public static let longEdgeBlocks = 290
    /// `log2` floor of the anchor (2⁻¹⁶).
    public static let logFloor = ProcessBump2Tables.WhitesBlacks.anchorFloor

    public let width: Int
    public let height: Int
    /// Per block, row-major from the top-left: `M2020_XYZ50` row 1 · mean RGB (the ProPhoto Y of T10).
    public let yProPhoto: [Double]
    /// Per block: v1's `0.2627 R + 0.6780 G + 0.0593 B` of the mean (the H/S/C map's luminance).
    public let yRec2020: [Double]
    /// A process-unique identity for the scalar cache (equal blocks computed twice simply miss once).
    let serial: UInt64

    init(width: Int, height: Int, yProPhoto: [Double], yRec2020: [Double]) {
        self.width = width
        self.height = height
        self.yProPhoto = yProPhoto
        self.yRec2020 = yRec2020
        serial = Self.serials.withLock { value in
            value += 1
            return value
        }
    }

    private static let serials = Protected<UInt64>(0)

    public var blockCount: Int { width * height }

    /// The block grid of an analysis image: `longEdgeBlocks` on the long edge (at most the image's own long edge),
    /// short edge `round(short · long′ / long)`, at least 1.
    public static func gridSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let long = max(width, height), short = min(width, height)
        let targetLong = min(longEdgeBlocks, long)
        let targetShort = max(1, Int((Double(short) * Double(targetLong) / Double(long)).rounded(.toNearestOrAwayFromZero)))
        return width >= height ? (targetLong, targetShort) : (targetShort, targetLong)
    }

    /// The blocks of an analysis image: area-weighted means (the analysis image's own rule, ``ToneAnalysis/span(from:to:limit:)``)
    /// accumulated in Float64.
    public static func make(_ analysis: ToneAnalysisImage) -> WhitesAnchorBlocks {
        let size = gridSize(width: analysis.width, height: analysis.height)
        let sx = Double(analysis.width) / Double(size.width)
        let sy = Double(analysis.height) / Double(size.height)
        let row = BasicToneT10.rec2020ToXYZ50[1]
        var yProPhoto = [Double](repeating: 0, count: size.width * size.height)
        var yRec2020 = [Double](repeating: 0, count: size.width * size.height)
        let columns = (0..<size.width).map { ToneAnalysis.span(from: Double($0) * sx, to: Double($0 + 1) * sx, limit: analysis.width) }
        for j in 0..<size.height {
            let rows = ToneAnalysis.span(from: Double(j) * sy, to: Double(j + 1) * sy, limit: analysis.height)
            for i in 0..<size.width {
                let column = columns[i]
                var sum = (0.0, 0.0, 0.0)
                var area = 0.0
                for (rowOffset, rowWeight) in rows.weights.enumerated() {
                    let base = (rows.first + rowOffset) * analysis.width
                    for (columnOffset, columnWeight) in column.weights.enumerated() {
                        let weight = rowWeight * columnWeight
                        let index = (base + column.first + columnOffset) * 3
                        sum.0 += weight * Double(analysis.rgb[index])
                        sum.1 += weight * Double(analysis.rgb[index + 1])
                        sum.2 += weight * Double(analysis.rgb[index + 2])
                        area += weight
                    }
                }
                let mean = (sum.0 / area, sum.1 / area, sum.2 / area)
                let block = j * size.width + i
                yProPhoto[block] = row[0] * mean.0 + row[1] * mean.1 + row[2] * mean.2
                yRec2020[block] = BasicToneCurve.luminance(mean.0, mean.1, mean.2)
            }
        }
        return WhitesAnchorBlocks(width: size.width, height: size.height, yProPhoto: yProPhoto, yRec2020: yRec2020)
    }

    /// `a` for these values (uncached; ``anchor(exposure:tone:)`` caches it).
    public func anchorValue(exposure: ExposureValue, highlights: Int, shadows: Int, contrast: Int) -> Double {
        let scale = exp2(exposure.ev)
        let curve: BasicToneCurve? = (highlights == 0 && shadows == 0 && contrast == 0)
            ? nil : try? BasicToneCurve(BasicToneValues(contrast: contrast, highlights: highlights, shadows: shadows, version: 1))
        let rowSum = BasicToneT10.rec2020ToXYZ50[1].reduce(0, +)
        var logs = [Double](repeating: 0, count: yProPhoto.count)
        for block in 0..<yProPhoto.count {
            var y = yProPhoto[block] * scale
            if let curve {
                let luminance = yRec2020[block] * scale
                let floored = luminance > BasicToneCurve.floor ? luminance : BasicToneCurve.floor
                let mapped = curve.luminanceMap(floored)
                y = y * (max(mapped, 0) / floored) + min(mapped, 0) * rowSum
            }
            logs[block] = log2(max(y, Self.logFloor))
        }
        return BasicToneT10.percentile99(logs)
    }

    /// The anchor of a render of `tone` (its Highlights, Shadows, Contrast) after `exposure`, cached by (these blocks,
    /// EV, H, S, C).
    public func anchor(exposure: ExposureValue, tone: BasicToneValues) -> WhitesAnchor {
        let key = WhitesAnchorScalarCache.Key(serial: serial, exposure: exposure.hundredths, highlights: tone.highlights,
                                              shadows: tone.shadows, contrast: tone.contrast)
        let value = WhitesAnchorScalarCache.shared.value(key) {
            anchorValue(exposure: exposure, highlights: tone.highlights, shadows: tone.shadows, contrast: tone.contrast)
        }
        return WhitesAnchor(value: value, exposureHundredths: exposure.hundredths, highlights: tone.highlights, shadows: tone.shadows,
                            contrast: tone.contrast, blockCount: blockCount)
    }

    /// Whether a render of these values has a T10 Whites stage (so needs the anchor).
    public static func isNeeded(_ values: DevelopValues) -> Bool {
        values.basicTone.version == 2 && values.basicTone.whites != 0
    }

    /// The anchor of `values` from these blocks (nil when no Whites stage needs one).
    public func anchor(for values: DevelopValues) -> WhitesAnchor? {
        Self.isNeeded(values) ? anchor(exposure: values.exposure, tone: values.basicTone) : nil
    }
}

/// The scalar anchors (a few bytes each): 64 entries, least recently used out.
final class WhitesAnchorScalarCache: Sendable {
    static let shared = WhitesAnchorScalarCache()
    static let capacity = 64

    struct Key: Hashable, Sendable {
        let serial: UInt64
        let exposure: Int
        let highlights: Int
        let shadows: Int
        let contrast: Int
    }

    private struct State {
        var entries: [Key: (value: Double, lastUse: UInt64)] = [:]
        var tick: UInt64 = 0
        var computed = 0
        var hits = 0
    }

    private let state = Protected(State())

    func value(_ key: Key, compute: () -> Double) -> Double {
        if let hit: Double = state.withLock({ state in
            guard var entry = state.entries[key] else { return nil }
            state.tick += 1
            state.hits += 1
            entry.lastUse = state.tick
            state.entries[key] = entry
            return entry.value
        }) {
            return hit
        }
        let value = compute()
        state.withLock { state in
            state.tick += 1
            state.computed += 1
            state.entries[key] = (value, state.tick)
            while state.entries.count > Self.capacity, let oldest = state.entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                state.entries[oldest.key] = nil
            }
        }
        return value
    }

    var counts: (entries: Int, computed: Int, hits: Int) {
        state.withLock { ($0.entries.count, $0.computed, $0.hits) }
    }
}

// MARK: - Engine: where the anchor's blocks come from

/// The key of one decode's Whites anchor blocks: the analysis key of Clarity's (decode configuration, surface size,
/// analysis node version, look, route-B vignetting) plus the block rule's version. Exposure and tone are not in it.
struct WhitesAnchorKey: Hashable, Sendable {
    let configHash: SHA256Digest
    let surfaceWidth: Int
    let surfaceHeight: Int
    let analysisVersion: Int
    let look: SHA256Digest?
    let vignetting: String
    let ruleVersion: Int

    init(_ lease: SurfaceLease, look: CameraLookReference?, lens: LensCorrectionValues? = nil) {
        configHash = lease.descriptor.sourceConfigHash
        surfaceWidth = lease.descriptor.width
        surfaceHeight = lease.descriptor.height
        analysisVersion = AnalysisNode.version
        self.look = look?.sha256
        vignetting = AnalysisNode.vignettingKey(lens, sourceWidth: lease.fullWidth, sourceHeight: lease.fullHeight)
        ruleVersion = WhitesAnchorBlocks.ruleVersion
    }
}

/// The engine's Whites anchor blocks: an 8-entry LRU (about 0.9 MB each) and the source's latest settled blocks (what
/// a provider drag preview uses, as Clarity's). Reconstructible.
final class WhitesAnchorStore: Sendable {
    static let capacity = 8

    struct Counts: Sendable {
        var computed = 0
        var hits = 0
        var exportFitDecodes = 0
    }

    private struct State {
        var entries: [WhitesAnchorKey: (blocks: WhitesAnchorBlocks, lastUse: UInt64)] = [:]
        var latestBySource: [SHA256Digest: WhitesAnchorBlocks] = [:]
        var tick: UInt64 = 0
        var counts = Counts()
    }

    private let state = Protected(State())

    func lookup(_ key: WhitesAnchorKey) -> WhitesAnchorBlocks? {
        state.withLock { state in
            guard var entry = state.entries[key] else { return nil }
            state.tick += 1
            state.counts.hits += 1
            entry.lastUse = state.tick
            state.entries[key] = entry
            return entry.blocks
        }
    }

    func insert(_ blocks: WhitesAnchorBlocks, for key: WhitesAnchorKey) {
        state.withLock { state in
            state.tick += 1
            state.counts.computed += 1
            state.entries[key] = (blocks, state.tick)
            while state.entries.count > Self.capacity, let oldest = state.entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                state.entries[oldest.key] = nil
            }
        }
    }

    func noteSource(_ sourceHash: SHA256Digest, _ blocks: WhitesAnchorBlocks) {
        state.withLock { state in
            if state.latestBySource.count >= 64 { state.latestBySource.removeAll() }
            state.latestBySource[sourceHash] = blocks
        }
    }

    func latest(for sourceHash: SHA256Digest) -> WhitesAnchorBlocks? {
        state.withLock { $0.latestBySource[sourceHash] }
    }

    func noteExportDecode() {
        state.withLock { $0.counts.exportFitDecodes += 1 }
    }

    func removeAll() {
        state.withLock { state in
            state.entries = [:]
            state.latestBySource = [:]
        }
    }

    var counts: Counts { state.withLock { $0.counts } }
}

/// **Where the Whites anchor comes from** (ADR-144; the same route as Clarity's analysis, ``ClarityAnalysisStore``):
/// - a fit render, a histogram, a sample, a background preview: the analysis of the surface they render;
/// - a provider drag preview: the blocks of the source's last settled surface (its own surface only when none);
/// - a 100 % render: the **fit** surface of the same decode configuration;
/// - an export (every tile): the same fit surface's analysis, decoded on the export's lease when not in memory.
/// Rendered (non-RAW) sources take the same route: their fit surface comes from the rendered provider and is
/// analysed the same way (``ToneAnalysis/make(surface:)``), so no other fallback exists.
/// Computed only when a version-2 Whites value ≠ 0 is present, on the heavy lane; the scalar per render values is
/// ``WhitesAnchorBlocks/anchor(for:)``.
extension DevelopRenderEngine {
    /// The blocks of a whole CPU-readable surface: found in the store, else computed on the heavy lane from the
    /// analysis node's input A3 = Look(Vig(A0)).
    func whitesAnchorBlocks(for lease: SurfaceLease, look: CameraLookReference?, lens: LensCorrectionValues? = nil) async throws
        -> WhitesAnchorBlocks {
        let key = WhitesAnchorKey(lease, look: look, lens: lens)
        if let cached = whitesAnchors.lookup(key) { return cached }
        let lookTables = try look.map { reference in try cameraLooks.tables(for: reference) }
        let blocks: WhitesAnchorBlocks = try await lane.run(priority: DecodePriority.activeFit.rawValue) { _ in
            let interval = Self.decodeSignposts.beginInterval("whitesAnchor")
            defer { Self.decodeSignposts.endInterval("whitesAnchor", interval) }
            return try Self.whitesAnchorBlocks(surface: lease, lookTables: lookTables, lens: lens)
        }
        whitesAnchors.insert(blocks, for: key)
        return blocks
    }

    /// The analysis node's `.whitesAnchor` kind of one surface (A3 = Look(Vig(A0)), as Clarity's).
    static func whitesAnchorBlocks(surface lease: SurfaceLease, lookTables: CameraLookTables?, lens: LensCorrectionValues?) throws
        -> WhitesAnchorBlocks {
        let analyzed = ToneAnalysis.analysisInput(ToneAnalysis.make(surface: lease.texture), look: lookTables, vignetting: lens,
                                                  sourceWidth: lease.fullWidth, sourceHeight: lease.fullHeight)
        guard let blocks = AnalysisNode.make(analyzed, kinds: [.tone, .whitesAnchor]).whitesAnchor else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the Whites anchor could not be computed")
        }
        return blocks
    }

    /// The anchor of one render request's input (nil when no Whites stage needs it): the fit surface's for a fit or
    /// 100 % input (recorded as the source's latest), the source's latest for a provider drag preview.
    func inputWhitesAnchor(_ request: RenderRequest, input: Input) async throws -> WhitesAnchor? {
        guard WhitesAnchorBlocks.isNeeded(request.values) else { return nil }
        if input.isFull { return try await fitWhitesAnchorIfNeeded(request) }
        if input.isDragPreview {
            if let latest = whitesAnchors.latest(for: request.source.sourceHash) { return latest.anchor(for: request.values) }
            return try await whitesAnchorBlocks(for: input.lease, look: request.values.cameraLook.look, lens: request.values.lens)
                .anchor(for: request.values)
        }
        let blocks = try await whitesAnchorBlocks(for: input.lease, look: request.values.cameraLook.look, lens: request.values.lens)
        whitesAnchors.noteSource(request.source.sourceHash, blocks)
        return blocks.anchor(for: request.values)
    }

    /// The anchor a render of `values` on `lease` needs (nil when none).
    func whitesAnchorIfNeeded(_ values: DevelopValues, lease: SurfaceLease) async throws -> WhitesAnchor? {
        guard WhitesAnchorBlocks.isNeeded(values) else { return nil }
        return try await whitesAnchorBlocks(for: lease, look: values.cameraLook.look, lens: values.lens).anchor(for: values)
    }

    /// The same without computing anything: `.some(nil)` when none is needed, nil when the needed blocks are not in
    /// the store (a caller that cannot wait then does not render).
    func cachedWhitesAnchor(_ values: DevelopValues, lease: SurfaceLease) -> WhitesAnchor?? {
        guard WhitesAnchorBlocks.isNeeded(values) else { return .some(nil) }
        guard let blocks = whitesAnchors.lookup(WhitesAnchorKey(lease, look: values.cameraLook.look, lens: values.lens)) else { return nil }
        return .some(blocks.anchor(for: values))
    }

    /// For a 100 % render: the anchor from the fit surface of the request's decode configuration (nil when none is
    /// needed). The fit surface must be materialized (as for Clarity).
    func fitWhitesAnchorIfNeeded(_ request: RenderRequest) async throws -> WhitesAnchor? {
        guard WhitesAnchorBlocks.isNeeded(request.values) else { return nil }
        guard let fit = fitCache.lookup(fitKey(request.source, overrides: request.values.providerOverrides)) else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "the fit surface is not materialized")
        }
        let blocks = try await whitesAnchorBlocks(for: fit.lease, look: request.values.cameraLook.look, lens: request.values.lens)
        whitesAnchors.noteSource(request.source.sourceHash, blocks)
        return blocks.anchor(for: request.values)
    }

    /// For an export (blocking; heavy lane only, inside the export lease): the anchor from the fit surface of the
    /// export's resolved decode configuration (nil when none is needed), so every tile reads Develop's anchor. When
    /// that fit surface is not in memory, the export decodes it on its own lease, analyses it and drops it.
    func exportWhitesAnchor(values: DevelopValues, source: RawSourceHandle, inspection: SourceInspection,
                            isCancelled: @Sendable () -> Bool) throws -> WhitesAnchor? {
        guard WhitesAnchorBlocks.isNeeded(values) else { return nil }
        guard let config = inspection.config, let configHash = inspection.configHash else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        let lease: SurfaceLease
        if let fit = fitCache.lookup(Self.fitKey(source, configHash: configHash)) {
            lease = fit.lease
        } else {
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            guard let provider = registry.provider(id: config.providerID) else {
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider is registered for this decode configuration")
            }
            let interval = Self.decodeSignposts.beginInterval("whitesAnchorExportFitDecode")
            defer { Self.decodeSignposts.endInterval("whitesAnchorExportFitDecode", interval) }
            lease = try provider.decodeFit(source, config: config, configHash: configHash, longEdge: configuration.fitLongEdge,
                                           ephemeralContext: true)
            whitesAnchors.noteExportDecode()
        }
        let key = WhitesAnchorKey(lease, look: values.cameraLook.look, lens: values.lens)
        if let cached = whitesAnchors.lookup(key) { return cached.anchor(for: values) }
        let lookTables = try values.cameraLook.look.map { reference in try cameraLooks.tables(for: reference) }
        let blocks = try Self.whitesAnchorBlocks(surface: lease, lookTables: lookTables, lens: values.lens)
        whitesAnchors.insert(blocks, for: key)
        return blocks.anchor(for: values)
    }
}
