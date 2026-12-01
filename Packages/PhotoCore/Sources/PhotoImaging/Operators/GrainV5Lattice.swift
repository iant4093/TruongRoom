import Foundation

/// ADR-144 ruling Q1 = A: grain v5's lattice is the reference's own (`grain_u.lattice_block`), reproduced exactly.
///
/// The value of octave `k` at absolute frame pixel `(x, y)` is
/// `float32(numpy.random.default_rng([seed, k, y + 2²⁰]).uniform(−1, 1, N)[x + 24])`:
/// - `default_rng(list)` = `PCG64(SeedSequence(entropy = list))` (``NumpySeedSequence``, ``NumpyPCG64``);
/// - `uniform(−1, 1)` = `−1 + 2·((next_uint64 >> 11)·2⁻⁵³)` in Float64; with `k = raw >> 11` that is exactly
///   `(k − 2⁵²)·2⁻⁵²` (|k − 2⁵²| < 2⁵³), rounded once to float32 (round to nearest even), as numpy's array cast;
/// - one stream per lattice row and octave; column `x` is draw `x + 24` of that row's stream (prefix-stable), so a band,
///   tile or region starts at its first column with ``NumpyPCG64/advance(_:)`` (jump-ahead) and never depends on how the
///   frame is cut. Columns left of −24 continue the LCG backwards (its period is 2¹²⁸); the reference never reads them.
///
/// The lattice is generated on the CPU into float32 buffers (``fill(seed:x0:width:y0:height:into:)``); it is not the
/// product's v1/v4 `SeededNoise` lattice (which version 5 never uses).
public enum GrainV5Lattice {
    /// `grain_u.RM`: column `x` is stream position `x + 24`.
    public static let columnOffset = ProcessBump2Tables.Grain.latticeMargin
    /// Row `y` seeds its stream with `y + 2²⁰`.
    public static let rowOffset = ProcessBump2Tables.Grain.rowOffset

    /// The stream of lattice row `y`, octave `octave`, positioned before draw 0 (column −24).
    public static func rowStream(seed: UInt32, octave: Int, row y: Int) -> NumpyPCG64 {
        let rowWord = y + rowOffset
        precondition(rowWord >= 0 && rowWord <= Int(UInt32.max), "grain v5 lattice row \(y) is outside the seeded range")
        return NumpyPCG64(seedSequenceEntropy: [seed, UInt32(octave), UInt32(rowWord)])
    }

    /// One lattice value (the definition; ``fillRow(seed:octave:y:x0:count:into:)`` gives the same bits for a run).
    public static func value(seed: UInt32, octave: Int, x: Int, y: Int) -> Float {
        var stream = rowStream(seed: seed, octave: octave, row: y)
        stream.advance(UInt128(truncatingIfNeeded: x + columnOffset))
        return NumpyPCG64.uniformFloat32(raw: stream.next())
    }

    /// Columns `x0 ..< x0 + count` of one lattice row: one jump to the first column, then consecutive draws.
    public static func fillRow(seed: UInt32, octave: Int, y: Int, x0: Int, count: Int, into output: UnsafeMutablePointer<Float>) {
        var stream = rowStream(seed: seed, octave: octave, row: y)
        stream.advance(UInt128(truncatingIfNeeded: x0 + columnOffset))
        for index in 0..<count { output[index] = NumpyPCG64.uniformFloat32(raw: stream.next()) }
    }

    /// Both octaves of the lattice rectangle `[x0, x0 + width) × [y0, y0 + height)` into `output`, octave-major then
    /// row-major (`output[(octave·height + row)·width + column]`), rows in parallel. Every value is independent of the
    /// rectangle (the same bits for any cut).
    public static func fill(seed: UInt32, x0: Int, width: Int, y0: Int, height: Int, into output: UnsafeMutablePointer<Float>) {
        guard width > 0, height > 0 else { return }
        let pointer = GrainV5RowPointer(output)
        DispatchQueue.concurrentPerform(iterations: 2 * height) { index in
            let octave = index / height, row = index % height
            fillRow(seed: seed, octave: octave, y: y0 + row, x0: x0, count: width, into: pointer.base + index * width)
        }
    }

    /// The rectangle as an array (tests and the Float64 reference).
    public static func block(seed: UInt32, x0: Int, width: Int, y0: Int, height: Int) -> [Float] {
        var values = [Float](repeating: 0, count: 2 * max(0, width) * max(0, height))
        values.withUnsafeMutableBufferPointer { buffer in
            if let base = buffer.baseAddress { fill(seed: seed, x0: x0, width: width, y0: y0, height: height, into: base) }
        }
        return values
    }

    /// Bytes of the float32 lattice of both octaves of a `width × height` lattice rectangle (ruling Q1's measurement).
    public static func bytes(width: Int, height: Int) -> Int { 2 * max(0, width) * max(0, height) * MemoryLayout<Float>.stride }
}

/// A raw pointer that crosses `concurrentPerform` (each iteration writes its own rows only).
struct GrainV5RowPointer<T>: @unchecked Sendable {
    let base: UnsafeMutablePointer<T>
    init(_ base: UnsafeMutablePointer<T>) { self.base = base }
}

/// numpy's `SeedSequence` (`numpy/random/bit_generator.pyx`, pool size 4, 32-bit words), for entropy given as a list of
/// non-negative integers below 2³² (each one word, no spawn key): `mix_entropy` then `generate_state`.
public enum NumpySeedSequence {
    static let initA: UInt32 = 0x43B0_D7E5
    static let multA: UInt32 = 0x931E_8875
    static let initB: UInt32 = 0x8B51_F9DD
    static let multB: UInt32 = 0x58F3_8DED
    static let mixMultL: UInt32 = 0xCA01_F9DD
    static let mixMultR: UInt32 = 0x4973_F715
    static let xshift: UInt32 = 16
    public static let poolSize = 4

