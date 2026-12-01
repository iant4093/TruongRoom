/// The bounded, typed reader of a camera look file, `truongroom.cameralook` format 1 (S18a; S18
/// operator sheet sections 1 "Validation of a look file's numbers" and 2). A look file is external
/// bytes (a bundled resource, or a test-launch folder), so it is parsed like every other on-disk
/// input (document 26 GAP-26): portable, bounded, typed failures, **never a partial look**, seeded
/// mutation tests on macOS and the Linux libFuzzer target `FuzzCameraLook`.
///
/// One JSON object with **exactly** these keys (every object below likewise):
///
///     format              "truongroom.cameralook"
///     formatVersion       1 (another positive integer: `unsupportedVersion`)
///     id                  1…64 bytes of [a-z0-9.-]
///     version             integer 1…65535
///     displayName         1…64 UTF-8 bytes, no character below U+0020, not blank
///     style               1…32 UTF-8 bytes, same rule
///     algorithm           {operator: "OP-LOOK-1", toneMode: "perChannel" | "luminance", version: 1}
///     applicability       {decoderVersions: 1…16 distinct tokens, make, model: 1…256 bytes not blank,
///                          providerID: token, sourceKinds: ["raw"]}
///     matrix              3 rows of 3 numbers
///     neutralConstrained  boolean
///     toneCurve           1025 numbers
///     residual            {size: 9 | 17 | 33, values: size³·3 numbers}
///     provenance          {contains, fitReport, method, osRawIdentity: ≤ 512 bytes; license: 1…64 bytes;
///                          source: "project-made" | "public-domain" | "user-made"}
///     qualification       {evidence: string 1…256 bytes | null, status: "qualified" | "unqualified"}
///                         (`qualified` needs evidence)
///
/// Strict JSON (UTF-8, no BOM, no duplicate key, finite numbers, nothing after the value); at most
/// 2 MiB, depth 6, 110,000 values. A number is decimal text with at most 9 significant digits; it
/// is parsed to Float64 and the two tables are stored as Float32 (the matrix stays Float64).
///
/// **Numeric rules** (each a typed `invalidTable(rule)`; the bounds marked *(tune)* in the sheet
/// are constants here and change only with before/after evidence):
///
/// | Rule | Bound |
/// |---|---|
/// | matrix | finite, each entry in [−1, 2], each row sum within 1×10⁻⁹ of 1 |
/// | tone | T[0] = 0 and T[1024] = 1 exactly; strictly increasing; every segment slope in [0.25, 4] |
/// | residual | \|value\| ≤ 0.25; with `neutralConstrained` the N diagonal nodes are exactly 0 |
/// | fold | for each of the 6·(N−1)³ tetrahedra, mapped volume ÷ source volume in [0.10, 10] |
/// | Jacobian | for each of the same tetrahedra, the symmetric part of the Jacobian of q → q + R(q) has every eigenvalue above 0.10 |
/// | Jacobian outside the cube | the same test in the 26 regions around the cube, where the evaluator adds the residual of the clamped point: the Jacobian with the clamped axes' residual columns set to 0, on every triangle of the 6 faces, every grid edge of the 12 edges, and the 8 corners |
///
/// The fold check is a necessary condition for an invertible, banding-free table, not a proof of
/// visual quality, and it does not stop a table that turns colour differences around (a strong
/// local hue twist keeps its volume). The Jacobian rules do: with them, for any two encoded
/// triples a, b — inside the unit cube or outside it, where over-range and out-of-gamut pixels
/// are — ⟨u(a) − u(b), a − b⟩ ≥ 0.10·|a − b|², so along any straight line the residual stage's
/// output never doubles back (T-LK-7). The content hash is the SHA-256 of the file's bytes.
public struct ParsedCameraLook: Sendable, Hashable {
    public let id: String
    public let version: Int
    public let displayName: String
    public let style: String
    /// "perChannel" or "luminance".
    public let toneMode: String
    public let make: String
    public let model: String
    public let providerID: String
    public let decoderVersions: [String]
    public let sourceKinds: [String]
    /// Row-major 3×3, Float64 as parsed.
    public let matrix: [Double]
    public let neutralConstrained: Bool
    /// 1025 samples.
    public let tone: [Float]
    public let residualSize: Int
    /// Node index `(r·N + g)·N + b`, three values per node.
    public let residual: [Float]
    public let provenanceContains: String
    public let fitReport: String
    public let license: String
    public let method: String
    public let osRawIdentity: String
    /// "project-made", "public-domain" or "user-made".
    public let source: String
    /// "qualified" or "unqualified".
    public let qualificationStatus: String
    public let evidence: String?
    /// SHA-256 of the file's bytes, 64 lowercase hexadecimal digits.
    public let sha256: String
    /// The smallest mapped/source tetrahedron volume ratio found by the fold check (≥ 0.10).
    public let minimumFoldRatio: Double
}

