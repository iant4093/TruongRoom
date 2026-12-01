/// Where the bytes came from. A file next to a photo (`sidecar`, S22b) may be a photo sidecar; a
/// file the user imports as a preset (`presetFile`) never defaults to one (document 32: "a missing
/// PresetType does not default to a preset").
public enum CRSDocumentContext: String, Sendable, Hashable {
    case presetFile
    case sidecar
}

/// What an XMP document is, decided from its content, never from its extension.
public enum CRSDocumentClass: String, Sendable, Hashable, CaseIterable {
    /// `crs:PresetType="Normal"`.
    case developPreset
    /// `crs:PresetType="Look"` (a profile/look; no table renderer exists).
    case lookProfile
    /// Camera Raw settings without `PresetType`, read in sidecar context.
    case photoSidecar
    /// `crs:AlreadyApplied="True"`: metadata of an already rendered file; never applied.
    case renderedOutput
    /// Camera Raw settings without a usable `PresetType`, outside sidecar context.
    case unknownSettingsFile
    /// No Camera Raw property at all.
    case noCameraRawSettings
}

/// `crs:ProcessVersion` (ADR-049.1, ADR-054.1). 15.4 is the current process. Any other version of
/// the PV2012 family (6.7 and later, including 10.x, 11.x and newer than 15.4) is applied with a
/// warning. PV2003/PV2010 (before 6.7) use other field names and are unsupported. A develop
/// preset may omit the field (the photo's process is then kept).
public enum CRSProcessVersion: Sendable, Hashable {
    case absent
    case current
    case otherPV2012(String, newer: Bool)
    case legacy(String)
    case unreadable

    public static let currentText = "15.4"
}

public struct CRSCurvePoint: Sendable, Hashable {
    public let x: Int
    public let y: Int

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }
}

public struct CRSLanguageText: Sendable, Hashable {
    public let language: String
    public let text: String

    public init(language: String, text: String) {
        self.language = language
        self.text = text
    }
}

/// A typed external value. The exact lexical text stays beside it in ``CRSField/lexical``.
public enum CRSTypedValue: Sendable, Hashable {
    case integer(Int)
    case decimal(Double)
    case boolean(Bool)
    case text(String)
    case languageAlternatives([CRSLanguageText])
    case curve([CRSCurvePoint])
    case opaque(XMPValue)

    /// The numeric value of an integer or decimal.
    public var number: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .decimal(let value): value
        default: nil
        }
    }

    /// True for an empty string, array, structure, alternative list or curve.
    public var isEmpty: Bool {
        switch self {
        case .text(let text): text.isEmpty
        case .languageAlternatives(let items): items.isEmpty
        case .curve(let points): points.isEmpty
        case .opaque(let value): value.isEmpty
        case .integer, .decimal, .boolean: false
        }
    }
}

/// Why a field is invalid. Any invalid field makes the whole document unusable as a preset
/// (lab classifier spec sections 3.3–3.4 and 6): never an order-dependent overwrite or a guess.
public enum CRSFieldProblem: String, Sendable, Hashable, CaseIterable {
    case notAnInteger
    case notADecimal
    case notABoolean
    case notAFlag
    case outOfRange
    case wrongShape
    case invalidCurve
    case conflictingDuplicate
    case crossFieldConflict
    case unreadableProcessVersion

    /// A fixed phrase (never input text).
    public var reason: String {
        switch self {
        case .notAnInteger: "not an integer"
        case .notADecimal: "not an invariant decimal number"
        case .notABoolean: "not True/False/true/false"
        case .notAFlag: "not 0 or 1"
        case .outOfRange: "outside the documented range"
        case .wrongShape: "the RDF value has the wrong shape for this field"
        case .invalidCurve: "curve points must be an rdf:Seq of 2 to 64 'x, y' pairs 0-255 with x strictly increasing from 0 to 255"
        case .conflictingDuplicate: "assigned more than once with different values"
        case .crossFieldConflict: "Treatment and ConvertToGrayscale disagree"
        case .unreadableProcessVersion: "the process version is not a major.minor number"
        }
    }
}

