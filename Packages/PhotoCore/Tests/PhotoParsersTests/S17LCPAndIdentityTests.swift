import Foundation
@testable import PhotoParsers
import Testing

/// L-3: the Adobe LCP reader on project-made synthetic profiles (functional cases, rejections,
/// APEX conversion). The evaluator half of L-3 (the camera-model formulas and sub-profile
/// selection) belongs to S17b. No real Adobe LCP is read here; the user's private files are
/// only read by the local-only test in PhotoImagingTests.
@Suite("S17a LCPReader")
struct S17LCPTests {
    func failure(_ text: String, limits: LCPLimits = .standard) -> ParseFailure? {
        S17Fixtures.failure { () throws(ParseFailure) in _ = try LCPReader.parse(Array(text.utf8), limits: limits) }
    }

    @Test("The three serializations give the same values; APEX apertures become f-numbers; issues are reported, not repaired")
    func functional() throws {
        let elements = try LCPReader.parse(try S17Fixtures.seed("lcp", "01-elements.lcp"))
        let description = try LCPReader.parse(try S17Fixtures.seed("lcp", "02-description.lcp"))
        let fisheye = try LCPReader.parse(try S17Fixtures.seed("lcp", "03-fisheye-attributes.lcp"))

        // 1. Element form: two sub-profiles of one lens.
        #expect(elements.subProfiles.count == 2 && elements.geometryKind == .rectilinear)
        let first = elements.subProfiles[0]
        #expect(first.make == "Testmaker" && first.model == "Testmaker Q1" && first.lens == "TL 75mm F1.2" && first.lensPrettyName == "Testlens 75mm F1.2")
        #expect(first.imageWidth == 6000 && first.imageLength == 4000 && first.focalLength == 75 && first.focusDistance == 3 && first.sensorFormatFactor == 1.6)
        #expect(first.cameraRawProfile == true && first.issues.isEmpty)
        let geometry = try #require(first.geometry)
        #expect(geometry.version == 2 && geometry.focalLengthX == 3.3 && geometry.focalLengthY == 3.3 && geometry.imageXCenter == 0.5 && geometry.imageYCenter == 0.5)
        #expect(geometry.radial == [0.06, -0.25, 0.12] && geometry.tangential == [0.0003, -0.0002] && geometry.scaleFactor == 1)
        #expect(first.chromaticGreen?.radial == [0.06, 0, 0])
        #expect(first.chromaticRedGreen?.scaleFactor == 1.0005 && first.chromaticRedGreen?.radial[0] == 0.002)
        #expect(first.chromaticBlueGreen?.scaleFactor == 0.9994 && first.chromaticBlueGreen?.radial[0] == -0.002)
        #expect(first.vignette?.vignette == [-1.6, 0.9, -0.25] && first.vignette?.focalLengthX == 3.3)
        #expect(first.usableForDistortion && first.usableForVignetting && first.usableForChromaticAberration)

        // 2. APEX: Av 0.526069 is f/1.2; Av 6 is f/8.
        let firstAperture = try #require(first.fNumber)
        #expect(abs(firstAperture - 1.2) < 1e-5)
        let second = elements.subProfiles[1]
        let secondAperture = try #require(second.fNumber)
        #expect(abs(secondAperture - 8) < 1e-12 && second.focusDistance == 9.5)
        #expect(LCPSubProfile().fNumber == nil)

        // 3. The second sub-profile omits optional fields; nothing is invented for them.
        #expect(second.imageWidth == nil && second.sensorFormatFactor == nil && second.chromaticGreen == nil)
        #expect(second.geometry?.radial == [0.05, 0, 0] && second.vignette?.vignette == [-0.35, 0, 0])
        #expect(second.usableForDistortion && second.usableForVignetting && !second.usableForChromaticAberration && second.issues.isEmpty)

        // 4. The rdf:Description attribute form equals the element form's first sub-profile.
        #expect(description.subProfiles.count == 1 && description.subProfiles[0] == first)

        // 5. Attributes directly on model elements; a fisheye model with two radial terms.
        let fish = try #require(fisheye.subProfiles.first)
        #expect(fisheye.geometryKind == .fisheye && fish.geometryKind == .fisheye && fish.geometry?.radial == [-0.03, -0.004, 0])
        #expect(fish.vignette?.vignette == [-0.06, -0.02, 0] && fish.cameraRawProfile == false && fish.model == nil)
        let fishAperture = try #require(fish.fNumber)
        #expect(abs(fishAperture - 4) < 1e-12)

        // 6. Profile summaries used by the matcher.
        #expect(elements.lensName == "TL 75mm F1.2" && elements.displayLensName == "Testlens 75mm F1.2" && elements.cameraMake == "Testmaker")
        #expect(elements.cameraModel == "Testmaker Q1" && elements.isCameraRawProfile == true && elements.sensorFormatFactor == 1.6)
        #expect(elements.calibrationImageSize?.width == 6000 && elements.calibrationImageSize?.height == 4000)
        #expect(elements.focalLengths == [75] && elements.fNumbers.count == 2 && elements.focusDistances == [3, 9.5])
        #expect(elements.hasDistortion && elements.hasVignetting && elements.hasChromaticAberration)
        #expect(!fisheye.hasChromaticAberration && fisheye.hasVignetting)
    }

