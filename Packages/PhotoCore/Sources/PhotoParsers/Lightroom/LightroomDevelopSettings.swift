/// What the Lightroom import preview needs from one photo's develop settings (S23a): the mask
/// components, the profile and look names, the process version and a bounded flat list of
/// fields for the develop-settings classifier (S22a's, joined through a contract).
///
/// This is a **structural** reading of an already parsed Lua table (`s = { … }` with Camera Raw
/// field names, document 05). It applies no setting and claims no rendering equivalence
/// (ADR-049.5). Mask kinds follow the observed candidate mappings of document 36; they are
/// counted, never interpreted.

/// One mask component of a local correction (`CorrectionMasks[j]`).
public struct LightroomMaskComponent: Sendable, Hashable {
    public enum Shape: String, Sendable, Hashable, CaseIterable {
        /// `Mask/CircularGradient`.
        case radialGradient
        /// `Mask/Gradient`.
        case linearGradient
        /// `Mask/Paint` (or `Mask/Brush`).
        case brush
        /// `Mask/RangeMask`, `Mask/ColorRange`, `Mask/LuminanceRange`, `Mask/DepthRange`.
        case range
        /// `Mask/Image`: an AI selection whose pixels live in the catalog's companion data
        /// folder, which is never read (document 05). `subType`/`subCategory` say which.
        case image
        /// A `What` value this build does not know (reported, never guessed).
        case unknown
    }

    public let shape: Shape
    /// `MaskSubType` of a `Mask/Image` component (document 36: 1 subject, 2 sky, 3 person part).
    public let subType: Int?
    /// `MaskSubCategoryID` of a person-part component (document 36: 2 facial skin, 3 iris and
    /// pupil, 4 body skin, 5 hair, 6 lips, 9 eyebrows).
    public let subCategory: Int?
    public let inverted: Bool

    public init(shape: Shape, subType: Int?, subCategory: Int?, inverted: Bool) {
        self.shape = shape
        self.subType = subType
        self.subCategory = subCategory
        self.inverted = inverted
    }
}

/// One scalar field of the settings table, addressed by its path in the field table's
/// `lua_path` syntax: `s.Exposure2012`, `s.MaskGroupBasedCorrections[i].CorrectionMasks[j].What`
/// (array positions are the placeholders `[i]`, `[j]`, …, not concrete indices).
public struct LightroomDevelopLeaf: Sendable, Hashable {
    public enum Value: Sendable, Hashable {
        case bool(Bool)
        /// The number's exact source text.
        case number(String)
        case string(String)
        /// A string longer than ``LightroomDevelopSettings/maximumLeafStringBytes``; only its
        /// length is kept.
        case longString(byteCount: Int)
        /// A table with no items (Lightroom writes `{  }` for unused records).
        case emptyTable
    }

    public let path: String
    public let value: Value

    public init(path: String, value: Value) {
        self.path = path
        self.value = value
    }
}

public struct LightroomDevelopSummary: Sendable, Hashable {
    /// `ProcessVersion` as written (for example "15.4"), when present.
    public let processVersion: String?
    /// `CameraProfile` (for example "Camera Faithful", "Adobe Standard"), when present.
    public let cameraProfile: String?
    /// The applied look's `Name` (for example "Adobe Color"), when a non-empty one is present.
    public let lookName: String?
    /// `LensProfileEnable` is on (a non-zero number or `true`).
    public let lensProfileEnabled: Bool
    /// A `LensProfileName` is recorded. Lens identity never comes from it (document 05).
    public let hasLensProfileName: Bool
    /// An applied-preset record (`Preset`) is present: provenance only, never re-applied.
    public let hasAppliedPresetRecord: Bool
    public let topLevelFieldCount: Int
    /// Local corrections in the four correction groups (top level only; the copy inside an
    /// applied-preset record is not counted).
    public let localCorrectionCount: Int
    public let masks: [LightroomMaskComponent]
    /// At most ``LightroomDevelopSettings/maximumLeaves`` fields, in document order.
    public let leaves: [LightroomDevelopLeaf]
    public let leavesTruncated: Bool
}

public enum LightroomDevelopSettings {
    public static let maximumLeaves = 4096
    public static let maximumLeafStringBytes = 256
    /// One leaf path, in bytes. Camera Raw paths are short (`s.MaskGroupBasedCorrections[i].
    /// CorrectionMasks[j].What` is 52 bytes); a longer one (a 1 MiB bracketed key, deep nesting)
    /// ends the flattening as truncated, so paths can never multiply memory or copying time.
    public static let maximumPathBytes = 1024
    /// The top-level name of develop settings, history steps and snapshots.
    public static let documentName = "s"

    /// The four top-level keys that hold local corrections.
    public static let correctionGroups = [
        "MaskGroupBasedCorrections", "PaintBasedCorrections", "GradientBasedCorrections", "CircularGradientBasedCorrections",
    ]

    /// Parses and summarizes one settings document.
    public static func summarize(_ bytes: [UInt8], limits: LuaTableLimits = .catalog) throws(ParseFailure) -> LightroomDevelopSummary {
        try summarize(try LuaTableParser.parse(bytes, limits: limits))
    }