/// One Camera Raw field as read: its table row (nil: unknown, no fuzzy matching), its exact text,
/// its typed value, and what is wrong with it, if anything.
public struct CRSField: Sendable, Hashable {
    /// The local name (`Exposure2012`).
    public let name: String
    /// The table path (`Exposure2012`, `MaskGroupBasedCorrections[]/LocalExposure2012`).
    public let path: String
    public let rowID: String?
    /// The exact text of a scalar value (nil for arrays and structures).
    public let lexical: String?
    public let value: CRSTypedValue?
    public let problem: CRSFieldProblem?
    /// An enumeration field whose text is not one of the row's listed values.
    public let isUnrecognizedValue: Bool
    /// How many identical assignments were collapsed into this field (1: assigned once).
    public let assignments: Int

    public init(
        name: String, path: String, rowID: String?, lexical: String?, value: CRSTypedValue?, problem: CRSFieldProblem?,
        isUnrecognizedValue: Bool = false, assignments: Int = 1
    ) {
        self.name = name
        self.path = path
        self.rowID = rowID
        self.lexical = lexical
        self.value = value
        self.problem = problem
        self.isUnrecognizedValue = isUnrecognizedValue
        self.assignments = assignments
    }

    public var row: CRSFieldRow? {
        CRSFieldTable.row(namespace: XMPNamespace.cameraRaw, path: path)
    }

    public var text: String? {
        if case .text(let text) = value { return text }
        return nil
    }

    public var boolean: Bool? {
        if case .boolean(let flag) = value { return flag }
        return nil
    }

    /// The `x-default` text of a language alternative (else its first item).
    public var defaultLanguageText: String? {
        guard case .languageAlternatives(let items) = value else { return nil }
        return (items.first { $0.language == "x-default" } ?? items.first)?.text
    }

    /// The text of a scalar Camera Raw member of a structure value (`Look` → `Name`).
    public func member(_ name: String) -> String? {
        guard case .opaque(.structure(let fields)) = value else { return nil }
        for field in fields where field.name == XMPName(XMPNamespace.cameraRaw, name) {
            if case .scalar(let text) = field.value { return text }
        }
        return nil
    }

    /// Whether the row's inert rule holds for this value.
    public var isInertValue: Bool {
        guard let row, problem == nil else { return false }
        switch row.inert {
        case .none:
            return false
        case .always:
            return true
        case .zeroOrEmpty:
            if let number = value?.number { return number == 0 }
            return value?.isEmpty ?? false
        case .number(let expected):
            return value?.number == expected
        }
    }

    func with(problem: CRSFieldProblem) -> CRSField {
        CRSField(
            name: name, path: path, rowID: rowID, lexical: lexical, value: nil, problem: problem, isUnrecognizedValue: false,
            assignments: assignments
        )
    }
}

/// One `CorrectionMasks` item: a mask component.
public struct CRSMaskComponent: Sendable, Hashable {
    public let fields: [CRSField]

    public init(fields: [CRSField]) {
        self.fields = fields
    }

    public func field(_ name: String) -> CRSField? {
        fields.first { $0.name == name }
    }
}

/// One `MaskGroupBasedCorrections` item: a local correction with its mask components, in stored
/// order (the order is the stacking order and is never changed).
public struct CRSCorrection: Sendable, Hashable {
    public let fields: [CRSField]
    public let masks: [CRSMaskComponent]

    public init(fields: [CRSField], masks: [CRSMaskComponent]) {
        self.fields = fields
        self.masks = masks
    }

    public func field(_ name: String) -> CRSField? {
        fields.first { $0.name == name }
    }
}