    @Test("The packet form with creator extras (processing instructions, unknown properties, a very large focus distance) parses; missing required fields become issues")
    func packetAndIssues() throws {
        let packet = try LCPReader.parse(try S17Fixtures.seed("lcp", "04-packet-extras.lcp"))
        #expect(packet.subProfiles.count == 3 && packet.lensName == "Testlens 33mm F1.4 Sample" && packet.cameraModel == "Testmaker")
        #expect(packet.sensorFormatFactor == 1.5 && packet.calibrationImageSize?.width == 4000 && packet.calibrationImageSize?.height == 2667)
        let apertures = packet.fNumbers
        #expect(apertures.count == 3 && abs(apertures[0] - 1.4) < 1e-4 && abs(apertures[1] - 4) < 1e-9 && abs(apertures[2] - 16) < 1e-9)
        #expect(packet.subProfiles[2].focusDistance == 999_999_995_904)
        #expect(packet.subProfiles[0].geometry?.imageYCenter == 0.334 && packet.subProfiles[0].geometry?.residualMeanError == 0.0004)
        #expect(packet.subProfiles.allSatisfy { $0.issues.isEmpty && $0.usableForChromaticAberration })

        let minimal = """
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:stCamera="http://ns.adobe.com/photoshop/1.0/camera-profile">
            <rdf:Description><photoshop:CameraProfiles><rdf:Seq>
            <rdf:li stCamera:Make="M" stCamera:Lens="L"><stCamera:PerspectiveModel stCamera:RadialDistortParam1="0.01">
            <stCamera:ChromaticGreenModel stCamera:RadialDistortParam1="0.01"/></stCamera:PerspectiveModel></rdf:li>
            </rdf:Seq></photoshop:CameraProfiles></rdf:Description></rdf:RDF>
            """
        let profile = try LCPReader.parse(Array(minimal.utf8))
        let sub = profile.subProfiles[0]
        #expect(Set(sub.issues) == [.missingCameraPrettyName, .missingLensPrettyName, .missingFocalLength, .missingApertureValue,
                                    .missingFocusDistance, .missingCameraRawProfile, .incompleteChromaticModels])
        #expect(!sub.usableForDistortion && !sub.usableForVignetting && !sub.usableForChromaticAberration && !profile.hasDistortion)
        #expect(profile.lensName == "L" && profile.displayLensName == "L" && profile.calibrationImageSize == nil)
    }

    @Test("L-3: typed rejections of hostile and inconsistent profiles")
    func rejections() throws {
        let v1 = try S17Fixtures.seedText("lcp", "01-elements.lcp")
        let lensfun = try S17Fixtures.seedText("lensfun", "02-small.xml")
        func expect(_ name: String, _ text: String, _ kind: ParseFailure.Kind, _ reason: String? = nil, limits: LCPLimits = .standard) {
            let result = failure(text, limits: limits)
            #expect(result?.kind == kind, "\(name): \(String(describing: result))")
            if let reason { #expect(result?.reason == reason, "\(name): \(String(describing: result))") }
        }
        let declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        expect("doctype", "<!DOCTYPE x SYSTEM \"lensfun-database.dtd\">" + v1.replacingOccurrences(of: declaration, with: ""), .malformed,
               "document type declarations are not allowed")
        expect("entity", v1.replacingOccurrences(of: "<stCamera:Make>Testmaker", with: "<stCamera:Make>&ent;"), .malformed, "entity references are not allowed")
        expect("missing Make", v1.replacingOccurrences(of: "<stCamera:Make>Testmaker</stCamera:Make>", with: ""), .malformed, "lcp: missing Make")
        var mixed = v1
        mixed.replaceSubrange(try #require(mixed.range(of: "TL 75mm F1.2", options: .backwards)), with: "TL 85mm")
        expect("mixed lens", mixed, .malformed, "lcp: sub-profiles for different cameras or lenses")
        expect("k3 without k2", v1.replacingOccurrences(of: "<stCamera:RadialDistortParam2>-0.25</stCamera:RadialDistortParam2>", with: ""), .malformed,
               "lcp: missing RadialDistortParam2")
        expect("scale required", v1.replacingOccurrences(of: "<stCamera:ScaleFactor>1.0005</stCamera:ScaleFactor>", with: ""), .malformed, "lcp: missing ScaleFactor")
        expect("bad boolean", v1.replacingOccurrences(of: "<stCamera:CameraRawProfile>True", with: "<stCamera:CameraRawProfile>Yes"), .malformed,
               "lcp: CameraRawProfile is not True or False")
        expect("duplicate property", v1.replacingOccurrences(of: "<stCamera:FocalLength>75</stCamera:FocalLength>",
                                                             with: "<stCamera:FocalLength>75</stCamera:FocalLength><stCamera:FocalLength>76</stCamera:FocalLength>"),
               .malformed, "lcp: duplicate property")
        expect("unbound prefix", v1.replacingOccurrences(of: "xmlns:stCamera=\"http://ns.adobe.com/photoshop/1.0/camera-profile\"", with: ""), .malformed)
        expect("a Lensfun file", lensfun, .malformed, "document type declarations are not allowed")
        expect("wrong root", lensfun.replacingOccurrences(of: "<!DOCTYPE lensdatabase SYSTEM \"lensfun-database.dtd\">", with: ""), .malformed,
               "lcp: the root element is not an XMP packet")
        expect("aperture out of range", v1.replacingOccurrences(of: ">0.526069<", with: ">99<"), .malformed, "lcp: ApertureValue is out of range")
        expect("not a number", v1.replacingOccurrences(of: ">0.526069<", with: ">f/1.2<"), .malformed, "lcp: bad number in ApertureValue")
        let item = "<rdf:li stCamera:Make=\"M\" stCamera:Lens=\"L\"><stCamera:PerspectiveModel stCamera:RadialDistortParam1=\"0.01\"/></rdf:li>"
        func wrap(_ items: String) -> String {
            "<rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\" xmlns:photoshop=\"http://ns.adobe.com/photoshop/1.0/\" "
                + "xmlns:stCamera=\"http://ns.adobe.com/photoshop/1.0/camera-profile\"><rdf:Description><photoshop:CameraProfiles><rdf:Seq>"
                + items + "</rdf:Seq></photoshop:CameraProfiles></rdf:Description></rdf:RDF>"
        }
        #expect(failure(wrap(String(repeating: item, count: 500))) == nil, "500 sub-profiles are read")
        expect("too many sub-profiles", wrap(String(repeating: item, count: 501)), .limitExceeded, "lcp: more than 500 sub-profiles")
        // Long-lens coefficients are large because the radius is normalised by the focal length (synthetic values of the size
        // Adobe's own profiles use, up to about 1.2e12); only values beyond 1e15 are refused.
        let longLens = "<rdf:li stCamera:Make=\"M\" stCamera:Lens=\"L\"><stCamera:PerspectiveModel stCamera:RadialDistortParam1=\"0.4\" "
            + "stCamera:RadialDistortParam2=\"60000\" stCamera:RadialDistortParam3=\"3000000\"><stCamera:VignetteModel stCamera:VignetteModelParam1=\"-520\" "
            + "stCamera:VignetteModelParam2=\"-99000\" stCamera:VignetteModelParam3=\"1200000000000\"/></stCamera:PerspectiveModel></rdf:li>"
        #expect(failure(wrap(longLens)) == nil, "large long-lens coefficients are read")
        let parsed = try LCPReader.parse(Array(wrap(longLens).utf8))
        #expect(parsed.subProfiles.first?.vignette?.vignette == [-520, -99000, 1.2e12] && parsed.subProfiles.first?.geometry?.radial == [0.4, 60000, 3e6])
        expect("coefficient beyond 1e15", wrap(longLens.replacingOccurrences(of: "1200000000000", with: "2000000000000000")), .malformed, "lcp: VignetteModelParam3 is out of range")
        // Non-finite and absurd values are still refused, in distortion and vignette terms alike.
        expect("negative beyond 1e15", wrap(longLens.replacingOccurrences(of: "3000000\"", with: "-1.5e15\"")), .malformed, "lcp: RadialDistortParam3 is out of range")
        expect("overflow to infinity", wrap(longLens.replacingOccurrences(of: "1200000000000", with: "1e400")), .malformed, "lcp: bad number in VignetteModelParam3")
        expect("infinity", wrap(longLens.replacingOccurrences(of: "-99000", with: "inf")), .malformed, "lcp: bad number in VignetteModelParam2")
        expect("NaN", wrap(longLens.replacingOccurrences(of: "60000", with: "nan")), .malformed, "lcp: bad number in RadialDistortParam2")
        expect("hexadecimal", wrap(longLens.replacingOccurrences(of: "-520", with: "0x1p60")), .malformed, "lcp: bad number in VignetteModelParam1")
        expect("no sub-profile", wrap(""), .malformed, "lcp: no sub-profile")
        expect("no model", wrap("<rdf:li stCamera:Make=\"M\" stCamera:Lens=\"L\"/>"), .malformed, "lcp: a sub-profile without a model")
        expect("no lens name", wrap("<rdf:li stCamera:Make=\"M\"><stCamera:PerspectiveModel stCamera:RadialDistortParam1=\"0.01\"/></rdf:li>"), .malformed,
               "lcp: missing Lens and LensPrettyName")
        expect("both geometry models", wrap("<rdf:li stCamera:Make=\"M\" stCamera:Lens=\"L\"><stCamera:PerspectiveModel stCamera:RadialDistortParam1=\"0.01\"/>"
            + "<stCamera:FisheyeModel stCamera:RadialDistortParam1=\"0.01\"/></rdf:li>"), .malformed, "lcp: both PerspectiveModel and FisheyeModel in one sub-profile")
        expect("mixed geometry types", wrap(item + "<rdf:li stCamera:Make=\"M\" stCamera:Lens=\"L\"><stCamera:FisheyeModel stCamera:RadialDistortParam1=\"0.01\"/></rdf:li>"),
               .malformed, "lcp: mixed rectilinear and fisheye sub-profiles")
        expect("mixed raw flags", wrap("<rdf:li stCamera:Make=\"M\" stCamera:Lens=\"L\" stCamera:CameraRawProfile=\"True\"><stCamera:PerspectiveModel stCamera:RadialDistortParam1=\"0.01\"/></rdf:li>" + item),
               .malformed, "lcp: mixed raw and non-raw sub-profiles")
        expect("geometry without k1", wrap("<rdf:li stCamera:Make=\"M\" stCamera:Lens=\"L\"><stCamera:PerspectiveModel stCamera:Version=\"2\"/></rdf:li>"), .malformed,
               "lcp: missing RadialDistortParam1")
        expect("string cap", wrap("<rdf:li stCamera:Make=\"\(String(repeating: "m", count: 513))\" stCamera:Lens=\"L\"><stCamera:PerspectiveModel stCamera:RadialDistortParam1=\"0.01\"/></rdf:li>"),
               .limitExceeded, "lcp: a string longer than 512 bytes")
        let oversize = S17Fixtures.failure { () throws(ParseFailure) in _ = try LCPReader.parse(Data(count: (8 << 20) + 1)) }
        #expect(oversize?.kind == .limitExceeded, "size")
        #expect(LCPLimits.standard.maximumSubProfiles == 500 && LCPLimits.standard.xml.maximumBytes == 8 << 20)
    }
}

/// M-2: the canonical word rule and exact-identity equality (S17a brief section 3).
@Suite("S17a lens identity words")
struct S17LensIdentityTokensTests {
    @Test("Word split: three character classes, a lone punctuation character or lone f ignored, a trailing .0 dropped, + and * kept, case ignored")
    func words() {
        #expect(LensIdentityTokens.words("smc PENTAX-DA 12-24mm F4 ED AL [IF]") == ["smc", "pentax", "da", "12", "24", "mm", "4", "ed", "al", "if"],
                "the manual's own example")
        #expect(LensIdentityTokens.words("50mm f/2.0 +") == ["50", "mm", "2", "+"])
        #expect(LensIdentityTokens.words("RF100-400mm F5.6-8 IS USM") == ["rf", "100", "400", "mm", "5.6", "8", "is", "usm"])
        #expect(LensIdentityTokens.words("17-40mm F1.8 DC | Art 025") == ["17", "40", "mm", "1.8", "dc", "art", "025"])
        #expect(LensIdentityTokens.words("YN33mm F/1.4R DA DSM") == ["yn", "33", "mm", "1.4", "r", "da", "dsm"])
        #expect(LensIdentityTokens.words("2.00 * 1.50 -- x") == ["2.00", "*", "1.50", "--", "x"], "only an exact trailing .0 is dropped; runs of punctuation stay")
        #expect(LensIdentityTokens.words("  \t ") == [] && LensIdentityTokens.words("") == [] && LensIdentityTokens.words("f F / |") == [])
        #expect(LensIdentityTokens.words("Zürich 35mm") == ["zürich", "35", "mm"])
        #expect(LensIdentityTokens.words(String(repeating: "a", count: 257)) == [], "over-long names have no identity")
    }

    @Test("M-2: equality of ordered words; only a leading maker name may differ; no subset, reordering or near name")
    func sameModel() {
        #expect(LensIdentityTokens.sameModel("RF100-400mm F5.6-8 IS USM", "Canon RF 100-400mm F5.6-8 IS USM", makers: ["Canon"]))
        #expect(LensIdentityTokens.sameModel("17-40mm F1.8 DC | Art 025", "Sigma 17-40mm F1.8 DC | Art 025", makers: ["Sigma"]))
        #expect(LensIdentityTokens.sameModel("56mm F1.4 DC DN | Contemporary 018", "Sigma 56mm F1.4 DC DN | Contemporary 018", makers: ["Sigma"]))
        #expect(LensIdentityTokens.sameModel("sigma 17-40MM f1.8 dc art 025", "Sigma 17-40mm F1.8 DC | Art 025", makers: ["Sigma"]), "case and lone punctuation")
        #expect(LensIdentityTokens.sameModel("Canon RF 100-400mm F5.6-8 IS USM", "RF100-400mm F5.6-8 IS USM", makers: ["Canon"]), "the maker may lead either side")
        // Never equal: a different model letter, a subset, a reordering, another maker, a near name.
        #expect(!LensIdentityTokens.sameModel("YN33mm F/1.4R DA DSM", "Yongnuo YN 33mm F/1.4S DA DSM WL Pro", makers: ["Yongnuo"]))
        #expect(!LensIdentityTokens.sameModel("YN33mm F/1.4R DA DSM", "Yongnuo YN 33mm F/1.4S DA DSM", makers: ["Yongnuo"]))
        #expect(!LensIdentityTokens.sameModel("17-40mm F1.8 DC", "Sigma 17-40mm F1.8 DC | Art 025", makers: ["Sigma"]))
        #expect(!LensIdentityTokens.sameModel("F1.8 17-40mm DC | Art 025", "Sigma 17-40mm F1.8 DC | Art 025", makers: ["Sigma"]))
        #expect(!LensIdentityTokens.sameModel("56mm F1.4 DC DN | Contemporary 018", "Sigma 56mm F1.4 DC DN | C 018", makers: ["Sigma"]))
        #expect(!LensIdentityTokens.sameModel("17-40mm F1.8 DC | Art 025", "Sigma 17-40mm F1.8 DC | Art 025", makers: ["Tamron"]))
        #expect(!LensIdentityTokens.sameModel("12mm F1.4 DC | Contemporary 025", "Sigma 16mm F1.4 DC DN | Contemporary 017", makers: ["Sigma"]))
        #expect(!LensIdentityTokens.sameModel("", "Sigma 17-40mm F1.8 DC | Art 025", makers: ["Sigma"]), "an empty name has no identity")
        #expect(!LensIdentityTokens.sameModel("Sigma", "Sigma 17-40mm", makers: ["Sigma"]), "a maker alone is not a lens")
    }

    @Test("Camera text: case-insensitive and whitespace-collapsed")
    func cameraText() {
        #expect(LensIdentityTokens.normalizedCameraText("  Canon   EOS\tR7 ") == "canon eos r7")
        #expect(LensIdentityTokens.normalizedCameraText("CANON EOS R7") == LensIdentityTokens.normalizedCameraText("Canon EOS R7"))
        #expect(LensIdentityTokens.normalizedCameraText("Canon EOS R7") != LensIdentityTokens.normalizedCameraText("Canon EOS R10"))
    }
}

