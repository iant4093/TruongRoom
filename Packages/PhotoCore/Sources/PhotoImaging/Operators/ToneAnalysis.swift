import Foundation
import Metal
import PhotoDomain

/// The tone analysis image of one decode (S08/S09 operator sheet section 2.0.1, C-7/C-24): the
/// materialized fit surface (provider output, before exposure and tone) area-weighted down to
/// a long edge of 1024 px, with its log luminance and the provider-clip plateau mask
/// (section 2.0.3, kept by ADR-058.5).
///
/// It is the one statistics source of Auto Tone, for preview and export alike (export analyzes
/// the same fit-scale surface). It depends only on the decode — and, since analysis node v3
/// (S18a), on the camera look, whose output the consumers read (``ToneAnalysis/applying(look:to:)``):
/// it never re-runs for an exposure or tone change. CPU only, Float64 accumulation, Float32 storage; deterministic
/// for the same input on the same OS. Reconstructible, never authoritative.
///
/// **No base layer:** the guided-filter coefficients (ā, b̄) of section 2.0.2 are not computed.
/// E-T1 and E-T1b measured that no edge-aware method passes the predeclared halo gate; the
/// method selected for Highlights/Shadows is the global curve (B = L, ADR-060), which is
/// pointwise and needs no analysis data. This node therefore serves Auto Tone only.
///
/// **Plateau rule caveats (E-T0, measured on 41 R7 files):** it fired in 22 files; 5 possible
/// false positives on smooth bright areas and 11 small clips it missed. There is no highlight
/// headroom at default provider controls (max Y is exactly 1), and untouched photos already
/// contain pixels the SDR clipping flags count, so Auto Tone's caps measure the excess over
/// the photo's own baseline.
public struct ToneAnalysisImage: Sendable {
    public static let version = 1
    public static let longEdge = 1024
    /// A channel is plateau-clipped when at least this fraction of pixels sits within 2⁻⁸ of
    /// its maximum (tune; E-T0).
    public static let plateauFraction = 0.0005
    public static let plateauTolerance = 0x1p-8

    public let width: Int
    public let height: Int
    /// Linear Rec.2020 RGB, three Float32 per pixel, row-major from the top-left.
    public let rgb: [Float]
    /// `L0 = log2(max(Y, F) / 0.18)` per pixel.
    public let logLuminance: [Float]
    /// Provider-clipped pixels (any plateau-clipped channel within the tolerance of its maximum).
    public let clipped: [Bool]
    /// Per channel (R, G, B): the maximum, the fraction of pixels at the plateau, and whether
    /// the channel is plateau-clipped.
    public let channelMaxima: [Float]
    public let plateauFractions: [Double]
    public let plateauChannels: [Bool]
    public let clippedCount: Int

    public var pixelCount: Int { width * height }
}

