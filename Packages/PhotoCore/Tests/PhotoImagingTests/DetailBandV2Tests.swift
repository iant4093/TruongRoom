import CoreGraphics
import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// The E-DB card-2 prototype vectors (`Tests/Fixtures/detailband-v2/llf3-vectors.json`, written by
/// `make_llf3_vectors.py` from the lab's Float64 numpy oracle `proto/llf3.py`).
struct LLF3Vectors {
    struct Case {
        let input: String
        let kind: String
        let longEdge: Int
        let texture: Int
        let clarity: Int
        let deltaL: [Double]
    }

    let rowWidth: Int
    let windowWidth: Int
    let windowHeight: Int
    let inputs: [String: (row: [Double], window: [Double])]
    let weights: [Int: (texture: [Double], clarity: [Double])]
    let cases: [Case]

    static func load() throws -> LLF3Vectors {
        let url = repositoryRoot.appending(path: "Tests/Fixtures/detailband-v2/llf3-vectors.json")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let scale = try #require(object["scale"] as? NSNumber).doubleValue
        func doubles(_ value: Any?) -> [Double] { (value as? [NSNumber])?.map(\.doubleValue) ?? [] }
        var inputs: [String: (row: [Double], window: [Double])] = [:]
        for (name, value) in try #require(object["inputs"] as? [String: [String: Any]]) {
            inputs[name] = (doubles(value["row"]).map { $0 / scale }, doubles(value["window"]).map { $0 / scale })
        }
        var weights: [Int: (texture: [Double], clarity: [Double])] = [:]
        for (edge, value) in try #require(object["levelWeights"] as? [String: [String: Any]]) {
            weights[try #require(Int(edge))] = (doubles(value["texture"]), doubles(value["clarity"]))
        }
        let cases = try #require(object["cases"] as? [[String: Any]]).map { entry in
            Case(input: entry["input"] as? String ?? "", kind: entry["kind"] as? String ?? "", longEdge: (entry["longEdge"] as? NSNumber)?.intValue ?? 0,
                 texture: (entry["texture"] as? NSNumber)?.intValue ?? 0, clarity: (entry["clarity"] as? NSNumber)?.intValue ?? 0,
                 deltaL: doubles(entry["deltaL"]))
        }
        return LLF3Vectors(rowWidth: try #require(object["rowWidth"] as? NSNumber).intValue,
                           windowWidth: try #require(object["windowWidth"] as? NSNumber).intValue,
                           windowHeight: try #require(object["windowHeight"] as? NSNumber).intValue,
                           inputs: inputs, weights: weights, cases: cases)
    }
}

/// OP-DETAIL-BAND-2 (`detailBand` v2, ADR-095): the Float64 CPU reference against the card-2
/// prototype (≤ 1e-9 EV), its kernels against a literal pyramid, the level weights, R_dep, the
/// operator's properties (flat identity, no edge inversion, the effect's sign, shift equivariance of
/// Texture), and T-TILE on the CPU (64-aligned bands and tiles with an R_dep halo equal the whole
/// frame bit for bit).
@Suite("detailBand v2 (CPU): the prototype vectors, kernels, R_dep, properties, T-TILE")
struct DetailBandV2Tests {
    static func values(texture: Int = 0, clarity: Int = 0) throws -> DetailBandValues {
        try DetailBandValues(texture: texture, clarity: clarity, version: 2)
    }

    static func deltaL(_ plane: [Double], width: Int, height: Int, longEdge: Int, texture: Int, clarity: Int,
                       evaluation: DetailBandPyramidOperator.Evaluation = .exact) throws -> [Double] {
        DetailBandPyramidOperator(try values(texture: texture, clarity: clarity), renderLongEdge: longEdge, evaluation: evaluation)
            .deltaL(logLuminance: plane, width: width, height: height, placement: .init(frameWidth: width, frameHeight: height), rows: 0..<height)
    }

