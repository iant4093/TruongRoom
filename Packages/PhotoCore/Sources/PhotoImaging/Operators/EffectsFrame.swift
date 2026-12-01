import Foundation
import PhotoDomain

/// The user's dihedral element D of the crop operation (S16 brief section 1): `quarterTurns`
/// clockwise quarter turns of the crop frame K, then an optional horizontal flip, giving the
/// output frame O. One clockwise turn sends pixel (a, b) of a `w × h` image to
/// `(h − 1 − b, a)` of an `h × w` image.
///
/// Before S16 the element is always the identity. S16 passes its own value here; the eight
/// elements are tested against the independent oracle's rotation by construction (G-9).
public struct EffectsDihedral: Sendable, Hashable {
    public static let identity = EffectsDihedral(unchecked: 0, false)

    /// 0…3, clockwise.
    public let quarterTurns: Int
    public let flipH: Bool

    private init(unchecked quarterTurns: Int, _ flipH: Bool) {
        self.quarterTurns = quarterTurns
        self.flipH = flipH
    }

    /// Any number of quarter turns is reduced to 0…3.
    public init(quarterTurns: Int, flipH: Bool = false) {
        self.init(unchecked: ((quarterTurns % 4) + 4) % 4, flipH)
    }

    public var isIdentity: Bool { quarterTurns == 0 && !flipH }
    /// Whether the output frame's width is the crop frame's height.
    public var swapsAxes: Bool { quarterTurns % 2 == 1 }

    /// The eight elements, turns 0…3 without and then with the flip.
    public static let all: [EffectsDihedral] = [false, true].flatMap { flip in (0..<4).map { EffectsDihedral(quarterTurns: $0, flipH: flip) } }

    /// The crop-frame pixel `D⁻¹(x, y)` of output pixel `(x, y)`; the output frame is
    /// `outputWidth × outputHeight`. An exact integer permutation (no resampling).
    public func sourcePixel(x: Int, y: Int, outputWidth: Int, outputHeight: Int) -> (x: Int, y: Int) {
        let unflipped = flipH ? outputWidth - 1 - x : x
        switch quarterTurns {
        case 1: return (y, outputWidth - 1 - unflipped)
        case 2: return (outputWidth - 1 - unflipped, outputHeight - 1 - y)
        case 3: return (outputHeight - 1 - y, unflipped)
        default: return (unflipped, y)
        }
    }
}

/// **The one input of the crop-relative stages** (`postCropVignette` and `grain`): where the
/// image a render feeds to them sits in the output frame, and how the output frame maps to the
/// photo (S16 brief sections 1–3; operator sheets 6.1 "Geometry" and 6.2 "Coordinates", C-29).
///
/// Frames (continuous coordinates, upper-left origin, pixel (m, n) centered at (m + 0.5, n + 0.5)):
/// - **S**, the oriented source, `sourceWidth × sourceHeight` full-resolution pixels;
/// - **T**, S rotated by the straighten angle about its center; the crop rectangle is
///   axis-aligned in T. **The grain lattice sits on the integer points of T**
///   (`q = R(−θ)·(p_S − c) + c`), so grain stays attached to the photo for any crop
///   translation, angle, dihedral element or render scale;
/// - **K**, the crop rectangle `frameX, frameY, frameWidth, frameHeight` in T;
/// - **O**, K after the dihedral element; `outputWidth × outputHeight` is the **whole** output
///   frame in pixels of this render (the full-resolution crop at 100% and in export, smaller
///   on the fit surface). **The vignette is defined on O.**
/// - the rendered image is the rectangle of O that starts at `originX, originY` (0, 0 unless
///   the image is a region of a full-resolution surface) and has the image's own size.
///
/// Without a geometry node the crop is the whole oriented image: ``whole(imageWidth:imageHeight:sourceWidth:sourceHeight:)``
/// and ``buffer(_:isFullResolution:fullWidth:fullHeight:)`` build the identity frame of a
/// render surface. **With one (S16, S16b; batch B1-C) the hookup is one line**: after the
/// geometry node the graph walker passes ``init(plan:outputWidth:outputHeight:)`` instead.
/// Nothing else in the two stages changes.
///
/// The render scale is not a separate number: it is `outputWidth / frameWidth` (per axis; see
/// ``stepX``), so a fit surface whose two sides round differently is still exact.
public struct EffectsFrame: Sendable, Hashable {
    public let sourceWidth: Int
    public let sourceHeight: Int
    public let frameX: Double
    public let frameY: Double
    public let frameWidth: Double
    public let frameHeight: Double
    /// The straighten angle θ in degrees (S16's sign: positive turns the content
    /// counterclockwise on screen). It relates T to S; the lattice itself is axis-aligned in T.
    public let angle: Double
    public let dihedral: EffectsDihedral
    public let outputWidth: Int
    public let outputHeight: Int
    public let originX: Int
    public let originY: Int

