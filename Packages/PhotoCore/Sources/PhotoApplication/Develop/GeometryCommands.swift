import Foundation
import PhotoContracts
import PhotoDomain

/// One crop-tool session on one photo (S16; brief sections 4–5 as fixed by the dispatch): from
/// entering the tool (`R`, the Crop button) to committing (`R` again, Return, Done) or cancelling
/// (Escape).
///
/// - **One history step per committed session.** While the tool is open every change is
///   transient: the canvas shows it, and it is checkpointed like a slider drag (at most once per
///   second), so a crash restores it as a "Recovered" step (ADR-040 item 2). Committing submits
///   exactly one `edit.geometry` command with the whole `crop` operation as the session left it;
///   a session that changed nothing submits none.
/// - **Escape cancels without history** (document 33: Escape cancels an active uncommitted canvas
///   gesture): the crop returns to its value at entry, the checkpoint is deleted, and no revision
///   or history event exists.
/// - **Constrain is resolved here**, when the user edits: the stored rectangle is always the
///   resolved one (rendering never runs the solver).
///
/// It is a value: the Develop controller owns it and renders ``current``; the overlay and panel
/// call the mutating operations. Each returns true when the crop changed.
public struct CropSession: Sendable, Hashable {
    public let variantID: VariantID
    public let gestureID: GestureID
    /// The oriented, uncropped source size (frames S and T).
    public let sourceWidth: Int
    public let sourceHeight: Int
    /// The predicted head's crop when the tool was entered (what Escape restores).
    public let entry: CropValues
    /// S16b: the head's perspective while the tool is open (fixed for the session; the Transform
    /// rows are disabled in the crop tool). Every validity test and refit runs under it.
    public let perspective: PerspectiveValues
    /// B1 review F1: the head's lens operations while the tool is open (fixed for the session; Lens
    /// Corrections edits are refused while the crop tool is active). Their geometry (profile and
    /// Manual distortion) is part of the warp every validity test and refit runs under (S17b), so
    /// Constrain to Image keeps the fill a lens correction leaves out of the rectangle.
    public let lens: LensCorrectionValues
    public private(set) var current: CropValues
    /// What the user did in this session (names the history step).
    public private(set) var actions: Set<CropStep> = []
    /// Transient updates (value log length; the checkpoint cadence counts them).
    public private(set) var updates = 0

    /// Entering the tool. With Constrain on, a rectangle that is no longer valid (for example a
    /// crop imported with fill) is refitted at once; that refit is part of the session.
    public init(
        variantID: VariantID, gestureID: GestureID = GestureID(), entry: CropValues, sourceWidth: Int, sourceHeight: Int,
        perspective: PerspectiveValues = .identity, lens: LensCorrectionValues = .identity
    ) {
        self.variantID = variantID
        self.gestureID = gestureID
        self.sourceWidth = max(1, sourceWidth)
        self.sourceHeight = max(1, sourceHeight)
        self.entry = entry
        self.perspective = perspective
        self.lens = lens
        current = CropEditing.resolved(entry, sourceWidth: max(1, sourceWidth), sourceHeight: max(1, sourceHeight), perspective: perspective,
                                       lens: lens)
        if current != entry { actions.insert(.crop) }
    }

    public var hasChanges: Bool { current != entry }

    /// The step a commit of this session is called: a session of turns and flips only is named by
    /// their net effect; one kind of action is named after it; a return to every default is
    /// "Reset Crop"; anything else is "Crop".
    public var step: CropStep {
        let turns: Set<CropStep> = [.rotateLeft, .rotateRight, .flipHorizontal, .flipVertical]
        if !actions.isEmpty, actions.isSubset(of: turns) { return CropStep.classify(from: entry, to: current) }
        if actions.count == 1, let only = actions.first { return only }
        if current.isIdentity, !entry.isIdentity { return .reset }
        // ADR-067: Reset Crop keeps the per-photo Constrain flag, so the reset state of a photo
        // with Constrain on is not the identity. A session that ends at its entry's cleared
        // values is a Reset Crop whatever was tried before the reset (as `CropStep.classify`).
        if current == entry.cleared, current != entry { return .reset }
        // ADR-098 item 3: Reset Crop keeps the turns and the flip (``CropValues/frameReset``).
        if current == entry.frameReset, current != entry { return .reset }
        return .crop
    }

