import CoreGraphics
import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

/// B1-A review item 13: an environment-gated test that actually ran leaves a marker in the folder
/// `Scripts/test-unit.sh` names (`TR_UNIT_GATED_MARKERS`); the script reports every gated test
/// without its marker as NOT RUN, so a skipped gate is never mistaken for a pass.
func recordGatedRun(_ identifier: String) {
    guard let folder = ProcessInfo.processInfo.environment["TR_UNIT_GATED_MARKERS"], !folder.isEmpty else { return }
    let directory = URL(fileURLWithPath: folder, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try? Data("ran\n".utf8).write(to: directory.appending(path: identifier + ".ran"))
}

/// Batch B1-A's independent review (tip 9a0ab55c), should-fix items in imaging: 2 a refinement
/// releases only its own full surface; 8 the refusal margin applies to the first admission check;
/// 10 the kernel version keys the disk preview; 11 per-channel GPU-vs-Swift parity on GB-3's
/// out-of-band pixels (the S13/S14 parity tests check luminance only); 14 Clarity without its
/// coefficients is a precondition failure in the CPU reference.
@Suite("B1-A review fixes: imaging", .serialized)
struct B1AReviewFixImagingTests {
    // MARK: 2. A refinement releases only the surface it used

    final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }

    @Test("A full refinement that does not retain its surface releases it by its token: a newer full surface made meanwhile stays",
          .enabled(if: photoImagingMetallib != nil))
    func refinementReleasesOnlyItsOwnSurface() async throws {
        let engine = try S09bFitRefinementTests.engine()
        defer { engine.shutdown() }
        let source = S09bFitRefinementTests.source(21)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        let policy = FitRefinePolicy(candidates: [.full], retainFullSurface: false)

        // Without interference the refinement's own surface is released (the policy is honoured).
        let own = try engine.installTestFullSurface(for: source, width: 640, height: 426)
        #expect(engine.testFullSurfaceToken() == own)
        let first = try await engine.refineFit(S09bFitRefinementTests.request(source, recipe: "own"), policy: policy)
        #expect(first.report.tier == .full && first.report.attempts.map(\.outcome) == ["rendered"], "\(first.report.attempts)")
        #expect(engine.testFullSurfaceToken() == nil, "released after the refinement")

        // A newer full surface (a 100 % view, another refinement) replaces it before the release: it stays.
        _ = try engine.installTestFullSurface(for: source, width: 640, height: 426)
        let newer = Box<UUID?>(nil)
        engine.refine.beforeFullRelease.withLock { hook in
            hook = { newer.value = try? engine.installTestFullSurface(for: source, width: 640, height: 426, value: 0.5) }
        }
        let second = try await engine.refineFit(S09bFitRefinementTests.request(source, recipe: "raced"), policy: policy)
        engine.refine.beforeFullRelease.withLock { $0 = nil }
        #expect(second.report.tier == .full, "\(second.report.attempts)")
        let replacement = try #require(newer.value)
        #expect(engine.testFullSurfaceToken() == replacement, "the newer surface was released by an older refinement")
        engine.releaseFullResolution()
    }

    // MARK: 8. The refusal margin on the first admission check

    @Test("ADR-091.4 on the first check: a small active decode that fits only without the refusal margin evicts first (then is refused when it still does not fit)")
    func refusalMarginOnTheFirstCheck() throws {
        let budget = 3 << 30 // the ADR091 test engine's figure (performance-phase budget; ADR-106)
        // 1 MP: an estimate of 28 MB, far under the 512 MiB margin.
        let pixels = 1_000_000
        let footprint = ScriptedFootprint(budget - (100 << 20))
        let engine = try ADR091AdmissionWaitTests.engine(footprint)
        defer { engine.shutdown() }
        // footprint + estimate ≤ budget, but footprint + margin > budget. Before the fix it started at once, without eviction.
        #expect(footprint.physicalFootprint() + pixels * 28 <= budget)
        do {
            _ = try engine.admit(pixels: pixels, priority: .activeFit, waitsForMemory: false, sourceHash: ADR091AdmissionWaitTests.hash)
            Issue.record("admitted with less than the refusal margin left")
        } catch let error as PhotoError {
            #expect(error.code == .resourceUnavailable && error.retryability == .transient && error.memoryAdmission != nil)
        }
        #expect(engine.statistics().admissionEvictions == 1 && engine.statistics().admissionRefusals == 1)
        // With the margin left, it starts at once and evicts nothing.
        footprint.set(budget - (600 << 20))
        #expect(try engine.admit(pixels: pixels, priority: .activeFit, waitsForMemory: false) == false)
        #expect(engine.statistics().admissionEvictions == 1, "no second eviction")
        // A prefetch keeps its own (unchanged) rule: its estimate alone fits, so it is not declined for the margin.
        footprint.set(budget - (100 << 20))
        #expect(try engine.admit(pixels: pixels, priority: .prefetch) == false)
    }

    // MARK: 10. The kernel version keys the disk preview

    @Test("The rendered-preview key carries the kernel version: another kernel version is another file name; the engine keys with its own")
    func previewKeyCarriesTheKernelVersion() throws {
        let catalog = CatalogID()
        func key(_ kernel: Int) -> RenderedPreviewKey {
            RenderedPreviewKey(catalogID: catalog, sourceHash: TestDigester().sha256(of: Data([1])), recipeHash: TestDigester().sha256(of: Data([2])),
                               osRawIdentity: "27A1", providerID: "apple.cirawfilter", adapterPolicyVersion: 1, graphVersion: 3,
                               kernelVersion: kernel, longEdge: 2560)
        }
        #expect(key(3) != key(4) && key(3).canonicalText != key(4).canonicalText)
        #expect(key(3).canonicalText.contains("|kernel3|"))
        let engine = try S09bFitRefinementTests.engine()
        defer { engine.shutdown() }
        let made = engine.previewKey(catalogID: catalog, sourceHash: TestDigester().sha256(of: Data([1])), recipeHash: TestDigester().sha256(of: Data([2])),
                                     longEdge: 2560)
        #expect(made.kernelVersion == PhotoImagingKernels.kernelVersion && made.graphVersion == DevelopGraph.version)
    }

    // MARK: 11. Per-channel parity on out-of-band pixels

    /// GB-3's out-of-band generator (Y log-uniform in [2⁻³⁰, 4], 5 % negative; a random zero-luminance chroma
    /// direction, a tenth of them pure blue's; m = 16·Y_c·10^(5u) capped at 64), with every fourth pixel drawn
    /// from Y in [1e-4, 1e-2] instead (the review: out-of-band pixels at ordinary dark luminances, not only near
    /// the floor). Float32-representable values, three per pixel.
    static func outOfBandImage(width: Int, height: Int, seed: UInt64) -> [Double] {
        var random = GainBoundTests.Generator(state: seed)
        var rgb: [Double] = []
        rgb.reserveCapacity(width * height * 3)
        var index = 0
        while rgb.count < width * height * 3 {
            let y: Double
            if index % 4 == 3 {
                y = 1e-4 * pow(100, random.next())
            } else {
                y = random.next() < 0.05 ? -exp2(-30 + 20 * random.next()) : exp2(-30 + 32 * random.next())
            }
            let v = random.next() < 0.1 ? GainBoundTests.blueDirection : GainBoundTests.direction(&random)
            let m = min(GainBoundTests.rho * max(y, GainBoundTests.floorY) * pow(10, 5 * random.next()), 64)
            let p: GainBoundTests.RGB = (Double(Float(y + m * v.r)), Double(Float(y + m * v.g)), Double(Float(y + m * v.b)))
            guard !GainBoundTests.inBand(p) else { continue }
            rgb += [p.r, p.g, p.b]
            index += 1
        }
        return rgb
    }

    /// The line, fixed before any result (B1-A review item 11): every channel of the float32 export render is within
    /// T-PREC's relative bound (2^(1e-3) − 1, the 1e-3 EV of the log operators) of the pixel's largest reference
    /// channel, plus T-PREC's absolute near-zero bound 2e-6, of the Swift (Float64) reference. The existing T-PREC
    /// tests compare the output luminance only, which A′'s chroma term does not change.
    ///
    /// The reference, per operator. Texture and Clarity: the Swift operator on the whole image (as first written).
    /// Sharpen: the first run (2026-10-17) found its LUMINANCE beyond T-PREC on this set — not its chroma: float32
    /// cannot hold Y of a pixel whose chroma is up to 10⁵ × Y (|ΔY| ≈ m·6e-8), so the kernel's J of such pixels is
    /// rounding, and the Gaussian carries it into the neighbours' response (worst |ΔJ| recorded: 0.02 against
    /// T-PREC's 2e-4 on structured images; 738 and 67 pixels beyond the line in the whole-image comparison;
    /// ADR-090.5's float32 reading: recorded, not asserted). The chroma is
    /// therefore judged given the kernel's own response: the reference is Swift's per-pixel rule
    /// (`SharpenOperator.changed`, A′ included) at δ = cbrt(Y′_GPU) − J, under the same line. The whole-image
    /// comparison stays in the evidence. Never a looser line: a wrong β, gain or offset in the kernel's chroma still
    /// shows at full size.
    @Test("T-PREC per channel on GB-3's out-of-band pixels (float32 export path): sharpen, Texture and Clarity against the Swift reference",
          .enabled(if: photoImagingMetallib != nil))
    func perChannelParityOutOfBand() throws {
        let kernels = try S13DetailOperatorTests.kernels()
        let width = 256, height = 256
        let rgb = Self.outOfBandImage(width: width, height: height, seed: 0x6B03_00B1)
        let image = Pixels.image(S13Image.rgba(rgb), width: width, colorSpace: WorkingSpaces.linearRec2020)
        let context = S04ExposureAndKernelTests.renderContext.exportGraphContext
        let relative = exp2(1e-3) - 1
        let frame = DetailBandOperator.Placement(frameWidth: width, frameHeight: height)
        let coefficients = ClarityCoefficients.make(logLuminance: S14DetailBandOperatorTests.logPlane(rgb, width: width, height: height),
                                                    width: width, height: height)
        var cases: [(name: String, reference: [Double], graph: CIImage, sharpen: Bool)] = []
        for (amount, radius) in [(150, 10), (60, 12)] {
            let values = try SharpenValues(amount: amount, radiusTenths: radius, detail: 25, masking: 0)
            let cpu = SharpenOperator(values, scale: 1).apply(rgb: rgb, width: width, height: height)
            let gpu = try DevelopGraph.applySharpen(values, to: image, local: S13DetailOperatorTests.local(image, threshold: cpu.threshold),
                                                    kernels: kernels)
            cases.append(("sharpen \(amount)/\(Double(radius) / 10)/25/0", cpu.rgb, gpu, true))
        }
        for (texture, clarity) in [(100, 0), (-100, 0), (0, 100), (40, -60)] {
            let values = try DetailBandValues(texture: texture, clarity: clarity, version: 1)  // the v1 kernels against their CPU reference
            let known = clarity == 0 ? nil : coefficients
            let cpu = DetailBandOperator(values, renderLongEdge: width).apply(rgb: rgb, width: width, height: height, clarity: known, placement: frame)
            let gpu = try DevelopGraph.applyDetailBand(values, exposure: .zero, to: image,
                                                       local: S14DetailBandOperatorTests.local(image, clarity: known, frame: frame), kernels: kernels)
            cases.append(("texture \(texture) clarity \(clarity)", cpu.rgb, gpu, false))
        }
        var rows: [[String: Any]] = []
        for (name, reference, graph, isSharpen) in cases {
            let rendered = Pixels.renderFloat(graph, context: context, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
            var beyond = 0, worstRatio = 0.0, worstAbsolute = 0.0, nonFinite = 0, judged = 0
            var wholeImageBeyond = 0, worstWholeImageRatio = 0.0, worstJ = 0.0
            var firstBeyond: [String: Any]?
            for pixel in 0..<(width * height) {
                let input = (0..<3).map { rgb[pixel * 3 + $0] }
                let got = (0..<3).map { Double(rendered[pixel * 4 + $0]) }
                var expected = (0..<3).map { reference[pixel * 3 + $0] }
                guard expected.allSatisfy(\.isFinite) else { continue }
                guard got.allSatisfy(\.isFinite) else { nonFinite += 1; continue }
                if isSharpen {
                    // Recorded: the whole-image comparison and the luminance's |ΔJ|.
                    let wholeBound = relative * (expected.map(abs).max() ?? 0) + 2e-6
                    let wholeWorst = (0..<3).map { abs(got[$0] - expected[$0]) }.max() ?? 0
                    if wholeWorst > wholeBound { wholeImageBeyond += 1 }
                    worstWholeImageRatio = max(worstWholeImageRatio, wholeWorst / wholeBound)
                    worstJ = max(worstJ, abs(cbrt(SharpenOperator.luminance(got[0], got[1], got[2]))
                                             - cbrt(SharpenOperator.luminance(expected[0], expected[1], expected[2]))))
                    // Judged: Swift's per-pixel rule at the kernel's own response.
                    let j = cbrt(SharpenOperator.luminance(input[0], input[1], input[2]))
                    let delta = cbrt(SharpenOperator.luminance(got[0], got[1], got[2])) - j
                    let rule = SharpenOperator.changed(input[0], input[1], input[2], root: j, delta: delta)
                    expected = [rule.r, rule.g, rule.b]
                    guard expected.allSatisfy(\.isFinite) else { nonFinite += 1; continue }
                }
                let largest = expected.map(abs).max() ?? 0
                let bound = relative * largest + 2e-6
                judged += 1
                for channel in 0..<3 {
                    let error = abs(got[channel] - expected[channel])
                    worstAbsolute = max(worstAbsolute, error)
                    worstRatio = max(worstRatio, error / bound)
                    if error > bound {
                        beyond += 1
                        if firstBeyond == nil {
                            firstBeyond = ["pixel": pixel, "channel": channel, "input": (0..<3).map { rgb[pixel * 3 + $0] },
                                           "reference": expected, "gpu": got, "bound": bound]
                        }
                    }
                }
            }
            #expect(nonFinite == 0, "\(name): \(nonFinite) non-finite GPU pixels where the reference is finite")
            #expect(beyond == 0, "\(name): \(beyond) channel values beyond T-PREC's relative bound (worst \(worstRatio) × the bound); first \(String(describing: firstBeyond))")
            var row: [String: Any] = ["case": name, "pixelsJudged": judged, "channelsBeyond": beyond, "worstErrorOverBound": worstRatio,
                                      "worstAbsoluteError": worstAbsolute, "nonFinite": nonFinite,
                                      "reference": isSharpen ? "SharpenOperator.changed at δ = cbrt(Y′_GPU) − J" : "the Swift operator on the whole image"]
            if isSharpen {
                row["recordedWholeImage"] = ["pixelsBeyond": wholeImageBeyond, "worstErrorOverBound": worstWholeImageRatio,
                                             "worstLuminanceDeltaJ": worstJ, "tPrecJBoundOnStructuredImages": 2e-4]
            }
            if let firstBeyond { row["firstBeyond"] = firstBeyond }
            rows.append(row)
        }
        writeS13Evidence("B1A-review-per-channel-parity.json", ["image": "\(width) × \(height) out-of-band pixels (GB-3's generator; every 4th Y in [1e-4, 1e-2])",
                                                                "line": "per channel ≤ (2^(1e-3) − 1)·max|reference channel| + 2e-6", "rows": rows,
                                                                "note": "sharpen's whole-image comparison and |ΔJ| are recorded, not asserted (ADR-090.5)"] as [String: Any])
    }

    // MARK: 14. Clarity without its coefficients

    @Test("The CPU reference refuses Clarity without its coefficients (a precondition failure, never a silent skip)")
    func clarityNeedsItsCoefficients() async throws {
        await #expect(processExitsWith: .failure) {
            let operation = DetailBandOperator(try! DetailBandValues(texture: 0, clarity: 50, version: 1), renderLongEdge: 8)
            _ = operation.apply(rgb: [Double](repeating: 0.1, count: 8 * 8 * 3), width: 8, height: 8, clarity: nil)
        }
        // Texture alone needs none.
        let texture = DetailBandOperator(try DetailBandValues(texture: 50, clarity: 0, version: 1), renderLongEdge: 8)
        #expect(texture.apply(rgb: [Double](repeating: 0.1, count: 8 * 8 * 3), width: 8, height: 8, clarity: nil).rgb.count == 8 * 8 * 3)
    }
}
