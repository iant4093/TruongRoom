import Accelerate
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
@_spi(Testing) import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// The independent grain v4 oracle (Tests/IndependentVerifier/grain_v4.py): standard-library Python, Float64,
/// the combined two-dimensional kernel built entry by entry; run in its own process.
enum GrainV4Oracle {
    static let script = repositoryRoot.appending(path: "Tests/IndependentVerifier/grain_v4.py").path(percentEncoded: false)

    static func call(_ arguments: [String], spec: [String: Any]? = nil) throws -> [String: Any] {
        var all = ["-B", script] + arguments
        var specURL: URL?
        if let spec {
            let url = FileManager.default.temporaryDirectory.appending(path: "grain-v4-spec-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: spec).write(to: url)
            all.append(url.path(percentEncoded: false))
            specURL = url
        }
        defer { if let specURL { try? FileManager.default.removeItem(at: specURL) } }
        let result = try S09Oracle.run("/usr/bin/python3", all)
        guard result.status == 0, let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw S09Oracle.Unavailable(description: "grain_v4.py \(arguments) exit \(result.status): \(result.stderr.suffix(400))")
        }
        return object
    }
}

/// ADR-103: `grain` version 4 (E-FX card 3, arm G4, frozen `ae6bc45c…`) and Lightroom's fixed seed.
///
/// - FIX: the field and the amplitude against the independent oracle (1e-9), and against the card's own
///   reference statistics (σ and the PSD centroid within 2 %, the card's tolerance);
/// - GR-F1 / L-TILE: the separable rectangle equals the pixel definition bit for bit; the whole frame, 512-row
///   bands, cached 256-pixel tiles and any rectangle hold bit-identical values, for an identity frame, a 60 %
///   centred crop, a +7.5° angled crop and a dihedral, at full and fit size (CPU and GPU);
/// - L-DET (ADR-103): the fixed seed; two imports, a virtual copy and two photos;
/// - L-REG: version-1 recipes keep their version, seed, field and kernel;
/// - L-PE: a 100 % region equals the export's pixels; the fit-surface approximation is reported;
/// - L-PREC: `trGrainApplyV4` against the Float64 reference within 2e-4 in V;
/// - L-MONO-G and the cost line (opt-in: `TR_ADR103_COST=1`).
@Suite("ADR-103 imaging: grain v4 (FIX, L-TILE, L-DET, L-REG, L-PE, L-PREC, L-MONO-G, L-COST)", .serialized)
struct ADR103GrainV4Tests {
    typealias Vector = Oklab.Vector

    static let seed = GrainSeed.lightroomLike
    static let r7 = (width: 6960, height: 4640)

    static func grain(_ amount: Int, _ size: Int = 25, _ roughness: Int = 50, seed: UInt32 = Self.seed) throws -> GrainValues {
        try GrainValues(amount: amount, size: size, roughness: roughness, seed: seed, version: 4)
    }

