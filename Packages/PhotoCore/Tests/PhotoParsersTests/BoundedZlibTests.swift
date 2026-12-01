import Foundation
import PhotoParsers
import Testing

/// zlib framing with a hard inflation cap (document 30 DEFLATE rules; C5-4).
@Suite("BoundedZlib")
struct BoundedZlibTests {
    func failure(_ input: [UInt8], _ length: Int) -> ParseFailure? {
        do {
            _ = try BoundedZlib.inflate(input, decodedLength: length)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    static func sample(_ count: Int, seed: UInt64) -> [UInt8] {
        var generator = SplitMix64(seed: seed)
        // Compressible: runs with occasional random bytes.
        return (0..<count).map { index in index % 7 == 0 ? UInt8(truncatingIfNeeded: generator.next()) : UInt8(index / 97 % 251) }
    }

    @Test("Round trip at level 6; the stream is zlib framed (CMF 0x78)")
    func roundTrip() throws {
        for count in [1, 255, 4096, 262_144] {
            let input = Self.sample(count, seed: UInt64(count))
            let compressed = try BoundedZlib.deflate(input)
            #expect(compressed.first == 0x78, "zlib header, not raw DEFLATE or gzip")
            #expect(try BoundedZlib.inflate(compressed, decodedLength: count) == input)
        }
    }

    @Test("Overrun, short output, trailing bytes, truncation and corruption are rejected")
    func rejections() throws {
        let input = Self.sample(4096, seed: 7)
        let compressed = try BoundedZlib.deflate(input)
        #expect(failure(compressed, 4095)?.kind == .limitExceeded, "decodes to more than declared")
        #expect(failure(compressed, 4097)?.kind == .malformed, "decodes to fewer than declared")
        #expect(failure(compressed + [0x00], 4096)?.reason == "bytes follow the end of the zlib stream")
        #expect(failure(Array(compressed.dropLast(5)), 4096) != nil, "truncated")
        // All output present but the Adler-32 trailer missing: truncated, not an overrun.
        #expect(failure(Array(compressed.dropLast(4)), 4096)?.kind == .malformed, "trailer missing")
        var badChecksum = compressed
        badChecksum[badChecksum.count - 1] ^= 0xFF
        #expect(failure(badChecksum, 4096)?.kind == .integrity)
        var badHeader = compressed
        badHeader[0] = 0x1F
        #expect(failure(badHeader, 4096)?.kind == .integrity)
        #expect(failure(compressed, 0)?.kind == .limitExceeded)
        #expect(failure(compressed, BoundedZlib.maximumDecodedLength + 1)?.kind == .limitExceeded)
        #expect(failure([0x78, 0x9C], 10)?.kind == .malformed)
    }

    @Test("A decompression bomb never allocates past the declared length")
    func bomb() throws {
        let zeros = [UInt8](repeating: 0, count: 8 << 20)
        let compressed = try BoundedZlib.deflate(zeros)
        #expect(compressed.count < 20_000)
        #expect(failure(compressed, 1024)?.kind == .limitExceeded)
    }
}

/// SplitMix64 (Steele, Lea, Flood 2014): the tests' deterministic generator.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
