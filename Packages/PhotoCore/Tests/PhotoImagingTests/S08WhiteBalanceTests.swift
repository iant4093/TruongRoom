import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

let s08Evidence: URL? = ProcessInfo.processInfo.environment["TR_S08_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `Scripts/test-unit.sh --s08-evidence <dir>` was given.
func writeS08Evidence(_ name: String, _ object: Any) {
    guard let s08Evidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s08Evidence, withIntermediateDirectories: true)
    try? data.write(to: s08Evidence.appending(path: name))
}

/// Oklab from linear Rec.2020 (D65), written here from the published matrices (ITU-R BT.2020
/// primaries → XYZ; Ottosson 2020 XYZ → LMS → Lab). Test-side only: the app has no Oklab code.
enum S08Oklab {
    static func lab(_ r: Double, _ g: Double, _ b: Double) -> (l: Double, a: Double, b: Double) {
        let x = 0.6369580483 * r + 0.1446169036 * g + 0.1688809752 * b
        let y = 0.2627002120 * r + 0.6779980715 * g + 0.0593017165 * b
        let z = 0.0280726930 * g + 1.0609850577 * b
        let l = cbrt(0.8189330101 * x + 0.3618667424 * y - 0.1288597137 * z)
        let m = cbrt(0.0329845436 * x + 0.9293118715 * y + 0.0361456387 * z)
        let s = cbrt(0.0482003018 * x + 0.2643662691 * y + 0.6338517070 * z)
        return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    /// Mean Oklab (a, b) over the pixels `mask` selects of a top-down RGBA16Float surface.
    static func mean(_ pixels: [Float16], mask: [Bool]) -> (a: Double, b: Double, count: Int) {
        var a = 0.0, b = 0.0, count = 0
        for index in mask.indices where mask[index] {
            let lab = lab(Double(pixels[index * 4]), Double(pixels[index * 4 + 1]), Double(pixels[index * 4 + 2]))
            a += lab.a
            b += lab.b
            count += 1
        }
        return count > 0 ? (a / Double(count), b / Double(count), count) : (0, 0, 0)
    }

    /// The WB-F4 mask (operator sheet 1.2): unclipped, not too dark, near neutral (Oklab C < 0.1)
    /// in the As-Shot render. Unclipped here: every channel inside (0, 0.98 · the image maximum).
    static func neutralMask(_ pixels: [Float16]) -> [Bool] {
        let count = pixels.count / 4
        var maximum = Float16(0)
        for index in 0..<count { maximum = max(maximum, pixels[index * 4], pixels[index * 4 + 1], pixels[index * 4 + 2]) }
        let limit = Double(maximum) * 0.98
        return (0..<count).map { index in
            let r = Double(pixels[index * 4]), g = Double(pixels[index * 4 + 1]), b = Double(pixels[index * 4 + 2])
            guard r > 0, g > 0, b > 0, r < limit, g < limit, b < limit else { return false }
            guard 0.2627 * r + 0.6780 * g + 0.0593 * b >= 0.18 / 32 else { return false }
            let lab = lab(r, g, b)
            return (lab.a * lab.a + lab.b * lab.b).squareRoot() < 0.1
        }
    }
}

/// S08 imaging: the selector's patch measurement (pure), provider overrides in the engine
/// (resolved inspections, surface keys, typed refusal for a provider without the controls), and,
/// on real public R7 files (explicit corpus only; NOT RUN otherwise), WB-F1, WB-F3 and WB-F4, the
/// drag-preview frame, the settled and drag render paths, the selector and the export.
@Suite("S08 imaging: white balance as provider overrides, the drag preview, the selector", .serialized)
struct S08WhiteBalanceTests {
    typealias Real = S04OrientationAndRealPhotoTests

    static func engine(_ strategy: ProviderDragStrategy = .selected) throws -> DevelopRenderEngine {
        var configuration = DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib)
        configuration.providerDragStrategy = strategy
        // ADR-091 item 5: not a memory test: a fixed footprint, so residue from earlier suites in
        // this process can never refuse its decodes.
        return try DevelopRenderEngine(configuration: configuration, digester: TestDigester(), diskCache: nil,
                                       footprint: ScriptedFootprint.small())
    }

    static func source(_ tag: UInt8) -> RawSourceHandle {
        RawSourceHandle(url: URL(fileURLWithPath: "/synthetic/s08-\(tag)"), sourceHash: TestDigester().sha256(of: Data([tag])), orientation: .up,
                        declaredWidth: 640, declaredHeight: 426, cameraModel: nil)
    }

    static func rawInspection(controls: [ProviderControl]) -> RawInspection {
        RawInspection(providerID: "test", supportedDecoderVersions: ["8"], defaultDecoderVersion: "8", nativeWidth: 640, nativeHeight: 426,
                      providerOrientation: 1, cameraModelListed: nil, controls: controls,
                      lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable)
    }

    static let whiteBalanceControls = [
        ProviderControl(name: "neutralTemperature", supported: true, value: 5274.53662109375),
        ProviderControl(name: "neutralTint", supported: true, value: 16.034523010253906),
    ]

    static func overrides(_ temperature: Int, _ tint: Int) -> ProviderOverrides {
        DevelopValues(whiteBalance: .clamping(temperature: temperature, tint: tint)).providerOverrides
    }

