/// The byte-level checks that run before any XML parser sees an XMP document (S22 brief
/// section 3 items 1–2; documents 22 and 26):
///
/// - at most ``XMPLimits/maximumBytes`` bytes and not empty;
/// - UTF-8 only. A UTF-8 byte order mark is accepted and recorded; UTF-16 and UTF-32 (by byte
///   order mark, by a `<` interleaved with NUL bytes, or by the XML declaration's `encoding`)
///   are `unsupported` with the reason "encoding", never converted silently;
/// - well-formed UTF-8 (the same validation as the strict JSON parser) and no NUL byte;
/// - no `<!DOCTYPE`, `<!ENTITY` or any other `<!…` declaration outside comments, CDATA sections
///   and processing instructions. An XMP packet never needs one, and refusing them here removes
///   entity expansion and external entities before the parser is configured at all;
/// - no `<?…?>` without white space between `<?` and `?>`, wherever those bytes appear (also in
///   a comment or a CDATA section). A processing instruction of an XMP packet always has data
///   (`<?xpacket begin=… id=…?>`, `<?xpacket end="w"?>`). On Linux, swift-corelibs-foundation's
///   XMLParser dereferences the missing data pointer of `<?name?>` (found by the `FuzzXMPReader`
///   target), and a recovering parser does not always agree with a scanner about where a comment
///   ends in a damaged document. So the rule is on bytes alone: such a sequence never reaches the
///   parser on any platform, and the verdict is the same everywhere.
///
/// Failures carry fixed phrases and offsets, never input text.
enum XMPPreflight {
    struct Result: Sendable, Hashable {
        let hasByteOrderMark: Bool
    }

    static func check(_ bytes: [UInt8], limits: XMPLimits) throws(ParseFailure) -> Result {
        guard bytes.count <= limits.maximumBytes else {
            throw ParseFailure(.limitExceeded, "input is \(bytes.count) bytes; at most \(limits.maximumBytes) allowed")
        }
        guard !bytes.isEmpty else { throw ParseFailure(.malformed, "empty input") }
        if starts(bytes, with: [0x00, 0x00, 0xFE, 0xFF], at: 0) || starts(bytes, with: [0xFF, 0xFE, 0x00, 0x00], at: 0) {
            throw ParseFailure(.unsupported, "encoding: UTF-32 is not supported (UTF-8 only)", offset: 0)
        }
        if starts(bytes, with: [0xFE, 0xFF], at: 0) || starts(bytes, with: [0xFF, 0xFE], at: 0) {
            throw ParseFailure(.unsupported, "encoding: UTF-16 is not supported (UTF-8 only)", offset: 0)
        }
        let hasByteOrderMark = starts(bytes, with: [0xEF, 0xBB, 0xBF], at: 0)
        let start = hasByteOrderMark ? 3 : 0
        if bytes.count >= start + 4 {
            let a = bytes[start], b = bytes[start + 1], c = bytes[start + 2], d = bytes[start + 3]
            let lessThan = UInt8(ascii: "<")
            if (a == lessThan && b == 0) || (a == 0 && b == lessThan) || (a == 0 && b == 0 && c == 0 && d == lessThan) {
                throw ParseFailure(.unsupported, "encoding: UTF-16 or UTF-32 without a byte order mark is not supported (UTF-8 only)", offset: start)
            }
        }
        if let nul = bytes.firstIndex(of: 0) {
            throw ParseFailure(.malformed, "NUL byte", offset: nul)
        }
        try UTF8Validation.validate(bytes)
        try checkDeclaredEncoding(bytes, from: start)
        try rejectInstructionsWithoutData(bytes, from: start)
        try rejectDeclarations(bytes, from: start)
        return Result(hasByteOrderMark: hasByteOrderMark)
    }

