import Foundation

/// The user's quarter turns and flip (S16 brief section 1, OP-CROP-GEOM-1): the dihedral element
/// `D` that takes the crop frame K to the output frame O.
///
/// **Canonical form:** `quarterTurns` clockwise quarter turns (0…3), then an optional horizontal
/// flip. A vertical flip is stored as two more quarter turns with a horizontal flip, so each of
/// the eight elements has exactly one encoding.
///
/// **It never changes the source frame S** (C16-3): EXIF orientation is applied at the provider
/// stage and defines S; `D` is applied by the geometry node after the crop. Masks, heal spots and
/// the analysis node therefore stay where they are when the user rotates or flips.
///
/// Coordinates are continuous, upper-left origin, y down, with the frame's center as the origin:
/// a K point `n` (in units of the frame's width and height) is shown at `matrix · n` in O.
public struct DihedralTransform: Sendable, Hashable, CaseIterable, CustomStringConvertible {
    /// A 2 × 2 integer matrix `[[a, b], [c, d]]` with entries in {−1, 0, 1} (a signed permutation).
    public struct Matrix: Sendable, Hashable {
        public let a: Int
        public let b: Int
        public let c: Int
        public let d: Int

        public init(a: Int, b: Int, c: Int, d: Int) {
            self.a = a
            self.b = b
            self.c = c
            self.d = d
        }

        public var determinant: Int { a * d - b * c }

        /// `self · other` (apply `other` first).
        public func multiplied(by other: Matrix) -> Matrix {
            Matrix(a: a * other.a + b * other.c, b: a * other.b + b * other.d,
                   c: c * other.a + d * other.c, d: c * other.b + d * other.d)
        }

        /// The transpose, which is the inverse of a signed permutation.
        public var transposed: Matrix { Matrix(a: a, b: c, c: b, d: d) }

        public func applied(toX x: Double, y: Double) -> (x: Double, y: Double) {
            (Double(a) * x + Double(b) * y, Double(c) * x + Double(d) * y)
        }
    }

    /// Clockwise quarter turns, 0…3 (applied to the cropped image before the flip).
    public let quarterTurns: Int
    /// A horizontal (left–right) flip after the turns.
    public let flipH: Bool

    public static let identity = DihedralTransform(unchecked: 0, false)

    public static let allCases: [DihedralTransform] = [false, true].flatMap { flip in
        (0..<4).map { DihedralTransform(unchecked: $0, flip) }
    }

    private init(unchecked quarterTurns: Int, _ flipH: Bool) {
        self.quarterTurns = quarterTurns
        self.flipH = flipH
    }