/// The lens-profile manifest, schema 1 (S17a brief section 2).
@Suite("S17a lens profile manifest")
struct S17LensManifestTests {
    func failure(_ text: String) -> ParseFailure? {
        S17Fixtures.failure { () throws(ParseFailure) in _ = try LensProfileManifestParser.parse(Array(text.utf8)) }
    }

    @Test("The synthetic manifest: one of every entry kind")
    func small() throws {
        let manifest = try LensProfileManifestParser.parse(try S17Fixtures.seed("lens-manifest", "01-small.json"))
        #expect(manifest.schemaVersion == 1 && manifest.unqualifiedLabel == "unqualified (no controlled captures)")
        let source = try #require(manifest.source("lensfun-test"))
        #expect(source.kind == .lensfun && source.directory == "LensDatabase/lensfun-test" && source.files.count == 1 && source.files[0].path == "02-small.xml")
        #expect(manifest.aliases.count == 1 && manifest.aliases[0].kind == "otherMount-sameOptics" && manifest.aliases[0].cameraMount == "Testmount Q")
        let row = try #require(manifest.qualification.first)
        #expect(row.component == "vignetting" && row.status == "qualified" && row.evidenceRow == "TEST-ROW-1" && row.focalRange == 20...60)
        #expect(row.apertureRange == 2.8...8 && row.distanceRange == nil && row.residuals == ["flatFieldEV": 0.1])
        #expect(manifest.disputes.count == 1 && manifest.disputes[0].component == "distortion" && manifest.disputes[0].measurements.count == 2)
    }

