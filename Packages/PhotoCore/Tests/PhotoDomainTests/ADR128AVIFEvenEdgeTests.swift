import Foundation
import Testing
@testable import PhotoDomain

/// ADR-128 item 1 (Beta 1 stopgap): an AVIF output whose final pixel width or height is odd is
/// refused with the ADR's stated reason (ImageIO's 512 × 512 4:2:0 grid needs even output edges,
/// MIAF §7.3.11.4.2), never resized, cropped or padded. HEIC and the other formats are unchanged
/// (ADR-128 item 3). The sizes below are hand-computed from the R7's 6960 × 4640 frame.
@Suite("ADR-128: AVIF refuses an odd output edge with the stated reason; HEIC and the other formats are unaffected")
struct ADR128AVIFEvenEdgeTests {
    /// ADR-128 item 1's reason, written out here (not read from the product constant).
    static let reason = "AVIF needs even width and height; choose a size with even edges or another format"
    static let r7 = OutputPixelSize(width: 6960, height: 4640)

    static func resize(_ mode: ExportResizeMode, _ a: String? = nil, _ b: String? = nil, dontEnlarge: Bool = true) -> ExportResizeSettings {
        ExportResizeSettings(mode: mode, a: a.flatMap { Decimal(string: $0) }, b: b.flatMap { Decimal(string: $0) }, unit: .px,
                             dontEnlarge: dontEnlarge, ppi: 240)
    }

    static func avif(_ resize: ExportResizeSettings) -> ExportSettings { ExportSettings(format: .avif).with(resize: resize) }

    @Test("The refusal's message is ADR-128's stated reason, word for word")
    func statedReason() {
        #expect(ResizeRefusal.avifOddEdge.message == Self.reason)
        #expect(ResizeRefusal.avifOddEdgeReason == Self.reason)
    }

