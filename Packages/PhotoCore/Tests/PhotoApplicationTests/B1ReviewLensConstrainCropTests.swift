import Foundation
import PhotoDomain
import Testing
@testable import PhotoApplication

/// ADR-115 area review B1-B/B1-C, findings F1 and F3: Constrain to Image keeps the fill a lens
/// correction leaves out of the crop on **every** path, not only inside a Lens Corrections gesture.
/// The case is the Lightroom workflow the Lens Corrections panel's help describes: Manual
/// Distortion −50 leaves white fill at the corners (the Manual distortion is not frame-filled), and
/// ticking Constrain Crop must shrink the crop so none is left. Before the fix the Constrain toggle,
/// Reset Crop, the crop tool (entry, handle drags, Reset) and Transform steps solved against a
/// lens-free frame and kept the full-frame rectangle.
@Suite("B1 review F1/F3: Constrain Crop under the lens warp")
struct B1ReviewLensConstrainCropTests {
    static let width = 6960
    static let height = 4640
    static let source = GeometrySourceSize(width: width, height: height)

    /// Manual Distortion −50 (Lens Corrections ▸ Manual).
    static let lens = LensCorrectionValues(manual: LensManualValues.identity.with(.distortion, -50))

    static func frame(_ crop: CropValues, perspective: PerspectiveValues = .identity) -> CropFrame {
        CropFrame(crop, sourceWidth: width, sourceHeight: height, perspective: perspective, lens: lens)
    }

    static func noFill(_ crop: CropValues, perspective: PerspectiveValues = .identity) -> Bool {
        frame(crop, perspective: perspective).isValid(crop.rect)
    }

    @Test("Precondition: Manual Distortion −50 leaves fill in the full frame")
    func precondition() throws {
        let full = try CropValues(constrain: true)
        #expect(!Self.noFill(full), "the full frame shows fill at the corners under Manual Distortion −50")
        #expect(CropFrame(full, sourceWidth: Self.width, sourceHeight: Self.height).isValid(full.rect), "without the lens it would be valid")
    }

    @Test("The Constrain Crop checkbox (Lens Corrections and Transform panels) shrinks the crop until no fill is left")
    func constrainToggle() throws {
        let off = try CropValues()
        let on = CropEditing.setConstrain(true, in: off, sourceWidth: Self.width, sourceHeight: Self.height, lens: Self.lens)
        #expect(on.constrain && !on.isFullFrame && Self.noFill(on))
        // Off again keeps the rectangle and changes only the flag (ADR-067).
        let offAgain = CropEditing.setConstrain(false, in: on, sourceWidth: Self.width, sourceHeight: Self.height, lens: Self.lens)
        #expect(!offAgain.constrain && offAgain.rect == on.rect)
    }

    @Test("Reset Crop (⌥⌘R) with Constrain on resets to the largest frame without fill")
    func resetCrop() throws {
        let edited = try CropValues(left: 50_000, top: 60_000, right: 900_000, bottom: 950_000, angleHundredths: 300, aspect: .free, constrain: true)
        let reset = CropEditing.resetFrame(edited, sourceWidth: Self.width, sourceHeight: Self.height, lens: Self.lens)
        #expect(reset.angleHundredths == 0 && reset.aspect == .original && reset.constrain && Self.noFill(reset))
        #expect(!reset.isFullFrame)
        // Constrain off: the whole frame and its fill are kept.
        let free = CropEditing.resetFrame(edited.with(constrain: false), sourceWidth: Self.width, sourceHeight: Self.height, lens: Self.lens)
        #expect(free.isFullFrame)
    }

    @Test("The crop tool solves under the lens: entry, a corner dragged outward, a move, the angle, the aspect, Reset and the Constrain checkbox")
    func cropTool() throws {
        var session = CropSession(variantID: VariantID(), entry: try CropValues(constrain: true), sourceWidth: Self.width, sourceHeight: Self.height,
                                  lens: Self.lens)
        #expect(session.hasChanges && Self.noFill(session.current), "entering the tool refits a rectangle that shows fill")
        let start = session.current.rect
        session.drag(.topLeft, from: start, to: (x: 0, y: 0), symmetric: false, toggleLock: false)
        #expect(Self.noFill(session.current), "a corner dragged outward stops at the valid boundary")
        session.move(from: session.current.rect, byX: -0.2, y: -0.2)
        #expect(Self.noFill(session.current))
        session.setAngle(hundredths: 250)
        #expect(Self.noFill(session.current))
        session.setAspect(try #require(CropAspect.reduced(width: 16, height: 9)))
        #expect(Self.noFill(session.current))
        session.reset()
        #expect(Self.noFill(session.current) && !session.current.isFullFrame && session.current.angleHundredths == 0)
        session.setConstrain(false)
        session.drag(.bottomRight, from: session.current.rect, to: (x: 1, y: 1), symmetric: false, toggleLock: false)
        session.setConstrain(true)
        #expect(Self.noFill(session.current), "the Constrain to Image checkbox refits under the lens")
    }

    @Test("A Transform step (slider commit and Reset Transform) refits under the perspective and the lens together")
    func transformStep() throws {
        let recipe = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero).upgradedToCurrentGraph()
            .with(lensManual: LensManualValues.identity.with(.distortion, -50))
        let constrained = CropEditing.setConstrain(true, in: try CropValues(), sourceWidth: Self.width, sourceHeight: Self.height, lens: Self.lens)
        let start = recipe.with(crop: constrained)
        for value in [-30, 30] {
            let stepped = EditPatch.setPerspective(.vertical, value, source: Self.source).applied(to: start)
            #expect(Self.noFill(stepped.crop, perspective: stepped.perspective), "Vertical \(value)")
            #expect(stepped.crop == CropEditing.resolved(constrained, sourceWidth: Self.width, sourceHeight: Self.height,
                                                         perspective: stepped.perspective, lens: Self.lens))
            let reset = EditPatch.resetPerspective(source: Self.source).applied(to: stepped)
            #expect(Self.noFill(reset.crop), "Reset Transform, Vertical \(value)")
        }
        // The pure rule the live Transform gesture uses.
        let perspective = try PerspectiveValues(vertical: 30)
        let live = PerspectiveEditing.resolvedCrop(constrained, perspective: perspective, lens: Self.lens, source: Self.source)
        #expect(Self.noFill(live, perspective: perspective))
    }

    @Test("F3: framePoint inverts sourcePoint when a perspective and a lens map are both present")
    func framePointInverse() throws {
        let perspective = try PerspectiveValues(vertical: 25)
        let frame = CropFrame(sourceWidth: Self.width, sourceHeight: Self.height, angleHundredths: 120, perspective: perspective, lens: Self.lens)
        try #require(frame.homography != nil && frame.lens != nil)
        for (x, y) in [(0.5, 0.5), (0.3, 0.4), (0.7, 0.65), (0.15, 0.8)] {
            let source = frame.sourcePoint(x: x, y: y)
            let back = frame.framePoint(source: source)
            #expect(abs(back.x - x) < 1e-6 && abs(back.y - y) < 1e-6, "(\(x), \(y)) → \(back)")
        }
        // The anchor Constrain shrinks toward is inside the window, and a fitted crop has no fill.
        let anchor = try #require(CropConstraint.validAnchor(frame: frame))
        #expect(anchor.x > 0 && anchor.x < 1 && anchor.y > 0 && anchor.y < 1)
        let fitted = CropConstraint.fitted(CropRect(left: 0, top: 0, right: 1, bottom: 1), frame: frame)
        #expect(frame.isValid(fitted) && fitted.width > 0.5)
    }
}
