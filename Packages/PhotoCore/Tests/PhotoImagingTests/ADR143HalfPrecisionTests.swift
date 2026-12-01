import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
import PhotoParsers
@testable import PhotoImaging

/// ADR-143 evidence goes next to S14's (the gate passes `--s14-evidence`), prefixed `ADR143-`.
func writeADR143Evidence(_ name: String, _ object: Any) {
    writeS14Evidence("ADR143-" + name, object)
}

/// ADR-143: full-precision RGB handoffs between GPU kernels in Develop and previews.
///
/// Core Image stores a kernel's output in the context's working format unless the kernel says otherwise, and it turns
/// 1- and 2-channel float requests (`.Rf`, `.RGf`) into half formats (`Rh`, `RGh`) in every context; half stores
/// truncate (TestWork/halfprec-audit-2026-11-15/REPORT.md). Develop's graph context is half float, so the working RGB
/// image lost up to one half ulp at every kernel-to-kernel handoff (ΔE00 up to 0.18 against export). The five
/// RGB-producing kernels now load with ``PhotoImagingKernels/rgbHandoffFormat`` (`.RGBAf`).
///
/// - GUARD (source scan, no GPU): every Core Image kernel load in PhotoCore's sources is classified. A value-plane kernel
///   on a 1- or 2-channel output format must write a hi/lo split; no function is loaded with two output formats (the
///   audit saw a second load inherit the first); every kernel, general or colour, is either a packed-plane kernel (its
///   output goes through a packing helper; working format), a listed readback kernel, or an RGB kernel loaded with
///   `rgbHandoffFormat`, so a new RGB kernel cannot arrive without a decision. (A colour kernel concatenated after a
///   general kernel sets the stored format of their program, so colour kernels need the format too.)
/// - DEV≡EXP (GPU, synthetic): the same graph rendered in Develop's half-float context and in the export's float32
///   context agree within ΔE00 0.1 (max over every pixel) on the audit's chains and on a graph that runs all five RGB
///   kernels, over EV offsets −6…+4; and the Develop render matches the CPU references as closely as the export does.
/// - DEV≡EXP (real photo, `--s03-corpus`; NOT RUN otherwise): the same on an R7 fit surface decoded by the real provider.
/// - FOOTPRINT (heavy, `TR_ADR143_FOOTPRINT=<label>` + `--s03-corpus`; NOT RUN otherwise): the Develop fit and 100 %
///   renders' peak footprint, for the before/after comparison (measured, not asserted against a line).
@Suite("ADR-143: RGB handoffs at float32 in Develop; value-plane output formats guarded", .serialized)
struct ADR143HalfPrecisionTests {
    static let deltaE00Bound = 0.1

    // MARK: GUARD

    /// The five general kernels that produce the working RGB image a later kernel samples (ADR-143 item 1).
    static let rgbKernels: Set<String> = ["trCameraLook", "trDetailBandApply", "trToneCurve", "trDetailSharpen", "trGeometryResample"]
    /// Kernels whose output is never sampled by another kernel: it is rendered straight to a bitmap or reduced.
    static let readbackKernels: [String: String] = [
        "trDetailEdge": "the sharpen mask statistic's edge measure, rendered straight to a float bitmap and read on the CPU",
        "trClipFlags": "clipping flags for the statistics readback",
        "trCoveragePremultiply": "the premultiplied statistics image (histogram readback)",
        "trDetailUnpack": "tests and readbacks only; never a graph node",
    ]
    /// Helpers that write a value split so that it survives a half store (hi/lo or hi/mid/lo').
    static let packingHelpers = ["trBandPacked", "trBandPack(", "trDetailPack(", "trBand2Split("]
    static let narrowFormats: Set<String> = ["Rf", "RGf", "Rh", "RGh", "Af", "Ah", "Lf", "Lh", "LAf", "LAh", "R8", "RG8", "R16", "RG16", "A8", "A16", "L8", "L16", "LA8", "LA16"]

    struct KernelLoad: CustomStringConvertible {
        let kind: String
        let function: String
        let format: String?
        let file: String
        var description: String { "\(kind) \(function) [\(format ?? "default")] in \(file)" }
    }

    static func swiftSources() -> [URL] {
        let root = repositoryRoot.appending(path: "Packages/PhotoCore/Sources", directoryHint: .isDirectory)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
    }

