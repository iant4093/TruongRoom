import Foundation
import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-140 packet P3c, A-U1's E-SAFE port: `e-vignette-2026-11-14/frozen/safety.py` (sha be6fa7d3…, frozen outcome
/// `safety-E-SAFE.json` c59361a0…: PASS) on the Swift reference, check for check: finite output; identity at Amount 0;
/// output non-decreasing in the input (a 0…1 ramp at the corner and at mid radius); |effect| non-decreasing along 8 rays
/// and in |Amount|; continuity of every slider on its 1-step grid. The grid is the frozen one: every third of
/// 9 × 9 × 5 × 3 × 3 (Midpoint, Feather, Roundness, Highlights, Style) settings × 17 amounts = 20,655 operators.
@Suite("ADR-140 E-SAFE port: VG-1 safety on the frozen grid")
struct ADR140SceneSafetyTests {
    static let width = 3000.0, height = 2000.0

    @Test("E-SAFE: 20,655 settings, no failure of any kind (the frozen lab outcome is PASS)")
    func safety() throws {
        let amounts = (Array(stride(from: -100, through: 100, by: 25)) + [-30, -15, -9, -3, -2, 2, 15, 30])
            .enumerated().sorted { abs($0.element) != abs($1.element) ? abs($0.element) < abs($1.element) : $0.offset < $1.offset }.map(\.element)
        var geometry: [(m: Int, f: Int, rd: Int, h: Int, st: Int)] = []
        for m in [0, 25, 35, 42, 45, 50, 65, 75, 100] {
            for f in [0, 25, 35, 50, 70, 72, 75, 78, 100] {
                for rd in [-100, -30, 0, 30, 100] {
                    for h in [0, 30, 100] {
                        for st in [1, 2, 3] { geometry.append((m, f, rd, h, st)) }
                    }
                }
            }
        }
        let ramp = (0...256).map { Double($0) / 256 }
        let rays = (0..<8).map { t -> (Double, Double) in let a = Double(t) * Double.pi / 2 / 7; return (cos(a), sin(a)) }
        let radii = (0...40).map { Double($0) / 40 }
        var failures: [String: Int] = [:]
        var checked = 0
        var featherCache: [Int: [Double]] = [:]
        for (index, g) in geometry.enumerated() where index % 3 == 0 {
            var previous: (effect: Double, sign: Int)?
            for a in amounts {
                let table = featherCache[g.f] ?? SceneVignetteOperator.featherTable(Double(g.f))
                featherCache[g.f] = table
                let op = SceneVignetteOperator(amount: Double(a), midpoint: Double(g.m), feather: Double(g.f), roundness: Double(g.rd),
                                               highlights: Double(g.h), style: g.st, featherTable: table)
                checked += 1
                for uu in [1.0, 0.6] {
                    var last = -Double.infinity
                    for y in ramp {
                        let o = op.applyRendered([y, y, y], u: uu, v: uu, width: Self.width, height: Self.height)
                        if !o.allSatisfy(\.isFinite) { failures["nonfinite", default: 0] += 1 }
                        if a == 0, o.contains(where: { abs($0 - y) > 1e-9 }) { failures["identity", default: 0] += 1 }
                        if o[1] - last < -1e-7 { failures["mono_input", default: 0] += 1 }
                        last = o[1]
                    }
                }
                for (cx, cy) in rays {
                    var lastEffect = -Double.infinity
                    for r in radii {
                        let o = op.applyRendered([0.18, 0.18, 0.18], u: r * cx, v: r * cy, width: Self.width, height: Self.height)
                        let effect = abs(log2(o[1] / 0.18))
                        if effect - lastEffect < -1e-6 { failures["mono_r", default: 0] += 1; break }
                        lastEffect = effect
                    }
                }
                let corner = op.applyRendered([0.18, 0.18, 0.18], u: 1, v: 1, width: Self.width, height: Self.height)
                let effect = abs(log2(corner[1] / 0.18)), sign = a.signum()
                if let previous, sign == previous.sign, effect < previous.effect - 1e-6 { failures["mono_amount", default: 0] += 1 }
                previous = a != 0 ? (effect, sign) : nil
            }
        }
        // Continuity per slider (corner and (0.7, 0.5), mid grey), on 1-step grids; a jump is a step larger than three times
        // the larger neighbouring step plus 1e-4.
        func value(amount: Double = 0, midpoint: Double = 50, feather: Double = 50, roundness: Double = 0, highlights: Double = 0) -> Double {
            let op = SceneVignetteOperator(amount: amount, midpoint: midpoint, feather: feather, roundness: roundness, highlights: highlights)
            return op.applyRendered([0.18, 0.18, 0.18], u: 1, v: 1, width: Self.width, height: Self.height)[1]
                + op.applyRendered([0.18, 0.18, 0.18], u: 0.7, v: 0.5, width: Self.width, height: Self.height)[1]
        }
        let sliders: [(String, [Double], (Double) -> Double)] = [
            ("amount", (-100...100).map(Double.init), { value(amount: $0, midpoint: 50, feather: 50) }),
            ("midpoint", (0...100).map(Double.init), { value(amount: -30, midpoint: $0, feather: 72) }),
            ("feather", (0...100).map(Double.init), { value(amount: -30, midpoint: 45, feather: $0) }),
            ("roundness", (-100...100).map(Double.init), { value(amount: -30, roundness: $0) }),
            ("highlights", (0...100).map(Double.init), { value(amount: -30, highlights: $0) }),
        ]
        for (name, range, f) in sliders {
            let values = range.map(f)
            let steps = zip(values, values.dropFirst()).map { abs($1 - $0) }
            for i in 1..<(steps.count - 1) where steps[i] > 3 * max(steps[i - 1], steps[i + 1]) + 1e-4 {
                failures["jump \(name)", default: 0] += 1
            }
        }
        #expect(checked == 20_655, "settings checked \(checked)")
        #expect(failures.isEmpty, "\(failures)")
    }
}
