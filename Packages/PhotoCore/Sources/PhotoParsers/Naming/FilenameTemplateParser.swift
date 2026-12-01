/// The strict parser of filename templates (S21 brief 5.3; S19 brief 5.3). One grammar serves
/// export (template version 2, S21d) and the import rename (version 1, S19d); PhotoDomain's
/// `FilenameTemplate` maps the result to typed tokens (through `ExportPresetCodec`, because
/// PhotoParsers depends on no project module and must build on Linux for libFuzzer).
///
/// Grammar (UTF-8 text, at most ``maximumBytes`` bytes and ``maximumSegments`` segments):
///
///     template := (literal | "{{" | "}}" | token)+
///     token    := "{" name (":" arguments)? "}"
///     name     := [A-Za-z][A-Za-z0-9]{0,31}
///     arguments:= 1…32 printable ASCII characters other than "{", "}" and space
///
/// - `{{` and `}}` are literal braces; any other `{` must open a token and any other `}` is an
///   error (never guessed).
/// - Literal text may not contain `/`, `:`, NUL, C0/C1 control characters, DEL, U+2028 or U+2029
///   (the characters the file name sanitizer would replace; an author's template is refused
///   rather than silently changed). Token *values* are sanitized when rendered instead.
/// - Tokens and their arguments, per version:
///
///   | token | v1 | v2 | arguments |
///   |---|---|---|---|
///   | `originalStem`, `originalNumber`, `camera`, `custom` | yes | yes | none |
///   | `date` | yes | yes | exactly one of `YYYY`, `MM`, `DD`, `YYYYMMDD` |
///   | `time` | yes | yes | exactly `HHmmss` |
///   | `seq` | yes | yes | `N` or `N,start`: N = 1…9 digits, start = 0…999999999, no sign, no leading zero |
///   | `total`, `variantSuffix`, `title`, `preset`, `width`, `height` | no | yes | none |
///
///   An unknown token, or a token of a later version, is `malformed` (a template names its
///   version, so a v2 token in a v1 template is an authoring error, not a newer feature). A
///   template version outside 1…2 is `unsupported`.
/// - An empty template is `malformed` (a file name needs at least one segment).
///
/// Reasons never quote input text (ParseFailure's rule), only fixed phrases and numbers.
public struct ParsedFilenameTemplate: Sendable, Hashable {
    public enum Segment: Sendable, Hashable {
        case literal(String)
        /// A token name and its comma-separated arguments (empty when it has none).
        case token(name: String, arguments: [String])
    }

    public let version: Int
    public let segments: [Segment]

    public init(version: Int, segments: [Segment]) {
        self.version = version
        self.segments = segments
    }
}

public enum FilenameTemplateParser {
    public static let maximumBytes = 1024
    public static let maximumSegments = 128
    public static let maximumNameLength = 32
    public static let maximumArgumentsLength = 32
    public static let supportedVersions: ClosedRange<Int> = 1...2
    public static let maximumSequenceDigits = 9
    public static let maximumSequenceStart = 999_999_999
    public static let dateArguments: Set<String> = ["YYYY", "MM", "DD", "YYYYMMDD"]
    public static let timeArguments: Set<String> = ["HHmmss"]

    /// Version 1 (import rename, S19d) tokens.
    public static let versionOneTokens: Set<String> = ["originalStem", "originalNumber", "seq", "date", "time", "camera", "custom"]
    /// Version 2 (export, S21d) adds these.
    public static let versionTwoAdditions: Set<String> = ["total", "variantSuffix", "title", "preset", "width", "height"]

    /// The token names a template of `version` may use (empty for an unsupported version).
    public static func tokenNames(version: Int) -> Set<String> {
        switch version {
        case 1: versionOneTokens
        case 2: versionOneTokens.union(versionTwoAdditions)
        default: []
        }
    }

    /// Parses template text of `version`.
    public static func parse(_ text: String, version: Int) throws(ParseFailure) -> ParsedFilenameTemplate {
        try parse(bytes: Array(text.utf8), version: version)
    }

