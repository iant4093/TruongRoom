import Foundation

// S04b: rendering the pinned RAW decoder, and the explicit decoder upgrade (D4-2, WF-05;
// documents 15, 26, 31). A recipe pins the decoder that resolved at its first edit. It renders
// with that decoder whenever the provider still offers it for the file; when the provider no
// longer offers it the photo shows an honest state and an explicit "Update to Apple RAW
// decoder N…" command, which writes a new revision with the new pin (one history step,
// undoable). There is never a silent re-render with another decoder, and no older revision is
// ever rewritten. A never-edited (unpinned) photo resolves the current default at render time.

/// How a recipe's provider configuration selects the decoder for one file, from the provider's
/// own answer for that file (its offered versions and default). Pure: the one rule every render
/// path (preview, 100 %, histogram, preview builds, export) resolves through.
public enum DecoderSelection: Sendable, Hashable {
    /// Unpinned, or pinned to the provider's current default: the default inspection and
    /// configuration are used unchanged (their bytes and hashes are the ones before S04b).
    case providerDefault(version: String)
    /// Pinned to a version the provider still offers that is not the default: decode with it
    /// (`decoderVersion` set first, its read-back verified).
    case pinned(version: String)
    /// Pinned to a version the provider does not offer for this file (or to another provider):
    /// not rendered; the upgrade command is offered.
    case unavailable(version: String)

    /// The rule. `providerID`/`version`: the recipe's pin (nil when unpinned).
    public static func resolve(pinnedProviderID providerID: String?, pinnedVersion version: String?, inspection: RawInspection)
        -> DecoderSelection {
        guard let version else { return .providerDefault(version: inspection.defaultDecoderVersion) }
        guard providerID == nil || providerID == inspection.providerID, inspection.supportedDecoderVersions.contains(version) else {
            return .unavailable(version: version)
        }
        return version == inspection.defaultDecoderVersion ? .providerDefault(version: version) : .pinned(version: version)
    }

    /// The same rule for a recipe's provider configuration.
    public static func resolve(_ providerConfig: RecipeProviderConfig?, inspection: RawInspection) -> DecoderSelection {
        guard let providerConfig, providerConfig.isPinned else {
            return .providerDefault(version: inspection.defaultDecoderVersion)
        }
        return resolve(pinnedProviderID: providerConfig.providerID, pinnedVersion: providerConfig.decoderVersion ?? "",
                       inspection: inspection)
    }

    public var version: String {
        switch self {
        case .providerDefault(let version), .pinned(let version), .unavailable(let version): version
        }
    }

    public var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }

    /// Whether a recipe with `providerConfig` would render with another decoder than the one
    /// `inspection` resolved (its configuration's version, or its unavailable pin): Develop then
    /// re-opens the photo (a decoder upgrade, its undo or redo) instead of rendering the new recipe
    /// with the old decoder. A first edit that pins the default it was rendered with is not a change.
    public static func rendersDifferently(_ providerConfig: RecipeProviderConfig?, than inspection: SourceInspection) -> Bool {
        guard inspection.inspection.decodability.isDecodable else { return false }
        let wanted = resolve(providerConfig, inspection: inspection.inspection)
        if case .unavailable(let version) = wanted { return inspection.unavailableDecoder != version }
        return inspection.unavailableDecoder != nil || inspection.config?.decoderVersion != wanted.version
    }
}

/// Whether a photo's pinned decoder can be updated to the provider's current default, and to
/// which version (Develop's command and the Library batch plan from it).
public struct DecoderUpgradeCandidate: Sendable, Hashable {
    public let providerID: String
    /// The recipe's pinned version.
    public let pinnedVersion: String
    /// The provider's current default for the file (the version the upgrade pins).
    public let targetVersion: String
    /// The pinned version is no longer offered: the photo is not rendered until it is updated.
    public let pinnedUnavailable: Bool

    public init(providerID: String, pinnedVersion: String, targetVersion: String, pinnedUnavailable: Bool) {
        self.providerID = providerID
        self.pinnedVersion = pinnedVersion
        self.targetVersion = targetVersion
        self.pinnedUnavailable = pinnedUnavailable
    }

    /// Nil when the recipe is unpinned (it already follows the default), already pinned to the
    /// default, or the file cannot be decoded at all (nothing to update to).
    public static func make(_ providerConfig: RecipeProviderConfig?, inspection: RawInspection) -> DecoderUpgradeCandidate? {
        guard let providerConfig, providerConfig.isPinned, let pinned = providerConfig.decoderVersion,
              inspection.decodability.isDecodable, inspection.supportedDecoderVersions.contains(inspection.defaultDecoderVersion)
        else { return nil }
        let selection = DecoderSelection.resolve(providerConfig, inspection: inspection)
        if case .providerDefault = selection { return nil }
        return DecoderUpgradeCandidate(
            providerID: inspection.providerID, pinnedVersion: pinned, targetVersion: inspection.defaultDecoderVersion,
            pinnedUnavailable: selection.isUnavailable
        )
    }
}

extension DevelopRecipe {
    /// S04b: the same recipe (every operation value, accepted artifacts and graph version) with
    /// its decoder pin **replaced** (``pinning(providerID:decoderVersion:)`` keeps an existing
    /// pin). Only the upgrade command uses it; the result is written as a new revision.
    public func repinned(providerID: String, decoderVersion: String) -> DevelopRecipe {
        DevelopRecipe(
            sourceAssetID: sourceAssetID,
            providerConfig: .pinned(
                kind: providerConfig.kind, providerID: providerID, decoderVersion: decoderVersion,
                builtInLensCorrection: providerConfig.builtInLensCorrection
            ),
            exposure: exposure, acceptedArtifacts: acceptedArtifacts, graphVersion: graphVersion
        ).with(values: values)
    }

