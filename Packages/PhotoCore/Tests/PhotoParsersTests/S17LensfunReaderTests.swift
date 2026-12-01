import Foundation
@testable import PhotoParsers
import Testing

/// L-2 (reader half) and L-4 (record caps): the Lensfun database reader on project-made synthetic
/// files, 18 hostile inputs, and the pinned database when it is installed (S17a brief sections 1, 12).
@Suite("S17a LensfunReader")
struct S17LensfunReaderTests {
    func failure(_ text: String, limits: LensfunLimits = .standard) -> ParseFailure? {
        S17Fixtures.failure { () throws(ParseFailure) in _ = try LensfunReader.parse(Array(text.utf8), limits: limits) }
    }

    @Test("The small synthetic database: mounts, cameras and five lenses with every calibration field")
    func smallDatabase() throws {
        let file = try LensfunReader.parse(try S17Fixtures.seed("lensfun", "02-small.xml"), fileName: "02-small.xml")
        #expect(file.version == 2 && file.mounts.count == 2 && file.cameras.count == 2 && file.lenses.count == 5)
        #expect(file.mounts[0].primaryName == "Testmount Q" && file.mounts[0].compatibleMounts == ["Testmount Legacy"])
        let camera = file.cameras[0]
        #expect(camera.primaryMaker == "Testmaker" && camera.primaryModel == "Testmaker Q1" && camera.mount == "Testmount Q" && camera.cropFactor == 1.6)
        #expect(camera.models == [LensfunLocalizedName(lang: nil, value: "Testmaker Q1"), LensfunLocalizedName(lang: "en", value: "Q1")])

        let zoom = file.lenses[0]
        #expect(zoom.primaryMaker == "Testlens" && zoom.primaryModel == "Testlens 20-60mm F2.8 Q" && zoom.mounts == ["Testmount Q"])
        #expect(zoom.cropFactor == 1.6 && zoom.aspectRatio == 1.5 && zoom.type == .rectilinear && zoom.sourceFile == "02-small.xml" && zoom.ordinal == 0)
        #expect(zoom.distortion.count == 3 && zoom.tca.count == 2 && zoom.vignetting.count == 3)
        #expect(zoom.distortion[0].model == .ptlens && zoom.distortion[0].focal == 20 && zoom.distortion[0].terms == [0.012, -0.036, 0.018, 0, 0])
        // Without `real-focal`, a ptlens sample's real focal length is focal·(1 − a − b − c).
        #expect(abs(zoom.distortion[0].realFocal - 20 * (1 - 0.012 + 0.036 - 0.018)) < 1e-12 && !zoom.distortion[0].realFocalMeasured)
        #expect(zoom.tca[0].model == .poly3 && zoom.tca[0].terms == [1.00025, 0.99975, 0, 0, -0.00002, 0.00003, 0, 0, 0, 0, 0, 0])
        #expect(zoom.tca[1].terms[0] == 1.0001 && zoom.tca[1].terms[4] == 0, "unset terms keep their defaults")
        #expect(zoom.vignetting[1].model == .pa && zoom.vignetting[1].aperture == 8 && zoom.vignetting[1].distance == 1000 && zoom.vignetting[1].terms == [-0.25, 0.03, 0])
        // The name has an uppercase "F2.8", which the documented forms do not read: the ranges come from the samples.
        #expect(zoom.minFocal == 20 && zoom.maxFocal == 60 && zoom.minAperture == 2.8 && zoom.maxAperture == 8)

        let prime = file.lenses[1]
        #expect(prime.models.count == 2 && prime.models[1].lang == "de" && prime.mounts == ["Testmount Legacy"] && prime.cropFactor == 1.0)
        #expect(prime.minFocal == 50 && prime.maxFocal == 50 && prime.minAperture == 1.8 && prime.maxAperture == 22)
        #expect(prime.centerX == 0.01 && prime.centerY == -0.02)
        #expect(prime.distortion[0].model == .poly3 && abs(prime.distortion[0].realFocal - 50 * 1.004) < 1e-12)
        #expect(prime.tca[0].model == .linear && prime.tca[0].terms[0] == 1.0004 && prime.tca[0].terms[1] == 0.9996)

        let fisheye = file.lenses[2]
        #expect(fisheye.type == .equisolid && fisheye.distortion[0].model == .poly5 && fisheye.distortion[0].realFocal == 8.2 && fisheye.distortion[0].realFocalMeasured)
        #expect(fisheye.minFocal == 8 && fisheye.maxFocal == 8)
        #expect(file.lenses[3].mounts == ["Testmount Z"] && file.lenses[3].cropFactor == 1.5)

        var database = LensfunDatabase()
        database.add(file)
        #expect(database.fileCount == 1 && database.lenses.count == 5)
        #expect(database.compatibleMounts(of: "Testmount Q") == ["Testmount Legacy"] && database.compatibleMounts(of: "Testmount Z").isEmpty)
    }

