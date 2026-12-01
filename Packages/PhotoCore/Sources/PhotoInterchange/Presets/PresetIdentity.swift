import PhotoParsers

/// The display identity of an imported preset: its name, group and optional external UUID, made
/// safe to store and show (document 32: "names and group labels are display values, not primary
/// keys"; the registry's own identity is a project UUID).
///
/// Text from a file is untrusted: control characters become spaces, surrounding spaces are
/// removed and the result is cut to 256 UTF-8 bytes on a character boundary. A missing or blank
/// name falls back to the file's stem, then to "Untitled Preset". An external UUID that is empty,
/// too long or holds a control character is treated as absent (it is opaque text, never parsed).
public struct PresetIdentity: Sendable, Hashable {
    public static let maximumBytes = PresetLibraryManifestParser.maximumTextBytes
    public static let untitled = "Untitled Preset"

    public let name: String
    public let group: String
    public let externalUUID: String?

    public init(document: CRSClassifiedDocument, fileName: String) {
        var stem = fileName
        if let slash = stem.lastIndex(of: "/") { stem = String(stem[stem.index(after: slash)...]) }
        if let dot = stem.lastIndex(of: "."), dot != stem.startIndex { stem = String(stem[..<dot]) }
        let stated = Self.displayText(document.field("Name")?.defaultLanguageText ?? "")
        let fallback = Self.displayText(stem)
        name = !stated.isEmpty ? stated : (!fallback.isEmpty ? fallback : Self.untitled)
        group = Self.displayText(document.field("Group")?.defaultLanguageText ?? "")
        if let uuid = document.field("UUID")?.text, !uuid.isEmpty, PresetLibraryManifestParser.isDisplayText(uuid, allowEmpty: false) {
            externalUUID = uuid
        } else {
            externalUUID = nil
        }
    }

    /// Control characters to spaces, U+FEFF removed, trimmed, at most 256 UTF-8 bytes.
    ///
    /// U+FEFF (zero-width no-break space, the byte-order mark) is dropped: Foundation's XML parser, which reads every XMP
    /// preset here, loses it from character data even when written as `&#xFEFF;` (measured, batch B1-F), so a name holding
    /// it could not be exported and read back unchanged.
    public static func displayText(_ text: String) -> String {
        var cleaned = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value == 0xFEFF { continue }
            let isControl = value < 0x20 || (value >= 0x7F && value <= 0x9F) || value == 0x2028 || value == 0x2029
            cleaned.append(isControl ? " " : scalar)
        }
        var result = String(cleaned)
        while result.first == " " || result.first == "\u{A0}" { result.removeFirst() }
        while result.last == " " || result.last == "\u{A0}" { result.removeLast() }
        while result.utf8.count > maximumBytes { result.removeLast() }
        while result.last == " " { result.removeLast() }
        return result
    }

    /// "Name (2)", "Name (3)" …: the first that `isTaken` does not hold for, within 256 bytes.
    public static func disambiguated(_ name: String, isTaken: (String) -> Bool) -> String {
        guard isTaken(name) else { return name }
        var number = 2
        while true {
            let suffix = " (\(number))"
            var base = name
            while (base + suffix).utf8.count > maximumBytes, !base.isEmpty { base.removeLast() }
            let candidate = base + suffix
            if !isTaken(candidate) { return candidate }
            number += 1
        }
    }
}