    /// The mixed pool (`SeedSequence.pool`).
    public static func pool(entropy: [UInt32]) -> [UInt32] {
        var hashConst = initA
        func hashmix(_ input: UInt32) -> UInt32 {
            var value = input ^ hashConst
            hashConst = hashConst &* multA
            value = value &* hashConst
            value ^= value >> xshift
            return value
        }
        func mix(_ x: UInt32, _ y: UInt32) -> UInt32 {
            var result = (mixMultL &* x) &- (mixMultR &* y)
            result ^= result >> xshift
            return result
        }
        var mixer = [UInt32](repeating: 0, count: poolSize)
        for index in 0..<poolSize { mixer[index] = hashmix(index < entropy.count ? entropy[index] : 0) }
        for source in 0..<poolSize {
            for destination in 0..<poolSize where source != destination {
                mixer[destination] = mix(mixer[destination], hashmix(mixer[source]))
            }
        }
        if entropy.count > poolSize {
            for source in poolSize..<entropy.count {
                for destination in 0..<poolSize { mixer[destination] = mix(mixer[destination], hashmix(entropy[source])) }
            }
        }
        return mixer
    }

    /// `generate_state(words, uint32)`.
    public static func generateState(pool: [UInt32], words: Int) -> [UInt32] {
        var hashConst = initB
        var state = [UInt32](repeating: 0, count: words)
        for index in 0..<words {
            var value = pool[index % pool.count] ^ hashConst
            hashConst = hashConst &* multB
            value = value &* hashConst
            value ^= value >> xshift
            state[index] = value
        }
        return state
    }

    /// `generate_state(count, uint64)`: twice as many 32-bit words, read little-endian in pairs.
    public static func generateState64(entropy: [UInt32], count: Int) -> [UInt64] {
        let words = generateState(pool: pool(entropy: entropy), words: 2 * count)
        return (0..<count).map { UInt64(words[2 * $0]) | (UInt64(words[2 * $0 + 1]) << 32) }
    }
}

/// numpy's `PCG64` bit generator: the 128-bit LCG `state ← state·M + inc` with the XSL-RR output (not DXSM), stepped
/// before each output, seeded from a SeedSequence as numpy does (`pcg64_set_seed` → `pcg_setseq_128_srandom_r`).
public struct NumpyPCG64: Sendable, Hashable {
    /// PCG_DEFAULT_MULTIPLIER_128.
    public static let multiplier: UInt128 = 0x2360_ED05_1FC6_5DA4_4385_DF64_9FCC_F645
    public private(set) var state: UInt128
    public let increment: UInt128

    public init(state: UInt128, increment: UInt128) {
        self.state = state
        self.increment = increment
    }

    /// `PCG64(SeedSequence(entropy))`: `val = generate_state(4, uint64)`; initstate = `val[0]·2⁶⁴ + val[1]`, initseq =
    /// `val[2]·2⁶⁴ + val[3]`; `inc = initseq·2 + 1`; `state = 0`, step, `state += initstate`, step.
    public init(seedSequenceEntropy entropy: [UInt32]) {
        let words = NumpySeedSequence.generateState64(entropy: entropy, count: 4)
        let initialState = (UInt128(words[0]) << 64) | UInt128(words[1])
        let sequence = (UInt128(words[2]) << 64) | UInt128(words[3])
        increment = (sequence << 1) | 1
        state = 0
        state = state &* Self.multiplier &+ increment
        state = state &+ initialState
        state = state &* Self.multiplier &+ increment
    }

    /// `next_uint64`: step, then XSL-RR of the new state.
    public mutating func next() -> UInt64 {
        state = state &* Self.multiplier &+ increment
        let folded = UInt64(truncatingIfNeeded: state >> 64) ^ UInt64(truncatingIfNeeded: state)
        let rotation = UInt64(truncatingIfNeeded: state >> 122)
        return (folded >> rotation) | (folded << ((64 &- rotation) & 63))
    }

    /// `PCG64.advance(delta)` (`pcg_advance_lcg_128`): `delta` steps in O(log delta), modulo the period 2¹²⁸.
    public mutating func advance(_ delta: UInt128) {
        var accumulatedMultiplier: UInt128 = 1, accumulatedIncrement: UInt128 = 0
        var currentMultiplier = Self.multiplier, currentIncrement = increment
        var remaining = delta
        while remaining > 0 {
            if remaining & 1 == 1 {
                accumulatedMultiplier = accumulatedMultiplier &* currentMultiplier
                accumulatedIncrement = accumulatedIncrement &* currentMultiplier &+ currentIncrement
            }
            currentIncrement = (currentMultiplier &+ 1) &* currentIncrement
            currentMultiplier = currentMultiplier &* currentMultiplier
            remaining >>= 1
        }
        state = accumulatedMultiplier &* state &+ accumulatedIncrement
    }

    /// `float32(−1 + 2·((raw >> 11)·2⁻⁵³))`: the Float64 value is exactly `(k − 2⁵²)·2⁻⁵²`; the integer converts to Float
    /// with one rounding to nearest even and the power-of-two scale is exact.
    public static func uniformFloat32(raw: UInt64) -> Float {
        let k = Int64(raw >> 11) - (1 << 52)
        return Float(k) * 0x1p-52
    }

    /// The Float64 `uniform(−1, 1)` value (before numpy's float32 cast).
    public static func uniformDouble(raw: UInt64) -> Double {
        -1.0 + 2.0 * (Double(raw >> 11) * 0x1p-53)
    }
}
