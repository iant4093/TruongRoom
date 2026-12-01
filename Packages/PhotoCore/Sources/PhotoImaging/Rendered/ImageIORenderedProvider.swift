import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import PhotoContracts
import PhotoDomain

/// Header-only inspection of a rendered (non-RAW) file. It needs no GPU object, so the grid's
/// preview reader, the provider and the tests share it.
enum RenderedSourceInspector {
    /// The limits of this Mac in this build: the pixel cap, and the footprint budget minus the
    /// refusal margin of the shared admission constants (S07 brief section 2).
    static let standardLimits = RenderedLimits(
        memoryCeilingBytes: AdmissionBudget.standard.budgetBytes - AdmissionBudget.standard.refusalMarginBytes
    )

    struct Result: Sendable {
        /// nil when ImageIO reads no type from the file.
        let header: RenderedHeader?
        let decodability: RawDecodability
    }

    /// Opens the file, reads its header and applies ``RenderedInspectionRule``. The gain-map
    /// probe runs only for a decodable file (after every size check).
    static func inspect(_ url: URL, limits: RenderedLimits = standardLimits) -> Result {
        guard let source = RenderedHeaderReader.makeSource(url), let header = RenderedHeaderReader.header(of: source, fileURL: url) else {
            return Result(header: nil, decodability: .unsupported(.renderedUndecodable))
        }
        let decodability = RenderedInspectionRule.decodability(header, limits: limits)
        guard decodability.isDecodable, RenderedHeaderReader.gainMapPresent(source, format: header.format) else {
            return Result(header: header, decodability: decodability)
        }
        return Result(header: header.withGainMap(true), decodability: decodability)
    }
}

/// The rendered-format provider (ADR-047; S19 brief section 5.5): JPEG, HEIC/HEIF, TIFF and
/// PNG files through ImageIO, behind the same provider contract as the RAW provider. It is
/// not a RAW decoder and the CIRAWFilter adapter is never used for these files.
///
/// Rules:
/// - **inspection is header-only** and decides Supported or Unsupported-with-reason through
///   ``RenderedInspectionRule`` (format, readability, declared size ≤ 131072 per side and
///   ≤ 268,435,456 pixels, CMYK/Lab/indexed/alpha/float/depth, memory estimate);
/// - **every decode goes through `checkedSource`**, which re-reads the header and applies the
///   same rule first, so no pixel is ever requested from a file that fails a size check;
/// - **fit** is the full-resolution decode resampled with OP-RESIZE-1 (linear-light Lanczos-3,
///   the export's resampler; ADR-093.1), never an upscale: it has the full decode's colors.
///   ImageIO's bounded thumbnail is only the file preview (``FilePreviewReader``) shown first.
///   **Full resolution** decodes the first image once at the file's depth and is used for
///   100% and for export, within the engine's admission;
/// - **color**: the embedded profile converts into Core Image's default working space
///   (extended linear sRGB), then the surface is stored as extended linear Rec.2020, the
///   same two steps as every provider render (document 20). A file without a profile is
///   taken as sRGB and labeled "untagged, assumed sRGB";
/// - **orientation**: ImageIO's transform is off; our transform applies the catalog
///   orientation, as for RAW (D4-13);
/// - a gain-map HEIC renders its SDR base image only; a multi-image file its first image.
///   Both are reported as notes.
///
/// Every call runs on the imaging heavy lane; ImageIO objects never leave the call.
public final class ImageIORenderedProvider: RawProvider, Sendable {
    public static let identifier = RenderedProviderIdentity.providerID
    public static let version = RenderedProviderIdentity.version
    public var providerID: String { Self.identifier }

    private let renderContext: MetalRenderContext
    let limits: RenderedLimits

    init(renderContext: MetalRenderContext, limits: RenderedLimits = RenderedSourceInspector.standardLimits) {
        self.renderContext = renderContext
        self.limits = limits
    }

    // MARK: Inspection

    public func inspect(_ source: RawSourceHandle) -> RawInspection {
        Self.inspection(RenderedSourceInspector.inspect(source.url, limits: limits))
    }

