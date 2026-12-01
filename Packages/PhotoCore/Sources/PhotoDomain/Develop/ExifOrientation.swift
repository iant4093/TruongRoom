import Foundation

/// EXIF/TIFF orientation 1…8 and the one audited source-space transform (document 20:
/// oriented, uncropped coordinates, upper-left origin, pixel centers at (x+0.5, y+0.5);
/// S04 decision D4-13: the provider is set to "up" and this transform orients).
///
/// Case names follow `CGImagePropertyOrientation`. For each case the stored (unoriented)
/// image's row 0 / column 0 are displayed as the EXIF definition says:
///
/// | value | row 0 is shown at | column 0 is shown at |
/// |---|---|---|
/// | 1 up | top | left |
/// | 2 upMirrored | top | right |
/// | 3 down | bottom | right |
/// | 4 downMirrored | bottom | left |
/// | 5 leftMirrored | left | top |
/// | 6 right | right | top |
/// | 7 rightMirrored | right | bottom |
/// | 8 left | left | bottom |
public enum ExifOrientation: Int, Sendable, Hashable, CaseIterable, Codable {
    case up = 1
    case upMirrored = 2
    case down = 3
    case downMirrored = 4
    case leftMirrored = 5
    case right = 6
    case rightMirrored = 7
    case left = 8

    /// Values outside 1…8 are treated as 1 (S03 import already normalizes them).
    public init(normalizing raw: Int) {
        self = ExifOrientation(rawValue: raw) ?? .up
    }

    /// Orientations 5–8 exchange width and height.
    public var swapsAxes: Bool { rawValue >= 5 }

    /// The displayed size of a stored `width × height` image.
    public func orientedSize(width: Int, height: Int) -> (width: Int, height: Int) {
        swapsAxes ? (height, width) : (width, height)
    }

    /// The stored pixel shown at oriented pixel `(x, y)` of a stored `width × height` image.
    public func sourcePixel(orientedX x: Int, orientedY y: Int, sourceWidth w: Int, sourceHeight h: Int) -> (x: Int, y: Int) {
        switch self {
        case .up: (x, y)
        case .upMirrored: (w - 1 - x, y)
        case .down: (w - 1 - x, h - 1 - y)
        case .downMirrored: (x, h - 1 - y)
        case .leftMirrored: (y, x)
        case .right: (y, h - 1 - x)
        case .rightMirrored: (w - 1 - y, h - 1 - x)
        case .left: (w - 1 - y, x)
        }
    }

    /// A CPU reference: reorders a row-major buffer of `width × height` stored samples
    /// into its displayed (oriented) layout.
    public func orient<Element>(_ pixels: [Element], width: Int, height: Int) -> (pixels: [Element], width: Int, height: Int) {
        precondition(pixels.count == width * height, "buffer size must be width × height")
        let size = orientedSize(width: width, height: height)
        var output: [Element] = []
        output.reserveCapacity(pixels.count)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let source = sourcePixel(orientedX: x, orientedY: y, sourceWidth: width, sourceHeight: height)
                output.append(pixels[source.y * width + source.x])
            }
        }
        return (output, size.width, size.height)
    }
}
