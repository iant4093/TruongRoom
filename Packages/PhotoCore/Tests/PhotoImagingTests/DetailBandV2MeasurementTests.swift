import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

// MARK: - The cost lines of ADR-095.4 (lease measurement entry point)

/// `Scripts/test-unit.sh --detailband-cost` (and the kernel library).
let detailBandCostEnabled = ProcessInfo.processInfo.environment["TR_DETAILBAND_COST"] == "1" && photoImagingMetallib != nil
/// `Scripts/test-unit.sh --detailband-shortcut <n,...>`: the coarse-start depths to compare.
let detailBandShortcutDepths: [Int]? = ProcessInfo.processInfo.environment["TR_DETAILBAND_SHORTCUT"].flatMap { text in
    let values = text.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { $0 >= 1 }
    return values.isEmpty ? nil : values
}

/// **ADR-095.4 cost lines** (predeclared in the E-DB card-2 file, sha256 ccdb0187…af22; never
/// adjusted here): the v2 operator with both controls on (Texture +50 and Clarity +50, the gated
/// Texture path), on a quiet host (ADR-081/088):
/// - **fit** 2560×1707 in Develop's half-float graph context: p95 ≤ 20 ms;
/// - **full** 6960×4640 in the export's float32 graph context: p95 ≤ 400 ms, rendered whole (the
///   settled fit refinement) **and** in the export's 64-aligned 512-row bands (both must pass);
/// - **transient memory** at full resolution ≤ 512 MiB beyond the input and output surfaces (the
///   peak Metal allocation above the baseline, and the peak process footprint above it, both).
///
/// The test only **records** each line as PASS or FAIL (stdout and the evidence JSON); it never
/// fails on a miss (a miss is "SELECTED, COST-BLOCKED" for the orchestrator) and nothing here can
/// loosen a line. It runs only with `TR_DETAILBAND_COST=1` (`Scripts/test-unit.sh --detailband-cost`,
/// one heavy job under the lease). `TR_DETAILBAND_COST_SHORTCUT=<levels>` also times the coarse
/// start at that depth, reported separately (selectable only after `DetailBandV2ShortcutTests`
/// PASS and an orchestrator decision).
@Suite("detailBand v2: ADR-095.4 cost lines (fit 20 ms, full 400 ms, 512 MiB): measurement entry point", .serialized,
       .enabled(if: detailBandCostEnabled))
struct DetailBandV2CostTests {
    static let shortcutLevels = ProcessInfo.processInfo.environment["TR_DETAILBAND_COST_SHORTCUT"].flatMap { Int($0) }

    /// The predeclared lines (ADR-095.4), copied, never adjusted.
    static let fitLineMilliseconds = 20.0
    static let fullLineMilliseconds = 400.0
    static let transientLineBytes = 512 * 1024 * 1024
    static let fitRepetitions = 40
    static let fullRepetitions = 15
    static let warmUp = 3

    /// Samples the Metal allocation and the process footprint every millisecond while it runs.
    final class PeakSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var running = true
        private var peakDevice = 0
        private var peakFootprint = 0
        private let device: any MTLDevice
        private var thread: Thread?

        init(device: any MTLDevice) {
            self.device = device
        }

        func start() {
            let thread = Thread { [self] in
                while true {
                    let device = self.device.currentAllocatedSize, footprint = MetalRenderContext.physicalFootprint()
                    lock.lock()
                    peakDevice = max(peakDevice, device)
                    peakFootprint = max(peakFootprint, footprint)
                    let go = running
                    lock.unlock()
                    if !go { return }
                    usleep(1000)
                }
            }
            self.thread = thread
            thread.start()
        }

