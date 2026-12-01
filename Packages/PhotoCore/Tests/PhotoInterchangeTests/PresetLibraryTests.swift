import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// S22a A3/A4: the shared preset registry. Idempotent reimport and the same-UUID version choice
/// (CL-20), all-or-nothing packs (CL-21), ADR-054.1 listed files, cleanup on cancel and on every
/// failure, restore of a deleted preset, registry operations, re-classification after a
/// capability change, and the manifest's compare-and-swap. The storage here is a plain-file test
/// double with fault injection; the durable implementation is covered in PhotoFilesTests.
@Suite("S22a preset library registry")
struct PresetLibraryTests {
    struct Rig {
        let scratch: Scratch
        let storage: TestPresetStorage
        let events = EventLog()

        init() throws {
            scratch = try Scratch("library")
            storage = TestPresetStorage(root: scratch.root.appending(path: "DevelopPresets", directoryHint: .isDirectory))
        }

        func library(_ capabilities: DevelopCapabilitySet = .current, barriers: BarrierLog? = nil, maximumFiles: Int = 1_000) -> PresetLibrary {
            let events = self.events
            return PresetLibrary(
                storage: storage, configuration: PresetLibrary.Configuration(capabilities: capabilities, maximumFiles: maximumFiles),
                barriers: barriers, onEvent: { events.record($0) }
            )
        }

        func manifest() throws -> ParsedPresetLibrary? {
            guard let data = storage.manifestBytes() else { return nil }
            return try PresetLibraryManifestParser.parse([UInt8](data))
        }

        /// Writes bytes as a file in the scratch folder (a file the user "chose").
        func file(_ name: String, _ bytes: [UInt8]) throws -> URL {
            let folder = scratch.root.appending(path: "chosen", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            try Data(bytes).write(to: url)
            return url
        }
    }

    static func preset(_ name: String) -> URL { Vectors.url("presets/" + name) }
    static func pack(_ name: String) -> URL { Vectors.url("packs/" + name) }

    @discardableResult
    static func importAll(_ library: PresetLibrary, _ urls: [URL], choices: [Int: PresetDuplicateChoice] = [:]) async throws -> PresetImportReport {
        let plan = try await library.prepareImport(of: urls)
        return try await library.commitImport(plan.importID, choices: choices)
    }

    // MARK: Load and import

    @Test("An absent library loads as empty and writes nothing")
    func emptyLibrary() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let loaded = try await rig.library().load()
        #expect(loaded.snapshot == .empty && loaded.reclassified == 0 && loaded.unreadable.isEmpty)
        #expect(rig.storage.manifestBytes() == nil && rig.storage.count(.replaceManifest) == 0)
    }

    @Test("Importing .xmp files registers them in one manifest replace; the stored sources are the exact bytes under their SHA-256")
    func importFiles() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        let plan = try await library.prepareImport(of: [Self.preset("tv-01-exposure-only.xmp"), Self.preset("tv-02-global-color.xmp")])
        #expect(plan.units.count == 2 && plan.registrableCount == 2 && plan.membersNeedingChoice.isEmpty)
        #expect(plan.members.map(\.status) == [.ready, .ready] && plan.members.map(\.duplicate) == [nil, nil])
        #expect(rig.storage.manifestBytes() == nil && rig.storage.sourceNames().isEmpty, "nothing is registered by the preparation")
        #expect(rig.storage.stagingNames().count == 1)

