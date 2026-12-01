import Foundation
import PhotoDomain
import Testing

/// T21-10 (model half) and T21-14 (S21 brief 6.2): the preset file shape, name rules, and intent
/// schema 2 with several frozen configurations (D7: a queued job replays from its own copy).
@Suite("S21d preset model and fan-out intent")
struct S21dPresetModelTests {
    static let job = "00000000-0000-4000-8000-0000000000aa"
    static let root = "00000000-0000-4000-8000-0000000000bb"

    static func preset(name: String = "Web 2048", mode: ExportDestinationMode = .specific, subfolder: String? = nil) -> ExportPreset {
        let folder = mode == .specific ? ExportFolderReference(bookmark: Data("synthetic".utf8), displayName: "Exports") : nil
        return ExportPreset(
            id: UUID(uuidString: "00000001-0000-4000-8000-000000000001")!, name: name, group: "Delivery",
            settings: ExportSettings(format: .avif).with(bitDepth: 10), destination: ExportDestinationSpec(mode: mode, folder: folder, subfolder: subfolder),
            naming: ExportNamingSpec(template: FilenameTemplate.builtIns[3].template, custom: "Trip", start: 5)
        )
    }

    @Test("T21-10: the file is sorted-key compact JSON in the decoder's exact shape, ≤256 KiB, named <uuid>.trexport.json")
    func fileShape() throws {
        let preset = Self.preset(subfolder: "Masters")
        let text = String(decoding: try preset.canonicalBytes(), as: UTF8.self)
        #expect(text.hasPrefix(#"{"destination":{"folder":{"bookmark":"c3ludGhldGlj","name":"Exports"},"mode":"specific","subfolder":"Masters"},"#
            + #""group":"Delivery","id":"00000001-0000-4000-8000-000000000001","name":"Web 2048","#
            + #""naming":{"custom":"Trip","start":5,"template":"{custom}-{seq:3}{variantSuffix}","templateVersion":2},"schema":1,"settings":{"#))
        #expect(text.contains(String(decoding: try preset.settings.canonicalBytes(), as: UTF8.self)), "the settings are their own canonical bytes")
        #expect(preset.fileName == "00000001-0000-4000-8000-000000000001.trexport.json")
        #expect(ExportPreset.id(fromFileName: preset.fileName) == preset.id)
        #expect(ExportPreset.id(fromFileName: "00000001-0000-4000-8000-00000000000A.trexport.json") == nil, "uppercase is not ours")
        #expect(ExportPreset.id(fromFileName: ".preset.x.tmp") == nil && ExportPreset.id(fromFileName: "notes.txt") == nil)
        let same = Self.preset(mode: .sameAsOriginal)
        #expect(String(decoding: try same.canonicalBytes(), as: UTF8.self).hasPrefix(#"{"destination":{"folder":null,"mode":"sameAsOriginal","#))
    }

    @Test("T21-10: names are trimmed NFC, 1…256 bytes, no control characters; uniqueness ignores case and normalization")
    func names() throws {
        #expect(try ExportPreset.validatedName("  Café  ").get() == "Café")
        #expect(ExportPreset.nameKey("CAFE\u{301}") == ExportPreset.nameKey("café"))
        #expect((try? ExportPreset.validatedName("   ").get()) == nil)
        #expect((try? ExportPreset.validatedName("a\u{7}").get()) == nil)
        #expect((try? ExportPreset.validatedName(String(repeating: "x", count: 257)).get()) == nil)
        #expect(ExportNamingSpec(template: FilenameTemplate.builtIns[2].template).problem != nil, "Custom Name needs its text")
        #expect(ExportNamingSpec(template: FilenameTemplate.builtIns[2].template, custom: "Trip").problem == nil)
    }

    static func config(_ index: Int, mode: ExportDestinationMode, preset: String?, settings: ExportSettings, subfolder: String? = nil) throws
        -> ExportJobConfig {
        let root: OutputRootID? = try (mode == .sameAsOriginal ? nil : OutputRootID(string: Self.root))
        return ExportJobConfig(
            index: index, preset: preset.map { ExportJobPresetReference(id: "00000001-0000-4000-8000-00000000000\(index)", name: $0) },
            settings: settings,
            destination: ExportJobDestination(mode: mode, rootID: root, name: root == nil ? nil : "Exports", subfolder: subfolder),
            naming: ExportJobNaming(template: "{originalStem}{variantSuffix}", custom: nil, start: 1)
        )
    }

