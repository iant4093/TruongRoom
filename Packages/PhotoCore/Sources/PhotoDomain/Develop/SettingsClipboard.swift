import Foundation

/// The develop batch commands of S20a (S20 brief section 2.3; ADR-051 item 1). The raw value is
/// both the `commands.kind` of each chunk and the `batches.kind` of the batch. Absolute
/// assignment (paste, sync, reset) and per-photo Auto are distinct commands with distinct
/// history labels (document 18 DV-12); relative changes are not in this slice (C20-7).
///
/// INT-2 (orchestrator decision 2026-10-03, rehearsal item 8): Library ⌘[ / ⌘] and Photo ▸ Flip
/// (S16, C16-7) are develop batches too, on this one batch path: each target's own head turned or
/// flipped relative to itself (`source.kind = "relative"`), one `edit` step per photo, one Library
/// undo entry. They are the only relative batch kinds; their raw values are S16's proposed
/// `LibraryTurn.batchKind` tokens.
public enum DevelopBatchKind: String, Sendable, Hashable, CaseIterable, Codable {
    /// ⌘⇧V: the settings clipboard onto the frozen targets.
    case paste = "develop.paste"
    /// ⌥⌘V: the previously active photo's saved settings onto the active photo.
    case pastePrevious = "develop.pastePrevious"
    /// ⌘⇧S: the active photo's saved settings onto the rest of the frozen selection.
    case sync = "develop.sync"
    /// ⌘⇧R / Reset Selected Settings…: each target's own import baseline.
    case reset = "develop.reset"
    /// Photo ▸ Develop Settings ▸ Reset to Defaults (S22b; ADR-049.3): each target's neutral recipe
    /// (the graph defaults of a new photo), whatever its import baseline holds (a sidecar's
    /// settings, a Lightroom photo's settings). The decoder pin is kept (ADR-061 item 3).
    case resetToDefaults = "develop.resetToDefaults"
    /// Auto Tone (each photo): recomputed per photo, never a copy of one photo's values.
    case autoTone = "develop.autoTone"
    /// Library ⌘[ / Photo ▸ Rotate Left on the frozen selection (S16 × S20a, INT-2).
    case rotateLeft = "develop.rotateLeft"
    /// Library ⌘] / Photo ▸ Rotate Right.
    case rotateRight = "develop.rotateRight"
    /// Photo ▸ Flip Horizontal in Library.
    case flipHorizontal = "develop.flipHorizontal"
    /// Photo ▸ Flip Vertical in Library.
    case flipVertical = "develop.flipVertical"
    /// S17b: Apply Lens Defaults / Apply Lens Rules / Re-apply a rule: each photo's own exact match
    /// or rule, resolved for that photo (never a copy of one photo's terms).
    case lensDefaults = "develop.lensDefaults"
    /// S17b: Update Lens Corrections to Current Database: each photo's own profile re-resolved.
    case lensUpdate = "develop.lensUpdate"
    /// ADR-083 item 3 (batch B1-H; amends ADR-073): the one step after an import — the lens part
    /// (each photo's rule or exact match, and Remove Chromatic Aberration on) and, with S18b, the
    /// camera part (the camera's default look) — one history step per photo, "Import Defaults",
    /// and one Library undo step. Reset returns to the state after this step (ADR-083 item 4).
    case importDefaults = "develop.importDefaults"
    /// S18b: Apply Camera Default to Selected: each photo's own camera default.
    case cameraDefaults = "develop.cameraDefaults"
    /// Photo ▸ Develop Settings ▸ Update to Current Process (ADR-100.1, ADR-101): each photo's recipe brought to
    /// the current process by ``CurrentProcess`` (its pending steps resolved for that photo), "Update to Current
    /// Process" in its history, one Library undo step.
    case updateProcess = "develop.updateProcess"

    /// `batches.field` of every develop batch (an open token, C19-1).
    public static let field = "settings"

    /// Kinds whose items are committed one by one as their analysis finishes; a cancelled or
    /// interrupted run leaves a batch with fewer items than targets ("applied to N of M").
    public var isStreamed: Bool {
        self == .autoTone || self == .lensDefaults || self == .lensUpdate || self == .importDefaults || self == .cameraDefaults || self == .updateProcess
    }

    /// The label of each photo's import-defaults step (history, Library undo, reports).
    public static let importDefaultsLabel = "Import Defaults"

