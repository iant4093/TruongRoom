import Foundation
import PhotoDomain
import PhotoParsers

/// The Lightroom-format develop-preset writer: the qualified subset (S22c; S22 brief section 10;
/// document 32 "XMP export subset and round-trip gate"; docs/12).
///
/// **What is written.** A setting of a native preset is written only when all of these hold:
/// it maps to a Camera Raw field-table row (``NativePresetField/crsRowID``); that row has an
/// export encoder (the public table's `export_encoder` column, ``CRSFieldTable/exportEncoders``);
/// the row's native mapping (``XMPFieldMap``) is the setting's own operation, parameter and
/// version, the running build renders that operation and the import side can convert the row
/// back (``PresetApplyPlan/hasConverter(rowID:)``), so our own import reads the file as fully
/// supported; and the encoded values read back, through our own import, as exactly the setting.
/// Anything else is *omitted* with its reason. **In this build (INT-3)** every setting of white
/// balance (As Shot or Custom; Auto is not written), Basic tone, Presence, Clarity/Texture, the
/// mixer and treatment (`ConvertToGrayscale`), curves, grading, sharpening, noise reduction,
/// vignette and grain is written; the Transform is not (E-PERSP), and a preset has no crop.
///
/// **Default vs supported-only.** When anything would be omitted the default export
/// (``PresetExportMode/full``) is refused with the list (``PresetExportResult/blocked(_:)``);
/// ``PresetExportMode/supportedOnly`` is the user's explicit choice and writes the rest with a
/// report. A preset with nothing writable is never exported.
///
/// **Form.** UTF-8, LF line ends: `x:xmpmeta / rdf:RDF / rdf:Description rdf:about=""` with the
/// `crs` namespace only (no private application namespace, document 32); scalar fields as `crs`
/// attributes sorted by local name, among them `crs:HasSettings="True"`, `crs:PresetType="Normal"`,
/// `crs:ProcessVersion="15.4"` and `crs:UUID` (32 uppercase hex); then the `rdf:Alt` language
/// alternatives `crs:Group` (omitted when the preset has no group) and `crs:Name` with one
/// `x-default` item, and curves as `rdf:Seq` of `"x, y"` items, all as elements sorted by local
/// name. Text is escaped for XML 1.0; decimals are invariant. No `x:xmptk`, no `xpacket` wrapper.
/// Whether Lightroom reads such a file the same way is **NOT RUN** (ADR-049.5: no Lightroom runs
/// for preset semantics); our own strict reader parses every file before it is offered.
public enum XMPPresetWriter {
    public static let processVersion = CRSProcessVersion.currentText
    /// Rows with an encoder that this build may write (all of the table's; tests narrow it).
    public static let defaultEncoderRows: Set<String> = Set(CRSFieldTable.exportEncoders.keys)

    public enum Phrase {
        public static let nativeOnly = "a TruongRoom setting with no Lightroom preset field"
        public static let noEncoder = "this build has no Lightroom field encoder for it"
        public static let noMapping = "its Lightroom field mapping is not supported in this build"
        public static let notEncodable = "its value cannot be written in Lightroom's format"
        public static let unknownSetting = "a setting from a newer TruongRoom; this build cannot write it"
    }

    // MARK: Plan

    /// One Camera Raw field to write: its row and its encoded value.
    public struct EncodedField: Sendable, Hashable {
        public let rowID: String
        public let value: CRSEncodedValue

        public init(rowID: String, value: CRSEncodedValue) {
            self.rowID = rowID
            self.value = value
        }
    }

    /// The written and omitted settings of a native preset.
    public struct Plan: Sendable, Hashable {
        public let fields: [EncodedField]
        public let written: [PresetExportField]
        public let omitted: [PresetExportOmission]
    }

