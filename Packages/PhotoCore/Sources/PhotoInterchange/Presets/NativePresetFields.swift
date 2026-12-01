import PhotoDomain
import PhotoParsers

/// The native field table of presets made in TruongRoom (S22c; INT-3): which native field paths a
/// native preset document may hold, how each is read from and written into a
/// ``PresetRecipeDelta``, and which Camera Raw rows (if any) it maps to for export.
///
/// It follows ``PresetFieldTable/storable`` (PhotoDomain): every setting of every operation the
/// Beta 1 graph renders, except the crop (a preset crop is import-only, E-XMP-CROP). A slice that
/// adds an operation adds its fields there and its export rows in ``PresetApplyPlan``; this table
/// and the writer follow.
///
/// Lexical forms (each value printable ASCII; see `NativePresetDocument`):
/// - Exposure `+0.37`, `0.00`, `-1.50` (S22c's form);
/// - every other integer `+15`, `0`, `-20` (an explicit `+` exactly when positive, no leading 0);
/// - a point curve: an `rdf:Seq` of `"x, y"` items; the splits: an `rdf:Seq` of three integers;
/// - a token (the treatment `color`/`grayscale`, the vignette style) as itself;
/// - white balance: an `rdf:Seq` `asShot`, or `custom`/`auto`, the kelvin and the tint.
public struct NativePresetField: Sendable {
    /// `exposure.ev`: the ``PresetFieldTable`` path.
    public let path: String
    public let title: String
    public let operation: String
    public let version: Int
    let kind: PresetValueKind

    /// The Camera Raw rows an export writes for this setting (empty: a TruongRoom-only setting,
    /// which Lightroom presets have no field for).
    public var crsRowIDs: [String] { PresetApplyPlan.exportRows(for: path) }
    /// The first export row (S22c's single-row form).
    public var crsRowID: String? { crsRowIDs.first }

    /// The value in the native document, or nil when the delta leaves the setting untouched.
    func lexical(_ delta: PresetRecipeDelta) -> CRSEncodedValue? {
        delta.settings[path].flatMap { NativePresetFields.encode($0, path: path) }
    }
}

public enum NativePresetFields {
    /// The table version recorded with each native version (the manifest's `tableVersion`). The
    /// document format is unchanged by INT-3; a path an older build does not know is reported as
    /// "a setting from a newer TruongRoom", so the version stays.
    public static let tableVersion = "native-preset/1"

    /// The mutable form of a ``PresetRecipeDelta`` while a document is read.
    public struct Builder: Sendable {
        var settings: [String: PresetSettingValue] = [:]

        var delta: PresetRecipeDelta { PresetRecipeDelta(settings: settings) }
    }

    public static let all: [NativePresetField] = PresetFieldTable.storable.map { field in
        NativePresetField(path: field.path, title: field.title, operation: field.operation, version: field.version, kind: field.kind)
    }

    private static let index: [String: NativePresetField] = Dictionary(uniqueKeysWithValues: all.map { ($0.path, $0) })

    public static func field(_ path: String) -> NativePresetField? {
        index[path]
    }

    /// The settings a delta holds, in table order.
    public static func present(in delta: PresetRecipeDelta) -> [NativePresetField] {
        all.filter { delta.settings[$0.path] != nil }
    }

    /// The native document of a version: the delta's settings, the export UUID and the version.
    /// A setting this table cannot store (an import-only crop, an unknown path) is refused.
    public static func document(of delta: PresetRecipeDelta, presetUUID: String, versionID: PresetVersionID) throws(ParseFailure) -> NativePresetDocument {
        var settings: [NativePresetSetting] = []
        for (path, value) in delta.settings {
            guard index[path] != nil, let encoded = encode(value, path: path) else {
                throw ParseFailure(.malformed, "a preset setting cannot be stored in a native preset")
            }
            settings.append(NativePresetSetting(path: path, value: encoded))
        }
        return try NativePresetDocument(presetUUID: presetUUID, versionID: versionID.description, settings: settings)
    }

    /// What a stored document holds for this build.
    public struct Reading: Sendable, Hashable {
        /// Every known setting, as native values.
        public let delta: PresetRecipeDelta
        /// Paths this build does not know (a preset made by a newer TruongRoom), in path order.
        public let unknownPaths: [String]
    }

    /// Reads a stored document. A known path with a value it does not accept means the stored
    /// bytes are damaged (`integrity`); an unknown path is kept for the report.
    public static func read(_ document: NativePresetDocument) throws(ParseFailure) -> Reading {
        var builder = Builder()
        var unknown: [String] = []
        for setting in document.settings {
            guard let field = index[setting.path] else {
                unknown.append(setting.path)
                continue
            }
            guard assign(setting.value, to: field, &builder) else {
                throw ParseFailure(.integrity, "a stored native preset holds a value its field does not accept")
            }
        }
        return Reading(delta: builder.delta, unknownPaths: unknown)
    }

    /// Sets one stored value into a builder; false when the value is not one the field accepts.
    static func assign(_ encoded: CRSEncodedValue, to field: NativePresetField, _ builder: inout Builder) -> Bool {
        guard let value = decode(encoded, path: field.path, kind: field.kind), PresetFieldTable.field(field.path)?.accepts(value) == true,
              encode(value, path: field.path) == encoded
        else { return false }
        builder.settings[field.path] = value
        return true
    }