    /// INT-2: the Library turn and flip kinds, which change each target relative to its own head
    /// (no source photo, no checklist).
    public var isRelative: Bool { relativeStep != nil }

    /// The crop step of a relative kind (its labels), or nil.
    public var relativeStep: CropStep? {
        switch self {
        case .rotateLeft: .rotateLeft
        case .rotateRight: .rotateRight
        case .flipHorizontal: .flipHorizontal
        case .flipVertical: .flipVertical
        case .paste, .pastePrevious, .sync, .reset, .resetToDefaults, .autoTone, .lensDefaults, .lensUpdate, .importDefaults, .cameraDefaults,
             .updateProcess: nil
        }
    }

    private var stepLabel: String { relativeStep?.label ?? "" }

    /// The label of each photo's own history step.
    public func eventLabel(count: Int, allItems: Bool) -> String {
        switch self {
        case .paste: "Paste Settings"
        case .pastePrevious: "Paste Settings from Previous"
        case .sync: "Sync Settings (batch of \(count))"
        case .reset: allItems ? "Reset" : "Reset Settings"
        case .resetToDefaults: "Reset to Defaults"
        case .autoTone: "Auto Tone"
        // S16's labels: "Rotate Left", or "Rotate Left (batch of 3)" (a develop step of each photo).
        case .rotateLeft, .rotateRight, .flipHorizontal, .flipVertical:
            count == 1 ? stepLabel : "\(stepLabel) (batch of \(count))"
        case .lensDefaults: "Lens Defaults"
        case .lensUpdate: "Update Lens Correction"
        case .importDefaults: Self.importDefaultsLabel
        case .cameraDefaults: CameraLookText.cameraDefaultLabel
        case .updateProcess: CurrentProcess.historyLabel
        }
    }

    /// The batch's label with its immutable count (document 15): Edit ▸ Undo in Library reads
    /// "Undo Sync Settings (50 Photos)".
    public func batchLabel(count: Int, allItems: Bool) -> String {
        let photos = MetadataLabels.photos(count)
        switch self {
        case .paste: return "Paste Settings (\(photos))"
        case .pastePrevious: return "Paste Settings from Previous (\(photos))"
        case .sync: return "Sync Settings (\(photos))"
        case .reset: return allItems ? "Reset (\(photos))" : "Reset Settings (\(photos))"
        case .resetToDefaults: return "Reset to Defaults (\(photos))"
        case .autoTone: return "Auto Tone (each of \(photos))"
        // S16: "Rotate Left (3 Photos)".
        case .rotateLeft, .rotateRight, .flipHorizontal, .flipVertical: return "\(stepLabel) (\(photos))"
        case .lensDefaults: return "Apply Lens Defaults (\(photos))"
        case .lensUpdate: return "Update Lens Corrections (\(photos))"
        case .importDefaults: return "Apply Import Defaults (\(photos))"
        case .cameraDefaults: return "Apply Camera Default (\(photos))"
        case .updateProcess: return "\(CurrentProcess.historyLabel) (\(photos))"
        }
    }

    /// The footer's progress verb: "Syncing 4,500 of 10,000".
    public var progressVerb: String {
        switch self {
        case .paste, .pastePrevious: "Pasting settings"
        case .sync: "Syncing"
        case .reset: "Resetting"
        case .resetToDefaults: "Resetting to defaults"
        case .autoTone: "Auto Tone"
        case .rotateLeft, .rotateRight: "Rotating"
        case .flipHorizontal, .flipVertical: "Flipping"
        case .lensDefaults: "Applying lens defaults"
        case .lensUpdate: "Updating lens corrections"
        case .importDefaults: "Applying import defaults"
        case .cameraDefaults: "Applying camera defaults"
        case .updateProcess: "Updating to the current process"
        }
    }

    /// The report's verb: "Sync finished: 47 applied, 2 skipped, 1 unchanged".
    public var reportName: String {
        switch self {
        case .paste, .pastePrevious: "Paste"
        case .sync: "Sync"
        case .reset: "Reset"
        case .resetToDefaults: "Reset to Defaults"
        case .autoTone: "Auto Tone"
        case .rotateLeft, .rotateRight: "Rotate"
        case .flipHorizontal, .flipVertical: "Flip"
        case .lensDefaults: "Lens Defaults"
        case .lensUpdate: "Lens Update"
        case .importDefaults: Self.importDefaultsLabel
        case .cameraDefaults: "Camera Default"
        case .updateProcess: CurrentProcess.historyLabel
        }
    }
}