    /// Decides, per setting, whether it is written (and how) or omitted (and why).
    public static func plan(
        _ reading: NativePresetFields.Reading, capabilities: DevelopCapabilitySet = .current, encoderRows: Set<String> = defaultEncoderRows
    ) -> Plan {
        var fields: [EncodedField] = []
        var written: [PresetExportField] = []
        var omitted: [PresetExportOmission] = []
        for field in NativePresetFields.present(in: reading.delta) {
            guard let value = reading.delta.settings[field.path] else { continue }
            switch encoded(field, value: value, capabilities: capabilities, encoderRows: encoderRows) {
            case .failure(let omission):
                omitted.append(PresetExportOmission(setting: field.title, path: field.path, reason: omission.reason))
            case .success(let rows):
                for row in rows {
                    fields.append(row)
                    written.append(PresetExportField(
                        rowID: row.rowID, name: CRSFieldTable.row(id: row.rowID)?.path ?? row.rowID, lexical: display(row.value), setting: field.title
                    ))
                }
            }
        }
        for path in reading.unknownPaths {
            omitted.append(PresetExportOmission(setting: path, path: path, reason: Phrase.unknownSetting))
        }
        return Plan(fields: fields, written: written, omitted: omitted)
    }

    struct Omission: Error {
        let reason: String
    }

    /// The Camera Raw fields of one native setting, or why it is not written: it needs export
    /// rows, each with an encoder; their native mapping must be the setting's own operation and
    /// version, rendered by this build, with an import converter; the values must encode; and the
    /// encoded rows must read back through our own import as exactly the setting's value.
    static func encoded(
        _ field: NativePresetField, value: PresetSettingValue, capabilities: DevelopCapabilitySet, encoderRows: Set<String>
    ) -> Result<[EncodedField], Omission> {
        let rows = field.crsRowIDs
        guard !rows.isEmpty, rows.allSatisfy({ CRSFieldTable.row(id: $0) != nil }) else { return .failure(Omission(reason: Phrase.nativeOnly)) }
        if PresetFieldTable.field(field.path)?.exportable != true { return .failure(Omission(reason: PerspectiveXMPMapping.exportStatus)) }
        guard rows.allSatisfy({ encoderRows.contains($0) && CRSFieldTable.exportEncoders[$0] != nil }) else {
            return .failure(Omission(reason: Phrase.noEncoder))
        }
        let mapped = rows.allSatisfy { rowID in
            guard let entry = XMPFieldMap.entry(rowID: rowID) else { return false }
            return entry.operation == field.operation && entry.version == field.version && PresetApplyPlan.hasConverter(rowID: rowID)
        }
        // ADR-096: an inert operation (Defringe until R1) is carried, not rendered: a native preset that already
        // holds its numbers writes them, so an export round trip keeps them (``isExportable`` does not offer it).
        let carried = capabilities.renders(field.operation, version: field.version)
            || (capabilities == .current && DevelopCapabilitySet.inert.renders(field.operation, version: field.version))
        guard mapped, carried else { return .failure(Omission(reason: Phrase.noMapping)) }
        guard let typed = PresetApplyPlan.exportValues(path: field.path, value: value) else { return .failure(Omission(reason: Phrase.notEncodable)) }
        var result: [EncodedField] = []
        for (rowID, typedValue) in typed {
            guard let encoded = CRSFieldTable.encode(typedValue, rowID: rowID) else { return .failure(Omission(reason: Phrase.notEncodable)) }
            result.append(EncodedField(rowID: rowID, value: encoded))
        }
        guard reimports(result, as: value, path: field.path) else { return .failure(Omission(reason: Phrase.notEncodable)) }
        return .success(result)
    }

