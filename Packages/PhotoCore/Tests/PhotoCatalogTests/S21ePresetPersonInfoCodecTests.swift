import Foundation
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// S21e, "Remove person info" in export presets (the strict codec over the S21d seeds): a preset
/// written before the field existed has no key and removes person info; the key is written only as
/// `false`; a crafted `false` where no keyword is written is kept as stored and refused by validate().
@Suite("S21e export preset codec: Remove person info")
struct S21ePresetPersonInfoCodecTests {
    static func preset(_ seed: ExportPreset, metadata: ExportMetadataSettings) -> ExportPreset {
        ExportPreset(id: seed.id, name: seed.name, group: seed.group, settings: seed.settings.with(metadata: metadata),
                     destination: seed.destination, naming: seed.naming)
    }

    @Test("Presets written before the field read as \"remove person info\" and keep their bytes; the choice round-trips; it is stored only as false")
    func personChoiceInPresets() throws {
        let codec = StrictExportPresetCodec()
        for name in ["01-jpeg-web.json", "02-avif-same-folder.json", "06-png-all-metadata.json"] {
            let bytes = try S21dExportStoreTests.seed(name)
            let preset = try codec.decode(bytes)
            #expect(preset.settings.metadata.removePersonInfo, "\(name): no key means person info is removed")
            #expect(try codec.encode(preset) == bytes, "\(name): the bytes are what they were before the field existed")
        }
        let seed = try codec.decode(try S21dExportStoreTests.seed("06-png-all-metadata.json"))
        #expect(seed.settings.metadata.policy == .allSupported && !seed.settings.metadata.keywords)
        let keywords = seed.settings.metadata.with(keywords: true)
        let on = Self.preset(seed, metadata: keywords)
        let onBytes = try codec.encode(on)
        let onText = String(decoding: onBytes, as: UTF8.self)
        #expect(!onText.contains("removePersonInfo") && onText.contains(#""keywords":true"#))
        #expect(try codec.decode(onBytes) == on)
        let off = Self.preset(seed, metadata: keywords.with(removePersonInfo: false))
        let offBytes = try codec.encode(off)
        #expect(String(decoding: offBytes, as: UTF8.self).contains(#""ratingLabel":true,"removePersonInfo":false}"#))
        let decoded = try codec.decode(offBytes)
        #expect(decoded == off && !decoded.settings.metadata.removePersonInfo && decoded.settings.validationFailure() == nil)
        // "true" is never written, so it is not a second form of the default.
        let explicit = Data(onText.replacingOccurrences(of: #""ratingLabel":true}"#, with: #""ratingLabel":true,"removePersonInfo":true}"#).utf8)
        #expect(explicit != onBytes)
        #expect(caughtPhotoError { _ = try codec.decode(explicit) }?.code == .integrityFailure)
        // A crafted "keep person info" where no keyword is written: decoded as stored, refused before any export.
        let seedText = String(decoding: try codec.encode(seed), as: UTF8.self)
        let crafted = Data(seedText.replacingOccurrences(of: #""ratingLabel":true}"#, with: #""ratingLabel":true,"removePersonInfo":false}"#).utf8)
        let stray = try codec.decode(crafted)
        #expect(!stray.settings.metadata.removePersonInfo && !stray.settings.metadata.keywords)
        #expect(stray.settings.validationFailure()?.code == .invalidInput)
        #expect(stray.settings.normalized().metadata.removePersonInfo, "the panel never holds it")
    }
}
