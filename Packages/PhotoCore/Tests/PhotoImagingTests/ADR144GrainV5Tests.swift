import Foundation
import Testing
import PhotoContracts
import PhotoDomain
import PhotoParsers
@testable import PhotoImaging

/// ADR-144 evidence goes next to S14's (the gate passes `--s14-evidence`), prefixed `ADR144-grain-`.
func writeADR144GrainEvidence(_ name: String, _ object: Any) {
    writeS14Evidence("ADR144-grain-" + name, object)
}

/// `Tests/Fixtures/adr144/grain-golden.json` (schema `adr144-grain-golden/1`): `grain_u.py` run unmodified with the numpy
/// lattice (ruling Q1 = A) and R2P = `CurveV2Domain.rec2020ToProPhoto`. Arrays are `{dtype, shape, base64, sha256}`.
enum GrainV5Golden {
    static let url = repositoryRoot.appending(path: "Tests/Fixtures/adr144/grain-golden.json")
    nonisolated(unsafe) static let object: [String: Any] = {
        guard let data = try? Data(contentsOf: url), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return json
    }()

    static func sha256(_ data: Data) -> String {
        data.withUnsafeBytes { ParserSHA256.digest($0) }.map { String(format: "%02x", $0) }.joined()
    }

    static func bytes(_ array: Any?) throws -> Data {
        let dictionary = try #require(array as? [String: Any])
        let text = try #require(dictionary["base64"] as? String)
        let data = try #require(Data(base64Encoded: text))
        #expect(sha256(data) == dictionary["sha256"] as? String, "array sha256")
        return data
    }

    static func doubles(_ array: Any?) throws -> [Double] {
        let data = try bytes(array)
        return data.withUnsafeBytes { raw in (0..<(data.count / 8)).map { Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self))) } }
    }

    static func floats(_ array: Any?) throws -> [Float] {
        let data = try bytes(array)
        return data.withUnsafeBytes { raw in (0..<(data.count / 4)).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) } }
    }

    static func hex128(_ text: String) -> UInt128 { UInt128(text, radix: 16)! }
    static func hex64(_ text: String) -> UInt64 { UInt64(text, radix: 16)! }

    static var plans: [[String: Any]] { object["plans"] as? [[String: Any]] ?? [] }
    static var fields: [[String: Any]] { object["fields"] as? [[String: Any]] ?? [] }
    static var applies: [[String: Any]] { object["applies"] as? [[String: Any]] ?? [] }
    static var regionCases: [[String: Any]] { (object["region"] as? [String: Any])?["cases"] as? [[String: Any]] ?? [] }

    static func model(_ entry: [String: Any]) -> GrainV5Model {
        GrainV5Model(amount: entry["amount"] as! Int, size: entry["size"] as! Int, roughness: entry["roughness"] as! Int)
    }

    /// The golden inputs, by name (`ramp-32`, …), row-major `n × n × 3` Float64; checked against their sha256.
    static func input(_ name: String) throws -> (values: [Double], size: Int) {
        let entry = try #require((object["inputs"] as? [String: Any])?[name] as? [String: Any])
        let n = try #require(entry["size"] as? Int), kind = try #require(entry["name"] as? String)
        var values = [Double](repeating: 0, count: n * n * 3)
        func set(_ row: Int, _ column: Int, _ rgb: [Double]) { for c in 0..<3 { values[(row * n + column) * 3 + c] = rgb[c] } }
        switch kind {
        case "zero": break
        case "grey": values = [Double](repeating: 0.18, count: n * n * 3)
        case "ramp":
            for row in 0..<n { for i in 0..<n { let v = Foundation.scalbn(1 + Double((12 * i) % n) / Double(n), -12 + (12 * i) / n); set(row, i, [v, v, v]) } }
        case "step":
            for row in 0..<n { for column in 0..<n { let v = Double(column) < Double(n) / 2 ? 0 : 0.5; set(row, column, [v, v, v]) } }
        case "patches":
            let colours: [[Double]] = [[0.75, 0, 0], [0, 0.75, 0], [0, 0, 0.75], [0.75, 0.6875, 0], [0, 0.625, 0.75], [0.75, 0.03125, 0.6875]]
            let w = (n + 2) / 3
            for k in 0..<6 {
                for row in ((k / 3) * (n / 2))..<((k / 3) * (n / 2) + n / 2) {
                    for column in ((k % 3) * w)..<min(n, (k % 3) * w + w) { set(row, column, colours[k]) }
                }
            }
            set(n / 4, n / 4, [-0.0625, 0.375, 0.25])
        default: Issue.record("unknown input \(kind)")
        }
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        #expect(sha256(data) == entry["sha256"] as? String, "input \(name) reproduces its sha256")
        return (values, n)
    }

    /// The region case's 96 × 96 frame: `((7x + 13y + 29c) mod 64)/64·0.75`, times 0.0625 for columns x < 40.
    static func regionFrame() throws -> [Double] {
        var values = [Double](repeating: 0, count: 96 * 96 * 3)
        for y in 0..<96 {
            for x in 0..<96 {
                for c in 0..<3 {
                    var v = Double((7 * x + 13 * y + 29 * c) % 64) / 64 * 0.75
                    if x < 40 { v *= 0.0625 }
                    values[(y * 96 + x) * 3 + c] = v
                }
            }
        }
        let region = try #require(object["region"] as? [String: Any])
        #expect(sha256(values.withUnsafeBufferPointer { Data(buffer: $0) }) == region["frameSha256"] as? String, "the region frame")
        return values
    }
}

