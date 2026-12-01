import CoreGraphics
import Foundation
import ImageIO

/// Grid thumbnails from the **camera's embedded preview** (S03 brief section 5; document 20:
/// "Embedded camera JPEGs: used first for instant culling and labeled as camera previews").
///
/// It must never trigger a full RAW decode: both `kCGImageSourceCreateThumbnailFromImage…`
/// options are false, so ImageIO may only return a thumbnail the file embeds. A file with
/// no embedded preview returns nil and the grid shows a "No camera preview" placeholder
/// (C-12: a per-format limit is reported, never worked around with a full decode).
/// Rendered thumbnails from the current revision and the disk cache are S04.
public struct EmbeddedPreviewReader: Sendable {
    public static let defaultMaxPixelSize = 512

    public init() {}

    /// The embedded preview scaled to fit `maxPixelSize`, oriented upright, fully decoded
    /// now (so drawing never decodes on the main thread), or nil when the file embeds none.
    public func embeddedPreview(at url: URL, maxPixelSize: Int = EmbeddedPreviewReader.defaultMaxPixelSize) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              CGImageSourceGetCount(source) > 0
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceThumbnailMaxPixelSize: max(16, maxPixelSize),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