    @Test("The less common documented elements: CDATA and entities in names, explicit ranges, crop and field-of-view entries")
    func features() throws {
        let file = try LensfunReader.parse(try S17Fixtures.seed("lensfun", "03-features.xml"))
        let camera = try #require(file.cameras.first)
        #expect(camera.primaryMaker == "Test & Co" && camera.primaryModel == "F-100 <Mark II>" && camera.variants.first?.value == "16:9")
        #expect(file.mounts[0].names.count == 2)
        let lens = try #require(file.lenses.first)
        #expect(lens.primaryModel == "Test & Co 10-22mm f/3.5-4.5" && lens.type == .fisheye)
        #expect(lens.minFocal == 10 && lens.maxFocal == 22 && lens.minAperture == 3.5 && lens.maxAperture == 32, "explicit <focal>/<aperture> win")
        #expect(lens.aspectRatio == 1.5 && lens.centerY == 0.004)
        #expect(lens.distortion.count == 2 && lens.tca.count == 1 && lens.vignetting.count == 2, "crop and field_of_view entries are validated and not kept")
        #expect(lens.vignetting[0].distance == 0.5)
        let minimal = try LensfunReader.parse(try S17Fixtures.seed("lensfun", "01-min.xml"))
        #expect(minimal.version == 1 && minimal.lenses.count == 1 && minimal.lenses[0].minFocal == 35 && minimal.lenses[0].cropFactor == 1 && minimal.lenses[0].aspectRatio == 1.5)
    }

    @Test("Model-name forms from the manual complete missing focal and aperture ranges; converter names are not read")
    func nameGuess() {
        typealias Guess = LensfunNameGuess.Guess
        let cases: [(String, Guess?)] = [
            ("70-210mm f/4-5.6", Guess(minFocal: 70, maxFocal: 210, minAperture: 4)),
            ("Canon EF 50mm f/1.8", Guess(minFocal: 50, maxFocal: nil, minAperture: 1.8)),
            ("Olympus Zuiko Digital ED 14-42mm f/3.5-5.6", Guess(minFocal: 14, maxFocal: 42, minAperture: 3.5)),
            ("50mm 1:1.8", Guess(minFocal: 50, maxFocal: nil, minAperture: 1.8)),
            ("50mm 1/2", Guess(minFocal: 50, maxFocal: nil, minAperture: 2)),
            ("12-70-210mm 4", Guess(minFocal: 70, maxFocal: 210, minAperture: 4)),
            ("Foo 1:2.8 50mm", Guess(minFocal: 50, maxFocal: nil, minAperture: 2.8)),
            ("Foo 1:3.5-5.6 18-55mm", Guess(minFocal: 18, maxFocal: 55, minAperture: 3.5)),
            ("2.8-3.5/25-45", Guess(minFocal: 25, maxFocal: 45, minAperture: 2.8)),
            ("4.5/300", Guess(minFocal: 300, maxFocal: nil, minAperture: 4.5)),
            ("7.5mm f/5.6.", Guess(minFocal: 7.5, maxFocal: nil, minAperture: nil)),
            // Not one of the forms (checked against the reference patterns on these exact strings):
            ("18-55 3.5-5.6", nil), ("50 f2", nil), ("a: 50mm f/2", nil), ("Testlens 20-60mm F2.8 Q", nil), ("Sigma 30mm F1.4 DC DN | C", nil),
            // Converters and magnifications carry a wrong focal length.
            ("Foo 1.4x 50mm f/2", nil), ("Foo 2x extender 50mm f/2", nil), ("Foo converter 50mm f/2", nil),
            (String(repeating: "9", count: 161) + "mm f/2", nil),
        ]
        for (name, expected) in cases {
            #expect(LensfunNameGuess.guess(fromName: name) == expected, "\(name)")
        }
        // A lens without explicit ranges or samples for a field takes it from its name.
        var lens = LensfunLens()
        lens.models = [LensfunLocalizedName(lang: nil, value: "Test 70-210mm f/4-5.6")]
        LensfunNameGuess.complete(&lens)
        #expect(lens.minFocal == 70 && lens.maxFocal == 210 && lens.minAperture == 4 && lens.maxAperture == 0)
    }

