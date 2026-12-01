import Foundation
import PhotoDomain
import Testing

/// The S08 golden recipe fixtures (Tests/Fixtures/recipes/s08-golden.json, written by
/// make_recipe_fixtures.py independently of the Swift encoder).
struct S08GoldenRecipe: Decodable {
    struct Balance: Decodable {
        let mode: String
        let temperature: Int
        let tint: Int
    }

    let name: String
    let bytes: String
    let graphVersion: UInt32
    let exposureHundredths: Int
    let tone: S09GoldenRecipe.Tone
    let whiteBalance: Balance?
    let pinned: Bool
    let codec: String

    struct File: Decodable {
        let asset: String
        let fixtures: [S08GoldenRecipe]
    }

    static func load(filePath: String = #filePath) throws -> File {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/recipes/s08-golden.json")
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }

    var setting: WhiteBalanceSetting {
        get throws {
            guard let whiteBalance else { return .asShot }
            return try WhiteBalanceSetting(mode: try #require(WhiteBalanceMode(rawValue: whiteBalance.mode)),
                                           temperature: whiteBalance.temperature, tint: whiteBalance.tint)
        }
    }
}

/// S08 domain rules: the `whiteBalance` v1 setting and its recipe element, the As-Shot display
/// values, the Temperature track, provider overrides and the decode configuration, the provider's
/// capability answer, the white balance patch, command kind and labels, and the frame
/// approximation of the drag preview.
@Suite("S08 domain: white balance setting, mired track, provider overrides, patches, identities")
struct S08DomainTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }
    /// G0R7 file 01 (operator sheet 1.1): 5274.53662109375 K, tint 16.034523010253906.
    let asShot = AsShotWhiteBalance(temperature: 5274.53662109375, tint: 16.034523010253906)

    static func inspection(controls: [ProviderControl], decodability: RawDecodability = .decodable, provider: String = "apple.cirawfilter") -> RawInspection {
        RawInspection(
            providerID: provider, supportedDecoderVersions: ["8"], defaultDecoderVersion: "8", nativeWidth: 6960, nativeHeight: 4640,
            providerOrientation: 1, cameraModelListed: true, controls: controls,
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: decodability
        )
    }

    static let rawControls = [
        ProviderControl(name: "neutralTemperature", supported: true, value: 5274.53662109375),
        ProviderControl(name: "neutralTint", supported: true, value: 16.034523010253906),
        ProviderControl(name: "boostAmount", supported: true, value: 1),
        ProviderControl(name: "luminanceNoiseReductionAmount", supported: false, value: 0),
    ]

    // MARK: The setting

    @Test("Setting: As Shot is identity; explicit values are validated (2000…50000 K, −150…150) or invalidInput; clamping")
    func setting() throws {
        #expect(WhiteBalanceSetting.asShot.isIdentity && WhiteBalanceSetting.asShot.mode == nil)
        #expect(WhiteBalanceSetting.asShot.temperature == nil && WhiteBalanceSetting.asShot.tint == nil)
        #expect(WhiteBalanceSetting.asShot.popupMode == .asShot && WhiteBalanceSetting.asShot.description == "asShot")
        let custom = try WhiteBalanceSetting(mode: .custom, temperature: 5300, tint: 16)
        #expect(!custom.isIdentity && custom.mode == .custom && custom.temperature == 5300 && custom.tint == 16 && custom.popupMode == .custom)
        let auto = try WhiteBalanceSetting(mode: .auto, temperature: 4850, tint: 9)
        #expect(auto.popupMode == .auto)
        let sameNumbersAuto = try WhiteBalanceSetting(mode: .auto, temperature: 5300, tint: 16)
        #expect(custom != sameNumbersAuto, "the mode is part of the setting (and the recipe hash)")
        for (temperature, tint) in [(1999, 0), (50001, 0), (5300, 151), (5300, -151), (Int.max, 0), (5300, Int.min)] {
            let error = caughtPhotoError { _ = try WhiteBalanceSetting(mode: .custom, temperature: temperature, tint: tint) }
            #expect(error?.code == .invalidInput, "\(temperature), \(tint)")
        }
        let low = try WhiteBalanceSetting(mode: .custom, temperature: 2000, tint: 150)
        let high = try WhiteBalanceSetting(mode: .custom, temperature: 50000, tint: -150)
        #expect(low.temperature == 2000 && low.tint == 150 && high.temperature == 50000 && high.tint == -150, "the range ends are valid")
        #expect(WhiteBalanceSetting.clamping(temperature: 100, tint: 900) == low)
        #expect(WhiteBalanceSetting.clamping(temperature: 90000, tint: -900) == high)
        #expect(WhiteBalanceSetting.temperatureRange == 2000...50000 && WhiteBalanceSetting.tintRange == -150...150, "ADR-046 item 1")
        #expect(WhiteBalanceSetting.tintKeyboardStep == 5 && WhiteBalanceSetting.tintFineStep == 1, "ADR-046 item 2")
        #expect(WhiteBalanceSetting.operationID == "whiteBalance" && WhiteBalanceSetting.algorithmVersion == 1)
        #expect(WhiteBalancePopupMode.allCases.map(\.title) == ["As Shot", "Auto", "Custom"])
        #expect(WhiteBalanceField.temperature.controlID == "wb.temperature" && WhiteBalanceField.tint.controlID == "wb.tint")
        #expect(WhiteBalanceField.temperature.label == "Temperature" && WhiteBalanceField.tint.other == .temperature)
    }

    @Test("WB-F2: the rows show the As-Shot read-back rounded half away from zero (G0R7 file 01: 5275 K, +16)")
    func asShotDisplay() {
        #expect(asShot.displayTemperature == 5275 && asShot.displayTint == 16)
        #expect(AsShotWhiteBalance(temperature: 6543.5, tint: 55.5).displayTemperature == 6544)
        #expect(AsShotWhiteBalance(temperature: 6543.5, tint: 55.5).displayTint == 56)
        #expect(AsShotWhiteBalance(temperature: 4377.6, tint: -0.5).displayTint == -1, "half away from zero")
        #expect(AsShotWhiteBalance(temperature: 4377.6, tint: 4.86).displayTemperature == 4378)
        // Outside the ranges the display clamps (the provider does not: E-WB-API).
        #expect(AsShotWhiteBalance(temperature: 1500, tint: 400).displayTemperature == 2000)
        #expect(AsShotWhiteBalance(temperature: 60000, tint: -400).displayTint == -150)
        #expect(WhiteBalanceSetting.asShot.shown(.temperature, asShot: asShot) == 5275)
        #expect(WhiteBalanceSetting.asShot.shown(.tint, asShot: asShot) == 16)
        let custom = WhiteBalanceSetting.clamping(temperature: 6100, tint: -4)
        #expect(custom.shown(.temperature, asShot: asShot) == 6100 && custom.shown(.tint, asShot: asShot) == -4)
        #expect(WhiteBalanceSetting.temperatureText(5275) == "5275" && WhiteBalanceSetting.tintText(16) == "+16")
        #expect(WhiteBalanceSetting.tintText(0) == "0" && WhiteBalanceSetting.tintText(-8) == "-8")
    }

    @Test("A manual change is Custom with the other number as shown; a reset returns that number to As Shot and removes the operation when both are the As-Shot pair")
    func changeAndReset() {
        // From As Shot: Temperature moves, Tint is the rounded As-Shot value.
        let warmer = WhiteBalanceSetting.asShot.setting(.temperature, to: 6800, asShot: asShot)
        #expect(warmer == WhiteBalanceSetting.clamping(temperature: 6800, tint: 16) && warmer.mode == .custom)
        let both = warmer.setting(.tint, to: 36, asShot: asShot)
        #expect(both == WhiteBalanceSetting.clamping(temperature: 6800, tint: 36))
        // An Auto setting changed by hand becomes Custom.
        let auto = WhiteBalanceSetting.clamping(mode: .auto, temperature: 4850, tint: 9)
        #expect(auto.setting(.tint, to: 10, asShot: asShot).mode == .custom)
        // Values outside the range clamp.
        #expect(WhiteBalanceSetting.asShot.setting(.temperature, to: 99_999, asShot: asShot).temperature == 50000)
        // Reset Temperature first: Tint is still custom, so the operation stays.
        let tintOnly = both.resetting(.temperature, asShot: asShot)
        #expect(tintOnly == WhiteBalanceSetting.clamping(temperature: 5275, tint: 36))
        // Then reset Tint: both are the rounded As-Shot pair → exact As Shot (no operation).
        #expect(tintOnly.resetting(.tint, asShot: asShot) == .asShot)
        #expect(both.resetting(.tint, asShot: asShot) == WhiteBalanceSetting.clamping(temperature: 6800, tint: 16))
        // Resetting As Shot is As Shot; a Custom pair that already equals the As-Shot integers is removed by either reset.
        #expect(WhiteBalanceSetting.asShot.resetting(.temperature, asShot: asShot) == .asShot)
        let rounded = WhiteBalanceSetting.clamping(temperature: 5275, tint: 16)
        #expect(rounded != .asShot, "Custom 5275/+16 is not As Shot: As Shot keeps the provider's unrounded values")
        #expect(rounded.resetting(.temperature, asShot: asShot) == .asShot && rounded.resetting(.tint, asShot: asShot) == .asShot)
    }

    @Test("Typed values: Temperature takes digits with an optional K; Tint a sign and up to three digits; anything else is nil")
    func parsing() {
        #expect(WhiteBalanceSetting.parseTemperature("5300") == 5300 && WhiteBalanceSetting.parseTemperature(" 5300 K ") == 5300)
        #expect(WhiteBalanceSetting.parseTemperature("5300k") == 5300 && WhiteBalanceSetting.parseTemperature("6500 kelvin") == 6500)
        #expect(WhiteBalanceSetting.parseTemperature("99999") == 99999, "the caller clamps")
        for bad in ["", "K", "53.5", "+5300", "-5300", "5,300", "abc", "1234567", "5300 EV"] {
            #expect(WhiteBalanceSetting.parseTemperature(bad) == nil, "\(bad)")
        }
        #expect(WhiteBalanceSetting.parseTint("+16") == 16 && WhiteBalanceSetting.parseTint("-8") == -8 && WhiteBalanceSetting.parseTint("0") == 0)
        #expect(WhiteBalanceSetting.parseTint("\u{2212}12") == -12 && WhiteBalanceSetting.parseTint(" 150 ") == 150)
        for bad in ["", "+", "1.5", "1e1", "abcd", "1234", "++5"] {
            #expect(WhiteBalanceSetting.parseTint(bad) == nil, "\(bad)")
        }
    }

    // MARK: The Temperature track

    @Test("Temperature track: linear in mired, 2000 K left, 50000 K right; the sheet's table; every kelvin round-trips; strictly increasing")
    func miredTrack() {
        #expect(WhiteBalanceScale.position(kelvin: 2000) == 0 && WhiteBalanceScale.position(kelvin: 50000) == 1)
        #expect(WhiteBalanceScale.kelvin(position: 0) == 2000 && WhiteBalanceScale.kelvin(position: 1) == 50000)
        // m = 500 − 480·p, T = round(10⁶ / m): the table Tests/IndependentVerifier/s08_selfcheck.py computes independently.
        #expect(WhiteBalanceScale.kelvin(position: 0.25) == 2632 && WhiteBalanceScale.kelvin(position: 0.5) == 3846
            && WhiteBalanceScale.kelvin(position: 0.75) == 7143)
        #expect(abs(WhiteBalanceScale.position(kelvin: 5000) - 0.625) < 1e-12 && abs(WhiteBalanceScale.position(kelvin: 2500) - 0.208333333) < 1e-9)
        #expect(abs(WhiteBalanceScale.position(kelvin: 6500) - 0.721153846) < 1e-9 && abs(WhiteBalanceScale.position(kelvin: 10000) - 0.833333333) < 1e-9)
        #expect(WhiteBalanceScale.kelvin(position: -3) == 2000 && WhiteBalanceScale.kelvin(position: 7) == 50000, "positions clamp")
        #expect(WhiteBalanceScale.position(kelvin: 100) == 0 && WhiteBalanceScale.position(kelvin: 900_000) == 1, "temperatures clamp")
        var previous = -1.0
        var mismatches = 0
        for kelvin in 2000...50000 {
            let position = WhiteBalanceScale.position(kelvin: kelvin)
            if position <= previous { mismatches += 1 }
            previous = position
            if WhiteBalanceScale.kelvin(position: position) != kelvin { mismatches += 1 }
        }
        #expect(mismatches == 0, "48,001 temperatures: strictly increasing positions, exact round trip")
    }

    @Test("Key steps: ±2 mired (about ±50 K at 5000 K), Shift ±0.4 mired (about ±10 K), never less than 1 K, clamped at the ends")
    func keySteps() {
        #expect(WhiteBalanceScale.keyMiredStep == 2 && WhiteBalanceScale.fineKeyMiredStep == 0.4)
        #expect(WhiteBalanceScale.stepped(kelvin: 5000, direction: 1, fine: false) == 5051)
        #expect(WhiteBalanceScale.stepped(kelvin: 5000, direction: -1, fine: false) == 4950)
        #expect(WhiteBalanceScale.stepped(kelvin: 5000, direction: 1, fine: true) == 5010)
        #expect(WhiteBalanceScale.stepped(kelvin: 5000, direction: -1, fine: true) == 4990)
        #expect(WhiteBalanceScale.stepped(kelvin: 10000, direction: 1, fine: false) == 10204, "a constant mired step is more kelvin when warmer")
        #expect(WhiteBalanceScale.stepped(kelvin: 10000, direction: -1, fine: true) == 9960)
        #expect(WhiteBalanceScale.stepped(kelvin: 2000, direction: 1, fine: false) == 2008)
        #expect(WhiteBalanceScale.stepped(kelvin: 2000, direction: 1, fine: true) == 2002, "0.4 mired at 2000 K is 1.6 K: at least 1 K")
        // The ends.
        #expect(WhiteBalanceScale.stepped(kelvin: 2000, direction: -1, fine: false) == 2000)
        #expect(WhiteBalanceScale.stepped(kelvin: 50000, direction: 1, fine: false) == 50000)
        #expect(WhiteBalanceScale.stepped(kelvin: 50000, direction: -1, fine: false) == 45455)
        #expect(WhiteBalanceScale.stepped(kelvin: 49999, direction: 1, fine: true) == 50000)
        // Every step moves by at least 1 K in its direction (until an end), over the whole range.
        var stuck = 0
        for kelvin in stride(from: 2000, through: 50000, by: 7) {
            for fine in [false, true] {
                let up = WhiteBalanceScale.stepped(kelvin: kelvin, direction: 1, fine: fine)
                let down = WhiteBalanceScale.stepped(kelvin: kelvin, direction: -1, fine: fine)
                if kelvin < 50000, up <= kelvin { stuck += 1 }
                if kelvin > 2000, down >= kelvin { stuck += 1 }
                if !(2000...50000).contains(up) || !(2000...50000).contains(down) { stuck += 1 }
            }
        }
        #expect(stuck == 0)
    }

    // MARK: Recipes

    @Test("U-REC and WB-F5: the encoder writes exactly the golden bytes; the operation is first; As Shot writes none")
    func goldenRecipes() throws {
        let golden = try S08GoldenRecipe.load()
        #expect(golden.fixtures.count >= 10)
        for fixture in golden.fixtures {
            // The goldens record basicTone version 1 (ADR-144: written before process bump 2).
            let tone = try BasicToneValues(contrast: fixture.tone.contrast, whites: fixture.tone.whites, blacks: fixture.tone.blacks,
                                           version: BasicToneValues.legacyVersion)
            let recipe = DevelopRecipe(
                sourceAssetID: try AssetID(string: golden.asset), providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
                exposure: try ExposureValue(hundredths: fixture.exposureHundredths), basicTone: tone, graphVersion: fixture.graphVersion,
                whiteBalance: try fixture.setting
            )
            #expect(String(decoding: try recipe.encoded(), as: UTF8.self) == fixture.bytes, "\(fixture.name)")
            #expect(recipe.operationKinds.first == (fixture.whiteBalance == nil ? recipe.operationKinds.first : .whiteBalance), "\(fixture.name)")
            #expect(GraphRegistry.isCanonical(recipe.operationKinds) && recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            let expected = try fixture.setting
            #expect(recipe.values.whiteBalance == expected && recipe.with(values: recipe.values) == recipe, "\(fixture.name)")
        }
        #expect(golden.fixtures.contains { $0.whiteBalance?.mode == "auto" } && golden.fixtures.contains { $0.graphVersion == 2 })
    }

    @Test("WB-F1 (recipe half): a recipe without a white balance operation has the same bytes as before S08; As Shot is never encoded")
    func asShotBytes() throws {
        let g3 = try G3DomainGolden.load()
        let s08 = try S08GoldenRecipe.load()
        let before = try #require(g3.recipes.first { $0.name == "exposure-tone-v3" })
        let after = try #require(s08.fixtures.first { $0.name == "exposure-tone-v3" })
        #expect(before.bytes == after.bytes, "the same edit without white balance is byte-identical to the G3 golden")
        let empty = try #require(g3.recipes.first { $0.name == "empty-v3" })
        let asShotFixture = try #require(s08.fixtures.first { $0.name == "as-shot-v3" })
        #expect(empty.bytes == asShotFixture.bytes)
        // The import baseline is untouched, and setting As Shot on any recipe changes nothing.
        let baselineBytes = try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset))
        let recipeBytes = try baseline.encoded()
        let asShotBytes = try baseline.with(whiteBalance: .asShot).encoded()
        #expect(recipeBytes == baselineBytes && baseline.whiteBalance == .asShot && asShotBytes == baselineBytes)
        let text = String(decoding: baselineBytes, as: UTF8.self)
        #expect(!text.contains("whiteBalance") && !text.contains("asShot"))
        // Removing a custom white balance returns to the bytes without it.
        let edited = baseline.with(exposure: .clamping(hundredths: 37)).upgradedToCurrentGraph()
        let balanced = edited.with(whiteBalance: .clamping(temperature: 5300, tint: 16))
        let editedBytes = try edited.encoded()
        let balancedBytes = try balanced.encoded()
        let removedBytes = try balanced.with(whiteBalance: .asShot).encoded()
        #expect(balancedBytes != editedBytes && removedBytes == editedBytes)
    }

    @Test("Every way of changing a recipe keeps its white balance; a graph-1 recipe with one is disallowed until upgraded")
    func recipeCarriesWhiteBalance() throws {
        let setting = WhiteBalanceSetting.clamping(temperature: 4100, tint: -22)
        let recipe = baseline.with(whiteBalance: setting)
        #expect(recipe.graphVersion == 1 && recipe.disallowedOperationKinds == [.whiteBalance], "graph 1 has only exposure")
        let upgraded = recipe.upgradedToCurrentGraph()
        #expect(upgraded.whiteBalance == setting && upgraded.disallowedOperationKinds.isEmpty && upgraded.graphVersion == 3)
        #expect(upgraded.with(exposure: .clamping(hundredths: 50)).whiteBalance == setting)
        let contrast = try BasicToneValues(contrast: 5)
        #expect(upgraded.with(basicTone: contrast).whiteBalance == setting)
        #expect(upgraded.with(acceptedArtifacts: []).whiteBalance == setting)
        #expect(upgraded.pinning(providerID: "apple.cirawfilter", decoderVersion: "8").whiteBalance == setting)
        #expect(upgraded.operationKinds == [.whiteBalance])
        let moreContrast = try BasicToneValues(contrast: 12)
        let full = upgraded.with(exposure: .clamping(hundredths: 37)).with(basicTone: moreContrast)
        #expect(full.operationKinds == [.whiteBalance, .exposure, .basicTone], "the canonical order, whatever order the values were set in")
        var values = DevelopValues.identity
        #expect(values.whiteBalance == .asShot && values.isIdentity)
        values.whiteBalance = setting
        #expect(!values.isIdentity && baseline.with(values: values).whiteBalance == setting)
    }

    // MARK: Provider overrides and the decode configuration

    @Test("Override mapping: As Shot is no override; an explicit setting is neutralTemperature and neutralTint in provider units, encoded with sorted keys")
    func overrideMapping() throws {
        #expect(DevelopValues.identity.providerOverrides.isEmpty && DevelopValues.identity.providerOverrides == .none)
        let strong = try BasicToneValues(contrast: 50)
        #expect(DevelopValues(exposure: .clamping(hundredths: 300), basicTone: strong).providerOverrides.isEmpty,
                "graph operations are never provider overrides")
        let overrides = DevelopValues(whiteBalance: .clamping(temperature: 5300, tint: -16)).providerOverrides
        #expect(overrides[.neutralTemperature] == 5300 && overrides[.neutralTint] == -16, "no sign conversion: + is magenta on both scales (E-WB-API)")
        #expect(overrides.controls == [.neutralTemperature, .neutralTint] && !overrides.isEmpty)
        #expect(overrides.value(named: "neutralTemperature") == 5300 && overrides.value(named: "boostAmount") == nil)
        // The mode never reaches the provider.
        #expect(DevelopValues(whiteBalance: .clamping(mode: .auto, temperature: 5300, tint: -16)).providerOverrides == overrides)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(overrides), as: UTF8.self) == #"{"neutralTemperature":5300,"neutralTint":-16}"#)
        #expect(String(decoding: try encoder.encode(ProviderOverrides.none), as: UTF8.self) == "{}")
        #expect(ProviderOverrides.Control.allCases.map(\.rawValue)
            == ["neutralTemperature", "neutralTint", "colorNoiseReductionAmount", "contrastAmount", "luminanceNoiseReductionAmount"],
                "white balance (S08) and the provider's noise reduction (S13) can be overridden; nothing else")
        #expect(overrides.description == "neutralTemperature=5300.0 neutralTint=-16.0" && ProviderOverrides.none.description == "none")
    }

    @Test("Key changes: the configuration records the overrides next to the unchanged read-back defaults; policy 2; every value is another configuration")
    func decodeConfigOverrides() throws {
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        let base = DecodeConfig(sourceHash: hash, inspection: Self.inspection(controls: Self.rawControls), decoderSelection: "providerDefault",
                                osRawIdentity: "27A1", orientation: 1)
        #expect(DecodeConfig.adapterPolicyVersion == 2 && base.adapterPolicyVersion == 2, "the adapter policy changed with the overrides")
        #expect(base.overrides.isEmpty)
        let baseText = String(decoding: try base.encoded(), as: UTF8.self)
        #expect(baseText.contains(#""overrides":{}"#) && baseText.contains(#""adapterPolicyVersion":2"#))
        #expect(base.effectiveValue("neutralTemperature") == 5274.53662109375 && base.effectiveValue("neutralTint") == 16.034523010253906)
        #expect(base.effectiveValue("luminanceNoiseReductionAmount") == nil, "an unsupported control is never set")
        #expect(base.effectiveValue("noSuchControl") == nil)
        let unchanged = try base.applying(.none)
        #expect(unchanged == base, "As Shot keeps the configuration and its hash")

        let custom = DevelopValues(whiteBalance: .clamping(temperature: 5300, tint: 16)).providerOverrides
        let overridden = try base.applying(custom)
        #expect(overridden != base && overridden.overrides == custom)
        #expect(overridden.controls == base.controls, "the read-back defaults remain recorded")
        #expect(overridden.effectiveValue("neutralTemperature") == 5300 && overridden.effectiveValue("neutralTint") == 16)
        #expect(overridden.effectiveValue("boostAmount") == 1, "every other control keeps its default")
        let text = String(decoding: try overridden.encoded(), as: UTF8.self)
        #expect(text.contains(#""overrides":{"neutralTemperature":5300,"neutralTint":16}"#))
        #expect(text.contains(#""name":"neutralTemperature","supported":true,"value":5274.53662109375"#), "As Shot is still in the bytes")
        // Another value, the tint alone, or the rounded As-Shot integers: each is its own configuration.
        var seen = Set<Data>([try base.encoded(), try overridden.encoded()])
        for (temperature, tint) in [(5301, 16), (5300, 17), (5275, 16), (2000, -150), (50000, 150)] {
            let other = try base.applying(DevelopValues(whiteBalance: .clamping(temperature: temperature, tint: tint)).providerOverrides)
            let bytes = try other.encoded()
            #expect(seen.insert(bytes).inserted, "\(temperature), \(tint)")
        }
        // Applying replaces the set: back to none is the base again; re-applying is idempotent.
        let back = try overridden.applying(.none)
        let again = try overridden.applying(custom)
        #expect(back == base && again == overridden)
        #expect(try back.encoded() == base.encoded())
    }

    @Test("Capability: the provider's own control inventory decides; a provider without the controls refuses the override, typed")
    func providerCapability() throws {
        let raw = Self.inspection(controls: Self.rawControls)
        #expect(raw.whiteBalanceSupport == .supported && raw.supports(.neutralTemperature) && raw.supports(.neutralTint))
        #expect(AsShotWhiteBalance(inspection: raw) == asShot)
        // A rendered-file provider reports no kelvin controls (whatever its ID or the file's name is).
        for provider in ["apple.cirawfilter", "apple.imageio.rendered", "anything"] {
            let rendered = Self.inspection(controls: [], provider: provider)
            #expect(rendered.whiteBalanceSupport == .unsupported(reason: WhiteBalanceSupport.notRawReason), "\(provider)")
            #expect(AsShotWhiteBalance(inspection: rendered) == nil && !rendered.supports(.neutralTemperature))
        }
        // Reported but not supported, only one of the two, a non-finite or zero temperature: unsupported.
        let unsupported = [
            [ProviderControl(name: "neutralTemperature", supported: false, value: 5000), ProviderControl(name: "neutralTint", supported: true, value: 0)],
            [ProviderControl(name: "neutralTemperature", supported: true, value: 5000)],
            [ProviderControl(name: "neutralTemperature", supported: true, value: .nan), ProviderControl(name: "neutralTint", supported: true, value: 0)],
            [ProviderControl(name: "neutralTemperature", supported: true, value: 0), ProviderControl(name: "neutralTint", supported: true, value: 0)],
        ]
        for controls in unsupported {
            #expect(!Self.inspection(controls: controls).whiteBalanceSupport.isSupported, "\(controls.map(\.name))")
        }
        let undecodable = Self.inspection(controls: Self.rawControls, decodability: .unsupported(.emptyOutput))
        #expect(!undecodable.whiteBalanceSupport.isSupported && undecodable.whiteBalanceSupport.reason?.contains("cannot be decoded") == true)
        #expect(WhiteBalanceSupport.supported.reason == nil)

        let overrides = DevelopValues(whiteBalance: .clamping(temperature: 5300, tint: 16)).providerOverrides
        #expect(raw.supports(overrides) && raw.supports(.none) && !Self.inspection(controls: []).supports(overrides))
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        let rendered = DecodeConfig(sourceHash: hash, inspection: Self.inspection(controls: []), decoderSelection: "providerDefault",
                                    osRawIdentity: "27A1", orientation: 1)
        let error = caughtPhotoError { _ = try rendered.applying(overrides) }
        #expect(error?.code == .unsupportedOperation && error?.retryability == .permanent)
        #expect(error?.safeDiagnostic.hasPrefix(DecodeConfig.overrideUnsupportedDiagnostic) == true)
        // S08 review: the refusal carries the id of the recipe operation that was refused.
        #expect(error?.refusedOperation == "whiteBalance" && error?.detail == .operationRefused(operation: RecipeOperationKind.whiteBalance.operationID))
        #expect(overrides.operations == [.whiteBalance] && ProviderOverrides.none.operations.isEmpty)
        #expect(overrides.refusedBy("no overrides here").refusedOperation == "whiteBalance")
        #expect(ProviderOverrides.Control.allCases.allSatisfy { $0.operation == .whiteBalance || $0.operation == .noiseReduction })
        #expect(PhotoError(.unsupportedOperation, safeDiagnostic: "another refusal").refusedOperation == nil)
        #expect(caughtPhotoError { _ = try rendered.applying(.none) } == nil, "As Shot is always applicable")
        var nonFinite = ProviderOverrides.none
        nonFinite[.neutralTemperature] = .infinity
        let base = DecodeConfig(sourceHash: hash, inspection: raw, decoderSelection: "providerDefault", osRawIdentity: "27A1", orientation: 1)
        #expect(caughtPhotoError { _ = try base.applying(nonFinite) }?.code == .invalidInput)
    }

    // MARK: Patches, command kinds and labels

    @Test("The white balance patch: one command kind, the label of its change, the whole setting applied or removed, intent JSON")
    func patch() throws {
        let setting = WhiteBalanceSetting.clamping(temperature: 5300, tint: 16)
        let labels: [(WhiteBalanceChange, String)] = [
            (.temperature, "Temperature"), (.tint, "Tint"), (.picker, "White Balance (picker)"), (.auto, "Auto White Balance"),
            (.asShot, "White Balance: As Shot"),
        ]
        #expect(WhiteBalanceChange.allCases.count == labels.count)
        for (change, label) in labels {
            let patch = EditPatch.setWhiteBalance(setting, change)
            #expect(patch.historyLabel == label && patch.commandKind == "edit.whiteBalance", "\(change)")
            #expect(patch.applied(to: baseline).whiteBalance == setting && patch.autoToneAlgorithm == nil)
            #expect(patch.autoWhiteBalanceAlgorithm == (change == .auto ? 1 : nil), "provenance only for Auto")
            #expect(!patch.setsUnavailableField(on: baseline))
        }
        #expect(EditCommandKind.whiteBalance == "edit.whiteBalance" && EditCommandKind.all.contains("edit.whiteBalance"))
        #expect(EditCommandKind.developEdits.contains("edit.whiteBalance"))
        // The patch replaces the whole setting and keeps every other value; As Shot removes the operation.
        let whites = try BasicToneValues(whites: 9)
        let edited = baseline.with(exposure: .clamping(hundredths: 37)).with(basicTone: whites)
        let balanced = EditPatch.setWhiteBalance(setting, .temperature).applied(to: edited)
        #expect(balanced.exposure == edited.exposure && balanced.basicTone == edited.basicTone && balanced.whiteBalance == setting)
        #expect(EditPatch.setWhiteBalance(.asShot, .asShot).applied(to: balanced) == edited)
        #expect(EditPatch.setExposure(.zero).applied(to: balanced).whiteBalance == setting)
        #expect(EditPatch.setTone(.contrast, 5).applied(to: balanced).whiteBalance == setting)
        #expect(EditPatch.applyAutoTone(.zero, .identity).applied(to: balanced).whiteBalance == setting, "Auto Tone never touches white balance")
        // Intent JSON (the independent verifier V120 reads it).
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(EditPatch.setWhiteBalance(setting, .picker)), as: UTF8.self)
            == #"{"setWhiteBalance":{"change":"picker","mode":"custom","temperature":5300,"tint":16}}"#)
        #expect(String(decoding: try encoder.encode(EditPatch.setWhiteBalance(.asShot, .asShot)), as: UTF8.self)
            == #"{"setWhiteBalance":{"change":"asShot","mode":"asShot"}}"#)
        #expect(String(decoding: try encoder.encode(EditPatch.setWhiteBalance(.asShot, .tint)), as: UTF8.self)
            == #"{"setWhiteBalance":{"change":"tint","mode":"asShot"}}"#, "a reset that returned to As Shot")
        #expect(String(decoding: try encoder.encode(EditPatch.setWhiteBalance(.clamping(mode: .auto, temperature: 4850, tint: -9), .auto)), as: UTF8.self)
            == #"{"setWhiteBalance":{"change":"auto","mode":"auto","temperature":4850,"tint":-9}}"#)
    }

    @Test("The recovered-step label of a white balance gesture: the row when only one number of an explicit setting differs, else White Balance")
    func recoveredLabels() throws {
        let custom = baseline.with(whiteBalance: .clamping(temperature: 5300, tint: 16)).upgradedToCurrentGraph()
        #expect(HistoryLabels.gestureLabel(from: custom, to: custom.with(whiteBalance: .clamping(temperature: 6000, tint: 16))) == "Temperature")
        #expect(HistoryLabels.gestureLabel(from: custom, to: custom.with(whiteBalance: .clamping(temperature: 5300, tint: 30))) == "Tint")
        #expect(HistoryLabels.gestureLabel(from: custom, to: custom.with(whiteBalance: .clamping(temperature: 6000, tint: 30))) == "White Balance")
        #expect(HistoryLabels.gestureLabel(from: baseline, to: custom) == "White Balance", "from As Shot the recipe cannot say which row moved")
        #expect(HistoryLabels.gestureLabel(from: custom, to: custom.with(whiteBalance: .asShot)) == "White Balance")
        #expect(HistoryLabels.gestureLabel(from: custom, to: custom.with(exposure: .clamping(hundredths: 5))) == "Exposure", "S05/S09 labels are unchanged")
        let whites = try BasicToneValues(whites: 5)
        #expect(HistoryLabels.gestureLabel(from: custom, to: custom.with(basicTone: whites)) == "Whites")
        let mixed = custom.with(whiteBalance: .clamping(temperature: 6000, tint: 16)).with(exposure: .clamping(hundredths: 5))
        #expect(HistoryLabels.gestureLabel(from: custom, to: mixed) == "Edit")
        #expect(HistoryLabels.recovered("Temperature") == "Recovered Temperature (not saved before quit)")
    }

    // MARK: Identities, geometry and switches

    @Test("The drag preview is a declared approximation of the frame identity, not of the presentation state")
    func frameApproximation() throws {
        #expect(FrameApproximation.allCases.map(\.rawValue) == ["none", "scale", "wb", "maskStatistic", "autoCAPending", "autoCAFitEstimate", "sceneStageFallback"],
                "S13 adds maskStatistic; S17c autoCAPending and autoCAFitEstimate; ADR-140 sceneStageFallback")
        let variant = VariantID()
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 3, count: 32))
        let state = PresentationState(variantID: variant, generation: 4, recipeHash: hash, diagnostic: .none, displaySpaceID: "sRGB")
        let exact = FrameIdentity(variantID: variant, generation: 4, recipeHash: hash, diagnostic: .none, displaySpaceID: "sRGB", quality: .fit)
        let preview = FrameIdentity(variantID: variant, generation: 4, recipeHash: hash, diagnostic: .none, displaySpaceID: "sRGB",
                                    quality: .fit, approximation: .scale)
        #expect(exact.approximation == .none && exact.isExact && !preview.isExact)
        #expect(exact.matches(state) && preview.matches(state), "both render the state's recipe")
        #expect(exact != preview, "they are different frames")
        let placeholder = FrameIdentity(variantID: variant, generation: 4, recipeHash: nil, diagnostic: .none, displaySpaceID: "sRGB", quality: .cached)
        #expect(!placeholder.isExact)
    }

    @Test("The picker's click → source point conversion: fit (centered frame) and 100% (viewport), nil outside the photo")
    func clickConversion() {
        // A 6000×4000 photo in an 1800×1400 canvas: the fit frame is 1800×1200, 100 px below the top.
        let fit = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1800, canvasPixelHeight: 1400)
        let inside = ViewGeometry.normalizedPoint(view: fit, canvasX: 900, canvasY: 700, imageWidth: 6000, imageHeight: 4000)
        #expect(inside == NormalizedPoint(x: 0.5, y: 0.5))
        #expect(ViewGeometry.normalizedPoint(view: fit, canvasX: 0, canvasY: 100, imageWidth: 6000, imageHeight: 4000) == NormalizedPoint(x: 0, y: 0))
        let corner = ViewGeometry.normalizedPoint(view: fit, canvasX: 1799, canvasY: 1299, imageWidth: 6000, imageHeight: 4000)
        #expect(abs((corner?.x ?? 0) - 1799.0 / 1800) < 1e-12 && abs((corner?.y ?? 0) - 1199.0 / 1200) < 1e-12)
        for (x, y) in [(900.0, 99.0), (900.0, 1300.0), (-1.0, 700.0), (1800.0, 700.0)] {
            #expect(ViewGeometry.normalizedPoint(view: fit, canvasX: x, canvasY: y, imageWidth: 6000, imageHeight: 4000) == nil, "\(x), \(y) is the surround")
        }
        // 100%: the viewport's origin plus the click, at the center of that source pixel.
        let full = ViewTransform(zoom: .actualPixels, center: NormalizedPoint(x: 0.5, y: 0.5), canvasPixelWidth: 1800, canvasPixelHeight: 1400)
        let origin = ViewGeometry.viewportOrigin(center: full.center, imageWidth: 6000, imageHeight: 4000, canvasWidth: 1800, canvasHeight: 1400)
        let picked = ViewGeometry.normalizedPoint(view: full, canvasX: 10.7, canvasY: 20.2, imageWidth: 6000, imageHeight: 4000)
        #expect(picked == NormalizedPoint(x: (Double(origin.x + 10) + 0.5) / 6000, y: (Double(origin.y + 20) + 0.5) / 4000))
        // A photo smaller than the canvas at 100% is centered: a click beside it is not on the photo.
        let small = ViewGeometry.normalizedPoint(view: full, canvasX: 5, canvasY: 5, imageWidth: 800, imageHeight: 600)
        #expect(small == nil)
        #expect(ViewGeometry.normalizedPoint(view: full, canvasX: 900, canvasY: 700, imageWidth: 800, imageHeight: 600) != nil)
        #expect(ViewGeometry.normalizedPoint(view: fit, canvasX: 1, canvasY: 1, imageWidth: 0, imageHeight: 0) == nil)
    }

    @Test("Switches: the picker and Auto white balance are not qualified in this build; their reasons are stated")
    func switches() {
        #expect(!WhiteBalanceFeatures.pickerQualified, "set only after the phase-2 acceptance passes (operator sheet 6.2)")
        #expect(!WhiteBalanceFeatures.autoQualified, "ADR-150 item 14: no Auto in Beta 1")
        #expect(WhiteBalanceFeatures.autoUnavailableReason == "One-click Auto white balance is not available yet")
        #expect(!WhiteBalanceFeatures.pickerUnqualifiedReason.isEmpty && WhiteBalanceFeatures.autoAlgorithmVersion == 1)
        #expect(GraphRegistry.isAvailable(.whiteBalance) && GraphRegistry.entry(for: .whiteBalance).slot == .providerDecode)
    }
}
