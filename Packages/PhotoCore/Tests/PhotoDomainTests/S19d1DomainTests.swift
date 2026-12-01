import Foundation
import PhotoDomain
import Testing

/// S19d-1 Domain values (ADR-047; S19 brief section 5.5): the rendered provider's pure
/// inspection rule, its limits and notes, the rendered provider configuration of a recipe,
/// and the media kind of an imported file.
@Suite("S19d-1 domain: rendered inspection rule, limits, recipe provider configuration")
struct S19d1DomainTests {
    let asset = try! AssetID(string: "00112233-4455-6677-8899-aabbccddeeff")
    static let limits = RenderedLimits(memoryCeilingBytes: (3 << 30) - (512 << 20))

    static func header(
        type: String = "public.jpeg", count: Int = 1, complete: Bool = true, width: Int = 6000, height: Int = 4000, orientation: Int = 1,
        bits: Int = 8, model: String? = "RGB", alpha: Bool = false, indexed: Bool = false, float: Bool = false,
        profile: String? = "sRGB IEC61966-2.1", gainMap: Bool = false
    ) -> RenderedHeader {
        RenderedHeader(
            typeIdentifier: type, imageCount: count, statusComplete: complete, pixelWidth: width, pixelHeight: height, orientation: orientation,
            bitsPerComponent: bits, colorModel: model, hasAlpha: alpha, isIndexed: indexed, isFloat: float, profileName: profile,
            hasGainMap: gainMap
        )
    }

    func reason(_ header: RenderedHeader, limits: RenderedLimits = S19d1DomainTests.limits) -> RawUnsupportedReason? {
        if case .unsupported(let reason) = RenderedInspectionRule.decodability(header, limits: limits) { return reason }
        return nil
    }

    @Test("Format families: JPEG, HEIC/HEIF, TIFF and PNG are supported; AVIF, JXL, WebP, GIF, BMP and PSD have their own reasons")
    func formats() {
        let supported = ["public.jpeg": RenderedFormat.jpeg, "public.heic": .heif, "public.heif": .heif, "public.tiff": .tiff, "public.png": .png]
        for (type, format) in supported {
            #expect(RenderedFormat(typeIdentifier: type) == format && format.isSupportedFamily)
            #expect(format.developUnsupportedReason == nil && format.importUnsupportedReason == nil)
        }
        let unsupported: [(String, RenderedFormat, RawUnsupportedReason, UnsupportedReason)] = [
            ("public.avif", .avif, .renderedFormatAVIF, .formatAVIF), ("public.jpeg-xl", .jpegXL, .renderedFormatJPEGXL, .formatJPEGXL),
            ("org.webmproject.webp", .webP, .renderedFormatWebP, .formatWebP), ("com.compuserve.gif", .gif, .renderedFormatGIF, .formatGIF),
            ("com.microsoft.bmp", .bmp, .renderedFormatBMP, .formatBMP), ("com.adobe.photoshop-image", .psd, .renderedFormatPSD, .formatPSD),
            ("public.jpeg-2000", .other, .renderedFormatOther, .renderedFormat),
        ]
        for (type, format, develop, importReason) in unsupported {
            #expect(RenderedFormat(typeIdentifier: type) == format && !format.isSupportedFamily, "\(type)")
            #expect(format.developUnsupportedReason == develop && format.importUnsupportedReason == importReason, "\(type)")
            #expect(reason(Self.header(type: type)) == develop, "\(type)")
        }
        #expect(Set(RenderedFormat.allCases.map(\.displayName)).count == RenderedFormat.allCases.count)
    }

