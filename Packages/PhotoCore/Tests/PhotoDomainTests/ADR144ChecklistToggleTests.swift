import Foundation
@_spi(Testing) @testable import PhotoDomain
import Testing

/// ADR-144 P6 (RU-9/RU-10 diagnosis, orchestrator 2026-11-24): every row of the Copy / Synchronize checklist and of the New
/// Preset checklist toggles on and off on its own at process bump 2 (presence 2, basicTone 2, grain 5), with ids and group
/// titles unique (SwiftUI's `ForEach` identities), and a checked row's fields are the ones a copy or a preset carries from a
/// bump-2 recipe. The rows ADR-144 versioned (Vibrance, Saturation, Whites, Blacks, grain) are listed explicitly.
@Suite("ADR-144: checklist rows toggle at process bump 2 (Copy Settings and New Preset models)")
struct ADR144ChecklistToggleTests {
    static let versioned = ["color.vibrance", "color.saturation", "basicTone.whites", "basicTone.blacks", "effects.grain"]

    /// A bump-2 recipe with every ADR-144 field non-default (built with the switch on, as a fresh edit records it).
    static func bumpTwoRecipe() throws -> DevelopRecipe {
        try ProcessBump2.$testOverride.withValue(true) {
            let base = DevelopRecipe(sourceAssetID: AssetID(), providerConfig: .rendered(), exposure: .zero, graphVersion: DevelopRecipe.currentGraphVersion)
            let recipe = base.with(presence: try PresenceValues(saturation: -3, vibrance: 12))
                .with(basicTone: try BasicToneValues(contrast: 12, highlights: -30, shadows: 25, whites: 9, blacks: -5))
                .with(grain: try GrainValues(amount: 15, size: 18, roughness: 36, seed: GrainSeed.lightroomLike))
            let versions: [Int] = [recipe.presence.version, recipe.basicTone.version, recipe.grain.version]
            #expect(versions == [2, 2, 5])
            return recipe
        }
    }

    @Test("Copy Settings: unique ids; every row (ADR-144's versioned rows included) toggles alone from Check None and back")
    func copySettingsRows() throws {
        try ProcessBump2.$testOverride.withValue(true) {
            let registry = SettingsRegistry.current
            let ids = registry.items.map(\.id)
            #expect(Set(ids).count == ids.count, "duplicate checklist ids: \(ids.filter { id in ids.filter { $0 == id }.count > 1 })")
            for id in Self.versioned { #expect(ids.contains(SettingsItemID(id)), "\(id) is a Copy Settings row") }
            for id in ids {
                var checklist = SettingsChecklist(registry: registry)
                checklist.checkNone()
                checklist.toggle(id)
                #expect(checklist.isChecked(id), "\(id) turns on")
                #expect(checklist.checked == Set([id]), "\(id) turns on alone")
                checklist.toggle(id)
                #expect(!checklist.isChecked(id), "\(id) turns off")
            }
        }
    }

    @Test("New Preset: unique ids and group titles; the versioned rows are offered and a checked one carries exactly its own fields")
    func newPresetRows() throws {
        let recipe = try Self.bumpTwoRecipe()
        try ProcessBump2.$testOverride.withValue(true) {
            let source = CurrentBuildPresetChecklist()
            let items = source.items
            let ids = items.map(\.id)
            #expect(Set(ids).count == ids.count, "duplicate preset checklist ids")
            let titles = SettingsRegistry.current.groups.map(\.title)
            #expect(Set(titles).count == titles.count, "duplicate group titles (the editor's ForEach is keyed by title)")
            for id in Self.versioned { #expect(ids.contains(id), "\(id) is offered in New Preset") }
            for id in Self.versioned {
                let item = try #require(items.first { $0.id == id })
                let delta = source.settings(of: recipe, checked: [id])
                #expect(!delta.settings.isEmpty, "\(id): a checked row carries its fields from a bump-2 recipe")
                #expect(Set(delta.settings.keys).isSubset(of: Set(item.fieldPaths)), "\(id): only its own fields \(delta.settings.keys)")
            }
        }
    }
}