/// The numeric rule a look file broke.
public enum CameraLookTableRule: String, Sendable, Hashable, CaseIterable {
    case matrixRange
    case matrixRowSum
    case toneEndpoints
    case toneMonotone
    case toneSlope
    case residualRange
    case residualNeutral
    case residualFold
    case residualJacobian
    case residualJacobianOutside
}

/// Why a look file was refused (operator sheet section 2 "Typed failures").
public enum CameraLookFileFailure: Error, Sendable, Hashable, CustomStringConvertible {
    case tooLarge(bytes: Int)
    case malformed(String)
    case missing(field: String)
    case badNumber(String)
    case limitExceeded(String)
    case unsupportedVersion(String)
    case invalidTable(rule: CameraLookTableRule, detail: String)

    /// The same failure in the parsers' common vocabulary.
    public var parseFailure: ParseFailure {
        switch self {
        case .tooLarge(let bytes):
            ParseFailure(.limitExceeded, "look file is \(bytes) bytes; at most \(CameraLookFileParser.maximumBytes) allowed")
        case .malformed(let reason): ParseFailure(.malformed, "look file: \(reason)")
        case .missing(let field): ParseFailure(.malformed, "look file: missing \(field)")
        case .badNumber(let reason): ParseFailure(.malformed, "look file: bad number: \(reason)")
        case .limitExceeded(let reason): ParseFailure(.limitExceeded, "look file: \(reason)")
        case .unsupportedVersion(let reason): ParseFailure(.unsupported, "look file: \(reason)")
        case .invalidTable(let rule, let detail): ParseFailure(.malformed, "look file: invalid table (\(rule.rawValue)): \(detail)")
        }
    }

    public var description: String { parseFailure.description }

    /// A short name of the failure case (ledgers, test expectations, the Python reader's outcome).
    public var outcome: String {
        switch self {
        case .tooLarge: "tooLarge"
        case .malformed: "malformed"
        case .missing: "missing"
        case .badNumber: "badNumber"
        case .limitExceeded: "limitExceeded"
        case .unsupportedVersion: "unsupportedVersion"
        case .invalidTable(let rule, _): "invalidTable:\(rule.rawValue)"
        }
    }
}

public enum CameraLookFileParser {
    public static let format = "truongroom.cameralook"
    public static let formatVersion: Int64 = 1
    public static let algorithmOperator = "OP-LOOK-1"
    public static let algorithmVersion: Int64 = 1
    public static let maximumBytes = 2 << 20
    public static let limits = StrictJSONLimits(maximumBytes: maximumBytes, maximumDepth: 6, maximumValues: 110_000, maximumNumberLength: 32)
    public static let maximumSignificantDigits = 9
    public static let toneSamples = 1025
    public static let residualSizes: Set<Int64> = [9, 17, 33]
    public static let toneModes: Set<String> = ["perChannel", "luminance"]
    public static let sources: Set<String> = ["project-made", "public-domain", "user-made"]
    public static let statuses: Set<String> = ["qualified", "unqualified"]
    public static let sourceKinds: [String] = ["raw"]

    // The numeric bounds (operator sheet section 1; *(tune)* constants change only with evidence).
    public static let matrixRange: ClosedRange<Double> = -1...2
    public static let rowSumTolerance = 1e-9
    public static let toneSlopeRange: ClosedRange<Double> = 0.25...4
    public static let residualLimit = 0.25
    public static let foldRatioRange: ClosedRange<Double> = 0.10...10
    /// *(tune)* The margin ε of the Jacobian rule: every eigenvalue of the symmetric part of the
    /// residual stage's Jacobian must be above it. 0.10 is the fold rule's lower bound read per
    /// direction: for a compression along one direction alone (Jacobian diag(λ, 1, 1) in some
    /// basis) the volume ratio and the smallest eigenvalue are the same number λ, so the two rules
    /// then refuse the same tables; what this rule adds is the limit on turning (a pure local
    /// rotation by θ has eigenvalue cos θ: refused from about 84°). It is far above what Float32
    /// storage can move an eigenvalue by (at most 2⁻²⁷ per stored value, 2⁻²¹ per Jacobian entry at
    /// N = 33, under 2 × 10⁻⁶ in an eigenvalue), so rounding a designed table cannot flip the rule
    /// unless the design already sits on the margin.
    public static let jacobianMargin = 0.10

