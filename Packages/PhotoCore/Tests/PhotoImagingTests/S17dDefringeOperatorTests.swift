import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

let s17dEvidence: URL? = ProcessInfo.processInfo.environment["TR_S17D_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `TR_S17D_EVIDENCE` names a folder.
func writeS17dEvidence(_ name: String, _ object: Any) {
    guard let s17dEvidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s17dEvidence, withIntermediateDirectories: true)
    try? data.write(to: s17dEvidence.appending(path: name))
}

/// The independent oracle's fixture (Tests/IndependentVerifier/s17d_defringe_oracle.py fixtures):
/// standard-library Python, Float64, no code shared with PhotoImaging. `s17d_selfcheck.py` checks
/// that the committed file is exactly what the oracle generates.
struct S17dOracleFixture: Decodable {
    struct Params: Decodable {
        let purpleAmount: Int
        let purpleHueLo: Int
        let purpleHueHi: Int
        let greenAmount: Int
        let greenHueLo: Int
        let greenHueHi: Int

        var values: DefringeValues {
            get throws {
                try DefringeValues(purpleAmount: purpleAmount, purpleHueLo: purpleHueLo, purpleHueHi: purpleHueHi, greenAmount: greenAmount,
                                   greenHueLo: greenHueLo, greenHueHi: greenHueHi)
            }
        }
    }

    struct Planes: Decodable {
        let edgeMaximum: [Double]
        let purpleField: [Double]
        let greenField: [Double]
        let strength: [Double]
        let rgb: [[Double]]
    }

    struct Column: Decodable {
        let color: String
        let count: Int

        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            color = try container.decode(String.self)
            count = try container.decode(Int.self)
        }
    }

    struct Case: Decodable {
        let kind: String
        let width: Int
        let height: Int
        let params: Params
        let scale: Double
        let radius: Int
        // kind "columns": an image constant in y; `row` is one output row.
        let columns: [Column]?
        let row: Planes?
        // kind "lcg": base + amplitude · u (the 64-bit LCG of `S13Image.lcg`); the planes are the whole image.
        let seed: UInt64?
        let base: [Double]?
        let amplitude: Double?
        let firstPixel: [Double]?
        let lastPixel: [Double]?
        let edgeMaximum: [Double]?
        let purpleField: [Double]?
        let greenField: [Double]?
        let strength: [Double]?
        let rgb: [[Double]]?
    }

    struct Color: Decodable {
        let rgb: [Double]
        let oklab: [Double]
        let hue: Double
        let chroma: Double
    }

    struct HueWeight: Decodable {
        let hue: Double
        let lo: Double
        let hi: Double
        let weight: Double
    }

    struct Radius: Decodable {
        let scale: Double
        let radius: Int
    }

    struct Constants: Decodable {
        let sourceRadius: Int
        let edgeStart: Double
        let edgeSpan: Double
        let chromaStart: Double
        let chromaSpan: Double
        let hueFeather: Double
        let amountScale: Double
        let radii: [Radius]
    }

    let constants: Constants
    let colors: [String: Color]
    let hueWeights: [HueWeight]
    let cases: [String: Case]

    static func load() throws -> S17dOracleFixture {
        let url = repositoryRoot.appending(path: "Tests/Fixtures/s17d/defringe-oracle.json")
        return try JSONDecoder().decode(S17dOracleFixture.self, from: Data(contentsOf: url))
    }

    /// The case's input image: three RGB values per pixel, row-major from the top.
    func image(_ name: String) throws -> (rgb: [Double], width: Int, height: Int, values: DefringeValues, scale: Double) {
        let spec = try #require(cases[name], "\(name)")
        var rgb: [Double] = []
        if spec.kind == "columns" {
            var row: [Double] = []
            for column in try #require(spec.columns) {
                let color = try #require(colors[column.color], "\(column.color)")
                for _ in 0..<column.count { row += color.rgb }
            }
            for _ in 0..<spec.height { rgb += row }
        } else {
            let base = try #require(spec.base), amplitude = try #require(spec.amplitude)
            let noise = S13Image.lcg(seed: try #require(spec.seed), width: spec.width, height: spec.height)
            rgb = noise.enumerated().map { index, value in base[index % 3] + amplitude * value }
            #expect(Array(rgb.prefix(3)) == spec.firstPixel && Array(rgb.suffix(3)) == spec.lastPixel, "\(name): the same generator as the oracle's")
        }
        #expect(rgb.count == spec.width * spec.height * 3, "\(name)")
        return (rgb, spec.width, spec.height, try spec.params.values, spec.scale)
    }

    /// The oracle's planes of a case for the whole image (a columns case repeats its one row).
    func expected(_ name: String) throws -> Planes {
        let spec = try #require(cases[name], "\(name)")
        if let row = spec.row {
            func repeated<T>(_ values: [T]) -> [T] { (0..<spec.height).flatMap { _ in values } }
            return Planes(edgeMaximum: repeated(row.edgeMaximum), purpleField: repeated(row.purpleField), greenField: repeated(row.greenField),
                          strength: repeated(row.strength), rgb: repeated(row.rgb))
        }
        return Planes(edgeMaximum: try #require(spec.edgeMaximum), purpleField: try #require(spec.purpleField),
                      greenField: try #require(spec.greenField), strength: try #require(spec.strength), rgb: try #require(spec.rgb))
    }
}