    static func kernelLoads() throws -> [KernelLoad] {
        let call = try NSRegularExpression(pattern: #"(CIKernel|CIColorKernel|CIWarpKernel|CIBlendKernel)\(\s*functionName:\s*"(\w+)"([^)]*)\)"#)
        let format = try NSRegularExpression(pattern: #"outputPixelFormat:\s*([\w.]+)"#)
        var loads: [KernelLoad] = []
        for url in swiftSources() {
            let text = try String(contentsOf: url, encoding: .utf8)
            let ns = text as NSString
            for match in call.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let rest = ns.substring(with: match.range(at: 3))
                let restNS = rest as NSString
                let given = format.firstMatch(in: rest, range: NSRange(location: 0, length: restNS.length)).map { restNS.substring(with: $0.range(at: 1)) }
                loads.append(KernelLoad(kind: ns.substring(with: match.range(at: 1)), function: ns.substring(with: match.range(at: 2)),
                                        format: given, file: url.lastPathComponent))
            }
        }
        return loads
    }

    /// The body of a `.metal` function (from its signature to the closing brace at column 0).
    static func metalBody(_ function: String) throws -> String? {
        let folder = repositoryRoot.appending(path: "Packages/PhotoCore/Sources/PhotoImaging/Shaders", directoryHint: .isDirectory)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) where name.hasSuffix(".metal") {
            let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
            guard let start = text.range(of: "float4 \(function)(") else { continue }
            let tail = text[start.lowerBound...]
            guard let end = tail.range(of: "\n}\n") else { return String(tail) }
            return String(tail[..<end.upperBound])
        }
        return nil
    }

    /// The format a load names, normalized (`.RGBAf`, `CIFormat.RGBAf`, the shared constant).
    static func normalized(_ format: String?) -> String? {
        guard let format else { return nil }
        if format.hasSuffix("rgbHandoffFormat") { return "rgbHandoffFormat" }
        return format.split(separator: ".").last.map(String.init)
    }

    @Test("GUARD: value planes never on a 1- or 2-channel format without a split; one format per function; every RGB kernel (general or colour) at rgbHandoffFormat")
    func guardKernelLoads() throws {
        #expect(PhotoImagingKernels.rgbHandoffFormat == .RGBAf, "ADR-143: the RGB handoff format is RGBAf")
        let loads = try Self.kernelLoads()
        #expect(loads.count >= 20, "the scan found the kernel loads (\(loads.count))")
        var problems: [String] = []
        // One function, one output format, in the whole process.
        for (function, group) in Dictionary(grouping: loads, by: \.function) {
            let formats = Set(group.map { Self.normalized($0.format) ?? "default" })
            if formats.count > 1 { problems.append("\(function) is loaded with several output formats \(formats.sorted()): \(group)") }
        }
        for load in loads {
            let format = Self.normalized(load.format)
            let body = try Self.metalBody(load.function)
            if body == nil { problems.append("\(load): no Metal source found for the function") }
            let packs = body.map { text in Self.packingHelpers.contains { text.contains($0) } } ?? false
            if let format, Self.narrowFormats.contains(format), !packs {
                problems.append("\(load): a \(format) output is stored as half in every context; write a hi/lo split (trBand2Split) or use RGBAf")
            }
            if Self.rgbKernels.contains(load.function), format != "rgbHandoffFormat" {
                problems.append("\(load): an RGB kernel must load with PhotoImagingKernels.rgbHandoffFormat (ADR-143)")
            }
            // Every other kernel that is neither a packed plane nor a readback produces RGB that a later kernel can sample
            // (a colour kernel concatenated after a general kernel sets the stored format too; repro 5 of the audit).
            if !packs, Self.readbackKernels[load.function] == nil, format != "rgbHandoffFormat" {
                problems.append("\(load): an RGB-producing kernel must load with PhotoImagingKernels.rgbHandoffFormat (ADR-143). If it writes a value plane, pack it; if its output is only read back, list it in readbackKernels")
            }
            if packs, format == "rgbHandoffFormat" {
                problems.append("\(load): a packed-plane kernel needs no float32 store (its packing survives half); keep the working format")
            }
        }
        for function in Self.rgbKernels where !loads.contains(where: { $0.function == function }) {
            problems.append("\(function) is not loaded anywhere (renamed? update ADR-143's list)")
        }
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
        writeADR143Evidence("guard.json", ["loads": loads.map(\.description), "problems": problems])
    }

