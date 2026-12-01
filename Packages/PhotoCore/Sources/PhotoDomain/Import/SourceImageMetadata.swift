import Foundation

/// Capture time as **floating local** milliseconds (orchestrator decision C-9): the camera's
/// wall-clock `DateTimeOriginal` (+ `SubsecTimeOriginal`) interpreted as if it were UTC, so
/// sorting follows the photographer's clock. The UTC offset, when the camera wrote one, is
/// kept separately in the metadata JSON. Unknown → nil (sorted first). File modification
/// time is never used as a silent substitute.
public enum FloatingCaptureTime {
    /// Parses EXIF `YYYY:MM:DD HH:MM:SS` plus optional sub-second digits. Returns nil for
    /// anything malformed or out of range (including the all-zero "unknown" date).
    public static func parse(dateTimeOriginal: String, subsecond: String? = nil) -> Int64? {
        let text = dateTimeOriginal.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        let bytes = Array(text.utf8)
        guard bytes.count >= 19 else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for index in range {
                let byte = bytes[index]
                guard byte >= 0x30, byte <= 0x39 else { return nil }
                value = value * 10 + Int(byte - 0x30)
            }
            return value
        }
        // Separators: ':' in the date (some writers use '-'), ' ' or 'T', ':' in the time.
        let dateSeparators: Set<UInt8> = [0x3a, 0x2d]
        guard dateSeparators.contains(bytes[4]), dateSeparators.contains(bytes[7]),
              bytes[10] == 0x20 || bytes[10] == 0x54, bytes[13] == 0x3a, bytes[16] == 0x3a,
              let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19)
        else { return nil }
        guard (1...9999).contains(year), (1...12).contains(month), (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second)
        else { return nil }
        var milliseconds = 0
        if let subsecond {
            let digits = subsecond.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
            if !digits.isEmpty {
                guard digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
                // "5" → 500 ms, "05" → 50 ms, "0512" → 51 ms (truncated, never rounded up).
                let padded = (digits + "000").prefix(3)
                milliseconds = Int(padded) ?? 0
            }
        }
        let days = daysFromCivil(year: year, month: month, day: day)
        let seconds = Int64(days) * 86_400 + Int64(hour * 3600 + minute * 60 + second)
        return seconds * 1000 + Int64(milliseconds)
    }

    /// The calendar date of a floating-local millisecond value.
    public static func civilDate(milliseconds: Int64) -> (year: Int, month: Int, day: Int)? {
        let days = Int(floorDivide(milliseconds, 86_400_000))
        let civil = civilFromDays(days)
        guard (1...9999).contains(civil.year) else { return nil }
        return civil
    }

    /// "YYYY-MM-DD HH:MM:SS" for display (floating local, no zone).
    public static func display(milliseconds: Int64) -> String? {
        guard let civil = civilDate(milliseconds: milliseconds) else { return nil }
        let secondsOfDay = Int((milliseconds - floorDivide(milliseconds, 86_400_000) * 86_400_000) / 1000)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d", civil.year, civil.month, civil.day,
            secondsOfDay / 3600, (secondsOfDay % 3600) / 60, secondsOfDay % 60
        )
    }

    static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    private static func floorDivide(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
    }

    /// Days since 1970-01-01 in the proleptic Gregorian calendar (H. Hinnant's algorithm).
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func civilFromDays(_ z0: Int) -> (year: Int, month: Int, day: Int) {
        let z = z0 + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }
}

/// Where an imported photo's size came from (B1-E follow-up; ADR-098 results item 8).
public enum SourceSizeSource: String, Sendable, Hashable {
    /// ImageIO's properties declared it (every supported file).
    case imageIO
    /// A camera RAW ImageIO declared no size for: the RAW provider's native size (CIRAWFilter knows the file).
    case rawProvider
    /// A DNG neither ImageIO nor the RAW provider declares a size for: the size its IFDs declare. Apple's
    /// RAW engine on this Mac cannot decode such a file; it is catalogued as an Unsupported RAW (Lightroom
    /// imports it with its own decoder) and the import report says why.
    case dngDeclared