    static let topLevelKeys: Set<String> = [
        "algorithm", "applicability", "displayName", "format", "formatVersion", "id", "matrix", "neutralConstrained", "provenance",
        "qualification", "residual", "style", "toneCurve", "version",
    ]

    /// Parses and validates one look file. The result is complete and valid, or nothing.
    public static func parse(_ bytes: [UInt8]) throws(CameraLookFileFailure) -> ParsedCameraLook {
        guard bytes.count <= maximumBytes else { throw .tooLarge(bytes: bytes.count) }
        let document: StrictJSONValue
        do throws(ParseFailure) {
            document = try StrictJSON.parse(bytes, limits: limits)
        } catch {
            throw error.kind == .limitExceeded ? CameraLookFileFailure.limitExceeded(error.reason) : CameraLookFileFailure.malformed(error.reason)
        }
        guard case .object(let root) = document else { throw .malformed("a look file must be a JSON object") }

        // Format and version first, so a newer file is "unsupported", not "malformed".
        guard let formatValue = root["format"] else { throw .missing(field: "look.format") }
        guard case .string(let format) = formatValue else { throw .malformed("format must be a string") }
        guard format == Self.format else { throw .malformed("format is not \(Self.format)") }
        let fileVersion = try integer(root, "formatVersion", context: "look", range: 1...Int64(Int32.max))
        guard fileVersion == formatVersion else {
            throw .unsupportedVersion("format version \(fileVersion); this build reads \(formatVersion)")
        }
        try requireKeys(root, topLevelKeys, context: "look")

        let id = try string(root, "id", context: "look", maximumBytes: 64)
        guard isLookID(id) else { throw .malformed("id is not 1 to 64 characters of a-z, 0-9, dot and hyphen") }
        let version = try integer(root, "version", context: "look", range: 1...65535)
        let displayName = try text(root, "displayName", context: "look", maximumBytes: 64)
        let style = try text(root, "style", context: "look", maximumBytes: 32)

        let algorithm = try object(root, "algorithm", context: "look")
        try requireKeys(algorithm, ["operator", "toneMode", "version"], context: "algorithm")
        guard try string(algorithm, "operator", context: "algorithm", maximumBytes: 32) == algorithmOperator else {
            throw .unsupportedVersion("the operator is not \(algorithmOperator)")
        }
        let algorithmNumber = try integer(algorithm, "version", context: "algorithm", range: 1...Int64(Int32.max))
        guard algorithmNumber == algorithmVersion else {
            throw .unsupportedVersion("\(algorithmOperator) version \(algorithmNumber); this build implements \(algorithmVersion)")
        }
        let toneMode = try string(algorithm, "toneMode", context: "algorithm", maximumBytes: 32)
        guard toneModes.contains(toneMode) else { throw .malformed("toneMode is not perChannel or luminance") }

        let applicability = try object(root, "applicability", context: "look")
        try requireKeys(applicability, ["decoderVersions", "make", "model", "providerID", "sourceKinds"], context: "applicability")
        let make = try text(applicability, "make", context: "applicability", maximumBytes: 256)
        let model = try text(applicability, "model", context: "applicability", maximumBytes: 256)
        let providerID = try string(applicability, "providerID", context: "applicability", maximumBytes: 64)
        guard isToken(providerID) else { throw .malformed("providerID is not a printable ASCII token") }
        let decoderVersions = try tokens(applicability, "decoderVersions", context: "applicability", maximumCount: 16)
        guard !decoderVersions.isEmpty else { throw .malformed("decoderVersions is empty") }
        let kinds = try tokens(applicability, "sourceKinds", context: "applicability", maximumCount: 4)
        guard kinds == sourceKinds else { throw .malformed("sourceKinds must be [raw] in format 1") }

        guard case .bool(let neutralConstrained)? = root["neutralConstrained"] else { throw .malformed("neutralConstrained must be a boolean") }

        let provenance = try object(root, "provenance", context: "look")
        try requireKeys(provenance, ["contains", "fitReport", "license", "method", "osRawIdentity", "source"], context: "provenance")
        let source = try string(provenance, "source", context: "provenance", maximumBytes: 32)
        guard sources.contains(source) else { throw .malformed("provenance source is not project-made, public-domain or user-made") }
        let license = try text(provenance, "license", context: "provenance", maximumBytes: 64)

        let qualification = try object(root, "qualification", context: "look")
        try requireKeys(qualification, ["evidence", "status"], context: "qualification")
        let status = try string(qualification, "status", context: "qualification", maximumBytes: 32)
        guard statuses.contains(status) else { throw .malformed("qualification status is not qualified or unqualified") }
        let evidence: String?
        switch qualification["evidence"] {
        case .null?: evidence = nil
        case .string?: evidence = try text(qualification, "evidence", context: "qualification", maximumBytes: 256)
        default: throw .malformed("qualification evidence must be a string or null")
        }
        // `qualified` is a claim: it must point at its recorded evidence (hard rule 6).
        guard status != "qualified" || evidence != nil else { throw .malformed("a qualified look without evidence") }

        // Numbers.
        guard case .array(let rows)? = root["matrix"], rows.count == 3 else { throw .malformed("matrix must have 3 rows") }
        var matrix: [Double] = []
        matrix.reserveCapacity(9)
        for row in rows {
            guard case .array(let entries) = row, entries.count == 3 else { throw .malformed("a matrix row must have 3 numbers") }
            for entry in entries { matrix.append(try number(entry, context: "matrix")) }
        }
        guard case .array(let toneValues)? = root["toneCurve"] else { throw .malformed("toneCurve must be an array") }
        guard toneValues.count == toneSamples else { throw .malformed("toneCurve must have \(toneSamples) samples") }
        var tone = [Float](repeating: 0, count: toneSamples)
        for (index, value) in toneValues.enumerated() { tone[index] = Float(try number(value, context: "toneCurve")) }

        let residualObject = try object(root, "residual", context: "look")
        try requireKeys(residualObject, ["size", "values"], context: "residual")
        guard case .number(let sizeNumber)? = residualObject["size"], let size = sizeNumber.int64, residualSizes.contains(size) else {
            throw .malformed("residual size must be 9, 17 or 33")
        }
        guard case .array(let residualValues)? = residualObject["values"] else { throw .malformed("residual values must be an array") }
        let n = Int(size)
        guard residualValues.count == n * n * n * 3 else { throw .malformed("residual must have \(n * n * n * 3) values for size \(n)") }
        var residual = [Float](repeating: 0, count: residualValues.count)
        for (index, value) in residualValues.enumerated() { residual[index] = Float(try number(value, context: "residual")) }

        try validate(matrix: matrix)
        try validate(tone: tone)
        try validate(residual: residual, size: n, neutralConstrained: neutralConstrained)
        let fold = minimumFoldRatio(residual: residual, size: n)
        guard fold.minimum >= foldRatioRange.lowerBound, fold.maximum <= foldRatioRange.upperBound else {
            throw .invalidTable(rule: .residualFold, detail: "a mapped tetrahedron has volume ratio outside 0.10...10")
        }
        guard residualJacobianIsPositive(residual: residual, size: n, margin: jacobianMargin) else {
            throw .invalidTable(rule: .residualJacobian, detail: "the residual table turns a colour difference around (symmetric Jacobian eigenvalue at or below 0.10)")
        }
        if let region = residualJacobianFailingRegionsOutsideCube(residual: residual, size: n, margin: jacobianMargin).first {
            throw .invalidTable(rule: .residualJacobianOutside,
                                detail: "outside the unit cube the residual table turns a colour difference around (region \(region))")
        }

        return ParsedCameraLook(
            id: id, version: Int(version), displayName: displayName, style: style, toneMode: toneMode, make: make, model: model,
            providerID: providerID, decoderVersions: decoderVersions, sourceKinds: kinds, matrix: matrix,
            neutralConstrained: neutralConstrained, tone: tone, residualSize: n, residual: residual,
            provenanceContains: try text(provenance, "contains", context: "provenance", maximumBytes: 512, allowEmpty: true),
            fitReport: try text(provenance, "fitReport", context: "provenance", maximumBytes: 512, allowEmpty: true),
            license: license, method: try text(provenance, "method", context: "provenance", maximumBytes: 512, allowEmpty: true),
            osRawIdentity: try text(provenance, "osRawIdentity", context: "provenance", maximumBytes: 512, allowEmpty: true),
            source: source, qualificationStatus: status, evidence: evidence, sha256: hex(ParserSHA256.digest(bytes)),
            minimumFoldRatio: fold.minimum
        )
    }

