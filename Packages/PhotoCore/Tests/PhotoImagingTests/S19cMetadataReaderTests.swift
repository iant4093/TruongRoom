import Foundation
import ImageIO
import PhotoDomain
import Testing
@testable import PhotoImaging

/// S19c: the descriptive values a file declares, read from ImageIO property dictionaries (S19
/// brief section 2.4 "Import"). Synthetic dictionaries only: whether ImageIO exposes these keys
/// for a given camera's RAW files is measured in real use (phase 2), not asserted here.
@Suite("S19c embedded descriptive values from ImageIO properties")
struct S19cMetadataReaderTests {
    static func properties(iptc: [CFString: Any] = [:], tiff: [CFString: Any] = [:]) -> [CFString: Any] {
        var properties: [CFString: Any] = [kCGImagePropertyPixelWidth: 6960, kCGImagePropertyPixelHeight: 4640]
        if !iptc.isEmpty { properties[kCGImagePropertyIPTCDictionary] = iptc }
        if !tiff.isEmpty { properties[kCGImagePropertyTIFFDictionary] = tiff }
        return properties
    }

    static func embedded(_ properties: [CFString: Any]) -> EmbeddedDescriptive? {
        guard case .photo(let metadata) = ImageIOMetadataReader.metadata(from: properties, typeIdentifier: "com.canon.cr3-raw-image") else { return nil }
        return metadata.embedded
    }

    @Test("IPTC title, caption, by-line, copyright, location and keywords; TIFF Artist, Copyright and ImageDescription when IPTC has none")
    func iptcAndTiff() {
        let iptc: [CFString: Any] = [
            kCGImagePropertyIPTCObjectName: " Golden hour ", kCGImagePropertyIPTCCaptionAbstract: "Line one\r\nLine two",
            kCGImagePropertyIPTCByline: ["A. Photographer", "B. Second"], kCGImagePropertyIPTCCopyrightNotice: "© A. Photographer",
            kCGImagePropertyIPTCSubLocation: "Kamo River", kCGImagePropertyIPTCCity: "Kyoto", kCGImagePropertyIPTCProvinceState: "Kyoto",
            kCGImagePropertyIPTCCountryPrimaryLocationName: "Japan", kCGImagePropertyIPTCKeywords: ["Travel", "travel", "Kyōto"],
        ]
        let full = Self.embedded(Self.properties(iptc: iptc, tiff: [kCGImagePropertyTIFFArtist: "Ignored", kCGImagePropertyTIFFCopyright: "Ignored"]))
        #expect(full?.fields == [
            .title: "Golden hour", .caption: "Line one\nLine two", .creator: "A. Photographer, B. Second", .copyright: "© A. Photographer",
            .sublocation: "Kamo River", .city: "Kyoto", .state: "Kyoto", .country: "Japan",
        ])
        #expect(full?.keywords == ["Travel", "Kyōto"])
        let camera = Self.embedded(Self.properties(tiff: [
            kCGImagePropertyTIFFArtist: "A. Photographer", kCGImagePropertyTIFFCopyright: "  ", kCGImagePropertyTIFFImageDescription: "From the camera",
        ]))
        #expect(camera?.fields == [.creator: "A. Photographer", .caption: "From the camera"] && camera?.keywords.isEmpty == true)
    }

    /// S21e (one rule with the export, `FileDescriptiveValue.preferred`): a blank IPTC value counts as
    /// absent. **Before:** a blank IPTC by-line, copyright notice or caption won over the TIFF value
    /// and was then dropped as empty, so the panel showed nothing for the field. **After:** the
    /// TIFF value is the file's value, as an export of the photo carries it.
    @Test("A blank IPTC value does not hide the TIFF value: creator, copyright and caption fall back to TIFF Artist, Copyright and ImageDescription")
    func blankIPTCFallsBackToTIFF() {
        let blank: [CFString: Any] = [
            kCGImagePropertyIPTCByline: ["  "], kCGImagePropertyIPTCCopyrightNotice: "", kCGImagePropertyIPTCCaptionAbstract: " \n ",
            kCGImagePropertyIPTCObjectName: "Kept title",
        ]
        let mixed = Self.embedded(Self.properties(iptc: blank, tiff: [
            kCGImagePropertyTIFFArtist: "A. Photographer", kCGImagePropertyTIFFCopyright: "© Camera", kCGImagePropertyTIFFImageDescription: "From the camera",
        ]))
        #expect(mixed?.fields == [.title: "Kept title", .creator: "A. Photographer", .copyright: "© Camera", .caption: "From the camera"])
        // Blank on both sides: nothing, as before.
        let nothing = Self.embedded(Self.properties(iptc: [kCGImagePropertyIPTCCopyrightNotice: "  "], tiff: [kCGImagePropertyTIFFCopyright: " "]))
        #expect(nothing == nil)
    }

    @Test("A file that declares nothing has no embedded values, and its asset metadata keeps the version 1 bytes")
    func nothingDeclared() throws {
        #expect(Self.embedded(Self.properties()) == nil)
        #expect(Self.embedded(Self.properties(iptc: [kCGImagePropertyIPTCObjectName: "   ", kCGImagePropertyIPTCKeywords: [""]])) == nil)
        guard case .photo(let plain) = ImageIOMetadataReader.metadata(from: Self.properties(), typeIdentifier: "com.canon.cr3-raw-image") else {
            Issue.record("not a photo")
            return
        }
        #expect(String(decoding: try AssetMetadataEncoding.encode(plain, originalFileName: "IMG_1.CR3"), as: UTF8.self).contains(#""v":1"#))
    }
}
