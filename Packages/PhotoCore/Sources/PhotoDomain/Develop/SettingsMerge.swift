import Foundation

/// Why a destination photo was not changed by a develop batch (`commands.result` item
/// `reason`; S20 brief section 2.2 step 4). Tokens, never user text.
public enum SettingsSkipReason: String, Sendable, Hashable, CaseIterable, Codable {
    /// The destination's head recipe is not readable by this build's strict decoder (malformed
    /// bytes): rendering is blocked anyway (document 26), and nothing is merged into it.
    case destinationUnreadable
    /// The destination's head recipe has an operation, version or feature a newer build wrote.
    /// Its edit is kept exactly as it is.
    case destinationNeedsNewerBuild
    /// The same two cases for the source (then every item of the batch reports it).
    case sourceUnreadable
    case sourceNeedsNewerBuild
    /// None of the checked rows applies to this photo (for example RAW-only rows on a rendered file).
    case notApplicable
    /// The merged recipe would render the destination's existing operations differently under
    /// the newer graph (C20-11): never a silent upgrade.
    case needsProcessUpdate
    /// A destination that still has its import baseline needs its own decoder pinned by its own
    /// inspection (S05 D4-2), and the original could not be inspected (offline, missing, unsupported).
    case decoderUnresolved
    /// Reset: the photo has no recorded import baseline.
    case noBaseline
    /// Auto Tone (each photo): no Auto provider result for this photo (unavailable original, or
    /// the analysis failed).
    case autoUnavailable
    /// The batch was cancelled before this photo's chunk ran.
    case cancelled
    /// The photo changed after the command was issued (its head is not the one the batch froze,
    /// or the analysis was made on an older head): kept, reported, never overwritten.
    case changedSince
    /// The merged recipe failed the write-time self-consistency gate (a defect; nothing written).
    case encodingRejected
    /// Update to Current Process: a pending step needs a fact of the photo's original (ADR-101: its in-file lens
    /// data) and the original is unavailable (offline, missing, changed or unreadable). Nothing is changed.
    case processInputsUnavailable

    /// The report's text ("2 photos: needs a newer TruongRoom").
    public var text: String {
        switch self {
        case .destinationUnreadable: "its saved settings cannot be read"
        case .destinationNeedsNewerBuild: "its settings need a newer TruongRoom"
        case .sourceUnreadable: "the copied settings cannot be read"
        case .sourceNeedsNewerBuild: "the copied settings need a newer TruongRoom"
        case .notApplicable: "the chosen settings do not apply to this photo"
        case .needsProcessUpdate: "needs a process update first"
        case .decoderUnresolved: "the original is unavailable, so its RAW decoder cannot be recorded"
        case .noBaseline: "no import baseline is recorded"
        case .autoUnavailable: "Auto could not analyze this photo"
        case .cancelled: "cancelled"
        case .changedSince: "changed since the command; kept"
        case .encodingRejected: "the new settings were rejected; nothing was changed"
        case .processInputsUnavailable: "the original is unavailable, so its current process cannot be resolved"
        }
    }
}

/// A checked row that was not applied to one destination while others were (`rowID:reason`).
public struct SettingsItemNote: Sendable, Hashable, Codable, CustomStringConvertible {
    public let item: SettingsItemID
    /// A token: `unknownItem` (the row is not in this build's registry) or the row's own
    /// applicability reason (`rawOnly`, …).
    public let reason: String

    public init(item: SettingsItemID, reason: String) {
        self.item = item
        self.reason = reason
    }

    public static let unknownItem = "unknownItem"

    public var description: String { "\(item.rawValue):\(reason)" }
}

/// The result of merging a source's checked settings into one destination recipe.
public enum MergeOutcome: Sendable, Hashable {
    /// The destination with the applicable checked rows assigned. `providerConfig`,
    /// `acceptedArtifacts` and `sourceAssetID` are the destination's own.
    case merged(DevelopRecipe, notApplied: [SettingsItemNote])
    /// Every applicable checked field already had the source's value: no revision is created.
    case unchanged(notApplied: [SettingsItemNote])
    case skipped(SettingsSkipReason)
}