        func stop() -> (device: Int, footprint: Int) {
            lock.lock()
            running = false
            let result = (peakDevice, peakFootprint)
            lock.unlock()
            usleep(5000)
            return result
        }
    }

    /// A synthetic working surface (noise over a gradient, 0.02…0.7 linear), materialized into a
    /// private texture of the context's working format, read top-down as the engine does.
    static func surface(width: Int, height: Int, half: Bool, context: MetalRenderContext) throws -> (image: CIImage, texture: any MTLTexture) {
        let noise = CIFilter(name: "CIRandomGenerator")!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.3, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.3, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.3, w: 0), "inputBiasVector": CIVector(x: 0.02, y: 0.02, z: 0.02, w: 0),
            ])
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: CGFloat(width), y: CGFloat(height)),
            "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0), "inputColor1": CIColor(red: 0.4, green: 0.35, blue: 0.3, alpha: 0),
        ])!.outputImage!.cropped(to: noise.extent)
        let image = gradient.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: noise])
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: half ? .rgba16Float : .rgba32Float, width: width, height: height,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        let texture = try #require(context.device.makeTexture(descriptor: descriptor))
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = WorkingSpaces.linearRec2020
        _ = try context.exportGraphContext.startTask(toRender: image, to: destination).waitUntilCompleted()
        return (context.topDownImage(texture), texture)
    }

    static func outputTexture(width: Int, height: Int, half: Bool, context: MetalRenderContext) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: half ? .rgba16Float : .rgba32Float, width: width, height: height,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        return try #require(context.device.makeTexture(descriptor: descriptor))
    }

    /// Nearest-rank p95.
    static func p95(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[max(0, Int((0.95 * Double(sorted.count)).rounded(.up)) - 1)]
    }

    /// One timed render of `image` into `output` (whole, or in 512-row bands), wall clock from
    /// the first task's start to the last task's completion.
    static func time(_ image: CIImage, into output: any MTLTexture, context: CIContext, bands: Bool) throws -> Double {
        let height = output.height
        let started = MetalRenderContext.now()
        var top = 0
        var tasks: [CIRenderTask] = []
        repeat {
            let rows = bands ? min(ExportLimits.bandRows, height - top) : height
            let destination = CIRenderDestination(mtlTexture: output, commandBuffer: nil)
            destination.colorSpace = WorkingSpaces.linearRec2020
            // Top-down rows [top, top + rows) are Core Image y [height − top − rows, height − top).
            let rect = CGRect(x: 0, y: height - top - rows, width: output.width, height: rows)
            tasks.append(try context.startTask(toRender: image, from: rect, to: destination, at: rect.origin))
            top += rows
            if bands { _ = try tasks.last!.waitUntilCompleted() }
        } while top < height
        for task in tasks { _ = try task.waitUntilCompleted() }
        return (MetalRenderContext.now() - started) * 1000
    }

    struct Line {
        let name: String
        let p95: Double
        let baselineP95: Double
        let line: Double
        var verdict: String { p95 <= line ? "PASS" : "FAIL" }
    }

    @Test("ADR-095.4 cost lines measured (both controls on): fit p95 against 20 ms, full p95 against 400 ms (whole and 512-row bands), transient against 512 MiB; recorded PASS/FAIL, never asserted")
    func costLines() throws {
        recordGatedRun("DBV2-cost")  // B1-A review item 13: Scripts/test-unit.sh reports this test NOT RUN without the marker
        let kernels = try S13DetailOperatorTests.kernels()
        let context = S04ExposureAndKernelTests.renderContext
        let values = try DetailBandValues(texture: 50, clarity: 50, version: 2)
        var evaluations: [(String, DetailBandPyramidOperator.Evaluation)] = [("exact", .exact)]
        if let levels = Self.shortcutLevels { evaluations.append(("coarseStart\(levels) (shortcut; not selectable before equivalence PASS)", .coarseStart(levels: levels))) }
        var load = [Double](repeating: 0, count: 3)
        _ = getloadavg(&load, 3)
        var report: [String: Any] = [
            "lines": ["fitMilliseconds": Self.fitLineMilliseconds, "fullMilliseconds": Self.fullLineMilliseconds, "transientMiB": 512],
            "source": "ADR-095.4 (predeclared, E-DB card 2 ccdb0187…af22)", "values": "texture +50, clarity +50 (version 2)",
            "host": ["loadAverage": load, "thermalState": ProcessInfo.processInfo.thermalState.rawValue,
                     "activeProcessors": ProcessInfo.processInfo.activeProcessorCount, "device": context.device.name],
            "note": "quiet host required (ADR-081/088); a reading under load is indicative only",
        ]
        var lines: [Line] = []
        for (label, evaluation) in evaluations {
            // Fit: Develop's half-float graph context.
            let fit = try Self.surface(width: 2560, height: 1707, half: true, context: context)
            let fitOut = try Self.outputTexture(width: 2560, height: 1707, half: true, context: context)
            let fitLocal = LocalFilterContext(frame: LocalFilterFrame(scale: 2560.0 / 6960.0, extent: fit.image.extent))
            let fitImage = try DevelopGraph.applyDetailBandV2(values, to: fit.image, local: fitLocal, kernels: kernels, evaluation: evaluation)
            var fitTimes: [Double] = [], fitBaseline: [Double] = []
            for index in 0..<(Self.warmUp + Self.fitRepetitions) {
                let t = try Self.time(fitImage, into: fitOut, context: context.graphContext, bands: false)
                let b = try Self.time(fit.image, into: fitOut, context: context.graphContext, bands: false)
                if index >= Self.warmUp { fitTimes.append(t); fitBaseline.append(b) }
            }
            lines.append(Line(name: "\(label) fit 2560×1707 (half)", p95: Self.p95(fitTimes), baselineP95: Self.p95(fitBaseline),
                              line: Self.fitLineMilliseconds))
            // Full: the export's float32 graph context, whole and in bands; memory sampled throughout.
            let full = try Self.surface(width: 6960, height: 4640, half: false, context: context)
            let fullOut = try Self.outputTexture(width: 6960, height: 4640, half: false, context: context)
            let fullLocal = LocalFilterContext(frame: LocalFilterFrame(scale: 1, extent: full.image.extent))
            let fullImage = try DevelopGraph.applyDetailBandV2(values, to: full.image, local: fullLocal, kernels: kernels, evaluation: evaluation)
            _ = try Self.time(full.image, into: fullOut, context: context.exportGraphContext, bands: false)
            let baselineDevice = context.device.currentAllocatedSize, baselineFootprint = MetalRenderContext.physicalFootprint()
            let sampler = PeakSampler(device: context.device)
            sampler.start()
            var wholeTimes: [Double] = [], bandTimes: [Double] = [], fullBaseline: [Double] = []
            for index in 0..<(Self.warmUp + Self.fullRepetitions) {
                let whole = try Self.time(fullImage, into: fullOut, context: context.exportGraphContext, bands: false)
                let banded = try Self.time(fullImage, into: fullOut, context: context.exportGraphContext, bands: true)
                let b = try Self.time(full.image, into: fullOut, context: context.exportGraphContext, bands: false)
                if index >= Self.warmUp { wholeTimes.append(whole); bandTimes.append(banded); fullBaseline.append(b) }
            }
            let peaks = sampler.stop()
            lines.append(Line(name: "\(label) full 6960×4640 whole (float32)", p95: Self.p95(wholeTimes), baselineP95: Self.p95(fullBaseline),
                              line: Self.fullLineMilliseconds))
            lines.append(Line(name: "\(label) full 6960×4640 512-row bands (float32)", p95: Self.p95(bandTimes), baselineP95: Self.p95(fullBaseline),
                              line: Self.fullLineMilliseconds))
            let deviceTransient = max(0, peaks.device - baselineDevice), footprintTransient = max(0, peaks.footprint - baselineFootprint)
            let memoryVerdict = deviceTransient <= Self.transientLineBytes && footprintTransient <= Self.transientLineBytes ? "PASS" : "FAIL"
            let operation = DetailBandPyramidOperator(values, renderLongEdge: 6960)
            report[label] = [
                "fitMilliseconds": fitTimes, "fullWholeMilliseconds": wholeTimes, "fullBandMilliseconds": bandTimes,
                "transientDeviceBytes": deviceTransient, "transientFootprintBytes": footprintTransient, "transientVerdict": memoryVerdict,
                "dependencyRadius": DetailBandPyramid.dependencyRadius(renderLongEdge: 6960), "levelsAt6960": operation.levels,
                "levelsAt2560": DetailBandPyramidOperator(values, renderLongEdge: 2560).levels,
            ] as [String: Any]
            print("DETAILBAND-V2-COST \(label) transient (Metal \(deviceTransient / 1_048_576) MiB, footprint \(footprintTransient / 1_048_576) MiB) "
                  + "against 512 MiB: \(memoryVerdict)")
            _ = full.texture
            _ = fit.texture
        }
        for line in lines {
            print(String(format: "DETAILBAND-V2-COST %@: p95 %.2f ms (input-only render p95 %.2f ms) against %.0f ms: %@", line.name, line.p95,
                         line.baselineP95, line.line, line.verdict))
        }
        report["verdicts"] = lines.map { ["name": $0.name, "p95Milliseconds": $0.p95, "baselineP95Milliseconds": $0.baselineP95,
                                          "lineMilliseconds": $0.line, "verdict": $0.verdict] as [String: Any] }
        writeS14Evidence("v2-cost-ADR-095.4.json", report)
        #expect(lines.allSatisfy { $0.p95.isFinite && $0.p95 > 0 }, "every line was measured")
    }
}

