// Independent oracle for S09 (Basic tone, the tone analysis image, Auto Tone, the histogram).
//
// Test-only; never linked into the app. Compiled with `xcrun swiftc -O` by the unit tests
// (S09ToneOperatorTests), Tests/IndependentVerifier/s09_realuse.py and the export comparer. It
// links only Foundation, CoreImage and ImageIO and shares no code with PhotoImaging: every
// formula below is written again from the S08/S09 operator sheet (sections 0.2-0.3, 2.0.1,
// 2.0.3, 2.1, 2.4-2.6, 3, 4) with the corrections accepted in ADR-046 item 5 (C-1 tanh
// Contrast, C-3 linear black point). Stated limitation of the render modes: the CIRAWFilter
// decode is shared with the app.
//
// Highlights and Shadows (S09b; ADR-063 item 3) are the global curve the lab selected (ADR-060:
// the sheet's sections 2.2 and 2.3 with the base layer B = L, so they are pointwise on L). Every
// mode applies them; `highlights` and `shadows` are optional keys of each spec (default 0). In
// `grid`, `"reserved": true` (the default) runs the five-field grid; `false` keeps the earlier
// three-field grid (Contrast, Whites, Blacks only) for comparison.
//
//   s09_oracle selftest                 the operator sheet's printed fixture values, PASS/FAIL each
//   s09_oracle math <spec.json>         {"cases":[{"name","ev","contrast","whites","blacks","rgb":[r,g,b]}]}
//                                       → per case: rgb', Y, Y', L, L' (Float64)
//   s09_oracle grid <spec.json>         {"step":25,"points":4001,"reserved":false} → the minimum slope
//                                       dL'/dL over the slider grid × L ∈ [-12, 8] and where it occurs
//   s09_oracle analysis <spec.json>     {"width","height","channels","pixels":<path to float32 LE file>}
//                                       → the analysis image facts and the Auto Tone values for raw pixels
//   s09_oracle render <spec.json>       {"file","orientation","decoder","fitLongEdge","points":[[u,v]…],
//                                        "ev","contrast","whites","blacks","pointsOnly":false} → 5×5 working
//                                       means after exposure and tone at each point of the fit image; unless
//                                       pointsOnly, also the analysis image facts, the Auto Tone values and
//                                       the whole-image clip counts
//   (render and export also accept the optional keys "temperature" and "tint": S08's white balance, set on
//   the decoder before it renders; the header then carries "whiteBalance": [T, tint] as read back)
//   s09_oracle export <spec.json>       {"file","orientation","decoder","out","ev","contrast","whites","blacks"}
//                                       → <out>.f32 (float32 RGB, extended linear Rec.2020, top-down, AFTER
//                                       exposure and tone) and <out>.json, like Tests/ExportOracle
//
// ADR-101: every mode that decodes a RAW also accepts the optional key "builtInLensCorrection": "on" | "off"
// (the compared revision's recorded providerConfig.builtInLensCorrection.value, read by the hook from the run
// catalog): the filter's isLensCorrectionEnabled is set to it where supported, a recorded "on" the provider does
// not support is refused, an absent key keeps the provider default; the output reports it under the same key.
//   lens-state <spec.json>           the decode configured as above, its header only (no render): the hook self-test.
//
// Every mode prints one JSON object on stdout and exits 0, or prints the reason on stderr and exits 2.
import CoreImage
import Foundation
import ImageIO

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(2)
}

func emit(_ object: Any) -> Never {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { fail("result is not JSON") }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
    exit(0)
}

// MARK: - The operator (written from the sheet; Float64)

let gray = 0.18
let floorY = pow(2.0, -20.0)

func lumaOf(_ r: Double, _ g: Double, _ b: Double) -> Double { 0.2627 * r + 0.6780 * g + 0.0593 * b }
func evOf(_ y: Double) -> Double { log2(max(y, floorY) / gray) }
func hermite(_ t: Double) -> Double {
    let x = t < 0 ? 0 : (t > 1 ? 1 : t)
    return x * x * (3 - 2 * x)
}

struct Sliders {
    var contrast = 0
    var whites = 0
    var blacks = 0
    /// Highlights and Shadows (sections 2.2, 2.3 with B = L: the global curve).
    var highlights = 0
    var shadows = 0

    /// L after Highlights (2.2), Shadows (2.3), Contrast (2.1), Whites (2.4) and the positive
    /// Blacks lift (2.5).
    func logMap(_ input: Double) -> Double {
        var l = input
        // The global curve (B = L): highlights, then shadows.
        if highlights != 0 { l += 1.25 * Double(highlights) / 100 * hermite(l / 3) }
        if shadows != 0 { l += 1.5 * Double(shadows) / 100 * (1 - hermite((l + 4) / 3.5)) }
        let k = pow(2.0, 0.6 * Double(contrast) / 100)
        l += (k - 1) * (l >= 0 ? 1.5 * tanh(l / 1.5) : 4 * tanh(l / 4))
        l += Double(whites) / 100 * hermite((l - 1) / 3)
        if blacks > 0 { l += Double(blacks) / 100 * (1 - hermite((l + 6) / 3)) }
        return l
    }

    /// The linear black point of negative Blacks (2.5): Y1 → Y'.
    func blackPoint(_ y1: Double) -> Double {
        guard blacks < 0 else { return y1 }
        let beta = Double(-blacks) / 100 * 0.0028125
        return y1 - beta * (1 - hermite(y1 / (8 * beta)))
    }

