import Foundation
import PhotoDomain
import Testing

/// T21-11 (S21 brief 6.2): the filename template engine v2 — every token, escapes, Unicode, the
/// 255-byte cap, `{seq}`/`{total}`, refusal of an empty name, and version 1 frozen byte for byte
/// (S19d adopts the same engine for the import rename).
@Suite("S21d filename template engine v2")
struct S21dNamingTests {
    static func template(_ segments: [FilenameTemplate.Segment], version: Int = 2) throws -> FilenameTemplate {
        try FilenameTemplate(version: version, segments: segments)
    }

    /// 2026-10-02 14:05:09.250 floating local (C-9).
    static let captureTime: Int64 = {
        let days = Int64(20_728) // 2026-10-02 is day 20,728 after 1970-01-01
        return (days * 86_400 + 14 * 3600 + 5 * 60 + 9) * 1000 + 250
    }()

    static let values = FilenameTemplate.Values(
        originalFileName: "IMG_0042.CR3", captureTime: captureTime, camera: " Canon EOS R7 ", custom: "Trip", sequenceIndex: 4,
        sequenceStart: 1, total: 12, variantLabel: nil, title: "Harbour", presetName: "Web 2048", width: 2048, height: 1365
    )

    @Test("T21-11: every token renders its value; missing date and time render undated, every other missing value is empty")
    func everyToken() throws {
        func render(_ token: FilenameTemplate.Token, _ values: FilenameTemplate.Values = Self.values) throws -> String {
            try Self.template([.token(token)]).renderRaw(values)
        }
        #expect(FloatingCaptureTime.display(milliseconds: Self.captureTime) == "2026-10-02 14:05:09")
        #expect(try render(.originalStem) == "IMG_0042")
        #expect(try render(.originalNumber) == "0042")
        #expect(try render(.date(.year)) == "2026" && render(.date(.month)) == "10" && render(.date(.day)) == "02")
        #expect(try render(.date(.yearMonthDay)) == "20261002")
        #expect(try render(.time) == "140509")
        #expect(try render(.camera) == "Canon EOS R7", "trimmed")
        #expect(try render(.custom) == "Trip")
        #expect(try render(.sequence(digits: 3, start: nil)) == "005", "index 4 from start 1")
        #expect(try render(.sequence(digits: 1, start: 100)) == "104", "the token's own start wins")
        #expect(try render(.sequence(digits: 2, start: nil), FilenameTemplate.Values(originalFileName: "a.CR3", sequenceIndex: 150)) == "151",
                "more digits than the padding")
        #expect(try render(.total) == "12")
        #expect(try render(.variantSuffix) == "", "the main variant has no suffix (C21-11)")
        var variant = Self.values
        variant.variantLabel = "BW"
        #expect(try render(.variantSuffix, variant) == "-BW")
        #expect(try render(.title) == "Harbour" && render(.preset) == "Web 2048")
        #expect(try render(.width) == "2048" && render(.height) == "1365")
        let bare = FilenameTemplate.Values(originalFileName: "DSC.NEF")
        #expect(try render(.date(.yearMonthDay), bare) == "undated" && render(.time, bare) == "undated")
        #expect(try render(.camera, bare) == "" && render(.title, bare) == "" && render(.width, bare) == "" && render(.originalNumber, bare) == "")
    }

    @Test("T21-11: the canonical text escapes braces and round-trips through the token table; v2 tokens are refused in v1")
    func canonicalText() throws {
        let template = try Self.template([.literal("{x} "), .token(.date(.yearMonthDay)), .literal("-"), .token(.sequence(digits: 4, start: 10))])
        #expect(template.text == "{{x}} {date:YYYYMMDD}-{seq:4,10}")
        for token in [FilenameTemplate.Token.originalStem, .originalNumber, .date(.month), .time, .camera, .custom, .sequence(digits: 2, start: nil),
                      .total, .variantSuffix, .title, .preset, .width, .height] {
            var arguments: [String] = []
            if let text = token.arguments { arguments = text.split(separator: ",").map(String.init) }
            #expect(FilenameTemplate.Token(name: token.name, arguments: arguments) == token, "\(token.text)")
            #expect(FilenameTemplate.Token.names(version: token.version).contains(token.name))
        }
        #expect(FilenameTemplate.Token.names(version: 1).count == 7 && FilenameTemplate.Token.names(version: 2).count == 13)
        #expect(FilenameTemplate.Token(name: "seq", arguments: ["10"]) == nil && FilenameTemplate.Token(name: "date", arguments: ["YY"]) == nil)
        #expect(caughtPhotoError { _ = try Self.template([.token(.preset)], version: 1) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try Self.template([.literal("a/b")]) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try Self.template([]) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try Self.template([.token(.originalStem)], version: 3) }?.code == .unsupportedOperation)
    }

    @Test("T21-11: sanitizing (NFC, / : and controls), the 255-byte cap with the suffix kept, an empty name refused, collision keys")
    func sanitizing() throws {
        let camera = try Self.template([.token(.camera), .literal("_"), .token(.originalStem)])
        var values = Self.values
        values.camera = "A/B:C\u{7}"
        #expect(try camera.stem(values).get() == "A_B_C__IMG_0042")
        // NFC: a decomposed é becomes the precomposed one.
        let decomposed = FilenameTemplate.Values(originalFileName: "Cafe\u{301}.CR3")
        #expect(try Self.template([.token(.originalStem)]).stem(decomposed).get() == "Caf\u{E9}")
        // Empty after rendering: refused, never replaced with a made-up name.
        let empty = try Self.template([.token(.title)])
        #expect(empty.stem(FilenameTemplate.Values(originalFileName: "x.CR3")) == .failure(.emptyStem))
        let dots = try Self.template([.literal(". "), .token(.title)])
        #expect(dots.stem(FilenameTemplate.Values(originalFileName: "x.CR3")) == .failure(.emptyStem))
        // 255 UTF-8 bytes including "-2" and ".jpg", cut on a grapheme boundary.
        let long = String(repeating: "写", count: 120) // 360 bytes
        let name = FilenameTemplate.candidate(stem: long, suffix: 2, fileExtension: "jpg")
        #expect(name.utf8.count <= 255 && name.hasSuffix("-2.jpg") && name.utf8.count > 250)
        // Collision keys: NFC + case fold, below a subfolder.
        #expect(FilenameTemplate.collisionKey("IMG_0001.JPG") == FilenameTemplate.collisionKey("img_0001.jpg"))
        #expect(FilenameTemplate.collisionKey("a.jpg", subpath: "Web") != FilenameTemplate.collisionKey("a.jpg"))
        #expect(FilenameTemplate.collisionKey("a.jpg", subpath: "WEB") == FilenameTemplate.collisionKey("A.JPG", subpath: "web"))
    }

    @Test("T21-11: version 1 is frozen — these renderings never change in a later build (S19d's import rename)")
    func versionOneFrozen() throws {
        let vectors: [([FilenameTemplate.Segment], String)] = [
            ([.token(.originalStem)], "IMG_0042"),
            ([.token(.date(.yearMonthDay)), .literal("-"), .token(.originalNumber)], "20261002-0042"),
            ([.token(.date(.year)), .literal("_"), .token(.time), .literal("_"), .token(.sequence(digits: 4, start: nil))], "2026_140509_0005"),
            ([.token(.custom), .literal(" "), .token(.sequence(digits: 2, start: 7))], "Trip 11"),
            ([.token(.camera), .literal("-"), .token(.originalStem)], "Canon EOS R7-IMG_0042"),
        ]
        for (segments, expected) in vectors {
            let template = try Self.template(segments, version: 1)
            #expect(try template.stem(Self.values).get() == expected, "\(template.text)")
        }
    }

    @Test("U21-5: the default is {originalStem}{variantSuffix}; the built-ins are valid version-2 templates with Lightroom's names")
    func builtIns() {
        #expect(FilenameTemplate.defaultExport.text == "{originalStem}{variantSuffix}")
        #expect(FilenameTemplate.builtIns.map(\.name) == ["Filename", "Filename - Sequence", "Custom Name", "Custom Name - Sequence",
                                                           "Custom Name (x of y)", "Date - Filename"])
        #expect(FilenameTemplate.builtIns.allSatisfy { $0.template.version == 2 })
        let xOfY = FilenameTemplate.builtIns[4].template
        #expect(xOfY.usesCustomText && xOfY.usesSequence && (try? xOfY.stem(Self.values).get()) == "Trip (5 of 12)")
        #expect(ExportFormat.allCases.map(\.fileExtension) == ["jpg", "tif", "png", "heic", "avif", "jxl"])
    }

    @Test("Subfolders: one component, refused (never changed) when it holds / : a control character or a leading dot; subpaths")
    func subfolders() throws {
        #expect(try ExportDestinationSpec.validatedSubfolder(" Web ").get() == "Web")
        #expect(ExportDestinationSpec.validatedSubfolder("a/b") == .failure(.forbiddenCharacter))
        #expect(ExportDestinationSpec.validatedSubfolder("..") == .failure(.reservedName))
        #expect(ExportDestinationSpec.validatedSubfolder(".hidden") == .failure(.leadingDot))
        #expect(ExportDestinationSpec.validatedSubfolder("  ") == .failure(.empty))
        #expect(ExportDestinationSpec.validatedSubfolder(String(repeating: "x", count: 256)) == .failure(.tooLong))
        #expect(ExportDestinationSpec.outputSubpath(mode: .sameAsOriginal, originalRelativePath: "2026/Trip/IMG_1.CR3", subfolder: "Web")
                == "2026/Trip/Web")
        #expect(ExportDestinationSpec.outputSubpath(mode: .sameAsOriginal, originalRelativePath: "IMG_1.CR3", subfolder: nil) == nil)
        #expect(ExportDestinationSpec.outputSubpath(mode: .specific, originalRelativePath: "2026/IMG_1.CR3", subfolder: "Web") == "Web")
        #expect(ExportDestinationSpec.isSafeSubpath("2026/Trip/Web") && !ExportDestinationSpec.isSafeSubpath("a/../b"))
        #expect(!ExportDestinationSpec.isSafeSubpath("/abs") && !ExportDestinationSpec.isSafeSubpath("a//b") && !ExportDestinationSpec.isSafeSubpath(""))
    }
}
