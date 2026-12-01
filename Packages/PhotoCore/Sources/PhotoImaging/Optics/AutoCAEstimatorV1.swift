import Foundation
import PhotoDomain

// ADR-131: this is the **frozen** OP-CA-AUTO-1 v1 estimator. It renders the photos whose recipes recorded
// `caAuto` version 1 and are still pending (ADR-100.1: their render is kept until Update to Current Process);
// nothing here may change (a change would alter those renders). The current estimator is v2, ``AutoCAEstimator``.
// The tile, shift and fit types below are shared with v2.
//
// S17c: OP-CA-AUTO-1 v1 — the estimator of automatic lateral chromatic aberration (S17 brief
// section 6; document 29 OP-CA-AUTO-1 with C17-8). Pure CPU work on linear RGB tiles of the
// provider surface (before any TruongRoom correction), Float64 accumulation, a fixed order of
// operations: the same tiles give the same numbers, bit for bit, on every run.
//
// **EXPERIMENT REQUIRED: E-CA has not run.** Every constant below is a *(tune)* candidate behind
// the one type ``AutoCAConstantsV1``; E-CA (Evidence/2026-10-03-S17c/phase2-measurements.md, with
// the brief's predeclared gates) decides the arm and may retune the constants (which bumps
// ``AutoCAConstantsV1/version`` and so every cache key). Nothing here is qualified.
//
// Steps (brief section 6, "Estimation"):
// 1. per tile, the pixels whose |∇G| is in the top 10 % of the tile and whose gradient lies within
//    30° of the radial direction r̂ (about the image centre M);
// 2. per channel c ∈ {R, B}, Gauss-Newton on one radial shift δ (±4 source px) minimizing
//    Σ w (C̃(x + δ r̂) − G̃(x))², C̃ and G̃ tile-normalized (zero mean, unit variance), so white
//    balance and exposure do not matter; w = |∇G̃|;
// 3. a weighted fit δ(ρ) = h ρ (c1 + c3 ρ²) over the confident tiles with Huber IRLS (3 iterations,
//    k = 1.345·MAD as the brief writes it);
// 4. accept with ≥ 12 confident tiles, residual RMS ≤ 0.3 px and |c1|, |c3| ≤ 0.002; otherwise
//    `skipped:lowEdges`, `rejected:bounds` or `rejected:residual`, with no correction.
//
// Interpretation choices recorded for E-CA (the brief leaves them open): ρ_t of a tile is the
// w-weighted mean ρ of its selected pixels; a tile is confident when it has enough selected pixels,
// its Gauss-Newton curvature Σ w J² / Σ w is large enough, the shift did not reach the ±4 px bound
// and the aligned residual is small; the fit's tile weights start at 1; the residual RMS is the
// Huber-weighted RMS of the last iteration; MAD has no 1.4826 factor.

/// The candidate constants of OP-CA-AUTO-1 v1 (*tune*: E-CA decides). One value type, so a test or
/// the E-CA lab harness can vary them without touching the algorithm.
public struct AutoCAConstantsV1: Sendable, Hashable {
    /// The constants version of v1 estimates (part of their cache key, `1.1`). Frozen.
    public static let version = 1
    public static let current = AutoCAConstantsV1()