// MARK: - The shortcut against the exact reference (ADR-095.4 equivalence lines)

/// **ADR-095.4 equivalence** of the coarse-start shortcut: it may replace the exact sum only if
/// max |ΔL_shortcut − ΔL_exact| ≤ 0.005 EV on every B1–B3 fixture (Float64 CPU, both
/// resolutions) **and** B4 ΔE00 p99 ≤ 0.5 between the two on the five B4 files (real R7 files: run
/// by the lab or the lease, NOT RUN here). Fixtures (card 1's, as far as a CPU test reaches): B1
/// steps of {0.1, 0.25, 0.5, 1, 2, 4.5} EV at centres {0, +1.5, −3} EV, 1D (full rows) and 2D
/// corners (±256 full px around the corner, ±96 fit px), and discs of 0.5/2/8 % of the long edge
/// (+2 on −1 EV; their bounding box ± 128 full px); B2 the −8…+4 EV ramp with σ 0.02 EV noise (the
/// central 64 rows); B3 the nine sinusoids. Fit = the area-weighted downsample of full.
/// Settings: Texture +100 and −100, Clarity +100 and −100, both +100.
///
/// **B4 is a lease job, not optional:** it needs the five public R7 files of card 1's B4 table (the
/// card-2 and `q06-e-db-step0` inputs): the private feasibility lab
/// `pb-canon_eos_r7_12.cr3` (sha256 d6cacccad59e…2947), `_29` (afe41af4b3e7…50b0), `_16` (f9849f0792de…3037),
/// `_15` (13246380404713…da30) and `_14` (74cf57f57d97…1941), hashed before and after (card 1's predeclared table).
/// Each file at full resolution, exact against shortcut, both renders area-downsampled to fit (operator-only,
/// ADR-062.1), Clarity +50 and Texture +50: ΔE00 p99 ≤ 0.5 between the two. Until that runs, a depth that passes
/// here is "B1–B3 PASS, B4 NOT RUN" and stays unselectable.
///
/// Opt-in (`TR_DETAILBAND_SHORTCUT=<levels,...>`, `Scripts/test-unit.sh --detailband-shortcut 1,2,3`;
/// heavy CPU, one job under the lease). It records PASS/FAIL per depth and asserts nothing about the
/// verdict: the switch (`DevelopGraph.detailBandEvaluation`) stays `.exact` unless a depth passes
/// and the orchestrator accepts it.
@Suite("detailBand v2: the coarse-start shortcut against the exact reference (ADR-095.4 equivalence lines)", .serialized,
       .enabled(if: detailBandShortcutDepths != nil))
