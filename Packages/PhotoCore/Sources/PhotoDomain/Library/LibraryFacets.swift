import Foundation

// The Library filter bar's metadata columns (S19 brief section 4 "Metadata ▾"; orchestrator ruling
// on the S19a review): Date, Camera, Lens, ISO Speed and Focal Length, as in Lightroom Classic's
// Library Filter ▸ Metadata browser. A column lists the values present in the photos that the
// other filters and the columns to its left leave, each with its count; selecting values filters
// the grid. The selection becomes an ordinary rule of format version 1 built from the existing
// fields only (``LibraryMetadataColumn/node(for:)``), so the strict decoder, the SQL compiler and
// the independent oracle need nothing new.
//
// Canonical node of a column (one `any` group, values in ascending order, Unknown last):
//
//     Date          {"group":{"match":"any","rules":[captureTime between [dayStart,dayEnd] …,
//                    {"group":{"match":"none","rules":[captureTime between [year 1, year 9999]]}}]}}
//     Camera, Lens  {"group":{"match":"any","rules":[camera in [names…], camera empty true]}}
//     ISO Speed     {"group":{"match":"any","rules":[iso between [v,v] …, none(iso between [0,max])]}}
//     Focal Length  {"group":{"match":"any","rules":[focalLength between [v,v] …, none(…)]}}
//
// "Unknown" is "no value inside the format's bounds", which is exactly what the facet query counts
// as unknown (a missing value, or one outside the bounds the rule format can name).

/// One metadata column, in Lightroom's left-to-right order (Date › Camera › Lens by default; the
/// brief adds ISO and focal length).
public enum LibraryMetadataColumn: String, Sendable, Hashable, CaseIterable {
    case date
    case camera
    case lens
    case iso
    case focalLength

    public var displayName: String {
        switch self {
        case .date: "Date"
        case .camera: "Camera"
        case .lens: "Lens"
        case .iso: "ISO Speed"
        case .focalLength: "Focal Length"
        }
    }

    /// Lightroom's wording for the column's missing value.
    public var unknownName: String {
        switch self {
        case .date: "Unknown Date"
        case .camera: "Unknown Camera"
        case .lens: "Unknown Lens"
        case .iso: "Unknown ISO"
        case .focalLength: "Unknown Focal Length"
        }
    }

    /// Most values one column may select (Unknown included). A day, ISO or focal length costs one
    /// rule each, and the whole bar must stay within the format's 64 rules: 9 for the attributes,
    /// 3 + 3 for camera and lens, 3 × (1 + 12 + 2) for the numeric columns = 60.
    public var maximumSelection: Int {
        switch self {
        case .camera, .lens: LibraryRule.maximumSetCount
        case .date, .iso, .focalLength: 12
        }
    }

    /// The canonical node of a selection, or nil for no selection. Values of another column's
    /// kind are ignored; the caller keeps the selection within ``maximumSelection``.
    public func node(for values: Set<LibraryFacetValue>) -> LibraryRuleNode? {
        var rules: [LibraryRuleNode] = []
        let unknown = values.contains(.unknown)
        switch self {
        case .camera, .lens:
            let names = Set(values.compactMap { value -> String? in
                if case .text(let name) = value { return name }
                return nil
            })
            if !names.isEmpty {
                rules.append(.condition(self == .camera ? .camera(.anyOf(names)) : .lens(.anyOf(names))))
            }
            if unknown { rules.append(.condition(self == .camera ? .camera(.empty(true)) : .lens(.empty(true)))) }
        case .date:
            let days = values.compactMap { value -> Int64? in
                if case .day(let day) = value { return day }
                return nil
            }.sorted()
            for day in days {
                let bounds = LibraryFacetValue.dayBounds(day)
                rules.append(.condition(.captureTime(lower: bounds.lowerBound, upper: bounds.upperBound)))
            }
            if unknown {
                let range = LibraryRule.captureTimeRange
                rules.append(.group(LibraryRule(match: .none, rules: [.condition(.captureTime(lower: range.lowerBound, upper: range.upperBound))])))
            }
        case .iso:
            let isos = values.compactMap { value -> Int? in
                if case .iso(let iso) = value { return iso }
                return nil
            }.sorted()
            for iso in isos { rules.append(.condition(.iso(lower: iso, upper: iso))) }
            if unknown { rules.append(.group(LibraryRule(match: .none, rules: [.condition(.iso(lower: 0, upper: LibraryRule.maximumISO))]))) }
        case .focalLength:
            let lengths = values.compactMap { value -> Double? in
                if case .focalLength(let length) = value { return length }
                return nil
            }.sorted()
            for length in lengths { rules.append(.condition(.focalLength(lower: length, upper: length))) }
            if unknown {
                rules.append(.group(LibraryRule(match: .none, rules: [.condition(.focalLength(lower: 0, upper: LibraryRule.maximumFocalLength))])))
            }
        }
        return rules.isEmpty ? nil : .group(LibraryRule(match: .any, rules: rules))
    }

