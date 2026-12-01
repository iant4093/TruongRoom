import Foundation
import PhotoParsers
import Testing

/// S22a A1/A5 (structural half): the Camera Raw field table and the classifier core. The table is
/// compared with the committed public CSV row by row; the core's document class, process-version
/// gate, lexical grammars, duplicate and conflict rules follow the lab classifier spec sections
/// 2–3 with ADR-049.1 and ADR-054.1 (lab cases M01–M22 restated on synthetic packets).
@Suite("S22a field table and classifier core")
struct CRSClassifierCoreTests {
    static func classify(_ bytes: [UInt8], context: CRSDocumentContext = .presetFile) throws -> CRSClassifiedDocument {
        try CRSClassifierCore.classify(bytes: bytes, context: context)
    }

    // MARK: Field table

    /// A minimal RFC 4180 reader for the committed table (quoted cells may hold commas).
    static func csvRows() throws -> [[String: String]] {
        let text = String(decoding: try XMPFixtures.bytes("crs-field-table.public.csv"), as: UTF8.self)
        var rows: [[String]] = []
        var row: [String] = []
        var cell = ""
        var quoted = false
        var index = text.unicodeScalars.startIndex
        let scalars = text.unicodeScalars
        while index < scalars.endIndex {
            let scalar = scalars[index]
            index = scalars.index(after: index)
            if quoted {
                if scalar == "\"" {
                    if index < scalars.endIndex, scalars[index] == "\"" {
                        cell.unicodeScalars.append("\"")
                        index = scalars.index(after: index)
                    } else {
                        quoted = false
                    }
                } else {
                    cell.unicodeScalars.append(scalar)
                }
            } else if scalar == "\"" {
                quoted = true
            } else if scalar == "," {
                row.append(cell)
                cell = ""
            } else if scalar == "\n" {
                row.append(cell)
                rows.append(row)
                row = []
                cell = ""
            } else if scalar != "\r" {
                cell.unicodeScalars.append(scalar)
            }
        }
        let header = try #require(rows.first)
        return rows.dropFirst().map { values in
            var record: [String: String] = [:]
            for (column, value) in zip(header, values) { record[column] = value }
            return record
        }
    }

    @Test("The Swift field table equals the committed public CSV, row by row (324 rows, version crs-fields/4)")
    func tableMatchesPublicCSV() throws {
        let records = try Self.csvRows()
        #expect(CRSFieldTable.version == "crs-fields/4")
        #expect(CRSFieldTable.rows.count == 324 && records.count == 324)
        #expect(Set(CRSFieldTable.rows.map(\.rowID)).count == 324, "row IDs are unique")
        for (row, record) in zip(CRSFieldTable.rows, records) {
            #expect(row.rowID == record["row_id"])
            #expect(row.namespace == record["namespace_uri"], "\(row.rowID)")
            #expect(row.path == record["path"], "\(row.rowID)")
            #expect(row.scope.rawValue == record["scope"], "\(row.rowID)")
            #expect(row.type.name == record["value_type"], "\(row.rowID)")
            #expect(row.support.rawValue == record["support_class"], "\(row.rowID)")
            #expect(row.inert.name == record["inert_rule"], "\(row.rowID)")
            #expect((row.explicitReset ?? "") == record["explicit_reset"], "\(row.rowID)")
            #expect(row.existence.rawValue == record["existence_evidence"], "\(row.rowID)")
            #expect(row.semantics.rawValue == record["semantics_evidence"], "\(row.rowID)")
            switch row.type {
            case .integer(let minimum, let maximum):
                #expect(String(minimum) == record["minimum"] && String(maximum) == record["maximum"], "\(row.rowID)")
            case .decimal(let minimum, let maximum):
                #expect(Double(record["minimum"] ?? "") == minimum && Double(record["maximum"] ?? "") == maximum, "\(row.rowID)")
            case .enumeration(let values):
                #expect(values.joined(separator: "|") == record["enum_values"], "\(row.rowID)")
            default:
                #expect(record["minimum"] == "" || row.type == .flag01, "\(row.rowID)")
            }
        }
    }