/// The structural reading of one document's Camera Raw settings: class, process version, typed
/// fields and corrections, and every invalid field. It makes no capability or appearance claim.
public struct CRSClassifiedDocument: Sendable, Hashable {
    public let documentClass: CRSDocumentClass
    public let processVersion: CRSProcessVersion
    public let requiresRGBTables: Bool
    /// Top-level fields in table order, unknown fields last by name.
    public let fields: [CRSField]
    public let corrections: [CRSCorrection]
    /// Properties in other namespaces (kept in the stored bytes; not Camera Raw settings).
    public let foreignPropertyCount: Int
    public let toolkit: String?

    public init(
        documentClass: CRSDocumentClass, processVersion: CRSProcessVersion, requiresRGBTables: Bool, fields: [CRSField],
        corrections: [CRSCorrection], foreignPropertyCount: Int, toolkit: String?
    ) {
        self.documentClass = documentClass
        self.processVersion = processVersion
        self.requiresRGBTables = requiresRGBTables
        self.fields = fields
        self.corrections = corrections
        self.foreignPropertyCount = foreignPropertyCount
        self.toolkit = toolkit
    }

    public func field(_ name: String) -> CRSField? {
        fields.first { $0.name == name }
    }

    /// Every field with a problem, nested ones included.
    public var invalidFields: [CRSField] {
        var result = fields.filter { $0.problem != nil }
        for correction in corrections {
            result += correction.fields.filter { $0.problem != nil }
            for mask in correction.masks {
                result += mask.fields.filter { $0.problem != nil }
            }
        }
        return result
    }

    public var isValid: Bool { invalidFields.isEmpty }

    /// A deterministic text of every typed field (one line per field: path, kind, value), used
    /// only to hash "the same typed content". It is not an interchange format.
    public var canonicalTypedText: String {
        var lines: [String] = []
        for field in fields { lines.append(CRSClassifierCore.canonicalLine(field, path: field.path)) }
        for (index, correction) in corrections.enumerated() {
            let base = "\(CRSFieldTable.correctionRoot)[\(index)]/"
            for field in correction.fields { lines.append(CRSClassifierCore.canonicalLine(field, path: base + field.name)) }
            for (maskIndex, mask) in correction.masks.enumerated() {
                let maskBase = base + "\(CRSFieldTable.maskRoot)[\(maskIndex)]/"
                for field in mask.fields { lines.append(CRSClassifierCore.canonicalLine(field, path: maskBase + field.name)) }
            }
        }
        return lines.joined(separator: "\n")
    }

    /// SHA-256 of ``canonicalTypedText`` (32 bytes).
    public var typedHash: [UInt8] {
        ParserSHA256.digest(Array(canonicalTypedText.utf8))
    }
}

/// The classifier core (S22 brief sections 2–3 and 5; lab classifier spec sections 2–3): document
/// class, process-version gate, lexical typing by table row, duplicate and conflict detection.
/// Portable (PhotoParsers) and fuzzed on Linux (`FuzzCRSClassify`). What a field *does* in this
/// build (supported, deferred, substituted …) is decided by PhotoInterchange from the capability
/// set; nothing here knows an operator.
public enum CRSClassifierCore {
    public static let maximumCurvePoints = 64
    public static let minimumCurvePoints = 2

    /// Bytes → strict reader → RDF properties → classification.
    public static func classify(
        bytes: [UInt8], context: CRSDocumentContext, limits: XMPLimits = .standard
    ) throws(ParseFailure) -> CRSClassifiedDocument {
        let document = try XMPReader.parse(bytes, limits: limits)
        let properties = try RDFPropertyReader.read(document)
        return classify(properties, context: context)
    }

