import CoreGraphics
import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 port re-checks (PLAN §8.3: FR-V1, FR-V3, FR-W (i), FR-G): the product side only. Each test is gated by an
/// environment variable naming an input folder prepared by the (Git-ignored) harness, and is skipped (NOT RUN) without it:
/// - `TR_ADR144_FR_VIB`: presence v2 (VP-b⁺) on linear-ProPhoto baselines, CPU Float64 and `trPresenceV2` (export and
///   Develop contexts), plus the presence-stage domain counts of those inputs (FR-V3, report-only);
/// - `TR_ADR144_FR_V3`: the domain counts (ProPhoto min < 0, Y ≤ 0) at the presence stage input of real RAW files decoded
///   through the graph at default settings (report-only);
/// - `TR_ADR144_FR_T10`: T10 Whites/Blacks on linear-ProPhoto grids with a given anchor, CPU Float64 (`BasicToneT10.stage`
///   and the lab-rounding `reference`) and `trBasicToneT10` (export and Develop contexts);
/// - `TR_ADR144_FR_GRAIN`: grain v5 on 512×512 crops at their absolute place in the source frame
///   (`EffectsFrame(W, H, 512c, 512r, 512, 512)`), CPU Float64 and GPU (export and Develop contexts);
/// - `TR_ADR144_FR_GRAIN_T`: grain v5 on crop regions with real-neighbour halos in the whole frame (GPU, both contexts).
///
/// Folder format: `manifest.json` plus raw little-endian float32/float64 RGB files (row-major from the top-left). Outputs go
/// to `<folder>/out/`: raw RGB files (linear Rec.2020: `.cpu.f64` Float64, `.gx.f32` export context, `.gd.f32` Develop
/// context), the operator's matrices (`matrices.json`) and `<unit>.done` markers (a unit already marked done is skipped, so a
/// stopped run resumes; `TR_ADR144_FR_BUDGET_S` bounds one run's time). The comparison with the lab's references is made by the harness, never here: these tests only
/// assert that the product produced finite outputs for every manifest entry. No lab paths or file names appear in this file.
/// A value moved into `concurrentPerform`'s closure (buffers whose chunks never overlap).
struct PortCheckUnchecked<T>: @unchecked Sendable {
    let value: T
}

