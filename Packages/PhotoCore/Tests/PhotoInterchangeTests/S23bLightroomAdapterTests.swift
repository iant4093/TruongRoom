import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// S23b: the Lightroom adapter — S22's classifier in state-document mode over a catalog's Lua
/// settings (S23 brief section 8; ADR-049, ADR-054.1), the smart-rule adaptation and the metadata
/// packet reader. Synthetic Lua and XMP only. Batch B1-I: on the batch every Beta 1 operator has
/// its rows and converters (INT-3, the lens rows), and the adapter goes through the one
/// state-document path (``StateDocumentAdapter``), so a mapped field is applied, and a field
/// that cannot be applied is listed (deferred, unsupported, masks pending), never dropped.
@Suite("S23b Lightroom adapter")
struct S23bLightroomAdapterTests {
    let adapter = LightroomInterchangeAdapter()

    func adapt(_ body: String, camera: String? = nil) -> LightroomDevelopAdaptation {
        adapter.adaptDevelopSettings(Array("s = {\n\(body)\n}\n".utf8), cameraModel: camera)
    }

    // Batch B1-I: written on the rehearsal base, where only Exposure had a converter (Contrast2012 was
    // "deferred (S09)", the outcome partial, nothing default-assumed). On the batch INT-3 converts
    // every Beta 1 operator, so the decided behaviour is: both fields applied, nothing deferred.
    @Test("every fixed phrase of the per-photo report fits one report entry (128 scalars), so none is stored cut")
    func phrasesFitOneEntry() {
        #expect(LightroomInterchangeAdapter.Phrase.all.count == 5 && Set(LightroomInterchangeAdapter.Phrase.all).count == 5)
        for phrase in LightroomInterchangeAdapter.Phrase.all {
            #expect(phrase.unicodeScalars.count <= LightroomPhotoReport.maximumEntryScalars, "\(phrase.unicodeScalars.count): \(phrase)")
            #expect(LightroomStoredText.prefix(phrase, maximumScalars: LightroomPhotoReport.maximumEntryScalars) == phrase)
        }
    }

    @Test("the current process applies every mapped field (Exposure, Contrast); converted fields the state does not state are default-assumed")
    func exposureApplied() {
        let result = adapt("""
            \tProcessVersion = "15.4",
            \tExposure2012 = 0.35,
            \tContrast2012 = 12,
            \tWhiteBalance = "As Shot",
            """)
        #expect(result.delta.exposure?.hundredths == 35)
        #expect(result.delta.settings[PresetFieldTable.tonePath(.contrast)] == .integer(12))
        #expect(result.report.applied.contains("Exposure2012") && result.report.applied.contains("Contrast2012"))
        #expect(!result.report.deferred.contains { $0.hasPrefix("Contrast2012") }, "Contrast has a converter on this base")
        #expect(result.report.deferred.isEmpty && result.report.unsupported.isEmpty)
        #expect(result.report.outcome == .fully, "\(result.report)")
        #expect(result.report.defaultAssumed.contains("Highlights2012"), "a converted field the state omits keeps our default, said so (ADR-049.5)")
        #expect(!result.report.defaultAssumed.contains("Exposure2012") && !result.report.defaultAssumed.contains("Contrast2012"))
        #expect(!result.identity.isEmpty)
    }

