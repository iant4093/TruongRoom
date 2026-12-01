import CoreGraphics
import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain

/// Shared ImageIO plumbing of the export encoders: a `CGImage` over the packed raster (no copy) in
/// the raster's own color space, a sequential `CGDataConsumer` over an ``OutputByteSink`` (S06
/// brief 4.1 step 3), an in-memory destination for the writers that must not touch the disk
/// before they succeed (HEIC and AVIF, C21-6), the metadata dictionaries of the policy, and the
/// finalize that never leaves a half-written file looking complete.
enum ImageIOEncoding {
    /// An image over `raster`'s bytes in its color encoding's space. The raster must outlive the image's use.
    static func makeImage(_ raster: OutputRaster) throws -> CGImage {
        guard let base = raster.bytes.baseAddress else {
            throw PhotoError(.invalidInput, safeDiagnostic: "empty output raster")
        }
        let bits = raster.bitsPerSample
        var info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        if bits == 16 { info.insert(.byteOrder16Little) }
        guard let provider = CGDataProvider(dataInfo: nil, data: UnsafeRawPointer(base), size: raster.byteCount, releaseData: { _, _, _ in }),
              let image = CGImage(
                width: raster.width, height: raster.height, bitsPerComponent: bits, bitsPerPixel: bits * OutputRaster.channels,
                bytesPerRow: raster.rowBytes, space: OutputColorSpaces.cgColorSpace(raster.colorEncoding), bitmapInfo: info,
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              )
        else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "the output raster cannot be described as an RGB image")
        }
        return image
    }

    /// The checks every encoder makes before it starts: the raster's depth and color encoding are
    /// exactly what the settings ask for (pixels are never tagged with another space), and the job
    /// was not cancelled.
    static func checkInputs(_ raster: OutputRaster, settings: ExportSettings, isCancelled: () -> Bool) throws {
        guard raster.bitsPerSample == settings.rasterBitDepth else {
            throw PhotoError(.unsupportedOperation,
                             safeDiagnostic: "\(settings.format.title) \(settings.bitDepth)-bit needs a \(settings.rasterBitDepth)-bit raster")
        }
        guard raster.colorEncoding == settings.colorEncoding else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "the raster is \(raster.colorEncoding.rawValue), "
                             + "the settings ask for \(settings.colorEncoding.rawValue)")
        }
        if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "export cancelled before encode") }
    }

    /// The TIFF and Exif dictionaries of `metadata` (already filtered by the policy) plus the
    /// required fields: Orientation 1 and Software. Under the default policies nothing else is
    /// ever added: no GPS, no MakerNotes, no thumbnail, no serial numbers (ADR-045). The extended
    /// capture fields and the serial numbers are added only from ``OutputMetadata/extended``,
    /// which exists only when the user chose All supported metadata (ADR-052 item 2).
    static func properties(_ metadata: OutputMetadata, extraTIFF: [CFString: Any] = [:]) -> (tiff: [CFString: Any], exif: [CFString: Any]) {
        var tiff: [CFString: Any] = extraTIFF
        tiff[kCGImagePropertyTIFFOrientation] = 1
        tiff[kCGImagePropertyTIFFSoftware] = metadata.software
        if let value = metadata.make { tiff[kCGImagePropertyTIFFMake] = value }
        if let value = metadata.model { tiff[kCGImagePropertyTIFFModel] = value }
        if let value = metadata.artist { tiff[kCGImagePropertyTIFFArtist] = value }
        if let value = metadata.copyright { tiff[kCGImagePropertyTIFFCopyright] = value }
        var exif: [CFString: Any] = [:]
        if let value = metadata.dateTimeOriginal { exif[kCGImagePropertyExifDateTimeOriginal] = value }
        if let value = metadata.subsecTimeOriginal { exif[kCGImagePropertyExifSubsecTimeOriginal] = value }
        if let value = metadata.exposureTime { exif[kCGImagePropertyExifExposureTime] = value }
        if let value = metadata.fNumber { exif[kCGImagePropertyExifFNumber] = value }
        if let value = metadata.focalLength { exif[kCGImagePropertyExifFocalLength] = value }
        if let value = metadata.focalLengthIn35mmFilm { exif[kCGImagePropertyExifFocalLenIn35mmFilm] = value }
        if let value = metadata.lensMake { exif[kCGImagePropertyExifLensMake] = value }
        if let value = metadata.lensModel { exif[kCGImagePropertyExifLensModel] = value }
        if let value = metadata.iso { exif[kCGImagePropertyExifISOSpeedRatings] = [value] }
        if let extended = metadata.extended {
            if let value = extended.bodySerialNumber { exif[kCGImagePropertyExifBodySerialNumber] = value }
            if let value = extended.lensSerialNumber { exif[kCGImagePropertyExifLensSerialNumber] = value }
            if let value = extended.exposureProgram { exif[kCGImagePropertyExifExposureProgram] = value }
            if let value = extended.meteringMode { exif[kCGImagePropertyExifMeteringMode] = value }
            if let value = extended.flash { exif[kCGImagePropertyExifFlash] = value }
            if let value = extended.whiteBalance { exif[kCGImagePropertyExifWhiteBalance] = value }
            if let value = extended.exposureBias { exif[kCGImagePropertyExifExposureBiasValue] = value }
            if let value = extended.lensSpecification, value.count == 4 { exif[kCGImagePropertyExifLensSpecification] = value }
        }
        return (tiff, exif)
    }

    /// The GPS and IPTC dictionaries of All supported metadata; empty under the other policies
    /// (`extended` is nil) and without the location when it was excluded (the builder removed it).
    /// S21e: the IPTC text is the effective one (the catalog's value where the photo's frozen
    /// revision sets a field; ``OutputMetadata/applying(_:settings:)``).
    static func extendedDictionaries(_ metadata: OutputMetadata) -> [CFString: Any] {
        guard let extended = metadata.extended else { return [:] }
        var top: [CFString: Any] = [:]
        if let location = extended.location, location.latitude.isFinite, location.longitude.isFinite {
            var gps: [CFString: Any] = [
                kCGImagePropertyGPSLatitude: abs(location.latitude),
                kCGImagePropertyGPSLatitudeRef: location.latitude < 0 ? "S" : "N",
                kCGImagePropertyGPSLongitude: abs(location.longitude),
                kCGImagePropertyGPSLongitudeRef: location.longitude < 0 ? "W" : "E",
            ]
            if let altitude = location.altitude, altitude.isFinite {
                gps[kCGImagePropertyGPSAltitude] = abs(altitude)
                gps[kCGImagePropertyGPSAltitudeRef] = altitude < 0 ? 1 : 0
            }
            if let value = location.dateStamp { gps[kCGImagePropertyGPSDateStamp] = value }
            if let value = location.timeStamp { gps[kCGImagePropertyGPSTimeStamp] = value }
            if let value = location.imageDirection {
                gps[kCGImagePropertyGPSImgDirection] = value
                gps[kCGImagePropertyGPSImgDirectionRef] = location.imageDirectionReference == "M" ? "M" : "T"
            }
            top[kCGImagePropertyGPSDictionary] = gps
        }
        if let iptc = extended.iptc, !iptc.isEmpty {
            var dictionary: [CFString: Any] = [:]
            if let value = iptc.title { dictionary[kCGImagePropertyIPTCObjectName] = value }
            if let value = iptc.caption { dictionary[kCGImagePropertyIPTCCaptionAbstract] = value }
            if !iptc.creators.isEmpty { dictionary[kCGImagePropertyIPTCByline] = iptc.creators }
            if let value = iptc.city { dictionary[kCGImagePropertyIPTCCity] = value }
            if let value = iptc.provinceState { dictionary[kCGImagePropertyIPTCProvinceState] = value }
            if let value = iptc.country { dictionary[kCGImagePropertyIPTCCountryPrimaryLocationName] = value }
            if let value = iptc.countryCode { dictionary[kCGImagePropertyIPTCCountryPrimaryLocationCode] = value }
            if let value = iptc.sublocation { dictionary[kCGImagePropertyIPTCSubLocation] = value }
            // S21e: the catalog's copyright and keywords (nil and empty when the catalog sets none,
            // so the dictionary is then exactly S21a's).
            if let value = iptc.copyrightNotice { dictionary[kCGImagePropertyIPTCCopyrightNotice] = value }
            if !iptc.keywords.isEmpty { dictionary[kCGImagePropertyIPTCKeywords] = iptc.keywords }
            top[kCGImagePropertyIPTCDictionary] = dictionary
        }
        return top
    }

    /// The resolution entries of an output (S21b; S21 brief 2.4 "always written"; ADR-052: 240 ppi
    /// by default): ImageIO's DPI keys (JFIF density, PNG `pHYs`) and the TIFF tags 282, 283 and
    /// 296 (inches). Resolution is a print hint; it never changes a pixel.
    static func resolutionProperties(ppi: Int) -> (top: [CFString: Any], tiff: [CFString: Any]) {
        ([kCGImagePropertyDPIWidth: ppi, kCGImagePropertyDPIHeight: ppi],
         [kCGImagePropertyTIFFXResolution: ppi, kCGImagePropertyTIFFYResolution: ppi, kCGImagePropertyTIFFResolutionUnit: 2])
    }

    /// The destination options every ImageIO encoder shares: orientation 1, no thumbnail, the TIFF
    /// and Exif dictionaries, and (All supported only) GPS and IPTC. Without `ppi` this is exactly
    /// S06's dictionary; with it (every export since S21b) the only additions are the resolution
    /// entries, so the pixels of the identity path stay S06's (T21-1).
    static func destinationProperties(_ metadata: OutputMetadata, quality: Double?, extraTIFF: [CFString: Any] = [:],
                                      ppi: Int? = nil) -> [CFString: Any] {
        var tiffAdditions = extraTIFF
        let resolution = ppi.map(resolutionProperties(ppi:))
        if let resolution {
            for (key, value) in resolution.tiff { tiffAdditions[key] = value }
        }
        let dictionaries = properties(metadata, extraTIFF: tiffAdditions)
        var options: [CFString: Any] = [
            kCGImagePropertyOrientation: 1,
            kCGImageDestinationEmbedThumbnail: false,
            kCGImagePropertyTIFFDictionary: dictionaries.tiff,
            kCGImagePropertyExifDictionary: dictionaries.exif,
        ]
        if let quality { options[kCGImageDestinationLossyCompressionQuality] = quality }
        if let resolution {
            for (key, value) in resolution.top { options[key] = value }
        }
        for (key, value) in extendedDictionaries(metadata) { options[key] = value }
        return options
    }

    /// Adds the image (with XMP when there is some: the "both" path Q17 measured, properties plus
    /// `CGImageMetadata`) and finalizes.
    private static func addAndFinalize(_ destination: CGImageDestination, _ image: CGImage, _ properties: [CFString: Any],
                                       _ xmp: CGImageMetadata?) -> Bool {
        if let xmp {
            CGImageDestinationAddImageAndMetadata(destination, image, xmp, properties as CFDictionary)
        } else {
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        }
        return CGImageDestinationFinalize(destination)
    }

    /// Writes one image to `sink` with ImageIO and finalizes it; returns the first bytes
    /// written (≤ 64 KiB, for the JPEG SOF scan). `reserveBytes` bounds the output from above.
    /// `finish` (batch B1-J: the TIFF's own IPTC-IIM block) edits the finished file before a byte of
    /// it reaches the sink or, for a URL destination, before it is read back.
    static func write(
        _ image: CGImage, typeIdentifier: String, properties: [CFString: Any], sink: EncoderSink, reserveBytes: Int? = nil,
        xmp: CGImageMetadata? = nil, finish: ((any OutputFileEditing) throws -> Void)? = nil
    ) throws -> Data {
        switch sink {
        case .consumer(let byteSink):
            // ImageIO buffers the whole file for a destination it cannot seek in (measured: TIFF and
            // JPEG through a CGDataConsumer), in a buffer it grows by realloc. On macOS 27 the blocks
            // such a growing buffer leaves behind stay in the footprint after they are freed (review
            // F1: +120 MB per 144 MB TIFF, +13 MB per JPEG, unbounded over a job; a 30-line
            // malloc/realloc/free loop reproduces it). So the output goes into ONE block reserved up
            // front (never reallocated; freed at once after the item) and is then streamed to the
            // sink in 1 MiB pieces, which keeps ENOSPC surfacing and the byte count as before.
            // Without a caller's bound the reserve is the image's own raster plus 1 MiB (every S21a
            // ImageIO format is at most that for a photograph; untouched reserve costs nothing).
            let reserve = reserveBytes ?? (image.bytesPerRow * image.height + (1 << 20))
            guard let buffer = NSMutableData(capacity: max(reserve, 1 << 20)),
                  let destination = CGImageDestinationCreateWithData(buffer as CFMutableData, typeIdentifier as CFString, 1, nil)
            else {
                throw PhotoError(.unsupportedOperation, safeDiagnostic: "ImageIO cannot write \(typeIdentifier) to memory")
            }
            guard addAndFinalize(destination, image, properties, xmp) else {
                throw PhotoError(.ioFailure, safeDiagnostic: "ImageIO could not finalize the \(typeIdentifier) output")
            }
            try finish?(MemoryOutputFile(data: buffer))
            let box = ConsumerBox(sink: byteSink)
            let total = buffer.length
            var offset = 0
            while offset < total {
                let count = min(1 << 20, total - offset)
                guard box.put(buffer.bytes + offset, count) == count else { break }
                offset += count
            }
            if let error = byteSink.firstError { throw error }
            guard offset == total, !box.failed else {
                throw PhotoError(.ioFailure, safeDiagnostic: "the \(typeIdentifier) output could not be written")
            }
            return box.head
        case .temporaryURL(let url):
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, typeIdentifier as CFString, 1, nil) else {
                throw PhotoError(.unsupportedOperation, safeDiagnostic: "ImageIO cannot write \(typeIdentifier) to a file")
            }
            guard addAndFinalize(destination, image, properties, xmp) else {
                throw PhotoError(.ioFailure, safeDiagnostic: "ImageIO could not finalize the \(typeIdentifier) output")
            }
            if let finish {
                // Edited in place through a file handle: only the bytes read or written are in memory.
                let editing: FileHandle
                do {
                    editing = try FileHandle(forUpdating: url)
                } catch {
                    throw PhotoError(.ioFailure, safeDiagnostic: "the \(typeIdentifier) output could not be opened to finish it")
                }
                defer { try? editing.close() }
                try finish(HandleOutputFile(handle: editing))
                try editing.synchronize()
            }
            let handle = try? FileHandle(forReadingFrom: url)
            defer { try? handle?.close() }
            return (try? handle?.read(upToCount: 65_536)) ?? Data()
        }
    }

    /// Encodes into memory and only then writes to `sink` (HEIC and AVIF; C21-6, ADR-038 item 1):
    /// a failed Finalize throws before a single byte reaches the destination folder, so it can
    /// never leave a 0-byte or partial file, and ImageIO's own hidden temporary (which a failed
    /// Finalize leaves next to a URL destination, Q17) never exists. The encoded bytes are held in
    /// memory once (at most the output size).
    /// Batch B1-D: like `write`, the bytes go into ONE block reserved up front (S06 review F1: a
    /// buffer ImageIO grows by realloc leaves its old blocks in the footprint on macOS 27); the
    /// reserve is the caller's bound or the image's raster plus 1 MiB (a lossy HEIC or AVIF of a
    /// photograph is far below it; untouched reserve costs nothing).
    static func writeThroughMemory(
        _ image: CGImage, typeIdentifier: String, properties: [CFString: Any], sink: EncoderSink, reserveBytes: Int? = nil,
        xmp: CGImageMetadata? = nil
    ) throws {
        guard case .consumer(let byteSink) = sink else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "\(typeIdentifier) is encoded in memory and written to a byte consumer")
        }
        let reserve = reserveBytes ?? (image.bytesPerRow * image.height + (1 << 20))
        guard let block = NSMutableData(capacity: max(reserve, 1 << 20)) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "no memory for the \(typeIdentifier) output")
        }
        let data = block as CFMutableData
        guard let destination = CGImageDestinationCreateWithData(data, typeIdentifier as CFString, 1, nil)
        else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "ImageIO cannot write \(typeIdentifier) in this build")
        }
        guard addAndFinalize(destination, image, properties, xmp) else {
            throw PhotoError(.ioFailure, safeDiagnostic: "ImageIO could not finalize the \(typeIdentifier) output")
        }
        let length = CFDataGetLength(data)
        guard length > 0, let bytes = CFDataGetBytePtr(data) else {
            throw PhotoError(.ioFailure, safeDiagnostic: "ImageIO produced an empty \(typeIdentifier) output")
        }
        var offset = 0
        while offset < length {
            let count = min(1 << 20, length - offset)
            guard byteSink.write(UnsafeRawBufferPointer(start: bytes + offset, count: count)) else {
                throw byteSink.firstError ?? PhotoError(.ioFailure, safeDiagnostic: "the \(typeIdentifier) output could not be written")
            }
            offset += count
        }
    }

    /// The chroma subsampling of a baseline/progressive JPEG from its first SOF segment
    /// ("4:2:0", "4:2:2", "4:4:4"), or nil.
    static func jpegChromaSubsampling(_ head: Data) -> String? {
        let bytes = [UInt8](head)
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var index = 2
        while index + 4 <= bytes.count {
            guard bytes[index] == 0xFF else { return nil }
            let marker = bytes[index + 1]
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) { index += 2; continue }
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            if [0xC0, 0xC1, 0xC2].contains(marker) {
                let components = index + 9 < bytes.count ? Int(bytes[index + 9]) : 0
                guard components == 3, index + 10 + 9 <= bytes.count else { return nil }
                let luma = bytes[index + 11]
                let h = Int(luma >> 4), v = Int(luma & 0x0F)
                let chroma = bytes[index + 14]
                let ch = Int(chroma >> 4), cv = Int(chroma & 0x0F)
                switch (h / max(ch, 1), v / max(cv, 1)) {
                case (1, 1): return "4:4:4"
                case (2, 1): return "4:2:2"
                case (2, 2): return "4:2:0"
                default: return "\(h)x\(v):\(ch)x\(cv)"
                }
            }
            if marker == 0xDA { return nil }
            index += 2 + length
        }
        return nil
    }

    static func milliseconds(since start: TimeInterval) -> Int {
        Int((MetalRenderContext.now() - start) * 1000)
    }
}