    /// Keep pixels whose |∇G| is at or above this quantile of the tile (top 10 %).
    public var gradientQuantile = 0.90
    /// The gradient must lie within this angle of the radial direction (degrees).
    public var maxAngleDegrees = 30.0
    /// The radial shift is searched within ± this many full-resolution source pixels.
    public var maxShift = 4.0
    public var gaussNewtonIterations = 16
    /// Stop when a step is below this (full-resolution px).
    public var convergence = 1e-4
    /// A tile needs at least this many selected pixels.
    public var minimumEdgePixels = 40
    /// A tile needs Σ w J² / Σ w at least this (normalized units per tile px²).
    public var minimumCurvature = 0.02
    /// A tile's aligned residual √(Σ w e² / Σ w) must stay at or below this (normalized units).
    public var maximumAlignedResidual = 0.9
    public var huberIterations = 3
    public var huberK = 1.345
    public var minimumConfidentTiles = 12
    /// Accept when the fit's residual RMS is at or below this (source px).
    public var maximumResidualRMS = 0.3
    public var coefficientBound = AutoCABounds.coefficient
    /// An accepted estimate whose largest shift (over ρ ∈ [0, 1]) is below this for both channels is
    /// stored as 0 (brief section 6, Tier B note: "if CA is already removed, the estimate is ≈ 0 and is
    /// skipped"): the photo renders no lateral-CA pass at all (source px).
    public var negligibleCornerShift = 0.05

    // Arm B (ring tiles).
    public var ringRadii: [Double] = [0.45, 0.65, 0.85]
    public var tilesPerRing = 16
    /// The core of a tile (source px); a margin is added on every side for the shift and taps.
    public var tileSize = 192
    public var tileMargin = 8

    // Arm A (fit scale).
    public var fitLongEdge = 2048
    public var fitTileSize = 96
    public var fitTileMargin = 4
    /// Arm A skips tiles nearer the centre than this ρ (no lateral CA there to measure).
    public var fitMinimumRho = 0.3

    public init() {}
}

/// One rectangle to read (source pixels for arm B, analysis pixels for arm A): the whole tile with
/// its margin, and its core.
public struct AutoCATileRect: Sendable, Hashable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public let margin: Int

    public init(x: Int, y: Int, width: Int, height: Int, margin: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.margin = margin
    }
}

/// One tile's linear RGB (planar, row-major from the top-left) and where it sits in the oriented
/// full-resolution source S: pixel (i, j) has its centre at
/// `(originX + (i + 0.5)·scaleX, originY + (j + 0.5)·scaleY)`.
public struct AutoCATile: Sendable {
    public let width: Int
    public let height: Int
    public let red: [Float]
    public let green: [Float]
    public let blue: [Float]
    public let originX: Double
    public let originY: Double
    public let scaleX: Double
    public let scaleY: Double
    /// The margin (tile px) around the core whose pixels are measured.
    public let margin: Int

    public init(width: Int, height: Int, red: [Float], green: [Float], blue: [Float], originX: Double, originY: Double, scaleX: Double = 1,
                scaleY: Double = 1, margin: Int) {
        precondition(width > 0 && height > 0 && red.count == width * height && green.count == red.count && blue.count == red.count,
                     "an auto-CA tile needs three planes of width × height")
        self.width = width
        self.height = height
        self.red = red
        self.green = green
        self.blue = blue
        self.originX = originX
        self.originY = originY
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.margin = margin
    }

    /// The tile cut from interleaved RGBA (or RGB) samples of a top-down image.
    public static func cut(
        _ rect: AutoCATileRect, from samples: UnsafeBufferPointer<Float>, imageWidth: Int, channels: Int, scaleX: Double = 1, scaleY: Double = 1
    ) -> AutoCATile {
        let count = rect.width * rect.height
        var red = [Float](repeating: 0, count: count), green = red, blue = red
        for row in 0..<rect.height {
            for column in 0..<rect.width {
                let source = ((rect.y + row) * imageWidth + rect.x + column) * channels
                let index = row * rect.width + column
                red[index] = samples[source]
                green[index] = samples[source + 1]
                blue[index] = samples[source + 2]
            }
        }
        return AutoCATile(width: rect.width, height: rect.height, red: red, green: green, blue: blue, originX: Double(rect.x) * scaleX,
                          originY: Double(rect.y) * scaleY, scaleX: scaleX, scaleY: scaleY, margin: rect.margin)
    }
}

/// One channel's radial shift in one tile.
public struct AutoCATileShift: Sendable, Hashable {
    /// δ in full-resolution source px (positive: the channel lies farther from the centre).
    public let shift: Double
    /// The w-weighted mean ρ of the selected pixels.
    public let rho: Double
    public let selectedPixels: Int
    public let curvature: Double
    public let alignedResidual: Double
    public let confident: Bool
}