    /// S04b: whether `other` equals this recipe except for its provider configuration (the
    /// store's invariant of a decoder upgrade: nothing but the pin changes).
    public func differsOnlyInProviderConfig(from other: DevelopRecipe) -> Bool {
        sourceAssetID == other.sourceAssetID && values == other.values && acceptedArtifacts == other.acceptedArtifacts
            && graphVersion == other.graphVersion
    }
}

/// The texts of the pinned-decoder states and the upgrade command (document 33: name the step,
/// say what changes; never "AI").
public enum DecoderUpgradeText {
    /// `batches.field` and `batches.value` of a decoder upgrade: every target is updated to its
    /// file's current default decoder.
    public static let batchField = "decoderVersion"
    public static let batchValue = "providerDefault"

    /// "Edited with Apple RAW decoder 8, which this macOS no longer offers".
    public static func unavailable(_ version: String, osVersion: String = "this macOS") -> String {
        "Edited with Apple RAW decoder \(version), which \(osVersion) no longer offers"
    }

    /// The command: "Update to Apple RAW decoder 9…".
    public static func command(_ target: String) -> String {
        "Update to Apple RAW decoder \(target)…"
    }

    /// The Library batch command (each photo gets its own file's current default).
    public static let libraryCommand = "Update to Current Apple RAW Decoder…"

    /// The note before the update (the confirmation) and after it (Develop's note).
    public static func lookMayChange(from: String, to: String) -> String {
        "The photo was edited with Apple RAW decoder \(from). Updating to decoder \(to) re-renders it with the newer decoder: "
            + "colors, detail and noise may look different, and your adjustments may need a touch-up. Edit ▸ Undo restores decoder \(from)."
    }

    public static func updated(from: String, to: String, fromOffered: Bool) -> String {
        "Updated from Apple RAW decoder \(from) to \(to): the look may have changed (before: decoder \(from); after: decoder \(to)). "
            + (fromOffered ? "Edit ▸ Undo restores decoder \(from)." : "Undo returns to decoder \(from), which this Mac no longer offers.")
    }

    /// The history step of one photo: "Update to Apple RAW decoder 9 (from 8)".
    public static func historyLabel(from: String, to: String) -> String {
        "Update to Apple RAW decoder \(to) (from \(from))"
    }

    /// The batch and Edit ▸ Undo title: "Update to Apple RAW Decoder 9 (1 Photo)" when every
    /// target goes to one version, else "Update to Current Apple RAW Decoder (3 Photos)".
    public static func batchLabel(targets: [String], count: Int) -> String {
        let photos = MetadataLabels.photos(count)
        let distinct = Set(targets)
        if distinct.count == 1, let only = distinct.first { return "Update to Apple RAW Decoder \(only) (\(photos))" }
        return "Update to Current Apple RAW Decoder (\(photos))"
    }

    /// Develop's "the pinned decoder still renders, a newer default exists" note.
    public static func pinnedOlder(pinned: String, current: String) -> String {
        "Rendered with Apple RAW decoder \(pinned), which this photo's edits use; decoder \(current) is the current default"
    }
}

/// Test-only simulation of a different OS decoder offer (UI-test guard only; never in a normal
/// launch): it makes the provider report another default and withdraw versions, so a real-use
/// run can show what an OS update that changes a camera's default decoder does. A real OS update
/// is not simulated beyond the offered list and the default: decoding itself is Apple's.
public struct DecoderOfferSimulation: Sendable, Hashable {
    /// The default to report when the file offers it; nil keeps the provider's.
    public let defaultVersion: String?
    /// Versions reported as not offered (and refused for decoding).
    public let withdrawn: Set<String>

    public init(defaultVersion: String?, withdrawn: Set<String>) {
        self.defaultVersion = defaultVersion
        self.withdrawn = withdrawn
    }

    /// `"default=9;withdraw=8,7"` (either part optional). Nil for an empty or malformed value.
    public init?(argument: String) {
        var defaultVersion: String?
        var withdrawn: Set<String> = []
        for part in argument.split(separator: ";", omittingEmptySubsequences: true) {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, !pair[1].isEmpty else { return nil }
            switch pair[0] {
            case "default": defaultVersion = pair[1]
            case "withdraw": withdrawn = Set(pair[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            default: return nil
            }
        }
        guard defaultVersion != nil || !withdrawn.isEmpty else { return nil }
        self.init(defaultVersion: defaultVersion, withdrawn: withdrawn)
    }

    /// The offered list and default reported for a file whose provider offers `offered` with
    /// default `providerDefault`: the withdrawn versions removed; the simulated default when it
    /// is still offered, else the provider's when it is, else the highest remaining version.
    /// Nil default when nothing remains.
    public func apply(offered: [String], providerDefault: String) -> (offered: [String], defaultVersion: String?) {
        let remaining = offered.filter { !withdrawn.contains($0) }
        if let defaultVersion, remaining.contains(defaultVersion) { return (remaining, defaultVersion) }
        if remaining.contains(providerDefault) { return (remaining, providerDefault) }
        return (remaining, remaining.max { $0.localizedStandardCompare($1) == .orderedAscending })
    }

    public var description: String {
        "default=\(defaultVersion ?? "-");withdraw=\(withdrawn.sorted().joined(separator: ","))"
    }
}