    /// A seeded plane of L in EV: a gentle wave, edges of 0.2–1.5 EV and fine noise.
    static func structuredPlane(width: Int, height: Int, seed: UInt64) -> [Double] {
        let noise = S13Image.lcg(seed: seed, width: width, height: height)
        return (0..<(width * height)).map { index in
            let x = index % width, y = index / width
            let edge = [0.0, 0.2, -1.5, 0.6][(x / 13 + y / 9) % 4]
            return -1 + 0.4 * sin(Double(x) / 23) * cos(Double(y) / 17) + edge + 0.15 * (noise[index] - 0.5)
        }
    }

    // MARK: FIX

    @Test("FIX: the CPU reference equals the E-DB card-2 prototype (llf3.py) to 1e-9 EV: rows and 2D windows, 6960 and 2560, three settings, wide and small inputs")
    func prototypeVectors() throws {
        let vectors = try LLF3Vectors.load()
        #expect(vectors.cases.count == 24)
        var worst = 0.0
        var report: [String: Double] = [:]
        for entry in vectors.cases {
            let input = try #require(vectors.inputs[entry.input])
            let (plane, width, height) = entry.kind == "row"
                ? (input.row, vectors.rowWidth, 1) : (input.window, vectors.windowWidth, vectors.windowHeight)
            let delta = try Self.deltaL(plane, width: width, height: height, longEdge: entry.longEdge, texture: entry.texture, clarity: entry.clarity)
            #expect(delta.count == entry.deltaL.count)
            let difference = zip(delta, entry.deltaL).map { abs($0 - $1) }.max() ?? .infinity
            worst = max(worst, difference)
            report["\(entry.input)-\(entry.kind)-\(entry.longEdge)-t\(entry.texture)-c\(entry.clarity)"] = difference
            #expect(difference <= 1e-9, "\(entry.input) \(entry.kind) \(entry.longEdge) t\(entry.texture) c\(entry.clarity): \(difference) EV")
        }
        writeS14Evidence("v2-FIX-llf3.json", ["worst": worst, "cases": report])
    }

    @Test("FIX: RGB windows placed in a frame equal the verifier oracle (s14_detailband.py, version 2) to 1e-9 relative: rule G and A′ included")
    func verifierOracle() throws {
        let width = 20, height = 16
        var rgb = S14DetailBandOperatorTests.structured(width: width, height: height, seed: 0x0A2C)
        // One out-of-band pixel (chroma far above 16·Y_c) and one below the floor exercise A′ and rule G.
        rgb[3 * 37] = 0.002; rgb[3 * 37 + 1] = 0; rgb[3 * 37 + 2] = 0.3
        rgb[3 * 90] = 1e-7; rgb[3 * 90 + 1] = 2e-7; rgb[3 * 90 + 2] = 0
        var report: [String: Double] = [:]
        for (texture, clarity, frame) in [(60, -40, DetailBandOperator.Placement(frameWidth: 2560, frameHeight: 1707, originX: 701, originY: 433)),
                                          (-100, 0, DetailBandOperator.Placement(frameWidth: 6960, frameHeight: 4640, originX: 3001, originY: 17)),
                                          (100, 100, DetailBandOperator.Placement(frameWidth: 2560, frameHeight: 1707))] {
            let cpu = DetailBandPyramidOperator(try Self.values(texture: texture, clarity: clarity), renderLongEdge: max(frame.frameWidth, frame.frameHeight))
                .apply(rgb: rgb, width: width, height: height, placement: frame)
            let oracle = try S14Oracle.call(["case"], spec: [
                "version": 2, "width": width, "height": height, "rgb": rgb, "texture": texture, "clarity": clarity,
                "frame": ["width": frame.frameWidth, "height": frame.frameHeight, "originX": frame.originX, "originY": frame.originY],
            ])
            let expected = S14Oracle.doubles(oracle["rgb"])
            #expect(expected.count == cpu.rgb.count)
            let worst = zip(cpu.rgb, expected).map { abs($0 - $1) / max(abs($1), 1e-6) }.max() ?? .infinity
            #expect(worst <= 1e-9, "t\(texture) c\(clarity) frame \(frame.frameWidth): \(worst)")
            #expect((S14Oracle.doubles(oracle["delta"]).map(abs).max() ?? 0) > 1e-4, "the case exercises the operator")
            report["t\(texture)-c\(clarity)-\(frame.frameWidth)"] = worst
        }
        writeS14Evidence("v2-FIX-oracle.json", report)
    }

