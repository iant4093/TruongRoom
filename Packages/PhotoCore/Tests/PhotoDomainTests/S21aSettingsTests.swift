import Foundation
import Testing
@testable import PhotoDomain

/// S21a domain tests (S21 brief 6.2): T21-2's settings half (the validate matrix: every invalid
/// combination names its field; effort 8/9 refused; lossless AVIF refused; AVIF quality 100
/// accepted and capped), T21-14 (intent schema 1 → 2, settings-hash stability, ratings never in a
/// hash), the capability table that drives the panel, normalization and the per-format estimates.
@Suite("S21a domain: export settings schema 2, intent schema 2, capabilities")
struct S21aSettingsTests {
    static func digest(_ seed: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: (0..<32).map { UInt8(truncatingIfNeeded: Int($0) &* 13 &+ Int(seed)) })
    }

    static func exact(
        _ format: ExportFormat, depth: Int, space: ExportColorSpace = .srgb, quality: Int? = nil, lossless: Bool = false, effort: Int? = nil,
        compression: ExportTIFFCompression? = nil, resize: ExportResizeSettings = .original, sharpening: ExportSharpeningSettings = .off,
        metadata: ExportMetadataSettings = ExportMetadataSettings(), watermark: ExportWatermarkReference? = nil
    ) -> ExportSettings {
        ExportSettings(format: format, bitDepth: depth, colorSpace: space, qualityPercent: quality, lossless: lossless, effort: effort,
                       tiffCompression: compression, resize: resize, sharpening: sharpening, metadata: metadata, watermark: watermark)
    }

    // MARK: Formats and capabilities

    @Test("Formats are JPEG, TIFF, PNG, HEIC, AVIF, JPEG XL in that menu order, with the ADR-052 extensions; \"tiff16\" still reads as TIFF")
    func formats() {
        #expect(ExportFormat.allCases == [.jpeg, .tiff, .png, .heic, .avif, .jxl])
        #expect(ExportFormat.allCases.map(\.fileExtension) == ["jpg", "tif", "png", "heic", "avif", "jxl"])
        #expect(ExportFormat.allCases.map(\.title) == ["JPEG", "TIFF", "PNG", "HEIC", "AVIF", "JPEG XL"])
        #expect(ExportFormat.allCases.map(\.rawValue) == ["jpeg", "tiff", "png", "heic", "avif", "jxl"])
        #expect(ExportFormat(rawValue: "tiff16") == .tiff && ExportFormat(rawValue: "tiff") == .tiff && ExportFormat(rawValue: "psd") == nil)
        #expect(ExportFormat.allCases.map(\.typeIdentifier) == ["public.jpeg", "public.tiff", "public.png", "public.heic", "public.avif",
                                                                 "public.jpeg-xl"])
    }

    @Test("Capability table: depths and color spaces per format; ProPhoto only for 16-bit TIFF, PNG and JPEG XL; no 12-bit anywhere")
    func capabilities() {
        #expect(ExportFormat.jpeg.bitDepths == [8])
        #expect(ExportFormat.tiff.bitDepths == [8, 16] && ExportFormat.png.bitDepths == [8, 16] && ExportFormat.jxl.bitDepths == [8, 16])
        #expect(ExportFormat.heic.bitDepths == [8, 10] && ExportFormat.avif.bitDepths == [8, 10])
        #expect(ExportFormat.allCases.allSatisfy { !$0.bitDepths.contains(12) })
        let four: [ExportColorSpace] = [.srgb, .displayP3, .adobeRGB1998, .rec2020]
        for format in ExportFormat.allCases {
            for depth in format.bitDepths {
                let wide = depth == 16 && [.tiff, .png, .jxl].contains(format)
                #expect(format.colorSpaces(bitDepth: depth) == (wide ? four + [.prophoto] : four), "\(format) \(depth)")
            }
        }
        #expect(ExportFormat.heic.refusal(colorSpace: .prophoto, bitDepth: 10) == "ProPhoto RGB needs 16-bit TIFF, PNG or JPEG XL")
        #expect(ExportFormat.jpeg.refusal(bitDepth: 16) == "JPEG is 8-bit only")
        #expect(ExportFormat.tiff.refusal(bitDepth: 10) == "10-bit is available for HEIC and AVIF")
        #expect(ExportFormat.avif.defaultColorSpace == .displayP3, "ADR-038: AVIF defaults to Display P3")
        #expect(ExportFormat.heic.defaultColorSpace == .displayP3, "ADR-089: HEIC follows the AVIF rule")
        #expect(ExportFormat.allCases.filter { $0 != .avif && $0 != .heic }.allSatisfy { $0.defaultColorSpace == .srgb })
        #expect(ExportFormat.allCases.filter(\.writesSRGBAsUnspecified) == [.heic, .avif])
        #expect(ExportFormat.jxl.effortRange == 1...7 && ExportFormat.avif.effortRange == nil)
        #expect(ExportFormat.avif.maximumEncodedQualityPercent == 99 && ExportFormat.jpeg.maximumEncodedQualityPercent == 100)
        #expect(ExportFormat.tiff.qualifiedTIFFCompressions == [.none], "LZW and Deflate wait for M21-3")
    }

    @Test("Defaults (ADR-045, ADR-052, ADR-089): JPEG 8 sRGB q90; TIFF 16 uncompressed; PNG 8; HEIC 8 Display P3 q90; AVIF 8 Display P3 q90; JPEG XL 8 q90 effort 7 lossy")
    func defaults() {
        #expect(ExportSettings.jpegDefault == Self.exact(.jpeg, depth: 8, quality: 90))
        #expect(ExportSettings.tiff16Default == Self.exact(.tiff, depth: 16, lossless: true, compression: ExportTIFFCompression.none))
        #expect(ExportSettings(format: .png) == Self.exact(.png, depth: 8, lossless: true))
        #expect(ExportSettings(format: .heic) == Self.exact(.heic, depth: 8, space: .displayP3, quality: 90))
        #expect(ExportSettings(format: .avif) == Self.exact(.avif, depth: 8, space: .displayP3, quality: 90))
        #expect(ExportSettings(format: .jxl) == Self.exact(.jxl, depth: 8, quality: 90, effort: 7))
        for format in ExportFormat.allCases {
            #expect(ExportSettings(format: format).validationFailure() == nil, "\(format) default is valid")
            #expect(ExportSettings(format: format).metadata == ExportMetadataSettings(policy: .copyrightAndCapture, keywords: false,
                                                                                    ratingLabel: false, excludeLocation: true))
            #expect(ExportSettings(format: format).isOutputStageIdentity)
        }
    }

    @Test("Color encodings: Rec. 2020 uses gamma 2.4 (as decoded by macOS, ADR-110) in ICC formats and the sRGB curve in JPEG XL (ADR-038); the curve is named")
    func colorEncodings() {
        for format in ExportFormat.allCases {
            let encoding = OutputColorEncoding(colorSpace: .rec2020, format: format)
            #expect(encoding == (format == .jxl ? .rec2020SRGB : .rec2020BT709))
            #expect(encoding.colorSpace == .rec2020)
        }
        #expect(OutputColorEncoding.rec2020SRGB.transferCurve == "sRGB" && OutputColorEncoding.rec2020BT709.transferCurve == "gamma 2.4")
        #expect(OutputColorEncoding(colorSpace: .displayP3, format: .avif) == .displayP3)
        #expect(ExportSettings(format: .avif).colorEncoding == .displayP3 && ExportSettings.jpegDefault.colorEncoding == .srgb)
        #expect(Self.exact(.heic, depth: 10, quality: 90).rasterBitDepth == 16, "a 10-bit output is rendered into a 16-bit raster")
        #expect(ExportSettings.jpegDefault.rasterBitDepth == 8 && ExportSettings.tiff16Default.rasterBitDepth == 16)
    }

    // MARK: T21-2 validate matrix

    @Test("T21-2: every format × depth × space × lossless is valid exactly when the capability table says so; a refusal is invalidInput and names its field")
    func validateMatrix() {
        var checked = 0
        for format in ExportFormat.allCases {
            for depth in [8, 10, 12, 16] {
                for space in ExportColorSpace.allCases {
                    for lossless in [false, true] {
                        let quality: Int? = format.hasQuality && !lossless ? 90 : nil
                        let settings = Self.exact(format, depth: depth, space: space, quality: quality, lossless: lossless,
                                                  effort: format == .jxl ? 7 : nil, compression: format == .tiff ? ExportTIFFCompression.none : nil)
                        let depthOK = format.bitDepths.contains(depth)
                        let spaceOK = depthOK && format.colorSpaces(bitDepth: depth).contains(space)
                        let losslessOK = format.isAlwaysLossless ? lossless : (format.offersLosslessChoice || !lossless)
                        let failure = settings.validationFailure()
                        checked += 1
                        if depthOK && spaceOK && losslessOK {
                            #expect(failure == nil, "\(format) \(depth) \(space) lossless \(lossless): \(String(describing: failure))")
                        } else {
                            #expect(failure?.code == .invalidInput, "\(format) \(depth) \(space) lossless \(lossless)")
                            let field = !depthOK ? "bitDepth" : (!spaceOK ? "colorSpace" : "lossless")
                            #expect(failure?.safeDiagnostic.contains("field \(field)") == true, "\(failure?.safeDiagnostic ?? "")")
                        }
                    }
                }
            }
        }
        #expect(checked == 6 * 4 * 5 * 2)
    }

    @Test("T21-2: JPEG XL effort 8 and 9 are refused at every size (invalidInput, field effort); 1…7 pass; a missing effort is refused")
    func effortCap() {
        for effort in 1...7 { #expect(Self.exact(.jxl, depth: 8, quality: 90, effort: effort).validationFailure() == nil) }
        for effort in [0, 8, 9, 10, -1, 100] {
            let failure = Self.exact(.jxl, depth: 16, quality: 90, effort: effort).validationFailure()
            #expect(failure?.code == .invalidInput && failure?.safeDiagnostic.contains("field effort") == true, "effort \(effort)")
        }
        #expect(Self.exact(.jxl, depth: 8, quality: 90, effort: nil).validationFailure()?.code == .invalidInput)
        #expect(Self.exact(.jpeg, depth: 8, quality: 90, effort: 7).validationFailure()?.safeDiagnostic.contains("field effort") == true)
        // The panel can never produce it: normalization clamps to 1…7.
        #expect(ExportSettings(format: .jxl).with(effort: 9).effort == 7 && ExportSettings(format: .jxl).with(effort: 0).effort == 1)
        #expect(ExportSettings.maximumJXLEffort == 7)
    }

    @Test("T21-2: quality — AVIF 100 is valid and encoded as 0.99; lossless AVIF is refused; out-of-range and misplaced quality are invalidInput")
    func quality() {
        let avif100 = Self.exact(.avif, depth: 8, space: .displayP3, quality: 100)
        #expect(avif100.validationFailure() == nil)
        #expect(avif100.imageIOQuality == 0.99, "never 1.0 (ADR-038)")
        #expect(Self.exact(.avif, depth: 10, space: .displayP3, quality: 90).imageIOQuality == 0.9)
        #expect(ExportSettings(format: .avif).with(qualityPercent: 100).qualityPercent == 99, "the panel shows what is written")
        #expect(ExportSettings.jpegDefault.with(qualityPercent: 100).imageIOQuality == 1.0)
        let lossless = Self.exact(.avif, depth: 8, space: .displayP3, quality: nil, lossless: true).validationFailure()
        #expect(lossless?.code == .invalidInput && lossless?.safeDiagnostic.contains("AVIF has no lossless mode") == true)
        for bad in [-1, 101, 1000] {
            #expect(Self.exact(.jpeg, depth: 8, quality: bad).validationFailure()?.safeDiagnostic.contains("field quality") == true)
        }
        #expect(Self.exact(.jpeg, depth: 8, quality: nil).validationFailure()?.code == .invalidInput)
        #expect(Self.exact(.png, depth: 8, quality: 90, lossless: true).validationFailure()?.safeDiagnostic.contains("field quality") == true)
        #expect(Self.exact(.jxl, depth: 16, quality: 90, lossless: true, effort: 7).validationFailure()?.code == .invalidInput,
                "lossless JPEG XL carries no quality")
        #expect(Self.exact(.jxl, depth: 16, space: .prophoto, quality: nil, lossless: true, effort: 7).validationFailure() == nil)
    }

    @Test("T21-2: fields of later slices are unsupportedOperation (keywords, unqualified TIFF compression); resize and sharpening are valid since S21b; a watermark validates since S21c (an invalid one is invalidInput)")
    func laterFields() {
        // S21b landed resize and output sharpening: they validate, and they leave the identity path.
        let resized = Self.exact(.jpeg, depth: 8, quality: 90, resize: ExportResizeSettings(mode: .longEdge, a: 2048))
        #expect(resized.validationFailure() == nil && !resized.isOutputStageIdentity)
        let sharpened = Self.exact(.jpeg, depth: 8, quality: 90, sharpening: ExportSharpeningSettings(medium: .screen, amount: .standard))
        #expect(sharpened.validationFailure() == nil && !sharpened.isOutputStageIdentity)
        // S21c: a malformed reference (id and hash not in their formats) is an invalid value, not a later feature.
        let marked = Self.exact(.jpeg, depth: 8, quality: 90,
                                watermark: ExportWatermarkReference(id: "w", specHash: "h", spec: .defaultTextSpec, assetSHA256: nil))
        #expect(marked.validationFailure()?.code == .invalidInput && marked.validationFailure()?.safeDiagnostic.contains("watermark.id") == true)
        let keywords = Self.exact(.jpeg, depth: 8, quality: 90,
                                  metadata: ExportMetadataSettings(policy: .allSupported, keywords: true, ratingLabel: false, excludeLocation: false))
        // S21e: catalog keywords are exported now, with All supported metadata only.
        #expect(keywords.validationFailure() == nil)
        let misplaced = Self.exact(.jpeg, depth: 8, quality: 90,
                                   metadata: ExportMetadataSettings(policy: .copyrightAndCapture, keywords: true, ratingLabel: false,
                                                                    excludeLocation: true))
        #expect(misplaced.validationFailure()?.code == .invalidInput
            && misplaced.validationFailure()?.safeDiagnostic.contains("metadata.keywords") == true)
        for compression in [ExportTIFFCompression.lzw, .deflate] {
            let failure = Self.exact(.tiff, depth: 16, lossless: true, compression: compression).validationFailure()
            #expect(failure?.code == .unsupportedOperation && failure?.safeDiagnostic.contains("tiffCompression") == true)
        }
        #expect(Self.exact(.tiff, depth: 8, lossless: true, compression: nil).validationFailure()?.code == .invalidInput)
        #expect(Self.exact(.png, depth: 8, lossless: true, compression: ExportTIFFCompression.none).validationFailure()?.code == .invalidInput)
        #expect(caughtPhotoError { try marked.validate() }?.code == .invalidInput, "validate() throws the same failure")
    }

    @Test("Metadata settings: location, ratings and labels exist only with All supported; Exclude location is a frozen field (ADR-052 item 2)")
    func metadataSettings() {
        #expect(ExportMetadataSettings.defaults(for: .copyrightAndCapture) == ExportMetadataSettings())
        let all = ExportMetadataSettings.defaults(for: .allSupported)
        #expect(all.includesLocation && all.includesSerialNumbers && all.ratingLabel && !all.excludeLocation)
        let excluded = ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: true, excludeLocation: true)
        #expect(!excluded.includesLocation && excluded.includesSerialNumbers)
        for policy in [ExportMetadataPolicy.copyrightAndCapture, .requiredOnly] {
            #expect(!ExportMetadataSettings(policy: policy).includesLocation && !ExportMetadataSettings(policy: policy).includesSerialNumbers)
            let leaky = Self.exact(.jpeg, depth: 8, quality: 90,
                                   metadata: ExportMetadataSettings(policy: policy, keywords: false, ratingLabel: false, excludeLocation: false))
            #expect(leaky.validationFailure()?.code == .invalidInput, "a default policy can never be asked to include location")
            #expect(leaky.normalized().metadata.excludeLocation, "and normalization restores it")
        }
        #expect(ExportMetadataPolicy.allCases.map(\.canonicalName) == ["copyrightCapture", "none", "all"])
        #expect(ExportMetadataPolicy(canonicalName: "all") == .allSupported && ExportMetadataPolicy(canonicalName: "allSupported") == .allSupported)
        // Not a bare key-path call inside #expect: the macro would pass it on as a throwing closure.
        #expect(ExportMetadataPolicy.allCases.allSatisfy { $0.isAvailable } == true)
        let a = try? ExportSettings.jpegDefault.with(metadata: all).canonicalBytes()
        let b = try? ExportSettings.jpegDefault.with(metadata: excluded).canonicalBytes()
        #expect(a != nil && a != b, "Exclude location changes the settings hash")
    }

    // MARK: Normalization (the panel)

    @Test("Panel transitions: AVIF starts in Display P3; a chosen space is kept; depth and ProPhoto fall back; quality survives lossless formats")
    func normalization() {
        let jpeg = ExportSettings.jpegDefault.with(qualityPercent: 80)
        #expect(jpeg.with(format: .avif).colorSpace == .displayP3 && jpeg.with(format: .avif).qualityPercent == 80)
        #expect(jpeg.with(format: .avif).with(format: .jpeg).colorSpace == .srgb, "leaving AVIF's default returns to sRGB")
        #expect(jpeg.with(colorSpace: .adobeRGB1998).with(format: .heic).colorSpace == .adobeRGB1998, "a chosen space is kept")
        #expect(jpeg.with(format: .avif).with(colorSpace: .srgb).with(format: .heic).colorSpace == .srgb)
        let tiff = jpeg.with(format: .tiff)
        #expect(tiff.bitDepth == 16 && tiff.lossless && tiff.qualityPercent == nil && tiff.tiffCompression == ExportTIFFCompression.none,
                "a default depth becomes the new format's default: TIFF is 16-bit (ADR-045)")
        #expect(tiff.with(bitDepth: 8).with(format: .png).bitDepth == 8 && tiff.with(format: .png).bitDepth == 8)
        #expect(ExportSettings(format: .png).with(bitDepth: 16).with(format: .jxl).bitDepth == 16, "a chosen depth is kept")
        let wide = ExportSettings(format: .tiff).with(colorSpace: .prophoto)
        #expect(wide.colorSpace == .prophoto)
        #expect(wide.with(bitDepth: 8).colorSpace == .srgb, "ProPhoto needs 16-bit")
        #expect(wide.with(format: .heic).bitDepth == 8 && wide.with(format: .heic).colorSpace == .displayP3,
                "ProPhoto is not offered: HEIC's own default (Display P3 since ADR-089)")
        #expect(jpeg.with(format: .heic).colorSpace == .displayP3 && jpeg.with(format: .heic).with(format: .jpeg).colorSpace == .srgb,
                "HEIC starts in Display P3 like AVIF; leaving its default returns to sRGB")
        #expect(wide.with(format: .jxl).bitDepth == 16 && wide.with(format: .jxl).colorSpace == .prophoto && !wide.with(format: .jxl).lossless)
        #expect(ExportSettings(format: .heic).with(bitDepth: 10).with(format: .avif).bitDepth == 10)
        #expect(ExportSettings(format: .heic).with(bitDepth: 16).bitDepth == 8, "an unavailable depth falls back to the default")
        let jxl = ExportSettings(format: .jxl).with(lossless: true)
        #expect(jxl.lossless && jxl.qualityPercent == nil && jxl.validationFailure() == nil)
        #expect(jxl.with(lossless: false).qualityPercent == 90)
        #expect(ExportSettings(format: .avif).with(lossless: true).lossless == false, "AVIF never becomes lossless")
        #expect(ExportSettings(format: .tiff).with(tiffCompression: .lzw).tiffCompression == ExportTIFFCompression.none)
        for format in ExportFormat.allCases {
            for other in ExportFormat.allCases {
                #expect(ExportSettings(format: format).with(format: other).validationFailure() == nil, "\(format) → \(other)")
            }
        }
    }

    // MARK: T21-14 canonical bytes, hashes and intents

    @Test("T21-14: canonical settings bytes are stable sorted-key schema 2 JSON, equal however the value was built, and round-trip")
    func canonicalBytes() throws {
        let avif = String(decoding: try ExportSettings(format: .avif).with(bitDepth: 10).canonicalBytes(), as: UTF8.self)
        #expect(avif == #"{"bitDepth":10,"colorSpace":"displayP3","effort":null,"format":"avif","lossless":false,"#
            + #""metadata":{"excludeLocation":true,"keywords":false,"policy":"copyrightCapture","ratingLabel":false},"quality":90,"#
            + #""resize":{"a":null,"b":null,"dontEnlarge":true,"mode":"none","ppi":240,"unit":"px"},"schema":2,"#
            + #""sharpening":{"amount":"standard","medium":"none"},"tiffCompression":null,"watermark":null}"#)
        let jxl = String(decoding: try ExportSettings(format: .jxl).with(bitDepth: 16).with(colorSpace: .prophoto).with(lossless: true)
            .with(metadata: .defaults(for: .allSupported)).canonicalBytes(), as: UTF8.self)
        #expect(jxl.contains(#""effort":7"#) && jxl.contains(#""lossless":true"#) && jxl.contains(#""quality":null"#)
            && jxl.contains(#""colorSpace":"prophoto""#)
            && jxl.contains(#""metadata":{"excludeLocation":false,"keywords":false,"policy":"all","ratingLabel":true}"#))
        // The same choice by two paths gives the same bytes (the settings hash is path-independent).
        let direct = Self.exact(.heic, depth: 10, space: .displayP3, quality: 85)
        let stepped = ExportSettings.jpegDefault.with(format: .heic).with(colorSpace: .displayP3).with(bitDepth: 10).with(qualityPercent: 85)
        #expect(try direct.canonicalBytes() == stepped.canonicalBytes())
        for format in ExportFormat.allCases {
            let settings = ExportSettings(format: format)
            let bytes = try settings.canonicalBytes()
            #expect(try JSONDecoder().decode(ExportSettings.self, from: bytes) == settings, "\(format) round trip")
            #expect(try settings.canonicalBytes() == bytes, "deterministic")
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(!text.contains("rating\":") && !text.contains("revision") && !text.contains("flag"), "no rating, flag or revision ID in a settings hash")
        }
        // Distinct choices hash differently.
        var seen: Set<Data> = []
        for format in ExportFormat.allCases {
            for depth in format.bitDepths {
                for space in format.colorSpaces(bitDepth: depth) {
                    seen.insert(try ExportSettings(format: format).with(bitDepth: depth).with(colorSpace: space).canonicalBytes())
                }
            }
        }
        #expect(seen.count == 4 + 9 + 9 + 8 + 8 + 9, "47 format × depth × space choices, all distinct")
    }

    @Test("T21-14: S06's stored panel shape {format, qualityPercent, metadataPolicy} still decodes (\"tiff16\" → TIFF 16-bit)")
    func legacyStoredShape() throws {
        let jpeg = try JSONDecoder().decode(ExportSettings.self, from: Data(#"{"format":"jpeg","qualityPercent":85,"metadataPolicy":"requiredOnly"}"#.utf8))
        #expect(jpeg == ExportSettings(format: .jpeg, qualityPercent: 85, metadataPolicy: .requiredOnly))
        let tiff = try JSONDecoder().decode(ExportSettings.self, from: Data(#"{"format":"tiff16","metadataPolicy":"copyrightAndCapture"}"#.utf8))
        #expect(tiff == .tiff16Default)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ExportSettings.self, from: Data(#"{"format":"jpeg","schema":3}"#.utf8)) }
    }

    @Test("T21-14: a schema 1 intent decodes to the settings a schema 2 job carries and encodes back to its own bytes; new intents are schema 2")
    func intentSchemas() throws {
        let job = "00000000-0000-4000-8000-0000000000aa"
        let root = "00000000-0000-4000-8000-0000000000bb"
        let manifest = try Self.digest(7).hex
        func legacy(_ format: String, depth: Int, quality: String) -> Data {
            Data((#"{"destinationName":"Exports","destinationRootID":""# + root + #"","format":""# + format + #"","jobID":""# + job
                + #"","outputCount":2,"recipeChoice":"currentSaved","schema":1,"settings":{"bitDepth":"# + String(depth)
                + #","collision":"createUnique","colorProfile":"srgb-iec61966-2.1","compression":"none","metadataPolicy":"copyrightAndCapture","#
                + #""naming":"{originalStem}","quality":"# + quality + #","resize":"original","sharpening":"none"},"targetCount":3,"#
                + #""targetManifestHash":""# + manifest + #""}"#).utf8)
        }
        let jpegBytes = legacy("jpeg", depth: 8, quality: "90")
        let jpeg = try CanonicalJSON.decode(ExportJobIntent.self, from: jpegBytes)
        #expect(jpeg.schema == 1 && jpeg.exportSettings == .jpegDefault && jpeg.format == .jpeg && jpeg.destinationName == "Exports")
        #expect(jpeg.targetCount == 3 && jpeg.outputCount == 2 && jpeg.recipeChoice == .currentSaved)
        #expect(try CanonicalJSON.encode(jpeg) == jpegBytes, "a schema 1 intent keeps its bytes")
        let tiffBytes = legacy("tiff16", depth: 16, quality: "null")
        let tiff = try CanonicalJSON.decode(ExportJobIntent.self, from: tiffBytes)
        #expect(tiff.exportSettings == .tiff16Default && tiff.format == .tiff)
        #expect(try CanonicalJSON.encode(tiff) == tiffBytes)

        let settings = ExportSettings(format: .avif).with(bitDepth: 10)
        let intent = ExportJobIntent(
            jobID: try JobID(string: job), settings: settings, destinationRootID: try OutputRootID(string: root), destinationName: "Exports",
            targetCount: 3, outputCount: 2, targetManifestHash: try Self.digest(7), recipeChoice: .asAdded
        )
        let bytes = try CanonicalJSON.encode(intent)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.hasPrefix(#"{"configs":[{"destination":{"mode":"specific","name":"Exports","rootID":""# + root + #"","subfolder":null},"index":0,"#
            + #""naming":{"custom":null,"start":1,"template":"{originalStem}"},"preset":null,"settings":{"bitDepth":10,"#))
        #expect(text.hasSuffix(#""jobID":""# + job + #"","outputCount":2,"recipeChoice":"asAdded","schema":2,"targetCount":3,"targetManifestHash":""#
            + manifest + #""}"#))
        #expect(bytes.count < 65_536, "within the 64 KiB intent bound")
        let decoded = try CanonicalJSON.decode(ExportJobIntent.self, from: bytes)
        #expect(decoded == intent && decoded.exportSettings == settings && decoded.schema == 2)
        // The settings inside the intent are exactly the hashed bytes.
        #expect(text.contains(String(decoding: try settings.canonicalBytes(), as: UTF8.self)))
        // A job with two configurations (S21d's fan-out) is not something this build runs.
        let two = text.replacingOccurrences(of: #""configs":["#, with: #""configs":[{"destination":{"mode":"specific","name":"x","rootID":""# + root
            + #"","subfolder":null},"index":1,"naming":{"custom":null,"start":1,"template":"{originalStem}"},"preset":null,"settings":"#
            + String(decoding: try settings.canonicalBytes(), as: UTF8.self) + "},")
        #expect(caughtPhotoError { _ = try CanonicalJSON.decode(ExportJobIntent.self, from: Data(two.utf8)) }?.code == .integrityFailure)
    }

    // MARK: Estimates and descriptors

    @Test("Output estimates: TIFF and PNG are the uncompressed size; lossy formats scale the JPEG figure by the Q17 ratios; 10-bit > 8-bit")
    func estimates() {
        let (w, h) = (6960, 4640)
        let pixels = Int64(w * h)
        func estimate(_ settings: ExportSettings) -> Int64 { ExportItemDescriptor.outputEstimateBytes(width: w, height: h, settings: settings) }
        #expect(estimate(.tiff16Default) == pixels * 6 + 65_536 && estimate(ExportSettings(format: .tiff).with(bitDepth: 8)) == pixels * 3 + 65_536)
        #expect(estimate(ExportSettings(format: .png)) == pixels * 3 + 65_536)
        let jpeg = estimate(.jpegDefault)
        #expect(jpeg == ExportItemDescriptor.outputEstimateBytes(width: w, height: h, format: .jpeg))
        #expect(abs(Double(jpeg) - 1.3 * 17_000_000) < 70_000, "S06's figure for an R7 frame")
        let avif8 = estimate(ExportSettings(format: .avif)), avif10 = estimate(ExportSettings(format: .avif).with(bitDepth: 10))
        #expect(avif8 < jpeg && avif10 > avif8)
        #expect(estimate(ExportSettings(format: .heic)) < jpeg && estimate(ExportSettings(format: .jxl)) < avif8)
        let lossless16 = estimate(ExportSettings(format: .jxl).with(bitDepth: 16).with(lossless: true))
        #expect(lossless16 > 116_900_000 && lossless16 < pixels * 6, "above the measured 116.9 MB, below uncompressed")
        let descriptor = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: w, height: h,
                                              settings: ExportSettings(format: .jxl).with(bitDepth: 16), encoderIdentity: "t",
                                              encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(descriptor.formatID == "jxl" && descriptor.bitDepth == 16 && descriptor.effort == 7 && descriptor.renderPath == .wholeFrame)
        let ten = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: w, height: h,
                                       settings: ExportSettings(format: .heic).with(bitDepth: 10), encoderIdentity: "t",
                                       encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(ten.bitDepth == 10 && ten.effort == nil)
    }
}
