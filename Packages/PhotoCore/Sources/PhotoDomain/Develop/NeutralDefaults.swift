import Foundation

/// Reset to Defaults (S22b; S22 brief section 9 item 9; ADR-049.3). *Reset* (⇧⌘R, S20a) returns
/// a photo to its import baseline, which for a photo imported with a sidecar (or from a Lightroom
/// catalog) holds that file's settings. *Reset to Defaults* returns it to the neutral recipe: the
/// graph defaults a new photo starts with (ADR-053.1), whatever the baseline holds.
extension DevelopRecipe {
    /// The neutral recipe of this photo: every operation at its default, the same source asset and
    /// provider configuration (the decoder pin is kept, ADR-061 item 3) and the same accepted
    /// artifact rows (a develop batch copies its base's artifact rows, and the recipe must name
    /// them). Its graph version is this recipe's.
    ///
    /// ADR-096: an inert operation (``SettingsRegistry/inertRecipeProperties``: Defringe until R1) is never
    /// reset; its stored values are carried, as Copy / Paste / Sync / Reset carry them (ADR-115 area review
    /// EF finding 12: a photo whose only non-default was Defringe got an "applied" step with no visible change).
    public func neutralDefaults() -> DevelopRecipe {
        let neutral = DevelopRecipe(
            sourceAssetID: sourceAssetID, providerConfig: providerConfig, exposure: .zero, acceptedArtifacts: acceptedArtifacts,
            graphVersion: graphVersion
        )
        return Self.carryingInertOperations(of: self, into: neutral)
    }

    /// The inert operations' values of `source` in `recipe` (``SettingsRegistry/inertRecipeProperties``).
    /// Every inert property must be listed here; `S22bDomainTests` fails when one is not.
    public static let carriedInertProperties: Set<String> = ["defringe"]

    static func carryingInertOperations(of source: DevelopRecipe, into recipe: DevelopRecipe) -> DevelopRecipe {
        let inert = SettingsRegistry.inertRecipeProperties
        var result = recipe
        if inert.contains("defringe") { result = result.with(defringe: source.defringe) }
        return result
    }

    /// True when every operation is already at its default (Reset to Defaults changes nothing).
    public var isNeutralDefaults: Bool {
        self == neutralDefaults()
    }
}
