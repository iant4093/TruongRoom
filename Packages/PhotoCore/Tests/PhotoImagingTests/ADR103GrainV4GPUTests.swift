import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// ADR-103 follow-up: grain v4's field generated on the GPU (`trGrainV4*`) from absolute coordinates.
///
/// - GPU-EXACT: the GPU field equals its float32 CPU twin (``GrainFieldV4Float``) bit for bit, for identity, fit, a 60 %
///   crop, a +7.5° crop with turns and flips, regions at uneven origins, every size class (the high-pass sizes too);
/// - the CPU twin is the GPU's fallback (no compute library): the same bits;
/// - L-TILE (GPU field): the field image rendered whole, in bands and in odd tiles holds the same bits;
/// - the twin against the Float64 definition (and so the oracle, which agrees with that to 1e-15): float32 rounding only;
/// - the lattice values are exact in float32.
@Suite("ADR-103 GPU field: grain v4 generated per region on the GPU (GPU-EXACT, fallback, L-TILE, twin vs Float64)", .serialized)
struct ADR103GrainV4GPUTests {
    static let seed = GrainSeed.lightroomLike

    static func renderField(_ image: CIImage, width: Int, height: Int, bounds: CGRect? = nil) -> [Float] {
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        var out = [Float](repeating: .nan, count: width * height * 4)
        out.withUnsafeMutableBytes { raw in
            context.render(image, toBitmap: raw.baseAddress!, rowBytes: width * 16, bounds: bounds ?? image.extent, format: .RGBAf, colorSpace: nil)
        }
        return stride(from: 0, to: out.count, by: 4).map { out[$0] }
    }