    @Test("L-2: eighteen hostile files are typed rejections (kind and reason), never a partial database")
    func hostile() throws {
        let small = try S17Fixtures.seedText("lensfun", "02-small.xml")
        func expect(_ name: String, _ text: String, _ kind: ParseFailure.Kind, _ reason: String? = nil, limits: LensfunLimits = .standard) {
            let result = failure(text, limits: limits)
            #expect(result?.kind == kind, "\(name): \(String(describing: result))")
            if let reason { #expect(result?.reason == reason, "\(name): \(String(describing: result))") }
        }
        expect("internal subset", "<?xml version=\"1.0\"?><!DOCTYPE lensdatabase [<!ENTITY a \"x\">]><lensdatabase>&a;</lensdatabase>", .malformed,
               "document type declarations are not allowed")
        expect("other doctype", "<!DOCTYPE lensdatabase SYSTEM \"http://example.invalid/x.dtd\"><lensdatabase/>", .malformed,
               "document type declarations are not allowed")
        expect("external entity reference", "<lensdatabase>&xxe;</lensdatabase>", .malformed, "entity references are not allowed")
        let utf16 = [UInt8](try #require(small.data(using: .utf16)))
        let utf16Failure = S17Fixtures.failure { () throws(ParseFailure) in _ = try LensfunReader.parse(utf16) }
        #expect(utf16Failure?.kind == .unsupported, "UTF-16")
        expect("Latin-1 declaration", "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><lensdatabase/>", .unsupported, "declared encoding is not UTF-8")
        expect("version 3", "<lensdatabase version=\"3\"/>", .unsupported, "lensfun: database version 3; versions 0 to 2 are read")
        expect("unknown element", "<lensdatabase><lense/></lensdatabase>", .malformed, "lensfun: unexpected element in <lensdatabase>")
        expect("unknown attribute", small.replacingOccurrences(of: "a=\"0.012\"", with: "a=\"0.012\" q=\"1\""), .malformed,
               "lensfun: unknown attribute on <distortion>")
        expect("nan", small.replacingOccurrences(of: "a=\"0.012\"", with: "a=\"nan\""), .malformed, "lensfun: bad number in distortion/a")
        expect("overflow", small.replacingOccurrences(of: "a=\"0.012\"", with: "a=\"1e999\""), .malformed, "lensfun: bad number in distortion/a")
        expect("no mount", "<lensdatabase><lens><model>x</model></lens></lensdatabase>", .malformed, "lensfun: missing lens/mount")
        expect("aspect below 1", small.replacingOccurrences(of: "3:2", with: "2:3"), .malformed, "lensfun: lens/aspect-ratio is out of range")
        expect("depth", "<lensdatabase>" + String(repeating: "<a>", count: 20) + String(repeating: "</a>", count: 20) + "</lensdatabase>", .limitExceeded,
               "nesting deeper than 16")
        expect("elements", "<lensdatabase>" + String(repeating: "<a/>", count: 100_001) + "</lensdatabase>", .limitExceeded, "more than 100000 elements")
        let oversize = S17Fixtures.failure { () throws(ParseFailure) in _ = try LensfunReader.parse(Data(count: (8 << 20) + 1)) }
        #expect(oversize?.kind == .limitExceeded, "size")
        expect("malformed", "<lensdatabase><lens></lensdatabase>", .malformed)
        expect("two roots", "<lensdatabase/><lensdatabase/>", .malformed)
        expect("text cap", "<lensdatabase><!--x-->" + String(repeating: "<a b=\"" + String(repeating: "y", count: 4000) + "\"/>", count: 1100) + "</lensdatabase>",
               .limitExceeded, "more than 4194304 bytes of text")
    }

    @Test("More typed rejections: wrong root, namespaces, text, duplicates, ranges, unknown models, reversed ranges")
    func moreRejections() throws {
        let small = try S17Fixtures.seedText("lensfun", "02-small.xml")
        #expect(failure("<lensdb/>")?.reason == "lensfun: the root element is not <lensdatabase>")
        #expect(failure("<lensdatabase xmlns=\"urn:x\"/>")?.reason == "lensfun: the root element is not <lensdatabase>")
        #expect(failure("<lensdatabase other=\"1\"/>")?.reason == "lensfun: unknown attribute on <lensdatabase>")
        #expect(failure("<lensdatabase version=\"1.5\"/>")?.reason == "lensfun: bad number in lensdatabase/version")
        #expect(failure("<lensdatabase>stray text</lensdatabase>")?.reason == "lensfun: text inside <lensdatabase>")
        #expect(failure("<lensdatabase><mount/></lensdatabase>")?.reason == "lensfun: missing mount/name")
        #expect(failure("<lensdatabase><camera><maker>M</maker><model>X</model><mount>A</mount><mount>B</mount><cropfactor>1</cropfactor></camera></lensdatabase>")?.reason
            == "lensfun: duplicate camera/mount")
        #expect(failure("<lensdatabase><camera><maker>M</maker><model>X</model><mount>A</mount></camera></lensdatabase>")?.reason == "lensfun: missing camera/cropfactor")
        #expect(failure("<lensdatabase><camera><maker>M</maker><model>X</model><mount>A</mount><cropfactor>0</cropfactor></camera></lensdatabase>")?.reason
            == "lensfun: camera/cropfactor is out of range")
        #expect(failure(small.replacingOccurrences(of: "model=\"ptlens\" focal=\"20\"", with: "model=\"ptlens9\" focal=\"20\"")) == ParseFailure(.unsupported, "lensfun: unknown distortion model"))
        #expect(failure(small.replacingOccurrences(of: "<type>equisolid</type>", with: "<type>hyperbolic</type>")) == ParseFailure(.unsupported, "lensfun: unknown lens type"))
        #expect(failure(small.replacingOccurrences(of: "<focal value=\"50\"/>", with: "<focal min=\"60\" max=\"50\"/>"))?.reason == "lensfun: lens focal range is reversed")
        #expect(failure(small.replacingOccurrences(of: "<aperture min=\"1.8\" max=\"22\"/>", with: "<aperture min=\"22\" max=\"1.8\"/>"))?.reason == "lensfun: lens aperture range is reversed")
        #expect(failure(small.replacingOccurrences(of: "k1=\"-0.6\"", with: "k1=\"-20000\""))?.reason == "lensfun: vignetting/k1 is out of range")
        #expect(failure(small.replacingOccurrences(of: "<maker>Testlens</maker>", with: "<maker>\(String(repeating: "m", count: 513))</maker>"))?.kind == .limitExceeded)
        #expect(failure(small.replacingOccurrences(of: "<model>Testlens 8mm Fish</model>", with: "<model> </model>"))?.reason == "lensfun: missing lens/model")
        // An accepted `acm` entry is kept with its model (the evaluator decides; S17a reports it unsupported).
        let acm = try LensfunReader.parse(Array(small.replacingOccurrences(of: "model=\"poly5\" focal=\"8\" k1=\"-0.03\" k2=\"0.004\"", with: "model=\"acm\" focal=\"8\" k1=\"-0.03\" k2=\"0.004\" k4=\"0.001\" k5=\"0.002\"").utf8))
        #expect(acm.lenses[2].distortion[0].model == .acm && acm.lenses[2].distortion[0].terms == [-0.03, 0.004, 0, 0.001, 0.002])
    }

