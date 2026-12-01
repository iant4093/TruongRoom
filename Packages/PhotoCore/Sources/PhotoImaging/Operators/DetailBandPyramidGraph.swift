import CoreGraphics
import CoreImage
import Foundation
import PhotoDomain

/// The Core Image kernels of `Shaders/TRDetailBandV2Kernels.ci.metal` (ADR-095), loaded with the
/// rest of the kernel library. Every plane kernel writes its value split into two channels, half(v)
/// and the remainder (`outputPixelFormat` `.RGf`; the shader's SPLIT PLANES note: Core Image stores a
/// 1- or 2-channel float output as `Rh`/`RGh` in every context (ADR-143's audit), which quantized L by up
/// to 2.3e-3 and failed T-PREC), in the preview's half-float context as in the export's float32 one;
/// the apply kernel writes the working RGB image at ``PhotoImagingKernels/rgbHandoffFormat`` (ADR-143).
/// `@unchecked Sendable`: kernel objects are immutable after loading.
struct DetailBandV2Kernels: @unchecked Sendable {
    /// The extended plane of L in frame space (the working image's edges mirrored).
    let extend: CIKernel
    /// REDUCE along x and along y.
    let reduceX: CIKernel
    let reduceY: CIKernel
    /// D_ℓ of one level (exact, or the coarse start).
    let level: CIKernel
    /// EXPAND along x; EXPAND along y plus the level's D.
    let expandX: CIKernel
    let expandYAdd: CIKernel
    /// The output (rule G, A′).
    let apply: CIKernel

    init(metalLibraryData data: Data) throws {
        extend = try CIKernel(functionName: "trBand2Extend", fromMetalLibraryData: data, outputPixelFormat: .RGf)
        reduceX = try CIKernel(functionName: "trBand2ReduceX", fromMetalLibraryData: data, outputPixelFormat: .RGf)
        reduceY = try CIKernel(functionName: "trBand2ReduceY", fromMetalLibraryData: data, outputPixelFormat: .RGf)
        level = try CIKernel(functionName: "trBand2Level", fromMetalLibraryData: data, outputPixelFormat: .RGf)
        expandX = try CIKernel(functionName: "trBand2ExpandX", fromMetalLibraryData: data, outputPixelFormat: .RGf)
        expandYAdd = try CIKernel(functionName: "trBand2ExpandYAdd", fromMetalLibraryData: data, outputPixelFormat: .RGf)
        apply = try CIKernel(functionName: "trDetailBand2Apply", fromMetalLibraryData: data, outputPixelFormat: PhotoImagingKernels.rgbHandoffFormat)
    }
}

/// An inclusive index range on both axes of one level (frame space).
struct DetailBandSpan: Sendable, Hashable {
    var x: ClosedRange<Int>
    var y: ClosedRange<Int>

    func union(_ other: DetailBandSpan) -> DetailBandSpan {
        DetailBandSpan(x: min(x.lowerBound, other.x.lowerBound)...max(x.upperBound, other.x.upperBound),
                       y: min(y.lowerBound, other.y.lowerBound)...max(y.upperBound, other.y.upperBound))
    }

    var rect: CGRect {
        CGRect(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count)
    }

    /// The inclusive index ranges a Core Image rect covers (pixel indices whose centres lie in it).
    static func indices(_ rect: CGRect) -> (x: ClosedRange<Int>, y: ClosedRange<Int>)? {
        guard !rect.isEmpty, !rect.isInfinite else { return nil }
        let x0 = Int(rect.minX.rounded(.down)), x1 = Int(rect.maxX.rounded(.up)) - 1
        let y0 = Int(rect.minY.rounded(.down)), y1 = Int(rect.maxY.rounded(.up)) - 1
        guard x1 >= x0, y1 >= y0 else { return nil }
        return (x0...x1, y0...y1)
    }

    static func rect(x: ClosedRange<Int>, y: ClosedRange<Int>) -> CGRect {
        CGRect(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count)
    }
}

extension DevelopGraph {
    /// ADR-095.4: how this build evaluates `detailBand` v2: **exact** (the definition). The
    /// coarse start (``DetailBandPyramidOperator/Evaluation/coarseStart(levels:)``) may replace it
    /// only after it matches the exact reference within 0.005 EV on B1–B3 and B4 ΔE00 p99 ≤ 0.5
    /// (`DetailBandV2ShortcutTests`, the lease) and the orchestrator accepts it; switching it is a
    /// new kernel version.
    public static let detailBandEvaluation: DetailBandPyramidOperator.Evaluation = .exact

