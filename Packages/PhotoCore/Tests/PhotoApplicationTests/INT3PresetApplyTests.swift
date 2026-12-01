import Foundation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import Testing

/// INT-3: applying a preset whose supported settings span several operators (PresetApplyCoordinator):
/// the whole delta reaches the recipe, grain takes the photo's own seed (recorded in the intent's
/// delta), and the decision compares the full delta, not Exposure alone.
@Suite("INT-3 preset apply with every Beta 1 operator")
struct INT3PresetApplyTests {
    static func report(_ delta: PresetRecipeDelta, rows: [String]) -> PresetCompatibilityReport {
        var counts = PresetOutcomeCounts()
        counts.supported = rows.count
        return PresetCompatibilityReport(
            outcome: .fully, reasons: [], fields: [], corrections: [], counts: counts, warnings: [], capabilityHash: S22aSupport.capability,
            tableVersion: "crs-fields/2", delta: delta, appliedRowIDs: rows, destinationBlock: nil
        )
    }

    @Test("A multi-operator delta applies every setting; grain takes the new-operation seed (ADR-103: fixed, grain v4), recorded in the application's delta")
    @MainActor
    func multiOperatorApply() throws {
        let delta = PresetRecipeDelta(settings: [
            PresetFieldTable.tonePath(.contrast): .integer(15), PresetFieldTable.grainPath(.amount): .integer(25),
            PresetFieldTable.whiteBalancePath: .whiteBalance(try WhiteBalanceSetting(mode: .custom, temperature: 5400, tint: 6)),
        ])
        let variant = VariantID()
        let decision = PresetApplyCoordinator.decide(
            preset: S22aSupport.preset("TV Multi"), report: Self.report(delta, rows: ["FT-029", "FT-030", "FT-031", "FT-038", "FT-148"]),
            base: S22aSupport.recipe(), variantID: variant
        )
        guard case .apply(let application) = decision else {
            Issue.record("\(decision)")
            return
        }
        #expect(application.delta.grainSeed == GrainSeed.newOperation(for: variant) && application.delta.settings == delta.settings)
        let after = EditPatch.applyPreset(application).applied(to: S22aSupport.recipe())
        #expect(after.basicTone.contrast == 15 && after.grain.amount == 25 && after.grain.seed == GrainSeed.newOperation(for: variant)
            && after.grain.version == GrainValues.algorithmVersion)  // ADR-103: 4; ADR-144: 5 with ProcessBump2
        #expect(after.whiteBalance.temperature == 5400 && after.exposure == S22aSupport.recipe().exposure)
        let edited = DurableEditController.edited(S22aSupport.recipe(), patch: .applyPreset(application), pin: nil)
        #expect(edited.graphVersion == DevelopRecipe.currentGraphVersion && edited.disallowedOperationKinds.isEmpty)
    }

    @Test("Without grain the delta carries no seed; 'unchanged' is decided on the whole delta, not on Exposure")
    func unchangedOnWholeDelta() throws {
        let tone = PresetRecipeDelta(settings: [PresetFieldTable.tonePath(.shadows): .integer(20)])
        let base = S22aSupport.recipe().with(basicTone: try BasicToneValues(shadows: 20))
        let preset = S22aSupport.preset("TV Tone")
        if case .unchanged = PresetApplyCoordinator.decide(preset: preset, report: Self.report(tone, rows: ["FT-040"]), base: base, variantID: VariantID()) {
        } else {
            Issue.record("a delta equal to the photo's values must be 'unchanged'")
        }
        let decision = PresetApplyCoordinator.decide(preset: preset, report: Self.report(tone, rows: ["FT-040"]), base: S22aSupport.recipe(), variantID: VariantID())
        guard case .apply(let application) = decision else {
            Issue.record("\(decision)")
            return
        }
        #expect(application.delta.grainSeed == nil && application.delta == tone)
    }
}