    @Test("L-4 record caps: lenses, cameras, mounts, names and calibration entries per lens")
    func recordCaps() throws {
        var limits = LensfunLimits()
        limits.maximumLensesPerFile = 2
        limits.maximumCamerasPerFile = 1
        limits.maximumMountsPerFile = 1
        limits.maximumCalibrationEntriesPerLens = 3
        limits.maximumNamesPerEntry = 2
        let lens = "<lens><maker>M</maker><model>X</model><mount>A</mount></lens>"
        let camera = "<camera><maker>M</maker><model>X</model><mount>A</mount><cropfactor>1</cropfactor></camera>"
        #expect(failure("<lensdatabase>\(lens)\(lens)</lensdatabase>", limits: limits) == nil)
        #expect(failure("<lensdatabase>\(lens)\(lens)\(lens)</lensdatabase>", limits: limits) == ParseFailure(.limitExceeded, "lensfun: more than 2 lenses in one file"))
        #expect(failure("<lensdatabase>\(camera)\(camera)</lensdatabase>", limits: limits) == ParseFailure(.limitExceeded, "lensfun: more than 1 cameras in one file"))
        #expect(failure("<lensdatabase><mount><name>A</name></mount><mount><name>B</name></mount></lensdatabase>", limits: limits)?.kind == .limitExceeded)
        #expect(failure("<lensdatabase><lens><maker>M</maker><model>X</model><model lang='a'>Y</model><model lang='b'>Z</model><mount>A</mount></lens></lensdatabase>", limits: limits)
            == ParseFailure(.limitExceeded, "lensfun: more than 2 names in one entry"))
        let sample = "<distortion model=\"poly3\" focal=\"35\" k1=\"0.01\"/>"
        #expect(failure("<lensdatabase><lens><maker>M</maker><model>X</model><mount>A</mount><calibration>\(sample)\(sample)\(sample)</calibration></lens></lensdatabase>", limits: limits) == nil)
        #expect(failure("<lensdatabase><lens><maker>M</maker><model>X</model><mount>A</mount><calibration>\(sample)\(sample)</calibration><calibration>\(sample)\(sample)</calibration></lens></lensdatabase>", limits: limits)
            == ParseFailure(.limitExceeded, "lensfun: more than 3 calibration entries on one lens"))
        let standard = LensfunLimits.standard
        #expect(standard.maximumLensesPerFile == 20_000 && standard.maximumFiles == 256 && standard.xml.maximumBytes == 8 << 20)
    }

    @Test("The pinned Lensfun database (bbd4332a): all 56 files parse; 1,569 lenses, 1,057 cameras, 52 mounts; the kit's entries are as recorded",
          .enabled(if: S17Fixtures.pinnedDatabase != nil, "needs the pinned database: Scripts/fetch-lens-database.sh (NOT RUN otherwise)"))
    func pinnedDatabase() throws {
        let folder = try #require(S17Fixtures.pinnedDatabase)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).filter { $0.hasSuffix(".xml") }.sorted()
        #expect(names.count == 56)
        var database = LensfunDatabase()
        let clock = ContinuousClock()
        let start = clock.now
        for name in names {
            let bytes = [UInt8](try Data(contentsOf: folder.appending(path: name)))
            database.add(try LensfunReader.parse(bytes, fileName: name))
        }
        let elapsed = clock.now - start
        print("S17a pinned database: files=\(database.fileCount) lenses=\(database.lenses.count) cameras=\(database.cameras.count) mounts=\(database.mounts.count) seconds=\(elapsed)")
        #expect(database.lenses.count == 1569 && database.cameras.count == 1057 && database.mounts.count == 52, "the counts of an independent ElementTree inventory")
        let r7 = database.cameras.filter { $0.primaryModel == "Canon EOS R7" }
        #expect(r7.count == 1 && r7.first?.mount == "Canon RF" && r7.first?.cropFactor == 1.613)
        let rf = try #require(database.lenses.first { $0.primaryModel == "Canon RF 100-400mm F5.6-8 IS USM" })
        #expect(rf.mounts == ["Canon RF"] && rf.cropFactor == 1.0 && rf.distortion.count == 6 && rf.tca.count == 6 && rf.vignetting.count == 72)
        let sigma = try #require(database.lenses.first { $0.primaryModel == "Sigma 17-40mm F1.8 DC | Art 025" })
        #expect(sigma.mounts == ["Canon RF"] && sigma.cropFactor == 1.6 && sigma.distortion.count == 9 && sigma.tca.isEmpty && sigma.vignetting.count == 43)
        let sigma56 = try #require(database.lenses.first { $0.primaryModel == "Sigma 56mm F1.4 DC DN | Contemporary 018" })
        #expect(!sigma56.mounts.contains("Canon RF") && sigma56.cropFactor == 1.534)
        // No entry in the pinned files uses a model this build does not evaluate.
        #expect(!database.lenses.contains { lens in lens.distortion.contains { $0.model == .acm } || lens.tca.contains { $0.model == .acm } || lens.vignetting.contains { $0.model == .acm } })
    }
}