    public static func classify(_ properties: XMPPropertySet, context: CRSDocumentContext) -> CRSClassifiedDocument {
        let cameraRaw = properties.properties(in: XMPNamespace.cameraRaw)
        let foreign = properties.properties.count - cameraRaw.count
        var fields: [CRSField] = []
        var corrections: [CRSCorrection] = []
        for (name, values) in grouped(cameraRaw) {
            if name == CRSFieldTable.correctionRoot {
                let (field, parsed) = correctionList(values)
                fields.append(field)
                corrections = parsed
            } else {
                fields.append(resolve(name: name, path: name, values: values))
            }
        }
        fields = crossChecked(fields)
        fields.sort { ($0.rowID ?? "~", $0.name) < ($1.rowID ?? "~", $1.name) }

        var processVersion = CRSProcessVersion.absent
        if let index = fields.firstIndex(where: { $0.name == "ProcessVersion" }), fields[index].problem == nil {
            processVersion = parseProcessVersion(fields[index].text)
            if processVersion == .unreadable {
                fields[index] = fields[index].with(problem: .unreadableProcessVersion)
            }
        }
        func lookup(_ name: String) -> CRSField? {
            fields.first { $0.name == name }
        }
        let documentClass: CRSDocumentClass
        if cameraRaw.isEmpty {
            documentClass = .noCameraRawSettings
        } else if lookup("AlreadyApplied")?.boolean == true {
            documentClass = .renderedOutput
        } else if let presetType = lookup("PresetType") {
            switch presetType.text ?? "" {
            case "Normal": documentClass = .developPreset
            case "Look": documentClass = .lookProfile
            default: documentClass = .unknownSettingsFile
            }
        } else {
            documentClass = context == .sidecar ? .photoSidecar : .unknownSettingsFile
        }
        return CRSClassifiedDocument(
            documentClass: documentClass, processVersion: processVersion,
            requiresRGBTables: lookup("RequiresRGBTables")?.boolean == true, fields: fields, corrections: corrections,
            foreignPropertyCount: foreign, toolkit: properties.toolkit
        )
    }

    // MARK: Grouping and duplicates

    /// Properties grouped by local name, in first-appearance order.
    private static func grouped(_ properties: [XMPProperty]) -> [(String, [XMPValue])] {
        var order: [String] = []
        var values: [String: [XMPValue]] = [:]
        for property in properties {
            if values[property.name.local] == nil { order.append(property.name.local) }
            values[property.name.local, default: []].append(property.value)
        }
        return order.map { ($0, values[$0] ?? []) }
    }

    /// One field from every assignment of a name. Identical assignments (the same typed value, or
    /// for untyped shapes the same RDF value) collapse into one and are counted; different ones
    /// are a conflict (lab classifier spec 3.3).
    static func resolve(name: String, path: String, values: [XMPValue]) -> CRSField {
        let row = CRSFieldTable.row(namespace: XMPNamespace.cameraRaw, path: path)
        guard let first = values.first else {
            return CRSField(name: name, path: path, rowID: row?.rowID, lexical: nil, value: nil, problem: .wrongShape)
        }
        let typed = typedField(name: name, path: path, row: row, value: first)
        guard values.count > 1 else { return typed }
        for other in values.dropFirst() {
            let next = typedField(name: name, path: path, row: row, value: other)
            let same = typed.problem == nil && next.problem == nil ? typed.value == next.value : first == other
            guard same else { return typed.with(problem: .conflictingDuplicate) }
        }
        return CRSField(
            name: typed.name, path: typed.path, rowID: typed.rowID, lexical: typed.lexical, value: typed.value, problem: typed.problem,
            isUnrecognizedValue: typed.isUnrecognizedValue, assignments: values.count
        )
    }

    /// `Treatment` against `ConvertToGrayscale` (lab classifier spec 3.3).
    private static func crossChecked(_ fields: [CRSField]) -> [CRSField] {
        guard let treatment = fields.firstIndex(where: { $0.name == "Treatment" }),
              let grayscale = fields.firstIndex(where: { $0.name == "ConvertToGrayscale" }),
              fields[treatment].problem == nil, fields[grayscale].problem == nil,
              let text = fields[treatment].text, !fields[treatment].isUnrecognizedValue, let flag = fields[grayscale].boolean,
              (text == "Black & White") != flag
        else { return fields }
        var result = fields
        result[treatment] = fields[treatment].with(problem: .crossFieldConflict)
        result[grayscale] = fields[grayscale].with(problem: .crossFieldConflict)
        return result
    }

