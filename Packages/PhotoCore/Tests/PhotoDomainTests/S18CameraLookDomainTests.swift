import Foundation
import PhotoDomain
import Testing

/// The Python reference's evaluations of the committed synthetic looks
/// (`Tests/Fixtures/camera-looks/expected.json`, written by `Tests/IndependentVerifier/s18_look.py`:
/// Float64 with Float32 tables, from the operator sheet, independently of this code).
struct S18LookExpectations: Decodable {
    struct Sample: Decodable {
        let `in`: [Double]
        let encoded: [Double]
        let out: [Double]
    }

    struct Valid: Decodable {
        let sha256: String
        let id: String
        let version: Int
        let toneMode: String
        let residualSize: Int
        let minimumFoldRatio: Double
        let samples: [Sample]
    }

    let valid: [String: Valid]
    let hostile: [String: String]

    static func load(filePath: String = #filePath) throws -> S18LookExpectations {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/camera-looks/expected.json")
        return try JSONDecoder().decode(S18LookExpectations.self, from: Data(contentsOf: url))
    }
}

/// The synthetic looks of operator sheet section 4, built here from their formulas (this target
/// cannot import PhotoParsers; the reader's own agreement with the files is `S18CameraLookFileTests`).
enum S18SyntheticLooks {
    static let matrix: [Double] = [1.10, -0.06, -0.04, -0.05, 1.08, -0.03, -0.02, -0.08, 1.10]
    static let identityMatrix: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

    static func tone(identity: Bool = false) -> [Float] {
        (0..<CameraLookTables.toneSamples).map { index in
            let e = Double(index) / Double(CameraLookTables.toneSamples - 1)
            if index == 0 { return 0 }
            if index == CameraLookTables.toneSamples - 1 { return 1 }
            return Float(identity ? e : e + 0.25 * e * (1 - e) * (e - 0.5))
        }
    }

    /// R(t) = 0.2·(t − μ)·4μ(1 − μ), exactly 0 on the diagonal.
    static func residual(_ n: Int, scale: Double = 1) -> [Float] {
        var values: [Float] = []
        values.reserveCapacity(n * n * n * 3)
        for r in 0..<n {
            for g in 0..<n {
                for b in 0..<n {
                    let t = [Double(r), Double(g), Double(b)].map { $0 / Double(n - 1) }
                    if r == g, g == b {
                        values += [0, 0, 0]
                        continue
                    }
                    let mu = (t[0] + t[1] + t[2]) / 3
                    values += t.map { Float(scale * 0.2 * ($0 - mu) * 4 * mu * (1 - mu)) }
                }
            }
        }
        return values
    }

    static func lookA(_ n: Int = 17, mode: CameraLookTables.ToneMode = .perChannel) throws -> CameraLookTables {
        try CameraLookTables(matrix: matrix, toneMode: mode, tone: tone(), residualSize: n, residual: residual(n))
    }

    static func identity(_ n: Int = 9) throws -> CameraLookTables {
        try CameraLookTables(matrix: identityMatrix, toneMode: .perChannel, tone: tone(identity: true), residualSize: n,
                             residual: [Float](repeating: 0, count: n * n * n * 3))
    }

    static func reference(_ id: String = "test.synthetic.a", version: Int = 1, byte: UInt8 = 0xA1) throws -> CameraLookReference {
        try CameraLookReference(id: id, version: version, sha256: SHA256Digest(bytes: [UInt8](repeating: byte, count: 32)))
    }

    static func descriptor(_ id: String = "test.synthetic.a", version: Int = 1, byte: UInt8 = 0xA1, name: String = "Faithful (matched)",
                           make: String = "Canon", model: String = "Canon EOS R7", decoders: [String] = ["8"], evidence: String? = nil,
                           status: CameraLookQualificationStatus = .unqualified, isTest: Bool = false) throws -> CameraLookDescriptor {
        CameraLookDescriptor(
            reference: try reference(id, version: version, byte: byte), displayName: name, style: "Faithful", make: make, model: model,
            providerID: "apple.cirawfilter", decoderVersions: decoders, source: .projectMade, license: "MIT", qualification: status,
            evidence: evidence, fittedOSBuild: "none", isTestLook: isTest
        )
    }

    /// A deterministic generator for the property tests (fixed seed; SplitMix64).
    struct Generator {
        var state: UInt64

        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return Double(z >> 11) / Double(1 << 53)
        }
    }
}

@Suite("S18a: OP-LOOK-1 v1 CPU reference (operator sheet sections 1 and 4)")
struct S18CameraLookReferenceTests {
    static let ulp = Double(Float.ulpOfOne)