    /// Whether the written rows, read as a preset of only those fields by our own strict typing and
    /// converters, give back exactly `value` at `path` (the native round trip of one setting).
    static func reimports(_ rows: [EncodedField], as value: PresetSettingValue, path: String) -> Bool {
        var fields: [CRSField] = []
        for row in rows {
            guard let tableRow = CRSFieldTable.row(id: row.rowID), let typed = CRSFieldTable.decode(row.value, rowID: row.rowID) else { return false }
            var lexical: String?
            if case .scalar(let text) = row.value { lexical = text }
            fields.append(CRSField(name: tableRow.path, path: tableRow.path, rowID: row.rowID, lexical: lexical, value: typed, problem: nil))
        }
        let document = CRSClassifiedDocument(
            documentClass: .developPreset, processVersion: .current, requiresRGBTables: false, fields: fields, corrections: [],
            foreignPropertyCount: 0, toolkit: nil
        )
        var deltas: [PresetRecipeDelta] = []
        for field in fields {
            guard case .converted(let converted) = PresetApplyPlan.conversion(of: field, in: document) else { return false }
            deltas.append(converted.delta)
        }
        return PresetRecipeDelta.merged(deltas).settings == [path: value]
    }

    /// Whether this build can write a native field at all (a setting's title is listed in the
    /// dialogs as exportable): the rule of ``plan(_:capabilities:encoderRows:)`` at the field's
    /// default value.
    public static func isExportable(_ field: NativePresetField, capabilities: DevelopCapabilitySet = .current) -> Bool {
        // ADR-096: a setting of an operation this build does not render is never listed (it cannot be made here).
        guard let preset = PresetFieldTable.field(field.path), capabilities.renders(field.operation, version: field.version) else { return false }
        if case .success = encoded(field, value: preset.defaultValue, capabilities: capabilities, encoderRows: defaultEncoderRows) { return true }
        return false
    }

    static func display(_ value: CRSEncodedValue) -> String {
        switch value {
        case .scalar(let text): text
        case .sequence(let items): items.joined(separator: "; ")
        }
    }

    // MARK: Serializer

    public enum WriteError: Error, Sendable, Hashable {
        case nothingToWrite
        case invalidName
        case invalidGroup
        case invalidUUID
        case invalidField(String)
    }

    /// The bytes of a develop preset with these Camera Raw fields (top-level global rows with an
    /// encoder, each once). `name` is 1…256 UTF-8 bytes and `group` 0…256 bytes of display text
    /// (no control character); `uuid` is 32 uppercase hex digits.
    public static func serialize(
        name: String, group: String, uuid: String, fields: [EncodedField]
    ) throws(WriteError) -> [UInt8] {
        guard !fields.isEmpty else { throw .nothingToWrite }
        guard PresetLibraryManifestParser.isDisplayText(name, allowEmpty: false), XMLText.isWritable(name) else { throw .invalidName }
        guard PresetLibraryManifestParser.isDisplayText(group, allowEmpty: true), XMLText.isWritable(group) else { throw .invalidGroup }
        guard NativePresetDocument.isExportUUID(uuid) else { throw .invalidUUID }
        var attributes: [(String, String)] = [
            ("HasSettings", "True"), ("PresetType", "Normal"), ("ProcessVersion", processVersion), ("UUID", uuid),
        ]
        var elements: [(String, String)] = []
        var seen = Set<String>()
        for field in fields {
            guard let row = CRSFieldTable.row(id: field.rowID), CRSFieldTable.exportEncoders[field.rowID] != nil, row.scope == .global,
                  row.namespace == XMPNamespace.cameraRaw, !row.path.contains("/"), !row.path.contains("*"),
                  !attributes.contains(where: { $0.0 == row.path }), seen.insert(row.path).inserted
            else { throw .invalidField(field.rowID) }
            switch field.value {
            case .scalar(let text):
                guard XMLText.isWritable(text) else { throw .invalidField(field.rowID) }
                attributes.append((row.path, text))
            case .sequence(let items):
                guard !items.isEmpty, items.allSatisfy(XMLText.isWritable) else { throw .invalidField(field.rowID) }
                elements.append((row.path, sequence(row.path, items)))
            }
        }
        if !group.isEmpty { elements.append(("Group", languageAlternative("Group", group))) }
        elements.append(("Name", languageAlternative("Name", name)))
        attributes.sort { Array($0.0.utf8).lexicographicallyPrecedes(Array($1.0.utf8)) }
        elements.sort { Array($0.0.utf8).lexicographicallyPrecedes(Array($1.0.utf8)) }

        var text = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\">\n"
        text += " <rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\">\n"
        text += "  <rdf:Description rdf:about=\"\"\n    xmlns:crs=\"\(XMPNamespace.cameraRaw)\""
        for (local, value) in attributes {
            text += "\n    crs:\(local)=\"\(XMLText.attribute(value))\""
        }
        text += ">\n"
        for (_, element) in elements { text += element }
        text += "  </rdf:Description>\n </rdf:RDF>\n</x:xmpmeta>\n"
        return Array(text.utf8)
    }