    // MARK: Local corrections

    /// `MaskGroupBasedCorrections`: an `rdf:Seq` of structures, each with a `CorrectionMasks`
    /// `rdf:Seq` of structures. Any other shape is invalid.
    private static func correctionList(_ values: [XMPValue]) -> (CRSField, [CRSCorrection]) {
        let name = CRSFieldTable.correctionRoot
        let row = CRSFieldTable.row(namespace: XMPNamespace.cameraRaw, path: name)
        func field(_ problem: CRSFieldProblem?) -> CRSField {
            CRSField(
                name: name, path: name, rowID: row?.rowID, lexical: nil, value: problem == nil ? values.first.map { CRSTypedValue.opaque($0) } : nil,
                problem: problem, assignments: values.count
            )
        }
        guard values.count == 1 else { return (field(.conflictingDuplicate), []) }
        guard case .array(.seq, let items) = values[0] else { return (field(.wrongShape), []) }
        var corrections: [CRSCorrection] = []
        for item in items {
            guard case .structure(let members) = item.value else { return (field(.wrongShape), []) }
            let prefix = name + "[]/"
            var fields: [CRSField] = []
            var masks: [CRSMaskComponent] = []
            for (memberName, memberValues) in grouped(members.filter { $0.name.namespace == XMPNamespace.cameraRaw }) {
                if memberName == CRSFieldTable.maskRoot {
                    let (maskField, parsed) = maskList(memberValues, prefix: prefix)
                    fields.append(maskField)
                    masks = parsed
                } else {
                    fields.append(resolve(name: memberName, path: prefix + memberName, values: memberValues))
                }
            }
            fields.sort { ($0.rowID ?? "~", $0.name) < ($1.rowID ?? "~", $1.name) }
            corrections.append(CRSCorrection(fields: fields, masks: masks))
        }
        return (field(nil), corrections)
    }

    private static func maskList(_ values: [XMPValue], prefix: String) -> (CRSField, [CRSMaskComponent]) {
        let name = CRSFieldTable.maskRoot
        let path = prefix + name
        let row = CRSFieldTable.row(namespace: XMPNamespace.cameraRaw, path: path)
        func field(_ problem: CRSFieldProblem?) -> CRSField {
            CRSField(
                name: name, path: path, rowID: row?.rowID, lexical: nil, value: problem == nil ? values.first.map { CRSTypedValue.opaque($0) } : nil,
                problem: problem, assignments: values.count
            )
        }
        guard values.count == 1 else { return (field(.conflictingDuplicate), []) }
        guard case .array(.seq, let items) = values[0] else { return (field(.wrongShape), []) }
        var masks: [CRSMaskComponent] = []
        for item in items {
            guard case .structure(let members) = item.value else { return (field(.wrongShape), []) }
            var fields: [CRSField] = []
            for (memberName, memberValues) in grouped(members.filter { $0.name.namespace == XMPNamespace.cameraRaw }) {
                fields.append(resolve(name: memberName, path: path + "[]/" + memberName, values: memberValues))
            }
            fields.sort { ($0.rowID ?? "~", $0.name) < ($1.rowID ?? "~", $1.name) }
            masks.append(CRSMaskComponent(fields: fields))
        }
        return (field(nil), masks)
    }

    // MARK: Lexical typing