public enum ToneAnalysis {
    /// The analysis size of a source: long edge exactly 1024 (a source smaller than that is
    /// analyzed at its own size), short edge `round(short · long′ / long)`, at least 1.
    public static func analysisSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let long = max(width, height)
        let short = min(width, height)
        let targetLong = min(ToneAnalysisImage.longEdge, long)
        let targetShort = max(1, Int((Double(short) * Double(targetLong) / Double(long)).rounded(.toNearestOrAwayFromZero)))
        return width >= height ? (targetLong, targetShort) : (targetShort, targetLong)
    }

    /// Builds the analysis image from linear Rec.2020 RGBA samples (row-major from the top-left,
    /// `channels` values per pixel, the first three being R, G, B). `sample` reads one value.
    ///
    /// Area weighting: analysis pixel (i, j) covers the source rectangle
    /// `[i·sx, (i+1)·sx) × [j·sy, (j+1)·sy)` with weights equal to the overlap area, accumulated
    /// in Float64 in row-major order and divided by the covered area.
    public static func make(width: Int, height: Int, channels: Int, sample: (Int) -> Double) -> ToneAnalysisImage {
        precondition(width > 0 && height > 0 && channels >= 3, "an analysis needs a non-empty RGB image")
        let size = analysisSize(width: width, height: height)
        let sx = Double(width) / Double(size.width)
        let sy = Double(height) / Double(size.height)
        var rgb = [Float](repeating: 0, count: size.width * size.height * 3)
        var logLuminance = [Float](repeating: 0, count: size.width * size.height)
        // Column spans and weights are the same for every row.
        var columns: [(first: Int, weights: [Double])] = []
        columns.reserveCapacity(size.width)
        for i in 0..<size.width {
            columns.append(span(from: Double(i) * sx, to: Double(i + 1) * sx, limit: width))
        }
        for j in 0..<size.height {
            let rows = span(from: Double(j) * sy, to: Double(j + 1) * sy, limit: height)
            for i in 0..<size.width {
                let column = columns[i]
                var sum = (0.0, 0.0, 0.0)
                var area = 0.0
                for (rowOffset, rowWeight) in rows.weights.enumerated() {
                    let rowBase = (rows.first + rowOffset) * width
                    for (columnOffset, columnWeight) in column.weights.enumerated() {
                        let weight = rowWeight * columnWeight
                        let index = (rowBase + column.first + columnOffset) * channels
                        sum.0 += weight * sample(index)
                        sum.1 += weight * sample(index + 1)
                        sum.2 += weight * sample(index + 2)
                        area += weight
                    }
                }
                let pixel = j * size.width + i
                let r = Float(sum.0 / area), g = Float(sum.1 / area), b = Float(sum.2 / area)
                rgb[pixel * 3] = r
                rgb[pixel * 3 + 1] = g
                rgb[pixel * 3 + 2] = b
                logLuminance[pixel] = Float(BasicToneCurve.logLuminance(BasicToneCurve.luminance(Double(r), Double(g), Double(b))))
            }
        }
        return finish(width: size.width, height: size.height, rgb: rgb, logLuminance: logLuminance)
    }

    /// The source pixels `[from, to)` overlaps and the overlap length of each.
    static func span(from: Double, to: Double, limit: Int) -> (first: Int, weights: [Double]) {
        let first = min(limit - 1, max(0, Int(from.rounded(.down))))
        let last = min(limit - 1, max(first, Int((to - 1e-9).rounded(.down))))
        var weights: [Double] = []
        weights.reserveCapacity(last - first + 1)
        for index in first...last {
            let overlap = min(to, Double(index + 1)) - max(from, Double(index))
            weights.append(max(0, overlap))
        }
        return (first, weights)
    }

    /// Applies the provider-clip plateau rule (operator sheet 2.0.3) to an analysis image.
    static func finish(width: Int, height: Int, rgb: [Float], logLuminance: [Float]) -> ToneAnalysisImage {
        let count = width * height
        var maxima: [Float] = [-.infinity, -.infinity, -.infinity]
        for pixel in 0..<count {
            for channel in 0..<3 where rgb[pixel * 3 + channel] > maxima[channel] { maxima[channel] = rgb[pixel * 3 + channel] }
        }
        // (1 − 2⁻⁸)·M_c, compared in Float64.
        let thresholds = maxima.map { Double($0) * (1 - ToneAnalysisImage.plateauTolerance) }
        var atPlateau = [0, 0, 0]
        for pixel in 0..<count {
            for channel in 0..<3 where maxima[channel] > 0 && Double(rgb[pixel * 3 + channel]) >= thresholds[channel] {
                atPlateau[channel] += 1
            }
        }
        let fractions = atPlateau.map { Double($0) / Double(max(1, count)) }
        let plateau = (0..<3).map { maxima[$0] > 0 && fractions[$0] >= ToneAnalysisImage.plateauFraction }
        var clipped = [Bool](repeating: false, count: count)
        var clippedCount = 0
        if plateau.contains(true) {
            for pixel in 0..<count {
                for channel in 0..<3 where plateau[channel] && Double(rgb[pixel * 3 + channel]) >= thresholds[channel] {
                    clipped[pixel] = true
                }
                if clipped[pixel] { clippedCount += 1 }
            }
        }
        return ToneAnalysisImage(
            width: width, height: height, rgb: rgb, logLuminance: logLuminance, clipped: clipped, channelMaxima: maxima,
            plateauFractions: fractions, plateauChannels: plateau, clippedCount: clippedCount
        )
    }

    /// Reads a top-down RGBA16Float surface (CPU-readable, `.shared` storage) and analyzes it.
    static func make(surface texture: any MTLTexture) -> ToneAnalysisImage {
        let width = texture.width, height = texture.height
        var half = [Float16](repeating: 0, count: width * height * 4)
        half.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return half.withUnsafeBufferPointer { buffer in
            make(width: width, height: height, channels: 4) { Double(buffer[$0]) }
        }
    }
}