    /// Parses template bytes of `version` (must be valid UTF-8).
    public static func parse(bytes: [UInt8], version: Int) throws(ParseFailure) -> ParsedFilenameTemplate {
        guard supportedVersions.contains(version) else {
            throw ParseFailure(.unsupported, "filename template version \(version) is not supported (this build reads 1...2)")
        }
        guard !bytes.isEmpty else { throw ParseFailure(.malformed, "a filename template must not be empty") }
        guard bytes.count <= maximumBytes else {
            throw ParseFailure(.limitExceeded, "a filename template is at most \(maximumBytes) bytes")
        }
        try UTF8Validation.validate(bytes)
        let text = String(decoding: bytes, as: UTF8.self)
        let allowed = tokenNames(version: version)
        var segments: [ParsedFilenameTemplate.Segment] = []
        var literal = ""
        var scalars = Array(text.unicodeScalars)[...]
        var offset = 0

        func flushLiteral() throws(ParseFailure) {
            guard !literal.isEmpty else { return }
            try appendSegment(.literal(literal), to: &segments)
            literal = ""
        }

        while let scalar = scalars.first {
            scalars = scalars.dropFirst()
            let width = String(scalar).utf8.count
            defer { offset += width }
            switch scalar {
            case "{":
                if scalars.first == "{" {
                    scalars = scalars.dropFirst()
                    offset += 1
                    literal.unicodeScalars.append("{")
                    continue
                }
                try flushLiteral()
                // The token body runs to the next "}".
                var body: [Unicode.Scalar] = []
                var closed = false
                while let next = scalars.first {
                    scalars = scalars.dropFirst()
                    offset += String(next).utf8.count
                    if next == "}" {
                        closed = true
                        break
                    }
                    guard next != "{" else { throw ParseFailure(.malformed, "a token cannot contain an opening brace", offset: offset) }
                    body.append(next)
                    guard body.count <= maximumNameLength + 1 + maximumArgumentsLength else {
                        throw ParseFailure(.limitExceeded, "a token is longer than \(maximumNameLength + 1 + maximumArgumentsLength) characters",
                                           offset: offset)
                    }
                }
                guard closed else { throw ParseFailure(.malformed, "a token is not closed", offset: offset) }
                try appendSegment(try token(body, allowed: allowed, version: version, offset: offset), to: &segments)
            case "}":
                guard scalars.first == "}" else {
                    throw ParseFailure(.malformed, "a closing brace must be doubled outside a token", offset: offset)
                }
                scalars = scalars.dropFirst()
                offset += 1
                literal.unicodeScalars.append("}")
            default:
                guard !isForbiddenLiteral(scalar) else {
                    throw ParseFailure(.malformed, "literal text contains a character file names cannot hold", offset: offset)
                }
                literal.unicodeScalars.append(scalar)
            }
        }
        try flushLiteral()
        guard !segments.isEmpty else { throw ParseFailure(.malformed, "a filename template must not be empty") }
        return ParsedFilenameTemplate(version: version, segments: segments)
    }

    /// `/`, `:`, NUL, C0 and C1 controls, DEL, line and paragraph separators.
    public static func isForbiddenLiteral(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return scalar == "/" || scalar == ":" || value < 0x20 || value == 0x7F || (0x80...0x9F).contains(value)
            || value == 0x2028 || value == 0x2029
    }

    // MARK: Parts

    private static func appendSegment(_ segment: ParsedFilenameTemplate.Segment, to segments: inout [ParsedFilenameTemplate.Segment])
        throws(ParseFailure) {
        guard segments.count < maximumSegments else {
            throw ParseFailure(.limitExceeded, "a filename template has at most \(maximumSegments) segments")
        }
        segments.append(segment)
    }

    private static func token(_ body: [Unicode.Scalar], allowed: Set<String>, version: Int, offset: Int) throws(ParseFailure)
        -> ParsedFilenameTemplate.Segment {
        var nameScalars: [Unicode.Scalar] = []
        var argumentScalars: [Unicode.Scalar] = []
        var hasArguments = false
        for scalar in body {
            if !hasArguments, scalar == ":" {
                hasArguments = true
                continue
            }
            if hasArguments { argumentScalars.append(scalar) } else { nameScalars.append(scalar) }
        }
        guard let first = nameScalars.first, isASCIILetter(first),
              nameScalars.count <= maximumNameLength, nameScalars.allSatisfy({ isASCIILetter($0) || isASCIIDigit($0) })
        else { throw ParseFailure(.malformed, "a token name must be 1...\(maximumNameLength) ASCII letters and digits", offset: offset) }
        var name = ""
        name.unicodeScalars.append(contentsOf: nameScalars)
        guard allowed.contains(name) else {
            throw ParseFailure(.malformed, "unknown token for filename template version \(version)", offset: offset)
        }
        var arguments: [String] = []
        if hasArguments {
            guard !argumentScalars.isEmpty, argumentScalars.count <= maximumArgumentsLength,
                  argumentScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F && $0 != "{" && $0 != "}" })
            else { throw ParseFailure(.malformed, "token arguments must be 1...\(maximumArgumentsLength) printable ASCII characters", offset: offset) }
            var text = ""
            text.unicodeScalars.append(contentsOf: argumentScalars)
            arguments = text.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        }
        switch name {
        case "date":
            guard arguments.count == 1, dateArguments.contains(arguments[0]) else {
                throw ParseFailure(.malformed, "date needs one of YYYY, MM, DD, YYYYMMDD", offset: offset)
            }
        case "time":
            guard arguments.count == 1, timeArguments.contains(arguments[0]) else {
                throw ParseFailure(.malformed, "time needs HHmmss", offset: offset)
            }
        case "seq":
            guard (1...2).contains(arguments.count) else {
                throw ParseFailure(.malformed, "seq needs digits and an optional start number", offset: offset)
            }
            guard let digits = decimal(arguments[0]), (1...maximumSequenceDigits).contains(digits) else {
                throw ParseFailure(.malformed, "seq digits must be 1...\(maximumSequenceDigits)", offset: offset)
            }
            if arguments.count == 2 {
                guard let start = decimal(arguments[1]), start <= maximumSequenceStart else {
                    throw ParseFailure(.malformed, "seq start must be 0...\(maximumSequenceStart)", offset: offset)
                }
            }
        default:
            guard arguments.isEmpty else { throw ParseFailure(.malformed, "this token takes no arguments", offset: offset) }
        }
        return .token(name: name, arguments: arguments)
    }

    /// A non-negative decimal without sign or leading zeros (except "0"), at most 9 digits.
    public static func decimal(_ text: String) -> Int? {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 9, bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        guard bytes.count == 1 || bytes[0] != 0x30 else { return nil }
        return Int(text)
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }
}