    @Test("T-LK-1: TEST-LOOK-A and -B equal the independent Python reference within 1e-6 linear, and the sheet's indicative outputs")
    func fixtures() throws {
        let expected = try S18LookExpectations.load()
        let cases: [(String, CameraLookTables)] = [
            ("test.synthetic.a/1.trlook.json", try S18SyntheticLooks.lookA(17)),
            ("test.synthetic.b/1.trlook.json", try S18SyntheticLooks.lookA(17, mode: .luminance)),
            ("test.synthetic.a/2.trlook.json", try S18SyntheticLooks.lookA(9)),
            ("test.synthetic.identity/1.trlook.json", try S18SyntheticLooks.identity(9)),
        ]
        for (name, tables) in cases {
            let look = try #require(expected.valid[name], "\(name)")
            #expect(look.samples.count >= 15)
            for sample in look.samples {
                let pixel = (sample.in[0], sample.in[1], sample.in[2])
                let out = CameraLookEvaluator.apply(pixel, tables: tables)
                let encoded = CameraLookEvaluator.encoded(pixel, tables: tables)
                for (got, want) in zip([out.0, out.1, out.2], sample.out) { #expect(abs(got - want) <= 1e-6, "\(name) \(sample.in): \(got) vs \(want)") }
                for (got, want) in zip([encoded.0, encoded.1, encoded.2], sample.encoded) { #expect(abs(got - want) <= 1e-5, "\(name) encoded") }
            }
        }
        // The sheet's own indicative outputs for TEST-LOOK-A (section 4), recomputed above by two implementations.
        let sheet: [([Double], [Double])] = [
            ([0.18, 0.18, 0.18], [0.177997941, 0.177997941, 0.177997941]), ([0.45, 0.30, 0.22], [0.520393736, 0.296650249, 0.190535956]),
            ([0.60, 0.05, 0.03], [0.846035918, 0.011934496, 0.007353220]), ([0.03, 0.06, 0.40], [0.005566194, 0.039425693, 0.545211634]),
            ([-0.02, 0.50, 1.30], [-0.112772956, 0.571018118, 1.624795069]),
        ]
        let a = try S18SyntheticLooks.lookA(17)
        for (input, want) in sheet {
            let out = CameraLookEvaluator.apply((input[0], input[1], input[2]), tables: a)
            for (got, expectedValue) in zip([out.0, out.1, out.2], want) { #expect(abs(got - expectedValue) <= 1e-6, "\(input)") }
        }
    }

    @Test("T-LK-2: a neutral ramp from -0.1 to 1.4 in 3,001 steps stays neutral within 2 Float32 ulp through both looks")
    func neutralRamp() throws {
        for tables in [try S18SyntheticLooks.lookA(17), try S18SyntheticLooks.lookA(17, mode: .luminance)] {
            var worst = 0.0
            for step in 0...3000 {
                let t = -0.1 + 1.5 * Double(step) / 3000
                let out = CameraLookEvaluator.apply((t, t, t), tables: tables)
                let spread = max(out.0, out.1, out.2) - min(out.0, out.1, out.2)
                worst = max(worst, spread / max(abs(out.0), Double(Float.leastNormalMagnitude)))
            }
            #expect(worst <= 2 * Self.ulp, "worst relative spread \(worst)")
        }
    }

    @Test("T-LK-3: white and black are fixed points of a per-channel look; the identity look returns its input")
    func fixedPoints() throws {
        let a = try S18SyntheticLooks.lookA(17)
        let white = CameraLookEvaluator.apply((1, 1, 1), tables: a)
        let black = CameraLookEvaluator.apply((0, 0, 0), tables: a)
        #expect(abs(white.0 - 1) <= Self.ulp && abs(white.1 - 1) <= Self.ulp && abs(white.2 - 1) <= Self.ulp)
        #expect(black.0 == 0 && black.1 == 0 && black.2 == 0)
        let identity = try S18SyntheticLooks.identity(9)
        var generator = S18SyntheticLooks.Generator(state: 18)
        for _ in 0..<2000 {
            let pixel = (generator.next() * 1.8 - 0.3, generator.next() * 1.8 - 0.3, generator.next() * 1.8 - 0.3)
            let out = CameraLookEvaluator.apply(pixel, tables: identity)
            for (got, want) in [(out.0, pixel.0), (out.1, pixel.1), (out.2, pixel.2)] {
                #expect(abs(got - want) <= Self.ulp * max(abs(want), Double(Float.leastNormalMagnitude)), "\(pixel)")
            }
        }
    }

    /// Under rule G (ADR-086) the sheet's "black is an exact fixed point" holds for the luminance
    /// mode too: below the floor the floor's own gain goes on, so (0, 0, 0) maps to exactly 0.
    @Test("T-LK-3 (luminance): white and black are fixed points; black is exactly 0")
    func luminanceEndpoints() throws {
        let b = try S18SyntheticLooks.lookA(17, mode: .luminance)
        let white = CameraLookEvaluator.apply((1, 1, 1), tables: b)
        #expect(abs(white.0 - 1) <= Self.ulp && abs(white.1 - 1) <= Self.ulp && abs(white.2 - 1) <= Self.ulp)
        let black = CameraLookEvaluator.apply((0, 0, 0), tables: b)
        #expect(black.0 == 0 && black.1 == 0 && black.2 == 0, "\(black)")
        let encoded = CameraLookEvaluator.encoded((0, 0, 0), tables: b)
        #expect(encoded.0 == 0 && encoded.1 == 0 && encoded.2 == 0)
    }

    @Test("T-LK-4: the table stages are continuous at e = 0, e = 1, across tetrahedron faces and cell boundaries (encoded pairs 1e-6 apart)")
    func continuity() throws {
        let a = try S18SyntheticLooks.lookA(17)
        func stages(_ e: [Double]) -> [Double] {
            let t = e.map { CameraLookEvaluator.tone($0, table: a.tone) }
            let delta = CameraLookEvaluator.residual((t[0], t[1], t[2]), tables: a)
            return [t[0] + delta.0, t[1] + delta.1, t[2] + delta.2]
        }
        var generator = S18SyntheticLooks.Generator(state: 4)
        var worst = 0.0
        for _ in 0..<8000 {
            var base = (0..<3).map { _ in generator.next() * 1.6 - 0.3 }
            switch Int(generator.next() * 5) {
            case 0: base[Int(generator.next() * 3)] = 0
            case 1: base[Int(generator.next() * 3)] = 1
            case 2:
                let first = Int(generator.next() * 3)
                base[(first + 1) % 3] = base[first]
            case 3: base[Int(generator.next() * 3)] = Double(Int(generator.next() * 17)) / 16
            default: break
            }
            let other = base.map { $0 + (generator.next() - 0.5) * 2e-6 }
            worst = max(worst, zip(stages(base), stages(other)).map { abs($0 - $1) }.max() ?? 0)
        }
        #expect(worst <= 1e-5, "worst jump \(worst) encoded")
        // Cell boundaries and tetrahedron faces are planes of the residual table's own coordinates (t, after the tone
        // table): a base set in e lands on a node plane only at e = 0, 0.5 and 1, and on a face only in cells of the
        // diagonal. So they are straddled here in q: a point on a node plane k/(N − 1), or with two equal fractions
        // in any cell, and a partner within 1e-6. Same limit.
        func residualStage(_ q: [Double]) -> [Double] {
            let delta = CameraLookEvaluator.residual((q[0], q[1], q[2]), tables: a)
            return [q[0] + delta.0, q[1] + delta.1, q[2] + delta.2]
        }
        let cells = Double(a.residualSize - 1)
        var worstInTable = 0.0
        for index in 0..<8000 {
            var q = (0..<3).map { _ in generator.next() }
            let axis = Int(generator.next() * 3)
            if index % 2 == 0 {
                q[axis] = Double(Int(generator.next() * (cells + 1))) / cells
            } else {
                let other = (axis + 1) % 3
                let fraction = q[axis] * cells - (q[axis] * cells).rounded(.down)
                q[other] = ((q[other] * cells).rounded(.down) + fraction) / cells
            }
            let partner = q.map { min(max($0 + (generator.next() - 0.5) * 2e-6, 0), 1) }
            worstInTable = max(worstInTable, zip(residualStage(q), residualStage(partner)).map { abs($0 - $1) }.max() ?? 0)
        }
        #expect(worstInTable <= 1e-5, "worst jump across the table's own planes \(worstInTable) encoded")
    }

    /// The sheet's wording is "no channel reverses by more than 1e-6". Read literally (every channel,
    /// each in its own direction) that fails for TEST-LOOK-A itself: a channel the line barely moves
    /// in follows the other two through the residual (2,673 reversals over 200 lines in the Python
    /// reference). The property the fold check is about — the output never doubles back along the
    /// line — is tested here: the projection on the line's direction and the channel the line moves
    /// most in. Reported as a contradiction of the sheet's wording; the tolerance is unchanged.
    /// The residual stage u(q) = q + R(q) along the segment p → q in `steps` equal steps: how many
    /// steps have a projection on the line's direction below −1e-6 (T-LK-7, projection form), how
    /// many break ⟨u(b) − u(a), b − a⟩ ≥ margin·|b − a|² (what the look reader's Jacobian rule
    /// guarantees, with 1e-12 of slack), and the largest move of one channel in one step.
    static func walk(_ tables: CameraLookTables, from p: [Double], to q: [Double], steps: Int, margin: Double)
        -> (reversals: Int, belowMargin: Int, largestStep: Double) {
        let d = zip(q, p).map { $0 - $1 }
        let length = max(d.map { $0 * $0 }.reduce(0, +).squareRoot(), 1e-12)
        let stepSquared = (length / Double(steps)) * (length / Double(steps))
        var reversals = 0, belowMargin = 0, largestStep = 0.0
        var previous: [Double]?
        for step in 0...steps {
            let s = Double(step) / Double(steps)
            let point = (p[0] + d[0] * s, p[1] + d[1] * s, p[2] + d[2] * s)
            let delta = CameraLookEvaluator.residual(point, tables: tables)
            let u = [point.0 + delta.0, point.1 + delta.1, point.2 + delta.2]
            if let previous {
                let move = zip(u, previous).map { $0 - $1 }
                largestStep = max(largestStep, move.map(abs).max() ?? 0)
                let along = zip(move, d).map { $0 * $1 }.reduce(0, +)
                if along / length < -1e-6 { reversals += 1 }
                if along / Double(steps) < margin * stepSquared - 1e-12 { belowMargin += 1 }
            }
            previous = u
        }
        return (reversals, belowMargin, largestStep)
    }

    /// T-LK-7 in its projection form (the sheet's first wording, "no channel reverses", holds only
    /// for separable maps: a channel the line barely moves in follows the other two through the
    /// residual). TEST-LOOK-A's smallest symmetric-Jacobian eigenvalue is 0.977, so the stronger
    /// margin form holds with 0.97 on every step.
    @Test("T-LK-7: along 200 random lines in the unit cube the residual stage moves continuously and its projection on the line never doubles back (1e-6)")
    func monotoneAlongLines() throws {
        let a = try S18SyntheticLooks.lookA(17)
        var generator = S18SyntheticLooks.Generator(state: 7)
        var reversals = 0, belowMargin = 0
        var largestStep = 0.0
        for _ in 0..<200 {
            let p = (0..<3).map { _ in generator.next() }, q = (0..<3).map { _ in generator.next() }
            let result = Self.walk(a, from: p, to: q, steps: 200, margin: 0.97)
            reversals += result.reversals
            belowMargin += result.belowMargin
            largestStep = max(largestStep, result.largestStep)
        }
        #expect(reversals == 0)
        #expect(belowMargin == 0, "TEST-LOOK-A advances by at least 0.97 of the step along every line")
        #expect(largestStep <= 0.02, "one 200th of a line never jumps: \(largestStep)")
    }

    /// Why the look reader has its Jacobian rule: the pre-build review's counter-example, a 150°
    /// hue twist at chroma radius 0.14 (N = 17), passes the range, neutral and fold rules, and the
    /// evaluator's output doubles back along a line through it. The reader refuses this table
    /// (`hostile/residual-twist.trlook.json`, PhotoParsersTests); this test shows that T-LK-7 in
    /// projection form sees what the rule prevents.
    @Test("T-LK-7 (counter-example): a hue twist the fold rule accepts doubles back along a line through it")
    func hueTwistDoublesBack() throws {
        let n = 17
        var values: [Float] = []
        values.reserveCapacity(n * n * n * 3)
        let peak = 150.0 * Double.pi / 180, radius = 0.14, root3 = 3.0.squareRoot()
        for r in 0..<n {
            for g in 0..<n {
                for b in 0..<n {
                    if r == g, g == b {
                        values += [0, 0, 0]
                        continue
                    }
                    let t = [Double(r), Double(g), Double(b)].map { $0 / Double(n - 1) }
                    let mu = (t[0] + t[1] + t[2]) / 3
                    let c = t.map { $0 - mu }
                    let rho = c.map { $0 * $0 }.reduce(0, +).squareRoot()
                    let theta = peak * exp(-(rho / radius) * (rho / radius))
                    let cross = [(c[2] - c[1]) / root3, (c[0] - c[2]) / root3, (c[1] - c[0]) / root3]
                    values += (0..<3).map { Float(c[$0] * cos(theta) + cross[$0] * sin(theta) - c[$0]) }
                }
            }
        }
        #expect(values.allSatisfy { abs($0) <= 0.25 })
        let twist = try CameraLookTables(matrix: S18SyntheticLooks.identityMatrix, toneMode: .perChannel, tone: S18SyntheticLooks.tone(identity: true),
                                         residualSize: n, residual: values)
        let result = Self.walk(twist, from: [0.38, 0.62, 0.5], to: [0.62, 0.38, 0.5], steps: 400, margin: 0)
        #expect(result.reversals > 50 && result.belowMargin > 50, "the review counted 104 reversals: \(result.reversals)")
        // The same walk on TEST-LOOK-A never reverses.
        #expect(Self.walk(try S18SyntheticLooks.lookA(17), from: [0.38, 0.62, 0.5], to: [0.62, 0.38, 0.5], steps: 400, margin: 0.97).belowMargin == 0)
    }

    // MARK: The luminance floor (rule G, ADR-086)

    /// TEST-LOOK-B's tables with the identity matrix, so a test triple is the post-matrix `w` itself.
    static func luminanceTables() throws -> CameraLookTables {
        try CameraLookTables(matrix: S18SyntheticLooks.identityMatrix, toneMode: .luminance, tone: S18SyntheticLooks.tone(), residualSize: 17,
                             residual: S18SyntheticLooks.residual(17))
    }

    static func luminance(_ w: [Double]) -> Double {
        let weights = TransferTRC.luminanceWeights
        return weights.red * w[0] + weights.green * w[1] + weights.blue * w[2]
    }

    /// `w` with one channel replaced so that its luminance is `target`.
    static func solved(_ w: [Double], channel: Int, luminance target: Double) -> [Double] {
        let weights = TransferTRC.luminanceWeights
        let weight = [weights.red, weights.green, weights.blue]
        var out = w
        out[channel] = 0
        out[channel] = (target - luminance(out)) / weight[channel]
        return out
    }

    static func stages(_ w: [Double], _ tables: CameraLookTables) -> [Double] {
        let u = CameraLookEvaluator.encoded((w[0], w[1], w[2]), tables: tables)
        return [u.0, u.1, u.2]
    }

    /// T-LK-4 for `toneMode: luminance` across the floor, in the encoded domain with the unchanged
    /// limit: bases with Y = F (near-neutral dark triples, and dark out-of-gamut ones with red and
    /// blue drawn in [−0.05, 0.6] and green solved), each with two partners within 1e-6 encoded
    /// per channel, one on each side.
    @Test("T-LK-4 (luminance, across Y = F): encoded pairs 1e-6 apart that straddle the luminance floor stay within 1e-5")
    func continuityAcrossTheLuminanceFloor() throws {
        let tables = try Self.luminanceTables()
        let floor = CameraLookEvaluator.luminanceFloor
        var generator = S18SyntheticLooks.Generator(state: 86)
        var worst = 0.0
        var straddling = 0, pairs = 0
        for index in 0..<3000 {
            let base = index % 2 == 0
                ? Self.solved((0..<3).map { _ in floor * (1 + (generator.next() - 0.5) * 8) }, channel: Int(generator.next() * 3), luminance: floor)
                : Self.solved((0..<3).map { _ in generator.next() * 0.65 - 0.05 }, channel: 1, luminance: floor)
            let encoded = base.map { TransferTRC.encode($0) }
            let step = (0..<3).map { _ in (generator.next() - 0.5) * 2e-6 }
            let u = Self.stages(base, tables)
            for sign in [1.0, -1.0] {
                let partner = (0..<3).map { TransferTRC.decode(encoded[$0] + sign * step[$0]) }
                pairs += 1
                if (Self.luminance(partner) > floor) != (Self.luminance(base) > floor) { straddling += 1 }
                worst = max(worst, zip(u, Self.stages(partner, tables)).map { abs($0 - $1) }.max() ?? 0)
            }
        }
        #expect(worst <= 1e-5, "worst \(worst)")
        #expect(straddling >= pairs / 4, "\(straddling) of \(pairs) pairs are on opposite sides of the floor")
    }

    /// The pre-build review's case: a dark pixel with strong chroma (a negative channel) whose
    /// luminance crosses the floor. The replaced rule shifted below the floor and scaled above it,
    /// a step of up to the pixel's whole chroma; under rule G the two sides meet.
    @Test("Rule G: dark out-of-gamut pairs 1e-9 apart on opposite sides of the floor are continuous (limit 1e-5 encoded)")
    func darkOutOfGamutPairs() throws {
        let tables = try Self.luminanceTables()
        let floor = CameraLookEvaluator.luminanceFloor
        var generator = S18SyntheticLooks.Generator(state: 1086)
        var worst = 0.0
        var counted = 0
        for _ in 0..<20000 {
            let below = Self.solved((0..<3).map { _ in generator.next() * 0.65 - 0.05 }, channel: 1, luminance: floor - 0.5e-9)
            let above = below.map { $0 + 1e-9 }
            guard Self.luminance(below) <= floor, Self.luminance(above) > floor else { continue }
            counted += 1
            worst = max(worst, zip(Self.stages(below, tables), Self.stages(above, tables)).map { abs($0 - $1) }.max() ?? 0)
        }
        #expect(counted >= 19000)
        #expect(worst <= 1e-5, "worst jump \(worst) encoded")
        // The review's own example: blue 0.30 with green just negative.
        let example = Self.solved([-0.000026, 0, 0.299974], channel: 1, luminance: floor - 0.5e-9)
        let jump = zip(Self.stages(example, tables), Self.stages(example.map { $0 + 1e-9 }, tables)).map { abs($0 - $1) }.max() ?? 1
        #expect(jump <= 1e-5, "\(jump)")
    }

    @Test("Rule G: a negative luminance keeps its sign; below the floor the luminance is scaled by the floor's gain; above the floor nothing changed")
    func ruleGProperties() throws {
        let tables = try Self.luminanceTables()
        let floor = CameraLookEvaluator.luminanceFloor
        func lambda(_ value: Double) -> Double { TransferTRC.decode(CameraLookEvaluator.tone(TransferTRC.encode(value), table: tables.tone)) }
        let gain = max(lambda(floor), 0) / floor
        #expect(gain > 0 && lambda(floor) > 0, "a valid tone table lifts the floor to a positive value")
        var generator = S18SyntheticLooks.Generator(state: 2086)
        for _ in 0..<2000 {
            let w = Self.solved((0..<3).map { _ in generator.next() * 0.6 - 0.3 }, channel: 1, luminance: -generator.next() * 0.2 - 1e-9)
            let mapped = CameraLookEvaluator.luminanceFloorBranch((w[0], w[1], w[2]), lambda: lambda)
            let after = Self.luminance([mapped.0, mapped.1, mapped.2])
            #expect(Self.luminance(w) < 0 && after < 0 && abs(after - gain * Self.luminance(w)) <= 1e-15)
            #expect(mapped.0 == w[0] * gain && mapped.1 == w[1] * gain && mapped.2 == w[2] * gain, "the floor's gain, no shift")
        }
        // Neutrals stay neutral below the floor, and black is exactly 0.
        let neutral = CameraLookEvaluator.luminanceFloorBranch((floor / 2, floor / 2, floor / 2), lambda: lambda)
        #expect(neutral.0 == neutral.1 && neutral.1 == neutral.2)
        let black = CameraLookEvaluator.luminanceFloorBranch((0, 0, 0), lambda: lambda)
        #expect(black.0 == 0 && black.1 == 0 && black.2 == 0)
        // Above the floor nothing changed: T-LK-1 compares every above-floor sample of the fixture with the
        // independent reference, whose values there are the ones from before ADR-086.
    }

    @Test("T-LK-TILE: 512-row bands give the same bytes as the whole frame; a non-finite pixel passes through; tetrahedral interpolation reads only the diagonal nodes on the neutral axis")
    func tilesAndDiagonal() throws {
        let a = try S18SyntheticLooks.lookA(17)
        let width = 64, height = 1100
        var generator = S18SyntheticLooks.Generator(state: 512)
        let frame = (0..<(width * height * 3)).map { _ in Float(generator.next() * 1.5 - 0.2) }
        let whole = CameraLookEvaluator.apply(rgb: frame, tables: a)
        var banded: [Float] = []
        var row = 0
        while row < height {
            let rows = min(512, height - row)
            banded += CameraLookEvaluator.apply(rgb: Array(frame[(row * width * 3)..<((row + rows) * width * 3)]), tables: a)
            row += rows
        }
        #expect(whole.map(\.bitPattern) == banded.map(\.bitPattern))
        let odd = CameraLookEvaluator.apply((Double.nan, 0.5, 0.5), tables: a)
        #expect(odd.0.isNaN && odd.1 == 0.5 && odd.2 == 0.5)
        // Every off-diagonal node poisoned: the diagonal is still reproduced (so a table whose diagonal is 0
        // leaves neutrals exactly neutral, which trilinear interpolation cannot guarantee).
        let n = 17
        var poisoned = [Float](repeating: 0.2, count: n * n * n * 3)
        for d in 0..<n {
            let base = ((d * n + d) * n + d) * 3
            for channel in 0..<3 { poisoned[base + channel] = Float(d) / 160 }
        }
        let poison = try CameraLookTables(matrix: S18SyntheticLooks.identityMatrix, toneMode: .perChannel, tone: S18SyntheticLooks.tone(identity: true),
                                          residualSize: n, residual: poisoned)
        for step in 0...2000 {
            let t = Double(step) / 2000
            let value = CameraLookEvaluator.residual((t, t, t), tables: poison)
            #expect(abs(value.0 - t / 10) <= 1e-7 && value.0 == value.1 && value.1 == value.2, "\(t)")
        }
    }

    @Test("Tables refuse wrong shapes; the tone table continues with slope 1 outside [0, 1]")
    func shapes() throws {
        let tone = S18SyntheticLooks.tone(), residual = S18SyntheticLooks.residual(9)
        #expect(throws: PhotoError.self) { try CameraLookTables(matrix: [1, 0, 0], toneMode: .perChannel, tone: tone, residualSize: 9, residual: residual) }
        #expect(throws: PhotoError.self) {
            try CameraLookTables(matrix: S18SyntheticLooks.matrix, toneMode: .perChannel, tone: Array(tone.dropLast()), residualSize: 9, residual: residual)
        }
        #expect(throws: PhotoError.self) { try CameraLookTables(matrix: S18SyntheticLooks.matrix, toneMode: .perChannel, tone: tone, residualSize: 10, residual: residual) }
        #expect(throws: PhotoError.self) { try CameraLookTables(matrix: S18SyntheticLooks.matrix, toneMode: .perChannel, tone: tone, residualSize: 17, residual: residual) }
        #expect(CameraLookEvaluator.tone(-0.25, table: tone) == -0.25 && CameraLookEvaluator.tone(1.5, table: tone) == 1.5)
        #expect(CameraLookEvaluator.tone(0, table: tone) == 0 && CameraLookEvaluator.tone(1, table: tone) == 1)
        #expect(CameraLookEvaluator.tone(.nan, table: tone).isNaN)
    }
}

@Suite("S18a/S18b: the cameraLook operation, its edit, its labels and its defaults")
struct S18CameraLookValuesTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }

