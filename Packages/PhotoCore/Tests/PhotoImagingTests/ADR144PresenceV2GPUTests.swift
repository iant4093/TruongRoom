import CoreImage
import Foundation
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 packet P2, PLAN §8.1 A-U2, A-U5 and A-U6 (GPU) for `presence` version 2: `trPresenceV2` against the golden in
/// the export (float32 working format) and Develop (half working format, ADR-143 float32 handoff) contexts, ΔE00 ≤ 0.1
/// max (the T-OK 2e-4 Oklab contract reported); v2 at Vibrance ≤ 0 renders byte-identically to v1 through the graph in
/// both contexts; no NaN/Inf on extreme inputs.
@Suite("ADR-144 P2: presence v2 (VP-b⁺) GPU parity, v1 identity, safety", .serialized)
struct ADR144PresenceV2GPUTests {
    static let deltaE00Bound = 0.1
    static let oklabContract = 2e-4

    static func kernels() throws -> PhotoImagingKernels {
        try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
    }

    static var contexts: [(String, CIContext)] {
        let context = S04ExposureAndKernelTests.renderContext
        return [("export", context.exportGraphContext), ("develop", context.graphContext)]
    }

    static func rgba(_ pixels: [Oklab.Vector]) -> [Float] {
        var out = [Float](repeating: 1, count: pixels.count * 4)
        for (index, p) in pixels.enumerated() {
            out[index * 4] = Float(p.x); out[index * 4 + 1] = Float(p.y); out[index * 4 + 2] = Float(p.z)
            out[index * 4 + 3] = Float(index % 5) / 4
        }
        return out
    }

