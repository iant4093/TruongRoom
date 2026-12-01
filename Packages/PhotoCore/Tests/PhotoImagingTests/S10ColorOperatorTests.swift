import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

let s10Evidence: URL? = ProcessInfo.processInfo.environment["TR_S10_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `--s10-evidence` was given.
func writeS10Evidence(_ name: String, _ object: Any) {
    guard let s10Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s10Evidence, withIntermediateDirectories: true)
    try? data.write(to: s10Evidence.appending(path: name))
}

/// The independent S10 oracle (Tests/IndependentVerifier/s10_color.py): standard-library Python,
/// Float64, no code shared with PhotoImaging; run in its own process.
enum S10Oracle {
    static let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s10_color.py").path(percentEncoded: false)

    static func call(_ arguments: [String], spec: [String: Any]? = nil) throws -> [String: Any] {
        var all = [script] + arguments
        var specURL: URL?
        if let spec {
            let url = FileManager.default.temporaryDirectory.appending(path: "s10-spec-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: spec).write(to: url)
            all.append(url.path(percentEncoded: false))
            specURL = url
        }
        defer { if let specURL { try? FileManager.default.removeItem(at: specURL) } }
        let result = try S09Oracle.run("/usr/bin/python3", all)
        guard result.status == 0, let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw S09Oracle.Unavailable(description: "s10_color.py \(arguments) exit \(result.status): \(result.stderr.suffix(400))")
        }
        return object
    }

    static func doubles(_ value: Any?) -> [Double] { (value as? [NSNumber])?.map(\.doubleValue) ?? [] }
}

/// A small deterministic generator (SplitMix64) for the precision tests.
struct S10Random {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}

/// OP-PRESENCE-1 and OP-HSL-1 (S10): the pinned Oklab and its one constants table, the CPU
/// reference against the operator sheet's printed values and the independent oracle (FIX), the
/// build-time monotonicity facts (MONO), neutral invariance (NEUT), identity (T-ID), the graph
/// nodes, the GPU kernels against the CPU reference (T-OK), bands (T-TILE) and the targeted
/// tool's stage sample.
@Suite("S10 imaging: Oklab, Presence, color mixer (T-OK, FIX, MONO, NEUT, T-ID, T-TILE), stage sample", .serialized)
struct S10ColorOperatorTests {
    typealias Vector = Oklab.Vector

    static let pixel = Vector(0.30, 0.18, 0.06)
    static let blue = Vector(0.05, 0.20, 0.40)

    static func presence(_ saturation: Int = 0, _ vibrance: Int = 0) throws -> PresenceOperator {
        PresenceOperator(try PresenceValues(saturation: saturation, vibrance: vibrance, version: 1))
    }

    static func bands(_ values: [HueBand: Int]) -> [Int] { HueBand.allCases.map { values[$0] ?? 0 } }

    static func mixerValues(mode: MixerMode = .color, hue: [HueBand: Int] = [:], sat: [HueBand: Int] = [:], lum: [HueBand: Int] = [:],
                            gray: [HueBand: Int] = [:]) throws -> ColorMixerValues {
        try ColorMixerValues(mode: mode, hue: bands(hue), saturation: bands(sat), luminance: bands(lum), gray: bands(gray))
    }

