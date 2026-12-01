/// The data model of a parsed Lua table constructor (S23a; Q12 parser specification section 4).
/// Values only: there is no function, operator or reference type, because the parser never
/// evaluates Lua.

/// A table key. `["x"]` and `x` are the same key (`.name`); `[1]` is `.integer(1)`. A string
/// key that looks like a number (`["1"]`) is still a name, as in Lua.
public enum LuaKey: Hashable, Sendable {
    case name(String)
    case integer(Int64)
}

/// A finite number with its exact source text. Lua 5.1 numbers are binary64, so an integer
/// token is exact only up to 2^53; the parser rejects larger ones.
public struct LuaNumber: Hashable, Sendable {
    public let text: String
    public let value: Double
    /// No fraction and no exponent in the source text.
    public let isInteger: Bool

    public init(text: String, value: Double, isInteger: Bool) {
        self.text = text
        self.value = value
        self.isInteger = isInteger
    }

    /// The integer value when the text is an integer token (always within ±2^53).
    public var int64: Int64? { isInteger ? Int64(text) : nil }
}

public indirect enum LuaValue: Hashable, Sendable {
    /// Kept so that duplicate detection sees the key; consumers treat it as absent.
    case `nil`
    case bool(Bool)
    case number(LuaNumber)
    case string(String)
    case table(LuaTable)

    /// A short type name for diagnostics (never the value).
    public var typeName: String {
        switch self {
        case .nil: "nil"
        case .bool: "boolean"
        case .number: "number"
        case .string: "string"
        case .table: "table"
        }
    }

    public var stringValue: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    public var numberValue: LuaNumber? {
        if case .number(let number) = self { return number }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let flag) = self { return flag }
        return nil
    }

    public var tableValue: LuaTable? {
        if case .table(let table) = self { return table }
        return nil
    }
}

/// Positional items (implicit indices 1…n) and keyed fields in source order. Keys are unique:
/// the parser rejects a repeated key, including an implicit index that collides with an
/// explicit `[n]`.
public struct LuaTable: Hashable, Sendable {
    public struct Field: Hashable, Sendable {
        public let key: LuaKey
        public let value: LuaValue

        public init(key: LuaKey, value: LuaValue) {
            self.key = key
            self.value = value
        }
    }

    public let array: [LuaValue]
    public let fields: [Field]

    public init(array: [LuaValue] = [], fields: [Field] = []) {
        self.array = array
        self.fields = fields
    }

    public var isEmpty: Bool { array.isEmpty && fields.isEmpty }

    /// The value of a named field. Names are compared byte for byte (as Lua compares strings),
    /// not by Unicode canonical equivalence.
    public subscript(name: String) -> LuaValue? {
        let wanted = Array(name.utf8)
        for field in fields {
            if case .name(let candidate) = field.key, Array(candidate.utf8) == wanted { return field.value }
        }
        return nil
    }

    /// The value at a 1-based index: a positional item, else an explicit `[n]` field.
    public subscript(index index: Int64) -> LuaValue? {
        if index >= 1, index <= Int64(array.count) { return array[Int(index - 1)] }
        for field in fields {
            if case .integer(let candidate) = field.key, candidate == index { return field.value }
        }
        return nil
    }
}

/// One parsed document: `Name = { … }` or a bare `{ … }`.
public struct LuaDocument: Hashable, Sendable {
    /// The assigned name (`s`, `properties`), or nil for a bare table.
    public let name: String?
    public let table: LuaTable

    public init(name: String?, table: LuaTable) {
        self.name = name
        self.table = table
    }
}
