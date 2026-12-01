import Foundation
import PhotoParsers
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

func writeADR144P3Evidence(_ name: String, _ object: Any) {
    guard let folder = ProcessInfo.processInfo.environment["TR_ADR144_P3_EVIDENCE"], !folder.isEmpty,
          JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    let url = URL(fileURLWithPath: folder, isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try? data.write(to: url.appending(path: name))
}

/// The T10 goldens of `Tests/Fixtures/adr144/` (`t10-golden.json` = the lab's PORT-10WB-golden.json; `t10-golden-extra.json`
/// from `fit10wb.T10`/`knot_m`/`analysis_p99` on synthetic inputs), decoded once.
struct T10Golden {
    struct Case {
        let control: BasicToneT10.Control
        let amount: Int
        let anchor: Double
        /// Per pixel, the reference output (Float32).
        let output: [SIMD3<Float>]
    }

    struct AnalysisImage {
        let name: String
        let width: Int
        let height: Int
        let image: [SIMD3<Float>]
        let y: [Float]
        let blockMeans: [Float]
        let logBlocks: [Float]
        let anchor: Double
        /// "Whites2012|50" → the T10 output with the internal anchor.
        let internalAnchor: [(control: BasicToneT10.Control, amount: Int, output: [SIMD3<Float>])]
    }

    let matrix: [[Double]]
    let pixels: [SIMD3<Float>]
    let cases: [Case]
    let extraMatrix: [[Double]]
    let extraPixels: [SIMD3<Float>]
    let extraY: [Float]
    let extraCases: [Case]
    let identityCases: [(control: BasicToneT10.Control, identity: Bool)]
    let knotOffsets: [String: [Double]]
    let analysisImages: [AnalysisImage]

    static let folder = repositoryRoot.appending(path: "Tests/Fixtures/adr144")

    static func control(_ name: String) -> BasicToneT10.Control {
        name == "Whites2012" ? .whites : .blacks
    }

    /// `{dtype, shape, base64, sha256}` → raw bytes (sha256 checked).
    static func bytes(_ object: Any?) throws -> Data {
        let array = try #require(object as? [String: Any])
        let encoded = try #require(array["base64"] as? String)
        let data = try #require(Data(base64Encoded: encoded))
        let digest = data.withUnsafeBytes { ParserSHA256.digest($0) }.map { String(format: "%02x", $0) }.joined()
        #expect(digest == array["sha256"] as? String, "fixture array sha256")
        return data
    }

    static func floats(_ object: Any?) throws -> [Float] {
        let data = try bytes(object)
        return data.withUnsafeBytes { raw in (0..<(data.count / 4)).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) } }
    }

    static func doubles(_ object: Any?) throws -> [Double] {
        let data = try bytes(object)
        return data.withUnsafeBytes { raw in (0..<(data.count / 8)).map { Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self))) } }
    }

    static func triples(_ values: [Float]) -> [SIMD3<Float>] {
        (0..<(values.count / 3)).map { SIMD3(values[$0 * 3], values[$0 * 3 + 1], values[$0 * 3 + 2]) }
    }

    nonisolated(unsafe) private static var cached: T10Golden?
    private static let lock = NSLock()

    static func load() throws -> T10Golden {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let main = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "t10-golden.json"))) as? [String: Any])
        let mainData = try Data(contentsOf: folder.appending(path: "t10-golden.json"))
        let mainDigest = mainData.withUnsafeBytes { ParserSHA256.digest($0) }.map { String(format: "%02x", $0) }.joined()
        #expect(mainDigest == "95f64c90cd1acbca8f76068cae417a578788cc5297acaea09eff4057d3bb04cb", "t10-golden.json is the lab's PORT-10WB-golden.json")
        let matrix = try #require(main["matrix_prophoto_to_xyz_d50"] as? [[Double]])
        let pixels = try #require(main["pixels_linear_prophoto"] as? [[Double]]).map { SIMD3(Float($0[0]), Float($0[1]), Float($0[2])) }
        var cases: [Case] = []
        for item in try #require(main["cases"] as? [[String: Any]]) {
            let output = try #require(item["output"] as? [[Double]]).map { SIMD3(Float($0[0]), Float($0[1]), Float($0[2])) }
            cases.append(Case(control: control(try #require(item["control"] as? String)), amount: try #require(item["amount"] as? Int),
                              anchor: try #require(item["anchor"] as? Double), output: output))
        }
        let extra = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "t10-golden-extra.json"))) as? [String: Any])
        let extraPixels = triples(try floats(extra["pixels"]))
        let extraY = try floats(extra["yReference"])
        var extraCases: [Case] = []
        var identityCases: [(control: BasicToneT10.Control, identity: Bool)] = []
        for item in try #require(extra["cases"] as? [[String: Any]]) {
            let control = control(try #require(item["control"] as? String))
            let amount = try #require(item["amount"] as? Int)
            if amount == 0 {
                identityCases.append((control, item["identity"] as? Bool ?? false))
                continue
            }
            extraCases.append(Case(control: control, amount: amount, anchor: item["anchor"] as? Double ?? 0,
                                   output: triples(try floats(item["output"]))))
        }
        var knotOffsets: [String: [Double]] = [:]
        for (key, value) in try #require(extra["knotOffsets"] as? [String: Any]) { knotOffsets[key] = try doubles(value) }
        var images: [AnalysisImage] = []
        for item in try #require(extra["analysisImages"] as? [[String: Any]]) {
            var internalCases: [(control: BasicToneT10.Control, amount: Int, output: [SIMD3<Float>])] = []
            for (key, value) in try #require(item["t10InternalAnchor"] as? [String: Any]).sorted(by: { $0.key < $1.key }) {
                let parts = key.split(separator: "|")
                internalCases.append((control(String(parts[0])), try #require(Int(parts[1])), triples(try floats(value))))
            }
            images.append(AnalysisImage(
                name: try #require(item["name"] as? String), width: try #require(item["width"] as? Int), height: try #require(item["height"] as? Int),
                image: triples(try floats(item["image"])), y: try floats(item["Y"]), blockMeans: try floats(item["blockMeans"]),
                logBlocks: try floats(item["logBlocks"]), anchor: try #require(item["anchor"] as? Double), internalAnchor: internalCases))
        }
        let golden = T10Golden(matrix: matrix, pixels: pixels, cases: cases,
                               extraMatrix: try #require(extra["matrixProPhotoToXYZD50"] as? [[Double]]), extraPixels: extraPixels,
                               extraY: extraY, extraCases: extraCases, identityCases: identityCases, knotOffsets: knotOffsets,
                               analysisImages: images)
        cached = golden
        return golden
    }

    /// Every golden case with its pixels: the 20 lab cases, the 81 extra cases and the 15 internal-anchor cases.
    func allCases() -> [(name: String, pixels: [SIMD3<Float>], control: BasicToneT10.Control, amount: Int, anchor: Double, output: [SIMD3<Float>])] {
        var result: [(name: String, pixels: [SIMD3<Float>], control: BasicToneT10.Control, amount: Int, anchor: Double, output: [SIMD3<Float>])] = []
        for item in cases { result.append(("lab \(item.control) \(item.amount)", pixels, item.control, item.amount, item.anchor, item.output)) }
        for item in extraCases {
            result.append(("extra \(item.control) \(item.amount) a=\(item.anchor)", extraPixels, item.control, item.amount, item.anchor, item.output))
        }
        for image in analysisImages {
            for item in image.internalAnchor {
                result.append(("\(image.name) \(item.control) \(item.amount)", image.image, item.control, item.amount, image.anchor, item.output))
            }
        }
        return result
    }
}

