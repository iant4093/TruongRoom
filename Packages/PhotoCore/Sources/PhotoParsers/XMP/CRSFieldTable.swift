/// Where a Camera Raw settings field lives (document 32 "global/local scope").
public enum CRSFieldScope: String, Sendable, Hashable, CaseIterable {
    /// A top-level develop setting.
    case global
    /// A field of one `MaskGroupBasedCorrections` item (a local correction), or a local container.
    case local
    /// A field of one `CorrectionMasks` item (a mask component).
    case mask
    /// Identity, display, provenance and registry flags.
    case metadata
    /// A non-Camera-Raw property read only from photo sidecars (S22b).
    case sidecar
}

/// The planning class of a row (lab Q05 field table, public columns). It says which milestone
/// can honor the field; whether this build does is decided by the capability set in
/// PhotoInterchange, never here.
public enum CRSSupportClass: String, Sendable, Hashable, CaseIterable {
    case beta1Supported = "beta1-supported"
    case beta1Substituted = "beta1-substituted"
    case beta2Local = "beta2-local"
    case beta3Adaptive = "beta3-adaptive"
    case r1Unassigned = "r1-unassigned"
    case r2
    case excluded
    case unsupported
    case metadata
    case inertBookkeeping = "inert-bookkeeping"
}

/// How a row's existence and semantics are known (AGENTS.md statuses).
public enum CRSEvidence: String, Sendable, Hashable, CaseIterable {
    case observed
    case documented
    case unverified
}

/// The lexical grammar and range of a field's external value (S22 brief section 3 item 5).
public enum CRSValueType: Sendable, Hashable {
    /// ASCII digits with an optional leading `+` or `-`, within the range.
    case integer(min: Int, max: Int)
    /// Invariant decimal (`.` only, optional sign, no exponent), finite, within the range.
    case decimal(min: Double, max: Double)
    /// An invariant decimal without a stated range (bookkeeping, legacy and unverified units).
    case number
    /// `True`, `False`, `true` or `false` only.
    case boolean
    /// The integer 0 or 1 (`LensProfileEnable`, `AutoLateralCA`: not booleans).
    case flag01
    case text
    /// One of the listed strings; another value is reported as unrecognized, never guessed.
    case enumeration([String])
    /// `rdf:Alt` of `rdf:li xml:lang` (a plain string is read as `x-default`).
    case langAlt
    /// `rdf:Seq` of `"x, y"` integer pairs 0…255: 2…64 points, x strictly increasing, first x 0,
    /// last x 255 (OP-CURVE-1). An `rdf:Bag` here is invalid.
    case curve
    /// Any RDF shape, retained and never typed.
    case opaque

    /// The `value_type` text of the public table.
    public var name: String {
        switch self {
        case .integer: "integer"
        case .decimal: "decimal"
        case .number: "number"
        case .boolean: "boolean"
        case .flag01: "flag01"
        case .text: "text"
        case .enumeration: "enumeration"
        case .langAlt: "langAlt"
        case .curve: "curve"
        case .opaque: "opaque"
        }
    }
}

/// When a present value has no rendering effect (lab classifier spec section 4, "inert").
public enum CRSInertRule: Sendable, Hashable {
    case none
    /// Bookkeeping, derived values and cache digests.
    case always
    /// The number 0, an empty string, an empty array or an empty structure.
    case zeroOrEmpty
    /// Exactly this number (a legacy field at its legacy default, a neutral 100 %).
    case number(Double)

    /// The `inert_rule` text of the public table.
    public var name: String {
        switch self {
        case .none: "none"
        case .always: "always"
        case .zeroOrEmpty: "zeroOrEmpty"
        case .number(let value): "number:\(Int(value))"
        }
    }
}

/// One row of the Camera Raw settings field table: external facts only (namespace, path, type,
/// range, scope, class, inert and reset rules, evidence). The native operation a row maps to is
/// PhotoInterchange's `XMPFieldMap`, keyed by ``rowID``, so this file stays portable.
public struct CRSFieldRow: Sendable, Hashable {
    /// Stable per table version: `FT-nnn`.
    public let rowID: String
    public let namespace: String
    /// Local names joined by `/`; `[]` marks an array of structures
    /// (`MaskGroupBasedCorrections[]/CorrectionMasks[]/MaskSubType`); `*` marks a wildcard row.
    public let path: String
    public let scope: CRSFieldScope
    public let type: CRSValueType
    public let support: CRSSupportClass
    public let existence: CRSEvidence
    public let semantics: CRSEvidence
    public let inert: CRSInertRule
    /// The lexical value that truly encodes a reset, when the format has one (`As Shot`).
    public let explicitReset: String?