    // MARK: Numeric rules

    static func validate(matrix: [Double]) throws(CameraLookFileFailure) {
        for value in matrix where !value.isFinite || !matrixRange.contains(value) {
            throw .invalidTable(rule: .matrixRange, detail: "a matrix entry is outside -1...2")
        }
        for row in 0..<3 {
            let sum = matrix[row * 3] + matrix[row * 3 + 1] + matrix[row * 3 + 2]
            guard abs(sum - 1) <= rowSumTolerance else {
                throw .invalidTable(rule: .matrixRowSum, detail: "matrix row \(row) does not sum to 1")
            }
        }
    }

    static func validate(tone: [Float]) throws(CameraLookFileFailure) {
        guard tone[0] == 0, tone[tone.count - 1] == 1 else {
            throw .invalidTable(rule: .toneEndpoints, detail: "the tone table must start at 0 and end at 1")
        }
        let scale = Double(tone.count - 1)
        for index in 0..<(tone.count - 1) {
            let lower = tone[index], upper = tone[index + 1]
            guard lower.isFinite, upper.isFinite, upper > lower else {
                throw .invalidTable(rule: .toneMonotone, detail: "the tone table is not strictly increasing at sample \(index)")
            }
            let slope = (Double(upper) - Double(lower)) * scale
            guard toneSlopeRange.contains(slope) else {
                throw .invalidTable(rule: .toneSlope, detail: "the tone table's slope is outside 0.25...4 at sample \(index)")
            }
        }
    }