    @Test("The committed table holds no observed value, count or private identity")
    func tableIsPublic() throws {
        let text = String(decoding: try XMPFixtures.bytes("crs-field-table.public.csv"), as: UTF8.self)
        let header = try #require(text.split(separator: "\n").first)
        #expect(!header.contains("observed_") && !header.contains("notes") && !header.contains("range"), "no private or free-text column")
        for forbidden in ["Codex", "P001", "P002", "P003", "P004", "P005", "P006", "catalog photo", "/Users/"] {
            #expect(!text.contains(forbidden), "the public table mentions \(forbidden)")
        }
    }

    @Test("Lookup is exact by (namespace, path); wildcard rows cover their members; there is no fuzzy matching")
    func lookup() {
        let crs = XMPNamespace.cameraRaw
        #expect(CRSFieldTable.row(namespace: crs, path: "Exposure2012")?.rowID == "FT-037")
        #expect(CRSFieldTable.row(namespace: crs, path: "exposure2012") == nil, "case matters")
        #expect(CRSFieldTable.row(namespace: crs, path: "Exposure2013") == nil)
        #expect(CRSFieldTable.row(namespace: "http://example.invalid/", path: "Exposure2012") == nil, "the namespace is part of the key")
        #expect(CRSFieldTable.row(namespace: crs, path: "MaskGroupBasedCorrections[]/CorrectionMasks[]/MaskSubType")?.support == .beta3Adaptive)
        #expect(CRSFieldTable.row(namespace: crs, path: "UprightTransform_3")?.rowID == CRSFieldTable.row(namespace: crs, path: "UprightTransform_*")?.rowID)
        #expect(CRSFieldTable.row(namespace: crs, path: "UprightTransform_") == nil, "a wildcard needs a member name")
        #expect(CRSFieldTable.row(namespace: XMPNamespace.xmp, path: "Rating")?.scope == .sidecar)
    }

    // MARK: Document class and process version

    @Test("Document class comes from the content: Normal, Look, missing PresetType, AlreadyApplied, no Camera Raw settings (CL-05)")
    func documentClass() throws {
        #expect(try Self.classify(XMPBuilder.preset([("Exposure2012", "+0.50")])).documentClass == .developPreset)
        #expect(try Self.classify(XMPBuilder.packet([("PresetType", "Look")])).documentClass == .lookProfile)
        #expect(try Self.classify(XMPBuilder.packet([("PresetType", "Other")])).documentClass == .unknownSettingsFile)
        let noType = XMPBuilder.packet([("Exposure2012", "+0.50")])
        #expect(try Self.classify(noType).documentClass == .unknownSettingsFile, "a missing PresetType never defaults to a preset")
        #expect(try Self.classify(noType, context: .sidecar).documentClass == .photoSidecar)
        #expect(try Self.classify(XMPBuilder.packet([("PresetType", "Normal"), ("AlreadyApplied", "True")])).documentClass == .renderedOutput)
        #expect(try Self.classify(XMPBuilder.packet()).documentClass == .noCameraRawSettings)
        #expect(try Self.classify(XMPBuilder.preset([("RequiresRGBTables", "True")])).requiresRGBTables)
        #expect(try Self.classify(XMPBuilder.preset([("RequiresRGBTables", "False")])).requiresRGBTables == false)
    }

    @Test("Process version: 15.4 is current; 6.7 and later differ with a direction; before 6.7 is legacy; absent and unreadable are told apart (ADR-049.1, ADR-054.1)")
    func processVersion() throws {
        func version(_ text: String?) throws -> CRSProcessVersion {
            try Self.classify(XMPBuilder.preset(process: text)).processVersion
        }
        #expect(try version("15.4") == .current)
        #expect(try version("11.0") == .otherPV2012("11.0", newer: false))
        #expect(try version("10.0") == .otherPV2012("10.0", newer: false))
        #expect(try version("6.7") == .otherPV2012("6.7", newer: false))
        #expect(try version("15.5") == .otherPV2012("15.5", newer: true))
        #expect(try version("16.0") == .otherPV2012("16.0", newer: true))
        #expect(try version("5.7") == .legacy("5.7"))
        #expect(try version("5.0") == .legacy("5.0"))
        #expect(try version("6.6") == .legacy("6.6"))
        #expect(try version(nil) == .absent)
        for unreadable in ["", "15", "15.4.1", "fifteen", "15,4", "1e1.4", "-1.0", "1234.5"] {
            let document = try Self.classify(XMPBuilder.preset(process: unreadable))
            #expect(document.processVersion == .unreadable, "\(unreadable)")
            #expect(document.field("ProcessVersion")?.problem == .unreadableProcessVersion && !document.isValid)
        }
    }