    static func near(_ a: Vector, _ b: Vector, _ tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.z - b.z) <= tolerance
    }

    // MARK: The one constants table

    @Test("One table: the committed Swift constants are the table's; the Metal header generated from it agrees with the CPU reference")
    func constantsTable() throws {
        let generator = repositoryRoot.appending(path: "Scripts/gen-color-constants.sh").path(percentEncoded: false)
        let check = try S09Oracle.run("/bin/zsh", [generator, "--check-swift"])
        #expect(check.status == 0, "ColorConstants.generated.swift is stale: \(check.stderr)")
        let header = FileManager.default.temporaryDirectory.appending(path: "s10-constants-\(UUID().uuidString).h")
        defer { try? FileManager.default.removeItem(at: header) }
        let made = try S09Oracle.run("/bin/zsh", [generator, "--metal", header.path(percentEncoded: false)])
        #expect(made.status == 0, "\(made.stderr)")
        let text = try String(contentsOf: header, encoding: .utf8)
        /// The numbers of one `#define NAME …` line.
        func numbers(_ name: String) throws -> [Double] {
            let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("#define \(name) ") }, "\(name) is not in the header")
            let body = line.dropFirst("#define \(name) ".count).replacingOccurrences(of: "float3", with: "")
            return body.split(whereSeparator: { !"0123456789.-e".contains($0) }).compactMap { Double($0) }
        }
        // Forward matrices: the table's digits. Inverses and gaps: derived in the script, equal to the CPU's within float32.
        for row in 0..<3 {
            #expect(try numbers("TR_OKLAB_M1_ROW\(row)") == [Oklab.rgbToLMS[row].x, Oklab.rgbToLMS[row].y, Oklab.rgbToLMS[row].z])
            #expect(try numbers("TR_OKLAB_M2_ROW\(row)") == [Oklab.lmsPrimeToLab[row].x, Oklab.lmsPrimeToLab[row].y, Oklab.lmsPrimeToLab[row].z])
            let inverse1 = try numbers("TR_OKLAB_M1_INVERSE_ROW\(row)")
            let inverse2 = try numbers("TR_OKLAB_M2_INVERSE_ROW\(row)")
            let cpu1 = [Oklab.lmsToRGB[row].x, Oklab.lmsToRGB[row].y, Oklab.lmsToRGB[row].z]
            let cpu2 = [Oklab.labToLMSPrime[row].x, Oklab.labToLMSPrime[row].y, Oklab.labToLMSPrime[row].z]
            #expect(inverse1.count == 3 && zip(inverse1, cpu1).allSatisfy { abs($0 - $1) <= 5e-8 * max(1, abs($1)) }, "\(inverse1) vs \(cpu1)")
            #expect(inverse2.count == 3 && zip(inverse2, cpu2).allSatisfy { abs($0 - $1) <= 5e-8 * max(1, abs($1)) }, "\(inverse2) vs \(cpu2)")
        }
        #expect(try numbers("TR_BAND_CENTERS") == HueBands.centers)
        let gaps = try numbers("TR_BAND_GAPS")
        #expect(gaps.count == 8 && zip(gaps, HueBands.gaps).allSatisfy { abs($0 - $1) <= 1e-6 })
        #expect(try numbers("TR_BAND_COUNT") == [8])
        #expect(try numbers("TR_MIXER_NEUTRAL_CHROMA") == [ColorMixerOperator.neutralChroma])
        #expect(try numbers("TR_MIXER_LUMINANCE_GAIN") == [ColorMixerOperator.luminanceGain])
        #expect(try numbers("TR_PRESENCE_VIBRANCE_CHROMA") == [PresenceOperator.vibranceChroma])
        #expect(try numbers("TR_PRESENCE_SKIN_HUE") == [PresenceOperator.skinHue] && numbers("TR_PRESENCE_SKIN_WIDTH") == [PresenceOperator.skinWidth])
        #expect(try numbers("TR_PRESENCE_SKIN_DEPTH") == [PresenceOperator.skinDepth])
        // The kernels take every number from that header: no decimal literal of the sheet is typed in the shader.
        let shader = try String(contentsOf: repositoryRoot.appending(path: "Packages/PhotoCore/Sources/PhotoImaging/Shaders/TRColorKernels.ci.metal"),
                                encoding: .utf8)
        let code = shader.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        for literal in ["0.6167", "0.2104", "29.23", "0.04", "0.25", "0.7827"] {
            #expect(!code.contains(literal), "\(literal) is typed in the shader instead of coming from the table")
        }
    }

    // MARK: Pinned Oklab (operator sheet 0.4)

    @Test("Oklab: rows sum to 1 and 0; grays have a = b = 0 within 4e-16; exact inverses; signed cube root round trip; the sheet's pixel")
    func pinnedOklab() throws {
        for row in Oklab.rgbToLMS { #expect(abs(row.x + row.y + row.z - 1) <= 1e-15) }
        #expect(abs(Oklab.lmsPrimeToLab[1].x + Oklab.lmsPrimeToLab[1].y + Oklab.lmsPrimeToLab[1].z) <= 5e-16)
        #expect(abs(Oklab.lmsPrimeToLab[2].x + Oklab.lmsPrimeToLab[2].y + Oklab.lmsPrimeToLab[2].z) <= 5e-16)
        #expect(Oklab.lmsPrimeToLab[2].y == 0.7827717289, "the b row's middle coefficient absorbs the residual sum (not 0.7827717662)")
        for gray in [0.18, 0.02, 1.0, 4.0, 0.0] {
            let lab = Oklab.lab(fromRGB: Vector(gray, gray, gray))
            #expect(abs(lab.y) <= 4e-16 * max(1, gray) && abs(lab.z) <= 4e-16 * max(1, gray), "gray \(gray): \(lab)")
            #expect(abs(lab.x - cbrt(gray) * 0.9999999935) <= 1e-12, "L of a neutral is cbrt(Y) times the L row's sum")
        }
        for matrix in [(Oklab.rgbToLMS, Oklab.lmsToRGB), (Oklab.lmsPrimeToLab, Oklab.labToLMSPrime)] {
            for (index, basis) in [Vector(1, 0, 0), Vector(0, 1, 0), Vector(0, 0, 1)].enumerated() {
                let back = Oklab.multiply(matrix.1, Oklab.multiply(matrix.0, basis))
                #expect(Self.near(back, basis, 1e-14), "inverse · forward, column \(index)")
            }
        }
        for rgb in [Vector(0.3, -0.02, 1.7), Vector(-0.125, 0, 2047), Vector(1e-9, 4, 0.5), Vector(0, 0, 0)] {
            let back = Oklab.rgb(fromLab: Oklab.lab(fromRGB: rgb))
            #expect(Self.near(back, rgb, 1e-12 * max(1, abs(rgb.x), abs(rgb.y), abs(rgb.z))), "\(rgb) → \(back)")
        }
        let lab = Oklab.lab(fromRGB: Self.pixel)
        #expect(abs(lab.x - 0.5949139) <= 5e-8 && abs(lab.y - 0.0429446) <= 5e-8 && abs(lab.z - 0.0883685) <= 5e-8)
        #expect(abs(Oklab.hue(lab) - 64.0816) <= 5e-5 && abs(Oklab.chroma(lab) - 0.098251) <= 5e-7)
        #expect(Oklab.hue(Vector(0.5, 0, 0)) == 0 && abs(Oklab.hue(Vector(0.5, 0, -0.1)) - 270) <= 1e-12
            && abs(Oklab.hue(Vector(0.5, -0.1, 0)) - 180) <= 1e-12)
        #expect(Oklab.hueDelta(10, 350) == 20 && Oklab.hueDelta(350, 10) == -20 && Oklab.hueDelta(180, 0) == -180 && Oklab.hueDelta(64, 50) == 14)
        #expect(Oklab.smoothstep(-1) == 0 && Oklab.smoothstep(0.5) == 0.5 && Oklab.smoothstep(2) == 1)
        #expect(Oklab.bump(0, center: 0, width: 25) == 1 && Oklab.bump(25, center: 0, width: 25) == 0 && Oklab.bump(-40, center: 0, width: 25) == 0)
    }

    // MARK: FIX (the sheet's printed values, to half their last digit)

    @Test("FIX-PRES: Saturation and Vibrance fixtures of the operator sheet (1.1, 1.2)")
    func presenceFixtures() throws {
        let lab = Oklab.lab(fromRGB: Self.pixel)
        let hue = Oklab.hue(lab), chroma = Oklab.chroma(lab)
        let gray = try Self.presence(-100).apply(Self.pixel)
        #expect(Self.near(gray, Vector(0.2105534, 0.2105534, 0.2105534), 5e-8), "\(gray)")
        #expect(max(gray.x, gray.y, gray.z) - min(gray.x, gray.y, gray.z) <= 1e-15, "Saturation −100 is exactly neutral")
        #expect(try abs(Self.presence(50).chroma(chroma, hue: hue) - 0.147376) <= 5e-7)
        #expect(try Self.near(Self.presence(50).apply(Self.pixel), Vector(0.3501284, 0.1590677, 0.0079452), 5e-8))
        #expect(abs(PresenceOperator.skinProtection(hue: hue) - 0.797193) <= 5e-7)
        #expect(PresenceOperator.skinProtection(hue: 50) == 0.5 && PresenceOperator.skinProtection(hue: 75) == 1
            && PresenceOperator.skinProtection(hue: 300) == 1)
        #expect(abs(PresenceOperator.skinProtection(hue: 40) - 0.676) <= 5e-4 && abs(PresenceOperator.skinProtection(hue: 60) - 0.676) <= 5e-4)
        #expect(try abs(Self.presence(0, 100).chroma(chroma, hue: hue) - 0.149792) <= 5e-7)
        #expect(try Self.near(Self.presence(0, 100).apply(Self.pixel), Vector(0.3526852, 0.1579491, 0.0057361), 5e-8))
        #expect(try abs(Self.presence(30, 40).chroma(chroma, hue: hue) - 0.147424) <= 5e-7)
        let blueLab = Oklab.lab(fromRGB: Self.blue)
        #expect(abs(Oklab.hue(blueLab) - 223.0753) <= 5e-5 && abs(Oklab.chroma(blueLab) - 0.147940) <= 5e-7)
        #expect(try abs(Self.presence(0, 100).chroma(Oklab.chroma(blueLab), hue: Oklab.hue(blueLab)) - 0.201776) <= 5e-7)
        #expect(try Self.near(Self.presence(0, 100).apply(Self.blue), Vector(0.0170169, 0.2057804, 0.5146927), 5e-8))
        #expect(try abs(Self.presence(0, -100).chroma(Oklab.chroma(blueLab), hue: Oklab.hue(blueLab)) - 0.094104) <= 5e-7)
        // At or above chroma 0.25 Vibrance changes nothing.
        #expect(try Self.presence(0, 100).chroma(0.25, hue: 200) == 0.25 && Self.presence(0, -100).chroma(0.4, hue: 200) == 0.4)
        writeS10Evidence("FIX-presence.json", ["pixelHue": hue, "pixelChroma": chroma, "saturationMinus100": [gray.x, gray.y, gray.z]])
    }

    @Test("FIX-HSL: band centers, gaps, bounds, weights and the hue, saturation and luminance fixtures of the sheet (1.3)")
    func mixerFixtures() throws {
        #expect(HueBands.centers == [29.23, 52.77, 109.79, 142.51, 194.81, 264.06, 293.77, 328.35])
        for (gap, expected) in zip(HueBands.gaps, [23.54, 57.02, 32.72, 52.30, 69.25, 29.71, 34.58, 60.88]) { #expect(abs(gap - expected) <= 1e-9) }
        for (up, expected) in zip(HueBands.hueUp, [7.06, 17.11, 9.82, 15.69, 20.78, 8.91, 10.37, 18.26]) { #expect(abs(up - expected) <= 6e-3) }
        for (down, expected) in zip(HueBands.hueDown, [18.26, 7.06, 17.11, 9.82, 15.69, 20.78, 8.91, 10.37]) { #expect(abs(down - expected) <= 6e-3) }
        #expect(abs(HueBands.hueUp[0] - 0.3 * 23.54) <= 1e-12 && abs(HueBands.hueDown[0] - 0.3 * 60.88) <= 1e-12, "the exact 0.3 · gap, not the printed rounding")
        let hue = Oklab.hue(Oklab.lab(fromRGB: Self.pixel))
        let weights = HueBands.weights(hue: hue)
        #expect(abs(weights[1] - 0.906) <= 5e-4 && abs(weights[2] - 0.094) <= 5e-4 && weights[0] == 0 && weights[3...].allSatisfy { $0 == 0 })
        var worst = 0.0
        for step in 0..<7200 { worst = max(worst, abs(HueBands.weights(hue: Double(step) * 0.05).reduce(0, +) - 1)) }
        #expect(worst <= 2.3e-16, "a partition of unity: \(worst)")
        for (index, center) in HueBands.centers.enumerated() {
            #expect(HueBands.weights(hue: center)[index] == 1 && HueBands.dominantBand(hue: center).rawValue == index)
        }
        #expect(HueBands.dominantBand(hue: 45.6) == .orange && HueBands.dominantBand(hue: 10) == .red && HueBands.dominantBand(hue: 350) == .magenta)

        func apply(_ values: ColorMixerValues, _ rgb: Vector = Self.pixel) -> Vector { ColorMixerOperator(values).apply(rgb) }
        #expect(try Self.near(apply(Self.mixerValues(hue: [.orange: 100])), Vector(0.275991, 0.194863, 0.0509901), 5e-7))
        #expect(try Self.near(apply(Self.mixerValues(sat: [.orange: -100])), Vector(0.2183389, 0.2083731, 0.1934688), 5e-8))
        #expect(try Self.near(apply(Self.mixerValues(lum: [.orange: 100])), Vector(0.575299, 0.3864198, 0.1783018), 5e-7))
        #expect(try Self.near(apply(Self.mixerValues(sat: [.red: 50])), Self.pixel, 1e-14), "w_red = 0 at the pixel: unchanged")
        // Hue displacement fixtures h → h′ (n = 1).
        let cases: [([HueBand: Int], Double, Double, Double)] = [
            ([.red: 100], 29.23, 36.292, 5e-4), ([.red: 100], 40, 44.000841, 5e-7), ([.red: 100], 0, 3.751331, 5e-7),
            ([.red: 100], 52.77, 52.77, 1e-12), ([.red: 100], 80, 80, 1e-12), ([.red: -100], 29.23, 10.966, 5e-4),
            ([.orange: 50], 52.77, 61.323, 5e-4), ([.blue: -100], 264.06, 243.285, 5e-4),
        ]
        for (hueValues, h, expected, tolerance) in cases {
            let shifted = h + ColorMixerOperator(try Self.mixerValues(hue: hueValues)).hueShift(hue: h)
            #expect(abs(shifted - expected) <= tolerance, "\(hueValues) at \(h): \(shifted)")
        }
    }

    @Test("FIX-BW: the Black & White fixtures (1.4); stored-but-inert values change nothing (0.6)")
    func blackAndWhiteFixtures() throws {
        func apply(_ values: ColorMixerValues, _ rgb: Vector = Self.pixel) -> Vector { ColorMixerOperator(values).apply(rgb) }
        #expect(try Self.near(apply(Self.mixerValues(mode: .grayscale)), Vector(0.2105534, 0.2105534, 0.2105534), 5e-8))
        #expect(try Self.near(apply(Self.mixerValues(mode: .grayscale, gray: [.orange: 50])), Vector(0.3085906, 0.3085906, 0.3085906), 5e-8))
        let gray = Vector(0.18, 0.18, 0.18)
        #expect(try Self.near(apply(Self.mixerValues(mode: .grayscale, gray: [.orange: 100]), gray), gray, 1e-12), "a gray input is invariant")
        // In Black & White the HSL arrays are inert; the operator built from them is the plain mix.
        let withHSL = try Self.mixerValues(mode: .grayscale, hue: [.orange: 100], sat: [.orange: -50], lum: [.orange: 70], gray: [.orange: 50])
        #expect(try apply(withHSL) == apply(Self.mixerValues(mode: .grayscale, gray: [.orange: 50])))
        // In Color a stored B&W mix has no node at all.
        let stored = try Self.mixerValues(gray: [.orange: 80])
        #expect(stored.isRenderIdentity && DevelopGraph.nodes(DevelopValues(colorMixer: stored)).isEmpty)
        let out = apply(try Self.mixerValues(mode: .grayscale, gray: [.orange: 50]))
        #expect(out.x == out.y && out.y == out.z, "Black & White output is neutral")
    }

    // MARK: FIX against the independent oracle

    @Test("FIX: the independent oracle reproduces the sheet's values itself (its selftest)")
    func oracleSelftest() throws {
        let result = try S10Oracle.call(["selftest"])
        #expect(result["result"] as? String == "PASS", "\(result)")
        #expect((result["checks"] as? [[String: Any]])?.count ?? 0 >= 110)
    }

    static let agreementPixels: [[Double]] = [
        [0.30, 0.18, 0.06], [0.05, 0.20, 0.40], [0.18, 0.18, 0.18], [1, 1, 1], [0.02, 0.1, 0.3], [1.4, 0.9, 0.2], [4.0, 3.5, 3.0],
        [0.9, -0.05, 0.4], [0.6, 0.1, 0.1], [0.1, 0.6, 0.1], [0.1, 0.1, 0.6], [0.5, 0.5, 0.05], [0.05, 0.5, 0.5], [0.5, 0.05, 0.5],
        [0.21, 0.2, 0.19], [0.0005, 0.0004, 0.0001], [2047, 2047, 2047], [0.31, 0.3, 0.3],
    ]

    @Test("FIX: the CPU reference agrees with the independent oracle to 1e-9 on presence × mixer combinations × 18 pixels")
    func oracleAgreement() throws {
        var cases: [[String: Any]] = []
        var expectations: [(PresenceValues, ColorMixerValues, [Double])] = []
        var rng = S10Random(state: 0x5EED_1010)
        func band() -> [Int] { (0..<8).map { _ in Int(rng.next() % 5) * 50 - 100 } }
        var settings: [(Int, Int, String, [Int], [Int], [Int], [Int])] = [
            (0, 0, "color", Self.bands([.orange: 100]), Self.bands([:]), Self.bands([:]), Self.bands([:])),
            (-100, 0, "color", Self.bands([:]), Self.bands([:]), Self.bands([:]), Self.bands([:])),
            (100, 100, "color", Self.bands([:]), Self.bands([:]), Self.bands([:]), Self.bands([:])),
            (0, -100, "grayscale", Self.bands([:]), Self.bands([:]), Self.bands([:]), Self.bands([.orange: 40, .blue: -30])),
            (30, 40, "color", [100, -100, 100, -100, 100, -100, 100, -100], [-100, 100, -100, 100, -100, 100, -100, 100],
             [100, 100, -100, -100, 100, 100, -100, -100], Self.bands([:])),
        ]
        for index in 0..<40 {
            settings.append((Int(rng.next() % 9) * 25 - 100, Int(rng.next() % 9) * 25 - 100, index % 4 == 3 ? "grayscale" : "color",
                             band(), band(), band(), band()))
        }
        for (saturation, vibrance, mode, hue, sat, lum, gray) in settings {
            let presence = try PresenceValues(saturation: saturation, vibrance: vibrance, version: 1)
            let mixer = try ColorMixerValues(mode: try #require(MixerMode(rawValue: mode)), hue: hue, saturation: sat, luminance: lum, gray: gray)
            for pixel in Self.agreementPixels {
                cases.append(["saturation": saturation, "vibrance": vibrance, "mode": mode, "hue": hue, "sat": sat, "lum": lum, "gray": gray,
                              "rgb": pixel])
                expectations.append((presence, mixer, pixel))
            }
        }
        let result = try S10Oracle.call(["math"], spec: ["cases": cases])
        let rows = try #require(result["cases"] as? [[String: Any]])
        #expect(rows.count == cases.count)
        var worst = 0.0
        var mismatches = 0
        for (row, expectation) in zip(rows, expectations) {
            let oracle = S10Oracle.doubles(row["rgb"])
            let (presence, mixer, pixel) = expectation
            // The graph: an operation at render identity has no node at all.
            var ours = Vector(pixel[0], pixel[1], pixel[2])
            if !presence.isRenderIdentity { ours = PresenceOperator(presence).apply(ours) }
            if !mixer.isRenderIdentity { ours = ColorMixerOperator(mixer).apply(ours) }
            for (a, b) in zip([ours.x, ours.y, ours.z], oracle) {
                let error = abs(a - b) / max(1, abs(b))
                worst = max(worst, error)
                if error > 1e-9 { mismatches += 1 }
            }
        }
        #expect(mismatches == 0, "worst relative error \(worst)")
        // The oracle's Oklab facts of the sheet's pixel are ours too.
        let facts = try #require(rows.first?["input"] as? [String: Any])
        let lab = Oklab.lab(fromRGB: Self.pixel)
        #expect(abs(((facts["hue"] as? NSNumber)?.doubleValue ?? -1) - Oklab.hue(lab)) <= 1e-9)
        #expect(zip(S10Oracle.doubles(facts["weights"]), HueBands.weights(hue: Oklab.hue(lab))).allSatisfy { abs($0 - $1) <= 1e-12 })
        writeS10Evidence("FIX-oracle-agreement.json", ["cases": cases.count, "worstError": worst, "tolerance": 1e-9])
    }

    // MARK: MONO (build-time; never a runtime rejection)

    /// The extreme slope of h → h′ inside each segment (n = 1): the shift between centers i and
    /// i+1 is δ_i + (δ_{i+1} − δ_i)·sin²(πt/2), whose slope is extreme at t = ½.
    static func segmentSlopes(_ hue: [Int]) -> [Double] {
        let deltas = HueBands.hueDeltas(hue)
        return (0..<8).map { 1 + (deltas[($0 + 1) % 8] - deltas[$0]) * Double.pi / (2 * HueBands.gaps[$0]) }
    }

    /// The least and greatest finite-difference slope of h → h′ on a 0.05° wheel.
    static func measuredSlopes(_ hue: [Int]) throws -> (least: Double, greatest: Double) {
        let mixer = ColorMixerOperator(try ColorMixerValues(hue: hue))
        let step = 0.05
        var least = Double.infinity, greatest = -Double.infinity
        var previous = mixer.hueShift(hue: 0)
        for index in 1...7200 {
            let current = mixer.hueShift(hue: (Double(index) * step).truncatingRemainder(dividingBy: 360))
            let slope = 1 + (current - previous) / step
            least = min(least, slope)
            greatest = max(greatest, slope)
            previous = current
        }
        return (least, greatest)
    }

    @Test("MONO-HSL: the hue map never folds (≥ 0.0575 over all 3⁸ extremes); it stretches by at most 3.36 (combinations); Orange +100 is 2.14")
    func hueMonotonicity() throws {
        var least = Double.infinity, greatest = -Double.infinity
        var leastAt: [Int] = [], greatestAt: [Int] = []
        var combination = [Int](repeating: -100, count: 8)
        for code in 0..<6561 {
            var rest = code
            for index in 0..<8 {
                combination[index] = (rest % 3) * 100 - 100
                rest /= 3
            }
            let slopes = Self.segmentSlopes(combination)
            if let low = slopes.min(), low < least { least = low; leastAt = combination }
            if let high = slopes.max(), high > greatest { greatest = high; greatestAt = combination }
        }
        #expect(least >= 0.0575, "minimum dh′/dh \(least) at \(leastAt)")
        #expect(abs(least - (1 - 0.3 * Double.pi)) <= 1e-12, "the analytic bound 1 − 0.3π")
        // ADR-060 item 3: a stretch, never a fold. Combinations reach 3.36 (Red −100 with Orange +100).
        #expect(abs(greatest - 3.3602) <= 5e-4, "maximum slope \(greatest) at \(greatestAt)")
        #expect(greatestAt[0] == -100 && greatestAt[1] == 100)
        // One band alone: Orange +100 stretches red…orange by 2.14 (the figure ADR-060 names); the
        // largest single-band stretch of the sheet's formula is Red −100 at 2.22 (D_red = 0.3 · 60.88°
        // over the 23.54° red–orange gap). Both are asserted as computed; neither is a tuned constant.
        var single: [(band: HueBand, value: Int, slope: Double)] = []
        for band in HueBand.allCases {
            for value in [-100, 100] {
                single.append((band, value, Self.segmentSlopes(Self.bands([band: value])).max() ?? 0))
                #expect((Self.segmentSlopes(Self.bands([band: value])).min() ?? 0) >= 0.5287, "\(band) \(value)")
            }
        }
        let orangeUp = try #require(single.first { $0.band == .orange && $0.value == 100 })
        #expect(abs(orangeUp.slope - 2.1415) <= 5e-4, "\(orangeUp.slope)")
        let top = try #require(single.max { $0.slope < $1.slope })
        #expect(top.band == .red && top.value == -100 && abs(top.slope - 2.2187) <= 5e-4, "\(top)")
        // The analytic extremes are what a fine wheel measures.
        let measuredLeast = try Self.measuredSlopes(leastAt).least, measuredGreatest = try Self.measuredSlopes(greatestAt).greatest
        #expect(abs(measuredLeast - least) <= 1e-4 && abs(measuredGreatest - greatest) <= 1e-3, "\(measuredLeast), \(measuredGreatest)")
        // The independent oracle finds the same numbers.
        let oracle = try S10Oracle.call(["grid"])
        func number(_ key: String) -> Double { (oracle[key] as? NSNumber)?.doubleValue ?? .nan }
        #expect(abs(number("hueMinimumSlope") - least) <= 1e-12 && abs(number("hueMaximumSlope") - greatest) <= 1e-12)
        #expect(abs(number("hueSingleBandMaximumSlope") - top.slope) <= 1e-12 && abs(number("hueOrangePlus100MaximumSlope") - orangeUp.slope) <= 1e-12)
        #expect((oracle["combinations"] as? NSNumber)?.intValue == 6561)
        writeS10Evidence("MONO-hue.json", [
            "minimumSlope": least, "minimumAt": leastAt, "maximumSlope": greatest, "maximumAt": greatestAt, "orangePlus100": orangeUp.slope,
            "singleBandMaximum": top.slope, "singleBandMaximumAt": "\(top.band.name) \(top.value)", "threshold": 0.0575,
            "note": "ADR-060 item 3 names 2.14 for one band (Orange +100); the sheet's formula gives 2.22 for Red -100",
        ])
    }

    @Test("MONO: Vibrance dC₂/dC₁ ≥ 0.3125 for k ∈ [0, 1] and ≥ 0 for k < 0; mixer saturation dC′/dC ≥ 0; luminance factor in [0.7, 1.3]")
    func chromaMonotonicity() throws {
        var positive = Double.infinity, negative = Double.infinity
        // k = (v/100)·p(h): every Vibrance value at the hue of least protection (p = 1) and at 50° (p = 0.5).
        for vibrance in stride(from: -100, through: 100, by: 5) {
            for hue in [200.0, 50.0, 64.0816] {
                let presence = try Self.presence(0, vibrance)
                var previous = 0.0
                for index in 1...3000 {
                    let c1 = Double(index) * 1e-4
                    let current = presence.chroma(c1, hue: hue)
                    let slope = (current - previous) / 1e-4
                    if vibrance >= 0 { positive = min(positive, slope) } else { negative = min(negative, slope) }
                    previous = current
                }
            }
        }
        #expect(positive >= 0.3125, "\(positive)")
        #expect(negative >= 0, "\(negative)")
        // Saturation (Presence): a pure scale 1 + s/100 ≥ 0.
        #expect(try Self.presence(-100).chroma(0.1, hue: 200) == 0 && Self.presence(100).chroma(0.1, hue: 200) == 0.2)
        // Mixer saturation: the ramp protects only boosts, so desaturation never folds (C-5).
        var mixerSlope = Double.infinity
        for value in stride(from: -100, through: 100, by: 10) {
            let mixer = ColorMixerOperator(try Self.mixerValues(sat: [.orange: value]))
            var previous = 0.0
            for index in 1...2000 {
                let c = Double(index) * 1e-4
                let current = c * mixer.chromaScale(hue: 52.77, ramp: ColorMixerOperator.neutralRamp(chroma: c))
                mixerSlope = min(mixerSlope, (current - previous) / 1e-4)
                previous = current
            }
        }
        #expect(mixerSlope >= -1e-12, "\(mixerSlope)")
        let lighter = ColorMixerOperator(try Self.mixerValues(lum: [.orange: 100])), darker = ColorMixerOperator(try Self.mixerValues(lum: [.orange: -100]))
        #expect(abs(lighter.lightnessScale(hue: 52.77, ramp: 1) - 1.3) <= 1e-12 && abs(darker.lightnessScale(hue: 52.77, ramp: 1) - 0.7) <= 1e-12)
        let oracle = try S10Oracle.call(["grid"])
        #expect(((oracle["vibranceMinimumSlopePositive"] as? NSNumber)?.doubleValue ?? 0) >= 0.3125)
        writeS10Evidence("MONO-chroma.json", ["vibrancePositive": positive, "vibranceNegative": negative, "mixerSaturation": mixerSlope])
    }

    // MARK: NEUT and T-ID

    @Test("NEUT: gray inputs are unchanged by Presence, HSL and Black & White for every value (CPU ≤ 1e-12)")
    func neutrals() throws {
        var worst = 0.0
        let extremes = [-100, 100]
        for gray in [0.0005, 0.02, 0.18, 0.5, 1.0, 4.0] {
            let input = Vector(gray, gray, gray)
            for a in extremes {
                for b in extremes {
                    let outputs = [
                        try Self.presence(a == -100 ? 0 : a, b).apply(input),
                        try Self.presence(a, b).apply(input),
                        ColorMixerOperator(try ColorMixerValues(hue: [Int](repeating: a, count: 8), saturation: [Int](repeating: b, count: 8),
                                                                luminance: [Int](repeating: a, count: 8))).apply(input),
                        ColorMixerOperator(try ColorMixerValues(mode: .grayscale, gray: [Int](repeating: b, count: 8))).apply(input),
                    ]
                    for output in outputs {
                        worst = max(worst, abs(output.x - gray) / max(1, gray), abs(output.y - gray) / max(1, gray), abs(output.z - gray) / max(1, gray))
                    }
                }
            }
        }
        #expect(worst <= 1e-12, "\(worst)")
        writeS10Evidence("NEUT-cpu.json", ["worst": worst, "tolerance": 1e-12])
    }

    @Test("T-ID: render identity has no node and returns the input object; nodes run in slot order; a missing kernel is an error, never a skip")
    func identityAndNodes() throws {
        let presence = try PresenceValues(vibrance: 11, version: 1)
        let mixer = try Self.mixerValues(sat: [.orange: -20])
        let tone = try BasicToneValues(contrast: 12, version: 1)
        #expect(DevelopGraph.nodes(DevelopValues(presence: presence)) == [.presence(presence)])
        #expect(DevelopGraph.nodes(DevelopValues(colorMixer: mixer)) == [.colorMixer(mixer)])
        let all = DevelopValues(exposure: .clamping(hundredths: 37), basicTone: tone, presence: presence, colorMixer: mixer)
        #expect(DevelopGraph.nodes(all) == [.exposure(hundredths: 37), .basicTone(tone), .presence(presence), .colorMixer(mixer)])
        let compiled = DevelopGraph.compile(all)
        #expect(compiled[GraphSlot.presence.rawValue].node == .presence(presence) && compiled[GraphSlot.colorMixer.rawValue].node == .colorMixer(mixer))
        #expect(compiled[GraphSlot.toneCurve.rawValue].node == nil && compiled[GraphSlot.colorGrade.rawValue].node == nil)
        #expect(GraphRegistry.isAvailable(.presence) && GraphRegistry.isAvailable(.colorMixer))
        // Recipe identity is not render identity: a stored B&W mix in Color has no node; Black & White always has one.
        let stored = try Self.mixerValues(gray: [.orange: 40])
        #expect(DevelopGraph.nodes(DevelopValues(colorMixer: stored)).isEmpty && !DevelopValues(colorMixer: stored).isIdentity)
        let grayscale = ColorMixerValues.identity.with(mode: .grayscale)
        #expect(DevelopGraph.nodes(DevelopValues(colorMixer: grayscale)) == [.colorMixer(grayscale)])

        let input: [Float] = [0.02, 0.1, 0.3, 1, 1.4, 0.9, 0.2, 1, -0.125, 0, 2047, 1]
        let image = Pixels.image(input, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        // No kernels are needed (or touched) at render identity: the input object itself comes back.
        #expect(try DevelopGraph.apply(DevelopValues(colorMixer: stored), to: image) === image)
        #expect(try DevelopGraph.apply(DevelopValues(presence: .identity, colorMixer: .identity), to: image) === image)
        // Without the kernel library a Presence or mixer node is an error.
        for values in [DevelopValues(presence: presence), DevelopValues(colorMixer: mixer), DevelopValues(colorMixer: grayscale)] {
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(values, to: image, kernels: nil) }?.code == .resourceUnavailable)
            #expect(caughtPhotoError { try DevelopGraph.preflight(values, kernels: nil) }?.code == .resourceUnavailable)
        }
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(colorMixer: stored), kernels: nil) } == nil)
        // `before:` stops the walk at a slot: the mixer's input has every earlier node and not the mixer.
        #expect(try DevelopGraph.apply(DevelopValues(colorMixer: mixer), to: image, kernels: nil, before: .colorMixer) === image)
        #expect(try DevelopGraph.apply(DevelopValues(presence: presence, colorMixer: mixer), to: image, kernels: nil, before: .presence) === image)
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(presence: presence, colorMixer: mixer), to: image, kernels: nil,
                                                              before: .colorMixer) }?.code == .resourceUnavailable, "the Presence node still runs")
        #expect(PhotoImagingKernels.kernelVersion >= 4, "S10's kernels arrived with version 4 (batch B1-B)")
    }

    @Test("Kernel uniforms: Presence (s/100, v/100, 0, 0); mixer hue deltas in degrees by sign, gains per hundred, the mode")
    func kernelParameters() throws {
        #expect(try Self.presence(-30, 55).kernelParameters == [Float(-0.3), Float(0.55), 0, 0])
        let color = ColorMixerOperator(try Self.mixerValues(hue: [.red: 100, .orange: -100], sat: [.blue: 15], lum: [.magenta: -50], gray: [.red: 99]))
        let p = color.kernelParameters
        #expect(p.hue0 == [Float(HueBands.hueUp[0]), Float(-HueBands.hueDown[1]), 0, 0] && p.hue1 == [0, 0, 0, 0])
        #expect(p.saturation1 == [0, Float(0.15), 0, 0] && p.lightness1 == [0, 0, 0, Float(-0.5)] && p.mode == 0)
        #expect(p.lightness0 == [0, 0, 0, 0], "the B&W mix is not sent in Color")
        let gray = ColorMixerOperator(try Self.mixerValues(mode: .grayscale, hue: [.red: 100], sat: [.blue: 15], gray: [.orange: 40])).kernelParameters
        #expect(gray.mode == 1 && gray.lightness0 == [0, Float(0.4), 0, 0] && gray.hue0 == [0, 0, 0, 0] && gray.saturation1 == [0, 0, 0, 0])
    }

    // MARK: T-OK (GPU versus CPU)

    /// `count` pixels: non-negative extended RGB (log-uniform over about 14 stops, up to 8), neutral
    /// and near-neutral pixels, and (when asked) pixels with one negative channel.
    static func precisionPixels(count: Int, seed: UInt64, negatives: Bool) -> [Float] {
        var rng = S10Random(state: seed)
        var rgba = [Float](repeating: 1, count: count * 4)
        for pixel in 0..<count {
            let level = 8 * exp2(-14 * rng.unit())
            var rgb = [level * rng.unit(), level * rng.unit(), level * rng.unit()]
            switch pixel % 16 {
            case 0: rgb = [level, level, level]
            case 1: rgb = [level, level * (1 + 0.02 * (rng.unit() - 0.5)), level * (1 + 0.02 * (rng.unit() - 0.5))]
            case 2 where negatives: rgb[Int(rng.next() % 3)] *= -0.2
            default: break
            }
            for channel in 0..<3 { rgba[pixel * 4 + channel] = Float(rgb[channel]) }
        }
        return rgba
    }

    /// True when an LMS component of the pixel is within the band around zero in which the cube
    /// root amplifies a float32 input error beyond any fixed Oklab bound (only reachable with a
    /// negative channel).
    static func nearCubeRootSingularity(_ rgb: Vector) -> Bool {
        let lms = Oklab.multiply(Oklab.rgbToLMS, rgb)
        let scale = max(1, abs(rgb.x), abs(rgb.y), abs(rgb.z))
        return min(abs(lms.x), abs(lms.y), abs(lms.z)) < 1e-3 * scale && (rgb.x < 0 || rgb.y < 0 || rgb.z < 0)
    }

    @Test("T-OK: the Oklab transform on the GPU (float32) is within 2e-4 of the CPU in each coordinate on 10⁶ random extended RGB; the inverse round-trips",
          .enabled(if: photoImagingMetallib != nil))
    func oklabPrecision() throws {
        let url = try #require(photoImagingMetallib)
        let data = try Data(contentsOf: url)
        let forward = try CIColorKernel(functionName: "trOklabProbe", fromMetalLibraryData: data)
        let inverse = try CIColorKernel(functionName: "trOklabInverseProbe", fromMetalLibraryData: data)
        let width = 1000, height = 1000
        let input = Self.precisionPixels(count: width * height, seed: 0x0C1A_B001, negatives: true)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let context = S04ExposureAndKernelTests.floatContext
        let labImage = try #require(forward.apply(extent: image.extent, arguments: [image]))
        let lab = Pixels.renderFloat(labImage, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        let backImage = try #require(inverse.apply(extent: image.extent, arguments: [labImage]))
        let back = Pixels.renderFloat(backImage, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        var worst = 0.0, worstSingular = 0.0, worstRoundTrip = 0.0
        var singular = 0, failures = 0
        for pixel in 0..<(width * height) {
            let index = pixel * 4
            let rgb = Vector(Double(input[index]), Double(input[index + 1]), Double(input[index + 2]))
            let cpu = Oklab.lab(fromRGB: rgb)
            let error = max(abs(Double(lab[index]) - cpu.x), abs(Double(lab[index + 1]) - cpu.y), abs(Double(lab[index + 2]) - cpu.z))
            if Self.nearCubeRootSingularity(rgb) {
                singular += 1
                worstSingular = max(worstSingular, error)
            } else {
                worst = max(worst, error)
                if error > 2e-4 { failures += 1 }
            }
            let scale = max(1, abs(rgb.x), abs(rgb.y), abs(rgb.z))
            worstRoundTrip = max(worstRoundTrip, max(abs(Double(back[index]) - rgb.x), abs(Double(back[index + 1]) - rgb.y),
                                                     abs(Double(back[index + 2]) - rgb.z)) / scale)
            if pixel < 16 { #expect(lab[index + 3] == input[index + 3] && back[index + 3] == input[index + 3], "alpha passes through") }
        }
        #expect(failures == 0, "worst Oklab error \(worst) over \(width * height - singular) pixels")
        #expect(worstRoundTrip <= 2e-5, "RGB → Oklab → RGB on the GPU: \(worstRoundTrip) relative to the pixel's largest channel")
        writeS10Evidence("T-OK-oklab.json", [
            "pixels": width * height, "worstOklabError": worst, "tolerance": 2e-4, "worstRoundTripRelative": worstRoundTrip,
            "pixelsNearCubeRootSingularity": singular, "worstOklabErrorNearSingularity": worstSingular,
            "note": "pixels with a negative channel and an LMS component within 1e-3 of zero are reported, not bounded: the cube root's "
                + "slope is unbounded there, so no float32 transform meets a fixed Oklab bound",
        ])
    }

    static let precisionSettings: [(Int, Int, MixerMode, [Int], [Int], [Int], [Int])] = [
        (100, 0, .color, [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0]),
        (-100, 0, .color, [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0]),
        (0, 100, .color, [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0]),
        (0, -100, .color, [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0]),
        (0, 0, .color, [100, -100, 100, -100, 100, -100, 100, -100], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0]),
        (0, 0, .color, [0, 0, 0, 0, 0, 0, 0, 0], [100, -100, 100, -100, 100, -100, 100, -100], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0]),
        (0, 0, .color, [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [100, -100, 100, -100, 100, -100, 100, -100], [0, 0, 0, 0, 0, 0, 0, 0]),
        (0, 0, .grayscale, [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [100, -100, 100, -100, 100, -100, 100, -100]),
        (-3, 11, .color, [4, -6, -12, 20, -8, 0, 0, 0], [-4, -9, -30, -45, -20, -12, 0, 0], [0, 6, 10, -8, 0, -14, 5, 3], [0, 40, 0, 0, 0, -30, 0, 0]),
    ]

    /// The operator bound in RGB that 2e-4 in each Oklab coordinate allows: the Jacobian of
    /// Oklab → RGB is at most about 3·(L′)²·|M2⁻¹|·|M1⁻¹| ≈ 10·(L′)², so 2e-3 of the pixel's
    /// largest output channel (floored) is inside the contract.
    static func rgbBound(_ cpu: Vector) -> Double {
        2e-3 * max(abs(cpu.x), abs(cpu.y), abs(cpu.z), 1e-3)
    }

    @Test("T-OK: trPresence and trColorMixer (float32) against the CPU reference on 250,000 non-negative extended RGB per setting",
          .enabled(if: photoImagingMetallib != nil))
    func operatorPrecision() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 500, height = 500
        let input = Self.precisionPixels(count: width * height, seed: 0x0C1A_B002, negatives: false)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        for (saturation, vibrance, mode, hue, sat, lum, gray) in Self.precisionSettings {
            let presence = try PresenceValues(saturation: saturation, vibrance: vibrance, version: 1)
            let mixer = try ColorMixerValues(mode: mode, hue: hue, saturation: sat, luminance: lum, gray: gray)
            let values = DevelopValues(presence: presence, colorMixer: mixer)
            let output = Pixels.renderFloat(try DevelopGraph.apply(values, to: image, kernels: kernels), context: S04ExposureAndKernelTests.floatContext,
                                            width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
            let presenceOperator = PresenceOperator(presence), mixerOperator = ColorMixerOperator(mixer)
            var worst = 0.0, worstOverBound = 0.0
            for pixel in 0..<(width * height) {
                let index = pixel * 4
                var cpu = Vector(Double(input[index]), Double(input[index + 1]), Double(input[index + 2]))
                if !presence.isRenderIdentity { cpu = presenceOperator.apply(cpu) }
                if !mixer.isRenderIdentity { cpu = mixerOperator.apply(cpu) }
                let error = max(abs(Double(output[index]) - cpu.x), abs(Double(output[index + 1]) - cpu.y), abs(Double(output[index + 2]) - cpu.z))
                worst = max(worst, error)
                worstOverBound = max(worstOverBound, error / Self.rgbBound(cpu))
            }
            #expect(worstOverBound <= 1, "s \(saturation) v \(vibrance) \(mode) hue \(hue) sat \(sat) lum \(lum) gray \(gray): \(worstOverBound) × the bound")
            report.append(["saturation": saturation, "vibrance": vibrance, "mode": mode.rawValue, "worstAbsolute": worst, "worstOverBound": worstOverBound])
        }
        writeS10Evidence("T-OK-operators-float.json", ["settings": report, "pixels": width * height, "boundRGB": "2e-3 · max(|rgb′|, 1e-3)"])
    }

    @Test("NEUT (GPU) and the half-float path: grays stay neutral within one half-precision ulp; the graph path holds the bound plus one ulp",
          .enabled(if: photoImagingMetallib != nil))
    func halfPath() async throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        // Stored as the fit surface stores it: half floats. The first 64 pixels are neutral.
        var raw = Self.precisionPixels(count: 4096, seed: 0x0C1A_B003, negatives: false)
        for pixel in 0..<64 {
            let gray = Float(0.18 * exp2(Double(pixel) / 8 - 5))
            raw[pixel * 4] = gray; raw[pixel * 4 + 1] = gray; raw[pixel * 4 + 2] = gray
        }
        let input = raw.map { Float(Float16($0)) }
        let width = input.count / 4
        let image = Pixels.halfImage(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var worstNeutral = 0.0, worst = 0.0
        for (saturation, vibrance, mode, hue, sat, lum, gray) in Self.precisionSettings {
            let presence = try PresenceValues(saturation: saturation, vibrance: vibrance, version: 1)
            let mixer = try ColorMixerValues(mode: mode, hue: hue, saturation: sat, luminance: lum, gray: gray)
            let applied = try DevelopGraph.apply(DevelopValues(presence: presence, colorMixer: mixer), to: image, kernels: kernels)
            let texture = try S04ExposureAndKernelTests.renderContext.makeSurfaceTexture(width: width, height: 1)
            _ = try await S04ExposureAndKernelTests.renderContext.renderGraph(
                applied, from: CGRect(x: 0, y: 0, width: width, height: 1), into: texture, colorSpace: WorkingSpaces.linearRec2020, clamped: false
            )
            let output = readTexture(texture).map { Float($0) }
            let presenceOperator = PresenceOperator(presence), mixerOperator = ColorMixerOperator(mixer)
            for pixel in 0..<width {
                let index = pixel * 4
                var cpu = Vector(Double(input[index]), Double(input[index + 1]), Double(input[index + 2]))
                if !presence.isRenderIdentity { cpu = presenceOperator.apply(cpu) }
                if !mixer.isRenderIdentity { cpu = mixerOperator.apply(cpu) }
                for (channel, expected) in [cpu.x, cpu.y, cpu.z].enumerated() {
                    let ulp = Double(Float(Float16(Float(expected)).ulp))
                    let error = abs(Double(output[index + channel]) - expected)
                    if pixel < 64 {
                        // NEUT: a neutral stays neutral within one half-precision ulp of the stored channel.
                        worstNeutral = max(worstNeutral, error / ulp)
                        #expect(error <= ulp, "gray pixel \(pixel) channel \(channel): \(output[index + channel]) vs \(expected)")
                    } else {
                        worst = max(worst, error / (Self.rgbBound(cpu) + ulp))
                        #expect(error <= Self.rgbBound(cpu) + ulp, "pixel \(pixel) channel \(channel): \(output[index + channel]) vs \(expected)")
                    }
                }
            }
        }
        writeS10Evidence("T-OK-half-path.json", ["worstNeutralOverUlp": worstNeutral, "worstOverBound": worst, "pixels": width])
    }

    // MARK: T-TILE

    @Test("T-TILE: Presence and the mixer rendered whole equal the same image rendered in 512-row bands, bit for bit (pointwise, halo 0)",
          .enabled(if: photoImagingMetallib != nil))
    func tiles() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 64, height = 1300
        let rgba = Self.precisionPixels(count: width * height, seed: 0x0C1A_B004, negatives: true)
        let image = Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let values = DevelopValues(
            exposure: .clamping(hundredths: 33), basicTone: try BasicToneValues(contrast: 35, whites: -20, version: 1),
            presence: try PresenceValues(saturation: -3, vibrance: 40, version: 1), colorMixer: try Self.mixerValues(hue: [.orange: 60], sat: [.blue: -40], lum: [.green: 25])
        )
        let applied = try DevelopGraph.apply(values, to: image, kernels: kernels)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        let whole = Pixels.renderFloat(applied, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        var banded = [Float](repeating: .nan, count: width * height * 4)
        var top = 0
        while top < height {
            let rows = min(512, height - top)
            let bounds = CGRect(x: 0, y: height - top - rows, width: width, height: rows)
            banded.withUnsafeMutableBytes { raw in
                context.render(applied, toBitmap: raw.baseAddress! + top * width * 16, rowBytes: width * 16, bounds: bounds,
                               format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
            }
            top += rows
        }
        var differing = 0
        for index in 0..<whole.count where whole[index].bitPattern != banded[index].bitPattern { differing += 1 }
        #expect(differing == 0, "\(differing) of \(whole.count) values differ between the whole frame and 512-row bands")
        writeS10Evidence("T-TILE-bands.json", ["width": width, "height": height, "bandRows": 512, "differingValues": differing])
    }

    // MARK: The engine: render, export values, the targeted tool's stage sample

    static func request(_ source: RawSourceHandle, _ values: DevelopValues) -> RenderRequest {
        RenderRequest(
            variantID: VariantID(), generation: 1, source: source, values: values,
            recipeHash: TestDigester().sha256(of: Data("\(values.exposure.hundredths)|\(values.basicTone)|\(values.presence)|\(values.colorMixer)".utf8)),
            quality: .fit, view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 640, canvasPixelHeight: 426), region: nil,
            diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil
        )
    }

    @Test("Engine: Presence and the mixer change the frame; Black & White frames are neutral; a stored-but-inert mix renders like no mix",
          .enabled(if: photoImagingMetallib != nil))
    func engineRender() async throws {
        let engine = try S09AnalysisAutoHistogramTests.engine()
        defer { engine.shutdown() }
        let source = S09AnalysisAutoHistogramTests.source(40)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let plain = readTexture(try await engine.render(Self.request(source, .identity)).texture)
        let vivid = readTexture(try await engine.render(Self.request(source, DevelopValues(presence: try PresenceValues(saturation: 60, version: 1)))).texture)
        #expect(plain != vivid, "Saturation changed the frame")
        let stored = readTexture(try await engine.render(Self.request(source, DevelopValues(colorMixer: try Self.mixerValues(gray: [.orange: 80])))).texture)
        #expect(stored == plain, "a B&W mix stored in Color renders exactly like no mix")
        let gray = readTexture(try await engine.render(Self.request(source, DevelopValues(colorMixer: ColorMixerValues.identity.with(mode: .grayscale)))).texture)
        var worstSpread: Float = 0
        for pixel in stride(from: 0, to: gray.count / 4, by: 97) {
            let r = Float(gray[pixel * 4]), g = Float(gray[pixel * 4 + 1]), b = Float(gray[pixel * 4 + 2])
            worstSpread = max(worstSpread, max(r, g, b) - min(r, g, b))
        }
        #expect(worstSpread <= 2.0 / 255, "a Black & White frame is neutral on the sRGB display (\(worstSpread))")
        // The histogram is of the same graph output.
        let histogram = try #require(await engine.histogram(Self.request(source, DevelopValues(colorMixer: ColorMixerValues.identity.with(mode: .grayscale)))))
        // Black & White: the three channel histograms coincide (a sample on a bin edge may fall either side).
        let apart = zip(histogram.red, histogram.green).map { abs($0 - $1) }.reduce(0, +) + zip(histogram.green, histogram.blue).map { abs($0 - $1) }.reduce(0, +)
        #expect(apart <= histogram.sampleCount / 50, "\(apart) of \(histogram.sampleCount) samples differ between the channel histograms")
    }

    @Test("Engine: the targeted tool's sample is the 5×5 mean of the stage's input, with its Oklab hue, chroma and band weights",
          .enabled(if: photoImagingMetallib != nil))
    func stageSample() async throws {
        let engine = try S09AnalysisAutoHistogramTests.engine()
        defer { engine.shutdown() }
        let source = S09AnalysisAutoHistogramTests.source(41)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let before = DevelopValues(exposure: .clamping(hundredths: 50), basicTone: try BasicToneValues(contrast: 20, version: 1),
                                   presence: try PresenceValues(saturation: 20, vibrance: 30, version: 1))
        var full = before
        full.colorMixer = try Self.mixerValues(hue: [.orange: 80], sat: [.blue: -60], lum: [.red: 40])
        let point = NormalizedPoint(x: 0.4, y: 0.6)
        // The mixer's input for `full` is the whole graph's output for the same values without the mixer.
        let request = Self.request(source, before)
        let frame = try await engine.render(request)
        let reference = try #require(await engine.sample(frame, request: request, points: [point])?.points.first)
        let sample = try #require(await engine.sampleStageInput(Self.request(source, full), stage: .colorMixer, at: point))
        #expect(sample.surface == "fit" && sample.workingX == reference.workingX && sample.workingY == reference.workingY)
        for channel in 0..<3 {
            #expect(abs(sample.rgb[channel] - Double(reference.working[channel])) <= 1e-6 * max(1, abs(sample.rgb[channel])), "channel \(channel)")
        }
        let lab = Oklab.lab(fromRGB: Vector(sample.rgb[0], sample.rgb[1], sample.rgb[2]))
        #expect(sample.oklab == [lab.x, lab.y, lab.z] && sample.hue == Oklab.hue(lab) && sample.chroma == Oklab.chroma(lab))
        #expect(sample.bandWeights == HueBands.weights(hue: sample.hue) && abs(sample.bandWeights.reduce(0, +) - 1) <= 1e-15)
        // The Presence stage's input excludes Presence itself; the exposure slot's input is the surface.
        let presenceInput = try #require(await engine.sampleStageInput(Self.request(source, full), stage: .presence, at: point))
        let toneOnly = Self.request(source, DevelopValues(exposure: before.exposure, basicTone: before.basicTone))
        let toneFrame = try await engine.render(toneOnly)
        let toneReference = try #require(await engine.sample(toneFrame, request: toneOnly, points: [point])?.points.first)
        for channel in 0..<3 { #expect(abs(presenceInput.rgb[channel] - Double(toneReference.working[channel])) <= 1e-6) }
        #expect(presenceInput.rgb != sample.rgb)
        // Too close to the edge, or no surface: no sample.
        #expect(await engine.sampleStageInput(Self.request(source, full), stage: .colorMixer, at: NormalizedPoint(x: 0.001, y: 0.5)) == nil)
        #expect(await engine.sampleStageInput(Self.request(S09AnalysisAutoHistogramTests.source(99), full), stage: .colorMixer, at: point) == nil)
    }
}
