import Foundation
import Testing
@testable import PhotoDomain

/// S21b domain tests (S21 brief 6.2): T21-5, the resize dimension table (every mode, rounding
/// edges, 1-px results, Don't enlarge, inches and centimetres with ppi, megapixel product ≤ target,
/// the refusals), the settings' validation and canonical bytes with resize and sharpening, the
/// output sharpening constants, and the item estimate with an output stage.
///
/// The table `Tests/Fixtures/resample/target-sizes.json` is written by the **independent Python
/// rule** (Tests/IndependentVerifier/export_output_size.py, exact rational arithmetic); the Swift
/// rule must give the same size or the same refusal for all of its cases, and the hand-computed
/// cases below pin the brief's formulas without either implementation.
@Suite("S21b domain: resize target size (T21-5), output sharpening constants, settings and estimates")
struct S21bResizeSpecTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/resample", directoryHint: .isDirectory)

    static func resize(_ mode: ExportResizeMode, _ a: String? = nil, _ b: String? = nil, unit: ExportResizeUnit = .px,
                       dontEnlarge: Bool = true, ppi: Int = 240) -> ExportResizeSettings {
        ExportResizeSettings(mode: mode, a: a.flatMap { Decimal(string: $0) }, b: b.flatMap { Decimal(string: $0) }, unit: unit,
                             dontEnlarge: dontEnlarge, ppi: ppi)
    }

    static func size(_ settings: ExportResizeSettings, _ width: Int, _ height: Int) -> OutputPixelSize? {
        try? settings.outputSize(sourceWidth: width, sourceHeight: height).get()
    }

    static func refusal(_ settings: ExportResizeSettings, _ width: Int, _ height: Int) -> ResizeRefusal? {
        if case .failure(let refusal) = settings.outputSize(sourceWidth: width, sourceHeight: height) { return refusal }
        return nil
    }

    // MARK: T21-5

    @Test("T21-5: the Swift target-size rule equals the independent Python rule on every case of the committed table (all modes, units, Don't enlarge, refusals)")
    func tableFromTheIndependentRule() throws {
        let data = try Data(contentsOf: Self.fixtures.appending(path: "target-sizes.json"))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try #require(root["cases"] as? [[String: Any]])
        #expect(cases.count >= 60, "the brief asks for at least 60 cases; the table has \(cases.count)")
        var modes: Set<String> = []
        var refusals = 0
        for (index, entry) in cases.enumerated() {
            let source = try #require(entry["source"] as? [Int])
            let settings = try #require(entry["resize"] as? [String: Any])
            let expected = try #require(entry["expected"] as? [String: Any])
            let modeName = try #require(settings["mode"] as? String)
            let mode = try #require(ExportResizeMode(rawValue: modeName))
            let unitName = try #require(settings["unit"] as? String)
            let unit = try #require(ExportResizeUnit(rawValue: unitName))
            modes.insert(modeName)
            let resize = Self.resize(mode, settings["a"] as? String, settings["b"] as? String, unit: unit,
                                     dontEnlarge: try #require(settings["dontEnlarge"] as? Bool), ppi: try #require(settings["ppi"] as? Int))
            #expect(resize.validationProblem() == nil, "case \(index) is a valid setting")
            let outcome = resize.outputSize(sourceWidth: source[0], sourceHeight: source[1])
            if let reason = expected["refused"] as? String {
                refusals += 1
                // ADR-115 D-3: no output megapixel limit (the table's former "62 MP" refusals are sizes now).
                let wanted: ResizeRefusal = reason.contains("4x") ? .enlargementOverLimit : .sideOverLimit
                #expect(outcome == .failure(wanted), "case \(index): \(source) \(settings) should be refused (\(reason)), got \(outcome)")
            } else {
                let wanted = OutputPixelSize(width: try #require(expected["width"] as? Int), height: try #require(expected["height"] as? Int))
                #expect(outcome == .success(wanted), "case \(index): \(source) \(settings) → \(wanted), got \(outcome)")
            }
        }
        #expect(modes == Set(ExportResizeMode.allCases.map(\.rawValue)), "every mode is in the table")
        #expect(refusals > 0)
    }

    @Test("T21-5: hand-computed sizes of the brief's formulas (R7 6960 × 4640, portrait, square, tiny)")
    func handComputedSizes() {
        // Long edge: the long side is exact; the short side is ⌊4640 · 2048 / 6960 + ½⌋ = ⌊1365.33 + ½⌋ = 1365.
        #expect(Self.size(Self.resize(.longEdge, "2048"), 6960, 4640) == OutputPixelSize(width: 2048, height: 1365))
        #expect(Self.size(Self.resize(.longEdge, "2048"), 4640, 6960) == OutputPixelSize(width: 1365, height: 2048))
        #expect(Self.size(Self.resize(.longEdge, "2048"), 4000, 4000) == OutputPixelSize(width: 2048, height: 2048))
        // Short edge: 6960 · 1080 / 4640 = 1620 exactly.
        #expect(Self.size(Self.resize(.shortEdge, "1080"), 6960, 4640) == OutputPixelSize(width: 1620, height: 1080))
        #expect(Self.size(Self.resize(.shortEdge, "1080"), 4640, 6960) == OutputPixelSize(width: 1080, height: 1620))
        // Width & height fit inside 1920 × 1080: s = min(1920/6960, 1080/4640) = 1080/4640; width 6960 · 1080 / 4640 = 1620.
        #expect(Self.size(Self.resize(.widthHeight, "1920", "1080"), 6960, 4640) == OutputPixelSize(width: 1620, height: 1080))
        // The same box on a portrait photo: s = min(1920/4640, 1080/6960); width 4640 · 1080 / 6960 = 720.
        #expect(Self.size(Self.resize(.widthHeight, "1920", "1080"), 4640, 6960) == OutputPixelSize(width: 720, height: 1080))
        // Dimensions are orientation-free: 3000 × 2000 and 2000 × 3000 give the same result either way round.
        for (a, b) in [("3000", "2000"), ("2000", "3000")] {
            #expect(Self.size(Self.resize(.dimensions, a, b), 6960, 4640) == OutputPixelSize(width: 3000, height: 2000))
            #expect(Self.size(Self.resize(.dimensions, a, b), 4640, 6960) == OutputPixelSize(width: 2000, height: 3000))
        }
        // Dimensions 1000 × 1000 on 3:2: the long edge constrains; short = ⌊4640 · 1000 / 6960 + ½⌋ = ⌊666.67 + ½⌋ = 667.
        #expect(Self.size(Self.resize(.dimensions, "1000", "1000"), 6960, 4640) == OutputPixelSize(width: 1000, height: 667))
        // Megapixels: both sides are floored. 8 MP of 3:2: ⌊√(8·10⁶ · 1.5)⌋ = ⌊3464.1⌋, ⌊√(8·10⁶ / 1.5)⌋ = ⌊2309.4⌋.
        #expect(Self.size(Self.resize(.megapixels, "8"), 6960, 4640) == OutputPixelSize(width: 3464, height: 2309))
        // Percent rounds both sides half up: 37 % of 6960 = 2575.2 → 2575; of 4640 = 1716.8 → 1717.
        #expect(Self.size(Self.resize(.percent, "37"), 6960, 4640) == OutputPixelSize(width: 2575, height: 1717))
        #expect(Self.size(Self.resize(.percent, "50"), 7, 5) == OutputPixelSize(width: 4, height: 3), "3.5 → 4 and 2.5 → 3 (half up)")
        // A side never becomes 0.
        #expect(Self.size(Self.resize(.longEdge, "1"), 6960, 4640) == OutputPixelSize(width: 1, height: 1))
        #expect(Self.size(Self.resize(.percent, "1"), 100, 3) == OutputPixelSize(width: 1, height: 1))
        #expect(Self.size(Self.resize(.longEdge, "50"), 100, 3) == OutputPixelSize(width: 50, height: 2), "1.5 → 2")
        // Original size is the identity.
        #expect(Self.size(.original, 6960, 4640) == OutputPixelSize(width: 6960, height: 4640))
    }

    @Test("T21-5: inches and centimetres use the settings' ppi, rounded half up (1 in = ppi px, 1 cm = ppi / 2.54 px)")
    func units() {
        // 10 in at 240 ppi = 2400 px; at 300 ppi = 3000 px.
        #expect(Self.size(Self.resize(.longEdge, "10", unit: .in), 6960, 4640) == OutputPixelSize(width: 2400, height: 1600))
        #expect(Self.size(Self.resize(.longEdge, "10", unit: .in, ppi: 300), 6960, 4640) == OutputPixelSize(width: 3000, height: 2000))
        // 20.5 cm at 240 ppi = 20.5 · 240 / 2.54 = 1937.008 → 1937 px; the short side ⌊4640 · 1937 / 6960 + ½⌋ = 1291.
        #expect(Self.size(Self.resize(.longEdge, "20.5", unit: .cm), 6960, 4640) == OutputPixelSize(width: 1937, height: 1291))
        // 2.54 cm is exactly one inch.
        #expect(Self.resize(.longEdge, "2.54", unit: .cm).pixels(Decimal(string: "2.54")) == 240)
        #expect(Self.resize(.longEdge, "0.0021", unit: .in).pixels(Decimal(string: "0.0021")) == 1, "0.504 px rounds to 1")
        #expect(Self.resize(.longEdge, "0.001", unit: .in).pixels(Decimal(string: "0.001")) == 1, "never 0 px")
        // 8 × 10 in on a landscape photo: the box is 1920 × 2400 px, the width constrains.
        #expect(Self.size(Self.resize(.widthHeight, "8", "10", unit: .in), 6960, 4640) == OutputPixelSize(width: 1920, height: 1280))
    }

    @Test("T21-5: Don't enlarge keeps a smaller photo at its own size; Enlarge is allowed only to 4× linear and 16,384 px a side (ADR-115 D-3: no megapixel limit), and is refused beyond, never reduced")
    func enlarging() {
        let source = OutputPixelSize(width: 1620, height: 1080)
        #expect(Self.size(Self.resize(.longEdge, "2048"), 1620, 1080) == source)
        #expect(Self.size(Self.resize(.megapixels, "8"), 1620, 1080) == source)
        #expect(Self.size(Self.resize(.percent, "200"), 1620, 1080) == source)
        #expect(Self.size(Self.resize(.longEdge, "1620"), 1620, 1080) == source, "s = 1 is the identity")
        // Enlarge on: 2048 / 1620 → short = ⌊1080 · 2048 / 1620 + ½⌋ = ⌊1365.33 + ½⌋ = 1365.
        #expect(Self.size(Self.resize(.longEdge, "2048", dontEnlarge: false), 1620, 1080) == OutputPixelSize(width: 2048, height: 1365))
        #expect(Self.size(Self.resize(.percent, "400", dontEnlarge: false), 1620, 1080) == OutputPixelSize(width: 6480, height: 4320))
        #expect(Self.refusal(Self.resize(.longEdge, "6481", dontEnlarge: false), 1620, 1080) == .enlargementOverLimit, "over 4×")
        #expect(Self.size(Self.resize(.longEdge, "6480", dontEnlarge: false), 1620, 1080) == OutputPixelSize(width: 6480, height: 4320), "exactly 4×")
        // 200 % of an R7 frame is 13,920 × 9,280 = 129 MP: exported (ADR-115 D-3; the item's estimate bounds it at admission).
        #expect(Self.size(Self.resize(.percent, "200", dontEnlarge: false), 6960, 4640) == OutputPixelSize(width: 13_920, height: 9_280))
        // 400 % of an R7 frame has a 27,840 px side.
        #expect(Self.refusal(Self.resize(.percent, "400", dontEnlarge: false), 6960, 4640) == .sideOverLimit)
        // 62 MP of 3:2 stays under 62,000,000 px.
        let largest = Self.size(Self.resize(.megapixels, "62", dontEnlarge: false), 6960, 4640)
        #expect(largest == OutputPixelSize(width: 9643, height: 6429) && (largest?.pixels ?? .max) <= 62_000_000)
        // A megapixel target over 16× the photo's pixels is over 4× linear.
        #expect(Self.refusal(Self.resize(.megapixels, "8", dontEnlarge: false), 100, 3) == .enlargementOverLimit)
    }

    @Test("ADR-115 D-3: a 102 MP medium-format source downsizes to any size up to its own, monotonically in the target; megapixel targets go to 268 MP")
    func mediumFormatDownsizeIsNotRefused() {
        // GFX 100 class, 11,648 × 8,736. The reviewer's case: long edge 11,000 px → 90.8 MP, refused by the 62 MP cap before.
        #expect(Self.size(Self.resize(.longEdge, "11000"), 11_648, 8_736) == OutputPixelSize(width: 11_000, height: 8_250))
        // Every long edge from 2,048 px to the source's own (and beyond, with Don't enlarge) gives a size, never a refusal,
        // and the output grows with the target.
        var previous = 0
        for longEdge in stride(from: 2_048, through: 12_000, by: 97) {
            guard let size = Self.size(Self.resize(.longEdge, "\(longEdge)"), 11_648, 8_736) else {
                Issue.record("long edge \(longEdge) px refused")
                continue
            }
            #expect(size.pixels >= previous, "monotonic at \(longEdge)")
            previous = size.pixels
        }
        #expect(Self.size(Self.resize(.megapixels, "90"), 11_648, 8_736).map { $0.pixels <= 90_000_000 && $0.pixels > 89_000_000 } == true)
        #expect(Self.size(Self.resize(.percent, "95"), 11_648, 8_736) == OutputPixelSize(width: 11_066, height: 8_299))
        // The megapixel field takes up to ⌊16,384² / 10⁶⌋ = 268 MP; the side limit still refuses per photo.
        #expect(ExportResizeLimits.maximumMegapixels == 268)
        #expect(Self.resize(.megapixels, "268", dontEnlarge: false).validationProblem() == nil)
        #expect(Self.resize(.megapixels, "268.0001", dontEnlarge: false).validationProblem()?.field == "a")
        #expect(Self.refusal(Self.resize(.megapixels, "268", dontEnlarge: false), 11_648, 8_736) == .sideOverLimit, "4:3 at 268 MP has a 18,903 px side")
        #expect(Self.refusal(Self.resize(.longEdge, "16385", dontEnlarge: false), 11_648, 8_736) == .sideOverLimit
            || Self.resize(.longEdge, "16385", dontEnlarge: false).validationProblem() != nil)
    }

    @Test("T21-5: megapixel mode never exceeds its target; the constrained side is always exact and the other never exceeds its bound",
          arguments: [(6960, 4640), (4640, 6960), (6000, 4000), (8256, 5504), (4000, 4000), (5472, 3648), (1234, 987), (101, 7)])
    func invariants(width: Int, height: Int) {
        for megapixels in ["0.0001", "0.3", "1", "2.5", "8", "12", "24"] {
            let settings = Self.resize(.megapixels, megapixels)
            guard let result = Self.size(settings, width, height) else { continue }
            let target = Int(truncating: NSDecimalNumber(decimal: Decimal(string: megapixels)! * 1_000_000))
            if result != OutputPixelSize(width: width, height: height) {
                #expect(result.pixels <= max(target, 1) || (result.width == 1 || result.height == 1),
                        "\(width)x\(height) at \(megapixels) MP → \(result)")
            }
        }
        for edge in [1, 2, 3, 640, 1080, 2048, 4095, 4096] {
            if let long = Self.size(Self.resize(.longEdge, "\(edge)"), width, height), edge < max(width, height) {
                #expect(max(long.width, long.height) == edge && min(long.width, long.height) <= edge && min(long.width, long.height) >= 1)
                #expect((long.width >= long.height) == (width >= height) || long.width == long.height, "orientation is kept")
            }
            if let short = Self.size(Self.resize(.shortEdge, "\(edge)"), width, height), edge < min(width, height) {
                #expect(min(short.width, short.height) == edge)
            }
            if let box = Self.size(Self.resize(.widthHeight, "\(edge)", "\(edge)"), width, height), edge < min(width, height) {
                #expect(box.width <= edge && box.height <= edge && (box.width == edge || box.height == edge))
            }
        }
    }

    // MARK: Settings

    @Test("Validation: each mode names the field of a missing, extra or out-of-range value; megapixels and percent have no unit; ppi is 1…9600")
    func validation() {
        func field(_ settings: ExportResizeSettings) -> String? { settings.validationProblem()?.field }
        #expect(field(.original) == nil)
        #expect(field(Self.resize(.none, "2048")) == "a", "original size takes no value")
        #expect(field(Self.resize(.longEdge)) == "a")
        #expect(field(Self.resize(.longEdge, "0")) == "a")
        #expect(field(Self.resize(.longEdge, "-5")) == "a")
        #expect(field(Self.resize(.longEdge, "2048", "1000")) == "b", "one value only")
        #expect(field(Self.resize(.longEdge, "16384")) == nil)
        #expect(field(Self.resize(.longEdge, "16385")) == "a")
        #expect(field(Self.resize(.longEdge, "100", unit: .in)) == "a", "100 in at 240 ppi is 24,000 px")
        #expect(field(Self.resize(.longEdge, "20.12345")) == "a", "more than 4 decimals")
        #expect(field(Self.resize(.widthHeight, "1920")) == "b")
        #expect(field(Self.resize(.dimensions, "1920", "0")) == "b")
        #expect(field(Self.resize(.megapixels, "62")) == nil)
        // ADR-115 D-3: the megapixel field goes to 268 MP (16,384² px), no longer 62.
        #expect(field(Self.resize(.megapixels, "62.0001")) == nil)
        #expect(field(Self.resize(.megapixels, "268.0001")) == "a")
        #expect(field(Self.resize(.megapixels, "8", unit: .in)) == "unit")
        #expect(field(Self.resize(.percent, "400")) == nil)
        #expect(field(Self.resize(.percent, "400.5")) == "a")
        #expect(field(Self.resize(.percent, "50", unit: .cm)) == "unit")
        #expect(field(Self.resize(.longEdge, "2048", ppi: 0)) == "ppi")
        #expect(field(Self.resize(.none, ppi: 9601)) == "ppi")
        // An invalid setting never yields a size.
        #expect(Self.refusal(Self.resize(.longEdge, "0"), 6960, 4640) == .invalidSettings)
    }

    @Test("ExportSettings: resize and sharpening validate (invalidInput names resize.<field>), leave the identity path, are part of the canonical bytes and of the settings hash input")
    func settings() throws {
        let base = ExportSettings.jpegDefault
        #expect(base.isOutputStageIdentity && base.validationFailure() == nil)
        let resized = base.with(resize: Self.resize(.longEdge, "2048"))
        #expect(resized.validationFailure() == nil && !resized.isOutputStageIdentity)
        let sharpened = base.with(sharpening: ExportSharpeningSettings(medium: .matte, amount: .high))
        #expect(sharpened.validationFailure() == nil && !sharpened.isOutputStageIdentity)
        let invalid = ExportSettings(format: .jpeg, bitDepth: 8, colorSpace: .srgb, qualityPercent: 90, lossless: false, effort: nil,
                                     tiffCompression: nil, resize: Self.resize(.widthHeight, "1920"))
        let failure = try #require(invalid.validationFailure())
        #expect(failure.code == .invalidInput && failure.safeDiagnostic.contains("resize.b"))
        #expect(caughtPhotoError { try invalid.validate() }?.code == .invalidInput)

        let bytes = String(decoding: try resized.canonicalBytes(), as: UTF8.self)
        #expect(bytes.contains(#""resize":{"a":2048,"b":null,"dontEnlarge":true,"mode":"longEdge","ppi":240,"unit":"px"}"#), "\(bytes)")
        let sharpenedBytes = String(decoding: try sharpened.canonicalBytes(), as: UTF8.self)
        #expect(sharpenedBytes.contains(#""sharpening":{"amount":"high","medium":"matte"}"#))
        #expect(try base.canonicalBytes() != resized.canonicalBytes() && base.canonicalBytes() != sharpened.canonicalBytes())
        // Stored bytes decode to the same settings (a job's frozen copy replays exactly).
        let decoded = try JSONDecoder().decode(ExportSettings.self, from: try resized.canonicalBytes())
        #expect(decoded == resized)
        // Decimal values survive the stored bytes: the decoded settings are valid, give the same
        // size, and encode back to the same bytes (the frozen intent replays; a JSON reader that
        // went through binary floating point would show here).
        for (settings, source) in [(base.with(resize: Self.resize(.longEdge, "20.5", unit: .cm, ppi: 300)), (6960, 4640)),
                                   (base.with(resize: Self.resize(.percent, "33.3333")), (6960, 4640)),
                                   (base.with(resize: Self.resize(.megapixels, "0.3")), (4640, 6960))] {
            let stored = try settings.canonicalBytes()
            let replayed = try JSONDecoder().decode(ExportSettings.self, from: stored)
            #expect(replayed.validationFailure() == nil)
            #expect(replayed.resize.outputSize(sourceWidth: source.0, sourceHeight: source.1)
                    == settings.resize.outputSize(sourceWidth: source.0, sourceHeight: source.1))
            #expect(try replayed.canonicalBytes() == stored, "\(String(decoding: stored, as: UTF8.self))")
        }
        // A value with binary floating-point noise is still the value that was written.
        let noisy = Decimal(string: "33.33330000000000004")
        #expect(ExportResizeSettings.scaled(noisy) == 333_333 && ExportResizeSettings.scaled(Decimal(string: "33.33335")) == nil)
    }

    @Test("Normalization: unused values and units are reset, so equal choices have equal bytes; None always carries the default amount")
    func normalization() throws {
        let noisy = ExportResizeSettings(mode: .megapixels, a: 8, b: 99, unit: .cm, dontEnlarge: false, ppi: 300)
        #expect(noisy.normalized() == ExportResizeSettings(mode: .megapixels, a: 8, b: nil, unit: .px, dontEnlarge: false, ppi: 300))
        #expect(ExportResizeSettings(mode: .none, a: 5, b: 6, unit: .in, dontEnlarge: true, ppi: 240).normalized() == .original)
        #expect(ExportResizeSettings(mode: .widthHeight, a: 8, b: 10, unit: .in).normalized().b == 10)
        #expect(ExportSharpeningSettings(medium: .none, amount: .high).normalized() == .off)
        let viaPanel = ExportSettings.jpegDefault.with(resize: noisy).with(sharpening: ExportSharpeningSettings(medium: .none, amount: .low))
        #expect(viaPanel.resize == noisy.normalized() && viaPanel.sharpening == .off)
        #expect(ExportSettings.jpegDefault.with(resize: .original) == ExportSettings.jpegDefault)
        // Changing the format keeps the size and sharpening choices.
        let kept = ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, "2048"))
            .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .low)).with(format: .avif)
        #expect(kept.resize.mode == .longEdge && kept.sharpening.medium == .screen && kept.sharpening.amount == .low)
    }

    // MARK: Output sharpening constants (v1; C21-7)

    @Test("OP-OUTPUT-SHARPEN-1 constants v1: radius by medium (Screen 0.5, Glossy 0.8, Matte 1.0 px), amount by strength (0.25, 0.45, 0.70), halo ⌈3σ⌉; None has no parameters")
    func sharpeningConstants() {
        #expect(ExportSharpeningSettings.off.parameters == nil)
        #expect(ExportSharpeningMedium.screen.sigma == 0.5 && ExportSharpeningMedium.glossy.sigma == 0.8 && ExportSharpeningMedium.matte.sigma == 1.0)
        #expect(ExportSharpeningAmount.low.amount == 0.25 && ExportSharpeningAmount.standard.amount == 0.45 && ExportSharpeningAmount.high.amount == 0.70)
        let radii = [ExportSharpeningMedium.screen, .glossy, .matte].map {
            ExportSharpeningSettings(medium: $0, amount: .standard).parameters?.radius
        }
        #expect(radii == [2, 3, 3])
        #expect(OutputSharpenParameters.luminanceWeights.red + OutputSharpenParameters.luminanceWeights.green
                + OutputSharpenParameters.luminanceWeights.blue == 1.0)
        // Nothing in the user-visible names calls this AI.
        for text in ExportSharpeningMedium.allCases.map(\.title) + ExportSharpeningAmount.allCases.map(\.title) + [OutputOperators.sharpen] {
            #expect(!text.localizedCaseInsensitiveContains("AI ") && !text.localizedCaseInsensitiveContains("intelligen"))
        }
    }

    @Test("The output-stage plan: identity when the photo keeps its size and nothing sharpens; operators in order for provenance")
    func plan() throws {
        let identity = try ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, "8000")).outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        #expect(identity.isIdentity && identity.operators.isEmpty, "Don't enlarge on a smaller photo is the S06 path")
        let resized = try ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, "2048")).outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        #expect(resized.resizes && !resized.isIdentity && resized.operators == ["OP-RESIZE-1/V1"])
        let both = try ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, "2048"))
            .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))
            .outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        #expect(both.operators == ["OP-RESIZE-1/V1", "OP-OUTPUT-SHARPEN-1"])
        let sharpenOnly = try ExportSettings.jpegDefault.with(sharpening: ExportSharpeningSettings(medium: .glossy, amount: .low))
            .outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        #expect(!sharpenOnly.resizes && !sharpenOnly.isIdentity && sharpenOnly.operators == ["OP-OUTPUT-SHARPEN-1"])
    }

    // MARK: B6 (seed): the item estimate with an output stage

    @Test("B6 (seed, M21-4 refines it): the item estimate adds the output stage's phases, is unchanged on the identity path, and a refused size refuses the render path")
    func estimate() throws {
        let job = JobID()
        let identity = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 1, width: 6960, height: 4640, settings: .jpegDefault,
                                            encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 1)
        let s06 = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 8, encoderResidentBytes: 0, outputEstimateBytes: 1)
        #expect(identity.estimate == s06 && identity.outputWidth == 6960 && identity.outputHeight == 4640)

        let resizedSettings = ExportSettings.jpegDefault.with(resize: Self.resize(.longEdge, "2048"))
            .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))
        let resized = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 1, width: 6960, height: 4640, settings: resizedSettings,
                                           encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 1)
        #expect(resized.outputWidth == 2048 && resized.outputHeight == 1365 && resized.renderPath == .wholeFrame)
        let pixels = 6960 * 4640
        // ADR-111: an 8-bit item's provider phase carries the full-float extra too.
        let provider = pixels * (ExportItemDescriptor.decodeBytesPerPixel + ExportItemDescriptor.fullFloatDecodeExtraBytesPerPixel) + pixels * 16
        let intermediate = 2048 * 4640 * 16
        let graph = pixels * 16 + intermediate + 6960 * 512 * 16
        #expect(resized.estimate.residentBytes == max(provider, graph), "the provider phase still dominates a downscale")
        #expect(resized.estimate.scratchBytes == 6960 * 512 * 16)

        // Enlarging to 62 MP: the vertical-pass phase (intermediate + output surface) is counted.
        let enlargeSettings = ExportSettings(format: .tiff).with(resize: Self.resize(.megapixels, "62", dontEnlarge: false))
        let plan = try enlargeSettings.outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        let enlarged = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 1,
                                                     outputStage: plan)
        let outputSurface = plan.outputSize.pixels * 16
        let enlargedIntermediate = plan.outputSize.width * 4640 * 16
        #expect(enlarged.residentBytes >= enlargedIntermediate + outputSurface)
        #expect(enlarged.residentBytes >= outputSurface + plan.outputSize.width * 512 * 16 + plan.outputSize.pixels * 6)

        let refusedSettings = ExportSettings.jpegDefault.with(resize: Self.resize(.percent, "400", dontEnlarge: false))
        let refused = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 1, width: 6960, height: 4640, settings: refusedSettings,
                                           encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 1)
        #expect(refused.renderPath == .refused)
    }
}
