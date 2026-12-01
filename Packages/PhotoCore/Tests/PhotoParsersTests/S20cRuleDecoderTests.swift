import Foundation
import PhotoParsers
import Testing

/// S20c: the `virtualCopy ==` field of Library filter-rule format version 1 (S20 brief section 4.3:
/// "a Virtual copy attribute joins the filter bar"). Strict decode, canonical write and round trip;
/// an unknown operator needs a newer build; a non-boolean value is malformed. (An older build reads
/// the field as unknown: "needs a newer TruongRoom", never a partial evaluation.)
@Suite("S20c LibraryRuleDecoder: virtualCopy")
struct S20cRuleDecoderTests {
    static func rule(_ condition: String) -> [UInt8] {
        Array(#"{"match":"all","rules":[\#(condition)],"v":1}"#.utf8)
    }

    func failure(_ input: [UInt8]) -> ParseFailure? {
        do {
            _ = try LibraryRuleDecoder.decode(input)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    @Test("virtualCopy == true/false decodes, writes canonically and round-trips")
    func roundTrip() throws {
        for value in [true, false] {
            let bytes = Self.rule(#"{"field":"virtualCopy","op":"==","value":\#(value)}"#)
            let parsed = try LibraryRuleDecoder.decode(bytes)
            #expect(parsed.rules == [.condition(.virtualCopy(value))])
            #expect(LibraryRuleWriter.encode(parsed) == bytes, "canonical bytes")
            #expect(try LibraryRuleDecoder.decode(LibraryRuleWriter.encode(parsed)) == parsed)
        }
        // Key order on input does not matter; the writer's order is canonical.
        let shuffled = Array(#"{"v":1,"rules":[{"value":true,"op":"==","field":"virtualCopy"}],"match":"all"}"#.utf8)
        #expect(LibraryRuleWriter.encode(try LibraryRuleDecoder.decode(shuffled)) == Self.rule(#"{"field":"virtualCopy","op":"==","value":true}"#))
    }

    @Test("Rejections: another operator is unsupported; a non-boolean value is malformed")
    func rejections() {
        #expect(failure(Self.rule(#"{"field":"virtualCopy","op":"in","value":[true]}"#))?.kind == .unsupported)
        #expect(failure(Self.rule(#"{"field":"virtualCopy","op":"==","value":"yes"}"#))?.kind == .malformed)
        #expect(failure(Self.rule(#"{"field":"virtualCopy","op":"==","value":1}"#))?.kind == .malformed)
        #expect(failure(Self.rule(#"{"field":"virtualCopy","op":"==","value":true,"extra":0}"#))?.kind == .malformed)
    }
}
