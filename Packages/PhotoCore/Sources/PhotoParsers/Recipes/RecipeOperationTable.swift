/// The operation kinds of graph v3 as the strict recipe decoder needs them: the `id`, the
/// canonical array position and the first graph version that may carry the operation.
///
/// It is the structural mirror of PhotoDomain's `GraphRegistry` (PhotoParsers imports no
/// project module, so that it builds alone for the Linux fuzz job); `G3CatalogTests` requires
/// the two tables to agree row by row. The order is the canonical recipe array order
/// (S10–S15 operator sheets section 0.10, amended by C16-1): the position of the operation's
/// first graph node, with `lensProfile` and `lensManual` at the vignetting stage and the
/// geometry contributors in the fixed sub-order `caAuto`, `perspective`, `crop`.
///
/// **What "declared" means here.** A declared id takes part in the order and duplicate checks
/// and in the graph-version gate. Whether its parameters can be read is separate:
/// ``RecipeDecoder`` has a parameter parser only for the operations this build implements, and
/// reports every other declared operation as `unsupported` ("is not available in this build")
/// without looking at its parameters. A slice that fills a slot adds its parser to
/// `RecipeDecoder.parsedOperation(id:version:params:)`; this table does not change.
public enum RecipeOperationTable {
    public struct Entry: Sendable, Hashable {
        public let id: String
        /// The position in the canonical recipe array order (0 = first).
        public let order: Int
        /// The first graph version whose recipes may carry this operation.
        public let firstGraphVersion: Int64
    }

    /// The graph versions the decoder reads.
    public static let graphVersions: Set<Int64> = [1, 2, 3]

    private static let rows: [(id: String, since: Int64)] = [
        ("whiteBalance", 2),
        ("noiseReduction", 3),
        ("lensProfile", 3),
        ("lensManual", 3),
        ("cameraLook", 3),
        ("exposure", 1),
        ("dehaze", 3),
        ("detailBand", 3),
        ("basicTone", 2),
        ("presence", 3),
        ("toneCurve", 3),
        ("colorMixer", 3),
        ("colorGrade", 3),
        ("sharpen", 3),
        ("caAuto", 3),
        ("perspective", 3),
        ("crop", 3),
        ("defringe", 3),
        ("postCropVignette", 3),
        ("grain", 3),
    ]

    /// Every declared operation, in canonical order.
    public static let entries: [Entry] = rows.enumerated().map { index, row in
        Entry(id: row.id, order: index, firstGraphVersion: row.since)
    }

    private static let byID: [String: Entry] = {
        var table: [String: Entry] = [:]
        for entry in entries { table[entry.id] = entry }
        return table
    }()

    /// The row of a declared id; nil for an id graph v3 does not declare.
    public static func entry(_ id: String) -> Entry? { byID[id] }
}
