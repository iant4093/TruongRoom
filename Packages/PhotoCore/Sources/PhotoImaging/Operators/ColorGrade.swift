import Foundation
import PhotoDomain

/// The Lightroom hue → Oklab hue map of OP-GRADE-1 (S10–S15 operator sheets section 3, C-12).
///
/// The recipe stores Lightroom's hue number (0…359). It is read as an angle on a wheel with red
/// at 0, yellow at 60, green at 120, cyan at 180, blue at 240 and magenta at 300 (**unverified**
/// against Lightroom: recalled, not measured; Q-10, and ADR-049 item 5 forbids reference runs).
/// The Oklab hue of the tint is the piecewise-linear interpolation through nine anchors: the
/// wheel angles 0, 30, 60, 120, 180, 240, 270, 300 map to the eight pinned band centers of
/// ``HueBands`` (the Oklab hues of the sRGB colors at those wheel angles), and 360 maps to the
/// first center again plus a full turn.
///
/// The map is strictly increasing, so neighboring hue numbers never swap. A direct conversion of
/// the wheel angle through sRGB to Oklab is **not** monotone, and using the number as an Oklab
/// angle would put Lightroom's green at Oklab yellow-green and its magenta at purple; that is
/// why anchors are used. This is a structural mapping: no pixel match with Lightroom is claimed.
///
/// Pure, Float64, no UI and no Core Image: the operator below uses it, and anything else that
/// needs the tint's Oklab angle (a report, a wheel control) can call it directly. The numbers
/// come from the one constants table (`Shaders/TRColorConstants.table`).
public enum GradeHueMap {
    /// The wheel angles of the anchors, in band order (red … magenta).
    public static let lightroomAnchors: [Double] = ColorConstantsTable.gradeHueAnchors
    /// The Oklab hues of the anchors: the band centers.
    public static var oklabAnchors: [Double] { HueBands.centers }

    /// The nine anchor pairs `(Lightroom hue, Oklab hue)`; the last is the first plus a full turn.
    public static let anchors: [(lightroom: Double, oklab: Double)] = {
        var pairs = zip(lightroomAnchors, HueBands.centers).map { (lightroom: $0, oklab: $1) }
        pairs.append((lightroom: 360, oklab: HueBands.centers[0] + 360))
        return pairs
    }()

    /// The Oklab hue in degrees, [0, 360), of a Lightroom hue (any real number of degrees; it is
    /// first reduced to [0, 360)).
    public static func oklabHue(lightroomHue: Double) -> Double {
        var hue = lightroomHue.truncatingRemainder(dividingBy: 360)
        if hue < 0 { hue += 360 }
        for index in 0..<(anchors.count - 1) {
            let lower = anchors[index], upper = anchors[index + 1]
            if hue <= upper.lightroom {
                let t = (hue - lower.lightroom) / (upper.lightroom - lower.lightroom)
                let mapped = lower.oklab + t * (upper.oklab - lower.oklab)
                return mapped >= 360 ? mapped - 360 : mapped
            }
        }
        // Unreachable for a finite hue (the segments cover [0, 360]); a non-finite hue gets red.
        return anchors[0].oklab
    }
}

