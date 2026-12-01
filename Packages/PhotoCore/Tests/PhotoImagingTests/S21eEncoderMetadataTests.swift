import CoreGraphics
import Foundation
import ImageIO
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

let s21eEvidence: URL? = ProcessInfo.processInfo.environment["TR_S21E_EVIDENCE"].flatMap {
    $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
}

/// Writes a JSON evidence file when `TR_S21E_EVIDENCE` is set.
func writeS21eEvidence(_ name: String, _ object: Any) {
    guard let s21eEvidence, JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? FileManager.default.createDirectory(at: s21eEvidence, withIntermediateDirectories: true)
    try? data.write(to: s21eEvidence.appending(path: name))
}

/// S21e imaging tests: the catalog's values reach every output format through the real encoders
/// and are read back by ImageIO in a second pass (the independent verifier V190–V194 repeats this
/// with its own parsers); an output the catalog adds nothing to is built from exactly the same
/// ImageIO inputs as before; the default policy keeps S06's carriers.
@Suite("S21e catalog metadata through the real encoders", .serialized)
struct S21eEncoderMetadataTests {
    static let title = "Dusk — 京都"
    static let caption = "Evening light\nover the Kamo & the <bridge>"
    static let creator = "Ada Lovelace"
    static let rights = "© 2026 Ada \"L\""
    static let flat = ["Japan", "Kyoto", "Places", "京都"]
    static let paths = ["Places|Japan|Kyoto"]

    /// The original's side (capture fields, IPTC text) with the catalog's values laid over it.
    static func catalogMetadata(_ settings: ExportMetadataSettings) -> OutputMetadata {
        var source = S21aSupport.capture()
        if settings.policy == .allSupported {
            var extended = OutputExtendedMetadata()
            extended.iptc = OutputIPTC(title: "File title", caption: "File caption", creators: ["Test Artist"], city: "Nara", country: "Japan")
            if !settings.includesLocation { extended.iptc = extended.iptc?.removingLocation() }
            source.extended = extended
        }
        let descriptive = ExportDescriptive(
            overrides: [.title: title, .caption: caption, .creator: creator, .copyright: rights, .city: "Kyoto"],
            keywords: ExportKeywordList(flat: flat, hierarchical: paths)
        )
        return source.applying(descriptive, settings: settings)
    }

    static let allWithKeywords = ExportMetadataSettings(policy: .allSupported, keywords: true, ratingLabel: false, excludeLocation: false)

    static func xmpString(_ metadata: CGImageMetadata, _ path: String) -> String? {
        CGImageMetadataCopyStringValueWithPath(metadata, nil, path as CFString) as String?
    }

    /// The texts of an XMP array or alternative at `path`.
    static func xmpList(_ metadata: CGImageMetadata, _ path: String) -> [String] {
        guard let tag = CGImageMetadataCopyTagWithPath(metadata, nil, path as CFString), let value = CGImageMetadataTagCopyValue(tag) else { return [] }
        if let text = value as? String { return [text] }
        guard let items = value as? [Any] else { return [] }
        return items.compactMap { item -> String? in
            if let text = item as? String { return text }
            let element = item as CFTypeRef
            guard CFGetTypeID(element) == CGImageMetadataTagGetTypeID() else { return nil }
            // swiftlint:disable:next force_cast
            return CGImageMetadataTagCopyValue(element as! CGImageMetadataTag) as? String
        }
    }

    // MARK: The inputs handed to ImageIO

    @Test("An output the catalog adds nothing to gets exactly S21a's ImageIO inputs: no XMP object without a rating, no copyright notice or keyword key in the IPTC dictionary")
    func noCatalogValueIsThePreviousPath() throws {
        for settings in [ExportMetadataSettings(), .defaults(for: .allSupported), Self.allWithKeywords] {
            var source = S21aSupport.capture()
            if settings.policy == .allSupported {
                var extended = OutputExtendedMetadata()
                extended.iptc = OutputIPTC(title: "File title", creators: ["Test Artist"])
                source.extended = extended
            }
            let applied = source.applying(.none, settings: settings)
            #expect(applied == source && applied.catalogFields.isEmpty)
            #expect(OutputXMP.imageIOAdditions(applied) == nil, "no rating, no catalog value: no XMP object, the S06/S21a call")
            let iptc = ImageIOEncoding.extendedDictionaries(applied)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
            #expect(iptc?[kCGImagePropertyIPTCCopyrightNotice] == nil && iptc?[kCGImagePropertyIPTCKeywords] == nil)
            #expect(applied.presentFieldNames == source.presentFieldNames)
        }
        // With a rating and no catalog value the object is S21a's rating-and-label object.
        var rated = S21aSupport.capture()
        rated.extended = OutputExtendedMetadata()
        rated.extended?.rating = 4
        let additions = try #require(OutputXMP.imageIOAdditions(rated))
        #expect(Self.xmpString(additions, "xmp:Rating") == "4" && Self.xmpString(additions, "dc:title") == nil)
    }

