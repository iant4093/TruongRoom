import Foundation

/// The taps of one axis of **OP-RESIZE-1**, the export path's resampler (S21 brief section 3.2):
/// Lanczos-3, `L(x) = sinc(x)·sinc(x/3)` for −3 ≤ x < 3, in linear light.
///
/// For input size `n` and output size `m`: `scale = n/m`, `fs = max(scale, 1)`, support `3·fs`,
/// `center = (i + ½)·scale`. The taps of output sample `i` are the source samples
/// `j ∈ [xmin, xmax)` with `xmin = max(0, ⌊center − support + ½⌋)`,
/// `xmax = min(n, ⌊center + support + ½⌋)` and weight `L((j − center + ½)/fs)`; taps outside the
/// image are dropped and the rest renormalized to sum 1. Weights are computed in double and
/// stored as float32. The **main lobe** is the run of taps with `|(j − center + ½)/fs| < 1`.
///
/// **Why this type exists (S09b).** The refined fit frame must be the full-resolution graph
/// output resampled exactly as an export of that size would be (ADR-063 item 1). The export
/// resampler is S21b's (`LanczosAxisPlan`, `ResampleReference`, the `trResampleLanczos3H/V`
/// kernels), which is not in this branch's base. This is the same definition, written from the
/// S21 brief, under its own name so the two branches did not collide. **Integrated (merge
/// rehearsal):** the taps now come from `LanczosAxisPlan`; the CPU streaming passes below stay
/// (the export stage runs the same definition on Metal) and a parity test pins them to
/// `ResampleReference`.
struct ViewResampleAxis: Sendable, Equatable {
    static let lobes = LanczosAxisPlan.lobes

    let inputSize: Int
    let outputSize: Int
    /// Table columns per output sample: `⌈support⌉·2 + 1`.
    let tapCount: Int
    /// Per output sample: the first source index and the number of taps.
    let first: [Int32]
    let count: [Int32]
    /// Per output sample: the first main-lobe tap (an offset into its taps) and their number.
    let mainFirst: [Int32]
    let mainCount: [Int32]
    /// `outputSize × tapCount` weights; unused columns are 0.
    let weights: [Float]

    /// The size does not change: the pass is skipped (an exact identity).
    var isIdentity: Bool { inputSize == outputSize }

    /// Rehearsal (integration of S09b with S21b): the taps are S21b's ``LanczosAxisPlan`` (one
    /// OP-RESIZE-1 definition for the export stage and the refined fit view); this type only
    /// re-shapes them for the CPU streaming passes below. S09b's own tap computation is gone; its
    /// fixture tests now pin the shared plan (parity), and `S09bViewResamplerTests` also compares
    /// the streaming resize with ``ResampleReference``.
    init(inputSize: Int, outputSize: Int) {
        self.init(LanczosAxisPlan(inputSize: inputSize, outputSize: outputSize))
    }

    init(_ plan: LanczosAxisPlan) {
        inputSize = plan.inputSize
        outputSize = plan.outputSize
        tapCount = plan.tapCount
        first = plan.bounds.map(\.x)
        count = plan.bounds.map(\.y)
        mainFirst = plan.bounds.map(\.z)
        mainCount = plan.bounds.map(\.w)
        weights = plan.weights
    }

    static func sinc(_ x: Double) -> Double { LanczosAxisPlan.sinc(x) }

    static func lanczos(_ x: Double) -> Double { LanczosAxisPlan.lanczos(x) }

    func end(_ index: Int) -> Int { Int(first[index]) + Int(count[index]) }

    /// Raw pointers to the tap tables for the inner loops (valid only inside `body`).
    struct Taps {
        let first: UnsafePointer<Int32>
        let count: UnsafePointer<Int32>
        let mainFirst: UnsafePointer<Int32>
        let mainCount: UnsafePointer<Int32>
        let weights: UnsafePointer<Float>
    }

