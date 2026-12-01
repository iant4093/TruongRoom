import Foundation

// The settings-group registry of Copy / Paste / Sync / Reset (S20 brief section 2.1; ADR-051
// item 5; documents 15 WF-07 and 18). The unit of copying is a **field path**
// `(operationID, paramKey)`; a checklist row (an *item*) names one or more field paths; rows
// are grouped as Lightroom groups them. The registry is a table keyed by operation: each
// operator slice adds one ``OperationSettings`` entry (`SettingsGroups+Operators.swift`; the
// "How to add an operator" checklist on ``GraphRegistry``), and the dialog, the merge, the
// preset checklist (S22c) and the verifier follow from the table. There is **no** checkable row
// for an operation that does not exist in the running build (document 02: no placeholder
// controls; C20-10); an operation that Lightroom's checklist and our Develop panel show but this
// build cannot render (Dehaze) is listed as a visibly disabled row with its reason.
//
// Never copied and never listed (S20 brief 2.1): `providerConfig` (every photo keeps or
// acquires its own decoder pin), `acceptedArtifacts` and mask roots (asset-specific),
// `sourceAssetID`, and flags, ratings, labels and keywords (separate Library commands).

/// `(operationID, paramKey)`: one parameter of one operation, e.g. `exposure.ev`.
public struct SettingsFieldPath: Sendable, Hashable, Codable, CustomStringConvertible {
    public let operationID: String
    public let paramKey: String

    public init(operationID: String, paramKey: String) {
        self.operationID = operationID
        self.paramKey = paramKey
    }

    public var description: String { "\(operationID).\(paramKey)" }
}

