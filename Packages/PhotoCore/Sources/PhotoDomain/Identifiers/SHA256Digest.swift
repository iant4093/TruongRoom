import Foundation

/// A SHA-256 value: exactly 32 bytes, displayed as 64 lowercase hex digits (document 30).
///
/// Only the value type lives in the domain. Hashing lives in PhotoFiles (CryptoKit),
/// because PhotoDomain imports Foundation only.
public struct SHA256Digest: Hashable, Sendable, CustomStringConvertible, Codable {
    public static let byteCount = 32

    public let bytes: [UInt8]

    public init(bytes: some Collection<UInt8>) throws(PhotoError) {
        guard bytes.count == Self.byteCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "SHA-256 must be 32 bytes, got \(bytes.count)")
        }
        self.bytes = Array(bytes)
    }

    /// Parses exactly 64 hex digits. Uppercase input is accepted; output is lowercase.
    public init(hex: String) throws(PhotoError) {
        let utf8 = Array(hex.utf8)
        guard utf8.count == Self.byteCount * 2 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "SHA-256 hex must be 64 digits, got \(utf8.count)")
        }
        var result: [UInt8] = []
        result.reserveCapacity(Self.byteCount)
        var index = 0
        while index < utf8.count {
            guard let high = Self.nibble(utf8[index]), let low = Self.nibble(utf8[index + 1]) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "SHA-256 hex contains a non-hex digit")
            }
            result.append(high << 4 | low)
            index += 2
        }
        bytes = result
    }

    public var hex: String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public var description: String { hex }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let parsed = try? SHA256Digest(hex: text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "malformed SHA-256 hex")
        }
        self = parsed
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}