/// Bridges ImageIO's C callbacks to the sink. Keeps the first 64 KiB for the SOF scan.
final class ConsumerBox {
    let sink: any OutputByteSink
    private(set) var head = Data()
    private(set) var failed = false

    init(sink: any OutputByteSink) {
        self.sink = sink
    }

    func put(_ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        guard !failed, count > 0 else { return failed ? 0 : count }
        if head.count < 65_536 {
            head.append(buffer.assumingMemoryBound(to: UInt8.self), count: min(count, 65_536 - head.count))
        }
        guard sink.write(UnsafeRawBufferPointer(start: buffer, count: count)) else {
            failed = true
            return 0
        }
        return count
    }
}

/// Inserts one APP2 `ICC_PROFILE` chain into a JPEG byte stream, after the APPn/COM header
/// segments and before the first other marker, unless the stream already carries one. S21e (batch
/// B1-J): the XMP segments the export writes itself (``OutputXMP/jpegSegments(_:operations:)``) go
/// at the same place, always (ImageIO was told to write no XMP).
///
/// Measured 2026-10-01 (phase 1, `sips` on macOS 27, which writes through ImageIO): ImageIO's JPEG
/// writer embeds **no** ICC profile for an sRGB image (it treats sRGB as the implied default), while
/// its TIFF writer embeds one (tag 34675). S06 requires the sRGB IEC61966-2.1 profile exactly once
/// in every output (brief 3.4; V63), so the JPEG path adds it here, streaming: only the header is
/// buffered (≤ 1 MiB; beyond that it is passed through unchanged and V63 reports the gap).
final class ICCInsertingSink: OutputByteSink, @unchecked Sendable {
    private let inner: any OutputByteSink
    private let segments: [Data]
    private let extraSegments: [Data]
    private let densityPPI: Int?
    private var pending = Data()
    private var passThrough = false
    private(set) var inserted = false
    /// Whether the extra segments are in the stream (false until the header end was found).
    private(set) var insertedExtra = false
    /// Batch B1-J review: ImageIO's header as it was before anything was inserted (SOI through the last
    /// APPn/COM segment; at most the 1 MiB the sink buffers), for the encoder's IPTC-IIM check; nil when
    /// the header end was never found (more than 1 MiB of header, or not a JPEG).
    private(set) var scannedHeader: Data?