    // MARK: DEV≡EXP helpers

    static var context: MetalRenderContext { S04ExposureAndKernelTests.renderContext }

    struct Agreement {
        var deltaE: [Double] = []
        var relative: [Double] = []
        var maxDeltaE: Double { deltaE.max() ?? .nan }
        var p99DeltaE: Double { Self.percentile(deltaE, 0.99) }
        var maxRelative: Double { relative.max() ?? .nan }
        var row: [String: Double] { ["maxDeltaE00": maxDeltaE, "p99DeltaE00": p99DeltaE, "maxRelativeRGB": maxRelative, "pixels": Double(deltaE.count)] }
        static func percentile(_ values: [Double], _ q: Double) -> Double {
            let sorted = values.sorted()
            return sorted.isEmpty ? .nan : sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
        }
    }

    /// CIEDE2000 between two linear Rec.2020 colors (D65 white, Y = 1 white; values are not clipped, so a bright
    /// pixel has L* above 100 and the measure is conservative there).
    static func deltaE00(_ p: (Double, Double, Double), _ q: (Double, Double, Double)) -> Double {
        func lab(_ c: (Double, Double, Double)) -> (Double, Double, Double) {
            let (r, g, b) = c
            let x = 0.6369580483 * r + 0.1446169036 * g + 0.1688809752 * b
            let y = 0.2627002120 * r + 0.6779980715 * g + 0.0593017165 * b
            let z = 0.0280726930 * g + 1.0609850577 * b
            func f(_ t: Double) -> Double { t > 216.0 / 24389.0 ? cbrt(t) : (24389.0 / 27.0 * t + 16) / 116 }
            let fx = f(x / 0.95047), fy = f(y), fz = f(z / 1.08883)
            return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
        }
        let (l1, a1, b1) = lab(p), (l2, a2, b2) = lab(q)
        let c1 = hypot(a1, b1), c2 = hypot(a2, b2), cm = (c1 + c2) / 2
        let g = 0.5 * (1 - sqrt(pow(cm, 7) / (pow(cm, 7) + pow(25, 7))))
        let a1p = (1 + g) * a1, a2p = (1 + g) * a2
        let c1p = hypot(a1p, b1), c2p = hypot(a2p, b2)
        func hue(_ b: Double, _ a: Double) -> Double {
            if b == 0 && a == 0 { return 0 }
            let h = atan2(b, a) * 180 / .pi
            return h < 0 ? h + 360 : h
        }
        let h1p = hue(b1, a1p), h2p = hue(b2, a2p)
        let dl = l2 - l1, dc = c2p - c1p
        var dh = 0.0
        if c1p * c2p != 0 { dh = h2p - h1p; if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 } }
        let dH = 2 * sqrt(c1p * c2p) * sin(dh * .pi / 360)
        let lm = (l1 + l2) / 2, cpm = (c1p + c2p) / 2
        var hm = h1p + h2p
        if c1p * c2p != 0 {
            if abs(h1p - h2p) > 180 { hm = h1p + h2p < 360 ? hm + 360 : hm - 360 }
            hm /= 2
        }
        let t = 1 - 0.17 * cos((hm - 30) * .pi / 180) + 0.24 * cos(2 * hm * .pi / 180) + 0.32 * cos((3 * hm + 6) * .pi / 180)
            - 0.20 * cos((4 * hm - 63) * .pi / 180)
        let dTheta = 30 * exp(-pow((hm - 275) / 25, 2))
        let rc = 2 * sqrt(pow(cpm, 7) / (pow(cpm, 7) + pow(25, 7)))
        let sl = 1 + 0.015 * pow(lm - 50, 2) / sqrt(20 + pow(lm - 50, 2))
        let sc = 1 + 0.045 * cpm, sh = 1 + 0.015 * cpm * t
        let rt = -sin(2 * dTheta * .pi / 180) * rc
        return sqrt(pow(dl / sl, 2) + pow(dc / sc, 2) + pow(dH / sh, 2) + rt * (dc / sc) * (dH / sh))
    }

    static func agreement(_ a: [Float], _ b: [Float], pixels: Int, stride step: Int = 1, where include: (Int) -> Bool = { _ in true }) -> Agreement {
        var result = Agreement()
        for p in Swift.stride(from: 0, to: pixels, by: step) where include(p) {
            let x = (Double(a[p * 4]), Double(a[p * 4 + 1]), Double(a[p * 4 + 2]))
            let y = (Double(b[p * 4]), Double(b[p * 4 + 1]), Double(b[p * 4 + 2]))
            result.deltaE.append(deltaE00(x, y))
            for (u, v) in [(x.0, y.0), (x.1, y.1), (x.2, y.2)] { result.relative.append(abs(u - v) / max(abs(v), 1e-3)) }
        }
        return result
    }

    static func agreement(_ gpu: [Float], cpu: [Double], pixels: Int) -> Agreement {
        var result = Agreement()
        for p in 0..<pixels {
            let x = (Double(gpu[p * 4]), Double(gpu[p * 4 + 1]), Double(gpu[p * 4 + 2]))
            let y = (cpu[p * 3], cpu[p * 3 + 1], cpu[p * 3 + 2])
            result.deltaE.append(deltaE00(x, y))
            for (u, v) in [(x.0, y.0), (x.1, y.1), (x.2, y.2)] { result.relative.append(abs(u - v) / max(abs(v), 1e-3)) }
        }
        return result
    }

    /// The image rendered in Develop's half-float graph context and in the export's float32 context.
    static func bothContexts(_ image: CIImage, width: Int, height: Int) -> (develop: [Float], export: [Float]) {
        (Pixels.renderFloat(image, context: context.graphContext, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020),
         Pixels.renderFloat(image, context: context.exportGraphContext, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020))
    }

    static func scaled(_ rgb: [Double], _ ev: Double) -> [Double] { rgb.map { $0 * exp2(ev) } }

    // MARK: DEV≡EXP (synthetic)

    @Test("DEV≡EXP: detail band → sharpen and detail band → geometry agree between Develop and export within ΔE00 0.1; Develop matches the CPU reference as export does")
    func auditChains() throws {
        let kernels = try S16GeometryKernelTests.kernels()
        let width = 160, height = 112
        let base = S14DetailBandOperatorTests.structured(width: width, height: height, seed: 0xA143)
        var report: [String: Any] = [:]
        for ev in [-6.0, 0.0, 4.0] {
            let rgb = Self.scaled(base, ev)
            let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
            let band = try DetailBandValues(texture: 60, clarity: 0)
            let frame = DetailBandOperator.Placement(frameWidth: width, frameHeight: height)
            let bandCPU = DetailBandOperator(band, renderLongEdge: width).apply(rgb: rgb, width: width, height: height, clarity: nil, placement: frame)
            let banded = try DevelopGraph.applyDetailBand(band, exposure: .zero, to: image,
                                                          local: S14DetailBandOperatorTests.local(image, clarity: nil, frame: frame), kernels: kernels)
            // C9: detail band → sharpen (the audit's ΔE00 0.185 in Develop before ADR-143).
            let sharpen = try SharpenValues(amount: 100, radiusTenths: 10, detail: 50, masking: 0)
            let sharpCPU = SharpenOperator(sharpen, scale: 1).apply(rgb: bandCPU.rgb, width: width, height: height)
            let sharpened = try DevelopGraph.applySharpen(sharpen, to: banded, local: S13DetailOperatorTests.local(banded, threshold: sharpCPU.threshold),
                                                          kernels: kernels)
            let c9 = Self.bothContexts(sharpened, width: width, height: height)
            let c9Agreement = Self.agreement(c9.develop, c9.export, pixels: width * height)
            let developCPU = Self.agreement(c9.develop, cpu: sharpCPU.rgb, pixels: width * height)
            let exportCPU = Self.agreement(c9.export, cpu: sharpCPU.rgb, pixels: width * height)
            #expect(c9Agreement.maxDeltaE <= Self.deltaE00Bound, "band → sharpen at EV \(ev): Develop against export ΔE00 \(c9Agreement.maxDeltaE)")
            // Develop is as close to the CPU reference as export (both float32 handoffs): within 1e-3 ΔE00 of it.
            #expect(developCPU.maxDeltaE <= exportCPU.maxDeltaE + 1e-3, "band → sharpen at EV \(ev): Develop \(developCPU.maxDeltaE) vs export \(exportCPU.maxDeltaE) against the CPU")
            // C6: detail band → geometry (rotation 1.72°; covered pixels only).
            let crop = try CropValues(angleHundredths: 172, constrain: false)
            let plan = GeometryPlan(crop: crop, sourceWidth: width, sourceHeight: height)
            let reference = GeometryReference.resample(GeometryRaster(width: width, height: height, channels: 3, samples: bandCPU.rgb), plan: plan)
            let staged = try DevelopGraph.applyStages(DevelopValues(crop: crop), to: banded, surface: nil, anchor: nil, kernels: kernels)
            let c6 = Self.bothContexts(staged.image, width: plan.outputWidth, height: plan.outputHeight)
            let c6Agreement = Self.agreement(c6.develop, c6.export, pixels: plan.outputWidth * plan.outputHeight) { reference.alpha[$0] == 1 }
            #expect(c6Agreement.maxDeltaE <= Self.deltaE00Bound, "band → geometry at EV \(ev): Develop against export ΔE00 \(c6Agreement.maxDeltaE)")
            var beyondBrief = 0
            for p in 0..<(plan.outputWidth * plan.outputHeight) where reference.alpha[p] == 1 {
                for c in 0..<3 where abs(Double(c6.develop[p * 4 + c]) - reference.color.samples[p * 3 + c]) > S16GeometryKernelTests.briefTolerance(reference.color.samples[p * 3 + c]) {
                    beyondBrief += 1
                }
            }
            #expect(beyondBrief == 0, "band → geometry at EV \(ev): \(beyondBrief) Develop samples beyond G-5's 2^-11 + one half ulp")
            report["ev\(ev)"] = ["bandSharpen": c9Agreement.row, "bandSharpenDevelopVsCPU": developCPU.row, "bandSharpenExportVsCPU": exportCPU.row,
                                 "bandGeometry": c6Agreement.row, "bandGeometryDevelopBeyondG5": beyondBrief]
        }
        writeADR143Evidence("audit-chains.json", report)
    }

    /// The graph with all five RGB kernels and colour stages between them: camera look → exposure → detail band
    /// (Texture, Clarity) → Basic tone → Presence → tone curve → sharpen → geometry.
    static func fullValues(look: CameraLookReference?, crop: Bool = true) throws -> DevelopValues {
        // ADR-144 P5: Basic tone and Presence state version 1 (ADR-143's graph; with ProcessBump2 shipped a new operation
        // records version 2). Process bump 2's operators run in fullGraphProcessBump2.
        DevelopValues(exposure: try ExposureValue(hundredths: 30), basicTone: try BasicToneValues(contrast: 30, highlights: -40, shadows: 25, version: 1),
                      sharpen: try SharpenValues(amount: 80, radiusTenths: 10, detail: 40, masking: 0),
                      detailBand: try DetailBandValues(texture: 50, clarity: 40), presence: try PresenceValues(saturation: 10, vibrance: 20, version: 1),
                      toneCurve: try S11CurveOperatorTests.values(master: S11CurveOperatorTests.k5),
                      crop: crop ? try CropValues(angleHundredths: 172, constrain: false) : .identity,
                      cameraLook: CameraLookValues(look: look))
    }

    @Test("DEV≡EXP: the full graph (all five RGB kernels, colour stages between them) agrees between Develop and export within ΔE00 0.1")
    func fullGraph() throws {
        let kernels = try S16GeometryKernelTests.kernels()
        let store = S18CameraLookImagingTests.store()
        let looks = CameraLookRenderResources(store: store)
        let look = try S18CameraLookImagingTests.reference(store, id: "test.synthetic.a", version: 1)
        let width = 160, height = 112
        let base = S14DetailBandOperatorTests.structured(width: width, height: height, seed: 0xF143)
        var report: [String: Any] = [:]
        for ev in [-6.0, 0.0, 4.0] {
            let rgb = Self.scaled(base, ev)
            let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
            let values = try Self.fullValues(look: look)
            // Clarity's analysis-node coefficients from the stage input's log plane (whole frame, at render resolution).
            let coefficients = ClarityCoefficients.make(logLuminance: S14DetailBandOperatorTests.logPlane(rgb, width: width, height: height),
                                                        width: width, height: height)
            let local = LocalFilterContext(frame: LocalFilterFrame(scale: 1, extent: image.extent), clarity: coefficients)
            // The product's exposure execution (the engine's and the export's configuration: trExposure since ADR-143)
            // decides; CIColorMatrix is reported alongside (a built-in filter's output cannot name a format).
            #expect(DevelopRenderEngine.Configuration(kernelLibraryURL: nil).exposureExecution == .kernel)
            for execution in [DevelopGraph.ExposureExecution.kernel, .colorMatrix] {
                let output = try DevelopGraph.apply(values, to: image, execution: execution, kernels: kernels, local: local, looks: looks)
                let both = Self.bothContexts(output, width: Int(output.extent.width), height: Int(output.extent.height))
                let agreement = Self.agreement(both.develop, both.export, pixels: Int(output.extent.width * output.extent.height))
                if execution == .kernel {
                    #expect(agreement.maxDeltaE <= Self.deltaE00Bound, "full graph at EV \(ev): Develop against export ΔE00 \(agreement.maxDeltaE)")
                }
                report["ev\(ev)-\(execution)"] = agreement.row
            }
        }
        writeADR143Evidence("full-graph.json", report)
    }

    /// ADR-140 on ADR-143: the full graph with a version-2 post-crop vignette (VG-1 in the scene stage, with the scene tap and
    /// in its labelled oracle form) and a version-2 point curve (V5-PC). basicTone has no version 2 (T9 Contrast was withdrawn,
    /// ADR-120 item 8), so Contrast is version 1's. The scene tap is a hi/lo pair (plan §5.1: hi = half(v), lo = v − hi), so
    /// the two contexts see the same X₀ and only the kernel handoffs differ.
    @Test("DEV≡EXP (ADR-140): the full graph with a version-2 vignette (scene stage, ratio and oracle forms) and a version-2 point curve agrees between Develop and export within ΔE00 0.1")
    func fullGraphVersion2() throws {
        let kernels = try S16GeometryKernelTests.kernels()
        try #require(kernels.sceneStage != nil && kernels.toneCurveV2 != nil, "the library carries ADR-140's kernels")
        let store = S18CameraLookImagingTests.store()
        let looks = CameraLookRenderResources(store: store)
        let look = try S18CameraLookImagingTests.reference(store, id: "test.synthetic.a", version: 1)
        let width = 160, height = 112
        let base = S14DetailBandOperatorTests.structured(width: width, height: height, seed: 0xF140)
        var report: [String: Any] = [:]
        for ev in [-6.0, 0.0, 4.0] {
            let rgb = Self.scaled(base, ev)
            let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
            var values = try Self.fullValues(look: look)
            values.toneCurve = try ToneCurveValues(master: S11CurveOperatorTests.k5)
            values.postCropVignette = try VignetteValues(amount: -30, midpoint: 45, feather: 72)
            #expect(values.toneCurve.version == 2 && values.postCropVignette.version == 2, "new operations record version 2 (ADR-140 P5)")
            // A scene tap unlike the render (a lower, flatter linear scene), carried as hi = half(v), lo = v − hi.
            var hi: [Float] = [], lo: [Float] = []
            for index in 0..<(width * height) {
                for c in 0..<3 {
                    let v = Float(0.6 * rgb[index * 3 + c] + 0.002), high = Float(Float16(v))
                    hi.append(high)
                    lo.append(v - high)
                }
                hi.append(1)
                lo.append(0)
            }
            let tap = SceneStageInput(hi: Pixels.image(hi, width: width, colorSpace: WorkingSpaces.linearRec2020),
                                      lo: Pixels.image(lo, width: width, colorSpace: WorkingSpaces.linearRec2020), identity: "test/sceneTap/1")
            let coefficients = ClarityCoefficients.make(logLuminance: S14DetailBandOperatorTests.logPlane(rgb, width: width, height: height),
                                                        width: width, height: height)
            let local = LocalFilterContext(frame: LocalFilterFrame(scale: 1, extent: image.extent), clarity: coefficients)
            let frame = EffectsFrame.whole(imageWidth: width, imageHeight: height)
            for (form, scene) in [("ratio", Optional(tap)), ("oracle", nil)] {
                let output = try DevelopGraph.apply(values, to: image, kernels: kernels, local: local, frame: frame, looks: looks, scene: scene)
                let both = Self.bothContexts(output, width: Int(output.extent.width), height: Int(output.extent.height))
                let agreement = Self.agreement(both.develop, both.export, pixels: Int(output.extent.width * output.extent.height))
                #expect(agreement.maxDeltaE <= Self.deltaE00Bound, "version-2 full graph (\(form)) at EV \(ev): Develop against export ΔE00 \(agreement.maxDeltaE)")
                report["ev\(ev)-\(form)"] = agreement.row
            }
        }
        writeADR143Evidence("full-graph-adr140.json", report)
    }

    /// ADR-144 (PLAN §8.1 A-U9; item 3 "all three: Develop vs export within ΔE00 0.1"): ADR-140's version-2 full graph with
    /// process bump 2's three operators at their new versions: Basic tone version 2 (v1 Highlights/Shadows/Contrast ≠ 0, then
    /// T10 Whites +30 with its anchor and Blacks −30), Presence version 2 (Vibrance +30 = VP-b⁺; second case Vibrance −20 with
    /// Saturation +10 = v1's maths at version 2), grain version 5 (15/18/36 without and 30/47/65 with the blur-mix; the
    /// frame passed), and the version-2 vignette (ratio and oracle forms) and point curve. The Whites anchor is resolved as
    /// the engine does (blocks of an analysis image, then the values): here the blocks of the stage's own synthetic input,
    /// so both contexts read the same scalar and only the kernel handoffs differ.
    @Test("DEV≡EXP (ADR-144, A-U9): the version-2 full graph with presence v2, basicTone v2 (T10 Whites/Blacks) and grain v5 agrees between Develop and export within ΔE00 0.1")
    func fullGraphProcessBump2() throws {
        let kernels = try S16GeometryKernelTests.kernels()
        try #require(kernels.sceneStage != nil && kernels.toneCurveV2 != nil, "the library carries ADR-140's kernels")
        try #require(kernels.presenceV2 != nil && kernels.basicToneT10 != nil && kernels.grainV5?.field != nil, "the library carries ADR-144's kernels")
        #expect(ProcessBump2.isEnabled, "ADR-144 P5: process bump 2 ships")
        let store = S18CameraLookImagingTests.store()
        let looks = CameraLookRenderResources(store: store)
        let look = try S18CameraLookImagingTests.reference(store, id: "test.synthetic.a", version: 1)
        let width = 160, height = 112
        let base = S14DetailBandOperatorTests.structured(width: width, height: height, seed: 0xF144)
        let cases: [(label: String, presence: PresenceValues, grain: GrainValues)] = [
            ("V+30, grain 15/18/36", try PresenceValues(saturation: 0, vibrance: 30),
             try GrainValues(amount: 15, size: 18, roughness: 36, seed: GrainSeed.lightroomLike)),
            ("V-20 S+10, grain 30/47/65", try PresenceValues(saturation: 10, vibrance: -20),
             try GrainValues(amount: 30, size: 47, roughness: 65, seed: GrainSeed.lightroomLike)),
        ]
        var report: [String: Any] = [:]
        var anchors: [String: Double] = [:]
        for (label, presence, grain) in cases {
            for ev in [-6.0, 0.0, 4.0] {
                let rgb = Self.scaled(base, ev)
                let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
                var values = try Self.fullValues(look: look)
                values.basicTone = try BasicToneValues(contrast: 30, highlights: -40, shadows: 25, whites: 30, blacks: -30)
                values.presence = presence
                values.grain = grain
                values.toneCurve = try ToneCurveValues(master: S11CurveOperatorTests.k5)
                values.postCropVignette = try VignetteValues(amount: -30, midpoint: 45, feather: 72)
                #expect(values.basicTone.version == 2 && values.presence.version == 2 && values.grain.version == 5,
                        "new operations record process bump 2's versions (ADR-144 P5)")
                #expect(values.toneCurve.version == 2 && values.postCropVignette.version == 2)
                // The anchor: blocks of an analysis image of the stage input (synthetic), resolved for these values.
                let analysis = ToneAnalysis.make(width: width, height: height, channels: 3) { rgb[$0] }
                let anchor = try #require(WhitesAnchorBlocks.make(analysis).anchor(for: values))
                anchors["\(label) ev\(ev)"] = anchor.value
                var hi: [Float] = [], lo: [Float] = []
                for index in 0..<(width * height) {
                    for c in 0..<3 {
                        let v = Float(0.6 * rgb[index * 3 + c] + 0.002), high = Float(Float16(v))
                        hi.append(high)
                        lo.append(v - high)
                    }
                    hi.append(1)
                    lo.append(0)
                }
                let tap = SceneStageInput(hi: Pixels.image(hi, width: width, colorSpace: WorkingSpaces.linearRec2020),
                                          lo: Pixels.image(lo, width: width, colorSpace: WorkingSpaces.linearRec2020), identity: "test/sceneTap/1")
                let coefficients = ClarityCoefficients.make(logLuminance: S14DetailBandOperatorTests.logPlane(rgb, width: width, height: height),
                                                            width: width, height: height)
                let local = LocalFilterContext(frame: LocalFilterFrame(scale: 1, extent: image.extent), clarity: coefficients, whitesAnchor: anchor)
                let frame = EffectsFrame.whole(imageWidth: width, imageHeight: height)
                for (form, scene) in [("ratio", Optional(tap)), ("oracle", nil)] {
                    let output = try DevelopGraph.apply(values, to: image, kernels: kernels, local: local, frame: frame, looks: looks, scene: scene)
                    let both = Self.bothContexts(output, width: Int(output.extent.width), height: Int(output.extent.height))
                    let agreement = Self.agreement(both.develop, both.export, pixels: Int(output.extent.width * output.extent.height))
                    #expect(agreement.maxDeltaE <= Self.deltaE00Bound,
                            "process-bump-2 full graph (\(label), \(form)) at EV \(ev): Develop against export ΔE00 \(agreement.maxDeltaE)")
                    #expect(both.export.allSatisfy { $0.isFinite } && both.develop.allSatisfy { $0.isFinite }, "\(label) \(form) EV \(ev): no NaN/Inf")
                    report["\(label) ev\(ev)-\(form)"] = agreement.row
                }
            }
        }
        report["whitesAnchors"] = anchors
        writeADR143Evidence("full-graph-adr144.json", report)
    }

    // MARK: DEV≡EXP (real photo)

    @Test("DEV≡EXP (real R7 fit surface): the full graph agrees between Develop and export within ΔE00 0.1",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil))
    func realPhoto() throws {
        let kernels = try S16GeometryKernelTests.kernels()
        let provider = S04OrientationAndRealPhotoTests.provider
        let store = S18CameraLookImagingTests.store()
        let looks = CameraLookRenderResources(store: store)
        let look = try S18CameraLookImagingTests.reference(store, id: "test.synthetic.a", version: 1)
        var rows: [[String: Any]] = []
        for url in S04OrientationAndRealPhotoTests.corpusFiles(["r7"]).prefix(2) {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            let inspection = provider.inspect(handle)
            guard inspection.decodability.isDecodable else { continue }
            let (config, hash) = S04OrientationAndRealPhotoTests.config(handle, inspection)
            let lease = try provider.decodeFit(handle, config: config, configHash: hash, longEdge: 2560, ephemeralContext: false)
            let image = Self.context.topDownImage(lease.texture)
            let width = Int(image.extent.width), height = Int(image.extent.height)
            // Texture only (Clarity needs the analysis node's coefficients; the synthetic test covers them).
            var values = try Self.fullValues(look: look)
            values.detailBand = try DetailBandValues(texture: 50, clarity: 0)
            let local = LocalFilterContext(frame: LocalFilterFrame(scale: 2560.0 / Double(max(handle.declaredWidth, handle.declaredHeight)), extent: image.extent))
            let output = try DevelopGraph.apply(values, to: image, kernels: kernels, local: local, looks: looks)
            let ow = Int(output.extent.width), oh = Int(output.extent.height)
            let both = Self.bothContexts(output, width: ow, height: oh)
            let agreement = Self.agreement(both.develop, both.export, pixels: ow * oh, stride: 3)
            let opaque = String(ParserSHA256.digest([UInt8](url.lastPathComponent.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12))
            #expect(agreement.maxDeltaE <= Self.deltaE00Bound, "\(opaque) (\(width)×\(height)): Develop against export ΔE00 \(agreement.maxDeltaE)")
            rows.append(["file": opaque, "width": width, "height": height] .merging(agreement.row.mapValues { $0 as Any }) { a, _ in a })
        }
        #expect(!rows.isEmpty, "the corpus has a decodable R7 file")
        writeADR143Evidence("real-photo.json", ["rows": rows, "note": "every third pixel; file identities are opaque"])
    }
}