    func operations(_ recipe: DevelopRecipe) throws -> String {
        let text = String(decoding: try recipe.encoded(), as: UTF8.self)
        let start = try #require(text.range(of: #""operations":"#))
        let end = try #require(text.range(of: #","profileDependencies""#))
        return String(text[start.upperBound..<end.lowerBound])
    }

    @Test("K-2 (write): absent = Apple native (the baseline's bytes); present = one reference, after lensManual and before exposure")
    func encoding() throws {
        let reference = try S18SyntheticLooks.reference("canon-eos-r7.faithful", version: 1, byte: 0xAB)
        let looked = baseline.upgradedToCurrentGraph().with(cameraLook: CameraLookValues(look: reference))
        let hex = String(repeating: "ab", count: 32)
        #expect(try operations(looked) == #"[{"id":"cameraLook","params":{"look":{"id":"canon-eos-r7.faithful","sha256":"\#(hex)","version":1}},"version":1}]"#)
        #expect(try looked.with(cameraLook: .identity).encoded() == baseline.upgradedToCurrentGraph().encoded(), "no stored-but-inert state")
        #expect(try baseline.with(cameraLook: .identity).encoded() == baseline.encoded(), "a recipe without the operation is unchanged")
        let stacked = looked.with(exposure: try ExposureValue(hundredths: 37)).with(lensManual: try LensManualValues(distortion: 12, vignettingAmount: 0, vignettingMidpoint: 50))
        #expect(stacked.operationKinds == [.lensManual, .cameraLook, .exposure])
        #expect(stacked.disallowedOperationKinds.isEmpty && GraphRegistry.isAvailable(.cameraLook))
        #expect(GraphRegistry.entry(for: .cameraLook).slot == .cameraLook && GraphRegistry.entry(for: .cameraLook).firstGraphVersion == 3)
        // The recipe bytes (so the recipe hash, the preview key and the export dependency hash) change with the look's hash only.
        let other = baseline.upgradedToCurrentGraph().with(cameraLook: CameraLookValues(look: try S18SyntheticLooks.reference("canon-eos-r7.faithful", byte: 0xAC)))
        #expect(try other.encoded() != looked.encoded())
        #expect(looked.values.cameraLook.look == reference && looked.with(values: looked.values) == looked && !looked.values.isIdentity)
    }