/// OP-DEFRINGE-1 v1 (S17d; a **candidate** until experiment E-DF): the CPU reference against the
/// independent oracle (FIX), the brief's tests DF-1 … DF-5, bands with their halo against the whole
/// frame (CPU bit for bit, GPU), the GPU kernels against the CPU reference (T-PREC), the Option view
/// against the operator's own fields (document 28: the actual buffers), and the graph node.
///
/// None of these decides whether the candidate is accepted: they check that the code computes the
/// candidate as the brief states it, and that the stated formula meets DF-1 … DF-5 on the brief's
/// synthetic cases.
@Suite("S17d imaging: defringe (candidate OP-DEFRINGE-1 v1), DF-1…DF-5, GPU parity, Option view, graph node", .serialized)
struct S17dDefringeOperatorTests {
    static let randomCases = ["randomStrong", "randomFit", "randomSoft"]
    static let columnCases = ["fringe", "fringeGreen", "fringeHalf", "object", "objectOnWhite", "protected"]

    static func chroma(_ rgb: [Double], _ pixel: Int) -> Double {
        Oklab.chroma(Oklab.lab(fromRGB: Oklab.Vector(rgb[pixel * 3], rgb[pixel * 3 + 1], rgb[pixel * 3 + 2])))
    }

    // MARK: FIX: the brief's constants and the independent oracle

