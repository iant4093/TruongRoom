import Foundation
@_spi(Testing) import PhotoDomain
import Testing

/// ADR-140 packet P1 (A-U3, domain half): `postCropVignette` and `toneCurve` carry a recorded version; edits keep it, only
/// the edit that creates the operation records ``VignetteValues/algorithmVersion``; Update to Current Process gains one
/// step per operation and keeps every value; with ``ToneProcessV3`` off (the shipped state) nothing changes. The
/// switched-on paths run inside `ToneProcessV3.$testOverride.withValue(true)`, which is task-local.
@Suite("ADR-140 versions: vignette and tone curve, edits, Update to Current Process, the switch")
struct ADR140VersionTests {
    let asset = try! AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")

    /// A graph-3 recipe at the current embedded-lens policy, so only ADR-140's steps can be pending.
    var base: DevelopRecipe {
        let lens = BuiltInLensCorrection(enabled: false, policy: EmbeddedLensPolicy.currentVersion, rule: "notCovered")
        return DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(for: .raw, builtInLensCorrection: lens)),
                             exposure: .zero).upgradedToCurrentGraph()
    }

    static let user = (amount: -9, midpoint: 42, feather: 70)
    static let master = [CurveKnot(x: 0, y: 20), CurveKnot(x: 64, y: 70), CurveKnot(x: 192, y: 200), CurveKnot(x: 255, y: 250)]

    @Test("Shipped state (packet P5): the switch is on, both operations record version 2, the process token names them")
    func shippedOn() throws {
        #expect(ToneProcessV3.shipped == true && ToneProcessV3.isEnabled == true)
        #expect(VignetteValues.algorithmVersion == 2 && VignetteValues.renderableVersions == [1, 2] && ToneCurveValues.algorithmVersion == 2)
        #expect(DevelopCapabilitySet.renderedVersions["postCropVignette"] == 2 && DevelopCapabilitySet.renderedVersions["toneCurve"] == 2)
        // ADR-144: ProcessBump2 appends /presence2/basicTone2 after ADR-140's two steps.
        #expect(CurrentProcess.identifier.contains("/caAuto\(CAAutoValues.algorithmVersion)/vignette2/toneCurve2"))
        let recipe = base.with(postCropVignette: VignetteValues.identity.with(.amount, -9)).with(toneCurve: ToneCurveValues.identity.with(.master, knots: Self.master))
        #expect(recipe.postCropVignette.version == 2 && recipe.toneCurve.version == 2 && CurrentProcess.pendingSteps(recipe).isEmpty)
    }

    @Test("Switch off (the reversal state, ADR-140 item 9): both operations at version 1, version 2 not renderable, the token without them")
    func switchOff() throws {
        try ToneProcessV3.$testOverride.withValue(false) { try Self.offState(base) }
    }

    static func offState(_ base: DevelopRecipe) throws {
        let master = Self.master
        #expect(ToneProcessV3.isEnabled == false)
        #expect(VignetteValues.algorithmVersion == 1 && VignetteValues.renderableVersions == [1] && VignetteValues.identity.version == 1)
        #expect(ToneCurveValues.algorithmVersion == 1 && ToneCurveValues.renderableVersions == [1] && ToneCurveValues.identity.version == 1)
        for version in [0, 2, 3] {
            #expect(caughtPhotoError { _ = try VignetteValues(amount: -9, version: version) }?.code == .invalidInput, "vignette \(version)")
            #expect(caughtPhotoError { _ = try ToneCurveValues(master: master, version: version) }?.code == .invalidInput, "curve \(version)")
        }
        // ADR-144: ProcessBump2 (an independent switch) adds its own steps after these.
        #expect(CurrentProcess.identifier
            == "process/embeddedLens\(EmbeddedLensPolicy.currentVersion)/grain\(GrainValues.algorithmVersion)/caAuto\(CAAutoValues.algorithmVersion)"
            + (ProcessBump2.isEnabled ? "/presence2/basicTone2" : ""))
        let recipe = base.with(postCropVignette: VignetteValues.identity.with(.amount, -9)).with(toneCurve: ToneCurveValues.identity.with(.master, knots: master))
        #expect(recipe.postCropVignette.version == 1 && recipe.toneCurve.version == 1 && CurrentProcess.pendingSteps(recipe).isEmpty)
        #expect(!ProcessUpdateStep.vignetteVersion.needsSourceFacts && !ProcessUpdateStep.toneCurveVersion.needsSourceFacts)
    }

    @Test("Switch on: creation records version 2; every edit keeps the stored version; values at identity carry the current version")
    func editsKeepTheVersion() throws {
        try ToneProcessV3.$testOverride.withValue(true) {
            #expect(VignetteValues.algorithmVersion == 2 && VignetteValues.renderableVersions == [1, 2] && VignetteValues.identity.version == 2)
            #expect(ToneCurveValues.algorithmVersion == 2 && ToneCurveValues.renderableVersions == [1, 2] && ToneCurveValues.identity.version == 2)
            // Creation (identity → a field off its default) records 2.
            let created = VignetteValues.identity.with(.amount, Self.user.amount).with(.midpoint, Self.user.midpoint).with(.feather, Self.user.feather)
            #expect(created.version == 2 && !created.isRecipeIdentity)
            let createdCurve = ToneCurveValues.identity.with(.master, knots: Self.master)
            #expect(createdCurve.version == 2 && ToneCurveValues.identity.with(.shadows, 10).version == 2)
            // A stored version 1 keeps version 1 through every edit.
            let stored = try VignetteValues(amount: -9, midpoint: 42, feather: 70, version: 1)
            #expect(stored.with(.amount, -30).version == 1 && stored.with(.highlights, 40).with(.roundness, 20).version == 1)
            let storedCurve = try ToneCurveValues(master: Self.master, version: 1)
            #expect(storedCurve.with(.red, knots: Self.master).version == 1 && storedCurve.with(.darks, -12).version == 1)
            #expect(storedCurve.with(parametric: ParametricCurveValues.identity.with(.lights, 5)).version == 1)
            // Back to every default: there is no operation, so nothing to version; the next edit creates it again.
            let reset = stored.with(.amount, 0).with(.midpoint, 50).with(.feather, 50)
            #expect(reset.isRecipeIdentity && reset.version == 2 && reset == .identity && reset.with(.amount, -2).version == 2)
            #expect(storedCurve.with(.master, knots: ToneCurveValues.identityKnots) == .identity)
            // A version-2 operation stays version 2.
            #expect(created.with(.amount, -20).version == 2 && createdCurve.with(.blue, knots: Self.master).version == 2)
            // Descriptions name a version other than 1 (version-1 text is unchanged).
            #expect(created.description.hasSuffix(", version 2") && !stored.description.contains("version"))
            #expect(createdCurve.description.hasSuffix(", version 2") && !storedCurve.description.contains("version"))
        }
    }

    @Test("Update to Current Process: the matrix of grain × vignette × curve states; steps in order, values kept, needs no input")
    func processMatrix() throws {
        try ToneProcessV3.$testOverride.withValue(true) {
            #expect(CurrentProcess.identifier.contains("/caAuto\(CAAutoValues.algorithmVersion)/vignette2/toneCurve2"))
            let grains: [GrainValues?] = [nil, try GrainValues(amount: 30, size: 20, roughness: 38, seed: 7, version: 1),
                                          try GrainValues(amount: 30, seed: GrainSeed.lightroomLike, version: 4)]
            let vignettes: [VignetteValues?] = [nil, try VignetteValues(amount: -9, midpoint: 42, feather: 70, version: 1),
                                                try VignetteValues(amount: -9, midpoint: 42, feather: 70, version: 2),
                                                try VignetteValues(amount: 0, roundness: 40, version: 1)]
            let curves: [ToneCurveValues?] = [nil, try ToneCurveValues(master: Self.master, version: 1), try ToneCurveValues(master: Self.master, version: 2),
                                              try ToneCurveValues(parametric: ParametricCurveValues.identity.with(.shadowSplit, 30), version: 1)]
            var cases = 0
            for grain in grains {
                for vignette in vignettes {
                    for curve in curves {
                        var recipe = base
                        if let grain { recipe = recipe.with(grain: grain) }
                        if let vignette { recipe = recipe.with(postCropVignette: vignette) }
                        if let curve { recipe = recipe.with(toneCurve: curve) }
                        var expected: [ProcessUpdateStep] = []
                        if grain?.needsProcessUpdate == true { expected.append(.grainVersion) }
                        if vignette?.version == 1 { expected.append(.vignetteVersion) }
                        if curve?.version == 1 { expected.append(.toneCurveVersion) }
                        #expect(CurrentProcess.pendingSteps(recipe) == expected, "\(cases)")
                        let outcome = CurrentProcess.update(recipe, inputs: ProcessUpdateInputs())
                        guard !expected.isEmpty else { #expect(outcome == .current, "\(cases)"); cases += 1; continue }
                        guard case .updated(let updated) = outcome else { Issue.record("not updated \(cases)"); cases += 1; continue }
                        let v = updated.postCropVignette, c = updated.toneCurve
                        #expect(CurrentProcess.pendingSteps(updated).isEmpty, "\(cases)")
                        if let vignette {
                            #expect(v.version == 2 && VignetteField.allCases.allSatisfy { v[$0] == vignette[$0] } && v.style == vignette.style, "\(cases)")
                        } else {
                            #expect(v.isRecipeIdentity, "\(cases)")
                        }
                        if let curve {
                            let sameKnots = CurveKind.allCases.allSatisfy { c[$0] == curve[$0] }
                            #expect(c.version == 2 && sameKnots && c.parametric == curve.parametric, "\(cases)")
                        } else {
                            #expect(c.isRecipeIdentity, "\(cases)")
                        }
                        // Only the versioned operations changed.
                        #expect(updated.with(postCropVignette: recipe.postCropVignette).with(toneCurve: recipe.toneCurve).with(grain: recipe.grain) == recipe,
                                "\(cases)")
                        cases += 1
                    }
                }
            }
            #expect(cases == 48)
        }
    }

    @Test("Encoders write the values' own version; a version-1 operation's bytes are unchanged by the switch")
    func encoders() throws {
        let v1 = try VignetteValues(amount: -9, midpoint: 42, feather: 70, version: 1)
        let c1 = try ToneCurveValues(master: Self.master, version: 1)
        let shippedBytes = try (RecipeEncoder.encode(base.with(postCropVignette: v1).with(toneCurve: c1)))
        try ToneProcessV3.$testOverride.withValue(true) {
            #expect(try RecipeEncoder.encode(base.with(postCropVignette: v1).with(toneCurve: c1)) == shippedBytes, "version 1 byte for byte")
            let v2 = try VignetteValues(amount: -9, midpoint: 42, feather: 70, version: 2)
            let c2 = try ToneCurveValues(master: Self.master, version: 2)
            let text = String(decoding: try RecipeEncoder.encode(base.with(postCropVignette: v2).with(toneCurve: c2)), as: UTF8.self)
            #expect(text.contains(#""id":"postCropVignette","params":{"amount":-9,"feather":70,"highlights":0,"midpoint":42,"roundness":0,"style":"highlightPriority"},"version":2"#))
            #expect(text.contains(#""red":[[0,0],[255,255]]},"version":2"#))
            let shippedText = String(decoding: shippedBytes, as: UTF8.self)
            #expect(shippedText.contains(#""style":"highlightPriority"},"version":1"#) && shippedText.contains(#""red":[[0,0],[255,255]]},"version":1"#))
        }
    }

    @Test("Presets and Copy/Paste keep the destination's version (ADR-140 Q5): the style row and the curve rows")
    func destinationKeepsVersion() throws {
        try ToneProcessV3.$testOverride.withValue(true) {
            let v1 = try VignetteValues(amount: -9, midpoint: 42, feather: 70, version: 1)
            let styled = try VignetteValues(amount: v1.amount, midpoint: v1.midpoint, roundness: v1.roundness, feather: v1.feather,
                                            highlights: v1.highlights, style: .highlightPriority, version: v1.version)
            #expect(styled.version == 1 && styled == v1)
            let c1 = try ToneCurveValues(master: Self.master, version: 1)
            #expect(c1.with(parametric: try ParametricCurveValues(shadows: 0, darks: 0, lights: 0, highlights: 0, splits: [20, 50, 80])).version == 1)
        }
    }
}