    // MARK: Lexical forms

    @Test("Integers accept a leading +; decimals are invariant; booleans are True/False/true/false only; 0/1 flags are not booleans")
    func lexicalForms() throws {
        func field(_ name: String, _ text: String) throws -> CRSField {
            try #require(try Self.classify(XMPBuilder.preset([(name, text)])).field(name))
        }
        #expect(try field("Contrast2012", "+24").value == .integer(24))
        #expect(try field("Contrast2012", "-8").value == .integer(-8))
        #expect(try field("Contrast2012", "0").value == .integer(0))
        #expect(try field("Contrast2012", "+24").lexical == "+24", "the exact text is kept beside the typed value")
        for bad in ["", "+", "1.0", "1e2", " 5", "5 ", "0x10", "٥", "++1"] {
            #expect(try field("Contrast2012", bad).problem == .notAnInteger, "\(bad)")
        }
        #expect(try field("Contrast2012", "+101").problem == .outOfRange)
        #expect(try field("Contrast2012", "-101").problem == .outOfRange)
        #expect(try field("Contrast2012", "99999999999999999999").problem == .notAnInteger, "longer than 18 digits")

        #expect(try field("Exposure2012", "+0.50").value == .decimal(0.5))
        #expect(try field("Exposure2012", "-5").value == .decimal(-5))
        #expect(try field("Exposure2012", "5.00").value == .decimal(5))
        for bad in ["", "0,50", ".5", "5.", "1e0", "NaN", "inf", "+-1", "0.5 "] {
            #expect(try field("Exposure2012", bad).problem == .notADecimal, "\(bad)")
        }
        #expect(try field("Exposure2012", "+5.01").problem == .outOfRange)
        #expect(try field("Exposure2012", "-9").problem == .outOfRange)

        for (text, value) in [("True", true), ("true", true), ("False", false), ("false", false)] {
            #expect(try field("ConvertToGrayscale", text).value == .boolean(value))
        }
        for bad in ["TRUE", "1", "0", "yes", ""] {
            #expect(try field("ConvertToGrayscale", bad).problem == .notABoolean, "\(bad)")
        }
        #expect(try field("LensProfileEnable", "1").value == .integer(1))
        #expect(try field("LensProfileEnable", "0").value == .integer(0))
        #expect(try field("LensProfileEnable", "True").problem == .notAFlag)
        #expect(try field("AutoLateralCA", "2").problem == .notAFlag)

        let enumeration = try field("WhiteBalance", "Moonlight")
        #expect(enumeration.problem == nil && enumeration.isUnrecognizedValue, "an unlisted enumeration value is reported, not invalid")
        #expect(try field("WhiteBalance", "As Shot").isUnrecognizedValue == false)
        #expect(try field("GrainSeed", "not a number").problem == nil, "bookkeeping is retained, never type-checked")
        #expect(try field("PerspectiveVertical", "abc").value == .text("abc"), "an unranged number that does not read as one is kept as text")
    }

    @Test("Curves: an rdf:Seq of 2…64 'x, y' pairs 0…255 with x strictly increasing from 0 to 255; anything else is invalid (CL-11)")
    func curves() throws {
        func curve(_ items: [String], container: String = "Seq") throws -> CRSField {
            let body = items.map { "<rdf:li>\($0)</rdf:li>" }.joined()
            let elements = "<crs:ToneCurvePV2012><rdf:\(container)>\(body)</rdf:\(container)></crs:ToneCurvePV2012>"
            return try #require(try Self.classify(XMPBuilder.preset(elements: elements)).field("ToneCurvePV2012"))
        }
        #expect(try curve(["0, 0", "255, 255"]).value == .curve([CRSCurvePoint(x: 0, y: 0), CRSCurvePoint(x: 255, y: 255)]))
        #expect(try curve(["0,12", "64, 60", "255,247"]).problem == nil, "a raised black and a lowered white are valid")
        #expect(try curve((0..<64).map { "\($0 * 4 + ($0 == 63 ? 3 : 0)), \($0)" }).problem == nil, "64 points")
        #expect(try curve((0..<65).map { "\($0 == 64 ? 255 : $0 * 3), 0" }).problem == .invalidCurve, "65 points")
        #expect(try curve(["0, 0"]).problem == .invalidCurve, "one point")
        #expect(try curve(["0, 0", "128, 120", "100, 90", "255, 255"]).problem == .invalidCurve, "decreasing x (M08)")
        #expect(try curve(["0, 0", "128, 120", "128, 130", "255, 255"]).problem == .invalidCurve, "repeated x")
        #expect(try curve(["5, 0", "255, 255"]).problem == .invalidCurve, "first x is not 0 (M09)")
        #expect(try curve(["0, 0", "250, 255"]).problem == .invalidCurve, "last x is not 255")
        #expect(try curve(["0, 0", "255, 256"]).problem == .invalidCurve, "y above 255")
        #expect(try curve(["0, 0", "255"]).problem == .invalidCurve)
        #expect(try curve(["0, 0", "255, 255"], container: "Bag").problem == .invalidCurve, "a Bag is never a sequence")
        let scalar = try #require(try Self.classify(XMPBuilder.preset([("ToneCurvePV2012", "0, 0")])).field("ToneCurvePV2012"))
        #expect(scalar.problem == .wrongShape)
    }

