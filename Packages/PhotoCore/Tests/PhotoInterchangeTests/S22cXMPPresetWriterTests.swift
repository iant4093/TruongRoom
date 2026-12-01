import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// S22c A16 (writer): golden outputs (synthetic, `Tests/Fixtures/xmp/export-golden`, written
/// independently by `make_export_golden.py`), the strict read-back of every output, the qualified
/// subset rule (an encoder *and* a supported mapping), escaping and invariant decimals, the
/// refused inputs, and seeded writer inputs (names and groups with XML specials, non-Latin
/// scripts, emoji, combining marks; every exposure value).
@Suite("S22c Lightroom-format preset writer")
struct S22cXMPPresetWriterTests {
    typealias Field = XMPPresetWriter.EncodedField

    static let exposureUUID = "0123456789ABCDEF0123456789ABCDEF"
    static let versionID = PresetVersionID()

    static func reading(_ settings: [NativePresetSetting]) throws -> NativePresetFields.Reading {
        try NativePresetFields.read(try NativePresetDocument(presetUUID: exposureUUID, versionID: versionID.description, settings: settings))
    }

    static func exposureReading(_ text: String) throws -> NativePresetFields.Reading {
        try reading([NativePresetSetting(path: "exposure.ev", value: .scalar(text))])
    }

    /// The strict import reader's view of a written file.
    static func classify(_ bytes: [UInt8]) throws -> CRSClassifiedDocument {
        try CRSClassifierCore.classify(bytes: bytes, context: .presetFile)
    }

    static func checkWellFormed(_ bytes: [UInt8], _ label: String) throws {
        let document = try classify(bytes)
        #expect(document.documentClass == .developPreset && document.isValid, "\(label)")
        #expect(document.processVersion == .current, "\(label): crs:ProcessVersion 15.4")
        #expect(document.foreignPropertyCount == 0 && document.toolkit == nil, "\(label): only the crs namespace, no x:xmptk")
        let text = String(decoding: bytes, as: UTF8.self)
        for forbidden in ["truongroom", "trp:", "xpacket", "xmptk", "\r", "\t"] {
            #expect(!text.contains(forbidden), "\(label) contains \(forbidden)")
        }
        #expect(bytes.count <= XMPLimits.standard.maximumBytes)
        #expect(document.field("PresetType")?.text == "Normal" && document.field("HasSettings")?.boolean == true)
    }

    // MARK: Golden outputs

    @Test("g-01: an Exposure-only preset with a group equals the independent golden bytes")
    func goldenExposure() throws {
        let fields = [Field(rowID: "FT-037", value: .scalar("+0.37"))]
        let bytes = try XMPPresetWriter.serialize(name: "TV Export Exposure", group: "TV Export Group", uuid: Self.exposureUUID, fields: fields)
        let golden = try Vectors.bytes("export-golden/g-01-exposure.xmp")
        #expect(bytes == golden)
        try Self.checkWellFormed(bytes, "g-01")
        #expect(XMPPresetWriter.verify(bytes, name: "TV Export Exposure", group: "TV Export Group", uuid: Self.exposureUUID, fields: fields))
        let document = try Self.classify(bytes)
        #expect(document.field("Exposure2012")?.value == .decimal(0.37))
        #expect(document.field("Name")?.defaultLanguageText == "TV Export Exposure" && document.field("Group")?.defaultLanguageText == "TV Export Group")
        #expect(document.field("UUID")?.text == Self.exposureUUID)
    }

    @Test("g-02: XML specials are escaped, a non-ASCII name stays UTF-8, an empty group is omitted, a negative value keeps its sign")
    func goldenEscaping() throws {
        let name = "TV \"Quotes\" & <Tags> 'Apostrophe' é"
        let uuid = "FEDCBA9876543210FEDCBA9876543210"
        let fields = [Field(rowID: "FT-037", value: .scalar("-0.05"))]
        let bytes = try XMPPresetWriter.serialize(name: name, group: "", uuid: uuid, fields: fields)
        let golden = try Vectors.bytes("export-golden/g-02-escaping-no-group.xmp")
        #expect(bytes == golden)
        try Self.checkWellFormed(bytes, "g-02")
        let document = try Self.classify(bytes)
        #expect(document.field("Name")?.defaultLanguageText == name)
        #expect(document.field("Group") == nil)
        #expect(XMPPresetWriter.verify(bytes, name: name, group: "", uuid: uuid, fields: fields))
    }

