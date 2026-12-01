import Foundation

/// The stages of graph v3 that recipe operations compile into, in execution order
/// (S10–S15 operator sheets section 0.7, amended by C16-1 and C17-1; ADR-053 item 5).
///
/// A slot with no node is an exact bypass. The graph itself (kernels, analysis, display and
/// export branches) lives in PhotoImaging's `DevelopGraph`; this enum is only the order.
public enum GraphSlot: Int, Sendable, Hashable, CaseIterable, Comparable {
    /// The provider decode: white balance and provider noise reduction become decode settings.
    case providerDecode
    /// Optical vignetting correction (profile, then manual). Whether it runs inside the provider
    /// (route A) or as a gain on the materialized surface (route B) is decided by E-VIG; both lie
    /// between the provider controls and the camera look, so the order here does not depend on it.
    case lensVignette
    case cameraLook
    case exposure
    /// ADR-140: the scene stage. It multiplies its input per linear-ProPhoto channel by a ratio R computed from
    /// the scene tap (a second output of the recipe's own decode configuration, boost 0, gamut mapping off) through
    /// the Lightroom base response L. Holds `postCropVignette` version 2 (VG-1). Declared by the ADR-140 scaffold
    /// (packet P0): no node compiles here until version 2 exists and renders (``DevelopGraph``).
    case sceneStage
    case dehaze
    case detailBand
    case basicTone
    case presence
    case toneCurve
    case colorMixer
    case colorGrade
    case sharpen
    /// The single inverse-mapped resample: crop, straighten, turns and flips, perspective, lens
    /// distortion and lateral chromatic aberration.
    case geometry
    case defringe
    case postCropVignette
    case grain

    public static func < (lhs: GraphSlot, rhs: GraphSlot) -> Bool { lhs.rawValue < rhs.rawValue }

    public var name: String { String(describing: self) }
}

/// Every recipe operation kind graph v3 declares, **in the canonical recipe array order**
/// (the declaration order of the cases). The raw value is the operation's `id` in recipe bytes.
///
/// The canonical order is the position of the operation's first graph node (C16-1), with two
/// fixed conventions where that rule alone does not decide:
/// - `lensProfile` and `lensManual` always sit at the vignetting stage, whether or not the
///   stored profile has a vignetting component (the order never depends on parameter values);
/// - the contributors of the one geometry node are ordered `caAuto`, `perspective`, `crop`;
/// - ADR-140: `postCropVignette` keeps its array position whatever its version. Version 1 has its node in
///   the `postCropVignette` slot; version 2 (VG-1) has it in the earlier `sceneStage` slot (``GraphRegistryEntry/alsoIn``),
///   and the order never depends on the version, so recipe bytes of version-1 recipes keep their order.
public enum RecipeOperationKind: String, Sendable, Hashable, CaseIterable, Comparable {
    case whiteBalance
    case noiseReduction
    case lensProfile
    case lensManual
    case cameraLook
    case exposure
    case dehaze
    case detailBand
    case basicTone
    case presence
    case toneCurve
    case colorMixer
    case colorGrade
    case sharpen
    case caAuto
    case perspective
    case crop
    case defringe
    case postCropVignette
    case grain

    /// The `id` written in recipe bytes.
    public var operationID: String { rawValue }

    /// The position in the canonical recipe array order (0 = first).
    public var canonicalOrder: Int { GraphRegistry.entry(for: self).canonicalOrder }

    public static func < (lhs: RecipeOperationKind, rhs: RecipeOperationKind) -> Bool {
        lhs.canonicalOrder < rhs.canonicalOrder
    }
}