    static func image(width: Int, height: Int, minX: Int = 0, minY: Int = 0) -> CIImage {
        CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2)).cropped(to: CGRect(x: minX, y: minY, width: width, height: height))
    }

    static let cases: [(name: String, frame: EffectsFrame, size: Int, roughness: Int)] = [
        ("identity full region", EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, outputWidth: 6960, outputHeight: 4640, originX: 1003, originY: 707), 25, 50),
        ("identity full region, Size 0", EffectsFrame(sourceWidth: 6960, sourceHeight: 4640, outputWidth: 6960, outputHeight: 4640, originX: 17, originY: 4321), 0, 50),
        ("identity fit, Size 10", EffectsFrame.whole(imageWidth: 2560, imageHeight: 1707, sourceWidth: 6960, sourceHeight: 4640).at(originX: 311, originY: 97), 10, 38),
        ("60% crop full, Size 100", ADR103GrainV4Tests.centredCrop(originX: 1500, originY: 900), 100, 100),
        ("60% crop fit, Size 17", ADR103GrainV4Tests.centredCrop(scale: 0.368, originX: 40, originY: 13), 17, 0),
        ("+7.5° full, 1 turn + flip, Size 24", ADR103GrainV4Tests.angledFrame(turns: 1, flip: true, originX: 2000, originY: 3001), 24, 75),
        ("+7.5° fit, 3 turns, Size 60", ADR103GrainV4Tests.angledFrame(turns: 3, scale: 0.368, originX: 131, originY: 517), 60, 25),
        ("+7.5° half, flip, Size 0", ADR103GrainV4Tests.angledFrame(flip: true, scale: 0.5, originX: 700, originY: 300), 0, 100),
        ("identity 0.27, Size 100", EffectsFrame.whole(imageWidth: 1879, imageHeight: 1253, sourceWidth: 6960, sourceHeight: 4640).at(originX: 50, originY: 70), 100, 100),
        ("thumbnail 0.12 (lattice hashed in place), Size 25", EffectsFrame.whole(imageWidth: 835, imageHeight: 557, sourceWidth: 6960, sourceHeight: 4640).at(originX: 400, originY: 300), 25, 50),
        ("thumbnail 0.12, 1 turn, Size 0", ADR103GrainV4Tests.angledFrame(turns: 1, scale: 0.12, originX: 100, originY: 200), 0, 50),
    ]

    @Test("GPU-EXACT: the GPU field equals its float32 CPU twin bit for bit in every case; the fallback (no GPU kernels) gives the same bits",
          .enabled(if: photoImagingMetallib != nil))
    func gpuEqualsTwin() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        try #require(kernels.grainFieldV4 != nil, "the compute library carries the grain kernels")
        let width = 301, height = 203
        var report: [[String: Any]] = []
        for entry in Self.cases {
            let spec = GrainFieldSpec(seed: Self.seed, size: entry.size, roughness: entry.roughness, frame: entry.frame, version: 4)
            let extent = CGRect(x: 0, y: 0, width: width, height: height)
            let before = GrainFieldV4Processor.regions.withLock { $0 }
            let gpu = Self.renderField(try DevelopGraph.grainFieldImageV4(spec, extent: extent, frame: entry.frame, kernels: kernels), width: width, height: height)
            let after = GrainFieldV4Processor.regions.withLock { $0 }
            #expect(after.gpu > before.gpu && after.cpu == before.cpu, "\(entry.name): the field was generated on the GPU")
            let twin = GrainFieldV4Float.values(spec, x: entry.frame.originX, y: entry.frame.originY, width: width, height: height)
            let differing = zip(gpu, twin).filter { $0.bitPattern != $1.bitPattern }.count
            #expect(differing == 0, "\(entry.name): \(differing) of \(twin.count) values differ")
            let cpuBefore = GrainFieldV4Processor.regions.withLock { $0.cpu }
            let fallback = Self.renderField(try DevelopGraph.grainFieldImageV4(spec, extent: extent, frame: entry.frame, kernels: nil), width: width, height: height)
            #expect(GrainFieldV4Processor.regions.withLock { $0.cpu } > cpuBefore, "\(entry.name): the fallback ran on the CPU")
            #expect(fallback.map(\.bitPattern) == twin.map(\.bitPattern), "\(entry.name): the CPU fallback")
            // A handful of pixels against the twin's own pixel definition (the twin's bands equal it).
            for (i, j) in [(0, 0), (300, 202), (17, 150), (151, 3)] {
                #expect(twin[j * width + i].bitPattern == GrainFieldV4Float.value(spec, x: entry.frame.originX + i, y: entry.frame.originY + j).bitPattern,
                        "\(entry.name) (\(i), \(j))")
            }
            report.append(["case": entry.name, "values": twin.count, "differing": differing])
        }
        writeS15Evidence("ADR103-GPU-EXACT.json", ["cases": report])
    }

    @Test("L-TILE (GPU field): the field image rendered whole equals 512-row bands and 97×61 tiles bit for bit, at an image extent that is not at the origin",
          .enabled(if: photoImagingMetallib != nil))
    func gpuFieldTiles() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let width = 640, height = 1100, minX = 37, minY = -19
        for entry in [Self.cases[0], Self.cases[2], Self.cases[5]] {
            let spec = GrainFieldSpec(seed: Self.seed, size: entry.size, roughness: entry.roughness, frame: entry.frame, version: 4)
            let extent = CGRect(x: minX, y: minY, width: width, height: height)
            let field = try DevelopGraph.grainFieldImageV4(spec, extent: extent, frame: entry.frame, kernels: kernels)
            let whole = Self.renderField(field, width: width, height: height)
            func tiled(_ rows: Int, _ columns: Int) -> [Float] {
                var out = [Float](repeating: .nan, count: width * height)
                var top = 0
                while top < height {
                    let tileHeight = min(rows, height - top)
                    var left = 0
                    while left < width {
                        let tileWidth = min(columns, width - left)
                        let bounds = CGRect(x: minX + left, y: minY + height - top - tileHeight, width: tileWidth, height: tileHeight)
                        let tile = Self.renderField(field, width: tileWidth, height: tileHeight, bounds: bounds)
                        for row in 0..<tileHeight { for column in 0..<tileWidth { out[(top + row) * width + left + column] = tile[row * tileWidth + column] } }
                        left += tileWidth
                    }
                    top += tileHeight
                }
                return out
            }
            #expect(tiled(512, width).map(\.bitPattern) == whole.map(\.bitPattern), "\(entry.name): bands")
            #expect(tiled(61, 97).map(\.bitPattern) == whole.map(\.bitPattern), "\(entry.name): tiles")
            let twin = GrainFieldV4Float.values(spec, x: entry.frame.originX, y: entry.frame.originY, width: width, height: height)
            #expect(whole.map(\.bitPattern) == twin.map(\.bitPattern), "\(entry.name): the twin")
        }
    }

    @Test("The float32 twin differs from the Float64 definition by float32 rounding only (≤ 5e-5 in F); the lattice values are exact in float32")
    func twinAgainstFloat64() throws {
        var worst = 0.0, compared = 0
        for entry in Self.cases {
            let spec = GrainFieldSpec(seed: Self.seed, size: entry.size, roughness: entry.roughness, frame: entry.frame, version: 4)
            let twin = GrainFieldV4Float.values(spec, x: entry.frame.originX, y: entry.frame.originY, width: 64, height: 48)
            for j in 0..<48 {
                for i in 0..<64 {
                    let reference = GrainFieldV4.unbounded(spec, x: entry.frame.originX + i, y: entry.frame.originY + j)
                    worst = max(worst, abs(Double(twin[j * 64 + i]) - reference))
                    compared += 1
                }
            }
        }
        #expect(worst <= 5e-5, "worst \(worst)")
        var hash: UInt32 = 0x1234_5678, inexact = 0
        for index in 0..<200_000 {
            hash = SeededNoise.pcg(hash &+ UInt32(index))
            if Double(GrainFieldV4Float.latticeValue(hash, qy: index - 100_000)) != SeededNoise.value(hash, qy: index - 100_000) { inexact += 1 }
        }
        #expect(inexact == 0, "\(inexact) lattice values are not exact in float32")
        writeS15Evidence("ADR103-twin-vs-float64.json", ["compared": compared, "worstAbsoluteF": worst, "tolerance": 5e-5])
    }
}