/// OP-GRADE-1 version 1: the CPU reference (Float64) of color grading and the uniforms of the
/// GPU kernel `trColorGrade` (S10–S15 operator sheets section 3, with the corrections C-11 to
/// C-14; ADR-053 item 2).
///
/// **Domain.** The pinned Oklab (``Oklab``) of the working image after the color mixer. No
/// formula here claims Lightroom equivalence.
///
/// With `L` the Oklab lightness of the input pixel, `S` the smoothstep and `β = 0.1`:
/// - **Pivot and width.** `m = 0.5 − 0.25 · balance/100` (a positive Balance lowers the pivot,
///   so more of the image counts as highlights; C-11). `h = 0.5 · (0.05 + 0.95 · blending/100)`.
/// - **Tonal weights.** `w_S = 1 − S((L − m + β)/h)`, `w_H = S((L − m − β)/h)`,
///   `w_M = 1 − w_S − w_H`. They sum to 1 and `w_M ≥ 0` for every input. Lightness above 1
///   counts as highlights, below 0 as shadows.
/// - **Chroma.** `(Δa, Δb) = q(L) · [Σ_r w_r · o_r + o_global]`, with the offset of a range
///   `o = (sat/100) · 0.08 · (cos θ, sin θ)`, `θ` = ``GradeHueMap`` of the range's hue. The
///   black protection `q(L) = S(L / 0.15)` keeps pure black black (C-13).
/// - **Luminance.** `L′ = L + 0.10 · [Σ_r λ_r · lum_r/100 + lum_global/100]`, where `λ` are the
///   same weights at a **fixed** Blending of 100 (`h = 0.5`), whatever the Blending slider says,
///   so the tone never folds: `dL′/dL ≥ 0.40` (C-14; a build-time test).
/// - **Output.** `(L′, a + Δa, b + Δb)` back to working RGB.
///
/// Alpha is unchanged and nothing is clamped: an out-of-gamut result has negative channels,
/// which flow on and show in the clipping views (no gamut mapping inside the graph, C-19). A
/// negative luminance value can take a near-black pixel below zero; that is the sheet's formula
/// and is reported as an open point, not hidden by a clamp here.
///
/// With every saturation at 0 a gray input stays gray. With every saturation and luminance at 0
/// the operation has no node (stored hues, Balance and Blending are inert then).
public struct ColorGradeOperator: Sendable, Hashable {
    public static let balanceCenter = ColorConstantsTable.gradeBalanceCenter
    public static let balanceShift = ColorConstantsTable.gradeBalanceShift
    public static let blendingFloor = ColorConstantsTable.gradeBlendingFloor
    public static let widthScale = ColorConstantsTable.gradeWidthScale
    /// `β` (tune).
    public static let beta = ColorConstantsTable.gradeToneBeta
    /// The chroma offset of saturation 100 (tune).
    public static let chromaGain = ColorConstantsTable.gradeChromaGain
    /// The lightness below which a tint fades out toward black (tune).
    public static let blackWidth = ColorConstantsTable.gradeBlackWidth
    /// The lightness offset of luminance 100 (tune).
    public static let luminanceGain = ColorConstantsTable.gradeLuminanceGain
    /// The half width of the luminance weights: Blending 100, whatever the slider says.
    public static let luminanceHalfWidth = halfWidth(blending: 100)

    /// The ranges with tonal weights, in weight order.
    public static let tonalRanges: [GradeRange] = [.shadows, .midtones, .highlights]

    /// `m`.
    public let pivot: Double
    /// `h` of the chroma weights.
    public let halfWidth: Double
    /// `(Δa, Δb)` at weight 1 for shadows, midtones, highlights and global, in that order.
    public let chromaOffsets: [SIMD2<Double>]
    /// The lightness offset at weight 1 for shadows, midtones, highlights and global.
    public let luminanceOffsets: [Double]

    public init(_ values: ColorGradeValues) {
        pivot = Self.pivot(balance: values.balance)
        halfWidth = Self.halfWidth(blending: values.blending)
        let ranges = Self.tonalRanges + [.global]
        chromaOffsets = ranges.map { Self.chromaOffset(hue: values[$0].hue, saturation: values[$0].saturation) }
        luminanceOffsets = ranges.map { Self.luminanceGain * Double(values[$0].luminance) / 100 }
    }

    /// `m = 0.5 − 0.25 · balance / 100`.
    public static func pivot(balance: Int) -> Double {
        balanceCenter - balanceShift * Double(balance) / 100
    }

    /// `h = 0.5 · (0.05 + 0.95 · blending / 100)`.
    public static func halfWidth(blending: Int) -> Double {
        widthScale * (blendingFloor + (1 - blendingFloor) * Double(blending) / 100)
    }