    public init(
        rowID: String, namespace: String, path: String, scope: CRSFieldScope, type: CRSValueType, support: CRSSupportClass,
        existence: CRSEvidence, semantics: CRSEvidence, inert: CRSInertRule, explicitReset: String?
    ) {
        self.rowID = rowID
        self.namespace = namespace
        self.path = path
        self.scope = scope
        self.type = type
        self.support = support
        self.existence = existence
        self.semantics = semantics
        self.inert = inert
        self.explicitReset = explicitReset
    }
}

/// The Camera Raw settings field table, version ``version`` (324 rows; crs-fields/2 changes the
/// support class of the manual perspective rows and adds export encoders, INT-3). It is the public variant
/// of the Q05 lab table: types, documented ranges, classes, rules and evidence levels, with no
/// observed values, counts or fixture identities (those derive from private inputs and stay in
/// the lab). `Tests/Fixtures/xmp/crs-field-table.public.csv` is the same table as data; a unit
/// test compares the two.
///
/// Lookup is exact: (namespace URI, path). There is no fuzzy or name-similarity matching; a
/// Camera Raw field without a row is *unknown* (document 32).
public enum CRSFieldTable {
    /// crs-fields/3 (batch B1-H): the lens rows FT-165 and FT-171…FT-177 gained native mappings
    /// (S17b/S17c in INT-3's table), so classifications stored under crs-fields/2 are recomputed.
    /// crs-fields/4 (batch B1-J): the Defringe rows FT-186…FT-191 are `beta1-supported` with native
    /// mappings and no inert rule (S17d in INT-3's table), so classifications stored under crs-fields/3
    /// are recomputed. (S18a's camera look adds no row: `crs:CameraProfile`/`crs:Look` stay as they
    /// are until S18c.)
    public static let version = "crs-fields/4"
    static let correctionRoot = "MaskGroupBasedCorrections"
    static let maskRoot = "CorrectionMasks"

    public static let rows: [CRSFieldRow] = {
        var all: [CRSFieldRow] = []
        all.reserveCapacity(324)
        for chunk in [identityRows, toneRows, colorRows, detailAndGeometryRows, otherGlobalRows, localRows, maskRows] {
            all.append(contentsOf: chunk)
        }
        return all
    }()

    private static let index: [String: CRSFieldRow] = {
        var result: [String: CRSFieldRow] = [:]
        for row in rows where !row.path.contains("*") {
            result[key(row.namespace, row.path)] = row
        }
        return result
    }()

    private static let wildcards: [CRSFieldRow] = rows.filter { $0.path.contains("*") }

    private static func key(_ namespace: String, _ path: String) -> String {
        namespace + "\n" + path
    }

    /// The row of an exact (namespace, path), else the wildcard row whose prefix (the text before
    /// `*`) the path starts with. `Look/*` covers the members of the `Look` structure and
    /// `UprightTransform_*` the numbered transform fields.
    public static func row(namespace: String, path: String) -> CRSFieldRow? {
        if let exact = index[key(namespace, path)] { return exact }
        for row in wildcards where row.namespace == namespace {
            let prefix = String(row.path.dropLast())
            if path.hasPrefix(prefix), path.count > prefix.count { return row }
        }
        return nil
    }

    // MARK: Row construction

    enum NamespaceTag {
        case crs, x, xmp, tiff, dc

        var uri: String {
            switch self {
            case .crs: XMPNamespace.cameraRaw
            case .x: XMPNamespace.meta
            case .xmp: XMPNamespace.xmp
            case .tiff: XMPNamespace.tiff
            case .dc: XMPNamespace.dublinCore
            }
        }
    }

    static func row(
        _ rowID: String, _ namespace: NamespaceTag, _ path: String, _ scope: CRSFieldScope, _ type: CRSValueType,
        _ support: CRSSupportClass, _ existence: CRSEvidence, _ semantics: CRSEvidence, inert: CRSInertRule = .none,
        reset: String? = nil
    ) -> CRSFieldRow {
        CRSFieldRow(
            rowID: rowID, namespace: namespace.uri, path: path, scope: scope, type: type, support: support, existence: existence,
            semantics: semantics, inert: inert, explicitReset: reset
        )
    }
}