    /// `densityPPI` (S21b; lease 12): ImageIO writes the JFIF density of `kCGImagePropertyDPIWidth/Height` with unit 0
    /// ("aspect ratio only"; its JFIF dictionary is ignored, measured on macOS 27), so a JPEG said 240 × 240 without
    /// a unit while its Exif said 240 ppi. When the APP0 JFIF density equals this ppi on both axes and has unit 0, the
    /// unit byte is set to 1 (dots per inch). Nothing else in the stream changes.
    init(inner: any OutputByteSink, icc: Data, segments extra: [Data] = [], densityPPI: Int? = nil) {
        self.inner = inner
        extraSegments = extra
        self.densityPPI = densityPPI
        var chunks: [Data] = []
        let maximum = 65_535 - 2 - 14
        var offset = 0
        while offset < icc.count {
            chunks.append(icc.subdata(in: offset..<min(icc.count, offset + maximum)))
            offset += maximum
        }
        segments = chunks.enumerated().map { index, chunk in
            var segment = Data([0xFF, 0xE2])
            let length = 2 + 14 + chunk.count
            segment.append(contentsOf: [UInt8(length >> 8), UInt8(length & 0xFF)])
            segment.append(contentsOf: Array("ICC_PROFILE".utf8) + [0, UInt8(index + 1), UInt8(chunks.count)])
            segment.append(chunk)
            return segment
        }
    }