    /// The patch a commit submits (and each checkpoint carries).
    public var patch: EditPatch { .setCrop(current, step) }

    // MARK: Operations

    private mutating func apply(_ updated: CropValues, _ action: CropStep) -> Bool {
        guard updated != current else { return false }
        current = updated
        actions.insert(action)
        updates += 1
        return true
    }

    /// A handle drag or a move of the rectangle (already clamped by ``CropEditing``).
    @discardableResult
    public mutating func setRect(_ rect: CropRect) -> Bool {
        apply(CropEditing.setRect(rect, in: current), .crop)
    }

    /// The handle drag of the overlay: `start` is the rectangle when the drag began, `point` the
    /// pointer in T fractions.
    @discardableResult
    public mutating func drag(_ handle: CropHandle, from start: CropRect, to point: (x: Double, y: Double), symmetric: Bool, toggleLock: Bool) -> Bool {
        setRect(CropEditing.drag(handle, from: start, to: point, crop: current, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                 symmetric: symmetric, toggleLock: toggleLock, perspective: perspective, lens: lens))
    }

    /// Dragging inside the rectangle: the frame moves over the still photo (ADR-054 item 3).
    @discardableResult
    public mutating func move(from start: CropRect, byX dx: Double, y dy: Double) -> Bool {
        setRect(CropEditing.move(start, byX: dx, y: dy, crop: current, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                 perspective: perspective, lens: lens))
    }

    @discardableResult
    public mutating func setAngle(hundredths: Int) -> Bool {
        apply(CropEditing.setAngle(hundredths, in: current, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective,
                                   lens: lens), .straighten)
    }

    /// The level tool or ⌘-drag: a reference line in **source** pixels (S16b: in S′, the frame
    /// after the perspective homography; S itself without one).
    @discardableResult
    public mutating func straighten(from start: GeometryPoint, to end: GeometryPoint) -> Bool {
        apply(CropEditing.straighten(from: start, to: end, in: current, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                     perspective: perspective, lens: lens), .straighten)
    }

    @discardableResult
    public mutating func setAspect(_ aspect: CropAspect) -> Bool {
        apply(CropEditing.setAspect(aspect, in: current, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens),
              .aspect)
    }

    /// `X`.
    @discardableResult
    public mutating func swapAspect() -> Bool {
        apply(CropEditing.swapAspect(in: current, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens), .aspect)
    }

    /// `A`.
    @discardableResult
    public mutating func toggleLock() -> Bool {
        apply(CropEditing.toggleLock(in: current, sourceWidth: sourceWidth, sourceHeight: sourceHeight), .aspect)
    }

    @discardableResult
    public mutating func setConstrain(_ on: Bool) -> Bool {
        apply(CropEditing.setConstrain(on, in: current, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens),
              .constrain)
    }

    /// ⌘] / ⌘[ while the tool is open: part of the session.
    @discardableResult
    public mutating func rotate(clockwise: Bool) -> Bool {
        apply(current.rotated(clockwise: clockwise), clockwise ? .rotateRight : .rotateLeft)
    }

    @discardableResult
    public mutating func flip(_ axis: CropFlipAxis) -> Bool {
        apply(axis == .horizontal ? current.flippedHorizontally() : current.flippedVertically(),
              axis == .horizontal ? .flipHorizontal : .flipVertical)
    }