    static func validate(residual: [Float], size n: Int, neutralConstrained: Bool) throws(CameraLookFileFailure) {
        for value in residual where !value.isFinite || abs(Double(value)) > residualLimit {
            throw .invalidTable(rule: .residualRange, detail: "a residual value is outside -0.25...0.25")
        }
        guard neutralConstrained else { return }
        for d in 0..<n {
            let base = ((d * n + d) * n + d) * 3
            guard residual[base] == 0, residual[base + 1] == 0, residual[base + 2] == 0 else {
                throw .invalidTable(rule: .residualNeutral, detail: "diagonal node \(d) of a neutral-constrained residual is not 0")
            }
        }
    }

    /// The six tetrahedra of a cell as (a, b): the path 000 → a → b → 111 (the same split the
    /// evaluator interpolates in).
    static let tetrahedra: [(a: (Int, Int, Int), b: (Int, Int, Int))] = [
        ((1, 0, 0), (1, 1, 0)), ((1, 0, 0), (1, 0, 1)), ((0, 0, 1), (1, 0, 1)),
        ((0, 0, 1), (0, 1, 1)), ((0, 1, 0), (0, 1, 1)), ((0, 1, 0), (1, 1, 0)),
    ]

    /// The smallest and largest ratio (volume of the mapped tetrahedron under q → q + R(q)) ÷
    /// (source volume) over all 6·(N−1)³ tetrahedra. A ratio ≤ 0 is a fold.
    public static func minimumFoldRatio(residual: [Float], size n: Int) -> (minimum: Double, maximum: Double) {
        let step = 1 / Double(n - 1)
        func mapped(_ i: Int, _ j: Int, _ k: Int) -> (Double, Double, Double) {
            let base = ((i * n + j) * n + k) * 3
            return (Double(i) * step + Double(residual[base]), Double(j) * step + Double(residual[base + 1]),
                    Double(k) * step + Double(residual[base + 2]))
        }
        func determinant(_ r0: (Double, Double, Double), _ r1: (Double, Double, Double), _ r2: (Double, Double, Double)) -> Double {
            r0.0 * (r1.1 * r2.2 - r1.2 * r2.1) - r0.1 * (r1.0 * r2.2 - r1.2 * r2.0) + r0.2 * (r1.0 * r2.1 - r1.1 * r2.0)
        }
        func difference(_ p: (Double, Double, Double), _ q: (Double, Double, Double)) -> (Double, Double, Double) {
            (p.0 - q.0, p.1 - q.1, p.2 - q.2)
        }
        var minimum = Double.infinity, maximum = -Double.infinity
        for i in 0..<(n - 1) {
            for j in 0..<(n - 1) {
                for k in 0..<(n - 1) {
                    let p0 = mapped(i, j, k), p3 = mapped(i + 1, j + 1, k + 1)
                    for (a, b) in tetrahedra {
                        let p1 = mapped(i + a.0, j + a.1, k + a.2), p2 = mapped(i + b.0, j + b.1, k + b.2)
                        let sourceA = (Double(a.0) * step, Double(a.1) * step, Double(a.2) * step)
                        let sourceB = (Double(b.0 - a.0) * step, Double(b.1 - a.1) * step, Double(b.2 - a.2) * step)
                        let sourceC = (Double(1 - b.0) * step, Double(1 - b.1) * step, Double(1 - b.2) * step)
                        let ratio = determinant(difference(p1, p0), difference(p2, p1), difference(p3, p2))
                            / determinant(sourceA, sourceB, sourceC)
                        // A NaN ratio (it cannot arise from finite, bounded values) counts as a fold.
                        guard ratio.isFinite else { return (-Double.infinity, Double.infinity) }
                        minimum = min(minimum, ratio)
                        maximum = max(maximum, ratio)
                    }
                }
            }
        }
        return (minimum, maximum)
    }