    func withTaps<Result>(_ body: (Taps) -> Result) -> Result {
        first.withUnsafeBufferPointer { first in
            count.withUnsafeBufferPointer { count in
                mainFirst.withUnsafeBufferPointer { mainFirst in
                    mainCount.withUnsafeBufferPointer { mainCount in
                        weights.withUnsafeBufferPointer { weights in
                            body(Taps(first: first.baseAddress!, count: count.baseAddress!, mainFirst: mainFirst.baseAddress!,
                                      mainCount: mainCount.baseAddress!, weights: weights.baseAddress!))
                        }
                    }
                }
            }
        }
    }
}

/// The CPU passes of OP-RESIZE-1 on interleaved RGBA float32 rows (linear light): horizontal,
/// then vertical. Each pass accumulates in double with the float32 weights, stores float32, then
/// applies the **V1 anti-ringing** clamp the export stage uses (a sample is never below the
/// minimum of its main-lobe taps; the bright side is not clamped). Red, green and blue are
/// resampled; alpha is written as 1 (the surfaces are opaque).
///
/// Rows are independent in the horizontal pass and columns in the vertical pass, so processing
/// in bands gives the same bits as the whole frame (``ViewResampleStream`` relies on it).
enum ViewResampler {
    static let channels = 4

    /// Rows (or output rows) per `concurrentPerform` iteration: about four iterations per active
    /// core so uneven cores balance, never fewer than one row (ADR-129: both passes are parallel).
    static func chunkSize(_ rows: Int) -> Int {
        let parts = max(1, ProcessInfo.processInfo.activeProcessorCount * 4)
        return max(1, (rows + parts - 1) / parts)
    }

    /// The horizontal pass for `rows` rows: `source` is `rows × axis.inputSize × 4`, `destination`
    /// `rows × axis.outputSize × 4`. Rows are split across the cores.
    static func horizontal(
        _ source: UnsafeBufferPointer<Float>, rows: Int, axis: ViewResampleAxis, into destination: UnsafeMutableBufferPointer<Float>
    ) {
        precondition(source.count >= rows * axis.inputSize * channels && destination.count >= rows * axis.outputSize * channels,
                     "horizontal pass buffer sizes")
        guard rows > 0 else { return }
        if axis.isIdentity {
            for index in 0..<(rows * axis.inputSize * channels) { destination[index] = source[index] }
            for pixel in 0..<(rows * axis.inputSize) { destination[pixel * channels + 3] = 1 }
            return
        }
        let chunk = ViewResampler.chunkSize(rows)
        let chunks = (rows + chunk - 1) / chunk
        let input = UncheckedPointer(source.baseAddress!)
        let output = UncheckedMutablePointer(destination.baseAddress!)
        DispatchQueue.concurrentPerform(iterations: chunks) { part in
            let lower = part * chunk
            let upper = min(rows, lower + chunk)
            axis.withTaps { taps in
                for row in lower..<upper {
                    let rowIn = input.pointer + row * axis.inputSize * channels
                    let rowOut = output.pointer + row * axis.outputSize * channels
                    for x in 0..<axis.outputSize {
                        let first = Int(taps.first[x]), count = Int(taps.count[x])
                        let mainFirst = Int(taps.mainFirst[x]), mainEnd = mainFirst + Int(taps.mainCount[x])
                        let weights = taps.weights + x * axis.tapCount
                        // Red, green and blue each accumulate exactly as one channel at a time would
                        // (same taps, same order, same arithmetic); they share the loop only.
                        var (sumR, sumG, sumB) = (0.0, 0.0, 0.0)
                        var (lowR, lowG, lowB) = (Float.infinity, Float.infinity, Float.infinity)
                        var pixel = rowIn + first * channels
                        for tap in 0..<count {
                            let weight = Double(weights[tap])
                            let r = pixel[0], g = pixel[1], b = pixel[2]
                            sumR += Double(r) * weight
                            sumG += Double(g) * weight
                            sumB += Double(b) * weight
                            if tap >= mainFirst, tap < mainEnd {
                                if r < lowR { lowR = r }
                                if g < lowG { lowG = g }
                                if b < lowB { lowB = b }
                            }
                            pixel += channels
                        }
                        let out = rowOut + x * channels
                        out[0] = max(Float(sumR), lowR)
                        out[1] = max(Float(sumG), lowG)
                        out[2] = max(Float(sumB), lowB)
                        out[3] = 1
                    }
                }
            }
        }
    }