/// One channel's fit over the tiles.
public struct AutoCAChannelFit: Sendable, Hashable {
    public let c1: Double
    public let c3: Double
    public let confidentTiles: Int
    public let residualRMS: Double
    public let status: CAAutoStatus
}

public enum AutoCAEstimatorV1 {
    // MARK: Tile layouts

    /// Arm B: `tilesPerRing` tiles on each ring ρ ∈ ``AutoCAConstantsV1/ringRadii`` about the image
    /// centre (successive rings staggered by half a step), each `tileSize²` plus the margin,
    /// clamped inside the frame. Deterministic; empty when the frame is smaller than one tile.
    public static func ringTileRects(sourceWidth: Int, sourceHeight: Int, constants: AutoCAConstantsV1 = .current) -> [AutoCATileRect] {
        let side = constants.tileSize + 2 * constants.tileMargin
        guard sourceWidth >= side, sourceHeight >= side, constants.tilesPerRing > 0 else { return [] }
        let w = Double(sourceWidth), h = Double(sourceHeight)
        let half = (w * w + h * h).squareRoot() / 2
        var rects: [AutoCATileRect] = []
        for (ring, rho) in constants.ringRadii.enumerated() {
            for k in 0..<constants.tilesPerRing {
                let angle = 2 * Double.pi * (Double(k) + (ring % 2 == 0 ? 0 : 0.5)) / Double(constants.tilesPerRing)
                let cx = w / 2 + rho * half * cos(angle), cy = h / 2 + rho * half * sin(angle)
                let x = min(max(Int((cx - Double(side) / 2).rounded(.toNearestOrAwayFromZero)), 0), sourceWidth - side)
                let y = min(max(Int((cy - Double(side) / 2).rounded(.toNearestOrAwayFromZero)), 0), sourceHeight - side)
                rects.append(AutoCATileRect(x: x, y: y, width: side, height: side, margin: constants.tileMargin))
            }
        }
        return rects
    }

    /// Arm A: the analysis size of a fit surface (long edge ≤ `fitLongEdge`, the short edge rounded).
    public static func fitAnalysisSize(width: Int, height: Int, constants: AutoCAConstantsV1 = .current) -> (width: Int, height: Int) {
        let long = max(width, height), short = min(width, height)
        let target = min(constants.fitLongEdge, long)
        let other = max(1, Int((Double(short) * Double(target) / Double(long)).rounded(.toNearestOrAwayFromZero)))
        return width >= height ? (target, other) : (other, target)
    }

    /// Arm A: a regular grid of `fitTileSize²` cores (plus the margin) over the analysis image,
    /// without the tiles whose centre is nearer than `fitMinimumRho`.
    public static func fitTileRects(analysisWidth: Int, analysisHeight: Int, constants: AutoCAConstantsV1 = .current) -> [AutoCATileRect] {
        let side = constants.fitTileSize + 2 * constants.fitTileMargin
        guard analysisWidth >= side, analysisHeight >= side else { return [] }
        let w = Double(analysisWidth), h = Double(analysisHeight)
        let half = (w * w + h * h).squareRoot() / 2
        var rects: [AutoCATileRect] = []
        var y = 0
        while y + side <= analysisHeight {
            var x = 0
            while x + side <= analysisWidth {
                let cx = Double(x) + Double(side) / 2, cy = Double(y) + Double(side) / 2
                let rho = ((cx - w / 2) * (cx - w / 2) + (cy - h / 2) * (cy - h / 2)).squareRoot() / half
                if rho >= constants.fitMinimumRho {
                    rects.append(AutoCATileRect(x: x, y: y, width: side, height: side, margin: constants.fitTileMargin))
                }
                x += constants.fitTileSize
            }
            y += constants.fitTileSize
        }
        return rects
    }