    var firstError: PhotoError? { inner.firstError }
    var bytesWritten: Int64 { inner.bytesWritten }

    func write(_ bytes: UnsafeRawBufferPointer) -> Bool {
        if passThrough { return inner.write(bytes) }
        pending.append(contentsOf: bytes)
        guard let insertAt = headerEnd() else {
            if pending.count > 1 << 20 { return flush(insert: false, at: pending.count, extra: false) }
            return true
        }
        // The extra segments go only into a JPEG header (after SOI); `insertedExtra` stays false
        // otherwise and the encoder fails the output.
        return flush(insert: insertAt.insert, at: insertAt.offset, extra: insertAt.offset >= 2)
    }

    /// Where the header segments end, and whether an ICC chain must be inserted there; nil when
    /// more bytes are needed.
    private func headerEnd() -> (offset: Int, insert: Bool)? {
        let bytes = [UInt8](pending)
        guard bytes.count >= 2 else { return nil }
        guard bytes[0] == 0xFF, bytes[1] == 0xD8 else { return (0, false) }
        var index = 2
        var found = false
        while true {
            guard index + 4 <= bytes.count else { return nil }
            guard bytes[index] == 0xFF else { return (index, !found) }
            let marker = bytes[index + 1]
            guard (0xE0...0xEF).contains(marker) || marker == 0xFE else { return (index, !found) }
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard index + 2 + length <= bytes.count else { return nil }
            if marker == 0xE2, length >= 16, Array(bytes[(index + 4)..<(index + 16)]) == Array("ICC_PROFILE".utf8) + [0] { found = true }
            index += 2 + length
        }
    }