    /// `(sat/100) · 0.08 · (cos θ, sin θ)`; exactly zero at saturation 0, whatever the hue.
    public static func chromaOffset(hue: Int, saturation: Int) -> SIMD2<Double> {
        guard saturation != 0 else { return SIMD2(0, 0) }
        let theta = GradeHueMap.oklabHue(lightroomHue: Double(hue)) * Double.pi / 180
        let radius = Double(saturation) / 100 * chromaGain
        return SIMD2(radius * cos(theta), radius * sin(theta))
    }

    /// The weights of shadows, midtones and highlights at one lightness.
    public struct Weights: Sendable, Hashable {
        public let shadows: Double
        public let midtones: Double
        public let highlights: Double
    }

    /// `w_S = 1 − S((L − m + β)/h)`, `w_H = S((L − m − β)/h)`, `w_M = 1 − w_S − w_H`.
    public static func weights(lightness: Double, pivot: Double, halfWidth: Double) -> Weights {
        let shadows = 1 - Oklab.smoothstep((lightness - pivot + beta) / halfWidth)
        let highlights = Oklab.smoothstep((lightness - pivot - beta) / halfWidth)
        return Weights(shadows: shadows, midtones: 1 - shadows - highlights, highlights: highlights)
    }

    /// The weights the chroma offsets are mixed with (Balance and Blending apply).
    public func chromaWeights(lightness: Double) -> Weights {
        Self.weights(lightness: lightness, pivot: pivot, halfWidth: halfWidth)
    }

    /// The weights the luminance offsets are mixed with (Balance applies; the width is fixed).
    public func luminanceWeights(lightness: Double) -> Weights {
        Self.weights(lightness: lightness, pivot: pivot, halfWidth: Self.luminanceHalfWidth)
    }

    /// `q(L) = S(L / 0.15)`: 0 at black, 1 from lightness 0.15 up.
    public static func blackProtection(lightness: Double) -> Double {
        Oklab.smoothstep(lightness / blackWidth)
    }

    /// `(Δa, Δb)` of a pixel of lightness `L`.
    public func chromaOffset(lightness: Double) -> SIMD2<Double> {
        let w = chromaWeights(lightness: lightness)
        let mixed = w.shadows * chromaOffsets[0] + w.midtones * chromaOffsets[1] + w.highlights * chromaOffsets[2] + chromaOffsets[3]
        return Self.blackProtection(lightness: lightness) * mixed
    }

    /// `L′` of a pixel of lightness `L`.
    public func lightness(_ lightness: Double) -> Double {
        let w = luminanceWeights(lightness: lightness)
        return lightness + w.shadows * luminanceOffsets[0] + w.midtones * luminanceOffsets[1] + w.highlights * luminanceOffsets[2]
            + luminanceOffsets[3]
    }

    /// One pixel (extended linear Rec.2020).
    public func apply(_ rgb: Oklab.Vector) -> Oklab.Vector {
        let lab = Oklab.lab(fromRGB: rgb)
        let offset = chromaOffset(lightness: lab.x)
        return Oklab.rgb(fromLab: Oklab.Vector(lightness(lab.x), lab.y + offset.x, lab.z + offset.y))
    }

    /// The uniforms of `trColorGrade` (float32): `tone = (m, h, h of the luminance weights, 0)`;
    /// the chroma offsets of shadows and midtones, then of highlights and global, as
    /// `(a, b, a, b)`; and the four lightness offsets (shadows, midtones, highlights, global).
    /// `β` and the black-protection width are constants of the kernel, from the same table.
    public struct KernelParameters: Sendable, Hashable {
        public let tone: [Float]
        public let chroma0: [Float]
        public let chroma1: [Float]
        public let luminance: [Float]
    }

    public var kernelParameters: KernelParameters {
        KernelParameters(
            tone: [Float(pivot), Float(halfWidth), Float(Self.luminanceHalfWidth), 0],
            chroma0: [Float(chromaOffsets[0].x), Float(chromaOffsets[0].y), Float(chromaOffsets[1].x), Float(chromaOffsets[1].y)],
            chroma1: [Float(chromaOffsets[2].x), Float(chromaOffsets[2].y), Float(chromaOffsets[3].x), Float(chromaOffsets[3].y)],
            luminance: luminanceOffsets.map { Float($0) }
        )
    }
}
