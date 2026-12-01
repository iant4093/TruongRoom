import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging
import PhotoParsers
import Testing

/// Fixtures of the S17a imaging suites: the project-made synthetic database and manifest, and the
/// pinned Lensfun database when it is installed.
enum S17Lens {
    static func seed(_ folder: String, _ name: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/\(folder)/\(name)", directoryHint: .notDirectory)))
    }

    /// The synthetic database (`lensfun/02-small.xml`) with the synthetic manifest
    /// (`lens-manifest/01-small.json`: one same-optics alias, one qualified vignetting row, one dispute).
    static func synthetic(extraXML: [String] = []) throws -> LoadedLensDatabase {
        let manifest = try LensProfileManifestParser.parse(try seed("lens-manifest", "01-small.json"))
        var database = LensfunDatabase()
        database.add(try LensfunReader.parse(try seed("lensfun", "02-small.xml"), fileName: "02-small.xml"))
        for (index, text) in extraXML.enumerated() {
            database.add(try LensfunReader.parse(Array(text.utf8), fileName: "extra-\(index).xml"))
        }
        return LoadedLensDatabase(manifest: manifest, source: try #require(manifest.source("lensfun-test")), database: database)
    }

    /// `TR_LENS_DATABASE` (Scripts/test-unit.sh sets it after verifying the hashes), else the
    /// repository's committed copy (`Resources/LensDatabase`).
    static let pinnedFolder: URL? = {
        let named = ProcessInfo.processInfo.environment["TR_LENS_DATABASE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        let folder = named ?? repositoryRoot.appending(path: "Resources/LensDatabase/lensfun-bbd4332a", directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: folder.appending(path: "mil-canon.xml").path(percentEncoded: false)) ? folder : nil
    }()

    /// A resources folder laid out like the app bundle's (the committed manifest plus a clone of
    /// the pinned database), in the Git-ignored TestWork/.
    static func bundleLikeResources() throws -> URL {
        let pinned = try #require(pinnedFolder)
        let root = repositoryRoot.appending(path: "TestWork/S17a/package-tests/resources-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let manifests = root.appending(path: "ProfileManifests", directoryHint: .isDirectory)
        let databases = root.appending(path: "LensDatabase", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: manifests, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: databases, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: repositoryRoot.appending(path: "Resources/ProfileManifests/lens-profiles.json"), to: manifests.appending(path: "lens-profiles.json")
        )
        try FileManager.default.copyItem(at: pinned, to: databases.appending(path: "lensfun-bbd4332a", directoryHint: .isDirectory))
        return root
    }

    /// The pinned database loaded and verified through the production store, once per process.
    static let pinned: LoadedLensDatabase? = {
        guard pinnedFolder != nil, let resources = try? bundleLikeResources() else { return nil }
        defer { try? FileManager.default.removeItem(at: resources) }
        return try? LensDatabaseStore.load(resources: resources)
    }()

    static func lens(_ database: LensfunDatabase, named name: String) throws -> LensfunLens {
        let hits = database.lenses.filter { lens in lens.models.contains { $0.value == name } }
        try #require(hits.count == 1, "exactly one database lens named \(name): \(hits.count)")
        return hits[0]
    }

    static let evidenceFolder = ProcessInfo.processInfo.environment["TR_S17_EVIDENCE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

    static func writeEvidence(_ object: [String: Any], name: String) throws {
        let folder = evidenceFolder ?? repositoryRoot.appending(path: "TestWork/S17a/package-tests", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appending(path: name))
    }
}

/// L-1: Lensfun's own published regression vectors (tests/test_modifier_regression.cpp at commit
/// bbd4332a; numbers only, no Lensfun code) through this project's reader, interpolation and
/// evaluator, and the brief's C-1 normalization vectors for the user's two exact-match lenses.
/// Nothing here corrects a pixel; S17b connects the evaluator to the render graph.
@Suite("S17a L-1 Lensfun regression vectors", .serialized)
struct S17LensfunRegressionTests {
    static let points: [(Double, Double)] = [(0, 0), (751, 497), (810, 937), (1270, 100)]
    static let tolerance = 5e-4   // pixels; Lensfun's own tolerance is 1e-3
    static let olympus = "Olympus Zuiko Digital ED 14-42mm f/3.5-5.6"

    struct DistortionVector: Sendable, CustomTestStringConvertible {
        let name: String
        let lens: String
        let focal: Double
        let crop: Double
        let expectedX: [Double]
        let expectedY: [Double]
        var testDescription: String { name }
    }

    static let distortionVectors = [
        DistortionVector(name: "poly3", lens: "smc Pentax-DA 50-200mm f/4-5.6 DA ED", focal: 80.89, crop: 1.534,
                         expectedX: [-14.016061, 751.0, 810.27203, 1275.1655], expectedY: [-9.3409109, 497.0, 938.96729, 96.035286]),
        DistortionVector(name: "poly5", lens: "Canon PowerShot G12 & compatibles (Standard)", focal: 10.89, crop: 4.6,
                         expectedX: [28.805828, 751.0, 809.50531, 1260.1396], expectedY: [19.197506, 497.0, 933.42279, 107.56808]),
        DistortionVector(name: "ptlens", lens: "Pentax-F 28-80mm f/3.5-4.5", focal: 30.89, crop: 1.534,
                         expectedX: [29.019449, 750.99969, 808.74231, 1255.1388], expectedY: [19.339846, 497.00046, 927.90521, 111.40639]),
    ]

    @Test("L-1 vectors 1–3: distortion (poly3, poly5, ptlens) on a 1500 × 1000 frame",
          .enabled(if: S17Lens.pinned != nil, "needs the pinned database: Scripts/fetch-lens-database.sh (NOT RUN otherwise)"),
          arguments: S17LensfunRegressionTests.distortionVectors)
    func distortion(_ vector: DistortionVector) throws {
        let database = try #require(S17Lens.pinned).database
        let lens = try S17Lens.lens(database, named: vector.lens)
        #expect(LensfunInterpolation.cropUsable(calibrationCrop: lens.cropFactor, imageCrop: vector.crop))
        let (sample, _) = try #require(LensfunInterpolation.distortion(lens, focal: vector.focal))
        var evaluator = LensfunEvaluator(lens: lens, realFocal: sample.realFocal, imageCrop: vector.crop, width: 1500, height: 1000)
        let supported = evaluator.setDistortion(sample)
        #expect(supported)
        var worst = 0.0
        for (index, point) in Self.points.enumerated() {
            let source = evaluator.sourceCoordinates(x: point.0, y: point.1)
            worst = max(worst, abs(source.greenX - vector.expectedX[index]), abs(source.greenY - vector.expectedY[index]))
        }
        print("S17a L-1 distortion \(vector.name): worst |error| = \(worst) px")
        #expect(worst <= Self.tolerance, "\(vector.name): worst error \(worst) px")
    }

    @Test("L-1 vector 4: pa vignetting applied cumulatively to a 16-bit value in 22.10 fixed point",
          .enabled(if: S17Lens.pinned != nil, "needs the pinned database: Scripts/fetch-lens-database.sh (NOT RUN otherwise)"))
    func vignetting() throws {
        let database = try #require(S17Lens.pinned).database
        let lens = try S17Lens.lens(database, named: Self.olympus)
        guard case .sample(let sample, _) = LensfunInterpolation.vignetting(lens, focal: 17.89, aperture: 5.0, distance: 1000) else {
            Issue.record("no vignetting sample")
            return
        }
        let realFocal = LensfunInterpolation.distortion(lens, focal: 17.89)?.0.realFocal ?? 17.89
        var evaluator = LensfunEvaluator(lens: lens, realFocal: realFocal, imageCrop: 2.0, width: 1500, height: 1000)
        let supported = evaluator.setVignetting(sample)
        #expect(supported)
        // The reference test reuses one pixel buffer, so the gains accumulate.
        var pixel = 16000
        var values: [Int] = []
        for point in Self.points {
            let gain = min(Int(evaluator.devignettingGain(x: point.0, y: point.1) * 1024.0), 31 << 10)
            pixel = min(max((pixel * gain + 512) >> 10, 0), 65535)
            values.append(pixel)
        }
        #expect(values == [22406, 22406, 24156, 28803])
    }

    @Test("L-1 vectors 5–6: poly3 lateral chromatic aberration at 17.89 mm and 26.89 mm (red, green and blue positions)",
          .enabled(if: S17Lens.pinned != nil, "needs the pinned database: Scripts/fetch-lens-database.sh (NOT RUN otherwise)"),
          arguments: [
              (17.89, [[-0.08681729, -0.05789410, 0.00002450, -0.00001032, -0.02400517, -0.01601936],
                       [751.00061035, 496.99899292, 751.0, 497.0, 751.0, 497.0],
                       [810.01995850, 937.14440918, 810.0, 937.0, 810.00042725, 937.00305176],
                       [1270.12915039, 99.90086365, 1270.0, 100.00000763, 1270.00854492, 99.99343872]]),
              (26.89, [[-0.05537901, -0.03692452, 0.00002450, -0.00001032, 0.01445518, 0.00962087],
                       [751.00061035, 496.99902344, 751.0, 497.0, 750.99981689, 497.00030518],
                       [810.01898193, 937.13732910, 810.0, 937.0, 809.99389648, 936.95599365],
                       [1270.11572266, 99.91123199, 1270.0, 100.00000763, 1269.96374512, 100.02780914]]),
          ] as [(Double, [[Double]])])
    func chromaticAberration(_ focal: Double, _ expected: [[Double]]) throws {
        let database = try #require(S17Lens.pinned).database
        let lens = try S17Lens.lens(database, named: Self.olympus)
        let (sample, _) = try #require(LensfunInterpolation.tca(lens, focal: focal))
        let realFocal = LensfunInterpolation.distortion(lens, focal: focal)?.0.realFocal ?? focal
        var evaluator = LensfunEvaluator(lens: lens, realFocal: realFocal, imageCrop: 2.0, width: 1500, height: 1000)
        let supported = evaluator.setTCA(sample)
        #expect(supported)
        var worst = 0.0
        for (index, point) in Self.points.enumerated() {
            let source = evaluator.sourceCoordinates(x: point.0, y: point.1)
            let values = [source.redX, source.redY, source.greenX, source.greenY, source.blueX, source.blueY]
            for (value, wanted) in zip(values, expected[index]) { worst = max(worst, abs(value - wanted)) }
        }
        print("S17a L-1 tca poly3 @\(focal): worst |error| = \(worst) px")
        #expect(worst <= Self.tolerance, "worst error \(worst) px")
    }

    @Test("C-1: normalization vectors for the 17-40 at 40 mm and the RF100-400 at 100 mm on an R7 frame (6960 × 4640, crop 1.613)",
          .enabled(if: S17Lens.pinned != nil, "needs the pinned database: Scripts/fetch-lens-database.sh (NOT RUN otherwise)"))
    func kitNormalization() throws {
        let database = try #require(S17Lens.pinned).database
        let sigma = try S17Lens.lens(database, named: "Sigma 17-40mm F1.8 DC | Art 025")
        let (sigmaSample, sigmaNote) = try #require(LensfunInterpolation.distortion(sigma, focal: 40))
        var sigmaEvaluator = LensfunEvaluator(lens: sigma, realFocal: sigmaSample.realFocal, imageCrop: 1.613, width: 6960, height: 4640)
        sigmaEvaluator.setDistortion(sigmaSample)
        let corner = sigmaEvaluator.sourceCoordinates(x: 0, y: 0)
        #expect(abs(corner.greenX + 200.366) <= 1e-3 && abs(corner.greenY + 133.568) <= 1e-3 && !sigmaNote.outsideCalibratedRange, "\(corner)")
        #expect(LensfunInterpolation.tca(sigma, focal: 40) == nil, "the 17-40 has no lateral CA data")

        let rf = try S17Lens.lens(database, named: "Canon RF 100-400mm F5.6-8 IS USM")
        let (distortion, _) = try #require(LensfunInterpolation.distortion(rf, focal: 100))
        let (tca, _) = try #require(LensfunInterpolation.tca(rf, focal: 100))
        guard case .sample(let vignetting, _) = LensfunInterpolation.vignetting(rf, focal: 100, aperture: 5.6, distance: 1000) else {
            Issue.record("no vignetting sample")
            return
        }
        var evaluator = LensfunEvaluator(lens: rf, realFocal: distortion.realFocal, imageCrop: 1.613, width: 6960, height: 4640)
        evaluator.setDistortion(distortion)
        evaluator.setTCA(tca)
        evaluator.setVignetting(vignetting)
        let source = evaluator.sourceCoordinates(x: 0, y: 0)
        #expect(abs(source.greenX + 31.187) <= 1e-3 && abs(source.greenY + 20.790) <= 1e-3, "\(source)")
        #expect(abs(source.redX - source.greenX + 0.573) <= 1e-3 && abs(source.redY - source.greenY + 0.382) <= 1e-3)
        #expect(abs(source.blueX - source.greenX - 0.308) <= 1e-3 && abs(source.blueY - source.greenY - 0.205) <= 1e-3)
        #expect(abs(log2(evaluator.devignettingGain(x: 0, y: 0)) - 0.330) <= 5e-4)
    }
}

/// L-2 (formula half): ten checks derived from the documented formulas, not from Lensfun output,
/// on the project-made synthetic database (its invented numbers are the expected values).
@Suite("S17a independent formula checks")
struct S17LensFormulaTests {
    static let width = 3000
    static let height = 2000
    /// Half the short side in pixels of a 3:2 frame whose crop and aspect equal the calibration's.
    static let halfShortSide = (Double(width * width + height * height)).squareRoot() / (1.5 * 1.5 + 1).squareRoot() / 2
    static let centerX = Double(width - 1) / 2
    static let centerY = Double(height - 1) / 2

    @Test("1 ptlens: source radius = H·u·(a u³ + b u² + c u + d), u = ρ/(H d), d = 1 − a − b − c")
    func ptlens() throws {
        let zoom = try S17Lens.synthetic().database.lenses[0]
        let (sample, note) = try #require(LensfunInterpolation.distortion(zoom, focal: 20))
        var evaluator = LensfunEvaluator(lens: zoom, realFocal: sample.realFocal, imageCrop: 1.6, width: Self.width, height: Self.height)
        let supported = evaluator.setDistortion(sample)
        #expect(supported && !note.outsideCalibratedRange)
        let (a, b, c) = (0.012, -0.036, 0.018)
        let d = 1 - a - b - c
        for radius in [100.0, 500.0, 900.0, 1400.0] {
            let source = evaluator.sourceCoordinates(x: Self.centerX + radius, y: Self.centerY)
            let u = radius / Self.halfShortSide / d
            let expected = Self.halfShortSide * u * (a * u * u * u + b * u * u + c * u + d)
            #expect(abs(source.greenX - Self.centerX - expected) < 1e-9 && abs(source.greenY - Self.centerY) < 1e-9, "radius \(radius)")
        }
    }

    @Test("2 poly3 and 3 centre offset: source radius = H·u·(k1 u² + d), d = 1 − k1, about (W−1)/2 + x·min(W−1, H−1)/2")
    func poly3AndCenter() throws {
        let prime = try S17Lens.synthetic().database.lenses[1]
        let (sample, _) = try #require(LensfunInterpolation.distortion(prime, focal: 50))
        var evaluator = LensfunEvaluator(lens: prime, realFocal: sample.realFocal, imageCrop: 1.0, width: Self.width, height: Self.height)
        evaluator.setDistortion(sample)
        let cx = evaluator.centerX / evaluator.normScale
        let cy = evaluator.centerY / evaluator.normScale
        #expect(abs(cx - (1499.5 + 999.5 * 0.01)) < 1e-9 && abs(cy - (999.5 - 999.5 * 0.02)) < 1e-9, "the smaller dimension spans 2")
        let k1 = -0.004
        let d = 1 - k1
        for radius in [100.0, 700.0, 1300.0] {
            let source = evaluator.sourceCoordinates(x: cx + radius, y: cy)
            let u = radius / Self.halfShortSide / d
            #expect(abs(source.greenX - cx - Self.halfShortSide * u * (k1 * u * u + d)) < 1e-9, "radius \(radius)")
        }
    }

    @Test("4 poly5 with a measured real focal length: r_d = r_u (1 + k1 r_u² + k2 r_u⁴), r_u in units of the calibration half short side")
    func poly5() throws {
        let fisheye = try S17Lens.synthetic().database.lenses[2]
        let (sample, _) = try #require(LensfunInterpolation.distortion(fisheye, focal: 8))
        #expect(sample.realFocal == 8.2)
        var evaluator = LensfunEvaluator(lens: fisheye, realFocal: sample.realFocal, imageCrop: 1.6, width: Self.width, height: Self.height)
        evaluator.setDistortion(sample)
        let halfShortMM = LensfunInterpolation.fullFrameDiagonal / 1.6 / (1.5 * 1.5 + 1).squareRoot() / 2
        let diagonalPixels = (Double(Self.width * Self.width + Self.height * Self.height)).squareRoot()
        for radius in [100.0, 700.0, 1300.0] {
            let u = radius * (LensfunInterpolation.fullFrameDiagonal / 1.6) / diagonalPixels / halfShortMM
            let source = evaluator.sourceCoordinates(x: Self.centerX + radius, y: Self.centerY)
            #expect(abs(source.greenX - Self.centerX - radius * (1 - 0.03 * u * u + 0.004 * u * u * u * u)) < 1e-9, "radius \(radius)")
        }
    }

    @Test("5 crop gate and 6 interpolation: exact sample, interior Hermite with the 1/f law, clamped ends flagged")
    func cropGateAndInterpolation() throws {
        let zoom = try S17Lens.synthetic().database.lenses[0]
        #expect(!LensfunInterpolation.cropUsable(calibrationCrop: zoom.cropFactor, imageCrop: 1.0), "1.0 ÷ 1.6 < 0.96")
        #expect(LensfunInterpolation.cropUsable(calibrationCrop: zoom.cropFactor, imageCrop: 1.6 * 0.96))
        #expect(!LensfunInterpolation.cropUsable(calibrationCrop: zoom.cropFactor, imageCrop: 1.6 * 0.9599))
        #expect(LensfunInterpolation.cropUsable(calibrationCrop: 1.0, imageCrop: 1.613) && LensfunInterpolation.cropUsable(calibrationCrop: 1.534, imageCrop: 1.613))

        let (exact, exactNote) = try #require(LensfunInterpolation.distortion(zoom, focal: 35))
        #expect(exact.terms == [0.005, -0.012, 0.006, 0, 0] && !exactNote.outsideCalibratedRange)
        // a at 27.5 mm: between 35 (t = 0) and 20 (t = 1); the outer sample above is 60, none below.
        let (middle, middleNote) = try #require(LensfunInterpolation.distortion(zoom, focal: 27.5))
        let y1 = 0.0 * 60, y2 = 0.005 * 35, y3 = 0.012 * 20
        let t = (27.5 - 35) / (20.0 - 35)
        let tangent2 = (y3 - y1) * 0.5, tangent3 = y3 - y2
        let hermite = (2 * t * t * t - 3 * t * t + 1) * y2 + (t * t * t - 2 * t * t + t) * tangent2 + (-2 * t * t * t + 3 * t * t) * y3 + (t * t * t - t * t) * tangent3
        #expect(abs(middle.terms[0] - hermite / 27.5) < 1e-12 && abs(middle.terms[0] - 0.0077954545454545455) < 1e-12 && !middleNote.outsideCalibratedRange)
        #expect(middle.model == .ptlens && middle.focal == 27.5 && abs(middle.realFocal - 26.968125) < 1e-9, "the real focal length is interpolated too (independent Python value)")
        let (long, longNote) = try #require(LensfunInterpolation.distortion(zoom, focal: 80))
        let (short, shortNote) = try #require(LensfunInterpolation.distortion(zoom, focal: 10))
        #expect(long.terms == [0, 0.008, -0.003, 0, 0] && longNote.outsideCalibratedRange, "80 mm uses the 60 mm sample, flagged; never extrapolated")
        #expect(short.terms == [0.012, -0.036, 0.018, 0, 0] && shortNote.outsideCalibratedRange)
        // Lateral CA between two samples: the linear scales interpolate directly, the others with 1/f.
        let (tca, tcaNote) = try #require(LensfunInterpolation.tca(zoom, focal: 40))
        #expect(abs(tca.terms[0] - 1.000175) < 1e-12 && abs(tca.terms[1] - 0.999825) < 1e-12 && abs(tca.terms[4] + 5e-6) < 1e-15
            && abs(tca.terms[5] - 7.5e-6) < 1e-15 && !tcaNote.outsideCalibratedRange)
        let telephoto = try S17Lens.synthetic().database.lenses[4]
        #expect(LensfunInterpolation.distortion(telephoto, focal: 85)?.0.terms[0] == 0.002)
        #expect(LensfunInterpolation.tca(telephoto, focal: 85) == nil, "no lateral CA data")
    }

    @Test("7 lateral CA: linear is a pure scale about the centre; poly3 is r (b r² + c r + v) on the green point")
    func chromaticAberration() throws {
        let database = try S17Lens.synthetic().database
        let prime = database.lenses[1]
        let (linear, _) = try #require(LensfunInterpolation.tca(prime, focal: 50))
        var evaluator = LensfunEvaluator(lens: prime, realFocal: 50 * 1.004, imageCrop: 1.0, width: Self.width, height: Self.height)
        let linearSupported = evaluator.setTCA(linear)
        #expect(linearSupported)
        let cx = evaluator.centerX / evaluator.normScale
        let cy = evaluator.centerY / evaluator.normScale
        let source = evaluator.sourceCoordinates(x: 2900, y: 1900)
        #expect(abs(source.greenX - 2900) < 1e-9 && abs(source.greenY - 1900) < 1e-9)
        #expect(abs(source.redX - (cx + (2900 - cx) * 1.0004)) < 1e-9 && abs(source.redY - (cy + (1900 - cy) * 1.0004)) < 1e-9)
        #expect(abs(source.blueX - (cx + (2900 - cx) * 0.9996)) < 1e-9 && abs(source.blueY - (cy + (1900 - cy) * 0.9996)) < 1e-9)

        let zoom = database.lenses[0]
        let (poly, _) = try #require(LensfunInterpolation.tca(zoom, focal: 20))
        let (distortion, _) = try #require(LensfunInterpolation.distortion(zoom, focal: 20))
        var zoomEvaluator = LensfunEvaluator(lens: zoom, realFocal: distortion.realFocal, imageCrop: 1.6, width: Self.width, height: Self.height)
        let polySupported = zoomEvaluator.setTCA(poly)
        #expect(polySupported)
        let radius = 1200.0
        let u = radius / Self.halfShortSide
        let shifted = zoomEvaluator.sourceCoordinates(x: Self.centerX + radius, y: Self.centerY)
        #expect(abs(shifted.redX - Self.centerX - radius * (-0.00002 * u * u + 1.00025)) < 1e-9)
        #expect(abs(shifted.blueX - Self.centerX - radius * (0.00003 * u * u + 0.99975)) < 1e-9)
        #expect(abs(shifted.greenX - Self.centerX - radius) < 1e-9)
    }

    @Test("8 pa vignetting: r = 1 at the calibration half-diagonal; 9 a larger image crop shrinks the radius; 10 inverse-distance weighting and its range flags")
    func vignetting() throws {
        let zoom = try S17Lens.synthetic().database.lenses[0]
        guard case .sample(let sample, let note) = LensfunInterpolation.vignetting(zoom, focal: 20, aperture: 2.8, distance: 1000) else {
            Issue.record("no sample")
            return
        }
        #expect(sample.terms == [-0.6, 0.12, -0.03] && !note.outsideCalibratedRange, "an exact sample is used as it is")
        let (distortion, _) = try #require(LensfunInterpolation.distortion(zoom, focal: 20))
        var evaluator = LensfunEvaluator(lens: zoom, realFocal: distortion.realFocal, imageCrop: 1.6, width: Self.width, height: Self.height)
        let supported = evaluator.setVignetting(sample)
        #expect(supported)
        let halfDiagonal = (Double(Self.width * Self.width + Self.height * Self.height)).squareRoot() / 2
        for (x, y) in [(0.0, 0.0), (Self.centerX + 700, Self.centerY + 300), (Double(Self.width - 1), Self.centerY)] {
            let r2 = ((x - Self.centerX) * (x - Self.centerX) + (y - Self.centerY) * (y - Self.centerY)) / (halfDiagonal * halfDiagonal)
            let expected = 1 / (1 - 0.6 * r2 + 0.12 * r2 * r2 - 0.03 * r2 * r2 * r2)
            #expect(abs(evaluator.devignettingGain(x: x, y: y) - expected) < 1e-12)
        }
        // The same lens on a crop 2.0 image: the corner sits at 1.6/2.0 of the calibration half-diagonal.
        var cropped = LensfunEvaluator(lens: zoom, realFocal: distortion.realFocal, imageCrop: 2.0, width: Self.width, height: Self.height)
        cropped.setVignetting(sample)
        let corner = 1.6 / 2.0 * (Double((Self.width - 1) * (Self.width - 1) + (Self.height - 1) * (Self.height - 1))).squareRoot()
            / (Double(Self.width * Self.width + Self.height * Self.height)).squareRoot()
        #expect(abs(cropped.devignettingGain(x: 0, y: 0) - 1 / (1 - 0.6 * corner * corner + 0.12 * pow(corner, 4) - 0.03 * pow(corner, 6))) < 1e-12)

        // f/5.6 lies between the f/2.8 and f/8 samples: interpolated, not flagged.
        guard case .sample(let between, let betweenNote) = LensfunInterpolation.vignetting(zoom, focal: 20, aperture: 5.6, distance: 1000) else {
            Issue.record("no f/5.6 sample")
            return
        }
        #expect(!betweenNote.outsideCalibratedRange && between.terms[0] < -0.25 && between.terms[0] > -0.6)
        #expect(abs(between.terms[0] + 0.25530713690245055) < 1e-12 && abs(between.terms[1] - 0.031374021991312916) < 1e-12, "independent Python value")
        // f/2 is outside the calibrated f/2.8–8: still weighted from the samples, and flagged.
        guard case .sample(_, let wideNote) = LensfunInterpolation.vignetting(zoom, focal: 20, aperture: 2.0, distance: 1000) else {
            Issue.record("no f/2 sample")
            return
        }
        #expect(wideNote.outsideCalibratedRange)
        // f/1.4 and a 2 cm focus distance are more than one unit from every sample: no vignetting data.
        #expect(LensfunInterpolation.vignetting(zoom, focal: 20, aperture: 1.4, distance: 1000) == .noNearbySample)
        #expect(LensfunInterpolation.vignetting(zoom, focal: 20, aperture: 2.8, distance: 0.02) == .noNearbySample)
        #expect(LensfunInterpolation.vignetting(zoom, focal: 20, aperture: 0, distance: 1000) == .unavailable)
        let prime = try S17Lens.synthetic().database.lenses[1]
        #expect(LensfunInterpolation.vignetting(prime, focal: 50, aperture: 2, distance: 1000) == .unavailable)
        // Models this build does not evaluate are refused, not approximated.
        var acm = LensfunDistortion()
        acm.model = .acm
        var refused = LensfunEvaluator(lens: zoom, realFocal: 20, imageCrop: 1.6, width: Self.width, height: Self.height)
        let acmSupported = refused.setDistortion(acm)
        let untouched = refused.sourceCoordinates(x: 10, y: 20)
        #expect(!acmSupported && abs(untouched.greenX - 10) < 1e-9 && abs(untouched.greenY - 20) < 1e-9 && abs(untouched.redX - 10) < 1e-9)
    }
}