    /// The Jacobian rule (operator sheet section 1, added with the pre-build review of S18a).
    ///
    /// **Map and domain.** The residual stage in table coordinates, u(q) = q + R(q) for q in the
    /// unit cube [0, 1]³, with R interpolated exactly as the evaluator does: linear on each of the
    /// 6·(N−1)³ tetrahedra of the Kuhn split (`tetrahedra`: the path 000 → a → b → 111 of a cell).
    /// On one tetrahedron the Jacobian is therefore one constant matrix. Each edge of the path
    /// moves along one axis by h = 1/(N−1), so the column of that axis is
    ///
    ///     J[·][axis] = e_axis + (R(edge end) − R(edge start)) · (N − 1)
    ///
    /// with the stored Float32 residual values widened to Float64.
    ///
    /// **Rule.** With M = (J + Jᵀ)/2, the matrix M − margin·I must be positive definite, decided
    /// by its three leading principal minors (all > 0; additions and multiplications only, so the
    /// decision is the same on every platform). That is: the smallest eigenvalue of M is above
    /// `margin`. A NaN fails. The tone table, the matrix and the region outside the cube (where
    /// the evaluator clamps q) are not part of this rule.
    ///
    /// **What it guarantees.** For a, b in the cube, u(b) − u(a) is the integral of J·(b − a)
    /// along the segment, so ⟨u(b) − u(a), b − a⟩ ≥ margin·|b − a|²: the output's projection on
    /// the direction of travel always advances.
    public static func residualJacobianIsPositive(residual: [Float], size n: Int, margin: Double) -> Bool {
        let scale = Double(n - 1)
        func node(_ i: Int, _ j: Int, _ k: Int) -> (Double, Double, Double) {
            let base = ((i * n + j) * n + k) * 3
            return (Double(residual[base]), Double(residual[base + 1]), Double(residual[base + 2]))
        }
        func axis(_ step: (Int, Int, Int)) -> Int { step.0 == 1 ? 0 : (step.1 == 1 ? 1 : 2) }
        func column(_ end: (Double, Double, Double), _ start: (Double, Double, Double)) -> (Double, Double, Double) {
            ((end.0 - start.0) * scale, (end.1 - start.1) * scale, (end.2 - start.2) * scale)
        }
        for i in 0..<(n - 1) {
            for j in 0..<(n - 1) {
                for k in 0..<(n - 1) {
                    let r0 = node(i, j, k), r3 = node(i + 1, j + 1, k + 1)
                    for (a, b) in tetrahedra {
                        let r1 = node(i + a.0, j + a.1, k + a.2), r2 = node(i + b.0, j + b.1, k + b.2)
                        let first = axis(a), second = axis((b.0 - a.0, b.1 - a.1, b.2 - a.2))
                        // dR/dq: the three edges of the path give the columns of their axes.
                        let edges = (column(r1, r0), column(r2, r1), column(r3, r2))
                        func ofAxis(_ index: Int) -> (Double, Double, Double) {
                            index == first ? edges.0 : (index == second ? edges.1 : edges.2)
                        }
                        let x = ofAxis(0), y = ofAxis(1), z = ofAxis(2)
                        guard symmetricPartIsAbove(margin, x: x, y: y, z: z) else { return false }
                    }
                }
            }
        }
        return true
    }

    /// True when M − margin·I is positive definite, M the symmetric part of I + [x y z] and x, y, z
    /// the columns ∂R/∂q₀, ∂R/∂q₁, ∂R/∂q₂ (x.1 is ∂R₁/∂q₀, and so on): the three leading principal
    /// minors are all above 0. A NaN fails.
    static func symmetricPartIsAbove(_ margin: Double, x: (Double, Double, Double), y: (Double, Double, Double), z: (Double, Double, Double)) -> Bool {
        let m00 = 1 + x.0 - margin, m11 = 1 + y.1 - margin, m22 = 1 + z.2 - margin
        let m01 = (y.0 + x.1) / 2, m02 = (z.0 + x.2) / 2, m12 = (z.1 + y.2) / 2
        let minor2 = m00 * m11 - m01 * m01
        let minor3 = m00 * (m11 * m22 - m12 * m12) - m01 * (m01 * m22 - m12 * m02) + m02 * (m01 * m12 - m11 * m02)
        return m00 > 0 && minor2 > 0 && minor3 > 0
    }