    @Test("Odd height: long edge 2048 on a landscape R7 frame gives 2048 × 1365 and AVIF refuses it with the reason")
    func oddHeightRefused() {
        let settings = Self.avif(Self.resize(.longEdge, "2048"))
        #expect(settings.resize.outputSize(sourceWidth: 6960, sourceHeight: 4640) == .success(OutputPixelSize(width: 2048, height: 1365)),
                "the resize alone gives 2048 × 1365 (no silent change of the size)")
        #expect(settings.outputSize(sourceWidth: 6960, sourceHeight: 4640) == .failure(.avifOddEdge))
        if case .failure(let refusal) = settings.outputSize(sourceWidth: 6960, sourceHeight: 4640) {
            #expect(refusal.message == Self.reason)
        }
        #expect(settings.outputStagePlan(sourceWidth: 6960, sourceHeight: 4640) == .failure(.avifOddEdge))
        #expect(ExportFormat.avif.outputSizeRefusal(OutputPixelSize(width: 2048, height: 1365)) == .avifOddEdge)
    }

    @Test("Odd width: the portrait frame at long edge 2048 (1365 × 2048), a width & height box of 1001 × 800, and odd sizes at original size are refused")
    func oddWidthRefused() {
        #expect(Self.avif(Self.resize(.longEdge, "2048")).outputSize(sourceWidth: 4640, sourceHeight: 6960) == .failure(.avifOddEdge))
        // 1001 / 6960 < 800 / 4640: the width constrains; 4640 · 1001 / 6960 = 667.33 → 667: both odd.
        #expect(Self.avif(Self.resize(.widthHeight, "1001", "800")).outputSize(sourceWidth: 6960, sourceHeight: 4640) == .failure(.avifOddEdge))
        #expect(ExportFormat.avif.outputSizeRefusal(OutputPixelSize(width: 2047, height: 1366)) == .avifOddEdge)
        // The final size after crop and orientation: an odd-edged photo at its own size is refused too.
        #expect(Self.avif(.original).outputSize(sourceWidth: 6001, sourceHeight: 4000) == .failure(.avifOddEdge))
        #expect(Self.avif(.original).outputSize(sourceWidth: 4000, sourceHeight: 3001) == .failure(.avifOddEdge))
    }

    @Test("Even × even is allowed unchanged: long edge 2400 (2400 × 1600), long edge 1536 (1536 × 1024), and the 1600 × 2400 portrait")
    func evenAllowed() {
        #expect(Self.avif(Self.resize(.longEdge, "2400")).outputSize(sourceWidth: 6960, sourceHeight: 4640) == .success(OutputPixelSize(width: 2400, height: 1600)))
        #expect(Self.avif(Self.resize(.longEdge, "1536")).outputSize(sourceWidth: 6960, sourceHeight: 4640) == .success(OutputPixelSize(width: 1536, height: 1024)))
        #expect(Self.avif(Self.resize(.longEdge, "2400")).outputSize(sourceWidth: 4640, sourceHeight: 6960) == .success(OutputPixelSize(width: 1600, height: 2400)))
        let plan = try? Self.avif(Self.resize(.longEdge, "2400")).outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        #expect(plan?.outputSize == OutputPixelSize(width: 2400, height: 1600) && plan?.resizes == true)
        #expect(ExportFormat.avif.outputSizeRefusal(OutputPixelSize(width: 2, height: 2)) == nil)
    }

    @Test("Full-size R7 frames (6960 × 4640 and 4640 × 6960) are allowed as AVIF, and Don't enlarge keeping them is allowed too")
    func fullSizeR7Allowed() {
        #expect(Self.avif(.original).outputSize(sourceWidth: 6960, sourceHeight: 4640) == .success(Self.r7))
        #expect(Self.avif(.original).outputSize(sourceWidth: 4640, sourceHeight: 6960) == .success(OutputPixelSize(width: 4640, height: 6960)))
        #expect(Self.avif(Self.resize(.longEdge, "8000")).outputSize(sourceWidth: 6960, sourceHeight: 4640) == .success(Self.r7))
        let plan = try? Self.avif(.original).outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).get()
        #expect(plan?.isIdentity == true)
    }

    @Test("Every other format, HEIC above all, writes the odd sizes AVIF refuses (ADR-128 item 3: HEIC unchanged)")
    func otherFormatsUnaffected() {
        let odd = [OutputPixelSize(width: 2048, height: 1365), OutputPixelSize(width: 1365, height: 2048), OutputPixelSize(width: 6001, height: 4001),
                   OutputPixelSize(width: 1, height: 1)]
        for format in ExportFormat.allCases where format != .avif {
            for size in odd { #expect(format.outputSizeRefusal(size) == nil, "\(format) \(size)") }
            let settings = ExportSettings(format: format).with(resize: Self.resize(.longEdge, "2048"))
            #expect(settings.outputSize(sourceWidth: 6960, sourceHeight: 4640) == .success(OutputPixelSize(width: 2048, height: 1365)), "\(format)")
            #expect(settings.outputSize(sourceWidth: 4640, sourceHeight: 6960) == .success(OutputPixelSize(width: 1365, height: 2048)), "\(format)")
        }
        let heic = ExportSettings(format: .heic).with(bitDepth: 10).with(resize: Self.resize(.longEdge, "2048"))
        #expect(heic.outputStagePlan(sourceWidth: 6960, sourceHeight: 4640).map(\.outputSize) == .success(OutputPixelSize(width: 2048, height: 1365)))
    }

    @Test("The resize's own refusals come first: enlarging over 4× stays enlargementOverLimit for AVIF")
    func resizeRefusalsFirst() {
        let settings = Self.avif(Self.resize(.longEdge, "1001", dontEnlarge: false))
        #expect(settings.outputSize(sourceWidth: 201, sourceHeight: 101) == .failure(.enlargementOverLimit))
    }

    @Test("An item descriptor of an odd-edged AVIF output is refused (render path), an even one and a HEIC one are not")
    func descriptorRefused() {
        func descriptor(_ settings: ExportSettings) -> ExportItemDescriptor {
            ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: 6960, height: 4640, settings: settings, encoderIdentity: "t",
                                 encoderResidentBytes: 1 << 20, outputEstimateBytes: 1 << 20, cameraModel: "Canon EOS R7")
        }
        let odd = descriptor(Self.avif(Self.resize(.longEdge, "2048")))
        #expect(odd.outputStageRefused && odd.renderPath == .refused)
        let even = descriptor(Self.avif(Self.resize(.longEdge, "2400")))
        #expect(!even.outputStageRefused && even.renderPath != .refused && even.outputWidth == 2400 && even.outputHeight == 1600)
        let heic = descriptor(ExportSettings(format: .heic).with(resize: Self.resize(.longEdge, "2048")))
        #expect(!heic.outputStageRefused && heic.renderPath != .refused && heic.outputHeight == 1365)
    }
}