/// One row of the graph registry.
public struct GraphRegistryEntry: Sendable, Hashable {
    public let kind: RecipeOperationKind
    /// The slot of the operation's first node (it fixes the canonical order).
    public let slot: GraphSlot
    /// Later slots the same operation also feeds (a lens profile corrects vignetting early and
    /// distortion in the geometry node). ADR-140's one exception: `postCropVignette` lists the earlier
    /// `sceneStage`, where its version 2 runs (the fixed canonical-order convention of ``RecipeOperationKind``).
    public let alsoIn: [GraphSlot]
    /// The position in the canonical recipe array order (0 = first).
    public let canonicalOrder: Int
    /// The first graph version whose recipes may carry this operation. A recipe of a lower
    /// graph version that carries it is malformed.
    public let firstGraphVersion: UInt32
    /// Whether this build can decode and render the operation. A recipe that carries an
    /// unavailable operation is **unsupported**: Develop shows "not rendered", export refuses the
    /// photo, the stored bytes are kept, and the app never writes one. It is never skipped.
    public let isAvailable: Bool
    /// ADR-096: whether this build *renders* an available operation. An available operation that is
    /// not rendered is **inert**: a recipe that carries it decodes and re-encodes byte for byte and
    /// renders exactly as the same recipe without it (no graph node, preview and export alike), and
    /// nothing in the app makes new values of it (no Develop rows, no Copy/Paste/Sync/Reset row, no
    /// preset setting; a preset, sidecar or Lightroom catalog value is kept in its source bytes and
    /// reported as not applied). Only Defringe, until R1 (``DefringeAvailability/isEnabled``).
    public let isRendered: Bool
    /// The slice that fills the slot.
    public let owner: String
}

/// **The one table of graph v3**: operation kind → slot → canonical order → available in this
/// build. Everything that needs the order or the availability reads it here:
/// - `DevelopRecipe.operations` emits operations in this order (write);
/// - the catalog's strict recipe codec refuses a recipe with an operation that is not
///   available (read: `unsupportedOperation`; write: `invalidInput`);
/// - PhotoImaging's `DevelopGraph` compiles one node per slot, absent slots bypassed.
///
/// PhotoParsers cannot import this module (it must build alone for the Linux fuzz job), so the
/// strict decoder keeps a structural mirror, `RecipeOperationTable` (ids, order, first graph
/// version). `G3CatalogTests` requires the two to agree row by row.
///
/// **How to add an operator (fill a slot).** The graph version, the canonical order and the
/// cache keys do not change, and no signature that passes values changes: operation values
/// travel in the one carrier, ``DevelopValues``, through `RenderRequest`, `DevelopOpenContext`,
/// `PreviewWriteRequest`, the preview and export render paths and `DevelopGraph`. A slice
/// touches exactly:
///
/// 1. **Its own files**: the values type (`PhotoDomain/Develop/<Name>Values.swift`, with its
///    encoder element), the operator, kernel and executor (`PhotoImaging/Operators/…`,
///    `Shaders/…`), the parameter parser (`PhotoParsers/Recipes/…`), its panel and its tests.
/// 2. **One field in the carrier** (`DevelopValues`: the field, its default in `init`) **and
///    one in `DevelopRecipe`** (the stored field, its `with(…:)`, its line in `values`,
///    `with(values:)` and `operations`, and its `RecipeOperationElement` case).
/// 3. **One parser case**: `RecipeDecoder.parsedOperation`, with its `ParsedOperation` case and
///    its entry in `parsedOperationVersions`.
/// 4. **One codec mapping row**: the `switch` in `StrictRecipeCodec.decode`.
/// 5. **One graph line**: its slot's line in `DevelopGraph.compile(_:)`, with its `Node` case
///    and that node's `case` in `DevelopGraph.apply(_:to:execution:kernels:)` (a provider-stage
///    operation maps its field to decode settings instead and has no node).
/// 6. **Its registry row**: `available: false` → `true` below, **last**, when preview and export
///    both render it; and its id in the verifier's `AVAILABLE_OPERATIONS`.
///
/// Editing the operation is separate from carrying it: an operation the user can change also
/// adds its `EditPatch` case, command kind and history label (`EditHistory.swift`).
///
/// **Copy/Paste/Sync and presets (INT-3; PHASE1-RULES "Operator slices").** An operator is not
/// complete without:
/// 7. its settings-group row(s) in the Copy / Paste / Sync / Reset registry
///    (`SettingsGroups+Operators.swift`: one ``OperationSettings`` entry, rows in Lightroom's
///    checklist groups, its applicability rule if it is RAW-only), and its verifier rows
///    (`ITEM_FIELDS` in `catalog_develop_batch_checks.py`);
/// 8. its preset fields (``PresetFieldTable``), its public-table import converters
///    (PhotoInterchange `PresetApplyPlan`, labelled unverified where the table says so), its
///    export encoders where the public table has them (`CRSFieldTable.exportEncoders` and the
///    CSV's `export_encoder` column), its version in ``DevelopCapabilitySet/renderedVersions``,
///    and its rows in the independent oracle (`preset_field_oracle.py`).
///
/// Until step 6 every recipe carrying the operation stays unsupported, so steps 1–5 can merge
/// early without changing what any stored recipe does.
///
/// **An operator that slips after it shipped in a batch (ADR-096: Defringe to R1)** keeps `available: true` and
/// sets `rendered:` to its own switch: its recipes stay supported and byte-identical, but the graph, Develop, the
/// settings registry and the capability set leave it out (``GraphRegistryEntry/isRendered``).
public enum GraphRegistry {
    /// The graph version new revisions are written at.
    public static let currentGraphVersion: UInt32 = 3
    /// The graph versions this build decodes and renders. Stored bytes of an older version are
    /// never rewritten.
    public static let readableGraphVersions: Set<UInt32> = [1, 2, 3]

