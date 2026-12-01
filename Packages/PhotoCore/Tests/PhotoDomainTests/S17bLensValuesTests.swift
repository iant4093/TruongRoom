import Foundation
import PhotoDomain
import Testing

/// The `lensProfile` / `lensManual` params of a golden (as recipe bytes carry them), decoded here
/// with JSONDecoder, independently of PhotoParsers (which this target cannot import).
struct S17bRecipeLensParams: Decodable, Hashable {
    struct Reference: Decodable, Hashable {
        let calibAspect: Double
        let calibCrop: Double
        let key: String
        let mountRelation: String
        let name: String
        let source: String
        let sourceVersion: String
    }

    struct Channel: Decodable, Hashable {
        let focal: [Double]
        let imageCenter: [Double]
        let scale: Double
        let terms: [Double]
    }

    /// A Lensfun `{model, terms}` or an LCP model (`focal`, `imageCenter`; `red`/`blue` for CA).
    struct Model: Decodable, Hashable {
        let model: String
        let terms: [Double]?
        let focal: [Double]?
        let imageCenter: [Double]?
        let red: Channel?
        let blue: Channel?
    }

    struct Resolution: Decodable, Hashable {
        let center: [Double]
        let distortion: Model?
        let flags: [String]
        let imageCrop: Double
        let orientation: Int
        let realFocal: Double
        let tca: Model?
        let vignetting: Model?
    }

    struct Scales: Decodable, Hashable {
        let distortion: Int
        let tca: Int
        let vignetting: Int
    }

    struct Selection: Decodable, Hashable {
        let mode: String
        let ruleID: String?
    }

    struct Shot: Decodable, Hashable {
        let apertureSource: String
        let distanceM: Double?
        let fNumber: Double?
        let focalMM: Double?
        let focalSource: String
    }

    let enable: Bool
    let profile: Reference?
    let resolved: Resolution?
    let scales: Scales
    let selection: Selection
    let shot: Shot

    struct Unknown: Error {
        let what: String
    }

    static func token<T: RawRepresentable>(_ text: String, _: T.Type) throws -> T where T.RawValue == String {
        guard let value = T(rawValue: text) else { throw Unknown(what: text) }
        return value
    }

    static func acm(_ focal: [Double]?, _ center: [Double]?, _ terms: [Double]?, count: Int) throws -> LensACMModel {
        guard let focal, let center, let terms, focal.count == 2, center.count == 2 else { throw Unknown(what: "acm") }
        return try LensACMModel(focalX: focal[0], focalY: focal[1], centerX: center[0], centerY: center[1], terms: terms, termCount: count)
    }

    /// The Domain values these params stand for, built with the public initializers (which validate).
    var values: LensProfileValues {
        get throws {
            let reference = try profile.map { p in
                try LensProfileReference(calibAspect: p.calibAspect, calibCrop: p.calibCrop, key: p.key,
                                         mountRelation: try Self.token(p.mountRelation, LensMountRelation.self), name: p.name,
                                         source: try Self.token(p.source, LensProfileSourceID.self), sourceVersion: p.sourceVersion)
            }
            var resolution: LensProfileResolution?
            if let r = resolved {
                var distortion: LensDistortionTerms?
                if let d = r.distortion {
                    let t = d.terms ?? []
                    switch d.model {
                    case "poly3": distortion = .poly3(k1: t[0])
                    case "poly5": distortion = .poly5(k1: t[0], k2: t[1])
                    case "ptlens": distortion = .ptlens(a: t[0], b: t[1], c: t[2])
                    default: distortion = .acm(try Self.acm(d.focal, d.imageCenter, d.terms, count: 5))
                    }
                }
                var tca: LensTCATerms?
                if let c = r.tca {
                    switch c.model {
                    case "linear": tca = .linear(red: c.terms?[0] ?? 0, blue: c.terms?[1] ?? 0)
                    case "poly3": tca = .poly3(c.terms ?? [])
                    default:
                        guard let red = c.red, let blue = c.blue else { throw Unknown(what: "acm tca") }
                        tca = .acm(red: try LensACMChromatic(model: try Self.acm(red.focal, red.imageCenter, red.terms, count: 5), scale: red.scale),
                                   blue: try LensACMChromatic(model: try Self.acm(blue.focal, blue.imageCenter, blue.terms, count: 5), scale: blue.scale))
                    }
                }
                var vignetting: LensVignettingTerms?
                if let v = r.vignetting {
                    vignetting = v.model == "pa" ? .pa(k1: v.terms?[0] ?? 0, k2: v.terms?[1] ?? 0, k3: v.terms?[2] ?? 0)
                        : .acm(try Self.acm(v.focal, v.imageCenter, v.terms, count: 3))
                }
                guard let orientation = ExifOrientation(rawValue: r.orientation) else { throw Unknown(what: "orientation") }
                resolution = try LensProfileResolution(
                    centerX: r.center[0], centerY: r.center[1], distortion: distortion, tca: tca, vignetting: vignetting,
                    flags: try r.flags.map { try Self.token($0, LensResolutionFlag.self) }, imageCrop: r.imageCrop, orientation: orientation,
                    realFocal: r.realFocal
                )
            }
            return try LensProfileValues(
                enabled: enable, profile: reference, resolved: resolution,
                scales: try LensComponentScales(distortion: scales.distortion, tca: scales.tca, vignetting: scales.vignetting),
                selection: try LensSelection(mode: try Self.token(selection.mode, LensSelectionMode.self), ruleID: selection.ruleID),
                shot: try LensShotParameters(focalMM: shot.focalMM, focalSource: try Self.token(shot.focalSource, LensValueSource.self),
                                             fNumber: shot.fNumber, apertureSource: try Self.token(shot.apertureSource, LensValueSource.self),
                                             distanceM: shot.distanceM)
            )
        }
    }
}