struct DetailBandV2ShortcutTests {
    static let depths = detailBandShortcutDepths
    static let line = 0.005
    static let fullWidth = 6960, fullHeight = 4640, fitWidth = 2560, fitHeight = 1707

    /// Area weights of a resample from `source` to `target` pixels (each target pixel averages the
    /// source interval it covers, partial pixels by their overlap).
    static func areaWeights(source: Int, target: Int) -> [[(index: Int, weight: Double)]] {
        let scale = Double(source) / Double(target)
        return (0..<target).map { i in
            let a = Double(i) * scale, b = Double(i + 1) * scale
            var out: [(Int, Double)] = []
            var k = Int(a.rounded(.down))
            while Double(k) < b, k < source {
                let overlap = min(b, Double(k + 1)) - max(a, Double(k))
                if overlap > 0 { out.append((k, overlap / scale)) }
                k += 1
            }
            return out
        }
    }

    /// A fit window (rows × columns, fit pixel indices) of the area downsample of a full-resolution
    /// luminance field `y(x, y)` (full pixel indices).
    static func fitWindow(rows: Range<Int>, columns: Range<Int>, field: (Int, Int) -> Double) -> [Double] {
        let wx = areaWeights(source: fullWidth, target: fitWidth), wy = areaWeights(source: fullHeight, target: fitHeight)
        var out: [Double] = []
        out.reserveCapacity(rows.count * columns.count)
        for row in rows {
            for column in columns {
                var total = 0.0
                for (sy, ay) in wy[row] { for (sx, ax) in wx[column] { total += ay * ax * field(sx, sy) } }
                out.append(total)
            }
        }
        return out
    }