/// ADR-144 packet P3, A-U1 (PLAN §8.1) for `basicTone` v2's T10: the Float64 CPU reference (replicating the lab's
/// Float32 Y dot product and final Float32 rounding) against `t10-golden.json` and `t10-golden-extra.json` within
/// 1e-9 relative (exact where the reference passes through), `knot_m` and `analysis_p99` exact; the product's Whites
/// anchor (D-W1) on its own definition; A-U6's CPU part (neutral ramp monotone, F-ID at s = ±1, finite on extremes).
@Suite("ADR-144 P3: basicTone v2 T10 CPU reference (A-U1, A-U6 CPU, Whites anchor)")
struct ADR144BasicToneT10Tests {
    static let relativeBound = 1e-9

    @Test("Tables: CEN equals the generated bin centres; M_P and M2020_XYZ50 are the golden's; P is inv(M_P)·M2020_XYZ50")
    func tables() throws {
        let golden = try T10Golden.load()
        #expect(BasicToneT10.centres == ProcessBump2Tables.WhitesBlacks.binCentres)
        #expect(BasicToneT10.centres.count == 220 && BasicToneT10.centres[0] == -17.95)
        #expect(BasicToneT10.proPhotoToXYZ50 == golden.matrix && golden.extraMatrix == golden.matrix)
        let back = BasicToneT10.multiply(BasicToneT10.proPhotoToXYZ50, BasicToneT10.rec2020ToProPhoto)
        for i in 0..<3 { for j in 0..<3 { #expect(abs(back[i][j] - BasicToneT10.rec2020ToXYZ50[i][j]) < 1e-15) } }
        let identity = BasicToneT10.multiply(BasicToneT10.rec2020ToProPhoto, BasicToneT10.proPhotoToRec2020)
        for i in 0..<3 { for j in 0..<3 { #expect(abs(identity[i][j] - (i == j ? 1 : 0)) < 1e-14) } }
        // The research note's derived P (7 decimals).
        let p = BasicToneT10.rec2020ToProPhoto
        #expect(abs(p[0][0] - 0.8351776) < 1e-7 && abs(p[1][1] - 0.9289206) < 1e-7 && abs(p[2][0] + 0.0023397) < 1e-7)
    }

    @Test("A-U1: knot_m − CEN equals the reference's offsets bit for bit (24 slider values) and every knot's table")
    func knotOffsets() throws {
        let golden = try T10Golden.load()
        #expect(golden.knotOffsets.count == 24)
        for (key, expected) in golden.knotOffsets {
            let parts = key.split(separator: "|")
            let offsets = BasicToneT10.offsets(T10Golden.control(String(parts[0])), Int(parts[1])!)
            #expect(offsets.count == 220)
            #expect(zip(offsets, expected).allSatisfy { $0.bitPattern == $1.bitPattern }, "\(key)")
        }
        #expect(BasicToneT10.knotM(.whites, 0) == BasicToneT10.centres)
        for (index, knot) in ProcessBump2Tables.WhitesBlacks.whitesKnots.enumerated() {
            #expect(BasicToneT10.knotM(.whites, Int(knot)) == ProcessBump2Tables.WhitesBlacks.whitesM[index])
        }
        for (index, knot) in ProcessBump2Tables.WhitesBlacks.blacksKnots.enumerated() {
            #expect(BasicToneT10.knotM(.blacks, Int(knot)) == ProcessBump2Tables.WhitesBlacks.blacksM[index])
        }
    }

    @Test("A-U1: Y is the Float32 left-to-right dot product without FMA (242 pixels and 5 analysis images, exact)")
    func yRounding() throws {
        let golden = try T10Golden.load()
        #expect(golden.extraPixels.count == 242)
        for (pixel, y) in zip(golden.extraPixels, golden.extraY) { #expect(BasicToneT10.yFloat32(pixel).bitPattern == y.bitPattern, "\(pixel)") }
        for image in golden.analysisImages {
            let y = image.image.map(BasicToneT10.yFloat32)
            #expect(zip(y, image.y).allSatisfy { $0.bitPattern == $1.bitPattern }, "\(image.name)")
        }
    }

    /// Worst relative error of a case and the pass-through check: P-RGB channels ≤ 0 and the P-hue min channel ≤ 0
    /// must equal the input exactly.
    static func compare(_ pixels: [SIMD3<Float>], control: BasicToneT10.Control, amount: Int, anchor: Double,
                        expected: [SIMD3<Float>]) -> (worst: Double, exact: Int, values: Int, passThroughFailures: Int) {
        let offsets = BasicToneT10.offsets(control, amount)
        let model = BasicToneT10.model(control, sign: amount)
        var worst = 0.0, exact = 0, failures = 0
        for (pixel, want) in zip(pixels, expected) {
            let got = BasicToneT10.reference(pixel, control: control, amount: amount, anchor: anchor, offsets: offsets)
            for c in 0..<3 {
                let g = Double(got[c]), w = Double(want[c])
                if got[c].bitPattern == want[c].bitPattern { exact += 1 }
                let error = w == 0 ? abs(g) : abs(g - w) / abs(w)
                worst = max(worst, w == 0 && g != 0 ? .infinity : error)
                let passes = (model == .pRGB && pixel[c] <= 0) || (model == .pHue && pixel[c] == pixel.min() && pixel[c] <= 0)
                if passes, got[c].bitPattern != pixel[c].bitPattern || want[c].bitPattern != pixel[c].bitPattern { failures += 1 }
            }
        }
        return (worst, exact, pixels.count * 3, failures)
    }

    @Test("A-U1 (P-G CPU): T10 vs t10-golden.json (20 cases x 12 pixels) and the extra golden (80 cases x 242 pixels, 15 internal-anchor images) within 1e-9 relative; pass-through exact; amount 0 identity")
    func goldens() throws {
        let golden = try T10Golden.load()
        #expect(golden.cases.count == 20 && golden.extraCases.count == 80)
        var report: [[String: Any]] = []
        var worst = 0.0, exact = 0, values = 0
        for item in golden.allCases() {
            let result = Self.compare(item.pixels, control: item.control, amount: item.amount, anchor: item.anchor, expected: item.output)
            #expect(result.worst <= Self.relativeBound, "\(item.name): \(result.worst)")
            #expect(result.passThroughFailures == 0, "\(item.name): pass-through channels")
            worst = max(worst, result.worst)
            exact += result.exact
            values += result.values
            report.append(["case": item.name, "worstRelative": result.worst, "bitExact": result.exact, "values": result.values])
        }
        // amount 0: the input itself.
        #expect(golden.identityCases.count == 2 && golden.identityCases.allSatisfy { $0.identity })
        for pixel in golden.extraPixels {
            #expect(BasicToneT10.reference(pixel, control: .whites, amount: 0, anchor: -0.2) == pixel)
            #expect(BasicToneT10.reference(pixel, control: .blacks, amount: 0, anchor: 0) == pixel)
        }
        writeADR144P3Evidence("A-U1-cpu-goldens.json", ["cases": report, "worstRelative": worst, "bitExact": exact, "values": values,
                                                       "bound": Self.relativeBound])
        print("A-U1 T10 CPU: \(golden.allCases().count) cases, worst relative \(worst), bit-exact \(exact)/\(values)")
    }

    @Test("A-U1: analysis_p99 port exact (block means in numpy's Float32 order, Float32 log2, Float32 percentile) on 5 images")
    func analysisP99() throws {
        let golden = try T10Golden.load()
        #expect(golden.analysisImages.count == 5)
        for image in golden.analysisImages {
            let means = BasicToneT10.analysisBlockMeans(y: image.y, width: image.width, height: image.height)
            #expect(zip(means, image.blockMeans).allSatisfy { $0.bitPattern == $1.bitPattern } && means.count == image.blockMeans.count,
                    "\(image.name): block means")
            let logs = BasicToneT10.analysisLogBlocks(y: image.y, width: image.width, height: image.height)
            #expect(zip(logs, image.logBlocks).allSatisfy { $0.bitPattern == $1.bitPattern }, "\(image.name): log blocks")
            let anchor = BasicToneT10.analysisP99(y: image.y, width: image.width, height: image.height)
            #expect(anchor.bitPattern == image.anchor.bitPattern, "\(image.name): \(anchor) vs \(image.anchor)")
        }
    }

    // MARK: Whites anchor (D-W1)

    /// A synthetic analysis input: a smooth field with a few bright patches (RGBA, Float64 samples).
    static func analysisImage(width: Int, height: Int, seed: UInt64) -> ToneAnalysisImage {
        var generator = ADR144P3Random(seed)
        var rgba = [Double](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let base = 0.002 * exp2(9 * Double(x) / Double(width)) * (0.6 + 0.4 * Double(y) / Double(height))
                let patch = (x / 37 + y / 23) % 7 == 0 ? 3.0 : 1.0
                let i = (y * width + x) * 4
                rgba[i] = base * patch * (0.8 + 0.4 * generator.unit())
                rgba[i + 1] = base * patch * (0.8 + 0.4 * generator.unit())
                rgba[i + 2] = base * patch * (0.8 + 0.4 * generator.unit())
            }
        }
        return ToneAnalysis.make(width: width, height: height, channels: 4) { rgba[$0] }
    }

    @Test("Anchor grid: 290 blocks on the long edge, short edge proportional (rounded), at most the analysis size")
    func anchorGrid() {
        #expect(WhitesAnchorBlocks.gridSize(width: 1024, height: 683) == (290, 193))
        #expect(WhitesAnchorBlocks.gridSize(width: 683, height: 1024) == (193, 290))
        #expect(WhitesAnchorBlocks.gridSize(width: 1024, height: 576) == (290, 163))
        #expect(WhitesAnchorBlocks.gridSize(width: 200, height: 50) == (200, 50))
        #expect(WhitesAnchorBlocks.gridSize(width: 1024, height: 1) == (290, 1))
    }

    @Test("Anchor: blocks are Float64 area means of the analysis image; a = numpy-linear p99 of log2 max(2^EV·Y_PP, 2^-16)")
    func anchorDefinition() throws {
        let analysis = Self.analysisImage(width: 1024, height: 683, seed: 0xADE1_4431)
        let blocks = WhitesAnchorBlocks.make(analysis)
        #expect(blocks.width == 290 && blocks.height == 193 && blocks.blockCount == 290 * 193)
        // An independent block mean (direct overlap weights) for a few blocks.
        let sx = 1024.0 / 290, sy = 683.0 / 193
        let row = BasicToneT10.rec2020ToXYZ50[1]
        for (bx, by) in [(0, 0), (17, 3), (289, 192), (144, 96)] {
            var sum = SIMD3<Double>(repeating: 0), area = 0.0
            for y in 0..<analysis.height {
                let oy = min(Double(y + 1), Double(by + 1) * sy) - max(Double(y), Double(by) * sy)
                guard oy > 0 else { continue }
                for x in 0..<analysis.width {
                    let ox = min(Double(x + 1), Double(bx + 1) * sx) - max(Double(x), Double(bx) * sx)
                    guard ox > 0 else { continue }
                    let i = (y * analysis.width + x) * 3
                    sum += ox * oy * SIMD3(Double(analysis.rgb[i]), Double(analysis.rgb[i + 1]), Double(analysis.rgb[i + 2]))
                    area += ox * oy
                }
            }
            let mean = sum / area
            let want = row[0] * mean.x + row[1] * mean.y + row[2] * mean.z
            #expect(abs(blocks.yProPhoto[by * 290 + bx] - want) <= 1e-12 * want, "block (\(bx), \(by))")
            #expect(abs(blocks.yRec2020[by * 290 + bx] - BasicToneCurve.luminance(mean.x, mean.y, mean.z)) <= 1e-12 * want)
        }
        // The scalar, H = S = C = 0.
        let logs = blocks.yProPhoto.map { log2(max($0, 0x1p-16)) }
        let a0 = blocks.anchorValue(exposure: .zero, highlights: 0, shadows: 0, contrast: 0)
        #expect(a0 == BasicToneT10.percentile99(logs))
        // numpy's linear p99 on 0…99: virtual index 98.01.
        #expect(abs(BasicToneT10.percentile99((0..<100).map(Double.init)) - 98.01) < 1e-12)
        #expect(BasicToneT10.percentile99([3]) == 3)
        // Exposure: a pure log shift while no block reaches the floor.
        for hundredths in [-300, -37, 0, 125, 500] {
            let a = blocks.anchorValue(exposure: .clamping(hundredths: hundredths), highlights: 0, shadows: 0, contrast: 0)
            #expect(abs(a - (a0 + Double(hundredths) / 100)) < 1e-12, "EV \(hundredths)")
        }
        writeADR144P3Evidence("anchor-definition.json", ["anchorEV0": a0, "blocks": [blocks.width, blocks.height]])
    }

    @Test("Anchor: v1's H/S/C luminance map on the block means (declared), equal to v1's per-pixel rule applied to each block mean")
    func anchorHSC() throws {
        let analysis = Self.analysisImage(width: 600, height: 400, seed: 0xADE1_4432)
        let blocks = WhitesAnchorBlocks.make(analysis)
        let row = BasicToneT10.rec2020ToXYZ50[1]
        for (h, s, c, ev) in [(-60, 40, 25, 30), (80, 0, 0, 0), (0, 0, -70, -150), (-100, 100, 100, 200)] {
            let curve = try BasicToneCurve(try BasicToneValues(contrast: c, highlights: h, shadows: s))
            let scale = exp2(Double(ev) / 100)
            // Block means recovered from the two luminances are not unique; use v1's rule on the luminance pair directly.
            let logs = (0..<blocks.blockCount).map { block -> Double in
                let y20 = blocks.yRec2020[block] * scale, ypp = blocks.yProPhoto[block] * scale
                let floored = max(y20, BasicToneCurve.floor)
                let t = curve.luminanceMap(floored)
                let out = ypp * max(t, 0) / floored + min(t, 0) * (row[0] + row[1] + row[2])
                return log2(max(out, 0x1p-16))
            }
            let want = BasicToneT10.percentile99(logs)
            let got = blocks.anchorValue(exposure: .clamping(hundredths: ev), highlights: h, shadows: s, contrast: c)
            #expect(abs(got - want) <= 1e-12, "H \(h) S \(s) C \(c) EV \(ev)")
            // The resolved anchor records its values; the cache returns the same scalar.
            let tone = try ProcessBump2.$testOverride.withValue(true) { try BasicToneValues(contrast: c, highlights: h, shadows: s, whites: 20, version: 2) }
            let first = blocks.anchor(exposure: .clamping(hundredths: ev), tone: tone)
            let second = blocks.anchor(exposure: .clamping(hundredths: ev), tone: tone)
            #expect(first == second && first.value.bitPattern == got.bitPattern)
            #expect(first.highlights == h && first.shadows == s && first.contrast == c && first.exposureHundredths == ev)
        }
        // Equivalent check against v1's apply on a single-colour analysis (every block mean = that colour).
        let colour = (0.31, 0.22, 0.12)
        let flat = ToneAnalysis.make(width: 64, height: 40, channels: 3) { index in [colour.0, colour.1, colour.2][index % 3] }
        let flatBlocks = WhitesAnchorBlocks.make(flat)
        let curve = try BasicToneCurve(try BasicToneValues(contrast: 35, highlights: -50, shadows: 20))
        let mapped = curve.apply(Double(Float(colour.0)), Double(Float(colour.1)), Double(Float(colour.2)))
        let want = log2(row[0] * mapped.r + row[1] * mapped.g + row[2] * mapped.b)
        let got = flatBlocks.anchorValue(exposure: .zero, highlights: -50, shadows: 20, contrast: 35)
        #expect(abs(got - want) < 1e-12, "\(got) vs \(want)")
    }

    @Test("Anchor: one anchor for the whole frame (blocks are a function of the analysis image only: recomputation is bit-identical)")
    func anchorDeterministic() throws {
        let analysis = Self.analysisImage(width: 1024, height: 683, seed: 0xADE1_4433)
        let a = WhitesAnchorBlocks.make(analysis), b = WhitesAnchorBlocks.make(analysis)
        #expect(a.yProPhoto == b.yProPhoto && a.yRec2020 == b.yRec2020)
        let tone = try ProcessBump2.$testOverride.withValue(true) { try BasicToneValues(contrast: 10, whites: 50, version: 2) }
        #expect(a.anchor(exposure: .clamping(hundredths: 40), tone: tone).value.bitPattern
            == b.anchor(exposure: .clamping(hundredths: 40), tone: tone).value.bitPattern)
        // The analysis node's kind computes the same blocks; existing kinds' content is unchanged by requesting it.
        let node = AnalysisNode.make(analysis, kinds: [.tone, .whitesAnchor])
        #expect(node.kinds == [.tone, .whitesAnchor] && node.clarity == nil)
        #expect(node.whitesAnchor?.yProPhoto == a.yProPhoto)
        #expect(node.tone.contentBytes == AnalysisNode.make(analysis, kinds: [.tone]).tone.contentBytes)
        #expect(AnalysisNode.make(analysis, kinds: [.tone]).whitesAnchor == nil && AnalysisNode.version == 3)
        // Needed only for a version-2 Whites value ≠ 0.
        try ProcessBump2.$testOverride.withValue(true) {
            let whites2 = DevelopValues(basicTone: try BasicToneValues(whites: 1, version: 2))
            let blacks2 = DevelopValues(basicTone: try BasicToneValues(blacks: -40, version: 2))
            let whites1 = DevelopValues(basicTone: try BasicToneValues(whites: 40, version: 1))
            #expect(WhitesAnchorBlocks.isNeeded(whites2))
            #expect(!WhitesAnchorBlocks.isNeeded(blacks2))
            #expect(!WhitesAnchorBlocks.isNeeded(whites1))
        }
    }

    // MARK: A-U6 (CPU part)

    /// Neutral Rec.2020 grays from 2⁻²⁴ to 2⁶ (step 2^0.05) plus 0.
    static let ramp: [Double] = [0] + stride(from: -24.0, through: 6.0, by: 0.05).map { exp2($0) }

    static func outputY(_ rgb: SIMD3<Double>) -> Double { BasicToneT10.dot(BasicToneT10.rec2020ToXYZ50[1], rgb) }

    /// Number of ramp steps where the output Y decreases (beyond Float64 noise) and the non-finite outputs.
    static func rampViolations(whites: Int, blacks: Int, anchor: Double) -> (decreasing: Int, nonFinite: Int) {
        var previous = -Double.infinity, decreasing = 0, nonFinite = 0
        for v in ramp {
            let out = BasicToneT10.stage(SIMD3(repeating: v), whites: whites, blacks: blacks, anchor: anchor)
            if !(out.x.isFinite && out.y.isFinite && out.z.isFinite) { nonFinite += 1; continue }
            let y = outputY(out)
            if y < previous - 1e-12 * abs(previous) { decreasing += 1 }
            previous = y
        }
        return (decreasing, nonFinite)
    }

    @Test("A-U6 (CPU): neutral ramp monotone for s = -100...+100 step 1 per control (anchors -2, -0.2, +1), (W, B) in {-100, 0, +100}^2 and 100 seeded random pairs")
    func rampMonotone() {
        var failures: [String] = []
        for anchor in [-2.0, -0.2, 1.0] {
            for s in -100...100 {
                let w = Self.rampViolations(whites: s, blacks: 0, anchor: anchor)
                if w.decreasing > 0 || w.nonFinite > 0 { failures.append("W\(s) a\(anchor): \(w)") }
            }
        }
        for s in -100...100 {
            let b = Self.rampViolations(whites: 0, blacks: s, anchor: 0)
            if b.decreasing > 0 || b.nonFinite > 0 { failures.append("B\(s): \(b)") }
        }
        var pairs: [(Int, Int)] = []
        for w in [-100, 0, 100] { for b in [-100, 0, 100] { pairs.append((w, b)) } }
        var generator = ADR144P3Random(0xADE1_4466)
        for _ in 0..<100 { pairs.append((Int(generator.next() % 201) - 100, Int(generator.next() % 201) - 100)) }
        for (w, b) in pairs {
            let result = Self.rampViolations(whites: w, blacks: b, anchor: -0.2)
            if result.decreasing > 0 || result.nonFinite > 0 { failures.append("W\(w) B\(b): \(result)") }
        }
        #expect(failures.isEmpty, "\(failures.prefix(10))")
        writeADR144P3Evidence("A-U6-cpu-ramp.json", ["failures": failures, "pairs": pairs.count, "rampSteps": Self.ramp.count])
    }

    @Test("A-U6 (CPU): s = ±1, Y < 2^-12: no lift beyond the F-ID gain (Y-ratio exactly the gain at 2^-12; P-RGB never lifts; P-hue at most the table's lowest-bin gain)")
    func fIdAtOne() throws {
        let golden = try T10Golden.load()
        var generator = ADR144P3Random(0xADE1_4467)
        var dark: [SIMD3<Float>] = golden.extraPixels.filter { BasicToneT10.yFloat32($0) < Float(0x1p-12) }
        for _ in 0..<500 {
            let scale = exp2(-24 + 11.9 * generator.unit())
            dark.append(SIMD3(Float(scale * generator.unit()), Float(scale * generator.unit()), Float(scale * generator.unit())))
        }
        dark = dark.filter { BasicToneT10.yFloat32($0) < Float(0x1p-12) && BasicToneT10.yFloat32($0) > 0 }
        #expect(dark.count > 400)
        for (control, s) in [(BasicToneT10.Control.whites, 1), (.whites, -1), (.blacks, 1), (.blacks, -1)] {
            for anchor in control == .whites ? [-2.0, -0.2, 1.0] : [0.0] {
                let offsets = BasicToneT10.offsets(control, s)
                let model = BasicToneT10.model(control, sign: s)
                let fIdGain = BasicToneT10.f(0x1p-12, anchor: anchor, offsets: offsets) / 0x1p-12
                // The largest gain F(v)/v for v ≤ 2^-12 (bins at u ≤ -12 - a, with the constant extension).
                let maxLowGain = exp2(BasicToneT10.centres.indices.filter { BasicToneT10.centres[$0] <= -12 - anchor + 0.1 }
                    .map { offsets[$0] }.max() ?? offsets[0])
                for pixel in dark {
                    let out = BasicToneT10.reference(pixel, control: control, amount: s, anchor: anchor, offsets: offsets)
                    let yIn = Double(BasicToneT10.yFloat32(pixel)), yOut = Double(BasicToneT10.yFloat32(out))
                    switch model {
                    case .yRatio:
                        for c in 0..<3 where pixel[c] != 0 {
                            #expect(abs(Double(out[c]) / Double(pixel[c]) - fIdGain) <= 1e-6 * fIdGain, "\(control) \(s): \(pixel)")
                        }
                    // The per-channel models on non-negative pixels below 2^-12 (a P-hue pixel with a negative minimum
                    // interpolates its other channels between min and F(max), by definition).
                    case .pRGB where pixel.max() < Float(0x1p-12) && pixel.min() >= 0:
                        #expect(yOut <= yIn * (1 + 1e-6), "\(control) \(s): \(pixel)")
                    case .pHue where pixel.max() < Float(0x1p-12) && pixel.min() >= 0:
                        #expect(yOut <= yIn * max(1, maxLowGain) * (1 + 1e-6), "\(control) \(s): \(pixel)")
                    default:
                        break
                    }
                }
            }
        }
    }

    @Test("A-U6 (CPU): no NaN or Inf on extreme inputs (±1e3, 1e-30, negatives, zero) for every model and the stage")
    func extremes() {
        let values: [Float] = [1e3, -1e3, 1e-30, -1e-30, 0, -0.5, 64, 1e-7, 2]
        var inputs: [SIMD3<Float>] = []
        for r in values { for g in values { for b in values { inputs.append(SIMD3(r, g, b)) } } }
        var nonFinite = 0
        for s in [-100, -37, -1, 1, 42, 100] {
            for control in [BasicToneT10.Control.whites, .blacks] {
                let offsets = BasicToneT10.offsets(control, s)
                for pixel in inputs {
                    let out = BasicToneT10.reference(pixel, control: control, amount: s, anchor: -0.2, offsets: offsets)
                    if !(out.x.isFinite && out.y.isFinite && out.z.isFinite) { nonFinite += 1 }
                }
            }
            for pixel in inputs {
                let out = BasicToneT10.stage(SIMD3(Double(pixel.x), Double(pixel.y), Double(pixel.z)), whites: s, blacks: -s, anchor: 1)
                if !(out.x.isFinite && out.y.isFinite && out.z.isFinite) { nonFinite += 1 }
            }
        }
        #expect(nonFinite == 0)
    }
}

/// A small deterministic generator (ADR144P3Random64).
struct ADR144P3Random {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) * 0x1p-53 }
}