    /// The Jacobian rule outside the unit cube (operator sheet section 1; decided with the pre-build
    /// review: an accepted look must not fold for encoded values below 0 or above 1, where
    /// over-range and out-of-gamut pixels are).
    ///
    /// **Map and domain.** Outside the cube the evaluator adds the residual of the clamped point:
    /// u(t) = t + R(clamp(t)). Space outside the cube is 26 regions, one per non-empty set of axes
    /// each clamped low (0) or high (1). In a region the clamped axes do not move the clamped
    /// point, so the Jacobian is I + (∂R/∂q along the **free** axes, taken on the cube's boundary;
    /// the clamped axes' columns are 0):
    ///
    /// - **6 faces** (one axis clamped): R on the face is linear on each triangle of the face's
    ///   own grid — a cell face split by its diagonal, exactly as the tetrahedra that touch the
    ///   face split it — so 2·(N−1)² matrices per face, each with the two free axes' columns from
    ///   the triangle's two edges.
    /// - **12 edges** (two axes clamped): N−1 matrices per edge, the one free axis' column from
    ///   each grid edge.
    /// - **8 corners** (all clamped): the residual is constant, the Jacobian is I.
    ///
    /// 12·(N−1)² + 12·(N−1) + 8 matrices in all (12,680 at N = 33, beside the 196,608 inside the
    /// cube). **Rule:** the same test with the same margin as inside the cube (M − margin·I
    /// positive definite). Returns the regions that fail, named by their clamped axes and sides —
    /// "b1" is the face beyond blue = 1, "r0g1" an edge, "r0g0b0" a corner — in a fixed order
    /// (faces, edges, corners); empty when the table passes.
    ///
    /// With both rules, u is continuous and piecewise linear on all of encoded space with every
    /// piece's symmetric part above the margin, so ⟨u(b) − u(a), b − a⟩ ≥ margin·|b − a|² for any
    /// two encoded triples.
    public static func residualJacobianFailingRegionsOutsideCube(residual: [Float], size n: Int, margin: Double) -> [String] {
        let scale = Double(n - 1)
        let names = ["r", "g", "b"]
        let zero = (0.0, 0.0, 0.0)
        func column(from start: [Int], to end: [Int]) -> (Double, Double, Double) {
            let a = ((start[0] * n + start[1]) * n + start[2]) * 3, b = ((end[0] * n + end[1]) * n + end[2]) * 3
            return ((Double(residual[b]) - Double(residual[a])) * scale, (Double(residual[b + 1]) - Double(residual[a + 1])) * scale,
                    (Double(residual[b + 2]) - Double(residual[a + 2])) * scale)
        }
        func stepped(_ node: [Int], _ axis: Int) -> [Int] {
            var moved = node
            moved[axis] += 1
            return moved
        }
        /// The test for one matrix: `columns[axis]` is that free axis' column; a clamped axis has none.
        func passes(_ columns: [Int: (Double, Double, Double)]) -> Bool {
            symmetricPartIsAbove(margin, x: columns[0] ?? zero, y: columns[1] ?? zero, z: columns[2] ?? zero)
        }
        /// A region's name from its clamped (axis, high side) pairs, in axis order.
        func name(_ sides: [(Int, Bool)]) -> String {
            sides.sorted { $0.0 < $1.0 }.map { names[$0.0] + ($0.1 ? "1" : "0") }.joined()
        }
        var failing: [String] = []
        // Faces: one axis clamped; the two triangles of each face cell.
        for clamped in 0..<3 {
            let free = (0..<3).filter { $0 != clamped }
            for high in [false, true] {
                var ok = true
                for i in 0..<(n - 1) where ok {
                    for j in 0..<(n - 1) {
                        var origin = [0, 0, 0]
                        origin[clamped] = high ? n - 1 : 0
                        origin[free[0]] = i
                        origin[free[1]] = j
                        let alongFirst = stepped(origin, free[0]), alongSecond = stepped(origin, free[1])
                        let far = stepped(alongFirst, free[1])
                        guard passes([free[0]: column(from: origin, to: alongFirst), free[1]: column(from: alongFirst, to: far)]),
                              passes([free[1]: column(from: origin, to: alongSecond), free[0]: column(from: alongSecond, to: far)])
                        else {
                            ok = false
                            break
                        }
                    }
                }
                if !ok { failing.append(name([(clamped, high)])) }
            }
        }
        // Edges: two axes clamped; each grid edge along the free axis.
        for free in 0..<3 {
            let clamped = (0..<3).filter { $0 != free }
            for firstHigh in [false, true] {
                for secondHigh in [false, true] {
                    var ok = true
                    for i in 0..<(n - 1) {
                        var origin = [0, 0, 0]
                        origin[clamped[0]] = firstHigh ? n - 1 : 0
                        origin[clamped[1]] = secondHigh ? n - 1 : 0
                        origin[free] = i
                        guard passes([free: column(from: origin, to: stepped(origin, free))]) else {
                            ok = false
                            break
                        }
                    }
                    if !ok { failing.append(name([(clamped[0], firstHigh), (clamped[1], secondHigh)])) }
                }
            }
        }
        // Corners: everything clamped, the Jacobian is the identity (it fails only for a margin of 1 or more).
        if !passes([:]) {
            for corner in 0..<8 {
                let sides: [(Int, Bool)] = (0..<3).map { axis in (axis, (corner >> axis) & 1 == 1) }
                failing.append(name(sides))
            }
        }
        return failing
    }