    static func render(_ image: CIImage, _ context: CIContext, width: Int, height: Int = 1) -> [Float] {
        Pixels.renderFloat(image, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
    }

    static func vector(_ values: [Float], _ pixel: Int) -> Oklab.Vector {
        Oklab.Vector(Double(values[pixel * 4]), Double(values[pixel * 4 + 1]), Double(values[pixel * 4 + 2]))
    }

    static func tuple(_ v: Oklab.Vector) -> (Double, Double, Double) { (v.x, v.y, v.z) }

    static func oklabDistance(_ a: Oklab.Vector, _ b: Oklab.Vector) -> Double {
        let la = Oklab.lab(fromRGB: a), lb = Oklab.lab(fromRGB: b)
        return max(abs(la.x - lb.x), abs(la.y - lb.y), abs(la.z - lb.z))
    }

    @Test("The library has trPresenceV2 at rgbHandoffFormat", .enabled(if: photoImagingMetallib != nil))
    func kernelLoads() throws {
        #expect(try Self.kernels().presenceV2 != nil)
        let formats = try ADR143HalfPrecisionTests.kernelLoads().filter { $0.function == "trPresenceV2" }
            .map { ADR143HalfPrecisionTests.normalized($0.format) }
        #expect(formats == ["rgbHandoffFormat"])
    }

    @Test("A-U2: trPresenceV2 within ΔE00 0.1 (max) of the golden in the export and Develop contexts; T-OK 2e-4 reported",
          .enabled(if: photoImagingMetallib != nil))
    func goldenParity() throws {
        let kernels = try Self.kernels()
        let golden = try VibranceGolden.load()
        let inputs = golden.inputs.map(VibranceGolden.rec2020)
        let floats = Self.rgba(inputs)
        let width = inputs.count
        let image = Pixels.image(floats, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        var worstByContext: [String: Double] = [:]
        var worstOklab = 0.0
        for item in golden.cases {
            let values = try presenceV2Values(vibrance: item.vibrance)
            let applied = try DevelopGraph.applyPresenceV2(values, to: image, kernels: kernels)
            let slider = PresenceV2Operator.slider(vibrance: item.vibrance)
            for (name, context) in Self.contexts {
                let output = Self.render(applied, context, width: width)
                var worst = 0.0, worstIndex = -1, worstCPU = 0.0, oklab = 0.0, nonFinite = 0, alphaChanged = 0, outsideExact = 0
                for pixel in 0..<width {
                    let got = Self.vector(output, pixel)
                    guard got.x.isFinite && got.y.isFinite && got.z.isFinite else { nonFinite += 1; continue }
                    if output[pixel * 4 + 3] != floats[pixel * 4 + 3] { alphaChanged += 1 }
                    let want = VibranceGolden.rec2020(item.expected[pixel])
                    let e = ADR143HalfPrecisionTests.deltaE00(Self.tuple(got), Self.tuple(want))
                    if !(e <= worst) { worst = e; worstIndex = pixel }
                    // Diagnostics: the CPU reference on the float32 input the GPU saw; the Oklab contract.
                    let seen = Self.vector(floats, pixel)
                    let cpu = PresenceV2Operator.vibrancePositive(rec2020: seen, slider: slider)
                    worstCPU = max(worstCPU, ADR143HalfPrecisionTests.deltaE00(Self.tuple(got), Self.tuple(cpu)))
                    oklab = max(oklab, Self.oklabDistance(got, want))
                    if golden.outside.contains(pixel), (0..<3).allSatisfy({ output[pixel * 4 + $0].bitPattern == floats[pixel * 4 + $0].bitPattern }) {
                        outsideExact += 1
                    }
                }
                #expect(nonFinite == 0, "\(name) +\(item.vibrance): \(nonFinite) non-finite outputs")
                #expect(alphaChanged == 0, "\(name) +\(item.vibrance): alpha passes through")
                #expect(worst <= Self.deltaE00Bound,
                        "\(name) +\(item.vibrance): ΔE00 \(worst) at input \(worstIndex) (\(golden.kinds[max(worstIndex, 0)]))")
                worstByContext[name] = max(worstByContext[name] ?? 0, worst)
                worstOklab = max(worstOklab, oklab)
                report.append(["context": name, "vibrance": item.vibrance, "maxDeltaE00": worst, "worstInput": worstIndex,
                               "maxDeltaE00VsCPUOnFloat32Input": worstCPU, "maxOklabAbs": oklab,
                               "outsideBitExact": outsideExact, "outside": golden.outside.count])
            }
        }
        print("ADR-144 P2 A-U2: worst ΔE00 \(worstByContext), worst Oklab |Δ| \(worstOklab) (T-OK \(Self.oklabContract), reported)")
        writeADR144PresenceEvidence("A-U2-gpu-golden.json", [
            "cases": report, "worstDeltaE00": worstByContext, "bound": Self.deltaE00Bound,
            "worstOklabAbs": worstOklab, "oklabContract": Self.oklabContract, "oklabContractMet": worstOklab <= Self.oklabContract,
            "pixels": width,
        ])
    }

    @Test("A-U2 (composition D-V1): Vibrance > 0 with Saturation ≠ 0 (trPresenceV2 then trPresence at Vibrance 0) within ΔE00 0.1 of the CPU reference, both contexts",
          .enabled(if: photoImagingMetallib != nil))
    func compositionParity() throws {
        let kernels = try Self.kernels()
        var generator = VibranceRandom(seed: 0xADE1_4410)
        let pixels = (0..<16384).map { _ in Oklab.Vector(generator.next(0, 1.2), generator.next(0, 1.2), generator.next(0, 1.2)) }
        let floats = Self.rgba(pixels)
        let width = 128, height = pixels.count / 128
        let image = Pixels.image(floats, width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        for (s, v) in [(25, 30), (-40, 50), (10, 100), (-100, 20)] {
            let values = try presenceV2Values(saturation: s, vibrance: v)
            let op = PresenceV2Operator(values)
            let applied = try DevelopGraph.applyPresenceV2(values, to: image, kernels: kernels)
            for (name, context) in Self.contexts {
                let output = Self.render(applied, context, width: width, height: height)
                var cpu: [Double] = []
                cpu.reserveCapacity(pixels.count * 3)
                for pixel in 0..<pixels.count {
                    let out = op.apply(Self.vector(floats, pixel))
                    cpu += [out.x, out.y, out.z]
                }
                let agreement = ADR143HalfPrecisionTests.agreement(output, cpu: cpu, pixels: pixels.count)
                let finite = output.allSatisfy { $0.isFinite }
                #expect(finite, "\(name) s \(s) v \(v): finite")
                #expect(agreement.maxDeltaE <= Self.deltaE00Bound, "\(name) s \(s) v \(v): ΔE00 \(agreement.maxDeltaE)")
                report.append(["context": name, "saturation": s, "vibrance": v, "maxDeltaE00": agreement.maxDeltaE])
            }
        }
        print("ADR-144 P2 composition: \(report)")
        writeADR144PresenceEvidence("A-U2-composition.json", ["cases": report, "bound": Self.deltaE00Bound])
    }

    @Test("A-U5: version 2 with Vibrance ≤ 0 renders byte-identically to version 1 with the same values (graph level, both contexts)",
          .enabled(if: photoImagingMetallib != nil))
    func versionOneIdentity() throws {
        let kernels = try Self.kernels()
        var generator = VibranceRandom(seed: 0xADE1_4411)
        let pixels = (0..<8192).map { _ in Oklab.Vector(generator.next(-0.1, 1.5), generator.next(-0.1, 1.5), generator.next(-0.1, 1.5)) }
        let width = 128, height = pixels.count / 128
        let image = Pixels.image(Self.rgba(pixels), width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        for (s, v) in [(0, -20), (10, -20), (-30, 0), (40, -100), (100, 0), (-100, -5), (0, -1)] {
            let v2 = try presenceV2Values(saturation: s, vibrance: v)
            let v1 = try PresenceValues(saturation: s, vibrance: v, version: 1)
            #expect(v2.version == 2 && v1.version == 1)
            let graph2 = try DevelopGraph.apply(DevelopValues(presence: v2), to: image, kernels: kernels)
            let graph1 = try DevelopGraph.apply(DevelopValues(presence: v1), to: image, kernels: kernels)
            for (name, context) in Self.contexts {
                let a = Self.render(graph2, context, width: width, height: height)
                let b = Self.render(graph1, context, width: width, height: height)
                let differing = zip(a, b).filter { $0.bitPattern != $1.bitPattern }.count
                #expect(differing == 0, "\(name) s \(s) v \(v): \(differing) values differ from version 1")
                report.append(["context": name, "saturation": s, "vibrance": v, "differingValues": differing])
            }
        }
        // Vibrance > 0 takes the new kernel: version 2 differs from version 1 and equals its direct executor.
        let v2 = try presenceV2Values(vibrance: 30)
        let graph2 = Self.render(try DevelopGraph.apply(DevelopValues(presence: v2), to: image, kernels: kernels),
                                 S04ExposureAndKernelTests.floatContext, width: width, height: height)
        let direct = Self.render(try DevelopGraph.applyPresenceV2(v2, to: image, kernels: kernels),
                                 S04ExposureAndKernelTests.floatContext, width: width, height: height)
        let graph1 = Self.render(try DevelopGraph.apply(DevelopValues(presence: try PresenceValues(vibrance: 30, version: 1)), to: image, kernels: kernels),
                                 S04ExposureAndKernelTests.floatContext, width: width, height: height)
        #expect(zip(graph2, direct).allSatisfy { $0.bitPattern == $1.bitPattern }, "the graph's version-2 node is applyPresenceV2")
        #expect(!zip(graph2, graph1).allSatisfy { $0.bitPattern == $1.bitPattern }, "Vibrance +30 renders differently in v2")
        // Without kernels: v2 at Vibrance > 0 is a typed error, never a version-1 render.
        let error = caughtPhotoError { _ = try DevelopGraph.applyPresenceV2(v2, to: image, kernels: nil) }
        #expect(error?.code == .resourceUnavailable)
        writeADR144PresenceEvidence("A-U5-v1-identity.json", ["cases": report, "pixels": pixels.count])
    }

    @Test("A-U6: no NaN/Inf on extreme inputs (±1e3, 1e-30, negatives, zeros) in both contexts",
          .enabled(if: photoImagingMetallib != nil))
    func safety() throws {
        let kernels = try Self.kernels()
        let golden = try VibranceGolden.load()
        var generator = VibranceRandom(seed: 0xADE1_4412)
        var pixels = ADR144PresenceV2Tests.extremeInputs()
        pixels += golden.inputs.map(VibranceGolden.rec2020)
        pixels += (0..<4000).map { _ in Oklab.Vector(generator.next(-1, 1e3), generator.next(-1, 1e3), generator.next(-1, 1e3)) }
        let width = pixels.count
        let image = Pixels.image(Self.rgba(pixels), width: width, colorSpace: WorkingSpaces.linearRec2020)
        var report: [[String: Any]] = []
        for (s, v) in [(0, 1), (0, 30), (0, 100), (-100, 100), (100, 100), (50, 5)] {
            let applied = try DevelopGraph.applyPresenceV2(try presenceV2Values(saturation: s, vibrance: v), to: image, kernels: kernels)
            for (name, context) in Self.contexts {
                let output = Self.render(applied, context, width: width)
                let nonFinite = output.filter { !$0.isFinite }.count
                #expect(nonFinite == 0, "\(name) s \(s) v \(v): \(nonFinite) non-finite values")
                report.append(["context": name, "saturation": s, "vibrance": v, "nonFinite": nonFinite])
            }
        }
        writeADR144PresenceEvidence("A-U6-gpu.json", ["cases": report, "pixels": width])
    }
}
