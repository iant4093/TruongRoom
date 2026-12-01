import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-128 item 1 at the encoder: ImageIO's AVIF writer (a 512 × 512 4:2:0 grid) is never handed
/// a raster with an odd edge. It refuses one permanently with the stated reason and writes no
/// byte; an even raster encodes; HEIC encodes odd rasters as before (ADR-128 item 3).
@Suite("ADR-128: the AVIF encoder refuses an odd-edged raster with the stated reason; HEIC still encodes it")
struct ADR128AVIFOddEdgeEncoderTests {
    static let reason = "AVIF needs even width and height; choose a size with even edges or another format"

    @Test("Odd width (65 × 48) and odd height (64 × 49): refused, resourceUnavailable, permanent, the reason, no byte written")
    func oddRefused() throws {
        for (width, height) in [(65, 48), (64, 49), (65, 49)] {
            let raster = try S21aSupport.raster(bits: 8, encoding: .displayP3, width: width, height: height)
            let sink = MemorySink()
            let error = caughtPhotoError {
                _ = try ImageIOAVIFEncoder().encode(raster, metadata: .requiredOnly(software: "t"), settings: ExportSettings(format: .avif),
                                                    sink: .consumer(sink), isCancelled: { false })
            }
            #expect(error?.code == .resourceUnavailable && error?.retryability == .permanent, "\(width)x\(height): \(String(describing: error))")
            #expect(error?.safeDiagnostic == Self.reason)
            #expect(sink.data.isEmpty, "\(width)x\(height): nothing written")
        }
        #expect(caughtPhotoError { try ImageIOAVIFEncoder.refuseOddEdges(width: 2048, height: 1365) }?.safeDiagnostic == Self.reason)
        #expect(caughtPhotoError { try ImageIOAVIFEncoder.refuseOddEdges(width: 2048, height: 1366) } == nil)
    }

    @Test("Even × even (64 × 48, 66 × 50) encodes as AVIF")
    func evenEncodes() throws {
        for (width, height) in [(64, 48), (66, 50)] {
            let raster = try S21aSupport.raster(bits: 8, encoding: .displayP3, width: width, height: height)
            let sink = MemorySink()
            _ = try ImageIOAVIFEncoder().encode(raster, metadata: .requiredOnly(software: "t"), settings: ExportSettings(format: .avif),
                                                sink: .consumer(sink), isCancelled: { false })
            #expect(!sink.data.isEmpty, "\(width)x\(height)")
        }
    }

    @Test("HEIC, PNG and JPEG encode the odd rasters AVIF refuses (unchanged)")
    func otherFormatsEncodeOdd() throws {
        for format in [ExportFormat.heic, .png, .jpeg] {
            let settings = ExportSettings(format: format)
            for (width, height) in [(65, 48), (64, 49)] {
                let raster = try S21aSupport.raster(bits: settings.rasterBitDepth, encoding: settings.colorEncoding, width: width, height: height)
                let sink = MemorySink()
                _ = try S21aSupport.encoder(format).encode(raster, metadata: .requiredOnly(software: "t"), settings: settings,
                                                           sink: .consumer(sink), isCancelled: { false })
                #expect(!sink.data.isEmpty, "\(format) \(width)x\(height)")
            }
        }
    }
}