    @Test("Level weights equal the prototype's (texture levels 0–2 and clarity 3–5 at 6960; 2560: texture 1, 0.585, clarity 0.415, 1, 1, 0.585)")
    func levelWeights() throws {
        let vectors = try LLF3Vectors.load()
        for (edge, expected) in vectors.weights {
            let weights = DetailBandPyramidConstants.current.levelWeights(renderLongEdge: edge)
            for level in expected.texture.indices {
                #expect(abs(weights[level].texture - expected.texture[level]) <= 1e-15, "\(edge) ℓ\(level) texture")
                #expect(abs(weights[level].clarity - expected.clarity[level]) <= 1e-15, "\(edge) ℓ\(level) clarity")
            }
        }
        let reference = DetailBandPyramidConstants.current.levelWeights(renderLongEdge: 6960)
        #expect(reference[0...2].allSatisfy { $0.texture == 1 && $0.clarity == 0 } && reference[3...5].allSatisfy { $0.texture == 0 && $0.clarity == 1 })
        #expect(reference[6...].allSatisfy { $0.texture == 0 && $0.clarity == 0 })
    }

    @Test("Constants: ADR-095.2's selected arms, version 2, not frozen; the remaps' slope bound (≥ 0.36, ≥ 0.2 for negative settings)")
    func constants() throws {
        let constants = DetailBandPyramidConstants.current
        #expect(constants == .selected && constants.version == 2 && !DetailBandPyramidConstants.isFrozen && !DetailBandConstants.isFrozen)
        #expect(constants.textureGain == 0.8 && constants.textureSigma == 0.25 && constants.textureGate == 0.04)
        #expect(constants.clarityGain == 0.4 && constants.claritySigma == 0.4 && constants.clarityGate == 0)
        #expect(constants.texturePixels == 4 && constants.clarityPixels == 32 && constants.referenceLongEdge == 6960 && constants.midtoneWidth == 3)
        // Every per-level remap r(i) = i + k·w·c(i − g) has slope ≥ 1 − 0.8·0.8 (positive) and ≥ 1 − 0.8 (negative).
        for (texture, clarity, bound) in [(100, 100, 0.36), (-100, -100, 0.2)] {
            let operation = DetailBandPyramidOperator(try Self.values(texture: texture, clarity: clarity), renderLongEdge: 6960)
            var minimum = Double.infinity
            for step in -2000...2000 {
                let d = Double(step) * 0.00025, h = 1e-7
                for field in DetailBandField.allCases {
                    let gain = field == .texture ? operation.textureGain : operation.clarityGain
                    let slope = 1 + gain * (operation.remap(field, d + h) - operation.remap(field, d - h)) / (2 * h)
                    minimum = min(minimum, slope)
                }
            }
            #expect(minimum >= bound - 1e-6, "t\(texture) c\(clarity): \(minimum)")
        }
    }

    // MARK: Kernels and R_dep

