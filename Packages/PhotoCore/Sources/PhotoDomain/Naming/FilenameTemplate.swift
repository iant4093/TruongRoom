import Foundation

/// The one versioned filename template engine of TruongRoom (S21 brief 5.3; S19 brief 5.3),
/// shared by export (version 2, S21d) and the import rename (version 1, S19d adopts it; it moves
/// no code of its own here). PhotoParsers' `FilenameTemplateParser` reads template text; this
/// type holds the typed result, renders it and applies the one sanitizing and collision policy:
///
/// - **Rendering:** literal text plus token values, in order. Missing values: `{date:…}` and
///   `{time:…}` render `undated` (S19 brief 5.3), every other missing value renders empty.
/// - **Sanitizing** (`OutputNaming`, ADR-045 item 1): NFC; `/ : NUL`, control characters and the
///   line separators become `_`; no leading dot; at most 255 UTF-8 bytes including the collision
///   suffix and the extension, truncated on a grapheme boundary. A stem that renders to nothing
///   (or only dots and spaces) is **refused** (`emptyStem`, a preflight error), never replaced.
/// - **Collisions:** create unique, `-2`, `-3`, … before the extension; never overwrite. The key
///   is NFC plus case folding (APFS is case- and normalization-insensitive).
///
/// Versions are frozen: a version-1 template renders byte for byte the same in every later build
/// (T21-11). Version 2 adds `{total}`, `{variantSuffix}`, `{title}`, `{preset}`, `{width}` and
/// `{height}`; the version-1 tokens are unchanged.
public struct FilenameTemplate: Sendable, Hashable {
    public static let importVersion = 1
    public static let exportVersion = 2
    public static let maximumBytes = 1024
    public static let maximumSegments = 128
    public static let maximumSequenceDigits = 9
    public static let maximumSequenceStart = 999_999_999
    /// What `{date:…}` and `{time:…}` render when the photo has no capture time.
    public static let undated = "undated"

    public enum DateField: String, Sendable, Hashable, CaseIterable {
        case year = "YYYY"
        case month = "MM"
        case day = "DD"
        case yearMonthDay = "YYYYMMDD"
    }

    public enum Token: Sendable, Hashable {
        case originalStem
        /// The trailing digits of the original stem (`IMG_0042` → `0042`), empty when none.
        case originalNumber
        case date(DateField)
        /// `HHmmss` of the capture time.
        case time
        case camera
        case custom
        /// The 1-based position in the frozen target order, zero-padded to `digits`, starting
        /// at `start` (nil: the naming's start number).
        case sequence(digits: Int, start: Int?)
        /// The target count ("x of y").
        case total
        /// `-<label>` for a non-main variant; empty for the main one (C21-11).
        case variantSuffix
        case title
        case preset
        case width
        case height

        /// The template version that introduced the token.
        public var version: Int {
            switch self {
            case .originalStem, .originalNumber, .date, .time, .camera, .custom, .sequence: 1
            case .total, .variantSuffix, .title, .preset, .width, .height: 2
            }
        }

        public var name: String {
            switch self {
            case .originalStem: "originalStem"
            case .originalNumber: "originalNumber"
            case .date: "date"
            case .time: "time"
            case .camera: "camera"
            case .custom: "custom"
            case .sequence: "seq"
            case .total: "total"
            case .variantSuffix: "variantSuffix"
            case .title: "title"
            case .preset: "preset"
            case .width: "width"
            case .height: "height"
            }
        }

        /// The argument text after `:` (nil for none).
        public var arguments: String? {
            switch self {
            case .date(let field): field.rawValue
            case .time: "HHmmss"
            case .sequence(let digits, let start): start.map { "\(digits),\($0)" } ?? "\(digits)"
            default: nil
            }
        }

        /// `{name}` or `{name:arguments}`.
        public var text: String { "{" + name + (arguments.map { ":" + $0 } ?? "") + "}" }