    private struct Row {
        let kind: RecipeOperationKind
        let slot: GraphSlot
        let alsoIn: [GraphSlot]
        let since: UInt32
        let available: Bool
        let rendered: Bool
        let owner: String

        init(
            _ kind: RecipeOperationKind, _ slot: GraphSlot, alsoIn: [GraphSlot] = [], since: UInt32, available: Bool, rendered: Bool = true,
            owner: String
        ) {
            self.kind = kind
            self.slot = slot
            self.alsoIn = alsoIn
            self.since = since
            self.available = available
            self.rendered = rendered
            self.owner = owner
        }
    }

    /// The rows in canonical order. One row per line; a slice edits only its own row.
    public static let entries: [GraphRegistryEntry] = {
        let rows: [Row] = [
            // S08 — a provider-stage operation: decode overrides, no graph node.
            Row(.whiteBalance, .providerDecode, since: 2, available: true, owner: "S08"),
            // S13 — provider noise reduction (ADR-058 item 3, ADR-060 item 2): decode overrides, no graph node.
            Row(.noiseReduction, .providerDecode, since: 3, available: true, owner: "S13"),
            // S17b — profile vignetting here, distortion and lateral CA in the geometry node (labelled
            // unqualified until Q02; ADR-054 items 4–5).
            Row(.lensProfile, .lensVignette, alsoIn: [.geometry], since: 3, available: true, owner: "S17b"),
            // S17b — manual vignetting here, manual distortion in the geometry node.
            Row(.lensManual, .lensVignette, alsoIn: [.geometry], since: 3, available: true, owner: "S17b"),
            // S18a — the camera look (OP-LOOK-1 v1): a reference to one immutable look by id, version and
            // hash. Absent = Apple native. A look this copy does not have is `missingProfile` at render
            // time (not rendered, never Apple native); every look is labelled unqualified until Q16.
            Row(.cameraLook, .cameraLook, since: 3, available: true, owner: "S18"),
            // S04.
            Row(.exposure, .exposure, since: 1, available: true, owner: "S04"),
            // ADR-130 — card 5's H-c (+) / N-b (−), shipped approximate and labelled ("approximate — not matching
            // Lightroom"); `dehaze` v1 under ADR-100.1 (a later matched Dehaze is a new operation version).
            Row(.dehaze, .dehaze, since: 3, available: true, owner: "S14"),
            // S14 — Clarity and Texture (OP-DETAIL-BAND-1 v1; constants not frozen until E-DB steps 1–3).
            Row(.detailBand, .detailBand, since: 3, available: true, owner: "S14"),
            // S09 — all five fields (Highlights and Shadows since S09b, ADR-063 item 3).
            Row(.basicTone, .basicTone, since: 2, available: true, owner: "S09"),
            // S10 — Saturation and Vibrance.
            Row(.presence, .presence, since: 3, available: true, owner: "S10"),
            // S11 — parametric and point curves.
            Row(.toneCurve, .toneCurve, since: 3, available: true, owner: "S11"),
            // S10 — HSL and the B&W mixer.
            Row(.colorMixer, .colorMixer, since: 3, available: true, owner: "S10"),
            // S12 — color grading (H/S/L rows per range, Balance, Blending; ADR-053 item 2).
            Row(.colorGrade, .colorGrade, since: 3, available: true, owner: "S12"),
            // S13 — our sharpening on top of the provider's (ADR-058 item 1).
            Row(.sharpen, .sharpen, since: 3, available: true, owner: "S13"),
            // S17c — estimated lateral chromatic aberration (OP-CA-AUTO-1 v1; constants not frozen until E-CA).
            Row(.caAuto, .geometry, since: 3, available: true, owner: "S17c"),
            // S16b — manual perspective.
            Row(.perspective, .geometry, since: 3, available: true, owner: "S16b"),
            // S16 — crop, straighten, quarter turns and flips.
            Row(.crop, .geometry, since: 3, available: true, owner: "S16"),
            // S17d — purple and green Defringe (OP-DEFRINGE-1 v1). E-DF failed (rule C): it slips to R1 (ADR-096) and is
            // **inert** in this build: carried byte for byte, never rendered or offered (`DefringeAvailability.isEnabled`).
            Row(.defringe, .defringe, since: 3, available: true, rendered: DefringeAvailability.isEnabled, owner: "S17d"),
            // S15 — Highlight Priority only (ADR-053 item 4); another style is refused inside the operation.
            // ADR-140: version 2 (VG-1) runs in the scene stage; the kind keeps this canonical position whatever its version.
            Row(.postCropVignette, .postCropVignette, alsoIn: [.sceneStage], since: 3, available: true, owner: "S15"),
            // S15 — grain on Oklab L with its stored seed.
            Row(.grain, .grain, since: 3, available: true, owner: "S15"),
        ]
        return rows.enumerated().map { index, row in
            GraphRegistryEntry(kind: row.kind, slot: row.slot, alsoIn: row.alsoIn, canonicalOrder: index,
                               firstGraphVersion: row.since, isAvailable: row.available, isRendered: row.available && row.rendered,
                               owner: row.owner)
        }
    }()