    static func log(_ y: Double) -> Double { BasicToneCurve.logLuminance(y) }
    static func linear(_ level: Double) -> Double { 0.18 * exp2(level) }

    /// One fixture: a window of L, its placement in a frame, and the rows to compare.
    struct Fixture {
        let name: String
        let plane: [Double]
        let width: Int
        let height: Int
        let placement: DetailBandOperator.Placement
        let renderLongEdge: Int
        let rows: Range<Int>
        let columns: Range<Int>
    }

    static func fixtures() -> [Fixture] {
        var out: [Fixture] = []
        let edgeX = 3483, edgeY = 2323
        let margin = { (edge: Int) in DetailBandPyramid.dependencyRadius(renderLongEdge: edge) }
        // B1 1D steps (full rows; the fit row is the area downsample).
        for height in [0.1, 0.25, 0.5, 1, 2, 4.5] {
            for centre in [0.0, 1.5, -3] {
                let lo = linear(centre - height / 2), hi = linear(centre + height / 2)
                let full = (0..<fullWidth).map { log($0 < edgeX ? lo : hi) }
                out.append(Fixture(name: "B1 1D step \(height) at \(centre) full", plane: full, width: fullWidth, height: 1,
                                   placement: .init(frameWidth: fullWidth, frameHeight: 1), renderLongEdge: fullWidth, rows: 0..<1, columns: 0..<fullWidth))
                let fit = fitWindow(rows: 0..<1, columns: 0..<fitWidth) { x, _ in x < edgeX ? lo : hi }.map(log)
                out.append(Fixture(name: "B1 1D step \(height) at \(centre) fit", plane: fit, width: fitWidth, height: 1,
                                   placement: .init(frameWidth: fitWidth, frameHeight: 1), renderLongEdge: fitWidth, rows: 0..<1, columns: 0..<fitWidth))
                guard height >= 1 else { continue }
                // 2D corner: high where x ≥ 3483 and y ≥ 2323.
                let field = { (x: Int, y: Int) in x >= edgeX && y >= edgeY ? hi : lo }
                for (isFull, half) in [(true, 256), (false, 96)] {
                    let edge = isFull ? fullWidth : fitWidth
                    let cx = isFull ? edgeX : Int(Double(edgeX) * Double(fitWidth) / Double(fullWidth))
                    let cy = isFull ? edgeY : Int(Double(edgeY) * Double(fitHeight) / Double(fullHeight))
                    let (fw, fh) = isFull ? (fullWidth, fullHeight) : (fitWidth, fitHeight)
                    let x0 = max(0, cx - half - margin(edge)), x1 = min(fw, cx + half + margin(edge))
                    let y0 = max(0, cy - half - margin(edge)), y1 = min(fh, cy + half + margin(edge))
                    let plane = isFull
                        ? (y0..<y1).flatMap { y in (x0..<x1).map { x in log(field(x, y)) } }
                        : fitWindow(rows: y0..<y1, columns: x0..<x1, field: field).map(log)
                    out.append(Fixture(name: "B1 2D corner \(height) at \(centre) \(isFull ? "full" : "fit")", plane: plane, width: x1 - x0,
                                       height: y1 - y0, placement: .init(frameWidth: fw, frameHeight: fh, originX: x0, originY: y0),
                                       renderLongEdge: edge, rows: (cy - half - y0)..<(cy + half - y0), columns: (cx - half - x0)..<(cx + half - x0)))
                }
            }
        }
        // B1 discs: +2 EV inside on −1 EV, diameters 0.5/2/8 % of the long edge, centre (3483.5, 2323.5).
        for fraction in [0.005, 0.02, 0.08] {
            let radius = fraction * Double(fullWidth) / 2
            let field = { (x: Int, y: Int) -> Double in
                let dx = Double(x) + 0.5 - 3483.5, dy = Double(y) + 0.5 - 2323.5
                return dx * dx + dy * dy <= radius * radius ? linear(2) : linear(-1)
            }
            for isFull in [true, false] {
                let edge = isFull ? fullWidth : fitWidth
                let scale = isFull ? 1.0 : Double(fitWidth) / Double(fullWidth)
                let (fw, fh) = isFull ? (fullWidth, fullHeight) : (fitWidth, fitHeight)
                let half = Int((radius + 128) * scale) + 1
                let cx = Int(3483.5 * scale), cy = Int(2323.5 * scale)
                let x0 = max(0, cx - half - margin(edge)), x1 = min(fw, cx + half + margin(edge))
                let y0 = max(0, cy - half - margin(edge)), y1 = min(fh, cy + half + margin(edge))
                let plane = isFull
                    ? (y0..<y1).flatMap { y in (x0..<x1).map { x in log(field(x, y)) } }
                    : fitWindow(rows: y0..<y1, columns: x0..<x1, field: field).map(log)
                out.append(Fixture(name: "B1 disc \(fraction) \(isFull ? "full" : "fit")", plane: plane, width: x1 - x0, height: y1 - y0,
                                   placement: .init(frameWidth: fw, frameHeight: fh, originX: x0, originY: y0), renderLongEdge: edge,
                                   rows: (cy - half - y0)..<(cy + half - y0), columns: (cx - half - x0)..<(cx + half - x0)))
            }
        }
        // B2: the noisy ramp, the central 64 rows (full; fit by area downsampling).
        func noise(_ x: Int, _ y: Int) -> Double {
            var state = UInt64(20_261_017) ^ UInt64(y * fullWidth + x)
            func next() -> Double {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return (Double((z ^ (z >> 31)) >> 11) + 0.5) / 9_007_199_254_740_992
            }
            return (-2 * Foundation.log(next())).squareRoot() * cos(2 * Double.pi * next())
        }
        let ramp = { (x: Int, y: Int) -> Double in linear(-8 + 12 * (Double(x) + 0.5) / Double(fullWidth) + 0.02 * noise(x, y)) }
        for isFull in [true, false] {
            let edge = isFull ? fullWidth : fitWidth
            let (fw, fh) = isFull ? (fullWidth, fullHeight) : (fitWidth, fitHeight)
            let cy = fh / 2, half = 32
            let y0 = cy - half - margin(edge), y1 = cy + half + margin(edge)
            let plane = isFull ? (y0..<y1).flatMap { y in (0..<fw).map { x in log(ramp(x, y)) } }
                : fitWindow(rows: y0..<y1, columns: 0..<fw, field: ramp).map(log)
            out.append(Fixture(name: "B2 noisy ramp \(isFull ? "full" : "fit")", plane: plane, width: fw, height: y1 - y0,
                               placement: .init(frameWidth: fw, frameHeight: fh, originX: 0, originY: y0), renderLongEdge: edge,
                               rows: (cy - half - y0)..<(cy + half - y0), columns: 0..<fw))
        }
        // B3: sinusoids of amplitude {0.03, 0.1, 0.4} EV at periods {4, 12, 40} px, centred at 0 EV, native at each width.
        for amplitude in [0.03, 0.1, 0.4] {
            for period in [4.0, 12, 40] {
                for edge in [fullWidth, fitWidth] {
                    let row = (0..<edge).map { amplitude * sin(2 * Double.pi * (Double($0) + 0.5) / period) }
                    out.append(Fixture(name: "B3 sine \(amplitude)/\(Int(period)) \(edge == fullWidth ? "full" : "fit")", plane: row, width: edge,
                                       height: 1, placement: .init(frameWidth: edge, frameHeight: 1), renderLongEdge: edge, rows: 0..<1, columns: 0..<edge))
                }
            }
        }
        return out
    }

