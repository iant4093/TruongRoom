import Foundation
import PhotoDomain
import PhotoParsers

/// A Lightroom catalog's develop settings (`s = { … }`, a Lua table) as the Camera Raw property
/// set S22's classifier reads (S23 brief section 8: "Lua tree → crs typed fields through the field
/// table's `lua_path` column"). The catalog stores the same fields Camera Raw writes as XMP
/// (documents 05/32); only the container differs:
///
/// - a Lua string, number or boolean is the scalar's lexical text (`true` → `True`); a number in
///   exponent notation is written as a plain decimal (`1e-05` → `0.00001`), because the
///   classifier's invariant-decimal grammar has no exponent;
/// - a Lua array of numbers under a row typed *curve* (`ToneCurvePV2012 = { 0, 0, 255, 255 }`)
///   is the `rdf:Seq` of `"x, y"` pairs XMP uses;
/// - a Lua array of tables (`MaskGroupBasedCorrections`, `CorrectionMasks`) is an `rdf:Seq` of
///   structures; a Lua table with named fields (`Look = { Name = … }`) is a structure; an array of
///   scalars is an `rdf:Seq` of scalars; an empty table is an empty structure.
///
/// The conversion is structural (ADR-049.5). It never invents a field: what is absent stays
/// absent, and the state-document rules decide what an absence means.
public enum LightroomStateDocument {
    /// The property set of one settings table, in the table's field order.
    public static func properties(_ table: LuaTable) -> XMPPropertySet {
        var properties: [XMPProperty] = []
        for field in table.fields {
            guard case .name(let name) = field.key, let value = xmpValue(field.value, path: name) else { continue }
            properties.append(XMPProperty(name: XMPName(XMPNamespace.cameraRaw, name), prefix: "crs", value: value, form: .element))
        }
        return XMPPropertySet(properties: properties, descriptionCount: 1, toolkit: nil)
    }

    /// The XMP value of one Lua value at a field-table path (`[]` marks array items), or nil for
    /// `nil` (absent, as in Lua).
    static func xmpValue(_ value: LuaValue, path: String) -> XMPValue? {
        switch value {
        case .nil:
            return nil
        case .bool(let flag):
            return .scalar(flag ? "True" : "False")
        case .number(let number):
            return .scalar(lexical(number))
        case .string(let text):
            return .scalar(text)
        case .table(let table):
            if CRSFieldTable.row(namespace: XMPNamespace.cameraRaw, path: path)?.type == .curve, table.fields.isEmpty,
               let curve = curvePairs(table.array) {
                return .array(.seq, curve.map { XMPArrayItem(value: .scalar($0), language: nil) })
            }
            if !table.array.isEmpty, table.fields.isEmpty {
                let itemPath = path + "[]"
                var items: [XMPArrayItem] = []
                for item in table.array {
                    if case .table(let structure) = item {
                        items.append(XMPArrayItem(value: .structure(fields(structure, path: itemPath)), language: nil))
                    } else if let scalar = xmpValue(item, path: itemPath) {
                        items.append(XMPArrayItem(value: scalar, language: nil))
                    }
                }
                return .array(.seq, items)
            }
            return .structure(fields(table, path: path))
        }
    }

    /// The named fields of a Lua table as structure members (`path/Name`).
    static func fields(_ table: LuaTable, path: String) -> [XMPProperty] {
        var members: [XMPProperty] = []
        for field in table.fields {
            guard case .name(let name) = field.key, let value = xmpValue(field.value, path: path + "/" + name) else { continue }
            members.append(XMPProperty(name: XMPName(XMPNamespace.cameraRaw, name), prefix: "crs", value: value, form: .element))
        }
        return members
    }

    /// `{ x1, y1, x2, y2, … }` → `["x1, y1", …]`, or nil when it is not an even list of integers
    /// (the classifier then reports the field as it reads it).
    static func curvePairs(_ items: [LuaValue]) -> [String]? {
        guard !items.isEmpty, items.count % 2 == 0 else { return nil }
        var pairs: [String] = []
        var index = 0
        while index < items.count {
            guard let x = items[index].numberValue?.int64, let y = items[index + 1].numberValue?.int64 else { return nil }
            pairs.append("\(x), \(y)")
            index += 2
        }
        return pairs
    }

    /// The number's source text, or a plain decimal for an exponent form.
    static func lexical(_ number: LuaNumber) -> String {
        let text = number.text
        guard text.contains("e") || text.contains("E") else { return text }
        let value = number.value
        guard value.isFinite else { return text }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        var plain = String(format: "%.12f", value)
        while plain.hasSuffix("0") { plain.removeLast() }
        if plain.hasSuffix(".") { plain.removeLast() }
        return plain == "-0" ? "0" : plain
    }
}