    // MARK: JSON helpers

    static func requireKeys(_ object: StrictJSONObject, _ expected: Set<String>, context: String) throws(CameraLookFileFailure) {
        let keys = Set(object.keys)
        if let missing = expected.subtracting(keys).sorted().first { throw .missing(field: "\(context).\(missing)") }
        guard keys.subtracting(expected).isEmpty else { throw .malformed("\(context) has an unknown key") }
    }

    static func object(_ parent: StrictJSONObject, _ key: String, context: String) throws(CameraLookFileFailure) -> StrictJSONObject {
        guard let value = parent[key] else { throw .missing(field: "\(context).\(key)") }
        guard case .object(let object) = value else { throw .malformed("\(key) must be an object") }
        return object
    }

    static func string(_ parent: StrictJSONObject, _ key: String, context: String, maximumBytes: Int) throws(CameraLookFileFailure) -> String {
        guard let value = parent[key] else { throw .missing(field: "\(context).\(key)") }
        guard case .string(let text) = value else { throw .malformed("\(key) must be a string") }
        guard text.utf8.count <= maximumBytes else { throw .limitExceeded("\(key) is longer than \(maximumBytes) bytes") }
        return text
    }

    /// A display string: no character below U+0020 and, unless `allowEmpty`, not blank.
    static func text(_ parent: StrictJSONObject, _ key: String, context: String, maximumBytes: Int, allowEmpty: Bool = false)
        throws(CameraLookFileFailure) -> String {
        let value = try string(parent, key, context: context, maximumBytes: maximumBytes)
        guard value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else {
            throw .malformed("\(key) has a control character")
        }
        if !allowEmpty, value.unicodeScalars.allSatisfy({ $0 == " " }) { throw .malformed("\(key) is blank") }
        return value
    }

    static func integer(_ parent: StrictJSONObject, _ key: String, context: String, range: ClosedRange<Int64>) throws(CameraLookFileFailure) -> Int64 {
        guard let value = parent[key] else { throw .missing(field: "\(context).\(key)") }
        guard case .number(let number) = value, let integer = number.int64 else { throw .malformed("\(key) must be an integer") }
        guard range.contains(integer) else { throw .malformed("\(key) is outside \(range.lowerBound)...\(range.upperBound)") }
        return integer
    }

    static func tokens(_ parent: StrictJSONObject, _ key: String, context: String, maximumCount: Int) throws(CameraLookFileFailure) -> [String] {
        guard let value = parent[key] else { throw .missing(field: "\(context).\(key)") }
        guard case .array(let elements) = value else { throw .malformed("\(key) must be an array") }
        guard elements.count <= maximumCount else { throw .limitExceeded("\(key) has more than \(maximumCount) entries") }
        var result: [String] = []
        for element in elements {
            guard case .string(let token) = element, isToken(token) else { throw .malformed("\(key) entries must be printable ASCII tokens") }
            guard !result.contains(token) else { throw .malformed("\(key) has a duplicate entry") }
            result.append(token)
        }
        return result
    }

    /// One table number: finite decimal text with at most 9 significant digits.
    static func number(_ value: StrictJSONValue, context: String) throws(CameraLookFileFailure) -> Double {
        guard case .number(let number) = value else { throw .badNumber("\(context) has a value that is not a number") }
        guard significantDigits(number.text) <= maximumSignificantDigits else {
            throw .badNumber("\(context) has a number with more than \(maximumSignificantDigits) significant digits")
        }
        guard number.value.isFinite else { throw .badNumber("\(context) has a number that is not finite") }
        return number.value
    }

    /// The digits of the mantissa without its leading zeros (sign, point and exponent excluded).
    static func significantDigits(_ text: String) -> Int {
        var count = 0
        var leading = true
        for byte in text.utf8 {
            if byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E") { break }
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { continue }
            if leading, byte == UInt8(ascii: "0") { continue }
            leading = false
            count += 1
        }
        return count
    }

    public static func isLookID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 64 else { return false }
        return bytes.allSatisfy { byte in
            (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-")
        }
    }

    /// 1…64 printable ASCII characters without spaces.
    static func isToken(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= 64 && bytes.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    public static func isLowercaseSHA256(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    static func hex(_ digest: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(digest.count * 2)
        for byte in digest {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
