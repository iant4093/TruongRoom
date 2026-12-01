import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

let s15Evidence: URL? = ProcessInfo.processInfo.environment["TR_S15_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `--s15-evidence` was given.
func writeS15Evidence(_ name: String, _ object: Any) {
    guard let s15Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s15Evidence, withIntermediateDirectories: true)
    try? data.write(to: s15Evidence.appending(path: name))
}

/// The independent S15 oracle (Tests/IndependentVerifier/s15_effects.py): standard-library Python,
/// Float64, no code shared with PhotoImaging (it sums the grain field directly in two dimensions);
/// run in its own process.
enum S15Oracle {
    static let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/s15_effects.py").path(percentEncoded: false)

    static func call(_ arguments: [String], spec: [String: Any]? = nil) throws -> [String: Any] {
        var all = ["-B", script] + arguments
        var specURL: URL?
        if let spec {
            let url = FileManager.default.temporaryDirectory.appending(path: "s15-spec-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: spec).write(to: url)
            all.append(url.path(percentEncoded: false))
            specURL = url
        }
        defer { if let specURL { try? FileManager.default.removeItem(at: specURL) } }
        let result = try S09Oracle.run("/usr/bin/python3", all)
        guard result.status == 0, let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw S09Oracle.Unavailable(description: "s15_effects.py \(arguments) exit \(result.status): \(result.stderr.suffix(400))")
        }
        return object
    }

    static func double(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? .nan }
    static func doubles(_ value: Any?) -> [Double] { (value as? [NSNumber])?.map(\.doubleValue) ?? [] }

    /// The oracle's description of a frame.
    static func json(_ frame: EffectsFrame) -> [String: Any] {
        [
            "sourceWidth": frame.sourceWidth, "sourceHeight": frame.sourceHeight, "frameX": frame.frameX, "frameY": frame.frameY,
            "frameWidth": frame.frameWidth, "frameHeight": frame.frameHeight, "angle": frame.angle,
            "quarterTurns": frame.dihedral.quarterTurns, "flipH": frame.dihedral.flipH, "outputWidth": frame.outputWidth,
            "outputHeight": frame.outputHeight, "originX": frame.originX, "originY": frame.originY,
        ]
    }
}

/// OP-VIGNETTE-PC-1 and OP-GRAIN-1 (S15): the CPU references against the operator sheet's printed
/// values and the independent oracle (FIX), the one crop-frame input with non-identity values
/// (G-9), the seeded field's determinism and band/tile/whole equality (GR-F1…F4, T-TILE), the
/// build-time slope bounds (MONO), identity (T-ID), the bounded field cache, and the GPU kernels
/// against the CPU references (T-PREC, T-OK).
@Suite("S15 imaging: post-crop vignette and grain (FIX, G-9, GR-F1…F4, MONO, T-ID, T-TILE, T-PREC)", .serialized)
struct S15EffectsOperatorTests {
    typealias Vector = Oklab.Vector

    static let sheetSeed: UInt32 = 1_653_368_407
    static let r7 = (width: 6960, height: 4640)

    // MARK: Frames (identity, and the G-9 values: θ = 1.72°, D ≠ identity, a crop offset)

    static let fullFrame = EffectsFrame.whole(imageWidth: r7.width, imageHeight: r7.height)
    static let fitFrame = EffectsFrame.whole(imageWidth: 2560, imageHeight: 1707, sourceWidth: r7.width, sourceHeight: r7.height)
    static let regionFrame = EffectsFrame(sourceWidth: r7.width, sourceHeight: r7.height, outputWidth: r7.width, outputHeight: r7.height,
                                          originX: 3000, originY: 2000)
    /// S16's straighten example: θ = 1.72° on an R7 frame, the inscribed 3:2 crop, one quarter turn and a flip.
    static func g9Frame(turns: Int, flip: Bool, scale: Double = 1, originX: Int = 0, originY: Int = 0) -> EffectsFrame {
        let dihedral = EffectsDihedral(quarterTurns: turns, flipH: flip)
        let wide = Int((6663.0 * scale).rounded()), high = Int((4442.0 * scale).rounded())
        return EffectsFrame(
            sourceWidth: r7.width, sourceHeight: r7.height, frameX: 148.4916, frameY: 98.9944, frameWidth: 6663.015, frameHeight: 4442.01,
            angle: 1.72, dihedral: dihedral, outputWidth: dihedral.swapsAxes ? high : wide, outputHeight: dihedral.swapsAxes ? wide : high,
            originX: originX, originY: originY
        )
    }

    static let frames: [(name: String, frame: EffectsFrame)] = [
        ("identity full", fullFrame),
        ("identity fit", fitFrame),
        ("identity full region", regionFrame),
        ("G-9 full, 1 turn + flip", g9Frame(turns: 1, flip: true)),
        ("G-9 fit, 3 turns", g9Frame(turns: 3, flip: false, scale: 0.368)),
        ("G-9 half, flip only", g9Frame(turns: 0, flip: true, scale: 0.5)),
        ("G-9 full region, 2 turns + flip", g9Frame(turns: 2, flip: true, originX: 1200, originY: 900)),
    ]

    static let pixels: [(Int, Int)] = [(0, 0), (1, 0), (0, 1), (17, 5), (63, 63), (40, 2), (255, 256), (300, 11)]

    static func vignette(_ amount: Int, _ midpoint: Int = 50, _ roundness: Int = 0, _ feather: Int = 50, _ highlights: Int = 0) throws -> VignetteValues {
        // OP-VIGNETTE-PC-1 is version 1: stated explicitly since ADR-140 P5 (new vignettes record version 2, VG-1, whose own
        // suites are ADR140SceneVignette*).
        try VignetteValues(amount: amount, midpoint: midpoint, roundness: roundness, feather: feather, highlights: highlights, version: 1)
    }

    static func grain(_ amount: Int, _ size: Int = 25, _ roughness: Int = 50, seed: UInt32 = sheetSeed) throws -> GrainValues {
        // S15's operator: version 1 (ADR-103 keeps it for the recipes that recorded it).
        try GrainValues(amount: amount, size: size, roughness: roughness, seed: seed, version: GrainValues.legacyVersion)
    }

    // MARK: FIX — the operator sheet's printed values

    @Test("FIX: the independent oracle reproduces the sheet's values itself (its selftest)")
    func oracleSelftest() throws {
        let result = try S15Oracle.call(["selftest"])
        #expect(result["pass"] as? Bool == true, "\((result["checks"] as? [[String: Any]])?.filter { $0["pass"] as? Bool != true } ?? [])")
    }