    /// One output row of the vertical pass: `rows` holds source rows `[base, base + held)`, each
    /// `width × 4` floats; the row's taps must lie inside that window.
    static func verticalRow(
        _ y: Int, axis: ViewResampleAxis, rows: UnsafeBufferPointer<Float>, base: Int, width: Int,
        into destination: UnsafeMutableBufferPointer<Float>
    ) {
        precondition(destination.count >= width * channels, "vertical row buffer size")
        let stride = width * channels
        axis.withTaps { taps in
            let first = Int(taps.first[y]), count = Int(taps.count[y])
            let mainFirst = Int(taps.mainFirst[y]), mainEnd = mainFirst + Int(taps.mainCount[y])
            precondition(first >= base && (first + count - base) * stride <= rows.count, "vertical taps inside the held rows")
            let weights = taps.weights + y * axis.tapCount
            let top = rows.baseAddress! + (first - base) * stride
            let out = destination.baseAddress!
            for x in 0..<width {
                // As in the horizontal pass: three channels, each with its own unchanged sum and minimum.
                var (sumR, sumG, sumB) = (0.0, 0.0, 0.0)
                var (lowR, lowG, lowB) = (Float.infinity, Float.infinity, Float.infinity)
                var pixel = top + x * channels
                for tap in 0..<count {
                    let weight = Double(weights[tap])
                    let r = pixel[0], g = pixel[1], b = pixel[2]
                    sumR += Double(r) * weight
                    sumG += Double(g) * weight
                    sumB += Double(b) * weight
                    if tap >= mainFirst, tap < mainEnd {
                        if r < lowR { lowR = r }
                        if g < lowG { lowG = g }
                        if b < lowB { lowB = b }
                    }
                    pixel += stride
                }
                let target = out + x * channels
                target[0] = max(Float(sumR), lowR)
                target[1] = max(Float(sumG), lowG)
                target[2] = max(Float(sumB), lowB)
                target[3] = 1
            }
        }
    }

    /// The whole operator on a whole image (the reference the banded stream must equal, and the
    /// oracle side of the unit tests): `source` is `height × width × 4`, top-down.
    static func resize(_ source: [Float], width: Int, height: Int, toWidth: Int, toHeight: Int) -> [Float] {
        var stream = ViewResampleStream(sourceWidth: width, sourceHeight: height, width: toWidth, height: toHeight)
        source.withUnsafeBufferPointer { stream.append(rows: $0, count: height) }
        return stream.output
    }
}

/// OP-RESIZE-1 fed band by band (top-down source rows), holding only the rows the vertical pass
/// still needs: a band's rows go through the horizontal pass, and every output row whose taps
/// are complete is written. The result is bit-identical to the whole-frame passes.
struct ViewResampleStream {
    let sourceWidth: Int
    let sourceHeight: Int
    let width: Int
    let height: Int
    let horizontal: ViewResampleAxis
    let vertical: ViewResampleAxis
    /// `height × width × 4`, top-down; complete when ``isComplete``.
    private(set) var output: [Float]
    /// Horizontally resampled rows `[base, base + held)`.
    private var middle: [Float] = []
    private var base = 0
    private var held = 0
    private(set) var receivedRows = 0
    private(set) var writtenRows = 0

    init(sourceWidth: Int, sourceHeight: Int, width: Int, height: Int) {
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.width = width
        self.height = height
        horizontal = ViewResampleAxis(inputSize: sourceWidth, outputSize: width)
        vertical = ViewResampleAxis(inputSize: sourceHeight, outputSize: height)
        output = [Float](repeating: 0, count: width * height * ViewResampler.channels)
    }