@Suite("ADR-144 port re-checks (FR-V1, FR-V3, FR-W (i), FR-G): product outputs for the lab harness (gated)", .serialized)
struct ADR144PortCheckTests {
    static func folder(_ variable: String) -> URL? {
        ProcessInfo.processInfo.environment[variable].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static let vibrance = folder("TR_ADR144_FR_VIB")
    static let domain = folder("TR_ADR144_FR_V3")
    static let t10 = folder("TR_ADR144_FR_T10")
    static let grain = folder("TR_ADR144_FR_GRAIN")
    static let grainRegions = folder("TR_ADR144_FR_GRAIN_T")

    static var renderContext: MetalRenderContext { S04ExposureAndKernelTests.renderContext }
    static var contexts: [(String, CIContext)] {
        [("gx", renderContext.exportGraphContext), ("gd", renderContext.graphContext)]
    }
    static let bandRows = 512

    /// `TR_ADR144_FR_BUDGET_S`: no new unit starts after this many seconds (counted from the first unit), so one run stays
    /// short; the harness re-runs until every unit has its `.done` marker.
    static let budgetDeadline: Date? = ProcessInfo.processInfo.environment["TR_ADR144_FR_BUDGET_S"].flatMap(Double.init).map {
        Date().addingTimeInterval($0)
    }
    static var pastBudget: Bool { budgetDeadline.map { Date() > $0 } ?? false }

    static func kernels() throws -> PhotoImagingKernels {
        try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
    }

    // MARK: I/O

    static func manifest(_ dir: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: dir.appending(path: "manifest.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func outFolder(_ dir: URL) throws -> URL {
        let out = dir.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return out
    }

    static func readFloats(_ url: URL, count: Int) throws -> [Float] {
        let data = try Data(contentsOf: url)
        try #require(data.count == count * 4, "\(url.lastPathComponent): \(data.count) bytes, expected \(count * 4)")
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    static func readDoubles(_ url: URL, count: Int) throws -> [Double] {
        let data = try Data(contentsOf: url)
        try #require(data.count == count * 8, "\(url.lastPathComponent): \(data.count) bytes, expected \(count * 8)")
        return data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
    }

    static func write<T>(_ values: [T], _ url: URL) throws {
        try values.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: url)
    }

    static func writeJSON(_ object: Any, _ url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url)
    }

    static func done(_ out: URL, _ unit: String) -> URL { out.appending(path: unit + ".done") }

    static func int(_ value: Any?) throws -> Int { try #require((value as? NSNumber)?.intValue) }
    static func double(_ value: Any?) throws -> Double { try #require((value as? NSNumber)?.doubleValue) }
    static func string(_ value: Any?) throws -> String { try #require(value as? String) }
    static func list(_ value: Any?) throws -> [[String: Any]] { try #require(value as? [[String: Any]]) }

    static func multiply(_ m: [[Double]], _ x: Double, _ y: Double, _ z: Double) -> (Double, Double, Double) {
        (m[0][0] * x + m[0][1] * y + m[0][2] * z, m[1][0] * x + m[1][1] * y + m[1][2] * z, m[2][0] * x + m[2][1] * y + m[2][2] * z)
    }

    /// Runs `body(chunk, start, end)` over `count` items in `chunks` contiguous pieces on several threads.
    static func parallel(_ count: Int, chunks: Int = 8, _ body: @Sendable (Int, Int, Int) -> Void) {
        let size = (count + chunks - 1) / chunks
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            let start = chunk * size, end = min(count, start + size)
            if start < end { body(chunk, start, end) }
        }
    }

    /// `count` RGB values `f(i)` (Float64), computed in parallel (chunks never overlap).
    static func map3(_ count: Int, _ f: @Sendable (Int) -> (Double, Double, Double)) -> [Double] {
        var out = [Double](repeating: .nan, count: count * 3)
        out.withUnsafeMutableBufferPointer { buffer in
            let box = PortCheckUnchecked(value: buffer)
            parallel(count) { _, start, end in
                let p = box.value
                for i in start..<end {
                    let o = f(i)
                    p[i * 3] = o.0; p[i * 3 + 1] = o.1; p[i * 3 + 2] = o.2
                }
            }
        }
        return out
    }

    /// `count` RGB values `f(i)` (Float32), computed in parallel.
    static func map3Float(_ count: Int, _ f: @Sendable (Int) -> SIMD3<Float>) -> [Float] {
        var out = [Float](repeating: .nan, count: count * 3)
        out.withUnsafeMutableBufferPointer { buffer in
            let box = PortCheckUnchecked(value: buffer)
            parallel(count) { _, start, end in
                let p = box.value
                for i in start..<end {
                    let o = f(i)
                    p[i * 3] = o.x; p[i * 3 + 1] = o.y; p[i * 3 + 2] = o.z
                }
            }
        }
        return out
    }

    /// An RGBAf image (alpha 1) of `rows` rows from `first` of a Float32 RGB buffer.
    static func bandImage(_ rgb: [Float], width: Int, first: Int, rows: Int, colorSpace: CGColorSpace?) -> CIImage {
        var rgba = [Float](repeating: 1, count: width * rows * 4)
        for index in 0..<(width * rows) {
            let source = (first * width + index) * 3
            rgba[index * 4] = rgb[source]; rgba[index * 4 + 1] = rgb[source + 1]; rgba[index * 4 + 2] = rgb[source + 2]
        }
        let data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: rows), format: .RGBAf, colorSpace: colorSpace)
    }

    /// RGB Float32 of the rectangle `bounds` (Core Image coordinates) of `image`, rows from the top.
    static func renderRGB(_ image: CIImage, _ context: CIContext, bounds: CGRect, colorSpace: CGColorSpace?) -> [Float] {
        let width = Int(bounds.width), height = Int(bounds.height)
        var rgba = [Float](repeating: .nan, count: width * height * 4)
        rgba.withUnsafeMutableBytes { raw in
            context.render(image, toBitmap: raw.baseAddress!, rowBytes: width * 16, bounds: bounds, format: .RGBAf, colorSpace: colorSpace)
        }
        var rgb = [Float](repeating: 0, count: width * height * 3)
        for index in 0..<(width * height) {
            rgb[index * 3] = rgba[index * 4]; rgb[index * 3 + 1] = rgba[index * 4 + 1]; rgb[index * 3 + 2] = rgba[index * 4 + 2]
        }
        return rgb
    }

    /// A pointwise GPU operator run over a whole image in row bands, in each context: RGB Float32 per context name.
    static func pointwiseGPU(_ input: [Float], width: Int, height: Int, colorSpace: CGColorSpace?,
                             _ apply: (CIImage) throws -> CIImage) throws -> [String: [Float]] {
        var outputs: [String: [Float]] = [:]
        for (name, _) in contexts { outputs[name] = [Float](repeating: .nan, count: width * height * 3) }
        var first = 0
        while first < height {
            let rows = min(bandRows, height - first)
            let applied = try apply(bandImage(input, width: width, first: first, rows: rows, colorSpace: colorSpace))
            for (name, context) in contexts {
                let band = renderRGB(applied, context, bounds: CGRect(x: 0, y: 0, width: width, height: rows), colorSpace: colorSpace)
                outputs[name]!.replaceSubrange((first * width * 3)..<((first + rows) * width * 3), with: band)
            }
            first += rows
        }
        return outputs
    }

    static func nonFinite<T: BinaryFloatingPoint>(_ values: [T]) -> Int { values.reduce(0) { $0 + ($1.isFinite ? 0 : 1) } }

    /// FR-V3 counts on linear-ProPhoto pixels (ruling Q3): min < 0, Y ≤ 0 (the operator's luminance weights), non-finite,
    /// and the operator's own rule (``PresenceV2Operator/isOutsideLabDomain(proPhoto:)``).
    struct DomainCounts {
        var pixels = 0, minNegative = 0, yNotPositive = 0, nonFinite = 0, outside = 0
        mutating func add(_ p: Oklab.Vector) {
            pixels += 1
            let w = ProcessBump2Tables.Vibrance.luminanceWeights
            if !(p.x.isFinite && p.y.isFinite && p.z.isFinite) { nonFinite += 1 }
            if min(p.x, p.y, p.z) < 0 { minNegative += 1 }
            if !(p.x * w[0] + p.y * w[1] + p.z * w[2] > 0) { yNotPositive += 1 }
            if PresenceV2Operator.isOutsideLabDomain(proPhoto: p) { outside += 1 }
        }
        mutating func merge(_ other: DomainCounts) {
            pixels += other.pixels; minNegative += other.minNegative; yNotPositive += other.yNotPositive
            nonFinite += other.nonFinite; outside += other.outside
        }
        var json: [String: Any] {
            ["pixels": pixels, "minNegative": minNegative, "yNotPositive": yNotPositive, "nonFinite": nonFinite, "outsideLabDomain": outside,
             "shareOutside": pixels > 0 ? Double(outside) / Double(pixels) : 0]
        }
    }

    static func domainCounts(_ count: Int, _ pixel: @Sendable (Int) -> Oklab.Vector) -> DomainCounts {
        let chunks = 8
        var parts = [DomainCounts](repeating: DomainCounts(), count: chunks)
        parts.withUnsafeMutableBufferPointer { buffer in
            let box = PortCheckUnchecked(value: buffer)
            parallel(count, chunks: chunks) { chunk, start, end in
                var part = DomainCounts()
                for index in start..<end { part.add(pixel(index)) }
                box.value[chunk] = part
            }
        }
        return parts.reduce(into: DomainCounts()) { $0.merge($1) }
    }

    // MARK: FR-V1 (+ FR-V3 on its inputs)

    @Test("FR-V1: presence v2 (Vibrance > 0) on linear-ProPhoto baselines, CPU Float64 and trPresenceV2 in both contexts (gated: TR_ADR144_FR_VIB)",
          .enabled(if: vibrance != nil && photoImagingMetallib != nil))
    func presenceV2Baselines() throws {
        recordGatedRun("ADR144PortCheckTests.presenceV2Baselines")
        let dir = try #require(Self.vibrance), out = try Self.outFolder(dir)
        let kernels = try Self.kernels()
        try Self.writeJSON(["rec2020ToProPhoto": CurveV2Domain.rec2020ToProPhoto, "proPhotoToRec2020": CurveV2Domain.proPhotoToRec2020],
                           out.appending(path: "matrices.json"))
        let toRec = CurveV2Domain.proPhotoToRec2020, toPro = CurveV2Domain.rec2020ToProPhoto
        for baseline in try Self.list(try Self.manifest(dir)["baselines"]) {
            let id = try Self.string(baseline["id"])
            if FileManager.default.fileExists(atPath: Self.done(out, id).path) { continue }
            if Self.pastBudget { break }
            let width = try Self.int(baseline["width"]), height = try Self.int(baseline["height"]), count = width * height
            let lin = try Self.readFloats(dir.appending(path: try Self.string(baseline["file"])), count: count * 3)
            let rec = Self.map3(count) { i in Self.multiply(toRec, Double(lin[i * 3]), Double(lin[i * 3 + 1]), Double(lin[i * 3 + 2])) }
            let recFloat = rec.map { Float($0) }
            // FR-V3 (report-only): the lab-domain input, the product's Float64 round trip, the float32 input the GPU sees.
            let atLab = Self.domainCounts(count) { Oklab.Vector(Double(lin[$0 * 3]), Double(lin[$0 * 3 + 1]), Double(lin[$0 * 3 + 2])) }
            let atCPU = Self.domainCounts(count) { i in
                let p = Self.multiply(toPro, rec[i * 3], rec[i * 3 + 1], rec[i * 3 + 2]); return Oklab.Vector(p.0, p.1, p.2)
            }
            let atGPU = Self.domainCounts(count) { i in
                let p = Self.multiply(toPro, Double(recFloat[i * 3]), Double(recFloat[i * 3 + 1]), Double(recFloat[i * 3 + 2]))
                return Oklab.Vector(p.0, p.1, p.2)
            }
            var rowsReport: [[String: Any]] = []
            for row in try Self.list(baseline["rows"]) {
                let rowID = try Self.string(row["id"]), v = try Self.int(row["vibrance"])
                let values = try presenceV2Values(vibrance: v)
                #expect(values.version == 2 && v > 0)
                let op = PresenceV2Operator(values)
                let started = Date()
                let cpu = Self.map3(count) { i in
                    let o = op.apply(Oklab.Vector(rec[i * 3], rec[i * 3 + 1], rec[i * 3 + 2]))
                    return (o.x, o.y, o.z)
                }
                let cpuSeconds = Date().timeIntervalSince(started)
                let gpu = try Self.pointwiseGPU(recFloat, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020) {
                    try DevelopGraph.applyPresenceV2(values, to: $0, kernels: kernels)
                }
                try Self.write(cpu, out.appending(path: rowID + ".cpu.f64"))
                var report: [String: Any] = ["id": rowID, "vibrance": v, "cpuNonFinite": Self.nonFinite(cpu), "cpuSeconds": cpuSeconds]
                for (name, values) in gpu {
                    try Self.write(values, out.appending(path: rowID + "." + name + ".f32"))
                    report[name + "NonFinite"] = Self.nonFinite(values)
                }
                #expect(Self.nonFinite(cpu) == 0 && gpu.values.allSatisfy { Self.nonFinite($0) == 0 }, "\(rowID): non-finite output")
                rowsReport.append(report)
            }
            try Self.writeJSON(["id": id, "width": width, "height": height, "rows": rowsReport,
                                "domain": ["labInput": atLab.json, "productFloat64RoundTrip": atCPU.json, "gpuFloat32Input": atGPU.json]],
                               out.appending(path: id + ".product.json"))
            try Data("done\n".utf8).write(to: Self.done(out, id))
        }
    }

    // MARK: FR-V3 on real RAW files

    @Test("FR-V3 (report-only): ProPhoto min < 0 / Y ≤ 0 shares at the presence stage input of RAW files at default settings (gated: TR_ADR144_FR_V3)",
          .enabled(if: domain != nil && photoImagingMetallib != nil))
    func presenceStageDomain() throws {
        recordGatedRun("ADR144PortCheckTests.presenceStageDomain")
        let dir = try #require(Self.domain), out = try Self.outFolder(dir)
        let kernels = try Self.kernels()
        let provider = CIRAWFilterProvider(renderContext: Self.renderContext)
        let context = Self.renderContext.exportGraphContext
        let toPro = CurveV2Domain.rec2020ToProPhoto
        for raw in try Self.list(try Self.manifest(dir)["raws"]) {
            let id = try Self.string(raw["id"])
            if FileManager.default.fileExists(atPath: Self.done(out, id).path) { continue }
            if Self.pastBudget { break }
            let url = URL(fileURLWithPath: try Self.string(raw["path"]))
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let inspection = provider.inspect(handle)
            var report: [String: Any] = ["id": id, "decodable": inspection.decodability.isDecodable,
                                         "decoderVersion": inspection.readBackDecoderVersion, "decoderSelection": "providerDefault"]
            if inspection.decodability.isDecodable, inspection.readBackDecoderVersion == "8" {
                let config = try DecodeConfig(sourceHash: handle.sourceHash, inspection: inspection, decoderSelection: "providerDefault",
                                              osRawIdentity: OSRawIdentity.current, orientation: handle.orientation.rawValue)
                let decoded = try provider.orientedOutput(provider.configuredFilter(handle, config: config), orientation: handle.orientation, scale: 1)
                let staged = try DevelopGraph.apply(DevelopValues(), to: decoded, kernels: kernels, before: .presence)
                let extent = staged.extent
                let width = Int(extent.width), height = Int(extent.height)
                var total = DomainCounts()
                var first = 0
                while first < height {
                    let rows = min(Self.bandRows, height - first)
                    let bounds = CGRect(x: extent.minX, y: extent.maxY - CGFloat(first + rows), width: CGFloat(width), height: CGFloat(rows))
                    let rgb = Self.renderRGB(staged, context, bounds: bounds, colorSpace: WorkingSpaces.linearRec2020)
                    total.merge(Self.domainCounts(width * rows) { i in
                        let p = Self.multiply(toPro, Double(rgb[i * 3]), Double(rgb[i * 3 + 1]), Double(rgb[i * 3 + 2]))
                        return Oklab.Vector(p.0, p.1, p.2)
                    })
                    first += rows
                }
                report["width"] = width; report["height"] = height; report["counts"] = total.json
                report["builtInLensCorrection"] = config.builtInLensCorrection.map { $0 ? "on" : "off" } ?? "n/a"
                report["status"] = "RUN"
            } else {
                report["status"] = "NOT RUN (not decodable at decoder 8)"
            }
            try Self.writeJSON(report, out.appending(path: id + ".json"))
            try Data("done\n".utf8).write(to: Self.done(out, id))
        }
    }

    // MARK: FR-W (i)

    @Test("FR-W (i): T10 Whites/Blacks on linear-ProPhoto grids with a given anchor, CPU Float64 and trBasicToneT10 in both contexts (gated: TR_ADR144_FR_T10)",
          .enabled(if: t10 != nil && photoImagingMetallib != nil))
    func whitesBlacksGrids() throws {
        recordGatedRun("ADR144PortCheckTests.whitesBlacksGrids")
        let dir = try #require(Self.t10), out = try Self.outFolder(dir)
        let kernel = try #require(try Self.kernels().basicToneT10)
        try Self.writeJSON(["rec2020ToProPhoto": BasicToneT10.rec2020ToProPhoto, "proPhotoToRec2020": BasicToneT10.proPhotoToRec2020,
                            "proPhotoToXYZ50": BasicToneT10.proPhotoToXYZ50], out.appending(path: "matrices.json"))
        let toRec = BasicToneT10.proPhotoToRec2020
        for source in try Self.list(try Self.manifest(dir)["sources"]) {
            let id = try Self.string(source["id"])
            if FileManager.default.fileExists(atPath: Self.done(out, id).path) { continue }
            if Self.pastBudget { break }
            let width = try Self.int(source["width"]), height = try Self.int(source["height"]), count = width * height
            let anchor = try Self.double(source["anchor"])
            let x = try Self.readFloats(dir.appending(path: try Self.string(source["file"])), count: count * 3)
            let rec = Self.map3(count) { i in Self.multiply(toRec, Double(x[i * 3]), Double(x[i * 3 + 1]), Double(x[i * 3 + 2])) }
            let recFloat = rec.map { Float($0) }
            var rowsReport: [[String: Any]] = []
            for row in try Self.list(source["rows"]) {
                let rowID = try Self.string(row["id"]), whites = try Self.int(row["whites"]), blacks = try Self.int(row["blacks"])
                // `BasicToneT10.stage` with its offsets hoisted out of the pixel loop (they depend only on the control and value;
                // `stage` rebuilds them per pixel, which a debug build cannot afford on 3.6 MP x 48). The hoisted form is checked
                // bit for bit against `stage` itself on 4,096 pixels of every row below.
                let whitesOffsets = whites != 0 ? BasicToneT10.offsets(.whites, whites) : []
                let blacksOffsets = blacks != 0 ? BasicToneT10.offsets(.blacks, blacks) : []
                let hoisted: @Sendable (SIMD3<Double>) -> SIMD3<Double> = { rgb in
                    guard whites != 0 || blacks != 0 else { return rgb }
                    var x = BasicToneT10.apply(BasicToneT10.rec2020ToProPhoto, rgb)
                    if whites != 0 {
                        x = BasicToneT10.model(BasicToneT10.model(.whites, sign: whites), x, y: BasicToneT10.dot(BasicToneT10.yRow, x),
                                               anchor: anchor, offsets: whitesOffsets)
                    }
                    if blacks != 0 {
                        x = BasicToneT10.model(BasicToneT10.model(.blacks, sign: blacks), x, y: BasicToneT10.dot(BasicToneT10.yRow, x),
                                               anchor: 0, offsets: blacksOffsets)
                    }
                    return BasicToneT10.apply(BasicToneT10.proPhotoToRec2020, x)
                }
                let stage = Self.map3(count) { i in
                    let o = hoisted(SIMD3(rec[i * 3], rec[i * 3 + 1], rec[i * 3 + 2]))
                    return (o.x, o.y, o.z)
                }
                var stageMismatches = 0
                for k in 0..<4096 {
                    let i = (k &* 2_654_435_761 & 0x7fff_ffff) % count
                    let want = BasicToneT10.stage(SIMD3(rec[i * 3], rec[i * 3 + 1], rec[i * 3 + 2]), whites: whites, blacks: blacks, anchor: anchor)
                    if want.x.bitPattern != stage[i * 3].bitPattern || want.y.bitPattern != stage[i * 3 + 1].bitPattern
                        || want.z.bitPattern != stage[i * 3 + 2].bitPattern { stageMismatches += 1 }
                }
                #expect(stageMismatches == 0, "\(rowID): the hoisted stage differs from BasicToneT10.stage on \(stageMismatches) of 4096 pixels")
                // The lab-rounding CPU form (one control per row): reported by the harness, not a product path.
                var reference = [Float](repeating: .nan, count: count * 3)
                if (whites == 0) != (blacks == 0) {
                    let control: BasicToneT10.Control = whites != 0 ? .whites : .blacks
                    let amount = whites != 0 ? whites : blacks
                    let offsets = BasicToneT10.offsets(control, amount)
                    reference = Self.map3Float(count) { i in
                        BasicToneT10.reference(SIMD3(x[i * 3], x[i * 3 + 1], x[i * 3 + 2]), control: control, amount: amount,
                                               anchor: anchor, offsets: offsets)
                    }
                }
                let parameters = BasicToneT10.kernelParameters(whites: whites, blacks: blacks, anchor: anchor)
                let gpu = try Self.pointwiseGPU(recFloat, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020) {
                    try DevelopGraph.applyBasicToneT10Kernel(parameters, to: $0, kernel: kernel)
                }
                try Self.write(stage, out.appending(path: rowID + ".cpu.f64"))
                try Self.write(reference, out.appending(path: rowID + ".cpuref.f32"))
                var report: [String: Any] = ["id": rowID, "whites": whites, "blacks": blacks, "cpuNonFinite": Self.nonFinite(stage),
                                             "stageCheckMismatches": stageMismatches]
                for (name, values) in gpu {
                    try Self.write(values, out.appending(path: rowID + "." + name + ".f32"))
                    report[name + "NonFinite"] = Self.nonFinite(values)
                }
                #expect(Self.nonFinite(stage) == 0 && gpu.values.allSatisfy { Self.nonFinite($0) == 0 }, "\(rowID): non-finite output")
                rowsReport.append(report)
            }
            try Self.writeJSON(["id": id, "width": width, "height": height, "anchor": anchor, "rows": rowsReport],
                               out.appending(path: id + ".product.json"))
            try Data("done\n".utf8).write(to: Self.done(out, id))
        }
    }

    // MARK: FR-G (a): crops at their absolute place

    @Test("FR-G (a): grain v5 on 512x512 crops at their absolute frame place (mirror at the crop edges), CPU Float64 and GPU in both contexts (gated: TR_ADR144_FR_GRAIN)",
          .enabled(if: grain != nil && photoImagingMetallib != nil))
    func grainCrops() throws {
        recordGatedRun("ADR144PortCheckTests.grainCrops")
        let dir = try #require(Self.grain), out = try Self.outFolder(dir)
        let kernels = try Self.kernels()
        try #require(kernels.grainV5?.field != nil, "the compute library carries the grain v5 field kernels")
        try Self.writeJSON(["rec2020ToProPhoto": GrainOperatorV5.toProPhoto, "proPhotoToRec2020": GrainOperatorV5.fromProPhoto],
                           out.appending(path: "matrices.json"))
        let manifest = try Self.manifest(dir)
        var crops: [String: [String: Any]] = [:]
        for crop in try Self.list(manifest["crops"]) { crops[try Self.string(crop["id"])] = crop }
        var cache: (id: String, rec: [Double])?
        // `size` (crop edge, default 512) and `cpu` (default true): the black check's 256x256 synthetic frame, GPU only.
        let n = (manifest["size"] as? NSNumber)?.intValue ?? 512
        let withCPU = (manifest["cpu"] as? Bool) ?? true
        for row in try Self.list(manifest["rows"]) {
            let rowID = try Self.string(row["id"])
            if FileManager.default.fileExists(atPath: Self.done(out, rowID).path) { continue }
            if Self.pastBudget { break }
            let model = GrainV5Model(amount: try Self.int(row["A"]), size: try Self.int(row["S"]), roughness: try Self.int(row["R"]))
            let plan = model.plan
            var report: [[String: Any]] = []
            for cropID in try #require(row["crops"] as? [String]) {
                let crop = try #require(crops[cropID])
                if cache?.id != cropID {
                    let pro = try Self.readDoubles(dir.appending(path: try Self.string(crop["file"])), count: n * n * 3)
                    var rec = [Double](repeating: 0, count: n * n * 3)
                    for i in 0..<(n * n) {
                        let r = Self.multiply(GrainOperatorV5.fromProPhoto, pro[i * 3], pro[i * 3 + 1], pro[i * 3 + 2])
                        rec[i * 3] = r.0; rec[i * 3 + 1] = r.1; rec[i * 3 + 2] = r.2
                    }
                    cache = (cropID, rec)
                }
                let rec = cache!.rec
                let r = try Self.int(crop["r"]), c = try Self.int(crop["c"])
                let frame = EffectsFrame(sourceWidth: try Self.int(crop["W"]), sourceHeight: try Self.int(crop["H"]),
                                         frameX: Double(n * c), frameY: Double(n * r), frameWidth: Double(n), frameHeight: Double(n),
                                         outputWidth: n, outputHeight: n)
                // CPU Float64: blur-mix with the mirror at the crop (= output frame) edges, the field at absolute pixels, the gain.
                var cpu: [Double] = []
                if withCPU {
                    let mixed = GrainV5Blur.mix(rec, width: n, height: n, plan: plan)
                    let spec = GrainFieldSpec(seed: GrainSeed.lightroomLike, size: model.size, roughness: model.roughness, frame: frame, version: 5)
                    let field = GrainFieldV5.values(spec, plan: plan, x: 0, y: 0, width: n, height: n)
                    let operation = GrainOperatorV5(plan)
                    cpu = [Double](repeating: .nan, count: n * n * 3)
                    for i in 0..<(n * n) {
                        let o = operation.apply((mixed[i * 3], mixed[i * 3 + 1], mixed[i * 3 + 2]), unboundedField: field[i])
                        cpu[i * 3] = o.0; cpu[i * 3 + 1] = o.1; cpu[i * 3 + 2] = o.2
                    }
                }
                let image = Self.bandImage(rec.map { Float($0) }, width: n, first: 0, rows: n, colorSpace: nil)
                let applied = try DevelopGraph.applyGrainV5(model, seed: GrainSeed.lightroomLike, to: image, frame: frame, kernels: kernels)
                let stem = rowID + "__" + cropID
                if withCPU { try Self.write(cpu, out.appending(path: stem + ".cpu.f64")) }
                var entry: [String: Any] = ["crop": cropID, "cpuNonFinite": Self.nonFinite(cpu)]
                var finite = Self.nonFinite(cpu) == 0
                for (name, context) in Self.contexts {
                    let values = Self.renderRGB(applied, context, bounds: CGRect(x: 0, y: 0, width: n, height: n), colorSpace: nil)
                    try Self.write(values, out.appending(path: stem + "." + name + ".f32"))
                    entry[name + "NonFinite"] = Self.nonFinite(values)
                    finite = finite && Self.nonFinite(values) == 0
                }
                #expect(finite, "\(stem): non-finite output")
                report.append(entry)
            }
            try Self.writeJSON(["id": rowID, "crops": report, "blurHalo": model.blurHalo], out.appending(path: rowID + ".product.json"))
            try Data("done\n".utf8).write(to: Self.done(out, rowID))
        }
    }

    // MARK: FR-G T1/T2: crops with real-neighbour halos in the whole frame

    @Test("FR-G T1/T2: grain v5 on crop regions with real-neighbour halos in the whole frame (mirror only at the frame edges), GPU in both contexts (gated: TR_ADR144_FR_GRAIN_T)",
          .enabled(if: grainRegions != nil && photoImagingMetallib != nil))
    func grainRegionsInFrame() throws {
        recordGatedRun("ADR144PortCheckTests.grainRegionsInFrame")
        let dir = try #require(Self.grainRegions), out = try Self.outFolder(dir)
        let kernels = try Self.kernels()
        try #require(kernels.grainV5?.field != nil, "the compute library carries the grain v5 field kernels")
        try Self.writeJSON(["rec2020ToProPhoto": GrainOperatorV5.toProPhoto, "proPhotoToRec2020": GrainOperatorV5.fromProPhoto],
                           out.appending(path: "matrices.json"))
        let manifest = try Self.manifest(dir)
        var regions: [String: [String: Any]] = [:]
        for region in try Self.list(manifest["regions"]) { regions[try Self.string(region["id"])] = region }
        var cache: [String: [Float]] = [:]
        let n = 512
        for row in try Self.list(manifest["rows"]) {
            let rowID = try Self.string(row["id"])
            if FileManager.default.fileExists(atPath: Self.done(out, rowID).path) { continue }
            if Self.pastBudget { break }
            let model = GrainV5Model(amount: try Self.int(row["A"]), size: try Self.int(row["S"]), roughness: try Self.int(row["R"]))
            var report: [[String: Any]] = []
            for regionID in try #require(row["regions"] as? [String]) {
                let region = try #require(regions[regionID])
                let width = try Self.int(region["width"]), height = try Self.int(region["height"])
                let left = try Self.int(region["left"]), top = try Self.int(region["top"])
                let cropX = try Self.int(region["cropX"]), cropY = try Self.int(region["cropY"])
                if cache[regionID] == nil {
                    let pro = try Self.readDoubles(dir.appending(path: try Self.string(region["file"])), count: width * height * 3)
                    var rec = [Float](repeating: 0, count: width * height * 3)
                    for i in 0..<(width * height) {
                        let r = Self.multiply(GrainOperatorV5.fromProPhoto, pro[i * 3], pro[i * 3 + 1], pro[i * 3 + 2])
                        rec[i * 3] = Float(r.0); rec[i * 3 + 1] = Float(r.1); rec[i * 3 + 2] = Float(r.2)
                    }
                    cache[regionID] = rec
                }
                let frame = EffectsFrame.whole(imageWidth: try Self.int(region["W"]), imageHeight: try Self.int(region["H"]))
                    .at(originX: left, originY: top)
                let image = Self.bandImage(cache[regionID]!, width: width, first: 0, rows: height, colorSpace: nil)
                let applied = try DevelopGraph.applyGrainV5(model, seed: GrainSeed.lightroomLike, to: image, frame: frame, kernels: kernels)
                let bounds = CGRect(x: cropX - left, y: height - (cropY - top) - n, width: n, height: n)
                var entry: [String: Any] = ["region": regionID]
                for (name, context) in Self.contexts {
                    let values = Self.renderRGB(applied, context, bounds: bounds, colorSpace: nil)
                    try Self.write(values, out.appending(path: rowID + "__" + regionID + "." + name + ".f32"))
                    entry[name + "NonFinite"] = Self.nonFinite(values)
                    #expect(Self.nonFinite(values) == 0, "\(rowID) \(regionID) \(name): non-finite output")
                }
                report.append(entry)
            }
            try Self.writeJSON(["id": rowID, "regions": report, "blurHalo": model.blurHalo], out.appending(path: rowID + ".product.json"))
            try Data("done\n".utf8).write(to: Self.done(out, rowID))
        }
    }
}
