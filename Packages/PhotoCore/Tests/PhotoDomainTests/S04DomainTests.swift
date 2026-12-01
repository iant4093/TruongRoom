import Foundation
import Testing
@testable import PhotoDomain

/// S04 domain rules: OP-EXPOSURE-1 parameter validation and quantization (B3), the exposure
/// recipe element and EV 0 identity bytes, the orientation transform on asymmetric buffers
/// (A3, expectations derived by hand from the EXIF definition), view geometry and the
/// decode configuration's deterministic encoding.
@Suite("S04 domain: exposure, recipe element, orientation, geometry, decode config")
struct S04DomainTests {
    // MARK: B3 validation and quantization

    @Test("B3: NaN, ±∞ and |EV| > 5 are invalidInput before any graph runs; ±5 and 0 are valid")
    func exposureValidation() throws {
        for bad in [Double.nan, .infinity, -.infinity, 5.01, -5.01, 1e9] {
            let error = caughtPhotoError { _ = try ExposureValue(validating: bad) }
            #expect(error?.code == .invalidInput, "\(bad)")
        }
        #expect(try ExposureValue(validating: 5).hundredths == 500)
        #expect(try ExposureValue(validating: -5).hundredths == -500)
        #expect(try ExposureValue(validating: 0).isIdentity)
        #expect(try ExposureValue(validating: -0.0).hundredths == 0)
        #expect(caughtPhotoError { _ = try ExposureValue(hundredths: 501) }?.code == .invalidInput)
    }

    @Test("Quantization to 0.01 EV (nearest, ties away from zero); clamping constructor for the UI")
    func quantization() throws {
        #expect(try ExposureValue(validating: 0.374).hundredths == 37)
        #expect(try ExposureValue(validating: 0.375).hundredths == 38)
        #expect(try ExposureValue(validating: -0.375).hundredths == -38)
        #expect(try ExposureValue(validating: 0.37).hundredths == 37)
        #expect(ExposureValue.clamped(7.3)?.hundredths == 500)
        #expect(ExposureValue.clamped(-99)?.hundredths == -500)
        #expect(ExposureValue.clamped(.nan) == nil)
        #expect(ExposureValue.zero.adding(hundredths: 10).hundredths == 10)
        #expect(ExposureValue.clamping(hundredths: 499).adding(hundredths: 10).hundredths == 500)
    }

    @Test("The linear scale is exp2(EV) in Double rounded once to Float, for every representable value")
    func linearScaleIsExactExp2() throws {
        for hundredths in ExposureValue.minimumHundredths...ExposureValue.maximumHundredths {
            let value = try ExposureValue(hundredths: hundredths)
            #expect(value.linearScale == Float(exp2(Double(hundredths) / 100)))
        }
        #expect(ExposureValue.zero.linearScale == 1)
        #expect(try ExposureValue(hundredths: 500).linearScale == 32)
        #expect(try ExposureValue(hundredths: -500).linearScale == 1.0 / 32)
    }

    @Test("Display text and typed-value parsing ([-+]d(.dd), unit optional, clamps)")
    func textAndParsing() throws {
        #expect(try ExposureValue(hundredths: 37).displayText == "+0.37")
        #expect(try ExposureValue(hundredths: -150).displayText == "-1.50")
        #expect(try ExposureValue(hundredths: 5).displayText == "+0.05")
        #expect(ExposureValue.zero.displayText == "0.00")
        #expect(try ExposureValue(hundredths: 37).accessibilityText == "+0.37 EV")
        let parsed: [(String, Int?)] = [
            ("-0.37", -37), ("+1.5", 150), ("2", 200), (".5", 50), ("0.37 EV", 37), ("\u{2212}1.25", -125),
            ("9", 500), ("-12.00", -500), ("abc", nil), ("1.234", nil), ("1.", nil), ("", nil), ("--1", nil), ("1e2", nil),
        ]
        for (text, expected) in parsed {
            #expect(ExposureValue.parse(text)?.hundredths == expected, "\(text)")
        }
    }

    // MARK: Recipe element (identity bytes)

    @Test("EV 0: the transient recipe's bytes equal the S03 baseline bytes (so its hash is the head's)")
    func identityRecipeBytes() throws {
        let asset = try AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")
        let baseline = BaselineRecipe(sourceAssetID: asset)
        let head = try RecipeEncoder.encode(baseline)
        #expect(try DevelopRecipe(baseline: baseline, exposure: .zero).encoded() == head)
        // S05: a pinned recipe at EV 0 is still the same bytes only when unpinned: pinning
        // happens with the first edit, never on an identity value.
        let pinned = DevelopRecipe(baseline: baseline, exposure: .zero).pinning(providerID: "apple.cirawfilter", decoderVersion: "9")
        #expect(try pinned.encoded() != head)
    }