    var isComplete: Bool { writtenRows == height }

    /// The most rows of the horizontal intermediate held at once (for the footprint estimate).
    static func windowRows(sourceHeight: Int, height: Int, bandRows: Int) -> Int {
        ViewResampleAxis(inputSize: sourceHeight, outputSize: height).tapCount + bandRows
    }

    /// Appends the next `count` source rows (`count × sourceWidth × 4` floats, top-down).
    mutating func append(rows: UnsafeBufferPointer<Float>, count: Int) {
        precondition(receivedRows + count <= sourceHeight && rows.count >= count * sourceWidth * ViewResampler.channels,
                     "resample stream rows")
        guard count > 0 else { return }
        let stride = width * ViewResampler.channels
        let start = held * stride
        middle.append(contentsOf: [Float](repeating: 0, count: count * stride))
        let axis = horizontal
        middle.withUnsafeMutableBufferPointer { buffer in
            let slice = UnsafeMutableBufferPointer(rebasing: buffer[start..<(start + count * stride)])
            ViewResampler.horizontal(rows, rows: count, axis: axis, into: slice)
        }
        held += count
        receivedRows += count

        // Every output row whose last tap has arrived: rows [writtenRows, ready). ADR-129: they are
        // computed in parallel, each output row by one iteration straight into its own slice of the
        // output (each row's arithmetic is unchanged, so the bits are the same as one row at a time).
        // Only locals are captured: `output` is moved out of `self` while the rows are written.
        var ready = writtenRows
        while ready < height, vertical.end(ready) <= receivedRows { ready += 1 }
        if ready > writtenRows {
            let firstRow = writtenRows
            let rowCount = ready - writtenRows
            var result: [Float] = []
            swap(&result, &output)
            if vertical.isIdentity {
                let from = (firstRow - base) * stride
                result.withUnsafeMutableBufferPointer { out in
                    middle.withUnsafeBufferPointer { rows in
                        out.baseAddress!.advanced(by: firstRow * stride)
                            .update(from: rows.baseAddress!.advanced(by: from), count: rowCount * stride)
                    }
                }
            } else {
                let window = base
                let axis = vertical
                let outputWidth = width
                let heldCount = held * stride
                let chunk = ViewResampler.chunkSize(rowCount)
                middle.withUnsafeBufferPointer { rows in
                    result.withUnsafeMutableBufferPointer { out in
                        let input = UncheckedPointer(rows.baseAddress!)
                        let destination = UncheckedMutablePointer(out.baseAddress!)
                        DispatchQueue.concurrentPerform(iterations: (rowCount + chunk - 1) / chunk) { part in
                            let source = UnsafeBufferPointer(start: input.pointer, count: heldCount)
                            for y in (firstRow + part * chunk)..<min(firstRow + rowCount, firstRow + (part + 1) * chunk) {
                                let target = UnsafeMutableBufferPointer(start: destination.pointer + y * stride, count: stride)
                                ViewResampler.verticalRow(y, axis: axis, rows: source, base: window, width: outputWidth, into: target)
                            }
                        }
                    }
                }
            }
            swap(&result, &output)
            writtenRows = ready
        }
        // Rows no later output row reads are dropped.
        let needed = writtenRows < height ? (vertical.isIdentity ? writtenRows : Int(vertical.first[writtenRows])) : receivedRows
        let drop = min(held, max(0, needed - base))
        if drop > 0 {
            middle.removeFirst(drop * stride)
            base += drop
            held -= drop
        }
    }
}

/// Moves a pointer into `concurrentPerform`'s closure: every chunk reads the shared source and
/// writes its own rows of the destination, so no two chunks touch the same memory.
struct UncheckedPointer: @unchecked Sendable {
    let pointer: UnsafePointer<Float>
    init(_ pointer: UnsafePointer<Float>) { self.pointer = pointer }
}

struct UncheckedMutablePointer: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<Float>
    init(_ pointer: UnsafeMutablePointer<Float>) { self.pointer = pointer }
}