    @Test("Kernels: K_ℓ and E_ℓ^φ equal a literal REDUCE/EXPAND pyramid (levels 0–5); sums 1; radii 2^(ℓ+1) − 2 and 6·2^ℓ − 2")
    func kernels() {
        let taps = DetailBandPyramid.taps
        let n = 64 * 32
        var random = S13Image.lcg(seed: 0xD2, width: n, height: 1).map { $0 - 0.5 }
        random[n / 2] += 3
        var pyramid = [random]
        for _ in 0..<7 {
            let previous = pyramid.last!
            pyramid.append((0..<(previous.count / 2)).map { p in
                (-2...2).reduce(0.0) { total, m in
                    let index = 2 * p + m
                    return index >= 0 && index < previous.count ? total + taps[m + 2] * previous[index] : total
                }
            })
        }
        var worst = 0.0
        for level in 0...5 {
            let kernel = DetailBandPyramid.kernels[level]
            #expect(kernel.radius == 6 * (1 << level) - 2 && kernel.gaussianRadius == 2 * (1 << level) - 2)
            #expect(kernel.gaussian.reduce(0, +) == 1 && kernel.expand[0].reduce(0, +) == 1 && kernel.expand[1].reduce(0, +) == 1)
            #expect(kernel.phaseRadius[0] == kernel.radius && kernel.phaseRadius[1] < kernel.radius)
            let step = 1 << level
            let fine = pyramid[level], coarse = pyramid[level + 1]
            for p in (fine.count / 4)..<(3 * fine.count / 4) {
                var g = 0.0, e = 0.0
                for u in -kernel.radius...kernel.radius {
                    g += kernel.k(u) * random[step * p + u]
                    e += kernel.e(p & 1, u) * random[step * p + u]
                }
                var expanded = 0.0
                for m in -2...2 where (p - m) & 1 == 0 { expanded += 2 * taps[m + 2] * coarse[(p - m) / 2] }
                worst = max(worst, abs(g - fine[p]), abs(e - expanded))
            }
        }
        #expect(worst <= 1e-13, "\(worst)")
    }

    @Test("R_dep: 256 px to a 6960 px long edge, 512 px above it (to 13,920), 1024 beyond; 128 at 2560; reach 8·2^ℓmax − 4; 64-aligned")
    func dependencyRadius() throws {
        #expect(DetailBandPyramid.dependencyRadius(renderLongEdge: 6960) == 256)
        #expect(DetailBandPyramid.dependencyRadius(renderLongEdge: 6961) == 512)
        #expect(DetailBandPyramid.dependencyRadius(renderLongEdge: 11648) == 512)
        #expect(DetailBandPyramid.dependencyRadius(renderLongEdge: 13920) == 512)
        #expect(DetailBandPyramid.dependencyRadius(renderLongEdge: 13921) == 1024)
        #expect(DetailBandPyramid.dependencyRadius(renderLongEdge: 2560) == 128)
        #expect(DetailBandPyramid.topLevel(renderLongEdge: 6960) == 5 && DetailBandPyramid.topLevel(renderLongEdge: 2560) == 4)
        #expect(DetailBandPyramid.reach(topLevel: 5) == 252 && DetailBandPyramid.reach(topLevel: 6) == 508)
        for edge in [640, 1024, 2560, 4592, 6960, 9600, 13920, 20000] {
            let radius = DetailBandPyramid.dependencyRadius(renderLongEdge: edge)
            #expect(radius % DetailBandPyramid.alignment == 0)
            let both = DetailBandPyramidOperator(try Self.values(texture: 100, clarity: 100), renderLongEdge: edge)
            #expect(both.reach <= radius && both.reach > radius - DetailBandPyramid.alignment, "\(edge)")
            #expect(DetailBandPyramidOperator(try Self.values(texture: 100), renderLongEdge: edge).reach <= both.reach)
        }
        #expect(DetailBandPyramidOperator(.identity, renderLongEdge: 6960).levels.isEmpty)
    }

    // MARK: Properties

