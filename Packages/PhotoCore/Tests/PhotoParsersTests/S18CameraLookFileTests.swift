import Foundation
@testable import PhotoParsers
import Testing

/// K-1, K-2, T-LK-6 (S18 brief section 9; operator sheet sections 1, 2 and 4): the bounded look
/// reader, the look manifest, the camera defaults file and the `cameraLook` recipe operation.
///
/// The committed fixtures (`Tests/Fixtures/camera-looks/`) are synthetic and project-made, written
/// by `Tests/IndependentVerifier/s18_look.py generate`; `expected.json` holds the outcome of that
/// file's own independent reader for each of them. The Swift reader must agree on every one.
struct S18CameraLookFileTests {
    struct Expected: Decodable {
        struct Valid: Decodable {
            let sha256: String
            let bytes: Int
            let id: String
            let version: Int
            let toneMode: String
            let residualSize: Int
            let minimumFoldRatio: Double
            let minimumSymmetricEigenvalue: Double
            let minimumBoundaryEigenvalue: Double
        }

        struct Margin: Decodable {
            let outcome: String
            /// The region that decides the look: "cube", or one of the 26 outside it ("b1").
            let region: String
            let regionEigenvalue: Double
            let minimumSymmetricEigenvalue: Double
            let minimumBoundaryEigenvalue: Double
            let failingRegions: [String]
            let minimumFoldRatio: Double
            let maximumFoldRatio: Double
        }

        let valid: [String: Valid]
        let hostile: [String: String]
        let margin: [String: Margin]
    }

    /// The residual table of a look document, read without the look reader (so a refused file's
    /// table can be measured too).
    struct RawResidual: Decodable {
        struct Table: Decodable {
            let size: Int
            let values: [Double]
        }

        let residual: Table

        static func of(_ bytes: [UInt8]) throws -> (values: [Float], size: Int) {
            let raw = try JSONDecoder().decode(RawResidual.self, from: Data(bytes))
            return (raw.residual.values.map { Float($0) }, raw.residual.size)
        }
    }

    /// The residual stage u(q) = q + R(q), written for these tests and not taken from the app's
    /// evaluator: from the cell's origin node, one step along each axis in descending order of the
    /// fractional coordinates (the same piecewise-linear function as the six-case form).
    static func stage(_ q: [Double], residual: [Float], size n: Int) -> [Double] {
        var corner = [0, 0, 0]
        var fraction = [0.0, 0.0, 0.0]
        for c in 0..<3 {
            let scaled = min(max(q[c], 0), 1) * Double(n - 1)
            corner[c] = min(Int(scaled.rounded(.down)), n - 2)
            fraction[c] = scaled - Double(corner[c])
        }
        func value(_ node: [Int]) -> [Double] {
            let base = ((node[0] * n + node[1]) * n + node[2]) * 3
            return [Double(residual[base]), Double(residual[base + 1]), Double(residual[base + 2])]
        }
        var previous = value(corner)
        var out = [q[0] + previous[0], q[1] + previous[1], q[2] + previous[2]]
        for axis in [0, 1, 2].sorted(by: { fraction[$0] > fraction[$1] }) {
            corner[axis] += 1
            let next = value(corner)
            for c in 0..<3 { out[c] += fraction[axis] * (next[c] - previous[c]) }
            previous = next
        }
        return out
    }

    /// Along p → q in `steps` equal steps: the steps whose projection on the line's direction is
    /// below −1e-6 (T-LK-7, projection form) and the steps that break
    /// ⟨u(b) − u(a), b − a⟩ ≥ margin·|b − a|² (1e-12 of slack).
    static func walk(residual: [Float], size n: Int, from p: [Double], to q: [Double], steps: Int, margin: Double) -> (reversals: Int, belowMargin: Int) {
        let d = zip(q, p).map { $0 - $1 }
        let length = max(d.map { $0 * $0 }.reduce(0, +).squareRoot(), 1e-12)
        let stepSquared = (length / Double(steps)) * (length / Double(steps))
        var reversals = 0, belowMargin = 0
        var previous: [Double]?
        for step in 0...steps {
            let s = Double(step) / Double(steps)
            let u = stage([p[0] + d[0] * s, p[1] + d[1] * s, p[2] + d[2] * s], residual: residual, size: n)
            if let previous {
                let along = zip(zip(u, previous).map { $0 - $1 }, d).map { $0 * $1 }.reduce(0, +)
                if along / length < -1e-6 { reversals += 1 }
                if along / Double(steps) < margin * stepSquared - 1e-12 { belowMargin += 1 }
            }
            previous = u
        }
        return (reversals, belowMargin)
    }

    /// Necessary consequences of the rule outside the cube that use none of its arithmetic. On a
    /// cube edge the Jacobian is I + v·e_fᵀ (v the free axis' column), whose symmetric part has
    /// the smallest eigenvalue 1 + (v_f − |v|)/2 in closed form. On a face, every grid edge along
    /// a free axis f is an edge of a face triangle, and the 2×2 principal minor of M − margin·I in
    /// the plane of f and the clamped axis c is (1 + v_f − margin)(1 − margin) − (v_c/2)² > 0.
    static func outsideCubeAdvances(residual: [Float], size n: Int, margin: Double) -> Bool {
        func column(_ node: [Int], _ axis: Int) -> [Double] {
            var next = node
            next[axis] += 1
            let a = ((node[0] * n + node[1]) * n + node[2]) * 3, b = ((next[0] * n + next[1]) * n + next[2]) * 3
            return (0..<3).map { Double(n - 1) * (Double(residual[b + $0]) - Double(residual[a + $0])) }
        }
        for free in 0..<3 {
            let clamped = (0..<3).filter { $0 != free }
            for sides in [[0, 0], [0, n - 1], [n - 1, 0], [n - 1, n - 1]] {
                for i in 0..<(n - 1) {
                    var node = [0, 0, 0]
                    node[clamped[0]] = sides[0]
                    node[clamped[1]] = sides[1]
                    node[free] = i
                    let v = column(node, free)
                    let length = (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).squareRoot()
                    if !(1 + (v[free] - length) / 2 > margin) { return false }
                }
            }
        }
        for clamped in 0..<3 {
            let free = (0..<3).filter { $0 != clamped }
            for side in [0, n - 1] {
                for i in 0..<n {
                    for j in 0..<n {
                        var node = [0, 0, 0]
                        node[clamped] = side
                        node[free[0]] = i
                        node[free[1]] = j
                        for axis in free where node[axis] < n - 1 {
                            let v = column(node, axis)
                            let diagonal = 1 + v[axis] - margin
                            if !(diagonal > 0 && diagonal * (1 - margin) - (v[clamped] / 2) * (v[clamped] / 2) > 0) { return false }
                        }
                    }
                }
            }
        }
        return true
    }