    @Test("Language alternatives keep every language; x-default is shown; a plain string is read as x-default")
    func languageAlternatives() throws {
        let elements = "<crs:Name><rdf:Alt><rdf:li xml:lang=\"de-DE\">Probe</rdf:li><rdf:li xml:lang=\"x-default\">Test</rdf:li></rdf:Alt></crs:Name>"
        let name = try #require(try Self.classify(XMPBuilder.preset(elements: elements)).field("Name"))
        #expect(name.value == .languageAlternatives([CRSLanguageText(language: "de-DE", text: "Probe"), CRSLanguageText(language: "x-default", text: "Test")]))
        #expect(name.defaultLanguageText == "Test")
        let plain = try #require(try Self.classify(XMPBuilder.preset([("Name", "Plain")])).field("Name"))
        #expect(plain.defaultLanguageText == "Plain")
    }

    // MARK: Duplicates and conflicts

    @Test("Identical duplicates collapse and are counted; conflicting ones make the field invalid, naming it (CL-07, CL-08)")
    func duplicates() throws {
        let identical = try Self.classify(XMPBuilder.preset([("Exposure2012", "+0.50")], elements: "<crs:Exposure2012>0.50</crs:Exposure2012>"))
        #expect(identical.isValid && identical.field("Exposure2012")?.assignments == 2)
        #expect(identical.field("Exposure2012")?.value == .decimal(0.5))
        let conflicting = try Self.classify(XMPBuilder.preset([("Exposure2012", "+0.50")], elements: "<crs:Exposure2012>+0.75</crs:Exposure2012>"))
        #expect(conflicting.invalidFields.map(\.name) == ["Exposure2012"])
        #expect(conflicting.field("Exposure2012")?.problem == .conflictingDuplicate)
        let unknown = try Self.classify(XMPBuilder.preset([("MadeUpField", "a")], elements: "<crs:MadeUpField>b</crs:MadeUpField>"))
        #expect(unknown.field("MadeUpField")?.problem == .conflictingDuplicate, "unknown fields conflict by their RDF value")
        let acrossDescriptions = "<rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\" xmlns:crs=\"\(XMPNamespace.cameraRaw)\">"
            + "<rdf:Description crs:PresetType=\"Normal\" crs:Contrast2012=\"+10\"/><rdf:Description crs:Contrast2012=\"10\"/></rdf:RDF>"
        #expect(try Self.classify(Array(acrossDescriptions.utf8)).field("Contrast2012")?.assignments == 2)
    }

    @Test("Treatment against ConvertToGrayscale: agreement is fine, disagreement is invalid on both (CL-14)")
    func treatmentConflict() throws {
        #expect(try Self.classify(XMPBuilder.preset([("Treatment", "Black &amp; White"), ("ConvertToGrayscale", "True")])).isValid)
        #expect(try Self.classify(XMPBuilder.preset([("Treatment", "Color"), ("ConvertToGrayscale", "False")])).isValid)
        let conflict = try Self.classify(XMPBuilder.preset([("Treatment", "Color"), ("ConvertToGrayscale", "True")]))
        #expect(Set(conflict.invalidFields.map(\.name)) == ["Treatment", "ConvertToGrayscale"])
        #expect(conflict.field("Treatment")?.problem == .crossFieldConflict)
    }