    /// Batch B1-I (decided work A): the Lightroom adapter and the sidecar adapter are one path.
    @Test("a Lightroom state and the same fields as a sidecar's state document give the same delta and lists")
    func oneStateDocumentPath() throws {
        let lua = try LuaTableParser.parse(Array("""
            s = {
            \tProcessVersion = "15.4",
            \tExposure2012 = 0.5,
            \tContrast2012 = -8,
            \tShadows2012 = 30,
            \tVibrance = 12,
            \tSharpness = 70,
            \tGrainAmount = 25,
            \tToneCurvePV2012 = { 0, 0, 128, 140, 255, 255, },
            \tWhiteBalance = "Custom",
            \tTemperature = 5300,
            \tTint = 16,
            }
            """.utf8))
        let classified = CRSClassifierCore.classify(LightroomStateDocument.properties(lua.table), context: .sidecar)
        let destination = PresetDestination(cameraModel: "Canon EOS R7", isRenderedFile: false, renderingDecoder: "8")
        let state = StateDocumentAdapter.evaluate(classified, destination: destination)
        let lightroom = adapter.adapt(lua, destination: destination)
        #expect(lightroom.delta == state.delta)
        #expect(lightroom.report.applied == LightroomPhotoReport.bounded(state.applied))
        #expect(lightroom.report.defaultAssumed == LightroomPhotoReport.bounded(state.defaultAssumed))
        #expect(lightroom.report.unverifiedMapping == LightroomPhotoReport.bounded(state.unverifiedMapping))
        #expect(lightroom.report.unsupported == LightroomPhotoReport.bounded(state.unsupported + state.unknown))
        for path in [PresetFieldTable.exposurePath, PresetFieldTable.tonePath(.contrast), PresetFieldTable.tonePath(.shadows),
                     PresetFieldTable.presencePath(.vibrance), PresetFieldTable.sharpenPath(.amount), PresetFieldTable.grainPath(.amount)] {
            #expect(lightroom.delta.settings[path] != nil, "\(path) is applied")
        }
        #expect(lightroom.delta.operations.contains(WhiteBalanceSetting.operationID) && lightroom.delta.operations.contains(ToneCurveValues.operationID))
        #expect(lightroom.delta.grainSeed == nil, "the seed is the destination variant's, given when the baseline is built")
    }

    @Test("Luminance noise reduction follows the decoder rule: deferred while the decoder is unknown, applied with decoder 8, refused for a rendered file or another decoder")
    func luminanceDecoderRule() {
        let body = "\tProcessVersion = \"15.4\",\n\tLuminanceSmoothing = 30,\n\tColorNoiseReduction = 60,"
        let lua = Array("s = {\n\(body)\n}\n".utf8)
        let luminance = PresetFieldTable.noisePath(.luminance), color = PresetFieldTable.noisePath(.color)
        // Unknown decoder (every import baseline; always an offline original): not written, listed.
        let unknown = adapter.adaptDevelopSettings(lua, destination: PresetDestination(cameraModel: nil, isRenderedFile: false, renderingDecoder: nil))
        #expect(unknown.delta.settings[luminance] == nil && unknown.delta.settings[color] == .integer(60))
        #expect(unknown.report.deferred.contains("LuminanceSmoothing") && !unknown.report.applied.contains("LuminanceSmoothing"))
        #expect(unknown.report.applied.contains("ColorNoiseReduction"))
        #expect(unknown.report.notes.contains(LightroomInterchangeAdapter.Phrase.luminanceDecoderUnknown) && unknown.report.outcome == .partial)
        // It fits one report entry (128 scalars), so the stored report never cuts it.
        #expect(LightroomInterchangeAdapter.Phrase.luminanceDecoderUnknown.unicodeScalars.count <= LightroomPhotoReport.maximumEntryScalars)
        // Decoder 8: applied, as a manual edit would be.
        let eight = adapter.adaptDevelopSettings(lua, destination: PresetDestination(cameraModel: nil, isRenderedFile: false, renderingDecoder: "8"))
        #expect(eight.delta.settings[luminance] == .integer(30) && eight.report.applied.contains("LuminanceSmoothing"))
        #expect(!eight.report.notes.contains(LightroomInterchangeAdapter.Phrase.luminanceDecoderUnknown))
        // Another decoder, or a rendered file: unsupported for this photo, never written.
        let nine = adapter.adaptDevelopSettings(lua, destination: PresetDestination(cameraModel: nil, isRenderedFile: false, renderingDecoder: "9"))
        #expect(nine.delta.settings[luminance] == nil && nine.report.unsupported.contains("LuminanceSmoothing"))
        let rendered = adapter.adaptDevelopSettings(lua, destination: PresetDestination(cameraModel: nil, isRenderedFile: true, renderingDecoder: nil))
        #expect(rendered.delta.settings[luminance] == nil && rendered.delta.settings[color] == nil)
        #expect(rendered.report.unsupported.contains("LuminanceSmoothing") && rendered.report.unsupported.contains("ColorNoiseReduction"))
        // The default value is no edit: nothing to defer.
        let off = adapter.adaptDevelopSettings(Array("s = {\n\tProcessVersion = \"15.4\",\n\tLuminanceSmoothing = 0,\n}\n".utf8),
                                               destination: PresetDestination(cameraModel: nil, isRenderedFile: false, renderingDecoder: nil))
        #expect(!off.report.deferred.contains("LuminanceSmoothing") && off.report.outcome == .fully, "\(off.report)")
    }