    /// The covering index range of the half-sample mirror of `range` (relative to a run of `count`
    /// pixels starting at 0): the smallest range holding every mirrored index.
    static func mirroredSpan(_ range: ClosedRange<Int>, count: Int) -> ClosedRange<Int> {
        if range.count >= 2 * count { return 0...(count - 1) }
        var low = min(DetailBandPyramid.mirror(range.lowerBound, count), DetailBandPyramid.mirror(range.upperBound, count))
        var high = max(DetailBandPyramid.mirror(range.lowerBound, count), DetailBandPyramid.mirror(range.upperBound, count))
        // Every crossing of a multiple of `count` reaches an end (0 or count − 1).
        var boundary = DetailBandPyramid.ceilDiv(range.lowerBound + 1, count) * count
        while boundary <= range.upperBound {
            for index in [boundary - 1, boundary] {
                let mirrored = DetailBandPyramid.mirror(index, count)
                low = min(low, mirrored)
                high = max(high, mirrored)
            }
            boundary += count
        }
        return low...high
    }

    /// The level-ℓ kernels of levels 0…`top` as one packed RGBA image: Core Image pixel
    /// (u + R_k, 2k + φ) holds (K_hi, K_lo, E^φ_hi, E^φ_lo) of offset u (hi rounded to half
    /// precision, lo the remainder), no color management.
    static func detailBandWeightImage(top: Int) -> CIImage {
        let width = 2 * DetailBandPyramid.kernels[top].radius + 1, height = 2 * (top + 1)
        var data = [Float](repeating: 0, count: width * height * 4)
        func pack(_ value: Double) -> (Float, Float) {
            let single = Float(value)
            let high = Float(Float16(single))
            return (high, single - high)
        }
        for k in 0...top {
            let kernel = DetailBandPyramid.kernels[k]
            for phase in 0..<2 {
                // Bitmap rows run top-down: Core Image row y is bitmap row height − 1 − y.
                let row = height - 1 - (2 * k + phase)
                for u in -kernel.radius...kernel.radius {
                    let index = (row * width + u + kernel.radius) * 4
                    (data[index], data[index + 1]) = pack(kernel.k(u))
                    (data[index + 2], data[index + 3]) = pack(kernel.e(phase, u))
                }
            }
        }
        let bytes = data.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: bytes, bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil)
    }

    /// OP-DETAIL-BAND-2 (`detailBand` v2; ADR-095) on the stage input, as Core Image kernels whose
    /// regions of interest are exact functions of frame coordinates: the pyramid is anchored at the
    /// frame's top-left (`local.frame`'s origin places the working image in the frame), so any tile
    /// or band Core Image renders (the export's 512-row bands, 64-aligned) equals the whole frame;
    /// its reach is ``DetailBandPyramidOperator/reach`` ≤ R_dep
    /// (``DetailBandPyramid/dependencyRadius(renderLongEdge:constants:)``: 256 px to 6960 px, 512 above).
    /// The working image's own edges are mirrored (the frame's borders for a whole frame; for a
    /// partial 100 % surface, its edges inside the frame are inexact within R_dep, inside the pan
    /// margin). Version 2 needs no analysis node. A missing kernel library or frame is an error,
    /// never a skipped operation.
    static func applyDetailBandV2(
        _ values: DetailBandValues, to image: CIImage, local: LocalFilterContext?, kernels: PhotoImagingKernels?,
        constants: DetailBandPyramidConstants = .current, evaluation: DetailBandPyramidOperator.Evaluation = detailBandEvaluation
    ) throws(PhotoError) -> CIImage {
        guard let band = kernels?.detailBandV2 else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: detailBandKernelsUnavailable)
        }
        guard let local else {
            throw PhotoError(.invalidInput, safeDiagnostic: "Clarity and Texture need the frame of their working image (its render scale)")
        }
        let extent = image.extent
        guard !extent.isInfinite, !extent.isEmpty, extent == extent.integral else {
            throw PhotoError(.invalidInput, safeDiagnostic: "Clarity and Texture need a working image with a finite, whole-pixel extent")
        }
        let operation = DetailBandPyramidOperator(values, renderLongEdge: local.frame.renderLongEdge, constants: constants, evaluation: evaluation)
        guard let top = operation.topLevel else { return image }
        guard 2 * DetailBandPyramid.kernels[top].radius + 1 <= 16384 else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a \(local.frame.renderLongEdge) px frame needs more pyramid levels than the kernels take")
        }
        let failed = PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the Clarity and Texture kernel could not be applied")
        let width = Int(extent.width), height = Int(extent.height)
        let originX = local.frame.originX, originY = local.frame.originY
        // Working CI x = frame X + mapX; working CI y = mapY − frame Y (pixel centres).
        let mapX = Int(extent.minX) - originX, mapY = Int(extent.maxY) + originY
        let xs = DetailBandPyramidOperator.sampleRanges(lo: originX, hi: originX + width - 1, top: top)
        let ys = DetailBandPyramidOperator.sampleRanges(lo: originY, hi: originY + height - 1, top: top)
        func samples(_ level: Int) -> DetailBandSpan { DetailBandSpan(x: xs[level].lo...xs[level].hi, y: ys[level].lo...ys[level].hi) }

        // The Gaussian levels each consumer needs (frame space), then the REDUCE inputs, top down.
        var needed = [DetailBandSpan?](repeating: nil, count: top + 1)
        func require(_ level: Int, _ span: DetailBandSpan) { needed[level] = needed[level].map { $0.union(span) } ?? span }
        for level in operation.levels {
            let own = samples(level)
            require(level, own)                                        // g = G_ℓ at the samples
            let source = evaluation.sourceLevel(level), kernel = DetailBandPyramid.kernels[level - source]
            let step = 1 << (level - source), radius = kernel.radius
            require(source, DetailBandSpan(x: (step * own.x.lowerBound - radius)...(step * own.x.upperBound + radius),
                                           y: (step * own.y.lowerBound - radius)...(step * own.y.upperBound + radius)))
        }
        if top > 0 {
            for level in stride(from: top, through: 1, by: -1) {
                guard let span = needed[level] else { continue }
                require(level - 1, DetailBandSpan(x: (2 * span.x.lowerBound - 2)...(2 * span.x.upperBound + 2),
                                                  y: (2 * span.y.lowerBound - 2)...(2 * span.y.upperBound + 2)))
            }
        }
        guard let base = needed[0] else { return image }

        // Level 0: the extended plane (the working image read at mirrored frame positions).
        let mirror = CIVector(x: CGFloat(originX), y: CGFloat(originY), z: CGFloat(width), w: CGFloat(height))
        let map = CIVector(x: CGFloat(mapX), y: CGFloat(mapY), z: 0, w: 0)
        let floorValue = NSNumber(value: Float(BasicToneCurve.floor))
        guard let extended = band.extend.apply(
            extent: base.rect,
            roiCallback: { _, rect in
                guard let span = DetailBandSpan.indices(rect) else { return .null }
                let x = mirroredSpan((span.x.lowerBound - originX)...(span.x.upperBound - originX), count: width)
                let y = mirroredSpan((span.y.lowerBound - originY)...(span.y.upperBound - originY), count: height)
                return CGRect(x: Int(extent.minX) + x.lowerBound, y: Int(extent.maxY) - 1 - y.upperBound, width: x.count, height: y.count)
            },
            arguments: [image.samplingNearest(), map, mirror, floorValue]
        ) else { throw failed }

        // The Gaussian levels by REDUCE (x, then y).
        var gaussians: [CIImage?] = [extended]
        if top > 0 {
            for level in 1...top {
                guard let span = needed[level], let previous = gaussians[level - 1] else { gaussians.append(nil); continue }
                let rows = (2 * span.y.lowerBound - 2)...(2 * span.y.upperBound + 2)
                guard let alongX = band.reduceX.apply(
                    extent: DetailBandSpan.rect(x: span.x, y: rows),
                    roiCallback: { _, rect in
                        guard let s = DetailBandSpan.indices(rect) else { return .null }
                        return DetailBandSpan.rect(x: (2 * s.x.lowerBound - 2)...(2 * s.x.upperBound + 2), y: s.y)
                    },
                    arguments: [previous.samplingNearest()]
                ), let alongY = band.reduceY.apply(
                    extent: span.rect,
                    roiCallback: { _, rect in
                        guard let s = DetailBandSpan.indices(rect) else { return .null }
                        return DetailBandSpan.rect(x: s.x, y: (2 * s.y.lowerBound - 2)...(2 * s.y.upperBound + 2))
                    },
                    arguments: [alongX.samplingNearest()]
                ) else { throw failed }
                gaussians.append(alongY)
            }
        }

        // D_ℓ of every level with a term.
        let weightImage = detailBandWeightImage(top: top)
        let weightExtent = weightImage.extent
        let textureGate = values.texture > 0 ? constants.textureGate : 0, clarityGate = values.clarity > 0 ? constants.clarityGate : 0
        var details: [Int: CIImage] = [:]
        for level in operation.levels {
            let source = evaluation.sourceLevel(level), kernelLevel = level - source
            let kernel = DetailBandPyramid.kernels[kernelLevel]
            let step = 1 << kernelLevel, radius = kernel.radius
            guard let plane = gaussians[source], let mean = gaussians[level] else { throw failed }
            let kt = operation.textureGain * operation.weights[level].texture
            let kc = operation.clarityGain * operation.weights[level].clarity
            let p0 = CIVector(x: CGFloat(step), y: CGFloat(2 * kernelLevel), z: CGFloat(radius), w: CGFloat(kernel.phaseRadius[1]))
            let p1 = CIVector(x: CGFloat(Float(kt)), y: CGFloat(Float(1 / constants.textureSigma)), z: CGFloat(Float(textureGate)),
                              w: CGFloat(textureGate > 0 ? Float(1 / textureGate) : 0))
            let p2 = CIVector(x: CGFloat(Float(kc)), y: CGFloat(Float(1 / constants.claritySigma)), z: CGFloat(Float(clarityGate)),
                              w: CGFloat(clarityGate > 0 ? Float(1 / clarityGate) : 0))
            let p3 = CIVector(x: CGFloat(constants.midtoneWidth), y: 0, z: 0, w: 0)
            guard let detail = band.level.apply(
                extent: samples(level).rect,
                roiCallback: { index, rect in
                    switch index {
                    case 0:
                        guard let s = DetailBandSpan.indices(rect) else { return .null }
                        return DetailBandSpan.rect(x: (step * s.x.lowerBound - radius)...(step * s.x.upperBound + radius),
                                                   y: (step * s.y.lowerBound - radius)...(step * s.y.upperBound + radius))
                    case 1: return rect
                    default: return weightExtent
                    }
                },
                arguments: [plane.samplingNearest(), mean.samplingNearest(), weightImage.samplingNearest(), p0, p1, p2, p3]
            ) else { throw failed }
            details[level] = detail
        }

        // Collapse: R_top = D_top; R_ℓ = D_ℓ + EXPAND(R_{ℓ+1}).
        guard var residual = details[top] else { throw failed }
        let placeholder = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        // The coarse samples EXPAND reads for fine indices [q0, q1]: j with q = 2j + m, |m| ≤ 2 (the
        // collapse's own sample ranges, so the regions of interest stay within R_dep).
        func coarse(_ fine: ClosedRange<Int>) -> ClosedRange<Int> {
            DetailBandPyramid.ceilDiv(fine.lowerBound - 2, 2)...DetailBandPyramid.floorDiv(fine.upperBound + 2, 2)
        }
        if top > 0 {
            for level in stride(from: top - 1, through: 0, by: -1) {
                let own = samples(level), coarser = samples(level + 1)
                guard let alongX = band.expandX.apply(
                    extent: DetailBandSpan.rect(x: own.x, y: coarser.y),
                    roiCallback: { _, rect in
                        guard let s = DetailBandSpan.indices(rect) else { return .null }
                        return DetailBandSpan.rect(x: coarse(s.x), y: s.y)
                    },
                    arguments: [residual.samplingNearest()]
                ) else { throw failed }
                let detail = details[level]
                let hasDetail = detail != nil, detailExtent = detail?.extent ?? placeholder.extent
                guard let next = band.expandYAdd.apply(
                    extent: own.rect,
                    roiCallback: { index, rect in
                        if index == 1 { return hasDetail ? rect : detailExtent }
                        guard let s = DetailBandSpan.indices(rect) else { return .null }
                        return DetailBandSpan.rect(x: s.x, y: coarse(s.y))
                    },
                    arguments: [alongX.samplingNearest(), (detail ?? placeholder).samplingNearest(), NSNumber(value: hasDetail ? 1 : 0)]
                ) else { throw failed }
                residual = next
            }
        }

        // The output on the working image.
        let delta = residual
        guard let output = band.apply.apply(
            extent: extent,
            roiCallback: { index, rect in
                guard index == 1 else { return rect }
                // Working rect → frame rect: X = x − mapX, Y = mapY − y.
                return CGRect(x: rect.minX - CGFloat(mapX), y: CGFloat(mapY) - rect.maxY, width: rect.width, height: rect.height)
            },
            arguments: [image.samplingNearest(), delta.samplingNearest(), map, floorValue]
        ) else { throw failed }
        return output
    }
}