    private static func languageAlternative(_ local: String, _ value: String) -> String {
        "   <crs:\(local)>\n    <rdf:Alt>\n     <rdf:li xml:lang=\"x-default\">\(XMLText.element(value))</rdf:li>\n    </rdf:Alt>\n   </crs:\(local)>\n"
    }

    private static func sequence(_ local: String, _ items: [String]) -> String {
        var text = "   <crs:\(local)>\n    <rdf:Seq>\n"
        for item in items { text += "     <rdf:li>\(XMLText.element(item))</rdf:li>\n" }
        return text + "    </rdf:Seq>\n   </crs:\(local)>\n"
    }

    // MARK: Read-back

    /// Parses written bytes with the strict import reader and checks that they are a valid
    /// develop preset at the current process version with exactly the written fields, the name,
    /// the group and the UUID, nothing else in another namespace, and within the import bounds.
    /// The export is refused (never offered) when this fails.
    public static func verify(
        _ bytes: [UInt8], name: String, group: String, uuid: String, fields: [EncodedField]
    ) -> Bool {
        guard bytes.count <= XMPLimits.standard.maximumBytes,
              let document = try? CRSClassifierCore.classify(bytes: bytes, context: .presetFile)
        else { return false }
        guard document.documentClass == .developPreset, document.isValid, document.processVersion == .current,
              document.foreignPropertyCount == 0, document.corrections.isEmpty,
              document.field("Name")?.defaultLanguageText == name, document.field("UUID")?.text == uuid,
              (document.field("Group")?.defaultLanguageText ?? "") == group
        else { return false }
        var expectedNames = Set<String>(["HasSettings", "PresetType", "ProcessVersion", "UUID", "Name"])
        if !group.isEmpty { expectedNames.insert("Group") }
        for field in fields {
            guard let row = CRSFieldTable.row(id: field.rowID) else { return false }
            expectedNames.insert(row.path)
        }
        guard Set(document.fields.map(\.name)) == expectedNames, document.fields.count == expectedNames.count else { return false }
        for field in fields {
            guard let row = CRSFieldTable.row(id: field.rowID), let read = document.field(row.path), read.problem == nil, read.assignments == 1,
                  let expected = CRSFieldTable.decode(field.value, rowID: field.rowID), read.value == expected
            else { return false }
        }
        return true
    }

    /// A file name for the save panel: the preset's name with path separators and leading dots
    /// replaced, at most 200 UTF-8 bytes, plus `.xmp`.
    public static func suggestedFileName(for name: String) -> String {
        var cleaned = String(String.UnicodeScalarView(name.unicodeScalars.map { scalar -> Unicode.Scalar in
            scalar == "/" || scalar == ":" || scalar == "\\" || scalar.value < 0x20 ? "-" : scalar
        }))
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        while cleaned.utf8.count > 200 { cleaned.removeLast() }
        if cleaned.trimmingCharacters(in: .whitespaces).isEmpty { cleaned = PresetIdentity.untitled }
        return cleaned + ".xmp"
    }
}
