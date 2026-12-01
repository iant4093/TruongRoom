import CoreGraphics
import Foundation
import ImageIO
import PhotoDomain

/// A grid or placeholder preview read straight from a file, and what kind it is: the
/// camera's embedded preview of a RAW file ("camera preview"), or ImageIO's bounded thumbnail
/// of a rendered file ("file preview"; S19 brief section 5.5, C19-6). `image` is nil when the
/// file offers none; `kind` still says which label applies.
///
/// `@unchecked Sendable`: a fully decoded `CGImage` is immutable.
public struct FilePreview: @unchecked Sendable {
    public enum Kind: String, Sendable, Hashable {
        case cameraPreview
        case filePreview
    }

    public let image: CGImage?
    public let kind: Kind

    public init(image: CGImage?, kind: Kind) {
        self.image = image
        self.kind = kind
    }
}

/// Previews without a develop render. The kind is decided by the type ImageIO reads from the
/// file's bytes (the same probe the provider registry uses):
///
/// - camera RAW (or unreadable): the embedded preview only, never a RAW decode
///   (``EmbeddedPreviewReader``, unchanged);
/// - rendered file: ImageIO's thumbnail bounded to `maxPixelSize`, upright, made only when
///   ``RenderedInspectionRule/previewAllowed(_:limits:)`` holds, so a file over the pixel or
///   memory limits is never decoded here either. A CMYK, Lab, indexed or transparent file
///   still gets a preview (ImageIO's own conversion to 8-bit sRGB, bounded by `maxPixelSize`);
///   Develop shows such a file as unsupported and labels the preview.
public struct FilePreviewReader: Sendable {
    public static let defaultMaxPixelSize = EmbeddedPreviewReader.defaultMaxPixelSize

    private let embedded = EmbeddedPreviewReader()
    private let limits: RenderedLimits

    public init() {
        limits = RenderedSourceInspector.standardLimits
    }

    init(limits: RenderedLimits) {
        self.limits = limits
    }

    public func preview(at url: URL, maxPixelSize: Int = FilePreviewReader.defaultMaxPixelSize) -> FilePreview {
        guard let source = RenderedHeaderReader.makeSource(url) else {
            return FilePreview(image: nil, kind: .cameraPreview)
        }
        guard SourceKindProbe.kind(ofTypeIdentifier: CGImageSourceGetType(source) as String?, fileURL: url) == .rendered else {
            return FilePreview(image: embedded.embeddedPreview(at: url, maxPixelSize: maxPixelSize), kind: .cameraPreview)
        }
        guard let header = RenderedHeaderReader.header(of: source, fileURL: url, resolveUntagged: false), RenderedInspectionRule.previewAllowed(header, limits: limits) else {
            return FilePreview(image: nil, kind: .filePreview)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(16, maxPixelSize),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return FilePreview(image: nil, kind: .filePreview)
        }
        let directlyDrawable = header.colorModel == "RGB" || header.colorModel == "Gray"
        return FilePreview(image: directlyDrawable && !header.isIndexed ? thumbnail : Self.normalized(thumbnail), kind: .filePreview)
    }

    /// The thumbnail redrawn as 8-bit sRGB (premultiplied alpha kept), so a CMYK, Lab or
    /// palette preview displays the same everywhere. Bounded by the thumbnail's size.
    static func normalized(_ image: CGImage) -> CGImage? {
        guard image.width >= 1, image.height >= 1, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}