    /// T: luminance → luminance for Y ≥ F.
    func toneY(_ y: Double) -> Double { blackPoint(gray * pow(2.0, logMap(evOf(y)))) }

    /// Section 0.3 with the floor rule of ADR-086 (rule G), on one pixel that already had its
    /// exposure applied. Written from the ADR's text: the luminance is floored, Y_c = max(Y, F);
    /// t = T(Y_c); the pixel is multiplied by the gain max(t, 0)/Y_c and, when t is negative,
    /// becomes the neutral t. There is no separate branch for a pixel at or below the floor.
    func pixel(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let flooredY = max(lumaOf(r, g, b), floorY)
        let t = toneY(flooredY)
        let gain = t > 0 ? t / flooredY : 0
        let neutral = t < 0 ? t : 0
        return (gain * r + neutral, gain * g + neutral, gain * b + neutral)
    }

    var isIdentity: Bool { contrast == 0 && whites == 0 && blacks == 0 && highlights == 0 && shadows == 0 }
}

/// Exposure (OP-EXPOSURE-1), then tone.
func develop(_ r: Double, _ g: Double, _ b: Double, ev: Double, _ sliders: Sliders) -> (Double, Double, Double) {
    let gain = pow(2.0, ev)
    if sliders.isIdentity { return (r * gain, g * gain, b * gain) }
    return sliders.pixel(r * gain, g * gain, b * gain)
}