    /// A necessary consequence of the Jacobian rule that needs none of its arithmetic: every grid
    /// edge is an edge of some tetrahedron, and along it the output advances on its own axis by
    /// more than `margin` of the edge (a diagonal entry of the symmetric part).
    static func edgesAdvance(residual: [Float], size n: Int, margin: Double) -> Bool {
        let strides = [n * n * 3, n * 3, 3]
        for i in 0..<n {
            for j in 0..<n {
                for k in 0..<n {
                    let base = ((i * n + j) * n + k) * 3
                    for (axis, index) in [i, j, k].enumerated() where index < n - 1 {
                        let advance = 1 + Double(n - 1) * (Double(residual[base + strides[axis] + axis]) - Double(residual[base + axis]))
                        if !(advance > margin) { return false }
                    }
                }
            }
        }
        return true
    }

    static func fixture(_ name: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("camera-looks/\(name)")))
    }

    static func expected() throws -> Expected {
        try JSONDecoder().decode(Expected.self, from: Data(try fixture("expected.json")))
    }

    static func outcome(_ bytes: [UInt8]) -> String {
        do throws(CameraLookFileFailure) {
            _ = try CameraLookFileParser.parse(bytes)
            return "ok"
        } catch {
            return error.outcome
        }
    }

    // MARK: The reader

    @Test("K-1: every valid fixture parses with the independent reader's hash, identity and fold ratio")
    func validFixtures() throws {
        let expected = try Self.expected()
        #expect(expected.valid.count == 4)
        for (name, want) in expected.valid {
            let bytes = try Self.fixture("valid/\(name)")
            let look = try CameraLookFileParser.parse(bytes)
            #expect(bytes.count == want.bytes && look.sha256 == want.sha256, "\(name)")
            #expect(look.id == want.id && look.version == want.version && look.toneMode == want.toneMode && look.residualSize == want.residualSize)
            #expect(abs(look.minimumFoldRatio - want.minimumFoldRatio) <= 1e-9, "\(name): \(look.minimumFoldRatio)")
            // The Jacobian rule's own number: the reader's decision flips within 1e-6 of the eigenvalue the
            // independent reader computed another way (closed form there, leading minors here).
            let eigenvalue = want.minimumSymmetricEigenvalue
            #expect(eigenvalue > 0.9, "\(name): far inside the margin")
            #expect(CameraLookFileParser.residualJacobianIsPositive(residual: look.residual, size: look.residualSize, margin: eigenvalue - 1e-6), "\(name)")
            #expect(!CameraLookFileParser.residualJacobianIsPositive(residual: look.residual, size: look.residualSize, margin: eigenvalue + 1e-6), "\(name)")
            // Outside the cube: the same, over the 26 regions (the identity look's are all the identity matrix).
            let outside = want.minimumBoundaryEigenvalue
            #expect(outside > 0.9, "\(name): far inside the margin outside the cube too")
            #expect(CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: look.residual, size: look.residualSize, margin: outside - 1e-6).isEmpty, "\(name)")
            #expect(!CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: look.residual, size: look.residualSize, margin: outside + 1e-6).isEmpty, "\(name)")
            #expect(Self.outsideCubeAdvances(residual: look.residual, size: look.residualSize, margin: CameraLookFileParser.jacobianMargin))
            #expect(look.tone.count == 1025 && look.tone.first == 0 && look.tone.last == 1 && look.matrix.count == 9)
            #expect(look.residual.count == want.residualSize * want.residualSize * want.residualSize * 3)
            #expect(look.make == "Canon" && look.model == "Canon EOS R7" && look.providerID == "apple.cirawfilter" && look.decoderVersions == ["8"])
            #expect(look.source == "project-made" && look.qualificationStatus == "unqualified" && look.evidence == nil && look.neutralConstrained)
            #expect(look.displayName.hasSuffix("(synthetic)"))
        }
        let a = try CameraLookFileParser.parse(try Self.fixture("valid/test.synthetic.a/1.trlook.json"))
        #expect(abs(a.minimumFoldRatio - 1.0488) < 5e-4, "the sheet's fold ratio of TEST-LOOK-A")
        #expect(a.matrix == [1.10, -0.06, -0.04, -0.05, 1.08, -0.03, -0.02, -0.08, 1.10])
        let identity = try CameraLookFileParser.parse(try Self.fixture("valid/test.synthetic.identity/1.trlook.json"))
        #expect(identity.residual.allSatisfy { $0 == 0 } && abs(identity.minimumFoldRatio - 1) <= 1e-12)
    }

    @Test("T-LK-6: one hostile file per rule ends in the typed outcome the independent reader gives; never a partial look")
    func hostileFixtures() throws {
        let expected = try Self.expected()
        #expect(expected.hostile.count >= 24)
        for (name, want) in expected.hostile where name != "too-large.trlook.json" {
            #expect(Self.outcome(try Self.fixture("hostile/\(name)")) == want, "\(name)")
        }
        // Every numeric rule has its fixture.
        let rules = Set(expected.hostile.values.filter { $0.hasPrefix("invalidTable:") }.map { String($0.dropFirst("invalidTable:".count)) })
        #expect(rules == Set(CameraLookTableRule.allCases.map(\.rawValue)), "\(rules)")
        // 2 MiB + 10 bytes: refused by size before anything is parsed (not committed: generated here).
        let large = [UInt8(ascii: "{")] + [UInt8](repeating: 0x20, count: CameraLookFileParser.maximumBytes + 8) + [UInt8(ascii: "}")]
        #expect(Self.outcome(large) == "tooLarge" && expected.hostile["too-large.trlook.json"] == "tooLarge")
        #expect(Self.outcome([]) == "malformed" && Self.outcome(Array("[]".utf8)) == "malformed" && Self.outcome(Array("{}".utf8)) == "missing")
    }

    @Test("The reader's rules, one edit of a valid look each")
    func rules() throws {
        let base = String(decoding: try Self.fixture("valid/test.synthetic.a/2.trlook.json"), as: UTF8.self)
        func edited(_ old: String, _ new: String) throws -> [UInt8] {
            #expect(base.contains(old), "\(old)")
            return Array(base.replacingOccurrences(of: old, with: new).utf8)
        }
        #expect(Self.outcome(Array(base.utf8)) == "ok")
        #expect(Self.outcome(try edited(#""toneMode":"perChannel""#, #""toneMode":"luminance""#)) == "ok")
        #expect(Self.outcome(try edited(#""toneMode":"perChannel""#, #""toneMode":"hsv""#)) == "malformed")
        #expect(Self.outcome(try edited(#""operator":"OP-LOOK-1""#, #""operator":"OP-LOOK-2""#)) == "unsupportedVersion")
        #expect(Self.outcome(try edited(#""sourceKinds":["raw"]"#, #""sourceKinds":["raw","rendered"]"#)) == "malformed")
        #expect(Self.outcome(try edited(#""decoderVersions":["8"]"#, #""decoderVersions":[]"#)) == "malformed")
        #expect(Self.outcome(try edited(#""decoderVersions":["8"]"#, #""decoderVersions":["8","8"]"#)) == "malformed")
        #expect(Self.outcome(try edited(#""source":"project-made""#, #""source":"adobe""#)) == "malformed")
        #expect(Self.outcome(try edited(#""model":"Canon EOS R7""#, #""model":" ""#)) == "malformed")
        #expect(Self.outcome(try edited(#""status":"unqualified""#, #""status":"qualified""#)) == "malformed", "qualified needs evidence")
        #expect(Self.outcome(try edited(#""qualification":{"evidence":null,"status":"unqualified"}"#,
                                        #""qualification":{"evidence":"Q16-run-1","status":"qualified"}"#)) == "ok")
        #expect(Self.outcome(try edited(#""neutralConstrained":true"#, #""neutralConstrained":1"#)) == "malformed")
        #expect(Self.outcome(try edited(#""version":2}"#, #""version":0}"#)) == "malformed")
        #expect(Self.outcome(try edited(#""version":2}"#, #""version":65536}"#)) == "malformed")
        #expect(Self.outcome(try edited(#""format":"truongroom.cameralook""#, #""format":"truongroom.lens""#)) == "malformed")
        #expect(Self.outcome(try edited(#""displayName":"TEST LOOK A (synthetic)""#, #""displayName":"\u0007""#)) == "malformed")
        #expect(CameraLookFileParser.significantDigits("0.000123456789") == 9 && CameraLookFileParser.significantDigits("-1.1000000001") == 11)
        #expect(CameraLookFileParser.significantDigits("1e-9") == 1 && CameraLookFileParser.significantDigits("0") == 0)
        #expect(CameraLookFileParser.isLookID("canon-eos-r7.faithful") && !CameraLookFileParser.isLookID("Canon") && !CameraLookFileParser.isLookID(""))
        // The typed failure maps into the parsers' common vocabulary.
        #expect(CameraLookFileFailure.tooLarge(bytes: 1).parseFailure.kind == .limitExceeded)
        #expect(CameraLookFileFailure.unsupportedVersion("x").parseFailure.kind == .unsupported)
        #expect(CameraLookFileFailure.invalidTable(rule: .residualFold, detail: "x").parseFailure.kind == .malformed)
    }

    @Test("The fold check: the sheet's three cases (TEST-LOOK-A 1.049; -2x accepted at 0.348; -6x folded)")
    func foldCheck() throws {
        let a = try CameraLookFileParser.parse(try Self.fixture("valid/test.synthetic.a/1.trlook.json"))
        let mild = CameraLookFileParser.minimumFoldRatio(residual: a.residual.map { -2 * $0 }, size: 17)
        let folded = CameraLookFileParser.minimumFoldRatio(residual: a.residual.map { -6 * $0 }, size: 17)
        #expect(abs(mild.minimum - 0.3479) < 5e-4 && CameraLookFileParser.foldRatioRange.contains(mild.minimum))
        #expect(abs(folded.minimum + 0.0024) < 5e-4 && folded.minimum < CameraLookFileParser.foldRatioRange.lowerBound)
    }

    // MARK: The Jacobian rule

    /// A linear field R(q) = B·(q − ½) on the N-node grid: tetrahedral interpolation of a linear
    /// function is exact, so every tetrahedron has the Jacobian I + B (to Float32 rounding).
    static func linearResidual(_ b: [[Double]], size n: Int = 9) -> [Float] {
        var values: [Float] = []
        for i in 0..<n {
            for j in 0..<n {
                for k in 0..<n {
                    let q = [Double(i), Double(j), Double(k)].map { $0 / Double(n - 1) - 0.5 }
                    values += (0..<3).map { row in Float(b[row][0] * q[0] + b[row][1] * q[1] + b[row][2] * q[2]) }
                }
            }
        }
        return values
    }

    @Test("Jacobian rule: analytic cases — a rotation by θ has eigenvalue cos θ, a shear s has 1 − s/2, one-axis compression λ, a skew field 1")
    func jacobianAnalytic() {
        func bracket(_ residual: [Float], _ eigenvalue: Double, _ label: String) {
            #expect(CameraLookFileParser.residualJacobianIsPositive(residual: residual, size: 9, margin: eigenvalue - 1e-5), "\(label): below")
            #expect(!CameraLookFileParser.residualJacobianIsPositive(residual: residual, size: 9, margin: eigenvalue + 1e-5), "\(label): above")
        }
        for degrees in [20.0, 60.0, 84.0, 89.0, 100.0, 150.0] {
            let theta = degrees * Double.pi / 180
            // I + B is the rotation by θ about the third axis.
            bracket(Self.linearResidual([[cos(theta) - 1, -sin(theta), 0], [sin(theta), cos(theta) - 1, 0], [0, 0, 0]]), cos(theta), "rotation \(degrees)")
        }
        bracket(Self.linearResidual([[0, 1, 0], [0, 0, 0], [0, 0, 0]]), 0.5, "shear 1")
        bracket(Self.linearResidual([[0, 0, 0], [0, 0, 0], [0.6, 0, 0]]), 0.7, "shear 0.6 on another pair of axes")
        bracket(Self.linearResidual([[-0.75, 0, 0], [0, 0, 0], [0, 0, 0]]), 0.25, "one-axis compression to 0.25")
        // The fold ratio of that compression is the same number: the two rules agree where both apply.
        #expect(abs(CameraLookFileParser.minimumFoldRatio(residual: Self.linearResidual([[-0.75, 0, 0], [0, 0, 0], [0, 0, 0]]), size: 9).minimum - 0.25) < 1e-5)
        // An antisymmetric field has no symmetric part: the rule reads the symmetric part only.
        bracket(Self.linearResidual([[0, -0.4, 0.2], [0.4, 0, -0.3], [-0.2, 0.3, 0]]), 1, "skew field")
        #expect(CameraLookFileParser.residualJacobianIsPositive(residual: [Float](repeating: 0, count: 9 * 9 * 9 * 3), size: 9, margin: 1 - 1e-12))
        var poisoned = [Float](repeating: 0, count: 9 * 9 * 9 * 3)
        poisoned[40] = .nan
        #expect(!CameraLookFileParser.residualJacobianIsPositive(residual: poisoned, size: 9, margin: 0.10), "a NaN fails")
        #expect(CameraLookFileParser.jacobianMargin == 0.10)
    }

    /// Outside the cube, on the same linear fields (every region's matrix is I + B with the clamped
    /// axes' columns set to 0). For a rotation by 60° about the blue axis: beyond a blue face the
    /// two free axes still turn (cos 60° = 0.5); beyond a red or a green face one turning column
    /// is gone and the rest is a shear and squeeze, (1 + c − √((1 − c)² + s²))/2 = 0.25; an edge
    /// whose free axis is red or green has 1 + (c − 1 − √(s² + (c − 1)²))/2 = 0.25; an edge along
    /// blue and every corner are the identity.
    @Test("Jacobian rule outside the cube: the 26 regions of a rotation field fail in the order the closed forms give")
    func jacobianOutsideAnalytic() {
        let theta = 60 * Double.pi / 180
        let rotation = Self.linearResidual([[cos(theta) - 1, -sin(theta), 0], [sin(theta), cos(theta) - 1, 0], [0, 0, 0]])
        func failing(_ margin: Double) -> [String] {
            CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: rotation, size: 9, margin: margin)
        }
        let sideFacesAndEdges = ["r0", "r1", "g0", "g1", "g0b0", "g0b1", "g1b0", "g1b1", "r0b0", "r0b1", "r1b0", "r1b1"]
        #expect(failing(0.25 - 1e-5).isEmpty)
        #expect(failing(0.25 + 1e-5) == sideFacesAndEdges, "\(failing(0.25 + 1e-5))")
        #expect(failing(0.5 - 1e-5) == sideFacesAndEdges)
        #expect(failing(0.5 + 1e-5) == ["r0", "r1", "g0", "g1", "b0", "b1", "g0b0", "g0b1", "g1b0", "g1b1", "r0b0", "r0b1", "r1b0", "r1b1"])
        #expect(failing(1 - 1e-5).count == 14 && failing(1 + 1e-5).count == 26, "an edge along blue and the corners are the identity")
        #expect(Set(failing(1 + 1e-5)).count == 26 && failing(1 + 1e-5).suffix(8).allSatisfy { $0.count == 6 })
        #expect(Self.outsideCubeAdvances(residual: rotation, size: 9, margin: 0.25 - 1e-5) && !Self.outsideCubeAdvances(residual: rotation, size: 9, margin: 0.25 + 1e-5))
        // The zero table: every region is the identity.
        let zero = [Float](repeating: 0, count: 9 * 9 * 9 * 3)
        #expect(CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: zero, size: 9, margin: 1 - 1e-12).isEmpty)
        var poisoned = zero
        poisoned[((4 * 9 + 4) * 9 + 8) * 3 + 2] = .nan
        #expect(CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: poisoned, size: 9, margin: 0.10) == ["b1"], "a NaN on a face fails that face")
    }

    @Test("Jacobian rule: the hue-twist counter-example is refused although every other rule passes, and it does double back; the marginal pair lands on each side")
    func jacobianFixtures() throws {
        let expected = try Self.expected()
        // The pre-build review's counter-example (150° at chroma radius 0.14, N = 17).
        let twistBytes = try Self.fixture("hostile/residual-twist.trlook.json")
        #expect(Self.outcome(twistBytes) == "invalidTable:residualJacobian" && expected.hostile["residual-twist.trlook.json"] == "invalidTable:residualJacobian")
        let twist = try RawResidual.of(twistBytes)
        #expect(twist.size == 17 && twist.values.allSatisfy { abs(Double($0)) <= CameraLookFileParser.residualLimit })
        let fold = CameraLookFileParser.minimumFoldRatio(residual: twist.values, size: twist.size)
        #expect(abs(fold.minimum - 0.441) < 1e-3 && abs(fold.maximum - 1.502) < 1e-3, "the fold rule accepts it: \(fold)")
        #expect(CameraLookFileParser.residualJacobianIsPositive(residual: twist.values, size: 17, margin: -0.7141))
        #expect(!CameraLookFileParser.residualJacobianIsPositive(residual: twist.values, size: 17, margin: -0.7139), "the review's eigenvalue, -0.714")
        let line = Self.walk(residual: twist.values, size: 17, from: [0.38, 0.62, 0.5], to: [0.62, 0.38, 0.5], steps: 400, margin: 0)
        #expect(line.reversals > 50, "the review counted 104 reversals on this line: \(line.reversals)")

        // Fine inside the cube, folding outside it: the bump on the face blue = 1 (hostile/residual-outside-cube).
        let bumpBytes = try Self.fixture("hostile/residual-outside-cube.trlook.json")
        #expect(Self.outcome(bumpBytes) == "invalidTable:residualJacobianOutside")
        let bump = try RawResidual.of(bumpBytes)
        let bumpFold = CameraLookFileParser.minimumFoldRatio(residual: bump.values, size: bump.size)
        #expect(bump.size == 9 && bump.values.allSatisfy { abs(Double($0)) <= CameraLookFileParser.residualLimit }
            && CameraLookFileParser.foldRatioRange.contains(bumpFold.minimum) && CameraLookFileParser.foldRatioRange.contains(bumpFold.maximum))
        #expect(CameraLookFileParser.residualJacobianIsPositive(residual: bump.values, size: 9, margin: 0.275)
            && !CameraLookFileParser.residualJacobianIsPositive(residual: bump.values, size: 9, margin: 0.276), "inside the cube: 0.2753")
        #expect(CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: bump.values, size: 9, margin: CameraLookFileParser.jacobianMargin) == ["b1"])
        #expect(CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: bump.values, size: 9, margin: -0.117) == ["b1"]
            && CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: bump.values, size: 9, margin: -0.119).isEmpty, "region b1: -0.118")
        #expect(!Self.outsideCubeAdvances(residual: bump.values, size: 9, margin: CameraLookFileParser.jacobianMargin)
            || !CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: bump.values, size: 9, margin: 0.10).isEmpty)
        var state: UInt64 = 0x5EED_1808
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        var inside = 0, outside = 0
        for _ in 0..<300 {
            inside += Self.walk(residual: bump.values, size: 9, from: [0.3 + next() * 0.5, 0.2 + next() * 0.6, next()],
                                to: [0.3 + next() * 0.5, 0.2 + next() * 0.6, next()], steps: 80, margin: 0).reversals
        }
        for _ in 0..<600 {
            outside += Self.walk(residual: bump.values, size: 9, from: [0.4 + next() * 0.3, 0.2 + next() * 0.6, 1.02 + next() * 0.4],
                                 to: [0.4 + next() * 0.3, 0.2 + next() * 0.6, 1.02 + next() * 0.4], steps: 80, margin: 0).reversals
        }
        #expect(inside == 0 && outside > 0, "it never doubles back inside the cube (\(inside)) and does beyond blue = 1 (\(outside))")

        // The two marginal pairs: the deciding region is the cube for one and the face beyond blue = 1 for the other.
        // The accepted look of each pair is above the margin in all 27 regions; the refused one is below it in exactly one.
        #expect(expected.margin.count == 4)
        for (name, want) in expected.margin {
            let bytes = try Self.fixture("margin/\(name)")
            #expect(Self.outcome(bytes) == want.outcome, "\(name)")
            let table = try RawResidual.of(bytes)
            let fold = CameraLookFileParser.minimumFoldRatio(residual: table.values, size: table.size)
            #expect(CameraLookFileParser.foldRatioRange.contains(fold.minimum) && CameraLookFileParser.foldRatioRange.contains(fold.maximum), "\(name)")
            #expect(abs(fold.minimum - want.minimumFoldRatio) <= 1e-9 && abs(fold.maximum - want.maximumFoldRatio) <= 1e-9, "\(name)")
            #expect(table.values.allSatisfy { abs(Double($0)) <= CameraLookFileParser.residualLimit })
            let margin = CameraLookFileParser.jacobianMargin
            #expect(abs(abs(want.regionEigenvalue - margin) - 0.001) < 2e-5, "\(name): 0.001 from the margin in its deciding region")
            // The regions this reader refuses are exactly the independent reader's.
            var failing = CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: table.values, size: table.size, margin: margin)
            if !CameraLookFileParser.residualJacobianIsPositive(residual: table.values, size: table.size, margin: margin) { failing.append("cube") }
            #expect(failing.sorted() == want.failingRegions && want.failingRegions == (want.outcome == "ok" ? [] : [want.region]), "\(name): \(failing)")
            // Both rules flip within 1e-6 of the independent eigenvalues.
            #expect(CameraLookFileParser.residualJacobianIsPositive(residual: table.values, size: table.size, margin: want.minimumSymmetricEigenvalue - 1e-6))
            #expect(!CameraLookFileParser.residualJacobianIsPositive(residual: table.values, size: table.size, margin: want.minimumSymmetricEigenvalue + 1e-6))
            #expect(CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: table.values, size: table.size,
                                                                                    margin: want.minimumBoundaryEigenvalue - 1e-6).isEmpty)
            #expect(!CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: table.values, size: table.size,
                                                                                     margin: want.minimumBoundaryEigenvalue + 1e-6).isEmpty)
        }
        #expect(Set(expected.margin.values.map(\.outcome)) == ["ok", "invalidTable:residualJacobian", "invalidTable:residualJacobianOutside"])
        #expect(Set(expected.margin.values.map(\.region)) == ["cube", "b1"])
        // The sheet's -2x case stays accepted (fold 0.348, eigenvalue 0.579).
        let a = try CameraLookFileParser.parse(try Self.fixture("valid/test.synthetic.a/1.trlook.json"))
        let mild = a.residual.map { -2 * $0 }
        #expect(CameraLookFileParser.residualJacobianIsPositive(residual: mild, size: 17, margin: 0.578)
            && !CameraLookFileParser.residualJacobianIsPositive(residual: mild, size: 17, margin: 0.581))
    }

    /// The look file of a generated residual table: TEST-LOOK-A at N = 9 with its residual values replaced.
    static func look(withResidual values: [Float], from base: String) throws -> [UInt8] {
        let opening = try #require(base.range(of: #""residual":{"size":9,"values":["#))
        let closing = try #require(base.range(of: "]}", range: opening.upperBound..<base.endIndex))
        let text = String(base[..<opening.upperBound]) + values.map { "\($0)" }.joined(separator: ",") + String(base[closing.lowerBound...])
        return Array(text.utf8)
    }

    /// T-LK-7 for every look the reader accepts. 80 generated N = 9 tables (hue twists, the sheet's
    /// test residual scaled, node noise, the bump on the face blue = 1; a fixed seed) go through
    /// `parse`. Each accepted one must advance by at least the margin on every step of 24 random
    /// lines whose ends are drawn in [−0.5, 1.5]³, so most of them leave the cube: the guarantee of
    /// the two Jacobian rules, checked with an evaluator written for this file. Tables refused by
    /// one of those rules alone are counted (they are what the rules are for).
    @Test("T-LK-7 holds for every generated look the reader accepts (projection form, with the margin)")
    func generatedLooks() throws {
        let base = String(decoding: try Self.fixture("valid/test.synthetic.a/2.trlook.json"), as: UTF8.self)
        let seedTable = try CameraLookFileParser.parse(Array(base.utf8)).residual
        let n = 9
        var state: UInt64 = 0x5EED_1807
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        func twist(peak: Double, radius: Double, scale: Double) -> [Float] {
            var values: [Float] = []
            let root3 = 3.0.squareRoot()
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
                        values += (0..<3).map { Float(scale * (c[$0] * cos(theta) + cross[$0] * sin(theta) - c[$0])) }
                    }
                }
            }
            return values
        }
        func bump(scale: Double) -> [Float] {
            // Only the blue component, only on the face blue = 1: h·scale·red profile·green profile.
            var values = [Float](repeating: 0, count: n * n * n * 3)
            let red: [Int: Double] = [3: 1, 4: 2], green: [Int: Double] = [2: 0.5, 3: 1, 4: 1, 5: 1, 6: 0.5]
            for (r, across) in red {
                for (g, along) in green { values[((r * n + g) * n + (n - 1)) * 3 + 2] = Float(scale * across * along / Double(n - 1)) }
            }
            return values
        }
        var accepted = 0, refusedByJacobian = 0, refusedOutside = 0, refusedOtherwise = 0, broken = 0, leaving = 0
        for index in 0..<80 {
            let values: [Float]
            switch index % 4 {
            case 3:
                values = bump(scale: 0.3 + next() * 0.7)
            case 0:
                values = twist(peak: (60 + next() * 120) * Double.pi / 180, radius: 0.08 + next() * 0.22, scale: 0.5 + next() * 0.5)
            case 1:
                let scale = Float(next() * 9 - 6)
                values = seedTable.map { min(0.25, max(-0.25, scale * $0)) }
            default:
                let amplitude = next() * 0.08
                values = (0..<(n * n * n * 3)).map { offset in
                    let node = offset / 3
                    let onDiagonal = node / (n * n) == (node / n) % n && (node / n) % n == node % n
                    return onDiagonal ? 0 : Float(amplitude * (next() - 0.5))
                }
            }
            let outcome = Self.outcome(try Self.look(withResidual: values, from: base))
            switch outcome {
            case "ok":
                accepted += 1
                #expect(CameraLookFileParser.residualJacobianIsPositive(residual: values, size: n, margin: CameraLookFileParser.jacobianMargin))
                #expect(Self.edgesAdvance(residual: values, size: n, margin: CameraLookFileParser.jacobianMargin))
                #expect(CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: values, size: n, margin: CameraLookFileParser.jacobianMargin).isEmpty)
                #expect(Self.outsideCubeAdvances(residual: values, size: n, margin: CameraLookFileParser.jacobianMargin))
                // Line ends drawn in [−0.5, 1.5]³: most lines leave the cube.
                for _ in 0..<24 {
                    let p = [next() * 2 - 0.5, next() * 2 - 0.5, next() * 2 - 0.5], q = [next() * 2 - 0.5, next() * 2 - 0.5, next() * 2 - 0.5]
                    if (p + q).contains(where: { $0 < 0 || $0 > 1 }) { leaving += 1 }
                    broken += Self.walk(residual: values, size: n, from: p, to: q, steps: 60, margin: CameraLookFileParser.jacobianMargin).belowMargin
                }
            case "invalidTable:residualJacobian": refusedByJacobian += 1
            case "invalidTable:residualJacobianOutside": refusedOutside += 1
            default:
                #expect(outcome.hasPrefix("invalidTable:"), "a generated table is refused by a numeric rule only: \(outcome)")
                refusedOtherwise += 1
            }
        }
        #expect(broken == 0, "an accepted look doubled back or advanced by less than the margin")
        #expect(accepted >= 16 && refusedByJacobian >= 1 && refusedOutside >= 1 && leaving >= accepted * 12,
                "accepted \(accepted) (\(leaving) lines leave the cube), refused by the Jacobian rule inside the cube \(refusedByJacobian), outside it \(refusedOutside), by another rule \(refusedOtherwise)")
    }

    // MARK: The manifest and the defaults file

    @Test("K-8 (reader): the manifest lists each look with its hash and labels and agrees with the files; hostile manifests are typed failures")
    func manifest() throws {
        let manifest = try CameraLookManifestParser.parse(try Self.fixture("valid/camera-looks.json"))
        #expect(manifest.schemaVersion == 1 && manifest.looks.count == 4)
        for row in manifest.looks {
            let look = try CameraLookFileParser.parse(try Self.fixture("valid/\(row.path)"))
            #expect(row.disagreement(with: look) == nil, "\(row.path)")
            #expect(row.path == "\(row.id)/\(row.version).trlook.json" && row.substitutes.isEmpty)
        }
        let a = try #require(manifest.looks.first { $0.id == "test.synthetic.a" && $0.version == 1 })
        let b = try CameraLookFileParser.parse(try Self.fixture("valid/test.synthetic.b/1.trlook.json"))
        #expect(a.disagreement(with: b) != nil, "a row never accepts another look's file")
        #expect(try CameraLookManifestParser.parse(Array(#"{"looks":[],"schemaVersion":1}"#.utf8)) == .empty)
        func kind(_ text: String) -> ParseFailure.Kind? {
            do throws(ParseFailure) {
                _ = try CameraLookManifestParser.parse(Array(text.utf8))
                return nil
            } catch {
                return error.kind
            }
        }
        let text = String(decoding: try Self.fixture("valid/camera-looks.json"), as: UTF8.self)
        #expect(kind(text) == nil)
        #expect(kind(#"{"looks":[],"schemaVersion":2}"#) == .unsupported && kind(#"{"looks":[]}"#) == .malformed && kind("[]") == .malformed)
        #expect(kind(#"{"looks":[],"schemaVersion":1,"extra":1}"#) == .malformed)
        #expect(kind(text.replacingOccurrences(of: #""path":"test.synthetic.a/1.trlook.json""#, with: #""path":"../1.trlook.json""#)) == .malformed)
        #expect(kind(text.replacingOccurrences(of: #""path":"test.synthetic.a/1.trlook.json""#, with: #""path":"/tmp/1.trlook.json""#)) == .malformed)
        #expect(kind(text.replacingOccurrences(of: #""path":"test.synthetic.a/1.trlook.json""#, with: #""path":"test.synthetic.b/1.trlook.json""#)) == .malformed,
                "two rows never name the same file")
        #expect(kind(text.replacingOccurrences(of: #""status":"unqualified""#, with: #""status":"qualified""#)) == .malformed, "qualified needs evidence")
        #expect(kind(text.replacingOccurrences(of: #""id":"test.synthetic.b""#, with: #""id":"test.synthetic.a""#)) == .malformed, "a look is listed once")
        #expect(CameraLookManifestParser.isRelativePath("a.b/1.trlook.json") && !CameraLookManifestParser.isRelativePath("a/../b")
            && !CameraLookManifestParser.isRelativePath("") && !CameraLookManifestParser.isRelativePath("a//b") && !CameraLookManifestParser.isRelativePath("a b"))
    }

    @Test("U-5 (reader): the camera defaults file — the canonical bytes parse; anything else is a typed failure, never a partial result")
    func cameraDefaults() throws {
        func parse(_ text: String) -> Result<ParsedCameraDefaults, ParseFailure> {
            do throws(ParseFailure) {
                return .success(try CameraDefaultsDocumentParser.parse(Array(text.utf8)))
            } catch {
                return .failure(error)
            }
        }
        func kind(_ text: String) -> ParseFailure.Kind? {
            if case .failure(let failure) = parse(text) { return failure.kind }
            return nil
        }
        #expect(try parse(#"{"defaults":[],"version":1}"#).get().defaults.isEmpty)
        let two = try parse(#"{"defaults":[{"lookID":"canon-eos-r7.faithful","make":"Canon","model":"Canon EOS R7"},{"lookID":null,"make":"Canon","model":"Canon EOS R10"}],"version":1}"#).get()
        #expect(two.defaults.map(\.lookID) == ["canon-eos-r7.faithful", nil] && two.defaults.map(\.model) == ["Canon EOS R7", "Canon EOS R10"])
        #expect(kind(#"{"defaults":[],"version":2}"#) == .unsupported && kind(#"{"defaults":[]}"#) == .malformed && kind("") == .malformed)
        #expect(kind(#"{"defaults":[],"version":1,"x":1}"#) == .malformed && kind(#"{"defaults":{},"version":1}"#) == .malformed)
        #expect(kind(#"{"defaults":[{"lookID":"Bad ID","make":"Canon","model":"R7"}],"version":1}"#) == .malformed)
        #expect(kind(#"{"defaults":[{"lookID":null,"make":" ","model":"R7"}],"version":1}"#) == .malformed)
        #expect(kind(#"{"defaults":[{"lookID":null,"make":"Canon"}],"version":1}"#) == .malformed)
        #expect(kind(#"{"defaults":[{"lookID":null,"make":"Canon","model":"R7","path":"x"}],"version":1}"#) == .malformed)
        let many = (0..<257).map { #"{"lookID":null,"make":"M","model":"C\#($0)"}"# }.joined(separator: ",")
        #expect(kind(#"{"defaults":[\#(many)],"version":1}"#) == .limitExceeded)
        #expect(kind(String(repeating: " ", count: 129 * 1024) + "{}") == .limitExceeded)
    }

    // MARK: The recipe operation

    static let hash = String(repeating: "5e", count: 32)

    static func look(_ params: String) -> String { #"{"id":"cameraLook","params":\#(params),"version":1}"# }
    static func reference(id: String = "canon-eos-r7.faithful", sha256: String = hash, version: String = "1") -> String {
        look(#"{"look":{"id":"\#(id)","sha256":"\#(sha256)","version":\#(version)}}"#)
    }

    static func recipe(_ operations: String, graph: String = "3") -> [UInt8] {
        Array(#"{"acceptedArtifacts":[],"graphVersion":\#(graph),"maskRoots":[],"operations":[\#(operations)],"profileDependencies":[],"providerConfig":{"decoderSelection":"pinned","decoderVersion":"8","kind":"cameraRaw","providerID":"apple.cirawfilter"},"schemaVersion":1,"sourceAssetID":"0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"}"#.utf8)
    }

    static func failure(_ operations: String, graph: String = "3") -> ParseFailure? {
        do throws(ParseFailure) {
            _ = try RecipeDecoder.decode(recipe(operations, graph: graph))
            return nil
        } catch {
            return error
        }
    }

    @Test("K-2 (read): the reference decodes; every other shape is malformed; order, duplicate and graph gate; the table mirror")
    func recipeOperation() throws {
        let parsed = try RecipeDecoder.decode(Self.recipe(Self.reference()))
        #expect(parsed.operations == [.cameraLook(id: "canon-eos-r7.faithful", version: 1, sha256: Self.hash)])
        #expect(parsed.operations.first?.id == "cameraLook" && RecipeDecoder.parsedOperationVersions["cameraLook"] == [1])
        let exposure = #"{"id":"exposure","params":{"ev":0.37},"version":1}"#
        let manual = #"{"id":"lensManual","params":{"distortion":12,"vignetting":{"amount":0,"midpoint":50}},"version":1}"#
        #expect(try RecipeDecoder.decode(Self.recipe(manual + "," + Self.reference() + "," + exposure)).operations.map(\.id) == ["lensManual", "cameraLook", "exposure"])
        #expect(try RecipeDecoder.decode(Self.recipe(Self.reference(version: "65535"))).operations == [.cameraLook(id: "canon-eos-r7.faithful", version: 65535, sha256: Self.hash)])
        // Strict rejections.
        let malformed = [
            Self.look("{}"), Self.look(#"{"look":null}"#), Self.look(#"{"look":"canon-eos-r7.faithful"}"#), Self.look("[]"),
            Self.look(#"{"look":{"id":"a","sha256":"\#(Self.hash)","version":1},"amount":50}"#),
            Self.look(#"{"look":{"id":"a","sha256":"\#(Self.hash)","version":1,"name":"x"}}"#),
            Self.look(#"{"look":{"id":"a","sha256":"\#(Self.hash)"}}"#),
            Self.reference(id: "Canon EOS R7"), Self.reference(id: ""), Self.reference(id: String(repeating: "a", count: 65)), Self.reference(id: "a_b"),
            Self.reference(sha256: String(repeating: "5E", count: 32)), Self.reference(sha256: String(repeating: "5e", count: 31)),
            Self.reference(sha256: String(repeating: "zz", count: 32)), Self.reference(version: "0"), Self.reference(version: "65536"),
            Self.reference(version: "1.5"), Self.reference(version: #""1""#), Self.reference(version: "-1"),
        ]
        for operations in malformed { #expect(Self.failure(operations)?.kind == .malformed, "\(operations)") }
        #expect(Self.failure(Self.reference() + "," + Self.reference())?.reason == "cameraLook appears twice")
        #expect(Self.failure(exposure + "," + Self.reference())?.reason == "operations are not in the graph order")
        #expect(Self.failure(Self.reference() + "," + manual)?.reason == "operations are not in the graph order")
        #expect(Self.failure(Self.reference(), graph: "2")?.kind == .malformed && Self.failure(Self.reference(), graph: "1")?.kind == .malformed)
        #expect(Self.failure(#"{"id":"cameraLook","params":{},"version":2}"#)?.kind == .unsupported, "a later version is unsupported, its parameters unread")
        // A malformed look wins over a later unsupported operation; a valid one does not hide it.
        let dehaze = #"{"id":"dehaze","params":{},"version":2}"#
        #expect(Self.failure(Self.look("{}") + "," + dehaze)?.kind == .malformed)
        #expect(Self.failure(Self.reference() + "," + dehaze)?.reason == "operation dehaze version 2 is not available in this build")
        // The structural mirror still declares the kind where the registry does.
        let entry = try #require(RecipeOperationTable.entry("cameraLook"))
        #expect(entry.firstGraphVersion == 3 && RecipeOperationTable.entry("lensManual")?.order == entry.order - 1
            && RecipeOperationTable.entry("exposure")?.order == entry.order + 1)
    }
}

/// K-1 (operator sheet section 2 "Fuzzing"): the bounded macOS half of fuzzing for the look
/// reader. 25,000 seeded mutations of the committed synthetic seeds (the identity look,
/// TEST-LOOK-A/B at N = 9, two looks just inside the Jacobian rules' margin and five hostile files) must each end in a look that keeps its
/// invariants or a typed failure: no crash, trap or hang, peak footprint growth under 100 MB.
/// Engine: seeded mutation (macOS); coverage-guided libFuzzer runs on Linux
/// (`.github/workflows/fuzz-parsers.yml`, target `FuzzCameraLook`) and is reported separately.
@Suite("K-1 camera look reader mutation tests", .serialized)
struct S18CameraLookMutationTests {
    @Test("Look reader: 25,000 seeded mutations end in a valid look or a typed failure")
    func lookReader() throws {
        let corpus = ParserMutationTests.seeds("camera-look")
        try #require(corpus.count >= 5, "the committed camera-look seeds are readable")
        var violations = 0
        let tally = S17LensMutationTests.run(seed: 0x5EED_1801, corpus: corpus) { input in
            do throws(CameraLookFileFailure) {
                let look = try CameraLookFileParser.parse(input)
                let n = look.residualSize
                if look.tone.count != 1025 || look.matrix.count != 9 || look.residual.count != n * n * n * 3 { violations += 1 }
                if look.tone.first != 0 || look.tone.last != 1 || !zip(look.tone, look.tone.dropFirst()).allSatisfy({ $0 < $1 }) { violations += 1 }
                if !look.residual.allSatisfy({ $0.isFinite && abs($0) <= 0.25 }) || !(look.minimumFoldRatio >= 0.10) { violations += 1 }
                if !CameraLookFileParser.residualJacobianIsPositive(residual: look.residual, size: n, margin: 0.10)
                    || !S18CameraLookFileTests.edgesAdvance(residual: look.residual, size: n, margin: 0.10) { violations += 1 }
                if !CameraLookFileParser.residualJacobianFailingRegionsOutsideCube(residual: look.residual, size: n, margin: 0.10).isEmpty
                    || !S18CameraLookFileTests.outsideCubeAdvances(residual: look.residual, size: n, margin: 0.10) { violations += 1 }
                if !CameraLookFileParser.isLookID(look.id) || !CameraLookFileParser.isLowercaseSHA256(look.sha256) { violations += 1 }
                return nil
            } catch {
                return error.parseFailure
            }
        }
        S17LensMutationTests.check("CameraLookFileParser", tally)
        #expect(violations == 0, "an accepted look broke a format-1 invariant")
    }

    @Test("Look manifest and camera defaults readers: 25,000 seeded mutations each end in a value or a typed failure")
    func manifestAndDefaults() throws {
        let manifest = [UInt8](try Data(contentsOf: S09RecipeDecoderTests.fixtureURL("camera-looks/valid/camera-looks.json")))
        let defaults = Array(#"{"defaults":[{"lookID":"canon-eos-r7.faithful","make":"Canon","model":"Canon EOS R7"},{"lookID":null,"make":"Canon","model":"Canon EOS R10"}],"version":1}"#.utf8)
        let corpus = [manifest, defaults, Array(#"{"looks":[],"schemaVersion":1}"#.utf8), Array(#"{"defaults":[],"version":1}"#.utf8)]
        let manifestTally = S17LensMutationTests.run(seed: 0x5EED_1802, corpus: corpus) { input in
            do throws(ParseFailure) {
                _ = try CameraLookManifestParser.parse(input)
                return nil
            } catch {
                return error
            }
        }
        S17LensMutationTests.check("CameraLookManifestParser", manifestTally)
        let defaultsTally = S17LensMutationTests.run(seed: 0x5EED_1803, corpus: corpus) { input in
            do throws(ParseFailure) {
                _ = try CameraDefaultsDocumentParser.parse(input)
                return nil
            } catch {
                return error
            }
        }
        S17LensMutationTests.check("CameraDefaultsDocumentParser", defaultsTally)
    }
}
