import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// S17d (ADR-071: every operator in presets): the six Defringe numbers ↔ `crs:Defringe*`
/// (FT-186…191; structural, unverified against Lightroom; the operator itself is a candidate until
/// E-DF) — the field-table rows, the import converters, a whole preset through the classifier, the
/// native preset fields and their read-back, the field-map entries and the export encoders.
/// Batch B1-J: in INT-3's pattern (``PresetFieldTable`` fields `defringe.*`, settings of
/// ``PresetRecipeDelta``); S17d's `LensPresetDelta` rows were re-made there (the delta's windows are
/// still set whole: ``DefringePresetDelta``).
@Suite("S17d preset fields: Defringe (FT-186…191)")
struct S17dPresetFieldTests {
    static let rows: [(id: String, name: String, field: DefringeField)] = [
        ("FT-186", "DefringePurpleAmount", .purpleAmount), ("FT-187", "DefringePurpleHueLo", .purpleHueLo),
        ("FT-188", "DefringePurpleHueHi", .purpleHueHi), ("FT-189", "DefringeGreenAmount", .greenAmount),
        ("FT-190", "DefringeGreenHueLo", .greenHueLo), ("FT-191", "DefringeGreenHueHi", .greenHueHi),
    ]

    static func field(_ row: (id: String, name: String, field: DefringeField), _ value: CRSTypedValue?, lexical: String?,
                      problem: CRSFieldProblem? = nil) -> CRSField {
        CRSField(name: row.name, path: row.name, rowID: row.id, lexical: lexical, value: value, problem: problem)
    }