// Rec.2020 → linear sRGB (BT.709 primaries, D65), derived here from the chromaticities.
func invert3(_ m: [[Double]]) -> [[Double]] {
    let a = m[0][0], b = m[0][1], c = m[0][2], d = m[1][0], e = m[1][1], f = m[1][2], g = m[2][0], h = m[2][1], i = m[2][2]
    let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return [[(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
            [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
            [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det]]
}

func multiply3(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
    (0..<3).map { r in (0..<3).map { c in (0..<3).reduce(0.0) { $0 + a[r][$1] * b[$1][c] } } }
}

func rgbToXYZ(_ primaries: [(Double, Double)], white: (Double, Double)) -> [[Double]] {
    let columns = primaries.map { [$0.0 / $0.1, 1.0, (1 - $0.0 - $0.1) / $0.1] }
    let m = (0..<3).map { r in (0..<3).map { c in columns[c][r] } }
    let w = [white.0 / white.1, 1.0, (1 - white.0 - white.1) / white.1]
    let inverse = invert3(m)
    let s = (0..<3).map { r in (0..<3).reduce(0.0) { $0 + inverse[r][$1] * w[$1] } }
    return (0..<3).map { r in (0..<3).map { c in m[r][c] * s[c] } }
}

let d65 = (0.3127, 0.3290)
let toSRGB = multiply3(
    invert3(rgbToXYZ([(0.64, 0.33), (0.30, 0.60), (0.15, 0.06)], white: d65)),
    rgbToXYZ([(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)], white: d65)
)

func linearSRGB(_ r: Double, _ g: Double, _ b: Double) -> [Double] {
    (0..<3).map { toSRGB[$0][0] * r + toSRGB[$0][1] * g + toSRGB[$0][2] * b }
}

// MARK: - Analysis image, plateau rule, Auto Tone (sections 2.0.1, 2.0.3, 3)

struct Analysis {
    let width: Int
    let height: Int
    var rgb: [Float]
    var clipped: [Bool]
    var maxima: [Float]
    var plateau: [Bool]
    var fractions: [Double]
}

/// `pixels`: row-major from the top-left, `channels` Float32 per pixel (R, G, B first).
func analyze(_ pixels: [Float], width: Int, height: Int, channels: Int) -> Analysis {
    let long = max(width, height), short = min(width, height)
    let targetLong = min(1024, long)
    let targetShort = max(1, Int((Double(short) * Double(targetLong) / Double(long)).rounded(.toNearestOrAwayFromZero)))
    let aw = width >= height ? targetLong : targetShort
    let ah = width >= height ? targetShort : targetLong
    let sx = Double(width) / Double(aw), sy = Double(height) / Double(ah)
    var rgb = [Float](repeating: 0, count: aw * ah * 3)
    for j in 0..<ah {
        let y0 = Double(j) * sy, y1 = Double(j + 1) * sy
        for i in 0..<aw {
            let x0 = Double(i) * sx, x1 = Double(i + 1) * sx
            var sum = [0.0, 0.0, 0.0]
            var area = 0.0
            var y = Int(y0.rounded(.down))
            while y < height, Double(y) < y1 - 1e-9 {
                let wy = min(y1, Double(y + 1)) - max(y0, Double(y))
                var x = Int(x0.rounded(.down))
                while x < width, Double(x) < x1 - 1e-9 {
                    let weight = wy * (min(x1, Double(x + 1)) - max(x0, Double(x)))
                    if weight > 0 {
                        let index = (y * width + x) * channels
                        for channel in 0..<3 { sum[channel] += weight * Double(pixels[index + channel]) }
                        area += weight
                    }
                    x += 1
                }
                y += 1
            }
            for channel in 0..<3 { rgb[(j * aw + i) * 3 + channel] = Float(sum[channel] / area) }
        }
    }
    let count = aw * ah
    var maxima: [Float] = [-.infinity, -.infinity, -.infinity]
    for pixel in 0..<count { for channel in 0..<3 { maxima[channel] = max(maxima[channel], rgb[pixel * 3 + channel]) } }
    let thresholds = maxima.map { Double($0) * (1 - pow(2.0, -8.0)) }
    var fractions = [0.0, 0.0, 0.0]
    for channel in 0..<3 where maxima[channel] > 0 {
        var at = 0
        for pixel in 0..<count where Double(rgb[pixel * 3 + channel]) >= thresholds[channel] { at += 1 }
        fractions[channel] = Double(at) / Double(count)
    }
    let plateau = (0..<3).map { maxima[$0] > 0 && fractions[$0] >= 0.0005 }
    var clipped = [Bool](repeating: false, count: count)
    for pixel in 0..<count {
        for channel in 0..<3 where plateau[channel] && Double(rgb[pixel * 3 + channel]) >= thresholds[channel] { clipped[pixel] = true }
    }
    return Analysis(width: aw, height: ah, rgb: rgb, clipped: clipped, maxima: maxima, plateau: plateau, fractions: fractions)
}

func nearestRank(_ sorted: [Double], _ percentile: Double) -> Double {
    let index = Int((percentile * Double(sorted.count) / 100).rounded(.up)) - 1
    return sorted[min(sorted.count - 1, max(0, index))]
}

/// OP-AUTO-1 (section 3): Exposure, Highlights and Shadows from the bright and dark fractions
/// (steps 2 and 3), Contrast = 0, then Whites and Blacks with their clip caps.
func autoTone(_ analysis: Analysis) -> [String: Any] {
    var included: [Int] = []
    for pixel in 0..<(analysis.width * analysis.height) where !analysis.clipped[pixel] { included.append(pixel) }
    let n = included.count
    let clippedCount = analysis.width * analysis.height - n
    guard n > 0 else {
        return ["exposureHundredths": 0, "contrast": 0, "highlights": 0, "shadows": 0, "whites": 0, "blacks": 0, "included": 0,
                "clipped": clippedCount]
    }
    let l0 = included.map { evOf(lumaOf(Double(analysis.rgb[$0 * 3]), Double(analysis.rgb[$0 * 3 + 1]), Double(analysis.rgb[$0 * 3 + 2]))) }
    // The app stores L0 as Float32; statistics are taken on those stored values.
    let sorted = l0.map { Double(Float($0)) }.sorted()
    let low = Int((0.25 * Double(n)).rounded(.up)) - 1, high = Int((0.75 * Double(n)).rounded(.up)) - 1
    let lowIndex = min(n - 1, max(0, low)), highIndex = min(n - 1, max(0, high))
    let mean = sorted[lowIndex...highIndex].reduce(0, +) / Double(highIndex - lowIndex + 1)
    let hundredths = Int((min(max(-0.3 - mean, -3), 3) * 100).rounded(.toNearestOrAwayFromZero))
    let ev = Double(hundredths) / 100
    let p995 = nearestRank(sorted, 99.5) + ev
    let p005 = nearestRank(sorted, 0.5) + ev

    func channels(_ pixel: Int, _ sliders: Sliders) -> [Double] {
        let out = develop(Double(analysis.rgb[pixel * 3]), Double(analysis.rgb[pixel * 3 + 1]), Double(analysis.rgb[pixel * 3 + 2]),
                          ev: ev, sliders)
        return linearSRGB(out.0, out.1, out.2)
    }
    // Steps 2 and 3: the percentages of included pixels above +1.5 EV and below -3 EV after exposure.
    let gain = pow(2.0, ev)
    let after = included.map { evOf(lumaOf(Double(analysis.rgb[$0 * 3]), Double(analysis.rgb[$0 * 3 + 1]), Double(analysis.rgb[$0 * 3 + 2])) * gain) }
    let brightPercent = 100 * Double(after.filter { $0 > 1.5 }.count) / Double(n)
    let darkPercent = 100 * Double(after.filter { $0 < -3 }.count) / Double(n)
    let highlights = brightPercent > 5 ? -Int(min(60, 8 * (brightPercent - 5)).rounded(.toNearestOrAwayFromZero)) : 0
    let shadows = darkPercent > 10 ? Int(min(50, 5 * (darkPercent - 10)).rounded(.toNearestOrAwayFromZero)) : 0

    func highFraction(_ w: Int) -> Double {
        let sliders = Sliders(whites: w, highlights: highlights, shadows: shadows)
        return Double(included.filter { channels($0, sliders).contains { $0 >= 1 } }.count) / Double(n)
    }
    func lowFraction(_ w: Int, _ b: Int) -> Double {
        let sliders = Sliders(whites: w, blacks: b, highlights: highlights, shadows: shadows)
        return Double(included.filter { channels($0, sliders).contains { $0 <= 0 } }.count) / Double(n)
    }

    // Whites: the smallest w with P99.5(L') ≥ 2.4 (the map is monotonic in L, so the percentile of
    // L' is the map of the percentile); +100 when unreachable.
    var whites = 100
    for w in -100...100 where Sliders(whites: w, highlights: highlights, shadows: shadows).logMap(p995) >= 2.4 {
        whites = w
        break
    }
    let highBase = highFraction(0)
    var whitesCapped = false
    if whites > 0, highFraction(whites) - highBase > 0.001 {
        whitesCapped = true
        var best = 0
        for w in stride(from: whites, through: 0, by: -1) where highFraction(w) - highBase <= 0.001 {
            best = w
            break
        }
        whites = best
    }
    // Blacks: the largest b with P0.5(L') ≤ -6; -100 when none, +100 when all.
    func q(_ b: Int) -> Double {
        let sliders = Sliders(whites: whites, blacks: b, highlights: highlights, shadows: shadows)
        return evOf(sliders.blackPoint(gray * pow(2.0, sliders.logMap(p005))))
    }
    var blacks = -100
    for b in stride(from: 100, through: -100, by: -1) where q(b) <= -6 {
        blacks = b
        break
    }
    let lowBase = lowFraction(whites, 0)
    var blacksCapped = false
    if blacks < 0, lowFraction(whites, blacks) - lowBase > 0.001 {
        blacksCapped = true
        var best = 0
        for b in blacks...0 where lowFraction(whites, b) - lowBase <= 0.001 {
            best = b
            break
        }
        blacks = best
    }
    return ["exposureHundredths": hundredths, "contrast": 0, "highlights": highlights, "shadows": shadows, "whites": whites, "blacks": blacks,
            "brightPercent": brightPercent, "darkPercent": darkPercent,
            "included": n, "clipped": clippedCount, "trimmedMeanEV": mean, "whitesCapped": whitesCapped, "blacksCapped": blacksCapped,
            "highlightClipBaseline": highBase, "shadowClipBaseline": lowBase]
}

func analysisFacts(_ analysis: Analysis) -> [String: Any] {
    ["width": analysis.width, "height": analysis.height, "channelMaxima": analysis.maxima.map { Double($0) },
     "plateauChannels": analysis.plateau, "plateauFractions": analysis.fractions, "clipped": analysis.clipped.filter { $0 }.count]
}

// MARK: - Modes

func sliders(from object: [String: Any]) -> Sliders {
    func integer(_ key: String) -> Int { (object[key] as? NSNumber)?.intValue ?? 0 }
    return Sliders(contrast: integer("contrast"), whites: integer("whites"), blacks: integer("blacks"),
                   highlights: integer("highlights"), shadows: integer("shadows"))
}

func loadSpec(_ path: String) -> [String: Any] {
    guard let data = FileManager.default.contents(atPath: path),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { fail("cannot read the spec") }
    return object
}

/// ADR-101: the photo's recorded built-in lens correction (`providerConfig.builtInLensCorrection.value` of
/// the compared revision, read by the hook from the run catalog: the spec key "builtInLensCorrection",
/// "on" | "off"). The app decodes with it where the provider supports the control, so the oracle does
/// too; a recorded "on" the provider does not support is refused (this oracle cannot reproduce it); an
/// absent key (a recipe written before ADR-101) keeps the provider default. Returns the header entry
/// (reported under the same key, checked by the hook): what was recorded and what the filter holds.
func applyBuiltInLensCorrection(_ filter: CIRAWFilter, recorded: Any?) -> [String: Any] {
    let supported = filter.isLensCorrectionSupported
    var entry: [String: Any] = ["supported": supported, "providerDefault": filter.isLensCorrectionEnabled, "recorded": NSNull()]
    if let recorded {
        guard let value = recorded as? String, value == "on" || value == "off" else {
            fail("builtInLensCorrection must be \"on\" or \"off\"")
        }
        if value == "on" && !supported {
            fail("builtInLensCorrection \"on\" is recorded but the provider does not support lens correction for this file")
        }
        if supported { filter.isLensCorrectionEnabled = value == "on" }
        entry["recorded"] = value
    }
    entry["enabled"] = filter.isLensCorrectionEnabled
    return entry
}

/// The operator sheet's printed values (sections 2.1, 2.4, 2.5, 2.6). Each: (name, got, expected, tolerance).
func selftest() -> Never {
    var rows: [[String: Any]] = []
    var ok = true
    func check(_ name: String, _ got: Double, _ expected: Double, _ tolerance: Double) {
        let pass = abs(got - expected) <= tolerance
        ok = ok && pass
        rows.append(["name": name, "got": got, "expected": expected, "pass": pass])
    }
    func yAfter(_ y: Double, _ s: Sliders) -> Double { s.toneY(y) }
    // 2.1 Contrast.
    check("contrast L=1 c=+100 → L'", Sliders(contrast: 100).logMap(1), 1.45083, 5e-6)
    check("contrast Y=0.36 c=+100 → Y'", yAfter(0.36, Sliders(contrast: 100)), 0.492056, 5e-7)
    check("contrast L=-1 c=+100 → L'", Sliders(contrast: 100).logMap(-1), -1.50523, 5e-6)
    check("contrast Y=0.09 c=+100 → Y'", yAfter(0.09, Sliders(contrast: 100)), 0.0634091, 5e-8)
    check("contrast Y=1 c=+100 → Y'", yAfter(1, Sliders(contrast: 100)), 1.64543, 5e-6)
    check("contrast Y=1 c=-100 → Y'", yAfter(1, Sliders(contrast: -100)), 0.719961, 5e-7)
    check("contrast Y=0.18·2^-6 c=+100 → Y'", yAfter(gray * pow(2.0, -6.0), Sliders(contrast: 100)), 0.00077092, 5e-9)
    // 2.4 Whites.
    check("whites L=2.5 w=+100 → L'", Sliders(whites: 100).logMap(2.5), 3.0, 1e-12)
    check("whites L=2.5 w=+100 → Y'", yAfter(gray * pow(2.0, 2.5), Sliders(whites: 100)), 1.44, 1e-9)
    check("whites L=4 w=-100 → L'", Sliders(whites: -100).logMap(4), 3.0, 1e-12)
    check("whites Y=1 w=-100 → Y'", yAfter(1, Sliders(whites: -100)), 0.713524, 5e-7)
    check("whites L=1 w=+100 → L'", Sliders(whites: 100).logMap(1), 1.0, 1e-12)
    // 2.5 Blacks.
    check("blacks L=-4.5 b=+100 → L'", Sliders(blacks: 100).logMap(-4.5), -4.0, 1e-12)
    check("blacks L=-4.5 b=+100 → Y'", yAfter(gray * pow(2.0, -4.5), Sliders(blacks: 100)), 0.01125, 1e-9)
    check("blacks L=-7 b=+100 → L'", Sliders(blacks: 100).logMap(-7), -6.0, 1e-12)
    check("blacks Y1=0.0028125 b=-100 → Y'", Sliders(blacks: -100).blackPoint(0.0028125), 1.2085e-4, 5e-9)
    check("blacks Y1=0.0028125 b=-50 → Y'", Sliders(blacks: -50).blackPoint(0.0028125), 0.00162598, 5e-9)
    check("blacks Y1=0.0225 b=-100 unchanged", Sliders(blacks: -100).blackPoint(0.0225), 0.0225, 1e-15)
    check("blacks Y1=0.0027 b=-100 crushed", Sliders(blacks: -100).blackPoint(0.0027), -7.2e-7, 1e-7)
    // ADR-086 rule G at Y = 0, b = −100: T(F) = F − β(1 − S(F/(8β))) with β = 0.0028125 is negative,
    // so black becomes the neutral T(F) = −0.0028125 + 2⁻²⁰ + β·S(F/(8β)) = −0.00281154631 (the last
    // term is 1.5e-11). Before ADR-086 the pixel was shifted by T(F) − F = −0.0028125.
    let floorPixel = Sliders(blacks: -100).pixel(0, 0, 0)
    check("blacks Y=0 b=-100 → the neutral T(F)", floorPixel.0, -0.00281154631, 5e-11)
    check("blacks Y=0 b=-100 neutral", floorPixel.1 - floorPixel.0, 0, 0)
    check("blacks Y=0 b=+100 → black stays 0", Sliders(blacks: 100).pixel(0, 0, 0).0, 0, 0)
    // 2.6 Middle gray is invariant for every combination.
    var worstGray = 0.0
    for c in stride(from: -100, through: 100, by: 50) {
        for w in stride(from: -100, through: 100, by: 50) {
            for b in stride(from: -100, through: 100, by: 50) {
                worstGray = max(worstGray, abs(yAfter(gray, Sliders(contrast: c, whites: w, blacks: b)) - gray))
            }
        }
    }
    check("middle gray invariant (max |ΔY| over 125 combinations)", worstGray, 0, 1e-15)
    // Ratio preservation: every channel scales by the same factor.
    let ratio = Sliders(contrast: 40, whites: -30).pixel(0.30, 0.18, 0.06)
    check("ratio R'/G' = R/G", ratio.0 / ratio.1, 0.30 / 0.18, 1e-12)
    check("ratio B'/G' = B/G", ratio.2 / ratio.1, 0.06 / 0.18, 1e-12)
    // Highlights (2.2) and Shadows (2.3) with B = L: the sheet's flat-image values.
    check("highlights L=1.5 h=-100 → L'", Sliders(highlights: -100).logMap(1.5), 0.875, 1e-12)
    check("highlights L=1.5 h=-100 → Y'", yAfter(gray * pow(2.0, 1.5), Sliders(highlights: -100)), 0.330121, 5e-7)
    check("highlights L=1.5 h=+100 → L'", Sliders(highlights: 100).logMap(1.5), 2.125, 1e-12)
    check("highlights L=1.5 h=+100 → Y'", yAfter(gray * pow(2.0, 1.5), Sliders(highlights: 100)), 0.785166, 5e-7)
    check("highlights L=3 h=-100 → L'", Sliders(highlights: -100).logMap(3), 1.75, 1e-12)
    check("highlights L=3 h=-100 → Y'", yAfter(gray * 8, Sliders(highlights: -100)), 0.605445, 5e-7)
    check("highlights Y=1 h=-100 → L'", Sliders(highlights: -100).logMap(evOf(1)), 1.3258, 5e-5)
    check("highlights Y=1 h=-100 → Y'", yAfter(1, Sliders(highlights: -100)), 0.451198, 5e-7)
    check("highlights L=0 h=±100 unchanged", max(abs(Sliders(highlights: 100).logMap(0)), abs(Sliders(highlights: -100).logMap(0))), 0, 1e-15)
    check("shadows L=-2.25 s=+100 → L'", Sliders(shadows: 100).logMap(-2.25), -1.5, 1e-12)
    check("shadows L=-2.25 s=+100 → Y'", yAfter(gray * pow(2.0, -2.25), Sliders(shadows: 100)), 0.0636396, 5e-8)
    check("shadows L=-4 s=+100 → L'", Sliders(shadows: 100).logMap(-4), -2.5, 1e-12)
    check("shadows L=-4 s=+100 → Y'", yAfter(gray * pow(2.0, -4.0), Sliders(shadows: 100)), 0.0318198, 5e-8)
    check("shadows L=-6 s=-100 → L'", Sliders(shadows: -100).logMap(-6), -7.5, 1e-12)
    check("shadows L=-6 s=-100 → Y'", yAfter(gray * pow(2.0, -6.0), Sliders(shadows: -100)), 0.000994369, 5e-10)
    check("shadows L=-0.5 s=+100 unchanged", Sliders(shadows: 100).logMap(-0.5), -0.5, 1e-15)
    check("shadows L=0 s=+100 unchanged", Sliders(shadows: 100).logMap(0), 0, 1e-15)
    // T-RATIO with Highlights (2.6): Y 0.204408 → 0.202511, every channel × 0.990718.
    let toned = Sliders(highlights: -100).pixel(0.30, 0.18, 0.06)
    check("T-RATIO h=-100 → Y'", lumaOf(toned.0, toned.1, toned.2), 0.202511, 5e-7)
    check("T-RATIO h=-100 → factor", toned.0 / 0.30, 0.990718, 2e-6) // the sheet prints 0.990718; Float64 gives 0.9907195
    check("T-RATIO h=-100 same factor on B", toned.2 / 0.06, toned.0 / 0.30, 1e-12)
    // Floor test with Shadows (2.6 with ADR-086 rule G): a pixel below the floor takes the gain of the
    // floor. s = +100 lifts L(F) = −17.5 EV by the constant 1.5 EV, so the gain is 2^1.5 = 2.8284271247
    // on every channel (before ADR-086 the pixel was shifted by T(F) − F = 1.7437e-6).
    let lifted = Sliders(shadows: 100).pixel(-0.01, 0.002, 0.001)
    check("floor s=+100 → gain on R", lifted.0 / -0.01, 2.8284271247, 5e-10)
    check("floor s=+100 same gain on G", lifted.1 / 0.002, lifted.0 / -0.01, 1e-12)
    check("floor s=+100 same gain on B", lifted.2 / 0.001, lifted.0 / -0.01, 1e-12)
    check("floor s=+100 keeps the sign of a negative luminance", lumaOf(lifted.0, lifted.1, lifted.2) < 0 ? 1 : 0, 1, 0)
    emit(["result": ok ? "PASS" : "FAIL", "checks": rows])
}

func mathMode(_ spec: [String: Any]) -> Never {
    guard let cases = spec["cases"] as? [[String: Any]] else { fail("math needs cases") }
    let results: [[String: Any]] = cases.map { item in
        let s = sliders(from: item)
        let ev = (item["ev"] as? NSNumber)?.doubleValue ?? 0
        guard let rgb = (item["rgb"] as? [NSNumber])?.map(\.doubleValue), rgb.count == 3 else { fail("a case needs rgb") }
        let out = develop(rgb[0], rgb[1], rgb[2], ev: ev, s)
        let gain = pow(2.0, ev)
        let y = lumaOf(rgb[0] * gain, rgb[1] * gain, rgb[2] * gain)
        return ["name": item["name"] as? String ?? "", "rgb": [out.0, out.1, out.2], "y": y, "yOut": lumaOf(out.0, out.1, out.2),
                "l": evOf(y), "lOut": s.logMap(evOf(y))]
    }
    emit(["cases": results])
}

/// T-MONO: the minimum finite-difference slope of L → L' over every slider combination in
/// steps of `step` and `points` values of L on [-12, 8]. Negative Blacks act after the log
/// stages with dY'/dY1 ≥ 1, so the log slope is taken with Blacks ≥ 0 and the black point's own
/// monotonicity is checked in luminance.
func gridMode(_ spec: [String: Any]) -> Never {
    let step = (spec["step"] as? NSNumber)?.intValue ?? 25
    let points = (spec["points"] as? NSNumber)?.intValue ?? 4001
    let reserved = (spec["reserved"] as? NSNumber)?.boolValue ?? true
    let values = Array(stride(from: -100, through: 100, by: step))
    let local = reserved ? values : [0]
    let delta = 20.0 / Double(points - 1)
    var worst = Double.infinity
    var at: [String: Any] = [:]
    var combinations = 0
    for h in local {
        for s in local {
            for c in values {
                for w in values {
                    for b in values where b >= 0 {
                        combinations += 1
                        let sliders = Sliders(contrast: c, whites: w, blacks: b, highlights: h, shadows: s)
                        var previous = sliders.logMap(-12)
                        for index in 1..<points {
                            let l = -12 + Double(index) * delta
                            let current = sliders.logMap(l)
                            let slope = (current - previous) / delta
                            if slope < worst {
                                worst = slope
                                at = ["highlights": h, "shadows": s, "contrast": c, "whites": w, "blacks": b, "l": l]
                            }
                            previous = current
                        }
                    }
                }
            }
        }
    }
    // The black point: Y' − Y1' must grow at least as fast as Y1 for every negative Blacks value.
    var blackPointMinimum = Double.infinity
    for b in values where b < 0 {
        let sliders = Sliders(blacks: b)
        var previous = sliders.blackPoint(0)
        for index in 1...4000 {
            let y1 = Double(index) * 0.05 / 4000
            let current = sliders.blackPoint(y1)
            blackPointMinimum = min(blackPointMinimum, (current - previous) / (0.05 / 4000))
            previous = current
        }
    }
    emit(["minimumSlope": worst, "at": at, "combinations": combinations, "points": points, "step": step, "reserved": reserved,
          "blackPointMinimumSlope": blackPointMinimum, "threshold": 0.2])
}

func floats(atPath path: String, count: Int) -> [Float] {
    guard let data = FileManager.default.contents(atPath: path), data.count >= count * 4 else { fail("pixel file missing or short") }
    return data.withUnsafeBytes { raw in Array(raw.bindMemory(to: Float.self).prefix(count)) }
}

func analysisMode(_ spec: [String: Any]) -> Never {
    guard let width = (spec["width"] as? NSNumber)?.intValue, let height = (spec["height"] as? NSNumber)?.intValue,
          let channels = (spec["channels"] as? NSNumber)?.intValue, let path = spec["pixels"] as? String, width > 0, height > 0, channels >= 3
    else { fail("analysis needs width, height, channels, pixels") }
    let analysis = analyze(floats(atPath: path, count: width * height * channels), width: width, height: height, channels: channels)
    var facts = analysisFacts(analysis)
    if (spec["includeRGB"] as? NSNumber)?.boolValue == true { facts["rgb"] = analysis.rgb.map { Double($0) } }
    emit(["analysis": facts, "auto": autoTone(analysis)])
}

/// Decodes the RAW like Tests/IndependentVerifier/s04_oracle.swift (defaults, the provider orients).
func decode(_ spec: [String: Any], scaleToFit: Bool) -> (CIImage, Int, Int, [String: Any]) {
    guard let file = spec["file"] as? String, let filter = CIRAWFilter(imageURL: URL(fileURLWithPath: file)) else {
        fail("CIRAWFilter rejected the file")
    }
    var header: [String: Any] = ["defaultDecoder": filter.decoderVersion.rawValue]
    if let wanted = spec["decoder"] as? String {
        guard let version = filter.supportedDecoderVersions.first(where: { $0.rawValue == wanted }) else { fail("decoder \(wanted) not offered") }
        filter.decoderVersion = version
    }
    header["decoder"] = filter.decoderVersion.rawValue
    header["builtInLensCorrection"] = applyBuiltInLensCorrection(filter, recorded: spec["builtInLensCorrection"])
    filter.isDraftModeEnabled = false
    // S08 (additive; optional keys): the recipe's white balance, kelvin and tint on the provider's
    // scale, temperature first, then tint. The read-back is reported so the caller can check it.
    if let temperature = (spec["temperature"] as? NSNumber)?.floatValue, let tint = (spec["tint"] as? NSNumber)?.floatValue {
        filter.neutralTemperature = temperature
        filter.neutralTint = tint
        header["whiteBalance"] = [Double(filter.neutralTemperature), Double(filter.neutralTint)]
    }
    if let orientation = CGImagePropertyOrientation(rawValue: UInt32((spec["orientation"] as? NSNumber)?.intValue ?? 1)) {
        filter.orientation = orientation
    }
    if scaleToFit {
        let fitLongEdge = (spec["fitLongEdge"] as? NSNumber)?.doubleValue ?? 2560
        let native = filter.nativeSize
        filter.scaleFactor = Float(min(1.0, fitLongEdge / Double(max(native.width, native.height))))
    } else {
        filter.scaleFactor = 1
    }
    guard let output = filter.outputImage else { fail("no output image") }
    let moved = output.transformed(by: CGAffineTransform(translationX: -output.extent.minX, y: -output.extent.minY))
    let width = Int(moved.extent.width.rounded(.down)), height = Int(moved.extent.height.rounded(.down))
    guard width > 0, height > 0 else { fail("empty output") }
    return (moved.cropped(to: CGRect(x: 0, y: 0, width: width, height: height)), width, height, header)
}

let rec2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!

func renderMode(_ spec: [String: Any]) -> Never {
    let s = sliders(from: spec)
    let ev = (spec["ev"] as? NSNumber)?.doubleValue ?? 0
    let (image, width, height, header) = decode(spec, scaleToFit: true)
    // What matches the app's fit decode, and nothing more: (1) the provider context's working
    // format is RGBAh (the app's Develop provider context, makeEphemeralProviderContext() →
    // providerWorkingFormat(.halfFloat), MetalRenderContext.swift:139–148; ADR-079); (2) the
    // fit is rendered top-down in strips of max(1, min(H, (64 << 20) / (W · 16))) rows, the
    // app's rule at MetalRenderContext.swift:205 (renderProvider :131 ← CIRAWFilterProvider.swift:358),
    // because RAW 8 output depends on the render rectangle; (3) each strip is read as Float32
    // in extended linear Rec.2020 and stored as half (round to nearest even), as the app's
    // surface is; the points, the analysis (Auto Tone) and the clip counts all read that buffer.
    // The oracle renders on its own CIContext (not the app's Metal queue) through
    // CIContext.render(toBitmap:); the decode itself is defined above, and the tone math below
    // stays Float64 (independent of the app's kernel). exportMode keeps its RGBAf context.
    let context = CIContext(options: [.workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
    let stripRows = max(1, min(height, (64 << 20) / (width * 16)))
    var buffer = [Float](repeating: 0, count: width * height * 4)
    buffer.withUnsafeMutableBytes { raw in
        var top = 0
        while top < height {
            let rows = min(stripRows, height - top)
            context.render(image, toBitmap: raw.baseAddress! + top * width * 16, rowBytes: width * 16,
                           bounds: CGRect(x: 0, y: height - top - rows, width: width, height: rows), format: .RGBAf, colorSpace: rec2020)
            top += rows
        }
    }
    let stored = buffer.map { Float(Float16($0)) }
    var result: [String: Any] = header
    result["fitWidth"] = width
    result["fitHeight"] = height
    result["providerWorkingFormat"] = "RGBAh"
    result["stripRows"] = stripRows
    let points = (spec["points"] as? [[NSNumber]]) ?? []
    result["working"] = points.map { point -> Any in
        let x = Int((point[0].doubleValue * Double(width)).rounded(.down)), y = Int((point[1].doubleValue * Double(height)).rounded(.down))
        guard x >= 2, y >= 2, x < width - 2, y < height - 2 else { return NSNull() }
        var sums = [0.0, 0.0, 0.0]
        for yy in (y - 2)...(y + 2) {
            for xx in (x - 2)...(x + 2) {
                let index = (yy * width + xx) * 4
                let out = develop(Double(stored[index]), Double(stored[index + 1]), Double(stored[index + 2]), ev: ev, s)
                sums[0] += out.0
                sums[1] += out.1
                sums[2] += out.2
            }
        }
        return ["x": x, "y": y, "rgb": sums.map { $0 / 25 }] as [String: Any]
    }
    // "pointsOnly": the 5×5 means alone (I-TONE on many frames; the analysis and Auto are skipped).
    if (spec["pointsOnly"] as? NSNumber)?.boolValue == true { emit(result) }
    let analysis = analyze(stored, width: width, height: height, channels: 4)
    result["analysis"] = analysisFacts(analysis)
    result["auto"] = autoTone(analysis)
    // Whole fit image, after exposure and tone: clip counts with the diagnostic's thresholds.
    var high = [0, 0, 0], low = [0, 0, 0], highPixels = 0, lowPixels = 0
    for pixel in 0..<(width * height) {
        let out = develop(Double(stored[pixel * 4]), Double(stored[pixel * 4 + 1]), Double(stored[pixel * 4 + 2]), ev: ev, s)
        let v = linearSRGB(out.0, out.1, out.2)
        var anyHigh = false, anyLow = false
        for channel in 0..<3 {
            if v[channel] >= 1 { high[channel] += 1; anyHigh = true }
            if v[channel] <= 0 { low[channel] += 1; anyLow = true }
        }
        if anyHigh { highPixels += 1 }
        if anyLow { lowPixels += 1 }
    }
    result["clip"] = ["highlight": high, "shadow": low, "highlightPixels": highPixels, "shadowPixels": lowPixels, "pixels": width * height]
    emit(result)
}

func exportMode(_ spec: [String: Any]) -> Never {
    let s = sliders(from: spec)
    let ev = (spec["ev"] as? NSNumber)?.doubleValue ?? 0
    guard let out = spec["out"] as? String else { fail("export needs out") }
    let (image, width, height, decodeHeader) = decode(spec, scaleToFit: false)
    var header = decodeHeader
    let context = CIContext(options: [.workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
    FileManager.default.createFile(atPath: out + ".f32", contents: nil)
    guard let handle = FileHandle(forWritingAtPath: out + ".f32") else { fail("cannot write output") }
    let stripRows = 256
    var strip = [Float](repeating: 0, count: width * stripRows * 4)
    var rgb = [Float](repeating: 0, count: width * stripRows * 3)
    var top = 0
    while top < height {
        let rows = min(stripRows, height - top)
        let bounds = CGRect(x: 0, y: height - top - rows, width: width, height: rows)
        strip.withUnsafeMutableBytes { raw in
            context.render(image, toBitmap: raw.baseAddress!, rowBytes: width * 16, bounds: bounds, format: .RGBAf, colorSpace: rec2020)
        }
        for index in 0..<(rows * width) {
            let pixel = develop(Double(strip[index * 4]), Double(strip[index * 4 + 1]), Double(strip[index * 4 + 2]), ev: ev, s)
            rgb[index * 3] = Float(pixel.0)
            rgb[index * 3 + 1] = Float(pixel.1)
            rgb[index * 3 + 2] = Float(pixel.2)
        }
        rgb.withUnsafeBytes { raw in handle.write(Data(bytes: raw.baseAddress!, count: rows * width * 12)) }
        top += rows
    }
    try? handle.close()
    header["width"] = width
    header["height"] = height
    header["orientation"] = (spec["orientation"] as? NSNumber)?.intValue ?? 1
    header["colorSpace"] = "extended-linear-rec2020"
    header["layout"] = "float32 RGB little-endian top-down"
    header["recipeApplied"] = ["ev": ev, "contrast": s.contrast, "highlights": s.highlights, "shadows": s.shadows,
                               "whites": s.whites, "blacks": s.blacks]
    guard let json = try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]) else { fail("header is not JSON") }
    FileManager.default.createFile(atPath: out + ".json", contents: json)
    emit(header)
}

// MARK: - lens-state (ADR-101)

/// `lens-state <spec.json>`: the fit decode's header (decoder, builtInLensCorrection) and size, without
/// rendering: the hook self-test that the spec's recorded value reaches the filter.
func lensStateMode(_ spec: [String: Any]) -> Never {
    let (_, width, height, header) = decode(spec, scaleToFit: true)
    var result = header
    result["fitWidth"] = width
    result["fitHeight"] = height
    emit(result)
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { fail("usage: s09_oracle selftest | (math|grid|analysis|render|export|lens-state) <spec.json>") }
switch arguments[1] {
case "selftest":
    selftest()
case "math", "grid", "analysis", "render", "export", "lens-state":
    guard arguments.count == 3 else { fail("usage: s09_oracle \(arguments[1]) <spec.json>") }
    let spec = loadSpec(arguments[2])
    switch arguments[1] {
    case "lens-state": lensStateMode(spec)
    case "math": mathMode(spec)
    case "grid": gridMode(spec)
    case "analysis": analysisMode(spec)
    case "render": renderMode(spec)
    default: exportMode(spec)
    }
default:
    fail("unknown mode \(arguments[1])")
}
