import PhotoDomain
import Testing
@testable import PhotoApplication

/// ADR-098 results item 8: a RAW Apple's RAW engine cannot decode is catalogued as an Unsupported RAW, and the
/// import report row says why.
@Suite("Unsupported RAW import note and report text (ADR-098 item 8)")
struct UnsupportedRawImportTextTests {
    static func metadata(_ source: SourceSizeSource, kind: SourceMediaKind = .raw) -> SourceImageMetadata {
        var metadata = SourceImageMetadata(
            width: 4208, height: 3120, orientation: 1, orientationInvalid: false, captureTime: nil, captureOffset: nil, make: "Xiaomi",
            model: "HM NOTE 1LTE", lensModel: nil, lensMake: nil, focalLength: nil, fNumber: nil, exposureTime: nil, iso: nil,
            typeIdentifier: "com.adobe.raw-image", mediaKind: kind
        )
        metadata.sizeSource = source
        return metadata
    }

    @Test("Only a RAW whose size Apple's engine does not declare (the DNG's own size) gets the note")
    func noteCode() {
        #expect(ImportCoordinator.noteCode(for: Self.metadata(.dngDeclared)) == .unsupportedRAW)
        #expect(ImportCoordinator.noteCode(for: Self.metadata(.imageIO)) == nil)
        #expect(ImportCoordinator.noteCode(for: Self.metadata(.rawProvider)) == nil, "the RAW provider knows the file")
        #expect(ImportCoordinator.noteCode(for: Self.metadata(.dngDeclared, kind: .rendered)) == nil)
        #expect(SourceSizeSource.dngDeclared.appleCannotDecode && !SourceSizeSource.imageIO.appleCannotDecode
            && !SourceSizeSource.rawProvider.appleCannotDecode)
    }

    @Test("The report row reads Imported (Unsupported RAW) with why; an imported row's transfer detail never hides it")
    func reportText() {
        let code = ImportNoteCode.unsupportedRAW.rawValue
        #expect(ImportOutcomeText.state(.imported, code: code) == "Imported (Unsupported RAW)")
        #expect(ImportOutcomeText.state(.imported, code: nil) == "Imported")
        #expect(ImportOutcomeText.state(.unsupported, code: "unsupportedFormat") == "Unsupported")
        let reason = ImportOutcomeText.reason(code: code, detail: "referenced")
        #expect(reason == ImportOutcomeText.unsupportedRAWNote)
        #expect(reason?.contains("Unsupported RAW") == true && reason?.contains("Apple's RAW decoder") == true)
        #expect(ImportOutcomeText.reason(code: code, detail: "cloned") == ImportOutcomeText.unsupportedRAWNote)
        // Rows that were not imported keep their reasons.
        #expect(ImportOutcomeText.reason(code: "unsupportedFormat", detail: "invalidDimensions") == "The file declares no valid image size")
    }
}