    @Test("The six rows are beta1-supported integers with no inert rule, mapped to defringe v1, each with an integer export encoder")
    func tableRows() throws {
        for row in Self.rows {
            let tableRow = try #require(CRSFieldTable.row(id: row.id))
            #expect(tableRow.path == row.name && tableRow.scope == .global && tableRow.support == .beta1Supported, "\(row.id)")
            #expect(tableRow.inert == .none, "\(row.id): 0 and a hue endpoint are explicit values a preset sets")
            #expect(tableRow.type == .integer(min: row.field.range.lowerBound, max: row.field.range.upperBound), "\(row.id)")
            let entry = try #require(XMPFieldMap.entry(rowID: row.id))
            #expect(entry.card == "OP-DEFRINGE-1" && entry.operation == DefringeValues.operationID && entry.parameter == row.field.recipeKey
                && entry.version == DefringeValues.algorithmVersion && entry.slice == "S17d" && entry.unverifiedMapping, "\(row.id)")
            #expect(DefringeXMPMapping.rowID(row.field) == row.id && DefringeXMPMapping.crsName(row.field) == row.name)
            #expect(CRSFieldTable.exportEncoders[row.id] == .integer && PresetApplyPlan.hasConverter(rowID: row.id), "\(row.id)")
        }
    }

    static func path(_ field: DefringeField) -> String { PresetFieldTable.defringePath(field) }

    @Test("Import: an integer inside the row's range sets its one number; a fraction, an out-of-range value or a typed problem converts nothing")
    func importConverter() throws {
        for row in Self.rows {
            let top = row.field.range.upperBound
            for value in [0, 1, top] {
                let converted = PresetApplyPlan.convert(Self.field(row, .integer(value), lexical: "\(value)"))
                #expect(converted?.delta.settings == [Self.path(row.field): .integer(value)] && converted?.note == "", "\(row.id) = \(value)")
            }
            #expect(PresetApplyPlan.convert(Self.field(row, .integer(top + 1), lexical: "\(top + 1)")) == nil, "\(row.id) above its range")
            #expect(PresetApplyPlan.convert(Self.field(row, .integer(-1), lexical: "-1")) == nil, "\(row.id) below its range")
            #expect(PresetApplyPlan.convert(Self.field(row, .decimal(2.5), lexical: "2.5")) == nil, "\(row.id) a fraction")
            #expect(PresetApplyPlan.convert(Self.field(row, .text("5"), lexical: "5")) == nil, "\(row.id) text")
            #expect(PresetApplyPlan.convert(Self.field(row, .integer(1), lexical: "1", problem: .outOfRange)) == nil, "\(row.id) a typed problem")
            #expect(PresetApplyPlan.convert(Self.field(row, nil, lexical: nil)) == nil)
            // The table field: storable, exportable, one export row.
            let field = try #require(PresetFieldTable.field(Self.path(row.field)))
            #expect(field.storable && field.exportable && field.operation == DefringeValues.operationID && field.version == DefringeValues.algorithmVersion)
            #expect(PresetApplyPlan.exportRows(for: Self.path(row.field)) == [row.id])
        }
        let merged = PresetApplyPlan.merged([
            PresetRecipeDelta(settings: [PresetFieldTable.lensEnablePath: .integer(1)]),
            PresetRecipeDelta(settings: [Self.path(.purpleAmount): .integer(5)]),
            PresetRecipeDelta(settings: [Self.path(.purpleHueLo): .integer(20), Self.path(.purpleHueHi): .integer(60)]),
        ])
        #expect(merged.settings == [PresetFieldTable.lensEnablePath: .integer(1), Self.path(.purpleAmount): .integer(5),
                                    Self.path(.purpleHueLo): .integer(20), Self.path(.purpleHueHi): .integer(60)])
    }

    @Test("A preset with the six Defringe fields is fully supported (unverified mapping), and its delta sets whole windows")
    func wholePreset() throws {
        let bytes = Vectors.preset([
            ("DefringePurpleAmount", "5"), ("DefringePurpleHueLo", "80"), ("DefringePurpleHueHi", "95"), ("DefringeGreenAmount", "0"),
            ("DefringeGreenHueLo", "10"), ("DefringeGreenHueHi", "90"),
        ])
        // ADR-096: the mapping is checked as a build that renders Defringe applies it (R1, or this build with the switch on);
        // what this build does while Defringe is inert is `inertWhilePresetDeferred` below.
        let report = try Vectors.report(bytes, capabilities: INT3PresetFieldTests.structural)
        #expect(report.outcome == .fully, "\(report.reasons) \(report.fields.map { "\($0.name): \($0.outcome)" })")
        #expect(report.counts.supported == 6 && report.appliedRowIDs.sorted() == Self.rows.map(\.id))
        let defringeFields = report.fields.filter { $0.name.hasPrefix("Defringe") }
        #expect(defringeFields.count == 6 && defringeFields.allSatisfy { $0.outcome == .supported && $0.unverifiedMapping && $0.operation == "defringe" })
        let expected: [String: PresetSettingValue] = [
            Self.path(.purpleAmount): .integer(5), Self.path(.purpleHueLo): .integer(80), Self.path(.purpleHueHi): .integer(95),
            Self.path(.greenAmount): .integer(0), Self.path(.greenHueLo): .integer(10), Self.path(.greenHueHi): .integer(90),
        ]
        #expect(report.delta.settings == expected)
        // Applied to a photo whose own purple window lies below the preset's: the window is set whole, not clamped.
        let asset = try AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
        let start = DevelopRecipe(sourceAssetID: asset, providerConfig: RecipeProviderConfig(), exposure: .zero, graphVersion: 3,
                                  defringe: try DefringeValues(purpleAmount: 9, purpleHueLo: 10, purpleHueHi: 20, greenAmount: 7))
        let applied = report.delta.applied(to: start)
        let wanted = try DefringeValues(purpleAmount: 5, purpleHueLo: 80, purpleHueHi: 95, greenAmount: 0, greenHueLo: 10, greenHueHi: 90)
        #expect(applied.defringe == wanted, "an amount of 0 in the preset is an explicit value")
        // One endpoint alone is clamped to the photo's other endpoint, as a drag of that row is; an inverted pair sets no window.
        let one = PresetRecipeDelta(settings: [Self.path(.purpleHueLo): .integer(60)]).applied(to: start)
        #expect(one.defringe[.purple] == DefringeWindow(amount: 9, hueLo: 20, hueHi: 20))
        let inverted = PresetRecipeDelta(settings: [Self.path(.purpleHueLo): .integer(90), Self.path(.purpleHueHi): .integer(60)]).applied(to: start)
        #expect(inverted.defringe == start.defringe)
        // Without the capability the six fields are deferred to their slice, never dropped (ADR-096: while Defringe is
        // inert in this build, a colour with an amount is deferred to R1 and a colour at amount 0 is inert).
        let without = try Vectors.report(bytes, capabilities: DevelopCapabilitySet(operations: [DevelopCapability(operation: "exposure", version: 1)]))
        if DefringeAvailability.isEnabled {
            #expect(without.counts.deferred == 6 && without.delta.isEmpty)
            #expect(without.fields.filter { $0.name.hasPrefix("Defringe") }.allSatisfy { $0.outcome == .deferred && $0.slice == "S17d" })
        } else {
            #expect(without.counts.deferred == 3 && without.counts.inert == 3 && without.delta.isEmpty)
        }
        // An out-of-range amount makes the preset unsupported (an invalid value), as for every typed row.
        let invalid = try Vectors.report(Vectors.preset([("DefringePurpleAmount", "21")]))
        #expect(invalid.outcome == .unsupported && invalid.delta.isEmpty)
    }

    @Test("ADR-096: while Defringe is inert, a preset's Defringe numbers stay in its bytes and are not applied; a colour with an amount is deferred to R1 with the note, one at 0 is inert",
          .enabled(if: !DefringeAvailability.isEnabled))
    func inertWhilePresetDeferred() throws {
        let bytes = Vectors.preset([
            ("Exposure2012", "0.25"), ("DefringePurpleAmount", "5"), ("DefringePurpleHueLo", "80"), ("DefringePurpleHueHi", "95"),
            ("DefringeGreenAmount", "0"), ("DefringeGreenHueLo", "10"), ("DefringeGreenHueHi", "90"),
        ])
        let report = try Vectors.report(bytes)
        #expect(report.outcome == .partial, "\(report.fields.map { "\($0.name): \($0.outcome)" })")
        #expect(report.delta.settings == [PresetFieldTable.exposurePath: .integer(25)], "no Defringe number is applied")
        #expect(report.appliedRowIDs == ["FT-037"])
        for field in report.fields where field.name.hasPrefix("DefringePurple") {
            #expect(field.outcome == .deferred && field.reason == DefringeAvailability.notAppliedNote && field.slice == "R1", "\(field.name)")
            #expect(field.reason == "Defringe not applied in this build (planned for R1)")
        }
        for field in report.fields where field.name.hasPrefix("DefringeGreen") {
            #expect(field.outcome == .inert && field.reason.hasSuffix(DefringeAvailability.notAppliedNote), "\(field.name): amount 0 changes nothing")
        }
        // A preset that states Defringe at Lightroom's defaults (amounts 0, as every saved Lightroom preset does) stays fully supported.
        let defaults = try Vectors.report(Vectors.preset([
            ("Exposure2012", "0.25"), ("DefringePurpleAmount", "0"), ("DefringePurpleHueLo", "30"), ("DefringePurpleHueHi", "70"),
            ("DefringeGreenAmount", "0"), ("DefringeGreenHueLo", "40"), ("DefringeGreenHueHi", "60"),
        ]))
        #expect(defaults.outcome == .fully && defaults.counts.inert == 6 && defaults.delta.settings.keys.sorted() == [PresetFieldTable.exposurePath])
        // A hue number of a colour whose amount is not stated is inert; a stated amount defers its colour's numbers.
        let hueOnly = try Vectors.report(Vectors.preset([("Exposure2012", "0.25"), ("DefringeGreenHueLo", "20")]))
        #expect(hueOnly.outcome == .fully && hueOnly.counts.inert == 1)

        // A photo sidecar (S22b): deferred to R1, the note once, nothing applied, the exact bytes retained.
        let sidecarText = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\">"
            + "<rdf:Description rdf:about=\"\" xmlns:crs=\"\(XMPNamespace.cameraRaw)\" crs:ProcessVersion=\"15.4\" crs:Exposure2012=\"0.25\""
            + " crs:DefringePurpleAmount=\"5\" crs:DefringePurpleHueLo=\"30\" crs:DefringePurpleHueHi=\"70\" crs:DefringeGreenAmount=\"0\""
            + " crs:DefringeGreenHueLo=\"40\" crs:DefringeGreenHueHi=\"60\"/></rdf:RDF></x:xmpmeta>"
        let sidecarBytes = Array(sidecarText.utf8)
        let file = SidecarFileBytes(bytes: sidecarBytes, sha256: Vectors.sha256(sidecarBytes), byteLength: Int64(sidecarBytes.count),
                                    modificationNanoseconds: 1, inode: 1)
        let adaptation = SidecarInterchangeAdapter().adapt(file, sidecarFileName: "IMG_0001.xmp",
                                                           photo: SidecarPhotoContext(originalFileName: "IMG_0001.CR3", cameraModel: "Canon EOS R7", orientation: 1))
        #expect(adaptation.report.outcome == .partial)
        #expect(adaptation.report.deferred == ["DefringePurpleAmount (R1)", "DefringePurpleHueLo (R1)", "DefringePurpleHueHi (R1)"])
        #expect(adaptation.report.notes.filter { $0 == DefringeAvailability.notAppliedNote }.count == 1, "\(adaptation.report.notes)")
        #expect(!adaptation.delta.settings.keys.contains { $0.hasPrefix(DefringeValues.operationID + ".") })
        #expect(adaptation.retained?.sha256 == Vectors.sha256(sidecarBytes) && adaptation.retained?.decodedLength == sidecarBytes.count,
                "the sidecar's exact bytes are kept for a later build")

        // A Lightroom catalog photo (S23b): the same, through the one state-document path.
        let lua = Array("s = {\n\tProcessVersion = \"15.4\",\n\tExposure2012 = 0.25,\n\tDefringeGreenAmount = 7,\n\tDefringeGreenHueLo = 40,\n\tDefringeGreenHueHi = 60,\n}\n".utf8)
        let catalog = LightroomInterchangeAdapter().adaptDevelopSettings(lua, cameraModel: "Canon EOS R7")
        #expect(catalog.report.outcome == .partial && catalog.report.notes.contains(DefringeAvailability.notAppliedNote), "\(catalog.report.notes)")
        #expect(catalog.report.deferred.contains("DefringeGreenAmount (R1)"))
        #expect(!catalog.delta.settings.keys.contains { $0.hasPrefix(DefringeValues.operationID + ".") })
        let plain = LightroomInterchangeAdapter().adaptDevelopSettings(
            Array("s = {\n\tProcessVersion = \"15.4\",\n\tExposure2012 = 0.25,\n\tDefringeGreenAmount = 0,\n}\n".utf8), cameraModel: "Canon EOS R7")
        #expect(!plain.report.notes.contains(DefringeAvailability.notAppliedNote), "an amount of 0 affects nothing: no line")

        // A native preset that already holds Defringe numbers (made while Defringe rendered; none in user builds): its report
        // defers them with the note and applies nothing of them; an export still writes them (values preserved).
        let settings: [String: PresetSettingValue] = [
            PresetFieldTable.exposurePath: .integer(10), Self.path(.purpleAmount): .integer(5), Self.path(.purpleHueLo): .integer(42),
            Self.path(.purpleHueHi): .integer(62),
        ]
        let document = try NativePresetFields.document(of: PresetRecipeDelta(settings: settings), presetUUID: INT3PresetFieldTests.uuid,
                                                       versionID: PresetVersionID())
        let native = try NativePresetCompatibility.evaluate(document, capabilities: .current)
        #expect(native.outcome == .partial && native.delta.settings == [PresetFieldTable.exposurePath: .integer(10)])
        #expect(native.fields.filter { $0.operation == DefringeValues.operationID }.allSatisfy { $0.outcome == .deferred && $0.reason == DefringeAvailability.notAppliedNote })
        let trip = try INT3PresetFieldTests.roundTrip(PresetRecipeDelta(settings: settings), capabilities: .current)
        #expect(trip.plan.omitted.isEmpty && trip.plan.written.map(\.rowID).sorted() == ["FT-037", "FT-186", "FT-187", "FT-188"], "\(trip.plan.omitted)")
        let reread = try #require(trip.bytes.map { try CRSClassifierCore.classify(bytes: $0, context: .presetFile) })
        #expect(reread.field("DefringePurpleHueLo")?.lexical == "42" && reread.field("DefringePurpleAmount")?.lexical == "5", "the numbers are kept")
        #expect(trip.report?.delta.settings == [PresetFieldTable.exposurePath: .integer(10)], "and still not applied on import")
        // Never offered for a new export in this build.
        #expect(!NativePresetFields.all.filter { $0.operation == DefringeValues.operationID }.contains { XMPPresetWriter.isExportable($0) })
    }

    @Test("Native preset fields defringe.* → FT-186…191: written and read back exactly; the export reads back as itself")
    func nativeFieldsAndExport() throws {
        let paths = NativePresetFields.all.map(\.path)
        for row in Self.rows {
            #expect(paths.contains(Self.path(row.field)), "\(Self.path(row.field))")
        }
        #expect(Set(paths).count == paths.count, "no path twice")
        let settings: [String: PresetSettingValue] = [
            Self.path(.purpleAmount): .integer(5), Self.path(.purpleHueLo): .integer(42), Self.path(.purpleHueHi): .integer(62),
            Self.path(.greenAmount): .integer(0), Self.path(.greenHueLo): .integer(40), Self.path(.greenHueHi): .integer(60),
        ]
        let trip = try INT3PresetFieldTests.roundTrip(PresetRecipeDelta(settings: settings))
        #expect(trip.plan.omitted.isEmpty && trip.plan.written.count == 6, "\(trip.plan.omitted)")
        #expect(trip.report?.delta.settings == settings, "a structural round trip, not a claim about Lightroom")
        for row in Self.rows {
            #expect(CRSFieldTable.encode(.integer(row.field.range.upperBound + 1), rowID: row.id) == nil, "\(row.id): never clamped")
            #expect(CRSFieldTable.encode(.integer(-1), rowID: row.id) == nil)
            #expect(CRSFieldTable.encode(.integer(row.field.range.upperBound), rowID: row.id) == .scalar("\(row.field.range.upperBound)"))
        }
    }
}
