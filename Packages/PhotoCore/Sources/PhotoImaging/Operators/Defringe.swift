import Foundation
import PhotoDomain

/// OP-DEFRINGE-1 version 1: the CPU reference (Float64) of the purple and green Defringe and the
/// uniforms of its GPU kernels (`Shaders/TRDefringeKernels.ci.metal`). S17 brief section 11.
///
/// **Candidate, unverified.** Experiment E-DF decides whether this operator is accepted; it has
/// not run. The constants marked (tune) are the brief's and are not tuned here; changing one is a
/// new operator version. No formula here claims Lightroom equivalence.
///
/// **Graph position.** The first stage after the geometry node (C17-1), on the output frame: the
/// lateral chromatic aberration is already removed by the one resample, so only axial (purple and
/// green) fringes are left to treat. Radii are stored in source pixels and scaled by the render
/// scale (``LocalFilters``): exact at 100 % and in exports, a declared approximation below that.
///
/// **Domain.** Extended linear Rec.2020 → the pinned Oklab (``Oklab``; S10–S15 operator sheet 0.4).
///
/// **Fields**, per pixel:
/// - `J = cbrt(Y)` (signed cube root), `Y = 0.2627 R + 0.6780 G + 0.0593 B`;
/// - edge measure `g = ½·√((J[x+1] − J[x−1])² + (J[y+1] − J[y−1])²)`, neighbours mirrored at the
///   image border (the discretization sharpening uses; the brief says "|∇J|" only);
/// - `M` = the maximum of `g` over the `(2r + 1)²` window, clipped to the image, with
///   `r = max(1, round(3·s))` render pixels (3 source pixels);
/// - edge confidence `w_e = S((M − 0.04)/0.06)`; chroma weight `w_c = S((C − 0.02)/0.04)`, `C` the
///   Oklab chroma; `S(t) = t²(3 − 2t)` on clamped `t`;
/// - hue membership `w_h` of each colour: a trapezoid that is 1 inside the colour's window
///   `[hueBase + lo, hueBase + hi]°` and falls linearly to 0 over 8° **outside** it (so a window set
///   to a sampled hue ± 10° is 1 on the whole ± 10° and reaches 0 at ± 18°). The purple window can
///   span 250…350° and the green one 90…190°, so with their feathers they never overlap and never
///   wrap around 360°.
///
/// **Equation.** `k = (a_purple/20)·w_h,purple·w_e·w_c + (a_green/20)·w_h,green·w_e·w_c`, at most 1;
/// `C′ = C·(1 − k)` with Oklab L and hue unchanged. A pixel with `k = 0` is returned unchanged, bit
/// for bit (no Oklab round trip): far from edges, at a hue outside both windows, or near neutral.
/// Alpha is unchanged and nothing is clamped.
///
/// **Halo.** `r + 1` rows and columns (the window, plus one for the centered difference). With the
/// halo present a band's result equals the whole frame's bit for bit here (DF-5).
///
/// **Diagnostic** (document 28; ``DefringeDiagnosticView``): the field `w_h·w_e·w_c` of one colour,
/// the very numbers the equation multiplies, independent of the amounts.
public struct DefringeOperator: Sendable, Hashable {
    /// The window radius in source pixels (tune).
    public static let sourceRadius = 3
    /// `w_e = S((M − edgeStart)/edgeSpan)`, in J per render pixel (tune).
    public static let edgeStart = 0.04
    public static let edgeSpan = 0.06
    /// `w_c = S((C − chromaStart)/chromaSpan)`, in Oklab chroma (tune).
    public static let chromaStart = 0.02
    public static let chromaSpan = 0.04
    /// The feather of a hue window, in degrees, outside the window (tune).
    public static let hueFeather = 8.0
    /// Amount 20 removes all of the selected chroma: `strength = amount / amountScale`.
    public static let amountScale = 20.0
    /// The largest window radius the kernels are asked for (a render scale far above 1 is refused).
    public static let maximumRadius = 16

    /// One colour's window in pinned Oklab hue degrees and its strength `amount / 20`.
    public struct Window: Sendable, Hashable {
        public let lo: Double
        public let hi: Double
        public let strength: Double
    }

    /// `r` in render pixels.
    public let radius: Int
    public let purple: Window
    public let green: Window

    /// `scale`: render pixels per full-resolution output pixel (1 at 100 % and in exports).
    public init(_ values: DefringeValues, scale: Double = 1) {
        radius = LocalFilters.renderRadius(sourceRadius: Self.sourceRadius, scale: scale, minimum: 1)
        let purpleWindow = values.hueWindowDegrees(.purple), greenWindow = values.hueWindowDegrees(.green)
        purple = Window(lo: purpleWindow.lo, hi: purpleWindow.hi, strength: Double(values.purpleAmount) / Self.amountScale)
        green = Window(lo: greenWindow.lo, hi: greenWindow.hi, strength: Double(values.greenAmount) / Self.amountScale)
    }