    private func flush(insert: Bool, at offset: Int, extra: Bool) -> Bool {
        passThrough = true
        if extra { scannedHeader = Data(pending.prefix(offset)) }
        if let densityPPI { Self.setJFIFDensityUnitToInches(&pending, ppi: densityPPI, within: offset) }
        var out = pending.prefix(offset)
        if insert {
            for segment in segments { out.append(segment) }
            inserted = true
        }
        if extra, !extraSegments.isEmpty {
            for segment in extraSegments { out.append(segment) }
            insertedExtra = true
        }
        out.append(pending.dropFirst(offset))
        pending = Data()
        return out.withUnsafeBytes { inner.write($0) }
    }

    /// Sets the APP0 JFIF density unit to 1 (inch) when the segment directly after SOI is JFIF with unit 0 and both
    /// densities equal `ppi`, inside the first `limit` bytes; anything else is left as it is.
    static func setJFIFDensityUnitToInches(_ data: inout Data, ppi: Int, within limit: Int) {
        let start = data.startIndex
        guard limit >= 18, data.count >= 18, data[start] == 0xFF, data[start + 1] == 0xD8, data[start + 2] == 0xFF, data[start + 3] == 0xE0,
              Array(data[(start + 6)..<(start + 11)]) == Array("JFIF".utf8) + [0], data[start + 13] == 0
        else { return }
        let x = Int(data[start + 14]) << 8 | Int(data[start + 15])
        let y = Int(data[start + 16]) << 8 | Int(data[start + 17])
        guard x == ppi, y == ppi else { return }
        data[start + 13] = 1
    }

