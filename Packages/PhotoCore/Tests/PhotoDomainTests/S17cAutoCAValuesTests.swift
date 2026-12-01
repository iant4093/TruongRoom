import Foundation
import PhotoDomain
import Testing

/// Tests/Fixtures/recipes/s17c-golden.json, written by make_recipe_fixtures.py with json.dumps.
struct S17cCAGoldenRecipes: Decodable {
    struct Resolved: Decodable, Hashable {
        let status: String
        let c1R: Double?
        let c3R: Double?
        let c1B: Double?
        let c3B: Double?
        let txR: Double?
        let tyR: Double?
        let txB: Double?
        let tyB: Double?
    }

    struct Params: Decodable, Hashable {
        let enabled: Bool
        let resolved: Resolved?
        /// ADR-131: the operation version (1 or 2).
        let version: Int
    }

    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let caAuto: Params
        let operation: String
        let kinds: [String]
        let pending: Bool
        let renders: Bool
    }

    let asset: String
    let statuses: [String]
    let storageBound: Double
    let translationStorageBound: Double
    let versions: [Int]
    let recipes: [Recipe]

    static func load() throws -> S17cCAGoldenRecipes {
        try JSONDecoder().decode(S17cCAGoldenRecipes.self, from: Data(contentsOf: S16GeometryFixtures.url("recipes/s17c-golden.json")))
    }
}

extension S17cCAGoldenRecipes.Params {
    /// The Domain values these params stand for (public initializers, which validate).
    var values: CAAutoValues {
        get throws {
            guard let resolved else { return CAAutoValues(enabled: enabled, version: version) }
            let status = try #require(CAAutoStatus(rawValue: resolved.status))
            return CAAutoValues(enabled: enabled, resolved: try CAAutoResolution(
                status: status, c1R: resolved.c1R ?? 0, c3R: resolved.c3R ?? 0, c1B: resolved.c1B ?? 0, c3B: resolved.c3B ?? 0,
                txR: resolved.txR ?? 0, tyR: resolved.tyR ?? 0, txB: resolved.txB ?? 0, tyB: resolved.tyB ?? 0, version: version
            ))
        }
    }
}

/// The independent oracle's fixture (Tests/IndependentVerifier/s17c_ca_oracle.py fixtures).
struct S17cOracleFixture: Decodable {
    struct ModelCase: Decodable {
        let width: Int
        let height: Int
        let c1R: Double
        let c3R: Double
        let c1B: Double
        let c3B: Double
        let green: [Double]
        let red: [Double]
        let blue: [Double]
    }

    struct Gate: Decodable {
        let c1: Double
        let c3: Double
        let maxErrorPx: Double
        let width: Int
        let height: Int
        let cornerShiftPx: Double
    }

    let model: [ModelCase]
    let gate: Gate

    static func load() throws -> S17cOracleFixture {
        try JSONDecoder().decode(S17cOracleFixture.self, from: Data(contentsOf: S16GeometryFixtures.url("s17c/ca-oracle.json")))
    }
}