    @Test("A plain 8-bit and 16-bit RGB or gray file is decodable; every unsupported variant has its reason")
    func decodability() {
        #expect(RenderedInspectionRule.decodability(Self.header(), limits: Self.limits) == .decodable)
        #expect(RenderedInspectionRule.decodability(Self.header(type: "public.tiff", bits: 16), limits: Self.limits) == .decodable)
        #expect(RenderedInspectionRule.decodability(Self.header(type: "public.png", bits: 8, model: "Gray", profile: nil), limits: Self.limits) == .decodable)
        #expect(RenderedInspectionRule.decodability(Self.header(type: "public.heic", bits: 10, gainMap: true), limits: Self.limits) == .decodable)
        #expect(reason(Self.header(model: "CMYK")) == .renderedCMYK)
        #expect(reason(Self.header(model: "Lab")) == .renderedLab)
        #expect(reason(Self.header(model: "XYZ")) == .renderedColorModel)
        #expect(reason(Self.header(model: nil)) == .renderedColorModel)
        #expect(reason(Self.header(type: "public.png", indexed: true)) == .renderedIndexedColor)
        #expect(reason(Self.header(type: "public.png", alpha: true)) == .renderedTransparency)
        #expect(reason(Self.header(type: "public.tiff", bits: 32, float: true)) == .renderedFloatSamples)
        #expect(reason(Self.header(bits: 0)) == .renderedBitDepth)
        #expect(reason(Self.header(type: "public.tiff", bits: 32)) == .renderedBitDepth)
        #expect(reason(Self.header(count: 0)) == .renderedUndecodable)
        #expect(reason(Self.header(complete: false)) == .renderedUndecodable)
        for reason in [RawUnsupportedReason.renderedCMYK, .renderedTransparency, .renderedTooManyPixels, .renderedFormatAVIF, .renderedUndecodable] {
            #expect(reason.isRenderedReason)
        }
        for reason in [RawUnsupportedReason.providerRejectedFile, .noDecoderVersion, .invalidNativeSize, .emptyOutput] {
            #expect(!reason.isRenderedReason)
        }
    }

    @Test("Size checks come first: missing or oversized dimensions, the 268,435,456-pixel cap and the memory estimate refuse before anything else")
    func sizeLimits() {
        #expect(RenderedLimits.standardMaximumPixels == 268_435_456 && Self.limits.maximumPixels == 268_435_456)
        #expect(reason(Self.header(width: 0, height: 10)) == .renderedInvalidSize)
        #expect(reason(Self.header(width: 131_073, height: 1)) == .renderedInvalidSize)
        #expect(RenderedInspectionRule.decodability(Self.header(width: 16_384, height: 16_384), limits: Self.limits) == .decodable, "exactly 2^28 pixels")
        #expect(reason(Self.header(width: 16_385, height: 16_384)) == .renderedTooManyPixels)
        // A huge CMYK file with an alpha channel is refused for its size, not its color: size first.
        #expect(reason(Self.header(width: 60_000, height: 60_000, model: "CMYK", alpha: true)) == .renderedTooManyPixels)
        #expect(Self.header(width: 131_072, height: 131_072).pixelCount == 131_072 * 131_072)
        #expect(Self.header(width: 0, height: 5).pixelCount == 0)
        // Memory estimate: pixels × 4 samples × bytes per sample × 2 copies.
        #expect(RenderedLimits.decodeEstimateBytes(pixels: 1_000_000, bitsPerComponent: 8) == 8_000_000)
        #expect(RenderedLimits.decodeEstimateBytes(pixels: 1_000_000, bitsPerComponent: 16) == 16_000_000)
        #expect(RenderedLimits.decodeEstimateBytes(pixels: 1_000_000, bitsPerComponent: 10) == 16_000_000)
        #expect(RenderedLimits.decodeEstimateBytes(pixels: 1_000_000, bitsPerComponent: 0) == 8_000_000)
        #expect(RenderedLimits.decodeEstimateBytes(pixels: Int.max / 2, bitsPerComponent: 16) == Int.max, "saturates")
        // 16-bit at 14000 × 14000 (196 MP) is under the pixel cap but over the 2.5 GiB ceiling.
        #expect(reason(Self.header(type: "public.png", width: 14_000, height: 14_000, bits: 16)) == .renderedOverMemoryEstimate)
        #expect(RenderedInspectionRule.decodability(Self.header(type: "public.png", width: 14_000, height: 14_000, bits: 8), limits: Self.limits) == .decodable)
        let tight = RenderedLimits(maximumPixels: 1000, memoryCeilingBytes: 4000)
        #expect(reason(Self.header(width: 40, height: 26), limits: tight) == .renderedTooManyPixels)
        #expect(reason(Self.header(width: 30, height: 30), limits: tight) == .renderedOverMemoryEstimate)
        #expect(RenderedInspectionRule.decodability(Self.header(width: 20, height: 20), limits: tight) == .decodable)
    }