/// The pure merge of Copy / Paste / Sync / Reset (S20 brief section 2.2).
///
/// 1. Start from the destination's decoded head recipe.
/// 2. For each checked row, in registry order: a row that does not apply to this destination is
///    left at the destination's value and noted; otherwise every field of the row takes the
///    source's value (absolute assignment: a source at identity assigns identity). Unchecked
///    fields keep the destination's value (document 15 WF-07).
/// 3. A Transform that changed refits a crop whose Constrain is on, when the destination's source
///    size is known (S16b, ADR-067; ``SettingsMergeContext/geometrySource``).
/// 4. A result that carries an operation its graph version does not declare (Basic tone assigned
///    to a graph-1 photo) is written at the current graph: graph versions are additive (C-11), so
///    the upgrade never changes a pixel of what the destination already had.
/// 5. `unchanged` when the result equals the destination; `skipped(notApplicable)` when at
///    least one row was checked and none applied.
/// 6. A paste between graph versions follows the registry's graph rule (C20-11).
///
/// The caller re-encodes the result through `RecipeEncoder` and the write-time gate; an
/// unpinned destination that changes gets its own decoder pin from its own inspection.
/// The merge never reads or writes flags, ratings, labels, keywords, decoder pins or artifacts.
public enum SettingsMerge {
    public static func merge(
        destination: DevelopRecipe, source: DevelopRecipe, items: Set<SettingsItemID>, registry: SettingsRegistry = .current,
        destinationGrainSeed: UInt32? = nil, geometrySource: GeometrySourceSize? = nil
    ) -> MergeOutcome {
        guard registry.graphRule(source, destination) == .compatible else { return .skipped(.needsProcessUpdate) }
        let context = SettingsMergeContext(
            source: source, destination: destination, destinationGrainSeed: destinationGrainSeed, geometrySource: geometrySource
        )
        var result = destination
        var notes: [SettingsItemNote] = []
        var applicable = 0
        let known = registry.items
        let knownIDs = Set(known.map(\.id))
        for item in known where items.contains(item.id) {
            if let reason = item.applicability.reason(context) {
                notes.append(SettingsItemNote(item: item.id, reason: reason))
                continue
            }
            applicable += 1
            for field in item.fields { result = field.assign(source, result, context: context) }
        }
        // A row this build does not know (a clipboard or batch written by a newer build) is
        // reported, never dropped silently.
        for unknown in items.subtracting(knownIDs).sorted() {
            notes.append(SettingsItemNote(item: unknown, reason: SettingsItemNote.unknownItem))
        }
        // The merge may not touch what is never copied; a field closure that did is a defect, and
        // the destination is then left exactly as it is.
        guard result.sourceAssetID == destination.sourceAssetID, result.providerConfig == destination.providerConfig,
              result.acceptedArtifacts == destination.acceptedArtifacts
        else { return .skipped(.encodingRejected) }
        if applicable == 0, !items.isEmpty { return .skipped(.notApplicable) }
        // A copied or reset Transform refits a Constrain crop (S16b, ADR-067); so does a copied or
        // reset lens distortion (S17b, batch B1-H). Without the source size the crop is left as it is.
        if result.perspective != destination.perspective || LensGeometryRefit.warpChanged(from: destination.values.lens, to: result.values.lens) {
            result = result.with(crop: LensGeometryRefit.resolvedCrop(result.crop, values: result.values, source: geometrySource))
        }
        if result == destination { return .unchanged(notApplied: notes) }
        if result.operationKinds.contains(where: { GraphRegistry.entry(for: $0).firstGraphVersion > result.graphVersion }) {
            result = result.upgradedToCurrentGraph()
        }
        return .merged(result, notApplied: notes)
    }
}