    public init(
        sourceWidth: Int, sourceHeight: Int, frameX: Double = 0, frameY: Double = 0, frameWidth: Double? = nil,
        frameHeight: Double? = nil, angle: Double = 0, dihedral: EffectsDihedral = .identity, outputWidth: Int, outputHeight: Int,
        originX: Int = 0, originY: Int = 0
    ) {
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.frameX = frameX
        self.frameY = frameY
        self.frameWidth = frameWidth ?? Double(sourceWidth)
        self.frameHeight = frameHeight ?? Double(sourceHeight)
        self.angle = angle
        self.dihedral = dihedral
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.originX = originX
        self.originY = originY
    }

    /// The same frame at a render scale (render pixels per full-resolution crop pixel): the
    /// output frame is the rounded scaled crop, turned by the dihedral element.
    public init(
        sourceWidth: Int, sourceHeight: Int, frameX: Double = 0, frameY: Double = 0, frameWidth: Double? = nil,
        frameHeight: Double? = nil, angle: Double = 0, dihedral: EffectsDihedral = .identity, scale: Double = 1
    ) {
        let width = frameWidth ?? Double(sourceWidth)
        let height = frameHeight ?? Double(sourceHeight)
        let wide = max(1, Int((width * scale).rounded(.toNearestOrAwayFromZero)))
        let high = max(1, Int((height * scale).rounded(.toNearestOrAwayFromZero)))
        self.init(
            sourceWidth: sourceWidth, sourceHeight: sourceHeight, frameX: frameX, frameY: frameY, frameWidth: width, frameHeight: height,
            angle: angle, dihedral: dihedral, outputWidth: dihedral.swapsAxes ? high : wide, outputHeight: dihedral.swapsAxes ? wide : high
        )
    }

    /// **The S15 × S16 hookup** (batch B1-C): the frame of the geometry node's output, which is
    /// the whole output frame O at the render's scale (`outputWidth × outputHeight`, the node's
    /// own output size).
    ///
    /// K is the plan's **continuous** crop rectangle in T, `(left·W, top·H)` with the size
    /// `((right − left)·W, (bottom − top)·H)`: step 2 of the node's inverse map reads
    /// `p_T = left·W + q_K.x·(right − left)·W / W_c` (``GeometryPlan``), and ``latticePoint(i:j:)``
    /// is `frameX + (x + 0.5)·frameWidth / cropPixelWidth`, so the two are the same point: the
    /// grain lattice coordinate of an output pixel is exactly where the resample reads T (S16
    /// brief section 3). The rounded pixel size `W_c × H_c` would move the lattice against the
    /// photo by up to half a pixel across the frame. The vignette's `W × H` is the same rectangle
    /// (as in S15's G-9 frames).
    ///
    /// `angle` is the angle of step 3: the crop's straighten angle plus the perspective's Rotate
    /// (S16b). A perspective homography (step 4) acts between T and S and is not part of this
    /// frame: the lattice stays axis-aligned in T, so grain is never warped by a Transform edit.
    public init(plan: GeometryPlan, outputWidth: Int, outputHeight: Int) {
        let crop = plan.crop
        self.init(
            sourceWidth: plan.sourceWidth, sourceHeight: plan.sourceHeight,
            frameX: crop.leftFraction * Double(plan.sourceWidth), frameY: crop.topFraction * Double(plan.sourceHeight),
            frameWidth: (crop.rightFraction - crop.leftFraction) * Double(plan.sourceWidth),
            frameHeight: (crop.bottomFraction - crop.topFraction) * Double(plan.sourceHeight),
            // Hundredths plus tenths of a degree: exactly the crop's angle without a Rotate. The Rotate is
            // the angle it adds to step 3 (its sign depends on the perspective's version, ADR-099.3).
            angle: crop.angleDegrees + Double(plan.perspective.angleTenths) / 10,
            dihedral: EffectsDihedral(quarterTurns: crop.dihedral.quarterTurns, flipH: crop.dihedral.flipH),
            outputWidth: outputWidth, outputHeight: outputHeight
        )
    }

    /// An image that holds the whole oriented photo (a fit surface, an export surface, a preview
    /// decode), uncropped. Without a known full size the image's own size stands for it (exact
    /// for export, where the image is the full-resolution source).
    public static func whole(imageWidth: Int, imageHeight: Int, sourceWidth: Int? = nil, sourceHeight: Int? = nil) -> EffectsFrame {
        EffectsFrame(sourceWidth: sourceWidth ?? imageWidth, sourceHeight: sourceHeight ?? imageHeight, outputWidth: imageWidth,
                     outputHeight: imageHeight)
    }

