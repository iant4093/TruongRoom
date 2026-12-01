import Foundation
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 packet P2 evidence (optional): JSON files in `TR_ADR144_EVIDENCE` when it is set, prefixed `P2-`.
func writeADR144PresenceEvidence(_ name: String, _ object: Any) {
    guard let folder = ProcessInfo.processInfo.environment["TR_ADR144_EVIDENCE"], !folder.isEmpty,
          JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    let url = URL(fileURLWithPath: folder, isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try? data.write(to: url.appending(path: "P2-" + name))
}

/// The VP-b⁺ golden (`Tests/Fixtures/adr144/vibrance-golden.json`, schema `adr144-vibrance-golden/1`): the frozen
/// `cv7.VP('b').apply` on 2,113 synthetic linear-ProPhoto inputs at Vibrance +1…+100; outside the lab domain
/// `expected` is the input (D-V2, ruling Q3).
struct VibranceGolden {
    struct Case {
        let vibrance: Int
        let expected: [Oklab.Vector]
    }

    let inputs: [Oklab.Vector]
    let kinds: [String]
    let outside: Set<Int>
    let cases: [Case]
    let constants: [String: Double]
    let luminanceWeights: [Double]
    let thresholds: [String: Double]

    static func load() throws -> VibranceGolden {
        let url = repositoryRoot.appending(path: "Tests/Fixtures/adr144/vibrance-golden.json")
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json["schema"] as? String == "adr144-vibrance-golden/1")
        func vectors(_ any: Any?) throws -> [Oklab.Vector] {
            try #require(any as? [[Double]]).map { Oklab.Vector($0[0], $0[1], $0[2]) }
        }
        var cases: [Case] = []
        for entry in try #require(json["cases"] as? [[String: Any]]) {
            cases.append(Case(vibrance: try #require(entry["vibrance"] as? Int), expected: try vectors(entry["expected"])))
        }
        return VibranceGolden(
            inputs: try vectors(json["inputs"]), kinds: try #require(json["inputKinds"] as? [String]),
            outside: Set(try #require(json["outsideLabDomain"] as? [Int])), cases: cases,
            constants: try #require(json["constants"] as? [String: Double]),
            luminanceWeights: try #require(json["luminanceWeights"] as? [Double]),
            thresholds: try #require(json["thresholds"] as? [String: Double]))
    }

    /// Linear Rec.2020 of a golden ProPhoto vector (the operator's inverse matrix, Float64).
    static func rec2020(_ p: Oklab.Vector) -> Oklab.Vector { PresenceV2Operator.fromProPhoto(p) }
}

/// Values at presence version 2 (the switch on for the construction: works before and after packet P1's gate).
func presenceV2Values(saturation: Int = 0, vibrance: Int) throws -> PresenceValues {
    try ProcessBump2.$testOverride.withValue(true) { try PresenceValues(saturation: saturation, vibrance: vibrance, version: 2) }
}

func vibranceBitEqual(_ a: Oklab.Vector, _ b: Oklab.Vector) -> Bool {
    a.x.bitPattern == b.x.bitPattern && a.y.bitPattern == b.y.bitPattern && a.z.bitPattern == b.z.bitPattern
}

/// ADR-144 packet P2, PLAN §8.1 A-U1 and the CPU parts of A-U5/A-U6 for `presence` version 2 (VP-b⁺).
@Suite("ADR-144 P2: presence v2 (VP-b⁺) CPU reference against the frozen golden")
struct ADR144PresenceV2Tests {
    static let bound = 1e-12

    @Test("The generated table carries the golden's 13 constants, YW and thresholds exactly")
    func constants() throws {
        let golden = try VibranceGolden.load()
        typealias T = ProcessBump2Tables.Vibrance
        let c = golden.constants
        #expect(c.count == 13)
        let pairs: [(String, Double)] = [
            ("gp", T.gp), ("v_V0p", T.vV0p), ("v_ep", T.vEp), ("v_dp", T.vDp), ("v_mup", T.vMup), ("v_hs", T.vHs), ("v_wb", T.vWb),
        ] + (0..<6).map { ("hn\($0)", T.hueGains[$0]) }
        for (name, value) in pairs { #expect(c[name] == value, "\(name): \(String(describing: c[name])) vs \(value)") }
        #expect(golden.luminanceWeights == T.luminanceWeights)
        #expect(golden.thresholds["yThreshold"] == T.yThreshold && golden.thresholds["yFloor"] == T.yFloor)
    }

    @Test("A-U1: Float64 VP-b⁺ within 1e-12 of the golden on in-domain cases; D-V2 cases equal the input exactly")
    func golden() throws {
        let golden = try VibranceGolden.load()
        #expect(golden.cases.map(\.vibrance) == [1, 5, 10, 12, 18, 20, 25, 30, 50, 100])
        var report: [[String: Any]] = []
        var overall = 0.0
        for item in golden.cases {
            let slider = PresenceV2Operator.slider(vibrance: item.vibrance)
            var worst = 0.0, worstIndex = -1, outsideMismatch = 0, inDomain = 0
            for (index, input) in golden.inputs.enumerated() {
                let got = PresenceV2Operator.vibrancePositive(proPhoto: input, slider: slider)
                let want = item.expected[index]
                if golden.outside.contains(index) {
                    if !(vibranceBitEqual(got, input) && vibranceBitEqual(want, input)) { outsideMismatch += 1 }
                    continue
                }
                inDomain += 1
                let error = max(abs(got.x - want.x), abs(got.y - want.y), abs(got.z - want.z))
                if !(error <= worst) { worst = error; worstIndex = index }
            }
            #expect(worst <= Self.bound, "Vibrance +\(item.vibrance): worst |Δ| \(worst) at input \(worstIndex) (\(golden.kinds[max(worstIndex, 0)]))")
            #expect(outsideMismatch == 0, "Vibrance +\(item.vibrance): \(outsideMismatch) D-V2 cases differ from the input")
            overall = max(overall, worst)
            report.append(["vibrance": item.vibrance, "worstAbs": worst, "inDomain": inDomain, "outside": golden.outside.count])
        }
        print("ADR-144 P2 A-U1: worst CPU |Δ| \(overall) over \(golden.cases.count) cases × \(golden.inputs.count) inputs")
        writeADR144PresenceEvidence("A-U1-cpu-golden.json", ["cases": report, "worstAbs": overall, "bound": Self.bound])
    }

    @Test("A-U1: the domain helper agrees with the golden's outside list (ProPhoto and Rec.2020 entry points)")
    func domainHelper() throws {
        let golden = try VibranceGolden.load()
        for (index, input) in golden.inputs.enumerated() {
            #expect(PresenceV2Operator.isOutsideLabDomain(proPhoto: input) == golden.outside.contains(index), "input \(index) \(golden.kinds[index])")
        }
        // Rec.2020 red, an in-gamut working colour, is outside the lab domain (ProPhoto blue −0.00234) and passes unchanged.
        let red = Oklab.Vector(1, 0, 0)
        #expect(PresenceV2Operator.isOutsideLabDomain(rec2020: red))
        #expect(!PresenceV2Operator.isOutsideLabDomain(rec2020: Oklab.Vector(0.4, 0.3, 0.2)))
        #expect(PresenceV2Operator.isOutsideLabDomain(proPhoto: Oklab.Vector(.nan, 0.2, 0.3)))
        #expect(PresenceV2Operator.isOutsideLabDomain(proPhoto: Oklab.Vector(.infinity, 0.2, 0.3)))
        for v in [1, 30, 100] {
            let op = PresenceV2Operator(try presenceV2Values(vibrance: v))
            #expect(vibranceBitEqual(op.apply(red), red), "Rec.2020 red at +\(v)")
        }
    }

    @Test("A-U1: Vibrance 0 is the identity bit for bit (slider 0, operator, every golden input and its Rec.2020 form)")
    func vibranceZeroIdentity() throws {
        let golden = try VibranceGolden.load()
        #expect(PresenceV2Operator.slider(vibrance: 0) == 0)
        let op = PresenceV2Operator(try presenceV2Values(vibrance: 0))
        #expect(!op.usesVibrancePositive)
        for input in golden.inputs {
            #expect(vibranceBitEqual(PresenceV2Operator.vibrancePositive(proPhoto: input, slider: 0), input))
            let rgb = VibranceGolden.rec2020(input)
            #expect(vibranceBitEqual(PresenceV2Operator.vibrancePositive(rec2020: rgb, slider: 0), rgb))
            #expect(vibranceBitEqual(op.apply(rgb), rgb))
        }
        // A ProPhoto neutral (s = 0) is unchanged at every Vibrance, bit for bit. A Rec.2020 gray is neutral in ProPhoto
        // only up to the matrices' rounding (s ~ 1e-16), so it changes by no more than that.
        for v in [1, 50, 100] {
            let slider = PresenceV2Operator.slider(vibrance: v)
            for g in [1e-6, 0.18, 1.0, 4.0] {
                let gray = Oklab.Vector(g, g, g)
                #expect(vibranceBitEqual(PresenceV2Operator.vibrancePositive(proPhoto: gray, slider: slider), gray))
                let out = PresenceV2Operator.vibrancePositive(rec2020: gray, slider: slider)
                #expect(max(abs(out.x - g), abs(out.y - g), abs(out.z - g)) <= 1e-14 * g, "Rec.2020 gray \(g) at +\(v): \(out)")
            }
        }
    }

    @Test("A-U5 (CPU): Vibrance ≤ 0 is version 1's operator exactly; Vibrance > 0 is VP-b⁺ then v1 Saturation (D-V1)")
    func composition() throws {
        var generator = VibranceRandom(seed: 0xADE1_4402)
        let pixels = (0..<2000).map { _ in Oklab.Vector(generator.next(-0.2, 1.6), generator.next(-0.2, 1.6), generator.next(-0.2, 1.6)) }
        for (s, v) in [(0, -20), (10, -20), (-30, 0), (40, -100), (100, 0), (-100, -5)] {
            let v2 = try presenceV2Values(saturation: s, vibrance: v)
            let v1 = try PresenceValues(saturation: s, vibrance: v, version: 1)
            let op2 = PresenceV2Operator(v2), op1 = PresenceOperator(v1)
            #expect(pixels.allSatisfy { vibranceBitEqual(op2.apply($0), op1.apply($0)) }, "s \(s) v \(v)")
        }
        for (s, v) in [(25, 30), (-40, 50), (100, 10)] {
            let op = PresenceV2Operator(try presenceV2Values(saturation: s, vibrance: v))
            let saturation = PresenceOperator(try PresenceValues(saturation: s, vibrance: 0))
            let slider = PresenceV2Operator.slider(vibrance: v)
            #expect(pixels.allSatisfy { vibranceBitEqual(op.apply($0), saturation.apply(PresenceV2Operator.vibrancePositive(rec2020: $0, slider: slider))) },
                    "s \(s) v \(v)")
        }
    }

    @Test("A-U6 (CPU): finite on golden, random and extreme inputs; chroma non-decreasing in Vibrance on a hue sweep (report only)")
    func safety() throws {
        let golden = try VibranceGolden.load()
        var generator = VibranceRandom(seed: 0xADE1_4403)
        var inputs = Self.extremeInputs()
        inputs += golden.inputs.map(VibranceGolden.rec2020)
        inputs += (0..<5000).map { _ in Oklab.Vector(generator.next(-1, 1e3), generator.next(-1, 1e3), generator.next(-1, 1e3)) }
        var nonFinite = 0, evaluated = 0
        for (s, v) in [(0, 1), (0, 30), (0, 100), (-100, 100), (100, 100), (50, 5), (0, -100), (100, -100)] {
            let op = PresenceV2Operator(try presenceV2Values(saturation: s, vibrance: v))
            for input in inputs {
                let out = op.apply(input)
                evaluated += 1
                if !(out.x.isFinite && out.y.isFinite && out.z.isFinite) { nonFinite += 1 }
            }
        }
        #expect(nonFinite == 0, "\(nonFinite) of \(evaluated) outputs are not finite")
        let sweep = Self.monotoneSweep()
        print("ADR-144 P2 A-U6 monotone sweep (report only): \(sweep)")
        writeADR144PresenceEvidence("A-U6-cpu.json", ["evaluated": evaluated, "nonFinite": nonFinite, "monotoneSweep": sweep])
    }

    /// ±1e3, 1e-30, negatives, mixed signs, zeros and neutrals (no NaN inputs).
    static func extremeInputs() -> [Oklab.Vector] {
        let values: [Double] = [1e3, -1e3, 1e-30, -1e-30, 0, 1, -1, 0.5, 1e-6, 4, -0.01]
        var result: [Oklab.Vector] = []
        for a in values { for b in values { for c in values { result.append(Oklab.Vector(a, b, c)) } } }
        return result
    }

    /// Oklab chroma of the Rec.2020 output against Vibrance 0…100 (step 5) on a ProPhoto hue sweep (every 5°, HSV s 0.2,
    /// 0.5, 0.8, value 0.5): the number of steps where chroma decreases, and the largest decrease. Report only.
    static func monotoneSweep() -> [String: Any] {
        var decreases = 0, steps = 0, largest = 0.0
        for hue in stride(from: 0.0, to: 360.0, by: 5.0) {
            for s in [0.2, 0.5, 0.8] {
                let p = hsvToRGB(hue, s, 0.5)
                let rgb = PresenceV2Operator.fromProPhoto(p)
                var previous = Oklab.chroma(Oklab.lab(fromRGB: rgb))
                for v in stride(from: 5, through: 100, by: 5) {
                    let out = PresenceV2Operator.vibrancePositive(rec2020: rgb, slider: PresenceV2Operator.slider(vibrance: v))
                    let chroma = Oklab.chroma(Oklab.lab(fromRGB: out))
                    steps += 1
                    if chroma < previous { decreases += 1; largest = max(largest, previous - chroma) }
                    previous = chroma
                }
            }
        }
        return ["steps": steps, "decreasingSteps": decreases, "largestDecrease": largest]
    }

    /// `cv2lib.hsv_to_rgb` for one colour.
    static func hsvToRGB(_ h: Double, _ s: Double, _ v: Double) -> Oklab.Vector {
        let t = PresenceV2Operator.pyMod(h, 360) / 60
        let i = Int(t.rounded(.down)) % 6, f = t - t.rounded(.down)
        let p = v * (1 - s), q = v * (1 - s * f), u = v * (1 - s * (1 - f))
        switch i {
        case 0: return Oklab.Vector(v, u, p)
        case 1: return Oklab.Vector(q, v, p)
        case 2: return Oklab.Vector(p, v, u)
        case 3: return Oklab.Vector(p, q, v)
        case 4: return Oklab.Vector(u, p, v)
        default: return Oklab.Vector(v, p, q)
        }
    }
}

/// A small deterministic generator (SplitMix64) for test inputs.
struct VibranceRandom {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func next(_ low: Double, _ high: Double) -> Double {
        low + (high - low) * Double(nextUInt64() >> 11) / Double(1 << 53)
    }
}
