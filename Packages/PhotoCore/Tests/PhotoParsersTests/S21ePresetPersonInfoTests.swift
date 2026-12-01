import Foundation
import PhotoParsers
import Testing

/// S21e, "Remove person info" in the strict export preset decoder: the key `removePersonInfo` of
/// `settings.metadata` is optional and stored only as `false`. A preset without it, which is every
/// preset written before the field existed, removes person info.
@Suite("S21e export preset decoder: the Remove person info key")
struct S21ePresetPersonInfoTests {
    /// The canonical test preset with another `metadata` object.
    static func preset(metadata: String) -> [UInt8] {
        let base = String(decoding: S21dPresetParserTests.preset(), as: UTF8.self)
        let stored = #""metadata":{"excludeLocation":true,"keywords":false,"policy":"copyrightCapture","ratingLabel":false}"#
        precondition(base.contains(stored))
        return Array(base.replacingOccurrences(of: stored, with: #""metadata":"# + metadata).utf8)
    }

    @Test("A preset without the key removes person info; the key is accepted only as false; any other value and any other extra key are refused")
    func removePersonInfoKey() throws {
        let before = try ExportPresetDecoder.decode(S21dPresetParserTests.preset())
        #expect(before.settings.metadata.removePersonInfo, "a preset written before the field existed")
        let keywords = #"{"excludeLocation":false,"keywords":true,"policy":"all","ratingLabel":true}"#
        let on = try ExportPresetDecoder.decode(Self.preset(metadata: keywords))
        #expect(on.settings.metadata.removePersonInfo && on.settings.metadata.keywords, "absent reads as on")
        let kept = #"{"excludeLocation":false,"keywords":true,"policy":"all","ratingLabel":true,"removePersonInfo":false}"#
        let off = try ExportPresetDecoder.decode(Self.preset(metadata: kept))
        #expect(!off.settings.metadata.removePersonInfo && off.settings.metadata.keywords)
        #expect(off.settings.metadata.policy == "all" && off.settings.metadata.ratingLabel && !off.settings.metadata.excludeLocation)
        // One choice, one stored form: "true" is never written, so it is not accepted.
        for value in ["true", "null", "0", #""false""#, "[false]"] {
            let text = #"{"excludeLocation":false,"keywords":true,"policy":"all","ratingLabel":true,"removePersonInfo":"# + value + "}"
            #expect(S21dPresetParserTests.kind { _ = try ExportPresetDecoder.decode(Self.preset(metadata: text)) } == .malformed, "\(value)")
        }
        // The other keys stay exact.
        let extra = #"{"excludeLocation":false,"extra":true,"keywords":true,"policy":"all","ratingLabel":true,"removePersonInfo":false}"#
        #expect(S21dPresetParserTests.kind { _ = try ExportPresetDecoder.decode(Self.preset(metadata: extra)) } == .malformed)
        let missing = #"{"excludeLocation":false,"policy":"all","ratingLabel":true,"removePersonInfo":false}"#
        #expect(S21dPresetParserTests.kind { _ = try ExportPresetDecoder.decode(Self.preset(metadata: missing)) } == .malformed)
        #expect(ExportPresetDecoder.metadataKeys == ["excludeLocation", "keywords", "policy", "ratingLabel"], "the required keys are unchanged")
        #expect(ExportPresetDecoder.removePersonInfoKey == "removePersonInfo")
    }
}