        /// The typed token for a parsed name and arguments, or nil when they are not a token of
        /// any version (the parser already refused those; this is the mapping's second check).
        public init?(name: String, arguments: [String]) {
            func none(_ token: Token) -> Token? { arguments.isEmpty ? token : nil }
            switch name {
            case "originalStem": guard let token = none(.originalStem) else { return nil }; self = token
            case "originalNumber": guard let token = none(.originalNumber) else { return nil }; self = token
            case "camera": guard let token = none(.camera) else { return nil }; self = token
            case "custom": guard let token = none(.custom) else { return nil }; self = token
            case "total": guard let token = none(.total) else { return nil }; self = token
            case "variantSuffix": guard let token = none(.variantSuffix) else { return nil }; self = token
            case "title": guard let token = none(.title) else { return nil }; self = token
            case "preset": guard let token = none(.preset) else { return nil }; self = token
            case "width": guard let token = none(.width) else { return nil }; self = token
            case "height": guard let token = none(.height) else { return nil }; self = token
            case "date":
                guard arguments.count == 1, let field = DateField(rawValue: arguments[0]) else { return nil }
                self = .date(field)
            case "time":
                guard arguments == ["HHmmss"] else { return nil }
                self = .time
            case "seq":
                guard (1...2).contains(arguments.count), let digits = Self.decimal(arguments[0]),
                      (1...FilenameTemplate.maximumSequenceDigits).contains(digits)
                else { return nil }
                var start: Int?
                if arguments.count == 2 {
                    guard let value = Self.decimal(arguments[1]), value <= FilenameTemplate.maximumSequenceStart else { return nil }
                    start = value
                }
                self = .sequence(digits: digits, start: start)
            default:
                return nil
            }
        }

        static func decimal(_ text: String) -> Int? {
            let bytes = Array(text.utf8)
            guard !bytes.isEmpty, bytes.count <= 9, bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  bytes.count == 1 || bytes[0] != 0x30
            else { return nil }
            return Int(text)
        }

        /// Every token name of a version (the parser's table must agree; T21-11).
        public static func names(version: Int) -> Set<String> {
            let one: Set<String> = ["originalStem", "originalNumber", "seq", "date", "time", "camera", "custom"]
            switch version {
            case 1: return one
            case 2: return one.union(["total", "variantSuffix", "title", "preset", "width", "height"])
            default: return []
            }
        }
    }

    public enum Segment: Sendable, Hashable {
        case literal(String)
        case token(Token)
    }

    public let version: Int
    public let segments: [Segment]

