import Foundation

// S22c: New Preset… / Update with Current Settings (the settings checklist) and Export Preset…
// (the Lightroom-format writer's report). S22 brief section 10; documents 12 and 32; ADR-049.5,
// ADR-054.1, ADR-059.

// MARK: Settings checklist

/// One row of the New Preset / Update with Current Settings checklist.
///
/// The checklist is the S20a settings-group registry (``SettingsRegistry``): a row is a
/// ``SettingsItemID`` that names field paths `operationID.paramKey`. As in S20a, no row exists
/// for an operation the build does not have (document 02: no placeholder controls).
public struct PresetChecklistItem: Sendable, Hashable, Identifiable {
    /// A printable ASCII token (`basicTone.exposure`), stable across builds.
    public let id: String
    /// "Exposure".
    public let title: String
    /// The Lightroom-order group the row belongs to ("Basic Tone").
    public let groupTitle: String
    /// The registry field paths the row stands for (`exposure.ev`).
    public let fieldPaths: [String]
    public let defaultChecked: Bool

    public init(id: String, title: String, groupTitle: String, fieldPaths: [String], defaultChecked: Bool) {
        self.id = id
        self.title = title
        self.groupTitle = groupTitle
        self.fieldPaths = fieldPaths
        self.defaultChecked = defaultChecked
    }

    /// The operations the row's field paths belong to (`exposure`).
    public var operations: Set<String> {
        Set(fieldPaths.compactMap { path in path.split(separator: ".", maxSplits: 1).first.map(String.init) })
    }
}

/// Where the preset dialogs get their checklist and how they read the checked settings of a
/// recipe. The settings-group registry is the source in the app; tests use a double.
public protocol PresetSettingsChecklistSource: Sendable {
    /// The rows, in Lightroom's order, for operations this build has.
    var items: [PresetChecklistItem] { get }
    /// The checked rows' settings of `recipe` as native values. A checked setting at its default
    /// is still a setting (absolute assignment: applying the preset sets that value), so an
    /// Exposure of 0.00 is stored when Exposure is checked.
    func settings(of recipe: DevelopRecipe, checked: Set<String>) -> PresetRecipeDelta
}

/// The checklist of this build (INT-3): the rows of the settings-group registry whose every field
/// has a setting a native preset can store (``PresetFieldTable/storable``). That is every row
/// except Crop: Lightroom's New Develop Preset has no crop either, and a preset crop is import-only
/// (its mapping is unverified, E-XMP-CROP). Every row is checked by default except Transform, which
/// an export cannot write yet (E-PERSP). Row IDs are the registry's, so remembered choices keep
/// their meaning.
public struct CurrentBuildPresetChecklist: PresetSettingsChecklistSource {
    public static let exposureItemID = SettingsItemID.exposure.rawValue

    public let registry: SettingsRegistry

    public init(registry: SettingsRegistry = .current) {
        self.registry = registry
    }

    /// The storable preset fields of a registry row, in table order (empty: the row is not offered).
    /// A field with preset fields of which none is storable (Crop: import only) keeps the row out. A
    /// field with no preset field at all is metadata that a preset never carries (batch B1-H: the lens
    /// profile assignment — name, file and digest; decided work A, ADR-031), so it is skipped and the
    /// row's other fields (Enable Profile Corrections and the amounts) are still offered.
    static func presetFields(of item: SettingsItem) -> [PresetField] {
        var fields: [PresetField] = []
        for field in item.fields {
            let all = PresetFieldTable.fields(of: field.path)
            if all.isEmpty { continue }
            let stored = all.filter(\.storable)
            guard !stored.isEmpty else { return [] }
            fields += stored
        }
        return fields
    }

    public var items: [PresetChecklistItem] {
        registry.groups.flatMap { group in
            group.items.filter { !Self.presetFields(of: $0).isEmpty }.map { item in
                PresetChecklistItem(
                    id: item.id.rawValue, title: item.title, groupTitle: group.title, fieldPaths: item.fields.map(\.path.description),
                    // Checked by default when an export can write every setting of the row (the Transform
                    // cannot yet: E-PERSP), so a default preset exports completely.
                    defaultChecked: item.defaultChecked && Self.presetFields(of: item).allSatisfy(\.exportable)
                )
            }
        }
    }

    public func settings(of recipe: DevelopRecipe, checked: Set<String>) -> PresetRecipeDelta {
        let values = recipe.values
        var settings: [String: PresetSettingValue] = [:]
        for item in registry.items where checked.contains(item.id.rawValue) {
            for field in Self.presetFields(of: item) { settings[field.path] = field.value(in: values) }
        }
        return PresetRecipeDelta(settings: settings)
    }
}

// MARK: Export

/// Export Preset…: the default writes every setting or nothing; "Export supported settings only"
/// is the user's explicit choice after seeing what is left out (document 32).
public enum PresetExportMode: String, Sendable, Hashable, Codable, CaseIterable {
    case full
    case supportedOnly
}

/// One Camera Raw field written to an exported file.
public struct PresetExportField: Sendable, Hashable, Identifiable {
    /// The field-table row (`FT-037`).
    public let rowID: String
    /// The Camera Raw local name (`Exposure2012`).
    public let name: String
    /// The value as written; for a curve, its points joined by "; ".
    public let lexical: String
    /// The TruongRoom setting it came from ("Exposure").
    public let setting: String

    public init(rowID: String, name: String, lexical: String, setting: String) {
        self.rowID = rowID
        self.name = name
        self.lexical = lexical
        self.setting = setting
    }

    public var id: String { rowID }
}

/// One setting of a preset that an export cannot write, and why (a fixed phrase).
public struct PresetExportOmission: Sendable, Hashable, Identifiable {
    /// "Exposure", or the field path of a setting this build does not know.
    public let setting: String
    public let path: String
    public let reason: String

    public init(setting: String, path: String, reason: String) {
        self.setting = setting
        self.path = path
        self.reason = reason
    }

    public var id: String { path }
}

/// What an export wrote, left out or kept (shown in the export report sheet).
public struct PresetExportReport: Sendable, Hashable {
    public let presetID: PresetID
    public let mode: PresetExportMode
    /// The file is the preset's imported bytes, unchanged (an unmodified imported preset).
    public let verbatim: Bool
    public let written: [PresetExportField]
    public let omitted: [PresetExportOmission]
    /// Fixed sentences (for example that a renamed imported preset keeps the name stored in it).
    public let notes: [String]

    public init(
        presetID: PresetID, mode: PresetExportMode, verbatim: Bool, written: [PresetExportField], omitted: [PresetExportOmission],
        notes: [String]
    ) {
        self.presetID = presetID
        self.mode = mode
        self.verbatim = verbatim
        self.written = written
        self.omitted = omitted
        self.notes = notes
    }

    /// The default export would leave settings out, so it is refused.
    public var blocksFullExport: Bool { !verbatim && !omitted.isEmpty }

    /// "Exported 1 setting · 2 left out" / "Exported the original imported file unchanged".
    public var headline: String {
        if verbatim { return "Exported the original imported file unchanged" }
        var parts = [written.count == 1 ? "Exported 1 setting" : "Exported \(written.count) settings"]
        if !omitted.isEmpty { parts.append(omitted.count == 1 ? "1 setting left out" : "\(omitted.count) settings left out") }
        return parts.joined(separator: " · ")
    }
}
