import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-111 (supersedes ADR-079 item 1): every export renders at float32, so an 8-bit output agrees
/// with the float32 oracle within S21a's lossless-8 limit (maxAbs ≤ 1, at most 1 % of samples one
/// code off, |bias| ≤ 0.05). The oracle here is the same item rendered for a 16-bit output (float32
/// provider and graph; only the final quantization differs), reduced to 8 bits by round(v / 257).
/// Under ADR-079 item 1 the 8-bit item's RAW provider rendered at half float and showed small
/// smooth blobs 3–19 codes off on R7 files (S21a V162, job ebceb589).
///
/// Needs a real R7 file: `TR_ADR111_R7_FILE` (a public sample from the lab, never a user photo);
/// `TR_ADR111_CROP=x,y,w,h` limits the comparison to a crop known to show the half-float blobs
/// (default: the whole frame). NOT RUN without the file.
@Suite("ADR-111 every export renders at full float", .serialized)
struct ADR111FullFloatExportTests {
    static let environment = ProcessInfo.processInfo.environment
    static let file: URL? = environment["TR_ADR111_R7_FILE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    static let crop: (x: Int, y: Int, width: Int, height: Int)? = environment["TR_ADR111_CROP"].flatMap { text in
        let parts = text.split(separator: ",").compactMap { Int($0) }
        return parts.count == 4 ? (parts[0], parts[1], parts[2], parts[3]) : nil
    }

    @Test("Every output depth renders at float32 (ADR-111)")
    func precisionForEveryDepth() {
        for depth in [8, 10, 12, 16] {
            #expect(ExportRenderPrecision(outputBitDepth: depth) == .fullFloat, "\(depth)-bit")
        }
        let item = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: 6960, height: 4640, format: .jpeg, encoderIdentity: "t",
                                        encoderResidentBytes: 0, outputEstimateBytes: 0, cameraModel: "Canon EOS R7")
        #expect(item.renderPrecision == .fullFloat)
    }

    struct Agreement {
        var samples = 0
        var maxAbs = 0
        var atOne = 0
        var sum = 0
        var worst: [(x: Int, y: Int, difference: Int)] = []
        var fractionAtOne: Double { samples == 0 ? 0 : Double(atOne) / Double(samples) }
        var bias: Double { samples == 0 ? 0 : Double(sum) / Double(samples) }
    }

    /// 8-bit samples against round(16-bit / 257), inside `crop` (or everywhere).
    static func agreement(eight: [UInt8], sixteen: [UInt8], width: Int, height: Int,
                          crop: (x: Int, y: Int, width: Int, height: Int)?) -> Agreement {
        var result = Agreement()
        let x0 = crop.map { max(0, $0.x) } ?? 0, y0 = crop.map { max(0, $0.y) } ?? 0
        let x1 = crop.map { min(width, $0.x + $0.width) } ?? width, y1 = crop.map { min(height, $0.y + $0.height) } ?? height
        eight.withUnsafeBufferPointer { e in
            sixteen.withUnsafeBytes { raw in
                let s = raw.bindMemory(to: UInt16.self)
                for y in y0..<y1 {
                    var rowWorst = 0, rowX = 0
                    for index in (y * width + x0) * 3..<(y * width + x1) * 3 {
                        let oracle = (Int(UInt16(littleEndian: s[index])) * 2 + 257) / 514
                        let difference = Int(e[index]) - oracle
                        let magnitude = abs(difference)
                        result.samples += 1
                        result.sum += difference
                        if magnitude == 1 { result.atOne += 1 }
                        if magnitude > result.maxAbs { result.maxAbs = magnitude }
                        if magnitude > rowWorst { rowWorst = magnitude; rowX = index / 3 - y * width }
                    }
                    if rowWorst > 1 { result.worst.append((rowX, y, rowWorst)) }
                }
            }
        }
        result.worst = Array(result.worst.sorted { $0.difference > $1.difference }.prefix(24))
        return result
    }

    @Test("An 8-bit R7 export agrees with the float32 oracle within lossless-8 (maxAbs ≤ 1, ≤ 1 % at one, |bias| ≤ 0.05), whole frame and tiled",
          .enabled(if: file != nil && photoImagingMetallib != nil))
    func lossless8() async throws {
        let url = try #require(Self.file)
        let engine = try ADR102TiledExportTests.engine()
        defer { engine.shutdown() }
        let values = DevelopValues()
        let sixteen = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: 16, route: .wholeFrame)
        var rows: [[String: Any]] = []
        for (label, route) in [("wholeFrame", ExportPathOverride.wholeFrame),
                               ("tiledFromSurface", .tiledFromSurface(bandRows: 512, maximumColumns: nil))] {
            let eight = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: 8, route: route)
            #expect(eight.width == sixteen.width && eight.height == sixteen.height)
            let result = Self.agreement(eight: eight.bytes, sixteen: sixteen.bytes, width: eight.width, height: eight.height, crop: Self.crop)
            #expect(result.samples > 0)
            #expect(result.maxAbs <= 1 && result.fractionAtOne <= 0.01 && abs(result.bias) <= 0.05,
                    "\(label): maxAbs \(result.maxAbs), at one \(result.fractionAtOne), bias \(result.bias); worst \(result.worst.prefix(6))")
            rows.append(["route": label, "samples": result.samples, "maxAbs": result.maxAbs, "fractionAtOne": result.fractionAtOne,
                         "bias": result.bias, "worst": result.worst.map { ["x": $0.x, "y": $0.y, "codes": $0.difference] },
                         "width": eight.width, "height": eight.height])
        }
        // ADR-102 item 3 at 8 bits: the tiled graph on windows of the same surface is the whole frame bit for bit.
        let whole = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: 8, route: .wholeFrame)
        let tiled = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: 8,
                                                            route: .tiledFromSurface(bandRows: 512, maximumColumns: 2048))
        #expect(ADR102TiledExportTests.compare(whole, tiled, bitDepth: 8).differing == 0, "8-bit whole frame vs tiled")
        writeADR102Evidence("ADR111-lossless8.json", ["file": url.lastPathComponent, "crop": Self.crop.map { [$0.x, $0.y, $0.width, $0.height] } ?? [],
                                                      "rows": rows, "limits": ["maxAbs": 1, "fractionAtOne": 0.01, "bias": 0.05]])
    }
}