    /// The contract's inspection value of a header-only result. An unsupported source offers
    /// no decoder version and no controls; its declared size is still reported.
    static func inspection(_ result: RenderedSourceInspector.Result) -> RawInspection {
        let decodable = result.decodability.isDecodable
        let header = result.header
        return RawInspection(
            providerID: identifier, supportedDecoderVersions: decodable ? ["\(version)"] : [], defaultDecoderVersion: "\(version)",
            nativeWidth: header?.pixelWidth ?? 0, nativeHeight: header?.pixelHeight ?? 0, providerOrientation: header?.orientation ?? 1,
            cameraModelListed: nil, controls: decodable ? (header.map(RenderedInspectionRule.configurationControls) ?? []) : [],
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: result.decodability,
            rendered: header.map { RenderedSourceFacts(header: $0, notes: decodable ? RenderedInspectionRule.notes($0) : []) }
        )
    }

    // MARK: Decode

    /// The only way to an image source for decoding: the header is read again and every
    /// pre-decode check is applied before the caller can ask ImageIO for a pixel. A file that
    /// no longer matches what the configuration recorded (profile, depth) is refused.
    func checkedSource(_ url: URL, config: DecodeConfig) throws -> (source: CGImageSource, header: RenderedHeader) {
        guard config.providerID == Self.identifier, config.decoderVersion == "\(Self.version)" else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the decode configuration is not for rendered provider version \(Self.version)")
        }
        guard let source = RenderedHeaderReader.makeSource(url), let header = RenderedHeaderReader.header(of: source, fileURL: url) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "ImageIO cannot read this file as an image")
        }
        if case .unsupported(let reason) = RenderedInspectionRule.decodability(header, limits: limits) {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the rendered file is refused before decoding: \(reason.rawValue)")
        }
        let assumed = config.control("renderedAssumedSRGB").map { $0.value != 0 }
        let depth = config.control("renderedBitsPerComponent").map { Int($0.value) }
        guard assumed == header.isUntagged, depth == header.bitsPerComponent else {
            throw PhotoError(.sourceUnavailable, retryability: .afterUserAction,
                             safeDiagnostic: "the rendered file no longer matches its inspection (profile or depth changed)")
        }
        return (source, header)
    }

    /// The Core Image image of a decoded bitmap: color managed from its profile (or taken as
    /// sRGB when the file has none), oriented by our transform, extent at the origin and
    /// floored to whole pixels.
    func workingImage(_ bitmap: CGImage, header: RenderedHeader, orientation: ExifOrientation) throws -> CIImage {
        let managed: CIImage
        if header.isUntagged, header.colorModel == "RGB" {
            // No profile: the samples are read as they are and declared sRGB, independent of how
            // Core Image treats device color spaces. (An untagged gray file keeps the gray
            // space ImageIO assigns to its bitmap; ImageIO names one for PNG and JPEG.)
            let unmanaged = CIImage(cgImage: bitmap, options: [.colorSpace: NSNull()])
            guard let matched = unmanaged.matchedToWorkingSpace(from: WorkingSpaces.sRGB) else {
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "the untagged image could not be color matched from sRGB")
            }
            managed = matched
        } else {
            managed = CIImage(cgImage: bitmap)
        }
        let oriented = ImageOrientation.apply(orientation, to: managed)
        let width = oriented.extent.width.rounded(.down)
        let height = oriented.extent.height.rounded(.down)
        guard !oriented.extent.isInfinite, width >= 1, height >= 1 else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "ImageIO produced an empty image")
        }
        return oriented.cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// The canonical fit surface (ADR-093.1): the full-resolution decode, resampled to `longEdge` (never larger than the
    /// file) with OP-RESIZE-1, the export's linear-light Lanczos-3 (ADR-089), so the fit has the colors of the full decode.
    /// ImageIO's reduced decodes (its thumbnails, DCT-scaled JPEG decodes) differ from the full decode by about one 8-bit
    /// code (S19d-1 R2/R3, B1-E); ImageIO's thumbnail stays only the file preview shown before this surface exists.
    /// The decode is admitted for the file's native pixels, as every fit decode is. At the file's size the full decode is
    /// rendered as it is; smaller, it goes through ``resampleFull(_:width:height:into:)``.
    func decodeFit(_ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, longEdge: Int,
                   ephemeralContext: Bool = true) throws -> SurfaceLease {
        let (_, header) = try checkedSource(source.url, config: config)
        let nativeLong = max(header.pixelWidth, header.pixelHeight)
        let target = max(1, min(longEdge, nativeLong))
        let image = try fullResolutionImage(source, config: config)
        let fullWidth = Int(image.extent.width)
        let fullHeight = Int(image.extent.height)
        let width: Int
        let height: Int
        if target >= nativeLong {
            (width, height) = (fullWidth, fullHeight)
        } else if fullWidth >= fullHeight {
            (width, height) = (target, max(1, Int((Double(fullHeight) * Double(target) / Double(fullWidth)).rounded())))
        } else {
            (width, height) = (max(1, Int((Double(fullWidth) * Double(target) / Double(fullHeight)).rounded())), target)
        }
        let texture = try renderContext.makeSurfaceTexture(width: width, height: height)
        if width == fullWidth, height == fullHeight {
            if ephemeralContext {
                try autoreleasepool {
                    try renderContext.renderProvider(image, into: texture, context: renderContext.makeEphemeralProviderContext(),
                                                     isolatedStrips: rendersFullResolutionInStrips)
                }
            } else {
                try renderContext.renderProvider(image, into: texture, isolatedStrips: rendersFullResolutionInStrips)
            }
        } else {
            try autoreleasepool {
                try resampleFull(image, width: width, height: height, into: texture)
            }
        }
        let orientedNative = source.orientation.orientedSize(width: header.pixelWidth, height: header.pixelHeight)
        // Oriented full-resolution pixels per surface pixel.
        let scale = Double(max(width, height)) / Double(nativeLong)
        let descriptor = BufferDescriptor(
            width: width, height: height, bytesPerRow: width * 8, sourceConfigHash: configHash, resolutionScale: 1 / scale,
            storageOwner: "PhotoImaging.MaterializedPreviewCache", domain: .renderedFileLinear
        )
        return SurfaceLease(texture: texture, descriptor: descriptor, fullWidth: orientedNative.width, fullHeight: orientedNative.height)
    }

    /// Source rows per band of the fit resample (the export's band height).
    static let fitBandRows = ExportLimits.bandRows

    /// OP-RESIZE-1 of the oriented full-resolution `image` to `width × height`, stored into the half-float `texture`
    /// (round to nearest even). The export stage's kernels do it (``renderLinearBand``: float32 linear Rec.2020 bands of
    /// ``fitBandRows`` rows, each resampled horizontally at once; then the vertical pass), the same definition and code as
    /// an export of that size. A source side above the Metal texture limit (16,384) takes ``ViewResampleStream``, the
    /// refined fit view's CPU passes of the same definition (pinned to ``ResampleReference`` by S09b's parity test):
    /// banded (``fitBandRows`` float32 source rows at a time, only the rows the vertical pass still needs are held) and
    /// parallel (ADR-129: rows of the horizontal pass and output rows of the vertical pass across the cores).
    func resampleFull(_ image: CIImage, width: Int, height: Int, into texture: any MTLTexture) throws {
        let sourceWidth = Int(image.extent.width)
        let sourceHeight = Int(image.extent.height)
        let output: [Float]
        if sourceWidth <= ExportLimits.maximumDimension, sourceHeight <= ExportLimits.maximumDimension {
            output = try resampleOnGPU(image, sourceWidth: sourceWidth, sourceHeight: sourceHeight, width: width, height: height)
        } else {
            output = try resampleOnCPU(image, sourceWidth: sourceWidth, sourceHeight: sourceHeight, width: width, height: height)
        }
        let half = output.map { Float16($0) }
        half.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes.baseAddress!,
                            bytesPerRow: width * 4 * MemoryLayout<Float16>.size)
        }
    }

    /// The export stage's two passes (S21b). Every intermediate is emptied when the call ends.
    func resampleOnGPU(_ image: CIImage, sourceWidth: Int, sourceHeight: Int, width: Int, height: Int) throws -> [Float] {
        let context = renderContext
        let pipelines = context.outputStage
        guard pipelines.resampleHorizontal != nil, pipelines.resampleVertical != nil else {
            throw context.computeUnavailable ?? MetalRenderContext.unavailable("the export resize kernel is missing")
        }
        let horizontal = LanczosAxisPlan(inputSize: sourceWidth, outputSize: width)
        let vertical = LanczosAxisPlan(inputSize: sourceHeight, outputSize: height)
        let intermediate = try context.makeStageTexture(width: width, height: sourceHeight, shared: vertical.isIdentity)
        defer { _ = intermediate.setPurgeableState(.empty) }
        let horizontalTables = horizontal.isIdentity ? nil : try context.makeResampleTables(horizontal)
        var scratches: [Int: any MTLTexture] = [:]
        defer { for band in scratches.values { _ = band.setPurgeableState(.empty) } }
        var row = 0
        while row < sourceHeight {
            let rows = min(Self.fitBandRows, sourceHeight - row)
            let band: any MTLTexture
            if let existing = scratches[rows] {
                band = existing
            } else {
                band = try context.makeStageTexture(width: sourceWidth, height: rows)
                scratches[rows] = band
            }
            try context.renderLinearBand(image, imageHeight: sourceHeight, firstRow: row, rows: rows, band: band, into: intermediate,
                                         tables: horizontalTables, pipeline: pipelines.resampleHorizontal)
            row += rows
        }
        let result: any MTLTexture
        if vertical.isIdentity {
            result = intermediate
        } else {
            result = try context.makeStageTexture(width: width, height: height, shared: true)
            let tables = try context.makeResampleTables(vertical)
            var row = 0
            while row < height {
                let rows = min(Self.fitBandRows, height - row)
                try context.resampleVertical(source: intermediate, destination: result, tables: tables, firstRow: row, rows: rows,
                                             pipeline: pipelines.resampleVertical)
                row += rows
            }
        }
        defer { if result !== intermediate { _ = result.setPurgeableState(.empty) } }
        var pixels = [Float](repeating: 0, count: width * height * ViewResampler.channels)
        pixels.withUnsafeMutableBytes { raw in
            result.getBytes(raw.baseAddress!, bytesPerRow: width * 16, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return pixels
    }

    /// ``ViewResampleStream`` fed with top-down float32 bands through a short-lived float32 provider context.
    func resampleOnCPU(_ image: CIImage, sourceWidth: Int, sourceHeight: Int, width: Int, height: Int) throws -> [Float] {
        let context = renderContext.makeEphemeralProviderContext(precision: .fullFloat)
        var stream = ViewResampleStream(sourceWidth: sourceWidth, sourceHeight: sourceHeight, width: width, height: height)
        var scratch = [Float](repeating: 0, count: sourceWidth * min(Self.fitBandRows, sourceHeight) * ViewResampler.channels)
        var row = 0
        while row < sourceHeight {
            let rows = min(Self.fitBandRows, sourceHeight - row)
            // Top-down rows [row, row + rows) in Core Image coordinates (origin bottom-left).
            let rect = CGRect(x: 0, y: sourceHeight - row - rows, width: sourceWidth, height: rows)
            renderContext.gate.acquireBlocking()
            scratch.withUnsafeMutableBytes { raw in
                context.render(image, toBitmap: raw.baseAddress!, rowBytes: sourceWidth * 16, bounds: rect, format: .RGBAf,
                               colorSpace: WorkingSpaces.linearRec2020)
            }
            renderContext.gate.release()
            scratch.withUnsafeBufferPointer { buffer in
                stream.append(rows: UnsafeBufferPointer(rebasing: buffer[0..<(rows * sourceWidth * ViewResampler.channels)]), count: rows)
            }
            row += rows
        }
        guard stream.isComplete else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the fit resample did not complete")
        }
        return stream.output
    }

    /// The oriented full-resolution image: the first image decoded once, now, at the file's
    /// depth (the bitmap stays with the returned image and is released with it). Called only
    /// after the engine's admission; rendered band by band or as one export frame.
    func fullResolutionImage(_ source: RawSourceHandle, config: DecodeConfig) throws -> CIImage {
        let (imageSource, header) = try checkedSource(source.url, config: config)
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let lazy = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "ImageIO produced no image for this file")
        }
        guard lazy.width == header.pixelWidth, lazy.height == header.pixelHeight else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the decoded size differs from the size the file declares")
        }
        let bitmap = Self.decodesInMemory(header.format) ? try Self.decodedInMemory(lazy) : lazy
        return try workingImage(bitmap, header: header, orientation: source.orientation)
    }

    /// The formats whose bitmap is decoded into memory first (``decodedInMemory(_:)``): TIFF and PNG, for which Core
    /// Image renders those bytes exactly as it renders ImageIO's own bitmap (S06LargeRenderedFitTests checks every
    /// fixture). JPEG and HEIF are not: Core Image decodes ImageIO's JPEG/HEIF bitmap through its own path, up to about two
    /// 8-bit levels away from the provider's bytes on some pixels (0.0076 linear at worst on the fixtures), so those keep
    /// ImageIO's bitmap and their colors.
    static func decodesInMemory(_ format: RenderedFormat) -> Bool { format == .tiff || format == .png }

    /// ADR-129: `bitmap`'s samples decoded once into memory, as a bitmap of the same layout (size, depth, pixel format,
    /// color space, decode array, intent, content headroom) over those bytes. ImageIO can hand back a large image (a
    /// TIFF, for one) as a block provider despite `kCGImageSourceShouldCacheImmediately`; Core Image then asks ImageIO
    /// for the blocks of each tile it renders and ImageIO decodes the file's strips for them (measured: about 9 s per
    /// 1,024 rows of a 19,008-wide 16-bit TIFF on a loaded Mac, so a 240 MP fit spent minutes decoding). Copying the
    /// provider's data decodes the whole image in one pass (0.5 s for that file); the samples are the same bytes in the
    /// same declared layout, so every render of the image (fit, 100%, export) gives the same values as before for the
    /// formats of ``decodesInMemory(_:)``. The decoded bytes are the "decoded bitmap" the fit's admission counts.
    static func decodedInMemory(_ bitmap: CGImage) throws -> CGImage {
        guard let space = bitmap.colorSpace, let bytes = bitmap.dataProvider?.data, let provider = CGDataProvider(data: bytes),
              let decoded = CGImage(headroom: bitmap.contentHeadroom, width: bitmap.width, height: bitmap.height,
                                    bitsPerComponent: bitmap.bitsPerComponent, bitsPerPixel: bitmap.bitsPerPixel,
                                    bytesPerRow: bitmap.bytesPerRow, space: space, bitmapInfo: bitmap.bitmapInfo, provider: provider,
                                    decode: bitmap.decode,
                                    shouldInterpolate: bitmap.shouldInterpolate, intent: bitmap.renderingIntent) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "ImageIO could not decode this file's pixels")
        }
        return decoded
    }

    public func decode(
        _ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, target: DecodeTarget,
        isCancelled: @Sendable () -> Bool
    ) throws -> any ImageLease {
        switch target {
        case .fit(let longEdge):
            return try decodeFit(source, config: config, configHash: configHash, longEdge: longEdge)
        case .fullBands(let rows, let region, let visible):
            let full = try fullResolutionImage(source, config: config)
            let imageHeight = Int(full.extent.height)
            let texture = try renderContext.makeSurfaceTexture(width: region.width, height: region.height)
            for band in CIRAWFilterProvider.bandOrder(region: region, visible: visible, rows: rows) {
                if isCancelled() { throw PhotoErrorBridge.cancelled() }
                try renderContext.renderBand(full, imageHeight: imageHeight, band: band, region: region, into: texture, isolatedStrips: rendersFullResolutionInStrips)
            }
            let descriptor = BufferDescriptor(
                width: region.width, height: region.height, bytesPerRow: region.width * 8, sourceConfigHash: configHash,
                resolutionScale: 1, regionOriginX: region.x, regionOriginY: region.y,
                storageOwner: "PhotoImaging.FullResolutionSurface", domain: .renderedFileLinear
            )
            return SurfaceLease(texture: texture, descriptor: descriptor, fullWidth: Int(full.extent.width), fullHeight: imageHeight)
        }
    }
}

/// ADR-140 item 3: a rendered (display-referred) file has no scene data. Every scene-tap call returns nil, so a scene
/// stage on such a photo takes its labelled oracle form ("approximate (no scene data)"), never a silent skip.
extension ImageIORenderedProvider: SceneTapSource {
    func decodeSceneTapFit(_ source: RawSourceHandle, scene: SceneTapConfiguration, longEdge: Int, ephemeralContext: Bool) throws
        -> SurfaceLease? { nil }

    func decodeSceneTap(_ source: RawSourceHandle, scene: SceneTapConfiguration, target: DecodeTarget,
                        isCancelled: @Sendable () -> Bool) throws -> SurfaceLease? { nil }

    func sceneTapFullResolutionImage(_ source: RawSourceHandle, scene: SceneTapConfiguration) throws -> CIImage? { nil }
}