    /// `quarterTurns` outside 0…3 is `invalidInput` (the recipe decoder accepts exactly 0…3).
    public init(quarterTurns: Int, flipH: Bool) throws(PhotoError) {
        guard (0...3).contains(quarterTurns) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "quarterTurns \(quarterTurns) is outside 0...3")
        }
        self.quarterTurns = quarterTurns
        self.flipH = flipH
    }

    /// Any number of clockwise quarter turns, reduced modulo 4.
    public static func turns(_ quarterTurns: Int, flipH: Bool = false) -> DihedralTransform {
        DihedralTransform(unchecked: ((quarterTurns % 4) + 4) % 4, flipH)
    }

    public var isIdentity: Bool { quarterTurns == 0 && !flipH }
    /// Odd quarter turns exchange width and height.
    public var swapsAxes: Bool { quarterTurns % 2 == 1 }

    /// One clockwise quarter turn in centered, y-down coordinates: right → down.
    static let quarterTurn = Matrix(a: 0, b: -1, c: 1, d: 0)
    static let horizontalFlip = Matrix(a: -1, b: 0, c: 0, d: 1)

    /// The forward matrix (K → O) on centered coordinates: `F^flipH · R^quarterTurns`.
    public var matrix: Matrix {
        var result = Matrix(a: 1, b: 0, c: 0, d: 1)
        for _ in 0..<quarterTurns { result = Self.quarterTurn.multiplied(by: result) }
        return flipH ? Self.horizontalFlip.multiplied(by: result) : result
    }

    /// The canonical element of a signed permutation matrix.
    public init(matrix: Matrix) {
        let flip = matrix.determinant < 0
        // matrix = F · R^q for a flip, so R^q = F · matrix (F is its own inverse).
        let rotation = flip ? Self.horizontalFlip.multiplied(by: matrix) : matrix
        var turns = 0
        var candidate = Matrix(a: 1, b: 0, c: 0, d: 1)
        for index in 0..<4 {
            if candidate == rotation { turns = index }
            candidate = Self.quarterTurn.multiplied(by: candidate)
        }
        self.init(unchecked: turns, flip)
    }

    /// `self`, then `next` (the composition `next ∘ self`).
    public func followed(by next: DihedralTransform) -> DihedralTransform {
        DihedralTransform(matrix: next.matrix.multiplied(by: matrix))
    }

    public var inverse: DihedralTransform { DihedralTransform(matrix: matrix.transposed) }

    /// ⌘] (`clockwise`) or ⌘[: one more quarter turn of the **displayed** image.
    public func rotated(clockwise: Bool) -> DihedralTransform {
        followed(by: .turns(clockwise ? 1 : 3))
    }

    /// Photo ▸ Flip Horizontal on the displayed image.
    public func flippedHorizontally() -> DihedralTransform {
        followed(by: DihedralTransform(unchecked: 0, true))
    }

    /// Photo ▸ Flip Vertical on the displayed image (two quarter turns and a horizontal flip).
    public func flippedVertically() -> DihedralTransform {
        followed(by: DihedralTransform(unchecked: 2, true))
    }

    /// The size of O for a K of `width × height`.
    public func outputSize(width: Int, height: Int) -> (width: Int, height: Int) {
        swapsAxes ? (height, width) : (width, height)
    }

    /// The K pixel shown at O pixel `(x, y)`, for a K of `width × height`: an exact permutation
    /// of the grid (no resampling). The table is the centered matrix written out in pixel indices.
    public func sourcePixel(outputX: Int, outputY: Int, width w: Int, height h: Int) -> (x: Int, y: Int) {
        let size = outputSize(width: w, height: h)
        let x = flipH ? size.width - 1 - outputX : outputX
        let y = outputY
        switch quarterTurns {
        case 0: return (x, y)
        case 1: return (y, h - 1 - x)
        case 2: return (w - 1 - x, h - 1 - y)
        default: return (w - 1 - y, x)
        }
    }

    /// A CPU reference: reorders a row-major K buffer of `width × height` into O.
    public func apply<Element>(_ pixels: [Element], width: Int, height: Int) -> (pixels: [Element], width: Int, height: Int) {
        precondition(pixels.count == width * height, "buffer size must be width × height")
        let size = outputSize(width: width, height: height)
        var output: [Element] = []
        output.reserveCapacity(pixels.count)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let source = sourcePixel(outputX: x, outputY: y, width: width, height: height)
                output.append(pixels[source.y * width + source.x])
            }
        }
        return (output, size.width, size.height)
    }

    /// The element that shows a stored image as EXIF orientation `orientation` does (the same
    /// table as ``ExifOrientation/sourcePixel(orientedX:orientedY:sourceWidth:sourceHeight:)``).
    public init(_ orientation: ExifOrientation) {
        switch orientation {
        case .up: self.init(unchecked: 0, false)
        case .upMirrored: self.init(unchecked: 0, true)
        case .down: self.init(unchecked: 2, false)
        case .downMirrored: self.init(unchecked: 2, true)
        case .leftMirrored: self.init(unchecked: 1, true)
        case .right: self.init(unchecked: 1, false)
        case .rightMirrored: self.init(unchecked: 3, true)
        case .left: self.init(unchecked: 3, false)
        }
    }

    /// The EXIF orientation with the same effect.
    public var exifOrientation: ExifOrientation {
        switch (quarterTurns, flipH) {
        case (0, false): .up
        case (0, true): .upMirrored
        case (2, false): .down
        case (2, true): .downMirrored
        case (1, true): .leftMirrored
        case (1, false): .right
        case (3, true): .rightMirrored
        default: .left
        }
    }

    public var description: String { "turns \(quarterTurns)\(flipH ? ", flipH" : "")" }
}