    static func spec(_ values: GrainValues, _ frame: EffectsFrame) throws -> GrainFieldSpec {
        GrainFieldSpec(seed: try #require(values.seed), size: values.size, roughness: values.roughness, frame: frame, version: values.version)
    }

    static func bits(_ values: [Double]) -> [UInt64] { values.map(\.bitPattern) }

    /// S16's straighten geometry at another angle: the inscribed 3:2 crop of an R7 frame, turns and flip, a scale.
    static func angledFrame(angle: Double = 7.5, turns: Int = 0, flip: Bool = false, scale: Double = 1, originX: Int = 0, originY: Int = 0) -> EffectsFrame {
        let dihedral = EffectsDihedral(quarterTurns: turns, flipH: flip)
        let wide = Int((6200.0 * scale).rounded()), high = Int((4133.0 * scale).rounded())
        return EffectsFrame(
            sourceWidth: r7.width, sourceHeight: r7.height, frameX: 380.25, frameY: 253.5, frameWidth: 6200.0, frameHeight: 4133.0,
            angle: angle, dihedral: dihedral, outputWidth: dihedral.swapsAxes ? high : wide, outputHeight: dihedral.swapsAxes ? wide : high,
            originX: originX, originY: originY
        )
    }

    /// A 60 % centred crop of an R7 frame at a scale.
    static func centredCrop(scale: Double = 1, originX: Int = 0, originY: Int = 0) -> EffectsFrame {
        let frame = EffectsFrame(sourceWidth: r7.width, sourceHeight: r7.height, frameX: 1392, frameY: 928, frameWidth: 4176, frameHeight: 2784,
                                 scale: scale)
        return frame.at(originX: originX, originY: originY)
    }

    static let frames: [(name: String, frame: EffectsFrame)] = [
        ("identity full", EffectsFrame.whole(imageWidth: r7.width, imageHeight: r7.height)),
        ("identity fit", EffectsFrame.whole(imageWidth: 2560, imageHeight: 1707, sourceWidth: r7.width, sourceHeight: r7.height)),
        ("identity full region", EffectsFrame(sourceWidth: r7.width, sourceHeight: r7.height, outputWidth: r7.width, outputHeight: r7.height,
                                              originX: 3000, originY: 2000)),
        ("60% crop full", centredCrop()),
        ("+7.5° full, 1 turn + flip", angledFrame(turns: 1, flip: true)),
        ("+7.5° fit, 3 turns", angledFrame(turns: 3, scale: 0.368)),
        ("+7.5° half, flip, region", angledFrame(flip: true, scale: 0.5, originX: 700, originY: 300)),
    ]

    // MARK: FIX — the frozen laws and the oracle

    @Test("FIX: the frozen laws (σ₀, σ₁, h, amplitude) equal the oracle's typed-again numbers at and between the knots")
    func laws() throws {
        let oracle = try GrainV4Oracle.call(["laws"])
        #expect(S15Oracle.double(oracle["gamma"]) == GrainV4Model.gamma)
        let rows = try #require(oracle["rows"] as? [[String: Any]])
        #expect(rows.count == 55)
        for row in rows {
            let size = try #require(row["size"] as? Int), roughness = try #require(row["roughness"] as? Int)
            #expect(abs(GrainV4Model.sigma(size: size, octave: 0) - S15Oracle.double(row["sigma0"])) <= 1e-12, "σ₀ size \(size)")
            #expect(abs(GrainV4Model.sigma(size: size, octave: 1) - S15Oracle.double(row["sigma1"])) <= 1e-12, "σ₁ size \(size)")
            #expect(abs(GrainV4Model.highPass(size: size) - S15Oracle.double(row["highPass"])) <= 1e-12, "h size \(size)")
            for amount in [50, 100] {
                let ours = GrainV4Model.amplitude(amount: amount, size: size, roughness: roughness)
                #expect(abs(ours - S15Oracle.double(row["amplitude\(amount)"])) <= 1e-12 * max(1, ours), "a \(amount)/\(size)/\(roughness)")
            }
        }
        // The frozen knots (frozen.json to 4 significant digits) and the operator constants.
        #expect(GrainV4Model.frozenSHA256 == "ae6bc45c8d1b95e069f71c009b9f3b0ff8760ac7c5ddc399ec3d08be6ed2cc08")
        #expect(abs(GrainV4Model.sigma(size: 0, octave: 0) - 0.2731) <= 1e-15 && abs(GrainV4Model.sigma(size: 100, octave: 0) - 1.336383) <= 1e-12)
        #expect(GrainV4Model.highPass(size: 25) == 0 && GrainV4Model.highPass(size: 0) == 0.8948 && GrainV4Model.highPass(size: 10) == 0)
        #expect(GrainV4Model.amplitude(amount: 0, size: 25, roughness: 50) == 0)
        #expect(try GrainV4Oracle.call(["seed"])["seed"] as? Int == Int(GrainSeed.lightroomLike) && GrainSeed.lightroomLike == 1_414_678_321)
    }

    @Test("FIX / G-9: the v4 field agrees with the oracle's direct 2-D sum of the combined kernel to 1e-9, for every frame, size and roughness; pixel-aligned lattice points")
    func fieldOracleAgreement() throws {
        let pixels: [(Int, Int)] = [(0, 0), (1, 0), (0, 1), (17, 5), (63, 63), (255, 256), (300, 11)]
        let settings: [(size: Int, roughness: Int)] = [(0, 50), (10, 0), (20, 38), (25, 50), (60, 100), (100, 100)]
        var compared = 0, worst = 0.0
        for (index, entry) in Self.frames.enumerated() {
            for (settingIndex, setting) in settings.enumerated() where (index + settingIndex) % 2 == 0 || setting.size < 25 {
                let spec = GrainFieldSpec(seed: Self.seed &+ UInt32(index), size: setting.size, roughness: setting.roughness, frame: entry.frame, version: 4)
                let oracle = try GrainV4Oracle.call(["field"], spec: [
                    "frame": S15Oracle.json(entry.frame), "seed": Int(spec.seed), "size": setting.size, "roughness": setting.roughness,
                    "pixels": pixels.map { [$0.0, $0.1] },
                ])
                let rows = try #require(oracle["pixels"] as? [[String: Any]])
                for (row, (i, j)) in zip(rows, pixels) {
                    let x = entry.frame.originX + i, y = entry.frame.originY + j
                    let point = GrainFieldV4.latticePoint(spec, x: x, y: y)
                    let lattice = (row["lattice"] as? [Int]) ?? []
                    #expect(lattice == [point.x, point.y], "\(entry.name) size \(setting.size) (\(i), \(j)) lattice")
                    let ours = GrainFieldV4.value(spec, x: x, y: y)
                    let error = abs(ours - S15Oracle.double(row["fc"]))
                    worst = max(worst, error)
                    #expect(error <= 1e-9, "\(entry.name) size \(setting.size) roughness \(setting.roughness) (\(i), \(j)): \(ours) vs \(S15Oracle.double(row["fc"]))")
                    #expect(abs(GrainFieldV4.unbounded(spec, x: x, y: y) - S15Oracle.double(row["f"])) <= 1e-9)
                    compared += 1
                }
            }
        }
        // At full resolution without a crop the lattice point of pixel (x, y) is (x, y) itself (ADR-103: top-left anchor).
        let whole = try Self.spec(try Self.grain(50), Self.frames[0].frame)
        #expect(GrainFieldV4.latticePoint(whole, x: 0, y: 0) == (0, 0) && GrainFieldV4.latticePoint(whole, x: 6959, y: 4639) == (6959, 4639))
        writeS15Evidence("ADR103-FIX-field-oracle.json", ["compared": compared, "worstAbsolute": worst, "tolerance": 1e-9])
    }

    @Test("FIX: the v4 amplitude agrees with the oracle to 1e-12 (relative); constant tone weight, a neutral offset at Y ≤ 1e-12; alpha and hue ratios kept")
    func grainOracleAgreement() throws {
        var cases: [[String: Any]] = []
        var expected: [(Vector, Double, GrainValues)] = []
        let colors: [Vector] = [Vector(0.18, 0.18, 0.18), Vector(0.5, 0.42, 0.3), Vector(2.4, 0.1, 0.05), Vector(0, 0, 0), Vector(0.002, 0.001, 0.0005),
                                Vector(-0.01, 0.0, 0.0), Vector(1e-13, 1e-13, 1e-13)]
        for (index, rgb) in colors.enumerated() {
            for (amount, size, roughness) in [(100, 25, 50), (25, 0, 0), (50, 10, 38), (60, 100, 100), (1, 50, 75)] {
                let field = [-4.0, -1.3, 0, 0.7, 3.99][(index + amount) % 5]
                cases.append(["rgb": [rgb.x, rgb.y, rgb.z], "field": field, "amount": amount, "size": size, "roughness": roughness])
                expected.append((rgb, field, try Self.grain(amount, size, roughness)))
            }
        }
        let oracle = try #require(try GrainV4Oracle.call(["grain"], spec: ["cases": cases])["cases"] as? [[String: Any]])
        for (row, (rgb, field, values)) in zip(oracle, expected) {
            let operation = GrainOperatorV4(values)
            let ours = operation.apply(rgb, field: field)
            let theirs = S15Oracle.doubles(row["rgb"])
            for channel in 0..<3 {
                let a = [ours.x, ours.y, ours.z][channel], b = theirs[channel]
                #expect(abs(a - b) <= 1e-12 * max(1, abs(b)), "\(rgb) \(values) field \(field): \(a) vs \(b)")
            }
            #expect(abs(operation.toneValue(rgb) - S15Oracle.double(row["v"])) <= 1e-12)
            if GrainOperatorV4.luminance(rgb) > 1e-12 {
                // One factor for the three channels (the ratio is kept).
                let factor = ours.y / rgb.y
                #expect(abs(ours.x - rgb.x * factor) <= 1e-12 * max(1, abs(ours.x)))
            }
        }
        #expect(GrainOperatorV4(try Self.grain(25)).kernelParameters
            == [Float(GrainV4Model.amplitude(amount: 25, size: 25, roughness: 50)), Float(1 / 2.271), Float(2.271), Float(1e-12)])
        #expect(GrainOperatorV4.kernelLuminance[3] == 4, "the field bound travels with the luminance row")
    }