    @Test("g-03: every encoder kind (white balance, integers, signed integers, decimal, typed rdf:Seq curves) in sorted order")
    func goldenEncoderCoverage() throws {
        let fields = [
            Field(rowID: "FT-072", value: .sequence(["0, 0", "64, 60", "192, 200", "255, 255"])),
            Field(rowID: "FT-029", value: .scalar("Custom")),
            Field(rowID: "FT-037", value: .scalar("-1.20")),
            Field(rowID: "FT-031", value: .scalar("-10")),
            Field(rowID: "FT-073", value: .sequence(["0, 0", "255, 250"])),
            Field(rowID: "FT-030", value: .scalar("5500")),
            Field(rowID: "FT-038", value: .scalar("+15")),
        ]
        let uuid = "00000000000000000000000000C0FFEE"
        let bytes = try XMPPresetWriter.serialize(name: "TV Encoder Coverage", group: "", uuid: uuid, fields: fields)
        let golden = try Vectors.bytes("export-golden/g-03-encoder-coverage.xmp")
        #expect(bytes == golden)
        try Self.checkWellFormed(bytes, "g-03")
        let document = try Self.classify(bytes)
        #expect(document.field("ToneCurvePV2012")?.value == .curve([
            CRSCurvePoint(x: 0, y: 0), CRSCurvePoint(x: 64, y: 60), CRSCurvePoint(x: 192, y: 200), CRSCurvePoint(x: 255, y: 255),
        ]))
        #expect(document.field("Temperature")?.value == .integer(5500) && document.field("Tint")?.value == .integer(-10))
        #expect(XMPPresetWriter.verify(bytes, name: "TV Encoder Coverage", group: "", uuid: uuid, fields: fields))
    }

    @Test("The read-back check refuses changed values, extra fields, another namespace and another name")
    func verifyRefusesTampering() throws {
        let fields = [Field(rowID: "FT-037", value: .scalar("+0.37"))]
        let golden = try Vectors.bytes("export-golden/g-01-exposure.xmp")
        func check(_ bytes: [UInt8], name: String = "TV Export Exposure") -> Bool {
            XMPPresetWriter.verify(bytes, name: name, group: "TV Export Group", uuid: Self.exposureUUID, fields: fields)
        }
        func replacing(_ old: String, _ new: String) -> [UInt8] {
            Array(String(decoding: golden, as: UTF8.self).replacingOccurrences(of: old, with: new).utf8)
        }
        #expect(check(golden))
        #expect(!check(replacing("+0.37", "+0.38")))
        #expect(!check(replacing("crs:HasSettings=\"True\"", "crs:HasSettings=\"True\"\n    crs:Contrast2012=\"+5\"")))
        #expect(!check(replacing("xmlns:crs=", "xmlns:tr=\"http://example.invalid/private/\" tr:Note=\"x\"\n    xmlns:crs=")))
        #expect(!check(replacing("crs:ProcessVersion=\"15.4\"", "crs:ProcessVersion=\"11.0\"")))
        #expect(!check(golden, name: "Another Name"))
        #expect(!check(Array(golden.prefix(golden.count - 20))))
    }

    // MARK: The qualified subset

    @Test("Plan: Exposure is written as Exposure2012; zero is a value (0.00), not an omission")
    func planExposure() throws {
        let plan = XMPPresetWriter.plan(try Self.exposureReading("+0.37"))
        #expect(plan.fields == [Field(rowID: "FT-037", value: .scalar("+0.37"))])
        #expect(plan.written == [PresetExportField(rowID: "FT-037", name: "Exposure2012", lexical: "+0.37", setting: "Exposure")])
        #expect(plan.omitted.isEmpty)
        #expect(XMPPresetWriter.plan(try Self.exposureReading("0.00")).fields == [Field(rowID: "FT-037", value: .scalar("0.00"))])
        #expect(XMPPresetWriter.plan(try Self.exposureReading("-5.00")).fields == [Field(rowID: "FT-037", value: .scalar("-5.00"))])
    }

    @Test("Plan: without an encoder, or without a supported mapping in the running build, a setting is omitted with its reason")
    func planOmissions() throws {
        let reading = try Self.exposureReading("+0.37")
        let noEncoder = XMPPresetWriter.plan(reading, encoderRows: [])
        #expect(noEncoder.fields.isEmpty)
        #expect(noEncoder.omitted == [PresetExportOmission(setting: "Exposure", path: "exposure.ev", reason: XMPPresetWriter.Phrase.noEncoder)])
        let noOperator = XMPPresetWriter.plan(reading, capabilities: DevelopCapabilitySet(operations: []))
        #expect(noOperator.omitted.map(\.reason) == [XMPPresetWriter.Phrase.noMapping])
        let otherVersion = XMPPresetWriter.plan(reading, capabilities: DevelopCapabilitySet(operations: [DevelopCapability(operation: "exposure", version: 2)]))
        #expect(otherVersion.omitted.map(\.reason) == [XMPPresetWriter.Phrase.noMapping])
        let newer = try Self.reading([
            NativePresetSetting(path: "exposure.ev", value: .scalar("+0.10")), NativePresetSetting(path: "future.setting", value: .scalar("7")),
        ])
        let mixed = XMPPresetWriter.plan(newer)
        #expect(mixed.written.map(\.rowID) == ["FT-037"])
        #expect(mixed.omitted == [PresetExportOmission(setting: "future.setting", path: "future.setting", reason: XMPPresetWriter.Phrase.unknownSetting)])
    }

    @Test("INT-3: every native setting with an export encoder and a supported mapping is exportable; the Transform is not (E-PERSP)")
    func exportableInThisBuild() {
        let transform = NativePresetFields.all.filter { $0.operation == PerspectiveValues.operationID }
        #expect(transform.count == 7)
        // ADR-096: an inert operation's settings (Defringe until R1) are not offered: they cannot be made in this build.
        #expect(PresetLibrary.exportableTitles(.current) == NativePresetFields.all.filter {
            $0.operation != PerspectiveValues.operationID && DevelopCapabilitySet.current.renders($0.operation, version: $0.version)
        }.map(\.title))
        #expect(PresetLibrary.exportableTitles(.current).contains { $0.hasPrefix("Defringe") } == DefringeAvailability.isEnabled)
        #expect(PresetLibrary.exportableTitles(DevelopCapabilitySet(operations: [])).isEmpty)
        #expect(PresetLibrary.exportableTitles(DevelopCapabilitySet(operations: [DevelopCapability(operation: "exposure", version: 1)])) == ["Exposure"])
        // Every native field maps to rows of its own operation and version (the writer's precondition).
        for field in NativePresetFields.all {
            #expect(!field.crsRowIDs.isEmpty, "\(field.path) has no Camera Raw row")
            for rowID in field.crsRowIDs {
                let entry = XMPFieldMap.entry(rowID: rowID)
                #expect(entry?.operation == field.operation && entry?.version == field.version, "\(field.path) → \(rowID)")
            }
        }
    }

    // MARK: Native fields

    @Test("Native Exposure: the canonical text of every value reads back; other spellings of a stored value are refused as damage")
    func nativeExposure() throws {
        for hundredths in -500...500 {
            let exposure = try ExposureValue(hundredths: hundredths)
            let document = try NativePresetFields.document(of: PresetRecipeDelta(exposure: exposure), presetUUID: Self.exposureUUID, versionID: Self.versionID)
            #expect(try NativePresetFields.read(document).delta == PresetRecipeDelta(exposure: exposure), "\(hundredths)")
        }
        for bad in ["0.37", "+0.00", "-0.00", "+5.01", "+00.37", "+1.5", "+1.500", "1e-2", "+0,37", " +0.37", "+.37", "-"] {
            #expect(throws: ParseFailure.self, "\(bad)") { try Self.exposureReading(bad) }
        }
        #expect(NativePresetFields.exposureHundredths("+0.37") == 37 && NativePresetFields.exposureHundredths("-1.50") == -150)
        #expect(NativePresetFields.exposureHundredths("0.00") == 0 && NativePresetFields.exposureHundredths("+5.00") == 500)
    }

    @Test("Native compatibility: Exposure is fully supported; a newer setting makes it partial; a build without Exposure defers it")
    func nativeCompatibility() throws {
        let exposureOnly = try NativePresetDocument(presetUUID: Self.exposureUUID, versionID: Self.versionID.description, settings: [
            NativePresetSetting(path: "exposure.ev", value: .scalar("+0.37")),
        ])
        let full = try NativePresetCompatibility.evaluate(exposureOnly, capabilities: .current)
        #expect(full.outcome == .fully && full.canApplyFully && full.appliedRowIDs == ["FT-037"])
        #expect(full.delta == PresetRecipeDelta(exposure: try ExposureValue(hundredths: 37)))
        #expect(full.fields.map(\.name) == ["Exposure"] && full.unverifiedMappingCount == 0 && full.defaultAssumedCount == 0)
        let deferred = try NativePresetCompatibility.evaluate(exposureOnly, capabilities: DevelopCapabilitySet(operations: []))
        #expect(deferred.outcome == .partial && deferred.delta.isEmpty && deferred.applyBlockedReason != nil)
        let newer = try NativePresetDocument(presetUUID: Self.exposureUUID, versionID: Self.versionID.description, settings: [
            NativePresetSetting(path: "exposure.ev", value: .scalar("+0.37")), NativePresetSetting(path: "future.setting", value: .scalar("7")),
        ])
        let partial = try NativePresetCompatibility.evaluate(newer, capabilities: .current)
        #expect(partial.outcome == .partial && partial.canApplySupportedOnly && partial.counts.unknown == 1)
        #expect(partial.omittedFields.map(\.name) == ["future.setting"])
    }

    // MARK: Refused inputs and seeded inputs

    @Test("The serializer refuses empty field lists, bad names and UUIDs, duplicate fields and rows without an encoder")
    func refusedInputs() {
        let exposure = Field(rowID: "FT-037", value: .scalar("+0.10"))
        func refusal(name: String = "TV", group: String = "", uuid: String? = nil, _ fields: [Field]) -> XMPPresetWriter.WriteError? {
            do {
                _ = try XMPPresetWriter.serialize(name: name, group: group, uuid: uuid ?? Self.exposureUUID, fields: fields)
                return nil
            } catch let failure as XMPPresetWriter.WriteError {
                return failure
            } catch {
                Issue.record("an untyped error")
                return nil
            }
        }
        #expect(refusal([exposure]) == nil)
        #expect(refusal([]) == .nothingToWrite)
        #expect(refusal(name: "", [exposure]) == .invalidName)
        #expect(refusal(name: "   ", [exposure]) == .invalidName)
        #expect(refusal(name: "a\u{1}b", [exposure]) == .invalidName)
        #expect(refusal(name: "a\u{FFFE}b", [exposure]) == .invalidName, "not an XML 1.0 character")
        #expect(refusal(name: String(repeating: "n", count: 257), [exposure]) == .invalidName)
        #expect(refusal(group: "tab\there", [exposure]) == .invalidGroup)
        #expect(refusal(uuid: Self.exposureUUID.lowercased(), [exposure]) == .invalidUUID)
        #expect(refusal([exposure, exposure]) == .invalidField("FT-037"))
        #expect(refusal([Field(rowID: "FT-192", value: .scalar("+10"))]) == .invalidField("FT-192"), "the Transform has no encoder")
        #expect(refusal([Field(rowID: "FT-002", value: .scalar("Look"))]) == .invalidField("FT-002"), "PresetType is the writer's own")
        #expect(refusal([Field(rowID: "FT-072", value: .sequence([]))]) == .invalidField("FT-072"))
    }

    @Test("Display names drop U+FEFF (Foundation's XML parser loses it, even as &#xFEFF;): such a name is written and read back unchanged")
    func byteOrderMarkInNames() throws {
        #expect(PresetIdentity.displayText("\u{FEFF}a\u{FEFF}b\u{FEFF}") == "ab")
        #expect(PresetIdentity.displayText("a\u{200B}b") == "a\u{200B}b", "other zero-width characters stay")
        let name = PresetIdentity.displayText("{a\u{FEFF}"), group = PresetIdentity.displayText("g\u{FEFF}")
        let plan = XMPPresetWriter.plan(try Self.exposureReading("+0.10"))
        let uuid = PresetLibrary.newExportUUID()
        let bytes = try XMPPresetWriter.serialize(name: name, group: group, uuid: uuid, fields: plan.fields)
        #expect(XMPPresetWriter.verify(bytes, name: name, group: group, uuid: uuid, fields: plan.fields))
        #expect(try Self.classify(bytes).field("Name")?.defaultLanguageText == "{a")
    }

    @Test("Seeded writer inputs: any display name and group, any exposure; every output parses strictly and reads back exactly")
    func seededInputs() throws {
        let pool: [String] = [
            "a", "Z", "0", " ", "&", "<", ">", "\"", "'", "]]>", "&amp;", "é", "ß", "Ω", "中", "文", "日本", "한", "ע", "ب", "ह", "🙂", "👩🏽‍🎨", "e\u{301}",
            "\u{A0}", "\u{200B}", "\u{FEFF}", "\u{FFFD}", "\u{1}", "\t", "\n", "\u{7F}", "\u{85}", "\u{2028}", "/", ":", "\\", "%", "{", "}",
        ]
        var rng = SplitMix64(seed: 0x5_22C2)
        var written = 0
        for _ in 0..<2_000 {
            func text(_ maximum: Int) -> String {
                (0..<Int(rng.next() % UInt64(maximum))).map { _ in pool[Int(rng.next() % UInt64(pool.count))] }.joined()
            }
            let name = PresetIdentity.displayText(text(40))
            let group = PresetIdentity.displayText(text(12))
            guard !name.isEmpty, PresetLibraryManifestParser.isDisplayText(name, allowEmpty: false) else { continue }
            let hundredths = Int(rng.next() % 1001) - 500
            let plan = XMPPresetWriter.plan(try Self.exposureReading(try ExposureValue(hundredths: hundredths).displayText))
            let uuid = PresetLibrary.newExportUUID()
            let bytes = try XMPPresetWriter.serialize(name: name, group: group, uuid: uuid, fields: plan.fields)
            #expect(XMPPresetWriter.verify(bytes, name: name, group: group, uuid: uuid, fields: plan.fields), "\(name.unicodeScalars.map(\.value))")
            let document = try Self.classify(bytes)
            #expect(document.field("Name")?.defaultLanguageText == name)
            #expect(document.field("Exposure2012")?.value == .decimal(Double(hundredths) / 100))
            written += 1
        }
        #expect(written > 1_000, "\(written)")
    }

    @Test("Suggested file names: no path separators, no leading dot, bounded, never empty")
    func fileNames() {
        #expect(XMPPresetWriter.suggestedFileName(for: "Warm Film") == "Warm Film.xmp")
        #expect(XMPPresetWriter.suggestedFileName(for: "A/B:C\\D") == "A-B-C-D.xmp")
        #expect(XMPPresetWriter.suggestedFileName(for: "..hidden") == "hidden.xmp")
        #expect(XMPPresetWriter.suggestedFileName(for: "   ") == "Untitled Preset.xmp")
        #expect(XMPPresetWriter.suggestedFileName(for: String(repeating: "é", count: 300)).utf8.count <= 204)
        #expect(PresetLibrary.newExportUUID().count == 32 && NativePresetDocument.isExportUUID(PresetLibrary.newExportUUID()))
    }
}
