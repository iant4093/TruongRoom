// The export encoders of the Camera Raw settings field table (S22c; S22 brief section 10;
// document 32 "XMP export subset"). They are the `export_encoder` column of
// Tests/Fixtures/xmp/crs-field-table.public.csv, one entry per row that has one; a unit test
// compares the two in every build. Like the rows themselves they are external, lexical facts:
// which text form a value takes in a Lightroom-format file. Whether this build may *write* a row
// is decided in PhotoInterchange (the row needs a native mapping the running build supports).
//
// Lexical forms are the ones the field table states (invariant `.` decimals, explicit `+` on
// positive signed values, `"x, y"` curve points in an `rdf:Seq`). Matching Lightroom's own
// formatting byte for byte is unverified (ADR-049.5 forbids the reference run); every encoded
// value is checked to read back, through this module's strict lexical typing, as exactly the
// value that was encoded, so nothing is rounded or reformatted silently.

/// How one row's value is written.
public enum CRSExportEncoder: String, Sendable, Hashable, CaseIterable {
    /// An integer with an explicit sign when positive: `+15`, `-20`, `0`.
    case signedInteger
    /// An unsigned integer: `5500`.
    case integer
    /// A decimal with exactly two fraction digits and an explicit sign when positive:
    /// `+0.35`, `-1.20`, `0.00`. Values that are not whole hundredths are refused, never rounded.
    case decimal2
    /// An `rdf:Seq` of `"x, y"` points.
    case curve
    /// The white-balance mode text (one of the row's enumeration values).
    case whiteBalance
    /// `True` or `False` (`ConvertToGrayscale`).
    case boolean
    /// A decimal with exactly one fraction digit and an explicit sign when positive: `+1.0`,
    /// `+0.5` (`SharpenRadius`). Values that are not whole tenths are refused, never rounded.
    case decimal1
}

/// An encoded value: one attribute text, or the items of one `rdf:Seq`.
public enum CRSEncodedValue: Sendable, Hashable {
    case scalar(String)
    case sequence([String])

    /// The XMP value the strict reader would produce for this text (for the read-back check).
    var xmpValue: XMPValue {
        switch self {
        case .scalar(let text): .scalar(text)
        case .sequence(let items): .array(.seq, items.map { XMPArrayItem(value: .scalar($0), language: nil) })
        }
    }
}

extension CRSFieldTable {
    /// Row ID → encoder: exactly the rows whose public `export_encoder` cell is not empty.
    public static let exportEncoders: [String: CRSExportEncoder] = [
        "FT-029": .whiteBalance,
        "FT-030": .integer,
        "FT-031": .signedInteger,
        "FT-037": .decimal2,
        "FT-038": .signedInteger,
        "FT-039": .signedInteger,
        "FT-040": .signedInteger,
        "FT-041": .signedInteger,
        "FT-042": .signedInteger,
        "FT-044": .signedInteger,
        "FT-045": .signedInteger,
        // ADR-130: crs:Dehaze (approximate — not matching Lightroom; Lightroom's number is written).
        "FT-046": .signedInteger,
        "FT-047": .signedInteger,
        "FT-048": .signedInteger,
        "FT-072": .curve,
        "FT-073": .curve,
        "FT-074": .curve,
        "FT-075": .curve,
        "FT-076": .signedInteger,
        "FT-077": .signedInteger,
        "FT-078": .signedInteger,
        "FT-079": .signedInteger,
        "FT-080": .integer,
        "FT-081": .integer,
        "FT-082": .integer,
        "FT-083": .signedInteger,
        "FT-084": .signedInteger,
        "FT-085": .signedInteger,
        "FT-086": .signedInteger,
        "FT-087": .signedInteger,
        "FT-088": .signedInteger,
        "FT-089": .signedInteger,
        "FT-090": .signedInteger,
        "FT-091": .signedInteger,
        "FT-092": .signedInteger,
        "FT-093": .signedInteger,
        "FT-094": .signedInteger,
        "FT-095": .signedInteger,
        "FT-096": .signedInteger,
        "FT-097": .signedInteger,
        "FT-098": .signedInteger,
        "FT-099": .signedInteger,
        "FT-100": .signedInteger,
        "FT-101": .signedInteger,
        "FT-102": .signedInteger,
        "FT-103": .signedInteger,
        "FT-104": .signedInteger,
        "FT-105": .signedInteger,
        "FT-106": .signedInteger,
        "FT-107": .signedInteger,
        "FT-108": .signedInteger,
        "FT-109": .signedInteger,
        "FT-110": .signedInteger,
        "FT-111": .signedInteger,
        "FT-112": .signedInteger,
        "FT-113": .signedInteger,
        "FT-114": .signedInteger,
        "FT-115": .boolean,
        "FT-117": .integer,
        "FT-118": .integer,
        "FT-119": .integer,
        "FT-120": .integer,
        "FT-121": .signedInteger,
        "FT-122": .integer,
        "FT-123": .integer,
        "FT-124": .signedInteger,
        "FT-125": .signedInteger,
        "FT-126": .signedInteger,
        "FT-127": .integer,
        "FT-128": .integer,
        "FT-129": .signedInteger,
        "FT-130": .integer,
        "FT-131": .integer,
        "FT-132": .decimal1,
        "FT-133": .integer,
        "FT-134": .integer,
        "FT-135": .integer,
        "FT-136": .integer,
        "FT-137": .integer,
        "FT-138": .integer,
        "FT-139": .integer,
        "FT-140": .integer,
        "FT-141": .signedInteger,
        "FT-142": .integer,
        "FT-143": .integer,
        "FT-144": .signedInteger,
        "FT-145": .integer,
        "FT-146": .integer,
        "FT-148": .integer,
        "FT-149": .integer,
        "FT-150": .integer,
        // S17b (OP-LENS-1; structural, unverified units): Enable (a 0/1 flag written as an
        // unsigned integer and read back through the flag typing), the three profile amounts and
        // the Manual tab. LensProfileSetup, the profile name, file name and digest are never written.
        "FT-165": .integer,
        "FT-171": .integer,
        "FT-172": .integer,
        "FT-173": .integer,
        "FT-174": .signedInteger,
        "FT-175": .signedInteger,
        "FT-176": .integer,
        // S17c (OP-CA-AUTO-1; structural): Remove Chromatic Aberration, a 0/1 flag written like FT-165.
        "FT-177": .integer,
        // S17d (OP-DEFRINGE-1; structural, unverified units): the two amounts and the four hue
        // endpoints, unsigned integers.
        "FT-186": .integer,
        "FT-187": .integer,
        "FT-188": .integer,
        "FT-189": .integer,
        "FT-190": .integer,
        "FT-191": .integer,
    ]