    /// Summarizes a parsed settings document. A document not named `s` is `malformed`.
    public static func summarize(_ document: LuaDocument) throws(ParseFailure) -> LightroomDevelopSummary {
        guard document.name == documentName else {
            throw ParseFailure(.malformed, "unexpected top-level name", offset: 0)
        }
        let settings = document.table
        var masks: [LightroomMaskComponent] = []
        var corrections = 0
        for group in correctionGroups {
            guard let list = settings[group]?.tableValue else { continue }
            for item in list.array {
                guard let correction = item.tableValue else { continue }
                corrections += 1
                guard let components = correction["CorrectionMasks"]?.tableValue else { continue }
                for component in components.array {
                    guard let mask = component.tableValue else { continue }
                    masks.append(maskComponent(mask))
                }
            }
        }
        var collector = LeafCollector()
        collector.walk(settings, path: documentName, arrayDepth: 0)
        return LightroomDevelopSummary(
            processVersion: text(settings["ProcessVersion"]),
            cameraProfile: text(settings["CameraProfile"]),
            lookName: lookName(settings["Look"]),
            lensProfileEnabled: isOn(settings["LensProfileEnable"]),
            hasLensProfileName: !(text(settings["LensProfileName"]) ?? "").isEmpty,
            hasAppliedPresetRecord: settings["Preset"]?.tableValue.map { !$0.isEmpty } ?? false,
            topLevelFieldCount: settings.fields.count + settings.array.count,
            localCorrectionCount: corrections,
            masks: masks,
            leaves: collector.leaves,
            leavesTruncated: collector.truncated
        )
    }

    static func maskComponent(_ mask: LuaTable) -> LightroomMaskComponent {
        let shape: LightroomMaskComponent.Shape
        switch mask["What"]?.stringValue {
        case "Mask/CircularGradient": shape = .radialGradient
        case "Mask/Gradient": shape = .linearGradient
        case "Mask/Paint", "Mask/Brush": shape = .brush
        case "Mask/RangeMask", "Mask/ColorRange", "Mask/LuminanceRange", "Mask/DepthRange": shape = .range
        case "Mask/Image": shape = .image
        default: shape = .unknown
        }
        return LightroomMaskComponent(
            shape: shape, subType: smallInteger(mask["MaskSubType"]), subCategory: smallInteger(mask["MaskSubCategoryID"]),
            inverted: isOn(mask["MaskInverted"])
        )
    }

    /// A string, or a number's source text (Lightroom writes `ProcessVersion` as a string; a
    /// number is accepted the same way).
    static func text(_ value: LuaValue?) -> String? {
        switch value {
        case .string(let string): string
        case .number(let number): number.text
        default: nil
        }
    }

    static func lookName(_ value: LuaValue?) -> String? {
        let name: String?
        switch value {
        case .table(let record): name = record["Name"]?.stringValue
        case .string(let string): name = string
        default: name = nil
        }
        guard let name, !name.isEmpty else { return nil }
        return name
    }

    static func isOn(_ value: LuaValue?) -> Bool {
        switch value {
        case .bool(let flag): flag
        case .number(let number): number.value != 0
        default: false
        }
    }

    /// An integral value in 0...9999 (selector identifiers are small), else nil.
    static func smallInteger(_ value: LuaValue?) -> Int? {
        guard let number = value?.numberValue, number.value == number.value.rounded(.towardZero), number.value >= 0,
              number.value <= 9999
        else { return nil }
        return Int(number.value)
    }
}

/// Depth-first flattening of a settings table into bounded leaves.
private struct LeafCollector {
    var leaves: [LightroomDevelopLeaf] = []
    var truncated = false

    static let placeholders = ["[i]", "[j]", "[k]", "[l]", "[m]"]

    mutating func append(_ path: String, _ value: LightroomDevelopLeaf.Value) {
        guard leaves.count < LightroomDevelopSettings.maximumLeaves else {
            truncated = true
            return
        }
        leaves.append(LightroomDevelopLeaf(path: path, value: value))
    }

    mutating func walk(_ table: LuaTable, path: String, arrayDepth: Int) {
        if truncated { return }
        if table.isEmpty {
            append(path, .emptyTable)
            return
        }
        let placeholder = arrayDepth < Self.placeholders.count ? Self.placeholders[arrayDepth] : "[n]"
        if !table.array.isEmpty {
            // One path for every positional item (the placeholder is the same for each).
            guard fits(path, extra: placeholder.utf8.count) else { return }
            let itemPath = path + placeholder
            for item in table.array {
                if truncated { return }
                visit(item, path: itemPath, arrayDepth: arrayDepth + 1)
            }
        }
        for field in table.fields {
            if truncated { return }
            let child: String
            switch field.key {
            case .name(let name):
                // `.name` or `["name"]`: at most 4 bytes besides the name.
                guard fits(path, extra: name.utf8.count + 4) else { return }
                child = Self.isIdentifier(name) ? "\(path).\(name)" : "\(path)[\"\(name)\"]"
            case .integer(let index):
                guard fits(path, extra: 22) else { return }
                child = "\(path)[\(index)]"
            }
            visit(field.value, path: child, arrayDepth: arrayDepth)
        }
    }

    /// False, and the flattening ends as truncated, when a child path would exceed
    /// ``LightroomDevelopSettings/maximumPathBytes``.
    mutating func fits(_ path: String, extra: Int) -> Bool {
        guard path.utf8.count + extra <= LightroomDevelopSettings.maximumPathBytes else {
            truncated = true
            return false
        }
        return true
    }

    mutating func visit(_ value: LuaValue, path: String, arrayDepth: Int) {
        switch value {
        case .nil:
            break
        case .bool(let flag):
            append(path, .bool(flag))
        case .number(let number):
            append(path, .number(number.text))
        case .string(let string):
            let count = string.utf8.count
            append(path, count <= LightroomDevelopSettings.maximumLeafStringBytes ? .string(string) : .longString(byteCount: count))
        case .table(let table):
            walk(table, path: path, arrayDepth: arrayDepth)
        }
    }

    static func isIdentifier(_ name: String) -> Bool {
        var first = true
        for byte in name.utf8 {
            let letter = (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                || byte == UInt8(ascii: "_")
            let digit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
            if !(letter || (digit && !first)) { return false }
            first = false
        }
        return !first
    }
}
