import Foundation
@_spi(Testing) @testable import PhotoDomain
import Testing

/// ADR-144 packet P1 (A-U3, domain half; PLAN §4, §8.1): `presence` and `basicTone` carry a recorded version (1 or 2) and
/// `grain` gains version 5; edits keep the stored version and only the edit that creates an operation records the
/// current version (creation-only rule); Update to Current Process gains the `presenceVersion` and `basicToneVersion`
/// steps and `grainVersion` targets 5 from 1 and from 4, every value kept; with ``ProcessBump2`` off (the state shipped
/// before packet P5, and the reversal state) nothing changes. Switched-on paths run inside `ProcessBump2.$testOverride.withValue(true)`
/// (task-local). The cached tables (capability set, field map) read the shipped state only; their switched-on form is
/// checked through their builders (`makeRenderedVersions`).
@Suite("ADR-144 versions: presence, basicTone and grain v5, edits, Update to Current Process, the switch")
struct ADR144VersionTests {
    let asset = try! AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")

    /// A graph-3 recipe at the current embedded-lens policy, so only the version steps can be pending.
    var base: DevelopRecipe {
        let lens = BuiltInLensCorrection(enabled: false, policy: EmbeddedLensPolicy.currentVersion, rule: "notCovered")
        return DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(for: .raw, builtInLensCorrection: lens)),
                             exposure: .zero).upgradedToCurrentGraph()
    }

    static let tokenOff = "process/embeddedLens2/grain4/caAuto2/vignette2/toneCurve2"
    static let tokenOn = "process/embeddedLens2/grain5/caAuto2/vignette2/toneCurve2/presence2/basicTone2"

    @Test("Switch off (shipped before P5; the reversal state): versions 1 / 1 / 4; version 2 / 5 not renderable; the token is ADR-140's")
    func shippedOff() throws {
        #expect(ProcessBump2.isEnabled == ProcessBump2.shipped, "no override outside a test's task-local scope")
        try Self.offState(base)
        // The reversal state with the tone process on (as shipped) or off: the token never names ADR-144's operations.
        ProcessBump2.$testOverride.withValue(false) {
            #expect(CurrentProcess.identifier == Self.tokenOff)
            ToneProcessV3.$testOverride.withValue(false) {
                #expect(CurrentProcess.identifier == "process/embeddedLens2/grain4/caAuto2")
            }
        }
    }

    static func offState(_ base: DevelopRecipe) throws {
        ProcessBump2.$testOverride.withValue(false) {
            #expect(PresenceValues.algorithmVersion == 1 && PresenceValues.legacyVersion == 1 && PresenceValues.renderableVersions == [1])
            #expect(BasicToneValues.algorithmVersion == 1 && BasicToneValues.legacyVersion == 1 && BasicToneValues.renderableVersions == [1])
            #expect(GrainValues.algorithmVersion == 4 && GrainValues.legacyVersion == 1 && GrainValues.renderableVersions == [1, 4])
            #expect(PresenceValues.identity.version == 1 && BasicToneValues.identity.version == 1 && GrainValues.identity.version == 4)
            // Version 2 / 5 is neither constructible nor (so) written.
            for version in [0, 2, 3, -1] {
                #expect(caughtPhotoError { _ = try PresenceValues(vibrance: 5, version: version) }?.code == .invalidInput, "presence \(version)")
                #expect(caughtPhotoError { _ = try BasicToneValues(whites: 5, version: version) }?.code == .invalidInput, "basicTone \(version)")
            }
            for version in [0, 2, 3, 5, 6] {
                #expect(caughtPhotoError { _ = try GrainValues(amount: 25, seed: GrainSeed.lightroomLike, version: version) }?.code == .invalidInput,
                        "grain \(version)")
            }
            // New operations record the old versions; nothing is pending for them.
            let recipe = base.with(presence: PresenceValues.identity.with(.vibrance, 12))
                .with(basicTone: BasicToneValues.identity.with(.whites, 9).with(.blacks, -5))
                .with(grain: GrainValues.identity.with(.amount, 15, seed: GrainSeed.lightroomLike))
            #expect(recipe.presence.version == 1 && recipe.basicTone.version == 1 && recipe.grain.version == 4)
            #expect(CurrentProcess.pendingSteps(recipe).isEmpty)
            #expect(!CurrentProcess.identifier.contains("presence") && CurrentProcess.identifier.contains("/grain4/"))
            #expect(!ProcessUpdateStep.presenceVersion.needsSourceFacts && !ProcessUpdateStep.basicToneVersion.needsSourceFacts)
            // Descriptions of version-1 / version-4 values are unchanged (version 1 names no version).
            #expect(recipe.presence.description == "saturation 0, vibrance 12")
            #expect(recipe.basicTone.description == "contrast 0, highlights 0, shadows 0, whites 9, blacks -5")
        }
    }

    @Test("Switch on: algorithm versions 2 / 2 / 5, renderable [1, 2] / [1, 2] / [1, 4, 5], identities at the new versions, the token")
    func switchedOn() throws {
        ProcessBump2.$testOverride.withValue(true) {
            #expect(PresenceValues.algorithmVersion == 2 && PresenceValues.renderableVersions == [1, 2] && PresenceValues.identity.version == 2)
            #expect(BasicToneValues.algorithmVersion == 2 && BasicToneValues.renderableVersions == [1, 2] && BasicToneValues.identity.version == 2)
            #expect(GrainValues.algorithmVersion == 5 && GrainValues.renderableVersions == [1, 4, 5] && GrainValues.identity.version == 5)
            #expect(CurrentProcess.identifier == (ToneProcessV3.isEnabled ? Self.tokenOn : "process/embeddedLens2/grain5/caAuto2/presence2/basicTone2"))
            ToneProcessV3.$testOverride.withValue(true) { #expect(CurrentProcess.identifier == Self.tokenOn) }
            ToneProcessV3.$testOverride.withValue(false) {
                #expect(CurrentProcess.identifier == "process/embeddedLens2/grain5/caAuto2/presence2/basicTone2", "independent switches")
            }
            // Unknown versions stay refused.
            for version in [0, 3] {
                #expect(caughtPhotoError { _ = try PresenceValues(vibrance: 5, version: version) }?.code == .invalidInput)
                #expect(caughtPhotoError { _ = try BasicToneValues(whites: 5, version: version) }?.code == .invalidInput)
            }
            for version in [2, 3, 6] {
                #expect(caughtPhotoError { _ = try GrainValues(amount: 25, seed: GrainSeed.lightroomLike, version: version) }?.code == .invalidInput)
            }
        }
    }

    @Test("Switch on: creation records 2 / 2 / 5; every edit keeps the stored version; values at identity carry the current version")
    func creationOnly() throws {
        try ProcessBump2.$testOverride.withValue(true) {
            // Creation (identity → a field off its default).
            let presence = PresenceValues.identity.with(.vibrance, 12).with(.saturation, -4)
            let tone = BasicToneValues.identity.with(.whites, 9).with(.blacks, -5).with(.contrast, 12)
            let grain = GrainValues.identity.with(.amount, 15, seed: GrainSeed.lightroomLike).with(.size, 18, seed: 1).with(.roughness, 36, seed: 1)
            #expect(presence.version == 2 && tone.version == 2 && grain.version == 5 && grain.seed == GrainSeed.lightroomLike)
            // Stored version 1 (and grain 1 / 4) keep their version through every edit.
            let p1 = try PresenceValues(saturation: 3, vibrance: -8, version: 1)
            let t1 = try BasicToneValues(contrast: 5, highlights: -20, shadows: 10, whites: 4, blacks: -2, version: 1)
            let g1 = try GrainValues(amount: 30, size: 20, roughness: 38, seed: 7, version: 1)
            let g4 = try GrainValues(amount: 30, seed: GrainSeed.lightroomLike, version: 4)
            #expect(p1.with(.vibrance, -10).version == 1 && p1.with(.saturation, 40).with(.vibrance, 60).version == 1)
            for field in ToneField.allCases { #expect(t1.with(field, 33).version == 1, "\(field)") }
            #expect(g1.with(.amount, 50, seed: GrainSeed.lightroomLike).version == 1 && g1.with(.amount, 50, seed: 1).seed == 7)
            #expect(g4.with(.size, 40, seed: 1).version == 4 && g4.with(.amount, 0, seed: 1).version == 4, "grain keeps its seed and version")
            // Back to every default: no operation, nothing to version; the next edit creates it at the current version.
            let reset = p1.with(.saturation, 0).with(.vibrance, 0)
            #expect(reset.isRecipeIdentity && reset.version == 2 && reset == .identity && reset.with(.vibrance, 5).version == 2)
            var toneReset = t1
            for field in ToneField.allCases { toneReset = toneReset.with(field, 0) }
            #expect(toneReset.isIdentity && toneReset == .identity && toneReset.with(.whites, 1).version == 2)
            // A version-2 / version-5 operation stays at it.
            #expect(presence.with(.vibrance, -20).version == 2 && tone.with(.shadows, 30).version == 2 && grain.with(.amount, 40, seed: 1).version == 5)
            // Equality includes the version.
            #expect(try PresenceValues(saturation: 3, vibrance: -8, version: 2) != p1)
            #expect(try BasicToneValues(contrast: 5, highlights: -20, shadows: 10, whites: 4, blacks: -2, version: 2) != t1)
            // Descriptions name a version other than the legacy one.
            #expect(presence.description.hasSuffix(", version 2") && !p1.description.contains("version"))
            #expect(tone.description.hasSuffix(", version 2") && !t1.description.contains("version"))
            #expect(grain.description.hasSuffix(", version 5") && g4.description.hasSuffix(", version 4"))
        }
    }

    @Test("Update to Current Process: every combination of grain × vignette × curve × presence × basicTone; steps in order, values kept")
    func processMatrix() throws {
        try ProcessBump2.$testOverride.withValue(true) {
            try ToneProcessV3.$testOverride.withValue(true) {
                #expect(CurrentProcess.identifier == Self.tokenOn)
                let grains: [GrainValues?] = [nil, try GrainValues(amount: 30, size: 20, roughness: 38, seed: 7, version: 1),
                                              try GrainValues(amount: 30, seed: GrainSeed.lightroomLike, version: 4),
                                              try GrainValues(amount: 0, size: 40, seed: GrainSeed.lightroomLike, version: 4),
                                              try GrainValues(amount: 30, seed: GrainSeed.lightroomLike, version: 5)]
                let vignettes: [VignetteValues?] = [nil, try VignetteValues(amount: -9, midpoint: 42, feather: 70, version: 1),
                                                    try VignetteValues(amount: -9, midpoint: 42, feather: 70, version: 2)]
                let master = [CurveKnot(x: 0, y: 20), CurveKnot(x: 64, y: 70), CurveKnot(x: 255, y: 250)]
                let curves: [ToneCurveValues?] = [nil, try ToneCurveValues(master: master, version: 1), try ToneCurveValues(master: master, version: 2)]
                let presences: [PresenceValues?] = [nil, try PresenceValues(saturation: 10, vibrance: 25, version: 1),
                                                    try PresenceValues(vibrance: -20, version: 1), try PresenceValues(saturation: 10, vibrance: 25, version: 2)]
                let tones: [BasicToneValues?] = [nil, try BasicToneValues(contrast: 12, highlights: -30, shadows: 18, whites: 9, blacks: -5, version: 1),
                                                 try BasicToneValues(contrast: 12, version: 1), try BasicToneValues(whites: 30, blacks: -30, version: 2)]
                var cases = 0
                for grain in grains {
                    for vignette in vignettes {
                        for curve in curves {
                            for presence in presences {
                                for tone in tones {
                                    var recipe = base
                                    if let grain { recipe = recipe.with(grain: grain) }
                                    if let vignette { recipe = recipe.with(postCropVignette: vignette) }
                                    if let curve { recipe = recipe.with(toneCurve: curve) }
                                    if let presence { recipe = recipe.with(presence: presence) }
                                    if let tone { recipe = recipe.with(basicTone: tone) }
                                    var expected: [ProcessUpdateStep] = []
                                    if let grain, grain.version != 5 || grain.seed != GrainSeed.lightroomLike { expected.append(.grainVersion) }
                                    if vignette?.version == 1 { expected.append(.vignetteVersion) }
                                    if curve?.version == 1 { expected.append(.toneCurveVersion) }
                                    if presence?.version == 1 { expected.append(.presenceVersion) }
                                    if tone?.version == 1 { expected.append(.basicToneVersion) }
                                    #expect(CurrentProcess.pendingSteps(recipe) == expected, "\(cases)")
                                    let outcome = CurrentProcess.update(recipe, inputs: ProcessUpdateInputs())
                                    defer { cases += 1 }
                                    guard !expected.isEmpty else { #expect(outcome == .current, "\(cases)"); continue }
                                    guard case .updated(let updated) = outcome else { Issue.record("not updated \(cases)"); continue }
                                    #expect(CurrentProcess.pendingSteps(updated).isEmpty, "\(cases)")
                                    if let grain {
                                        let g = updated.grain
                                        #expect(g.version == 5 && g.seed == GrainSeed.lightroomLike && GrainField.allCases.allSatisfy { g[$0] == grain[$0] }, "\(cases)")
                                    }
                                    if let presence {
                                        let p = updated.presence
                                        #expect(p.version == 2 && p.saturation == presence.saturation && p.vibrance == presence.vibrance, "\(cases)")
                                    } else {
                                        #expect(updated.presence.isRecipeIdentity, "\(cases)")
                                    }
                                    if let tone {
                                        let t = updated.basicTone
                                        #expect(t.version == 2 && ToneField.allCases.allSatisfy { t[$0] == tone[$0] }, "\(cases)")
                                    } else {
                                        #expect(updated.basicTone.isIdentity, "\(cases)")
                                    }
                                    if vignette != nil { #expect(updated.postCropVignette.version == 2, "\(cases)") }
                                    if curve != nil { #expect(updated.toneCurve.version == 2, "\(cases)") }
                                    // Only the versioned operations changed.
                                    #expect(updated.with(postCropVignette: recipe.postCropVignette).with(toneCurve: recipe.toneCurve).with(grain: recipe.grain)
                                        .with(presence: recipe.presence).with(basicTone: recipe.basicTone) == recipe, "\(cases)")
                                    // Idempotent: the updated recipe is current.
                                    #expect(CurrentProcess.update(updated, inputs: ProcessUpdateInputs()) == .current, "\(cases)")
                                }
                            }
                        }
                    }
                }
                #expect(cases == 5 * 3 * 3 * 4 * 4)
            }
        }
    }

    @Test("Switch off: version-1 presence and basicTone are never pending, whatever their values; grain v1 → 4 as before ADR-144")
    func switchOffNeutral() throws {
        try ProcessBump2.$testOverride.withValue(false) {
            let recipe = base.with(presence: try PresenceValues(saturation: 10, vibrance: 25))
                .with(basicTone: try BasicToneValues(contrast: 12, whites: 9, blacks: -5))
                .with(grain: try GrainValues(amount: 30, size: 20, roughness: 38, seed: 7, version: 1))
            #expect(CurrentProcess.pendingSteps(recipe) == [.grainVersion])
            guard case .updated(let updated) = CurrentProcess.update(recipe, inputs: ProcessUpdateInputs()) else {
                Issue.record("grain v1 updates"); return
            }
            #expect(updated.grain.version == 4 && updated.presence == recipe.presence && updated.basicTone == recipe.basicTone)
        }
    }

    @Test("Encoders write the values' own version; version-1 / version-4 bytes are unchanged by the switch")
    func encoders() throws {
        let p1 = try PresenceValues(saturation: -3, vibrance: 11, version: 1)
        let t1 = try BasicToneValues(contrast: 12, whites: 9, blacks: -5, version: 1)
        let g4 = try GrainValues(amount: 10, size: 20, roughness: 38, seed: GrainSeed.lightroomLike, version: 4)
        let g1 = try GrainValues(amount: 10, size: 20, roughness: 38, seed: 7, version: 1)
        let offBytes = try ProcessBump2.$testOverride.withValue(false) {
            try RecipeEncoder.encode(base.with(presence: p1).with(basicTone: t1).with(grain: g4))
        }
        let offText = String(decoding: offBytes, as: UTF8.self)
        #expect(offText.contains(#"{"id":"basicTone","params":{"blacks":-5,"contrast":12,"highlights":0,"shadows":0,"whites":9},"version":1}"#))
        #expect(offText.contains(#"{"id":"presence","params":{"saturation":-3,"vibrance":11},"version":1}"#))
        #expect(offText.contains(#"{"id":"grain","params":{"amount":10,"roughness":38,"seed":1414678321,"size":20},"version":4}"#))
        try ProcessBump2.$testOverride.withValue(true) {
            #expect(try RecipeEncoder.encode(base.with(presence: p1).with(basicTone: t1).with(grain: g4)) == offBytes, "version 1/4 byte for byte")
            let g1Text = String(decoding: try RecipeEncoder.encode(base.with(grain: g1)), as: UTF8.self)
            #expect(g1Text.contains(#""size":20},"version":1}"#))
            let p2 = try PresenceValues(saturation: -3, vibrance: 11, version: 2)
            let t2 = try BasicToneValues(contrast: 12, whites: 9, blacks: -5, version: 2)
            let g5 = try GrainValues(amount: 10, size: 20, roughness: 38, seed: GrainSeed.lightroomLike, version: 5)
            let text = String(decoding: try RecipeEncoder.encode(base.with(presence: p2).with(basicTone: t2).with(grain: g5)), as: UTF8.self)
            #expect(text.contains(#"{"id":"basicTone","params":{"blacks":-5,"contrast":12,"highlights":0,"shadows":0,"whites":9},"version":2}"#))
            #expect(text.contains(#"{"id":"presence","params":{"saturation":-3,"vibrance":11},"version":2}"#))
            #expect(text.contains(#"{"id":"grain","params":{"amount":10,"roughness":38,"seed":1414678321,"size":20},"version":5}"#))
            // The only difference between the two encodings is the three version numbers.
            let v1Text = String(decoding: offBytes, as: UTF8.self)
            #expect(text.replacingOccurrences(of: #""whites":9},"version":2"#, with: #""whites":9},"version":1"#)
                .replacingOccurrences(of: #""vibrance":11},"version":2"#, with: #""vibrance":11},"version":1"#)
                .replacingOccurrences(of: #""size":20},"version":5"#, with: #""size":20},"version":4"#) == v1Text)
        }
    }

    @Test("Copy/Paste/Sync and presets keep the destination's version for presence, basicTone and grain; a new operation is current")
    func destinationKeepsVersion() throws {
        try ProcessBump2.$testOverride.withValue(true) {
            let registry = SettingsRegistry.current
            let source = base.with(presence: try PresenceValues(saturation: 5, vibrance: 15, version: 2))
                .with(basicTone: try BasicToneValues(contrast: 10, highlights: -20, shadows: 30, whites: 25, blacks: -15, version: 2))
                .with(grain: try GrainValues(amount: 20, size: 30, roughness: 40, seed: GrainSeed.lightroomLike, version: 5))
            let items = Set<SettingsItemID>([.saturation, .vibrance, .grain] + ToneField.allCases.map { SettingsItemID.tone($0) })
            // A version-1 / version-4 destination keeps its versions and takes the source's numbers.
            let legacy = base.with(presence: try PresenceValues(vibrance: -7, version: 1))
                .with(basicTone: try BasicToneValues(contrast: -3, version: 1))
                .with(grain: try GrainValues(amount: 8, size: 25, roughness: 50, seed: GrainSeed.lightroomLike, version: 4))
            guard case .merged(let merged, _) = SettingsMerge.merge(destination: legacy, source: source, items: items, registry: registry) else {
                Issue.record("merge onto the legacy destination"); return
            }
            #expect(merged.presence == (try PresenceValues(saturation: 5, vibrance: 15, version: 1)))
            #expect(merged.basicTone == (try BasicToneValues(contrast: 10, highlights: -20, shadows: 30, whites: 25, blacks: -15, version: 1)))
            #expect(merged.grain == (try GrainValues(amount: 20, size: 30, roughness: 40, seed: GrainSeed.lightroomLike, version: 4)))
            // A destination without the operations creates them at the current versions.
            guard case .merged(let created, _) = SettingsMerge.merge(destination: base, source: source, items: items, registry: registry) else {
                Issue.record("merge onto the empty destination"); return
            }
            #expect(created.presence.version == 2 && created.basicTone.version == 2 && created.grain.version == 5)
            #expect(created.presence.vibrance == 15 && created.basicTone.whites == 25 && created.grain.amount == 20)
            // A version-1 source onto a version-2 destination: the destination's version too.
            let v2Destination = base.with(presence: try PresenceValues(vibrance: 3, version: 2)).with(basicTone: try BasicToneValues(whites: 3, version: 2))
            let v1Source = base.with(presence: try PresenceValues(vibrance: -12, version: 1)).with(basicTone: try BasicToneValues(blacks: -9, version: 1))
            guard case .merged(let upward, _) = SettingsMerge.merge(destination: v2Destination, source: v1Source, items: items, registry: registry) else {
                Issue.record("merge onto the version-2 destination"); return
            }
            #expect(upward.presence == (try PresenceValues(vibrance: -12, version: 2)))
            #expect(upward.basicTone == (try BasicToneValues(blacks: -9, version: 2)))
            // A preset's rows assign through `with`: a version-1 / version-4 destination keeps its version; an empty one is current.
            let context = PresetApplyContext(grainSeed: GrainSeed.lightroomLike)
            var values = DevelopValues(basicTone: try BasicToneValues(contrast: -3, version: 1), presence: try PresenceValues(vibrance: -7, version: 1),
                                       grain: try GrainValues(amount: 8, seed: GrainSeed.lightroomLike, version: 4))
            var empty = DevelopValues()
            for (path, number) in [(PresetFieldTable.presencePath(.vibrance), 22), (PresetFieldTable.tonePath(.whites), 31),
                                   (PresetFieldTable.grainPath(.amount), 17)] {
                let field = try #require(PresetFieldTable.field(path), "\(path)")
                field.apply(.integer(number), &values, context)
                field.apply(.integer(number), &empty, context)
            }
            #expect(values.presence == (try PresenceValues(vibrance: 22, version: 1)))
            #expect(values.basicTone == (try BasicToneValues(contrast: -3, whites: 31, version: 1)))
            #expect(values.grain.version == 4 && values.grain.amount == 17)
            #expect(empty.presence.version == 2 && empty.basicTone.version == 2 && empty.grain.version == 5 && empty.grain.seed == GrainSeed.lightroomLike)
        }
    }

    @Test("Auto Tone (ruling Q5, D-W2): an existing basicTone keeps its version; a photo without one gets the current version")
    func autoToneVersion() throws {
        try ProcessBump2.$testOverride.withValue(true) {
            let report = AutoToneReport(analysisWidth: 1, analysisHeight: 1, includedPixels: 1, clippedPixels: 0, trimmedMeanEV: 0, whitePointEV: 0,
                                        blackPointEV: 0, whitesCapped: false, blacksCapped: false, highlightClipBaseline: 0, highlightClipAfter: 0,
                                        shadowClipBaseline: 0, shadowClipAfter: 0)
            let solved = try BasicToneValues(highlights: -16, shadows: 10, whites: 37, blacks: -12)
            #expect(solved.version == 2, "the solver's values are a new operation's")
            let result = AutoToneResult(exposure: .clamping(hundredths: 45), tone: solved, report: report)
            let onV1 = result.keepingVersion(of: try BasicToneValues(contrast: 20, whites: 5, version: 1))
            #expect(onV1.tone == (try BasicToneValues(highlights: -16, shadows: 10, whites: 37, blacks: -12, version: 1)), "v1 stays v1")
            #expect(onV1.exposure == result.exposure && onV1.report == result.report)
            #expect(result.keepingVersion(of: .identity).tone.version == 2, "a photo without basicTone: the current version")
            #expect(result.keepingVersion(of: try BasicToneValues(whites: 5, version: 2)).tone == solved)
            // An Auto result of all zeros on an existing operation is no operation (identity, current version).
            let zero = AutoToneResult(exposure: .zero, tone: .identity, report: report).keepingVersion(of: try BasicToneValues(contrast: 20, version: 1))
            #expect(zero.tone == .identity && zero.tone.version == 2)
            #expect(AutoToneResult.algorithmVersion == 1, "the intent provenance of the solver is unchanged (solver unchanged)")
        }
    }

    @Test("The capability set follows the algorithm versions: the switched-on set differs only in presence, basicTone and grain")
    func capabilitySet() throws {
        let shipped = DevelopCapabilitySet.makeRenderedVersions()
        #expect(shipped == DevelopCapabilitySet.renderedVersions, "the cached table is the shipped state")
        #expect(DevelopCapabilitySet.makeCurrent(shipped) == DevelopCapabilitySet.current)
        let off = ProcessBump2.$testOverride.withValue(false) { DevelopCapabilitySet.makeRenderedVersions() }
        let on = ProcessBump2.$testOverride.withValue(true) { DevelopCapabilitySet.makeRenderedVersions() }
        #expect(off["presence"] == 1 && off["basicTone"] == 1 && off["grain"] == 4)
        #expect(on["presence"] == 2 && on["basicTone"] == 2 && on["grain"] == 5)
        #expect(Set(on.keys) == Set(off.keys) && Set(on.keys.filter { on[$0] != off[$0] }) == ["presence", "basicTone", "grain"])
        #expect(shipped == (ProcessBump2.shipped ? on : off))
        let offSet = DevelopCapabilitySet.makeCurrent(off), onSet = DevelopCapabilitySet.makeCurrent(on)
        #expect(offSet != onSet && onSet.renders("presence", version: 2) && onSet.renders("basicTone", version: 2) && onSet.renders("grain", version: 5))
        #expect(!onSet.renders("presence", version: 1) && offSet.renders("grain", version: 4))
    }

    @Test("Grain: the legacy-creation test hook records version 1 with the offered (variant-derived) seed; nothing else changes")
    func legacyGrainCreation() throws {
        let variant = VariantID()
        let seed = GrainSeed.variantDerived(for: variant)
        let created = GrainValues.$testLegacyCreation.withValue(true) {
            ProcessBump2.$testOverride.withValue(false) { GrainValues.identity.with(.amount, 15, seed: seed) }
        }
        #expect(created.version == 1 && created.seed == seed && created.amount == 15)
        #expect(GrainValues.algorithmVersion == (ProcessBump2.isEnabled ? 5 : 4), "the hook is task-local")
        #expect(created.needsProcessUpdate)
    }

    @Test("P5: the switch ships on, and the verifier's independent mirror (PROCESS_BUMP2_SHIPPED) says what the Swift switch says")
    func switchMirror() throws {
        #expect(ProcessBump2.shipped, "ADR-144 P5 turned process bump 2 on")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let expected = "PROCESS_BUMP2_SHIPPED = \(ProcessBump2.shipped ? "True" : "False")\n"
        let text = try String(contentsOf: root.appending(path: "Tests/IndependentVerifier/catalog_history_checks.py"), encoding: .utf8)
        #expect(text.contains(expected), "catalog_history_checks.py mirrors ProcessBump2.shipped")
        #expect(text.components(separatedBy: "PROCESS_BUMP2_SHIPPED = ").count == 2, "one assignment")
    }
}