    private static let byKind: [RecipeOperationKind: GraphRegistryEntry] = {
        var table: [RecipeOperationKind: GraphRegistryEntry] = [:]
        for entry in entries { table[entry.kind] = entry }
        return table
    }()

    /// The row of one kind. Every kind has exactly one row (`G3GraphRegistryTests`); a missing
    /// row is a programming error in the table above.
    public static func entry(for kind: RecipeOperationKind) -> GraphRegistryEntry {
        guard let entry = byKind[kind] else { preconditionFailure("the graph registry has no row for \(kind.rawValue)") }
        return entry
    }

    /// The row of an operation `id` from recipe bytes; nil for an id graph v3 does not declare.
    public static func entry(operationID: String) -> GraphRegistryEntry? {
        RecipeOperationKind(rawValue: operationID).map(entry(for:))
    }

    public static func isAvailable(_ kind: RecipeOperationKind) -> Bool { entry(for: kind).isAvailable }

    /// The kinds this build decodes and carries (a recipe holding one is supported), in canonical order.
    /// An inert kind (ADR-096) is among them; ``renderedKinds`` leaves it out.
    public static var availableKinds: [RecipeOperationKind] { entries.filter(\.isAvailable).map(\.kind) }

    /// ADR-096: whether this build renders (and offers) the operation; false for an unavailable or an inert one.
    public static func isRendered(_ kind: RecipeOperationKind) -> Bool { entry(for: kind).isRendered }