    @Test("Properties: a flat field is unchanged (≤ 1e-14); a step's edge is never inverted; Texture ±100 raises/lowers a 0.1 EV period-12 sine; Texture is shift-equivariant")
    func properties() throws {
        let width = 700
        for (texture, clarity) in [(100, 100), (-100, -100), (60, -40)] {
            for edge in [6960, 2560] {
                let flat = try Self.deltaL([Double](repeating: 0.37, count: width), width: width, height: 1, longEdge: edge, texture: texture, clarity: clarity)
                #expect((flat.map(abs).max() ?? 1) <= 1e-14, "flat t\(texture) c\(clarity) \(edge)")
                for height in [0.25, 1.0, 4.5] {
                    let step = (0..<width).map { $0 < 350 ? -height / 2 : height / 2 }
                    let delta = try Self.deltaL(step, width: width, height: 1, longEdge: edge, texture: texture, clarity: clarity)
                    let out = zip(step, delta).map { $0 + $1 }
                    // No inversion: the edge keeps its sign and at least the slope bound's share of its height.
                    #expect(out[350] - out[349] >= 0.2 * height, "step \(height) t\(texture) c\(clarity) \(edge): \(out[350] - out[349])")
                }
            }
        }
        let sine = (0..<width).map { 0.1 * sin(2 * Double.pi * (Double($0) + 0.5) / 12) }
        func amplitude(_ texture: Int) throws -> Double {
            let delta = try Self.deltaL(sine, width: width, height: 1, longEdge: 6960, texture: texture, clarity: 0)
            let out = zip(sine, delta).map { $0 + $1 }[200..<500]
            return ((out.max() ?? 0) - (out.min() ?? 0)) / 2
        }
        let plus = try amplitude(100), minus = try amplitude(-100), base = 0.1
        #expect(plus > base * 1.25 && minus < base * 0.75, "B3 shape on the reference: +100 → \(plus), −100 → \(minus)")
        // Texture alone has no midtone weight: L + c gives the same ΔL.
        let plane = Self.structuredPlane(width: 61, height: 47, seed: 0x5EE)
        let a = try Self.deltaL(plane, width: 61, height: 47, longEdge: 2560, texture: 70, clarity: 0)
        let b = try Self.deltaL(plane.map { $0 + 1.375 }, width: 61, height: 47, longEdge: 2560, texture: 70, clarity: 0)
        #expect((zip(a, b).map { abs($0 - $1) }.max() ?? 1) <= 1e-12)
        // The output stage is v1's (rule G, A′): grays stay gray, black stays black.
        let gray = plane.flatMap { level -> [Double] in let y = 0.18 * exp2(level); return [y, y, y] }
        let output = DetailBandPyramidOperator(try Self.values(texture: 80, clarity: 60), renderLongEdge: 2560).apply(rgb: gray, width: 61, height: 47)
        let rgbOut = output.rgb
        let neutral = (0..<(61 * 47)).allSatisfy { (pixel: Int) -> Bool in
            let r = rgbOut[pixel * 3], g = rgbOut[pixel * 3 + 1], b = rgbOut[pixel * 3 + 2]
            return r == g && g == b
        }
        #expect(neutral, "grays stay gray")
        let black = DetailBandPyramidOperator(try Self.values(texture: 100, clarity: 100), renderLongEdge: 2560)
            .apply(rgb: [Double](repeating: 0, count: 20 * 10 * 3), width: 20, height: 10)
        #expect(black.rgb.allSatisfy { $0 == 0 })
    }

    // MARK: T-TILE (CPU)