    @Test("lens rows: Lightroom's switch, amounts and Remove CA are applied; no profile is carried; Dehaze applies with its note (ADR-130); spots are reported, never applied")
    func lensDehazeSpots() {
        let result = adapt("""
            \tProcessVersion = "15.4",
            \tLensProfileEnable = 1,
            \tLensProfileName = "Adobe (Synthetic Lens 50mm)",
            \tLensProfileDistortionScale = 80,
            \tAutoLateralCA = 1,
            \tDehaze = 20,
            \tRetouchAreas = {
            \t\t{ SpotType = "heal", },
            \t\t{ SpotType = "clone", },
            \t},
            """)
        #expect(result.delta.settings[PresetFieldTable.lensEnablePath] == .integer(1))
        #expect(result.delta.settings[PresetFieldTable.lensScalePath(.distortion)] == .integer(80))
        #expect(result.delta.settings[PresetFieldTable.caAutoEnabledPath] == .integer(1))
        #expect(!result.delta.settings.keys.contains { $0.lowercased().contains("name") || $0.lowercased().contains("digest") },
                "a profile name, file or digest is never a setting (ADR-031)")
        #expect(result.report.applied.contains("LensProfileEnable") && !result.report.applied.contains("LensProfileName"))
        #expect(result.report.notes.contains(LightroomInterchangeAdapter.Phrase.lensProfile))
        // ADR-130 item 2: the value applies, and the photo's report says it is approximate — not matching Lightroom (once).
        #expect(result.report.applied.contains("Dehaze") && !result.report.unsupported.contains("Dehaze"))
        #expect(result.report.notes.filter { $0 == LightroomInterchangeAdapter.Phrase.dehaze }.count == 1)
        #expect(LightroomInterchangeAdapter.Phrase.dehaze == DehazeStatus.importedNote)
        #expect(result.delta.settings[PresetFieldTable.dehazePath] == .integer(20))
        #expect(result.report.deferred.contains("RetouchAreas (2 spots, Beta 2)"))
        #expect(result.report.notes.contains { $0.hasPrefix("2 ") && $0.hasSuffix(LightroomInterchangeAdapter.Phrase.spots) })
        #expect(result.report.masksPending.isEmpty, "spots are not masks")
        #expect(result.report.outcome == .partial)
    }

    @Test("only Exposure and inert fields: fully supported; a state document needs no PresetType")
    func fullySupported() {
        let result = adapt("""
            \tProcessVersion = "15.4",
            \tExposure2012 = -1.25,
            \tContrast2012 = 0,
            """)
        #expect(result.delta.exposure?.hundredths == -125)
        #expect(result.report.outcome == .fully, "\(result.report)")
    }

    @Test("PV2003/PV2010 is organization only (ADR-054.1); PV 11 applies with a warning (ADR-049.1)")
    func processVersions() {
        let legacy = adapt("\tProcessVersion = \"5.7\",\n\tExposure = 1.0,")
        #expect(legacy.report.outcome == .organizationOnly)
        #expect(legacy.delta.isEmpty)
        let older = adapt("\tProcessVersion = \"11.0\",\n\tExposure2012 = 0.5,")
        #expect(older.delta.exposure?.hundredths == 50)
        #expect(older.report.notes.contains { $0.contains("older Lightroom process version") })
        let absent = adapt("\tExposure2012 = 0.5,")
        #expect(absent.delta.exposure?.hundredths == 50)
        #expect(absent.report.defaultAssumed.contains("ProcessVersion"))
    }

    @Test("an invalid value or an unreadable text blocks the photo's edits; nothing is applied")
    func blocked() {
        let invalid = adapt("\tProcessVersion = \"15.4\",\n\tExposure2012 = 9.5,")
        #expect(invalid.report.outcome == .editsBlocked)
        #expect(invalid.delta.isEmpty)
        let unreadable = adapter.adaptDevelopSettings(Array("s = { -- comment\n}\n".utf8), cameraModel: nil)
        #expect(unreadable.report.outcome == .editsBlocked)
        let wrongName = adapter.adaptDevelopSettings(Array("t = { }\n".utf8), cameraModel: nil)
        #expect(wrongName.report.outcome == .editsBlocked)
    }

    @Test("local corrections are counted by kind and listed as pending; the photo is partial; nothing local is applied")
    func masks() {
        let result = adapt("""
            \tProcessVersion = "15.4",
            \tExposure2012 = 0.2,
            \tMaskGroupBasedCorrections = {
            \t\t{
            \t\t\tWhat = "Correction",
            \t\t\tLocalExposure2012 = -0.25,
            \t\t\tCorrectionMasks = {
            \t\t\t\t{ What = "Mask/CircularGradient", },
            \t\t\t\t{ What = "Mask/Image", MaskSubType = 1, MaskInverted = true, },
            \t\t\t\t{ What = "Mask/Image", MaskSubType = 3, MaskSubCategoryID = 5, },
            \t\t\t\t{ What = "Mask/Paint", },
            \t\t\t},
            \t\t},
            \t},
            \tGradientBasedCorrections = {
            \t\t{ What = "Correction", CorrectionMasks = { { What = "Mask/Gradient", }, }, },
            \t},
            """)
        #expect(result.report.masksPending == ["radial": 1, "ai.background": 1, "ai.person.hair": 1, "brush": 1, "linear": 1])
        #expect(result.report.masksPendingTotal == 5)
        #expect(result.report.outcome == .partial)
        #expect(result.delta.exposure?.hundredths == 20)
        #expect(result.report.notes.contains { $0.contains("5 local adjustments are kept but not applied yet") })
    }

    @Test("profiles per destination: Adobe Standard and the Adobe Color look are substituted (ADR-049.4); another profile keeps Apple's rendering")
    func profiles() {
        let standard = adapt("\tProcessVersion = \"15.4\",\n\tCameraProfile = \"Adobe Standard\",\n\tLook = { Name = \"Adobe Color\", },")
        #expect(standard.report.outcome == .fullyWithSubstitutions, "\(standard.report)")
        #expect(standard.report.substituted.count == 2)
        let portrait = adapt("\tProcessVersion = \"15.4\",\n\tCameraProfile = \"Camera Portrait\",", camera: "Canon EOS R7")
        #expect(portrait.report.unsupported.contains("CameraProfile"))
        #expect(portrait.report.outcome == .partial)
    }

    @Test("the Lua table becomes the Camera Raw property set: scalars, curves as x, y pairs, structures, sequences; exponents as decimals")
    func stateDocument() throws {
        let document = try LuaTableParser.parse(Array("""
            s = {
            \tExposure2012 = 1e-05,
            \tAutoLateralCA = 1,
            \tConvertToGrayscale = true,
            \tToneCurvePV2012 = { 0, 0, 128, 140, 255, 255, },
            \tLook = { Name = "Adobe Color", },
            \tLensBlur = {  },
            }
            """.utf8))
        let properties = LightroomStateDocument.properties(document.table)
        func value(_ name: String) -> XMPValue? { properties.properties.first { $0.name.local == name }?.value }
        #expect(value("Exposure2012") == .scalar("0.00001"))
        #expect(value("ConvertToGrayscale") == .scalar("True"))
        #expect(value("ToneCurvePV2012") == .array(.seq, ["0, 0", "128, 140", "255, 255"].map { XMPArrayItem(value: .scalar($0), language: nil) }))
        if case .structure(let fields)? = value("Look") {
            #expect(fields.first?.name.local == "Name")
        } else {
            Issue.record("Look is a structure")
        }
        #expect(value("LensBlur") == .structure([]))
        #expect(properties.properties.allSatisfy { $0.name.namespace == XMPNamespace.cameraRaw })
    }

    @Test("smart rules: converted rules are canonical; an inexpressible or unreadable rule is stored as one that matches nothing")
    func smartRules() {
        let converted = adapter.convertSmartRule(Array("s = { { criteria = \"rating\", operation = \">=\", value = 3, }, combine = \"intersect\", }".utf8))
        #expect(converted.status == .converted)
        #expect(String(decoding: converted.ruleBytes, as: UTF8.self) == #"{"match":"all","rules":[{"field":"rating","op":">=","value":3}],"v":1}"#)
        let relative = adapter.convertSmartRule(Array("s = { { criteria = \"captureTime\", operation = \"inLast\", value = 7, }, }".utf8))
        #expect(relative.status == .unsupported)
        #expect(String(decoding: relative.ruleBytes, as: UTF8.self) == #"{"match":"any","rules":[],"v":1}"#)
        #expect(relative.unsupportedItems == ["captureTime inLast"])
        let unreadable = adapter.convertSmartRule(Array("s = { -- x\n}".utf8))
        #expect(unreadable.status == .unreadable)
        #expect(String(decoding: unreadable.ruleBytes, as: UTF8.self) == #"{"match":"any","rules":[],"v":1}"#)
        #expect(adapter.convertSmartRule([]).status == .unreadable)
    }

    @Test("metadata packets: title, creator, location fields; GPS and other properties are counted, not imported")
    func metadataPacket() {
        let packet = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
             xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/" xmlns:exif="http://ns.adobe.com/exif/1.0/"
             xmlns:xmp="http://ns.adobe.com/xap/1.0/"
             photoshop:City="Synthetic City" photoshop:Country="Synthetic Country" Iptc4xmpCore:Location="Old Town"
             exif:GPSLatitude="35,0.0N" exif:GPSLongitude="135,42.0E" xmp:Rating="3">
            <dc:title><rdf:Alt><rdf:li xml:lang="x-default">A synthetic title</rdf:li></rdf:Alt></dc:title>
            <dc:creator><rdf:Seq><rdf:li>One</rdf:li><rdf:li>Two</rdf:li></rdf:Seq></dc:creator>
            </rdf:Description></rdf:RDF></x:xmpmeta>
            """
        let fields = adapter.readMetadataPacket(Array(packet.utf8))
        #expect(!fields.unreadable)
        #expect(fields.fields[.title] == "A synthetic title")
        #expect(fields.fields[.creator] == "One; Two")
        #expect(fields.fields[.city] == "Synthetic City")
        #expect(fields.fields[.country] == "Synthetic Country")
        #expect(fields.fields[.sublocation] == "Old Town")
        #expect(fields.hasGPS)
        #expect(fields.otherProperties == 1, "xmp:Rating is kept in the packet only")
        #expect(adapter.readMetadataPacket(Array("<not xml".utf8)).unreadable)
    }

    @Test("retained bytes are framed with Lightroom's own length + zlib framing and decode back exactly")
    func framing() throws {
        let bytes = Array("s = { Exposure2012 = 0.1, }\n".utf8)
        let framed = try adapter.frame(bytes)
        #expect(try LightroomBlob.inflate([UInt8](framed)) == bytes)
    }
}