    @Test("A look reference refuses a bad id or version; tokens")
    func reference() throws {
        let digest = try SHA256Digest(bytes: [UInt8](repeating: 1, count: 32))
        for id in ["", "Canon", "a b", "a_b", String(repeating: "a", count: 65), "é"] {
            #expect(throws: PhotoError.self) { try CameraLookReference(id: id, version: 1, sha256: digest) }
        }
        for version in [0, -1, 65536] { #expect(throws: PhotoError.self) { try CameraLookReference(id: "a.b-1", version: version, sha256: digest) } }
        let reference = try CameraLookReference(id: "a.b-1", version: 65535, sha256: digest)
        #expect(reference.token == "a.b-1@65535" && CameraLookValues(look: reference).token == "a.b-1@65535" && CameraLookValues.identity.token == "native")
        #expect(CameraLookValues.operationID == "cameraLook" && CameraLookValues.algorithmVersion == 1)
    }

    @Test("U-4 (domain): the Profile edit is one patch with its label, command kind, intent and recovered label")
    func edit() throws {
        let look = try S18SyntheticLooks.descriptor()
        let selection = CameraLookSelection(values: CameraLookValues(look: look.reference), displayName: look.displayName)
        let patch = EditPatch.setCameraLook(selection)
        #expect(patch.historyLabel == "Profile: Faithful (matched)" && patch.commandKind == "edit.cameraLook")
        #expect(EditPatch.setCameraLook(.native).historyLabel == "Profile: Apple native")
        #expect(EditCommandKind.all.contains("edit.cameraLook") && EditCommandKind.developEdits.contains("edit.cameraLook"))
        let edited = patch.applied(to: baseline)
        #expect(edited.cameraLook.look == look.reference && EditPatch.setCameraLook(.useNative).applied(to: edited).cameraLook.isIdentity)
        let intent = String(decoding: try CanonicalJSON.encode(patch), as: UTF8.self)
        #expect(intent == #"{"setCameraLook":{"look":{"id":"test.synthetic.a","sha256":"\#(String(repeating: "a1", count: 32))","version":1},"name":"Faithful (matched)","step":"choose"}}"#)
        #expect(String(decoding: try CanonicalJSON.encode(EditPatch.setCameraLook(.useNative)), as: UTF8.self)
            == #"{"setCameraLook":{"look":null,"name":"Apple native","step":"useNative"}}"#)
        #expect(HistoryLabels.gestureLabel(from: baseline, to: edited) == "Profile")
        #expect(HistoryLabels.gestureLabel(from: edited, to: baseline) == "Profile: Apple native")
        #expect(HistoryLabels.gestureLabel(from: baseline, to: edited.with(exposure: try ExposureValue(hundredths: 10))) == "Edit")
    }

    @Test("ADR-083 item 3: the import-defaults and camera-default batches are streamed develop batches with their labels")
    func batchKinds() {
        #expect(DevelopBatchKind.importDefaults.rawValue == "develop.importDefaults" && DevelopBatchKind.cameraDefaults.rawValue == "develop.cameraDefaults")
        #expect(DevelopBatchKind.importDefaults.isStreamed && DevelopBatchKind.cameraDefaults.isStreamed)
        #expect(DevelopBatchKind.importDefaults.eventLabel(count: 3, allItems: false) == "Import Defaults")
        #expect(DevelopBatchKind.importDefaults.batchLabel(count: 3, allItems: false).hasPrefix("Apply Import Defaults ("))
        #expect(DevelopBatchKind.cameraDefaults.eventLabel(count: 1, allItems: false) == "Camera Default")
        #expect(EditCommandKind.all.isSuperset(of: ["develop.importDefaults", "develop.cameraDefaults"]))
    }

    @Test("U-7 (domain): the Profile row is registered; pasting Apple native always applies; a rendered destination is noted; a pasted look needs the app's check")
    func settingsRow() throws {
        let registry = SettingsRegistry.current
        #expect(registry.defects.isEmpty)
        let item = try #require(registry.item(.cameraProfile))
        #expect(item.title == "Profile" && item.group == .treatmentProfile && item.defaultChecked)
        #expect(item.fields.map(\.path.description) == ["cameraLook.look"] && registry.claimedRecipeProperties.contains("cameraLook"))
        let reference = try S18SyntheticLooks.reference()
        let looked = baseline.upgradedToCurrentGraph().with(cameraLook: CameraLookValues(look: reference))
        let other = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: try AssetID(string: "1e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")), exposure: .zero)
            .upgradedToCurrentGraph()
        #expect(registry.values(of: looked)[SettingsFieldPath(operationID: "cameraLook", paramKey: "look")] == .token("test.synthetic.a@1"))
        #expect(registry.values(of: other)[SettingsFieldPath(operationID: "cameraLook", paramKey: "look")] == .token("native"))
        // Apple native onto a looked photo: applies (absolute assignment).
        guard case .merged(let cleared, let notes) = SettingsMerge.merge(destination: looked, source: baseline.upgradedToCurrentGraph(), items: [.cameraProfile]) else {
            Issue.record("pasting Apple native must merge")
            return
        }
        #expect(cleared.cameraLook.isIdentity && notes.isEmpty && !CameraLookSettingsRows.needsCheck(destination: looked, merged: cleared))
        // A look onto another photo: the merge assigns it and the app's check decides (the destination's camera is not in a recipe).
        guard case .merged(let pasted, _) = SettingsMerge.merge(destination: other, source: looked, items: [.cameraProfile, .exposure]) else {
            Issue.record("pasting a look must merge")
            return
        }
        #expect(CameraLookSettingsRows.needsCheck(destination: other, merged: pasted))
        #expect(CameraLookSettingsRows.keepingOwnProfile(destination: other, merged: pasted).cameraLook.isIdentity)
        #expect(CameraLookSettingsRows.note(.otherCamera(lookCamera: "Canon EOS R7")).description == "profile.cameraLook:profileOtherCamera")
        // A rendered destination has no profile choice: the row is noted, never assigned.
        let rendered = DevelopRecipe(sourceAssetID: other.sourceAssetID, providerConfig: .rendered(providerID: RenderedProviderIdentity.providerID, version: 1),
                                     exposure: .zero, graphVersion: 3)
        #expect(SettingsMerge.merge(destination: rendered, source: looked, items: [.cameraProfile]) == .skipped(.notApplicable))
    }

    @Test("U-2, U-9: labels — no Adobe name for our own rendering; unqualified without evidence; decoder caveat; synthetic names")
    func labels() throws {
        let look = try S18SyntheticLooks.descriptor()
        #expect(CameraLookText.nativeTitle(decoder: "8") == "Apple native (RAW 8)" && CameraLookText.nativeTitle(decoder: nil) == "Apple native")
        #expect(CameraLookText.statusLine(look, decoder: "8") == "Canon EOS R7 · project-made · unqualified")
        #expect(CameraLookText.statusLine(look, decoder: "7") == "Canon EOS R7 · project-made · unqualified · not verified for decoder 7")
        #expect(CameraLookText.coverageName(look, decoder: "8") == "Faithful (matched) v1 (unqualified)")
        #expect(CameraLookText.historyLabel(displayName: look.displayName) == "Profile: Faithful (matched)")
        // `qualified` appears only with evidence, whatever a file says; a test look is never qualified.
        #expect(try S18SyntheticLooks.descriptor(status: .qualified).qualification == .unqualified)
        #expect(try S18SyntheticLooks.descriptor(evidence: "", status: .qualified).qualification == .unqualified)
        #expect(try S18SyntheticLooks.descriptor(evidence: "Q16-2026-11-01", status: .qualified).qualification == .qualified)
        let test = try S18SyntheticLooks.descriptor(name: "TEST LOOK A", evidence: "x", status: .qualified, isTest: true)
        #expect(test.displayName == "TEST LOOK A (synthetic)" && test.qualification == .unqualified)
        #expect(try S18SyntheticLooks.descriptor(name: "TEST LOOK A (synthetic)", isTest: true).displayName == "TEST LOOK A (synthetic)")
        let info = CameraLookText.infoLines(look, decoder: "7")
        #expect(info.contains("No absolute color accuracy is claimed.") && info.contains("This is not Lightroom's Camera Faithful."))
        #expect(info.contains { $0.contains("not evaluated") } && info.contains { $0.contains("a1a1a1a1a1a1") } && info.contains { $0.contains("not verified for decoder 7") })
        // No string that names our own rendering or its controls carries an Adobe or Lightroom name.
        let own = CameraLookText.ownRenderingNames + [look.displayName, CameraLookText.statusLine(look, decoder: "8"), CameraLookText.coverageName(look, decoder: "8"),
                                                     CameraLookText.sourceDescription(look).replacingOccurrences(of: "contains no Canon or Adobe data", with: ""),
                                                     CameraLookText.importReport(count: 2, lookName: look.displayName)]
        for text in own {
            for banned in ["Adobe", "Lightroom", "Camera Faithful", "Camera Standard", "Adobe Color", "Adobe Standard"] {
                #expect(!text.localizedCaseInsensitiveContains(banned), "\(text)")
            }
        }
        #expect(CameraLookText.importReport(count: 2, lookName: "Faithful (matched)") == "2 photos started with Faithful (matched)")
        #expect(CameraLookText.importReport(count: 1, lookName: "Faithful (matched)") == "1 photo started with Faithful (matched)")
        #expect(!CameraLookText.newPhotosStartWithLookByDefault, "U18-8: off until the user switches a camera on")
    }

    @Test("K-7 (domain): a recipe's look resolves to the exact bytes, or missing, or damaged — never another look; applicability")
    func resolution() throws {
        let v1 = try S18SyntheticLooks.descriptor("canon-eos-r7.faithful", version: 1, byte: 0x11)
        let v2 = try S18SyntheticLooks.descriptor("canon-eos-r7.faithful", version: 2, byte: 0x22)
        let r10 = try S18SyntheticLooks.descriptor("canon-eos-r10.faithful", byte: 0x33, model: "Canon EOS R10")
        let catalog = CameraLookCatalogSnapshot(looks: [v2, r10, v1], refused: [CameraLookRefusal(name: "x.y v3", id: "x.y", version: 3, reason: "its file failed the integrity check")])
        #expect(catalog.resolution(for: .identity) == .native)
        #expect(catalog.resolution(for: CameraLookValues(look: v1.reference)) == .available(v1))
        let otherBytes = try S18SyntheticLooks.reference("canon-eos-r7.faithful", version: 1, byte: 0x12)
        #expect(catalog.resolution(for: CameraLookValues(look: otherBytes)) == .missing(otherBytes), "the same id and version with other bytes is missing, not served")
        let damaged = try S18SyntheticLooks.reference("x.y", version: 3, byte: 0x44)
        #expect(catalog.resolution(for: CameraLookValues(look: damaged)) == .damaged(damaged, reason: "its file failed the integrity check"))
        #expect(catalog.resolution(for: CameraLookValues(look: damaged)).isUnavailable && CameraLookText.unavailableText(.missing(otherBytes))?.hasPrefix("Not rendered — ") == true)
        #expect(catalog.looks(make: "canon", model: " canon  eos r7 ").map(\.reference) == [v2.reference], "the newest version of each id, camera compared as S17 does")
        #expect(catalog.looks(make: "Canon", model: "Canon EOS R50").isEmpty && CameraLookCatalogSnapshot.empty.looks.isEmpty)
        #expect(CameraLookApplicability.reason(v1, make: "Canon", model: "Canon EOS R7", providerID: "apple.cirawfilter", isRendered: false) == nil)
        #expect(CameraLookApplicability.reason(v1, make: "Canon", model: "Canon EOS R7", providerID: nil, isRendered: false) == nil)
        #expect(CameraLookApplicability.reason(v1, make: "Canon", model: "Canon EOS R10", providerID: "apple.cirawfilter", isRendered: false) == .otherCamera(lookCamera: "Canon EOS R7"))
        #expect(CameraLookApplicability.reason(v1, make: "Nikon", model: "Canon EOS R7", providerID: nil, isRendered: false) == .otherCamera(lookCamera: "Canon EOS R7"))
        #expect(CameraLookApplicability.reason(v1, make: nil, model: "canon eos r7", providerID: nil, isRendered: false) == nil, "the engine knows the model only")
        #expect(CameraLookApplicability.reason(v1, make: nil, model: nil, providerID: nil, isRendered: false) == .cameraUnknown)
        #expect(CameraLookApplicability.reason(v1, make: "Canon", model: "Canon EOS R7", providerID: "imageio-rendered", isRendered: true) == .renderedFile)
        #expect(CameraLookApplicability.reason(v1, make: "Canon", model: "Canon EOS R7", providerID: "other.provider", isRendered: false) == .otherProvider)
    }

    @Test("U-5, U-6 (domain): camera defaults — canonical bytes, camera matching, off by default, the planner's decisions")
    func defaults() throws {
        #expect(String(decoding: try CameraDefaults.none.encoded(), as: UTF8.self) == #"{"defaults":[],"version":1}"#)
        let on = try CameraDefaults.none.setting(lookID: "canon-eos-r7.faithful", make: "Canon", model: "Canon EOS R7")
        #expect(String(decoding: try on.encoded(), as: UTF8.self)
            == #"{"defaults":[{"lookID":"canon-eos-r7.faithful","make":"Canon","model":"Canon EOS R7"}],"version":1}"#)
        #expect(on.lookID(make: "CANON", model: "canon  eos r7") == "canon-eos-r7.faithful" && on.lookID(make: "Canon", model: "Canon EOS R10") == nil)
        let off = try on.setting(lookID: nil, make: "canon", model: "Canon EOS R7")
        #expect(off.entries.count == 1 && off.lookID(make: "Canon", model: "Canon EOS R7", fallback: "canon-eos-r7.faithful") == nil, "an explicit off stays off")
        #expect(CameraDefaults.none.lookID(make: "Canon", model: "Canon EOS R7", fallback: "canon-eos-r7.faithful") == nil, "U18-8: off out of the box")
        #expect(throws: PhotoError.self) { try CameraDefaultEntry(make: " ", model: "x", lookID: nil) }
        #expect(throws: PhotoError.self) { try CameraDefaultEntry(make: "Canon", model: "Canon EOS R7", lookID: "Bad ID") }
        let v1 = try S18SyntheticLooks.descriptor("canon-eos-r7.faithful", version: 1, byte: 0x11)
        let v2 = try S18SyntheticLooks.descriptor("canon-eos-r7.faithful", version: 2, byte: 0x22)
        func decide(_ defaults: CameraDefaults, looks: [CameraLookDescriptor], model: String = "Canon EOS R7", rendered: Bool = false) -> CameraDefaultDecision {
            CameraDefaultsPlanner.decision(defaults: defaults, looks: looks, make: "Canon", model: model, providerID: "apple.cirawfilter", isRendered: rendered)
        }
        #expect(decide(on, looks: [v1, v2]) == .apply(v2), "the newest bundled version of the default's id")
        #expect(decide(.none, looks: [v1, v2]) == .noDefault && decide(on, looks: [v1], model: "Canon EOS R10") == .noDefault)
        #expect(decide(on, looks: []) == .unavailable(reason: "cameraLookUnavailable"), "a default whose look this copy does not have is skipped, never replaced")
        #expect(decide(on, looks: [v1], rendered: true) == .unavailable(reason: "cameraRenderedFile"))
        let snapshot = CameraLookCatalogSnapshot(looks: [v1, v2, try S18SyntheticLooks.descriptor("test.synthetic.a", byte: 0x55, model: "Canon EOS R10", isTest: true)])
        #expect(snapshot.camerasWithLooks(includingTestLooks: false).map(\.model) == ["Canon EOS R7"])
        #expect(snapshot.camerasWithLooks(includingTestLooks: true).map(\.model) == ["Canon EOS R10", "Canon EOS R7"])
    }
}