    @Test("Notes: untagged is assumed sRGB; several images use the first; a gain map is ignored; controls carry them into the config hash")
    func notesAndControls() {
        #expect(RenderedInspectionRule.notes(Self.header()).isEmpty)
        let untagged = Self.header(type: "public.png", profile: nil)
        #expect(untagged.isUntagged && RenderedInspectionRule.notes(untagged) == [.untaggedAssumedSRGB])
        #expect(RenderedSourceNote.untaggedAssumedSRGB.text == "untagged, assumed sRGB")
        #expect(RenderedInspectionRule.notes(Self.header(type: "public.tiff", model: "Gray", profile: nil)) == [.untaggedGray],
                "an untagged gray file is not called sRGB: its gray space is ImageIO's")
        let everything = Self.header(type: "public.heic", count: 3, profile: nil, gainMap: true)
        #expect(RenderedInspectionRule.notes(everything) == [.untaggedAssumedSRGB, .multiImageFirstUsed, .gainMapIgnored])
        #expect(Self.header().withGainMap(true).hasGainMap && Self.header().withProfileName(nil).isUntagged)
        let tagged = RenderedInspectionRule.configurationControls(Self.header(bits: 16))
        let assumed = RenderedInspectionRule.configurationControls(untagged)
        #expect(tagged.first { $0.name == "renderedAssumedSRGB" }?.value == 0 && assumed.first { $0.name == "renderedAssumedSRGB" }?.value == 1)
        #expect(tagged.first { $0.name == "renderedBitsPerComponent" }?.value == 16)
        #expect(tagged != assumed, "a different color assumption or depth gives a different decode configuration")
        let facts = RenderedSourceFacts(header: untagged, notes: RenderedInspectionRule.notes(untagged))
        #expect(facts.summary == "PNG, 8-bit, untagged, assumed sRGB")
        #expect(RenderedSourceFacts(header: Self.header(bits: 8), notes: []).summary == "JPEG, 8-bit, sRGB IEC61966-2.1")
    }

    @Test("A file preview is allowed for a CMYK or transparent file within the limits, never for an oversized or unreadable one")
    func previewRule() {
        #expect(RenderedInspectionRule.previewAllowed(Self.header(model: "CMYK"), limits: Self.limits))
        #expect(RenderedInspectionRule.previewAllowed(Self.header(type: "public.png", alpha: true, indexed: true), limits: Self.limits))
        #expect(!RenderedInspectionRule.previewAllowed(Self.header(width: 60_000, height: 60_000), limits: Self.limits))
        #expect(!RenderedInspectionRule.previewAllowed(Self.header(width: 0, height: 0), limits: Self.limits))
        #expect(!RenderedInspectionRule.previewAllowed(Self.header(complete: false), limits: Self.limits))
        #expect(!RenderedInspectionRule.previewAllowed(Self.header(type: "public.avif"), limits: Self.limits))
        #expect(!RenderedInspectionRule.previewAllowed(Self.header(type: "public.tiff", width: 12_000, height: 12_000, bits: 32, float: true), limits: Self.limits))
        // Previews are decoded outside admission, two at a time: 512 MiB each at most.
        #expect(Self.limits.previewCeilingBytes == 512 << 20)
        #expect(RenderedInspectionRule.previewAllowed(Self.header(type: "public.heic", width: 8064, height: 6048), limits: Self.limits), "a 48 MP HEIC")
        #expect(RenderedInspectionRule.previewAllowed(Self.header(type: "public.png", width: 8000, height: 8000), limits: Self.limits), "64 MP, 8-bit")
        #expect(!RenderedInspectionRule.previewAllowed(Self.header(type: "public.png", width: 8400, height: 8000), limits: Self.limits), "67.2 MP × 8 B")
        #expect(!RenderedInspectionRule.previewAllowed(Self.header(type: "public.tiff", width: 10_000, height: 8000, bits: 16), limits: Self.limits),
                "an 80 MP 16-bit scan has no grid preview until Develop renders it")
        #expect(RenderedInspectionRule.decodability(Self.header(type: "public.tiff", width: 10_000, height: 8000, bits: 16), limits: Self.limits) == .decodable,
                "but Develop decodes it, under admission")
        #expect(RenderedInspectionRule.previewAllowed(Self.header(width: 16_000, height: 12_000), limits: Self.limits), "a 192 MP JPEG decodes scaled")
    }

    @Test("A rendered baseline encodes providerConfig {provider, version}; the RAW baseline's bytes are unchanged; edits keep the configuration")
    func renderedProviderConfig() throws {
        let rendered = BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(for: .rendered))
        let golden = #"{"acceptedArtifacts":[],"graphVersion":1,"maskRoots":[],"operations":[],"profileDependencies":[],"#
            + #""providerConfig":{"provider":"imageio-rendered","version":1},"schemaVersion":1,"sourceAssetID":"00112233-4455-6677-8899-aabbccddeeff"}"#
        #expect(String(decoding: try RecipeEncoder.encode(rendered), as: UTF8.self) == golden)
        let raw = String(decoding: try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset, providerConfig: .baseline(for: .raw))), as: UTF8.self)
        #expect(raw.contains(#""providerConfig":{"decoderSelection":"providerDefault","kind":"cameraRaw"}"#))
        #expect(RecipeProviderConfig.baseline(for: .raw) == RecipeProviderConfig())

        let config = RecipeProviderConfig.rendered()
        #expect(config.isRendered && !config.isPinned && !config.needsDecoderPin)
        #expect(config.providerID == RenderedProviderIdentity.providerID && config.renderedProviderVersion == RenderedProviderIdentity.version)
        #expect(RecipeProviderConfig().needsDecoderPin && !RecipeProviderConfig().isRendered)
        #expect(!RecipeProviderConfig.pinned(providerID: "apple.cirawfilter", decoderVersion: "9").needsDecoderPin)

        // An edit of a rendered photo never gains a RAW decoder pin, whatever pin is offered.
        let edited = DevelopRecipe(baseline: rendered, exposure: .clamping(hundredths: 100)).pinning(providerID: "imageio-rendered", decoderVersion: "1")
        let text = String(decoding: try edited.encoded(), as: UTF8.self)
        #expect(text.contains(#""providerConfig":{"provider":"imageio-rendered","version":1}"#) && !text.contains("decoderSelection"))
        #expect(text.contains(#""operations":[{"id":"exposure","params":{"ev":1},"version":1}]"#))
        #expect(edited.with(exposure: .zero).providerConfig == config)
        #expect(try edited.with(exposure: .zero).encoded() == RecipeEncoder.encode(rendered), "undo to the baseline restores its bytes")
    }

    @Test("Media kind: RAW by default; it is not part of the metadata JSON; an inspection knows its provider kind")
    func mediaKindAndInspection() throws {
        func metadata(_ kind: SourceMediaKind?) -> SourceImageMetadata {
            let base = (width: 64, height: 32, type: "public.jpeg")
            if let kind {
                return SourceImageMetadata(width: base.width, height: base.height, orientation: 1, orientationInvalid: false, captureTime: nil,
                                           captureOffset: nil, make: nil, model: nil, lensModel: nil, lensMake: nil, focalLength: nil,
                                           fNumber: nil, exposureTime: nil, iso: nil, typeIdentifier: base.type, mediaKind: kind)
            }
            return SourceImageMetadata(width: base.width, height: base.height, orientation: 1, orientationInvalid: false, captureTime: nil,
                                       captureOffset: nil, make: nil, model: nil, lensModel: nil, lensMake: nil, focalLength: nil,
                                       fNumber: nil, exposureTime: nil, iso: nil, typeIdentifier: base.type)
        }
        #expect(metadata(nil).mediaKind == .raw && metadata(.rendered).mediaKind == .rendered)
        let a = try AssetMetadataEncoding.encode(metadata(.raw), originalFileName: "a.jpg")
        let b = try AssetMetadataEncoding.encode(metadata(.rendered), originalFileName: "a.jpg")
        #expect(a == b && String(decoding: b, as: UTF8.self).contains(#""typeIdentifier":"public.jpeg""#))

        let lens = LensCorrectionState(supported: false, enabled: false)
        let header = Self.header(type: "public.png", profile: nil)
        let rendered = RawInspection(
            providerID: RenderedProviderIdentity.providerID, supportedDecoderVersions: ["1"], defaultDecoderVersion: "1", nativeWidth: 64,
            nativeHeight: 32, providerOrientation: 1, cameraModelListed: nil, controls: RenderedInspectionRule.configurationControls(header),
            lensCorrection: lens, decodability: .decodable, rendered: RenderedSourceFacts(header: header, notes: [.untaggedAssumedSRGB])
        )
        #expect(rendered.isRenderedSource && rendered.rendered?.notes == [.untaggedAssumedSRGB] && rendered.correctionStatus == .unknown)
        let raw = RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: ["8"], defaultDecoderVersion: "8", nativeWidth: 64, nativeHeight: 32,
            providerOrientation: 1, cameraModelListed: true, controls: [], lensCorrection: lens, decodability: .decodable
        )
        #expect(!raw.isRenderedSource && raw.rendered == nil)
        let descriptor = BufferDescriptor(width: 4, height: 4, bytesPerRow: 32, sourceConfigHash: try SHA256Digest(bytes: [UInt8](repeating: 1, count: 32)),
                                          resolutionScale: 1, storageOwner: "test", domain: .renderedFileLinear)
        #expect(descriptor.domain == .renderedFileLinear)
    }
}