    private static func starts(_ bytes: [UInt8], with pattern: [UInt8], at index: Int) -> Bool {
        guard index >= 0, index + pattern.count <= bytes.count else { return false }
        for offset in 0..<pattern.count where bytes[index + offset] != pattern[offset] {
            return false
        }
        return true
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// The first index at or after `index` where `pattern` starts, or nil.
    private static func find(_ pattern: [UInt8], in bytes: [UInt8], from index: Int, limit: Int? = nil) -> Int? {
        let end = min(bytes.count, limit ?? bytes.count)
        guard !pattern.isEmpty, index >= 0, end - pattern.count >= index else { return nil }
        var position = index
        while position <= end - pattern.count {
            if bytes[position] == pattern[0], starts(bytes, with: pattern, at: position) { return position }
            position += 1
        }
        return nil
    }

    /// `<?xml … encoding="…"?>`: only UTF-8 (any letter case) may be declared.
    private static func checkDeclaredEncoding(_ bytes: [UInt8], from start: Int) throws(ParseFailure) {
        let opening = Array("<?xml".utf8)
        guard starts(bytes, with: opening, at: start), start + opening.count < bytes.count, isSpace(bytes[start + opening.count]) else { return }
        guard let end = find(Array("?>".utf8), in: bytes, from: start, limit: start + 256) else {
            throw ParseFailure(.malformed, "unterminated XML declaration", offset: start)
        }
        guard let key = find(Array("encoding".utf8), in: bytes, from: start + opening.count, limit: end) else { return }
        var index = key + 8
        while index < end, isSpace(bytes[index]) { index += 1 }
        guard index < end, bytes[index] == UInt8(ascii: "=") else {
            throw ParseFailure(.malformed, "malformed XML declaration", offset: key)
        }
        index += 1
        while index < end, isSpace(bytes[index]) { index += 1 }
        guard index < end, bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'") else {
            throw ParseFailure(.malformed, "malformed XML declaration", offset: key)
        }
        let quote = bytes[index]
        index += 1
        var name: [UInt8] = []
        while index < end, bytes[index] != quote {
            let byte = bytes[index]
            name.append(byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte)
            index += 1
        }
        guard index < end else { throw ParseFailure(.malformed, "malformed XML declaration", offset: key) }
        guard name == Array("utf-8".utf8) else {
            throw ParseFailure(.unsupported, "encoding: only UTF-8 may be declared", offset: key)
        }
    }

    /// Refuses `<?…?>` with no white space between `<?` and `?>`, in one pass over the bytes and
    /// without regard to context. This is a superset of what the XML parser would report as a
    /// processing instruction without data (a name directly followed by `?>`).
    private static func rejectInstructionsWithoutData(_ bytes: [UInt8], from start: Int) throws(ParseFailure) {
        let count = bytes.count
        let lessThan = UInt8(ascii: "<"), question = UInt8(ascii: "?"), greaterThan = UInt8(ascii: ">")
        // The most recent `<?` with no white space after it so far.
        var open: Int?
        var index = start
        while index + 1 < count {
            let byte = bytes[index]
            if byte == lessThan, bytes[index + 1] == question {
                open = index
                index += 2
            } else if byte == question, bytes[index + 1] == greaterThan {
                if let open {
                    throw ParseFailure(.unsupported, "a processing instruction without data is not allowed", offset: open)
                }
                index += 2
            } else {
                if isSpace(byte) { open = nil }
                index += 1
            }
        }
    }

    /// Refuses every `<!…` construct that is not a comment or a CDATA section.
    private static func rejectDeclarations(_ bytes: [UInt8], from start: Int) throws(ParseFailure) {
        let count = bytes.count
        let lessThan = UInt8(ascii: "<")
        let comment = Array("<!--".utf8), commentEnd = Array("-->".utf8)
        let cdata = Array("<![CDATA[".utf8), cdataEnd = Array("]]>".utf8)
        let instructionEnd = Array("?>".utf8)
        var index = start
        while index < count {
            guard bytes[index] == lessThan else {
                index += 1
                continue
            }
            if starts(bytes, with: comment, at: index) {
                index = find(commentEnd, in: bytes, from: index + comment.count).map { $0 + commentEnd.count } ?? count
            } else if starts(bytes, with: cdata, at: index) {
                index = find(cdataEnd, in: bytes, from: index + cdata.count).map { $0 + cdataEnd.count } ?? count
            } else if index + 1 < count, bytes[index + 1] == UInt8(ascii: "?") {
                index = find(instructionEnd, in: bytes, from: index + 2).map { $0 + instructionEnd.count } ?? count
            } else if index + 1 < count, bytes[index + 1] == UInt8(ascii: "!") {
                throw ParseFailure(.unsupported, "document type and entity declarations are not allowed", offset: index)
            } else {
                index += 1
            }
        }
    }
}