    /// The column and selection a canonical node stands for, or nil when `group` is not one
    /// (never guessed at: the result is checked by building the node again).
    public static func selection(of group: LibraryRule) -> (column: LibraryMetadataColumn, values: Set<LibraryFacetValue>)? {
        guard group.match == .any, let first = group.rules.first else { return nil }
        let column: LibraryMetadataColumn
        switch first {
        case .condition(.camera): column = .camera
        case .condition(.lens): column = .lens
        case .condition(.captureTime): column = .date
        case .condition(.iso): column = .iso
        case .condition(.focalLength): column = .focalLength
        case .group(let nested):
            guard nested.match == .none, nested.rules.count == 1, case .condition(let inner) = nested.rules[0] else { return nil }
            switch inner {
            case .captureTime: column = .date
            case .iso: column = .iso
            case .focalLength: column = .focalLength
            default: return nil
            }
        default:
            return nil
        }
        var values = Set<LibraryFacetValue>()
        for node in group.rules {
            switch node {
            case .condition(.camera(.anyOf(let names))) where column == .camera, .condition(.lens(.anyOf(let names))) where column == .lens:
                values.formUnion(names.map { .text($0) })
            case .condition(.camera(.empty(true))) where column == .camera, .condition(.lens(.empty(true))) where column == .lens:
                values.insert(.unknown)
            case .condition(.captureTime(let lower, let upper)) where column == .date:
                let day = LibraryFacetValue.day(ofMilliseconds: lower)
                guard LibraryFacetValue.dayBounds(day) == lower...upper else { return nil }
                values.insert(.day(day))
            case .condition(.iso(let lower, let upper)) where column == .iso && lower == upper:
                values.insert(.iso(lower))
            case .condition(.focalLength(let lower, let upper)) where column == .focalLength && lower == upper:
                values.insert(.focalLength(lower))
            case .group:
                values.insert(.unknown)
            default:
                return nil
            }
        }
        // Canonical only: the same selection must build exactly this node.
        guard column.node(for: values) == .group(group) else { return nil }
        return (column, values)
    }
}

/// One value of a metadata column.
public enum LibraryFacetValue: Sendable, Hashable {
    /// No value (or one outside the bounds the rule format can name).
    case unknown
    /// A camera or lens name, precomposed (NFC); matching is up to canonical equivalence.
    case text(String)
    /// A capture day: floating-local days since 1970-01-01 (S03 C-9).
    case day(Int64)
    case iso(Int)
    /// Millimetres, exactly as recorded.
    case focalLength(Double)

    public static let dayMilliseconds: Int64 = 86_400_000

    /// The floating-local day of a capture time (floor division).
    public static func day(ofMilliseconds milliseconds: Int64) -> Int64 {
        let quotient = milliseconds / dayMilliseconds
        return milliseconds % dayMilliseconds < 0 ? quotient - 1 : quotient
    }

    /// The first and the last millisecond of a day.
    public static func dayBounds(_ day: Int64) -> ClosedRange<Int64> {
        let start = day * dayMilliseconds
        return start...(start + dayMilliseconds - 1)
    }

    /// Row text: "2025-06-15", "Canon EOS R7", "ISO 3200", "35.5 mm", or the column's Unknown.
    public func displayText(in column: LibraryMetadataColumn) -> String {
        switch self {
        case .unknown: column.unknownName
        case .text(let name): name
        case .day: key
        case .iso(let iso): "ISO \(iso)"
        case .focalLength: "\(key) mm"
        }
    }

    /// A stable token for accessibility identifiers and tests: "2025-06-15", the name, "3200",
    /// "35.5" (whole numbers without a fraction), "unknown".
    public var key: String {
        switch self {
        case .unknown:
            return "unknown"
        case .text(let name):
            return name
        case .day(let day):
            let civil = FloatingCaptureTime.civilFromDays(Int(day))
            return String(format: "%04d-%02d-%02d", civil.year, civil.month, civil.day)
        case .iso(let iso):
            return String(iso)
        case .focalLength(let length):
            return length == length.rounded() && length.magnitude < 1e15 ? String(Int64(length)) : "\(length)"
        }
    }

    /// Display order inside a column: ascending values, names in Finder order, Unknown last.
    public static func displayOrder(_ lhs: LibraryFacetValue, _ rhs: LibraryFacetValue) -> Bool {
        switch (lhs, rhs) {
        case (.unknown, _): return false
        case (_, .unknown): return true
        case (.text(let a), .text(let b)):
            let order = a.localizedStandardCompare(b)
            return order == .orderedSame ? Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8)) : order == .orderedAscending
        case (.day(let a), .day(let b)): return a < b
        case (.iso(let a), .iso(let b)): return a < b
        case (.focalLength(let a), .focalLength(let b)): return a < b
        default: return lhs.key < rhs.key
        }
    }
}