    @Test("ADR-095.4: the coarse start against the exact Float64 reference on the B1–B3 fixtures, line 0.005 EV (B4 ΔE00 needs the five R7 files: NOT RUN here); recorded PASS/FAIL per depth")
    func equivalence() throws {
        recordGatedRun("DBV2-shortcut")  // B1-A review item 13
        let depths = try #require(Self.depths)
        let settings = [(100, 0), (-100, 0), (0, 100), (0, -100), (100, 100)]
        let fixtures = Self.fixtures()
        var report: [String: Any] = ["line": Self.line, "fixtures": fixtures.count,
                                     "B4": "NOT RUN here: lease job on the five public R7 files pb12, pb29, pb16, pb15, pb14 "
                                         + "(Photo Editor Feasibility Tests/2026-09-27/q01-r7-public-samples-2026-09-28/raws/; card 1's B4 table)"]
        for depth in depths {
            var worst = 0.0, worstName = ""
            var perFixture: [String: Double] = [:]
            for fixture in fixtures {
                var fixtureWorst = 0.0
                for (texture, clarity) in settings {
                    let values = try DetailBandValues(texture: texture, clarity: clarity, version: 2)
                    let exact = DetailBandPyramidOperator(values, renderLongEdge: fixture.renderLongEdge)
                    let shortcut = DetailBandPyramidOperator(values, renderLongEdge: fixture.renderLongEdge, evaluation: .coarseStart(levels: depth))
                    let a = exact.deltaL(logLuminance: fixture.plane, width: fixture.width, height: fixture.height, placement: fixture.placement,
                                         rows: fixture.rows)
                    let b = shortcut.deltaL(logLuminance: fixture.plane, width: fixture.width, height: fixture.height, placement: fixture.placement,
                                            rows: fixture.rows)
                    for row in 0..<fixture.rows.count {
                        for column in fixture.columns {
                            fixtureWorst = max(fixtureWorst, abs(a[row * fixture.width + column] - b[row * fixture.width + column]))
                        }
                    }
                }
                perFixture[fixture.name] = fixtureWorst
                if fixtureWorst > worst { worst = fixtureWorst; worstName = fixture.name }
            }
            let verdict = worst <= Self.line ? "B1–B3 PASS; B4 NOT RUN (five public R7 files, lease)" : "FAIL"
            print(String(format: "DETAILBAND-V2-SHORTCUT coarseStart(%d): max |ΔL − ΔL_exact| %.5f EV (%@) against %.3f EV: %@", depth, worst,
                         worstName, Self.line, verdict))
            report["coarseStart\(depth)"] = ["worst": worst, "worstFixture": worstName, "verdict": verdict, "perFixture": perFixture] as [String: Any]
        }
        writeS14Evidence("v2-shortcut-equivalence.json", report)
        #expect(DevelopGraph.detailBandEvaluation == .exact, "the switch stays exact in this build")
    }
}