    /// True when Apple's RAW engine declared no size at all (the file is catalogued as Unsupported RAW).
    public var appleCannotDecode: Bool { self == .dngDeclared }
}

/// Metadata read at import (S03 brief section 4). Dimensions are **metadata-declared**
/// (C-6): S04 compares them with the RAW provider's native size and reports mismatches.
public struct SourceImageMetadata: Sendable, Hashable {
    public static let maximumDimension = 131_072

    /// Unoriented pixel size as the file declares it.
    public let width: Int
    public let height: Int
    /// EXIF orientation 1…8 (absent → 1; out of range → 1 plus `orientationInvalid`).
    public let orientation: Int
    public let orientationInvalid: Bool
    public let captureTime: Int64?
    public let captureOffset: String?
    public let make: String?
    public let model: String?
    /// Exif `LensModel` exactly as written, trimmed; nil when absent or empty. Canon's
    /// numeric LensType/LensID is never read or stored (document 11: the Yongnuo misreports it).
    public let lensModel: String?
    public let lensMake: String?
    /// Finite and > 0, else nil (the Viltrox writes 0/0: absent, not zero).
    public let focalLength: Double?
    public let fNumber: Double?
    public let exposureTime: Double?
    public let iso: Int?
    /// The ImageIO type identifier (for example `com.canon.cr3-raw-image`).
    public let typeIdentifier: String
    /// S19c: the descriptive values the file declares (IPTC, TIFF), or nil when it declares none.
    public let embedded: EmbeddedDescriptive?
    /// RAW, or a rendered file (JPEG, HEIC/HEIF, TIFF, PNG; S19d-1), from the type ImageIO
    /// read. It selects the baseline recipe's provider configuration; it is not stored in the
    /// metadata JSON (the type identifier is).
    public let mediaKind: SourceMediaKind
    /// Where the size came from (ADR-098 item 8). Not stored in the metadata JSON; import records an
    /// Unsupported RAW note for ``SourceSizeSource/dngDeclared``.
    public var sizeSource: SourceSizeSource = .imageIO
    /// ADR-101: the in-file lens-correction facts of a camera RAW (read from its bytes at import), for
    /// ``EmbeddedLensPolicy``. Not stored in the metadata JSON (the decision is stored in the baseline
    /// recipe); nil for a rendered file or when nothing could be read.
    public var embeddedLens: EmbeddedLensFacts?

    public init(
        width: Int, height: Int, orientation: Int, orientationInvalid: Bool, captureTime: Int64?,
        captureOffset: String?, make: String?, model: String?, lensModel: String?, lensMake: String?,
        focalLength: Double?, fNumber: Double?, exposureTime: Double?, iso: Int?, typeIdentifier: String,
        embedded: EmbeddedDescriptive? = nil, mediaKind: SourceMediaKind = .raw
    ) {
        self.width = width
        self.height = height
        self.orientation = orientation
        self.orientationInvalid = orientationInvalid
        self.captureTime = captureTime
        self.captureOffset = captureOffset
        self.make = make
        self.model = model
        self.lensModel = lensModel
        self.lensMake = lensMake
        self.focalLength = focalLength
        self.fNumber = fNumber
        self.exposureTime = exposureTime
        self.iso = iso
        self.typeIdentifier = typeIdentifier
        self.embedded = embedded.flatMap { $0.isEmpty ? nil : $0 }
        self.mediaKind = mediaKind
    }

    /// Normalizes a raw orientation value (absent → 1; outside 1…8 → 1, flagged invalid).
    public static func normalizedOrientation(_ raw: Int?) -> (value: Int, invalid: Bool) {
        guard let raw else { return (1, false) }
        return (1...8).contains(raw) ? (raw, false) : (1, true)
    }

