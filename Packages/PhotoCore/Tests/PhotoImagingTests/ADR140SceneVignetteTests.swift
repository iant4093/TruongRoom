import CoreImage
import Foundation
import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-140 packet P3c, A-U1 for VG-1 and L: the Float64 CPU reference reproduces every golden of the PG packet
/// (Tests/Fixtures/adr140/{l,vg1}-golden.json, evaluated by the frozen lab code `vop.py`/`lcurve.py` on synthetic inputs)
/// to ≤ 1e-7 relative (numpy vs Foundation transcendentals), and A-U7's identities hold.
@Suite("ADR-140 VG-1 CPU reference against the frozen goldens")
struct ADR140SceneVignetteTests {
    static func golden(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: repositoryRoot.appending(path: "Tests/Fixtures/adr140/\(name)"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func numbers(_ any: Any?) -> [Double] { (any as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue } ?? [] }
    static func number(_ any: Any?) -> Double { (any as? NSNumber)?.doubleValue ?? .nan }

    /// |a − b| ≤ tolerance · max(|b|, floor).
    static func close(_ a: Double, _ b: Double, relative tolerance: Double = 1e-7, floor: Double = 1e-12) -> Bool {
        abs(a - b) <= tolerance * max(abs(b), floor)
    }

    @Test("L and L⁻¹ at 400 points each, below and above the 81-knot table")
    func response() throws {
        let g = try Self.golden("l-golden.json")
        let fwd = try #require(g["fwd"] as? [String: Any]), inv = try #require(g["inv"] as? [String: Any])
        let u = Self.numbers(fwd["u"]), l = Self.numbers(fwd["L"]), y = Self.numbers(inv["y"]), li = Self.numbers(inv["Linv"])
        #expect(u.count == 400 && y.count == 400)
        var worst = 0.0
        for (x, expected) in zip(u, l) {
            let got = SceneResponse.forward(x)
            worst = max(worst, abs(got - expected) / expected)
            #expect(Self.close(got, expected), "L(\(x))")
        }
        for (x, expected) in zip(y, li) {
            let got = SceneResponse.inverse(x)
            worst = max(worst, abs(got - expected) / expected)
            #expect(Self.close(got, expected), "L⁻¹(\(x))")
        }
        #expect(worst <= 1e-7, "worst relative \(worst)")
    }

    @Test("Weight: γ, k, the re-tabulated Feather table, the radius and w at 40 points for 30 settings; the DESIGN §5.7 example")
    func weight() throws {
        let g = try Self.golden("vg1-golden.json")
        let points = try #require(g["weightPoints"] as? [String: Any])
        let us = Self.numbers(points["u"]), vs = Self.numbers(points["v"])
        let settings = try #require(g["weight"] as? [[String: Any]])
        #expect(settings.count == 30 && us.count == 40)
        for s in settings {
            let label = "A \(Self.number(s["amount"])) M \(Self.number(s["midpoint"])) F \(Self.number(s["feather"])) Rd \(Self.number(s["roundness"]))"
            let op = SceneVignetteOperator(amount: Self.number(s["amount"]), midpoint: Self.number(s["midpoint"]), feather: Self.number(s["feather"]),
                                           roundness: Self.number(s["roundness"]), highlights: Self.number(s["highlights"]),
                                           style: Int(Self.number(s["style"])))
            let width = Self.number(s["frameWidth"]), height = Self.number(s["frameHeight"])
            #expect(Self.close(op.gamma, Self.number(s["gamma"])) && Self.close(op.k, Self.number(s["k"]), floor: 1e-9), "\(label)")
            let table = Self.numbers(s["featherTable"])
            #expect(table.count == 64 && zip(op.featherTable, table).allSatisfy { Self.close($0, $1, floor: 1e-9) }, "\(label) feather table")
            let radius = Self.numbers(s["radius"]), w = Self.numbers(s["w"])
            for i in 0..<40 {
                #expect(Self.close(op.radius(u: us[i], v: vs[i], width: width, height: height), radius[i], floor: 1e-9), "\(label) r \(i)")
                #expect(Self.close(op.weight(u: us[i], v: vs[i], width: width, height: height), w[i], floor: 1e-9), "\(label) w \(i)")
            }
        }
        let example = try #require(g["designExample"] as? [String: Any])
        let op = SceneVignetteOperator(amount: -9, midpoint: 42, feather: 70)
        let w = op.weight(u: 1, v: 1, width: 3, height: 2)
        #expect(w == 1 && Self.close(1 - op.k * w, Self.number(example["g"])) && abs(1 - op.k - 0.82018) < 5e-6)
    }

    @Test("R_c for 200 scene triples × 12 settings × E ∈ {−1, 0, +1.2} (Style 3 at E = 0), and the §5.6 edge cases with the product rules")
    func ratio() throws {
        let g = try Self.golden("vg1-golden.json")
        let inputs = try #require(g["ratioInputs"] as? [String: Any])
        let triples = try #require(inputs["u"] as? [Any]).map { Self.numbers($0) }, ws = Self.numbers(inputs["w"])
        let rows = try #require(g["ratio"] as? [[String: Any]])
        #expect(triples.count == 200 && rows.count == 32)
        var worst = 0.0
        for row in rows {
            let op = SceneVignetteOperator(amount: Self.number(row["amount"]), highlights: Self.number(row["highlights"]), style: Int(Self.number(row["style"])))
            let e = Self.number(row["exposure"]), expected = Self.numbers(row["R"])
            for (index, u) in triples.enumerated() {
                let got = op.frozenRatio(u: u, w: ws[index], exposure: e)
                for c in 0..<3 {
                    let want = expected[index * 3 + c]
                    worst = max(worst, abs(got[c] - want) / max(abs(want), 1e-12))
                    #expect(Self.close(got[c], want, floor: 1e-9), "A \(op.amount) H \(op.highlights) S \(op.style) E \(e) #\(index) c\(c)")
                }
                // The product form equals the frozen ratio away from the black limit (these inputs never reach it).
                let product = op.factor(u: u, w: ws[index], exposure: e)
                #expect(product.lift == [0, 0, 0] && zip(product.ratio, got).allSatisfy { Self.close($0, $1, relative: 1e-12, floor: 1e-12) || op.style == 3 })
            }
        }
        #expect(worst <= 1e-7, "worst relative \(worst)")
        let edges = try #require(g["edge"] as? [[String: Any]])
        let edgeInputs = try #require((g["edgeInputs"] as? [String: Any])?["u"] as? [Any]).map { Self.numbers($0) }
        for row in edges {
            let op = SceneVignetteOperator(amount: Self.number(row["amount"]), highlights: Self.number(row["highlights"]), style: Int(Self.number(row["style"])))
            let e = Self.number(row["exposure"]), w = Self.number(row["w"])
            let frozen = Self.numbers(row["frozenR"]), productR = Self.numbers(row["productR"]), lift = Self.numbers(row["productAbsoluteLift"])
            for (index, u) in edgeInputs.enumerated() {
                let got = op.frozenRatio(u: u, w: w, exposure: e), product = op.factor(u: u, w: w, exposure: e)
                for c in 0..<3 {
                    let label = "edge A \(op.amount) H \(op.highlights) E \(e) w \(w) #\(index) c\(c)"
                    #expect(Self.close(got[c], frozen[index * 3 + c], relative: 1e-6, floor: 1e-9), "\(label) frozen")
                    #expect(Self.close(product.ratio[c], productR[index * 3 + c], relative: 1e-6, floor: 1e-9), "\(label) product R")
                    #expect(abs(product.lift[c] - lift[index * 3 + c]) <= 1e-12 + 1e-6 * abs(lift[index * 3 + c]), "\(label) lift")
                }
            }
        }
    }

    @Test("A-U7: Amount 0 is the identity (no node: the operator returns s); R = 1 where L(2^E u) < 2^-20; the gain never falls below 2^-8")
    func identities() {
        let zero = SceneVignetteOperator(amount: 0, midpoint: 42, feather: 70, roundness: 30, highlights: 50)
        #expect(zero.scene([0.1, 0.2, 0.3], w: 1) == [0.1, 0.2, 0.3] && zero.factor(u: [0.1, 0.2, 0.3], w: 1, exposure: 1).ratio == [1, 1, 1])
        let dark = SceneVignetteOperator(amount: -100, midpoint: 0, feather: 0)
        let tiny = dark.factor(u: [1e-9, -0.01, 0], w: 1, exposure: -2)
        #expect(tiny.ratio == [1, 1, 1] && tiny.lift == [0, 0, 0])
        #expect(dark.scene([1, 1, 1], w: 1).allSatisfy { $0 >= SceneVignetteOperator.gainFloor })
        let bright = SceneVignetteOperator(amount: 50)
        let lifted = bright.factor(u: [0, 0, 0], w: 1, exposure: 0)
        #expect(lifted.ratio == [1, 1, 1] && lifted.lift.allSatisfy { $0 > 0 })
    }
}
