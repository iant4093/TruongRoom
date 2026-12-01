/// `caAuto` version 1 (OP-CA-AUTO-1; S17c; S17 brief section 5 with the S17c encoding), parsed
/// from untrusted recipe bytes. PhotoParsers imports no project module, so the values are returned
/// in a plain structure; the catalog codec maps them to Domain values (which validate again).
///
/// `caAuto.params` is exactly `{enabled, resolved}`:
/// - `enabled`: a boolean;
/// - `resolved`: null (pending: on, not estimated yet), or exactly
///   `{c1B, c1R, c3B, c3R, status}` with `status` `"estimated"` and four finite numbers within
///   ±0.01 (the storage bound; the acceptance bound is the estimator's), or exactly `{status}` with
///   `status` `"skipped:lowEdges"`, `"rejected:bounds"` or `"rejected:residual"`.
/// Off with no estimate (`{"enabled":false,"resolved":null}`) is malformed: identity is encoded as
/// no operation.
///
/// `caAuto` version 2 (OP-CA-AUTO-1 v2, ADR-131) has the same `params`, except that an estimated
/// `resolved` is exactly `{c1B, c1R, c3B, c3R, status, txB, txR, tyB, tyR}`: the four translations
/// are finite numbers within ±4 source px (the storage bound; the acceptance bound is 1 px on the
/// length). A version-1 result has no translation keys (and decodes with translation 0).
public struct ParsedCAAuto: Sendable, Hashable {
    public struct Resolution: Sendable, Hashable {
        public let status: String
        public let c1R: Double
        public let c3R: Double
        public let c1B: Double
        public let c3B: Double
        /// v2: translations (0 in a version-1 result).
        public let txR: Double
        public let tyR: Double
        public let txB: Double
        public let tyB: Double

        public init(status: String, c1R: Double, c3R: Double, c1B: Double, c3B: Double, txR: Double = 0, tyR: Double = 0, txB: Double = 0,
                    tyB: Double = 0) {
            self.status = status
            self.c1R = c1R
            self.c3R = c3R
            self.c1B = c1B
            self.c3B = c3B
            self.txR = txR
            self.tyR = tyR
            self.txB = txB
            self.tyB = tyB
        }
    }

    public let enabled: Bool
    public let resolved: Resolution?
    /// The operation version (1 or 2).
    public let version: Int

    public init(enabled: Bool, resolved: Resolution?, version: Int = 1) {
        self.enabled = enabled
        self.resolved = resolved
        self.version = version
    }
}

extension RecipeDecoder {
    public static let caAutoKeys: Set<String> = ["enabled", "resolved"]
    public static let caAutoEstimatedKeys: Set<String> = ["c1B", "c1R", "c3B", "c3R", "status"]
    /// v2: an estimated result's keys.
    public static let caAutoEstimatedKeysV2: Set<String> = ["c1B", "c1R", "c3B", "c3R", "status", "txB", "txR", "tyB", "tyR"]
    /// The statuses PhotoDomain's `CAAutoStatus` declares (a Domain test compares the two lists).
    public static let caAutoStatuses: Set<String> = ["estimated", "skipped:lowEdges", "rejected:bounds", "rejected:residual"]
    /// PhotoDomain `CAAutoResolution.storageBound`.
    public static let caAutoCoefficientBound = 0.01
    /// PhotoDomain `CAAutoResolution.translationStorageBound` (source px).
    public static let caAutoTranslationBound = 4.0

    /// `caAuto` version 1 or 2 (see ``ParsedCAAuto``).
    static func caAutoOperation(_ value: StrictJSONValue?, version: Int = 1) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "caAuto params must be an object") }
        try requireKeys(params, caAutoKeys, context: "caAuto params")
        guard case .bool(let enabled) = params["enabled"] else { throw ParseFailure(.malformed, "caAuto enabled must be a boolean") }
        var resolution: ParsedCAAuto.Resolution?
        switch params["resolved"] {
        case .null?:
            resolution = nil
        case .object(let resolved)?:
            guard case .string(let status) = resolved["status"], caAutoStatuses.contains(status) else {
                throw ParseFailure(.malformed, "caAuto status is not a known value")
            }
            if status == "estimated", version >= 2 {
                try requireKeys(resolved, caAutoEstimatedKeysV2, context: "caAuto resolved")
                resolution = ParsedCAAuto.Resolution(
                    status: status, c1R: try caAutoCoefficient(resolved["c1R"]), c3R: try caAutoCoefficient(resolved["c3R"]),
                    c1B: try caAutoCoefficient(resolved["c1B"]), c3B: try caAutoCoefficient(resolved["c3B"]),
                    txR: try caAutoTranslation(resolved["txR"]), tyR: try caAutoTranslation(resolved["tyR"]),
                    txB: try caAutoTranslation(resolved["txB"]), tyB: try caAutoTranslation(resolved["tyB"])
                )
            } else if status == "estimated" {
                try requireKeys(resolved, caAutoEstimatedKeys, context: "caAuto resolved")
                resolution = ParsedCAAuto.Resolution(
                    status: status, c1R: try caAutoCoefficient(resolved["c1R"]), c3R: try caAutoCoefficient(resolved["c3R"]),
                    c1B: try caAutoCoefficient(resolved["c1B"]), c3B: try caAutoCoefficient(resolved["c3B"])
                )
            } else {
                try requireKeys(resolved, ["status"], context: "caAuto resolved")
                resolution = ParsedCAAuto.Resolution(status: status, c1R: 0, c3R: 0, c1B: 0, c3B: 0)
            }
        default:
            throw ParseFailure(.malformed, "caAuto resolved must be an object or null")
        }
        guard enabled || resolution != nil else {
            throw ParseFailure(.malformed, "caAuto off without an estimate is encoded as no operation")
        }
        return .caAuto(ParsedCAAuto(enabled: enabled, resolved: resolution, version: version))
    }

    static func caAutoTranslation(_ value: StrictJSONValue?) throws(ParseFailure) -> Double {
        guard case .number(let number) = value, number.value.isFinite, abs(number.value) <= caAutoTranslationBound else {
            throw ParseFailure(.malformed, "caAuto translations must be finite numbers within ±\(caAutoTranslationBound)")
        }
        return number.value
    }

    static func caAutoCoefficient(_ value: StrictJSONValue?) throws(ParseFailure) -> Double {
        guard case .number(let number) = value, number.value.isFinite, abs(number.value) <= caAutoCoefficientBound else {
            throw ParseFailure(.malformed, "caAuto coefficients must be finite numbers within ±\(caAutoCoefficientBound)")
        }
        return number.value
    }
}
