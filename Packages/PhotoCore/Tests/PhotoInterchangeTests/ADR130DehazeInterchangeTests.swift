import Foundation
import Testing
import PhotoDomain
import PhotoParsers
@testable import PhotoInterchange

/// ADR-130 item 2: imported Lightroom Dehaze values apply, with "approximate — not matching Lightroom" in the per-photo
/// report (catalog import and sidecars share the state-document path; presets carry it as the field's reason), and
/// `crs:Dehaze` (FT-046) is written by preset export and read back exactly.
@Suite("ADR-130 Dehaze interchange: crs:Dehaze import (catalog, sidecar, preset) with its note, and preset export")
struct ADR130DehazeInterchangeTests {
    let adapter = LightroomInterchangeAdapter()

    func adapt(_ body: String) -> LightroomDevelopAdaptation {
        adapter.adaptDevelopSettings(Array("s = {\n\tProcessVersion = \"15.4\",\n\(body)\n}\n".utf8), cameraModel: nil)
    }

    @Test("Catalog import: a non-zero Dehaze applies (Lightroom's number) and the photo's report names it approximate, once")
    func catalogImport() {
        for (amount, lexical) in [(-30, "-30"), (25, "25"), (100, "100"), (-100, "-100")] {
            let result = adapt("\tDehaze = \(lexical),")
            #expect(result.delta.settings[PresetFieldTable.dehazePath] == .integer(amount), "\(lexical)")
            #expect(result.report.applied.contains("Dehaze") && !result.report.unsupported.contains("Dehaze"), "\(lexical)")
            #expect(result.report.notes.filter { $0 == DehazeStatus.importedNote }.count == 1, "\(lexical): \(result.report.notes)")
        }
        // 0 is applied as 0 (no Dehaze) and needs no note.
        let zero = adapt("\tDehaze = 0,")
        #expect(zero.delta.settings[PresetFieldTable.dehazePath] == .integer(0))
        #expect(!zero.report.notes.contains(DehazeStatus.importedNote))
        #expect(DehazeStatus.importedNote == "Dehaze applied: approximate — not matching Lightroom")
    }

    @Test("Sidecar / state document: the same rule through StateDocumentAdapter (the one path sidecars use)")
    func stateDocument() throws {
        let field = CRSField(name: "Dehaze", path: "Dehaze", rowID: "FT-046", lexical: "-12", value: .integer(-12), problem: nil)
        let document = CRSClassifiedDocument(documentClass: .developPreset, processVersion: .current, requiresRGBTables: false,
                                             fields: [field], corrections: [], foreignPropertyCount: 0, toolkit: nil)
        let evaluation = StateDocumentAdapter.evaluate(document)
        #expect(evaluation.applied == ["Dehaze"] && evaluation.unsupported.isEmpty && evaluation.deferred.isEmpty)
        #expect(evaluation.delta.settings[PresetFieldTable.dehazePath] == .integer(-12))
        #expect(evaluation.notes.contains(DehazeStatus.importedNote))
    }

    @Test("Preset field: crs:Dehaze converts to dehaze.amount with the note; out of range is unsupported; the map row is dehaze v1")
    func presetConversion() throws {
        func convert(_ value: CRSTypedValue, lexical: String) -> PresetApplyPlan.Conversion {
            let field = CRSField(name: "Dehaze", path: "Dehaze", rowID: "FT-046", lexical: lexical, value: value, problem: nil)
            let document = CRSClassifiedDocument(documentClass: .developPreset, processVersion: .current, requiresRGBTables: false,
                                                 fields: [field], corrections: [], foreignPropertyCount: 0, toolkit: nil)
            return PresetApplyPlan.conversion(of: field, in: document)
        }
        guard case .converted(let converted) = convert(.integer(40), lexical: "+40") else {
            Issue.record("crs:Dehaze +40 did not convert")
            return
        }
        #expect(converted.delta.settings == [PresetFieldTable.dehazePath: .integer(40)] && converted.note == DehazeStatus.importedNote)
        if case .converted = convert(.integer(101), lexical: "+101") { Issue.record("101 converted") }
        let entry = try #require(XMPFieldMap.entry(rowID: "FT-046"))
        #expect(entry.operation == "dehaze" && entry.parameter == "amount" && entry.version == 1 && !entry.unverifiedMapping)
        #expect(PresetApplyPlan.hasConverter(rowID: "FT-046") && PresetApplyPlan.exportRows(for: PresetFieldTable.dehazePath) == ["FT-046"])
        #expect(XMPFieldMap.version == (ProcessBump2.shipped ? "crs-map/14" : "crs-map/13"),
                "ADR-130's /12 after ADR-131's /11; ADR-140 P5 shipped /13; ADR-144 /14 with ProcessBump2 (FT-046 unchanged)")
    }

    @Test("Preset export: a native Dehaze setting is exportable and written as crs:Dehaze, reading back exactly")
    func presetExport() throws {
        let native = try #require(NativePresetFields.field(PresetFieldTable.dehazePath))
        #expect(XMPPresetWriter.isExportable(native))
        for amount in [-100, -7, 0, 33, 100] {
            guard case .success(let rows) = XMPPresetWriter.encoded(native, value: .integer(amount), capabilities: .current,
                                                                    encoderRows: XMPPresetWriter.defaultEncoderRows) else {
                Issue.record("Dehaze \(amount) was not written")
                continue
            }
            #expect(rows.map(\.rowID) == ["FT-046"], "\(amount)")
            #expect(XMPPresetWriter.reimports(rows, as: .integer(amount), path: PresetFieldTable.dehazePath), "\(amount) reads back exactly")
        }
    }
}