        let report = try await library.commitImport(plan.importID, choices: [:])
        #expect(report.rows.map(\.action) == [.registered, .registered] && report.changedCount == 2)
        #expect(rig.storage.count(.replaceManifest) == 1, "one manifest replace for the whole import")
        #expect(rig.storage.stagingNames().isEmpty, "staging is removed")
        let visible = report.snapshot.visible
        #expect(visible.map(\.name) == ["TV 01 Exposure Only", "TV 02 Global Color Fields"])
        #expect(visible.allSatisfy { $0.group == "TruongRoom Test Vectors" && !$0.favorite && $0.versions.count == 1 })
        #expect(visible.first?.externalUUID == "0000000000000000000000000000A001")
        #expect(report.snapshot.sequence == 1)
        for (preset, name) in zip(visible, ["tv-01-exposure-only.xmp", "tv-02-global-color.xmp"]) {
            let bytes = try Vectors.bytes("presets/" + name)
            let version = try #require(preset.currentVersion)
            #expect(version.sourceHash == Vectors.sha256(bytes) && version.byteLength == bytes.count && version.origin == .xmpFile)
            #expect(version.tableVersion == CRSFieldTable.version && version.ordinal == 1)
            let stored = try Data(contentsOf: rig.storage.sourcesURL.appending(path: version.sourceHash.hex + ".xmp"))
            #expect([UInt8](stored) == bytes, "the stored source is byte-identical")
            let summary = try #require(version.classification(for: library.capabilityHash))
            #expect(summary.classifiedSequence == 1)
        }
        #expect(visible.first?.currentVersion?.classifications.first?.outcome == .fully)
        // ADR-130: Dehaze applies too (approximate), so every field of the second vector applies.
        #expect(visible.last?.currentVersion?.classifications.first?.outcome != .partial)
        #expect(visible.last?.currentVersion?.classifications.first?.applicable == 31, "INT-3 + ADR-130: every field applies")
        // The manifest on disk is canonical and says the same.
        let parsedManifest = try rig.manifest()
        let manifest = try #require(parsedManifest)
        let onDisk = try #require(rig.storage.manifestBytes())
        #expect(PresetLibraryManifestWriter.encode(manifest) == [UInt8](onDisk))
        #expect(manifest.sequence == 1 && manifest.presets.count == 2)
        // A second library instance (a relaunch) reads the same registry.
        let relaunched = try await rig.library().load()
        #expect(relaunched.snapshot == report.snapshot && relaunched.reclassified == 0)
    }

    @Test("CL-20: a byte-identical reimport changes nothing; the same UUID with other bytes needs a choice and is never a silent overwrite")
    func duplicates() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        try await Self.importAll(library, [Self.preset("tv-01-exposure-only.xmp")])
        let before = try #require(rig.storage.manifestBytes())

        let again = try await library.prepareImport(of: [Self.preset("tv-01-exposure-only.xmp")])
        let firstSnapshot = await library.snapshot()
        let existing = try #require(firstSnapshot.visible.first)
        #expect(again.members.first?.duplicate == .alreadyImported(existing.presetID))
        let repeated = try await library.commitImport(again.importID, choices: [:])
        #expect(repeated.rows.map(\.action) == [.alreadyImported] && repeated.changedCount == 0)
        #expect(rig.storage.manifestBytes() == before && rig.storage.count(.replaceManifest) == 1, "no manifest write for an idempotent reimport")

        // Same crs:UUID, other bytes.
        let revised = try await library.prepareImport(of: [Self.preset("tv-16-exposure-only-revised.xmp")])
        #expect(revised.membersNeedingChoice.count == 1)
        #expect(revised.members.first?.duplicate == .sameExternalUUID(existingName: "TV 01 Exposure Only"))
        await #expect(throws: PhotoError.self) { try await library.commitImport(revised.importID, choices: [:]) }
        #expect(rig.storage.manifestBytes() == before, "a missing choice registers nothing")
        #expect(rig.storage.stagingNames().isEmpty)

        let skipped = try await Self.importAll(library, [Self.preset("tv-16-exposure-only-revised.xmp")], choices: [0: .skip])
        #expect(skipped.rows.map(\.action) == [.skipped] && rig.storage.manifestBytes() == before)

        let replaced = try await Self.importAll(library, [Self.preset("tv-16-exposure-only-revised.xmp")], choices: [0: .replaceAsNewVersion])
        #expect(replaced.rows.map(\.action) == [.newVersion])
        let preset = try #require(replaced.snapshot.visible.first)
        #expect(replaced.snapshot.visible.count == 1 && preset.presetID == existing.presetID && preset.name == "TV 01 Exposure Only")
        #expect(preset.versions.map(\.ordinal) == [1, 2] && preset.currentVersionID == preset.versions.last?.versionID)
        #expect(preset.versions.first?.sourceHash == existing.currentVersion?.sourceHash, "the older version is kept unchanged")
        #expect(rig.storage.sourceNames().count == 2)

        // A third set of bytes with the same UUID, kept as a second preset.
        let revisedText = String(decoding: try Vectors.bytes("presets/tv-16-exposure-only-revised.xmp"), as: UTF8.self)
        let thirdText = revisedText.replacingOccurrences(of: "crs:Exposure2012=\"+0.75\"", with: "crs:Exposure2012=\"+0.85\"")
        #expect(thirdText != revisedText)
        let third = try rig.file("tv-third.xmp", Array(thirdText.utf8))
        let both = try await Self.importAll(library, [third], choices: [0: .keepBoth])
        #expect(both.rows.map(\.action) == [.keptBoth] && both.snapshot.visible.count == 2)
        // The same name in the same group with another UUID: kept as "Name (2)", and said so.
        let sameName = try await Self.importAll(library, [Self.preset("tv-18-same-name-other-uuid.xmp")])
        #expect(sameName.rows.first?.action == .registered && sameName.rows.first?.name == "TV 01 Exposure Only (2)")
        #expect(sameName.rows.first?.reason.isEmpty == false)
        #expect(sameName.snapshot.visible.map(\.name).sorted() == ["TV 01 Exposure Only", "TV 01 Exposure Only (2)", "TV 01 Exposure Only Revised"])
    }

    @Test("The same bytes twice in one import register once; the same UUID twice in one import needs a choice")
    func duplicatesWithinOneImport() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        let copy = try rig.file("copy.xmp", try Vectors.bytes("presets/tv-01-exposure-only.xmp"))
        let plan = try await library.prepareImport(of: [Self.preset("tv-01-exposure-only.xmp"), copy, Self.preset("tv-16-exposure-only-revised.xmp")])
        #expect(plan.members.map(\.duplicate) == [nil, .repeatedInImport, .sameExternalUUID(existingName: "TV 01 Exposure Only")])
        let report = try await library.commitImport(plan.importID, choices: [2: .replaceAsNewVersion])
        #expect(report.rows.map(\.action) == [.registered, .alreadyImported, .newVersion])
        #expect(report.snapshot.visible.count == 1 && report.snapshot.visible.first?.versions.count == 2)
    }

    // MARK: Review B1 finding 22 (S22a/S22c edge cases)

    /// tv-01 imported, then tv-16 (its UUID, other bytes) as version 2, current.
    static func revisedTwice(_ rig: Rig) async throws -> (PresetLibrary, PresetRecord) {
        let library = rig.library()
        _ = try await library.load()
        try await importAll(library, [preset("tv-01-exposure-only.xmp")])
        try await importAll(library, [preset("tv-16-exposure-only-revised.xmp")], choices: [0: .replaceAsNewVersion])
        let revised = try #require(await library.snapshot().visible.first)
        #expect(revised.versions.count == 2 && revised.currentVersionID == revised.versions[1].versionID)
        return (library, revised)
    }

    @Test("22a: an earlier version's bytes ask the same-UUID choice; Replace makes that version current again, stored once")
    func earlierVersionReimport() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let (library, revised) = try await Self.revisedTwice(rig)
        let before = try #require(rig.storage.manifestBytes())
        let sourcesBefore = rig.storage.sourceNames()

        let plan = try await library.prepareImport(of: [Self.preset("tv-01-exposure-only.xmp")])
        #expect(plan.members.first?.duplicate == .earlierVersion(existingName: "TV 01 Exposure Only"))
        #expect(plan.membersNeedingChoice.count == 1, "an earlier version's file is not 'already imported': it asks first")
        // ADR-121 item 5: Keep Both cannot be performed for it, so it is not offered.
        #expect(plan.members.first?.offeredChoices == [.replaceAsNewVersion, .skip])
        #expect(PresetDuplicate.sameExternalUUID(existingName: "x").offeredChoices == PresetDuplicateChoice.allCases)
        #expect(PresetDuplicate.sameNameInGroup.offeredChoices.isEmpty && PresetDuplicate.repeatedInImport.offeredChoices.isEmpty)
        await #expect(throws: PhotoError.self) { try await library.commitImport(plan.importID, choices: [:]) }
        #expect(rig.storage.manifestBytes() == before, "a missing choice changes nothing")

        let skipped = try await Self.importAll(library, [Self.preset("tv-01-exposure-only.xmp")], choices: [0: .skip])
        #expect(skipped.rows.map(\.action) == [.skipped] && rig.storage.manifestBytes() == before)
        let both = try await Self.importAll(library, [Self.preset("tv-01-exposure-only.xmp")], choices: [0: .keepBoth])
        #expect(both.rows.map(\.action) == [.skipped] && both.rows.first?.reason.contains("Keep Both is not possible") == true,
                "a caller that passes the choice anyway (it is not offered) gets the file skipped")
        #expect(rig.storage.manifestBytes() == before, "one stored source never belongs to two presets")

        let replaced = try await Self.importAll(library, [Self.preset("tv-01-exposure-only.xmp")], choices: [0: .replaceAsNewVersion])
        #expect(replaced.rows.map(\.action) == [.newVersion] && replaced.changedCount == 1)
        let preset = try #require(replaced.snapshot.visible.first)
        #expect(replaced.snapshot.visible.count == 1 && preset.presetID == revised.presetID && preset.name == "TV 01 Exposure Only")
        #expect(preset.versions.map(\.versionID) == revised.versions.map(\.versionID), "no version is added or dropped")
        #expect(preset.currentVersionID == revised.versions[0].versionID, "the file's version is current again")
        let fileBytes = try Vectors.bytes("presets/tv-01-exposure-only.xmp")
        #expect(preset.currentVersion?.sourceHash == Vectors.sha256(fileBytes))
        #expect(preset.currentVersion?.classification(for: library.capabilityHash) != nil, "classified for this build")
        #expect(rig.storage.sourceNames() == sourcesBefore, "nothing is written but the manifest")
        let relaunched = try await rig.library().load()
        #expect(relaunched.snapshot == replaced.snapshot && relaunched.reclassified == 0, "the strict parser reads it back unchanged")

        // Now the file holds the current version: already imported, nothing to ask.
        let again = try await library.prepareImport(of: [Self.preset("tv-01-exposure-only.xmp")])
        #expect(again.members.first?.duplicate == .alreadyImported(preset.presetID) && again.membersNeedingChoice.isEmpty)
        await library.cancelImport(again.importID)
    }

    @Test("22a: one import holding an earlier and the current version's files: Replace on the first, the second is already imported")
    func earlierAndCurrentVersionInOneImport() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let (library, revised) = try await Self.revisedTwice(rig)
        let plan = try await library.prepareImport(of: [Self.preset("tv-01-exposure-only.xmp"), Self.preset("tv-16-exposure-only-revised.xmp")])
        #expect(plan.members.map(\.duplicate) == [.earlierVersion(existingName: "TV 01 Exposure Only"), .alreadyImported(revised.presetID)])
        #expect(plan.membersNeedingChoice.map(\.index) == [plan.members[0].index])
        // The commit never fails for a choice the plan did not ask (the second file stopped being current meanwhile).
        let report = try await library.commitImport(plan.importID, choices: [plan.members[0].index: .replaceAsNewVersion])
        #expect(report.rows.map(\.action) == [.newVersion, .alreadyImported])
        #expect(report.snapshot.visible.first?.currentVersionID == revised.versions[0].versionID)
    }

    @Test("22a: restoring a deleted preset makes the file's version current and renames it when a live preset of its group has its name")
    func restoreAtTheFilesVersion() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let (library, original) = try await Self.revisedTwice(rig)
        _ = try await library.delete(original.presetID)
        // Another preset now holds the name in the same group.
        let other = try await Self.importAll(library, [Self.preset("tv-18-same-name-other-uuid.xmp")])
        #expect(other.rows.first?.action == .registered && other.rows.first?.name == "TV 01 Exposure Only")

        let plan = try await library.prepareImport(of: [Self.preset("tv-01-exposure-only.xmp")])
        #expect(plan.members.first?.duplicate == .restoresDeleted(original.presetID) && plan.membersNeedingChoice.isEmpty)
        let restored = try await library.commitImport(plan.importID, choices: [:])
        #expect(restored.rows.map(\.action) == [.restored])
        #expect(restored.rows.first?.name == "TV 01 Exposure Only (2)")
        #expect(restored.rows.first?.reason.contains("restored at the version in this file") == true)
        let back = try #require(restored.snapshot.visible.first { $0.presetID == original.presetID })
        #expect(back.currentVersionID == original.versions[0].versionID, "the version in the file, not the later one")
        #expect(back.versions.count == 2, "the later version is kept")
        #expect(back.name == "TV 01 Exposure Only (2)")
        let names = restored.snapshot.visible.filter { $0.group.lowercased() == back.group.lowercased() }.map { $0.name.lowercased() }
        #expect(names.count == 2 && Set(names).count == names.count, "no two live presets of a group share a name")
        let relaunched = try await rig.library().load()
        #expect(relaunched.snapshot == restored.snapshot && relaunched.reclassified == 0)
    }

    @Test("22b: a pack with a deleted preset's file and another file of its UUID: the plan asks the choice, the commit honours it")
    func restoreAndSameUUIDInOnePack() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        try await Self.importAll(library, [Self.preset("tv-01-exposure-only.xmp")])
        let original = try #require(await library.snapshot().visible.first)
        _ = try await library.delete(original.presetID)
        let deletedBytes = try Vectors.bytes("presets/tv-01-exposure-only.xmp")
        let sameUUIDBytes = try Vectors.bytes("presets/tv-16-exposure-only-revised.xmp")
        let pack = try rig.file("restore-and-revised.zip", Self.storedZip([
            (name: "Pack/tv-01-exposure-only.xmp", bytes: deletedBytes), (name: "Pack/tv-16-exposure-only-revised.xmp", bytes: sameUUIDBytes),
        ]))

        let plan = try await library.prepareImport(of: [pack])
        #expect(plan.units.first?.rejection == nil && plan.registrableCount == 2)
        #expect(plan.members.map(\.duplicate) == [.restoresDeleted(original.presetID), .sameExternalUUID(existingName: "TV 01 Exposure Only")])
        let asked = plan.membersNeedingChoice.map(\.index)
        #expect(asked == [plan.members[1].index], "the plan asks for the member the commit will need a choice for")
        var choices: [Int: PresetDuplicateChoice] = [:]
        for index in asked { choices[index] = .replaceAsNewVersion }
        let report = try await library.commitImport(plan.importID, choices: choices)
        #expect(report.rows.map(\.action) == [.restored, .newVersion])
        let preset = try #require(report.snapshot.visible.first)
        #expect(report.snapshot.visible.count == 1 && preset.presetID == original.presetID && preset.versions.count == 2)
        #expect(preset.currentVersionID == preset.versions[1].versionID)
        #expect(rig.storage.stagingNames().isEmpty)
    }

    /// A ZIP archive of stored (uncompressed) regular files (the hosted S22a test's writer).
    static func storedZip(_ entries: [(name: String, bytes: [UInt8])]) -> [UInt8] {
        func crc32(_ data: [UInt8]) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in data {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xEDB8_8320 : 0) }
            }
            return ~crc
        }
        func put16(_ value: Int, _ bytes: inout [UInt8]) {
            bytes.append(UInt8(value & 0xFF))
            bytes.append(UInt8((value >> 8) & 0xFF))
        }
        func put32(_ value: UInt32, _ bytes: inout [UInt8]) {
            for shift in [UInt32(0), 8, 16, 24] { bytes.append(UInt8((value >> shift) & 0xFF)) }
        }
        var body: [UInt8] = []
        var central: [UInt8] = []
        for entry in entries {
            let name = Array(entry.name.utf8)
            let offset = UInt32(body.count)
            // Flags (UTF-8 names), method 0 (stored), time, date (1980-01-01), CRC-32, sizes, name and extra lengths.
            var shared: [UInt8] = []
            put16(0x0800, &shared)
            put16(0, &shared)
            put16(0, &shared)
            put16(0x21, &shared)
            put32(crc32(entry.bytes), &shared)
            put32(UInt32(entry.bytes.count), &shared)
            put32(UInt32(entry.bytes.count), &shared)
            put16(name.count, &shared)
            put16(0, &shared)
            body.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
            put16(20, &body)
            body.append(contentsOf: shared)
            body.append(contentsOf: name)
            body.append(contentsOf: entry.bytes)
            central.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
            put16(20, &central) // made by: FAT attributes, so a name without a trailing slash is a regular file
            put16(20, &central)
            central.append(contentsOf: shared)
            put16(0, &central) // comment length
            put16(0, &central) // disk number
            put16(0, &central) // internal attributes
            put32(0, &central) // external attributes
            put32(offset, &central)
            central.append(contentsOf: name)
        }
        var end: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        put16(0, &end)
        put16(0, &end)
        put16(entries.count, &end)
        put16(entries.count, &end)
        put32(UInt32(central.count), &end)
        put32(UInt32(body.count), &end)
        put16(0, &end)
        return body + central + end
    }

    // MARK: Packs

    @Test("A valid pack registers every develop preset in one manifest replace (origin zipPack)")
    func validPack() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        let report = try await Self.importAll(library, [Self.pack("zip-01-valid-nested.zip")])
        #expect(report.rows.map(\.action) == [.registered, .registered, .registered])
        #expect(report.rows.map(\.fileName) == [
            "Test Vectors/tv-01-exposure-only.xmp", "Test Vectors/More/tv-02-global-color.xmp",
            "Test Vectors/More/Deep/tv-05-adaptive-with-global.xmp",
        ])
        #expect(report.snapshot.visible.allSatisfy { $0.currentVersion?.origin == .zipPack })
        // ADR-130: tv-02 is fully applicable (Dehaze applies, approximate).
        #expect(report.snapshot.visible.map { $0.currentVersion?.classifications.first?.outcome } == [.fully, .fully, .needsAdaptive])
        #expect(rig.storage.count(.replaceManifest) == 1 && rig.storage.sourceNames().count == 3 && rig.storage.stagingNames().isEmpty)
    }

    @Test("CL-21: one damaged or unsafe member rejects the whole pack; nothing from it is registered, written or left in staging")
    func packAllOrNothing() async throws {
        for name in ["pack-one-invalid-member.zip", "pack-one-doctype-member.zip"] {
            let rig = try Rig()
            defer { rig.scratch.remove() }
            let library = rig.library()
            _ = try await library.load()
            let plan = try await library.prepareImport(of: [Self.pack(name)])
            #expect(plan.units.first?.rejection?.hasPrefix("pack rejected: member") == true, "\(name): \(String(describing: plan.units.first?.rejection))")
            #expect(plan.registrableCount == 0)
            let report = try await library.commitImport(plan.importID, choices: [:])
            #expect(report.count(.rejected) == 1 && report.count(.packRejected) == report.rows.count - 1 && report.changedCount == 0, "\(name)")
            #expect(report.snapshot == .empty && rig.storage.manifestBytes() == nil && rig.storage.sourceNames().isEmpty, "\(name)")
            #expect(rig.storage.count(.replaceManifest) == 0 && rig.storage.count(.writeSource) == 0 && rig.storage.stagingNames().isEmpty, "\(name)")
        }
    }

    @Test("A rejected pack and good files in one import: the files register, the pack does not")
    func rejectedPackBesideGoodFiles() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        let report = try await Self.importAll(library, [
            Self.pack("pack-one-invalid-member.zip"), Self.preset("tv-03-global-monochrome.xmp"), Self.pack("zip-02-traversal.zip"),
        ])
        #expect(report.snapshot.visible.map(\.name) == ["TV 03 Global Monochrome Fields"])
        #expect(report.count(.registered) == 1 && report.count(.rejected) == 2 && report.count(.packRejected) == 2)
        #expect(report.rows.last?.reason.hasPrefix("pack rejected: ") == true)
        #expect(rig.storage.sourceNames().count == 1 && rig.storage.stagingNames().isEmpty)
    }

    @Test("ADR-054.1: a pack with other files registers its develop presets and lists the rest")
    func packWithOtherFiles() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        let report = try await Self.importAll(library, [Self.pack("pack-with-other-files.zip")])
        #expect(report.snapshot.visible.map(\.name) == ["TV 01 Exposure Only", "TV 05 Adaptive With Global"])
        #expect(report.count(.registered) == 2 && report.count(.listedOnly) == 4)
        let listed = report.rows.filter { $0.action == .listedOnly }
        #expect(listed.map(\.fileName) == ["Pack/tv-11-look.xmp", "Pack/readme.txt", "Pack/.DS_Store", "__MACOSX/Pack/._tv-01-exposure-only.xmp"])
        #expect(listed.allSatisfy { !$0.reason.isEmpty && $0.presetID == nil })
    }

    @Test("Every ZIP violation rejects its pack with the ingress reason; nothing is registered or left behind")
    func unsafePacks() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        let names = try Vectors.section("packs").filter { ($0.value["verdict"] as? String)?.hasPrefix("reject:") == true }.keys.sorted()
        #expect(names.count == 16)
        let report = try await Self.importAll(library, names.map(Self.pack))
        #expect(report.rows.count == 16 && report.rows.allSatisfy { $0.action == .rejected && $0.reason.hasPrefix("pack rejected: ") })
        #expect(report.snapshot == .empty && rig.storage.manifestBytes() == nil && rig.storage.sourceNames().isEmpty && rig.storage.stagingNames().isEmpty)
    }

    @Test("Files that are not develop presets are listed; unusable presets are unsupported; damaged files are rejected; none is registered")
    func nothingToRegister() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        let text = try rig.file("notes.txt", Array("TruongRoom test vector".utf8))
        let empty = try rig.file("empty.xmp", [])
        let report = try await Self.importAll(library, [
            Self.preset("tv-10-process-2010.xmp"), Self.preset("tv-11-look.xmp"), Self.preset("tv-12-no-preset-type.xmp"),
            Self.preset("tv-13-rgb-tables.xmp"), Vectors.url("hostile/h-06-truncated.xmp"), Vectors.url("hostile/h-01-doctype.xmp"),
            Vectors.url("hostile/h-10-out-of-range.xmp"), text, empty,
        ])
        #expect(report.rows.map(\.action) == [.unsupported, .listedOnly, .listedOnly, .unsupported, .rejected, .rejected, .rejected, .rejected, .rejected])
        #expect(report.rows.allSatisfy { !$0.reason.isEmpty })
        #expect(report.rows[7].reason == "not an .xmp file or a .zip pack" && report.rows[8].reason == "the file is empty")
        #expect(report.snapshot == .empty && rig.storage.manifestBytes() == nil && rig.storage.stagingNames().isEmpty)
    }

    @Test("More files than the import bound: the extra ones are rejected, the rest import")
    func fileBound() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library(maximumFiles: 2)
        _ = try await library.load()
        let report = try await Self.importAll(library, [
            Self.preset("tv-01-exposure-only.xmp"), Self.preset("tv-02-global-color.xmp"), Self.preset("tv-03-global-monochrome.xmp"),
        ])
        #expect(report.rows.map(\.action) == [.registered, .registered, .rejected])
        #expect(report.rows.last?.reason == "more than 2 files in one import")
    }

    // MARK: Cleanup and failures

    @Test("Cancel removes the staging folder and forgets the plan; a commit after it is refused")
    func cancel() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        let plan = try await library.prepareImport(of: [Self.pack("zip-01-valid-nested.zip")])
        #expect(rig.storage.stagingNames().count == 1)
        await library.cancelImport(plan.importID)
        #expect(rig.storage.stagingNames().isEmpty && rig.storage.manifestBytes() == nil)
        await #expect(throws: PhotoError.self) { try await library.commitImport(plan.importID, choices: [:]) }
    }

    @Test("A failed source write or manifest replace registers nothing, removes staging and leaves the library as it was")
    func failures() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        try await Self.importAll(library, [Self.preset("tv-01-exposure-only.xmp")])
        let before = try #require(rig.storage.manifestBytes())
        let snapshot = await library.snapshot()

        rig.storage.fail(.writeSource, with: .diskFull)
        do {
            try await Self.importAll(library, [Self.pack("zip-01-valid-nested.zip")])
            Issue.record("the import succeeded although the disk is full")
        } catch let error as PhotoError {
            #expect(error.code == .diskFull)
        }
        #expect(rig.storage.manifestBytes() == before && rig.storage.stagingNames().isEmpty)
        let afterSourceFailure = await library.snapshot()
        #expect(afterSourceFailure == snapshot)
        rig.storage.fail(.writeSource, with: nil)

        // The sources are written and flushed, then the manifest replace fails: as after a kill at P1.
        rig.storage.fail(.replaceManifest, with: .ioFailure)
        do {
            try await Self.importAll(library, [Self.pack("zip-01-valid-nested.zip")])
            Issue.record("the import succeeded although the manifest could not be replaced")
        } catch let error as PhotoError {
            #expect(error.code == .ioFailure)
        }
        #expect(rig.storage.manifestBytes() == before && rig.storage.stagingNames().isEmpty)
        let afterManifestFailure = await library.snapshot()
        #expect(afterManifestFailure == snapshot, "the in-memory library changes only after the replace succeeded")
        #expect(rig.storage.sourceNames().count == 3, "unreferenced sources stay until the next load")
        rig.storage.fail(.replaceManifest, with: nil)

        // The next launch sweeps what no manifest entry names, and the library is what it was.
        let relaunched = try await rig.library().load()
        #expect(relaunched.snapshot == snapshot && relaunched.sweep.removedSources == 2)
        #expect(rig.storage.sourceNames().count == 1)
        #expect(rig.events.events.contains { if case .importFailed = $0 { return true } else { return false } })
    }

    @Test("Barriers: at P1 every source is on disk and the manifest is still the old one; at P2 the manifest is the new one")
    func barriers() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let storage = rig.storage
        let observed = EventLog()
        let barriers = BarrierLog { barrier in
            let manifest = storage.manifestBytes().flatMap { try? PresetLibraryManifestParser.parse([UInt8]($0)) }
            observed.record(.loaded(
                sequence: manifest?.sequence ?? -1, presets: manifest?.presets.count ?? -1, reclassified: barrier == .p1 ? 1 : 2,
                sweptSources: storage.sourceNames().count, sweptStaging: storage.stagingNames().count
            ))
        }
        let library = rig.library(barriers: barriers)
        _ = try await library.load()
        try await Self.importAll(library, [Self.pack("zip-01-valid-nested.zip")])
        #expect(barriers.reached == [.p1, .p2])
        // P1: no manifest yet (-1), three sources written, staging still present.
        #expect(observed.events.first == .loaded(sequence: -1, presets: -1, reclassified: 1, sweptSources: 3, sweptStaging: 1))
        // P2: the manifest names all three.
        #expect(observed.events.last == .loaded(sequence: 1, presets: 3, reclassified: 2, sweptSources: 3, sweptStaging: 1))
        // An idempotent reimport reaches no barrier (nothing is written).
        try await Self.importAll(library, [Self.pack("zip-01-valid-nested.zip")])
        #expect(barriers.reached == [.p1, .p2])
    }

    @Test("Leftovers of a killed import (a staging folder, unreferenced sources) are swept at load")
    func sweepAtLoad() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let first = rig.library()
        _ = try await first.load()
        _ = try await first.prepareImport(of: [Self.pack("zip-01-valid-nested.zip")])
        #expect(rig.storage.stagingNames().count == 1)
        // The process "dies" here: a new instance loads the same folder.
        let loaded = try await rig.library().load()
        #expect(loaded.sweep.removedStagingFolders == 1 && rig.storage.stagingNames().isEmpty && loaded.snapshot == .empty)
    }

    @Test("Two instances on one library: the second writer is refused with staleGeneration and nothing is overwritten")
    func compareAndSwap() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let first = rig.library(), second = rig.library()
        _ = try await first.load()
        _ = try await second.load()
        try await Self.importAll(first, [Self.preset("tv-01-exposure-only.xmp")])
        let after = try #require(rig.storage.manifestBytes())
        do {
            try await Self.importAll(second, [Self.preset("tv-02-global-color.xmp")])
            Issue.record("the stale instance replaced the manifest")
        } catch let error as PhotoError {
            #expect(error.code == .staleGeneration)
        }
        #expect(rig.storage.manifestBytes() == after)
        _ = try await second.load()
        let report = try await Self.importAll(second, [Self.preset("tv-02-global-color.xmp")])
        #expect(report.snapshot.visible.count == 2)
    }

    @Test("A damaged or newer manifest is never overwritten: load fails with a typed error and the file stays byte-identical")
    func damagedManifest() async throws {
        for (bytes, code) in [(Array("{ not json".utf8), PhotoErrorCode.integrityFailure),
                              (Array("{\"format\":\"app.truongroom.develop-presets\",\"formatVersion\":2,\"presets\":[],\"sequence\":0}".utf8), .unsupportedFormat)] {
            let rig = try Rig()
            defer { rig.scratch.remove() }
            try FileManager.default.createDirectory(at: rig.storage.root, withIntermediateDirectories: true)
            try Data(bytes).write(to: rig.storage.manifestURL)
            let library = rig.library()
            do {
                _ = try await library.load()
                Issue.record("a damaged manifest loaded")
            } catch let error as PhotoError {
                #expect(error.code == code)
            }
            #expect(rig.storage.manifestBytes() == Data(bytes) && rig.storage.count(.replaceManifest) == 0)
            await #expect(throws: PhotoError.self) { try await library.prepareImport(of: [Self.preset("tv-01-exposure-only.xmp")]) }
        }
    }

    // MARK: Registry operations

    @Test("Rename, group, favorite and delete are single manifest replaces; a deleted preset keeps its bytes and comes back on reimport")
    func registryOperations() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        try await Self.importAll(library, [Self.preset("tv-01-exposure-only.xmp")])
        let imported = await library.snapshot()
        let preset = try #require(imported.visible.first)

        var snapshot = try await library.rename(preset.presetID, to: "  Renamed \u{7}Vector  ")
        #expect(snapshot.visible.first?.name == "Renamed  Vector" && snapshot.sequence == 2)
        #expect(snapshot.visible.first?.versions == preset.versions, "a rename never touches a version")
        snapshot = try await library.rename(preset.presetID, to: "Renamed  Vector")
        #expect(snapshot.sequence == 2, "the same name changes nothing")
        await #expect(throws: PhotoError.self) { try await library.rename(preset.presetID, to: "   ") }
        snapshot = try await library.setFavorite(preset.presetID, true)
        #expect(snapshot.visible.first?.favorite == true && snapshot.sequence == 3)
        snapshot = try await library.setGroup(preset.presetID, to: "Other Group")
        #expect(snapshot.visible.first?.group == "Other Group" && snapshot.sequence == 4)

        snapshot = try await library.delete(preset.presetID)
        #expect(snapshot.visible.isEmpty && snapshot.presets.first?.deletedSequence == 5 && snapshot.sequence == 5)
        #expect(rig.storage.sourceNames().count == 1, "the bytes stay for history provenance")
        await #expect(throws: PhotoError.self) { try await library.rename(preset.presetID, to: "Gone") }
        let deletedReport = try await library.report(for: preset.currentVersionID, destination: nil)
        #expect(deletedReport.outcome == .fully, "its report is still readable")

        let again = try await library.prepareImport(of: [Self.preset("tv-01-exposure-only.xmp")])
        #expect(again.members.first?.duplicate == .restoresDeleted(preset.presetID))
        let restored = try await library.commitImport(again.importID, choices: [:])
        #expect(restored.rows.map(\.action) == [.restored] && restored.snapshot.visible.first?.presetID == preset.presetID)
        #expect(restored.snapshot.visible.first?.name == "Renamed  Vector" && restored.snapshot.visible.first?.favorite == true)
        let kinds = rig.events.events.compactMap { event -> String? in
            if case .changed(let kind, _, _) = event { return kind }
            return nil
        }
        #expect(kinds == ["rename", "favorite", "group", "delete"])
    }

    // MARK: Reports and re-classification

    @Test("A version's report is recomputed from its stored bytes; missing or changed bytes are typed errors, never a guess")
    func reports() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        try await Self.importAll(library, [Self.preset("tv-02-global-color.xmp"), Self.preset("tv-19-camera-restriction.xmp")])
        let presets = await library.snapshot().visible
        let color = try #require(presets.first), restricted = try #require(presets.last)
        let report = try await library.report(for: color.currentVersionID, destination: nil)
        let document = try Vectors.document("presets/tv-02-global-color.xmp")
        #expect(report == PresetCompatibility.evaluate(document, capabilities: .current, destination: nil))
        #expect(report.summary(classifiedSequence: 1) == color.currentVersion?.classifications.first)
        let other = try await library.report(for: restricted.currentVersionID, destination: PresetDestination(cameraModel: "Canon EOS R10"))
        #expect(other.destinationBlock != nil)
        let same = try await library.report(for: restricted.currentVersionID, destination: PresetDestination(cameraModel: "Canon EOS R7"))
        #expect(same.destinationBlock == nil)
        await #expect(throws: PhotoError.self) { try await library.report(for: PresetVersionID(), destination: nil) }

        // The stored file is changed behind the library's back, then removed.
        let stored = rig.storage.sourcesURL.appending(path: (color.currentVersion?.sourceHash.hex ?? "") + ".xmp")
        var bytes = [UInt8](try Data(contentsOf: stored))
        bytes[bytes.count / 2] ^= 0x01
        try Data(bytes).write(to: stored)
        let fresh = rig.library()
        let loaded = try await fresh.load()
        #expect(loaded.unreadable.isEmpty, "this build already has a classification; the bytes are read on demand")
        do {
            _ = try await fresh.report(for: color.currentVersionID, destination: nil)
            Issue.record("a changed source produced a report")
        } catch let error as PhotoError {
            #expect(error.code == .integrityFailure)
        }
        try FileManager.default.removeItem(at: stored)
        do {
            _ = try await fresh.report(for: color.currentVersionID, destination: nil)
            Issue.record("a missing source produced a report")
        } catch let error as PhotoError {
            #expect(error.code == .sourceUnavailable)
        }
    }

    @Test("A build with another capability set classifies stored presets again from the unchanged bytes and keeps the earlier result (at most four)")
    func reclassification() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        try await Self.importAll(library, [Self.preset("tv-01-exposure-only.xmp"), Self.preset("tv-02-global-color.xmp")])
        let sourcesBefore = rig.storage.sourceNames()

        let without = DevelopCapabilitySet(operations: [])
        let other = rig.library(without)
        let loaded = try await other.load()
        #expect(loaded.reclassified == 2 && loaded.snapshot.sequence == 2)
        for preset in loaded.snapshot.visible {
            let version = try #require(preset.currentVersion)
            #expect(version.classifications.count == 2)
            #expect(version.classification(for: library.capabilityHash) != nil, "the earlier result is kept")
            let now = try #require(version.classification(for: other.capabilityHash))
            #expect(now.outcome == .partial && now.applicable == 0 && now.classifiedSequence == 2)
        }
        #expect(rig.storage.sourceNames() == sourcesBefore, "stored bytes never change")
        let secondLoad = try await rig.library(without).load()
        #expect(secondLoad.reclassified == 0, "the result is recorded once")
        let firstBuildAgain = try await rig.library().load()
        #expect(firstBuildAgain.reclassified == 0, "the first build still finds its own result")

        // Four more capability sets: only the four newest results remain per version.
        for index in 0..<4 {
            let set = DevelopCapabilitySet(operations: [DevelopCapability(operation: "exposure", version: 2 + index)])
            let loadedAgain = try await rig.library(set).load()
            #expect(loadedAgain.reclassified == 2)
        }
        let parsedFinal = try rig.manifest()
        let final = try #require(parsedFinal)
        #expect(final.presets.allSatisfy { $0.versions[0].classifications.count == 4 })
        let dropped = try await rig.library().load()
        #expect(dropped.reclassified == 2, "the oldest result was dropped, so the first build classifies again")

        // A preset whose source is gone is listed as unreadable, not classified by guess.
        try FileManager.default.removeItem(at: rig.storage.sourcesURL.appending(path: sourcesBefore[0]))
        let missing = try await rig.library(DevelopCapabilitySet(operations: [DevelopCapability(operation: "exposure", version: 9)])).load()
        #expect(missing.unreadable.count == 1 && missing.reclassified == 1)
    }

    // MARK: Report text

    @Test("The import report's CSV names files, never paths; cells with commas or quotes are quoted; formula-like names are neutralized")
    func csv() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        let tricky = String(decoding: try Vectors.bytes("presets/tv-01-exposure-only.xmp"), as: UTF8.self)
            .replacingOccurrences(of: "TV 01 Exposure Only", with: "=SUM(1,2) &quot;quoted&quot;")
            .replacingOccurrences(of: "0000000000000000000000000000A001", with: "0000000000000000000000000000A0FF")
        let trickyFile = try rig.file("tricky, name.xmp", Array(tricky.utf8))
        let report = try await Self.importAll(library, [trickyFile, Self.pack("pack-with-other-files.zip")])
        let csv = report.csv
        let lines = csv.components(separatedBy: "\r\n")
        #expect(lines.first == PresetImportReport.csvHeader.joined(separator: ","))
        #expect(lines.count == report.rows.count + 2 && lines.last == "", "one line per row, CRLF line ends")
        #expect(lines[1].hasPrefix("\"tricky, name.xmp\",,\"'=SUM(1,2) \"\"quoted\"\"\",TruongRoom Test Vectors,registered,fully,1,1,0,0,0,0,0,"), "\(lines[1])")
        #expect(!csv.contains(rig.scratch.root.path(percentEncoded: false)) && !csv.contains("/Users/") && !csv.contains("/var/"))
        #expect(lines.contains { $0.hasPrefix("Pack/readme.txt,pack-with-other-files.zip,,,listedOnly,") })
        #expect(report.headline == "Imported 3 presets · 4 not develop presets")
    }

    @Test("Library events carry opaque IDs, hashes and counts only (no names, no paths)")
    func eventsArePrivate() async throws {
        let rig = try Rig()
        defer { rig.scratch.remove() }
        let library = rig.library()
        _ = try await library.load()
        try await Self.importAll(library, [Self.preset("tv-01-exposure-only.xmp")])
        let text = rig.events.events.map { "\($0)" }.joined(separator: "\n")
        #expect(!text.contains("TV 01") && !text.contains("tv-01") && !text.contains(rig.scratch.root.lastPathComponent))
        #expect(rig.events.events.count == 4, "loaded, importPrepared, sourcesWritten, importCommitted: \(text)")
    }
}