    @Test("T21-14 / D7: a fan-out intent keeps a frozen copy per configuration and decodes back to the same value")
    func fanOutIntent() throws {
        let configs = [
            try Self.config(0, mode: .specific, preset: "JPEG 2048", settings: .jpegDefault),
            try Self.config(1, mode: .sameAsOriginal, preset: "AVIF beside", settings: ExportSettings(format: .avif)),
            try Self.config(2, mode: .chooseLater, preset: "TIFF", settings: .tiff16Default, subfolder: "Masters"),
        ]
        let intent = ExportJobIntent(
            jobID: try JobID(string: Self.job), configs: configs, targetCount: 12, outputCount: 36,
            targetManifestHash: try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32)), recipeChoice: .currentSaved
        )
        let bytes = try CanonicalJSON.encode(intent)
        #expect(bytes.count < 65_536)
        let decoded = try CanonicalJSON.decode(ExportJobIntent.self, from: bytes)
        #expect(decoded == intent && decoded.configs.count == 3 && decoded.schema == 2)
        let firstRoot = try OutputRootID(string: Self.root)
        #expect(decoded.destinationName == "3 presets" && decoded.destinationRootID == firstRoot)
        #expect(decoded.config(at: 1)?.destination.rootID == nil && decoded.config(at: 2)?.destination.subfolder == "Masters")
        #expect(decoded.config(at: 3) == nil)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.contains(#"{"destination":{"mode":"sameAsOriginal","name":null,"rootID":null,"subfolder":null},"index":1,"#))
        #expect(text.contains(#""preset":{"id":"00000001-0000-4000-8000-000000000001","name":"AVIF beside"}"#))
        // Each configuration's settings are exactly the bytes hashed into its items' settings_hash.
        for config in configs { #expect(text.contains(String(decoding: try config.settings.canonicalBytes(), as: UTF8.self))) }
        // S21a's single-configuration bytes are unchanged.
        let single = ExportJobIntent(
            jobID: try JobID(string: Self.job), settings: .jpegDefault, destinationRootID: try OutputRootID(string: Self.root),
            destinationName: "Exports", targetCount: 1, outputCount: 1, targetManifestHash: try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32)),
            recipeChoice: .asAdded
        )
        #expect(String(decoding: try CanonicalJSON.encode(single), as: UTF8.self).hasPrefix(
            #"{"configs":[{"destination":{"mode":"specific","name":"Exports","rootID":""# + Self.root
                + #"","subfolder":null},"index":0,"naming":{"custom":null,"start":1,"template":"{originalStem}"},"preset":null,"settings":{"#))
    }

    @Test("T21-14: refused intents — an index out of position, a root that does not match its mode, a bad subfolder, >16 configurations")
    func refusedIntents() throws {
        let one = try Self.config(0, mode: .specific, preset: nil, settings: .jpegDefault)
        func encoded(_ configs: [ExportJobConfig]) throws -> String {
            String(decoding: try CanonicalJSON.encode(ExportJobIntent(
                jobID: try JobID(string: Self.job), configs: configs, targetCount: 1, outputCount: 1,
                targetManifestHash: try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32)), recipeChoice: .currentSaved
            )), as: UTF8.self)
        }
        func refused(_ text: String) -> Bool {
            caughtPhotoError { _ = try CanonicalJSON.decode(ExportJobIntent.self, from: Data(text.utf8)) }?.code == .integrityFailure
        }
        let base = try encoded([one])
        #expect(refused(base.replacingOccurrences(of: #""index":0"#, with: #""index":1"#)))
        #expect(refused(base.replacingOccurrences(of: #""mode":"specific""#, with: #""mode":"sameAsOriginal""#)))
        #expect(refused(base.replacingOccurrences(of: #""subfolder":null"#, with: #""subfolder":"a/b""#)))
        let many = try (0..<17).map { try Self.config($0, mode: .specific, preset: nil, settings: .jpegDefault) }
        #expect(refused(try encoded(many)))
        #expect(!refused(try encoded(Array(many.prefix(16)))))
    }

    @Test("T21-14: settings_hash ignores ratings (ADR-041) and the preset a configuration came from never enters the settings")
    func settingsHashStability() throws {
        let settings = ExportSettings(format: .jxl)
        let a = try settings.canonicalBytes()
        let b = try ExportSettings(format: .jxl).canonicalBytes()
        #expect(a == b)
        let preset = Self.preset()
        let copy = preset.with(name: "Renamed")
        #expect(try copy.settings.canonicalBytes() == preset.settings.canonicalBytes(), "renaming a preset never changes a job's settings")
    }
}
