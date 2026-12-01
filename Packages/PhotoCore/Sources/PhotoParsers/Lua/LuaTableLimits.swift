/// Bounds of the Lua-table data parser (S23a; Q12 parser specification section 5; document 05:
/// "max depth 32, max 8 MiB, no code execution").
///
/// The byte bound is checked before any work. Depth is checked on entering a table and the
/// value count on every value, so recursion never exceeds `maximumDepth` frames and memory is
/// O(values).
public struct LuaTableLimits: Sendable, Hashable {
    /// Whole input, in bytes.
    public var maximumBytes: Int
    /// Nested tables; the top-level table is depth 1.
    public var maximumDepth: Int
    /// Tables, strings, numbers, booleans and nils together (keys are not counted).
    public var maximumValues: Int
    /// One decoded string (value or bracketed key), in bytes.
    public var maximumStringBytes: Int
    /// One number token, in bytes.
    public var maximumNumberLength: Int
    /// One identifier (top-level name or field name), in bytes.
    public var maximumNameLength: Int

    public init(
        maximumBytes: Int = 8 << 20, maximumDepth: Int = 32, maximumValues: Int = 1_000_000,
        maximumStringBytes: Int = 1 << 20, maximumNumberLength: Int = 64, maximumNameLength: Int = 256
    ) {
        self.maximumBytes = maximumBytes
        self.maximumDepth = maximumDepth
        self.maximumValues = maximumValues
        self.maximumStringBytes = maximumStringBytes
        self.maximumNumberLength = maximumNumberLength
        self.maximumNameLength = maximumNameLength
    }

    /// The limits for Lightroom catalog columns (develop settings, history steps, snapshots,
    /// smart-collection rules, image properties).
    public static let catalog = LuaTableLimits()
}
