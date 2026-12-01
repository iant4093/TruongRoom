import PhotoDomain
import Testing
@testable import PhotoApplication

/// ADR-098 results item 3 (Lightroom Classic, observed): Reset Crop (⌥⌘R) sets the straighten angle to 0 and
/// resets the frame; the flip is not part of Lightroom's crop. TruongRoom keeps the quarter turns, the flip and
/// Constrain (ADR-067), and stores the result as a `setCrop` with the Reset Crop step. The stored `resetCrop`
/// patch keeps its earlier meaning (old histories replay unchanged).
@Suite("Reset Crop resets the frame and the angle (ADR-098 item 3)")
struct ResetCropFrameTests {
    static let width = 6960
    static let height = 4640

    static func edited(turns: Int = 1, flip: Bool = true, constrain: Bool = false) throws -> CropValues {
        try CropValues(left: 100_000, top: 120_000, right: 850_000, bottom: 900_000, angleHundredths: 735, aspect: .free,
                       dihedral: .turns(turns, flipH: flip), constrain: constrain)
    }

    @Test("frameReset: whole frame, angle 0, Original aspect; turns, flip and Constrain kept")
    func frameReset() throws {
        let crop = try Self.edited(constrain: true)
        let reset = crop.frameReset
        #expect(reset.isFullFrame && reset.angleHundredths == 0 && reset.aspect == .original)
        #expect(reset.dihedral == .turns(1, flipH: true), "the turn and the flip are kept")
        #expect(reset.constrain, "Constrain is kept (ADR-067)")
        #expect(reset == CropValues.identity.with(dihedral: .turns(1, flipH: true)).with(constrain: true))
        // Without a turn or flip it is the old cleared value.
        let plain = try Self.edited(turns: 0, flip: false)
        #expect(plain.frameReset == plain.cleared)
        // The stored resetCrop patch keeps its recorded meaning (every field but Constrain).
        #expect(crop.cleared == CropValues.identity.with(constrain: true))
    }

    @Test("Reset Crop is named Reset Crop when it keeps a turn and a flip")
    func classify() throws {
        let crop = try Self.edited()
        #expect(CropStep.classify(from: crop, to: crop.frameReset) == .reset)
        #expect(CropStep.classify(from: crop, to: crop.cleared) == .reset, "the old reset is still named Reset Crop")
        // A frame already reset: nothing to name a reset.
        #expect(crop.frameReset.frameReset == crop.frameReset)
    }

    @Test("In the crop tool: Reset keeps the turn and the flip and is one Reset Crop step")
    func sessionReset() throws {
        let crop = try Self.edited()
        var session = CropSession(variantID: VariantID(), entry: crop, sourceWidth: Self.width, sourceHeight: Self.height)
        let changed = session.reset()
        #expect(changed && session.current == crop.frameReset)
        #expect(session.step == .reset && session.patch.historyLabel == "Reset Crop")
        #expect(session.patch == .setCrop(crop.frameReset, .reset))
        // A second Reset changes nothing.
        let again = session.reset()
        #expect(!again)
    }

    @Test("Outside a warp the reset frame is not refitted; under a warp with Constrain on it is (no fill)")
    func resolved() throws {
        let crop = try Self.edited(constrain: true)
        #expect(CropEditing.resetFrame(crop, sourceWidth: Self.width, sourceHeight: Self.height, lens: .identity) == crop.frameReset)
        let unconstrained = try Self.edited(constrain: false)
        let warp = try PerspectiveValues(vertical: 40)
        #expect(CropEditing.resetFrame(unconstrained, sourceWidth: Self.width, sourceHeight: Self.height, perspective: warp, lens: .identity)
            == unconstrained.frameReset, "Constrain off: the whole frame and its fill are kept")
        let refitted = CropEditing.resetFrame(crop, sourceWidth: Self.width, sourceHeight: Self.height, perspective: warp, lens: .identity)
        #expect(!refitted.isFullFrame && refitted.angleHundredths == 0 && refitted.dihedral == crop.dihedral && refitted.constrain)
    }
}