    static func typedField(name: String, path: String, row: CRSFieldRow?, value: XMPValue) -> CRSField {
        var lexical: String?
        if case .scalar(let text) = value { lexical = text }
        func make(_ typed: CRSTypedValue?, _ problem: CRSFieldProblem? = nil, unrecognized: Bool = false) -> CRSField {
            CRSField(name: name, path: path, rowID: row?.rowID, lexical: lexical, value: typed, problem: problem, isUnrecognizedValue: unrecognized)
        }
        guard let row else { return make(.opaque(value)) }
        // Bookkeeping that is never used is never type-checked either: it is only retained.
        if row.inert == .always { return make(.opaque(value)) }
        switch row.type {
        case .opaque:
            return make(.opaque(value))
        case .integer(let minimum, let maximum):
            guard let lexical else { return make(nil, .wrongShape) }
            guard let integer = parseInteger(lexical) else { return make(nil, .notAnInteger) }
            guard integer >= minimum, integer <= maximum else { return make(nil, .outOfRange) }
            return make(.integer(integer))
        case .decimal(let minimum, let maximum):
            guard let lexical else { return make(nil, .wrongShape) }
            guard let number = parseDecimal(lexical) else { return make(nil, .notADecimal) }
            guard number >= minimum, number <= maximum else { return make(nil, .outOfRange) }
            return make(.decimal(number))
        case .number:
            // Unranged and unverified units: a number when it reads as one, else retained text.
            guard let lexical else { return make(.opaque(value)) }
            if let number = parseDecimal(lexical) { return make(.decimal(number)) }
            return make(.text(lexical))
        case .boolean:
            guard let lexical else { return make(nil, .wrongShape) }
            switch lexical {
            case "True", "true": return make(.boolean(true))
            case "False", "false": return make(.boolean(false))
            default: return make(nil, .notABoolean)
            }
        case .flag01:
            guard let lexical else { return make(nil, .wrongShape) }
            switch lexical {
            case "0": return make(.integer(0))
            case "1": return make(.integer(1))
            default: return make(nil, .notAFlag)
            }
        case .text:
            guard let lexical else { return make(nil, .wrongShape) }
            return make(.text(lexical))
        case .enumeration(let allowed):
            guard let lexical else { return make(nil, .wrongShape) }
            return make(.text(lexical), unrecognized: !allowed.contains(lexical))
        case .langAlt:
            switch value {
            case .scalar(let text):
                return make(.languageAlternatives([CRSLanguageText(language: "x-default", text: text)]))
            case .array(.alt, let items):
                var texts: [CRSLanguageText] = []
                for item in items {
                    guard case .scalar(let text) = item.value else { return make(nil, .wrongShape) }
                    texts.append(CRSLanguageText(language: item.language ?? "x-default", text: text))
                }
                return make(.languageAlternatives(texts))
            default:
                return make(nil, .wrongShape)
            }
        case .curve:
            guard case .array(let kind, let items) = value else { return make(nil, .wrongShape) }
            guard kind == .seq, let points = parseCurve(items) else { return make(nil, .invalidCurve) }
            return make(.curve(points))
        }
    }

