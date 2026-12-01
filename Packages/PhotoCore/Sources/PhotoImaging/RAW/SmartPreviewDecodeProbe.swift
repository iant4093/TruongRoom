import CoreImage
import Foundation
import PhotoContracts
import PhotoDomain

/// E-SP per file (S23c; S23 brief section 11): whether CIRAWFilter on this Mac renders a Lightroom
/// Smart Preview, before the import keeps it as a proxy. The same lazy check as
/// ``CIRAWFilterProvider/inspect(_:)``: the filter opens the file, offers a decoder version and its
/// native size is within the documented 2560 px, and a 64 px output image has a finite, non-empty
/// extent. No full-resolution decode runs here. Whether lossy-DNG Smart Previews decode at all on
/// macOS 27 is the phase-2 experiment E-SP; this check makes a failure visible per photo ("Smart
/// Preview present but not usable") instead of keeping a proxy that cannot render.
public struct SmartPreviewDecodeProbe: SmartPreviewDecodeCheck {
    public init() {}

    public func decodedSize(of url: URL) -> (width: Int, height: Int)? {
        guard let filter = CIRAWFilter(imageURL: url) else { return nil }
        let versions = filter.supportedDecoderVersions.map(\.rawValue).filter { !$0.isEmpty && $0 != "None" }
        let native = filter.nativeSize
        let width = Int(native.width.rounded())
        let height = Int(native.height.rounded())
        guard !versions.isEmpty, (1...LightroomMediaFormats.maximumSmartPreviewLongEdge).contains(max(width, height)), min(width, height) >= 1 else {
            return nil
        }
        filter.isDraftModeEnabled = true
        filter.scaleFactor = Float(min(1.0, 64.0 / Double(max(width, height))))
        let extent = filter.outputImage?.extent ?? .null
        guard !extent.isNull, !extent.isInfinite, extent.width >= 1, extent.height >= 1 else { return nil }
        return (width, height)
    }
}