    @Test("Default policy with a catalog creator and copyright: the file is S06's ImageIO call with those two values (JPEG and TIFF 16, byte for byte), and nothing else is added")
    func defaultPolicyKeepsS06Carriers() throws {
        let metadata = Self.catalogMetadata(ExportMetadataSettings())
        #expect(metadata.artist == Self.creator && metadata.copyright == Self.rights && metadata.extended == nil)
        #expect(metadata.catalogFields == ["Creator", "Copyright"])
        #expect(OutputXMP.imageIOAdditions(metadata) == nil && ImageIOEncoding.extendedDictionaries(metadata).isEmpty)
        let ppi = ExportResizeSettings.defaultPPI
        let jpegRaster = try S21aSupport.raster(bits: 8)
        let sink = MemorySink()
        _ = try ImageIOJPEGEncoder().encode(jpegRaster, metadata: metadata, settings: .jpegDefault, sink: .consumer(sink), isCancelled: { false })
        let reference = try S21aEncoderTests.s06Reference(jpegRaster, metadata, typeIdentifier: "public.jpeg", quality: 0.9, ppi: ppi)
        #expect(sink.data == reference, "JPEG: \(sink.data.count) vs \(reference.count) bytes")
        let tiffRaster = try S21aSupport.raster(bits: 16)
        let tiffSink = MemorySink()
        _ = try ImageIOTIFFEncoder().encode(tiffRaster, metadata: metadata, settings: .tiff16Default, sink: .consumer(tiffSink), isCancelled: { false })
        let tiffReference = try S21aEncoderTests.s06Reference(tiffRaster, metadata, typeIdentifier: "public.tiff", quality: nil,
                                                             extraTIFF: [kCGImagePropertyTIFFCompression: 1], ppi: ppi)
        #expect(tiffSink.data == tiffReference, "TIFF 16: \(tiffSink.data.count) vs \(tiffReference.count) bytes")
        let tiff = try S21aSupport.properties(sink.data)[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        #expect(tiff?[kCGImagePropertyTIFFArtist] as? String == Self.creator && tiff?[kCGImagePropertyTIFFCopyright] as? String == Self.rights)
        #expect(try S21aSupport.properties(sink.data)[kCGImagePropertyIPTCDictionary] == nil, "no title, caption or keyword carrier under the default policy")
    }

    // MARK: The file's side (the reader)

    static func source(tiff: [CFString: Any] = [:], iptc: [CFString: Any]? = nil) -> [CFString: Any] {
        var properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: tiff.merging([kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R7"]) { a, _ in a },
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:09:28 10:11:12"] as [CFString: Any],
            // The import reader needs a size to call the file a photo; the export reader ignores it.
            kCGImagePropertyPixelWidth: 6960, kCGImagePropertyPixelHeight: 4640,
        ]
        if let iptc { properties[kCGImagePropertyIPTCDictionary] = iptc }
        return properties
    }

    @Test("A file with only the TIFF/Exif creator and copyright reads exactly as before S21e under every policy (the camera-file case)")
    func exifOnlyFilesReadAsBefore() {
        let properties = Self.source(tiff: [kCGImagePropertyTIFFArtist: "  Camera Owner ", kCGImagePropertyTIFFCopyright: "© 2026 Camera Owner"])
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        for settings in [ExportMetadataSettings(), .defaults(for: .allSupported)] {
            let read = OutputMetadataBuilder.metadata(from: properties, settings: settings, software: "t")
            // The pre-S21e expressions, written out: text(tiff[Artist]) and text(tiff[Copyright]).
            #expect(read.artist == OutputMetadataBuilder.text(tiff[kCGImagePropertyTIFFArtist]) && read.artist == "Camera Owner")
            #expect(read.copyright == OutputMetadataBuilder.text(tiff[kCGImagePropertyTIFFCopyright]) && read.copyright == "© 2026 Camera Owner")
            #expect(read.extended?.iptc == nil && read.extended?.xmpDescription == nil, "no IPTC text is invented for such a file")
            #expect(read.catalogFields.isEmpty)
        }
        // S21a's rich source (TIFF and IPTC agree) is unchanged too.
        let rich = OutputMetadataBuilder.metadata(from: S21aSupport.richSource, settings: .defaults(for: .allSupported), software: "t")
        #expect(rich.artist == "Test Artist" && rich.copyright == "© Test" && rich.extended?.iptc?.caption == "A caption")
        #expect(rich.extended?.iptc?.creators == ["Test Artist"] && rich.extended?.iptc?.copyrightNotice == nil)
    }

    @Test("The file's value is what the Metadata panel shows: IPTC first, else TIFF/Exif; by-lines joined; a blank IPTC value never hides the TIFF one; the caption falls back to ImageDescription")
    func fileValuePrecedence() {
        let both = Self.source(
            tiff: [kCGImagePropertyTIFFArtist: "Exif Artist", kCGImagePropertyTIFFCopyright: "© Exif", kCGImagePropertyTIFFImageDescription: "Exif description"],
            iptc: [kCGImagePropertyIPTCByline: ["A. Photographer", "B. Second"], kCGImagePropertyIPTCCopyrightNotice: "© IPTC",
                   kCGImagePropertyIPTCCaptionAbstract: "IPTC caption"]
        )
        let standard = OutputMetadataBuilder.metadata(from: both, settings: ExportMetadataSettings(), software: "t")
        #expect(standard.artist == "A. Photographer, B. Second" && standard.copyright == "© IPTC" && standard.extended == nil)
        let all = OutputMetadataBuilder.metadata(from: both, settings: .defaults(for: .allSupported), software: "t")
        #expect(all.copyright == "© IPTC" && all.extended?.iptc?.caption == "IPTC caption")
        #expect(all.extended?.iptc?.creators == ["A. Photographer", "B. Second"], "the IPTC creators stay a list")
        let iptcOnly = Self.source(iptc: [kCGImagePropertyIPTCCopyrightNotice: "© IPTC only", kCGImagePropertyIPTCByline: "Solo"])
        let fromIPTC = OutputMetadataBuilder.metadata(from: iptcOnly, settings: ExportMetadataSettings(), software: "t")
        #expect(fromIPTC.copyright == "© IPTC only" && fromIPTC.artist == "Solo", "before S21e such a file exported no copyright")
        let blank = Self.source(tiff: [kCGImagePropertyTIFFCopyright: "© Exif", kCGImagePropertyTIFFArtist: "Exif Artist"],
                                iptc: [kCGImagePropertyIPTCCopyrightNotice: "  ", kCGImagePropertyIPTCByline: [String]()])
        let fallback = OutputMetadataBuilder.metadata(from: blank, settings: ExportMetadataSettings(), software: "t")
        #expect(fallback.copyright == "© Exif" && fallback.artist == "Exif Artist")
        let described = Self.source(tiff: [kCGImagePropertyTIFFImageDescription: "From the camera"])
        #expect(OutputMetadataBuilder.metadata(from: described, settings: .defaults(for: .allSupported), software: "t").extended?.iptc?.caption
            == "From the camera", "All supported: a file with ImageDescription and no IPTC caption now carries it as its caption")
        #expect(OutputMetadataBuilder.metadata(from: described, settings: ExportMetadataSettings(), software: "t").extended == nil)
    }

    @Test("One rule for both readers: the import (what the Library shows as from file) and the export return the same text for {IPTC present, blank, absent} × {TIFF present, blank, absent}, for creator, copyright and caption")
    func importAndExportReadersAgree() {
        let states: [(name: String, value: String?)] = [("present", "VALUE"), ("blank", "  "), ("absent", nil)]
        let keys: [(field: DescriptiveField, iptc: CFString, tiff: CFString)] = [
            (.creator, kCGImagePropertyIPTCByline, kCGImagePropertyTIFFArtist),
            (.copyright, kCGImagePropertyIPTCCopyrightNotice, kCGImagePropertyTIFFCopyright),
            (.caption, kCGImagePropertyIPTCCaptionAbstract, kCGImagePropertyTIFFImageDescription),
        ]
        var rows: [[String: String]] = []
        for key in keys {
            for iptcState in states {
                for tiffState in states {
                    var iptc: [CFString: Any] = [:], tiff: [CFString: Any] = [:]
                    if let value = iptcState.value { iptc[key.iptc] = value == "VALUE" ? "IPTC \(key.field.rawValue)" : value }
                    if let value = tiffState.value { tiff[key.tiff] = value == "VALUE" ? "TIFF \(key.field.rawValue)" : value }
                    let properties = Self.source(tiff: tiff, iptc: iptc.isEmpty ? nil : iptc)
                    var imported: String?
                    if case .photo(let metadata) = ImageIOMetadataReader.metadata(from: properties, typeIdentifier: "com.canon.cr3-raw-image") {
                        imported = metadata.embedded?.fields[key.field]
                    }
                    let read = OutputMetadataBuilder.metadata(from: properties, settings: .defaults(for: .allSupported), software: "t")
                    let exported: String?
                    switch key.field {
                    case .creator: exported = read.artist
                    case .copyright: exported = read.copyright
                    default: exported = read.extended?.iptc?.caption
                    }
                    // The expected text by the shared rule: IPTC unless absent or blank, else TIFF unless absent or blank.
                    let expected: String? = iptcState.name == "present" ? "IPTC \(key.field.rawValue)"
                        : (tiffState.name == "present" ? "TIFF \(key.field.rawValue)" : nil)
                    #expect(imported == expected, "import \(key.field.rawValue) IPTC \(iptcState.name) TIFF \(tiffState.name): \(imported ?? "nil")")
                    #expect(exported == expected, "export \(key.field.rawValue) IPTC \(iptcState.name) TIFF \(tiffState.name): \(exported ?? "nil")")
                    rows.append(["field": key.field.rawValue, "iptc": iptcState.name, "tiff": tiffState.name, "import": imported ?? "",
                                 "export": exported ?? ""])
                }
            }
        }
        #expect(rows.count == 27)
        writeS21eEvidence("blank-value-matrix.json", ["rows": rows])
        // A blank by-line list is blank too.
        let emptyList = Self.source(tiff: [kCGImagePropertyTIFFArtist: "TIFF creator"], iptc: [kCGImagePropertyIPTCByline: [String]()])
        if case .photo(let metadata) = ImageIOMetadataReader.metadata(from: emptyList, typeIdentifier: "com.canon.cr3-raw-image") {
            #expect(metadata.embedded?.fields[.creator] == "TIFF creator")
        }
        #expect(OutputMetadataBuilder.metadata(from: emptyList, settings: ExportMetadataSettings(), software: "t").artist == "TIFF creator")
    }

    @Test("A packet over 1 MiB is a typed failure, never a file without its packet: the JPEG XL packet and the ImageIO XMP object both refuse it; bounded lists serialize under the bound")
    func oversizePacketsAreRefused() throws {
        var huge = S21aSupport.capture()
        huge.extended = OutputExtendedMetadata()
        huge.extended?.iptc = OutputIPTC(keywords: Array(repeating: String(repeating: "k", count: 1024), count: 1100))
        huge.catalogFields = [OutputMetadata.catalogKeywordsName]
        #expect(huge.estimatedXMPPacketBytes > ExportDescriptiveLimits.maximumXMPPacketBytes)
        #expect(throws: PhotoError.self) { _ = try OutputXMP.checkedPacket(huge) }
        #expect(throws: PhotoError.self) { _ = try OutputXMP.checkedImageIOAdditions(huge) }
        #expect(OutputXMP.packet(huge) == nil)
        do {
            _ = try OutputXMP.checkedPacket(huge)
        } catch let error as PhotoError {
            #expect(error.safeDiagnostic == "metadata too large to write" && error.code == .invalidInput)
        }
        for format in [ExportFormat.jpeg, .png] {
            let settings = ExportSettings(format: format).with(metadata: Self.allWithKeywords)
            #expect(throws: PhotoError.self) { _ = try S21aSupport.encode(settings, metadata: huge) }
        }
        // Lists at their bounds: the real serialized packet is under the bound, and under the estimate's allowance.
        let names = (0..<256).map { String(format: "%04d", $0) + String(repeating: "n", count: 1020) }
        let paths = (0..<511).map { String(format: "%04d|", $0) + String(repeating: "p", count: 1020) }
        let descriptive = ExportDescriptive(overrides: [.caption: String(repeating: "&", count: 2000)],
                                            keywords: ExportKeywordList(flat: names, hierarchical: paths))
        let largest = S21aSupport.capture().applying(descriptive, settings: Self.allWithKeywords)
        let packet = try #require(try OutputXMP.checkedPacket(largest))
        writeS21eEvidence("largest-packet.json", ["serializedBytes": packet.count, "estimate": largest.estimatedXMPPacketBytes,
                                                  "bound": ExportDescriptiveLimits.maximumXMPPacketBytes])
        #expect(packet.count <= ExportDescriptiveLimits.maximumXMPPacketBytes)
        #expect(packet.count <= largest.estimatedXMPPacketBytes, "the estimate is an upper one: \(packet.count) vs \(largest.estimatedXMPPacketBytes)")
        #expect(try OutputXMP.checkedImageIOAdditions(largest) != nil)
    }

    // MARK: Nothing is dropped silently (decision 4)

    /// The typed reason an XMP build fails with ("ioFailure: metadata could not be written: Title"), or
    /// nil when it succeeds: the ImageIO object and the JPEG XL packet.
    static func objectRefusal(_ metadata: OutputMetadata, _ operations: OutputXMP.Operations) -> String? {
        do {
            _ = try OutputXMP.checkedImageIOAdditions(metadata, operations: operations)
            return nil
        } catch let error as PhotoError {
            return "\(error.code.rawValue): \(error.safeDiagnostic)"
        } catch {
            return "untyped: \(error)"
        }
    }

    static func packetRefusal(_ metadata: OutputMetadata, _ operations: OutputXMP.Operations) -> String? {
        do {
            _ = try OutputXMP.checkedPacket(metadata, operations: operations)
            return nil
        } catch let error as PhotoError {
            return "\(error.code.rawValue): \(error.safeDiagnostic)"
        } catch {
            return "untyped: \(error)"
        }
    }

    @Test("A refused XMP value, a failed lr: namespace registration and a packet that does not serialize fail with \"metadata could not be written: <field>\" for the ImageIO object and the JPEG XL packet alike; a refused TIFF duplicate in a JPEG XL packet stays tolerated")
    func refusedXMPValuesAreTypedFailures() throws {
        var metadata = Self.catalogMetadata(Self.allWithKeywords)
        metadata.extended?.rating = 4
        metadata.extended?.label = "Red"
        // With ImageIO's own calls nothing is refused.
        #expect(try OutputXMP.checkedImageIOAdditions(metadata) != nil)
        #expect(try OutputXMP.checkedPacket(metadata) != nil)
        // A setter that refuses one IPTC property: the item fails and names the field.
        let refused: [(CFString, String)] = [
            (kCGImagePropertyIPTCObjectName, "Title"), (kCGImagePropertyIPTCCaptionAbstract, "Caption"), (kCGImagePropertyIPTCByline, "Creator"),
            (kCGImagePropertyIPTCCopyrightNotice, "Copyright"), (kCGImagePropertyIPTCCity, "City"), (kCGImagePropertyIPTCKeywords, "Keywords"),
        ]
        for (key, field) in refused {
            var operations = OutputXMP.Operations()
            operations.setProperty = { xmp, dictionary, property, value in
                (property as String) == (key as String) ? false : CGImageMetadataSetValueMatchingImageProperty(xmp, dictionary, property, value)
            }
            let expected = "ioFailure: metadata could not be written: \(field)"
            #expect(Self.objectRefusal(metadata, operations) == expected)
            #expect(Self.packetRefusal(metadata, operations) == expected)
        }
        // The lr: namespace cannot be registered, or the hierarchy array cannot be set.
        var noNamespace = OutputXMP.Operations()
        noNamespace.registerNamespace = { _, _, _ in false }
        var noTag = OutputXMP.Operations()
        noTag.setTag = { _, _, _ in false }
        for operations in [noNamespace, noTag] {
            #expect(Self.objectRefusal(metadata, operations)
                == "ioFailure: metadata could not be written: Keyword hierarchy")
            #expect(Self.packetRefusal(metadata, operations)
                == "ioFailure: metadata could not be written: Keyword hierarchy")
        }
        // Rating and label have no other carrier either.
        var noPath = OutputXMP.Operations()
        noPath.setPath = { xmp, path, value in (path as String) == "xmp:Label" ? false : CGImageMetadataSetValueWithPath(xmp, nil, path, value) }
        #expect(Self.objectRefusal(metadata, noPath) == "ioFailure: metadata could not be written: Label")
        #expect(Self.packetRefusal(metadata, noPath) == "ioFailure: metadata could not be written: Label")
        var rated = S21aSupport.capture()
        rated.extended = OutputExtendedMetadata()
        rated.extended?.rating = 3
        var noRating = OutputXMP.Operations()
        noRating.setPath = { _, _, _ in false }
        #expect(Self.objectRefusal(rated, noRating) == "ioFailure: metadata could not be written: Rating")
        // A packet that does not serialize.
        var noData = OutputXMP.Operations()
        noData.serialize = { _ in nil }
        #expect(Self.objectRefusal(metadata, noData) == "ioFailure: metadata could not be written: XMP packet")
        #expect(Self.packetRefusal(metadata, noData) == "ioFailure: metadata could not be written: XMP packet")
        var emptyData = OutputXMP.Operations()
        emptyData.serialize = { _ in Data() }
        #expect(Self.packetRefusal(metadata, emptyData) == "ioFailure: metadata could not be written: XMP packet")
        // An XMP-only value (too long for IPTC-IIM) that is refused has no carrier left at all.
        let long = String(repeating: "T", count: 80)
        let settings = ExportMetadataSettings.defaults(for: .allSupported)
        let xmpOnly = S21aSupport.capture().applying(ExportDescriptive(overrides: [.title: long], keywords: .empty), settings: settings)
        #expect(xmpOnly.extended?.xmpOnly?.title == long)
        var noTitle = OutputXMP.Operations()
        noTitle.setProperty = { xmp, dictionary, property, value in
            (property as String) == (kCGImagePropertyIPTCObjectName as String) ? false : CGImageMetadataSetValueMatchingImageProperty(xmp, dictionary, property, value)
        }
        #expect(Self.objectRefusal(xmpOnly, noTitle) == "ioFailure: metadata could not be written: Title")
        // The TIFF/Exif values of a JPEG XL packet are duplicates of the Exif box: a refusal there
        // leaves the output complete, as before S21e.
        var noMake = OutputXMP.Operations()
        noMake.setProperty = { xmp, dictionary, property, value in
            (property as String) == (kCGImagePropertyTIFFMake as String) ? false : CGImageMetadataSetValueMatchingImageProperty(xmp, dictionary, property, value)
        }
        #expect(try OutputXMP.checkedPacket(metadata, operations: noMake) != nil)
        // The lenient wrappers (tests of the earlier slices use them) return nil instead of throwing.
        #expect(OutputXMP.imageIOAdditions(metadata) != nil && OutputXMP.packet(metadata) != nil)
        // An output with nothing for XMP has no object and no packet, and nothing to fail.
        #expect(try OutputXMP.checkedImageIOAdditions(.requiredOnly(software: "t"), operations: noData) == nil)
        #expect(try OutputXMP.checkedPacket(.requiredOnly(software: "t"), operations: noData) == nil)
    }

    // MARK: IPTC-IIM bounds (decision 1)

    // (Batch B1-J: the IIM reader of these tests is `B1JIPTCIIMLimitTests.jpegIIM` / `tiffIIM`.)

    @Test("The original's values over their IPTC-IIM dataset bound are carried as XMP only by the reader (title 64, by-line 32, copyright notice 128, city, sublocation and state 32, country 64); a value at its bound stays in the IPTC text")
    func embeddedValuesOverIIMBounds() {
        func extended(_ iptc: [CFString: Any]) -> OutputExtendedMetadata? {
            OutputMetadataBuilder.metadata(from: Self.source(iptc: iptc), settings: ExportMetadataSettings(policy: .allSupported, excludeLocation: false),
                                           software: "t").extended
        }
        func text(_ bytes: Int) -> String { String(repeating: "a", count: bytes) }
        let atBound = extended([
            kCGImagePropertyIPTCObjectName: text(64), kCGImagePropertyIPTCByline: [text(32)], kCGImagePropertyIPTCCity: text(32),
            kCGImagePropertyIPTCSubLocation: text(32), kCGImagePropertyIPTCProvinceState: text(32), kCGImagePropertyIPTCCountryPrimaryLocationName: text(64),
        ])
        #expect(atBound?.xmpOnly == nil && atBound?.iptc?.title == text(64) && atBound?.iptc?.creators == [text(32)] && atBound?.iptc?.country == text(64))
        let over = extended([
            kCGImagePropertyIPTCObjectName: text(65), kCGImagePropertyIPTCByline: ["Short", text(33)], kCGImagePropertyIPTCCity: text(33),
            kCGImagePropertyIPTCSubLocation: text(33), kCGImagePropertyIPTCProvinceState: text(33), kCGImagePropertyIPTCCountryPrimaryLocationName: text(65),
            kCGImagePropertyIPTCCountryPrimaryLocationCode: "JP", kCGImagePropertyIPTCCaptionAbstract: "Short caption",
        ])
        let only = over?.xmpOnly
        #expect(only?.title == text(65) && only?.creators == ["Short", text(33)] && only?.city == text(33) && only?.sublocation == text(33)
            && only?.provinceState == text(33) && only?.country == text(65), "whole, never cut")
        #expect(over?.iptc?.title == nil && over?.iptc?.creators.isEmpty == true && over?.iptc?.city == nil && over?.iptc?.country == nil)
        #expect(over?.iptc?.caption == "Short caption" && over?.iptc?.countryCode == "JP", "what fits stays in the IPTC text")
        // Exclude location: the long location text is in neither place. (B1-J: the All supported
        // defaults include location since S21a, so the choice is made explicitly here.)
        let excluded = OutputMetadataBuilder.metadata(
            from: Self.source(iptc: [kCGImagePropertyIPTCCity: text(33), kCGImagePropertyIPTCObjectName: text(65)]),
            settings: ExportMetadataSettings(policy: .allSupported, excludeLocation: true), software: "t"
        ).extended
        #expect(excluded?.xmpOnly?.city == nil && excluded?.iptc?.city == nil && excluded?.xmpOnly?.title == text(65))
        // The default policy has no IPTC text: the creator and copyright are Exif only, whatever their length.
        let byDefault = OutputMetadataBuilder.metadata(from: Self.source(iptc: [kCGImagePropertyIPTCByline: [text(40)]]),
                                                       settings: ExportMetadataSettings(), software: "t")
        #expect(byDefault.extended == nil && byDefault.artist == text(40))
    }

    @Test("Values too long for IPTC-IIM reach every ImageIO format whole in XMP and are not in the IPTC dictionary handed to ImageIO; in a JPEG no IIM dataset of those fields is written (never a cut IIM value)",
          arguments: [ExportFormat.jpeg, .tiff, .png, .heic, .avif])
    func valuesOverIIMBoundsRoundTrip(_ format: ExportFormat) throws {
        let title = "A title that is longer than sixty-four bytes: 京都の夕暮れ、鴨川のほとりで"          // 88 bytes
        let creator = "Ada Lovelace Photography Studio GmbH"                                              // 36 bytes
        let city = String(repeating: "京", count: 11)                                                     // 33 bytes
        let longKeyword = "a keyword that is longer than the sixty-four bytes IPTC-IIM allows"            // 66 bytes
        #expect(title.utf8.count > 64 && creator.utf8.count > 32 && city.utf8.count > 32 && longKeyword.utf8.count > 64)
        let descriptive = ExportDescriptive(overrides: [.title: title, .creator: creator, .city: city, .caption: "Short caption"],
                                            keywords: ExportKeywordList(flat: ["Kyoto", longKeyword], hierarchical: ["Places|Kyoto"]))
        let metadata = Self.catalogMetadata(Self.allWithKeywords).applying(descriptive, settings: Self.allWithKeywords)
        #expect(metadata.catalogNotes == ["title: XMP only, too long for IIM", "creator: XMP only, too long for IIM", "city: XMP only, too long for IIM",
                                          "keywords: XMP only, too long for IIM"])
        let iptc = ImageIOEncoding.extendedDictionaries(metadata)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        #expect(iptc?[kCGImagePropertyIPTCObjectName] == nil && iptc?[kCGImagePropertyIPTCByline] == nil && iptc?[kCGImagePropertyIPTCCity] == nil
            && iptc?[kCGImagePropertyIPTCKeywords] == nil, "the IPTC dictionary (IIM's source) does not carry them")
        #expect(iptc?[kCGImagePropertyIPTCCaptionAbstract] as? String == "Short caption", "a value that fits stays there")
        let (data, facts) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: Self.allWithKeywords), metadata: metadata)
        #expect(Set(facts.writtenFields).isSuperset(of: ["XMP:Title", "XMP:Creator", "XMP:Location", "XMP:Subject", "IPTC:Caption"]))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let xmp = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil), "\(format): the file has no XMP")
        #expect(Self.xmpList(xmp, "dc:title") == [title], "\(format): the title, whole")
        #expect(Self.xmpList(xmp, "dc:creator") == [creator], "\(format): the creator, whole")
        #expect(Self.xmpString(xmp, "photoshop:City") == city, "\(format): the city, whole")
        #expect(Self.xmpList(xmp, "dc:subject").sorted() == ["Kyoto", longKeyword].sorted(), "\(format): every keyword, whole")
        #expect(Self.xmpList(xmp, "lr:hierarchicalSubject") == ["Places|Kyoto"])
        #expect(Self.xmpList(xmp, "dc:description") == ["Short caption"])
        var evidence: [String: Any] = ["bytes": data.count]
        if format == .jpeg || format == .tiff {
            // 2:05 title, 2:80 by-line, 2:90 city: none of them, cut or whole. Batch B1-J (ADR-096
            // item 3): the keywords before the one over 64 bytes ("Kyoto") are in 2:25, whole.
            let iim = format == .jpeg ? B1JIPTCIIMLimitTests.jpegIIM(data) : B1JIPTCIIMLimitTests.tiffIIM(data)
            let datasets = Set(iim.datasets.filter { $0.record == 2 }.map(\.number))
            evidence["iimDatasets"] = datasets.sorted()
            #expect(datasets.isDisjoint(with: [5, 80, 90]), "\(format) IPTC-IIM datasets \(datasets.sorted()): a value too long for IIM has an IIM carrier")
            #expect(iim.values(25) == ["Kyoto"] && B1JIPTCIIMLimitTests.overBound(iim).isEmpty, "\(format): \(iim.values(25))")
            #expect(facts.iptcNote == "IPTC title, creator, city not written (too long), keywords limited to 1; full values in XMP")
        } else {
            #expect(facts.iptcNote == nil)
        }
        writeS21eEvidence("iim-bounds-\(format.rawValue).json", evidence)
    }

    @Test("The original's caption: up to 2,000 bytes in the IPTC text; longer (up to 2,000 characters) as XMP only; longer than that not written")
    func embeddedCaptionBounds() {
        func caption(_ text: String) -> OutputExtendedMetadata? {
            OutputMetadataBuilder.metadata(from: Self.source(iptc: [kCGImagePropertyIPTCCaptionAbstract: text]),
                                           settings: .defaults(for: .allSupported), software: "t").extended
        }
        let medium = String(repeating: "a", count: 1500)
        #expect(caption(medium)?.iptc?.caption == medium && caption(medium)?.xmpDescription == nil, "1,500 bytes was dropped before S21e")
        let long = String(repeating: "京", count: 700)
        #expect(caption(long)?.xmpDescription == long && caption(long)?.iptc?.caption == nil)
        // B1-J: 2,001 bytes in 2,000 characters (the catalog's limit is in characters, the IIM one in bytes).
        let tooLong = String(repeating: "a", count: 1999) + "\u{E9}"
        #expect(tooLong.utf8.count == 2001 && tooLong.unicodeScalars.count == DescriptiveText.maximumScalars)
        #expect(caption(tooLong)?.xmpDescription == tooLong && caption(tooLong)?.iptc?.caption == nil, "2,001 bytes: XMP only")
        let overLimit = caption(String(repeating: "a", count: 2001))
        #expect(overLimit?.xmpDescription == nil && overLimit?.iptc?.caption == nil, "2,001 characters: over the catalog's limit, not written")
        let beyond = String(repeating: "京", count: 2001)
        #expect(caption(beyond)?.xmpDescription == nil && caption(beyond)?.iptc?.caption == nil, "over the catalog's limit: not written, never cut")
        var plain = S21aSupport.capture()
        plain.extended = OutputExtendedMetadata()
        plain.extended?.xmpDescription = long
        let additions = OutputXMP.imageIOAdditions(plain)
        #expect(additions.map { Self.xmpList($0, "dc:description") } == [long], "an XMP object exists for the long caption alone")
    }

    @Test("A 2,000-character caption in a 4-byte script reaches every ImageIO format whole, as XMP dc:description",
          arguments: [ExportFormat.jpeg, .tiff, .png, .heic, .avif])
    func longestCaptionRoundTrip(_ format: ExportFormat) throws {
        let longest = String(repeating: "𠀋", count: DescriptiveText.maximumScalars)
        let settings = ExportMetadataSettings.defaults(for: .allSupported)
        let metadata = S21aSupport.capture().applying(ExportDescriptive(overrides: [.caption: longest], keywords: .empty), settings: settings)
        #expect(metadata.extended?.xmpDescription == longest && metadata.catalogNotes == [ExportDescriptiveLimits.captionXMPOnlyNote])
        let iptc = ImageIOEncoding.extendedDictionaries(metadata)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        #expect(iptc?[kCGImagePropertyIPTCCaptionAbstract] == nil, "the IPTC dictionary (IIM's source) does not carry it")
        let (data, facts) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: settings), metadata: metadata)
        #expect(facts.writtenFields.contains("XMP:Description"))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let xmp = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil), "\(format): the file has no XMP")
        let read = Self.xmpList(xmp, "dc:description")
        #expect(read == [longest], "\(format): \(read.first?.unicodeScalars.count ?? 0) of 2,000 characters")
        writeS21eEvidence("long-caption-\(format.rawValue).json", ["bytes": data.count, "characters": read.first?.unicodeScalars.count ?? 0])
    }

    // MARK: Round trips

    @Test("All supported with Keywords: every ImageIO format carries the catalog's title, caption, creator, copyright, city, flat keywords and hierarchy, read back from the file's XMP",
          arguments: [ExportFormat.jpeg, .tiff, .png, .heic, .avif])
    func roundTripAllSupported(_ format: ExportFormat) throws {
        let metadataSettings = Self.allWithKeywords
        let metadata = Self.catalogMetadata(metadataSettings)
        #expect(metadata.catalogFields == ["Title", "Caption", "Creator", "Copyright", "City", "Keywords"])
        let settings = ExportSettings(format: format).with(metadata: metadataSettings)
        let (data, facts) = try S21aSupport.encode(settings, metadata: metadata)
        #expect(Set(facts.writtenFields).isSuperset(of: ["IPTC:Title", "IPTC:Caption", "IPTC:Creator", "IPTC:CopyrightNotice", "IPTC:Keywords",
                                                         "XMP:HierarchicalSubject"]))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let xmp = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil), "\(format): the file has no XMP")
        let found: [String: Any] = [
            "title": Self.xmpList(xmp, "dc:title"), "caption": Self.xmpList(xmp, "dc:description"), "creator": Self.xmpList(xmp, "dc:creator"),
            "rights": Self.xmpList(xmp, "dc:rights"), "subject": Self.xmpList(xmp, "dc:subject"),
            "hierarchical": Self.xmpList(xmp, "lr:hierarchicalSubject"), "city": Self.xmpString(xmp, "photoshop:City") ?? "",
            "bytes": data.count,
        ]
        writeS21eEvidence("roundtrip-\(format.rawValue).json", found)
        #expect(Self.xmpList(xmp, "dc:title") == [Self.title], "\(format) title: \(found["title"] ?? "")")
        #expect(Self.xmpList(xmp, "dc:description") == [Self.caption], "\(format) caption")
        #expect(Self.xmpList(xmp, "dc:creator") == [Self.creator], "\(format) creator")
        #expect(Self.xmpList(xmp, "dc:rights") == [Self.rights], "\(format) copyright")
        #expect(Self.xmpList(xmp, "dc:subject").sorted() == Self.flat.sorted(), "\(format) keywords: \(found["subject"] ?? "")")
        #expect(Self.xmpList(xmp, "lr:hierarchicalSubject") == Self.paths, "\(format) hierarchy: \(found["hierarchical"] ?? "")")
        #expect(Self.xmpString(xmp, "photoshop:City") == "Kyoto", "\(format) city")
        // The in-process reopen still passes: the catalog's values add no location, serial number or maker note.
        let inspection = try S21aSupport.inspect(data, format)
        #expect(inspection.failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) == nil)
        #expect(!inspection.hasGPS && !inspection.hasSerialNumber && !inspection.hasMakerNote)
        // Exif Artist and Copyright (the carriers of the default policy) hold the same values.
        let tiff = try S21aSupport.properties(data)[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        if format != .png {
            #expect(tiff?[kCGImagePropertyTIFFArtist] as? String == Self.creator, "\(format) Exif Artist")
            #expect(tiff?[kCGImagePropertyTIFFCopyright] as? String == Self.rights, "\(format) Exif Copyright")
        }
    }

    /// Pre-build review: the keyword bounds (256 KiB flat, 512 KiB hierarchy, a 1 MiB packet) admit
    /// lists far larger than one JPEG APP1 or APP13 segment holds (64 KiB), and the other round
    /// trips write four keywords. This one writes about 175 KiB of keyword text through the real
    /// encoders, so what ImageIO does above one segment (extended XMP, several APP13 segments, a
    /// dropped or cut list, a failed Finalize) is measured, not assumed. The rule it holds the file
    /// to is the slice's own: a list is in the file whole or not at all.
    @Test("A keyword list larger than one JPEG metadata segment (over 64 KiB) is read back whole from every ImageIO format: never a cut or silently missing list",
          arguments: [ExportFormat.jpeg, .tiff, .png, .heic, .avif])
    func keywordListsOverOneSegment(_ format: ExportFormat) throws {
        let names = (0..<1000).map { String(format: "keyword-%04d-", $0) + String(repeating: "k", count: 100) }
        let paths = names.prefix(500).map { "Root|" + $0 }
        let list = ExportKeywordList(flat: ["Root"] + names, hierarchical: Array(paths))
        #expect(list.notWritten.isEmpty && list.flat.count == 1001 && list.hierarchical.count == 500, "within the entry and byte bounds")
        #expect(ExportKeywordList.writtenBytes(list.flat) > 100_000, "more than one 64 KiB segment of flat keyword text")
        let metadata = S21aSupport.capture().applying(ExportDescriptive(overrides: [:], keywords: list), settings: Self.allWithKeywords)
        #expect(metadata.catalogFields == [OutputMetadata.catalogKeywordsName] && metadata.catalogNotWritten.isEmpty)
        #expect(metadata.estimatedXMPPacketBytes <= ExportDescriptiveLimits.maximumXMPPacketBytes)
        let settings = ExportSettings(format: format).with(metadata: Self.allWithKeywords)
        let (data, facts) = try S21aSupport.encode(settings, metadata: metadata)
        #expect(facts.iptcNote == (format == .jpeg || format == .tiff ? "IPTC keywords limited to 1; full list in XMP" : nil))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let xmp = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        let subject = xmp.map { Self.xmpList($0, "dc:subject") } ?? []
        let hierarchy = xmp.map { Self.xmpList($0, "lr:hierarchicalSubject") } ?? []
        let properties = try S21aSupport.properties(data)
        let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        let iim = (iptc?[kCGImagePropertyIPTCKeywords] as? [Any])?.compactMap { $0 as? String } ?? []
        let wanted = Set(list.flat)
        writeS21eEvidence("large-keywords-\(format.rawValue).json", [
            "bytes": data.count, "hasXMP": xmp != nil, "subject": subject.count, "hierarchy": hierarchy.count,
            "iptcKeywords": iim.count, "iptcKeywordsWhole": iim.filter { wanted.contains($0) }.count,
            "iptcLongestBytes": iim.map(\.utf8.count).max() ?? 0, "estimate": metadata.estimatedXMPPacketBytes,
        ] as [String: Any])
        #expect(subject.sorted() == list.flat.sorted(), "\(format): dc:subject holds \(subject.count) of \(list.flat.count) keywords")
        #expect(hierarchy.sorted() == list.hierarchical.sorted(), "\(format): the hierarchy holds \(hierarchy.count) of \(list.hierarchical.count) paths")
        // The IPTC keyword list ImageIO reports. Batch B1-J (ADR-096 item 3): a JPEG's or TIFF's IIM holds
        // the keywords before the first one over 64 bytes ("Root"); the other formats have no IIM and
        // report all of the list or none of it.
        // (ImageIO's IPTC dictionary of a read merges the XMP list in: the IIM bytes are read here.)
        if format == .jpeg || format == .tiff {
            let own = format == .jpeg ? B1JIPTCIIMLimitTests.jpegIIM(data) : B1JIPTCIIMLimitTests.tiffIIM(data)
            #expect(own.values(25) == ["Root"] && B1JIPTCIIMLimitTests.overBound(own).isEmpty,
                    "\(format): the IIM keyword list is \(own.values(25).prefix(3))… (\(own.values(25).count))")
        } else {
            #expect(iim.isEmpty || iim.count == list.flat.count, "\(format): the IPTC keyword list is partial: \(iim.count) of \(list.flat.count)")
        }
        if format == .jpeg {
            // B1-J: the export writes this JPEG's XMP itself; its Extended XMP follows the XMP
            // specification (part 3, 1.1.3.1), which ImageIO's own writer did not (GUID ≠ MD5).
            let extended = try Self.jpegExtendedXMP(data)
            #expect(extended.portions > 1 && extended.guid == extended.md5 && extended.declared == extended.guid,
                    "Extended XMP: \(extended.portions) portions, GUID \(extended.guid ?? "none"), MD5 \(extended.md5 ?? "none"), named \(extended.declared ?? "none")")
        }
    }

    /// A JPEG's Extended XMP (XMP specification part 3, 1.1.3.1): the number of portions, their
    /// GUID, the MD5 of the reassembled data (upper-case hex) and the GUID the standard packet names.
    static func jpegExtendedXMP(_ data: Data) throws -> (portions: Int, guid: String?, md5: String?, declared: String?) {
        let bytes = [UInt8](data)
        let standard = Array("http://ns.adobe.com/xap/1.0/".utf8) + [0]
        let extensionSignature = Array("http://ns.adobe.com/xmp/extension/".utf8) + [0]
        var portions: [(offset: Int, bytes: ArraySlice<UInt8>)] = []
        var guid: String?
        var declared: String?
        var index = 2
        while index + 4 <= bytes.count, bytes[index] == 0xFF, bytes[index + 1] != 0xDA {
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard length >= 2, index + 2 + length <= bytes.count else { break }
            let payload = bytes[(index + 4)..<(index + 2 + length)]
            if bytes[index + 1] == 0xE1, payload.starts(with: extensionSignature), payload.count >= extensionSignature.count + 40 {
                let body = payload.dropFirst(extensionSignature.count)
                guid = String(decoding: body.prefix(32), as: UTF8.self)
                let header = Array(body.dropFirst(32).prefix(8))
                let offset = Int(header[4]) << 24 | Int(header[5]) << 16 | Int(header[6]) << 8 | Int(header[7])
                portions.append((offset, body.dropFirst(40)))
            } else if bytes[index + 1] == 0xE1, payload.starts(with: standard) {
                let text = String(decoding: payload.dropFirst(standard.count), as: UTF8.self)
                if let range = text.range(of: "HasExtendedXMP>") ?? text.range(of: "HasExtendedXMP=\"") {
                    declared = String(text[range.upperBound...].prefix(32))
                }
            }
            index += 2 + length
        }
        guard !portions.isEmpty else { return (0, guid, nil, declared) }
        let whole = portions.sorted { $0.offset < $1.offset }.flatMap(\.bytes)
        let md5 = try Self.systemMD5(Data(whole))  // /sbin/md5, independent of the export's own digest
        return (portions.count, guid, md5, declared)
    }

    @Test("Policies that do not write a field: None carries no title, caption, creator, copyright or keyword; All supported without Keywords and with Exclude location carries neither keywords nor the catalog's city",
          arguments: [ExportFormat.jpeg, .tiff, .png, .heic, .avif])
    func absentByPolicy(_ format: ExportFormat) throws {
        let none = ExportMetadataSettings(policy: .requiredOnly)
        #expect(Self.catalogMetadata(none).catalogFields.isEmpty, "None takes nothing from the catalog")
        let (noneData, _) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: none),
                                                   metadata: OutputMetadata.requiredOnly(software: "TruongRoom test"))
        let noneProperties = try S21aSupport.properties(noneData)
        let noneTIFF = noneProperties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        #expect(noneTIFF?[kCGImagePropertyTIFFArtist] == nil && noneTIFF?[kCGImagePropertyTIFFCopyright] == nil)
        #expect(noneProperties[kCGImagePropertyIPTCDictionary] == nil)

        let quiet = ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: false, excludeLocation: true)
        let metadata = Self.catalogMetadata(quiet)
        #expect(metadata.catalogFields == ["Title", "Caption", "Creator", "Copyright"])
        let (data, _) = try S21aSupport.encode(ExportSettings(format: format).with(metadata: quiet), metadata: metadata)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let xmp = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        #expect(Self.xmpList(xmp, "dc:title") == [Self.title])
        #expect(Self.xmpList(xmp, "dc:subject").isEmpty && Self.xmpList(xmp, "lr:hierarchicalSubject").isEmpty, "\(format): no keywords without the choice")
        #expect(Self.xmpString(xmp, "photoshop:City") == nil, "\(format): Exclude location keeps the catalog's city out")
        let iptc = try S21aSupport.properties(data)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        #expect(iptc?[kCGImagePropertyIPTCKeywords] == nil && iptc?[kCGImagePropertyIPTCCity] == nil)
    }

    @Test("JPEG XL: the xml box packet carries the catalog's values and the Exif stream its creator and copyright as UTF-8; a packet without catalog values is S21a's")
    func jpegXLPacketAndExif() throws {
        let metadata = Self.catalogMetadata(Self.allWithKeywords)
        let packet = String(decoding: try #require(OutputXMP.packet(metadata)), as: UTF8.self)
        for expected in [Self.title, "Kamo &amp; the &lt;bridge", Self.creator, "京都", "Places|Japan|Kyoto", "hierarchicalSubject", "Kyoto"] {
            #expect(packet.contains(expected), "the packet lacks \(expected)")
        }
        #expect(packet.contains("http://ns.adobe.com/lightroom/1.0/"))
        // The Exif stream: UTF-8 bytes of the creator and the copyright.
        let exif = try ExifTIFFWriter.encode(metadata, pixelWidth: 64, pixelHeight: 48)
        #expect(exif.range(of: Data(Self.creator.utf8)) != nil && exif.range(of: Data(Self.rights.utf8)) != nil)
        // Without catalog values, and with the default policy, the packet has no keyword or hierarchy.
        var plain = S21aSupport.capture()
        plain.extended = OutputExtendedMetadata()
        plain.extended?.iptc = OutputIPTC(title: "File title", creators: ["Test Artist"])
        let plainPacket = String(decoding: try #require(OutputXMP.packet(plain)), as: UTF8.self)
        #expect(!plainPacket.contains("hierarchicalSubject") && plainPacket.contains("File title"))
        let byDefault = Self.catalogMetadata(ExportMetadataSettings())
        let defaultPacket = String(decoding: try #require(OutputXMP.packet(byDefault)), as: UTF8.self)
        #expect(defaultPacket.contains(Self.creator) && !defaultPacket.contains(Self.title) && !defaultPacket.contains("hierarchicalSubject"))
        #if canImport(CJXL)
        let settings = ExportSettings(format: .jxl).with(metadata: Self.allWithKeywords)
        let (data, _) = try S21aSupport.encode(settings, metadata: metadata)
        #expect(data.range(of: Data("Places|Japan|Kyoto".utf8)) != nil, "the xml box is stored uncompressed (S21 brief 2.4)")
        #expect(try S21aSupport.inspect(data, .jxl).failedCheck(expectedWidth: 64, expectedHeight: 48, settings: settings) == nil)
        #endif
    }

    /// MD5 of `data` by the system's `/sbin/md5` (an independent implementation; tests may not import CryptoKit), uppercase hex.
    static func systemMD5(_ data: Data) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("s21e-md5-\(UUID().uuidString)")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/md5")
        process.arguments = ["-q", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    @Test("The Extended XMP GUID digest is RFC 1321 MD5: the RFC's test vectors, and /sbin/md5 on 1 MiB of bytes")
    func portableMD5() throws {
        let vectors: [(String, String)] = [("", "D41D8CD98F00B204E9800998ECF8427E"), ("a", "0CC175B9C0F1B6A831C399E269772661"),
                                           ("abc", "900150983CD24FB0D6963F7D28E17F72"), ("message digest", "F96B697D7CB7938D525A2F31AAF161D0"),
                                           ("abcdefghijklmnopqrstuvwxyz", "C3FCD3D76192E4007DFB496CCA67E13B"),
                                           ("12345678901234567890123456789012345678901234567890123456789012345678901234567890", "57EDF4A22BE3C955AC49DA2E2107B67A")]
        for (text, expected) in vectors { #expect(PortableMD5.uppercaseHex(Data(text.utf8)) == expected, "\(text)") }
        let bytes = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 13) })
        #expect(PortableMD5.uppercaseHex(bytes) == (try Self.systemMD5(bytes)))
    }

    @Test("All supported with Keywords where the catalog sets only the title and keywords: HEIC, AVIF and PNG keep the original's own caption, by-line and city in XMP (lease 12: a HEIC lost the caption)",
          arguments: [ExportFormat.heic, .avif, .png, .jpeg, .tiff])
    func originalValuesBesideCatalogValues(_ format: ExportFormat) throws {
        var source = S21aSupport.capture()
        var extended = OutputExtendedMetadata()
        extended.iptc = OutputIPTC(title: "File title", caption: "File caption\nsecond line", creators: ["Test Artist"], city: "Nara", country: "Japan")
        source.extended = extended
        let descriptive = ExportDescriptive(overrides: [.title: Self.title], keywords: ExportKeywordList(flat: Self.flat, hierarchical: Self.paths))
        let metadata = source.applying(descriptive, settings: Self.allWithKeywords)
        let settings = ExportSettings(format: format).with(metadata: Self.allWithKeywords)
        let (data, _) = try S21aSupport.encode(settings, metadata: metadata)
        let image = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let xmp = try #require(CGImageSourceCopyMetadataAtIndex(image, 0, nil), "\(format): the file has no XMP")
        #expect(Self.xmpList(xmp, "dc:title") == [Self.title], "\(format) catalog title")
        #expect(Self.xmpList(xmp, "dc:description") == ["File caption\nsecond line"], "\(format) the original's caption")
        #expect(Self.xmpList(xmp, "dc:creator") == ["Test Artist"], "\(format) the original's by-line")
        #expect(Self.xmpString(xmp, "photoshop:City") == "Nara", "\(format) the original's city")
        #expect(Self.xmpList(xmp, "dc:subject").sorted() == Self.flat.sorted(), "\(format) keywords")
    }

    @Test("All supported with a rating and no catalog value: HEIC, AVIF and PNG keep the original's title, caption, by-line and location beside xmp:Rating (lease 12: a rated HEIC kept only the rating)",
          arguments: [ExportFormat.heic, .avif, .png, .jpeg, .tiff])
    func ratingBesideOriginalValues(_ format: ExportFormat) throws {
        var source = S21aSupport.capture()
        var extended = OutputExtendedMetadata()
        extended.iptc = OutputIPTC(title: "File title", caption: "File caption", creators: ["Test Artist"], city: "Nara", country: "Japan",
                                   sublocation: "Gion")
        extended.rating = 4
        source.extended = extended
        let ratings = ExportMetadataSettings(policy: .allSupported, keywords: true, ratingLabel: true, excludeLocation: false)
        let metadata = source.applying(ExportDescriptive(overrides: [:], keywords: ExportKeywordList(flat: [], hierarchical: [])), settings: ratings)
        let settings = ExportSettings(format: format).with(metadata: ratings)
        let (data, _) = try S21aSupport.encode(settings, metadata: metadata)
        let image = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let xmp = try #require(CGImageSourceCopyMetadataAtIndex(image, 0, nil), "\(format): the file has no XMP")
        #expect(Self.xmpString(xmp, "xmp:Rating") == "4", "\(format) rating")
        #expect(Self.xmpList(xmp, "dc:title") == ["File title"], "\(format) the original's title")
        #expect(Self.xmpList(xmp, "dc:description") == ["File caption"], "\(format) the original's caption")
        #expect(Self.xmpList(xmp, "dc:creator") == ["Test Artist"], "\(format) the original's by-line")
        #expect(Self.xmpString(xmp, "photoshop:City") == "Nara", "\(format) the original's city")
        #expect(Self.xmpString(xmp, "Iptc4xmpCore:Location") == "Gion", "\(format) the original's sublocation")
    }

    @Test("The export-descriptive fixtures' declared Exif creator and copyright are what the app reads through ImageIO (lease 12: an IFD0 of only Artist and Copyright lost the Artist)")
    func descriptiveFixturesAreReadAsDeclared() throws {
        let folder = repositoryRoot.appending(path: "Tests/Fixtures/export-descriptive", directoryHint: .isDirectory)
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "expected.json"))) as? [String: Any]
        let files = try #require(expected?["files"] as? [String: [String: Any]])
        for (name, entry) in files {
            let declared = entry["declared"] as? [String: Any] ?? [:]
            let read = OutputMetadataBuilder().read(sourceAt: folder.appending(path: name), policy: .copyrightAndCapture, software: "TruongRoom test")
            #expect(read.artist == declared["creator"] as? String, "\(name): creator")
            #expect(read.copyright == declared["copyright"] as? String, "\(name): copyright")
        }
    }

}
