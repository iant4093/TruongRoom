import Accelerate
import Foundation

/// An independent linear-light Lanczos-3 resize of an 8-bit sRGB raster (ADR-089 item 2): the reference of the
/// resize sanity check in `S21bRealPhotoTests`. Written from the S21 brief section 3.2 only — it shares no code with
/// the product's `LanczosAxisPlan`, `ResampleReference` or the Metal kernels:
///
/// - per axis, scale s = out/in; the output centre (i + 0.5)/s maps to the source position u = (i + 0.5)/s − 0.5;
/// - support 3/s for a downscale, 3 for an upscale; the taps j with |j − u| < support inside the image;
/// - weight L((j − u)·min(s, 1)) with L(x) = sinc(x)·sinc(x/3) for |x| < 3, else 0; computed in double, normalized to
///   sum 1, stored as float32;
/// - horizontal pass first, then vertical, in linear light (the sRGB curve, IEC 61966-2-1), float32.
///
/// The brief's anti-ringing clamp (V1) is not applied: this is the plain kernel, a geometry and resampling reference,
/// not the operator's exact reference (V162 is). The passes are dense matrix products (Accelerate's sgemm), so a full
/// R7 frame resizes in well under a second in a Debug test build.
enum LinearLightLanczosReference {
    /// The `outSize × inSize` row-major weight matrix of one axis.
    static func weights(inSize: Int, outSize: Int) -> [Float] {
        let s = Double(outSize) / Double(inSize)
        let support = s < 1 ? 3 / s : 3
        let stretch = min(s, 1)
        var matrix = [Float](repeating: 0, count: outSize * inSize)
        func lanczos(_ x: Double) -> Double {
            if x == 0 { return 1 }
            guard abs(x) < 3 else { return 0 }
            let px = Double.pi * x
            return 3 * sin(px) * sin(px / 3) / (px * px)
        }
        for i in 0..<outSize {
            let u = (Double(i) + 0.5) / s - 0.5
            let first = max(0, Int((u - support).rounded(.up)))
            let last = min(inSize - 1, Int((u + support).rounded(.down)))
            guard first <= last else { continue }
            var raw = [Double](repeating: 0, count: last - first + 1)
            for j in first...last where abs(Double(j) - u) < support {
                raw[j - first] = lanczos((Double(j) - u) * stretch)
            }
            let total = raw.reduce(0, +)
            guard total != 0 else { continue }
            for j in first...last { matrix[i * inSize + j] = Float(raw[j - first] / total) }
        }
        return matrix
    }

    static func srgbToLinear(_ code: UInt8) -> Float {
        let v = Double(code) / 255
        return Float(v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4))
    }

    static func linearToSRGBCode(_ value: Float) -> UInt8 {
        let v = min(max(Double(value), 0), 1)
        let encoded = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
        return UInt8(min(max((encoded * 255).rounded(), 0), 255))
    }

    /// Packed 8-bit RGB `width × height` resized to `outWidth × outHeight`, packed 8-bit RGB.
    static func resize(_ bytes: Data, width: Int, height: Int, outWidth: Int, outHeight: Int) -> Data {
        let wx = weights(inSize: width, outSize: outWidth)     // outWidth × width
        let wy = weights(inSize: height, outSize: outHeight)   // outHeight × height
        let table = (0...255).map { srgbToLinear(UInt8($0)) }
        var output = Data(count: outWidth * outHeight * 3)
        var plane = [Float](repeating: 0, count: width * height)
        var horizontal = [Float](repeating: 0, count: height * outWidth)
        var result = [Float](repeating: 0, count: outHeight * outWidth)
        bytes.withUnsafeBytes { source in
            let pixels = source.bindMemory(to: UInt8.self)
            for channel in 0..<3 {
                for index in 0..<(width * height) { plane[index] = table[Int(pixels[index * 3 + channel])] }
                // horizontal = plane (height × width) · wxᵀ (width × outWidth)
                cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(height), Int32(outWidth), Int32(width), 1,
                            plane, Int32(width), wx, Int32(width), 0, &horizontal, Int32(outWidth))
                // result = wy (outHeight × height) · horizontal (height × outWidth)
                cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(outHeight), Int32(outWidth), Int32(height), 1,
                            wy, Int32(height), horizontal, Int32(outWidth), 0, &result, Int32(outWidth))
                output.withUnsafeMutableBytes { target in
                    let out = target.bindMemory(to: UInt8.self)
                    for index in 0..<(outWidth * outHeight) { out[index * 3 + channel] = linearToSRGBCode(result[index]) }
                }
            }
        }
        return output
    }

    /// The same raster upside down (rows reversed): the "wrong geometry" control of the sanity check.
    static func flippedVertically(_ bytes: Data, width: Int, height: Int) -> Data {
        var flipped = Data(count: bytes.count)
        let row = width * 3
        flipped.withUnsafeMutableBytes { target in
            bytes.withUnsafeBytes { source in
                for y in 0..<height {
                    (target.baseAddress! + y * row).copyMemory(from: source.baseAddress! + (height - 1 - y) * row, byteCount: row)
                }
            }
        }
        return flipped
    }
}