// MARK: - Analysis node v2 (S14)

/// The coefficient kinds of the analysis node v2 (S10–S15 operator sheet 0.8; brief section 3).
/// Each is computed only when its operation is present, lazily, from the same 1024 px analysis
/// image of the materialized fit surface; preview and export share it.
///
/// Dehaze's kind (airlight and refined transmission) is **not declared**: Dehaze is blocked after
/// two cards (ADR-062 item 4). The slice that implements a passing card adds it here.
public enum AnalysisCoefficientKind: String, Sendable, Hashable, CaseIterable {
    /// S09's content: RGB0, L0 and the plateau rule. No base-layer coefficients (ADR-060 item 1:
    /// the selected Highlights/Shadows method is the global curve).
    case tone
    /// S14: Clarity's base-layer coefficients (ā_c, b̄_c), r_c = 6, ε_c (``ClarityCoefficients``).
    case clarity
    /// ADR-144 (basicTone version 2, D-W1): the Whites anchor's blocks (``WhitesAnchorBlocks``: the analysis image
    /// area-reduced to 290 blocks on the long edge, Y_PP and Y₂₀₂₀ per block in Float64), computed only when a
    /// version-2 Whites value ≠ 0 exists. Adding it changes no other kind's content and not ``AnalysisNode/version``.
    case whitesAnchor
}

/// **The analysis node v2** (`analysisVersion = 2`; operator sheet 0.8): the v1 analysis image
/// plus the coefficient sets of the present kinds. Its key is the materialized surface's (the decode
/// configuration and the surface size) plus this version, the present kinds and, for Clarity, the
/// constants version.
///
/// **T-AN2:** a node with only the tone kind is the v1 analysis image, byte for byte
/// (``ToneAnalysisImage/contentBytes``): adding a kind never changes the tone content, which is
/// computed by the same code from the same input.
///
/// **Analysis node v3 (S18a; S18 operator sheet section 5; ADR-083 item 5).** A camera look before
/// exposure changes the analysis input, so the node reads after the look: its input is
/// **A3 = Look(Vig(A0))** (``ToneAnalysis/applying(look:to:)``), where A0 is the v1 analysis image
/// built exactly as before. The key gains the look's SHA-256 (or none) and the route-B vignetting
/// key (``vignettingKeyNone`` until S17b's vignetting joins this one definition; one shared bump).
/// With a look the analysis depends on (decode, look): it re-runs when the look changes, never on
/// exposure or tone. With no look and no vignetting A3 **is** A0, so the node's content is
/// byte-identical to v2 (T-AN3) and only the version in the key changed. ``ToneAnalysisImage/version``
/// stays 1: A0 itself did not change.
public struct AnalysisNode: Sendable {
    public static let version = 3
    /// The vignetting part of the v3 key while no route-B vignetting is part of the analysis input.
    public static let vignettingKeyNone = "none"

    /// The route-B vignetting part of the v3 key (batch B1-J): ``vignettingKeyNone`` when Vig is the
    /// identity (route A, no vignetting), else the vignetting model on S, which is all Vig reads.
    /// An in-memory key only (never stored).
    public static func vignettingKey(_ lens: LensCorrectionValues?, sourceWidth: Int, sourceHeight: Int) -> String {
        guard let lens, LensVignettingRoute.selected == .gainOnMaterializedSurface, !lens.isVignettingIdentity,
              let map = lens.opticalMap(sourceWidth: sourceWidth, sourceHeight: sourceHeight), !map.vignette.isIdentity
        else { return vignettingKeyNone }
        return "B:\(sourceWidth)x\(sourceHeight):\(String(describing: map.vignette))"
    }

    public let tone: ToneAnalysisImage
    public let clarity: ClarityCoefficients?
    /// ADR-144: the Whites anchor's blocks (kind ``AnalysisCoefficientKind/whitesAnchor``), nil when not requested.
    public let whitesAnchor: WhitesAnchorBlocks?

    init(tone: ToneAnalysisImage, clarity: ClarityCoefficients?, whitesAnchor: WhitesAnchorBlocks? = nil) {
        self.tone = tone
        self.clarity = clarity
        self.whitesAnchor = whitesAnchor
    }