    /// Optional sign, then 1…18 ASCII digits.
    static func parseInteger(_ text: String) -> Int? {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return nil }
        var index = 0
        var negative = false
        if bytes[0] == UInt8(ascii: "+") || bytes[0] == UInt8(ascii: "-") {
            negative = bytes[0] == UInt8(ascii: "-")
            index = 1
        }
        guard index < bytes.count, bytes.count - index <= 18 else { return nil }
        var value = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            value = value * 10 + Int(byte - 0x30)
            index += 1
        }
        return negative ? -value : value
    }

    /// Optional sign, digits, optionally `.` and digits; at most 40 bytes; finite. No exponent,
    /// no other decimal separator, no surrounding space.
    static func parseDecimal(_ text: String) -> Double? {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 40 else { return nil }
        var index = 0
        let signed = bytes[0] == UInt8(ascii: "+") || bytes[0] == UInt8(ascii: "-")
        if signed { index = 1 }
        var digitsBefore = 0
        var digitsAfter = 0
        var seenPoint = false
        while index < bytes.count {
            let byte = bytes[index]
            if byte >= 0x30, byte <= 0x39 {
                if seenPoint { digitsAfter += 1 } else { digitsBefore += 1 }
            } else if byte == UInt8(ascii: "."), !seenPoint {
                seenPoint = true
            } else {
                return nil
            }
            index += 1
        }
        guard digitsBefore > 0, !seenPoint || digitsAfter > 0 else { return nil }
        let unsigned = bytes[0] == UInt8(ascii: "+") ? String(decoding: bytes.dropFirst(), as: UTF8.self) : text
        guard let value = Double(unsigned), value.isFinite else { return nil }
        return value
    }

    /// `"x, y"` items: 2…64 points, integers 0…255, x strictly increasing from 0 to 255.
    static func parseCurve(_ items: [XMPArrayItem]) -> [CRSCurvePoint]? {
        guard items.count >= minimumCurvePoints, items.count <= maximumCurvePoints else { return nil }
        var points: [CRSCurvePoint] = []
        for item in items {
            guard case .scalar(let text) = item.value else { return nil }
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count == 2, let x = curveCoordinate(parts[0]), let y = curveCoordinate(parts[1]) else { return nil }
            if let last = points.last, x <= last.x { return nil }
            points.append(CRSCurvePoint(x: x, y: y))
        }
        guard points.first?.x == 0, points.last?.x == 255 else { return nil }
        return points
    }

    private static func curveCoordinate(_ part: Substring) -> Int? {
        var bytes = Array(part.utf8)
        while bytes.first == 0x20 { bytes.removeFirst() }
        while bytes.last == 0x20 { bytes.removeLast() }
        guard !bytes.isEmpty, bytes.count <= 3, bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        let value = bytes.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        return value <= 255 ? value : nil
    }

    /// `major.minor`, each 1…3 digits.
    static func parseProcessVersion(_ text: String?) -> CRSProcessVersion {
        guard let text else { return .unreadable }
        if text == CRSProcessVersion.currentText { return .current }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .unreadable }
        var numbers: [Int] = []
        for part in parts {
            let bytes = Array(part.utf8)
            guard !bytes.isEmpty, bytes.count <= 3, bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return .unreadable }
            numbers.append(bytes.reduce(0) { $0 * 10 + Int($1 - 0x30) })
        }
        let version = (numbers[0], numbers[1])
        if version < (6, 7) { return .legacy(text) }
        return .otherPV2012(text, newer: version > (15, 4))
    }

    // MARK: Canonical text

    static func canonicalLine(_ field: CRSField, path: String) -> String {
        let body: String
        if let problem = field.problem {
            body = "invalid:" + problem.rawValue
        } else {
            switch field.value {
            case .integer(let value): body = "i:\(value)"
            case .decimal(let value): body = "d:\(value)"
            case .boolean(let value): body = value ? "b:true" : "b:false"
            case .text(let text): body = "t:" + escaped(text)
            case .languageAlternatives(let items):
                body = "l:" + items.map { escaped($0.language) + "=" + escaped($0.text) }.sorted().joined(separator: "|")
            case .curve(let points): body = "c:" + points.map { "\($0.x),\($0.y)" }.joined(separator: ";")
            case .opaque(let value): body = "o:" + canonical(value)
            case nil: body = "none"
            }
        }
        return escaped(path) + "\t" + body
    }

    private static func canonical(_ value: XMPValue) -> String {
        switch value {
        case .scalar(let text):
            return "s(" + escaped(text) + ")"
        case .array(let kind, let items):
            return kind.rawValue + "[" + items.map { escaped($0.language ?? "") + ":" + canonical($0.value) }.joined(separator: ",") + "]"
        case .structure(let fields):
            let members = fields.map { escaped($0.name.namespace) + "#" + escaped($0.name.local) + "=" + canonical($0.value) }
            return "{" + members.sorted().joined(separator: ",") + "}"
        }
    }

    /// Escapes the separators the canonical text uses.
    private static func escaped(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\t": result += "\\t"
            case "|", ",", ";", "=", "(", ")", "[", "]", "{", "}", ":", "#":
                result += "\\"
                result.unicodeScalars.append(scalar)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