/// S17c domain: OP-CA-AUTO-1 `caAuto` v1 — values and validation, the encoder against the
/// independent goldens, the one-lateral-CA-source rule (never a double correction), the channel map
/// against the independent oracle, the Remove Chromatic Aberration patch and labels, the estimate
/// stored at the next commit, the Copy/Sync row, the Lightroom mapping (`crs:AutoLateralCA`) and the
/// panel's CA row.
@Suite("S17c domain: caAuto values, encoder goldens, one CA source, channel map, settings row, XMP")
struct S17cAutoCAValuesTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    static let pinned = RecipeProviderConfig.pinned(providerID: "apple.cirawfilter", decoderVersion: "9")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }

    static func estimate(_ c1R: Double = 0.00031, _ c3R: Double = 0.00019, _ c1B: Double = -0.00029, _ c3B: Double = -0.00021) throws -> CAAutoResolution {
        try CAAutoResolution(status: .estimated, c1R: c1R, c3R: c3R, c1B: c1B, c3B: c3B)
    }

    /// A lens profile whose resolution has a linear TCA (renders it while enabled, amount 100).
    static func profileWithTCA(enabled: Bool = true) throws -> LensProfileValues {
        let reference = try LensProfileReference(calibAspect: 1.5, calibCrop: 1.6, key: "Synthetic|Synthetic 50mm", mountRelation: .native,
                                                 name: "Synthetic 50mm", source: .lensfun, sourceVersion: String(repeating: "0", count: 40))
        let resolution = try LensProfileResolution(distortion: .poly3(k1: -0.01), tca: .linear(red: 1.0003, blue: 0.9998), vignetting: nil,
                                                   flags: [], imageCrop: 1.613, orientation: .up, realFocal: 50)
        return try LensProfileValues(enabled: enabled, profile: reference, resolved: resolution)
    }

    // MARK: Values and encoding

    @Test("The app's encoder reproduces every S17c golden byte for byte; pending, render and recipe identity follow the rule")
    func goldenBytes() throws {
        let file = try S17cCAGoldenRecipes.load()
        #expect(file.asset == asset.description && file.recipes.count >= 16)
        #expect(file.statuses == CAAutoStatus.allCases.map(\.rawValue), "the generator's status list is the Domain's")
        #expect(file.storageBound == CAAutoResolution.storageBound && file.translationStorageBound == CAAutoResolution.translationStorageBound)
        #expect(Set(file.versions) == CAAutoValues.renderableVersions)
        for fixture in file.recipes {
            let caAuto = try fixture.caAuto.values
            var recipe = DevelopRecipe(sourceAssetID: asset, providerConfig: Self.pinned, exposure: .zero, graphVersion: 3, caAuto: caAuto)
            if fixture.kinds.contains("lensProfile") {
                let lens = try S17bLensGoldenRecipes.load().recipe("lensfun-ptlens-pa-auto")
                recipe = recipe.with(lensProfile: try #require(lens.lensProfile).values)
                    .with(lensManual: try LensManualValues(distortion: -20, vignettingAmount: 15, vignettingMidpoint: 50))
                    .with(exposure: try ExposureValue(hundredths: 37))
                    // The goldens record perspective version 1 (before ADR-099.2a); a recorded version 1 encodes as itself.
                    .with(perspective: try PerspectiveValues(vertical: -24, version: 1))
                    .with(crop: try S17bLensGoldenRecipes.everythingCrop)
            }
            let text = String(decoding: try recipe.encoded(), as: UTF8.self)
            #expect(text == fixture.bytes, "\(fixture.name)")
            #expect(text.contains(fixture.operation), "\(fixture.name): the caAuto element")
            #expect(recipe.operationKinds.map(\.rawValue) == fixture.kinds, "\(fixture.name)")
            #expect(recipe.disallowedOperationKinds.isEmpty, "\(fixture.name): caAuto is available in this build")
            #expect(caAuto.needsEstimate == fixture.pending && caAuto.rendersCorrection == fixture.renders, "\(fixture.name)")
            #expect(!caAuto.isRecipeIdentity, "\(fixture.name)")
            #expect(recipe.values.caAuto == caAuto && recipe.values.lens.caAuto == caAuto, "\(fixture.name)")
            #expect(caAuto.version == fixture.caAuto.version && caAuto.needsProcessUpdate == (fixture.caAuto.version == 1), "\(fixture.name)")
        }
        // Off with nothing stored is no operation.
        #expect(CAAutoValues.identity.isRecipeIdentity && CAAutoValues.identity.isRenderIdentity)
        let off = baseline.with(caAuto: CAAutoValues(enabled: false)).upgradedToCurrentGraph()
        #expect(!String(decoding: try off.encoded(), as: UTF8.self).contains("caAuto"))
        #expect(GraphRegistry.entry(for: .caAuto).isAvailable && GraphRegistry.entry(for: .caAuto).owner == "S17c")
    }

    @Test("Validation: coefficients finite within the storage bound; only an estimated result carries numbers")
    func validation() throws {
        #expect(throws: PhotoError.self) { try CAAutoResolution(status: .estimated, c1R: .nan) }
        #expect(throws: PhotoError.self) { try CAAutoResolution(status: .estimated, c3B: .infinity) }
        #expect(throws: PhotoError.self) { try CAAutoResolution(status: .estimated, c1R: 0.0101) }
        #expect(throws: PhotoError.self) { try CAAutoResolution(status: .skippedLowEdges, c1R: 0.0001) }
        let bound = try CAAutoResolution(status: .estimated, c1R: 0.01, c3R: -0.01)
        #expect(bound.rendersCorrection)
        let zero = try CAAutoResolution(status: .estimated)
        #expect(!zero.rendersCorrection, "an estimate with nothing to remove renders nothing")
        #expect(CAAutoResolution.notApplied(.rejectedBounds).status == .rejectedBounds)
        #expect(CAAutoResolution.notApplied(.estimated).status == .skippedLowEdges, "notApplied never claims an estimate")
        #expect(AutoCABounds.coefficient < CAAutoResolution.storageBound, "a retuned acceptance bound never makes a stored recipe unreadable")
        // Pending → filled by the renderer's estimate; a stored estimate always wins; off stays off.
        let estimate = try Self.estimate()
        #expect(CAAutoValues.defaultForNewPhotos.needsEstimate && !CAAutoValues.defaultForNewPhotos.rendersCorrection)
        #expect(CAAutoValues.defaultForNewPhotos.filling(estimate) == CAAutoValues(enabled: true, resolved: estimate))
        let stored = CAAutoValues(enabled: true, resolved: zero)
        #expect(stored.filling(estimate) == stored)
        #expect(CAAutoValues(enabled: false).filling(estimate) == CAAutoValues(enabled: false))
        #expect(stored.with(enabled: false).resolved == zero, "switching off keeps the photo's estimate")
    }

    // MARK: ADR-131: version 2 and process versions

    @Test("v2 values: translations validated, rendered and encoded; a v1 result has none; versions never cross")
    func versionTwoValues() throws {
        #expect(CAAutoValues.algorithmVersion == 2 && CAAutoValues.legacyVersion == 1 && CAAutoValues.renderableVersions == [1, 2])
        let v2 = try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019, txR: 0.06, tyR: -0.04, txB: -0.58, tyB: -0.33)
        #expect(v2.version == 2 && v2.rendersCorrection && v2.hasTranslation)
        // A translation alone renders (decentred CA with no radial term).
        #expect(try CAAutoResolution(status: .estimated, txB: 0.4).rendersCorrection)
        #expect(throws: PhotoError.self) { try CAAutoResolution(status: .estimated, txR: .nan) }
        #expect(throws: PhotoError.self) { try CAAutoResolution(status: .estimated, tyB: 4.0001) }
        #expect(throws: PhotoError.self) { try CAAutoResolution(status: .estimated, txR: 0.1, version: 1) }
        #expect(throws: PhotoError.self) { try CAAutoResolution(status: .skippedLowEdges, txR: 0.1) }
        #expect(throws: PhotoError.self) { try CAAutoResolution(status: .estimated, version: 3) }
        #expect(try CAAutoResolution(status: .estimated, txR: 4, tyB: -4).hasTranslation, "the storage bound itself is valid")
        #expect(AutoCABounds.translation < CAAutoResolution.translationStorageBound)
        // Encoding: v2 estimates always write the four translations; v1 and non-estimates never do.
        func element(_ values: CAAutoValues) throws -> String {
            String(decoding: try JSONEncoder.s17cSorted.encode(CAAutoOperationElement(values)), as: UTF8.self)
        }
        #expect(try element(CAAutoValues(enabled: true, resolved: v2)) == #"{"id":"caAuto","params":{"enabled":true,"resolved":{"c1B":0,"c1R":0.00031,"c3B":0,"c3R":0.00019,"status":"estimated","txB":-0.58,"txR":0.06,"tyB":-0.33,"tyR":-0.04}},"version":2}"#)
        let v1 = try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019, version: 1)
        #expect(try element(CAAutoValues(enabled: true, resolved: v1)) == #"{"id":"caAuto","params":{"enabled":true,"resolved":{"c1B":0,"c1R":0.00031,"c3B":0,"c3R":0.00019,"status":"estimated"}},"version":1}"#)
        #expect(try element(CAAutoValues(enabled: true, version: 1)) == #"{"id":"caAuto","params":{"enabled":true,"resolved":null},"version":1}"#)
        #expect(try element(.defaultForNewPhotos) == #"{"id":"caAuto","params":{"enabled":true,"resolved":null},"version":2}"#)
        #expect(try element(CAAutoValues(enabled: true, resolved: .notApplied(.skippedLowEdges))) == #"{"id":"caAuto","params":{"enabled":true,"resolved":{"status":"skipped:lowEdges"}},"version":2}"#)
        // Versions never cross: a pending v1 operation takes only a v1 estimate, a v2 one only a v2 estimate.
        let pendingV1 = CAAutoValues(enabled: true, version: 1)
        #expect(pendingV1.version == 1 && pendingV1.needsEstimate)
        #expect(pendingV1.filling(v2) == pendingV1 && pendingV1.filling(v1) == CAAutoValues(enabled: true, resolved: v1))
        #expect(CAAutoValues.defaultForNewPhotos.filling(v1) == .defaultForNewPhotos)
        #expect(CAAutoValues.defaultForNewPhotos.filling(v2).resolved == v2)
        // The Remove CA patch never stores an estimate of the other version.
        let start = baseline.upgradedToCurrentGraph().with(caAuto: CAAutoValues(enabled: false, version: 1))
        #expect(EditPatch.lens(.setCAAuto(true, estimate: v1)).applied(to: start).caAuto == CAAutoValues(enabled: true, resolved: nil),
                "off with nothing stored is no operation; switching on creates a v2 operation, which a v1 estimate never fills")
        let pendingRecipe = baseline.upgradedToCurrentGraph().with(caAuto: pendingV1)
        #expect(EditPatch.lens(.setCAAuto(true, estimate: v2)).applied(to: pendingRecipe).caAuto == pendingV1)
        #expect(EditPatch.lens(.setCAAuto(true, estimate: v1)).applied(to: pendingRecipe).caAuto.resolved == v1)
        // Off with nothing stored is the identity whatever version was recorded; switching keeps a stored version.
        #expect(pendingV1.with(enabled: false) == .identity && CAAutoValues(enabled: false, version: 1) == .identity)
        #expect(CAAutoValues(enabled: false, resolved: v1).with(enabled: true).version == 1)
        // The channel map adds the translation after the radial term (source px, y down).
        let model = AutoLateralCAModel(v2, sourceWidth: 6960, sourceHeight: 4640)
        let centre = model.channelPoints(green: GeometryPoint(x: 3480, y: 2320))
        #expect(abs(centre.red.x - 3480.06) < 1e-9 && abs(centre.red.y - 2319.96) < 1e-9 && abs(centre.blue.x - 3479.42) < 1e-9
            && abs(centre.blue.y - 2319.67) < 1e-9, "at M only the translation moves a channel")
        let corner = GeometryPoint(x: 6500.5, y: 4300.5)
        let radialOnly = AutoLateralCAModel(try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019), sourceWidth: 6960, sourceHeight: 4640)
        let a = model.channelPoints(green: corner).red, b = radialOnly.channelPoints(green: corner).red
        #expect(abs(a.x - b.x - 0.06) < 1e-9 && abs(a.y - b.y + 0.04) < 1e-9)
    }

    @Test("ADR-100.1: a v1 caAuto is kept until Update to Current Process, which re-estimates it with v2")
    func processUpdate() throws {
        let v1 = try CAAutoResolution(status: .estimated, c1R: 0.00031, c3R: 0.00019, version: 1)
        let pinned = baseline.upgradedToCurrentGraph()
        for (values, expected) in [
            (CAAutoValues(enabled: true, version: 1), CAAutoValues.defaultForNewPhotos),
            (CAAutoValues(enabled: true, resolved: v1), CAAutoValues.defaultForNewPhotos),
            (CAAutoValues(enabled: true, resolved: .notApplied(.skippedLowEdges, version: 1)), CAAutoValues.defaultForNewPhotos),
            (CAAutoValues(enabled: false, resolved: v1), CAAutoValues.identity),
        ] {
            let recipe = pinned.with(caAuto: values)
            #expect(values.needsProcessUpdate && CurrentProcess.pendingSteps(recipe).contains(.caAutoVersion), "\(values)")
            #expect(!ProcessUpdateStep.caAutoVersion.needsSourceFacts)
            // The baseline also needs ADR-101's step, which reads the original's facts.
            let facts = ProcessUpdateInputs(embeddedLens: EmbeddedLensPolicy.Input(make: "SONY", model: "ILCE-6000",
                                                                                 facts: EmbeddedLensFacts(format: .tiff)))
            guard case .updated(let updated) = CurrentProcess.update(recipe, inputs: facts) else {
                Issue.record("not updated: \(values)"); continue
            }
            #expect(updated.caAuto == expected && updated.caAuto.version == 2, "\(values)")
            #expect(!CurrentProcess.pendingSteps(updated).contains(.caAutoVersion))
        }
        // Current-version operations (and no operation) need nothing.
        for values in [CAAutoValues.identity, .defaultForNewPhotos, CAAutoValues(enabled: true, resolved: try Self.estimate())] {
            #expect(!values.needsProcessUpdate && values.atCurrentProcess == values)
            #expect(!CurrentProcess.pendingSteps(pinned.with(caAuto: values)).contains(.caAutoVersion))
        }
    }

    // MARK: One lateral-CA source (never a double correction)

    @Test("Exactly one lateral-CA source: the estimate when Remove CA is on, the profile's TCA only when it is off; never both")
    func oneSource() throws {
        let profile = try Self.profileWithTCA()
        let estimate = try Self.estimate()
        let auto = CAAutoValues(enabled: true, resolved: estimate)
        // Remove CA on with an estimate: the estimate; the profile's (unqualified) TCA is not used.
        #expect(LateralCASource.resolve(profile: profile, caAuto: auto) == .auto(estimate))
        // Pending, skipped or rejected: nothing removes CA (the panel says why), the profile's TCA still not used.
        for value in [CAAutoValues.defaultForNewPhotos, CAAutoValues(enabled: true, resolved: .notApplied(.skippedLowEdges)),
                      CAAutoValues(enabled: true, resolved: .notApplied(.rejectedResidual))] {
            #expect(LateralCASource.resolve(profile: profile, caAuto: value) == LateralCASource.none, "\(value)")
        }
        // Off: the profile's TCA (profile corrections on, amount > 0).
        #expect(LateralCASource.resolve(profile: profile, caAuto: .identity) == .profile)
        #expect(LateralCASource.resolve(profile: profile, caAuto: auto.with(enabled: false)) == .profile)
        #expect(LateralCASource.resolve(profile: try Self.profileWithTCA(enabled: false), caAuto: .identity) == LateralCASource.none)
        // A qualified profile TCA would come first (none is qualified in this build: ADR-054 item 5).
        #expect(LateralCASource.resolve(profile: profile, caAuto: auto, profileTCAQualified: true) == .profile)

        // The optical map holds exactly one: red/blue polynomials XOR the auto model.
        for (values, expectAuto, expectProfile) in [
            (LensCorrectionValues(profile: profile, caAuto: auto), true, false),
            (LensCorrectionValues(profile: profile, caAuto: .identity), false, true),
            (LensCorrectionValues(profile: profile, caAuto: .defaultForNewPhotos), false, false),
            (LensCorrectionValues(caAuto: auto), true, false),
        ] {
            let map = LensOpticalMap(values, sourceWidth: 6960, sourceHeight: 4640)
            #expect((map.autoCA != nil) == expectAuto && (map.red != nil) == expectProfile && !(map.autoCA != nil && map.red != nil))
            #expect(map.splitsChannels == (expectAuto || expectProfile))
        }
        // The auto map is applied once, to the distorted green position: the composed red position
        // equals the model evaluated at x_G (no second scale from the profile).
        let both = LensOpticalMap(LensCorrectionValues(profile: profile, caAuto: auto), sourceWidth: 6960, sourceHeight: 4640)
        let green = both.distorted(GeometryPoint(x: 6000.5, y: 4100.5))
        let model = AutoLateralCAModel(estimate, sourceWidth: 6960, sourceHeight: 4640)
        #expect(both.channelPoints(green: green).red == model.channelPoints(green: green).red)
        // Geometry identity: a pending or skipped caAuto alone needs no geometry node.
        #expect(LensCorrectionValues(caAuto: .defaultForNewPhotos).isGeometryIdentity)
        #expect(!LensCorrectionValues(caAuto: auto).isGeometryIdentity && LensCorrectionValues(caAuto: auto).isVignettingIdentity)
        #expect(LensCorrectionValues(caAuto: CAAutoValues(enabled: true, resolved: try CAAutoResolution(status: .estimated))).isGeometryIdentity)
    }

    @Test("The channel map equals the independent oracle's (s17c_ca_oracle.py) within 1e-9 px; the centre never moves")
    func channelMapOracle() throws {
        let fixture = try S17cOracleFixture.load()
        #expect(fixture.model.count >= 100)
        var worst = 0.0
        for item in fixture.model {
            let resolution = try CAAutoResolution(status: .estimated, c1R: item.c1R, c3R: item.c3R, c1B: item.c1B, c3B: item.c3B)
            let model = AutoLateralCAModel(resolution, sourceWidth: item.width, sourceHeight: item.height)
            let points = model.channelPoints(green: GeometryPoint(x: item.green[0], y: item.green[1]))
            worst = max(worst, abs(points.red.x - item.red[0]), abs(points.red.y - item.red[1]), abs(points.blue.x - item.blue[0]),
                        abs(points.blue.y - item.blue[1]))
        }
        #expect(worst <= 1e-9, "worst \(worst) px")
        // CA-3: no hue shift at the centre: the centre maps to itself for any estimate.
        let model = AutoLateralCAModel(try Self.estimate(0.002, 0.002, -0.002, -0.002), sourceWidth: 6960, sourceHeight: 4640)
        let centre = GeometryPoint(x: 3480, y: 2320)
        let mapped = model.channelPoints(green: centre)
        #expect(mapped.red == centre && mapped.blue == centre)
        // The gate's corner shift (2.09 px) as the oracle computes it.
        let gate = try CAAutoResolution(status: .estimated, c1R: fixture.gate.c1, c3R: fixture.gate.c3)
        let half = (6960.0 * 6960 + 4640 * 4640).squareRoot() / 2
        #expect(abs(gate.radialShift(red: true, rho: 1, halfDiagonal: half) - fixture.gate.cornerShiftPx) < 1e-9)
    }

    // MARK: The Remove Chromatic Aberration patch

    @Test("Remove Chromatic Aberration: one edit.lens step, the estimate stored with it when known, never a crop refit")
    func patch() throws {
        let estimate = try Self.estimate()
        let start = baseline.upgradedToCurrentGraph()
        let on = EditPatch.lens(.setCAAuto(true, estimate: nil))
        #expect(on.historyLabel == "Remove Chromatic Aberration" && on.commandKind == EditCommandKind.lens)
        #expect(on.applied(to: start).caAuto == .defaultForNewPhotos)
        let withEstimate = EditPatch.lens(.setCAAuto(true, estimate: estimate)).applied(to: start)
        #expect(withEstimate.caAuto == CAAutoValues(enabled: true, resolved: estimate))
        let off = EditPatch.lens(.setCAAuto(false, estimate: nil)).applied(to: withEstimate)
        #expect(off.caAuto == CAAutoValues(enabled: false, resolved: estimate), "off keeps the estimate")
        // A stored estimate is never replaced by the patch's.
        let other = try Self.estimate(0.0001, 0, 0, 0)
        #expect(EditPatch.lens(.setCAAuto(true, estimate: other)).applied(to: off).caAuto.resolved == estimate)
        // The crop is never refitted (lateral CA moves red and blue only; coverage follows green).
        let cropped = start.with(crop: try CropValues(left: 0, top: 0, right: 1_000_000, bottom: 1_000_000, aspect: .free, constrain: true))
        #expect(EditPatch.lens(.setCAAuto(true, estimate: estimate)).applied(to: cropped).crop == cropped.crop)
        // Intent JSON.
        let json = String(decoding: try JSONEncoder.s17cSorted.encode(EditPatch.lens(.setCAAuto(true, estimate: nil))), as: UTF8.self)
        #expect(json == #"{"lens":{"edit":"setCAAuto","estimate":null,"on":true}}"#, "\(json)")
        // Recovered-step labels name the switch; an estimate stored by a commit is not a gesture.
        #expect(HistoryLabels.gestureLabel(from: start, to: on.applied(to: start)) == "Remove Chromatic Aberration")
        let pending = start.with(caAuto: .defaultForNewPhotos)
        let exposed = pending.with(exposure: try ExposureValue(hundredths: 50)).with(caAuto: pending.caAuto.filling(estimate))
        #expect(HistoryLabels.gestureLabel(from: pending, to: exposed) == "Exposure", "the stored estimate does not turn Exposure into Edit")
        // Apply Lens Defaults (one photo) also turns Remove CA on for a photo with no choice yet.
        let assignment = LensAssignment(profile: try #require(Self.profileWithTCA().profile), resolved: try Self.profileWithTCA().resolved,
                                        selection: .auto, shot: .none)
        #expect(EditPatch.lens(.assign(assignment, .defaults, source: nil)).applied(to: start).caAuto == .defaultForNewPhotos)
        #expect(EditPatch.lens(.assign(assignment, .defaults, source: nil)).applied(to: off).caAuto == off.caAuto, "a photo's own choice is kept")
        #expect(EditPatch.lens(.assign(assignment, .assign, source: nil)).applied(to: start).caAuto == .identity)
    }

    // MARK: Copy / Paste / Sync

    @Test("The Chromatic Aberration row copies the switch only; a destination keeps its own estimate; Lightroom's row order")
    func settingsRow() throws {
        let registry = SettingsRegistry.current
        #expect(registry.defects.isEmpty, "\(registry.defects)")
        let lens = registry.groups.first { $0.id == .lensCorrections }?.items.map(\.id) ?? []
        // S17d: Defringe has its own row directly after Chromatic Aberration (ADR-096: only when Defringe renders).
        let expected: [SettingsItemID] = [.lensProfileCorrections, .lensChromaticAberration] + (DefringeAvailability.isEnabled ? [.lensDefringe] : []) + [.lensManualDistortion, .lensVignetting]
        #expect(lens == expected)
        #expect(registry.item(.lensChromaticAberration)?.title == "Chromatic Aberration")
        #expect(registry.item(.lensChromaticAberration)?.fields.map(\.path.description) == ["caAuto.enabled"])
        #expect(registry.claimedRecipeProperties.contains("caAuto"))
        let estimate = try Self.estimate()
        let other = try AssetID(string: "1e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
        let source = baseline.with(caAuto: CAAutoValues(enabled: true, resolved: estimate)).upgradedToCurrentGraph()
        let destination = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: other), exposure: .zero).upgradedToCurrentGraph()
        let field = try #require(registry.item(.lensChromaticAberration)?.fields.first)
        let merged = field.assign(source, destination)
        #expect(merged.caAuto == .defaultForNewPhotos, "the switch is copied; the source's coefficients never are")
        let destinationEstimate = try Self.estimate(-0.0001, 0, 0.0001, 0)
        let own = destination.with(caAuto: CAAutoValues(enabled: false, resolved: destinationEstimate))
        #expect(field.assign(source, own).caAuto == CAAutoValues(enabled: true, resolved: destinationEstimate))
        #expect(field.read(source) == .integer(1) && field.read(destination) == .integer(0))
    }

    // MARK: Lightroom XMP and presets (structural, unverified)

    @Test("crs:AutoLateralCA ↔ Remove Chromatic Aberration: import, apply (switch only), export, preset delta")
    func lightroomMapping() throws {
        let on = try #require(LensXMPMapping.importLens(LightroomLensFields(autoLateralCA: 1)))
        #expect(on.removeChromaticAberration == true)
        #expect(LensXMPMapping.importLens(LightroomLensFields(autoLateralCA: 0))?.removeChromaticAberration == false)
        let odd = try #require(LensXMPMapping.importLens(LightroomLensFields(autoLateralCA: 2)))
        #expect(odd.removeChromaticAberration == nil && odd.notes.contains { $0.contains("not 0 or 1") })
        let estimate = try Self.estimate()
        let recipe = baseline.with(caAuto: CAAutoValues(enabled: false, resolved: estimate)).upgradedToCurrentGraph()
        #expect(LensXMPMapping.applied(on, to: recipe).caAuto == CAAutoValues(enabled: true, resolved: estimate))
        let exported = LensXMPMapping.exportFields(profile: .identity, manual: .identity, caAuto: CAAutoValues(enabled: true))
        #expect(exported.last?.field == "AutoLateralCA" && exported.last?.value == "1")
        #expect(!LensXMPMapping.exportFields(profile: .identity, manual: .identity).contains { $0.field == "AutoLateralCA" })
        // Preset delta: the switch only (batch B1-H: a field of the preset table, INT-3's pattern).
        let delta = PresetRecipeDelta(settings: [PresetFieldTable.caAutoEnabledPath: .integer(1)])
        #expect(!delta.isEmpty && delta.isValid && delta.applied(to: recipe).caAuto == CAAutoValues(enabled: true, resolved: estimate))
        let merged = PresetRecipeDelta.merged([PresetRecipeDelta(settings: [PresetFieldTable.lensEnablePath: .integer(1)]), delta])
        #expect(merged.settings[PresetFieldTable.caAutoEnabledPath] == .integer(1) && merged.settings[PresetFieldTable.lensEnablePath] == .integer(1))
        #expect(merged.operations == [CAAutoValues.operationID, LensProfileValues.operationID])
        // ADR-131: new caAuto operations are version 2 (a preset's switch creates a v2 operation; v1 recipes still render).
        #expect(DevelopCapabilitySet.current.renders(CAAutoValues.operationID, version: 2))
    }

    // MARK: The panel's CA row

    @Test("The CA row: off keeps the profile's status; on reports estimating, applied (estimated, unqualified), skipped or rejected")
    func statusOverlay() throws {
        let shot = LensShotIdentity(cameraMake: "Canon", cameraModel: "Canon EOS R7", lensModel: "12mm F1.4 DC | Contemporary 025", focalLength: 12,
                                    fNumber: 1.4, imageWidth: 6960, imageHeight: 4640)
        func report(_ ca: LensComponentState, available: Bool = false) -> LensCorrectionReport {
            LensCorrectionReport(
                shot: shot, database: .loading, cameraMount: nil, cameraCrop: nil, outcome: .noEntry,
                components: [
                    LensComponentStatus(component: .distortion, state: .notApplied(.noProfile), profileAvailable: false, labels: []),
                    LensComponentStatus(component: .vignetting, state: .notApplied(.noProfile), profileAvailable: false, labels: []),
                    LensComponentStatus(component: .chromaticAberration, state: ca, profileAvailable: available, labels: []),
                ],
                resolved: nil, hasQualificationEvidence: false
            )
        }
        let base = report(.notApplied(.noProfile))
        #expect(AutoCAStatusOverlay.apply(to: base, caAuto: .identity, runtimeEstimate: nil) == base)
        let estimating = AutoCAStatusOverlay.apply(to: base, caAuto: .defaultForNewPhotos, runtimeEstimate: nil)
        #expect(estimating.status(.chromaticAberration)?.state == .notApplied(.autoCAEstimating))
        let estimate = try Self.estimate()
        let applied = AutoCAStatusOverlay.apply(to: base, caAuto: .defaultForNewPhotos, runtimeEstimate: estimate)
        #expect(applied.status(.chromaticAberration)?.state == .appliedByTruongRoom)
        #expect(applied.status(.chromaticAberration)?.labels == [.estimated, .unqualified])
        #expect(applied.status(.distortion) == base.status(.distortion), "only the CA row changes")
        let skipped = AutoCAStatusOverlay.apply(to: base, caAuto: CAAutoValues(enabled: true, resolved: .notApplied(.skippedLowEdges)), runtimeEstimate: nil)
        #expect(skipped.status(.chromaticAberration)?.state == .notApplied(.autoCASkipped))
        let rejected = AutoCAStatusOverlay.apply(to: base, caAuto: CAAutoValues(enabled: true, resolved: .notApplied(.rejectedBounds)), runtimeEstimate: nil)
        #expect(rejected.status(.chromaticAberration)?.state == .notApplied(.autoCARejected))
        // A decoder-corrected or rendered file still gets auto CA (C17-3: it measures the residual).
        let decoder = AutoCAStatusOverlay.apply(to: report(.appliedByDecoder), caAuto: .defaultForNewPhotos, runtimeEstimate: estimate)
        #expect(decoder.status(.chromaticAberration)?.state == .appliedByTruongRoom)
        // Not rendered at all, or not inspected yet: the gate's state stays.
        let offline = report(.notApplied(.sourceNotRendered))
        #expect(AutoCAStatusOverlay.apply(to: offline, caAuto: .defaultForNewPhotos, runtimeEstimate: estimate) == offline)
        // The profile has CA data: still marked available (the panel says "profile CA available, not used").
        let profileCA = AutoCAStatusOverlay.apply(to: report(.appliedByTruongRoom, available: true), caAuto: .defaultForNewPhotos, runtimeEstimate: estimate)
        #expect(profileCA.status(.chromaticAberration)?.profileAvailable == true)
        #expect(AutoCARowState.of(.defaultForNewPhotos, runtimeEstimate: nil).token == "estimating")
        #expect(AutoCARowState.of(.identity, runtimeEstimate: estimate).token == "off")
        #expect(AutoCARowState.of(.defaultForNewPhotos, runtimeEstimate: estimate).token == "estimated")
    }
}

extension JSONEncoder {
    /// Sorted keys, like the app's intent encoder.
    static var s17cSorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