    public var kinds: Set<AnalysisCoefficientKind> {
        var kinds: Set<AnalysisCoefficientKind> = clarity == nil ? [.tone] : [.tone, .clarity]
        if whitesAnchor != nil { kinds.insert(.whitesAnchor) }
        return kinds
    }

    /// The node of an analysis image with the coefficient sets of `kinds`.
    public static func make(_ tone: ToneAnalysisImage, kinds: Set<AnalysisCoefficientKind>,
                            constants: DetailBandConstants = .current) -> AnalysisNode {
        AnalysisNode(tone: tone, clarity: kinds.contains(.clarity) ? ClarityCoefficients.make(tone, constants: constants) : nil,
                     whitesAnchor: kinds.contains(.whitesAnchor) ? WhitesAnchorBlocks.make(tone) : nil)
    }

    /// The node of linear Rec.2020 RGBA samples: the v1 analysis image (``ToneAnalysis/make(width:height:channels:sample:)``,
    /// unchanged), then the coefficient sets of `kinds`.
    public static func make(width: Int, height: Int, channels: Int, kinds: Set<AnalysisCoefficientKind>,
                            constants: DetailBandConstants = .current, sample: (Int) -> Double) -> AnalysisNode {
        make(ToneAnalysis.make(width: width, height: height, channels: channels, sample: sample), kinds: kinds, constants: constants)
    }

    /// The node of a top-down RGBA16Float surface (CPU-readable).
    static func make(surface texture: any MTLTexture, kinds: Set<AnalysisCoefficientKind>, constants: DetailBandConstants = .current)
        -> AnalysisNode {
        make(ToneAnalysis.make(surface: texture), kinds: kinds, constants: constants)
    }
}

extension ToneAnalysisImage {
    /// The analysis content as bytes (T-AN2): width and height (Int64 LE), then RGB, L0, the clip
    /// flags (one byte each), the channel maxima (Float32 LE bit patterns), the plateau fractions
    /// (Float64 LE bit patterns), the plateau channels and the clipped count.
    public var contentBytes: Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(Int64(width))
        append(Int64(height))
        for value in rgb { append(value.bitPattern) }
        for value in logLuminance { append(value.bitPattern) }
        for flag in clipped { data.append(flag ? 1 : 0) }
        for value in channelMaxima { append(value.bitPattern) }
        for value in plateauFractions { append(value.bitPattern) }
        for flag in plateauChannels { data.append(flag ? 1 : 0) }
        append(Int64(clippedCount))
        return data
    }
}

/// The in-memory LRU of analysis images (operator sheet 2.0.1): 8 entries of about 3 MB,
/// keyed by the materialized-surface key and the analysis version.
final class ToneAnalysisCache: Sendable {
    static let capacity = 8

    struct Key: Hashable, Sendable {
        let surface: MaterializedPreviewCache.Key
        let version: Int
        /// S18a (analysis node v3): the SHA-256 of the look whose output the image is (A3); nil for
        /// A0, the image of the materialized surface itself.
        var look: SHA256Digest? = nil
        /// Batch B1-J: the route-B vignetting part (``AnalysisNode/vignettingKey(_:sourceWidth:sourceHeight:)``).
        var vignetting: String = AnalysisNode.vignettingKeyNone
    }

    private struct State {
        var entries: [Key: (image: ToneAnalysisImage, lastUse: UInt64)] = [:]
        var tick: UInt64 = 0
        var computed = 0
        var hits = 0
    }

    private let state = Protected(State())

    func lookup(_ key: Key) -> ToneAnalysisImage? {
        state.withLock { state in
            guard var entry = state.entries[key] else { return nil }
            state.tick += 1
            state.hits += 1
            entry.lastUse = state.tick
            state.entries[key] = entry
            return entry.image
        }
    }

    func insert(_ image: ToneAnalysisImage, for key: Key) {
        state.withLock { state in
            state.tick += 1
            state.computed += 1
            state.entries[key] = (image, state.tick)
            while state.entries.count > Self.capacity, let oldest = state.entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
                state.entries[oldest.key] = nil
            }
        }
    }

    func removeAll() {
        state.withLock { $0.entries = [:] }
    }

    var counts: (entries: Int, computed: Int, hits: Int) {
        state.withLock { ($0.entries.count, $0.computed, $0.hits) }
    }
}