/// A checklist row's stable identity (`basicTone.exposure`): a printable ASCII token of
/// 1…64 bytes. It is stored in command intents, the batch row and the remembered checklist.
public struct SettingsItemID: RawRepresentable, Sendable, Hashable, Codable, Comparable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    /// 1…64 printable ASCII bytes without spaces.
    public var isValidToken: Bool {
        let bytes = Array(rawValue.utf8)
        return !bytes.isEmpty && bytes.count <= 64 && bytes.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    public static func < (lhs: SettingsItemID, rhs: SettingsItemID) -> Bool { lhs.rawValue < rhs.rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// OP-EXPOSURE-1 (S04).
    public static let exposure = SettingsItemID("basicTone.exposure")
}

/// The checklist groups in the order of Lightroom Classic's Copy Settings / Synchronize Settings
/// checklist (recalled, not verified against Lightroom; the keymap/reference pass verifies it).
/// Like Lightroom, Clarity, Texture and Dehaze are top-level rows of their own (a group with one
/// row is shown as one checkbox), Color holds Saturation, Vibrance and Color Adjustments, and
/// Sharpening and Noise Reduction are separate groups. A group is listed only when a registered
/// operation contributes a row to it (or an unavailable row is declared for it).
public enum SettingsGroupID: String, Sendable, Hashable, CaseIterable, Codable {
    case treatmentProfile
    case whiteBalance
    case basicTone
    case toneCurve
    case clarity
    case texture
    case dehaze
    case color
    case colorGrading
    case sharpening
    case noiseReduction
    case lensCorrections
    case transform
    case effects
    case crop

    public var title: String {
        switch self {
        case .treatmentProfile: "Treatment & Profile"
        case .whiteBalance: "White Balance"
        case .basicTone: "Basic Tone"
        case .toneCurve: "Tone Curve"
        case .clarity: "Clarity"
        case .texture: "Texture"
        case .dehaze: "Dehaze"
        case .color: "Color"
        case .colorGrading: "Color Grading"
        case .sharpening: "Sharpening"
        case .noiseReduction: "Noise Reduction"
        case .lensCorrections: "Lens Corrections"
        case .transform: "Transform"
        case .effects: "Effects"
        case .crop: "Crop"
        }
    }
}

/// A field's value in a recipe, for reports and comparisons (the merge itself assigns through
/// the field's `assign` closure and never goes through this text).
public enum SettingsFieldValue: Sendable, Hashable, CustomStringConvertible {
    /// A quantized number stored as an integer count of `scale`-ths (`37` of 100 → 0.37).
    case quantized(Int, scale: Int)
    case integer(Int)
    case token(String)

    public var description: String {
        switch self {
        case .quantized(let value, let scale): "\(value)/\(scale)"
        case .integer(let value): "\(value)"
        case .token(let value): value
        }
    }
}

/// One copyable parameter and how it is read from, and assigned into, a typed recipe.
public struct SettingsField: Sendable {
    public let path: SettingsFieldPath
    public let read: @Sendable (DevelopRecipe) -> SettingsFieldValue
    /// The destination with this field taken from the source: **absolute assignment** (a source
    /// at identity assigns identity; document 18 DV-12). Nothing else of the destination changes.
    /// The context carries what a field needs beyond the two recipes (the destination's grain
    /// seed, its source size for a Transform refit).
    let assignInContext: @Sendable (_ source: DevelopRecipe, _ destination: DevelopRecipe, _ context: SettingsMergeContext) -> DevelopRecipe

    public init(
        path: SettingsFieldPath, read: @escaping @Sendable (DevelopRecipe) -> SettingsFieldValue,
        assign: @escaping @Sendable (_ source: DevelopRecipe, _ destination: DevelopRecipe) -> DevelopRecipe
    ) {
        self.path = path
        self.read = read
        assignInContext = { source, destination, _ in assign(source, destination) }
    }

    /// A field whose assignment needs the merge context (grain: the destination's own seed).
    public init(
        path: SettingsFieldPath, read: @escaping @Sendable (DevelopRecipe) -> SettingsFieldValue,
        assignInContext: @escaping @Sendable (_ source: DevelopRecipe, _ destination: DevelopRecipe, _ context: SettingsMergeContext) -> DevelopRecipe
    ) {
        self.path = path
        self.read = read
        self.assignInContext = assignInContext
    }

    /// The destination with this field taken from the source, in a context of kinds only.
    public func assign(_ source: DevelopRecipe, _ destination: DevelopRecipe) -> DevelopRecipe {
        assignInContext(source, destination, SettingsMergeContext(source: source, destination: destination))
    }

    public func assign(_ source: DevelopRecipe, _ destination: DevelopRecipe, context: SettingsMergeContext) -> DevelopRecipe {
        assignInContext(source, destination, context)
    }
}

/// What a merge knows about the two photos besides the field values.
public struct SettingsMergeContext: Sendable, Hashable {
    /// `providerConfig.kind` of the source and the destination (`cameraRaw`, or `renderedFile`
    /// for a JPEG/HEIC/TIFF/PNG source, S19d-1).
    public let sourceKind: String
    public let destinationKind: String
    /// The two recipes, when the merge has them (rules that look at a value, such as the
    /// Luminance noise-reduction decoder rule, use them; nil in a context of kinds only).
    public let source: DevelopRecipe?
    public let destination: DevelopRecipe?
    /// The seed a new grain operation on the destination stores (`GrainSeed.newOperation(for:)`):
    /// grain copied onto a photo that has none takes it, never the source's. Nil (a caller that does
    /// not know the variant): the same fixed seed (ADR-103: one seed for every new operation).
    public let destinationGrainSeed: UInt32?
    /// The destination's oriented source size, when known: a copied Transform refits a crop
    /// whose Constrain is on (S16b, ADR-067). Nil: the crop is left as it is (phase 2 wires it).
    public let geometrySource: GeometrySourceSize?

    public init(sourceKind: String, destinationKind: String) {
        self.sourceKind = sourceKind
        self.destinationKind = destinationKind
        source = nil
        destination = nil
        destinationGrainSeed = nil
        geometrySource = nil
    }

    public init(source: DevelopRecipe, destination: DevelopRecipe, destinationGrainSeed: UInt32? = nil, geometrySource: GeometrySourceSize? = nil) {
        sourceKind = source.providerConfig.kind
        destinationKind = destination.providerConfig.kind
        self.source = source
        self.destination = destination
        self.destinationGrainSeed = destinationGrainSeed
        self.geometrySource = geometrySource
    }

    /// The destination is a rendered file (JPEG, HEIC, TIFF, PNG): it has no RAW decoder, so
    /// kelvin white balance and provider noise reduction cannot apply (ADR-047, C19-15).
    public var destinationIsRendered: Bool {
        destination?.providerConfig.isRendered ?? (destinationKind == RecipeProviderConfig.renderedKind)
    }
}

/// Whether a row can be applied to a given destination.
public enum SettingsApplicability: Sendable {
    case always
    /// Returns the reason token (1…64 printable ASCII bytes, e.g. `rawOnly`) when the row does
    /// not apply to this destination; nil when it applies.
    case rule(@Sendable (SettingsMergeContext) -> String?)

    public func reason(_ context: SettingsMergeContext) -> String? {
        switch self {
        case .always: nil
        case .rule(let rule): rule(context)
        }
    }
}

/// One checklist row.
public struct SettingsItem: Sendable, Identifiable {
    public let id: SettingsItemID
    public let group: SettingsGroupID
    public let title: String
    public let fields: [SettingsField]
    /// Checked by default (ADR-051 item 5: everything except Crop).
    public let defaultChecked: Bool
    public let applicability: SettingsApplicability

    public init(
        id: SettingsItemID, group: SettingsGroupID, title: String, fields: [SettingsField], defaultChecked: Bool = true,
        applicability: SettingsApplicability = .always
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.fields = fields
        self.defaultChecked = defaultChecked
        self.applicability = applicability
    }
}

/// One operation's entry in the registry table: its rows, and the ``DevelopRecipe`` stored
/// properties that hold its parameters (the completeness test requires every stored property of
/// a recipe to be claimed by an entry or to be in ``SettingsRegistry/neverCopiedRecipeProperties``).
public struct OperationSettings: Sendable {
    public let operationID: String
    public let recipeProperties: [String]
    public let items: [SettingsItem]

    public init(operationID: String, recipeProperties: [String], items: [SettingsItem]) {
        self.operationID = operationID
        self.recipeProperties = recipeProperties
        self.items = items
    }

    /// OP-EXPOSURE-1: one row, "Exposure", in Basic Tone.
    public static let exposure = OperationSettings(
        operationID: ExposureValue.operationID, recipeProperties: ["exposure"],
        items: [
            SettingsItem(
                id: .exposure, group: .basicTone, title: "Exposure",
                fields: [
                    SettingsField(
                        path: SettingsFieldPath(operationID: ExposureValue.operationID, paramKey: "ev"),
                        read: { .quantized($0.exposure.hundredths, scale: 100) },
                        assign: { source, destination in destination.with(exposure: source.exposure) }
                    ),
                ]
            ),
        ]
    )
}

/// A group as the checklist shows it.
public struct SettingsGroup: Sendable, Identifiable {
    public let id: SettingsGroupID
    public let items: [SettingsItem]
    /// Rows Lightroom's checklist has whose operation this build does not render: shown
    /// visibly disabled with their reason, never checkable, never copied (UI honesty; the same
    /// row is disabled in the Develop panel).
    public let unavailable: [SettingsUnavailableRow]

    public init(id: SettingsGroupID, items: [SettingsItem], unavailable: [SettingsUnavailableRow] = []) {
        self.id = id
        self.items = items
        self.unavailable = unavailable
    }

    public var title: String { id.title }

    /// A group of one row (Clarity, Texture, Tone Curve, Treatment…): the checklist shows a single
    /// checkbox with the row's title, as Lightroom does.
    public var isSingleRow: Bool { items.count + unavailable.count == 1 }
}

/// A checklist row shown disabled: the operation exists in Lightroom's checklist and in the
/// Develop panel, but this build cannot render it. (Dehaze was the only one until ADR-130 made it
/// available; no row is declared unavailable in this build.)
public struct SettingsUnavailableRow: Sendable, Hashable, Identifiable {
    public let id: SettingsItemID
    public let group: SettingsGroupID
    public let title: String
    public let reason: String

    public init(id: SettingsItemID, group: SettingsGroupID, title: String, reason: String) {
        self.id = id
        self.group = group
        self.title = title
        self.reason = reason
    }
}

/// What a paste between two graph versions may do (S20 brief 2.2 step 5, C20-11; WF-05).
public enum SettingsGraphDecision: Sendable, Hashable {
    /// Same graph, or an additive upgrade under which every destination operation renders
    /// identically: the merge proceeds.
    case compatible
    /// The destination would silently change its rendering: `skipped: needs process update`.
    case needsProcessUpdate
}

/// The registry: a table of ``OperationSettings`` keyed by operation ID.
public struct SettingsRegistry: Sendable {
    /// `DevelopRecipe` stored properties that are never copied between photos. The graph version
    /// is the merge's own decision (``SettingsMerge``: the destination's, or the current graph when
    /// the result needs it), never the source's.
    public static let neverCopiedRecipeProperties: Set<String> = ["sourceAssetID", "providerConfig", "acceptedArtifacts", "graphVersion"]

    public let operations: [OperationSettings]
    /// Rows shown disabled (``SettingsUnavailableRow``); never part of ``items`` or a merge.
    public let unavailableRows: [SettingsUnavailableRow]
    /// Decides a paste between graph versions. Graph versions 1…3 are additive (C-11: an absent
    /// operation has no node and the shared operations keep their order), so the default is
    /// always `compatible`; a future non-additive graph supplies its rule here.
    public let graphRule: @Sendable (_ source: DevelopRecipe, _ destination: DevelopRecipe) -> SettingsGraphDecision

    public init(
        operations: [OperationSettings], unavailableRows: [SettingsUnavailableRow] = [],
        graphRule: @escaping @Sendable (_ source: DevelopRecipe, _ destination: DevelopRecipe) -> SettingsGraphDecision = { _, _ in .compatible }
    ) {
        self.operations = operations
        self.unavailableRows = unavailableRows
        self.graphRule = graphRule
    }

    /// The registry of the running build: one entry per operation its graph renders
    /// (``GraphRegistry/availableKinds``; `SettingsGroups+Operators.swift`); ADR-130: Dehaze is one of
    /// them (its own top-level row), no longer a disabled row. Graph versions are additive (every version orders the operations it shares with
    /// an older one the same way, so the upgrade never changes a pixel: C-11), so a paste
    /// between graph versions is compatible; a merged recipe that gains an operation its graph
    /// version does not declare is written at the current graph (``SettingsMerge``).
    /// S18b: the camera profile row (`OperationSettings.cameraLook`, "Profile" in Treatment & Profile)
    /// is in `OperationSettings.beta1`.
    ///
    /// ADR-096: an inert operation (``GraphRegistry/inertKinds``: Defringe until R1) has **no row**, not even a
    /// disabled one (its Develop rows are hidden too): Copy / Paste / Sync / Reset / Reset to Defaults and New
    /// Preset never read or assign it, so a photo keeps the values its recipe already holds and a source's
    /// values are never written onto another photo. Its recipe property is listed in
    /// ``inertRecipeProperties``.
    public static let current = SettingsRegistry(
        operations: OperationSettings.beta1.filter { GraphRegistry.entry(operationID: $0.operationID)?.isRendered ?? true },
        unavailableRows: []
    )

    /// ADR-096: the `DevelopRecipe` properties of the inert operations: carried by a recipe, never copied,
    /// synced, reset or stored in a preset while the operation is inert (empty when every operation renders).
    public static var inertRecipeProperties: Set<String> {
        let inert = Set(GraphRegistry.inertKinds.map(\.operationID))
        return Set(OperationSettings.beta1.filter { inert.contains($0.operationID) }.flatMap(\.recipeProperties))
    }

    /// Every row, in checklist order (group order, then registration order).
    public var items: [SettingsItem] { groups.flatMap(\.items) }

    /// The groups that have at least one row (or one unavailable row), in Lightroom order.
    public var groups: [SettingsGroup] {
        let all = operations.flatMap(\.items)
        return SettingsGroupID.allCases.compactMap { group in
            let rows = all.filter { $0.group == group }
            let disabled = unavailableRows.filter { $0.group == group }
            return rows.isEmpty && disabled.isEmpty ? nil : SettingsGroup(id: group, items: rows, unavailable: disabled)
        }
    }

    public var allItemIDs: Set<SettingsItemID> { Set(operations.flatMap(\.items).map(\.id)) }

    /// ADR-051 item 5: everything except Crop.
    public var defaultItemIDs: Set<SettingsItemID> { Set(operations.flatMap(\.items).filter(\.defaultChecked).map(\.id)) }

    public func item(_ id: SettingsItemID) -> SettingsItem? {
        operations.lazy.flatMap(\.items).first { $0.id == id }
    }

    public var operationIDs: Set<String> { Set(operations.map(\.operationID)) }

    public var claimedRecipeProperties: Set<String> { Set(operations.flatMap(\.recipeProperties)) }

    /// Defects of the table itself (a test requires none): duplicate operation or row IDs, a row
    /// without fields, a field of another operation, an invalid row token, a duplicate field path.
    public var defects: [String] {
        var problems: [String] = []
        var seenOperations = Set<String>()
        var seenItems = Set<SettingsItemID>()
        var seenPaths = Set<SettingsFieldPath>()
        for operation in operations {
            if !seenOperations.insert(operation.operationID).inserted { problems.append("operation \(operation.operationID) is registered twice") }
            if operation.items.isEmpty { problems.append("operation \(operation.operationID) has no rows") }
            for item in operation.items {
                if !item.id.isValidToken { problems.append("row \(item.id) is not a token") }
                if !seenItems.insert(item.id).inserted { problems.append("row \(item.id) is registered twice") }
                if item.fields.isEmpty { problems.append("row \(item.id) has no fields") }
                for field in item.fields {
                    if field.path.operationID != operation.operationID { problems.append("row \(item.id) names a field of \(field.path.operationID)") }
                    if !seenPaths.insert(field.path).inserted { problems.append("field \(field.path) is in two rows") }
                }
            }
        }
        for row in unavailableRows {
            if !row.id.isValidToken { problems.append("row \(row.id) is not a token") }
            if !seenItems.insert(row.id).inserted { problems.append("row \(row.id) is registered twice") }
        }
        return problems
    }

    /// The registered values of a recipe, by field path (reports, tests, the checklist summary).
    public func values(of recipe: DevelopRecipe) -> [SettingsFieldPath: SettingsFieldValue] {
        var result: [SettingsFieldPath: SettingsFieldValue] = [:]
        for item in operations.flatMap(\.items) {
            for field in item.fields { result[field.path] = field.read(recipe) }
        }
        return result
    }
}