    /// A buffer of the render engine, uncropped: the fit surface (the whole photo at its scale)
    /// or a full-resolution surface (the whole photo, or the region `descriptor` names).
    public static func buffer(_ descriptor: BufferDescriptor, isFullResolution: Bool, fullWidth: Int, fullHeight: Int) -> EffectsFrame {
        if isFullResolution {
            return EffectsFrame(sourceWidth: fullWidth, sourceHeight: fullHeight, outputWidth: fullWidth, outputHeight: fullHeight,
                                originX: descriptor.regionOriginX, originY: descriptor.regionOriginY)
        }
        return whole(imageWidth: descriptor.width, imageHeight: descriptor.height, sourceWidth: fullWidth, sourceHeight: fullHeight)
    }

    /// The same frame for an image that starts at another pixel of the output frame.
    public func at(originX: Int, originY: Int) -> EffectsFrame {
        EffectsFrame(
            sourceWidth: sourceWidth, sourceHeight: sourceHeight, frameX: frameX, frameY: frameY, frameWidth: frameWidth,
            frameHeight: frameHeight, angle: angle, dihedral: dihedral, outputWidth: outputWidth, outputHeight: outputHeight,
            originX: originX, originY: originY
        )
    }

    /// Whether the frame is usable: positive sizes, finite numbers.
    public var isValid: Bool {
        sourceWidth > 0 && sourceHeight > 0 && outputWidth > 0 && outputHeight > 0 && frameWidth > 0 && frameHeight > 0
            && frameX.isFinite && frameY.isFinite && frameWidth.isFinite && frameHeight.isFinite && angle.isFinite
    }

    /// The crop frame's size in pixels of this render (the output frame before the dihedral element).
    public var cropPixelWidth: Int { dihedral.swapsAxes ? outputHeight : outputWidth }
    public var cropPixelHeight: Int { dihedral.swapsAxes ? outputWidth : outputHeight }

    /// Lattice units (full-resolution source pixels) per render pixel along the crop frame's x
    /// axis: 1 at 100% and in export, about 2.72 on an R7 fit surface.
    public var stepX: Double { frameWidth / Double(cropPixelWidth) }
    public var stepY: Double { frameHeight / Double(cropPixelHeight) }

    /// The output frame's full-resolution size (the vignette's `W × H`, operator sheet 6.1).
    public var vignetteWidth: Double { dihedral.swapsAxes ? frameHeight : frameWidth }
    public var vignetteHeight: Double { dihedral.swapsAxes ? frameWidth : frameHeight }

    /// The crop-frame pixel of pixel `(i, j)` of the rendered image (row 0 at the top).
    public func cropPixel(i: Int, j: Int) -> (x: Int, y: Int) {
        dihedral.sourcePixel(x: originX + i, y: originY + j, outputWidth: outputWidth, outputHeight: outputHeight)
    }

    /// The lattice coordinate (frame T) of the center of pixel `(i, j)` of the rendered image.
    public func latticePoint(i: Int, j: Int) -> (x: Double, y: Double) {
        let pixel = cropPixel(i: i, j: j)
        return (frameX + (Double(pixel.x) + 0.5) * stepX, frameY + (Double(pixel.y) + 0.5) * stepY)
    }

    /// The source position `p_S = c + R(θ)·(p_T − c)` of a lattice coordinate, with
    /// `R(θ) = [[cos θ, −sin θ], [sin θ, cos θ]]` in y-down pixels (S16 brief section 2 step 3).
    public func sourcePoint(ofLattice point: (x: Double, y: Double)) -> (x: Double, y: Double) {
        rotated(point, by: angle)
    }

    /// The lattice coordinate `q = R(−θ)·(p_S − c) + c` of a source position (S16 brief section 3).
    public func latticePoint(ofSource point: (x: Double, y: Double)) -> (x: Double, y: Double) {
        rotated(point, by: -angle)
    }

    private func rotated(_ point: (x: Double, y: Double), by degrees: Double) -> (x: Double, y: Double) {
        let cx = Double(sourceWidth) / 2, cy = Double(sourceHeight) / 2
        let radians = degrees * Double.pi / 180
        let dx = point.x - cx, dy = point.y - cy
        return (cx + cos(radians) * dx - sin(radians) * dy, cy + sin(radians) * dx + cos(radians) * dy)
    }

    /// The vignette's normalized coordinates `(u, v)` in [−1, 1]² of the center of pixel `(i, j)`
    /// of the rendered image (operator sheet 6.1: `u = (x − W/2)/(W/2)` on the output frame).
    public func vignettePoint(i: Int, j: Int) -> (u: Double, v: Double) {
        ((Double(originX + i) + 0.5) / Double(outputWidth) * 2 - 1, (Double(originY + j) + 0.5) / Double(outputHeight) * 2 - 1)
    }
}