    /// Area-weighted downsampling of interleaved samples to `size` (Float64 accumulation, the
    /// ToneAnalysis rule), RGB out (three Float per pixel).
    public static func downsample(
        _ samples: UnsafeBufferPointer<Float>, width: Int, height: Int, channels: Int, to size: (width: Int, height: Int)
    ) -> [Float] {
        let sx = Double(width) / Double(size.width), sy = Double(height) / Double(size.height)
        func span(_ from: Double, _ to: Double, _ limit: Int) -> (first: Int, weights: [Double]) {
            let first = min(limit - 1, max(0, Int(from.rounded(.down))))
            let last = min(limit - 1, max(first, Int((to - 1e-9).rounded(.down))))
            return (first, (first...last).map { max(0, min(to, Double($0 + 1)) - max(from, Double($0))) })
        }
        let columns = (0..<size.width).map { span(Double($0) * sx, Double($0 + 1) * sx, width) }
        var out = [Float](repeating: 0, count: size.width * size.height * 3)
        for j in 0..<size.height {
            let rows = span(Double(j) * sy, Double(j + 1) * sy, height)
            for i in 0..<size.width {
                var sum = (0.0, 0.0, 0.0), area = 0.0
                for (dy, wy) in rows.weights.enumerated() {
                    let base = (rows.first + dy) * width
                    for (dx, wx) in columns[i].weights.enumerated() {
                        let weight = wy * wx, index = (base + columns[i].first + dx) * channels
                        sum.0 += weight * Double(samples[index])
                        sum.1 += weight * Double(samples[index + 1])
                        sum.2 += weight * Double(samples[index + 2])
                        area += weight
                    }
                }
                let pixel = (j * size.width + i) * 3
                out[pixel] = Float(sum.0 / area)
                out[pixel + 1] = Float(sum.1 / area)
                out[pixel + 2] = Float(sum.2 / area)
            }
        }
        return out
    }

    // MARK: The estimate

