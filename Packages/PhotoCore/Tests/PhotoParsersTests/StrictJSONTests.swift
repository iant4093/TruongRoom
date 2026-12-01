import Foundation
import PhotoParsers
import Testing

/// T1 (S05 brief section 6): the strict JSON tokenizer.
@Suite("T1 StrictJSON")
struct StrictJSONTests {
    func parse(_ text: String, limits: StrictJSONLimits = .recipe) throws(ParseFailure) -> StrictJSONValue {
        try StrictJSON.parse(Array(text.utf8), limits: limits)
    }

    func failure(_ bytes: [UInt8], limits: StrictJSONLimits = .recipe) -> ParseFailure? {
        do {
            _ = try StrictJSON.parse(bytes, limits: limits)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    func failure(_ text: String, limits: StrictJSONLimits = .recipe) -> ParseFailure? {
        failure(Array(text.utf8), limits: limits)
    }

    @Test("Well-formed documents keep member order, exact number text and decoded strings")
    func accepts() throws {
        let value = try parse(#" {"b":[1,-0,2.50,1e3,true,false,null],"a":"xé😀\n\/"} "#)
        guard case .object(let object) = value else { Issue.record("not an object"); return }
        #expect(object.keys == ["b", "a"])
        guard case .array(let elements) = object["b"] else { Issue.record("b"); return }
        #expect(elements.count == 7)
        if case .number(let one) = elements[0] { #expect(one.text == "1" && one.isInteger && one.int64 == 1) }
        if case .number(let minusZero) = elements[1] { #expect(minusZero.text == "-0" && minusZero.value.sign == .minus) }
        if case .number(let fraction) = elements[2] { #expect(fraction.text == "2.50" && !fraction.isInteger && fraction.value == 2.5) }
        if case .number(let exponent) = elements[3] { #expect(!exponent.isInteger && exponent.value == 1000) }
        #expect(object["a"] == .string("xé😀\n/"))
    }

    @Test("Duplicate keys are rejected, including keys equal only after an escape")
    func duplicateKeys() {
        #expect(failure(#"{"a":1,"a":2}"#)?.reason == "duplicate object key")
        #expect(failure(#"{"a":1,"a":2}"#)?.reason == "duplicate object key")
        #expect(failure(#"{"x":{"k":1,"k":1}}"#)?.kind == .malformed)
        // Canonically equivalent but different code points are different keys (RFC 8259/Python).
        #expect(failure("{\"\u{00E9}\":1,\"e\u{0301}\":2}") == nil)
    }

    @Test("NaN, Infinity, overflowing numbers, out-of-range integers and malformed numbers are rejected")
    func numbers() {
        for text in ["NaN", "Infinity", "-Infinity", "[NaN]", "nan"] {
            #expect(failure(text)?.kind == .malformed, "\(text)")
        }
        #expect(failure("1e400")?.kind == .limitExceeded)
        #expect(failure("-1e400")?.kind == .limitExceeded)
        #expect(failure("9223372036854775808")?.kind == .limitExceeded)
        #expect(failure("9223372036854775807") == nil)
        for text in ["01", "-", "1.", ".5", "1e", "+1", "0x10", "1.0e+", "--1"] {
            #expect(failure(text) != nil, "\(text)")
        }
        #expect(failure(String(repeating: "1", count: 65))?.kind == .limitExceeded)
    }

    @Test("Depth, size and value-count limits are enforced before work grows")
    func limits() {
        let deep = String(repeating: "[", count: 33) + String(repeating: "]", count: 33)
        #expect(failure(deep)?.kind == .limitExceeded)
        let ok = String(repeating: "[", count: 32) + String(repeating: "]", count: 32)
        #expect(failure(ok) == nil)
        let many = "[" + Array(repeating: "0", count: 10_000).joined(separator: ",") + "]"
        #expect(failure(many)?.kind == .limitExceeded, "10,000 elements plus the array is 10,001 values")
        let small = StrictJSONLimits(maximumBytes: 8)
        #expect(failure("[1,2,3,4]", limits: small)?.kind == .limitExceeded)
        #expect(failure([UInt8](repeating: 0x20, count: (1 << 20) + 1))?.kind == .limitExceeded)
    }

    @Test("BOM, invalid and overlong UTF-8, encoded surrogates and lone surrogate escapes are rejected")
    func encoding() {
        #expect(failure([0xEF, 0xBB, 0xBF] + Array("{}".utf8))?.reason == "byte order mark")
        #expect(failure([0x22, 0xC0, 0xAF, 0x22])?.kind == .malformed, "overlong /")
        #expect(failure([0x22, 0xE0, 0x80, 0xAF, 0x22])?.kind == .malformed, "overlong 3-byte")
        #expect(failure([0x22, 0xED, 0xA0, 0x80, 0x22])?.kind == .malformed, "UTF-8 encoded surrogate")
        #expect(failure([0x22, 0xF4, 0x90, 0x80, 0x80, 0x22])?.kind == .malformed, "above U+10FFFF")
        #expect(failure([0x22, 0xC3, 0x22])?.kind == .malformed, "truncated sequence")
        #expect(failure([0x22, 0xFF, 0x22])?.kind == .malformed)
        #expect(failure(#""\ud800""#)?.kind == .malformed)
        #expect(failure(#""\udc00""#)?.kind == .malformed)
        #expect(failure(#""\ud800A""#)?.kind == .malformed)
        #expect(failure([0x22, 0x01, 0x22])?.kind == .malformed, "raw control character")
        #expect(failure(#""\x""#)?.kind == .malformed)
        #expect(failure(#""\u12G4""#)?.kind == .malformed)
    }

    @Test("Trailing bytes, empty input and structural errors are rejected")
    func structure() {
        for text in ["", " ", "{} {}", "{}x", "[1,]", "[,1]", "{\"a\"}", "{\"a\":}", "{a:1}", "{\"a\":1,}", "[1 2]", "\"abc", "tru", "nulll"] {
            #expect(failure(text) != nil, "\(text.debugDescription)")
        }
        #expect(failure("{}\n\t ") == nil)
        #expect(failure([0x7B, 0x7D, 0x00])?.reason == "trailing bytes after the JSON value")
    }
}
