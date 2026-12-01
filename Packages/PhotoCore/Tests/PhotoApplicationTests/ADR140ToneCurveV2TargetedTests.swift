import Foundation
import PhotoContracts
@_spi(Testing) import PhotoDomain
import Testing
@testable import PhotoApplication

/// ADR-140 packet P4: the Targeted Adjustment Tool reads version 2's axis for a version-2 tone curve (plan §3.3
/// "TAT"): the sample's tone is V5-PC's (ProPhoto clipped to [0, 1], ROMM luminance, sRGB-encoded) and an inserted
/// knot lies on the natural spline version 2 renders. Version 1 is unchanged and stays the default.
@Suite("ADR-140 P4: targeted tone curve on version 2's axis")
struct ADR140ToneCurveV2TargetedTests {
    static func knots(_ pairs: [(Int, Int)]) -> [CurveKnot] { pairs.map { CurveKnot(x: $0.0, y: $0.1) } }
    static let k5 = knots([(0, 10), (40, 36), (128, 130), (200, 212), (255, 245)])

    static func sample(_ rgb: [Double]) -> StageSample {
        StageSample(point: NormalizedPoint(x: 0.4, y: 0.6), surface: "fit", workingX: 100, workingY: 100, rgb: rgb,
                    oklab: [0.5, 0, 0], hue: 0, chroma: 0, bandWeights: [1, 0, 0, 0, 0, 0, 0, 0])
    }

    @Test("The operation's version picks the axis: 1 → version 1, 2 and later → version 2")
    func axisFromVersion() {
        #expect(TargetedCurveAxis(curveVersion: 1) == .version1)
        #expect(TargetedCurveAxis(curveVersion: 2) == .version2 && TargetedCurveAxis(curveVersion: 3) == .version2)
    }