    /// Flushes a header still buffered when the encoder finished (a tiny or malformed stream).
    func finish() -> Bool {
        guard !passThrough else { return true }
        return flush(insert: false, at: pending.count, extra: false)
    }
}

/// JPEG through ImageIO (S06; ADR-045: quality 90 by default): 8-bit, 3 components, the chosen
/// space's ICC profile exactly once, orientation 1, no embedded thumbnail. The chroma
/// subsampling ImageIO chooses is recorded, not chosen. S21a: sRGB, Display P3, Adobe RGB (1998)
/// and Rec. 2020 (BT.709 curve); the sRGB path is S06's, byte for byte (T21-1).
public struct ImageIOJPEGEncoder: ImageEncoder {
    public init() {}

    /// The IIM block bound the keyword prefix is cut at (tests raise it to prove that a block ImageIO
    /// cannot store fails the item instead of shipping a corrupt APP13).
    var iimCapacity = ExportDescriptiveLimits.maximumJPEGIIMBytes

    public var formatID: String { ExportFormat.jpeg.rawValue }
    public var identity: String { "imageio.jpeg/\(OSRawIdentity.current)" }

    public var capabilities: EncoderCapabilities {
        EncoderCapabilities(
            bitDepths: [8], colorEncodings: [.icc], colorProfiles: [ExportSettings.srgbProfileID], alpha: false, lossless: false,
            lossy: true, metadataContainers: ["exif", "tiff", "iptc", "xmp"], writesOrientationBox: true, maximumEffortAtFullResolution: nil,
            sinks: [.dataConsumer], metadataPolicies: Set(ExportMetadataPolicy.allCases),
            colorSpaces: Set(ExportFormat.jpeg.colorSpaces(bitDepth: 8))
        )
    }