    @Test("The committed manifest: the pinned Lensfun commit, 57 hashed files, CC BY-SA 3.0, no qualification row, the 17-40 dispute, the Sigma 56 alias")
    func committed() throws {
        let url = S17Fixtures.repositoryRoot.appending(path: "Resources/ProfileManifests/lens-profiles.json")
        let manifest = try LensProfileManifestParser.parse([UInt8](try Data(contentsOf: url)))
        let source = try #require(manifest.sources.first)
        #expect(manifest.sources.count == 1 && source.id == "lensfun-bbd4332a" && source.kind == .lensfun)
        #expect(source.version == "bbd4332a9ec566fd9aa548c9e0d8ced238c56261" && source.license == "CC-BY-SA-3.0")
        #expect(source.attribution == "Licenses/Lensfun-database.txt" && source.directory == "LensDatabase/lensfun-bbd4332a")
        #expect(source.files.count == 57 && source.files.filter { $0.path.hasSuffix(".xml") }.count == 56 && source.files.contains { $0.path == "timestamp.txt" })
        #expect(source.files.map(\.bytes).reduce(0, +) == 5_179_714)
        #expect(manifest.qualification.isEmpty, "Q02 is NOT RUN by user decision: nothing is qualified")
        #expect(manifest.unqualifiedLabel == "unqualified (no controlled captures)")
        let dispute = try #require(manifest.disputes.first)
        #expect(manifest.disputes.count == 1 && dispute.lensModel == "Sigma 17-40mm F1.8 DC | Art 025" && dispute.component == "distortion" && dispute.measurements.count == 2)
        let alias = try #require(manifest.aliases.first)
        #expect(manifest.aliases.count == 1 && alias.lensModel == "Sigma 56mm F1.4 DC DN | Contemporary 018" && alias.cameraMount == "Canon RF"
            && alias.kind == "otherMount-sameOptics")
        // The licence file names the same commit and carries the licence text.
        let license = try String(contentsOf: S17Fixtures.repositoryRoot.appending(path: "Resources/Licenses/Lensfun-database.txt"), encoding: .utf8)
        #expect(license.contains(source.version) && license.contains("Attribution-ShareAlike 3.0 Unported") && license.contains("included") && license.contains("unmodified"))
    }

    @Test("Typed rejections: unknown keys, an alias without confirmation, a qualified row without evidence, unknown sources, bad hashes and paths, a newer schema")
    func rejections() throws {
        let small = try S17Fixtures.seedText("lens-manifest", "01-small.json")
        #expect(failure(small) == nil)
        #expect(failure(small.replacingOccurrences(of: "\"schemaVersion\": 1", with: "\"schemaVersion\": 2")) == ParseFailure(.unsupported, "lens manifest: schema version 2; this build reads 1"))
        #expect(failure(small.replacingOccurrences(of: "\"schemaVersion\": 1", with: "\"schemaVersion\": 1, \"extra\": 0"))?.reason == "lens manifest: manifest does not have exactly its keys")
        #expect(failure(small.replacingOccurrences(of: "\"requiresConfirmation\": true", with: "\"requiresConfirmation\": false"))?.reason == "lens manifest: an alias must require confirmation")
        #expect(failure(small.replacingOccurrences(of: "\"evidenceRow\": \"TEST-ROW-1\"", with: "\"evidenceRow\": \"\""))?.reason == "lens manifest: a qualified row without an evidence row")
        #expect(failure(small.replacingOccurrences(of: "\"kind\": \"otherMount-sameOptics\"", with: "\"kind\": \"sameMount\""))?.reason == "lens manifest: unknown alias kind")
        #expect(failure(small.replacingOccurrences(of: "\"component\": \"vignetting\"", with: "\"component\": \"bokeh\""))?.reason == "lens manifest: unknown component")
        #expect(failure(small.replacingOccurrences(of: "\"status\": \"qualified\"", with: "\"status\": \"fine\""))?.reason == "lens manifest: unknown qualification status")
        #expect(failure(small.replacingOccurrences(of: "\"id\": \"lensfun-test\"", with: "\"id\": \"another\""))?.reason == "lens manifest: alias names an unknown source")
        #expect(failure(small.replacingOccurrences(of: "\"path\": \"02-small.xml\"", with: "\"path\": \"../02-small.xml\""))?.reason == "lens manifest: a file path is not a plain file name")
        #expect(failure(small.replacingOccurrences(of: "\"path\": \"02-small.xml\"", with: "\"path\": \".hidden\""))?.kind == .malformed)
        #expect(failure(small.replacingOccurrences(of: String(repeating: "0", count: 64), with: String(repeating: "A", count: 64)))?.reason == "lens manifest: sha256 is not 64 lowercase hexadecimal digits")
        #expect(failure(small.replacingOccurrences(of: "\"directory\": \"LensDatabase/lensfun-test\"", with: "\"directory\": \"/tmp/x\""))?.reason == "lens manifest: a bundle path is not a plain relative path")
        #expect(failure(small.replacingOccurrences(of: "\"kind\": \"lensfun\"", with: "\"kind\": \"adobe\""))?.reason == "lens manifest: unknown source kind")
        #expect(failure(small.replacingOccurrences(of: "\"focalRange\": [", with: "\"focalRange\": [99,"))?.reason == "lens manifest: focalRange is not [low, high]")
        #expect(failure("[]")?.reason == "lens manifest: manifest is not an object")
        #expect(failure("{\"schemaVersion\": \"1\"}")?.reason == "lens manifest: schemaVersion is not a positive integer")
        #expect(failure("{\"a\":1,\"a\":2}")?.kind == .malformed, "duplicate keys are rejected by the strict JSON layer")
        #expect(LensProfileManifestParser.isFileName("mil-canon.xml") && !LensProfileManifestParser.isFileName("a/b") && !LensProfileManifestParser.isFileName("")
            && !LensProfileManifestParser.isFileName("a..b"))
        #expect(LensProfileManifestParser.isRelativePath("LensDatabase/lensfun-bbd4332a") && !LensProfileManifestParser.isRelativePath("a/../b") && !LensProfileManifestParser.isRelativePath("/a"))
    }
}