    /// Crop to Original (⌥⇧⌘R) while the tool is open: the same as Reset (ADR-098 results item 3; see
    /// ``CropEditing/cropToOriginal(_:sourceWidth:sourceHeight:perspective:lens:)``), named Reset Crop. ADR-115 area review
    /// F1: it IS ``reset()``, so it solves under the session's whole warp (perspective and lens geometry) exactly as Reset does.
    @discardableResult
    public mutating func cropToOriginal() -> Bool {
        reset()
    }

    /// Reset Crop while the tool is open (ADR-098 item 3, Lightroom Classic): the whole frame, angle 0
    /// and the Original aspect; the turns, the flip and Constrain, the per-photo flag (ADR-067), are
    /// kept (``CropValues/frameReset``). S16b: under a warp with Constrain on, the whole frame is then
    /// refitted, so no fill appears; with it off the fill shows.
    @discardableResult
    public mutating func reset() -> Bool {
        apply(CropEditing.resetFrame(current, sourceWidth: sourceWidth, sourceHeight: sourceHeight, perspective: perspective, lens: lens), .reset)
    }
}

extension CropEditing {
    /// Crop to Original (⌥⇧⌘R; keymap pass row 8.5, ADR-090.3). Lightroom Classic, observed (ADR-098
    /// results item 3): it resets the straighten angle to 0 and the frame, as Reset Crop (⌥⌘R) does. So it
    /// is ``resetFrame(_:sourceWidth:sourceHeight:perspective:)``: the whole frame at angle 0 and the Original
    /// aspect, the quarter turns, the flip and Constrain kept (refitted under a warp with Constrain on).
    /// (The keymap pass's reading kept the angle; that is withdrawn.)
    ///
    /// ADR-115 area review F1: with Constrain on the reset frame is refitted under the perspective **and** the recipe's lens
    /// geometry (Manual Distortion leaves fill at the corners); `lens` has no default so no caller can leave it out.
    public static func cropToOriginal(
        _ crop: CropValues, sourceWidth: Int, sourceHeight: Int, perspective: PerspectiveValues = .identity, lens: LensCorrectionValues
    ) -> CropValues {
        resolved(crop.frameReset, sourceWidth: max(1, sourceWidth), sourceHeight: max(1, sourceHeight), perspective: perspective, lens: lens)
    }
}

/// `⇧A` in the crop tool (keymap pass row 8.3, ADR-090.3; Lightroom's "crop to the same aspect ratio as the
/// previous crop"): the ratio the last committed crop of this app session left, as its short and long
/// side. A locked ratio is kept exactly; an Original or Free crop gives the pixel ratio of its rectangle
/// (reduced, or rounded to terms of at most 9999). It is applied in the orientation of the rectangle it
/// is applied to, as the aspect menu's presets are.
public struct PreviousCropAspect: Sendable, Hashable {
    public let short: Int
    public let long: Int

    public init?(short: Int, long: Int) {
        guard let reduced = CropAspect.reduced(width: max(short, long), height: min(short, long)),
              case .ratio(let w, let h) = reduced else { return nil }
        self.short = h
        self.long = w
    }

    /// The ratio `crop` leaves on a source of `sourceWidth × sourceHeight`: its locked ratio, or else
    /// its rectangle's; nil for an Original or Free crop of the whole frame (nothing to repeat).
    public init?(of crop: CropValues, sourceWidth: Int, sourceHeight: Int) {
        if case .ratio(let w, let h) = crop.aspect {
            self.init(short: min(w, h), long: max(w, h))
            return
        }
        guard !crop.isFullFrame else { return nil }
        let width = crop.rect.width * Double(max(1, sourceWidth)), height = crop.rect.height * Double(max(1, sourceHeight))
        guard width >= 1, height >= 1 else { return nil }
        let long = max(width, height), short = min(width, height)
        if long.rounded() <= Double(CropAspect.maximumTerm) {
            self.init(short: max(1, Int(short.rounded())), long: Int(long.rounded()))
        } else {
            let scale = Double(CropAspect.maximumTerm) / long
            self.init(short: max(1, Int((short * scale).rounded())), long: Int((long * scale).rounded()))
        }
    }