    /// The kinds this build renders, in canonical order: the graph compiles nodes, Develop shows rows,
    /// Copy/Paste/Sync/Reset and presets offer settings and external presets apply values for these only.
    public static var renderedKinds: [RecipeOperationKind] { entries.filter(\.isRendered).map(\.kind) }

    /// ADR-096: the kinds a recipe may carry that this build does not render (decoded, kept byte for byte,
    /// rendered as identity): Defringe until R1.
    public static var inertKinds: [RecipeOperationKind] { entries.filter { $0.isAvailable && !$0.isRendered }.map(\.kind) }

    /// The kinds a recipe of this graph version may carry, in canonical order.
    public static func kinds(inGraph version: UInt32) -> [RecipeOperationKind] {
        entries.filter { $0.firstGraphVersion <= version }.map(\.kind)
    }

    /// The kinds with a node in this slot, in canonical order.
    public static func kinds(in slot: GraphSlot) -> [RecipeOperationKind] {
        entries.filter { $0.slot == slot || $0.alsoIn.contains(slot) }.map(\.kind)
    }

    /// The elements sorted into the canonical recipe array order (stable).
    public static func canonicallyOrdered<Element>(_ elements: [Element], kind: (Element) -> RecipeOperationKind) -> [Element] {
        elements.enumerated()
            .sorted { lhs, rhs in
                let left = kind(lhs.element).canonicalOrder, right = kind(rhs.element).canonicalOrder
                return left != right ? left < right : lhs.offset < rhs.offset
            }
            .map { $0.element }
    }

    /// Whether these kinds are in the canonical order with no kind twice.
    public static func isCanonical(_ kinds: [RecipeOperationKind]) -> Bool {
        zip(kinds, kinds.dropFirst()).allSatisfy { $0.canonicalOrder < $1.canonicalOrder }
    }
}

/// **The one switch of Defringe in this build** (ADR-096; E-DF outcome C, ADR-090 item 2).
///
/// OP-DEFRINGE-1 v1 (S17d) failed its predeclared acceptance (PL-2, PL-3, PL-6) and slips to R1. Its code
/// stays in the tree, unchanged (constants and `algorithmVersion` 1), but with this flag off the operation
/// is **inert** (``GraphRegistryEntry/isRendered``), and every path reads that through ``GraphRegistry``,
/// ``DevelopCapabilitySet/current`` and ``SettingsRegistry/current``:
/// - render: `DevelopGraph` compiles no defringe node, so preview, the fit refinement and export of a
///   recipe that carries Defringe values equal the same recipe without them;
/// - Develop: the six rows, the fringe color selector and their Option views are not shown and refuse input;
/// - Copy / Paste / Sync / Reset / Reset to Defaults and New Preset: no Defringe row, so a photo's own
///   values are kept and a source's are never written onto another photo;
/// - Lightroom presets, XMP sidecars and Lightroom catalogs: the `crs:Defringe*` values stay in the stored
///   source bytes (the preset file, the retained sidecar or catalog text), are not applied, and a non-zero
///   amount is reported as ``notAppliedNote``;
/// - Lightroom-format preset export: an imported preset is written verbatim, and a native preset that
///   already holds Defringe numbers (none in user builds) still writes them;
/// - recipes that already hold `defringe` decode and re-encode byte for byte.
///
/// R1 turns Defringe on by setting this to `true` (after its new acceptance), and nothing else changes.
public enum DefringeAvailability {
    public static let isEnabled = false
    /// The line of every affected photo or preset report while the flag is off.
    public static let notAppliedNote = "Defringe not applied in this build (planned for R1)"
    /// The reason a test or a hook gives for a check that cannot run while the flag is off.
    public static let deferredReason = "Defringe deferred to R1"
}