    @Test("T-TILE (CPU): 512-row bands at 64-aligned origins reading R_dep (256) rows beyond their own equal the whole frame bit for bit; so do 2D tiles at 2560 (R_dep 128)")
    func cpuBands() throws {
        let width = 40, height = 1100
        let plane = Self.structuredPlane(width: width, height: height, seed: 0x7112)
        var differing = 0
        var control = 0.0
        for (texture, clarity) in [(100, 0), (-60, 45), (0, -100), (100, 100)] {
            let operation = DetailBandPyramidOperator(try Self.values(texture: texture, clarity: clarity), renderLongEdge: 6960)
            let radius = DetailBandPyramid.dependencyRadius(renderLongEdge: 6960)
            #expect(radius == 256)
            let whole = operation.deltaL(logLuminance: plane, width: width, height: height, placement: .init(frameWidth: width, frameHeight: height),
                                         rows: 0..<height)
            func band(_ rows: Range<Int>, halo: Int) -> [Double] {
                let first = max(0, rows.lowerBound - halo), end = min(height, rows.upperBound + halo)
                let window = Array(plane[(first * width)..<(end * width)])
                return operation.deltaL(logLuminance: window, width: width, height: end - first,
                                        placement: .init(frameWidth: width, frameHeight: height, originX: 0, originY: first),
                                        rows: (rows.lowerBound - first)..<(rows.upperBound - first))
            }
            for top in stride(from: 0, to: height, by: 512) {
                #expect(top % DetailBandPyramid.alignment == 0)
                let rows = top..<min(height, top + 512)
                let banded = band(rows, halo: radius)
                differing += zip(banded, whole[(rows.lowerBound * width)..<(rows.upperBound * width)]).filter { $0.bitPattern != $1.bitPattern }.count
            }
            // Control: a 64-row halo is too short for levels 3–5, so the band differs (the test can fail).
            let short = band(512..<1024, halo: 64)
            if clarity != 0 { control = max(control, zip(short, whole[(512 * width)..<(1024 * width)]).map { abs($0 - $1) }.max() ?? 0) }
        }
        #expect(differing == 0, "\(differing) values differ between the whole frame and its bands")
        #expect(control > 1e-6, "a 64-row halo should not be enough at 6960 (control \(control))")
        // 2D tiles at 2560 (R_dep 128): a 64-aligned tile with its halo, clipped to the frame.
        let tileWidth = 300, tileHeight = 260
        let tilePlane = Self.structuredPlane(width: tileWidth, height: tileHeight, seed: 0x7113)
        let operation = DetailBandPyramidOperator(try Self.values(texture: 70, clarity: -80), renderLongEdge: 2560)
        let radius = DetailBandPyramid.dependencyRadius(renderLongEdge: 2560)
        let whole = operation.deltaL(logLuminance: tilePlane, width: tileWidth, height: tileHeight,
                                     placement: .init(frameWidth: tileWidth, frameHeight: tileHeight), rows: 0..<tileHeight)
        var tileDiffering = 0
        for (x0, y0) in [(0, 0), (128, 64), (192, 192), (256, 128)] {
            let x1 = min(tileWidth, x0 + 64), y1 = min(tileHeight, y0 + 64)
            let wx0 = max(0, x0 - radius), wx1 = min(tileWidth, x1 + radius), wy0 = max(0, y0 - radius), wy1 = min(tileHeight, y1 + radius)
            var window: [Double] = []
            for y in wy0..<wy1 { window.append(contentsOf: tilePlane[(y * tileWidth + wx0)..<(y * tileWidth + wx1)]) }
            let tile = operation.deltaL(logLuminance: window, width: wx1 - wx0, height: wy1 - wy0,
                                        placement: .init(frameWidth: tileWidth, frameHeight: tileHeight, originX: wx0, originY: wy0),
                                        rows: (y0 - wy0)..<(y1 - wy0))
            for y in y0..<y1 {
                for x in x0..<x1 where tile[(y - y0) * (wx1 - wx0) + (x - wx0)].bitPattern != whole[y * tileWidth + x].bitPattern {
                    tileDiffering += 1
                }
            }
        }
        #expect(tileDiffering == 0, "\(tileDiffering) tile values differ")
        writeS14Evidence("v2-T-TILE-cpu.json", ["bandRows": 512, "halo": 256, "differingValues": differing, "control64": control,
                                                "tiles2560Differing": tileDiffering])
    }
}