    /// The estimate of these tiles of a `sourceWidth × sourceHeight` oriented source. Throws only
    /// `cancelled` (checked between tiles).
    public static func estimate(
        tiles: [AutoCATile], sourceWidth: Int, sourceHeight: Int, constants: AutoCAConstantsV1 = .current,
        isCancelled: () -> Bool = { false }
    ) throws(PhotoError) -> (resolution: CAAutoResolution, fits: [AutoCAChannelFit]) {
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        let center = (x: w / 2, y: h / 2)
        let half = (w * w + h * h).squareRoot() / 2
        var redShifts: [AutoCATileShift] = [], blueShifts: [AutoCATileShift] = []
        for tile in tiles {
            if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "the chromatic aberration estimate was cancelled") }
            let selection = select(tile, center: center, halfDiagonal: half, constants: constants)
            if let shift = channelShift(tile, channel: tile.red, selection: selection, constants: constants) { redShifts.append(shift) }
            if let shift = channelShift(tile, channel: tile.blue, selection: selection, constants: constants) { blueShifts.append(shift) }
        }
        let red = fit(redShifts.filter(\.confident), halfDiagonal: half, constants: constants)
        let blue = fit(blueShifts.filter(\.confident), halfDiagonal: half, constants: constants)
        return (combine(red, blue, halfDiagonal: half, constants: constants), [red, blue])
    }

    /// Both channels must be accepted; otherwise the first failing reason in the order
    /// skipped:lowEdges, rejected:bounds, rejected:residual. An accepted estimate whose corner shifts
    /// are both negligible is stored as 0 (nothing to remove).
    static func combine(_ red: AutoCAChannelFit, _ blue: AutoCAChannelFit, halfDiagonal h: Double = 1,
                        constants: AutoCAConstantsV1 = .current) -> CAAutoResolution {
        if red.status == .estimated, blue.status == .estimated {
            let negligible = maximumShift(red, halfDiagonal: h) < constants.negligibleCornerShift
                && maximumShift(blue, halfDiagonal: h) < constants.negligibleCornerShift
            if negligible, let zero = try? CAAutoResolution(status: .estimated, version: 1) { return zero }
            if let resolution = try? CAAutoResolution(status: .estimated, c1R: red.c1, c3R: red.c3, c1B: blue.c1, c3B: blue.c3, version: 1) {
                return resolution
            }
        }
        for status in [CAAutoStatus.skippedLowEdges, .rejectedBounds, .rejectedResidual] where red.status == status || blue.status == status {
            return .notApplied(status, version: 1)
        }
        return .notApplied(.skippedLowEdges, version: 1)
    }

    /// The pixels of a tile's core that carry radial edge information, and the normalized green.
    struct Selection {
        var indices: [Int] = []
        var weights: [Double] = []
        /// r̂ in tile pixel units (x, y).
        var directions: [(x: Double, y: Double)] = []
        var rhos: [Double] = []
        var green: [Double] = []
    }

    /// Step 1: tile-normalized green, |∇G̃| (central differences), the top-quantile pixels whose
    /// gradient is within the angle of r̂.
    static func select(_ tile: AutoCATile, center: (x: Double, y: Double), halfDiagonal: Double, constants: AutoCAConstantsV1) -> Selection {
        var selection = Selection()
        guard let green = normalized(tile.green, tile: tile) else { return selection }
        selection.green = green
        let m = max(1, tile.margin)
        guard tile.width > 2 * m, tile.height > 2 * m else { return selection }
        var candidates: [(index: Int, magnitude: Double, gx: Double, gy: Double)] = []
        candidates.reserveCapacity((tile.width - 2 * m) * (tile.height - 2 * m))
        for j in m..<(tile.height - m) {
            for i in m..<(tile.width - m) {
                let index = j * tile.width + i
                let gx = (green[index + 1] - green[index - 1]) / 2
                let gy = (green[index + tile.width] - green[index - tile.width]) / 2
                candidates.append((index, (gx * gx + gy * gy).squareRoot(), gx, gy))
            }
        }
        guard !candidates.isEmpty else { return selection }
        let sorted = candidates.map(\.magnitude).sorted()
        let position = min(sorted.count - 1, max(0, Int((constants.gradientQuantile * Double(sorted.count)).rounded(.down))))
        let threshold = sorted[position]
        let cosine = cos(constants.maxAngleDegrees * Double.pi / 180)
        for candidate in candidates where candidate.magnitude >= threshold && candidate.magnitude > 1e-9 {
            let i = candidate.index % tile.width, j = candidate.index / tile.width
            // Radial direction in S, carried to tile pixels (anisotropic scale for arm A).
            let px = tile.originX + (Double(i) + 0.5) * tile.scaleX, py = tile.originY + (Double(j) + 0.5) * tile.scaleY
            let dx = px - center.x, dy = py - center.y
            let radius = (dx * dx + dy * dy).squareRoot()
            guard radius >= 1 else { continue }
            var tx = dx / radius / tile.scaleX, ty = dy / radius / tile.scaleY
            let length = (tx * tx + ty * ty).squareRoot()
            tx /= length
            ty /= length
            let alignment = abs(candidate.gx * tx + candidate.gy * ty) / candidate.magnitude
            guard alignment >= cosine else { continue }
            selection.indices.append(candidate.index)
            selection.weights.append(candidate.magnitude)
            selection.directions.append((tx, ty))
            selection.rhos.append(radius / halfDiagonal)
        }
        return selection
    }

    /// Zero mean, unit variance over the tile's core (nil for a flat core).
    static func normalized(_ plane: [Float], tile: AutoCATile) -> [Double]? {
        let m = max(0, tile.margin)
        var sum = 0.0, squares = 0.0, count = 0.0
        for j in m..<max(m, tile.height - m) {
            for i in m..<max(m, tile.width - m) {
                let value = Double(plane[j * tile.width + i])
                sum += value
                squares += value * value
                count += 1
            }
        }
        guard count > 1 else { return nil }
        let mean = sum / count
        let variance = squares / count - mean * mean
        guard variance > 1e-12, variance.isFinite else { return nil }
        let scale = 1 / variance.squareRoot()
        return plane.map { (Double($0) - mean) * scale }
    }

    /// Bilinear sample of a plane at continuous index coordinates (pixel i at x = i), clamped.
    @inline(__always)
    static func bilinear(_ plane: [Double], width: Int, height: Int, x: Double, y: Double) -> Double {
        let cx = min(max(x, 0), Double(width - 1)), cy = min(max(y, 0), Double(height - 1))
        let x0 = min(Int(cx.rounded(.down)), width - 2), y0 = min(Int(cy.rounded(.down)), height - 2)
        let fx = cx - Double(x0), fy = cy - Double(y0)
        let a = plane[y0 * width + x0], b = plane[y0 * width + x0 + 1]
        let c = plane[(y0 + 1) * width + x0], d = plane[(y0 + 1) * width + x0 + 1]
        return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
    }

    /// Step 2: Gauss-Newton on one radial shift for one channel.
    static func channelShift(_ tile: AutoCATile, channel: [Float], selection: Selection, constants: AutoCAConstantsV1) -> AutoCATileShift? {
        guard selection.indices.count >= 1, tile.width >= 2, tile.height >= 2, let plane = normalized(channel, tile: tile) else { return nil }
        // The shift is searched in tile px along r̂ (tile units); its source length is δ·|r̂ ⊙ scale|.
        let tileScale = (tile.scaleX + tile.scaleY) / 2
        let bound = constants.maxShift / tileScale
        var delta = 0.0
        var curvature = 0.0, residual = 0.0, weightSum = 0.0
        var converged = false
        for _ in 0..<max(1, constants.gaussNewtonIterations) {
            var hessian = 0.0, gradient = 0.0, sse = 0.0
            weightSum = 0
            for (k, index) in selection.indices.enumerated() {
                let i = Double(index % tile.width), j = Double(index / tile.width)
                let direction = selection.directions[k]
                let x = i + delta * direction.x, y = j + delta * direction.y
                let value = bilinear(plane, width: tile.width, height: tile.height, x: x, y: y)
                // d/dδ of the bilinear interpolant along r̂ (central difference over ±0.5 px).
                let ahead = bilinear(plane, width: tile.width, height: tile.height, x: x + 0.5 * direction.x, y: y + 0.5 * direction.y)
                let behind = bilinear(plane, width: tile.width, height: tile.height, x: x - 0.5 * direction.x, y: y - 0.5 * direction.y)
                let jacobian = ahead - behind
                let error = value - selection.green[index]
                let weight = selection.weights[k]
                hessian += weight * jacobian * jacobian
                gradient += weight * jacobian * error
                sse += weight * error * error
                weightSum += weight
            }
            curvature = weightSum > 0 ? hessian / weightSum : 0
            residual = weightSum > 0 ? (sse / weightSum).squareRoot() : .infinity
            guard hessian > 1e-12 else { break }
            let step = -gradient / hessian
            let next = min(max(delta + step, -bound), bound)
            let moved = abs(next - delta)
            delta = next
            if moved * tileScale < constants.convergence {
                converged = true
                break
            }
        }
        // The residual at the final shift.
        var sse = 0.0
        weightSum = 0
        for (k, index) in selection.indices.enumerated() {
            let i = Double(index % tile.width), j = Double(index / tile.width)
            let direction = selection.directions[k]
            let value = bilinear(plane, width: tile.width, height: tile.height, x: i + delta * direction.x, y: j + delta * direction.y)
            let error = value - selection.green[index]
            sse += selection.weights[k] * error * error
            weightSum += selection.weights[k]
        }
        residual = weightSum > 0 ? (sse / weightSum).squareRoot() : .infinity
        var rho = 0.0
        for (k, weight) in selection.weights.enumerated() { rho += weight * selection.rhos[k] }
        rho = weightSum > 0 ? rho / weightSum : 0
        let pinned = abs(delta) >= bound * (1 - 1e-6)
        let confident = selection.indices.count >= constants.minimumEdgePixels && curvature >= constants.minimumCurvature && !pinned
            && residual <= constants.maximumAlignedResidual && (converged || constants.gaussNewtonIterations <= 1)
        return AutoCATileShift(shift: delta * tileScale, rho: rho, selectedPixels: selection.indices.count, curvature: curvature,
                               alignedResidual: residual, confident: confident)
    }

    /// Step 3 and 4 for one channel: δ(ρ) = h ρ (c1 + c3 ρ²), weighted least squares with Huber IRLS.
    public static func fit(_ shifts: [AutoCATileShift], halfDiagonal h: Double, constants: AutoCAConstantsV1 = .current) -> AutoCAChannelFit {
        guard shifts.count >= constants.minimumConfidentTiles else {
            return AutoCAChannelFit(c1: 0, c3: 0, confidentTiles: shifts.count, residualRMS: 0, status: .skippedLowEdges)
        }
        var weights = [Double](repeating: 1, count: shifts.count)
        var c1 = 0.0, c3 = 0.0
        func solve() -> Bool {
            var saa = 0.0, sab = 0.0, sbb = 0.0, say = 0.0, sby = 0.0
            for (index, shift) in shifts.enumerated() {
                let a = h * shift.rho, b = h * shift.rho * shift.rho * shift.rho, w = weights[index]
                saa += w * a * a
                sab += w * a * b
                sbb += w * b * b
                say += w * a * shift.shift
                sby += w * b * shift.shift
            }
            let determinant = saa * sbb - sab * sab
            guard abs(determinant) > 1e-12 * max(1, saa * sbb) else { return false }
            c1 = (say * sbb - sby * sab) / determinant
            c3 = (saa * sby - sab * say) / determinant
            return true
        }
        guard solve() else { return AutoCAChannelFit(c1: 0, c3: 0, confidentTiles: shifts.count, residualRMS: 0, status: .skippedLowEdges) }
        for _ in 0..<constants.huberIterations {
            let residuals = shifts.map { $0.shift - h * $0.rho * (c1 + c3 * $0.rho * $0.rho) }
            let center = median(residuals)
            let mad = median(residuals.map { abs($0 - center) })
            let k = constants.huberK * mad
            weights = residuals.map { r in k > 0 && abs(r) > k ? k / abs(r) : 1 }
            guard solve() else { break }
        }
        var sse = 0.0, sw = 0.0
        for (index, shift) in shifts.enumerated() {
            let r = shift.shift - h * shift.rho * (c1 + c3 * shift.rho * shift.rho)
            sse += weights[index] * r * r
            sw += weights[index]
        }
        let rms = sw > 0 ? (sse / sw).squareRoot() : 0
        let status: CAAutoStatus
        if !(c1.isFinite && c3.isFinite) || abs(c1) > constants.coefficientBound || abs(c3) > constants.coefficientBound {
            status = .rejectedBounds
        } else if rms > constants.maximumResidualRMS {
            status = .rejectedResidual
        } else {
            status = .estimated
        }
        return AutoCAChannelFit(c1: c1, c3: c3, confidentTiles: shifts.count, residualRMS: rms, status: status)
    }

    /// max over ρ ∈ [0, 1] of |h ρ (c1 + c3 ρ²)| (101 samples).
    static func maximumShift(_ fit: AutoCAChannelFit, halfDiagonal h: Double) -> Double {
        (0...100).map { index -> Double in
            let rho = Double(index) / 100
            return abs(h * rho * (fit.c1 + fit.c3 * rho * rho))
        }.max() ?? 0
    }

    /// The median (the mean of the two middle values of an even count).
    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }
}