    /// A template of `version`. Refuses (`invalidInput`) a version outside 1…2, a token of a later
    /// version, no segments, literal text with a character file names cannot hold, or canonical
    /// text over 1,024 bytes.
    public init(version: Int, segments: [Segment]) throws(PhotoError) {
        guard (Self.importVersion...Self.exportVersion).contains(version) else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "filename template version \(version) needs a newer build")
        }
        guard !segments.isEmpty, segments.count <= Self.maximumSegments else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a filename template has 1...\(Self.maximumSegments) segments")
        }
        for segment in segments {
            switch segment {
            case .literal(let text):
                guard !text.isEmpty, !text.unicodeScalars.contains(where: Self.isForbiddenLiteral) else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "the template's text contains a character file names cannot hold (/ : or a control character)")
                }
            case .token(let token):
                guard token.version <= version else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "{\(token.name)} needs filename template version \(token.version)")
                }
            }
        }
        self.version = version
        self.segments = segments
        guard text.utf8.count <= Self.maximumBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a filename template is at most \(Self.maximumBytes) bytes")
        }
    }

    /// The canonical template text: literal braces doubled, tokens as `{name[:args]}`. Parsing
    /// this text gives the same template back.
    public var text: String {
        var output = ""
        for segment in segments {
            switch segment {
            case .literal(let text):
                output += text.replacingOccurrences(of: "{", with: "{{").replacingOccurrences(of: "}", with: "}}")
            case .token(let token):
                output += token.text
            }
        }
        return output
    }

    public var tokens: [Token] {
        segments.compactMap { segment -> Token? in
            if case .token(let token) = segment { return token }
            return nil
        }
    }

    /// The template needs the Custom Text field.
    public var usesCustomText: Bool { tokens.contains(.custom) }
    /// The template names outputs by `{title}`: the photo's effective title (S21e: the catalog's value
    /// at the exported revision, else the one the file declared at import; empty when there is none).
    public var usesTitle: Bool { tokens.contains(.title) }
    /// The template numbers outputs (`{seq}`), so the start number field applies.
    public var usesSequence: Bool { tokens.contains { if case .sequence = $0 { true } else { false } } }

    /// `/`, `:`, NUL, C0 and C1 controls, DEL, line and paragraph separators (the parser's set).
    public static func isForbiddenLiteral(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return scalar == "/" || scalar == ":" || value < 0x20 || value == 0x7F || (0x80...0x9F).contains(value)
            || value == 0x2028 || value == 0x2029
    }

    // MARK: Built-in templates

    /// ADR-052 item 4: `{originalStem}{variantSuffix}` (the original's stem; a non-main variant
    /// adds `-<label>`, C21-11).
    public static let defaultExport: FilenameTemplate = {
        // Statically valid: two version-2 tokens.
        guard let template = try? FilenameTemplate(version: exportVersion, segments: [.token(.originalStem), .token(.variantSuffix)]) else {
            preconditionFailure("the default filename template is invalid")
        }
        return template
    }()

    /// S21a's naming (`{originalStem}`), the template of single-configuration intents.
    public static let originalStemOnly: FilenameTemplate = {
        guard let template = try? FilenameTemplate(version: exportVersion, segments: [.token(.originalStem)]) else {
            preconditionFailure("the original-stem template is invalid")
        }
        return template
    }()

    /// The built-in export templates, named after Lightroom's stock templates (observed
    /// 2026-10-01) so the menu reads the same (U21-5).
    public static let builtIns: [(name: String, template: FilenameTemplate)] = {
        func make(_ segments: [Segment]) -> FilenameTemplate {
            guard let template = try? FilenameTemplate(version: exportVersion, segments: segments) else {
                preconditionFailure("a built-in filename template is invalid")
            }
            return template
        }
        return [
            ("Filename", defaultExport),
            ("Filename - Sequence", make([.token(.originalStem), .token(.variantSuffix), .literal("-"), .token(.sequence(digits: 3, start: nil))])),
            ("Custom Name", make([.token(.custom), .token(.variantSuffix)])),
            ("Custom Name - Sequence", make([.token(.custom), .literal("-"), .token(.sequence(digits: 3, start: nil)), .token(.variantSuffix)])),
            ("Custom Name (x of y)", make([.token(.custom), .literal(" ("), .token(.sequence(digits: 1, start: nil)), .literal(" of "),
                                           .token(.total), .literal(")"), .token(.variantSuffix)])),
            ("Date - Filename", make([.token(.date(.yearMonthDay)), .literal("-"), .token(.originalStem), .token(.variantSuffix)])),
        ]
    }()

    // MARK: Rendering

    /// The values one output's name is made from.
    public struct Values: Sendable, Hashable {
        /// The original's file name (with extension); `{originalStem}` and `{originalNumber}`.
        public var originalFileName: String
        /// Floating local milliseconds (C-9; `assets.capture_time`), nil when unknown.
        public var captureTime: Int64?
        public var camera: String?
        public var custom: String?
        /// 0-based position in the frozen target order of this configuration.
        public var sequenceIndex: Int
        /// The naming's start number (used by `{seq}` without its own start).
        public var sequenceStart: Int
        public var total: Int
        /// nil or empty for the main variant.
        public var variantLabel: String?
        public var title: String?
        public var presetName: String?
        public var width: Int?
        public var height: Int?

        public init(
            originalFileName: String, captureTime: Int64? = nil, camera: String? = nil, custom: String? = nil, sequenceIndex: Int = 0,
            sequenceStart: Int = 1, total: Int = 1, variantLabel: String? = nil, title: String? = nil, presetName: String? = nil,
            width: Int? = nil, height: Int? = nil
        ) {
            self.originalFileName = originalFileName
            self.captureTime = captureTime
            self.camera = camera
            self.custom = custom
            self.sequenceIndex = sequenceIndex
            self.sequenceStart = sequenceStart
            self.total = total
            self.variantLabel = variantLabel
            self.title = title
            self.presetName = presetName
            self.width = width
            self.height = height
        }
    }

    public enum RenderProblem: Error, Sendable, Hashable {
        /// The rendered stem has no usable character (preflight error; never replaced silently).
        case emptyStem

        public var message: String {
            switch self {
            case .emptyStem: "The file name template gives an empty name for this photo; add text or another token."
            }
        }
    }

    /// The raw rendered stem (before sanitizing).
    public func renderRaw(_ values: Values) -> String {
        var output = ""
        for segment in segments {
            switch segment {
            case .literal(let text): output += text
            case .token(let token): output += Self.value(of: token, values)
            }
        }
        return output
    }

    /// The sanitized stem of one output, or `emptyStem`.
    public func stem(_ values: Values) -> Result<String, RenderProblem> {
        let raw = renderRaw(values)
        let meaningful = raw.precomposedStringWithCanonicalMapping.unicodeScalars.contains { scalar in
            scalar != "." && !CharacterSet.whitespacesAndNewlines.contains(scalar) && !Self.isForbiddenLiteral(scalar)
        }
        guard meaningful else { return .failure(.emptyStem) }
        return .success(OutputNaming.sanitizedStem(raw))
    }

    /// The `n`-th candidate file name (`n == 1` plain, then `-2`, `-3`, …), within 255 bytes.
    public static func candidate(stem: String, suffix n: Int, fileExtension: String) -> String {
        OutputNaming.candidate(stem: stem, suffix: n, fileExtension: fileExtension)
    }

    /// The uniqueness key of a name (optionally below a relative subfolder).
    public static func collisionKey(_ name: String, subpath: String? = nil) -> String {
        OutputNaming.collisionKey(name, subpath: subpath)
    }

    static func value(of token: Token, _ values: Values) -> String {
        switch token {
        case .originalStem:
            return OutputNaming.originalStem(ofRelativePath: values.originalFileName)
        case .originalNumber:
            let stem = OutputNaming.originalStem(ofRelativePath: values.originalFileName)
            return String(String(stem.reversed()).prefix { $0.isASCII && $0.isNumber }.reversed())
        case .date(let field):
            guard let time = values.captureTime, let civil = FloatingCaptureTime.civilDate(milliseconds: time) else { return undated }
            switch field {
            case .year: return String(format: "%04d", civil.year)
            case .month: return String(format: "%02d", civil.month)
            case .day: return String(format: "%02d", civil.day)
            case .yearMonthDay: return String(format: "%04d%02d%02d", civil.year, civil.month, civil.day)
            }
        case .time:
            guard let time = values.captureTime, FloatingCaptureTime.civilDate(milliseconds: time) != nil else { return undated }
            let dayMilliseconds: Int64 = 86_400_000
            let remainder = ((time % dayMilliseconds) + dayMilliseconds) % dayMilliseconds
            let seconds = Int(remainder / 1000)
            return String(format: "%02d%02d%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
        case .camera:
            return values.camera?.trimmingCharacters(in: .whitespaces) ?? ""
        case .custom:
            return values.custom ?? ""
        case .sequence(let digits, let start):
            let number = (start ?? values.sequenceStart) + values.sequenceIndex
            let text = String(number)
            return text.count >= digits ? text : String(repeating: "0", count: digits - text.count) + text
        case .total:
            return String(values.total)
        case .variantSuffix:
            guard let label = values.variantLabel?.trimmingCharacters(in: .whitespaces), !label.isEmpty else { return "" }
            return "-" + label
        case .title:
            return values.title ?? ""
        case .preset:
            return values.presetName ?? ""
        case .width:
            return values.width.map(String.init) ?? ""
        case .height:
            return values.height.map(String.init) ?? ""
        }
    }
}

/// The collision policy (ADR-045 item 1): there is exactly one, and it never overwrites.
public enum FilenameCollisionPolicy: String, Sendable, Hashable, Codable {
    /// `name-2.ext`, `name-3.ext`, … before the extension.
    case createUnique
}
