import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// S22c A15/A16 (library half): New Preset and Update with Current Settings as `native` versions
/// of the shared library (ADR-059), Export Preset… (verbatim for an unmodified imported preset;
/// the qualified subset for native ones; the default export blocked with the list; the explicit
/// supported-only export with a report), the barrier order of an authoring commit, and the
/// **native round trip**: our export → our import → Fully supported, typed fields equal, the
/// recipe after apply byte-equal. The Lightroom round trip is NOT RUN (ADR-049.5).
@Suite("S22c native presets and export in the preset library")
struct S22cNativePresetLibraryTests {
    typealias Rig = PresetLibraryTests.Rig

    static func exposure(_ hundredths: Int) throws -> PresetRecipeDelta {
        PresetRecipeDelta(exposure: try ExposureValue(hundredths: hundredths))
    }

    static func recipe(_ hundredths: Int = 0) throws -> DevelopRecipe {
        DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: try ExposureValue(hundredths: hundredths))
    }

    static func loaded(_ rig: Rig, _ capabilities: DevelopCapabilitySet = .current, barriers: BarrierLog? = nil) async throws -> PresetLibrary {
        let library = rig.library(capabilities, barriers: barriers)
        _ = try await library.load()
        return library
    }

    static func readyBytes(_ result: PresetExportResult) throws -> [UInt8] {
        guard case .ready(let bytes, _, _) = result else {
            Issue.record("the export was blocked: \(result.report.omitted)")
            throw PhotoError(.invalidInput, safeDiagnostic: "blocked")
        }
        return [UInt8](bytes)
    }

    // MARK: Create

    @Test("New Preset registers one native version: its document is stored under its SHA-256, classified fully supported, with a 32-hex export UUID")
    func create() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let barriers = BarrierLog()
        let library = try await Self.loaded(rig, barriers: barriers)
        let result = try await library.createPreset(name: "  TV Warm  ", group: "TV Group", settings: try Self.exposure(37))
        #expect(result.changed)
        let preset = try #require(result.snapshot.preset(result.presetID))
        #expect(preset.name == "TV Warm" && preset.group == "TV Group" && !preset.favorite)
        let version = try #require(preset.currentVersion)
        #expect(version.origin == .native && version.ordinal == 1 && version.tableVersion == NativePresetFields.tableVersion)
        let summary = try #require(version.classification(for: library.capabilityHash))
        #expect(summary.outcome == .fully && summary.applicable == 1 && summary.counts.supported == 1)
        let uuid = try #require(preset.externalUUID)
        #expect(NativePresetDocument.isExportUUID(uuid), "the export UUID doubles as the external UUID")
        // The stored bytes are the native document, read back strictly.
        #expect(rig.storage.sourceNames() == [version.sourceHash.hex + ".xmp"])
        let stored = [UInt8](try rig.storage.readSource(version.sourceHash))
        let document = try NativePresetDocumentParser.parse(stored)
        #expect(document.presetUUID == uuid && document.versionID == version.versionID.description)
        #expect(document.settings == [NativePresetSetting(path: "exposure.ev", value: .scalar("+0.37"))])
        #expect(barriers.reached == [.p1, .p2], "source first (P1), then the one manifest replace (P2)")
        #expect(rig.storage.count(.replaceManifest) == 1)
        let authored = rig.events.events.filter { if case .authored = $0 { return true } else { return false } }
        #expect(authored.count == 1)
        // The report the panel, hover and apply use: fully supported, the exposure delta, row FT-037.
        let report = try await library.report(for: version.versionID, destination: nil)
        let expectedDelta = try Self.exposure(37)
        #expect(report.outcome == .fully && report.delta == expectedDelta && report.appliedRowIDs == ["FT-037"])
        // A relaunch reads the same library.
        let relaunched = try await Self.loaded(rig)
        #expect(await relaunched.snapshot() == result.snapshot)
    }

    @Test("New Preset refuses an empty name, no settings and a live name already in the group; nothing is written then")
    func createRefusals() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = try await Self.loaded(rig)
        await #expect(throws: PhotoError.self) { try await library.createPreset(name: "  ", group: "", settings: try Self.exposure(10)) }
        await #expect(throws: PhotoError.self) { try await library.createPreset(name: "TV", group: "", settings: .empty) }
        #expect(rig.storage.manifestBytes() == nil && rig.storage.sourceNames().isEmpty)
        _ = try await library.createPreset(name: "TV Same", group: "G", settings: try Self.exposure(10))
        let before = rig.storage.manifestBytes()
        await #expect(throws: PhotoError.self) { try await library.createPreset(name: "tv same", group: "g", settings: try Self.exposure(20)) }
        #expect(rig.storage.manifestBytes() == before && rig.storage.sourceNames().count == 1)
        // Another group is another preset.
        _ = try await library.createPreset(name: "TV Same", group: "Other", settings: try Self.exposure(20))
        // A library that is not loaded refuses.
        let unloaded = rig.library()
        await #expect(throws: PhotoError.self) { try await unloaded.createPreset(name: "TV X", group: "", settings: try Self.exposure(1)) }
    }

    @Test("Zero exposure is a setting: a preset with Exposure checked at 0.00 sets 0.00 when applied")
    func zeroIsASetting() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = try await Self.loaded(rig)
        let result = try await library.createPreset(name: "TV Zero", group: "", settings: PresetRecipeDelta(exposure: .zero))
        let version = try #require(result.snapshot.preset(result.presetID)?.currentVersion)
        let report = try await library.report(for: version.versionID, destination: nil)
        let base = try Self.recipe(80)
        #expect(report.delta.exposure == .zero && report.delta.applied(to: base).exposure == .zero)
    }

    // MARK: Update

    @Test("Update with Current Settings: identical settings write nothing; other settings add version 2, keep version 1 and the export UUID")
    func updateNative() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = try await Self.loaded(rig)
        let created = try await library.createPreset(name: "TV Update", group: "", settings: try Self.exposure(37))
        let original = try #require(created.snapshot.preset(created.presetID))
        let manifest = rig.storage.manifestBytes()
        let same = try await library.updatePreset(created.presetID, settings: try Self.exposure(37))
        #expect(!same.changed && rig.storage.manifestBytes() == manifest, "the same settings change nothing")
        let updated = try await library.updatePreset(created.presetID, settings: try Self.exposure(-120))
        let preset = try #require(updated.snapshot.preset(created.presetID))
        #expect(updated.changed && preset.versions.count == 2 && preset.currentVersionID == updated.versionID)
        #expect(preset.versions.first?.versionID == original.currentVersionID, "the earlier version is kept")
        #expect(preset.name == "TV Update" && preset.externalUUID == original.externalUUID)
        let current = try #require(preset.currentVersion)
        let document = try NativePresetDocumentParser.parse([UInt8](try rig.storage.readSource(current.sourceHash)))
        #expect(document.presetUUID == original.externalUUID, "a native preset keeps its export UUID across updates")
        #expect(document.setting("exposure.ev") == .scalar("-1.20"))
        await #expect(throws: PhotoError.self) { try await library.updatePreset(PresetID(), settings: try Self.exposure(1)) }
        await #expect(throws: PhotoError.self) { try await library.updatePreset(created.presetID, settings: .empty) }
    }

    @Test("Updating an imported preset makes it a modified preset: a native current version with a new export UUID; the imported bytes stay")
    func updateImported() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = try await Self.loaded(rig)
        try await PresetLibraryTests.importAll(library, [PresetLibraryTests.preset("tv-01-exposure-only.xmp")])
        let imported = try #require(await library.snapshot().visible.first)
        let importedSource = try #require(imported.currentVersion?.sourceHash)
        let result = try await library.updatePreset(imported.presetID, settings: try Self.exposure(25))
        let preset = try #require(result.snapshot.preset(imported.presetID))
        let current = try #require(preset.currentVersion)
        #expect(current.origin == .native && preset.versions.count == 2 && preset.versions[0].sourceHash == importedSource)
        let document = try NativePresetDocumentParser.parse([UInt8](try rig.storage.readSource(current.sourceHash)))
        #expect(document.presetUUID != imported.externalUUID, "an export of the modified preset never claims the original file's UUID")
        #expect(rig.storage.sourceNames().contains(importedSource.hex + ".xmp"))
    }

    // MARK: Export

    @Test("Export of an unmodified imported preset is its original bytes, verbatim; a renamed one says the file keeps its stored name")
    func exportVerbatim() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = try await Self.loaded(rig)
        try await PresetLibraryTests.importAll(library, [PresetLibraryTests.preset("tv-02-global-color.xmp")])
        let imported = try #require(await library.snapshot().visible.first)
        let original = try Vectors.bytes("presets/tv-02-global-color.xmp")
        let result = try await library.exportPreset(imported.presetID, mode: .full)
        #expect(try Self.readyBytes(result) == original, "an imported preset exports losslessly: its own bytes")
        #expect(result.report.verbatim && !result.report.blocksFullExport && result.report.headline == "Exported the original imported file unchanged")
        _ = try await library.rename(imported.presetID, to: "TV Renamed Here")
        let renamed = try await library.exportPreset(imported.presetID, mode: .full)
        #expect(try Self.readyBytes(renamed) == original)
        #expect(renamed.report.notes.contains { $0.contains("keeps the name and group stored in it") })
        guard case .ready(_, let fileName, _) = renamed else { return }
        #expect(fileName == "TV Renamed Here.xmp")
    }

    @Test("Export of a native preset: the qualified subset, read back strictly, no private namespace, the preset's UUID, name and group")
    func exportNative() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = try await Self.loaded(rig)
        let created = try await library.createPreset(name: "TV Export", group: "TV Group", settings: try Self.exposure(37))
        let preset = try #require(created.snapshot.preset(created.presetID))
        let result = try await library.exportPreset(created.presetID, mode: .full)
        let bytes = try Self.readyBytes(result)
        #expect(result.report.written == [PresetExportField(rowID: "FT-037", name: "Exposure2012", lexical: "+0.37", setting: "Exposure")])
        #expect(result.report.omitted.isEmpty && !result.report.verbatim && result.report.headline == "Exported 1 setting")
        let expected = try XMPPresetWriter.serialize(
            name: "TV Export", group: "TV Group", uuid: try #require(preset.externalUUID), fields: [.init(rowID: "FT-037", value: .scalar("+0.37"))]
        )
        #expect(bytes == expected)
        #expect(!String(decoding: bytes, as: UTF8.self).contains(NativePresetDocument.namespace))
        guard case .ready(_, let fileName, _) = result else { return }
        #expect(fileName == "TV Export.xmp")
        let exported = rig.events.events.compactMap { event -> [String]? in
            if case .exported(_, _, false, _, let written, 0) = event { return written }
            return nil
        }
        #expect(exported == [["FT-037"]])
    }

    @Test("The default export is blocked with the list when settings would be left out; supported-only is explicit and reported")
    func exportBlockedAndSupportedOnly() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        // A native version made by a "newer build": Exposure plus a setting this build does not know.
        let document = try NativePresetDocument(presetUUID: "0123456789ABCDEF0123456789ABCDEF", versionID: PresetVersionID().description, settings: [
            NativePresetSetting(path: "exposure.ev", value: .scalar("+0.20")), NativePresetSetting(path: "future.setting", value: .scalar("7")),
        ])
        let bytes = NativePresetDocumentWriter.encode(document)
        let hash = Vectors.sha256(bytes)
        try rig.storage.writeSource(Data(bytes), hash: hash)
        let manifest = ParsedPresetLibrary(sequence: 1, presets: [ParsedPreset(
            presetID: PresetID().description, name: "TV Newer", group: "", favorite: false, externalUUID: document.presetUUID, createdSequence: 1,
            deletedSequence: nil, currentVersion: document.versionID, versions: [ParsedPresetVersion(
                versionID: document.versionID, ordinal: 1, origin: "native", sourceSHA256: hash.hex, byteLength: Int64(bytes.count),
                typedHash: Vectors.sha256(Array(document.canonicalSettingsText.utf8)).hex, tableVersion: NativePresetFields.tableVersion,
                createdSequence: 1, classifications: []
            )]
        )])
        try rig.storage.replaceManifest(Data(PresetLibraryManifestWriter.encode(manifest)), expecting: nil)
        let library = rig.library()
        let load = try await library.load()
        #expect(load.reclassified == 1)
        let preset = try #require(load.snapshot.visible.first)
        #expect(preset.currentVersion?.classification(for: library.capabilityHash)?.outcome == .partial, "an unknown setting makes it partial")

        let full = try await library.exportPreset(preset.presetID, mode: .full)
        guard case .blocked(let report) = full else {
            Issue.record("the default export was not blocked")
            return
        }
        #expect(report.blocksFullExport && report.written.map(\.rowID) == ["FT-037"])
        #expect(report.omitted == [PresetExportOmission(setting: "future.setting", path: "future.setting", reason: XMPPresetWriter.Phrase.unknownSetting)])
        let supported = try await library.exportPreset(preset.presetID, mode: .supportedOnly)
        let written = try Self.readyBytes(supported)
        #expect(supported.report.mode == .supportedOnly && supported.report.omitted.count == 1 && !supported.report.notes.isEmpty)
        #expect(supported.report.headline == "Exported 1 setting · 1 setting left out")
        let classified = try CRSClassifierCore.classify(bytes: written, context: .presetFile)
        #expect(classified.field("Exposure2012")?.value == .decimal(0.2) && classified.fields.count == 6)
        #expect(rig.events.events.contains { if case .exportBlocked(_, 1) = $0 { return true } else { return false } })
    }

    @Test("Nothing writable: both export modes are blocked (a build without Exposure)")
    func exportNothingWritable() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let created = try await Self.loaded(rig).createPreset(name: "TV Old Build", group: "", settings: try Self.exposure(5))
        let older = try await Self.loaded(rig, DevelopCapabilitySet(operations: []))
        for mode in PresetExportMode.allCases {
            guard case .blocked(let report) = try await older.exportPreset(created.presetID, mode: mode) else {
                Issue.record("\(mode) exported without a writable setting")
                return
            }
            #expect(report.written.isEmpty && report.omitted.map(\.reason) == [XMPPresetWriter.Phrase.noMapping] && !report.notes.isEmpty)
        }
        // The older build also classifies the native preset as partial (deferred), never as applicable.
        let preset = try #require(await older.snapshot().preset(created.presetID))
        let report = try await older.report(for: preset.currentVersionID, destination: nil)
        #expect(report.outcome == .partial && report.applyBlockedReason != nil)
    }

    // MARK: Native round trip (A16)

    @Test("Round trip: export → import into a fresh library → Fully supported, typed fields equal, recipe after apply byte-equal")
    func nativeRoundTrip() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = try await Self.loaded(rig)
        for hundredths in [37, -120, 0, 500, -500, 1] {
            let settings = try Self.exposure(hundredths)
            let created = try await library.createPreset(name: "TV Round \(hundredths)", group: "TV Round Trip", settings: settings)
            let native = try await library.report(for: try #require(created.versionID), destination: nil)
            let bytes = try Self.readyBytes(try await library.exportPreset(created.presetID, mode: .full))
            let file = try rig.file("round-\(hundredths).xmp", bytes)

            let fresh = Rig(sharing: rig, name: "fresh-\(hundredths)")
            let other = try await Self.loaded(fresh)
            let imported = try await PresetLibraryTests.importAll(other, [file])
            #expect(imported.rows.map(\.action) == [.registered])
            let preset = try #require(await other.snapshot().visible.first)
            #expect(preset.name == "TV Round \(hundredths)" && preset.group == "TV Round Trip")
            let back = try await other.report(for: preset.currentVersionID, destination: PresetDestination(cameraModel: "Canon EOS R7"))
            #expect(back.outcome == .fully && back.canApplyFully, "our own export is fully supported by our own import")
            // Typed fields equal: the imported Exposure2012 is the native value in Camera Raw units.
            let document = try CRSClassifierCore.classify(bytes: bytes, context: .presetFile)
            #expect(document.field("Exposure2012")?.value == .decimal(Double(hundredths) / 100))
            #expect(back.delta == native.delta && back.delta == settings && back.appliedRowIDs == native.appliedRowIDs)
            // The recipe after apply is byte-equal.
            let base = try Self.recipe(42)
            let fromImport = try back.delta.applied(to: base).encoded()
            let fromNative = try native.delta.applied(to: base).encoded()
            #expect(fromImport == fromNative)
        }
    }

    @Test("Importing our own export into the same library is recognized by its UUID: Keep Both adds a fully supported \"(2)\"")
    func reimportSameLibrary() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = try await Self.loaded(rig)
        let created = try await library.createPreset(name: "TV Again", group: "", settings: try Self.exposure(-30))
        let file = try rig.file("again.xmp", try Self.readyBytes(try await library.exportPreset(created.presetID, mode: .full)))
        let plan = try await library.prepareImport(of: [file])
        #expect(plan.membersNeedingChoice.count == 1, "the same crs:UUID with other bytes asks first (never a silent overwrite)")
        let report = try await library.commitImport(plan.importID, choices: [plan.membersNeedingChoice[0].index: .keepBoth])
        #expect(report.rows.map(\.action) == [.keptBoth])
        let second = try #require(await library.snapshot().visible.first { $0.name == "TV Again (2)" })
        #expect(second.currentVersion?.origin == .xmpFile)
        #expect(second.currentVersion?.classification(for: library.capabilityHash)?.outcome == .fully)
    }

    @Test("22c: the export of an imported preset updated here is recognized by its new UUID on reimport (the choice), never a silent \"(2)\"")
    func reimportExportOfUpdatedImport() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = try await Self.loaded(rig)
        try await PresetLibraryTests.importAll(library, [PresetLibraryTests.preset("tv-01-exposure-only.xmp")])
        let imported = try #require(await library.snapshot().visible.first)
        _ = try await library.updatePreset(imported.presetID, settings: try Self.exposure(25))
        let bytes = try Self.readyBytes(try await library.exportPreset(imported.presetID, mode: .full))
        let file = try rig.file("updated-export.xmp", bytes)

        // A relaunched instance (nothing read yet) recognizes it from the stored native document.
        let relaunched = try await Self.loaded(rig)
        let fresh = try await relaunched.prepareImport(of: [file])
        #expect(fresh.members.first?.duplicate == .sameExternalUUID(existingName: "TV 01 Exposure Only"))
        await relaunched.cancelImport(fresh.importID)

        let plan = try await library.prepareImport(of: [file])
        #expect(plan.members.first?.duplicate == .sameExternalUUID(existingName: "TV 01 Exposure Only"))
        #expect(plan.membersNeedingChoice.count == 1, "our own export of the modified preset asks first")
        let report = try await library.commitImport(plan.importID, choices: [plan.members[0].index: .replaceAsNewVersion])
        #expect(report.rows.map(\.action) == [.newVersion])
        #expect(report.snapshot.visible.map(\.name) == ["TV 01 Exposure Only"], "no \"TV 01 Exposure Only (2)\"")
        let preset = try #require(report.snapshot.preset(imported.presetID))
        #expect(preset.versions.count == 3 && preset.currentVersion?.origin == .xmpFile)
        #expect(preset.currentVersion?.sourceHash == Vectors.sha256(bytes))
    }

    // MARK: Kills

    @Test("A kill between the source write and the manifest replace (P1) registers nothing; the next load sweeps the source")
    func killAtP1() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let storage = rig.storage
        let seen = LockedBox<(manifest: Data?, sources: [String])?>(nil)
        let barriers = BarrierLog { barrier in
            if barrier == .p1 { seen.set((storage.manifestBytes(), storage.sourceNames())) }
        }
        let library = try await Self.loaded(rig, barriers: barriers)
        _ = try await library.createPreset(name: "TV Kill", group: "", settings: try Self.exposure(10))
        let atP1 = try #require(seen.get())
        #expect(atP1.manifest == nil, "at P1 the manifest is not replaced yet")
        #expect(atP1.sources.count == 1, "at P1 the source is stored")
        // Simulate the kill: put back the manifest as it was at P1 (none) and load again.
        try? FileManager.default.removeItem(at: storage.manifestURL)
        let relaunched = try await Self.loaded(rig)
        #expect(await relaunched.snapshot().visible.isEmpty)
        #expect(storage.sourceNames().isEmpty, "the unnamed source was swept")
    }
}

/// A small lock-protected value for barrier callbacks.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

extension PresetLibraryTests.Rig {
    /// A second library folder in the same scratch folder (a "fresh library" on the same machine).
    init(sharing rig: PresetLibraryTests.Rig, name: String) {
        scratch = rig.scratch
        storage = TestPresetStorage(root: rig.scratch.root.appending(path: name, directoryHint: .isDirectory))
    }
}