struct S17bRecipeManualParams: Decodable, Hashable {
    struct Vignetting: Decodable, Hashable {
        let amount: Int
        let midpoint: Int
    }

    let distortion: Int
    let vignetting: Vignetting

    var values: LensManualValues {
        get throws { try LensManualValues(distortion: distortion, vignettingAmount: vignetting.amount, vignettingMidpoint: vignetting.midpoint) }
    }
}

/// Tests/Fixtures/recipes/s17b-golden.json, written by make_recipe_fixtures.py with json.dumps.
struct S17bLensGoldenRecipes: Decodable {
    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let lensProfile: S17bRecipeLensParams?
        let lensManual: S17bRecipeManualParams?
        let profileOperation: String?
        let kinds: [String]
        let exposureHundredths: Int
        let withTone: Bool
        let withPerspective: Bool
        let withCrop: Bool
        let profileRenders: [String]
        let manualRenders: Bool
    }

    let asset: String
    let flags: [String]
    let recipes: [Recipe]

    static func load() throws -> S17bLensGoldenRecipes {
        try JSONDecoder().decode(S17bLensGoldenRecipes.self, from: Data(contentsOf: S16GeometryFixtures.url("recipes/s17b-golden.json")))
    }

    /// The crop of the golden "both-with-everything".
    static var everythingCrop: CropValues {
        get throws { try CropValues(left: 100_000, top: 100_000, right: 900_000, bottom: 900_000, aspect: .free, constrain: true) }
    }

    func recipe(_ name: String) throws -> Recipe {
        guard let found = recipes.first(where: { $0.name == name }) else { throw S17bRecipeLensParams.Unknown(what: name) }
        return found
    }
}