/// ADR-144 packet P4: grain v5 (G12) on the CPU — the numpy lattice (Q1 = A), the Float64 plan, field and gain against
/// `grain-golden.json`; safety (A-U6); tiling and determinism of the CPU definitions (A-U7, CPU part); the halo bounds;
/// ruling Q1's lattice memory figures; the reduced-surface report (D-G1, Q6).
@Suite("ADR-144 grain v5 (CPU): lattice bit-exact, plan/field/apply vs golden, safety, tiling, halos, lattice memory, D-G1 report", .serialized)
struct ADR144GrainV5Tests {
    static let seed = GrainSeed.lightroomLike

    static func relative(_ value: Double, _ reference: Double) -> Double {
        reference == 0 ? abs(value) : abs(value - reference) / abs(reference)
    }

    // MARK: A-U1 lattice

    @Test("A-U1 lattice: SeedSequence pool, generate_state, PCG64 seeding, raw draws, jump-ahead states and the numpy lattice points/blocks are bit-exact")
    func latticeBitExact() throws {
        #expect(GrainV5Golden.object["schema"] as? String == "adr144-grain-golden/1")
        #expect(UInt32(ProcessBump2Tables.Grain.seed) == Self.seed && ProcessBump2Tables.Grain.latticeMargin == 24 && ProcessBump2Tables.Grain.rowOffset == 1 << 20)
        let checkpoints = try #require(GrainV5Golden.object["pcg64"] as? [[String: Any]])
        #expect(checkpoints.count >= 4)
        var compared = 0
        for checkpoint in checkpoints {
            let entropy = try #require(checkpoint["entropy"] as? [Int]).map { UInt32($0) }
            let pool = NumpySeedSequence.pool(entropy: entropy)
            #expect(pool.map { String(format: "%08x", $0) } == checkpoint["seedSequencePool"] as? [String], "pool \(entropy)")
            let words = NumpySeedSequence.generateState(pool: pool, words: 8)
            #expect(words.map { String(format: "%08x", $0) } == checkpoint["generateState8xUInt32"] as? [String])
            #expect(NumpySeedSequence.generateState64(entropy: entropy, count: 4).map { String(format: "%016llx", $0) } == checkpoint["generateState4xUInt64"] as? [String])
            let generator = NumpyPCG64(seedSequenceEntropy: entropy)
            let increment = try #require(checkpoint["pcg64Increment"] as? String), initial = try #require(checkpoint["pcg64State"] as? String)
            #expect(generator.increment == GrainV5Golden.hex128(increment))
            #expect(generator.state == GrainV5Golden.hex128(initial))
            var stream = generator
            let raws = (0..<4).map { _ in stream.next() }
            let firstRaw = try #require(checkpoint["firstRaw"] as? [String])
            #expect(raws == firstRaw.map(GrainV5Golden.hex64))
            let uniforms = try #require(checkpoint["firstUniform"] as? [Double]), uniforms32 = try #require(checkpoint["firstUniformFloat32"] as? [Double])
            for (index, raw) in raws.enumerated() {
                // Foundation's JSON reader does not always round a 17-digit decimal to the nearest double, so the Float64
                // value is held to one ulp here (Python reproduces it exactly from the raw word); the raw words above and the
                // float32 lattice values are compared bit for bit.
                let double = NumpyPCG64.uniformDouble(raw: raw)
                #expect(abs(double - uniforms[index]) <= uniforms[index].ulp, "\(double) vs \(uniforms[index])")
                #expect(NumpyPCG64.uniformFloat32(raw: raw) == Float(uniforms32[index]) && Float(uniforms[index]) == NumpyPCG64.uniformFloat32(raw: raw))
            }
            for advanced in try #require(checkpoint["advanced"] as? [[String: Any]]) {
                var jumped = generator
                jumped.advance(UInt128(try #require(advanced["advance"] as? Int)))
                let after = try #require(advanced["stateAfterAdvance"] as? String), rawText = try #require(advanced["raw"] as? String)
                #expect(jumped.state == GrainV5Golden.hex128(after))
                let raw = jumped.next()
                #expect(raw == GrainV5Golden.hex64(rawText))
                #expect(Double(NumpyPCG64.uniformFloat32(raw: raw)) == advanced["value"] as? Double)
                let column = try #require(advanced["column"] as? Int), row = try #require(checkpoint["row"] as? Int), octave = try #require(checkpoint["octave"] as? Int)
                #expect(GrainV5Lattice.value(seed: Self.seed, octave: octave, x: column, y: row) == NumpyPCG64.uniformFloat32(raw: raw))
                compared += 1
            }
        }
        // Jump-ahead equals stepping, forwards; a backward jump (mod 2^128) undoes a forward one.
        var stepped = NumpyPCG64(seedSequenceEntropy: [Self.seed, 1, 12_345])
        var jumped = stepped
        for _ in 0..<1_000 { _ = stepped.next() }
        jumped.advance(1_000)
        #expect(stepped.state == jumped.state)
        jumped.advance(UInt128(truncatingIfNeeded: -1_000))
        #expect(jumped.state == NumpyPCG64(seedSequenceEntropy: [Self.seed, 1, 12_345]).state)
        // Points and blocks (float32 bits).
        let lattice = try #require(GrainV5Golden.object["lattice"] as? [String: Any])
        for point in try #require(lattice["points"] as? [[String: Any]]) {
            let value = GrainV5Lattice.value(seed: Self.seed, octave: point["octave"] as! Int, x: point["x"] as! Int, y: point["y"] as! Int)
            #expect(String(format: "%08x", value.bitPattern) == point["float32Bits"] as? String, "\(point)")
            compared += 1
        }
        for block in try #require(lattice["blocks"] as? [[String: Any]]) {
            let expected = try GrainV5Golden.floats(block["values"])
            let x0 = block["x0"] as! Int, y0 = block["y0"] as! Int, width = block["width"] as! Int, height = block["height"] as! Int
            let octave = block["octave"] as! Int
            let both = GrainV5Lattice.block(seed: Self.seed, x0: x0, width: width, y0: y0, height: height)
            let ours = Array(both[(octave * width * height)..<((octave + 1) * width * height)])
            #expect(ours.map(\.bitPattern) == expected.map(\.bitPattern), "block octave \(octave) at (\(x0), \(y0))")
            compared += expected.count
        }
        // Prefix stability: a run started at any column (odd offsets) gives the same values as the definition.
        for (x0, count) in [(-24, 7), (-13, 41), (0, 5), (97, 61), (6_950, 34)] {
            var run = [Float](repeating: 0, count: count)
            run.withUnsafeMutableBufferPointer { GrainV5Lattice.fillRow(seed: Self.seed, octave: 0, y: 1_999, x0: x0, count: count, into: $0.baseAddress!) }
            let definition = (0..<count).map { GrainV5Lattice.value(seed: Self.seed, octave: 0, x: x0 + $0, y: 1_999) }
            #expect(run.map(\.bitPattern) == definition.map(\.bitPattern), "run at \(x0)")
        }
        writeADR144GrainEvidence("lattice.json", ["valuesCompared": compared, "bitExact": true, "generator": "numpy SeedSequence + PCG64 (XSL-RR) + uniform -> float32"])
    }

    // MARK: A-U1 plan

    @Test("A-U1 plan: every golden case's scalars and padded taps (g, b, g1) and n0/n1 within 1e-12 relative; Amount 0 is the identity")
    func planGolden() throws {
        let plans = GrainV5Golden.plans
        #expect(plans.count == 25)
        var worst = 0.0, compared = 0
        for entry in plans {
            let model = GrainV5Golden.model(entry), plan = model.plan
            func check(_ name: String, _ value: Double) {
                guard let reference = entry[name] as? Double ?? (entry[name] as? Int).map(Double.init) else { Issue.record("\(name) missing"); return }
                let error = Self.relative(value, reference)
                worst = max(worst, error)
                compared += 1
                #expect(error <= 1e-12, "\(model) \(name): \(value) vs \(reference)")
            }
            check("sigma0", plan.sigma0); check("sigma1", plan.sigma1); check("k", plan.k); check("theta", plan.theta)
            check("a", plan.a); check("knee", plan.knee); check("beta", plan.beta); check("vS", plan.vS); check("w18", plan.w18)
            check("blurWeight", plan.blurWeight); check("blurSigma", plan.blurSigma); check("gamma", plan.gamma)
            check("n0", plan.n0); check("n1", plan.n1)
            let mix = try #require(entry["mix"] as? [Double])
            worst = max(worst, Self.relative(plan.mix0, mix[0]), Self.relative(plan.mix1, mix[1]))
            #expect(Self.relative(plan.mix0, mix[0]) <= 1e-12 && Self.relative(plan.mix1, mix[1]) <= 1e-12, "\(model) mix")
            #expect(plan.blurHalo == entry["blurHalo"] as? Int && plan.gUnpaddedLength == entry["gUnpaddedLength"] as? Int
                && plan.bUnpaddedLength == entry["bUnpaddedLength"] as? Int, "\(model) halo and tap lengths")
            #expect((entry["hp"] as? Double) == 0 && model.isIdentity == (entry["identity"] as? Bool), "\(model) hp and identity")
            for (name, taps) in [("g", plan.g), ("b", plan.b), ("g1", plan.g1)] {
                let reference = try #require(entry[name] as? [Double])
                #expect(taps.count == reference.count, "\(model) \(name) length")
                for (value, expected) in zip(taps, reference) {
                    if expected == 0 { #expect(value == 0, "\(model) \(name) padding"); continue }
                    let error = Self.relative(value, expected)
                    worst = max(worst, error)
                    compared += 1
                    #expect(error <= 1e-12, "\(model) \(name)")
                }
            }
        }
        // The research note's maxima: n0 347.8 at S 100 R 65; the largest field and blur half-widths are 15.
        #expect(abs(GrainV5Model(amount: 50, size: 100, roughness: 65).plan.n0 - 347.8) < 0.1)
        var widest = (field: 0, blur: 0)
        for size in 0...100 {
            for roughness in stride(from: 0, through: 100, by: 5) {
                let plan = GrainV5Model(amount: 100, size: size, roughness: roughness).plan
                widest.field = max(widest.field, (plan.g.count - 1) / 2, (plan.g1.count - 1) / 2)
                widest.blur = max(widest.blur, plan.blurHalo)
            }
        }
        #expect(widest.field == 15 && widest.blur == 15, "\(widest)")
        writeADR144GrainEvidence("plan.json", ["cases": plans.count, "valuesCompared": compared, "worstRelative": worst, "tolerance": 1e-12,
                                               "widestFieldHalfWidth": widest.field, "widestBlurHalo": widest.blur])
    }

    // MARK: A-U1 field and apply

    @Test("A-U1 field: the Float64 field F (and F_c) at every golden tile (frame 6960x4640, origins incl. the lattice beyond the frame) within 1e-12")
    func fieldGolden() throws {
        let fields = GrainV5Golden.fields
        #expect(fields.count == 26)
        var worst = 0.0, worstBounded = 0.0, compared = 0
        let frame = EffectsFrame.whole(imageWidth: 6960, imageHeight: 4640)
        for entry in fields {
            let size = entry["size"] as! Int, roughness = entry["roughness"] as! Int
            let x0 = entry["x0"] as! Int, y0 = entry["y0"] as! Int, width = entry["width"] as! Int, height = entry["height"] as! Int
            let plan = GrainV5Model(amount: 30, size: size, roughness: roughness).plan
            let spec = GrainFieldSpec(seed: Self.seed, size: size, roughness: roughness, frame: frame, version: 5)
            let ours = GrainFieldV5.values(spec, plan: plan, x: x0, y: y0, width: width, height: height)
            let expected = try GrainV5Golden.doubles(entry["F"])
            #expect(expected.count == ours.count)
            for (value, reference) in zip(ours, expected) { worst = max(worst, abs(value - reference)) }
            compared += expected.count
            if entry["Fc"] != nil {
                let bounded = try GrainV5Golden.doubles(entry["Fc"])
                for (value, reference) in zip(ours.map(GrainFieldV5.bounded), bounded) { worstBounded = max(worstBounded, abs(value - reference)) }
            }
        }
        #expect(worst <= 1e-12 && worstBounded <= 1e-12, "worst |dF| \(worst), |dFc| \(worstBounded)")
        writeADR144GrainEvidence("field-cpu.json", ["tiles": fields.count, "valuesCompared": compared, "worstAbsF": worst, "worstAbsFc": worstBounded,
                                                    "tolerance": 1e-12])
    }

    @Test("A-U1 apply: blur-mix + field + gain (Float64) on every golden apply tile and the 96x96 region cases within 1e-12; Amount 0 is the input bit for bit")
    func applyGolden() throws {
        // D-G2 (Amendment 1): the golden is the UNMODIFIED reference; the product skips the gain on channels in (0, ε]. The
        // comparison is read on pixels whose reference gain-stage input (after the blur-mix, ProPhoto) has every channel
        // outside (0, ε]; excluded pixels are counted, and the unrestricted difference is reported alongside.
        var worst = 0.0, worstUnrestricted = 0.0, compared = 0, excludedTotal = 0
        var rows: [[String: Any]] = []
        func check(_ name: String, _ ours: [Double], _ expected: [Double], _ mask: [Bool]) {
            #expect(expected.count == ours.count)
            var restricted = 0.0, all = 0.0, excluded = 0
            for pixel in 0..<mask.count {
                let error = (0..<3).map { abs(ours[pixel * 3 + $0] - expected[pixel * 3 + $0]) }.max()!
                all = max(all, error)
                if mask[pixel] { excluded += 1 } else { restricted = max(restricted, error) }
            }
            #expect(restricted <= 1e-12, "\(name): \(restricted)")
            worst = max(worst, restricted)
            worstUnrestricted = max(worstUnrestricted, all)
            excludedTotal += excluded
            compared += expected.count - 3 * excluded
            rows.append(["case": name, "excludedPixels": excluded, "worstRestricted": restricted, "worstUnrestricted": all])
        }
        for entry in GrainV5Golden.applies {
            let model = GrainV5Golden.model(entry)
            let input = try GrainV5Golden.input(try #require(entry["input"] as? String))
            let ours = GrainV5Blur.render(input.values, width: input.size, height: input.size, model: model, seed: Self.seed)
            let mask = Self.excludedByDG2(input.values, width: input.size, height: input.size, model: model)
            check("\(model.amount)/\(model.size)/\(model.roughness) \(entry["input"] ?? "")", ours, try GrainV5Golden.doubles(entry["output"]), mask)
        }
        let frame = try GrainV5Golden.regionFrame()
        for entry in GrainV5Golden.regionCases {
            let model = GrainV5Golden.model(entry)
            let x0 = entry["x0"] as! Int, y0 = entry["y0"] as! Int, width = entry["width"] as! Int, height = entry["height"] as! Int
            #expect(model.blurHalo == entry["blurHalo"] as? Int)
            let whole = GrainV5Blur.render(frame, width: 96, height: 96, model: model, seed: Self.seed)
            let wholeMask = Self.excludedByDG2(frame, width: 96, height: 96, model: model)
            var region: [Double] = [], mask: [Bool] = []
            for row in y0..<(y0 + height) {
                region += whole[((row * 96 + x0) * 3)..<((row * 96 + x0 + width) * 3)]
                mask += wholeMask[(row * 96 + x0)..<(row * 96 + x0 + width)]
            }
            check("region \(model.amount)/\(model.size)/\(model.roughness)", region, try GrainV5Golden.doubles(entry["output"]), mask)
        }
        let grey = try GrainV5Golden.input("grey-16")
        let identity = GrainV5Blur.render(grey.values, width: 16, height: 16, model: GrainV5Model(amount: 0, size: 25, roughness: 50), seed: Self.seed)
        #expect(identity.map(\.bitPattern) == grey.values.map(\.bitPattern))
        writeADR144GrainEvidence("apply-cpu.json", ["tiles": GrainV5Golden.applies.count + GrainV5Golden.regionCases.count, "valuesCompared": compared,
                                                    "worstAbs": worst, "worstAbsUnrestricted": worstUnrestricted, "excludedPixelsD-G2": excludedTotal,
                                                    "tolerance": 1e-12, "cases": rows])
    }

    /// D-G2's reading mask: pixels whose reference gain-stage input (the Float64 blur-mix of `rgb`, in linear ProPhoto through
    /// `CurveV2Domain.rec2020ToProPhoto`, the golden's R2P) has a channel in (0, ε].
    static func excludedByDG2(_ rgb: [Double], width: Int, height: Int, model: GrainV5Model) -> [Bool] {
        let mixed = model.isIdentity ? rgb : GrainV5Blur.mix(rgb, width: width, height: height, plan: model.plan)
        let epsilon = GrainV5Model.gainEpsilon
        return (0..<(width * height)).map { pixel in
            let p = GrainOperatorV5.multiply(GrainOperatorV5.toProPhoto, (mixed[pixel * 3], mixed[pixel * 3 + 1], mixed[pixel * 3 + 2]))
            return [p.0, p.1, p.2].contains { $0 > 0 && $0 <= epsilon }
        }
    }

    @Test("D-G2 (CPU): a channel at ε passes unchanged, one at ε·(1 + 2⁻²⁰) gets the gain; ε = 2⁻²¹ is exact in float32 and is the kernel's uniform")
    func epsilonCPU() throws {
        let epsilon = GrainV5Model.gainEpsilon
        #expect(epsilon == 0x1p-21 && Double(Float(epsilon)) == epsilon)
        #expect(GrainOperatorV5(GrainV5Model(amount: 30, size: 47, roughness: 65).plan).kernelUniforms[7][3] == Float(epsilon))
        for model in [GrainV5Model(amount: 50, size: 100, roughness: 50), GrainV5Model(amount: 30, size: 18, roughness: 35),
                      GrainV5Model(amount: 15, size: 18, roughness: 36), GrainV5Model(amount: 100, size: 100, roughness: 100)] {
            let operation = GrainOperatorV5(model.plan)
            for fc in [-3.0, -0.5, 0.5, 1.0, 3.0] {
                #expect(operation.channel(epsilon, boundedField: fc).bitPattern == epsilon.bitPattern, "\(model) at ε, F_c \(fc)")
                #expect(operation.channel(epsilon / 2, boundedField: fc).bitPattern == (epsilon / 2).bitPattern)
                #expect(operation.channel(0, boundedField: fc) == 0 && operation.channel(-epsilon, boundedField: fc) == -epsilon)
                let above = epsilon * (1 + 0x1p-20)
                let out = operation.channel(above, boundedField: fc)
                #expect(out.isFinite && out != above, "\(model) above ε, F_c \(fc): the gain applies")
                #expect(fc > 0 ? out > above : out < above, "\(model) above ε, F_c \(fc): \(out)")
            }
        }
    }

    // MARK: A-U6 safety

    /// A photo-like synthetic crop (128 × 128, linear Rec.2020, positive), with the top-left 4 × 4 black (as lsafe8).
    static func texture(_ n: Int = 128) -> [Double] {
        var values = [Double](repeating: 0, count: n * n * 3)
        for y in 0..<n {
            for x in 0..<n {
                for c in 0..<3 {
                    let base = 0.02 + 0.5 * (0.5 + 0.5 * sin(Double(x) / 7.3 + Double(c))) * (0.5 + 0.5 * cos(Double(y) / 11.1 - Double(c) / 2))
                    let detail = 0.03 * sin(Double(x * 13 + y * 7 + c * 5))
                    values[(y * n + x) * 3 + c] = (x < 4 && y < 4) ? 0 : max(0.001, base + detail)
                }
            }
        }
        return values
    }

    @Test("A-U6 safety (CPU): flat black stays exactly 0 for every golden case (16 and 32 px, blur included); no NaN/Inf on golden, random and extreme inputs; sigma non-decreasing in Amount (0...100 step 5) at the presets and corners")
    func safety() throws {
        var flat = 0
        for entry in GrainV5Golden.plans {
            for n in [16, 32] {
                let out = GrainV5Blur.render([Double](repeating: 0, count: n * n * 3), width: n, height: n, model: GrainV5Golden.model(entry), seed: Self.seed)
                #expect(out.allSatisfy { $0 == 0 }, "flat black \(GrainV5Golden.model(entry)) \(n)")
                flat += 1
            }
        }
        // Extreme inputs: ±1e3, 1e-30, negatives, random.
        var generator = SystemRandomNumberGenerator()
        var extreme: [Double] = []
        for value in [1e3, -1e3, 1e-30, -1e-30, 0, 0.5, -0.25, 64, 1e-12] { extreme += [value, value, value] }
        extreme += [1e3, 0, -1e3, -0.5, 2, 1e-30, 0.18, -1e-30, 1e3]
        while extreme.count < 16 * 16 * 3 { extreme.append(Double.random(in: -2...8, using: &generator)) }
        var finite = true
        for entry in GrainV5Golden.plans {
            let out = GrainV5Blur.render(extreme, width: 16, height: 16, model: GrainV5Golden.model(entry), seed: Self.seed)
            finite = finite && out.allSatisfy { $0.isFinite }
        }
        #expect(finite, "no NaN or Inf")
        // Sigma of G = log2 Y(out) - log2 Y(in) (lsafe8's statistic, Y of clipped ProPhoto, D50) is non-decreasing in Amount.
        let n = 96, input = Self.texture(n)
        func luminance(_ rgb: [Double]) -> [Double] {
            let m = CurveV2Domain.rec2020ToProPhoto, w = CurveV2Domain.proPhotoLuminance
            return (0..<(n * n)).map { i in
                let p = GrainOperatorV5.multiply(m, (rgb[i * 3], rgb[i * 3 + 1], rgb[i * 3 + 2]))
                return min(max(p.0, 0), 1) * w.red + min(max(p.1, 0), 1) * w.green + min(max(p.2, 0), 1) * w.blue
            }
        }
        let yIn = luminance(input)
        var monotone: [String: [Double]] = [:]
        let pairs = [(20, 38), (18, 36), (28, 55), (30, 64), (25, 50), (18, 35), (47, 65), (18, 65), (47, 35), (100, 100), (100, 50), (75, 50)]
        for (size, roughness) in pairs {
            var sigmas: [Double] = []
            for amount in stride(from: 0, through: 100, by: 5) {
                let out = GrainV5Blur.render(input, width: n, height: n, model: GrainV5Model(amount: amount, size: size, roughness: roughness), seed: Self.seed)
                #expect(out.allSatisfy { $0.isFinite })
                // The grain keeps black black; next to light the blur-mix (Size > 30) may lift it (ADR-103.8, as Lightroom).
                if size <= 30 {
                    for y in 0..<4 { for x in 0..<4 { for c in 0..<3 { #expect(out[(y * n + x) * 3 + c] == 0, "black corner at \(amount)/\(size)/\(roughness)") } } }
                }
                let yOut = luminance(out)
                var g: [Double] = []
                for y in 4..<n { for x in 4..<n { g.append(log2(max(yOut[y * n + x], 1e-6)) - log2(max(yIn[y * n + x], 1e-6))) } }
                let mean = g.reduce(0, +) / Double(g.count)
                sigmas.append((g.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(g.count)).squareRoot())
            }
            let nondecreasing = zip(sigmas, sigmas.dropFirst()).allSatisfy { $1 >= $0 - 1e-12 }
            #expect(nondecreasing, "sigma not non-decreasing in Amount at \(size)/\(roughness): \(sigmas)")
            monotone["\(size)/\(roughness)"] = sigmas
        }
        writeADR144GrainEvidence("safety-cpu.json", ["flatBlackCases": flat, "finite": finite, "sigmaByAmount": monotone])
    }

    // MARK: A-U7 (CPU definitions)

    @Test("A-U7 (CPU): the Float64 field and its float32 twin are bit-identical whole, in 512-row bands, in 97x61 tiles and as regions, for identity, fit, crop and dihedral frames; re-import gives the same bits")
    func tilingCPU() throws {
        let r7 = EffectsFrame.whole(imageWidth: 6960, imageHeight: 4640)
        let cases: [(String, EffectsFrame, Int, Int)] = [
            ("identity full", r7, 3001, 1999),
            ("fit 0.368", EffectsFrame.whole(imageWidth: 2561, imageHeight: 1707, sourceWidth: 6960, sourceHeight: 4640), 413, 290),
            ("60% crop", ADR103GrainV4Tests.centredCrop(), 1000, 700),
            ("+7.5°, 1 turn + flip", ADR103GrainV4Tests.angledFrame(turns: 1, flip: true), 2001, 1003),
        ]
        let width = 200, height = 600
        for (name, frame, x0, y0) in cases {
            for (size, roughness) in [(47, 65), (100, 100)] {
                let plan = GrainV5Model(amount: 30, size: size, roughness: roughness).plan
                let spec = GrainFieldSpec(seed: Self.seed, size: size, roughness: roughness, frame: frame, version: 5)
                let whole = GrainFieldV5.values(spec, plan: plan, x: x0, y: y0, width: width, height: height)
                let twin = GrainFieldV5Float.values(spec, plan: plan, x: x0, y: y0, width: width, height: height)
                func tiled<T>(_ rows: Int, _ columns: Int, _ make: (Int, Int, Int, Int) -> [T], fill: T) -> [T] {
                    var out = [T](repeating: fill, count: width * height)
                    var top = 0
                    while top < height {
                        let h = min(rows, height - top)
                        var left = 0
                        while left < width {
                            let w = min(columns, width - left)
                            let part = make(x0 + left, y0 + top, w, h)
                            for row in 0..<h { for column in 0..<w { out[(top + row) * width + left + column] = part[row * w + column] } }
                            left += w
                        }
                        top += h
                    }
                    return out
                }
                let f64 = { (x: Int, y: Int, w: Int, h: Int) in GrainFieldV5.values(spec, plan: plan, x: x, y: y, width: w, height: h) }
                let f32 = { (x: Int, y: Int, w: Int, h: Int) in GrainFieldV5Float.values(spec, plan: plan, x: x, y: y, width: w, height: h) }
                #expect(tiled(512, width, f64, fill: .nan).map(\.bitPattern) == whole.map(\.bitPattern), "\(name) \(size): Float64 bands")
                #expect(tiled(61, 97, f64, fill: .nan).map(\.bitPattern) == whole.map(\.bitPattern), "\(name) \(size): Float64 tiles")
                #expect(tiled(512, width, f32, fill: .nan).map(\.bitPattern) == twin.map(\.bitPattern), "\(name) \(size): twin bands")
                #expect(tiled(61, 97, f32, fill: .nan).map(\.bitPattern) == twin.map(\.bitPattern), "\(name) \(size): twin tiles")
                // A region of the frame (another image origin): the same values at the same output pixels.
                let region = frame.at(originX: x0 + 37, originY: y0 + 101)
                let regionSpec = GrainFieldSpec(seed: Self.seed, size: size, roughness: roughness, frame: region, version: 5)
                let part = GrainFieldV5Float.values(regionSpec, plan: plan, x: x0 + 37, y: y0 + 101, width: 50, height: 40)
                var expected: [Float] = []
                for row in 101..<141 { expected += twin[(row * width + 37)..<(row * width + 87)] }
                #expect(part.map(\.bitPattern) == expected.map(\.bitPattern), "\(name) \(size): region")
                // Re-import / virtual copy: a new model and plan from the same values give the same bits.
                let again = GrainFieldV5Float.values(spec, plan: GrainV5Model(amount: 30, size: size, roughness: roughness).plan, x: x0, y: y0, width: width, height: height)
                #expect(again.map(\.bitPattern) == twin.map(\.bitPattern), "\(name) \(size): re-import")
                // The twin is float32 rounding of the definition.
                let error = zip(twin, whole).map { abs(Double($0) - $1) }.max() ?? .infinity
                #expect(error < 1e-3, "\(name) \(size): twin vs Float64 \(error)")
            }
        }
    }

    // MARK: Halos and lattice memory

    @Test("Halos: every setting's blur halo is at most the declared bound 15 (= ViewGeometry.grainV5BlurHaloBound); the 100 % region halo is recipe-aware and unchanged for other recipes")
    func halos() throws {
        var largest = 0
        for size in 0...100 {
            for roughness in stride(from: 0, through: 100, by: 5) {
                for amount in [1, 30, 100] {
                    let model = GrainV5Model(amount: amount, size: size, roughness: roughness)
                    largest = max(largest, model.blurHalo)
                    #expect((model.blurHalo > 0) == (size > 30), "blur active iff Size > 30 (Amount > 0): \(model)")
                }
            }
            #expect(GrainV5Model(amount: 0, size: size, roughness: 50).blurHalo == 0)
        }
        #expect(largest == GrainV5Model.maximumBlurHalo && largest == ViewGeometry.grainV5BlurHaloBound)
        #expect(ViewGeometry.outputOperatorHalo(for: DevelopValues.identity) == ViewGeometry.outputOperatorHalo)
        var v4 = DevelopValues.identity
        v4.grain = try GrainValues(amount: 50, size: 60, roughness: 50, seed: Self.seed, version: 4)
        #expect(ViewGeometry.outputOperatorHalo(for: v4) == 4, "grain v4 is pointwise")
        #expect(DevelopRenderEngine.declaredExportHalo(v4, imageWidth: 6960, imageHeight: 4640) == 0)
    }

    @Test("Ruling Q1 measurement: the float32 lattice bytes of a 32 MP export frame and of a 100 % region (reported)")
    func latticeMemory() throws {
        var report: [[String: Any]] = []
        let r7 = EffectsFrame.whole(imageWidth: 6960, imageHeight: 4640)
        // A 100 % region: a 2560 x 1600 canvas plus the pan margin (512) on each side, plus the recipe-aware halo.
        let margin = ViewGeometry.panMargin + ViewGeometry.outputOperatorHalo + ViewGeometry.grainV5BlurHaloBound
        let regions: [(String, Int, Int, Int, Int)] = [
            ("32 MP export, whole frame in one request", 0, 0, 6960, 4640),
            ("100 % region (2560x1600 canvas + pan margin + halo)", 2000, 1500, 2560 + 2 * margin, 1600 + 2 * margin),
            ("tiled export band (512 rows x full width)", 0, 2048, 6960, 512),
        ]
        for (size, roughness) in [(100, 65), (47, 65), (20, 38)] {
            let plan = GrainV5Model(amount: 30, size: size, roughness: roughness).plan
            let spec = GrainFieldSpec(seed: Self.seed, size: size, roughness: roughness, frame: r7, version: 5)
            let float32 = GrainFieldV5Float32Plan(plan, spec: spec)
            for (name, x, y, width, height) in regions {
                let region = GrainFieldV4Region(spec, x: x, y: y, width: width, height: height)
                let lattice = float32.latticeBytes(region), sums = float32.sumBytes(region, stepY: 1)
                #expect(lattice <= 2 * (width + 30) * (height + 30) * 4)
                report.append(["case": name, "size": size, "roughness": roughness, "pixels": width * height, "latticeBytes": lattice,
                               "latticeMiB": Double(lattice) / 1_048_576, "horizontalSumBytes": sums, "fieldImageBytes": width * height * 4])
            }
        }
        writeADR144GrainEvidence("lattice-memory.json", ["note": "ruling Q1: float32 lattice of both octaves for the region one field request covers (CPU-generated, shared buffer); horizontal sums per 256-row band",
                                                         "cases": report])
    }

    // MARK: D-G1 report

    /// numpy-like radial PSD statistics of a square field: the centroid and the normalised 32-bin radial distribution.
    static func radial(_ g: [Double], _ n: Int) -> (centroid: Double, bins: [Double]) {
        let mean = g.reduce(0, +) / Double(g.count)
        let centred = g.map { $0 - mean }
        // Separable DFT: rows, then columns.
        var re = [Double](repeating: 0, count: n * n), im = [Double](repeating: 0, count: n * n)
        let cosines = (0..<n).map { k in (0..<n).map { cos(-2 * Double.pi * Double(k * $0) / Double(n)) } }
        let sines = (0..<n).map { k in (0..<n).map { sin(-2 * Double.pi * Double(k * $0) / Double(n)) } }
        for y in 0..<n {
            for k in 0..<n {
                var r = 0.0, i = 0.0
                for x in 0..<n { r += centred[y * n + x] * cosines[k][x]; i += centred[y * n + x] * sines[k][x] }
                re[y * n + k] = r; im[y * n + k] = i
            }
        }
        var power = [Double](repeating: 0, count: n * n)
        for kx in 0..<n {
            for ky in 0..<n {
                var r = 0.0, i = 0.0
                for y in 0..<n {
                    let a = re[y * n + kx], b = im[y * n + kx], c = cosines[ky][y], s = sines[ky][y]
                    r += a * c - b * s; i += a * s + b * c
                }
                power[ky * n + kx] = r * r + i * i
            }
        }
        func frequency(_ k: Int) -> Double { Double(k < (n + 1) / 2 ? k : k - n) / Double(n) }
        var total = 0.0, weighted = 0.0
        var bins = [Double](repeating: 0, count: 32)
        let edge = 0.5 * 2.0.squareRoot() / 32
        for ky in 0..<n {
            for kx in 0..<n {
                let f = (frequency(ky) * frequency(ky) + frequency(kx) * frequency(kx)).squareRoot()
                guard f > 0 else { continue }
                let p = power[ky * n + kx]
                total += p; weighted += f * p
                bins[min(31, Int(f / edge))] += p
            }
        }
        return (weighted / total, bins.map { $0 / total })
    }

    @Test("D-G1 report (Q6, not gated): the reduced-surface field (sigma_eff per DoG component, full-resolution n0/n1) against the box-averaged full-resolution field: sigma, centroid and TV")
    func reducedSurfaceReport() throws {
        var report: [[String: Any]] = []
        let side = 64
        for factor in [2, 3] {
            for (size, roughness) in [(0, 0), (18, 36), (25, 50), (47, 65), (100, 100)] {
                let full = EffectsFrame.whole(imageWidth: side * factor, imageHeight: side * factor)
                let fit = EffectsFrame.whole(imageWidth: side, imageHeight: side, sourceWidth: side * factor, sourceHeight: side * factor)
                let plan = GrainV5Model(amount: 30, size: size, roughness: roughness).plan
                let fine = GrainFieldV5.values(GrainFieldSpec(seed: Self.seed, size: size, roughness: roughness, frame: full, version: 5), plan: plan,
                                               x: 0, y: 0, width: side * factor, height: side * factor)
                var averaged = [Double](repeating: 0, count: side * side)
                for y in 0..<(side * factor) { for x in 0..<(side * factor) { averaged[(y / factor) * side + x / factor] += fine[y * side * factor + x] } }
                averaged = averaged.map { $0 / Double(factor * factor) }
                let coarse = GrainFieldV5.values(GrainFieldSpec(seed: Self.seed, size: size, roughness: roughness, frame: fit, version: 5), plan: plan,
                                                 x: 0, y: 0, width: side, height: side)
                func deviation(_ v: [Double]) -> Double {
                    let mean = v.reduce(0, +) / Double(v.count)
                    return (v.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(v.count)).squareRoot()
                }
                let a = Self.radial(coarse, side), b = Self.radial(averaged, side)
                let tv = 0.5 * zip(a.bins, b.bins).map { abs($0 - $1) }.reduce(0, +)
                #expect(coarse.allSatisfy { $0.isFinite })
                report.append(["downsample": factor, "size": size, "roughness": roughness, "sigmaRatio": deviation(coarse) / deviation(averaged),
                               "centroidRatio": a.centroid / b.centroid, "psdTV": tv])
            }
        }
        writeADR144GrainEvidence("D-G1-report.json", ["note": "declared approximation D-G1 (ruling Q6), reported like v4's L-PE, not gated; 100 % and export are exact",
                                                      "cases": report])
    }
}