    @Test("FIX: v4 against the card's own reference (fx3_grain.py G_of on a flat base, 1024², 4 seed pairs): σ and PSD centroid within 2 % on all 16 development settings")
    func referenceStatistics() throws {
        let url = repositoryRoot.appending(path: "Tests/Fixtures/grain-v4/reference-stats.json")
        let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect((file["source"] as? String)?.contains(GrainV4Model.frozenSHA256) == true)
        let rows = try #require(file["rows"] as? [[String: Any]])
        #expect(rows.count == 16)
        let n = 1024, base = 0.18
        var fields: [String: [Double]] = [:]
        var report: [[String: Any]] = []
        var worstSigma = 0.0, worstCentroid = 0.0
        for row in rows {
            let amount = try #require(row["amount"] as? Int), size = try #require(row["size"] as? Int), roughness = try #require(row["roughness"] as? Int)
            let values = try Self.grain(amount, size, roughness)
            let key = "\(size)/\(roughness)"
            if fields[key] == nil {
                let spec = try Self.spec(values, EffectsFrame.whole(imageWidth: n, imageHeight: n))
                // The field as the kernel reads it (Float32 tiles, generated in parallel; nothing kept).
                fields[key] = GrainFieldCache(limitBytes: 0).field(spec, x: 0, y: 0, width: n, height: n, store: false).map { Double($0) }
            }
            let field = try #require(fields[key])
            let operation = GrainOperatorV4(values)
            let gray = Vector(repeating: base)
            let before = GrainOperatorV4.luminance(gray)
            let logFloor = 0x1p-12
            let grain = field.map { log2(max(GrainOperatorV4.luminance(operation.apply(gray, field: $0)), logFloor)) - log2(before) }
            let mean = grain.reduce(0, +) / Double(grain.count)
            let sigma = (grain.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(grain.count)).squareRoot()
            let centroid = Self.psdCentroid(grain, n: n)
            let sigmaRef = S15Oracle.double(row["sigma"]), centroidRef = S15Oracle.double(row["centroid"])
            let sigmaError = abs(sigma / sigmaRef - 1), centroidError = abs(centroid / centroidRef - 1)
            worstSigma = max(worstSigma, sigmaError)
            worstCentroid = max(worstCentroid, centroidError)
            #expect(sigmaError <= 0.02, "\(amount)/\(size)/\(roughness): σ \(sigma) vs \(sigmaRef)")
            #expect(centroidError <= 0.02, "\(amount)/\(size)/\(roughness): centroid \(centroid) vs \(centroidRef)")
            report.append(["amount": amount, "size": size, "roughness": roughness, "sigma": sigma, "sigmaReference": sigmaRef,
                           "centroid": centroid, "centroidReference": centroidRef, "sigmaError": sigmaError, "centroidError": centroidError])
        }
        writeS15Evidence("ADR103-FIX-reference-statistics.json", ["n": n, "baseY": base, "tolerance": 0.02, "worstSigmaError": worstSigma,
                                                                 "worstCentroidError": worstCentroid, "rows": report])
    }

