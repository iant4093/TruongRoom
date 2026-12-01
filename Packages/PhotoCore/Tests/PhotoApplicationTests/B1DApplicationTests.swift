import Foundation
import Testing
import PhotoContracts
import PhotoDomain

/// Batch B1-D integration: S21b/S21c output-stage items with the S07 scheduler's observed estimates.
@Suite("Batch B1-D application: output-stage export items are their own estimate variant")
struct B1DApplicationTests {
    static func item(_ settings: ExportSettings, model: String? = "Canon EOS R7") -> ExportItemDescriptor {
        ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: 6960, height: 4640, settings: settings, encoderIdentity: "t",
                             encoderResidentBytes: 0, outputEstimateBytes: 1, cameraModel: model)
    }

    @Test("A resized or sharpened item is observed apart from a plain item of the same camera and precision (S07 EstimateBook variant), so neither judges the other")
    func stageItemsAreTheirOwnVariant() {
        let plain = HeavyJobDescriptor.export(Self.item(.jpegDefault))
        let resize = ExportResizeSettings(mode: .longEdge, a: Decimal(2048), b: nil, unit: .px, dontEnlarge: true, ppi: 240)
        let staged = HeavyJobDescriptor.export(Self.item(ExportSettings(format: .jpeg).with(resize: resize)))
        // ADR-111: every export renders at full float, 8-bit JPEG included.
        #expect(plain.estimateVariant == "Canon EOS R7|fullFloat")
        #expect(staged.estimateVariant == "Canon EOS R7|fullFloat|stage")
        #expect(plain.kind == staged.kind && plain.sizeClass == staged.sizeClass && plain.jobClass == .userExport && staged.jobClass == .userExport)
        // The plain variant's name is S07's (persisted estimates stay valid).
        #expect(HeavyJobDescriptor.exportVariant(model: "Canon EOS R7", precision: .fullFloat) == plain.estimateVariant)
        #expect(HeavyJobDescriptor.exportVariant(model: nil, precision: .fullFloat, stage: true) == "unknown|fullFloat|stage")
        // Both are export items of one heavy lane: the scheduler still runs one at a time.
        #expect(plain.noninterruptible && staged.noninterruptible)
    }

    @Test("S21d phase-2 fix: a grant's folder name is cut in the table constraint's unit — 255 Unicode code points, whole characters")
    func grantNameIsBoundedInCodePoints() {
        #expect(SourceFolderGrant.storedDisplayName("Card") == "Card")
        #expect(SourceFolderGrant.storedDisplayName("") == "")
        let ascii = String(repeating: "a", count: 300)
        #expect(SourceFolderGrant.storedDisplayName(ascii).unicodeScalars.count == 255)
        // "e" + combining acute: one character, two code points. 255 is odd, so 127 whole characters fit.
        let combining = String(repeating: "e\u{301}", count: 200)
        let stored = SourceFolderGrant.storedDisplayName(combining)
        #expect(stored.count == 127 && stored.unicodeScalars.count == 254)
        #expect(combining.hasPrefix(stored))
        // A flag is one character of two code points; a family emoji is one character of seven.
        let family = String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}", count: 40)
        let cut = SourceFolderGrant.storedDisplayName(family)
        #expect(cut.unicodeScalars.count <= 255 && cut.unicodeScalars.count % 7 == 0 && cut.count == 36)
    }
}