    @Test("EV ≠ 0 adds exactly one ordered exposure element {id, params.ev, version}")
    func exposureElementBytes() throws {
        let asset = try AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: try ExposureValue(hundredths: 37))
        let text = String(decoding: try recipe.encoded(), as: UTF8.self)
        #expect(text.contains(#""operations":[{"id":"exposure","params":{"ev":0.37},"version":1}]"#), "\(text)")
        let negative = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: try ExposureValue(hundredths: -500))
        #expect(String(decoding: try negative.encoded(), as: UTF8.self).contains(#""params":{"ev":-5}"#))
        #expect(try recipe.encoded() == recipe.encoded(), "deterministic")
    }

    // MARK: A3 orientation on asymmetric buffers

    /// Stored 5×3 buffer 0…14; expected displayed layouts derived by hand from the EXIF
    /// definition (row 0 / column 0 placement), independent of the implementation.
    static let expectedOriented: [Int: (width: Int, height: Int, pixels: [Int])] = [
        1: (5, 3, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14]),
        2: (5, 3, [4, 3, 2, 1, 0, 9, 8, 7, 6, 5, 14, 13, 12, 11, 10]),
        3: (5, 3, [14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0]),
        4: (5, 3, [10, 11, 12, 13, 14, 5, 6, 7, 8, 9, 0, 1, 2, 3, 4]),
        5: (3, 5, [0, 5, 10, 1, 6, 11, 2, 7, 12, 3, 8, 13, 4, 9, 14]),
        6: (3, 5, [10, 5, 0, 11, 6, 1, 12, 7, 2, 13, 8, 3, 14, 9, 4]),
        7: (3, 5, [14, 9, 4, 13, 8, 3, 12, 7, 2, 11, 6, 1, 10, 5, 0]),
        8: (3, 5, [4, 9, 14, 3, 8, 13, 2, 7, 12, 1, 6, 11, 0, 5, 10]),
    ]

    @Test("A3: orient(exif) maps a 5×3 Float32 buffer exactly as the EXIF definition says, for 1…8")
    func orientationMapping() {
        let stored = (0..<15).map(Float.init)
        for orientation in ExifOrientation.allCases {
            let result = orientation.orient(stored, width: 5, height: 3)
            let expected = Self.expectedOriented[orientation.rawValue]!
            #expect(result.width == expected.width && result.height == expected.height, "\(orientation)")
            #expect(result.pixels == expected.pixels.map(Float.init), "\(orientation): \(result.pixels)")
            let size = orientation.orientedSize(width: 5, height: 3)
            #expect(size.width == expected.width && size.height == expected.height)
        }
        #expect(ExifOrientation(normalizing: 0) == .up && ExifOrientation(normalizing: 9) == .up)
        #expect(ExifOrientation(normalizing: 6) == .right)
    }

    @Test("A3: the eight orientations are distinct permutations (no two agree on an asymmetric square)")
    func orientationsDistinct() {
        let stored = (0..<16).map { $0 }
        let layouts = ExifOrientation.allCases.map { $0.orient(stored, width: 4, height: 4).pixels }
        #expect(Set(layouts.map { $0.description }).count == 8)
    }

    // MARK: View geometry

    @Test("Fit scale and frame size; 100% viewport clamped inside the image, centered when smaller")
    func viewGeometry() {
        #expect(ViewGeometry.fitScale(imageWidth: 6960, imageHeight: 4640, canvasWidth: 1840, canvasHeight: 1464) == 1840.0 / 6960)
        let size = ViewGeometry.fitFrameSize(imageWidth: 6960, imageHeight: 4640, canvasWidth: 1840, canvasHeight: 1464)
        #expect(size.width == 1840 && size.height == 1226)
        let origin = ViewGeometry.viewportOrigin(center: .center, imageWidth: 6960, imageHeight: 4640, canvasWidth: 1840, canvasHeight: 1464)
        #expect(origin.x == 3480 - 920 && origin.y == 2320 - 732)
        let corner = ViewGeometry.viewportOrigin(center: NormalizedPoint(x: 0, y: 1), imageWidth: 6960, imageHeight: 4640, canvasWidth: 1840, canvasHeight: 1464)
        #expect(corner.x == 0 && corner.y == 4640 - 1464, "clamped inside the image")
        let small = ViewGeometry.viewportOrigin(center: .center, imageWidth: 1000, imageHeight: 800, canvasWidth: 1840, canvasHeight: 1464)
        #expect(small.x == -420 && small.y == -332, "centered when smaller than the canvas")
        let view = ViewTransform(zoom: .actualPixels, center: .center, canvasPixelWidth: 1840, canvasPixelHeight: 1464)
        let visible = ViewGeometry.visibleRect(view: view, imageWidth: 6960, imageHeight: 4640)
        #expect(visible == PixelRect(x: 2560, y: 1588, width: 1840, height: 1464))
        let region = ViewGeometry.requestRegion(view: view, imageWidth: 6960, imageHeight: 4640)
        #expect(region == PixelRect(x: 2048, y: 1076, width: 2864, height: 2488))
        let edge = ViewGeometry.requestRegion(view: ViewTransform(zoom: .actualPixels, center: NormalizedPoint(x: 0, y: 0), canvasPixelWidth: 1840, canvasPixelHeight: 1464), imageWidth: 6960, imageHeight: 4640)
        #expect(edge.x == 0 && edge.y == 0 && edge.width == 1840 + 512 && edge.height == 1464 + 512, "margin clamped at the image edge")
        let clicked = ViewGeometry.normalizedPointInFit(canvasX: 920, canvasY: 732, imageWidth: 6960, imageHeight: 4640, canvasWidth: 1840, canvasHeight: 1464)
        #expect(abs(clicked.x - 0.5) < 1e-9 && abs(clicked.y - 0.5) < 0.001)
        let panned = ViewGeometry.panned(center: .center, deltaX: 696, deltaY: -464, imageWidth: 6960, imageHeight: 4640)
        #expect(abs(panned.x - 0.4) < 1e-12 && abs(panned.y - 0.6) < 1e-12, "drag right moves the image right")
        #expect(ViewGeometry.samplePoints.count == 9)
    }

    @Test("PixelRect intersection and containment")
    func pixelRects() {
        let a = PixelRect(x: 0, y: 0, width: 100, height: 50)
        #expect(a.intersection(PixelRect(x: 90, y: 40, width: 20, height: 20)) == PixelRect(x: 90, y: 40, width: 10, height: 10))
        #expect(a.intersection(PixelRect(x: 200, y: 0, width: 10, height: 10)).isEmpty)
        #expect(a.contains(PixelRect(x: 10, y: 10, width: 10, height: 10)))
        #expect(!a.contains(PixelRect(x: 95, y: 10, width: 10, height: 10)))
    }

    // MARK: Decode configuration and tiers

    static func inspection(lens: LensCorrectionState = LensCorrectionState(supported: false, enabled: false)) -> RawInspection {
        RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: ["8", "7"], defaultDecoderVersion: "8",
            nativeWidth: 6960, nativeHeight: 4640, providerOrientation: 1, cameraModelListed: true,
            controls: [
                ProviderControl(name: "neutralTemperature", supported: true, value: 5003.25),
                ProviderControl(name: "boostAmount", supported: true, value: 1),
                ProviderControl(name: "sharpnessAmount", supported: true, value: 0.5),
            ],
            lensCorrection: lens, decodability: .decodable
        )
    }

    @Test("DecodeConfig: resolved decoder, OS RAW identity, sorted controls; deterministic sorted-key bytes")
    func decodeConfigEncoding() throws {
        let hash = try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        let config = DecodeConfig(sourceHash: hash, inspection: Self.inspection(), decoderSelection: "providerDefault",
                                  osRawIdentity: "26A434", orientation: 6)
        #expect(config.decoderVersion == "8")
        #expect(config.controls.map(\.name) == ["boostAmount", "neutralTemperature", "sharpnessAmount"])
        let bytes = try config.encoded()
        #expect(try config.encoded() == bytes)
        let text = String(decoding: bytes, as: UTF8.self)
        for fragment in [#""decoderVersion":"8""#, #""osRawIdentity":"26A434""#, #""orientation":6"#, #""draftMode":false"#,
                         #""providerWorkingSpace":"default-extended-linear-sRGB""#, #""graphWorkingSpace":"extended-linear-rec2020""#] {
            #expect(text.contains(fragment), "\(fragment) in \(text)")
        }
    }

    @Test("Correction state: supported+enabled → decoder applied (components unknown); otherwise unknown")
    func correctionStatus() {
        #expect(Self.inspection().correctionStatus == .unknown)
        #expect(Self.inspection(lens: LensCorrectionState(supported: true, enabled: false)).correctionStatus == .unknown)
        let applied = Self.inspection(lens: LensCorrectionState(supported: true, enabled: true)).correctionStatus
        #expect(applied == .decoderAppliedComponentsUnknown && !applied.componentsVerified)
    }

    @Test("Render quality order and placeholders; diagnostic identity text")
    func qualities() {
        #expect(RenderQuality.embedded < .cached && RenderQuality.cached < .fit && RenderQuality.fit < .full)
        #expect(RenderQuality.embedded.isPlaceholder && RenderQuality.cached.isPlaceholder && !RenderQuality.fit.isPlaceholder)
        #expect(DiagnosticKind.none.description == "none")
        #expect(DiagnosticKind.highlightClipping(controlID: "exposure", gestureID: UUID()).description == "highlightClip")
    }

    @Test("Tier A is exactly the Canon EOS R7")
    func tierA() throws {
        func record(_ model: String?) throws -> DevelopSourceRecord {
            DevelopSourceRecord(
                variantID: VariantID(), assetID: AssetID(), sourceHash: nil, rootID: SourceRootID(), relativePath: "a.CR3",
                orientation: 1, declaredWidth: 1, declaredHeight: 1, verifiedSize: 1, verifiedModificationNanoseconds: nil,
                availability: .available, headRevisionID: RevisionID(), headRecipe: Data(),
                headRecipeHash: try SHA256Digest(bytes: [UInt8](repeating: 0, count: 32)), make: "Canon", model: model, recipe: nil
            )
        }
        #expect(try record("Canon EOS R7").isTierACamera)
        #expect(try !record("Canon EOS R10").isTierACamera)
        #expect(try !record("Canon EOS R7 Mark II").isTierACamera)
        #expect(try !record(nil).isTierACamera)
    }
}
