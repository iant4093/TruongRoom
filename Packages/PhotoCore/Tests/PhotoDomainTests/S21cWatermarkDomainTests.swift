import Foundation
import Testing
@testable import PhotoDomain

/// S21c domain tests (S21 brief section 4 and 6.2): the spec v1 schema and its validation, the
/// ADR-052 defaults, tokens, the frozen reference in export settings (schema 2, additive), the
/// output-stage plan and estimate, provenance, watermark-file names, and T21-8 (geometry for 9
/// anchors × 4 rotations × 2 orientations, insets, fit inside, tiny-mark warning) against the
/// golden vectors of the independent Python reference (Tests/Fixtures/watermark/geometry-golden.json).
@Suite("S21c domain: watermark spec v1, geometry (T21-8), frozen reference")
struct S21cWatermarkDomainTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures/watermark", directoryHint: .isDirectory)

    static let hashA = String(repeating: "a", count: 64)
    static let logo = WatermarkImageReference(sha256: String(repeating: "b", count: 64), width: 400, height: 120, format: .png)

    static func reference(_ spec: WatermarkSpec = .defaultTextSpec) -> ExportWatermarkReference {
        ExportWatermarkReference(id: "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6", specHash: hashA, spec: spec)
    }

    // MARK: Defaults and schema

    @Test("ADR-052 item 4 defaults: “© {year} {copyright}”, the system font, 3 % of the short edge, white at 60 %, bottom right, 2 % inset, no shadow; a logo at 15 %")
    func defaults() {
        let text = WatermarkSpec.defaultTextSpec
        #expect(text.kind == .text && text.text == "© {year} {copyright}" && text.fontFamily == nil && text.fontWeight == .regular)
        #expect(text.sizePermille == 30 && text.color == .white && text.opacity == 60 && text.anchor == .bottomRight)
        #expect(text.insetXPermille == 20 && text.insetYPermille == 20 && !text.shadow && text.rotation == 0)
        #expect(text.validationProblem() == nil)
        let logo = WatermarkSpec.defaultImageSpec(Self.logo)
        #expect(logo.kind == .image && logo.sizePermille == 150 && logo.opacity == 60 && logo.anchor == .bottomRight && logo.image == Self.logo)
        #expect(logo.validationProblem() == nil)
    }

    @Test("Canonical bytes: sorted keys, explicit nulls, schema 1; decoding gives the same spec; a newer schema is refused")
    func canonicalBytes() throws {
        let bytes = try WatermarkSpec.defaultTextSpec.canonicalBytes()
        #expect(String(decoding: bytes, as: UTF8.self) == ##"{"anchor":"bottomRight","color":"#FFFFFF","fontFamily":null,"fontWeight":"regular","##
            + ##""image":null,"insetXPermille":20,"insetYPermille":20,"kind":"text","opacity":60,"rotation":0,"schema":1,"shadow":false,"##
            + ##""sizePermille":30,"text":"© {year} {copyright}"}"##)
        #expect(try JSONDecoder().decode(WatermarkSpec.self, from: bytes) == .defaultTextSpec)
        let image = WatermarkSpec.defaultImageSpec(Self.logo)
        #expect(try JSONDecoder().decode(WatermarkSpec.self, from: try image.canonicalBytes()) == image)
        let newer = Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: #""schema":1"#, with: #""schema":2"#).utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(WatermarkSpec.self, from: newer) }
        #expect(WatermarkColor(hex: "#ff8000") == WatermarkColor(red: 255, green: 128, blue: 0))
        #expect(WatermarkColor(hex: "ff8000") == nil && WatermarkColor(hex: "#ff800") == nil && WatermarkColor(hex: "#gg0000") == nil)
        #expect(WatermarkColor(red: 255, green: 128, blue: 0).description == "#FF8000")
    }

    @Test("Validation names the field; every value outside spec v1 is invalidInput (nothing is a later feature)",
          arguments: [
            (WatermarkSpec.defaultTextSpec.with(text: .some("")), "text"),
            (WatermarkSpec.defaultTextSpec.with(text: .some("   ")), "text"),
            (WatermarkSpec.defaultTextSpec.with(text: .some(String(repeating: "x", count: 257))), "text"),
            (WatermarkSpec.defaultTextSpec.with(text: .some("two\nlines")), "text"),
            (WatermarkSpec.defaultTextSpec.with(text: .some("© {name}")), "text"),
            (WatermarkSpec.defaultTextSpec.with(text: .some("{{year}}")), "text"),
            (WatermarkSpec.defaultTextSpec.with(text: .some("50}")), "text"),
            (WatermarkSpec.defaultTextSpec.with(text: .some(nil)), "text"),
            (WatermarkSpec.defaultTextSpec.with(fontFamily: .some(".SF NS")), "fontFamily"),
            (WatermarkSpec.defaultTextSpec.with(fontFamily: .some("")), "fontFamily"),
            (WatermarkSpec.defaultTextSpec.with(color: WatermarkColor(red: 256, green: 0, blue: 0)), "color"),
            (WatermarkSpec.defaultTextSpec.with(image: .some(S21cWatermarkDomainTests.logo)), "image"),
            (WatermarkSpec.defaultTextSpec.with(sizePermille: 4), "sizePermille"),
            (WatermarkSpec.defaultTextSpec.with(sizePermille: 251), "sizePermille"),
            (WatermarkSpec.defaultTextSpec.with(opacity: 0), "opacity"),
            (WatermarkSpec.defaultTextSpec.with(opacity: 101), "opacity"),
            (WatermarkSpec.defaultTextSpec.with(insetXPermille: 251), "insetXPermille"),
            (WatermarkSpec.defaultTextSpec.with(insetYPermille: -1), "insetYPermille"),
            (WatermarkSpec.defaultTextSpec.with(rotation: 45), "rotation"),
            (WatermarkSpec.defaultImageSpec(S21cWatermarkDomainTests.logo).with(text: .some("x")), "text"),
            (WatermarkSpec.defaultImageSpec(S21cWatermarkDomainTests.logo).with(shadow: true), "text"),
            (WatermarkSpec.defaultImageSpec(S21cWatermarkDomainTests.logo).with(image: .some(nil)), "image"),
            (WatermarkSpec.defaultImageSpec(WatermarkImageReference(sha256: String(repeating: "B", count: 64), width: 1, height: 1, format: .png)),
             "image.sha256"),
            (WatermarkSpec.defaultImageSpec(WatermarkImageReference(sha256: String(repeating: "b", count: 64), width: 8193, height: 1, format: .png)),
             "image.size"),
            (WatermarkSpec.defaultImageSpec(WatermarkImageReference(sha256: String(repeating: "b", count: 64), width: 5000, height: 5000, format: .png)),
             "image.size"),
          ])
    func validation(spec: WatermarkSpec, field: String) {
        let problem = spec.validationProblem()
        #expect(problem?.field == field, "\(String(describing: problem))")
        let error = (try? spec.validate()) == nil
        #expect(error)
        #expect(Self.reference(spec).validationProblem()?.field == "spec.\(field)")
        let settings = ExportSettings.jpegDefault.with(watermark: Self.reference(spec))
        #expect(settings.validationFailure()?.code == .invalidInput)
        #expect(settings.validationFailure()?.safeDiagnostic.contains("watermark.spec.") == true)
    }

    @Test("Text grammar: one line, ≤ 256 characters, braces only in {year} and {copyright}; accented and emoji text is fine")
    func textGrammar() {
        for good in ["© {year} {copyright}", "{copyright}", "Nguyễn Example", "📷 2026", String(repeating: "é", count: 256), "{year}{year}"] {
            #expect(WatermarkSpec.textProblem(good) == nil, "\(good)")
        }
        #expect(WatermarkSpec.textProblem("tab\there") != nil && WatermarkSpec.textProblem("a\u{2028}b") != nil)
    }

    @Test("Normalization resets the fields a kind does not use, so equal choices hash equally")
    func normalization() throws {
        let image = WatermarkSpec(kind: .image, text: "x", fontFamily: "Helvetica", fontWeight: .bold, color: .black, shadow: true,
                                  image: Self.logo, sizePermille: 150, opacity: 60, anchor: .bottomRight, insetXPermille: 20, insetYPermille: 20)
        #expect(image.normalized() == .defaultImageSpec(Self.logo))
        #expect(try image.normalized().canonicalBytes() == WatermarkSpec.defaultImageSpec(Self.logo).canonicalBytes())
        let text = WatermarkSpec.defaultTextSpec.with(image: .some(Self.logo)).normalized()
        #expect(text.image == nil && text.validationProblem() == nil)
    }

    // MARK: Tokens

    @Test("Tokens: {year} is the capture year, {copyright} the notice; missing values are empty and white space collapses")
    func tokens() {
        let spec = WatermarkSpec.defaultTextSpec
        #expect(spec.tokens == [.year, .copyright])
        #expect(spec.resolvedText(WatermarkTokenValues(year: "2026", copyright: "Test Owner")) == "© 2026 Test Owner")
        #expect(spec.resolvedText(WatermarkTokenValues(year: "2026", copyright: nil)) == "© 2026")
        #expect(spec.resolvedText(.empty) == "©")
        #expect(spec.with(text: .some("{copyright}")).resolvedText(.empty) == "", "an empty result draws nothing")
        #expect(spec.with(text: .some("  a   {year}  b ")).resolvedText(WatermarkTokenValues(year: "1999", copyright: nil)) == "a 1999 b")
        #expect(WatermarkSpec.defaultImageSpec(Self.logo).tokens.isEmpty)
        #expect(WatermarkTokenValues.year(fromCaptureDate: "2026:09:28 10:11:12") == "2026")
        #expect(WatermarkTokenValues.year(fromCaptureDate: "2026-09-28T10:11:12Z") == "2026")
        for bad in [nil, "", "26:09:28", "0000:00:00 00:00:00", "abcd:09:28", "20261"] {
            #expect(WatermarkTokenValues.year(fromCaptureDate: bad) == nil, "\(String(describing: bad))")
        }
    }

    // MARK: The frozen reference in export settings (schema 2, additive)

    @Test("Settings schema 2 carry the watermark as one sub-object {assetSHA256, id, spec, specHash}; it round-trips, changes the settings hash input and leaves the identity path")
    func settingsCarryTheFrozenReference() throws {
        let marked = ExportSettings.jpegDefault.with(watermark: Self.reference())
        #expect(marked.validationFailure() == nil)
        #expect(!marked.isOutputStageIdentity)
        let bytes = try marked.canonicalBytes()
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.contains(#""watermark":{"assetSHA256":null,"id":"0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6","spec":{"anchor":"bottomRight""#))
        #expect(text.hasSuffix(#""specHash":"\#(Self.hashA)"}}"#))
        #expect(try JSONDecoder().decode(ExportSettings.self, from: bytes) == marked)
        #expect(try marked.canonicalBytes() != ExportSettings.jpegDefault.canonicalBytes())
        let image = ExportSettings.jpegDefault.with(watermark: Self.reference(.defaultImageSpec(Self.logo)))
        #expect(image.watermark?.assetSHA256 == Self.logo.sha256)
        #expect(try JSONDecoder().decode(ExportSettings.self, from: try image.canonicalBytes()) == image)
        // Without a watermark the bytes are S21b's (`"watermark":null`).
        #expect(String(decoding: try ExportSettings.jpegDefault.canonicalBytes(), as: UTF8.self).hasSuffix(#""watermark":null}"#))
        // The format change and every other edit keep the watermark.
        #expect(marked.with(format: .avif).watermark == marked.watermark)
        #expect(marked.with(resize: ExportResizeSettings(mode: .longEdge, a: 2048)).watermark == marked.watermark)
        #expect(marked.with(watermark: nil).watermark == nil)
    }

    @Test("Reference checks: lowercase UUID id, 64-hex spec hash, the asset hash equals the spec's image; the spec hash is verified with a digester")
    func referenceChecks() {
        #expect(ExportWatermarkReference(id: "0F3C2A1E-5B6D-4C7E-8F90-A1B2C3D4E5F6", specHash: Self.hashA, spec: .defaultTextSpec)
            .validationProblem()?.field == "id")
        #expect(ExportWatermarkReference(id: "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6", specHash: "abc", spec: .defaultTextSpec)
            .validationProblem()?.field == "specHash")
        #expect(ExportWatermarkReference(id: "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6", specHash: Self.hashA, spec: .defaultImageSpec(Self.logo),
                                         assetSHA256: Self.hashA).validationProblem()?.field == "assetSHA256")
        let reference = Self.reference()
        #expect(reference.verifySpecHash { _ in Self.hashA })
        #expect(!reference.verifySpecHash { _ in String(repeating: "c", count: 64) })
    }

    @Test("Output stage: a watermark alone runs the stage (OP-WATERMARK-1 last in the operators) and the estimate grows by the layer, one band and the decoded image")
    func planAndEstimate() throws {
        let marked = ExportSettings.jpegDefault.with(watermark: Self.reference(.defaultImageSpec(Self.logo)))
        let plan = try marked.outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        #expect(!plan.isIdentity && !plan.resizes && plan.watermark && plan.operators == [OutputOperators.watermark])
        let sharpened = marked.with(resize: ExportResizeSettings(mode: .longEdge, a: 2048))
            .with(sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))
        #expect(try sharpened.outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get().operators
                == [OutputOperators.resizeIdentity, OutputOperators.sharpen, OutputOperators.watermark])
        #expect(OutputOperators.watermark == "OP-WATERMARK-1")
        let plain = ExportItemDescriptor(jobID: JobID(), itemID: 1, attempt: 1, width: 6960, height: 4640, settings: .jpegDefault,
                                         encoderIdentity: "e", encoderResidentBytes: 0, outputEstimateBytes: 0)
        let withMark = ExportItemDescriptor(jobID: JobID(), itemID: 1, attempt: 1, width: 6960, height: 4640, settings: marked,
                                            encoderIdentity: "e", encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(withMark.renderPath == .wholeFrame)
        #expect(withMark.estimate.residentBytes >= plain.estimate.residentBytes)
        let transformOnly = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 8, encoderResidentBytes: 0, outputEstimateBytes: 0,
                                                          outputStage: plan, watermarkAssetPixels: 400 * 120)
        let withoutAsset = ExportItemDescriptor.estimate(width: 6960, height: 4640, bitDepth: 8, encoderResidentBytes: 0, outputEstimateBytes: 0,
                                                         outputStage: plan)
        #expect(transformOnly.residentBytes >= withoutAsset.residentBytes)
    }

    @Test("Provenance: the mark is recorded with its operator, boxes and font; nil is omitted, so outputs without a watermark keep S21b's bytes")
    func provenance() throws {
        let mark = WatermarkProvenance(kind: "text", specHash: Self.hashA, assetSHA256: nil, rect: [1, 2, 3, 4], layerRect: [0, 1, 5, 6],
                                       markSize: [3, 4], rotation: 0, opacity: 60, fontPostScriptName: "Helvetica", fontVersion: "1.0",
                                       fontPixels: 40.95123, textCharacters: 12, scaledToFit: false, drawn: true, warnings: [])
        #expect(mark.operatorID == "OP-WATERMARK-1" && mark.fontPixels == 40.951)
        let plain = ExportProvenance(providerID: "p", decoderVersion: "d", decoderSelection: "s", osBuild: "o", graphVersion: 1, encoder: "e",
                                     iccSHA256: nil, chromaSubsampling: nil, renderPath: "wholeFrame", stageMilliseconds: [:])
        #expect(!String(decoding: try CanonicalJSON.encode(plain), as: UTF8.self).contains("watermark"))
        let marked = ExportProvenance(providerID: "p", decoderVersion: "d", decoderSelection: "s", osBuild: "o", graphVersion: 1, encoder: "e",
                                      iccSHA256: nil, chromaSubsampling: nil, renderPath: "wholeFrame", stageMilliseconds: [:], watermark: mark)
        #expect(String(decoding: try CanonicalJSON.encode(marked), as: UTF8.self).contains(#""watermark":{"assetSHA256":null"#) == false)
        #expect(String(decoding: try CanonicalJSON.encode(marked), as: UTF8.self).contains(#""operatorID":"OP-WATERMARK-1""#))
    }

    @Test("Watermark files: names are 1…128 characters on one line and collide after NFC and case folding; ids are lowercase UUIDs")
    func records() {
        #expect(WatermarkRecord.nameProblem("") != nil && WatermarkRecord.nameProblem("  ") != nil)
        #expect(WatermarkRecord.nameProblem(String(repeating: "n", count: 129)) != nil && WatermarkRecord.nameProblem("a\nb") != nil)
        #expect(WatermarkRecord.nameProblem("Copyright") == nil)
        #expect(WatermarkRecord.nameKey("Café") == WatermarkRecord.nameKey("CAFE\u{0301}"))
        #expect(WatermarkRecord.nameKey(" Logo ") == WatermarkRecord.nameKey("logo"))
        #expect(WatermarkRecord.new(name: "x", spec: .defaultTextSpec).validationProblem() == nil)
        #expect(WatermarkRecord(id: "not-a-uuid", name: "x", spec: .defaultTextSpec).validationProblem() != nil)
    }

    // MARK: T21-8 geometry against the independent reference

    struct GoldenGeometry: Decodable {
        struct Spec: Decodable {
            let kind: String
            let anchor: String
            let rotation: Int
            let sizePermille: Int
            let insetXPermille: Int
            let insetYPermille: Int
            let opacity: Int
            let shadow: Bool
            let image: Image?
            struct Image: Decodable {
                let sha256: String
                let width: Int
                let height: Int
                let format: String
            }
        }

        struct Expected: Decodable {
            let rect: [Int]
            let markSize: [Int]
            let margin: Int
            let scaledToFit: Bool
            let warnings: [String]
            let fontPixels: Double?
        }

        struct Case: Decodable {
            let output: [Int]
            let spec: Spec
            let expected: Expected
            let characters: Int?
        }

        let image: [Case]
        let text: [Case]

        static func load() throws -> GoldenGeometry {
            try JSONDecoder().decode(GoldenGeometry.self, from: Data(contentsOf: S21cWatermarkDomainTests.fixtures.appending(path: "geometry-golden.json")))
        }
    }

    static func spec(_ golden: GoldenGeometry.Spec) throws -> WatermarkSpec {
        let anchor = try #require(WatermarkAnchor(rawValue: golden.anchor))
        if golden.kind == "image", let image = golden.image {
            let format = try #require(WatermarkImageReference.Format(rawValue: image.format))
            return WatermarkSpec(kind: .image, image: WatermarkImageReference(sha256: image.sha256, width: image.width, height: image.height, format: format),
                                 sizePermille: golden.sizePermille, opacity: golden.opacity, anchor: anchor, insetXPermille: golden.insetXPermille,
                                 insetYPermille: golden.insetYPermille, rotation: golden.rotation)
        }
        return WatermarkSpec(kind: .text, text: "x", shadow: golden.shadow, sizePermille: golden.sizePermille, opacity: golden.opacity, anchor: anchor,
                             insetXPermille: golden.insetXPermille, insetYPermille: golden.insetYPermille, rotation: golden.rotation)
    }

    @Test("T21-8: image marks, 9 anchors × 4 rotations × landscape and portrait plus inset, fit-inside and 1-px edge cases, equal the independent Python geometry exactly")
    func imageGeometry() throws {
        let golden = try GoldenGeometry.load()
        #expect(golden.image.count >= 77)
        var anchors = Set<String>(), rotations = Set<Int>(), scaled = 0
        for item in golden.image {
            let spec = try Self.spec(item.spec)
            let size = OutputPixelSize(width: item.output[0], height: item.output[1])
            let placed = try #require(WatermarkGeometry.imagePlacement(spec, outputSize: size))
            #expect(placed.rect.array == item.expected.rect, "\(item.spec.anchor) r\(item.spec.rotation) \(size): \(placed.rect.array) vs \(item.expected.rect)")
            #expect([placed.markWidth, placed.markHeight] == item.expected.markSize)
            #expect(placed.margin == 0 && placed.scaledToFit == item.expected.scaledToFit)
            #expect(placed.warnings.map(\.rawValue) == item.expected.warnings)
            #expect(placed.rect.x >= 0 && placed.rect.y >= 0 && placed.rect.maxX <= size.width && placed.rect.maxY <= size.height,
                    "the mark stays inside the image")
            anchors.insert(item.spec.anchor)
            rotations.insert(item.spec.rotation)
            if placed.scaledToFit { scaled += 1 }
        }
        #expect(anchors.count == 9 && rotations == [0, 90, 180, 270] && scaled >= 1, "every anchor and rotation, and a fit-inside case, are covered")
    }

    @Test("T21-8: text marks (with a linear stand-in for CoreText's measure) equal the independent geometry: box, margin with and without a shadow, fit inside, the very-small warning, empty text")
    func textGeometry() throws {
        let golden = try GoldenGeometry.load()
        var warnings = Set<String>()
        for item in golden.text {
            let spec = try Self.spec(item.spec)
            let size = OutputPixelSize(width: item.output[0], height: item.output[1])
            let characters = Double(item.characters ?? 0)
            let text = String(repeating: "x", count: item.characters ?? 0)
            let placed = try #require(WatermarkGeometry.textPlacement(spec, outputSize: size, text: text) { em in (0.55 * em * characters, 1.2 * em) })
            #expect(placed.rect.array == item.expected.rect, "\(item.spec.anchor) r\(item.spec.rotation) \(size) n\(item.characters ?? 0)")
            #expect([placed.markWidth, placed.markHeight] == item.expected.markSize && placed.margin == item.expected.margin)
            #expect(placed.warnings.map(\.rawValue) == item.expected.warnings && placed.scaledToFit == item.expected.scaledToFit)
            if let expected = item.expected.fontPixels, let em = placed.fontPixels { #expect(abs(expected - em) <= 1e-9) }
            warnings.formUnion(placed.warnings.map(\.rawValue))
        }
        #expect(warnings == ["scaledToFit", "verySmall", "emptyText"], "every warning is exercised: \(warnings)")
    }

    @Test("Geometry by hand: a 400 × 120 logo at 15 % on 2048 × 1365, bottom right, 2 % inset, is 205 × 61 at (1816, 1277); rotated 90° it is 61 × 205")
    func geometryByHand() throws {
        let spec = WatermarkSpec.defaultImageSpec(Self.logo)
        let size = OutputPixelSize(width: 2048, height: 1365)
        let inset = WatermarkGeometry.insets(spec, outputSize: size)
        #expect(inset.x == 27 && inset.y == 27)
        let placed = try #require(WatermarkGeometry.imagePlacement(spec, outputSize: size))
        #expect(placed.rect == WatermarkPixelRect(x: 2048 - 27 - 205, y: 1365 - 27 - 61, width: 205, height: 61))
        let turned = try #require(WatermarkGeometry.imagePlacement(spec.with(rotation: 90), outputSize: size))
        #expect(turned.rect == WatermarkPixelRect(x: 2048 - 27 - 61, y: 1365 - 27 - 205, width: 61, height: 205))
        #expect(turned.markWidth == 205 && turned.markHeight == 61)
        // Portrait: the short edge is the width, so the mark keeps its size relative to the short edge.
        let portrait = try #require(WatermarkGeometry.imagePlacement(spec, outputSize: OutputPixelSize(width: 1365, height: 2048)))
        #expect(portrait.rect.width == 205 && portrait.rect.height == 61)
        #expect(WatermarkGeometry.textMargin(em: 40.95, shadow: false) == 5 && WatermarkGeometry.textMargin(em: 40.95, shadow: true) == 15)
    }
}