    @Test("FIX: the constants, the scaled radius and the hue trapezoid equal the oracle's; the windows never overlap or wrap")
    func constants() throws {
        let fixture = try S17dOracleFixture.load()
        let constants = fixture.constants
        #expect(constants.sourceRadius == DefringeOperator.sourceRadius && constants.edgeStart == DefringeOperator.edgeStart
            && constants.edgeSpan == DefringeOperator.edgeSpan && constants.chromaStart == DefringeOperator.chromaStart
            && constants.chromaSpan == DefringeOperator.chromaSpan && constants.hueFeather == DefringeOperator.hueFeather
            && constants.amountScale == DefringeOperator.amountScale)
        #expect(DefringeOperator.chromaStart == DefringeSampling.minimumChroma, "the eyedropper refuses exactly where the chroma weight is 0")
        for row in constants.radii {
            let operation = DefringeOperator(.identity, scale: row.scale)
            #expect(operation.radius == row.radius && operation.halo == row.radius + 1, "scale \(row.scale)")
        }
        #expect(fixture.hueWeights.count >= 15)
        for row in fixture.hueWeights {
            #expect(abs(DefringeOperator.hueWeight(hue: row.hue, lo: row.lo, hi: row.hi) - row.weight) <= 1e-12, "hue \(row.hue) in \(row.lo)…\(row.hi)")
        }
        // The widest windows with their feathers: purple 242…358, green 82…198.
        let widest = try DefringeValues(purpleAmount: 20, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 20, greenHueLo: 0, greenHueHi: 100)
        let operation = DefringeOperator(widest)
        #expect(operation.green.hi + DefringeOperator.hueFeather < operation.purple.lo - DefringeOperator.hueFeather)
        #expect(operation.purple.hi + DefringeOperator.hueFeather < 360 && operation.green.lo - DefringeOperator.hueFeather > 0)
        for hue in stride(from: 0.0, to: 360.0, by: 0.25) {
            let both = DefringeOperator.hueWeight(hue: hue, lo: operation.purple.lo, hi: operation.purple.hi)
                * DefringeOperator.hueWeight(hue: hue, lo: operation.green.lo, hi: operation.green.hi)
            #expect(both == 0, "hue \(hue) is in both windows")
        }
        #expect(DefringeOperator.edgeWeight(0.04) == 0 && DefringeOperator.edgeWeight(0.5) == 1 && abs(DefringeOperator.edgeWeight(0.07) - 0.5) <= 1e-12)
        #expect(DefringeOperator.chromaWeight(0.02) == 0 && DefringeOperator.chromaWeight(0.3) == 1 && abs(DefringeOperator.chromaWeight(0.04) - 0.5) <= 1e-12)
        // The oracle's Oklab of the brief's colours is the pinned Oklab of this module.
        for (name, color) in fixture.colors {
            let lab = Oklab.lab(fromRGB: Oklab.Vector(color.rgb[0], color.rgb[1], color.rgb[2]))
            #expect(abs(lab.x - color.oklab[0]) <= 1e-12 && abs(lab.y - color.oklab[1]) <= 1e-12 && abs(lab.z - color.oklab[2]) <= 1e-12, "\(name)")
        }
    }

    @Test("FIX: on every oracle case the window maximum, both fields, the strength and the output equal the oracle's to 1e-9")
    func oracleCases() throws {
        let fixture = try S17dOracleFixture.load()
        var report: [String: Any] = [:]
        for name in Self.columnCases + Self.randomCases {
            let input = try fixture.image(name)
            let expected = try fixture.expected(name)
            let operation = DefringeOperator(input.values, scale: input.scale)
            #expect(operation.radius == fixture.cases[name]?.radius, "\(name)")
            let output = operation.apply(rgb: input.rgb, width: input.width, height: input.height)
            var worst = 0.0
            for pixel in 0..<(input.width * input.height) {
                worst = max(worst, abs(output.edgeMaximum[pixel] - expected.edgeMaximum[pixel]))
                worst = max(worst, abs(output.purpleField[pixel] - expected.purpleField[pixel]))
                worst = max(worst, abs(output.greenField[pixel] - expected.greenField[pixel]))
                worst = max(worst, abs(output.strength[pixel] - expected.strength[pixel]))
                for channel in 0..<3 { worst = max(worst, abs(output.rgb[pixel * 3 + channel] - expected.rgb[pixel][channel])) }
            }
            #expect(worst <= 1e-9, "\(name): \(worst)")
            report[name] = worst
        }
        writeS17dEvidence("FIX-oracle-cases.json", ["worstAbsoluteDifference": report, "bound": 1e-9])
    }

    // MARK: DF-1 … DF-5 (S17 brief section 11)

    @Test("DF-1: amount 0 → no node (whatever the hue windows are); with a node only when an amount is not 0; the operator at 0 changes nothing")
    func df1NoNode() throws {
        #expect(DevelopGraph.nodes(DevelopValues()).isEmpty)
        let windowOnly = try DefringeValues(purpleHueLo: 0, purpleHueHi: 100, greenHueLo: 10, greenHueHi: 90)
        #expect(!windowOnly.isRecipeIdentity && windowOnly.isRenderIdentity)
        #expect(DevelopGraph.nodes(DevelopValues(defringe: windowOnly)).isEmpty, "recipe identity is not render identity")
        #expect(DevelopGraph.compile(DevelopValues(defringe: windowOnly))[GraphSlot.defringe.rawValue].node == nil)
        for values in [try DefringeValues(purpleAmount: 1), try DefringeValues(greenAmount: 20), try DefringeValues(purpleAmount: 5, greenAmount: 5)] {
            if DefringeAvailability.isEnabled {
                #expect(DevelopGraph.nodes(DevelopValues(defringe: values)) == [.defringe(values)], "\(values)")
                #expect(DevelopGraph.compile(DevelopValues(defringe: values))[GraphSlot.defringe.rawValue].node == .defringe(values))
            } else {
                // ADR-096: inert until R1 — no node whatever the amounts (the recipe still carries them).
                #expect(DevelopGraph.nodes(DevelopValues(defringe: values)).isEmpty, "\(values): \(DefringeAvailability.deferredReason)")
                #expect(DevelopGraph.compile(DevelopValues(defringe: values))[GraphSlot.defringe.rawValue].node == nil)
            }
        }
        // T-ID: no node, the input object itself.
        let image = Pixels.image([0.1, 0.2, 0.3, 1, 0.4, 0.4, 0.4, 1], width: 2, colorSpace: WorkingSpaces.linearRec2020)
        let untouched = try DevelopGraph.apply(DevelopValues(defringe: windowOnly), to: image)
        #expect(untouched === image)
        // The CPU reference at amount 0: every pixel bit for bit.
        let fixture = try S17dOracleFixture.load()
        let input = try fixture.image("randomStrong")
        let output = DefringeOperator(windowOnly).apply(rgb: input.rgb, width: input.width, height: input.height)
        #expect(zip(output.rgb, input.rgb).allSatisfy { $0.bitPattern == $1.bitPattern } && output.strength.allSatisfy { $0 == 0 })
    }

    @Test("DF-2: a synthetic purple (and green) fringe at a black/white edge has its chroma reduced by at least 80 % at amount 20")
    func df2FringeReduced() throws {
        let fixture = try S17dOracleFixture.load()
        var report: [String: Any] = [:]
        for (name, colorName) in [("fringe", "purpleFringe"), ("fringeGreen", "greenFringe")] {
            let input = try fixture.image(name)
            let fringe = try #require(fixture.colors[colorName]).rgb
            let output = DefringeOperator(input.values, scale: input.scale).apply(rgb: input.rgb, width: input.width, height: input.height)
            var least = Double.infinity, fringePixels = 0, otherChanged = 0
            for pixel in 0..<(input.width * input.height) {
                if Array(input.rgb[(pixel * 3)..<(pixel * 3 + 3)]) == fringe {
                    fringePixels += 1
                    least = min(least, 1 - Self.chroma(output.rgb, pixel) / Self.chroma(input.rgb, pixel))
                } else if (0..<3).contains(where: { output.rgb[pixel * 3 + $0].bitPattern != input.rgb[pixel * 3 + $0].bitPattern }) {
                    otherChanged += 1
                }
            }
            #expect(fringePixels == 3 * input.height, "\(name)")
            #expect(least >= 0.8, "\(name): the least chroma reduction is \(least)")
            #expect(otherChanged == 0, "\(name): black and white stay as they were")
            report[name] = ["fringePixels": fringePixels, "leastReduction": least, "required": 0.8]
        }
        // Amount 10 removes half of the chroma at constant Oklab L and hue.
        let half = try fixture.image("fringeHalf")
        let fringe = try #require(fixture.colors["purpleFringe"]).rgb
        let output = DefringeOperator(half.values, scale: half.scale).apply(rgb: half.rgb, width: half.width, height: half.height)
        for pixel in 0..<(half.width * half.height) where Array(half.rgb[(pixel * 3)..<(pixel * 3 + 3)]) == fringe {
            let before = Oklab.lab(fromRGB: Oklab.Vector(half.rgb[pixel * 3], half.rgb[pixel * 3 + 1], half.rgb[pixel * 3 + 2]))
            let after = Oklab.lab(fromRGB: Oklab.Vector(output.rgb[pixel * 3], output.rgb[pixel * 3 + 1], output.rgb[pixel * 3 + 2]))
            #expect(abs(after.x - before.x) <= 1e-12 && abs(Oklab.hue(after) - Oklab.hue(before)) <= 1e-9)
            #expect(abs(Oklab.chroma(after) / Oklab.chroma(before) - 0.5) <= 1e-12)
        }
        writeS17dEvidence("DF-2.json", report)
    }

    @Test("DF-3: a purple object far from edges is unchanged, bit for bit (on mid gray and on white)")
    func df3ObjectUnchanged() throws {
        let fixture = try S17dOracleFixture.load()
        var report: [String: Any] = [:]
        for name in ["object", "objectOnWhite"] {
            let input = try fixture.image(name)
            let operation = DefringeOperator(input.values, scale: input.scale)
            let output = operation.apply(rgb: input.rgb, width: input.width, height: input.height)
            // The object is columns 8 ..< 32; its interior is more than r + 1 from its own outline.
            var interior = 0, changed = 0, outlineTreated = 0
            for pixel in 0..<(input.width * input.height) {
                let x = pixel % input.width
                let isInterior = x >= 8 + operation.halo && x < 32 - operation.halo
                let differs = (0..<3).contains { output.rgb[pixel * 3 + $0].bitPattern != input.rgb[pixel * 3 + $0].bitPattern }
                if isInterior {
                    interior += 1
                    if differs || output.strength[pixel] != 0 { changed += 1 }
                } else if differs, x >= 8, x < 32 {
                    outlineTreated += 1
                }
            }
            #expect(interior == (24 - 2 * operation.halo) * input.height && changed == 0, "\(name): \(changed) interior pixels changed")
            // Reported, not a pass line: the object's own outline against a much brighter or darker
            // background is a strong edge and is treated like a fringe (E-DF judges it).
            report[name] = ["interiorPixels": interior, "interiorChanged": changed, "outlinePixelsTreatedPerRow": outlineTreated / input.height]
        }
        writeS17dEvidence("DF-3.json", report)
    }

    @Test("DF-4: skin and sky patches are unchanged, bit for bit, even at black/white edges with both amounts at 20")
    func df4SkinAndSkyUnchanged() throws {
        let fixture = try S17dOracleFixture.load()
        let input = try fixture.image("protected")
        #expect(input.values.purpleAmount == 20 && input.values.greenAmount == 20 && input.values.purpleHueLo == 30 && input.values.greenHueHi == 60,
                "the default windows, both amounts at their maximum")
        let output = DefringeOperator(input.values, scale: input.scale).apply(rgb: input.rgb, width: input.width, height: input.height)
        let differing = zip(output.rgb, input.rgb).filter { $0.bitPattern != $1.bitPattern }.count
        #expect(differing == 0 && output.strength.allSatisfy { $0 == 0 }, "\(differing) values changed")
        // The edges are there (the edge confidence is 1 next to them): the protection is the hue window.
        #expect(output.edgeMaximum.contains { DefringeOperator.edgeWeight($0) == 1 })
        for name in ["skin", "skyBlue"] {
            let color = try #require(fixture.colors[name])
            let operation = DefringeOperator(input.values)
            #expect(DefringeOperator.hueWeight(hue: color.hue, lo: operation.purple.lo, hi: operation.purple.hi) == 0, "\(name)")
            #expect(DefringeOperator.hueWeight(hue: color.hue, lo: operation.green.lo, hi: operation.green.hi) == 0, "\(name)")
            #expect(DefringeOperator.chromaWeight(color.chroma) == 1, "\(name) is not protected by being neutral")
        }
    }

    @Test("DF-5 (CPU): bands that read only their rows plus the halo r + 1 equal the whole frame bit for bit (output, both fields, M)")
    func df5CPUBands() throws {
        let fixture = try S17dOracleFixture.load()
        var report: [[String: Any]] = []
        var cases: [(name: String, rgb: [Double], width: Int, height: Int, values: DefringeValues, scale: Double)] = []
        for name in Self.randomCases {
            let input = try fixture.image(name)
            cases.append((name, input.rgb, input.width, input.height, input.values, input.scale))
        }
        // A taller structured image (edges, ramps, noise) at three scales.
        let width = 37, height = 70
        let structured = S13Image.structured(width: width, height: height, seed: 0x17D5)
        let wide = try DefringeValues(purpleAmount: 20, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 20, greenHueLo: 0, greenHueHi: 100)
        for scale in [1.0, 0.5, 2560.0 / 6960.0] { cases.append(("structured@\(scale)", structured, width, height, wide, scale)) }
        for entry in cases {
            let operation = DefringeOperator(entry.values, scale: entry.scale)
            let whole = operation.apply(rgb: entry.rgb, width: entry.width, height: entry.height)
            var differing = 0
            for bandRows in [1, 3, 7, 16, 33] {
                var first = 0
                while first < entry.height {
                    let rows = first..<min(entry.height, first + bandRows)
                    let window = LocalFilters.RowWindow.rowsNeeded(for: rows, halo: operation.halo, imageHeight: entry.height)
                    let slice = Array(entry.rgb[(window.lowerBound * entry.width * 3)..<(window.upperBound * entry.width * 3)])
                    let band = operation.apply(rgb: slice, width: entry.width, imageHeight: entry.height, firstRow: window.lowerBound,
                                               rowCount: window.count, rows: rows)
                    for (offset, y) in rows.enumerated() {
                        for x in 0..<entry.width {
                            let pixel = y * entry.width + x, local = offset * entry.width + x
                            if band.edgeMaximum[local].bitPattern != whole.edgeMaximum[pixel].bitPattern
                                || band.purpleField[local].bitPattern != whole.purpleField[pixel].bitPattern
                                || band.greenField[local].bitPattern != whole.greenField[pixel].bitPattern { differing += 1 }
                            for channel in 0..<3 where band.rgb[local * 3 + channel].bitPattern != whole.rgb[pixel * 3 + channel].bitPattern {
                                differing += 1
                            }
                        }
                    }
                    first = rows.upperBound
                }
            }
            #expect(differing == 0, "\(entry.name): \(differing) values differ")
            report.append(["case": entry.name, "radius": operation.radius, "halo": operation.halo, "differing": differing])
        }
        writeS17dEvidence("DF-5-cpu.json", ["cases": report])
    }

    @Test("The maximum is the true (2r + 1)² window maximum clipped to the image (brute force), and the fields are the weights' product")
    func windowMaximumBruteForce() throws {
        let width = 19, height = 13
        let rgb = S13Image.structured(width: width, height: height, seed: 0x17D6)
        let root = (0..<(width * height)).map { cbrt(DefringeOperator.luminance(rgb[$0 * 3], rgb[$0 * 3 + 1], rgb[$0 * 3 + 2])) }
        func edge(_ x: Int, _ y: Int) -> Double {
            let dx = root[y * width + LocalFilters.mirror(x + 1, width)] - root[y * width + LocalFilters.mirror(x - 1, width)]
            let dy = root[LocalFilters.mirror(y + 1, height) * width + x] - root[LocalFilters.mirror(y - 1, height) * width + x]
            return 0.5 * (dx * dx + dy * dy).squareRoot()
        }
        let values = try DefringeValues(purpleAmount: 9, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 14, greenHueLo: 0, greenHueHi: 100)
        for scale in [1.0, 0.5, 0.3] {
            let operation = DefringeOperator(values, scale: scale)
            let output = operation.apply(rgb: rgb, width: width, height: height)
            for y in 0..<height {
                for x in 0..<width {
                    var best = -Double.infinity
                    for j in max(0, y - operation.radius)...min(height - 1, y + operation.radius) {
                        for i in max(0, x - operation.radius)...min(width - 1, x + operation.radius) { best = max(best, edge(i, j)) }
                    }
                    let pixel = y * width + x
                    #expect(output.edgeMaximum[pixel].bitPattern == best.bitPattern, "(\(x), \(y)) at scale \(scale)")
                    let k = min(operation.purple.strength * output.purpleField[pixel] + operation.green.strength * output.greenField[pixel], 1)
                    #expect(output.strength[pixel] == (k > 0 ? k : 0))
                    #expect(output.purpleField[pixel] >= 0 && output.purpleField[pixel] <= 1 && output.greenField[pixel] >= 0 && output.greenField[pixel] <= 1)
                    #expect(output.purpleField[pixel] == 0 || output.greenField[pixel] == 0, "one colour at most per pixel")
                }
            }
        }
    }

    // MARK: GPU (the kernel library from Scripts/test-unit.sh)

    static func kernels() throws -> PhotoImagingKernels {
        try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib, "run through Scripts/test-unit.sh (it builds PhotoImaging.metallib)"))
    }

    /// The frame of a whole image rendered at `scale` (render pixels per full-resolution pixel).
    static func frame(width: Int, height: Int, scale: Double) -> EffectsFrame {
        EffectsFrame(sourceWidth: Int((Double(width) / scale).rounded()), sourceHeight: Int((Double(height) / scale).rounded()),
                     frameWidth: Double(width) / scale, frameHeight: Double(height) / scale, outputWidth: width, outputHeight: height)
    }

    @Test("T-PREC: the defringe kernels against the CPU reference: each Oklab coordinate within 2e-4, on every random case and scale")
    func gpuParity() throws {
        let kernels = try Self.kernels()
        let fixture = try S17dOracleFixture.load()
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        var report: [String: Double] = [:]
        var worstOverall = 0.0
        for name in Self.randomCases + Self.columnCases {
            let input = try fixture.image(name)
            let frame = Self.frame(width: input.width, height: input.height, scale: input.scale)
            let scale = DevelopGraph.defringeScale(frame: frame)
            let operation = DefringeOperator(input.values, scale: scale)
            #expect(operation.radius == fixture.cases[name]?.radius, "\(name): the frame gives the oracle's radius")
            let cpu = operation.apply(rgb: input.rgb, width: input.width, height: input.height)
            let image = Pixels.image(S13Image.rgba(input.rgb), width: input.width, colorSpace: WorkingSpaces.linearRec2020)
            let output = try DevelopGraph.applyDefringe(input.values, to: image, frame: frame, kernels: kernels)
            let gpu = Pixels.renderFloat(output, context: context, width: input.width, height: input.height, colorSpace: WorkingSpaces.linearRec2020)
            var worst = 0.0
            for pixel in 0..<(input.width * input.height) {
                let expected = Oklab.lab(fromRGB: Oklab.Vector(cpu.rgb[pixel * 3], cpu.rgb[pixel * 3 + 1], cpu.rgb[pixel * 3 + 2]))
                let found = Oklab.lab(fromRGB: Oklab.Vector(Double(gpu[pixel * 4]), Double(gpu[pixel * 4 + 1]), Double(gpu[pixel * 4 + 2])))
                worst = max(worst, abs(found.x - expected.x), abs(found.y - expected.y), abs(found.z - expected.z))
                #expect(gpu[pixel * 4 + 3] == 1, "alpha unchanged")
            }
            #expect(worst <= 2e-4, "\(name): \(worst)")
            report[name] = worst
            worstOverall = max(worstOverall, worst)
        }
        writeS17dEvidence("T-PREC-defringe.json", ["worstOklab": worstOverall, "boundOklab": 2e-4, "cases": report])
    }

    @Test("DF-3/DF-4 (GPU): a pixel the operator does not treat leaves the kernel bit for bit (float32 export path)")
    func gpuUntreatedPixelsPassThrough() throws {
        let kernels = try Self.kernels()
        let fixture = try S17dOracleFixture.load()
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        for name in ["protected", "object", "objectOnWhite"] {
            let input = try fixture.image(name)
            let frame = Self.frame(width: input.width, height: input.height, scale: input.scale)
            let cpu = DefringeOperator(input.values, scale: input.scale).apply(rgb: input.rgb, width: input.width, height: input.height)
            let rgba = S13Image.rgba(input.rgb)
            let image = Pixels.image(rgba, width: input.width, colorSpace: WorkingSpaces.linearRec2020)
            let output = try DevelopGraph.applyDefringe(input.values, to: image, frame: frame, kernels: kernels)
            let gpu = Pixels.renderFloat(output, context: context, width: input.width, height: input.height, colorSpace: WorkingSpaces.linearRec2020)
            var differing = 0, untreated = 0
            for pixel in 0..<(input.width * input.height) where cpu.strength[pixel] == 0 {
                untreated += 1
                for channel in 0..<4 where gpu[pixel * 4 + channel].bitPattern != rgba[pixel * 4 + channel].bitPattern { differing += 1 }
            }
            #expect(untreated > 0 && differing == 0, "\(name): \(differing) values of \(untreated) untreated pixels changed")
        }
    }

    @Test("Option view (GPU): the purple and green views equal the operator's own fields within 1/255 as displayed, also at amount 0")
    func diagnosticViewsGPU() throws {
        let kernels = try Self.kernels()
        let fixture = try S17dOracleFixture.load()
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        var report: [String: Double] = [:]
        for name in Self.randomCases + ["fringe", "fringeGreen", "protected"] {
            let input = try fixture.image(name)
            let frame = Self.frame(width: input.width, height: input.height, scale: input.scale)
            let image = Pixels.image(S13Image.rgba(input.rgb), width: input.width, colorSpace: WorkingSpaces.linearRec2020)
            // The same windows with both amounts at 0: the field does not depend on the amounts.
            let zero = input.values.with(.purpleAmount, 0).with(.greenAmount, 0)
            for values in [input.values, zero] {
                let cpu = DefringeOperator(values, scale: input.scale).apply(rgb: input.rgb, width: input.width, height: input.height)
                for view in DefringeDiagnosticView.allCases {
                    let staged = try DevelopGraph.defringeDiagnostic(view, values: DevelopValues(defringe: values), input: image, surface: nil,
                                                                     anchor: nil, kernels: kernels, local: nil, frame: frame)
                    #expect(staged.coverage == nil && staged.plan == nil)
                    let displayed = Pixels.renderFloat(staged.image, context: context, width: input.width, height: input.height, colorSpace: WorkingSpaces.sRGB)
                    var worst = 0.0
                    let field = cpu.field(view.color)
                    for pixel in 0..<(input.width * input.height) {
                        for channel in 0..<3 { worst = max(worst, abs(Double(displayed[pixel * 4 + channel]) - field[pixel])) }
                        #expect(displayed[pixel * 4 + 3] == 1)
                    }
                    #expect(worst <= 1.0 / 255, "\(name) \(view) at \(values): \(worst)")
                    report["\(name)-\(view.rawValue)-\(values.purpleAmount)-\(values.greenAmount)"] = worst
                }
            }
        }
        writeS17dEvidence("DIAG-defringe-gpu-views.json", report)
    }

    @Test("DF-5 (GPU): the defringed frame rendered whole equals it rendered in 512-row bands and in 512 × 512 tiles, bit for bit (float32 export path)")
    func gpuBandsAndTiles() throws {
        let kernels = try Self.kernels()
        let width = 600, height = 1300
        let rgb = S13Image.structured(width: width, height: height, seed: 0x17D7)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let values = try DefringeValues(purpleAmount: 20, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 20, greenHueLo: 0, greenHueHi: 100)
        let output = try DevelopGraph.applyDefringe(values, to: image, frame: Self.frame(width: width, height: height, scale: 1), kernels: kernels)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        let whole = Pixels.renderFloat(output, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
        var report: [String: Any] = ["width": width, "height": height, "halo": DefringeOperator(values).halo]
        for (name, tileWidth) in [("bands", width), ("tiles", 512)] {
            var tiled = [Float](repeating: .nan, count: width * height * 4)
            var top = 0
            while top < height {
                let rows = min(512, height - top)
                var left = 0
                while left < width {
                    let columns = min(tileWidth, width - left)
                    var tile = [Float](repeating: .nan, count: columns * rows * 4)
                    tile.withUnsafeMutableBytes { raw in
                        context.render(output, toBitmap: raw.baseAddress!, rowBytes: columns * 16,
                                       bounds: CGRect(x: left, y: height - top - rows, width: columns, height: rows), format: .RGBAf,
                                       colorSpace: WorkingSpaces.linearRec2020)
                    }
                    for row in 0..<rows {
                        let destination = ((top + row) * width + left) * 4
                        tiled.replaceSubrange(destination..<(destination + columns * 4), with: tile[(row * columns * 4)..<((row + 1) * columns * 4)])
                    }
                    left += columns
                }
                top += rows
            }
            let differing = zip(whole, tiled).filter { $0.bitPattern != $1.bitPattern }.count
            #expect(differing == 0, "\(name): \(differing) values differ from the whole frame")
            report[name] = differing
        }
        writeS17dEvidence("DF-5-gpu.json", report)
    }

    @Test("The graph: a defringe node only when an amount is not 0, in its slot after geometry; refusals are typed, never skips; the frame gives the scale")
    func graphNode() throws {
        let active = try DefringeValues(purpleAmount: 8, greenAmount: 3)
        let vignette = try VignetteValues(amount: -30, version: 1)  // ADR-140 P5: version 1 stated (the postCropVignette node's)
        let values = DevelopValues(exposure: .clamping(hundredths: 37), postCropVignette: vignette, defringe: active)
        let image = Pixels.image([0.1, 0.2, 0.3, 1, 0.4, 0.4, 0.4, 1], width: 2, colorSpace: WorkingSpaces.linearRec2020)
        if DefringeAvailability.isEnabled {
            #expect(DevelopGraph.nodes(values) == [.exposure(hundredths: 37), .defringe(active), .postCropVignette(vignette)])
            let slots = DevelopGraph.compile(values).filter { $0.node != nil }.map(\.slot)
            #expect(slots == [.exposure, .defringe, .postCropVignette] && GraphSlot.geometry < .defringe && GraphSlot.defringe < .postCropVignette)
            // Without the kernels: typed refusals, before any render.
            #expect(caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(defringe: active), to: image, kernels: nil) }?.code == .resourceUnavailable)
            #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(defringe: active), kernels: nil) }?.code == .resourceUnavailable)
        } else {
            // ADR-096: inert until R1 — the recipe's amounts compile to no node, need no kernel and render as the input.
            #expect(DevelopGraph.nodes(values) == [.exposure(hundredths: 37), .postCropVignette(vignette)], "\(DefringeAvailability.deferredReason)")
            #expect(DevelopGraph.compile(values)[GraphSlot.defringe.rawValue].node == nil)
            #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(defringe: active), kernels: nil) } == nil)
            #expect(try DevelopGraph.apply(DevelopValues(defringe: active), to: image, kernels: nil) === image)
        }
        let stored = try DefringeValues(purpleHueLo: 42, purpleHueHi: 62)
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(defringe: stored), kernels: nil) } == nil, "a stored window needs no kernel")
        // The render scale comes from the frame the walker carries.
        #expect(DevelopGraph.defringeScale(frame: nil) == 1)
        #expect(DevelopGraph.defringeScale(frame: EffectsFrame.whole(imageWidth: 2560, imageHeight: 1707, sourceWidth: 6960, sourceHeight: 4640))
            == 2560.0 / 6960.0)
        #expect(DevelopGraph.defringeScale(frame: EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, outputWidth: 6960, outputHeight: 4640,
                                                               originX: 512, originY: 1024)) == 1, "a region of the full-resolution frame")
        let turned = EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, frameX: 696, frameY: 464, frameWidth: 5568, frameHeight: 3712,
                                  dihedral: EffectsDihedral(quarterTurns: 1), scale: 0.25)
        #expect(abs(DevelopGraph.defringeScale(frame: turned) - 0.25) < 1e-12, "a cropped, turned fit frame: the crop's own pixels")
        if photoImagingMetallib != nil {
            let kernels = try Self.kernels()
            #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(defringe: active), kernels: kernels) } == nil)
            // `before: .defringe` returns the stage input: the exposure only.
            let stage = try DevelopGraph.apply(values, to: image, kernels: kernels, before: .defringe)
            let pixels = Pixels.renderFloat(stage, context: S04ExposureAndKernelTests.renderContext.exportGraphContext, width: 2, colorSpace: nil)
            #expect(abs(Double(pixels[0]) - 0.1 * Double(ExposureValue.clamping(hundredths: 37).linearScale)) < 1e-6)
            // A render scale far above 1 is refused, never rendered with a truncated window.
            let huge = EffectsFrame(sourceWidth: 2, sourceHeight: 1, outputWidth: 200, outputHeight: 100)
            #expect(caughtPhotoError { _ = try DevelopGraph.applyDefringe(active, to: image, frame: huge, kernels: kernels) }?.code == .invalidInput)
        }
    }

    @Test("ADR-096 (GPU): while Defringe is inert, crop + Defringe amounts render bit for bit as the crop alone (float32 export path)",
          .enabled(if: !DefringeAvailability.isEnabled))
    func inertRendersAsWithout() throws {
        let kernels = try Self.kernels()
        try #require(kernels.geometry != nil, "the kernel library has the S16 section")
        let width = 64, height = 48
        let rgb = S13Image.structured(width: width, height: height, seed: 0x17D8)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let crop = try CropValues(left: 250_000, top: 250_000, right: 750_000, bottom: 750_000, aspect: .free, constrain: false)
        let defringe = try DefringeValues(purpleAmount: 20, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 20, greenHueLo: 0, greenHueHi: 100)
        let with = DevelopValues(exposure: .clamping(hundredths: 25), crop: crop, defringe: defringe)
        let without = DevelopValues(exposure: .clamping(hundredths: 25), crop: crop)
        #expect(DevelopGraph.nodes(with) == DevelopGraph.nodes(without))
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        let a = Pixels.renderFloat(try DevelopGraph.apply(with, to: image, kernels: kernels), context: context, width: 32, height: 24,
                                   colorSpace: WorkingSpaces.linearRec2020)
        let b = Pixels.renderFloat(try DevelopGraph.apply(without, to: image, kernels: kernels), context: context, width: 32, height: 24,
                                   colorSpace: WorkingSpaces.linearRec2020)
        #expect(a.count == b.count && zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern }, "\(DefringeAvailability.deferredReason)")
    }

    @Test("Crop × defringe (GPU): after a geometry node the defringe runs on the output frame; the cropped result equals the CPU reference on the cropped pixels",
          .enabled(if: DefringeAvailability.isEnabled))
    func afterGeometry() throws {
        let kernels = try Self.kernels()
        try #require(kernels.geometry != nil, "the kernel library has the S16 section")
        let width = 64, height = 48
        let rgb = S13Image.structured(width: width, height: height, seed: 0x17D8)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        // An integer-pixel crop without rotation: the resample is the identity on the kept pixels.
        let crop = try CropValues(left: 250_000, top: 250_000, right: 750_000, bottom: 750_000, aspect: .free, constrain: false)
        let defringe = try DefringeValues(purpleAmount: 20, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 20, greenHueLo: 0, greenHueHi: 100)
        let values = DevelopValues(crop: crop, defringe: defringe)
        #expect(DevelopGraph.nodes(values).count == 2)
        let output = try DevelopGraph.apply(values, to: image, kernels: kernels)
        let cropWidth = 32, cropHeight = 24
        #expect(Int(output.extent.width) == cropWidth && Int(output.extent.height) == cropHeight)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        let gpu = Pixels.renderFloat(output, context: context, width: cropWidth, height: cropHeight, colorSpace: WorkingSpaces.linearRec2020)
        // The CPU reference on the cropped pixels alone (the output frame is the image the operator sees).
        var cropped: [Double] = []
        for y in 12..<36 { cropped += rgb[((y * width + 16) * 3)..<((y * width + 48) * 3)] }
        let cpu = DefringeOperator(defringe).apply(rgb: cropped, width: cropWidth, height: cropHeight)
        var worst = 0.0
        for pixel in 0..<(cropWidth * cropHeight) {
            let expected = Oklab.lab(fromRGB: Oklab.Vector(cpu.rgb[pixel * 3], cpu.rgb[pixel * 3 + 1], cpu.rgb[pixel * 3 + 2]))
            let found = Oklab.lab(fromRGB: Oklab.Vector(Double(gpu[pixel * 4]), Double(gpu[pixel * 4 + 1]), Double(gpu[pixel * 4 + 2])))
            worst = max(worst, abs(found.x - expected.x), abs(found.y - expected.y), abs(found.z - expected.z))
        }
        #expect(worst <= 2e-4, "\(worst)")
        writeS17dEvidence("crop-then-defringe.json", ["worstOklab": worst, "boundOklab": 2e-4])
    }
}