    @Test("FIX 6.1: vignette geometry endpoints, falloff and equation fixtures (the sheet's printed decimals)")
    func vignetteFixtures() throws {
        let plain = VignetteOperator(try Self.vignette(-100))
        // Endpoints on a 3:2 frame: center 0, edge midpoints 1, corners 1.4142 / 1.0905 / 1.2019.
        #expect(plain.radius(u: 0, v: 0, width: 6000, height: 4000) == 0)
        #expect(abs(plain.radius(u: 1, v: 0, width: 6000, height: 4000) - 1) <= 1e-15 && abs(plain.radius(u: 0, v: -1, width: 6000, height: 4000) - 1) <= 1e-15)
        #expect(abs(plain.radius(u: 1, v: 1, width: 6000, height: 4000) - 1.4142) <= 5e-5)
        #expect(abs(VignetteOperator(try Self.vignette(-100, 50, -100)).radius(u: 1, v: 1, width: 6000, height: 4000) - 1.0905) <= 5e-5)
        #expect(abs(VignetteOperator(try Self.vignette(-100, 50, 100)).radius(u: 1, v: -1, width: 6000, height: 4000) - 1.2019) <= 5e-5)
        #expect(VignetteOperator(try Self.vignette(-100, 50, -100)).exponent == 8 && plain.exponent == 2)
        // ρ = +1 is a pixel-space circle: on a 3:2 frame the short axis is scaled by 2/3, the long axis by 1.
        let round = VignetteOperator(try Self.vignette(-100, 50, 100)).roundScale(width: 6000, height: 4000)
        #expect(round.u == 1 && abs(round.v - 2.0 / 3.0) <= 1e-15)
        let portrait = VignetteOperator(try Self.vignette(-100, 50, 100)).roundScale(width: 4000, height: 6000)
        #expect(portrait.v == 1 && abs(portrait.u - 2.0 / 3.0) <= 1e-15)
        // e at midpoint 50 / feather 50, and at 45 / 78.
        for (r, expected) in [(0.0, 0.0), (0.5, 0.0229), (0.75, 0.5), (1.0, 0.9771), (1.4142, 1.0)] {
            #expect(abs(plain.weight(radius: r) - expected) <= 5e-5, "e(\(r))")
        }
        #expect(abs(VignetteOperator(try Self.vignette(-100, 45, 0, 78)).weight(radius: 1) - 0.9136) <= 5e-5)
        // Feather 0 is a near-hard edge, continuous: f = 0.02, half way at r = m.
        let hard = VignetteOperator(try Self.vignette(-100, 50, 0, 0))
        #expect(hard.feather == 0.02 && abs(hard.weight(radius: 0.75) - 0.5) <= 1e-12 && hard.weight(radius: 0.73) == 0 && hard.weight(radius: 0.77) == 1)
        // The equation: Y = 0.18, e = 1, amount −100 → 0.0636396; Y = 1 with highlights 100 → 0.836973; +50 at e = 0.5 → 0.233431.
        #expect(abs(0.18 * plain.gain(luminance: 0.18, weight: 1) - 0.0636396) <= 5e-8)
        #expect(abs(VignetteOperator(try Self.vignette(-100, 50, 0, 50, 100)).gain(luminance: 1, weight: 1) - 0.836973) <= 5e-7)
        #expect(abs(0.18 * VignetteOperator(try Self.vignette(50, 50, 0, 50, 100)).gain(luminance: 0.18, weight: 0.5) - 0.233431) <= 5e-7)
        // Highlights applies to darkening only; one factor for the three channels (ratios and signs kept).
        let brighten = VignetteOperator(try Self.vignette(50, 50, 0, 50, 100))
        #expect(brighten.effectiveStrength(luminance: 4) == brighten.strength && brighten.strength == 0.75)
        let pixel = plain.apply(Vector(0.4, -0.05, 0.1), weight: 1)
        #expect(pixel.y < 0 && abs(pixel.x / pixel.z - 4) <= 1e-12 && abs(pixel.x / 0.4 - pow(2, -1.5)) <= 1e-15)
        // The luminance floor: a pixel at or below F (or negative) gets the plain gain.
        #expect(plain.effectiveStrength(luminance: -1) == -1.5 && plain.effectiveStrength(luminance: 0) == -1.5)
        #expect(VignetteOperator.strengthEV == 1.5 && VignetteOperator.midpointBase == 0.25 && VignetteOperator.featherBase == 0.02
            && VignetteOperator.featherSpan == 1.18, "the sheet's constants (tune): not tuned in S15")
    }

    @Test("FIX 6.2: PCG hash, lattice values, normalizers and the octave law (the sheet's printed values)")
    func grainFixtures() throws {
        #expect(SeededNoise.pcg(0) == 129_708_002 && SeededNoise.pcg(1) == 2_831_084_092 && SeededNoise.pcg(2) == 2_055_130_248)
        #expect(SeededNoise.pcg(UInt32.max) == 3_861_530_882 && SeededNoise.pcg(123_456_789) == 4_272_394_698)
        let lattice: [((Int, Int), Double)] = [
            ((0, 0), -0.973507226), ((1, 0), -0.496079862), ((0, 1), -0.119647801), ((-1, -1), -0.942881167), ((6959, 4639), -0.449126065),
        ]
        for ((x, y), expected) in lattice {
            #expect(abs(SeededNoise.lattice(seed: Self.sheetSeed, octave: 0, qx: x, qy: y) - expected) <= 5e-10, "(\(x), \(y))")
        }
        // Uniform in (−1, 1): never ±1, and the two octaves differ.
        #expect(SeededNoise.lattice(seed: Self.sheetSeed, octave: 1, qx: 0, qy: 0) != SeededNoise.lattice(seed: Self.sheetSeed, octave: 0, qx: 0, qy: 0))
        for (sigma, expected) in [(0.5, 3.5910), (1.0, 6.1406), (1.5, 9.2099), (2.5, 15.3496)] {
            #expect(abs(SeededNoise.normalizer(sigma: sigma) - expected) <= 5e-5, "c(\(sigma))")
        }
        // σ₀ = 0.5 + 2·size/100; σ₁ = max(0.5, σ₀/2).
        #expect(GrainFieldSpec.sigma(size: 0, octave: 0) == 0.5 && GrainFieldSpec.sigma(size: 25, octave: 0) == 1.0 && GrainFieldSpec.sigma(size: 100, octave: 0) == 2.5)
        #expect(GrainFieldSpec.sigma(size: 25, octave: 1) == 0.5 && GrainFieldSpec.sigma(size: 100, octave: 1) == 1.25 && GrainFieldSpec.sigma(size: 0, octave: 1) == 0.5)
        // σ_eff: exact at scale 1; √(σ² + (0.5/s)² − 0.25) below it.
        #expect(SeededNoise.effectiveSigma(1.0, step: 1) == 1.0 && abs(SeededNoise.effectiveSigma(1.0, step: 2) - (1.0 + 1.0 - 0.25).squareRoot()) <= 1e-15)
        // Taps: 2R of them, R = ⌈3σ⌉ + 1 (the sheet's band halo), normalized.
        let taps = SeededNoise.taps(at: 10.5, sigma: 1.0)
        #expect(taps.first == 7 && taps.weights.count == 8 && abs(taps.weights.reduce(0, +) - 1) <= 1e-15 && taps.weights[3] == taps.weights[4])
        #expect(SeededNoise.tapRadius(sigma: 0.5) == 3 && SeededNoise.tapRadius(sigma: 2.5) == 9)
        // Roughness: θ = (π/2)·roughness/100, unit variance.
        let spec = GrainFieldSpec(seed: 1, size: 25, roughness: 50, frame: Self.fullFrame)
        #expect(abs(spec.mix.octave0 * spec.mix.octave0 + spec.mix.octave1 * spec.mix.octave1 - 1) <= 1e-15 && abs(spec.mix.octave0 - 0.5.squareRoot()) <= 1e-15)
        #expect(GrainOperator.amplitude == 0.04 && GrainOperator.bumpCenter == 0.55 && GrainOperator.bumpWidth == 0.35 && GrainFieldSpec.bound == 4,
                "the sheet's constants (tune): E-GRAIN has not run; not tuned in S15")
    }

    @Test("GR-F3 (pinned values): the field of the sheet's seed at fixed pixels, at full resolution and at fit, equals the oracle's numbers")
    func pinnedField() throws {
        // (frame, pixel, F₀, F₁, F_c) from s15_effects.py field, size 25, roughness 50, seed 1653368407.
        let full = GrainFieldSpec(seed: Self.sheetSeed, size: 25, roughness: 50, frame: Self.fullFrame)
        let fit = GrainFieldSpec(seed: Self.sheetSeed, size: 25, roughness: 50, frame: Self.fitFrame)
        let pins: [(GrainFieldSpec, Int, Int, Double, Double, Double)] = [
            (full, 0, 0, -1.264115281007223, -0.4963293609324235, -1.2061338656522478),
            (full, 1, 0, -0.43995209181833705, -0.05935510786379783, -0.3521494651169664),
            (full, 0, 1, -0.8274167959348577, -0.28339710523094597, -0.7755216351071478),
            (full, 3480, 2320, -0.48829494801013923, -0.7400485582431777, -0.8551713923287149),
            (full, 6959, 4639, 2.514225667992863, -0.8998041246583595, 1.1115528634330196),
            (fit, 0, 0, -0.42891860536080073, 0.02782190759705352, -0.28314385619055044),
            (fit, 100, 200, 0.10570546214616003, -1.342729635665722, -0.8610270661662122),
            (fit, 2559, 1706, 1.04470784521794, 0.23331541537302028, 0.888630950773648),
        ]
        for (spec, x, y, f0, f1, fc) in pins {
            #expect(abs(GrainFieldGenerator.octave(spec, octave: 0, x: x, y: y) - f0) <= 1e-12, "F0 (\(x), \(y))")
            #expect(abs(GrainFieldGenerator.octave(spec, octave: 1, x: x, y: y) - f1) <= 1e-12, "F1 (\(x), \(y))")
            #expect(abs(GrainFieldGenerator.value(spec, x: x, y: y) - fc) <= 1e-12, "Fc (\(x), \(y))")
        }
        // At full resolution a pixel center sits at lattice offset (0.5, 0.5).
        #expect(full.latticePoint(x: 0, y: 0) == (0.5, 0.5) && full.latticePoint(x: 6959, y: 4639) == (6959.5, 4639.5) && full.stepX == 1 && full.stepY == 1)
    }

    // MARK: FIX against the independent oracle, with the G-9 frames

    @Test("FIX / G-9: the vignette agrees with the independent oracle to 1e-9 for every frame (identity, fit, region, θ = 1.72 with D ≠ identity)")
    func vignetteOracleAgreement() throws {
        let settings = [
            try Self.vignette(-30, 50, 0, 60, 50), try Self.vignette(-100, 0, -100, 0, 100), try Self.vignette(100, 100, 100, 100),
            try Self.vignette(-2, 45, 0, 78), try Self.vignette(-60, 30, 55, 20, 35), try Self.vignette(45, 70, -40, 90),
        ]
        let rgb = Vector(0.6, 0.35, 0.2)
        var worst = 0.0, cases = 0
        for (name, frame) in Self.frames {
            for values in settings {
                let result = try S15Oracle.call(["vignette"], spec: [
                    "frame": S15Oracle.json(frame),
                    "values": ["amount": values.amount, "midpoint": values.midpoint, "roundness": values.roundness, "feather": values.feather,
                               "highlights": values.highlights],
                    "pixels": Self.pixels.map { [$0.0, $0.1] }, "rgb": [rgb.x, rgb.y, rgb.z],
                ])
                let rows = try #require(result["pixels"] as? [[String: Any]])
                let operation = VignetteOperator(values)
                for ((i, j), row) in zip(Self.pixels, rows) {
                    let point = frame.vignettePoint(i: i, j: j)
                    let r = operation.radius(u: point.u, v: point.v, width: frame.vignetteWidth, height: frame.vignetteHeight)
                    let ours = operation.apply(rgb, i: i, j: j, frame: frame)
                    let theirs = S15Oracle.doubles(row["rgb"])
                    let errors = [abs(point.u - S15Oracle.double(row["u"])), abs(point.v - S15Oracle.double(row["v"])), abs(r - S15Oracle.double(row["r"])),
                                  abs(operation.weight(radius: r) - S15Oracle.double(row["e"])), abs(ours.x - theirs[0]), abs(ours.y - theirs[1]),
                                  abs(ours.z - theirs[2])]
                    worst = max(worst, errors.max() ?? .infinity)
                    #expect(errors.allSatisfy { $0 <= 1e-9 }, "\(name) \(values) pixel (\(i), \(j)): \(errors)")
                    cases += 1
                }
            }
        }
        // The vignette is defined on the output frame: an odd turn swaps the frame's sides.
        let turned = Self.g9Frame(turns: 1, flip: true)
        #expect(turned.vignetteWidth == 4442.01 && turned.vignetteHeight == 6663.015 && turned.cropPixelWidth == 6663 && turned.cropPixelHeight == 4442)
        writeS15Evidence("FIX-vignette-oracle.json", ["cases": cases, "worstError": worst, "tolerance": 1e-9, "frames": Self.frames.map(\.name)])
    }

    @Test("FIX / G-9: the grain field agrees with the oracle's direct 2-D sum to 1e-9 for every frame, size and roughness; the lattice is attached to the photo")
    func fieldOracleAgreement() throws {
        let settings: [(size: Int, roughness: Int, seed: UInt32)] = [
            (25, 50, Self.sheetSeed), (0, 0, 1), (100, 100, 4_294_967_295), (20, 38, 0), (60, 10, 77),
        ]
        var worst = 0.0, worstLattice = 0.0, cases = 0
        for (name, frame) in Self.frames {
            for setting in settings {
                let spec = GrainFieldSpec(seed: setting.seed, size: setting.size, roughness: setting.roughness, frame: frame)
                let result = try S15Oracle.call(["field"], spec: [
                    "frame": S15Oracle.json(frame), "seed": Int(setting.seed), "size": setting.size, "roughness": setting.roughness,
                    "pixels": Self.pixels.map { [$0.0, $0.1] },
                ])
                let rows = try #require(result["pixels"] as? [[String: Any]])
                for ((i, j), row) in zip(Self.pixels, rows) {
                    let x = frame.originX + i, y = frame.originY + j
                    let point = frame.latticePoint(i: i, j: j)
                    let lattice = S15Oracle.doubles(row["lattice"])
                    #expect(spec.latticePoint(x: x, y: y) == point, "the field's lattice point is the frame's")
                    worstLattice = max(worstLattice, abs(point.x - lattice[0]), abs(point.y - lattice[1]))
                    // G-9: q = R(−θ)·(p_S − c) + c, with p_S = c + R(θ)·(p_T − c) the position the geometry node samples.
                    let source = frame.sourcePoint(ofLattice: point)
                    let back = frame.latticePoint(ofSource: source)
                    let oracleSource = S15Oracle.doubles(row["source"])
                    #expect(abs(source.x - oracleSource[0]) <= 1e-9 && abs(source.y - oracleSource[1]) <= 1e-9, "\(name) source point")
                    #expect(abs(back.x - point.x) <= 1e-9 && abs(back.y - point.y) <= 1e-9, "\(name) lattice from source")
                    let errors = [
                        abs(GrainFieldGenerator.octave(spec, octave: 0, x: x, y: y) - S15Oracle.double(row["f0"])),
                        abs(GrainFieldGenerator.octave(spec, octave: 1, x: x, y: y) - S15Oracle.double(row["f1"])),
                        abs(GrainFieldGenerator.unbounded(spec, x: x, y: y) - S15Oracle.double(row["f"])),
                        abs(GrainFieldGenerator.value(spec, x: x, y: y) - S15Oracle.double(row["fc"])),
                    ]
                    worst = max(worst, errors.max() ?? .infinity)
                    #expect(errors.allSatisfy { $0 <= 1e-9 }, "\(name) size \(setting.size) roughness \(setting.roughness) pixel (\(i), \(j)): \(errors)")
                    #expect(abs(GrainFieldGenerator.value(spec, x: x, y: y)) <= GrainFieldSpec.bound)
                    cases += 1
                }
            }
        }
        #expect(worstLattice <= 1e-9)
        // With θ ≠ 0 the source position differs from the lattice coordinate (the lattice lives in the straightened frame).
        let g9 = Self.g9Frame(turns: 1, flip: true)
        let lattice = g9.latticePoint(i: 100, j: 100), source = g9.sourcePoint(ofLattice: g9.latticePoint(i: 100, j: 100))
        #expect(abs(source.x - lattice.x) > 1 || abs(source.y - lattice.y) > 1)
        // A crop translation does not change the grain at a fixed lattice point: the same photo point in two crops.
        let a = EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, frameX: 100, frameY: 50, frameWidth: 4000, frameHeight: 3000, outputWidth: 4000, outputHeight: 3000)
        let b = EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, frameX: 700, frameY: 450, frameWidth: 5000, frameHeight: 3500, outputWidth: 5000, outputHeight: 3500)
        let specA = GrainFieldSpec(seed: 9, size: 25, roughness: 50, frame: a), specB = GrainFieldSpec(seed: 9, size: 25, roughness: 50, frame: b)
        #expect(GrainFieldGenerator.value(specA, x: 900, y: 800) == GrainFieldGenerator.value(specB, x: 300, y: 400), "lattice point (1000.5, 850.5) in both")
        writeS15Evidence("FIX-field-oracle.json", ["cases": cases, "worstError": worst, "worstLatticeError": worstLattice, "tolerance": 1e-9,
                                                   "frames": Self.frames.map(\.name)])
    }

    @Test("FIX: grain on Oklab L agrees with the oracle to 1e-9; chroma and hue are untouched; deep shadows and near-whites are untouched")
    func grainOracleAgreement() throws {
        let cases: [(Vector, Double, Int)] = [
            (Vector(0.18, 0.18, 0.18), 1.0, 100), (Vector(0.4, 0.2, 0.1), -2.5, 40), (Vector(0.001, 0.001, 0.001), 4.0, 100),
            (Vector(1.5, 1.4, 1.3), 4.0, 100), (Vector(0.05, 0.3, 0.6), 3.3, 10), (Vector(0.3, -0.02, 0.1), -4.0, 75),
        ]
        let result = try S15Oracle.call(["grain"], spec: ["cases": cases.map { ["rgb": [$0.0.x, $0.0.y, $0.0.z], "field": $0.1, "amount": $0.2] }])
        let rows = try #require(result["cases"] as? [[String: Any]])
        var worst = 0.0
        for ((rgb, field, amount), row) in zip(cases, rows) {
            let operation = GrainOperator(try Self.grain(amount))
            let ours = operation.apply(rgb, field: field)
            let theirs = S15Oracle.doubles(row["rgb"])
            let error = max(abs(ours.x - theirs[0]), abs(ours.y - theirs[1]), abs(ours.z - theirs[2]))
            worst = max(worst, error)
            #expect(error <= 1e-9, "\(rgb) field \(field) amount \(amount): \(error)")
            // Monochrome: a and b are unchanged.
            let before = Oklab.lab(fromRGB: rgb), after = Oklab.lab(fromRGB: ours)
            #expect(abs(before.y - after.y) <= 1e-12 && abs(before.z - after.z) <= 1e-12)
        }
        // The sheet's pinned number: gray 0.18, F_c = 1, amount 100.
        #expect(abs(GrainOperator(try Self.grain(100)).apply(Vector(0.18, 0.18, 0.18), field: 1).x - 0.2208066838546634) <= 1e-12)
        // bump = 0 for L ≤ 0.2 or L ≥ 0.9: those pixels come back unchanged (to rounding).
        let maximal = GrainOperator(try Self.grain(100))
        #expect(maximal.lightness(0.2, field: 4) == 0.2 && maximal.lightness(0.9, field: -4) == 0.9 && maximal.lightness(0.05, field: 4) == 0.05)
        let none = GrainOperator(try Self.grain(0))
        #expect(abs(maximal.lightness(0.55, field: 1) - 0.59) <= 1e-15 && none.lightness(0.55, field: 4) == 0.55)
        writeS15Evidence("FIX-grain-oracle.json", ["cases": cases.count, "worstError": worst, "tolerance": 1e-9])
    }

    @Test("G-9: the eight dihedral elements are exact pixel permutations and agree with the oracle's rotation by construction")
    func dihedral() throws {
        let result = try S15Oracle.call(["dihedral"], spec: ["width": 5, "height": 3])
        let elements = try #require(result["elements"] as? [[String: Any]])
        #expect(elements.count == 8 && EffectsDihedral.all.count == 8 && Set(EffectsDihedral.all).count == 8)
        for element in elements {
            let turns = (element["quarterTurns"] as? NSNumber)?.intValue ?? -1
            let dihedral = EffectsDihedral(quarterTurns: turns, flipH: element["flipH"] as? Bool ?? false)
            let width = (element["outputWidth"] as? NSNumber)?.intValue ?? 0, height = (element["outputHeight"] as? NSNumber)?.intValue ?? 0
            #expect(width == (dihedral.swapsAxes ? 3 : 5) && height == (dihedral.swapsAxes ? 5 : 3))
            let grid = try #require(element["source"] as? [[[NSNumber]]])
            var seen = Set<Int>()
            for y in 0..<height {
                for x in 0..<width {
                    let ours = dihedral.sourcePixel(x: x, y: y, outputWidth: width, outputHeight: height)
                    #expect(ours.x == grid[y][x][0].intValue && ours.y == grid[y][x][1].intValue, "turns \(turns) flip \(dihedral.flipH) (\(x), \(y))")
                    #expect((0..<5).contains(ours.x) && (0..<3).contains(ours.y))
                    seen.insert(ours.y * 5 + ours.x)
                }
            }
            #expect(seen.count == 15, "a permutation: every crop pixel exactly once")
        }
        #expect(EffectsDihedral(quarterTurns: 5, flipH: false) == EffectsDihedral(quarterTurns: 1) && EffectsDihedral(quarterTurns: -1).quarterTurns == 3)
        #expect(EffectsDihedral.identity.isIdentity && !EffectsDihedral(quarterTurns: 2).swapsAxes && EffectsDihedral(quarterTurns: 3).swapsAxes)
    }

    @Test("The crop-frame input: identity defaults, the engine's surfaces, the scale initializer and what S16 will pass")
    func effectsFrame() throws {
        let whole = EffectsFrame.whole(imageWidth: 640, imageHeight: 426)
        #expect(whole.frameX == 0 && whole.frameY == 0 && whole.frameWidth == 640 && whole.frameHeight == 426 && whole.angle == 0)
        #expect(whole.dihedral.isIdentity && whole.outputWidth == 640 && whole.originX == 0 && whole.stepX == 1 && whole.stepY == 1 && whole.isValid)
        #expect(EffectsFrame(sourceWidth: 640, sourceHeight: 426) == whole, "every default is the identity")
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        let fit = BufferDescriptor(width: 2560, height: 1707, bytesPerRow: 2560 * 8, sourceConfigHash: hash, resolutionScale: 6960.0 / 2560, storageOwner: "test")
        let fitFrame = EffectsFrame.buffer(fit, isFullResolution: false, fullWidth: 6960, fullHeight: 4640)
        #expect(fitFrame == Self.fitFrame && abs(fitFrame.stepX - 2.71875) <= 1e-15 && abs(fitFrame.stepY - 4640.0 / 1707) <= 1e-15)
        let region = BufferDescriptor(width: 1800, height: 1200, bytesPerRow: 1800 * 8, sourceConfigHash: hash, resolutionScale: 1,
                                      regionOriginX: 3000, regionOriginY: 2000, storageOwner: "test")
        let regionFrame = EffectsFrame.buffer(region, isFullResolution: true, fullWidth: 6960, fullHeight: 4640)
        #expect(regionFrame == Self.regionFrame && regionFrame.stepX == 1 && regionFrame.originX == 3000 && regionFrame.originY == 2000)
        // GR-F2: a 100% region and the export read the same field (the image origin is not part of the field).
        #expect(GrainFieldSpec(seed: 3, size: 25, roughness: 50, frame: regionFrame) == GrainFieldSpec(seed: 3, size: 25, roughness: 50, frame: Self.fullFrame))
        #expect(GrainFieldSpec(seed: 3, size: 25, roughness: 50, frame: fitFrame) != GrainFieldSpec(seed: 3, size: 25, roughness: 50, frame: Self.fullFrame),
                "another scale is another field (the same lattice behind a prefilter)")
        // The scale initializer: the rounded scaled crop, turned by the dihedral element.
        let scaled = EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, frameX: 148.4916, frameY: 98.9944, frameWidth: 6663.015,
                                  frameHeight: 4442.01, angle: 1.72, dihedral: EffectsDihedral(quarterTurns: 1, flipH: true), scale: 1)
        #expect(scaled == Self.g9Frame(turns: 1, flip: true))
        #expect(scaled.at(originX: 1200, originY: 900).originX == 1200 && scaled.at(originX: 1200, originY: 900).frameX == scaled.frameX)
        // Normalized vignette coordinates: the first and last pixel centers of the output frame.
        let first = whole.vignettePoint(i: 0, j: 0), last = whole.vignettePoint(i: 639, j: 425)
        #expect(abs(first.u + 1 - 1.0 / 640) <= 1e-15 && abs(last.u - 1 + 1.0 / 640) <= 1e-15 && abs(first.v + 1 - 1.0 / 426) <= 1e-15)
        #expect(!EffectsFrame(sourceWidth: 0, sourceHeight: 4, outputWidth: 4, outputHeight: 4).isValid
            && !EffectsFrame(sourceWidth: 4, sourceHeight: 4, frameWidth: .nan, outputWidth: 4, outputHeight: 4).isValid)
    }

    // MARK: GR-F1…F4, T-TILE: determinism, tiles, bands, zoom and export

    static func bits(_ values: [Double]) -> [UInt64] { values.map(\.bitPattern) }

    @Test("GR-F1: the separable rectangle generator equals the pixel-by-pixel definition bit for bit, for all eight dihedral elements and four scales")
    func rectangleEqualsDefinition() throws {
        var compared = 0
        for (index, dihedral) in EffectsDihedral.all.enumerated() {
            let scale = [1.0, 0.368, 0.5, 2.0][index % 4]
            let frame = Self.g9Frame(turns: dihedral.quarterTurns, flip: dihedral.flipH, scale: scale)
            let spec = GrainFieldSpec(seed: Self.sheetSeed, size: [25, 0, 100, 60][index % 4], roughness: [50, 0, 100, 38][(index / 2) % 4], frame: frame)
            let x = 17 + index * 31, y = 9 + index * 13, width = 21, height = 15
            let rectangle = GrainFieldGenerator.values(spec, x: x, y: y, width: width, height: height)
            var differing = 0
            for row in 0..<height {
                for column in 0..<width where rectangle[row * width + column].bitPattern != GrainFieldGenerator.value(spec, x: x + column, y: y + row).bitPattern {
                    differing += 1
                }
            }
            #expect(differing == 0, "\(dihedral) scale \(scale): \(differing) of \(width * height) values differ")
            compared += width * height
        }
        // Outside the frame (a tile that overhangs the edge) and at negative coordinates the field is still defined.
        let spec = GrainFieldSpec(seed: 5, size: 25, roughness: 50, frame: Self.g9Frame(turns: 3, flip: true, scale: 0.368))
        let overhang = GrainFieldGenerator.values(spec, x: -3, y: spec.outputHeight - 4, width: 9, height: 9)
        #expect(overhang.count == 81 && overhang[0].bitPattern == GrainFieldGenerator.value(spec, x: -3, y: spec.outputHeight - 4).bitPattern
            && overhang.allSatisfy(\.isFinite))
        writeS15Evidence("GR-F1-rectangle-vs-definition.json", ["valuesCompared": compared, "differing": 0])
    }

    @Test("GR-F1 / T-TILE (CPU): the whole frame, 512-row bands and cached 256-pixel tiles hold bit-identical grain; a second run reproduces it")
    func bandsTilesWhole() throws {
        var report: [[String: Any]] = []
        let cases: [(String, EffectsFrame, Int, Int)] = [
            ("identity, scale 1", EffectsFrame.whole(imageWidth: 300, imageHeight: 1100), 300, 1100),
            ("G-9 fit, 1 turn + flip", Self.g9Frame(turns: 1, flip: true, scale: 0.368), 280, 1040),
        ]
        for (name, frame, width, height) in cases {
            let spec = GrainFieldSpec(seed: Self.sheetSeed, size: 25, roughness: 50, frame: frame)
            let whole = GrainFieldGenerator.values(spec, x: 0, y: 0, width: width, height: height)
            // 512-row bands (the export's band height).
            var banded: [Double] = []
            var top = 0
            while top < height {
                let rows = min(512, height - top)
                banded += GrainFieldGenerator.values(spec, x: 0, y: top, width: width, height: rows)
                top += rows
            }
            #expect(Self.bits(banded) == Self.bits(whole), "\(name): bands")
            // The cache's tiles, read as one rectangle and as bands, in Float32 (what the kernel reads).
            let cache = GrainFieldCache(limitBytes: 64 * 1024 * 1024)
            let wholeFloat = whole.map { Float($0) }
            let assembled = cache.field(spec, x: 0, y: 0, width: width, height: height)
            #expect(assembled.map(\.bitPattern) == wholeFloat.map(\.bitPattern), "\(name): tiles")
            let strip = cache.field(spec, x: 37, y: 500, width: 101, height: 77)
            var stripExpected: [Float] = []
            for row in 500..<577 { stripExpected += wholeFloat[(row * width + 37)..<(row * width + 138)] }
            #expect(strip.map(\.bitPattern) == stripExpected.map(\.bitPattern), "\(name): a rectangle across tile borders")
            #expect(cache.statistics.hits > 0 && cache.statistics.generated == ((width + 255) / 256) * ((height + 255) / 256))
            // GR-F3 in memory: drop every tile and generate again: the same bytes.
            cache.removeAll()
            #expect(cache.field(spec, x: 0, y: 0, width: width, height: height).map(\.bitPattern) == wholeFloat.map(\.bitPattern), "\(name): regenerated")
            // Not stored (the export's mode): nothing is kept, the values are the same.
            let transient = GrainFieldCache(limitBytes: 64 * 1024 * 1024)
            #expect(transient.field(spec, x: 0, y: 512, width: width, height: 100, store: false).map(\.bitPattern)
                == Array(wholeFloat[(512 * width)..<(612 * width)]).map(\.bitPattern))
            #expect(transient.statistics.tiles == 0 && transient.statistics.bytes == 0)
            report.append(["case": name, "width": width, "height": height, "bandRows": 512, "tile": GrainFieldCache.tileSize, "differing": 0])
        }
        writeS15Evidence("GR-F1-T-TILE-cpu.json", ["cases": report])
    }

    @Test("GR-F2 (CPU): a 100% region of the photo holds exactly the grain and the vignette of the same pixels of the export")
    func regionEqualsExport() throws {
        let export = Self.fullFrame, region = Self.regionFrame
        let exportSpec = GrainFieldSpec(seed: Self.sheetSeed, size: 20, roughness: 38, frame: export)
        let regionSpec = GrainFieldSpec(seed: Self.sheetSeed, size: 20, roughness: 38, frame: region)
        let fromRegion = GrainFieldGenerator.values(regionSpec, x: region.originX, y: region.originY, width: 40, height: 30)
        let fromExport = GrainFieldGenerator.values(exportSpec, x: 3000, y: 2000, width: 40, height: 30)
        #expect(Self.bits(fromRegion) == Self.bits(fromExport))
        let vignette = VignetteOperator(try Self.vignette(-30, 50, 0, 60, 50))
        let grain = GrainOperator(try Self.grain(10, 20, 38))
        let rgb = Vector(0.5, 0.42, 0.3)
        for (i, j) in [(0, 0), (39, 29), (13, 7)] {
            let inRegion = grain.apply(vignette.apply(rgb, i: i, j: j, frame: region), field: fromRegion[j * 40 + i])
            let inExport = grain.apply(vignette.apply(rgb, i: 3000 + i, j: 2000 + j, frame: export), field: fromExport[j * 40 + i])
            #expect(inRegion == inExport, "(\(i), \(j))")
        }
    }

    @Test("The field cache is bounded: least recently used tiles go first, hits do not regenerate, a spec is its key")
    func cacheBound() throws {
        let tileBytes = GrainFieldCache.tileSize * GrainFieldCache.tileSize * 4
        let cache = GrainFieldCache(limitBytes: 3 * tileBytes)
        let spec = GrainFieldSpec(seed: 11, size: 25, roughness: 50, frame: EffectsFrame.whole(imageWidth: 2048, imageHeight: 256))
        _ = cache.field(spec, x: 0, y: 0, width: 512, height: 256) // tiles 0, 1
        #expect(cache.statistics.tiles == 2 && cache.statistics.generated == 2 && cache.statistics.evictions == 0)
        _ = cache.field(spec, x: 0, y: 0, width: 256, height: 256) // tile 0 again: a hit
        #expect(cache.statistics.hits == 1 && cache.statistics.generated == 2)
        _ = cache.field(spec, x: 512, y: 0, width: 512, height: 256) // tiles 2, 3: one eviction, and it is tile 1
        var statistics = cache.statistics
        #expect(statistics.tiles == 3 && statistics.bytes == 3 * tileBytes && statistics.bytes <= cache.limitBytes && statistics.evictions == 1)
        _ = cache.field(spec, x: 0, y: 0, width: 256, height: 256)
        #expect(cache.statistics.generated == 4, "tile 0 was kept (used most recently before the eviction)")
        _ = cache.field(spec, x: 256, y: 0, width: 256, height: 256)
        #expect(cache.statistics.generated == 5, "tile 1 was the one evicted")
        // Another seed, size, roughness or scale is another field: no tile is shared.
        let before = cache.statistics.generated
        _ = cache.field(GrainFieldSpec(seed: 12, size: 25, roughness: 50, frame: EffectsFrame.whole(imageWidth: 2048, imageHeight: 256)), x: 0, y: 0, width: 1, height: 1)
        _ = cache.field(GrainFieldSpec(seed: 11, size: 26, roughness: 50, frame: EffectsFrame.whole(imageWidth: 2048, imageHeight: 256)), x: 0, y: 0, width: 1, height: 1)
        _ = cache.field(GrainFieldSpec(seed: 11, size: 25, roughness: 51, frame: EffectsFrame.whole(imageWidth: 2048, imageHeight: 256)), x: 0, y: 0, width: 1, height: 1)
        _ = cache.field(GrainFieldSpec(seed: 11, size: 25, roughness: 50, frame: EffectsFrame.whole(imageWidth: 1024, imageHeight: 128, sourceWidth: 2048, sourceHeight: 256)),
                        x: 0, y: 0, width: 1, height: 1)
        statistics = cache.statistics
        #expect(statistics.generated == before + 4 && statistics.bytes <= cache.limitBytes)
        // A cache too small for one tile keeps nothing and still answers.
        let tiny = GrainFieldCache(limitBytes: 1000)
        #expect(tiny.field(spec, x: 3, y: 4, width: 2, height: 2) == [0, 1, 256, 257].map { Float(GrainFieldGenerator.value(spec, x: 3 + $0 % 256, y: 4 + $0 / 256)) })
        #expect(tiny.statistics.tiles == 0)
        #expect(GrainFieldCache.floorDivide(-1, 256) == -1 && GrainFieldCache.floorDivide(-256, 256) == -1 && GrainFieldCache.floorDivide(-257, 256) == -2
            && GrainFieldCache.floorDivide(255, 256) == 0 && GrainFieldCache.floorDivide(256, 256) == 1)
        #expect(GrainFieldCache.defaultLimitBytes == 48 * 1024 * 1024 && GrainFieldCache.shared.limitBytes == GrainFieldCache.defaultLimitBytes)
    }

    @Test("Scale consistency (C-30): the field's standard deviation is 1 at full resolution and 0.756 / 0.621 at scales 0.5 / 0.368, within 3%")
    func scaleStatistics() throws {
        var report: [[String: Any]] = []
        for (step, expected) in [(1.0, 1.0), (2.0, 0.756), (1 / 0.368, 0.621)] {
            let side = 384
            let frame = EffectsFrame(sourceWidth: 20_000, sourceHeight: 20_000, frameWidth: Double(side) * step, frameHeight: Double(side) * step,
                                     outputWidth: side, outputHeight: side)
            let spec = GrainFieldSpec(seed: Self.sheetSeed, size: 25, roughness: 0, frame: frame)
            #expect(abs(spec.stepX - step) <= 1e-12)
            let values = GrainFieldGenerator.octaveRectangle(spec, octave: 0, kx: 0, ky: 0, width: side, height: side)
            let mean = values.reduce(0, +) / Double(values.count)
            let deviation = (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
            #expect(abs(deviation - expected) <= 0.03 * expected, "step \(step): \(deviation) vs \(expected)")
            #expect(abs(mean) <= 0.08, "step \(step): mean \(mean)")
            report.append(["step": step, "standardDeviation": deviation, "expected": expected, "mean": mean, "samples": values.count])
        }
        writeS15Evidence("E-GRAIN-scale-statistics.json", ["size": 25, "octave": 0, "tolerance": "3%", "scales": report])
    }

    // MARK: MONO (build-time facts, never runtime rejections)

    @Test("MONO: a darkening vignette keeps dY′/dY ≥ 0.3536; grain keeps dL′/dL ≥ 0.314 for every size; the oracle finds the same")
    func monotone() throws {
        var worstVignette = Double.infinity
        for amount in [-100, -50] {
            for highlights in [0, 50, 100] {
                let operation = VignetteOperator(try Self.vignette(amount, 50, 0, 50, highlights))
                for weight in [0.3, 1.0] {
                    var previous: Double?
                    for n in 1...40_000 {
                        let y = Double(n) / 10_000
                        let out = y * operation.gain(luminance: y, weight: weight)
                        if let previous { worstVignette = min(worstVignette, (out - previous) * 10_000) }
                        previous = out
                    }
                }
            }
        }
        #expect(worstVignette >= VignetteOperator.minimumSlope - 1e-9 && abs(VignetteOperator.minimumSlope - 0.3536) <= 5e-5, "\(worstVignette)")
        var worstGrain = Double.infinity
        let maximal = GrainOperator(try Self.grain(100))
        for field in [-GrainFieldSpec.bound, GrainFieldSpec.bound, 2.0, -0.5] {
            var previous: Double?
            for n in 0...100_000 {
                let lightness = Double(n) / 100_000
                let out = maximal.lightness(lightness, field: field)
                if let previous { worstGrain = min(worstGrain, (out - previous) * 100_000) }
                previous = out
            }
        }
        #expect(worstGrain >= GrainOperator.minimumSlope - 1e-6 && abs(GrainOperator.minimumSlope - 0.314) <= 5e-4, "\(worstGrain)")
        // The bound holds because the field is bounded: tanh keeps |F_c| ≤ 4 whatever the lattice gives.
        #expect(abs(GrainFieldGenerator.bounded(1e6)) <= 4 && abs(GrainFieldGenerator.bounded(-15.35)) <= 4 && GrainFieldGenerator.bounded(0) == 0)
        #expect(abs(GrainFieldGenerator.bounded(2) - 2) / 2 < 0.08, "distortion below 8% at two standard deviations")
        let oracle = try S15Oracle.call(["mono"])
        #expect(abs(S15Oracle.double(oracle["vignetteMinimumSlope"]) - worstVignette) <= 1e-9)
        #expect(abs(S15Oracle.double(oracle["grainAnalyticBound"]) - GrainOperator.minimumSlope) <= 1e-15 && S15Oracle.double(oracle["grainMinimumSlope"]) >= 0.314)
        writeS15Evidence("MONO.json", ["vignetteMinimumSlope": worstVignette, "vignetteBound": VignetteOperator.minimumSlope,
                                       "grainMinimumSlope": worstGrain, "grainBound": GrainOperator.minimumSlope])
    }

    // MARK: T-ID, GR-F4, nodes and refusals

    @Test("T-ID / GR-F4: amount 0 has no node and returns the input object; nodes run last, vignette then grain; nothing is skipped silently")
    func identityAndNodes() throws {
        let vignette = try Self.vignette(-30, 50, 0, 60, 50), grain = try Self.grain(25)
        #expect(DevelopGraph.nodes(DevelopValues(postCropVignette: vignette)) == [.postCropVignette(vignette)])
        #expect(DevelopGraph.nodes(DevelopValues(grain: grain)) == [.grain(grain)])
        let presence = try PresenceValues(vibrance: 11)
        let all = DevelopValues(exposure: .clamping(hundredths: 37), presence: presence, postCropVignette: vignette, grain: grain)
        #expect(DevelopGraph.nodes(all) == [.exposure(hundredths: 37), .presence(presence), .postCropVignette(vignette), .grain(grain)])
        let compiled = DevelopGraph.compile(all)
        #expect(compiled[GraphSlot.postCropVignette.rawValue].node == .postCropVignette(vignette) && compiled[GraphSlot.grain.rawValue].node == .grain(grain))
        #expect(compiled[GraphSlot.geometry.rawValue].node == nil && compiled[GraphSlot.defringe.rawValue].node == nil)
        #expect(GraphRegistry.isAvailable(.postCropVignette) && GraphRegistry.isAvailable(.grain))
        // Recipe identity is not render identity: values stored at amount 0 have no node (GR-F4).
        let storedVignette = VignetteValues.identity.with(.midpoint, 30).with(.feather, 80)
        let storedGrain = try Self.grain(0, 60, 10)
        let stored = DevelopValues(postCropVignette: storedVignette, grain: storedGrain)
        #expect(DevelopGraph.nodes(stored).isEmpty && !stored.isIdentity)

        let input: [Float] = [0.02, 0.1, 0.3, 1, 1.4, 0.9, 0.2, 1, -0.125, 0, 2047, 1]
        let image = Pixels.image(input, width: 3, colorSpace: WorkingSpaces.linearRec2020)
        // No kernels are needed (or touched) at render identity: the input object itself comes back.
        #expect(try DevelopGraph.apply(stored, to: image) === image)
        #expect(try DevelopGraph.apply(DevelopValues(postCropVignette: .identity, grain: .identity), to: image, frame: Self.fitFrame) === image)
        // Without the kernel library a vignette or grain node is an error, never a skip.
        for values in [DevelopValues(postCropVignette: vignette), DevelopValues(grain: grain)] {
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(values, to: image, kernels: nil) }?.code == .resourceUnavailable)
            #expect(caughtPhotoError { try DevelopGraph.preflight(values, kernels: nil) }?.code == .resourceUnavailable)
        }
        #expect(caughtPhotoError { try DevelopGraph.preflight(stored, kernels: nil) } == nil)
        // Another vignette style is never rendered as Highlight Priority (U-10): refused before any render, even at amount 0.
        for style in VignetteStyle.unsupported {
            for amount in [-30, 0] {
                let other = DevelopValues(postCropVignette: try VignetteValues(amount: amount, style: style, version: 1))
                let error = caughtPhotoError { try DevelopGraph.preflight(other, kernels: nil) }
                #expect(error?.code == .unsupportedOperation && error?.safeDiagnostic == VignetteValues.unsupportedStyleDiagnostic, "\(style) \(amount)")
            }
            let rendered = DevelopValues(postCropVignette: try VignetteValues(amount: -30, style: style, version: 1))
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(rendered, to: image, kernels: nil) }?.code == .unsupportedOperation)
        }
        // `before:` stops the walk before the two stages.
        #expect(try DevelopGraph.apply(DevelopValues(postCropVignette: vignette, grain: grain), to: image, kernels: nil, before: .postCropVignette) === image)
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(postCropVignette: vignette, grain: grain), to: image, kernels: nil, before: .grain) }?.code
            == .resourceUnavailable, "the vignette node still runs before grain")
    }

    @Test("Kernel uniforms: the vignette's frame mapping for a region, its shape, falloff and tone; grain's amplitude")
    func kernelParameters() throws {
        let operation = VignetteOperator(try Self.vignette(-30, 50, 100, 60, 50))
        // A 400×300 image at Core Image origin (10, 20) that is the region (3000, 2000) of a 6000×4000 output frame.
        let frame = EffectsFrame(sourceWidth: 6000, sourceHeight: 4000, outputWidth: 6000, outputHeight: 4000, originX: 3000, originY: 2000)
        let p = operation.kernelParameters(frame: frame, extentMinX: 10, extentMinY: 20, extentHeight: 300)
        // The kernel forms the output-frame pixel center exactly (half-integers below 2²³ are exact in float32):
        // X = x + g.x and Y = g.z − y, then u = X·g.y − 1 and v = Y·g.w − 1. So a region and the whole frame
        // compute the same u and v for the same output pixel, bit for bit.
        #expect(p.geometry == [2990, Float(2.0 / 6000), 2320, Float(2.0 / 4000)])
        // The image's top-left pixel center is Core Image (10.5, 319.5): output pixel (3000, 2000).
        let x = Float(10.5) + p.geometry[0], y = p.geometry[2] - Float(319.5)
        #expect(x == 3000.5 && y == 2000.5)
        let expected = frame.vignettePoint(i: 0, j: 0)
        #expect(abs(Double(x * p.geometry[1] - 1) - expected.u) <= 1e-6 && abs(Double(y * p.geometry[3] - 1) - expected.v) <= 1e-6)
        // The bottom-right pixel center is Core Image (409.5, 20.5): output pixel (3399, 2299).
        let x2 = Float(409.5) + p.geometry[0], y2 = p.geometry[2] - Float(20.5)
        #expect(x2 == 3399.5 && y2 == 2299.5)
        let expected2 = frame.vignettePoint(i: 399, j: 299)
        #expect(abs(Double(x2 * p.geometry[1] - 1) - expected2.u) <= 1e-6 && abs(Double(y2 * p.geometry[3] - 1) - expected2.v) <= 1e-6)
        #expect(p.shape == [1, Float(2.0 / 3.0), 2, 0.5], "ρ = +1 on a 3:2 frame; p = 2")
        #expect(p.falloff == [Float(0.75 - 0.728 / 2), Float(1 / 0.728), Float(-0.45), 0.5])
        #expect(p.tone == [1, 0.5, Float(log2(0.18)), Float(0x1p-20)] && p.luma == [Float(0.2627), Float(0.6780), Float(0.0593), 0])
        #expect(GrainOperator(try Self.grain(25)).kernelParameters == [Float(0.01), Float(0.55), Float(0.35), 0])
    }

    // MARK: GPU against the CPU references

    /// `count` pixels whose Oklab L spans the grain's active range and beyond (grays, colors, a
    /// few above 1 and near black), all non-negative.
    static func testPixels(count: Int, seed: UInt64) -> [Float] {
        var rng = S10Random(state: seed)
        var rgba = [Float](repeating: 1, count: count * 4)
        for pixel in 0..<count {
            let level = 2.5 * exp2(-9 * rng.unit())
            let tint = pixel % 4 == 0 ? [1.0, 1.0, 1.0] : [0.4 + 0.6 * rng.unit(), 0.4 + 0.6 * rng.unit(), 0.4 + 0.6 * rng.unit()]
            for channel in 0..<3 { rgba[pixel * 4 + channel] = Float(level * tint[channel]) }
        }
        return rgba
    }

    static func rgbBound(_ cpu: Vector) -> Double {
        2e-3 * max(abs(cpu.x), abs(cpu.y), abs(cpu.z), 1e-3)
    }

    @Test("T-PREC: trVignette (float32) against the CPU reference within 1e-3 EV on every pixel, for whole, region and turned frames",
          .enabled(if: photoImagingMetallib != nil))
    func vignettePrecision() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 300, height = 200
        let input = Self.testPixels(count: width * height, seed: 0x0F15_0001)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let frames: [(String, EffectsFrame)] = [
            ("whole", EffectsFrame.whole(imageWidth: width, imageHeight: height)),
            ("a region of a 6960×4640 frame", EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, outputWidth: 6960, outputHeight: 4640, originX: 6660, originY: 4440)),
            ("a fit surface region, 1 turn + flip", Self.g9Frame(turns: 1, flip: true, scale: 0.368, originX: 700, originY: 100)),
        ]
        let settings = [try Self.vignette(-30, 50, 0, 60, 50), try Self.vignette(-100, 0, -100, 0, 100), try Self.vignette(100, 100, 100, 100),
                        try Self.vignette(-2, 45, 0, 78), try Self.vignette(-70, 20, 60, 10, 40)]
        var report: [[String: Any]] = []
        for (name, frame) in frames {
            for values in settings {
                let applied = try DevelopGraph.apply(DevelopValues(postCropVignette: values), to: image, kernels: kernels, frame: frame)
                let output = Pixels.renderFloat(applied, context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                                                colorSpace: WorkingSpaces.linearRec2020)
                let operation = VignetteOperator(values)
                var worstEV = 0.0
                for j in 0..<height {
                    for i in 0..<width {
                        let index = (j * width + i) * 4
                        let rgb = Vector(Double(input[index]), Double(input[index + 1]), Double(input[index + 2]))
                        let cpu = operation.apply(rgb, i: i, j: j, frame: frame)
                        // The gain is one factor: compare it in EV on the largest channel.
                        let channel = rgb.x >= rgb.y && rgb.x >= rgb.z ? 0 : (rgb.y >= rgb.z ? 1 : 2)
                        let ours = [cpu.x, cpu.y, cpu.z][channel], theirs = Double(output[index + channel])
                        if ours > 1e-6, theirs > 0 { worstEV = max(worstEV, abs(log2(theirs / ours))) }
                        if (i + j) % 61 == 0 { #expect(output[index + 3] == 1, "alpha passes through") }
                    }
                }
                #expect(worstEV <= 1e-3, "\(name) \(values): \(worstEV) EV")
                report.append(["frame": name, "values": values.description, "worstEV": worstEV])
            }
        }
        writeS15Evidence("T-PREC-vignette.json", ["pixels": width * height, "toleranceEV": 1e-3, "cases": report])
    }

    @Test("T-OK: trGrainApply with the generated field against the CPU reference (2e-4 in Oklab), at a region origin that is not symmetric",
          .enabled(if: photoImagingMetallib != nil))
    func grainPrecision() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 300, height = 200
        let input = Self.testPixels(count: width * height, seed: 0x0F15_0002)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        // A region origin off every tile border and not symmetric in x or y: a transposed or flipped field cannot pass.
        let frames: [(String, EffectsFrame)] = [
            ("a 100% region", EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, outputWidth: 6960, outputHeight: 4640, originX: 1003, originY: 707)),
            ("a fit surface region, 3 turns", Self.g9Frame(turns: 3, flip: false, scale: 0.368, originX: 131, originY: 517)),
        ]
        var report: [[String: Any]] = []
        for (name, frame) in frames {
            for values in [try Self.grain(100), try Self.grain(25, 20, 38), try Self.grain(60, 100, 0, seed: 77)] {
                let applied = try DevelopGraph.apply(DevelopValues(grain: values), to: image, kernels: kernels, frame: frame)
                let output = Pixels.renderFloat(applied, context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                                                colorSpace: WorkingSpaces.linearRec2020)
                let spec = GrainFieldSpec(seed: try #require(values.seed), size: values.size, roughness: values.roughness, frame: frame)
                let field = GrainFieldGenerator.values(spec, x: frame.originX, y: frame.originY, width: width, height: height)
                let operation = GrainOperator(values)
                var worst = 0.0, changed = 0
                for pixel in 0..<(width * height) {
                    let index = pixel * 4
                    let rgb = Vector(Double(input[index]), Double(input[index + 1]), Double(input[index + 2]))
                    let cpu = operation.apply(rgb, field: Double(Float(field[pixel])))
                    let error = max(abs(Double(output[index]) - cpu.x), abs(Double(output[index + 1]) - cpu.y), abs(Double(output[index + 2]) - cpu.z))
                    worst = max(worst, error / Self.rgbBound(cpu))
                    if abs(cpu.x - rgb.x) > 20 * Self.rgbBound(cpu) { changed += 1 }
                }
                #expect(worst <= 1, "\(name) \(values): \(worst) × the bound")
                #expect(changed > width * height / 40, "the test is sensitive: grain moved \(changed) pixels by more than 20× the bound")
                report.append(["frame": name, "values": values.description, "worstOverBound": worst, "pixelsMovedBeyond20xBound": changed])
            }
        }
        writeS15Evidence("T-OK-grain.json", ["pixels": width * height, "boundRGB": "2e-3 · max(|rgb′|, 1e-3)", "cases": report])
    }

    @Test("T-TILE / GR-F1 / GR-F2 (GPU): vignette and grain rendered whole equal 512-row bands bit for bit, and a region image equals the same pixels of the whole",
          .enabled(if: photoImagingMetallib != nil))
    func gpuBandsAndRegion() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 320, height = 1100
        let rgba = Self.testPixels(count: width * height, seed: 0x0F15_0003)
        let image = Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let values = DevelopValues(exposure: .clamping(hundredths: 33), postCropVignette: try Self.vignette(-30, 50, 0, 60, 50), grain: try Self.grain(25))
        let frame = EffectsFrame.whole(imageWidth: width, imageHeight: height)
        // Export's mode: full resolution, field tiles not kept.
        let applied = try DevelopGraph.apply(values, to: image, kernels: kernels, frame: frame, storeGrainField: false)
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
        // A second render reproduces the first (the field comes from the stored seed).
        let again = Pixels.renderFloat(try DevelopGraph.apply(values, to: image, kernels: kernels, frame: frame), context: context, width: width,
                                       height: height, colorSpace: WorkingSpaces.linearRec2020)
        #expect(again.map(\.bitPattern) == whole.map(\.bitPattern), "GR-F3: the same bytes again")
        // GR-F2: the pixels of rows 600…799, columns 100…259, as their own image with the region's frame (a 100% view).
        let regionWidth = 160, regionHeight = 200, originX = 100, originY = 600
        var regionPixels = [Float]()
        for row in originY..<(originY + regionHeight) { regionPixels += rgba[((row * width + originX) * 4)..<((row * width + originX + regionWidth) * 4)] }
        let regionImage = Pixels.image(regionPixels, width: regionWidth, colorSpace: WorkingSpaces.linearRec2020)
        let region = try DevelopGraph.apply(values, to: regionImage, kernels: kernels, frame: frame.at(originX: originX, originY: originY))
        let regionOutput = Pixels.renderFloat(region, context: context, width: regionWidth, height: regionHeight, colorSpace: WorkingSpaces.linearRec2020)
        var regionDiffering = 0
        for row in 0..<regionHeight {
            for column in 0..<(regionWidth * 4) where regionOutput[row * regionWidth * 4 + column].bitPattern
                != whole[((originY + row) * width + originX) * 4 + column].bitPattern {
                regionDiffering += 1
            }
        }
        #expect(regionDiffering == 0, "\(regionDiffering) values of the region differ from the whole frame's")
        // Grain at amount 0 with its seed stored renders exactly like no grain (GR-F4).
        let noGrain = DevelopValues(exposure: values.exposure, postCropVignette: values.postCropVignette)
        var storedOnly = noGrain
        storedOnly.grain = try Self.grain(0, 60, 10)
        let a = Pixels.renderFloat(try DevelopGraph.apply(noGrain, to: image, kernels: kernels, frame: frame), context: context, width: width, height: 64,
                                   colorSpace: WorkingSpaces.linearRec2020)
        let b = Pixels.renderFloat(try DevelopGraph.apply(storedOnly, to: image, kernels: kernels, frame: frame), context: context, width: width, height: 64,
                                   colorSpace: WorkingSpaces.linearRec2020)
        #expect(a.map(\.bitPattern) == b.map(\.bitPattern))
        writeS15Evidence("T-TILE-GR-gpu.json", ["width": width, "height": height, "bandRows": 512, "differingValues": differing,
                                                "regionDifferingValues": regionDiffering])
    }

    // MARK: The engine

    static func request(_ source: RawSourceHandle, _ values: DevelopValues) -> RenderRequest {
        RenderRequest(
            variantID: VariantID(), generation: 1, source: source, values: values,
            recipeHash: TestDigester().sha256(of: Data("\(values.exposure.hundredths)|\(values.postCropVignette)|\(values.grain)".utf8)),
            quality: .fit, view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 640, canvasPixelHeight: 426), region: nil,
            diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil
        )
    }

    @Test("Engine: the vignette darkens the corners by its gain and leaves the center; grain changes the frame and is the same on every render; stored-only values change nothing",
          .enabled(if: photoImagingMetallib != nil))
    func engineRender() async throws {
        let engine = try S09AnalysisAutoHistogramTests.engine()
        defer { engine.shutdown() }
        let source = S09AnalysisAutoHistogramTests.source(150)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let plainRequest = Self.request(source, .identity)
        let plainFrame = try await engine.render(plainRequest)
        let plain = readTexture(plainFrame.texture)
        let points = [NormalizedPoint(x: 0.5, y: 0.5), NormalizedPoint(x: 0.02, y: 0.03), NormalizedPoint(x: 0.97, y: 0.96)]
        let reference = try #require(await engine.sample(plainFrame, request: plainRequest, points: points))
        // Vignette −100 with feather 0: weight 0 at the center, 1 at the corners; highlights 0, so the gain is 2^−1.5 there.
        let vignette = DevelopValues(postCropVignette: try Self.vignette(-100, 50, 0, 0))
        let vignetteRequest = Self.request(source, vignette)
        let vignetteFrame = try await engine.render(vignetteRequest)
        let sampled = try #require(await engine.sample(vignetteFrame, request: vignetteRequest, points: points))
        #expect(sampled.points.count == 3 && reference.points.count == 3)
        for channel in 0..<3 {
            #expect(abs(Double(sampled.points[0].working[channel]) - Double(reference.points[0].working[channel])) <= 1e-6, "the center is unchanged")
            for corner in 1...2 {
                let ratio = Double(sampled.points[corner].working[channel]) / Double(reference.points[corner].working[channel])
                #expect(abs(ratio - pow(2, -1.5)) <= 1e-3, "corner \(corner) channel \(channel): ratio \(ratio)")
            }
        }
        // Grain: the frame changes; two renders are identical; the stored preview path and the histogram take the same graph.
        let grain = DevelopValues(grain: try Self.grain(100))
        let first = readTexture(try await engine.render(Self.request(source, grain)).texture)
        let second = readTexture(try await engine.render(Self.request(source, grain)).texture)
        #expect(first != plain && first == second, "grain changed the frame, deterministically")
        let stored = DevelopValues(postCropVignette: VignetteValues.identity.with(.midpoint, 30), grain: try Self.grain(0, 60, 10))
        #expect(readTexture(try await engine.render(Self.request(source, stored)).texture) == plain, "values stored at amount 0 render like no operation")
        #expect(await engine.histogram(Self.request(source, DevelopValues(postCropVignette: try Self.vignette(-30), grain: try Self.grain(25)))) != nil)
        // Another vignette style is an error at render, never a Highlight Priority frame.
        let other = DevelopValues(postCropVignette: try VignetteValues(amount: -30, style: .colorPriority, version: 1))
        do {
            _ = try await engine.render(Self.request(source, other))
            Issue.record("another vignette style rendered")
        } catch {
            #expect(((error as Any) as? PhotoError)?.code == .unsupportedOperation)
        }
    }
}
