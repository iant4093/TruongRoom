import Foundation
import PhotoDomain
import Testing

/// The S13 golden recipe fixtures (Tests/Fixtures/recipes/s13-golden.json, written by
/// make_recipe_fixtures.py independently of the Swift encoder).
struct S13GoldenRecipe: Decodable {
    let name: String
    let bytes: String
    let graphVersion: UInt32
    let exposureHundredths: Int
    let tone: S09GoldenRecipe.Tone
    let whiteBalance: S08GoldenRecipe.Balance?
    let sharpen: [String: Int]?
    let noiseReduction: [String: Int]?
    let sharpenNode: Bool
    let noiseOverrides: [String]
    let codec: String

    struct File: Decodable {
        let asset: String
        let fixtures: [S13GoldenRecipe]
        let sharpenDefaults: [String: Int]
        let noiseReductionDefaults: [String: Int]
        let noiseReservedFields: [String]
    }

    static func load(filePath: String = #filePath) throws -> File {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/recipes/s13-golden.json")
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }

    var sharpenValues: SharpenValues {
        get throws {
            guard let sharpen else { return .defaults }
            return try SharpenValues(amount: try #require(sharpen["amount"]), radiusTenths: try #require(sharpen["radiusTenths"]),
                                     detail: try #require(sharpen["detail"]), masking: try #require(sharpen["masking"]))
        }
    }

    var noiseValues: NoiseReductionValues {
        get throws {
            guard let noiseReduction else { return .defaults }
            return try NoiseReductionValues(
                luminance: try #require(noiseReduction["luminance"]), luminanceDetail: try #require(noiseReduction["luminanceDetail"]),
                luminanceContrast: try #require(noiseReduction["luminanceContrast"]), color: try #require(noiseReduction["color"]),
                colorDetail: try #require(noiseReduction["colorDetail"]), colorSmoothness: try #require(noiseReduction["colorSmoothness"])
            )
        }
    }
}

/// S13 domain rules: the `sharpen` v1 and `noiseReduction` v1 values and their recipe elements
/// (U-REC against the independent fixture bytes), recipe identity versus render identity, the
/// anchored provider mapping and the decoder rule of Luminance noise reduction, the patches,
/// command kinds and labels, and the sharpening diagnostic identities.
@Suite("S13 domain: sharpening and noise reduction values, encodings, provider overrides, patches, identities")
struct S13DomainTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }

    static func inspection(decoder: String = "8", controls: [ProviderControl]? = nil, decodability: RawDecodability = .decodable) -> RawInspection {
        RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: [decoder], defaultDecoderVersion: decoder, nativeWidth: 6960,
            nativeHeight: 4640, providerOrientation: 1, cameraModelListed: true, controls: controls ?? Self.rawControls,
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: decodability
        )
    }

    /// Read-back defaults of the kind E-DET-API recorded (decoder 8: Color 0.5, Luminance per file, Contrast 0).
    static let rawControls = [
        ProviderControl(name: "neutralTemperature", supported: true, value: 5274.53662109375),
        ProviderControl(name: "neutralTint", supported: true, value: 16.034523010253906),
        ProviderControl(name: "boostAmount", supported: true, value: 1),
        ProviderControl(name: "colorNoiseReductionAmount", supported: true, value: 0.5),
        ProviderControl(name: "luminanceNoiseReductionAmount", supported: true, value: 0.36),
        ProviderControl(name: "contrastAmount", supported: true, value: 0),
        ProviderControl(name: "detailAmount", supported: true, value: 0.5),
        ProviderControl(name: "sharpnessAmount", supported: true, value: 1),
    ]

    // MARK: Values

    @Test("Sharpen values: ranges or invalidInput, defaults 0/1.0/25/0 (ADR-058.1), one field at a time with clamping")
    func sharpenValues() throws {
        #expect(SharpenValues.defaults == (try SharpenValues()))
        #expect(SharpenValues.defaults.amount == 0 && SharpenValues.defaults.radiusTenths == 10 && SharpenValues.defaults.detail == 25
            && SharpenValues.defaults.masking == 0)
        for (field, low, high, defaultValue) in [(SharpenField.amount, 0, 150, 0), (.radius, 5, 30, 10), (.detail, 0, 100, 25), (.masking, 0, 100, 0)] {
            #expect(field.range == low...high && field.defaultValue == defaultValue, "\(field)")
            #expect(SharpenValues.defaults.with(field, high + 1)[field] == high && SharpenValues.defaults.with(field, low - 1)[field] == low)
        }
        #expect(caughtPhotoError { _ = try SharpenValues(amount: 151) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try SharpenValues(radiusTenths: 4) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try SharpenValues(radiusTenths: 31) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try SharpenValues(detail: -1) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try SharpenValues(masking: 101) }?.code == .invalidInput)
        let typical = try SharpenValues(amount: 60, radiusTenths: 12, detail: 36, masking: 30)
        #expect(typical.radius == 1.2 && typical[.radius] == 12 && typical.with(.detail, 50).detail == 50 && typical.with(.detail, 50).amount == 60)
        #expect(SharpenField.displayOrder == [.amount, .radius, .detail, .masking])
        #expect(SharpenField.allCases.map(\.controlID) == ["sharpen.amount", "sharpen.radius", "sharpen.detail", "sharpen.masking"])
        #expect(SharpenField.allCases.map(\.recipeKey) == ["amount", "radiusTenths", "detail", "masking"])
        #expect(SharpenField.radius.keyboardStep == 5 && SharpenField.radius.fineStep == 1, "±0.5 px and ±0.1 px")
    }

    @Test("Sharpen recipe identity is not render identity: stored when any field differs, a node only when Amount is not 0")
    func sharpenIdentities() throws {
        #expect(SharpenValues.defaults.isRecipeIdentity && SharpenValues.defaults.isRenderIdentity)
        let inert = try SharpenValues(radiusTenths: 15)
        #expect(!inert.isRecipeIdentity && inert.isRenderIdentity, "a stored Radius with Amount 0 survives a reopen and renders nothing")
        let masked = try SharpenValues(masking: 40)
        #expect(!masked.isRecipeIdentity && masked.isRenderIdentity)
        let active = try SharpenValues(amount: 1)
        #expect(!active.isRecipeIdentity && !active.isRenderIdentity)
        #expect(baseline.with(sharpen: inert).operationKinds == [.sharpen])
        #expect(baseline.with(sharpen: .defaults).operationKinds.isEmpty)
    }

    @Test("Sharpen display and typed text: Radius in pixels with one decimal; the others as integers")
    func sharpenText() {
        #expect(SharpenValues.displayText(.radius, 10) == "1.0" && SharpenValues.displayText(.radius, 5) == "0.5"
            && SharpenValues.displayText(.radius, 30) == "3.0" && SharpenValues.displayText(.radius, 12) == "1.2")
        #expect(SharpenValues.displayText(.amount, 40) == "40" && SharpenValues.displayText(.masking, 0) == "0")
        #expect(SharpenValues.parse(.radius, "1.2") == 12 && SharpenValues.parse(.radius, "2") == 20 && SharpenValues.parse(.radius, " 0.5 ") == 5)
        #expect(SharpenValues.parse(.radius, "1.25") == nil && SharpenValues.parse(.radius, ".5") == nil && SharpenValues.parse(.radius, "x") == nil)
        #expect(SharpenValues.parse(.amount, "60") == 60 && SharpenValues.parse(.amount, "6.0") == nil && SharpenValues.parse(.amount, "-1") == nil
            && SharpenValues.parse(.amount, "1500") == nil)
    }

    @Test("Noise reduction values: 0…100 or invalidInput, Lightroom's defaults 0/50/0/25/50/50, the reserved fields")
    func noiseValues() throws {
        #expect(NoiseReductionValues.defaults == (try NoiseReductionValues()))
        #expect(NoiseReductionField.allCases.map(\.defaultValue) == [0, 50, 0, 25, 50, 50])
        #expect(NoiseReductionField.displayOrder == [.luminance, .luminanceDetail, .luminanceContrast, .color, .colorDetail, .colorSmoothness])
        #expect(NoiseReductionField.allCases.map(\.controlID)
            == ["noise.luminance", "noise.luminanceDetail", "noise.luminanceContrast", "noise.color", "noise.colorDetail", "noise.colorSmoothness"])
        for field in NoiseReductionField.allCases {
            let caught = caughtPhotoError { _ = try NoiseReductionValues.defaults.with(field, 0) }
            #expect(caught == nil)
            #expect(NoiseReductionValues.defaults.with(field, 101)[field] == 100 && NoiseReductionValues.defaults.with(field, -5)[field] == 0)
        }
        #expect(caughtPhotoError { _ = try NoiseReductionValues(color: 101) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try NoiseReductionValues(luminance: -1) }?.code == .invalidInput)
        // ADR-058.3 / ADR-053.1: Luminance, Contrast and Color have a provider control; the other three do not.
        #expect(NoiseReductionField.allCases.filter(\.isAvailable) == [.luminance, .luminanceContrast, .color])
        #expect(NoiseReductionField.luminance.providerControl == .luminanceNoiseReductionAmount
            && NoiseReductionField.luminanceContrast.providerControl == .contrastAmount && NoiseReductionField.color.providerControl == .colorNoiseReductionAmount)
        for field in [NoiseReductionField.luminanceDetail, .colorDetail, .colorSmoothness] {
            #expect(field.unavailableReason?.contains("not available") == true, "\(field)")
            #expect(NoiseReductionValues.defaults.with(field, 49).usesUnavailableFields, "\(field)")
        }
        #expect(!(try NoiseReductionValues(luminance: 40, luminanceContrast: 20, color: 60)).usesUnavailableFields)
        #expect(NoiseReductionValues.defaults.isIdentity && NoiseReductionValues.defaults.isRecipeIdentity && NoiseReductionValues.defaults.isRenderIdentity)
        #expect(!(try NoiseReductionValues(color: 0)).isIdentity, "Color 0 is a value, not the default")
    }

    // MARK: Encodings (U-REC)

    @Test("U-REC: the app's encoder writes exactly the independent fixture bytes of every S13 golden recipe")
    func goldenBytes() throws {
        let file = try S13GoldenRecipe.load()
        let asset = try AssetID(string: file.asset)
        #expect(file.sharpenDefaults == ["amount": 0, "detail": 25, "masking": 0, "radiusTenths": 10])
        #expect(file.noiseReductionDefaults == ["color": 25, "colorDetail": 50, "colorSmoothness": 50, "luminance": 0, "luminanceContrast": 0,
                                                 "luminanceDetail": 50])
        #expect(file.noiseReservedFields == ["luminanceDetail", "colorDetail", "colorSmoothness"])
        #expect(file.fixtures.count >= 15)
        for fixture in file.fixtures {
            // A named parameter: `#require` may expand its argument into a closure of its own, where `$0` would rebind.
            let balance: WhiteBalanceSetting = try fixture.whiteBalance.map { recorded in
                try WhiteBalanceSetting(mode: try #require(WhiteBalanceMode(rawValue: recorded.mode)), temperature: recorded.temperature,
                                        tint: recorded.tint)
            } ?? .asShot
            // The goldens record basicTone version 1 (ADR-144: written before process bump 2).
            let tone = try BasicToneValues(contrast: fixture.tone.contrast, highlights: fixture.tone.highlights, shadows: fixture.tone.shadows,
                                           whites: fixture.tone.whites, blacks: fixture.tone.blacks, version: BasicToneValues.legacyVersion)
            let recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: .pinned(kind: "cameraRaw", providerID: "apple.cirawfilter", decoderVersion: "9"),
                exposure: .clamping(hundredths: fixture.exposureHundredths), basicTone: tone, graphVersion: fixture.graphVersion,
                whiteBalance: balance, noiseReduction: try fixture.noiseValues, sharpen: try fixture.sharpenValues
            )
            #expect(String(decoding: try recipe.encoded(), as: UTF8.self) == fixture.bytes, "\(fixture.name)")
            #expect(DevelopGraphNodeFacts.sharpenNode(recipe.values) == fixture.sharpenNode, "\(fixture.name)")
            // The noise-reduction overrides alone: a fixture with a white balance also carries S08's two controls.
            #expect(DevelopValues(noiseReduction: recipe.values.noiseReduction).providerOverrides.controls.map(\.rawValue).sorted()
                == fixture.noiseOverrides, "\(fixture.name)")
        }
    }

    @Test("Canonical order: whiteBalance, noiseReduction, exposure, basicTone, sharpen, whatever order the values are set in")
    func canonicalOrder() throws {
        var values = DevelopValues.identity
        values.sharpen = try SharpenValues(amount: 60)
        values.basicTone = try BasicToneValues(contrast: 12)
        values.noiseReduction = try NoiseReductionValues(color: 60)
        values.exposure = .clamping(hundredths: 37)
        values.whiteBalance = .clamping(temperature: 5300, tint: 16)
        let recipe = baseline.upgradedToCurrentGraph().with(values: values)
        #expect(recipe.operationKinds == [.whiteBalance, .noiseReduction, .exposure, .basicTone, .sharpen])
        #expect(recipe.values == values && recipe.disallowedOperationKinds.isEmpty)
        #expect(baseline.with(values: values).disallowedOperationKinds == [.whiteBalance, .noiseReduction, .basicTone, .sharpen],
                "a graph-1 recipe may not carry them (every edit is upgraded to the current graph first)")
    }

    // MARK: Provider overrides (anchored mapping, decoder rule)

    @Test("Anchored mapping: the default gives exactly the read-back value; continuous, monotone, 0…max(1, p0)")
    func anchoredMapping() {
        // Color: D = 25, p0 = 0.5.
        #expect(NoiseReductionMapping.providerValue(25, defaultValue: 25, readBack: 0.5) == 0.5)
        #expect(NoiseReductionMapping.providerValue(0, defaultValue: 25, readBack: 0.5) == 0)
        #expect(NoiseReductionMapping.providerValue(100, defaultValue: 25, readBack: 0.5) == 1)
        #expect(abs(NoiseReductionMapping.providerValue(60, defaultValue: 25, readBack: 0.5) - (0.5 + 0.5 * 35.0 / 75.0)) < 1e-15)
        #expect(abs(NoiseReductionMapping.providerValue(10, defaultValue: 25, readBack: 0.5) - 0.2) < 1e-15)
        // Luminance: D = 0, p0 per file (ISO-dependent): 0 is the provider's default floor (ADR-053.1).
        #expect(NoiseReductionMapping.providerValue(0, defaultValue: 0, readBack: 0.72) == 0.72)
        #expect(abs(NoiseReductionMapping.providerValue(50, defaultValue: 0, readBack: 0.72) - 0.86) < 1e-15)
        #expect(NoiseReductionMapping.providerValue(100, defaultValue: 0, readBack: 0.72) == 1)
        // A read-back above the documented maximum is never exceeded downwards or upwards: flat.
        #expect(NoiseReductionMapping.providerValue(100, defaultValue: 0, readBack: 1.3) == 1.3)
        for (defaultValue, readBack) in [(25, 0.5), (0, 0.0), (0, 0.72), (25, 0.0), (25, 1.0), (0, 1.3)] {
            var previous = -Double.infinity
            for value in 0...100 {
                let mapped = NoiseReductionMapping.providerValue(value, defaultValue: defaultValue, readBack: readBack)
                #expect(mapped >= previous && mapped >= 0 && mapped <= max(1, readBack), "D \(defaultValue) p0 \(readBack) v \(value)")
                previous = mapped
            }
        }
    }

    @Test("Overrides: one entry per changed available field, in Lightroom's 0…100; the decode converts it from the read-back default")
    func overrides() throws {
        #expect(DevelopValues.identity.providerOverrides.isEmpty, "all defaults: the provider's own decode, exactly")
        let color = DevelopValues(noiseReduction: try NoiseReductionValues(color: 60)).providerOverrides
        #expect(color.controls == [.colorNoiseReductionAmount] && color[.colorNoiseReductionAmount] == 60)
        let all = DevelopValues(noiseReduction: try NoiseReductionValues(luminance: 40, luminanceContrast: 20, color: 0)).providerOverrides
        #expect(all.controls == [.colorNoiseReductionAmount, .contrastAmount, .luminanceNoiseReductionAmount])
        #expect(ProviderOverrides.Control.colorNoiseReductionAmount.anchor == 25 && ProviderOverrides.Control.contrastAmount.anchor == 0
            && ProviderOverrides.Control.luminanceNoiseReductionAmount.anchor == 0 && ProviderOverrides.Control.neutralTemperature.anchor == nil)
        // Sharpening never touches the provider (ADR-058.1: ours is added on top of Apple's).
        #expect(DevelopValues(sharpen: try SharpenValues(amount: 150)).providerOverrides.isEmpty)
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 9, count: 32))
        let base = DecodeConfig(sourceHash: hash, inspection: Self.inspection(), decoderSelection: "providerDefault", osRawIdentity: "27A1",
                                orientation: 1)
        let config = try base.applying(all)
        #expect(config.effectiveValue("colorNoiseReductionAmount") == 0, "Color 0 → 0")
        #expect(abs((config.effectiveValue("luminanceNoiseReductionAmount") ?? -1) - (0.36 + 0.64 * 0.4)) < 1e-15)
        #expect(abs((config.effectiveValue("contrastAmount") ?? -1) - 0.2) < 1e-15)
        #expect(config.effectiveValue("sharpnessAmount") == 1 && config.effectiveValue("detailAmount") == 0.5, "never overridden")
        #expect(config.controls == base.controls, "the read-back defaults stay recorded")
        let text = String(decoding: try config.encoded(), as: UTF8.self)
        #expect(text.contains(#""overrides":{"colorNoiseReductionAmount":0,"contrastAmount":20,"luminanceNoiseReductionAmount":40}"#), "\(text)")
        #expect(DecodeConfig.adapterPolicyVersion == 2, "S13 keeps the policy: no existing configuration changes")
        // Every value is another configuration; the default is the base itself.
        let sixty = try base.applying(color)
        let seventy = try base.applying(DevelopValues(noiseReduction: try NoiseReductionValues(color: 70)).providerOverrides)
        let unchanged = try base.applying(DevelopValues.identity.providerOverrides)
        #expect(sixty != seventy && sixty != base && unchanged == base)
    }

    @Test("Luminance noise reduction is enabled for provider decoder 8 only, keyed on the decoder read back (never a file extension)")
    func luminanceDecoderRule() throws {
        let luminance = DevelopValues(noiseReduction: try NoiseReductionValues(luminance: 40)).providerOverrides
        let color = DevelopValues(noiseReduction: try NoiseReductionValues(color: 60)).providerOverrides
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 9, count: 32))
        for decoder in ["8", "7", "8.dng", "7.dng", "6"] {
            let raw = Self.inspection(decoder: decoder)
            let base = DecodeConfig(sourceHash: hash, inspection: raw, decoderSelection: "providerDefault", osRawIdentity: "27A1", orientation: 1)
            let refused = caughtPhotoError { _ = try base.applying(luminance) }
            if decoder == "8" {
                #expect(refused == nil && raw.supports(luminance) && raw.noiseReductionSupport(.luminance) == .supported)
            } else {
                #expect(refused?.code == .unsupportedOperation && refused?.retryability == .permanent, "decoder \(decoder)")
                #expect(refused?.safeDiagnostic.contains(DecodeConfig.overrideUnsupportedDiagnostic) == true)
                #expect(refused?.refusedOperation == "noiseReduction", "the refusal names its operation (S08 review)")
                #expect(!raw.supports(luminance) && raw.noiseReductionSupport(.luminance).reason?.contains("decoder \(decoder)") == true)
            }
            // Color and Contrast are adopted for every decoder that reports the control (ADR-058.3).
            #expect(caughtPhotoError { _ = try base.applying(color) } == nil && raw.supports(color), "decoder \(decoder)")
            #expect(raw.noiseReductionSupport(.color) == .supported && raw.noiseReductionSupport(.luminanceContrast) == .supported)
        }
        // A file whose provider has no such control (rendered files): every row says so.
        let rendered = Self.inspection(controls: [])
        #expect(rendered.noiseReductionSupport(.color).reason == NoiseReductionSupport.notRawReason)
        #expect(!rendered.supports(color))
        let base = DecodeConfig(sourceHash: hash, inspection: rendered, decoderSelection: "providerDefault", osRawIdentity: "27A1", orientation: 1)
        #expect(caughtPhotoError { _ = try base.applying(color) }?.code == .unsupportedOperation)
        #expect(caughtPhotoError { _ = try base.applying(color) }?.refusedOperation == "noiseReduction")
        // The three reserved fields are unsupported for every photo, with their reason.
        for field in [NoiseReductionField.luminanceDetail, .colorDetail, .colorSmoothness] {
            #expect(Self.inspection().noiseReductionSupport(field).reason == field.unavailableReason)
        }
        #expect(Self.inspection(decodability: .unsupported(.emptyOutput)).noiseReductionSupport(.color).reason?.contains("cannot be decoded") == true)
    }

    @Test("Luminance follows the decoder that renders the photo (the recipe's pin), never the OS default; one decision for rows, export and decode")
    func renderingDecoderRule() throws {
        let luminance = DevelopValues(noiseReduction: try NoiseReductionValues(luminance: 40)).providerOverrides
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 9, count: 32))
        let asset = AssetID()
        func file(default decoder: String, offered: [String]) -> RawInspection {
            RawInspection(
                providerID: "apple.cirawfilter", supportedDecoderVersions: offered, defaultDecoderVersion: decoder, nativeWidth: 6960,
                nativeHeight: 4640, providerOrientation: 1, cameraModelListed: true, controls: Self.rawControls,
                lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable
            )
        }
        func pinned(_ decoder: String) -> RecipeProviderConfig {
            DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
                .pinning(providerID: "apple.cirawfilter", decoderVersion: decoder).providerConfig
        }
        /// The decode configuration of the decoder that renders the photo (what the provider reads back with it).
        func renderedWith(_ decoder: String, offered: [String]) -> DecodeConfig {
            DecodeConfig(sourceHash: hash, inspection: file(default: decoder, offered: offered), decoderSelection: "pinned",
                         osRawIdentity: "27A1", orientation: 1)
        }

        // A recipe pinned to 8 while the OS default is a newer decoder: the row is available, and the
        // decode with decoder 8 applies the override.
        let newer = file(default: "9", offered: ["9", "8"])
        let eight = newer.renderingDecoder(for: pinned("8"))
        #expect(eight == "8", "the pin, not the OS default 9")
        #expect(newer.noiseReductionSupport(.luminance, renderingDecoder: eight) == .supported)
        #expect(newer.supports(luminance, renderingDecoder: eight))
        let applied = caughtPhotoError { _ = try renderedWith(eight, offered: ["9", "8"]).applying(luminance) }
        #expect(applied == nil, "the decode with decoder 8 renders Luminance 40")
        // The same file unpinned renders with the OS default (9): unavailable there, and refused.
        let unpinned = newer.renderingDecoder(for: nil)
        #expect(unpinned == "9" && newer.renderingDecoder(for: RecipeProviderConfig()) == "9")
        #expect(newer.noiseReductionSupport(.luminance, renderingDecoder: unpinned).reason == NoiseReductionSupport.luminanceDecoderReason("9"))
        #expect(caughtPhotoError { _ = try renderedWith(unpinned, offered: ["9", "8"]).applying(luminance) }?.code == .unsupportedOperation)

        // The reverse: a recipe pinned to 7 (the OS default 8 or 7): the row is unavailable, and a recipe
        // carrying Luminance noise reduction is refused by the decode and by the export check.
        for offered in [["8", "7"], ["7"]] {
            let older = file(default: offered[0], offered: offered)
            let seven = older.renderingDecoder(for: pinned("7"))
            #expect(seven == "7")
            #expect(older.noiseReductionSupport(.luminance, renderingDecoder: seven).reason == NoiseReductionSupport.luminanceDecoderReason("7"))
            #expect(!older.supports(luminance, renderingDecoder: seven))
            let refused = caughtPhotoError { _ = try renderedWith(seven, offered: offered).applying(luminance) }
            #expect(refused?.code == .unsupportedOperation && refused?.retryability == .permanent, "\(offered)")
            // Color has no decoder rule.
            #expect(older.noiseReductionSupport(.color, renderingDecoder: seven) == .supported)
        }

        // One decision: for every control, rendering decoder and inventory, the row answer, the export
        // check and the decode agree.
        for decoder in ["9", "8", "8.dng", "7", "6"] {
            for controls in [Self.rawControls, [], [ProviderControl(name: "luminanceNoiseReductionAmount", supported: true, value: .nan)]] {
                let raw = RawInspection(
                    providerID: "apple.cirawfilter", supportedDecoderVersions: [decoder], defaultDecoderVersion: decoder, nativeWidth: 6960,
                    nativeHeight: 4640, providerOrientation: 1, cameraModelListed: true, controls: controls,
                    lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable
                )
                let config = DecodeConfig(sourceHash: hash, inspection: raw, decoderSelection: "providerDefault", osRawIdentity: "27A1", orientation: 1)
                for field in [NoiseReductionField.luminance, .luminanceContrast, .color] {
                    let overrides = DevelopValues(noiseReduction: NoiseReductionValues.defaults.with(field, field == .color ? 60 : 40)).providerOverrides
                    let row = raw.noiseReductionSupport(field, renderingDecoder: decoder).isSupported
                    let export = raw.supports(overrides, renderingDecoder: decoder)
                    let decode = caughtPhotoError { _ = try config.applying(overrides) } == nil
                    #expect(row == export && export == decode, "\(field) decoder \(decoder) controls \(controls.count): \(row) \(export) \(decode)")
                }
            }
        }
    }

    @Test("Override validity: an anchored value outside 0…100 or not an integer is invalidInput")
    func overrideValidity() throws {
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 9, count: 32))
        let base = DecodeConfig(sourceHash: hash, inspection: Self.inspection(), decoderSelection: "providerDefault", osRawIdentity: "27A1", orientation: 1)
        for bad in [-1.0, 100.5, 101, 12.25] {
            var overrides = ProviderOverrides.none
            overrides[.colorNoiseReductionAmount] = bad
            #expect(caughtPhotoError { _ = try base.applying(overrides) }?.code == .invalidInput, "\(bad)")
        }
        var nan = ProviderOverrides.none
        nan[.contrastAmount] = .nan
        #expect(caughtPhotoError { _ = try base.applying(nan) }?.code == .invalidInput)
        #expect(ProviderOverrides.Control.neutralTemperature.isValid(5300) && !ProviderOverrides.Control.neutralTemperature.isValid(.infinity))
    }

    // MARK: Patches, kinds, labels

    @Test("Patches: one field each; the other fields come from the predicted head; labels and command kinds")
    func patches() throws {
        let head = baseline.upgradedToCurrentGraph().with(sharpen: try SharpenValues(amount: 40, detail: 30))
        let edited = EditPatch.setSharpen(.radius, 12).applied(to: head)
        #expect(edited.sharpen == (try SharpenValues(amount: 40, radiusTenths: 12, detail: 30)))
        #expect(EditPatch.setSharpen(.amount, 999).applied(to: head).sharpen.amount == 150, "clamped")
        let denoised = EditPatch.setNoiseReduction(.color, 60).applied(to: head)
        #expect(denoised.noiseReduction == (try NoiseReductionValues(color: 60)) && denoised.sharpen == head.sharpen)
        #expect(EditPatch.setSharpen(.amount, 1).historyLabel == "Sharpening Amount" && EditPatch.setSharpen(.radius, 1).historyLabel == "Sharpening Radius"
            && EditPatch.setSharpen(.detail, 1).historyLabel == "Sharpening Detail" && EditPatch.setSharpen(.masking, 1).historyLabel == "Sharpening Masking")
        #expect(EditPatch.setNoiseReduction(.color, 1).historyLabel == "Color Noise Reduction"
            && EditPatch.setNoiseReduction(.luminance, 1).historyLabel == "Luminance Noise Reduction"
            && EditPatch.setNoiseReduction(.luminanceContrast, 1).historyLabel == "Luminance Noise Reduction Contrast")
        #expect(EditPatch.setSharpen(.amount, 1).commandKind == "edit.detail" && EditPatch.setNoiseReduction(.color, 1).commandKind == "edit.noise")
        #expect(EditCommandKind.all.isSuperset(of: ["edit.detail", "edit.noise"]) && EditCommandKind.developEdits.isSuperset(of: ["edit.detail", "edit.noise"]))
        // A patch that would give a reserved field a value is refused before any command exists.
        #expect(EditPatch.setNoiseReduction(.colorSmoothness, 10).setsUnavailableField(on: head))
        #expect(!EditPatch.setNoiseReduction(.color, 10).setsUnavailableField(on: head))
        #expect(EditPatch.setSharpen(.amount, 10).autoToneAlgorithm == nil && EditPatch.setSharpen(.amount, 10).autoWhiteBalanceAlgorithm == nil)
    }

    @Test("Intent encoding: the field is the recipe's own key; sorted keys")
    func intents() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(EditPatch.setSharpen(.radius, 12)), as: UTF8.self)
            == #"{"setSharpen":{"field":"radiusTenths","value":12}}"#)
        #expect(String(decoding: try encoder.encode(EditPatch.setNoiseReduction(.luminanceContrast, 20)), as: UTF8.self)
            == #"{"setNoiseReduction":{"field":"luminanceContrast","value":20}}"#)
    }

    @Test("Recovered-step labels: exactly one sharpening or noise field differs → its label; several or with anything else → Edit")
    func recoveredLabels() throws {
        let base = baseline.upgradedToCurrentGraph().with(exposure: .clamping(hundredths: 20))
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(sharpen: try SharpenValues(amount: 60))) == "Sharpening Amount")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(sharpen: try SharpenValues(masking: 30))) == "Sharpening Masking")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(noiseReduction: try NoiseReductionValues(color: 60))) == "Color Noise Reduction")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(sharpen: try SharpenValues(amount: 60, detail: 30))) == "Edit")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(sharpen: try SharpenValues(amount: 60))
            .with(noiseReduction: try NoiseReductionValues(color: 60))) == "Edit")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(sharpen: try SharpenValues(amount: 60)).with(exposure: .zero)) == "Edit")
        // A pin or graph upgrade with the gesture does not change the label.
        let pinned = base.with(sharpen: try SharpenValues(amount: 60)).pinning(providerID: "apple.cirawfilter", decoderVersion: "8")
        #expect(HistoryLabels.gestureLabel(from: base, to: pinned) == "Sharpening Amount")
    }

    // MARK: Identities of the sharpening views

    @Test("Diagnostic identities: the three sharpening views are presentation state with their own names; never a clipping map")
    func diagnostics() {
        let gesture = UUID()
        let mask = SharpenDiagnosticView.mask.kind(controlID: "sharpen.masking", gestureID: gesture)
        #expect(mask.isActive && !mask.isShadow && mask.description == "sharpenMask" && mask.sharpenView == .mask)
        #expect(SharpenDiagnosticView.amount.kind(controlID: "sharpen.amount", gestureID: gesture).description == "sharpenAmount")
        #expect(SharpenDiagnosticView.response.kind(controlID: "sharpen.radius", gestureID: gesture).description == "sharpenResponse")
        #expect(DiagnosticKind.none.sharpenView == nil && DiagnosticKind.highlightClipping(controlID: "exposure", gestureID: gesture).sharpenView == nil)
        #expect(SharpenField.amount.diagnosticView == .amount && SharpenField.radius.diagnosticView == .response
            && SharpenField.detail.diagnosticView == .response && SharpenField.masking.diagnosticView == .mask)
        #expect(mask != SharpenDiagnosticView.mask.kind(controlID: "sharpen.masking", gestureID: UUID()), "another gesture is another identity")
        #expect(SharpenDiagnosticView.responseGain == 4 && SharpenDiagnosticView.amountZeroNote == "Amount 0 — no sharpening applied"
            && SharpenDiagnosticView.reducedResolutionNote == "Reduced-resolution preview — zoom to 100%")
        #expect(FrameApproximation.maskStatistic.rawValue == "maskStatistic" && !FrameApproximation.maskStatistic.isProviderPreview
            && FrameApproximation.scale.isProviderPreview && FrameApproximation.whiteBalance.isProviderPreview)
        let identity = FrameIdentity(variantID: VariantID(), generation: 1, recipeHash: nil, diagnostic: .none, displaySpaceID: "sRGB", quality: .full,
                                     approximation: .maskStatistic)
        #expect(!identity.isExact, "a 100 % frame with the estimated mask statistic is not the exact frame")
    }

    @Test("No label of the Detail operations says AI or Denoise")
    func honestLabels() {
        let texts = SharpenField.allCases.flatMap { [$0.label, $0.historyLabel] }
            + NoiseReductionField.allCases.flatMap { [$0.label, $0.historyLabel, $0.unavailableReason ?? ""] }
            + SharpenDiagnosticView.allCases.map(\.label) + [NoiseReductionValues.unavailableFieldsDiagnostic, NoiseReductionSupport.notRawReason,
                                                            NoiseReductionSupport.luminanceDecoderReason("7")]
        for text in texts {
            let words = text.split(whereSeparator: { !$0.isLetter }).map(String.init)
            #expect(!words.contains("AI") && !text.lowercased().contains("denoise"), "\(text)")
        }
    }
}

/// Whether the graph would hold a sharpen node for these values: PhotoDomain cannot see the graph,
/// so the rule (operator sheet 0.6) is restated here and PhotoImaging's tests check the graph.
enum DevelopGraphNodeFacts {
    static func sharpenNode(_ values: DevelopValues) -> Bool { !values.sharpen.isRenderIdentity }
}
