import CoreGraphics
import CoreImage
import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-113: ProPhoto exports carry TruongRoom's ProPhoto RGB (gamma 1.8) profile — ROMM primaries,
/// D50 white, a pure gamma 1.8 with no toe — and the quantizer encodes exactly the gamma it
/// stores. The macOS ROMM RGB profile's discontinuous toe (codes 129–438 never written) is gone:
/// the encode is monotonic over the full 16-bit range and every code near the old knee is reached.
@Suite("ADR-113 ProPhoto gamma 1.8 profile", .serialized)
struct ADR113ProPhotoProfileTests {
    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)

    @Test("The profile: ICC v4.3 display RGB, TruongRoom's description, ROMM colorants (V160's construction), PCS white, para type 0 storing 117965/65536; its SHA is pinned; the quantizer encodes with exactly the stored gamma")
    func profile() throws {
        let icc = try #require(ADR110Rec2020ProfileTests.ICC(ProPhotoGamma18Profile.data))
        #expect(icc.version == 4 && icc.profileClass == "mntr")
        #expect(icc.description == "TruongRoom ProPhoto RGB (gamma 1.8)")
        #expect(Set(icc.tags) == ["desc", "cprt", "wtpt", "rXYZ", "gXYZ", "bXYZ", "rTRC", "gTRC", "bTRC", "chad"])
        for channel in ["rTRC", "gTRC", "bTRC"] {
            #expect(icc.curves[channel] == .parametric(function: 0, parameters: [117_965.0 / 65536]), "\(channel): \(String(describing: icc.curves[channel]))")
        }
        // The stored gamma, bit for bit, is what the quantizer encodes with.
        #expect(ProPhotoGamma18Profile.storedGamma == 117_965.0 / 65536)
        guard case .gamma(let encoded) = try #require(OutputColorSpaces.renderSpace(.prophoto).encode).curve else {
            Issue.record("ProPhoto is not encoded with a pure gamma")
            return
        }
        #expect(encoded.bitPattern == ProPhotoGamma18Profile.storedGamma.bitPattern)
        if case .parametric(_, let stored) = icc.curves["gTRC"] { #expect(stored[0].bitPattern == encoded.bitPattern) }
        #expect(OutputColorSpaces.renderSpace(.prophoto).encode?.arguments.curve.x == Float(1 / ProPhotoGamma18Profile.storedGamma))
        // Colorants: ROMM primaries, D50 white, Bradford to the PCS illuminant (the verifier's expected colorants).
        let expected = ProPhotoGamma18Profile.colorants
        for (index, name) in ["rXYZ", "gXYZ", "bXYZ"].enumerated() {
            let stored = try #require(icc.colorants[name])
            #expect((0..<3).allSatisfy { abs(stored[$0] - expected[$0][index]) < 0.0001 }, "\(name) \(stored)")
        }
        #expect(icc.colorants["wtpt"].map { zip($0, [0.9642, 1.0, 0.8249]).allSatisfy { abs($0 - $1) < 0.0001 } } == true)
        #expect(ProPhotoGamma18Profile.sha256Hex == "950f099f11dbdbc2412e59f18ab3d285fc26ae4f4f6e318cc8980bac3d5a847b", "the profile's bytes are pinned (\(ProPhotoGamma18Profile.sha256Hex))")
        #expect(OutputColorSpaces.iccData(.prophoto) == ProPhotoGamma18Profile.data)
        #expect(OutputColorSpaces.cgColorSpace(.prophoto) === ProPhotoGamma18Profile.colorSpace)
        #expect(OutputColorEncoding.prophoto.transferCurve == "gamma 1.8")
    }

    /// Grey linear values through the real export band path into ProPhoto at 16 bits.
    static func codes(_ values: [Double]) throws -> [Int] {
        let quantize = try #require(renderContext.quantizeRGB)
        var result: [Int] = []
        var start = 0
        while start < values.count {
            let part = Array(values[start..<min(values.count, start + 4096)])
            var rgba = [Float](repeating: 1, count: part.count * 4)
            for (index, v) in part.enumerated() { for c in 0..<3 { rgba[index * 4 + c] = Float(v) } }
            let band = try renderContext.makeFloatTexture(width: part.count, height: 1)
            let buffer = try #require(renderContext.device.makeBuffer(length: part.count * 6, options: .storageModeShared))
            try renderContext.renderExportBand(
                Pixels.image(rgba, width: part.count, colorSpace: WorkingSpaces.linearRec2020), imageHeight: 1, firstRow: 0, rows: 1, band: band,
                quantize: quantize, output: buffer, rowBytes: part.count * 6, bitDepth: 16, colorSpace: OutputColorSpaces.renderSpace(.prophoto)
            )
            let samples = buffer.contents().bindMemory(to: UInt16.self, capacity: part.count * 3)
            result += (0..<part.count).map { Int(samples[$0 * 3 + 1]) }
            start += 4096
        }
        return result
    }

    @Test("Monotonic over the full 16-bit range and every code reached near the old knee (codes 0–1200 at their centres exactly; codes 129–438 were never written)",
          .enabled(if: photoImagingComputeMetallib != nil))
    func monotonicAndReachable() throws {
        let gamma = ProPhotoGamma18Profile.storedGamma
        // The linear value at the centre of every 16-bit code (the stored curve decoded), 0 … 65535.
        let centres = (0...65535).map { pow(Double($0) / 65535, gamma) }
        let codes = try Self.codes(centres)
        let decreasing = (1..<codes.count).filter { codes[$0] < codes[$0 - 1] }
        #expect(decreasing.isEmpty, "the encode decreases at \(decreasing.prefix(8))")
        let offNearKnee = (0...1200).filter { codes[$0] != $0 }
        #expect(offNearKnee.isEmpty, "codes near the old knee not reached at their centres: \(offNearKnee.prefix(10).map { ($0, codes[$0]) })")
        let worst = (0...65535).map { abs(codes[$0] - $0) }.max() ?? 99
        #expect(worst <= 1, "every code within one of its centre: \(worst)")
        let written = Set(codes)
        let missing = (0...65535).filter { !written.contains($0) }
        #expect(missing.count <= 64, "codes never written: \(missing.count) (\(missing.prefix(10)))")
        writeS21aEvidence("ADR113-monotonic.json", ["decreasing": decreasing.count, "offNearKnee": offNearKnee.count, "worst": worst,
                                                   "missingCodes": missing.count])
    }

    @Test("Deep-shadow and gamut-edge patches at 16 bits against the double-precision oracle within V162 lossless16",
          .enabled(if: photoImagingComputeMetallib != nil))
    func deepShadowsAndGamutEdge() throws {
        var state: UInt64 = 0x5450_524F_5048_4F54
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        let toWorking = ADR112AnalyticMatrixTests.inverse(ADR112AnalyticMatrixTests.oracleMatrix(.prophoto))
        // Every channel in the deep shadows (0 … 3e-4 linear, around the old knee at 1.2e-4 / 1.4e-5), greys and colours.
        var shadows: [[Float]] = []
        for index in 0..<6000 {
            let level = 3e-4 * pow(random(), 2)
            let rgb = index % 3 == 0 ? [level, level, level] : (0..<3).map { _ in 3e-4 * pow(random(), 2) }
            shadows.append(ADR112AnalyticMatrixTests.apply(toWorking, rgb).map { Float($0) })
        }
        var rows: [[String: Any]] = []
        for (name, patches) in [("deepShadows", shadows), ("gamutEdge", ADR112AnalyticMatrixTests.edgePatches(.prophoto))] {
            let result = try ADR112AnalyticMatrixTests.compare(patches, .prophoto)
            #expect(result.maxAbs <= 64 && result.meanAbs <= 8 && result.bias.allSatisfy { abs($0) <= 4 },
                    "\(name): maxAbs \(result.maxAbs) (\(result.worst)), meanAbs \(result.meanAbs), bias \(result.bias)")
            rows.append(["set": name, "patches": result.count, "maxAbs": result.maxAbs, "meanAbs": result.meanAbs, "bias": result.bias])
        }
        writeS21aEvidence("ADR113-oracle.json", ["rows": rows])
    }
}