    public func validate(_ settings: ExportSettings) throws(PhotoError) {
        guard settings.format == .jpeg else { throw PhotoError(.unsupportedOperation, safeDiagnostic: "the JPEG encoder got \(settings.format.rawValue)") }
        try settings.validate()
    }

    public func estimate(width: Int, height: Int, settings: ExportSettings) -> (outputBytes: Int64, residentBytes: Int) {
        // ImageIO's JPEG writer converts to planar YCbCr internally: about one more 8-bit RGB copy
        // (unmeasured until M1/M2).
        (ExportItemDescriptor.outputEstimateBytes(width: width, height: height, settings: settings), width * height * 3)
    }

    public func encode(
        _ raster: OutputRaster, metadata: OutputMetadata, settings: ExportSettings, sink: EncoderSink, isCancelled: @Sendable () -> Bool
    ) throws -> EncodedFacts {
        try validate(settings)
        try ImageIOEncoding.checkInputs(raster, settings: settings, isCancelled: isCancelled)
        let start = MetalRenderContext.now()
        let image = try ImageIOEncoding.makeImage(raster)
        var properties = ImageIOEncoding.destinationProperties(metadata, quality: settings.imageIOQuality ?? 0.9, ppi: settings.resize.ppi)
        // S21e (batch B1-J): XMP with the catalog's values or values carried as XMP only is written
        // by us, not by ImageIO (``OutputXMP/jpegSegments(_:operations:)``: ImageIO would derive
        // IPTC-IIM datasets from it, over their bounds). Every other JPEG is S06's/S21a's call.
        // ADR-096 item 3: such a JPEG's IPTC dictionary, then ImageIO's only IIM source, holds only
        // what fits IIM: every value within its dataset bound and the longest keyword prefix that
        // fits one APP13 segment (``IPTCIIM``); unchanged when nothing is over those bounds.
        let iim = IPTCIIM.plan(metadata, capacity: iimCapacity)
        let xmpSegments = try OutputXMP.jpegSegments(metadata)
        if xmpSegments != nil {
            properties[kCGImageMetadataShouldExcludeXMP] = true
            properties = IPTCIIM.limiting(properties, to: iim)
        }
        let imageIOXMP = xmpSegments == nil ? try OutputXMP.checkedImageIOAdditions(metadata) : nil
        // ImageIO writes no ICC for sRGB JPEGs (measured): the stream gets the profile exactly once.
        // For the other spaces the inserter adds it only if ImageIO did not.
        guard let icc = OutputColorSpaces.iccData(raster.colorEncoding) else {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "the \(raster.colorEncoding.rawValue) ICC profile is unavailable")
        }
        let target: EncoderSink
        var inserter: ICCInsertingSink?
        switch sink {
        case .consumer(let consumer):
            let wrapped = ICCInsertingSink(inner: consumer, icc: icc, segments: xmpSegments ?? [], densityPPI: settings.resize.ppi)
            inserter = wrapped
            target = .consumer(wrapped)
        case .temporaryURL:
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "the JPEG encoder streams to a byte consumer (ICC insertion)")
        }
        let head = try withExtendedLifetime(raster) {
            // A JPEG is never larger than its raster plus headers here; untouched reserve costs nothing.
            try ImageIOEncoding.write(image, typeIdentifier: "public.jpeg", properties: properties, sink: target,
                                      reserveBytes: raster.byteCount + (1 << 20), xmp: imageIOXMP)
        }
        if let inserter, !inserter.finish() {
            throw inserter.firstError ?? PhotoError(.ioFailure, safeDiagnostic: "the JPEG output could not be written")
        }
        if xmpSegments != nil, inserter?.insertedExtra != true {
            throw OutputMetadata.metadataNotWritten(OutputXMP.packetFieldName)
        }
        // Batch B1-J review: the IIM block ImageIO wrote is the plan's, byte count and form, or the item
        // fails ("metadata could not be written: IPTC-IIM"; the coordinator discards the temporary).
        try IPTCIIM.checkJPEG(header: inserter?.scannedHeader, plan: iim)
        return EncodedFacts(
            encoderIdentity: identity, chromaSubsampling: ImageIOEncoding.jpegChromaSubsampling(head),
            milliseconds: ImageIOEncoding.milliseconds(since: start), writtenFields: metadata.presentFieldNames, colorTag: "icc",
            embeddedICCSHA256: OutputColorSpaces.iccSHA256Hex(raster.colorEncoding), iptcNote: iim.note
        )
    }
}