    /// Trimmed non-empty text or nil.
    public static func cleanedText(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A finite positive number or nil.
    public static func positiveFinite(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    /// True when both declared dimensions are within 1…131072 (document 30 bound).
    public static func dimensionsAreValid(width: Int, height: Int) -> Bool {
        (1...maximumDimension).contains(width) && (1...maximumDimension).contains(height)
    }
}

/// The descriptive values a file declares (S19c; S19 brief section 2.4): IPTC title, caption,
/// creator, copyright and location, and its keywords. They are the **file's** values: the
/// Metadata panel shows them ("from file") until the catalog sets its own, and a file's keywords
/// become catalog keywords of the import baseline. Texts are stored in the catalog's form (NFC,
/// no control characters, bounded); what does not fit that form is left out, never guessed at.
public struct EmbeddedDescriptive: Sendable, Hashable {
    public static let maximumKeywords = 512

    public let fields: [DescriptiveField: String]
    /// Distinct by lookup key, in the file's order.
    public let keywords: [String]

    /// Cleans raw values: a field's control characters are removed (a line break is kept in the
    /// caption only), the text is trimmed, NFC-normalized and clipped to the field bound; empty
    /// results are dropped. Keyword names follow ``KeywordName/normalized(_:)``.
    public init(fields raw: [DescriptiveField: String] = [:], keywords rawKeywords: [String] = []) {
        var fields: [DescriptiveField: String] = [:]
        for (field, text) in raw {
            if let cleaned = Self.cleaned(text, for: field) { fields[field] = cleaned }
        }
        var keywords: [String] = []
        var seen = Set<String>()
        for name in rawKeywords {
            guard keywords.count < Self.maximumKeywords, let cleaned = KeywordName.normalized(Self.withoutControls(name, keepLineBreaks: false)),
                  seen.insert(KeywordName.lookup(cleaned)).inserted
            else { continue }
            keywords.append(cleaned)
        }
        self.fields = fields
        self.keywords = keywords
    }

    public var isEmpty: Bool { fields.isEmpty && keywords.isEmpty }

    static func withoutControls(_ text: String, keepLineBreaks: Bool) -> String {
        var kept = String.UnicodeScalarView()
        let unified = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for scalar in unified.unicodeScalars {
            if scalar.value == 0x0A {
                kept.append(keepLineBreaks ? scalar : " ")
            } else if scalar.value >= 0x20, scalar.value != 0x7F {
                kept.append(scalar)
            }
        }
        return String(kept)
    }

    /// The stored form of a raw field value, or nil when nothing is left.
    public static func cleaned(_ text: String, for field: DescriptiveField) -> String? {
        let base = withoutControls(text, keepLineBreaks: field.allowsLineBreaks)
            .trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        var clipped = String.UnicodeScalarView()
        for scalar in base.unicodeScalars.prefix(DescriptiveText.maximumScalars) { clipped.append(scalar) }
        // Clipping can expose white space or split a composed sequence: normalize once more.
        let result = String(clipped).trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        return result.isEmpty || !DescriptiveText.isValid(result, for: field) ? nil : result
    }
}

/// Why a file cannot be imported as a photo (outcome `unsupported`).
public enum UnsupportedReason: String, Sendable, Hashable, Codable {
    case renderedFormat
    case sidecar
    case notAPhoto
    case symbolicLink
    case package
    /// ImageIO cannot open it or reports an incomplete source.
    case unreadable
    /// ImageIO's type does not conform to camera RAW.
    case notRaw
    /// Declared dimensions are missing or outside 1…131072 (document 05).
    case invalidDimensions
    /// S19d-1: a JPEG/HEIF beside a RAW with the same name in the same folder. It is the
    /// RAW's companion (ADR-037 item 4), never a second standalone photo; attaching it to the
    /// RAW as a sidecar is the rest of S19d, so until then it is reported, not imported.
    case rawCompanion
    /// S19d-1: recognized rendered formats that are not supported source formats (ADR-047).
    /// `renderedFormat` remains the reason for every other non-RAW image type.
    case formatAVIF
    case formatJPEGXL
    case formatWebP
    case formatGIF
    case formatBMP
    case formatPSD
}

/// The result of reading a candidate file's metadata.
public enum SourceMetadataResult: Sendable, Hashable {
    case photo(SourceImageMetadata)
    case unsupported(UnsupportedReason)
}

/// The versioned asset metadata JSON (`assets.metadata`): `{"v":1,…}` with sorted keys,
/// finite numbers, ≤16 KiB. Excludes GPS, serial numbers, owner names and maker-note blobs
/// (document 34). Encoding lives here so the bytes are the same everywhere.
///
/// S19c (`"v":2`): a file that declares descriptive values also stores `title`, `caption`,
/// `creator`, `copyright`, `sublocation`, `city`, `state`, `country` (each only when present)
/// and `keywords` (a list of names). A file that declares none keeps the version 1 bytes
/// exactly. If the version 2 bytes would exceed 16 KiB the keywords are left out, and then
/// every descriptive value (the version 1 bytes), so a long caption never fails an import.
public enum AssetMetadataEncoding {
    public static let version = 1
    /// The version of a payload with the S19c descriptive keys.
    public static let descriptiveVersion = 2
    public static let maximumByteCount = 16 * 1024

    struct Payload: Encodable {
        let v: Int
        let width: Int
        let height: Int
        let dimensionsSource: String
        let orientationInvalid: Bool?
        let captureOffset: String?
        let make: String?
        let model: String?
        let lensModel: String?
        let lensMake: String?
        let focalLength: Double?
        let fNumber: Double?
        let exposureTime: Double?
        let iso: Int?
        let typeIdentifier: String
        let originalFileName: String
        // S19c (version 2 only; absent keys are omitted).
        var title: String?
        var caption: String?
        var creator: String?
        var copyright: String?
        var sublocation: String?
        var city: String?
        var state: String?
        var country: String?
        var keywords: [String]?
    }

    public static func encode(_ metadata: SourceImageMetadata, originalFileName: String) throws(PhotoError) -> Data {
        func payload(embedded: EmbeddedDescriptive?, keywords: Bool) -> Payload {
            var payload = Payload(
                v: embedded == nil ? version : descriptiveVersion, width: metadata.width, height: metadata.height,
                dimensionsSource: "metadataDeclared",
                orientationInvalid: metadata.orientationInvalid ? true : nil, captureOffset: metadata.captureOffset,
                make: metadata.make, model: metadata.model, lensModel: metadata.lensModel, lensMake: metadata.lensMake,
                focalLength: metadata.focalLength, fNumber: metadata.fNumber, exposureTime: metadata.exposureTime,
                iso: metadata.iso, typeIdentifier: metadata.typeIdentifier, originalFileName: originalFileName
            )
            if let embedded {
                payload.title = embedded.fields[.title]
                payload.caption = embedded.fields[.caption]
                payload.creator = embedded.fields[.creator]
                payload.copyright = embedded.fields[.copyright]
                payload.sublocation = embedded.fields[.sublocation]
                payload.city = embedded.fields[.city]
                payload.state = embedded.fields[.state]
                payload.country = embedded.fields[.country]
                if keywords, !embedded.keywords.isEmpty { payload.keywords = embedded.keywords }
            }
            return payload
        }
        var candidates = [payload(embedded: nil, keywords: false)]
        if let embedded = metadata.embedded {
            if !embedded.fields.isEmpty { candidates.insert(payload(embedded: EmbeddedDescriptive(fields: embedded.fields), keywords: false), at: 0) }
            if !embedded.keywords.isEmpty { candidates.insert(payload(embedded: embedded, keywords: true), at: 0) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .throw
        var last = 0
        // The fullest payload that fits 16 KiB: with keywords, then fields only, then version 1.
        for candidate in candidates {
            let data: Data
            do {
                data = try encoder.encode(candidate)
            } catch {
                throw PhotoError(.invalidInput, safeDiagnostic: "asset metadata is not encodable (non-finite number)")
            }
            if data.count <= maximumByteCount { return data }
            last = data.count
        }
        throw PhotoError(.invalidInput, safeDiagnostic: "asset metadata is \(last) bytes, over 16 KiB")
    }
}