    @Test("The axis of a tone curve operation is its recorded version's (what Develop passes to the tracker)")
    func axisFromValues() throws {
        let k5 = Self.k5
        // P5: the tone process ships, so new curves (and recipe identity) are version 2's; switched off, version 1's.
        #expect(TargetedCurveAxis(try ToneCurveValues(master: k5)) == .version2 && TargetedCurveAxis(.identity) == .version2)
        #expect(try ToneProcessV3.$testOverride.withValue(false) {
            TargetedCurveAxis(try ToneCurveValues(master: k5)) == .version1 && TargetedCurveAxis(.identity) == .version1
        })
        let (two, one) = try ToneProcessV3.$testOverride.withValue(true) {
            (try ToneCurveValues(master: k5, version: 2), try ToneCurveValues(master: k5, version: 1))
        }
        #expect(TargetedCurveAxis(two) == .version2)
        #expect(TargetedCurveAxis(one) == .version1, "a stored version 1 keeps its axis")
        #expect(TargetedCurveAxis(two.with(.master, knots: Self.knots([(0, 0), (255, 250)]))) == .version2, "edits keep the version, so the axis")
        #expect(TargetedCurveAxis.version1.token == "v1" && TargetedCurveAxis.version2.token == "v2")
    }

    @Test("Version 2's tone: a gray reads sRGB(gray); ProPhoto is clipped; invalid samples are nil; version 1 is unchanged")
    func encodedLuminance() throws {
        let gray = try #require(TargetedCurveTracker.encodedLuminance(rgb: [0.18, 0.18, 0.18], axis: .version2))
        #expect(abs(gray - CurveV2Domain.encode(0.18)) <= 1e-12)
        // The axes differ on colour (ProPhoto clipped, ROMM luminance vs Rec.2020 luminance), so the test discriminates.
        let v2Blue = try #require(TargetedCurveTracker.encodedLuminance(rgb: [0.02, 0.02, 0.8], axis: .version2))
        let v1Blue = try #require(TargetedCurveTracker.encodedLuminance(rgb: [0.02, 0.02, 0.8]))
        #expect(abs(v2Blue - v1Blue) > 0.01, "v2 \(v2Blue) v1 \(v1Blue)")
        // Headroom reads the top of the axis (1.055 − 0.055 is 1 − 1 ulp in Float64).
        #expect(abs(try #require(TargetedCurveTracker.encodedLuminance(rgb: [4, 4, 4], axis: .version2)) - 1) <= 1e-15)
        #expect(TargetedCurveTracker.encodedLuminance(rgb: [-1, -1, -1], axis: .version2) == 0)
        #expect(TargetedCurveTracker.encodedLuminance(rgb: [0.1, 0.1], axis: .version2) == nil)
        #expect(TargetedCurveTracker.encodedLuminance(rgb: [.nan, 0, 0], axis: .version2) == nil)
        // Saturated red: its ProPhoto channels are clipped to [0, 1] before the luminance.
        let p = CurveV2Domain.multiply(CurveV2Domain.rec2020ToProPhoto, (1.4, -0.1, 0.05))
        let w = CurveV2Domain.proPhotoLuminance
        func clip(_ x: Double) -> Double { min(max(x, 0), 1) }
        let expected = CurveV2Domain.encode(w.red * clip(p.0) + w.green * clip(p.1) + w.blue * clip(p.2))
        #expect(abs(try #require(TargetedCurveTracker.encodedLuminance(rgb: [1.4, -0.1, 0.05], axis: .version2)) - expected) <= 1e-15)
        // Version 1 (the default) is S11's.
        #expect(TargetedCurveTracker.encodedLuminance(rgb: [0.3, 0.2, 0.1]) == TargetedCurveTracker.encodedLuminance(rgb: [0.3, 0.2, 0.1], axis: .version1))
        #expect(abs(try #require(TargetedCurveTracker.encodedLuminance(rgb: [0.18, 0.18, 0.18])) - TransferTRC.encode(0.18)) <= 1e-15)
    }

    @Test("Version 2 inserts the knot on the natural spline; version 1 on the Hermite curve; near knots are moved, not inserted")
    func insertion() throws {
        let natural = try #require(NaturalPointCurve(Self.k5))
        let hermite = try #require(PointCurve(Self.k5))
        var differed = 0
        for xi in stride(from: 1, to: 255, by: 1) {
            let sampleX = Double(xi) / 255
            let v2 = try #require(TargetedCurveTracker.target(sampleX: sampleX, in: Self.k5, axis: .version2))
            let v1 = try #require(TargetedCurveTracker.target(sampleX: sampleX, in: Self.k5))
            #expect(v1.inserted == v2.inserted && v1.index == v2.index, "the same knot is chosen on either axis")
            guard v2.inserted else { continue }
            let y2 = v2.knots[v2.index].y, y1 = v1.knots[v1.index].y
            #expect(y2 == Int(natural(sampleX * 255).rounded(.toNearestOrAwayFromZero)))
            #expect(y1 == Int((hermite(sampleX) * 255).rounded(.toNearestOrAwayFromZero)))
            if y1 != y2 { differed += 1 }
        }
        #expect(differed > 0, "the natural spline and the Hermite curve place some knot differently on K5")
    }

    @Test("A version-2 drag records its axis, reads version 2's tone and moves the knot like version 1")
    func drag() throws {
        var tracker = TargetedCurveTracker()
        let variant = VariantID(), head = RevisionID()
        let identity = ToneCurveValues.identityKnots
        guard case .began(let drag) = tracker.begin(sample: Self.sample([0.18, 0.18, 0.18]), master: identity, axis: .version2,
                                                    variantID: variant, baseHeadRevisionID: head) else {
            Issue.record("the drag did not begin")
            return
        }
        let xi = Int((CurveV2Domain.encode(0.18) * 255).rounded(.toNearestOrAwayFromZero))
        #expect(drag.axis == .version2 && drag.inserted && drag.targetX == xi && drag.start[drag.index] == CurveKnot(x: xi, y: xi))
        let movedResult = tracker.move(byPoints: -20, fine: false)
        let moved = try #require(movedResult)
        #expect(moved == Self.knots([(0, 0), (xi, xi + 10), (255, 255)]))
        _ = tracker.end()
        guard case .began(let v1) = tracker.begin(sample: Self.sample([0.18, 0.18, 0.18]), master: identity, variantID: variant,
                                                  baseHeadRevisionID: head) else {
            Issue.record("the version-1 drag did not begin")
            return
        }
        #expect(v1.axis == .version1 && v1.targetX == 118, "version 1 is S11's (TR-C of 0.18 → 118)")
    }
}