    // MARK: Lexical forms

    /// The stored form of a value; nil when the value is not storable.
    static func encode(_ value: PresetSettingValue, path: String) -> CRSEncodedValue? {
        guard let field = PresetFieldTable.field(path), field.storable, field.accepts(value) else { return nil }
        switch value {
        case .integer(let number):
            if path == PresetFieldTable.exposurePath {
                return (try? ExposureValue(hundredths: number)).map { .scalar($0.displayText) }
            }
            return .scalar(integerText(number))
        case .knots(let knots):
            return .sequence(knots.map { "\($0.x), \($0.y)" })
        case .splits(let splits):
            return .sequence(splits.map(integerText))
        case .token(let token):
            return .scalar(token)
        case .whiteBalance(let setting):
            guard let mode = setting.mode, let temperature = setting.temperature, let tint = setting.tint else { return .sequence(["asShot"]) }
            return .sequence([mode.rawValue, integerText(temperature), integerText(tint)])
        case .crop:
            return nil
        }
    }

    static func decode(_ encoded: CRSEncodedValue, path: String, kind: PresetValueKind) -> PresetSettingValue? {
        switch (kind, encoded) {
        case (.integer, .scalar(let text)):
            if path == PresetFieldTable.exposurePath { return exposureHundredths(text).map(PresetSettingValue.integer) }
            return integer(text).map(PresetSettingValue.integer)
        case (.knots, .sequence(let items)):
            var knots: [CurveKnot] = []
            for item in items {
                let parts = item.split(separator: ",", omittingEmptySubsequences: false)
                guard parts.count == 2, parts[1].hasPrefix(" "), let x = unsigned(String(parts[0])), let y = unsigned(String(parts[1].dropFirst()))
                else { return nil }
                knots.append(CurveKnot(x: x, y: y))
            }
            return .knots(knots)
        case (.splits, .sequence(let items)):
            let numbers = items.compactMap(integer)
            return numbers.count == items.count ? .splits(numbers) : nil
        case (.token, .scalar(let text)):
            return .token(text)
        case (.whiteBalance, .sequence(let items)):
            if items == ["asShot"] { return .whiteBalance(.asShot) }
            guard items.count == 3, let mode = WhiteBalanceMode(rawValue: items[0]), let temperature = integer(items[1]), let tint = integer(items[2]),
                  let setting = try? WhiteBalanceSetting(mode: mode, temperature: temperature, tint: tint)
            else { return nil }
            return .whiteBalance(setting)
        default:
            return nil
        }
    }

    /// `+15`, `0`, `-20`.
    static func integerText(_ number: Int) -> String { number > 0 ? "+\(number)" : "\(number)" }

    /// The canonical integer text (``integerText(_:)``) back to its number; nil for anything else
    /// (a `+` before 0 or a negative number, a leading zero, more than 9 digits).
    static func integer(_ text: String) -> Int? {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return nil }
        var sign = 0
        var digits = bytes[...]
        if bytes[0] == UInt8(ascii: "+") || bytes[0] == UInt8(ascii: "-") {
            sign = bytes[0] == UInt8(ascii: "+") ? 1 : -1
            digits = bytes.dropFirst()
        }
        guard !digits.isEmpty, digits.count <= 9, digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              digits.count == 1 || digits.first != UInt8(ascii: "0")
        else { return nil }
        let magnitude = digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        if magnitude == 0 { return sign == 0 ? 0 : nil }
        guard sign != 0 else { return nil }
        return sign * magnitude
    }

    /// `0`, `64`, `255`: 1…3 digits, no sign, no leading zero (curve coordinates).
    static func unsigned(_ text: String) -> Int? {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 3, bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), bytes.count == 1 || bytes[0] != UInt8(ascii: "0")
        else { return nil }
        return bytes.reduce(0) { $0 * 10 + Int($1 - 0x30) }
    }

    /// `+0.37`, `-1.50`, `0.00`: an optional sign (`+` only before a positive value), digits,
    /// `.` and exactly two digits; the canonical text of ``ExposureValue/displayText``.
    static func exposureHundredths(_ text: String) -> Int? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 4, bytes.count <= 8 else { return nil }
        var index = 0
        var sign = 0
        if bytes[0] == UInt8(ascii: "+") || bytes[0] == UInt8(ascii: "-") {
            sign = bytes[0] == UInt8(ascii: "+") ? 1 : -1
            index = 1
        }
        let body = bytes[index...]
        guard body.count >= 4, body[body.endIndex - 3] == UInt8(ascii: ".") else { return nil }
        let whole = body[body.startIndex..<(body.endIndex - 3)]
        let fraction = body[(body.endIndex - 2)...]
        guard !whole.isEmpty, whole.count <= 3, (whole.count == 1 || whole.first != UInt8(ascii: "0")),
              (whole + fraction).allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
        else { return nil }
        let magnitude = whole.reduce(0) { $0 * 10 + Int($1 - 0x30) } * 100 + fraction.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        // Canonical sign: "+" exactly when positive, "-" exactly when negative.
        if magnitude == 0 { return sign == 0 ? 0 : nil }
        guard sign != 0 else { return nil }
        return sign * magnitude
    }
}