/// S17b domain: `lensProfile` v1 and `lensManual` v1 values and validation, the encoder against the
/// independent goldens, recipe identity vs render identity, the canonical order, the Lens Corrections
/// patches (`edit.lens`: labels, application, crop refit, intent JSON), the recovered-step label, the
/// Copy/Paste/Sync rows (assignment rule) and the Lightroom XMP mapping (structural, unverified).
@Suite("S17b domain: lens values, encoder goldens, edit.lens patches, settings rows, XMP mapping")
struct S17bLensValuesTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }
    static let r7 = GeometrySourceSize(width: 6960, height: 4640)
    static let pinned = RecipeProviderConfig.pinned(providerID: "apple.cirawfilter", decoderVersion: "9")

    func golden(_ name: String) throws -> LensProfileValues {
        try #require(try S17bLensGoldenRecipes.load().recipe(name).lensProfile).values
    }

    // MARK: Encoder goldens

    @Test("The app's encoder reproduces every S17b golden recipe byte for byte, in the canonical order")
    func goldenBytes() throws {
        let file = try S17bLensGoldenRecipes.load()
        #expect(file.asset == asset.description && file.recipes.count >= 12)
        // The goldens record perspective version 1 (written before ADR-099.2a): the encoder must keep a recorded
        // version 1 byte for byte (ADR-099.3), as the S16b goldens' version-1 entries (lrp-fix-transform pins them too).
        let perspectiveV1 = try PerspectiveValues(vertical: -24, version: 1)
        for fixture in file.recipes {
            let profile = try fixture.lensProfile?.values ?? .identity
            let manual = try fixture.lensManual?.values ?? .identity
            let recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: Self.pinned, exposure: try ExposureValue(hundredths: fixture.exposureHundredths),
                basicTone: fixture.withTone ? (try BasicToneValues(contrast: 12, version: BasicToneValues.legacyVersion)) : .identity, graphVersion: 3,
                crop: fixture.withCrop ? try S17bLensGoldenRecipes.everythingCrop : .identity,
                perspective: fixture.withPerspective ? perspectiveV1 : .identity,
                lensProfile: profile, lensManual: manual
            )
            let text = String(decoding: try recipe.encoded(), as: UTF8.self)
            #expect(text == fixture.bytes, "\(fixture.name)")
            if let operation = fixture.profileOperation { #expect(text.contains(operation), "\(fixture.name): the lensProfile element") }
            #expect(recipe.operationKinds.map(\.rawValue) == fixture.kinds, "\(fixture.name)")
            #expect(recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
            // Render identity is not recipe identity: what renders is the documented rule.
            #expect(Set(profile.renderedComponents.map(\.rawValue)) == Set(fixture.profileRenders), "\(fixture.name)")
            #expect(manual.isRenderIdentity == !fixture.manualRenders, "\(fixture.name)")
            #expect(recipe.values.lensProfile == profile && recipe.values.lensManual == manual, "\(fixture.name)")
        }
        // The flag list the fixture generator wrote by hand is the Domain's.
        #expect(file.flags == LensResolutionFlag.allCases.map(\.rawValue))
    }

    // MARK: Values

    @Test("Recipe identity vs render identity: no operation at identity; stored-but-inert values render nothing")
    func identities() throws {
        #expect(LensProfileValues.identity.isRecipeIdentity && LensProfileValues.identity.isRenderIdentity)
        #expect(LensManualValues.identity.isRecipeIdentity && LensManualValues.identity.isRenderIdentity)
        #expect(LensManualValues.identity == (try LensManualValues()), "defaults 0, 0, 50")
        for name in ["enabled-without-profile", "disabled-with-profile", "profile-unresolved", "scales-zero"] {
            let values = try golden(name)
            #expect(!values.isRecipeIdentity && values.isRenderIdentity && !values.rendersGeometry, "\(name)")
            #expect(LensCorrectionValues(profile: values).isGeometryIdentity && LensCorrectionValues(profile: values).isVignettingIdentity, "\(name)")
        }
        let midpoint = LensManualValues.identity.with(.vignettingMidpoint, 70)
        #expect(!midpoint.isRecipeIdentity && midpoint.isRenderIdentity, "a midpoint alone is stored and renders nothing")
        let edges = try golden("scales-edges")
        #expect(edges.renderedComponents == [.distortion] && edges.rendersGeometry, "tca at 0 and no vignetting terms")
        let lcp = try golden("lcp-acm-manual-other-mount")
        #expect(lcp.resolved?.isLCP == true && lcp.renderedComponents == Set(LensComponent.allCases))
        let manual = LensManualValues.identity.with(.distortion, -30)
        #expect(!LensCorrectionValues(manual: manual).isGeometryIdentity && LensCorrectionValues(manual: manual).isVignettingIdentity)
        #expect(!LensCorrectionValues(manual: LensManualValues.identity.with(.vignettingAmount, 20)).isVignettingIdentity)
        #expect(LensCorrectionValues.identity.isGeometryIdentity && LensCorrectionValues.identity.isVignettingIdentity)
    }

    @Test("Validation: ranges, term counts, ptlens normalization, LCP/Lensfun never mixed, rule IDs, sources agree")
    func validation() throws {
        let reference = try #require(try golden("lensfun-ptlens-pa-auto").profile)
        #expect(throws: PhotoError.self) { try LensComponentScales(distortion: 201) }
        #expect(throws: PhotoError.self) { try LensComponentScales(vignetting: -1) }
        #expect(throws: PhotoError.self) { try LensManualValues(distortion: 101) }
        #expect(throws: PhotoError.self) { try LensManualValues(vignettingMidpoint: -1) }
        #expect(throws: PhotoError.self) { try LensManualValues(vignettingAmount: -101) }
        #expect(LensManualValues.identity.with(.vignettingMidpoint, 150).vignettingMidpoint == 100, "with(_:_:) clamps")
        #expect(LensComponentScales.defaults.with(.tca, 250).tca == 200 && LensComponentScales.defaults.with(.tca, -5).tca == 0)
        #expect(throws: PhotoError.self) {
            try LensProfileResolution(distortion: .ptlens(a: 0.25, b: 0.5, c: 0.25), tca: nil, vignetting: nil, flags: [], imageCrop: 1.6,
                                      orientation: .up, realFocal: 40)
        }
        #expect(throws: PhotoError.self) {
            try LensProfileResolution(distortion: .poly3(k1: .nan), tca: nil, vignetting: nil, flags: [], imageCrop: 1.6, orientation: .up, realFocal: 40)
        }
        #expect(throws: PhotoError.self) {
            try LensProfileResolution(distortion: nil, tca: .poly3([1, 1, 0, 0, 0]), vignetting: nil, flags: [], imageCrop: 1.6, orientation: .up,
                                      realFocal: 40)
        }
        let model = try LensACMModel(focalX: 1.7, focalY: 1.7, centerX: 0.5, centerY: 0.5, terms: [-0.9, 0.35, -0.08], termCount: 3)
        #expect(throws: PhotoError.self) {
            try LensProfileResolution(distortion: .poly3(k1: -0.01), tca: nil, vignetting: .acm(model), flags: [], imageCrop: 1.6, orientation: .up,
                                      realFocal: 40)
        }
        #expect(throws: PhotoError.self) { try LensACMModel(focalX: 1.7, focalY: 1.7, centerX: 1.2, centerY: 0.5, terms: [0, 0, 0], termCount: 3) }
        #expect(throws: PhotoError.self) { try LensACMChromatic(model: model, scale: 3) }
        let sorted = try LensProfileResolution(distortion: nil, tca: nil, vignetting: nil, flags: [.noAperture, .focusDistanceAssumed, .noAperture],
                                               imageCrop: 1.6, orientation: .up, realFocal: 40)
        #expect(sorted.flags == [.focusDistanceAssumed, .noAperture], "sorted and unique")
        #expect(throws: PhotoError.self) { try LensSelection(mode: .rule) }
        #expect(throws: PhotoError.self) { try LensSelection(mode: .manual, ruleID: "rule-a") }
        #expect(throws: PhotoError.self) { try LensSelection(mode: .rule, ruleID: "Rule-A") }
        #expect(LensRuleID.isValid("rule-r7-no-lens-data") && !LensRuleID.isValid("rule-") && !LensRuleID.isValid("rule-" + String(repeating: "a", count: 49)))
        #expect(throws: PhotoError.self) { try LensShotParameters(focalMM: 40, focalSource: .none, fNumber: nil, apertureSource: .none) }
        #expect(throws: PhotoError.self) { try LensShotParameters(focalMM: nil, focalSource: .exif, fNumber: nil, apertureSource: .none) }
        #expect(throws: PhotoError.self) {
            try LensProfileValues(enabled: true, profile: nil, resolved: try golden("lensfun-ptlens-pa-auto").resolved)
        }
        #expect(throws: PhotoError.self) { try LensProfileValues(enabled: true, profile: nil, resolved: nil, selection: try LensSelection(mode: .manual)) }
        #expect(throws: PhotoError.self) {
            try LensProfileReference(calibAspect: 1.5, calibCrop: 1.6, key: "a\u{7}b", mountRelation: .native, name: "x", source: .lensfun, sourceVersion: "1")
        }
        #expect(throws: PhotoError.self) {
            try LensProfileReference(calibAspect: 5, calibCrop: 1.6, key: "k", mountRelation: .native, name: "x", source: .lensfun, sourceVersion: "1")
        }
        #expect(reference.key == "Synthetic|17-40-like ptlens" && reference.source == .lensfun)
        // withoutProfile: back to Auto with no profile; the switch and the amounts are kept.
        let scaled = try golden("lensfun-ptlens-pa-auto").with(.distortion, 150)
        let removed = scaled.withoutProfile
        #expect(removed.profile == nil && removed.resolved == nil && removed.selection == .auto && removed.shot == .none)
        #expect(removed.enabled && removed.scales.distortion == 150)
    }

    @Test("Canonical order: lensProfile and lensManual before exposure; every with(…) keeps them; the values carrier holds them")
    func operations() throws {
        let head = try baseline.encoded()
        #expect(try baseline.with(lensProfile: .identity).with(lensManual: .identity).encoded() == head, "the baseline bytes are unchanged")
        let profile = try golden("lensfun-ptlens-pa-auto")
        let manual = LensManualValues.identity.with(.distortion, -20)
        let recipe = baseline.with(crop: CropValues.identity.rotated(clockwise: true)).with(perspective: PerspectiveValues.identity.with(.vertical, -24))
            .with(exposure: .clamping(hundredths: 37)).with(lensManual: manual).with(lensProfile: profile).upgradedToCurrentGraph()
        #expect(recipe.operationKinds == [.lensProfile, .lensManual, .exposure, .perspective, .crop])
        #expect(recipe.values.lensProfile == profile && recipe.values.lensManual == manual && recipe.values.lens == LensCorrectionValues(profile: profile, manual: manual))
        #expect(baseline.with(values: recipe.values).lensProfile == profile && baseline.with(values: recipe.values).lensManual == manual)
        #expect(recipe.with(crop: .identity).lensProfile == profile && recipe.with(exposure: .zero).lensManual == manual)
        #expect(recipe.with(perspective: .identity).lensProfile == profile && recipe.with(basicTone: .identity).lensManual == manual)
        #expect(recipe.pinning(providerID: "x", decoderVersion: "1").lensProfile == profile)
        #expect(GraphRegistry.isAvailable(.lensProfile) && GraphRegistry.isAvailable(.lensManual))
        #expect(GraphRegistry.entry(for: .lensProfile).slot == .lensVignette && GraphRegistry.entry(for: .lensManual).slot == .lensVignette)
        #expect(recipe.with(lensProfile: .identity).with(lensManual: .identity).operationKinds == [.exposure, .perspective, .crop])
    }

    // MARK: Patches

    @Test("edit.lens: one command kind, a develop edit; labels name the step")
    func kindsAndLabels() throws {
        #expect(EditCommandKind.lens == "edit.lens" && EditCommandKind.all.contains("edit.lens") && EditCommandKind.developEdits.contains("edit.lens"))
        #expect(EditCommandKind.all.isSuperset(of: ["develop.lensDefaults", "develop.lensUpdate"]))
        #expect(DevelopBatchKind.lensDefaults.rawValue == "develop.lensDefaults" && DevelopBatchKind.lensUpdate.rawValue == "develop.lensUpdate")
        #expect(DevelopBatchKind.lensDefaults.isStreamed && DevelopBatchKind.lensUpdate.isStreamed && !DevelopBatchKind.paste.isStreamed)
        #expect(DevelopBatchKind.lensDefaults.batchLabel(count: 3, allItems: false).hasPrefix("Apply Lens Defaults"))
        let assignment = try LensAssignment(profile: #require(try golden("rule-selection").profile), resolved: try golden("rule-selection").resolved,
                                            selection: try golden("rule-selection").selection, shot: try golden("rule-selection").shot)
        let cases: [(LensEdit, String)] = [
            (.setEnabled(true, source: nil), "Enable Profile Corrections"), (.setEnabled(false, source: nil), "Disable Profile Corrections"),
            (.setScale(.distortion, 120, source: nil), "Distortion Amount"), (.setScale(.tca, 0, source: nil), "Chromatic Aberration Amount"),
            (.setScale(.vignetting, 50, source: nil), "Vignetting Amount"), (.setManual(.distortion, 10, source: nil), "Manual Distortion"),
            (.setManual(.vignettingAmount, 10, source: nil), "Lens Vignetting Amount"),
            (.setManual(.vignettingMidpoint, 10, source: nil), "Lens Vignetting Midpoint"), (.removeProfile(source: nil), "Remove Lens Profile"),
            (.assign(assignment, .assign, source: nil), "Lens Profile"), (.assign(assignment, .aperture, source: nil), "Lens Aperture"),
            (.assign(assignment, .focal, source: nil), "Lens Focal Length"), (.assign(assignment, .update, source: nil), "Update Lens Correction"),
            (.assign(assignment, .defaults, source: nil), "Lens Defaults"), (.assign(assignment, .rule, source: nil), "Lens Rule"),
        ]
        for (edit, label) in cases {
            #expect(edit.label == label && EditPatch.lens(edit).historyLabel == label, "\(edit)")
            #expect(EditPatch.lens(edit).commandKind == EditCommandKind.lens, "\(edit)")
        }
    }

    @Test("Patches apply to the head: amounts and Manual controls clamp; an assignment keeps the amounts; enabling follows the step")
    func patches() throws {
        let profile = try golden("lensfun-ptlens-pa-auto")
        let head = baseline.with(lensProfile: profile.with(enabled: false)).with(lensManual: LensManualValues.identity.with(.distortion, 5))
            .upgradedToCurrentGraph()
        let scaled = EditPatch.lens(.setScale(.vignetting, 250, source: nil)).applied(to: head)
        #expect(scaled.lensProfile.scales == (try LensComponentScales(distortion: 100, tca: 100, vignetting: 200)) && scaled.lensManual == head.lensManual)
        #expect(scaled.lensProfile.profile == profile.profile && !scaled.lensProfile.enabled, "an amount keeps the assignment and the switch")
        let midpoint = EditPatch.lens(.setManual(.vignettingMidpoint, 150, source: nil)).applied(to: head)
        #expect(midpoint.lensManual == (try LensManualValues(distortion: 5, vignettingMidpoint: 100)) && midpoint.lensProfile == head.lensProfile)
        #expect(EditPatch.lens(.setEnabled(true, source: nil)).applied(to: head).lensProfile == profile)
        // An assignment: the amounts are kept; assign/defaults/rule (and B1-H's enable: a photo without a profile switched on with
        // its defaults) turn the corrections on, aperture/focal/update keep the switch.
        let rule = try golden("rule-selection")
        let assignment = LensAssignment(profile: try #require(rule.profile), resolved: rule.resolved, selection: rule.selection, shot: rule.shot)
        let amounts = EditPatch.lens(.setScale(.distortion, 150, source: nil)).applied(to: head)
        for step in LensAssignStep.allCases where step != .remove {
            let applied = EditPatch.lens(.assign(assignment, step, source: nil)).applied(to: amounts)
            #expect(applied.lensProfile.profile == rule.profile && applied.lensProfile.resolved == rule.resolved, "\(step)")
            #expect(applied.lensProfile.selection == rule.selection && applied.lensProfile.shot == rule.shot, "\(step)")
            #expect(applied.lensProfile.scales.distortion == 150, "\(step): the amounts are kept")
            #expect(applied.lensProfile.enabled == [.assign, .defaults, .rule, .enable].contains(step), "\(step)")
        }
        let removed = EditPatch.lens(.removeProfile(source: nil)).applied(to: amounts)
        #expect(removed.lensProfile.profile == nil && removed.lensProfile.selection == .auto && removed.lensProfile.scales.distortion == 150)
        #expect(removed.lensManual == head.lensManual)
        // Nothing else of the recipe changes.
        #expect(scaled.exposure == head.exposure && scaled.crop == head.crop && scaled.perspective == head.perspective && scaled.basicTone == head.basicTone)
    }

    @Test("With the source size and Constrain on, a geometry change refits the crop in the same revision; off (the default) or without a size it is kept")
    func cropRefit() throws {
        let constrained = baseline.with(crop: CropValues.identity.with(constrain: true)).upgradedToCurrentGraph()
        var refitted = 0
        for amount in [-100, 100] {
            let applied = EditPatch.lens(.setManual(.distortion, amount, source: Self.r7)).applied(to: constrained)
            let frame = CropFrame(applied.crop, sourceWidth: 6960, sourceHeight: 4640, perspective: applied.perspective, lens: applied.values.lens)
            #expect(frame.isValid(applied.crop.rect), "\(amount): the crop shows no fill under the lens map")
            #expect(applied.crop.constrain && applied.crop.dihedral == constrained.crop.dihedral && applied.crop.angleHundredths == 0)
            refitted += applied.crop.isFullFrame ? 0 : 1
        }
        #expect(refitted >= 1, "one direction of the manual distortion samples outside the frame and needs a refit")
        let free = baseline.upgradedToCurrentGraph()
        for amount in [-100, 100] {
            #expect(EditPatch.lens(.setManual(.distortion, amount, source: Self.r7)).applied(to: free).crop == free.crop, "Constrain off (ADR-067)")
            #expect(EditPatch.lens(.setManual(.distortion, amount, source: nil)).applied(to: constrained).crop == constrained.crop, "no size")
        }
        // A vignetting-only change never moves the crop.
        #expect(EditPatch.lens(.setManual(.vignettingAmount, 80, source: Self.r7)).applied(to: constrained).crop == constrained.crop)
    }

    @Test("Intent JSON of the lens patches: {\"lens\":{…}} (the verifier's V171 reads it)")
    func intentJSON() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func text(_ edit: LensEdit) throws -> String { String(decoding: try encoder.encode(EditPatch.lens(edit)), as: UTF8.self) }
        #expect(try text(.setScale(.distortion, 120, source: Self.r7))
            == #"{"lens":{"edit":"setScale","field":"distortion","source":{"h":4640,"w":6960},"value":120}}"#)
        #expect(try text(.setEnabled(true, source: nil)) == #"{"lens":{"edit":"setEnabled","on":true,"source":null}}"#)
        #expect(try text(.removeProfile(source: nil)) == #"{"lens":{"edit":"removeProfile","source":null}}"#)
        #expect(try text(.setManual(.vignettingMidpoint, 30, source: Self.r7))
            == #"{"lens":{"edit":"setManual","field":"vignettingMidpoint","source":{"h":4640,"w":6960},"value":30}}"#)
        // An assignment carries the profile, resolved terms, selection and shot exactly as the recipe stores them.
        let golden = try S17bLensGoldenRecipes.load().recipe("lcp-acm-manual-other-mount")
        let values = try #require(golden.lensProfile).values
        let assignment = LensAssignment(profile: try #require(values.profile), resolved: values.resolved, selection: values.selection, shot: values.shot)
        let assign = try text(.assign(assignment, .aperture, source: nil))
        #expect(assign.hasPrefix(#"{"lens":{"assignment":{"profile":"#) && assign.hasSuffix(#""edit":"assign","source":null,"step":"aperture"}}"#))
        let intent = try #require(try JSONSerialization.jsonObject(with: Data(assign.utf8)) as? [String: Any])
        let body = try #require((intent["lens"] as? [String: Any])?["assignment"] as? [String: Any])
        let operation = try #require(golden.profileOperation)
        let stored = try #require(try JSONSerialization.jsonObject(with: Data(operation.utf8)) as? [String: Any])
        let params = try #require(stored["params"] as? [String: Any])
        for key in ["profile", "resolved", "selection", "shot"] {
            #expect((body[key] as? NSDictionary)?.isEqual(params[key]) == true, "\(key)")
        }
    }

    @Test("Recovered-step label: one amount, one Manual control, the switch, an assignment, an aperture, a removal, several, and anything else")
    func recoveredLabels() throws {
        let profile = try golden("lensfun-ptlens-pa-auto")
        let base = baseline.with(lensProfile: profile).upgradedToCurrentGraph()
        func label(_ recipe: DevelopRecipe) -> String { LensEditLabels.gestureLabel(from: base, to: recipe) }
        #expect(label(base.with(lensProfile: profile.with(.tca, 50))) == "Chromatic Aberration Amount")
        #expect(label(base.with(lensManual: LensManualValues.identity.with(.distortion, 9))) == "Manual Distortion")
        #expect(label(base.with(lensProfile: profile.with(enabled: false))) == "Disable Profile Corrections")
        #expect(label(base.with(lensProfile: profile.withoutProfile)) == "Remove Lens Profile")
        #expect(label(base.with(lensProfile: try golden("rule-selection"))) == "Lens Profile")
        let aperture = LensAssignment(profile: try #require(profile.profile), resolved: profile.resolved, selection: profile.selection,
                                      shot: try LensShotParameters(focalMM: 40, focalSource: .exif, fNumber: 2.8, apertureSource: .manual))
        #expect(label(base.with(lensProfile: profile.with(aperture, enable: nil))) == "Lens Aperture")
        #expect(label(base.with(lensProfile: profile.with(.tca, 50).with(.vignetting, 10))) == "Lens Corrections")
        // Through HistoryLabels: a lens change with a crop refit is still the lens step; with an exposure change, "Edit".
        let refit = EditPatch.lens(.setManual(.distortion, -100, source: Self.r7)).applied(to: base.with(crop: CropValues.identity.with(constrain: true)))
        #expect(HistoryLabels.gestureLabel(from: base.with(crop: CropValues.identity.with(constrain: true)), to: refit) == "Manual Distortion")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(lensProfile: profile.with(.tca, 50)).with(exposure: .clamping(hundredths: 5)))
            == "Edit")
    }

    // MARK: Settings rows (S20a registry)

    @Test("Settings rows: Lens Corrections ▸ Lens Profile Corrections, Manual Distortion, Lens Vignetting; the registry claims both recipe properties")
    func settingsRows() throws {
        let registry = SettingsRegistry.current
        #expect(registry.defects.isEmpty, "\(registry.defects)")
        #expect(OperationSettings.lensProfile.items.map(\.id) == [.lensProfileCorrections])
        #expect(OperationSettings.lensManual.items.map(\.id) == [.lensManualDistortion, .lensVignetting])
        // S17c: "Chromatic Aberration" sits between the profile row and the Manual rows; S17d: "Defringe" follows it.
        // ADR-096: "Defringe" only when Defringe renders (inert until R1).
        #expect(registry.groups.first { $0.id == .lensCorrections }?.items.map(\.title)
            == ["Lens Profile Corrections", "Chromatic Aberration"] + (DefringeAvailability.isEnabled ? ["Defringe"] : []) + ["Manual Distortion", "Lens Vignetting"])
        let rows: [SettingsItemID] = [.lensProfileCorrections, .lensManualDistortion, .lensVignetting]
        #expect(rows.allSatisfy { $0.isValidToken })
        // Completeness for the two S17b properties: each is a stored property of a recipe and claimed by an entry.
        let properties = Set(Mirror(reflecting: baseline).children.compactMap(\.label))
        #expect(properties.isSuperset(of: ["lensProfile", "lensManual"]))
        #expect(registry.claimedRecipeProperties.isSuperset(of: ["lensProfile", "lensManual"]))
        #expect(OperationSettings.lensProfile.recipeProperties == ["lensProfile"] && OperationSettings.lensManual.recipeProperties == ["lensManual"])
        // A rendered (non-RAW) destination: the profile row does not apply; the Manual rows do.
        let item = try #require(registry.item(.lensProfileCorrections))
        #expect(item.applicability.reason(SettingsMergeContext(sourceKind: "cameraRaw", destinationKind: RecipeProviderConfig.renderedKind))
            == LensSettingsRows.rawOnlyReason)
        #expect(item.applicability.reason(SettingsMergeContext(sourceKind: "cameraRaw", destinationKind: "cameraRaw")) == nil)
        #expect(LensSettingsRows.rawOnlyReason == "lensProfileRawOnly")
        #expect(LensSettingsRows.assignmentToken(.identity) == "none")
        #expect(LensSettingsRows.assignmentToken(try golden("lensfun-ptlens-pa-auto")) == "auto|Synthetic|17-40-like ptlens|f/5.60")
    }

    @Test("Assignment row: an Auto source keeps each destination's own assignment; a Manual or rule source is copied and marked for re-resolution")
    func assignmentRule() throws {
        let item = try #require(SettingsRegistry.current.item(.lensProfileCorrections))
        let assign = try #require(item.fields.first { $0.path.paramKey == "profile" }?.assign(_:_:))
        let other = try AssetID(string: "11111111-2222-4333-8444-555555555555")
        let destination = DevelopRecipe(sourceAssetID: other, providerConfig: Self.pinned, exposure: .zero, graphVersion: 3,
                                        lensProfile: try golden("lensfun-poly3-linear-tca").with(enabled: false))
        let auto = baseline.with(lensProfile: try golden("lensfun-ptlens-pa-auto")).upgradedToCurrentGraph()
        let keptOwn = assign(auto, destination)
        #expect(keptOwn.lensProfile == destination.lensProfile, "each photo keeps its own exact match")
        #expect(!LensSettingsRows.needsResolution(source: auto, merged: keptOwn))
        for name in ["rule-selection", "lcp-acm-manual-other-mount"] {
            let source = baseline.with(lensProfile: try golden(name)).upgradedToCurrentGraph()
            let merged = assign(source, destination)
            #expect(merged.lensProfile.profile == source.lensProfile.profile && merged.lensProfile.selection == source.lensProfile.selection, "\(name)")
            #expect(merged.lensProfile.scales == destination.lensProfile.scales && merged.lensProfile.enabled == destination.lensProfile.enabled,
                    "\(name): the switch and amounts are other fields")
            #expect(LensSettingsRows.needsResolution(source: source, merged: merged), "\(name): the copied terms are another photo's")
            #expect(!LensSettingsRows.needsResolution(source: source, merged: assign(source, source)), "\(name): the same photo needs nothing")
        }
        // The other two fields of the row: the switch and the amounts are copied as values.
        let enable = try #require(item.fields.first { $0.path.paramKey == "enable" }?.assign(_:_:))
        let scales = try #require(item.fields.first { $0.path.paramKey == "scales" }?.assign(_:_:))
        let source = baseline.with(lensProfile: try golden("scales-edges")).upgradedToCurrentGraph()
        #expect(enable(source, destination).lensProfile.enabled && scales(source, destination).lensProfile.scales == source.lensProfile.scales)
        #expect(scales(source, destination).lensProfile.profile == destination.lensProfile.profile)
        // The Manual rows copy their own fields only.
        let manualSource = baseline.with(lensManual: try LensManualValues(distortion: 12, vignettingAmount: -30, vignettingMidpoint: 70))
        let distortion = try #require(SettingsRegistry.current.item(.lensManualDistortion)?.fields.first?.assign(_:_:))
        let vignetting = try #require(SettingsRegistry.current.item(.lensVignetting)?.fields.first?.assign(_:_:))
        #expect(distortion(manualSource, destination).lensManual == LensManualValues.identity.with(.distortion, 12))
        #expect(vignetting(manualSource, destination).lensManual == (try LensManualValues(vignettingAmount: -30, vignettingMidpoint: 70)))
    }

    // MARK: XMP (structural, unverified)

    @Test("Lightroom lens fields: Enable, Setup and the amounts map; names and digests are report only; export never names a profile")
    func xmpMapping() throws {
        #expect(LensXMPMapping.importLens(LightroomLensFields()) == nil)
        let imported = try #require(LensXMPMapping.importLens(LightroomLensFields(
            profileEnable: 1, profileSetup: "Custom", profileName: "Synthetic Lens Profile", profileDigest: "0123", distortionScale: 120,
            vignettingScale: 80.4, chromaticAberrationScale: 250, manualDistortion: -12, vignetteAmount: 30, vignetteMidpoint: 40, autoLateralCA: 1
        )))
        #expect(imported.enable == true && imported.selectionMode == .manual && imported.label == LensXMPMapping.unverifiedLabel)
        #expect(imported.distortionScale == 120 && imported.vignettingScale == 80 && imported.tcaScale == 200)
        #expect(imported.manual == (try LensManualValues(distortion: -12, vignettingAmount: 30, vignettingMidpoint: 40)))
        #expect(imported.lightroomProfileName == "Synthetic Lens Profile" && imported.notes.contains(LensXMPMapping.digestNote))
        #expect(imported.notes.contains { $0.contains("rounded") } && imported.notes.contains { $0.contains("clamped") })
        // S17c: Remove Chromatic Aberration maps to caAuto's switch (S17cAutoCAValuesTests covers it).
        #expect(imported.removeChromaticAberration == true && !imported.notes.contains { $0.contains("arrives with S17c") })
        let unknownSetup = try #require(LensXMPMapping.importLens(LightroomLensFields(profileSetup: "Mystery")))
        #expect(unknownSetup.selectionMode == .auto && unknownSetup.notes.contains { $0.contains("not known") })
        #expect(LensXMPMapping.importLens(LightroomLensFields(profileSetup: "LensDefaults"))?.selectionMode == .auto)
        let infinite = try #require(LensXMPMapping.importLens(LightroomLensFields(distortionScale: .infinity)))
        #expect(infinite.distortionScale == nil && infinite.notes.contains { $0.contains("finite") })
        // Applying keeps the photo's own assignment.
        let profile = try golden("lensfun-ptlens-pa-auto")
        let recipe = baseline.with(lensProfile: profile.with(enabled: false)).upgradedToCurrentGraph()
        let applied = LensXMPMapping.applied(imported, to: recipe)
        #expect(applied.lensProfile.enabled && applied.lensProfile.profile == profile.profile && applied.lensProfile.selection == profile.selection)
        #expect(applied.lensProfile.scales == (try LensComponentScales(distortion: 120, tca: 200, vignetting: 80)) && applied.lensManual == imported.manual)
        // Export: Enable, Setup, the amounts and the Manual tab; never a profile name, file name or digest.
        let exported = LensXMPMapping.exportFields(profile: applied.lensProfile, manual: applied.lensManual)
        #expect(exported.map(\.field) == ["LensProfileEnable", "LensProfileSetup", "LensProfileDistortionScale", "LensProfileVignettingScale",
                                          "LensProfileChromaticAberrationScale", "LensManualDistortionAmount", "VignetteAmount", "VignetteMidpoint"])
        #expect(exported.map(\.value) == ["1", "LensDefaults", "120", "80", "200", "-12", "30", "40"])
        let manual = LensXMPMapping.exportFields(profile: try golden("lcp-acm-manual-other-mount"), manual: .identity)
        #expect(manual[1].value == "Custom" && !manual.contains { $0.field.contains("Name") || $0.field.contains("Filename") || $0.field.contains("Digest") })
    }
}