    static func request(_ source: RawSourceHandle, values: DevelopValues, interaction: RenderInteraction = .settled,
                        canvas: (Int, Int) = (1840, 1228)) -> RenderRequest {
        RenderRequest(
            variantID: VariantID(), generation: 1, source: source, values: values,
            recipeHash: TestDigester().sha256(of: Data("\(values)".utf8)), quality: .fit,
            view: ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: canvas.0, canvasPixelHeight: canvas.1), region: nil,
            diagnostic: .none, display: .sRGBFallback, inputTimestamp: nil, interaction: interaction
        )
    }

    // MARK: The selector's patch (pure)

    @Test("Patch span: the 5 source pixels around the pick, divided by the surface scale, clipped to the surface")
    func patchSpan() {
        // Scale 1: exactly five pixels, each fully covered.
        let unit = WhiteBalancePatchSampler.span(center: 10, patchSourcePixels: 5, resolutionScale: 1, limit: 100)
        #expect(unit.first == 8 && unit.weights == [1, 1, 1, 1, 1])
        // Scale 2.5: source [10, 15) is surface [4, 6): two whole pixels.
        let aligned = WhiteBalancePatchSampler.span(center: 12, patchSourcePixels: 5, resolutionScale: 2.5, limit: 40)
        #expect(aligned.first == 4 && aligned.weights.count == 2 && aligned.weights.allSatisfy { abs($0 - 1) < 1e-12 })
        // Source [11, 16) is surface [4.4, 6.4): 0.6 of pixel 4, pixel 5, 0.4 of pixel 6.
        let partial = WhiteBalancePatchSampler.span(center: 13, patchSourcePixels: 5, resolutionScale: 2.5, limit: 40)
        #expect(partial.first == 4 && partial.weights.count == 3)
        #expect(abs(partial.weights[0] - 0.6) < 1e-9 && abs(partial.weights[1] - 1) < 1e-9 && abs(partial.weights[2] - 0.4) < 1e-9)
        #expect(abs(partial.weights.reduce(0, +) - 2) < 1e-9, "5 source pixels are 2 surface pixels at scale 2.5")
        // At the borders the patch is clipped to the image, never read outside it.
        let left = WhiteBalancePatchSampler.span(center: 0, patchSourcePixels: 5, resolutionScale: 1, limit: 100)
        #expect(left.first == 0 && left.weights == [1, 1, 1])
        let right = WhiteBalancePatchSampler.span(center: 99, patchSourcePixels: 5, resolutionScale: 1, limit: 100)
        #expect(right.first == 97 && right.weights == [1, 1, 1])
        let tiny = WhiteBalancePatchSampler.span(center: 0, patchSourcePixels: 5, resolutionScale: 1000, limit: 3)
        #expect(tiny.first == 0 && tiny.weights.count == 1 && tiny.weights[0] > 0)
        #expect(WhiteBalancePatchSampler.patchSourcePixels == 5 && WhiteBalancePatchSampler.minimumLuminance == 0.18 / 128)
    }

    @Test("Patch measurement: the area-weighted mean; any channel of any sample in the clip plateau marks it clipped; luminance of the mean")
    func patchMeasurement() {
        // A horizontal ramp R = x, G = 0.5, B = 0.25 on a 40×30 surface at scale 2.5.
        func ramp(_ x: Int, _ y: Int) -> (Double, Double, Double) { (Double(x), 0.5, 0.25) }
        let partial = WhiteBalancePatchSampler.measure(width: 40, height: 30, resolutionScale: 2.5, centerX: 13, centerY: 13, thresholds: [nil, nil, nil],
                                                       sample: ramp)
        // Columns 4, 5, 6 with weights 0.6, 1, 0.4: (2.4 + 5 + 2.4) / 2 = 4.9.
        #expect(abs(partial.mean[0] - 4.9) < 1e-9 && abs(partial.mean[1] - 0.5) < 1e-12 && abs(partial.mean[2] - 0.25) < 1e-12)
        #expect(partial.samples == 9 && partial.clippedSamples == 0 && partial.centerX == 13 && partial.centerY == 13)
        #expect(abs(partial.luminance - (0.2627 * 4.9 + 0.6780 * 0.5 + 0.0593 * 0.25)) < 1e-9)
        // Rule (a): a plateau threshold on red at 6: only column 6 reaches it (three rows).
        let clipped = WhiteBalancePatchSampler.measure(width: 40, height: 30, resolutionScale: 2.5, centerX: 13, centerY: 13, thresholds: [6, nil, nil],
                                                       sample: ramp)
        #expect(clipped.clippedSamples == 3 && clipped.mean == partial.mean, "the mean is measured either way; the caller rejects")
        // A threshold on a channel that never reaches it, or no plateau channel at all: unclipped.
        #expect(WhiteBalancePatchSampler.measure(width: 40, height: 30, resolutionScale: 2.5, centerX: 13, centerY: 13, thresholds: [nil, 0.9, 0.9],
                                                 sample: ramp).clippedSamples == 0)
        // Exactly at the threshold counts (≥), as the plateau rule says.
        #expect(WhiteBalancePatchSampler.measure(width: 40, height: 30, resolutionScale: 2.5, centerX: 13, centerY: 13, thresholds: [nil, 0.5, nil],
                                                 sample: ramp).clippedSamples == 9)
        // Rule (b): a patch darker than 0.18·2⁻⁷.
        let dark = WhiteBalancePatchSampler.measure(width: 8, height: 8, resolutionScale: 1, centerX: 4, centerY: 4, thresholds: [nil, nil, nil]) { _, _ in
            (0.001, 0.001, 0.001)
        }
        #expect(dark.luminance < WhiteBalancePatchSampler.minimumLuminance && dark.samples == 25)
        let gray = WhiteBalancePatchSampler.measure(width: 8, height: 8, resolutionScale: 1, centerX: 4, centerY: 4, thresholds: [nil, nil, nil]) { _, _ in
            (0.18, 0.18, 0.18)
        }
        #expect(abs(gray.luminance - 0.18) < 1e-12 && gray.luminance >= WhiteBalancePatchSampler.minimumLuminance)
    }

    @Test("Plateau thresholds come from the analysis image of the decode: (1 − 2⁻⁸)·M for a plateau-clipped channel, none otherwise")
    func plateauThresholds() {
        // 100×100: red is 1.0 on 10 % of the pixels (a plateau); green and blue reach their maximum
        // in one pixel only (1 of 10,000 is below the 0.05 % plateau fraction).
        let analysis = ToneAnalysis.make(width: 100, height: 100, channels: 3) { index in
            let pixel = index / 3, channel = index % 3
            if channel == 0 { return pixel % 10 == 0 ? 1.0 : 0.3 }
            return pixel == 0 ? 0.6 : 0.1
        }
        #expect(analysis.plateauChannels == [true, false, false])
        let thresholds = WhiteBalancePatchSampler.plateauThresholds(analysis)
        #expect(thresholds[1] == nil && thresholds[2] == nil)
        #expect(abs((thresholds[0] ?? 0) - (1 - 0x1p-8)) < 1e-12)
    }

    @Test("The same measurement on a surface texture reads only the patch's pixels and equals the pure one",
          .enabled(if: photoImagingComputeMetallib != nil))
    func patchOnTexture() throws {
        let context = S04CacheAndSchedulingTests.context
        let width = 40, height = 30
        let texture = try context.makeSurfaceTexture(width: width, height: height)
        var pixels = [Float16](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                pixels[(y * width + x) * 4] = Float16(Float(x) / 64)
                pixels[(y * width + x) * 4 + 1] = Float16(Float(y) / 64)
                pixels[(y * width + x) * 4 + 2] = 0.25
            }
        }
        pixels.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: width * 8)
        }
        for (cx, cy) in [(13, 13), (0, 0), (99, 74), (50, 40)] {
            let fromTexture = WhiteBalancePatchSampler.measure(surface: texture, resolutionScale: 2.5, centerX: cx, centerY: cy, patchSourcePixels: 5,
                                                               thresholds: [nil, nil, nil])
            let pure = WhiteBalancePatchSampler.measure(width: width, height: height, resolutionScale: 2.5, centerX: cx, centerY: cy,
                                                        thresholds: [nil, nil, nil]) { x, y in
                (Double(Float16(Float(x) / 64)), Double(Float16(Float(y) / 64)), 0.25)
            }
            #expect(fromTexture == pure, "\(cx), \(cy)")
        }
    }

    // MARK: Shared in-flight decodes (pure; S08 pre-build review, phase-2 item 1)

    @Test("Shared decode interest: a caller that leaves never takes the decode from the callers still waiting; the last one decides")
    func sharedDecodeInterest() {
        // Undo, then redo of one white balance: two callers of the same override decode.
        var interest = SharedDecodeInterest()
        interest.join(.activeFit)
        interest.join(.activeFit)
        #expect(interest.count == 2 && interest.mostUrgent == .activeFit)
        let superseded = interest.leave(.activeFit, givesUpWhenAlone: true, current: .activeFit)
        #expect(superseded == .kept(demoteTo: nil), "the superseded caller leaves; the other still waits, so nothing is cancelled")
        #expect(interest.count == 1)
        let last = interest.leave(.activeFit, givesUpWhenAlone: true, current: .activeFit)
        #expect(last == .abandon, "the last caller of an override decode")
        #expect(interest.count == 0 && interest.mostUrgent == nil)

        // An active caller joined a prefetch: the prefetch giving up does not cancel the active decode.
        var mixed = SharedDecodeInterest()
        mixed.join(.prefetch)
        mixed.join(.activeFit)
        let prefetchLeft = mixed.leave(.prefetch, givesUpWhenAlone: true, current: .activeFit)
        #expect(prefetchLeft == .kept(demoteTo: nil))
        let activeLeft = mixed.leave(.activeFit, givesUpWhenAlone: false, current: .activeFit)
        #expect(activeLeft == .demoteToPrefetch, "an abandoned active decode still fills the cache, at prefetch priority")

        // The active caller leaves first: the decode goes on for the prefetch, at the prefetch's priority.
        var demoted = SharedDecodeInterest()
        demoted.join(.activeFit)
        demoted.join(.prefetch)
        let activeFirst = demoted.leave(.activeFit, givesUpWhenAlone: false, current: .activeFit)
        #expect(activeFirst == .kept(demoteTo: .prefetch))
        let prefetchLast = demoted.leave(.prefetch, givesUpWhenAlone: true, current: .prefetch)
        #expect(prefetchLast == .abandon)

        // A single caller behaves as before the review.
        var single = SharedDecodeInterest()
        single.join(.prefetch)
        let singlePrefetch = single.leave(.prefetch, givesUpWhenAlone: true, current: .prefetch)
        #expect(singlePrefetch == .abandon)
        var active = SharedDecodeInterest()
        active.join(.activeFit)
        let singleActive = active.leave(.activeFit, givesUpWhenAlone: false, current: .activeFit)
        #expect(singleActive == .demoteToPrefetch)
        // A leave that was never joined (the entry was replaced) changes nothing.
        var other = SharedDecodeInterest()
        other.join(.activeFit)
        let stranger = other.leave(.export, givesUpWhenAlone: true, current: .activeFit)
        #expect(stranger == .kept(demoteTo: nil))
        #expect(other.count == 1)
    }

    // MARK: Overrides in the engine (synthetic; no RAW decode)

    @Test("Resolved inspections: As Shot is the base itself; each override set is another configuration with its own hash; the base defaults stay",
          .enabled(if: photoImagingComputeMetallib != nil))
    func resolvedInspections() throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = Self.source(1)
        let base = try engine.makeSourceInspection(Self.rawInspection(controls: Self.whiteBalanceControls), source: source, decoderSelection: "test")
        let unchanged = try engine.resolvedInspection(base, overrides: .none)
        #expect(unchanged == base)
        let warm = try engine.resolvedInspection(base, overrides: Self.overrides(6200, 16))
        #expect(warm.configHash != base.configHash && warm.config?.overrides == Self.overrides(6200, 16))
        #expect(warm.config?.controls == base.config?.controls && warm.inspection == base.inspection, "the read-back defaults remain recorded")
        let warmBytes = try #require(warm.config).encoded()
        #expect(warm.configHash == TestDigester().sha256(of: warmBytes), "the hash of the resolved configuration's bytes")
        let cached = try engine.resolvedInspection(base, overrides: Self.overrides(6200, 16))
        #expect(cached == warm, "served from the bounded cache")
        var hashes = Set([base.configHash, warm.configHash])
        for (temperature, tint) in [(6201, 16), (6200, 17), (5275, 16), (2000, -150), (50000, 150)] {
            let other = try engine.resolvedInspection(base, overrides: Self.overrides(temperature, tint))
            #expect(hashes.insert(other.configHash).inserted, "\(temperature), \(tint)")
        }
        // Resolving from an already resolved inspection replaces the set.
        let backToAsShot = try engine.resolvedInspection(warm, overrides: .none)
        #expect(backToAsShot.configHash == base.configHash && backToAsShot.config?.overrides.isEmpty == true)
        let fromWarm = try engine.resolvedInspection(warm, overrides: Self.overrides(4000, 0))
        let fromBase = try engine.resolvedInspection(base, overrides: Self.overrides(4000, 0))
        #expect(fromWarm.configHash == fromBase.configHash)
        // The cache is bounded.
        for index in 0..<(DevelopRenderEngine.resolvedInspectionLimit + 40) {
            _ = try engine.resolvedInspection(base, overrides: Self.overrides(2000 + index, 0))
        }
        let kept = engine.providerStage.withLock { $0.resolved.count }
        #expect(kept <= DevelopRenderEngine.resolvedInspectionLimit && kept > 0)
    }

    @Test("A provider without the controls refuses the override, typed and permanent, at resolve, render, histogram, Auto Tone and pick; As Shot renders",
          .enabled(if: photoImagingMetallib != nil))
    func providerWithoutControls() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let source = Self.source(2)
        // The test pattern stands for a provider that reports no kelvin controls (as the rendered-file provider does).
        let base = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        #expect(!base.inspection.whiteBalanceSupport.isSupported)
        let balanced = DevelopValues(whiteBalance: .clamping(temperature: 5300, tint: 16))
        let refused = caughtPhotoError { _ = try engine.resolvedInspection(base, overrides: balanced.providerOverrides) }
        #expect(refused?.code == .unsupportedOperation && refused?.retryability == .permanent)
        #expect(refused?.safeDiagnostic.hasPrefix(DecodeConfig.overrideUnsupportedDiagnostic) == true)
        #expect(engine.hasFitSurface(for: source) && engine.hasFitSurface(for: source, overrides: .none))
        #expect(!engine.hasFitSurface(for: source, overrides: balanced.providerOverrides), "there is no surface of a decode that cannot exist")
        for interaction in [RenderInteraction.settled, .providerDrag] {
            do {
                _ = try await engine.render(Self.request(source, values: balanced, interaction: interaction, canvas: (640, 426)))
                Issue.record("a white balance on a provider without the controls must not render (\(interaction))")
            } catch {
                #expect((error as? PhotoError)?.code == .unsupportedOperation, "\(interaction): never rendered as if it were As Shot")
            }
        }
        let histogram = await engine.histogram(Self.request(source, values: balanced, canvas: (640, 426)))
        #expect(histogram == nil, "no histogram of a decode that cannot exist")
        do {
            _ = try await engine.pickWhiteBalance(source, overrides: .none, at: .center)
            Issue.record("the selector must refuse a provider without white balance")
        } catch {
            #expect((error as? PhotoError)?.code == .unsupportedOperation)
            #expect((error as? PhotoError)?.safeDiagnostic == WhiteBalanceSupport.notRawReason)
        }
        // As Shot is untouched: an exact frame, also when a drag tick asks (no override: no drag preview).
        for interaction in [RenderInteraction.settled, .providerDrag] {
            let frame = try await engine.render(Self.request(source, values: DevelopValues(exposure: .clamping(hundredths: 50)), interaction: interaction,
                                                             canvas: (640, 426)))
            // S09b (ADR-063): the fit view from the fit surface is the fast tier and says so; it is no drag preview.
            #expect(frame.identity.approximation == .none && frame.identity.isExact
                && frame.tier == .fast && frame.approximation == RenderTier.fast.fitApproximation, "\(interaction)")
        }
        _ = try await engine.autoTone(source, overrides: .none) // As Shot: Auto Tone still analyzes this decode
        engine.endProviderDrag() // nothing to release: harmless
        let statistics = engine.statistics()
        #expect(statistics.providerDragDecodes == 0 && statistics.providerDragSessionsEnded == 0 && statistics.overrideFitDecodes == 0)
        #expect(statistics.whiteBalancePicks == 0, "a refused pick measured nothing")
    }

    @Test("A leased photo protects only its most recently used surface: earlier white balances stay for undo as ordinary, bounded LRU entries")
    func leasedPhotoKeepsOneProtectedSurface() throws {
        typealias Cache = S04CacheAndSchedulingTests
        let entry = 64 * 64 * 8
        let cache = MaterializedPreviewCache(limitBytes: entry * 2)
        let source = TestDigester().sha256(of: Data([0x58]))
        func key(_ n: UInt8) -> MaterializedPreviewCache.Key {
            MaterializedPreviewCache.Key(sourceHash: source, orientation: 1, configHash: TestDigester().sha256(of: Data([n])))
        }
        cache.pin([source])
        for n in UInt8(1)...5 { cache.insert(try Cache.lease(side: 64), inspection: Cache.inspection, for: key(n)) }
        #expect(cache.statistics.entries == 2 && cache.statistics.bytes <= entry * 2, "five white balances of the active photo stay bounded")
        #expect(cache.contains(key(5)) && cache.contains(key(4)), "the newest is protected; the previous one stays for undo")
        _ = cache.lookup(key(4)) // undo: the previous white balance is the one shown again
        cache.evictUnleased()
        #expect(cache.statistics.entries == 1 && cache.contains(key(4)), "a memory warning keeps only the surface in use")
    }

    // MARK: Real public R7 files (explicit corpus only; NOT RUN otherwise)

    static func r7Files(_ limit: Int) -> [URL] {
        Array(Real.corpusFiles(["r7"]).prefix(limit))
    }

    static func decode(_ handle: RawSourceHandle, _ config: DecodeConfig, longEdge: Int) throws -> [Float16] {
        let hash = TestDigester().sha256(of: try config.encoded())
        return readTexture(try Real.provider.decodeFit(handle, config: config, configHash: hash, longEdge: longEdge).texture)
    }

    @Test("WB-F3: an override reads back from the configured filter (T ± 0.5 K, tint ± 0.05); As Shot reads back the inspected floats exactly",
          .enabled(if: corpusFolder != nil))
    func f3RoundTrip() throws {
        var rows: [[String: Any]] = []
        for url in Self.r7Files(8) {
            let handle = try Real.handle(url)
            let inspection = Real.provider.inspect(handle)
            #expect(inspection.whiteBalanceSupport == .supported, "an R7 RAW has kelvin white balance")
            let asShot = try #require(AsShotWhiteBalance(inspection: inspection))
            let (base, _) = Real.config(handle, inspection)
            let plain = try Real.provider.configuredFilter(handle, config: base)
            #expect(abs(Double(plain.neutralTemperature) - asShot.temperature) <= 0.5 && abs(Double(plain.neutralTint) - asShot.tint) <= 0.05,
                    "As Shot is set as it was read back")
            rows.append(["file": url.lastPathComponent, "asShotReadbackExact":
                    Double(plain.neutralTemperature) == asShot.temperature && Double(plain.neutralTint) == asShot.tint])
            // WB-F3 asserts 5300 / +16 and the rounded As-Shot pair; the range ends are recorded
            // (E-WB-API: the provider does not clamp), not asserted.
            for (temperature, tint, asserted) in [(5300, 16, true), (asShot.displayTemperature, asShot.displayTint, true), (2000, -150, false),
                                                  (50000, 150, false)] {
                let config = try base.applying(Self.overrides(temperature, tint))
                let filter = try Real.provider.configuredFilter(handle, config: config)
                let readTemperature = Double(filter.neutralTemperature), readTint = Double(filter.neutralTint)
                #expect(readTemperature.isFinite && readTint.isFinite)
                if asserted {
                    #expect(abs(readTemperature - Double(temperature)) <= 0.5, "\(url.lastPathComponent): \(temperature) K read back \(readTemperature)")
                    #expect(abs(readTint - Double(tint)) <= 0.05, "\(url.lastPathComponent): tint \(tint) read back \(readTint)")
                    // The reused-filter path (the drag session) sets the same values.
                    Real.provider.applyOverridableControls(plain, config: config)
                    #expect(abs(Double(plain.neutralTemperature) - readTemperature) <= 0.5 && abs(Double(plain.neutralTint) - readTint) <= 0.05)
                }
                rows.append(["file": url.lastPathComponent, "set": [temperature, tint], "readback": [readTemperature, readTint], "asserted": asserted])
            }
            rows.append(["file": url.lastPathComponent, "asShot": [asShot.temperature, asShot.tint],
                         "shown": [asShot.displayTemperature, asShot.displayTint]])
        }
        #expect(!rows.isEmpty)
        writeS08Evidence("WB-F3-roundtrip.json", ["rows": rows])
    }

    @Test("WB-F1: As Shot through the override machinery is the same configuration and the same pixels; a custom white balance is another surface",
          .enabled(if: corpusFolder != nil && photoImagingComputeMetallib != nil))
    func f1AsShotIdentity() throws {
        let url = try #require(Self.r7Files(1).first)
        let handle = try Real.handle(url)
        let inspection = Real.provider.inspect(handle)
        let (base, _) = Real.config(handle, inspection)
        let first = try Self.decode(handle, base, longEdge: 512)
        let asShotConfig = try base.applying(.none)
        #expect(asShotConfig == base, "no override: the configuration (and its hash) is the base itself")
        let baseBytes = try base.encoded()
        #expect(String(decoding: baseBytes, as: UTF8.self).contains("\"overrides\":{}"), "the empty override set is recorded")
        let again = try Self.decode(handle, asShotConfig, longEdge: 512)
        #expect(first == again, "As Shot decodes the same pixels, bit for bit")
        let asShot = try #require(AsShotWhiteBalance(inspection: inspection))
        let warm = try Self.decode(handle, try base.applying(Self.overrides(asShot.displayTemperature + 1500, asShot.displayTint)), longEdge: 512)
        #expect(warm != first && warm.count == first.count)
        // Custom at the rounded As-Shot integers is close to As Shot but is its own decode (reported, not asserted equal).
        let rounded = try Self.decode(handle, try base.applying(Self.overrides(asShot.displayTemperature, asShot.displayTint)), longEdge: 512)
        var maximum = 0.0
        for index in first.indices where index % 4 != 3 { maximum = max(maximum, abs(Double(rounded[index]) - Double(first[index]))) }
        writeS08Evidence("WB-F1-as-shot.json", [
            "file": url.lastPathComponent, "asShot": [asShot.temperature, asShot.tint], "bitIdentical": first == again,
            "roundedCustomMaxAbsDifference": maximum, "roundedCustomIdentical": rounded == first,
        ])
    }

    @Test("WB-F4: on 8 R7 files the neutral pixels get warmer (Oklab b rises) with every temperature step and more magenta (a rises) with every tint step",
          .enabled(if: corpusFolder != nil && photoImagingComputeMetallib != nil))
    func f4Monotonic() throws {
        var rows: [[String: Any]] = []
        for url in Self.r7Files(8) {
            let handle = try Real.handle(url)
            let inspection = Real.provider.inspect(handle)
            let asShot = try #require(AsShotWhiteBalance(inspection: inspection))
            let (base, _) = Real.config(handle, inspection)
            let reference = try Self.decode(handle, base, longEdge: 512)
            let mask = S08Oklab.neutralMask(reference)
            guard mask.filter({ $0 }).count >= 500 else {
                rows.append(["file": url.lastPathComponent, "result": "NOT RUN: fewer than 500 near-neutral unclipped pixels"])
                continue
            }
            var temperatureB: [Double] = []
            for delta in [-2000, -1000, -500, 500, 1000, 2000] {
                let config = try base.applying(Self.overrides(asShot.displayTemperature + delta, asShot.displayTint))
                temperatureB.append(S08Oklab.mean(try Self.decode(handle, config, longEdge: 512), mask: mask).b)
            }
            var tintA: [Double] = []
            for delta in [-50, -25, 25, 50] {
                let config = try base.applying(Self.overrides(asShot.displayTemperature, asShot.displayTint + delta))
                tintA.append(S08Oklab.mean(try Self.decode(handle, config, longEdge: 512), mask: mask).a)
            }
            #expect(zip(temperatureB, temperatureB.dropFirst()).allSatisfy { $0 < $1 }, "\(url.lastPathComponent): b by temperature \(temperatureB)")
            #expect(zip(tintA, tintA.dropFirst()).allSatisfy { $0 < $1 }, "\(url.lastPathComponent): a by tint \(tintA) (+ is magenta, E-WB-API)")
            rows.append(["file": url.lastPathComponent, "maskPixels": mask.filter { $0 }.count, "meanBByTemperature": temperatureB, "meanAByTint": tintA])
        }
        #expect(rows.contains { $0["meanBByTemperature"] != nil }, "at least one file had enough neutral pixels")
        writeS08Evidence("WB-F4-monotonic.json", ["temperatureDeltas": [-2000, -1000, -500, 500, 1000, 2000], "tintDeltas": [-50, -25, 25, 50], "rows": rows])
    }

    @Test("The drag frame: a reused session gives the same pixels as a fresh one at each value (exact color), at the strategy's scale",
          .enabled(if: corpusFolder != nil && photoImagingComputeMetallib != nil))
    func dragFrame() throws {
        let url = try #require(Self.r7Files(1).first)
        let handle = try Real.handle(url)
        let inspection = Real.provider.inspect(handle)
        let (base, baseHash) = Real.config(handle, inspection)
        let key = MaterializedPreviewCache.Key(sourceHash: handle.sourceHash, orientation: handle.orientation.rawValue, configHash: baseHash)
        let scale = ProviderDragStrategy.selected.scale(canvasLongEdge: 1840, nativeLongEdge: max(inspection.nativeWidth, inspection.nativeHeight))
        let session = try Real.provider.makeDragSession(handle, base: base, key: key)
        var rows: [[String: Any]] = []
        for (temperature, tint) in [(4300, 10), (6800, 10), (6800, 40), (4300, 10)] {
            let config = try base.applying(Self.overrides(temperature, tint))
            let started = MetalRenderContext.now()
            let reused = try Real.provider.decodeDragFrame(handle, session: session, config: config, configHash: baseHash, scale: scale, draft: false)
            let seconds = MetalRenderContext.now() - started
            let fresh = try Real.provider.decodeDragFrame(handle, session: try Real.provider.makeDragSession(handle, base: base, key: key),
                                                          config: config, configHash: baseHash, scale: scale, draft: false)
            #expect(readTexture(reused.texture) == readTexture(fresh.texture), "\(temperature) K, tint \(tint): reused equals fresh")
            #expect(max(reused.descriptor.width, reused.descriptor.height) <= 921 && max(reused.descriptor.width, reused.descriptor.height) >= 918,
                    "half of an 1840 px canvas: \(reused.descriptor.width)x\(reused.descriptor.height)")
            #expect(abs(reused.descriptor.resolutionScale - 1 / scale) < 1e-9 && reused.descriptor.storageOwner == "PhotoImaging.ProviderDragFrame")
            #expect(reused.fullWidth == handle.orientation.orientedSize(width: inspection.nativeWidth, height: inspection.nativeHeight).width)
            rows.append(["set": [temperature, tint], "seconds": seconds, "width": reused.descriptor.width, "height": reused.descriptor.height])
        }
        #expect(session.renders == 4)
        // Timing here is indicative only (a shared machine, no lease); E-WB-DRAG measures it in phase 2.
        writeS08Evidence("drag-frame.json", ["file": url.lastPathComponent, "scale": scale, "label": "indicative only; not E-WB-DRAG", "rows": rows])
    }

    @Test("The engine: a white balance is its own fit surface (As Shot stays for undo); the settled frame is exact; a drag tick is a scale preview; the session ends",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil))
    func engineSettledAndDrag() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(Self.r7Files(1).first)
        let handle = try Real.handle(url)
        let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        let asShot = try #require(AsShotWhiteBalance(inspection: base.inspection))
        _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
        let warm = DevelopValues(whiteBalance: .clamping(temperature: asShot.displayTemperature + 1500, tint: asShot.displayTint))
        #expect(engine.hasFitSurface(for: handle, overrides: .none) && !engine.hasFitSurface(for: handle, overrides: warm.providerOverrides))
        // A settled request before its surface exists fails transiently (the coordinator materializes first).
        do {
            _ = try await engine.render(Self.request(handle, values: warm))
            Issue.record("no surface yet")
        } catch {
            #expect((error as? PhotoError)?.code == .resourceUnavailable && (error as? PhotoError)?.retryability == .transient)
        }
        // A drag tick is answered by the preview: exact color at half the canvas resolution, upsampled to the fit frame.
        let tick = try await engine.render(Self.request(handle, values: warm, interaction: .providerDrag))
        #expect(tick.identity.approximation == .scale && !tick.identity.isExact && tick.identity.quality == .fit)
        #expect(tick.approximation == ProviderDragStrategy.selected.frameLabel)
        let tickSize = (tick.texture.width, tick.texture.height)
        let cooler = DevelopValues(whiteBalance: .clamping(temperature: asShot.displayTemperature - 1000, tint: asShot.displayTint))
        _ = try await engine.render(Self.request(handle, values: cooler, interaction: .providerDrag))
        #expect(engine.statistics().providerDragDecodes == 2 && engine.statistics().fitCacheEntries == 1, "drag frames never enter the fit LRU")
        let sessionKept = engine.providerStage.withLock { $0.session != nil }
        #expect(sessionKept, "the session is kept for the next tick")
        engine.endProviderDrag()
        let sessionReleased = engine.providerStage.withLock { $0.session == nil }
        #expect(sessionReleased && engine.statistics().providerDragSessionsEnded == 1)
        // Gesture end: the exact surface, then the exact frame; As Shot is still cached (undo is a hit).
        let resolved = try engine.resolvedInspection(base, overrides: warm.providerOverrides)
        let descriptor = try await engine.materializeFit(handle, inspection: resolved, priority: .activeFit)
        #expect(descriptor.sourceConfigHash == resolved.configHash && descriptor.sourceConfigHash != base.configHash)
        #expect(engine.statistics().fitCacheEntries == 2 && engine.statistics().overrideFitDecodes == 1)
        let settled = try await engine.render(Self.request(handle, values: warm))
        // S09b (ADR-063): the settled fit-surface frame is exact for its identity and carries the fast-tier label.
        #expect(settled.identity.approximation == .none && settled.identity.isExact
            && settled.tier == .fast && settled.approximation == RenderTier.fast.fitApproximation)
        #expect(tickSize == (settled.texture.width, settled.texture.height), "the preview is presented at the settled frame's size: \(tickSize)")
        // With its surface present, a drag tick of the same value takes the exact path too.
        let exactTick = try await engine.render(Self.request(handle, values: warm, interaction: .providerDrag))
        #expect(exactTick.identity.approximation == .none)
        let decodes = engine.statistics().fitDecodes
        _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
        _ = try await engine.render(Self.request(handle, values: .identity))
        #expect(engine.statistics().fitDecodes == decodes, "back to As Shot: no decode")
        // The warm frame is warmer than As Shot at the same sample points (red over blue rises).
        let points = ViewGeometry.samplePoints
        let asShotRequest = Self.request(handle, values: .identity)
        let warmRequest = Self.request(handle, values: warm)
        let asShotFrame = try await engine.render(asShotRequest)
        let asShotSampled = await engine.sample(asShotFrame, request: asShotRequest, points: points)
        let warmSampled = await engine.sample(settled, request: warmRequest, points: points)
        let asShotSamples = try #require(asShotSampled)
        let warmSamples = try #require(warmSampled)
        var warmer = 0
        for (cool, hot) in zip(asShotSamples.points, warmSamples.points) where cool.working[2] > 1e-4 && hot.working[2] > 1e-4 {
            if hot.working[0] / hot.working[2] > cool.working[0] / cool.working[2] { warmer += 1 }
        }
        #expect(warmer >= 7, "\(warmer) of 9 sample points are warmer")
        // Histogram and Auto Tone follow the decode with the white balance.
        let histogram = await engine.histogram(warmRequest)
        #expect(histogram != nil)
        _ = try await engine.autoTone(handle, overrides: warm.providerOverrides)
        #expect(engine.statistics().toneAnalysisCacheEntries >= 1)
    }

    @Test("A shared in-flight decode on a real file: a cancelled caller never fails the caller still waiting; undo then redo of one white balance within one decode gets its surface",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil), .timeLimit(.minutes(5)))
    func sharedDecodeUndoRedo() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(Self.r7Files(1).first)
        let handle = try Real.handle(url)
        let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
        let asShot = try #require(AsShotWhiteBalance(inspection: base.inspection))
        _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
        func inspection(_ kelvin: Int) throws -> SourceInspection {
            let values = DevelopValues(whiteBalance: .clamping(temperature: asShot.displayTemperature + kelvin, tint: asShot.displayTint))
            return try engine.resolvedInspection(base, overrides: values.providerOverrides)
        }
        // ADR-091 item 5: a decode that failed (for example refused for memory) is recorded with its
        // error and the engine's admission counters, instead of surfacing only as a deadline below.
        let decodeErrors = Protected([String]())
        func decode(_ label: String, _ inspection: SourceInspection) -> Task<BufferDescriptor, Error> {
            Task {
                do {
                    return try await engine.materializeFit(handle, inspection: inspection, priority: .activeFit)
                } catch {
                    if (error as? PhotoError)?.code != .cancelled { decodeErrors.withLock { $0.append("\(label): \(error)") } }
                    throw error
                }
            }
        }
        func admissionFacts() -> String {
            let statistics = engine.statistics()
            return "admission: waits \(statistics.admissionWaits), timeouts \(statistics.admissionWaitTimeouts), refusals "
                + "\(statistics.admissionRefusals), footprint \(statistics.lastAdmissionFootprintBytes)"
        }
        func waitForWaiters(_ count: Int, _ inspection: SourceInspection) async throws {
            let deadline = Date().addingTimeInterval(30)
            while engine.fitDecodeWaiters(for: handle, inspection: inspection) < count {
                let failed = decodeErrors.withLock { $0 }
                if !failed.isEmpty {
                    writeS08Evidence("shared-decode-failure.json", ["errors": failed, "admission": admissionFacts()])
                    try #require(failed.isEmpty, "a decode failed while waiting for \(count) callers: \(failed); \(admissionFacts())")
                }
                try #require(Date() < deadline, "the decode never had \(count) waiting callers; decode errors: \(failed); \(admissionFacts())")
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        // (a) Two callers share one decode; the first is cancelled (superseded); the second still gets the surface.
        // The lane is busy with another white balance first, so the shared decode is still queued when they join.
        let ahead = try inspection(-2000)
        let leading = decode("leading", ahead)
        try await waitForWaiters(1, ahead)
        let warm = try inspection(1500)
        let first = decode("first", warm)
        try await waitForWaiters(1, warm)
        let second = decode("second", warm)
        try await waitForWaiters(2, warm)
        first.cancel()
        let shared = try await second.value
        #expect(shared.sourceConfigHash == warm.configHash, "the caller that kept waiting has its surface")
        _ = await first.result
        _ = try await leading.value
        #expect(engine.fitDecodeWaiters(for: handle, inspection: warm) == 0)

        // (b) Undo, then redo within one decode: the lane is busy with another white balance, the wanted one is
        // queued behind it, its only caller is cancelled (undo), and the same value is asked for again (redo).
        let busy = try inspection(-1000)
        let wanted = try inspection(2500)
        let occupying = decode("occupying", busy)
        try await waitForWaiters(1, busy)
        let undone = decode("undone", wanted)
        try await waitForWaiters(1, wanted)
        undone.cancel()
        let redone = try await engine.materializeFit(handle, inspection: wanted, priority: .activeFit)
        #expect(redone.sourceConfigHash == wanted.configHash, "redo of the same white balance has its surface (never `cancelled`)")
        _ = await undone.result
        _ = try await occupying.value
        let rendered = try await engine.render(Self.request(handle, values: DevelopValues(
            whiteBalance: .clamping(temperature: asShot.displayTemperature + 2500, tint: asShot.displayTint))))
        #expect(rendered.identity.isExact)
        writeS08Evidence("shared-decode.json", ["file": url.lastPathComponent, "reissues": engine.statistics().fitDecodeReissues,
                                                "overrideFitDecodes": engine.statistics().overrideFitDecodes])
    }

    @Test("The selector on a real file: a patch is measured and the provider's neutral for it is returned; a pick at a plateau is rejected; outside is refused",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil))
    func selector() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        var rows: [[String: Any]] = []
        for url in Self.r7Files(4) {
            let handle = try Real.handle(url)
            let base = try await engine.inspect(handle, decoderSelection: RecipeProviderConfig.providerDefault, priority: .activeFit)
            _ = try await engine.materializeFit(handle, inspection: base, priority: .activeFit)
            let outside = try await engine.pickWhiteBalance(handle, overrides: .none, at: NormalizedPoint(x: 1.2, y: 0.5))
            #expect(outside == .rejected(.outsideImage, patch: nil))
            for point in ViewGeometry.samplePoints {
                let pick = try await engine.pickWhiteBalance(handle, overrides: .none, at: point)
                switch pick {
                case let .neutral(temperature, tint, patch):
                    #expect(temperature.isFinite && tint.isFinite && temperature > 0 && patch.clippedSamples == 0)
                    #expect(patch.luminance >= WhiteBalancePatchSampler.minimumLuminance && patch.samples >= 1)
                    let stored = WhiteBalanceSetting.fromPick(temperature: temperature, tint: tint)
                    rows.append(["file": url.lastPathComponent, "u": point.x, "v": point.y, "result": "neutral", "temperature": temperature,
                                 "tint": tint, "stored": [stored.setting.temperature ?? 0, stored.setting.tint ?? 0], "clamped": stored.clamped,
                                 "patchMean": patch.mean])
                case let .rejected(reason, patch):
                    #expect(reason == .clipped || reason == .tooDark)
                    rows.append(["file": url.lastPathComponent, "u": point.x, "v": point.y, "result": reason.rawValue,
                                 "clippedSamples": patch?.clippedSamples ?? 0])
                }
            }
        }
        #expect(rows.contains { $0["result"] as? String == "neutral" }, "at least one of the sample points gave a neutral")
        #expect(engine.statistics().whiteBalancePicks == rows.count + Self.r7Files(4).count)
        // The acceptance of the selector (ΔE00, rejection on marked plateaus, latency) is the phase-2 check (operator sheet 6.2).
        writeS08Evidence("selector-readback.json", ["label": "structural only; the acceptance is operator sheet 6.2 in phase 2", "rows": rows])
    }

    @Test("Export renders the recipe's white balance through the same decode configuration: the raster differs from As Shot in the warm direction",
          .enabled(if: corpusFolder != nil && photoImagingMetallib != nil))
    func exportWithWhiteBalance() async throws {
        let engine = try Self.engine()
        defer { engine.shutdown() }
        let url = try #require(Self.r7Files(1).first)
        let handle = try Real.handle(url)
        let inspection = try await engine.inspectForExport(handle)
        let asShot = try #require(AsShotWhiteBalance(inspection: inspection.inspection))
        let plain = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero)
        let warm = plain.with(whiteBalance: .clamping(temperature: asShot.displayTemperature + 1500, tint: asShot.displayTint)).upgradedToCurrentGraph()
        func means(_ recipe: DevelopRecipe) async throws -> [Double] {
            try await engine.withExportLease { lease -> [Double] in
                let outcome = try lease.render(ExportRenderRequest(source: handle, inspection: inspection, recipe: recipe, bitDepth: 8)) { _ in }
                var sums = [0.0, 0.0, 0.0]
                let raster = outcome.raster
                var count = 0.0
                for row in stride(from: 0, to: raster.height, by: 16) {
                    for column in stride(from: 0, to: raster.width, by: 16) {
                        let offset = row * raster.rowBytes + column * 3
                        for channel in 0..<3 { sums[channel] += Double(raster.bytes[offset + channel]) }
                        count += 1
                    }
                }
                return sums.map { $0 / max(count, 1) }
            }
        }
        let plainMeans = try await means(plain)
        let warmMeans = try await means(warm)
        #expect(warmMeans != plainMeans && warmMeans[0] - warmMeans[2] > plainMeans[0] - plainMeans[2], "warmer: red rises against blue")
        writeS08Evidence("export-white-balance.json", ["file": url.lastPathComponent, "asShotMeans": plainMeans, "warmMeans": warmMeans])
    }
}