/// The frozen source of a copy, paste or sync: one immutable revision of one photo.
public struct SettingsSource: Sendable, Hashable {
    public let variantID: VariantID
    public let revisionID: RevisionID
    public let recipeHash: SHA256Digest
    public let recipe: DevelopRecipe
    /// The photo's file name, for menu titles only (never stored in the catalog or a ledger).
    public let displayName: String?

    public init(variantID: VariantID, revisionID: RevisionID, recipeHash: SHA256Digest, recipe: DevelopRecipe, displayName: String?) {
        self.variantID = variantID
        self.revisionID = revisionID
        self.recipeHash = recipeHash
        self.recipe = recipe
        self.displayName = displayName
    }
}

/// The settings clipboard (⌘⇧C): a frozen source revision and the checked rows. It lives in
/// memory for one catalog session; it is never catalog data and never the system pasteboard.
public struct SettingsClipboard: Sendable, Hashable {
    public let source: SettingsSource
    public let items: Set<SettingsItemID>

    public init(source: SettingsSource, items: Set<SettingsItemID>) {
        self.source = source
        self.items = items
    }

    /// "Paste Settings (12 settings from IMG_0042.CR3)".
    public var menuTitle: String {
        let count = items.count == 1 ? "1 setting" : "\(items.count) settings"
        guard let name = source.displayName, !name.isEmpty else { return "Paste Settings (\(count))" }
        return "Paste Settings (\(count) from \(name))"
    }
}

/// What the checklist remembers between uses (a UI preference per catalog, never catalog data;
/// ADR-051 item 5). `known` lists the rows that existed when it was saved, so a row that
/// arrives with a later build takes its default instead of appearing unchecked.
public struct SettingsChecklistMemory: Sendable, Hashable, Codable {
    public let checked: [SettingsItemID]
    public let known: [SettingsItemID]

    public init(checked: [SettingsItemID], known: [SettingsItemID]) {
        self.checked = checked
        self.known = known
    }
}

/// The state of the Copy / Synchronize / Reset checklist: checked rows over the running
/// build's registry, group tri-states, Check All / Check None.
public struct SettingsChecklist: Sendable {
    public enum GroupState: String, Sendable, Hashable {
        case on, off, mixed
    }

    public let registry: SettingsRegistry
    public private(set) var checked: Set<SettingsItemID>

    /// Defaults (everything except Crop), overlaid with what was remembered for rows that
    /// existed then. Remembered rows this build does not have are ignored.
    public init(registry: SettingsRegistry = .current, remembered: SettingsChecklistMemory? = nil) {
        self.registry = registry
        var checked = registry.defaultItemIDs
        if let remembered {
            let known = Set(remembered.known)
            let wasChecked = Set(remembered.checked)
            for id in registry.allItemIDs where known.contains(id) {
                if wasChecked.contains(id) { checked.insert(id) } else { checked.remove(id) }
            }
        }
        self.checked = checked
    }

    public var memory: SettingsChecklistMemory {
        SettingsChecklistMemory(checked: checked.sorted(), known: registry.allItemIDs.sorted())
    }

    public func isChecked(_ id: SettingsItemID) -> Bool { checked.contains(id) }

    public mutating func set(_ id: SettingsItemID, checked isChecked: Bool) {
        guard registry.item(id) != nil else { return }
        if isChecked { checked.insert(id) } else { checked.remove(id) }
    }

    public mutating func toggle(_ id: SettingsItemID) {
        set(id, checked: !checked.contains(id))
    }

    public func state(of group: SettingsGroupID) -> GroupState {
        let rows = registry.groups.first { $0.id == group }?.items ?? []
        let count = rows.filter { checked.contains($0.id) }.count
        if count == 0 { return .off }
        return count == rows.count ? .on : .mixed
    }

    /// A click on a group's checkbox: a fully checked group is cleared, anything else is checked.
    public mutating func toggle(group: SettingsGroupID) {
        let turnOn = state(of: group) != .on
        for row in registry.groups.first(where: { $0.id == group })?.items ?? [] { set(row.id, checked: turnOn) }
    }

    public mutating func checkAll() { checked = registry.allItemIDs }
    public mutating func checkNone() { checked = [] }

    /// "3 of 12 settings".
    public var summary: String {
        let total = registry.allItemIDs.count
        return "\(checked.count) of \(total) setting\(total == 1 ? "" : "s")"
    }
}