    private static let rowsByID: [String: CRSFieldRow] = Dictionary(uniqueKeysWithValues: rows.map { ($0.rowID, $0) })

    /// The row with this ID.
    public static func row(id rowID: String) -> CRSFieldRow? {
        rowsByID[rowID]
    }

    /// The encoded form of `value` for the row, or nil when the row has no encoder, is not a
    /// top-level Camera Raw field, or the value does not read back as exactly itself (out of
    /// range, not whole hundredths, an unlisted enumeration value, an invalid curve …).
    public static func encode(_ value: CRSTypedValue, rowID: String) -> CRSEncodedValue? {
        guard let encoder = exportEncoders[rowID], let row = rowsByID[rowID], row.namespace == XMPNamespace.cameraRaw, row.scope == .global,
              !row.path.contains("/"), !row.path.contains("*")
        else { return nil }
        let encoded: CRSEncodedValue
        switch (encoder, value) {
        case (.signedInteger, .integer(let number)):
            encoded = .scalar(number > 0 ? "+\(number)" : "\(number)")
        case (.integer, .integer(let number)):
            guard number >= 0 else { return nil }
            encoded = .scalar("\(number)")
        case (.decimal2, .decimal(let number)):
            guard let text = decimal2(number) else { return nil }
            encoded = .scalar(text)
        case (.curve, .curve(let points)):
            encoded = .sequence(points.map { "\($0.x), \($0.y)" })
        case (.whiteBalance, .text(let text)):
            encoded = .scalar(text)
        case (.boolean, .boolean(let flag)):
            encoded = .scalar(flag ? "True" : "False")
        case (.decimal1, .decimal(let number)):
            guard let text = decimal1(number) else { return nil }
            encoded = .scalar(text)
        default:
            return nil
        }
        // Read back through the strict lexical typing of the import side: the same row must give
        // the same typed value, with no problem and no unrecognized enumeration text.
        let reread = CRSClassifierCore.typedField(name: row.path, path: row.path, row: row, value: encoded.xmpValue)
        guard reread.problem == nil, !reread.isUnrecognizedValue, reread.value == value else { return nil }
        return encoded
    }

    /// The typed value the strict import typing reads from an encoded value of a top-level row
    /// (nil when the text is invalid for the row or the row is unknown). Used to check written
    /// files against what was meant.
    public static func decode(_ encoded: CRSEncodedValue, rowID: String) -> CRSTypedValue? {
        guard let row = rowsByID[rowID], row.scope == .global, !row.path.contains("/") else { return nil }
        let typed = CRSClassifierCore.typedField(name: row.path, path: row.path, row: row, value: encoded.xmpValue)
        guard typed.problem == nil, !typed.isUnrecognizedValue else { return nil }
        return typed.value
    }

    /// `+1.0`, `-0.5`, `0.0`; nil unless the number is finite and a whole number of tenths (within
    /// 1e-9) of magnitude below 10^15.
    static func decimal1(_ number: Double) -> String? {
        guard number.isFinite, abs(number) < 1e15 else { return nil }
        let scaled = (number * 10).rounded(.toNearestOrAwayFromZero)
        guard abs(number * 10 - scaled) < 1e-6, abs(scaled / 10 - number) < 1e-9 else { return nil }
        let tenths = Int(scaled)
        let body = "\(tenths.magnitude / 10).\(tenths.magnitude % 10)"
        if tenths > 0 { return "+" + body }
        if tenths < 0 { return "-" + body }
        return body
    }

    /// `+0.35`, `-1.20`, `0.00`; nil unless the number is finite and a whole number of hundredths
    /// (within 1e-9) of magnitude below 10^15.
    static func decimal2(_ number: Double) -> String? {
        guard number.isFinite, abs(number) < 1e15 else { return nil }
        let scaled = (number * 100).rounded(.toNearestOrAwayFromZero)
        guard abs(number * 100 - scaled) < 1e-6, abs(scaled / 100 - number) < 1e-9 else { return nil }
        let hundredths = Int(scaled)
        let magnitude = hundredths.magnitude
        let fraction = magnitude % 100
        let body = "\(magnitude / 100)." + (fraction < 10 ? "0" : "") + "\(fraction)"
        if hundredths > 0 { return "+" + body }
        if hundredths < 0 { return "-" + body }
        return body
    }
}