    /// The aspect to store: the long side along the rectangle's long side (`landscape`).
    public func aspect(landscape: Bool) -> CropAspect {
        CropAspect.reduced(width: landscape ? long : short, height: landscape ? short : long) ?? .free
    }
}

/// How a crop session ends.
public enum CropSessionEnd: Sendable, Hashable {
    /// `R`, Return or Done with changes: one `edit.geometry` command.
    case commit(EditPatch)
    /// `R`, Return or Done without changes: nothing to save.
    case unchanged
    /// Escape: back to the entry state, no history.
    case cancelled

    /// The end of a session the user committed: its one patch, or `unchanged`.
    public static func committing(_ session: CropSession) -> CropSessionEnd {
        session.hasChanges ? .commit(session.patch) : .unchanged
    }
}

/// The crop tool's guide overlays, cycled with `O` (display state only; never in a recipe).
public enum CropGuide: String, Sendable, Hashable, CaseIterable {
    case thirds
    case grid
    case diagonal
    case none

    public var label: String {
        switch self {
        case .thirds: "Rule of Thirds"
        case .grid: "Grid"
        case .diagonal: "Diagonal"
        case .none: "No Guides"
        }
    }

    /// `O`: the next guide.
    public var next: CropGuide {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// The aspect menu of the crop panel (S16 brief section 4), in display order. Each preset is in
/// the orientation of the current rectangle when it is chosen (`X` turns it).
public enum CropAspectPreset: String, Sendable, Hashable, CaseIterable {
    case original
    case free
    case square = "1x1"
    case fourByFive = "4x5"
    case eightAndHalfByEleven = "8.5x11"
    case fiveBySeven = "5x7"
    case twoByThree = "2x3"
    case fourByThree = "4x3"
    case sixteenByNine = "16x9"
    case sixteenByTen = "16x10"

    public var label: String {
        switch self {
        case .original: "Original"
        case .free: "Free"
        case .square: "1 × 1"
        case .fourByFive: "4 × 5 / 8 × 10"
        case .eightAndHalfByEleven: "8.5 × 11"
        case .fiveBySeven: "5 × 7"
        case .twoByThree: "2 × 3 / 4 × 6"
        case .fourByThree: "4 × 3"
        case .sixteenByNine: "16 × 9"
        case .sixteenByTen: "16 × 10"
        }
    }

    /// The preset's two terms, short side first (reduced); nil for Original and Free.
    public var terms: (short: Int, long: Int)? {
        switch self {
        case .original, .free: nil
        case .square: (1, 1)
        case .fourByFive: (4, 5)
        case .eightAndHalfByEleven: (17, 22)
        case .fiveBySeven: (5, 7)
        case .twoByThree: (2, 3)
        case .fourByThree: (3, 4)
        case .sixteenByNine: (9, 16)
        case .sixteenByTen: (5, 8)
        }
    }

    /// The aspect to store: the long side along the rectangle's long side (`landscape`: the
    /// current rectangle is at least as wide as it is high, in pixels).
    public func aspect(landscape: Bool) -> CropAspect {
        guard let terms else { return self == .free ? .free : .original }
        return CropAspect.reduced(width: landscape ? terms.long : terms.short, height: landscape ? terms.short : terms.long) ?? .free
    }

    /// The preset a stored aspect belongs to (either orientation), or nil for a custom ratio.
    public static func preset(of aspect: CropAspect) -> CropAspectPreset? {
        switch aspect {
        case .free: return .free
        case .original: return .original
        case .ratio(let width, let height):
            return allCases.first { preset in
                guard let terms = preset.terms else { return false }
                return (terms.short == min(width, height)) && (terms.long == max(width, height))
            }
        }
    }
}