    /// The rows and columns a band or tile reads beyond its own: `r + 1`.
    public var halo: Int { radius + 1 }

    public func window(_ color: DefringeColor) -> Window {
        switch color {
        case .purple: purple
        case .green: green
        }
    }

    // MARK: Weights

    /// `w_h`: 1 for `lo ≤ hue ≤ hi`, falling linearly to 0 at `hueFeather` degrees outside.
    public static func hueWeight(hue: Double, lo: Double, hi: Double) -> Double {
        let outside = max(max(lo - hue, hue - hi), 0)
        return min(max(1 - outside / hueFeather, 0), 1)
    }

    /// `w_e` for a window maximum `M` of the edge measure.
    public static func edgeWeight(_ maximum: Double) -> Double {
        Oklab.smoothstep((maximum - edgeStart) / edgeSpan)
    }

    /// `w_c` for an Oklab chroma.
    public static func chromaWeight(_ chroma: Double) -> Double {
        Oklab.smoothstep((chroma - chromaStart) / chromaSpan)
    }

    public static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        BasicToneCurve.luminance(r, g, b)
    }

    /// One pixel given its window maximum `M`: the two fields, the strength `k` and the output.
    public func pixel(_ rgb: Oklab.Vector, edgeMaximum: Double) -> (purpleField: Double, greenField: Double, strength: Double, rgb: Oklab.Vector) {
        let lab = Oklab.lab(fromRGB: rgb)
        let chroma = Oklab.chroma(lab)
        let hue = Oklab.hue(lab)
        let common = Self.edgeWeight(edgeMaximum) * Self.chromaWeight(chroma)
        let purpleField = Self.hueWeight(hue: hue, lo: purple.lo, hi: purple.hi) * common
        let greenField = Self.hueWeight(hue: hue, lo: green.lo, hi: green.hi) * common
        let k = min(purple.strength * purpleField + green.strength * greenField, 1)
        guard k > 0 else { return (purpleField, greenField, 0, rgb) }
        let scale = 1 - k
        return (purpleField, greenField, k, Oklab.rgb(fromLab: Oklab.Vector(lab.x, lab.y * scale, lab.z * scale)))
    }

    // MARK: Planes

    /// `J` of an RGB window (three values per pixel, the window's rows only).
    static func root(rgb: [Double], width: Int, imageHeight: Int, firstRow: Int, rowCount: Int) -> LocalFilters.RowWindow {
        precondition(rgb.count == width * rowCount * 3, "three values per pixel")
        var plane = [Double](repeating: 0, count: width * rowCount)
        for index in 0..<(width * rowCount) {
            plane[index] = cbrt(luminance(rgb[index * 3], rgb[index * 3 + 1], rgb[index * 3 + 2]))
        }
        return LocalFilters.RowWindow(width: width, imageHeight: imageHeight, firstRow: firstRow, rowCount: rowCount, values: plane)
    }

    /// The edge measure `g` for the image rows `rows`, read from a window of J that holds them and
    /// one row beyond on each side (clamped to the image; mirrored at the image border).
    static func edge(root window: LocalFilters.RowWindow, rows: Range<Int>) -> LocalFilters.RowWindow {
        let width = window.width
        var out = [Double](repeating: 0, count: rows.count * width)
        for (index, y) in rows.enumerated() {
            let center = window.offset(ofRow: y)
            let above = window.offset(ofRow: y - 1)
            let below = window.offset(ofRow: y + 1)
            for x in 0..<width {
                let dx = window.values[center + LocalFilters.mirror(x + 1, width)] - window.values[center + LocalFilters.mirror(x - 1, width)]
                let dy = window.values[below + x] - window.values[above + x]
                out[index * width + x] = 0.5 * (dx * dx + dy * dy).squareRoot()
            }
        }
        return LocalFilters.RowWindow(width: width, imageHeight: window.imageHeight, firstRow: rows.lowerBound, rowCount: rows.count, values: out)
    }

    /// `M` for the image rows `rows`: the maximum of `g` over the `(2r + 1)²` window clipped to the
    /// image, rows first and then columns (a maximum is exactly separable). `edge` must hold `rows`
    /// widened by `r` (clamped to the image).
    func maximum(edge: LocalFilters.RowWindow, rows: Range<Int>) -> [Double] {
        let width = edge.width, height = edge.imageHeight
        var horizontal = [Double](repeating: 0, count: edge.values.count)
        for row in 0..<edge.rowCount {
            let base = row * width
            for x in 0..<width {
                var best = edge.values[base + x]
                for k in max(0, x - radius)...min(width - 1, x + radius) { best = max(best, edge.values[base + k]) }
                horizontal[base + x] = best
            }
        }
        var out = [Double](repeating: 0, count: rows.count * width)
        for (index, y) in rows.enumerated() {
            let reach = max(0, y - radius)...min(height - 1, y + radius)
            for x in 0..<width {
                var best = -Double.infinity
                for row in reach { best = max(best, horizontal[(row - edge.firstRow) * width + x]) }
                out[index * width + x] = best
            }
        }
        return out
    }

    /// One band with its result.
    public struct Output: Sendable {
        public let width: Int
        /// The image rows the arrays cover.
        public let rows: Range<Int>
        /// `M` per pixel.
        public let edgeMaximum: [Double]
        /// `w_h·w_e·w_c` of each colour per pixel: the display gray of the Option view.
        public let purpleField: [Double]
        public let greenField: [Double]
        /// `k` per pixel.
        public let strength: [Double]
        /// Linear Rec.2020 RGB, three values per pixel.
        public let rgb: [Double]

        public func field(_ color: DefringeColor) -> [Double] {
            switch color {
            case .purple: purpleField
            case .green: greenField
            }
        }
    }

    /// The operator on the image rows `rows` of a window of RGB rows (three values per pixel) that
    /// holds them and their halo (``halo`` rows on each side, clamped to the image).
    public func apply(rgb window: [Double], width: Int, imageHeight: Int, firstRow: Int, rowCount: Int, rows: Range<Int>) -> Output {
        let rootWindow = Self.root(rgb: window, width: width, imageHeight: imageHeight, firstRow: firstRow, rowCount: rowCount)
        let edgeRows = LocalFilters.RowWindow.rowsNeeded(for: rows, halo: radius, imageHeight: imageHeight)
        let edgeWindow = Self.edge(root: rootWindow, rows: edgeRows)
        let maxima = maximum(edge: edgeWindow, rows: rows)
        var purpleField = [Double](repeating: 0, count: rows.count * width)
        var greenField = [Double](repeating: 0, count: rows.count * width)
        var strength = [Double](repeating: 0, count: rows.count * width)
        var out = [Double](repeating: 0, count: rows.count * width * 3)
        for (index, y) in rows.enumerated() {
            let source = (y - firstRow) * width * 3
            for x in 0..<width {
                let pixel = index * width + x
                let result = self.pixel(
                    Oklab.Vector(window[source + x * 3], window[source + x * 3 + 1], window[source + x * 3 + 2]), edgeMaximum: maxima[pixel]
                )
                purpleField[pixel] = result.purpleField
                greenField[pixel] = result.greenField
                strength[pixel] = result.strength
                out[pixel * 3] = result.rgb.x
                out[pixel * 3 + 1] = result.rgb.y
                out[pixel * 3 + 2] = result.rgb.z
            }
        }
        return Output(width: width, rows: rows, edgeMaximum: maxima, purpleField: purpleField, greenField: greenField, strength: strength, rgb: out)
    }

    /// The operator on a whole image (three RGB values per pixel).
    public func apply(rgb: [Double], width: Int, height: Int) -> Output {
        apply(rgb: rgb, width: width, imageHeight: height, firstRow: 0, rowCount: height, rows: 0..<height)
    }

    // MARK: GPU uniforms

    /// What `trDefringe` draws.
    public enum KernelMode: Float, Sendable {
        case output = 0
        case purpleField = 1
        case greenField = 2

        public init(_ view: DefringeDiagnosticView) {
            switch view {
            case .purple: self = .purpleField
            case .green: self = .greenField
            }
        }
    }

    /// The uniforms of `trDefringe` (float32): `purple` and `green` = `(window low, window high,
    /// amount/20, 1/feather)`, `p0 = (edge start, 1/edge span, chroma start, 1/chroma span)`,
    /// `p1 = (mode, 0, 0, 0)`.
    public func kernelParameters(mode: KernelMode) -> (purple: [Float], green: [Float], p0: [Float], p1: [Float]) {
        func uniform(_ window: Window) -> [Float] {
            [Float(window.lo), Float(window.hi), Float(window.strength), Float(1 / Self.hueFeather)]
        }
        return (
            uniform(purple), uniform(green),
            [Float(Self.edgeStart), Float(1 / Self.edgeSpan), Float(Self.chromaStart), Float(1 / Self.chromaSpan)],
            [mode.rawValue, 0, 0, 0]
        )
    }
}