    /// The card's metric: the Hann-windowed (numpy.hanning, float32) radial PSD centroid in cycles per pixel.
    static func psdCentroid(_ values: [Double], n: Int) -> Double {
        let mean = values.reduce(0, +) / Double(values.count)
        let window = (0..<n).map { Double(Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n - 1)))) }
        var real = [Double](repeating: 0, count: n * n), imaginary = [Double](repeating: 0, count: n * n)
        for row in 0..<n {
            for column in 0..<n { real[row * n + column] = (values[row * n + column] - mean) * window[row] * window[column] }
        }
        let log2n = vDSP_Length(Int(log2(Double(n))))
        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else { return .nan }
        defer { vDSP_destroy_fftsetupD(setup) }
        real.withUnsafeMutableBufferPointer { re in
            imaginary.withUnsafeMutableBufferPointer { im in
                var split = DSPDoubleSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft2d_zipD(setup, &split, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Forward))
            }
        }
        func frequency(_ k: Int) -> Double { Double(k < n / 2 ? k : k - n) / Double(n) }
        var weighted = 0.0, total = 0.0
        for row in 0..<n {
            for column in 0..<n {
                let f = hypot(frequency(row), frequency(column))
                guard f > 0 else { continue }
                let power = real[row * n + column] * real[row * n + column] + imaginary[row * n + column] * imaginary[row * n + column]
                weighted += f * power
                total += power
            }
        }
        return weighted / total
    }

    // MARK: GR-F1 / L-TILE (CPU)

    @Test("GR-F1: the separable v4 rectangle equals the pixel-by-pixel definition bit for bit, for all eight dihedral elements, four scales and the high-pass sizes")
    func rectangleEqualsDefinition() throws {
        var compared = 0
        for (index, dihedral) in EffectsDihedral.all.enumerated() {
            let scale = [1.0, 0.368, 0.5, 2.0][index % 4]
            let frame = Self.angledFrame(angle: 1.72, turns: dihedral.quarterTurns, flip: dihedral.flipH, scale: scale)
            let spec = GrainFieldSpec(seed: Self.seed, size: [25, 0, 100, 10, 17, 60, 24, 50][index], roughness: [50, 0, 100, 38][(index / 2) % 4],
                                      frame: frame, version: 4)
            let x = 17 + index * 31, y = 9 + index * 13, width = 21, height = 15
            let rectangle = GrainFieldGenerator.values(spec, x: x, y: y, width: width, height: height)
            var differing = 0
            for row in 0..<height {
                for column in 0..<width where rectangle[row * width + column].bitPattern != GrainFieldV4.value(spec, x: x + column, y: y + row).bitPattern {
                    differing += 1
                }
            }
            #expect(differing == 0, "\(dihedral) scale \(scale) size \(spec.size): \(differing) of \(width * height) values differ")
            compared += width * height
        }
        // Outside the frame and at negative coordinates the field is still defined.
        let spec = GrainFieldSpec(seed: 5, size: 0, roughness: 50, frame: Self.angledFrame(turns: 3, flip: true, scale: 0.368), version: 4)
        let overhang = GrainFieldGenerator.values(spec, x: -3, y: spec.outputHeight - 4, width: 9, height: 9)
        #expect(overhang.count == 81 && overhang[0].bitPattern == GrainFieldV4.value(spec, x: -3, y: spec.outputHeight - 4).bitPattern
            && overhang.allSatisfy(\.isFinite))
        writeS15Evidence("ADR103-GR-F1-rectangle-vs-definition.json", ["valuesCompared": compared, "differing": 0])
    }

    @Test("L-TILE (CPU): whole, 512-row bands, cached 256-pixel tiles and rectangles across tile borders hold bit-identical v4 grain; identity, 60 % crop, +7.5° crop, dihedral; full and fit")
    func bandsTilesWhole() throws {
        var report: [[String: Any]] = []
        let cases: [(String, EffectsFrame, Int, Int, Int, Int)] = [
            ("identity full", EffectsFrame.whole(imageWidth: 260, imageHeight: 700), 0, 0, 260, 700),
            ("identity fit", EffectsFrame.whole(imageWidth: 2560, imageHeight: 1707, sourceWidth: Self.r7.width, sourceHeight: Self.r7.height), 413, 290, 260, 700),
            ("60% crop full", Self.centredCrop(), 1000, 700, 260, 700),
            ("60% crop fit", Self.centredCrop(scale: 0.368), 120, 61, 260, 700),
            ("+7.5° full", Self.angledFrame(), 2001, 1003, 260, 700),
            ("+7.5° fit, 1 turn + flip", Self.angledFrame(turns: 1, flip: true, scale: 0.368), 50, 100, 260, 700),
            ("dihedral full, 1 turn + flip", EffectsFrame(sourceWidth: 2000, sourceHeight: 1500, dihedral: EffectsDihedral(quarterTurns: 1, flipH: true),
                                                           outputWidth: 1500, outputHeight: 2000), 3, 7, 260, 700),
        ]
        for (index, (name, frame, x0, y0, width, height)) in cases.enumerated() {
            // Every case runs a high-pass size and a plain one; the coarsest field alternates.
            for (size, roughness) in index % 2 == 0 ? [(25, 50), (0, 0)] : [(10, 38), (100, 100)] {
                let spec = GrainFieldSpec(seed: Self.seed, size: size, roughness: roughness, frame: frame, version: 4)
                let whole = GrainFieldGenerator.values(spec, x: x0, y: y0, width: width, height: height)
                var banded: [Double] = []
                var top = 0
                while top < height {
                    let rows = min(512, height - top)
                    banded += GrainFieldGenerator.values(spec, x: x0, y: y0 + top, width: width, height: rows)
                    top += rows
                }
                #expect(Self.bits(banded) == Self.bits(whole), "\(name) \(size)/\(roughness): bands")
                // Vertical tiles too (ADR-102's tiled export may cut columns).
                var columns = [Double](repeating: .nan, count: width * height)
                var left = 0
                while left < width {
                    let wide = min(97, width - left)
                    let part = GrainFieldGenerator.values(spec, x: x0 + left, y: y0, width: wide, height: height)
                    for row in 0..<height { for column in 0..<wide { columns[row * width + left + column] = part[row * wide + column] } }
                    left += wide
                }
                #expect(Self.bits(columns) == Self.bits(whole), "\(name) \(size)/\(roughness): column tiles")
                let cache = GrainFieldCache(limitBytes: 64 * 1024 * 1024)
                let wholeFloat = whole.map { Float($0) }
                #expect(cache.field(spec, x: x0, y: y0, width: width, height: height).map(\.bitPattern) == wholeFloat.map(\.bitPattern),
                        "\(name) \(size)/\(roughness): tiles")
                let strip = cache.field(spec, x: x0 + 37, y: y0 + 500, width: 101, height: 77, store: false)
                var expected: [Float] = []
                for row in 500..<577 { expected += wholeFloat[(row * width + 37)..<(row * width + 138)] }
                #expect(height > 577 && width > 138)
                #expect(strip.map(\.bitPattern) == expected.map(\.bitPattern), "\(name) \(size)/\(roughness): a rectangle across tile borders")
                report.append(["case": name, "size": size, "roughness": roughness, "width": width, "height": height, "differing": 0])
            }
        }
        // A version-4 field is another cache key than the version-1 field of the same numbers.
        let frame = EffectsFrame.whole(imageWidth: 512, imageHeight: 512)
        let v1 = GrainFieldSpec(seed: Self.seed, size: 25, roughness: 50, frame: frame)
        let v4 = GrainFieldSpec(seed: Self.seed, size: 25, roughness: 50, frame: frame, version: 4)
        #expect(v1 != v4 && v1.version == 1)
        let cache = GrainFieldCache(limitBytes: 64 * 1024 * 1024)
        let a = cache.field(v1, x: 0, y: 0, width: 64, height: 64), b = cache.field(v4, x: 0, y: 0, width: 64, height: 64)
        #expect(a != b && cache.statistics.generated == 2)
        writeS15Evidence("ADR103-L-TILE-cpu.json", ["cases": report])
    }

    // MARK: L-DET — ADR-103's fixed seed

    @Test("L-DET: two imports of the same file and a virtual copy store the same seed and version and render bit-identical grain; two photos show one field shifted by their crop offset")
    func determinism() throws {
        // Two imports (two variants) of one file: each first grain edit stores the fixed seed at version 4.
        // ADR-144 P5: with ProcessBump2 shipped a new grain records version 5; this is ADR-103's version-4 rule, stated with the
        // switch off (the state it was written for; version 5's determinism is ADR144GrainV5GraphTests').
        let first = VariantID(), second = VariantID()
        let (a, b) = ProcessBump2.$testOverride.withValue(false) {
            (GrainValues.identity.with(.amount, 40, seed: GrainSeed.newOperation(for: first)).with(.size, 15, seed: GrainSeed.newOperation(for: first)),
             GrainValues.identity.with(.amount, 40, seed: GrainSeed.newOperation(for: second)).with(.size, 15, seed: GrainSeed.newOperation(for: second)))
        }
        #expect(a == b && a.seed == GrainSeed.lightroomLike && a.version == 4)
        // A virtual copy carries the recipe's values (no new operation): the same.
        let copy = try GrainValues(amount: a.amount, size: a.size, roughness: a.roughness, seed: a.seed, version: a.version)
        #expect(copy == a)
        let frame = EffectsFrame.whole(imageWidth: 640, imageHeight: 480)
        let fieldA = GrainFieldGenerator.values(try Self.spec(a, frame), x: 0, y: 0, width: 640, height: 480)
        let fieldB = GrainFieldGenerator.values(try Self.spec(b, frame), x: 0, y: 0, width: 640, height: 480)
        #expect(Self.bits(fieldA) == Self.bits(fieldB), "two imports render the same grain")
        // Two different photos (an R7 and a 6000×4000 body), the same settings: the same field at the same full-resolution
        // pixels, and with crops the same field shifted by the difference of the crop origins (Lightroom: (−316, −477)).
        let r7 = EffectsFrame.whole(imageWidth: Self.r7.width, imageHeight: Self.r7.height)
        let nikon = EffectsFrame.whole(imageWidth: 6000, imageHeight: 4000)
        #expect(Self.bits(GrainFieldGenerator.values(try Self.spec(a, r7), x: 100, y: 200, width: 64, height: 48))
            == Self.bits(GrainFieldGenerator.values(try Self.spec(a, nikon), x: 100, y: 200, width: 64, height: 48)))
        let cropR7 = EffectsFrame(sourceWidth: Self.r7.width, sourceHeight: Self.r7.height, frameX: 1264, frameY: 2424, frameWidth: 2112, frameHeight: 2112,
                                  outputWidth: 2112, outputHeight: 2112)
        let cropNikon = EffectsFrame(sourceWidth: 6000, sourceHeight: 4000, frameX: 948, frameY: 1947, frameWidth: 2112, frameHeight: 2112,
                                     outputWidth: 2112, outputHeight: 2112)
        let shift = (x: 1264 - 948, y: 2424 - 1947)
        let fromR7 = GrainFieldGenerator.values(try Self.spec(a, cropR7), x: 0, y: 0, width: 200, height: 150)
        let fromNikon = GrainFieldGenerator.values(try Self.spec(a, cropNikon), x: shift.x, y: shift.y, width: 200, height: 150)
        #expect(Self.bits(fromR7) == Self.bits(fromNikon), "the same field, shifted by the crop offset")
        // Not the same at zero shift (the field is not constant).
        let unshifted = GrainFieldGenerator.values(try Self.spec(a, cropNikon), x: 0, y: 0, width: 200, height: 150)
        #expect(Self.bits(unshifted) != Self.bits(fromR7))
        writeS15Evidence("ADR103-L-DET.json", ["seed": Int(GrainSeed.lightroomLike), "version": 4, "shift": [shift.x, shift.y], "bitIdentical": true])
    }

    // MARK: L-REG — version-1 recipes

    @Test("L-REG: version-1 values keep their version and seed through edits, read the version-1 field and render through trGrainApply exactly as before")
    func legacyRecipes() throws {
        let legacy = try GrainValues(amount: 25, size: 20, roughness: 38, seed: 1_653_368_407, version: 1)
        let edited = legacy.with(.amount, 60, seed: GrainSeed.lightroomLike)
        #expect(edited.version == 1 && edited.seed == 1_653_368_407 && edited.amount == 60, "an edit never changes the operator or the seed")
        // ADR-144: the current version (4; 5 with ProcessBump2), the same values and the fixed seed.
        let current = try GrainValues(amount: 25, size: 20, roughness: 38, seed: GrainSeed.lightroomLike, version: GrainValues.algorithmVersion)
        #expect(legacy.needsProcessUpdate && legacy.atCurrentProcess == current && !legacy.atCurrentProcess.needsProcessUpdate)
        #expect(!GrainValues.identity.needsProcessUpdate && GrainValues.identity.atCurrentProcess == .identity)
        // The version-1 field is S15's (the default spec version), not v4's.
        let frame = EffectsFrame.whole(imageWidth: 300, imageHeight: 200)
        let v1Spec = GrainFieldSpec(seed: 1_653_368_407, size: 20, roughness: 38, frame: frame, version: legacy.version)
        let v1Field = GrainFieldGenerator.values(v1Spec, x: 0, y: 0, width: 40, height: 30)
        var definition: [Double] = []
        for y in 0..<30 { for x in 0..<40 { definition.append(GrainFieldGenerator.bounded(GrainFieldGenerator.unbounded(v1Spec, x: x, y: y))) } }
        #expect(Self.bits(v1Field) == Self.bits(definition))
        // ADR-144: [1, 4, 5] and 5 with ProcessBump2.
        #expect(GrainValues.renderableVersions == (ProcessBump2.isEnabled ? [1, 4, 5] : [1, 4])
            && GrainValues.algorithmVersion == (ProcessBump2.isEnabled ? 5 : 4) && GrainValues.legacyVersion == 1)
        do {
            _ = try GrainValues(amount: 10, seed: 1, version: 2)
            Issue.record("version 2 was accepted")
        } catch {
            #expect(error.code == .invalidInput)
        }
    }

    // MARK: L-PE — preview and export

    @Test("L-PE (CPU): a 100 % region holds exactly the export's v4 grain at the same pixels; the fit-surface approximation is reported (σ_fit / σ of the downsampled full-resolution field)")
    func previewAndExport() throws {
        let export = EffectsFrame.whole(imageWidth: Self.r7.width, imageHeight: Self.r7.height)
        let region = export.at(originX: 3001, originY: 1999)
        for values in [try Self.grain(50, 25, 50), try Self.grain(50, 0, 0), try Self.grain(100, 100, 100)] {
            let fromRegion = GrainFieldGenerator.values(try Self.spec(values, region), x: region.originX, y: region.originY, width: 40, height: 30)
            let fromExport = GrainFieldGenerator.values(try Self.spec(values, export), x: 3001, y: 1999, width: 40, height: 30)
            #expect(Self.bits(fromRegion) == Self.bits(fromExport), "\(values)")
            let operation = GrainOperatorV4(values)
            let rgb = Vector(0.5, 0.42, 0.3)
            #expect(operation.apply(rgb, field: fromRegion[17]) == operation.apply(rgb, field: fromExport[17]))
        }
        // Reported, not gated (E-FX card 1 L-PE): the reduced surface's field against the full-resolution field averaged
        // over the same pixels.
        var report: [[String: Any]] = []
        for factor in [2, 3] {
            for size in [0, 25, 100] {
                let side = 192
                let full = EffectsFrame.whole(imageWidth: side * factor, imageHeight: side * factor)
                let fit = EffectsFrame.whole(imageWidth: side, imageHeight: side, sourceWidth: side * factor, sourceHeight: side * factor)
                let values = try Self.grain(50, size, 50)
                let fine = GrainFieldGenerator.values(try Self.spec(values, full), x: 0, y: 0, width: side * factor, height: side * factor)
                var averaged = [Double](repeating: 0, count: side * side)
                for y in 0..<(side * factor) { for x in 0..<(side * factor) { averaged[(y / factor) * side + x / factor] += fine[y * side * factor + x] } }
                averaged = averaged.map { $0 / Double(factor * factor) }
                let coarse = GrainFieldGenerator.values(try Self.spec(values, fit), x: 0, y: 0, width: side, height: side)
                func deviation(_ v: [Double]) -> Double {
                    let mean = v.reduce(0, +) / Double(v.count)
                    return (v.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(v.count)).squareRoot()
                }
                let ratio = deviation(coarse) / deviation(averaged)
                #expect(ratio.isFinite && ratio > 0.3 && ratio < 3, "factor \(factor) size \(size): \(ratio)")
                report.append(["downsample": factor, "size": size, "sigmaFit": deviation(coarse), "sigmaDownsampledFull": deviation(averaged),
                               "ratio": ratio])
            }
        }
        writeS15Evidence("ADR103-L-PE-report.json", ["note": "reported, not gated: the settled fit view renders the full-resolution field (ADR-063)",
                                                     "cases": report])
    }

    // MARK: L-MONO-G

    @Test("L-MONO-G: dV′/dV = 1 (constant tone weight); the amplitude is non-decreasing in Amount; σ₀ is non-decreasing in Size")
    func monotone() throws {
        for size in stride(from: 0, through: 100, by: 1) {
            #expect(GrainV4Model.sigma(size: size, octave: 0) >= GrainV4Model.sigma(size: max(0, size - 1), octave: 0))
            for roughness in [0, 50, 100] {
                for amount in 1...100 {
                    #expect(GrainV4Model.amplitude(amount: amount, size: size, roughness: roughness)
                        >= GrainV4Model.amplitude(amount: amount - 1, size: size, roughness: roughness))
                }
            }
        }
        let operation = GrainOperatorV4(try Self.grain(100, 100, 100))
        for field in [-4.0, 0, 4.0] {
            var previous = -Double.infinity
            for step in 1...200 {
                let y = Double(step) / 100
                let v = operation.toneValue(operation.apply(Vector(repeating: y), field: field))
                #expect(v >= previous, "V′ never decreases in V")
                previous = v
            }
        }
    }

    // MARK: GPU

    static func testPixels(count: Int, seed: UInt64) -> [Float] {
        var rgba = S15EffectsOperatorTests.testPixels(count: count, seed: seed)
        // A few black pixels: the neutral-offset branch.
        for pixel in stride(from: 5, to: count, by: 97) { for channel in 0..<3 { rgba[pixel * 4 + channel] = 0 } }
        return rgba
    }

    @Test("L-PREC: trGrainApplyV4 with the generated field against the Float64 reference within 2e-4 in V, at a region origin and a turned fit surface",
          .enabled(if: photoImagingMetallib != nil))
    func grainPrecision() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 300, height = 200
        let input = Self.testPixels(count: width * height, seed: 0x0103_0001)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        let frames: [(String, EffectsFrame)] = [
            ("a 100% region", EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, outputWidth: 6960, outputHeight: 4640, originX: 1003, originY: 707)),
            ("a fit surface region, 3 turns, +7.5°", Self.angledFrame(turns: 3, scale: 0.368, originX: 131, originY: 517)),
        ]
        var report: [[String: Any]] = []
        for (name, frame) in frames {
            for values in [try Self.grain(100), try Self.grain(25, 0, 0), try Self.grain(50, 10, 50), try Self.grain(60, 100, 0), try Self.grain(100, 100, 100)] {
                let applied = try DevelopGraph.apply(DevelopValues(grain: values), to: image, kernels: kernels, frame: frame)
                let output = Pixels.renderFloat(applied, context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                                                colorSpace: WorkingSpaces.linearRec2020)
                // The field the GPU generates is bit-identical to its float32 twin (ADR103GrainV4GPUTests); the amplitude
                // (with the bound 4·tanh(F/4)) is compared with the Float64 reference here.
                let field = GrainFieldV4Float.values(try Self.spec(values, frame), x: frame.originX, y: frame.originY, width: width, height: height)
                let operation = GrainOperatorV4(values)
                var worst = 0.0, changed = 0
                for pixel in 0..<(width * height) {
                    let index = pixel * 4
                    let rgb = Vector(Double(input[index]), Double(input[index + 1]), Double(input[index + 2]))
                    let cpu = operation.apply(rgb, unboundedField: Double(field[pixel]))
                    let gpu = Vector(Double(output[index]), Double(output[index + 1]), Double(output[index + 2]))
                    let error = abs(operation.toneValue(gpu) - operation.toneValue(cpu))
                    worst = max(worst, error)
                    if abs(operation.toneValue(cpu) - operation.toneValue(rgb)) > 20 * 2e-4 { changed += 1 }
                    if pixel % 61 == 0 { #expect(output[index + 3] == 1, "alpha passes through") }
                }
                #expect(worst <= 2e-4, "\(name) \(values): \(worst) in V")
                #expect(changed > width * height / 40, "the test is sensitive: grain moved \(changed) pixels by more than 20× the bound")
                report.append(["frame": name, "values": values.description, "worstV": worst, "pixelsMovedBeyond20xBound": changed])
            }
        }
        writeS15Evidence("ADR103-L-PREC.json", ["pixels": width * height, "toleranceV": 2e-4, "cases": report])
    }

    @Test("L-TILE / L-PE (GPU): v4 grain rendered whole equals 512-row bands and column tiles bit for bit; a region image equals the same pixels of the whole; two renders are identical",
          .enabled(if: photoImagingMetallib != nil))
    func gpuBandsAndRegion() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 320, height = 1100
        let rgba = Self.testPixels(count: width * height, seed: 0x0103_0003)
        let image = Pixels.image(rgba, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        for grain in [try Self.grain(25), try Self.grain(60, 0, 20)] {
            let values = DevelopValues(exposure: .clamping(hundredths: 33), postCropVignette: try S15EffectsOperatorTests.vignette(-30, 50, 0, 60, 50), grain: grain)
            let frame = EffectsFrame.whole(imageWidth: width, imageHeight: height)
            let applied = try DevelopGraph.apply(values, to: image, kernels: kernels, frame: frame, storeGrainField: false)
            let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
            let whole = Pixels.renderFloat(applied, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
            func renderTiles(rows: Int, columns: Int) -> [Float] {
                var tiled = [Float](repeating: .nan, count: width * height * 4)
                var top = 0
                while top < height {
                    let tileHeight = min(rows, height - top)
                    var left = 0
                    while left < width {
                        let tileWidth = min(columns, width - left)
                        var tile = [Float](repeating: .nan, count: tileWidth * tileHeight * 4)
                        let bounds = CGRect(x: left, y: height - top - tileHeight, width: tileWidth, height: tileHeight)
                        tile.withUnsafeMutableBytes { raw in
                            context.render(applied, toBitmap: raw.baseAddress!, rowBytes: tileWidth * 16, bounds: bounds, format: .RGBAf,
                                           colorSpace: WorkingSpaces.linearRec2020)
                        }
                        for row in 0..<tileHeight {
                            for value in 0..<(tileWidth * 4) { tiled[((top + row) * width + left) * 4 + value] = tile[row * tileWidth * 4 + value] }
                        }
                        left += tileWidth
                    }
                    top += tileHeight
                }
                return tiled
            }
            let bands = renderTiles(rows: 512, columns: width)
            let tiles = renderTiles(rows: 300, columns: 97)
            #expect(bands.map(\.bitPattern) == whole.map(\.bitPattern), "\(grain): 512-row bands")
            #expect(tiles.map(\.bitPattern) == whole.map(\.bitPattern), "\(grain): 97×300 tiles")
            let again = Pixels.renderFloat(try DevelopGraph.apply(values, to: image, kernels: kernels, frame: frame), context: context, width: width,
                                           height: height, colorSpace: WorkingSpaces.linearRec2020)
            #expect(again.map(\.bitPattern) == whole.map(\.bitPattern), "\(grain): the same bytes again")
            // A region image with the region's frame (a 100% view, or an export tile cut as its own image).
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
            #expect(regionDiffering == 0, "\(grain): \(regionDiffering) values of the region differ from the whole frame's")
            // Version 1 with the same numbers renders differently (another operator), and amount 0 renders like no grain.
            let legacy = try GrainValues(amount: grain.amount, size: grain.size, roughness: grain.roughness, seed: grain.seed, version: 1)
            var legacyValues = values
            legacyValues.grain = legacy
            let legacyOutput = Pixels.renderFloat(try DevelopGraph.apply(legacyValues, to: image, kernels: kernels, frame: frame), context: context,
                                                  width: width, height: 64, colorSpace: WorkingSpaces.linearRec2020)
            #expect(legacyOutput.map(\.bitPattern) != Array(whole[0..<(width * 64 * 4)]).map(\.bitPattern))
            report.append(["values": grain.description, "differing": 0, "regionDiffering": regionDiffering])
        }
        var stored = DevelopValues(exposure: .clamping(hundredths: 33))
        let plain = Pixels.renderFloat(try DevelopGraph.apply(stored, to: image, kernels: kernels), context: S04ExposureAndKernelTests.floatContext,
                                       width: width, height: 64, colorSpace: WorkingSpaces.linearRec2020)
        stored.grain = try Self.grain(0, 60, 10)
        let inert = Pixels.renderFloat(try DevelopGraph.apply(stored, to: image, kernels: kernels), context: S04ExposureAndKernelTests.floatContext,
                                       width: width, height: 64, colorSpace: WorkingSpaces.linearRec2020)
        #expect(plain.map(\.bitPattern) == inert.map(\.bitPattern), "amount 0 has no node")
        writeS15Evidence("ADR103-L-TILE-gpu.json", ["width": width, "height": height, "bandRows": 512, "tile": [97, 300], "cases": report])
    }

    // MARK: L-COST (opt-in; timings are labelled by the caller's host-load record)

    @Test("L-COST (report): v4 field generation for an R7 frame and the GPU amplitude at 2560 px and 6960×4640",
          .enabled(if: photoImagingMetallib != nil && ProcessInfo.processInfo.environment["TR_ADR103_COST"] == "1"))
    func cost() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        func milliseconds(_ body: () throws -> Void) rethrows -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            try body()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        var report: [String: Any] = [:]
        // CPU field: the whole R7 frame, cold, as an export reads it (tiles not kept), for three sizes; v1 for comparison.
        var fieldRows: [[String: Any]] = []
        let frame = EffectsFrame.whole(imageWidth: Self.r7.width, imageHeight: Self.r7.height)
        for (size, roughness, version) in [(25, 50, 4), (0, 50, 4), (100, 100, 4), (25, 50, 1)] {
            let spec = GrainFieldSpec(seed: Self.seed, size: size, roughness: roughness, frame: frame, version: version)
            let cache = GrainFieldCache()
            var count = 0
            let time = milliseconds { count = cache.field(spec, x: 0, y: 0, width: Self.r7.width, height: Self.r7.height, store: false).count }
            #expect(count == Self.r7.width * Self.r7.height)
            fieldRows.append(["size": size, "roughness": roughness, "version": version, "milliseconds": time, "megapixels": Double(count) / 1e6])
        }
        report["fieldCPU"] = fieldRows
        // GPU amplitude: the field cached (fit) or generated (full), the kernel timed over repeated renders of a cached field.
        var gpuRows: [[String: Any]] = []
        for (width, height) in [(2560, 1707), (Self.r7.width, Self.r7.height)] {
            let pixels = [Float](repeating: 0.25, count: width * height * 4)
            let image = Pixels.image(pixels, width: width, colorSpace: WorkingSpaces.linearRec2020)
            let values = DevelopValues(grain: try Self.grain(50))
            let plainValues = DevelopValues(exposure: .clamping(hundredths: 10))
            let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
            var output = [Float](repeating: 0, count: width * height * 4)
            func render(_ v: DevelopValues) throws -> Double {
                let applied = try DevelopGraph.apply(v, to: image, kernels: kernels, frame: EffectsFrame.whole(imageWidth: width, imageHeight: height))
                return milliseconds {
                    output.withUnsafeMutableBytes { raw in
                        context.render(applied, toBitmap: raw.baseAddress!, rowBytes: width * 16, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                                       format: .RGBAf, colorSpace: WorkingSpaces.linearRec2020)
                    }
                }
            }
            let first = try render(values)
            var grainTimes: [Double] = [], plainTimes: [Double] = []
            for _ in 0..<5 {
                grainTimes.append(try render(values))
                plainTimes.append(try render(plainValues))
            }
            gpuRows.append(["width": width, "height": height, "firstRenderMilliseconds": first, "grainRenderMilliseconds": grainTimes.sorted(),
                            "exposureOnlyRenderMilliseconds": plainTimes.sorted(),
                            "note": "render to a CPU bitmap; the difference to the exposure-only render bounds the grain stage (kernel + field read)"])
        }
        report["gpu"] = gpuRows
        report["cacheLimitBytes"] = GrainFieldCache.defaultLimitBytes
        writeS15Evidence("ADR103-L-COST.json", report)
        print("ADR103-L-COST " + String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
    }
}