    @Test("A Camera Raw field without a table row is unknown (no row, value retained); a renamed prefix classifies identically (CL-09, CL-10)")
    func unknownAndRenamed() throws {
        let document = try Self.classify(XMPBuilder.preset([("Exposure2012", "+0.50"), ("TruongRoomMadeUpField", "1")]))
        let unknown = try #require(document.field("TruongRoomMadeUpField"))
        #expect(unknown.rowID == nil && unknown.problem == nil && document.isValid)
        #expect(document.fields.last?.name == "TruongRoomMadeUpField", "unknown fields sort last")
        let standard = try Self.classify(XMPBuilder.packet([("PresetType", "Normal"), ("Exposure2012", "+0.50")]))
        let renamed = try Self.classify(XMPBuilder.packet([("PresetType", "Normal"), ("Exposure2012", "+0.50")], prefix: "q"))
        #expect(standard == renamed)
        #expect(standard.typedHash == renamed.typedHash)
    }

    // MARK: Corrections

    @Test("Local corrections are read in stored order with their mask components; a wrong container shape is invalid")
    func corrections() throws {
        let document = try Self.classify(try XMPFixtures.bytes("presets/tv-05-adaptive-with-global.xmp"))
        #expect(document.isValid && document.corrections.count == 2)
        #expect(document.corrections.map { $0.field("CorrectionName")?.text } == ["TV Mask 1", "TV Mask 2"])
        let first = try #require(document.corrections.first)
        #expect(first.field("LocalExposure2012")?.value == .decimal(0.1))
        #expect(first.field("LocalExposure2012")?.row?.support == .beta2Local)
        #expect(first.masks.count == 1)
        #expect(first.masks.first?.field("What")?.text == "Mask/Image")
        #expect(first.masks.first?.field("MaskSubType")?.value == .integer(1))
        #expect(document.corrections.last?.masks.first?.field("MaskSubCategoryID")?.value == .integer(3))
        #expect(document.field("MaskGroupBasedCorrections")?.rowID == "FT-250")

        let bag = "<crs:MaskGroupBasedCorrections><rdf:Bag><rdf:li crs:What=\"Correction\"/></rdf:Bag></crs:MaskGroupBasedCorrections>"
        #expect(try Self.classify(XMPBuilder.preset(elements: bag)).field("MaskGroupBasedCorrections")?.problem == .wrongShape)
        let scalarItem = "<crs:MaskGroupBasedCorrections><rdf:Seq><rdf:li>text</rdf:li></rdf:Seq></crs:MaskGroupBasedCorrections>"
        #expect(try Self.classify(XMPBuilder.preset(elements: scalarItem)).field("MaskGroupBasedCorrections")?.problem == .wrongShape)
        let empty = "<crs:MaskGroupBasedCorrections><rdf:Seq/></crs:MaskGroupBasedCorrections>"
        let none = try Self.classify(XMPBuilder.preset(elements: empty))
        #expect(none.isValid && none.corrections.isEmpty)
        let badLocal = "<crs:MaskGroupBasedCorrections><rdf:Seq><rdf:li crs:What=\"Correction\" crs:CorrectionActive=\"maybe\"/></rdf:Seq></crs:MaskGroupBasedCorrections>"
        #expect(try Self.classify(XMPBuilder.preset(elements: badLocal)).invalidFields.map(\.name) == ["CorrectionActive"])
    }

    // MARK: Canonical text

    @Test("The typed hash depends on typed content, not on attribute order, form or prefix; it changes with a value")
    func typedHash() throws {
        let first = try Self.classify(XMPBuilder.preset([("Exposure2012", "+0.50"), ("Contrast2012", "+10")]))
        let reordered = try Self.classify(XMPBuilder.preset([("Contrast2012", "10")], elements: "<crs:Exposure2012>0.5</crs:Exposure2012>"))
        #expect(first.typedHash == reordered.typedHash && first.typedHash.count == 32)
        let other = try Self.classify(XMPBuilder.preset([("Exposure2012", "+0.51"), ("Contrast2012", "+10")]))
        #expect(first.typedHash != other.typedHash)
        #expect(first.canonicalTypedText.contains("Exposure2012\td:0.5"))
    }
}
