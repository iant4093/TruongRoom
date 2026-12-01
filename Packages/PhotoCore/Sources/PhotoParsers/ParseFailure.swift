/// Why a parser rejected its input. PhotoParsers depends on no other project module (it must
/// build on Linux for libFuzzer, document 26), so callers map this to `PhotoError` themselves:
/// on write a rejection is `invalidInput`; on read of stored bytes `malformed`/`limitExceeded`/
/// `integrity` are `integrityFailure` and `unsupported` is `unsupportedOperation`.
///
/// `reason` is a fixed phrase plus numbers. It never contains input text, so it is safe for
/// logs and evidence.
public struct ParseFailure: Error, Sendable, Hashable, CustomStringConvertible {
    public enum Kind: String, Sendable, Hashable {
        /// Not well-formed for the grammar or the schema (bad token, wrong type, unknown key).
        case malformed
        /// A declared bound was exceeded (size, depth, value count, length, inflation cap).
        case limitExceeded
        /// Well-formed, but a version, operation or feature this build does not implement.
        case unsupported
        /// Well-formed, but inconsistent with a value the caller expected (owner, checksum).
        case integrity
    }

    public let kind: Kind
    public let reason: String
    /// Byte offset of the failure in the input, when known.
    public let offset: Int?

    public init(_ kind: Kind, _ reason: String, offset: Int? = nil) {
        self.kind = kind
        self.reason = reason
        self.offset = offset
    }

    public var description: String {
        "\(kind.rawValue): \(reason)" + (offset.map { " at byte \($0)" } ?? "")
    }
}
