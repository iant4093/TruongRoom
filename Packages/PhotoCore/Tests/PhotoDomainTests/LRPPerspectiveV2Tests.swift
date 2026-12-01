import Foundation
import PhotoDomain
import Testing

/// ADR-099.2a: `perspective` version 2 (OP-PERSPECTIVE-2) reproduces the Transform response Lightroom
/// Classic showed in E-LRP batch 1 (source A, 6,960 × 4,640; Lightroom 15.5, installation;
/// the private feasibility lab,
/// `map_LR` of A-203…A-210: each feature's displacement from Lightroom's own baseline). Version 1
/// keeps rendering exactly as before (ADR-099.3).
@Suite("ADR-099.2a: perspective v2 follows Lightroom's measured Rotate, Aspect and X/Y offsets")
struct LRPPerspectiveV2Tests {
    static let width = 6960
    static let height = 4640

    static func plan(_ perspective: PerspectiveValues) -> GeometryPlan {
        GeometryPlan(crop: CropValues.identity.with(constrain: false), perspective: perspective, sourceWidth: width, sourceHeight: height)
    }

    /// Where the content at a source point is shown (an uncropped frame: output pixels = source pixels).
    static func shown(_ perspective: PerspectiveValues, _ x: Double, _ y: Double) throws -> GeometryPoint {
        try #require(plan(perspective).outputPoint(source: GeometryPoint(x: x, y: y)))
    }

    /// Lightroom's displacements (px) of the frame's corners and centre, from `map_LR`.
    static let lightroom: [(field: PerspectiveField, value: Int, points: [(x: Double, y: Double, dx: Double, dy: Double)])] = [
        (.rotate, -50, [(0, 0, -188.9, 312.1), (6960, 0, -215.4, -294.4), (0, 4640, 215.4, 294.4), (6960, 4640, 189.0, -312.1)]),
        (.rotate, 50, [(0, 0, 215.4, -294.5), (6960, 0, 188.9, 312.1), (0, 4640, -188.9, -312.1), (6960, 4640, -215.4, 294.4)]),
        (.x, 100, [(0, 0, 564.8, -0.1), (3480, 2320, 564.7, 0.0), (6960, 4640, 564.7, 0.2)]),
        (.y, 100, [(0, 0, 0.2, -376.3), (3480, 2320, 0.0, -376.4), (6960, 4640, 0.2, -376.2)]),
    ]

    @Test("Rotate ±5.0 and X/Y +10.0 move the frame's corners as Lightroom's did, within 2 px (the target's p95 line)")
    func lightroomDisplacements() throws {
        for row in Self.lightroom {
            let perspective = PerspectiveValues.identity.with(row.field, row.value)
            #expect(perspective.version == 2)
            for point in row.points {
                let shown = try Self.shown(perspective, point.x, point.y)
                let miss = ((shown.x - point.x - point.dx) * (shown.x - point.x - point.dx) + (shown.y - point.y - point.dy) * (shown.y - point.y - point.dy))
                    .squareRoot()
                #expect(miss <= 2, "\(row.field) \(row.value) at \(point.x),\(point.y): moved \(shown.x - point.x),\(shown.y - point.y)")
            }
        }
    }

    @Test("Aspect ±50 scales x and y about the centre as Lightroom's (within 3e-4, about 1 px at the edge)")
    func lightroomAspect() throws {
        // Lightroom's scales: its own-baseline fit refined by the direct Lightroom-to-TruongRoom correspondence (A-205/A-206).
        for (aspect, lx, ly) in [(-50, 1.048935, 0.953909), (50, 0.953585, 1.049302)] {
            let perspective = PerspectiveValues.identity.with(.aspect, aspect)
            let centre = try Self.shown(perspective, 3480, 2320)
            let right = try Self.shown(perspective, 4480, 2320)
            let down = try Self.shown(perspective, 3480, 3320)
            #expect(abs(centre.x - 3480) < 1e-9 && abs(centre.y - 2320) < 1e-9)
            #expect(abs((right.x - centre.x) / 1000 - lx) <= 3e-4 && abs((down.y - centre.y) / 1000 - ly) <= 3e-4, "aspect \(aspect)")
        }
    }

    @Test("Version 2's Rotate is the crop angle's negative; version 1's is the crop angle (unchanged)")
    func rotateSign() throws {
        let crop = CropValues.identity.with(constrain: false)
        let v2 = GeometryPlan(crop: crop, perspective: PerspectiveValues.identity.with(.rotate, 50), sourceWidth: Self.width, sourceHeight: Self.height)
        let v1 = GeometryPlan(crop: crop, perspective: try PerspectiveValues(rotateTenths: 50, version: 1), sourceWidth: Self.width,
                              sourceHeight: Self.height)
        let minus = GeometryPlan(crop: try CropValues(angleHundredths: -500, aspect: .original, constrain: false), sourceWidth: Self.width,
                                 sourceHeight: Self.height)
        let plus = GeometryPlan(crop: try CropValues(angleHundredths: 500, aspect: .original, constrain: false), sourceWidth: Self.width,
                                sourceHeight: Self.height)
        #expect(v2.affine == minus.affine && v1.affine == plus.affine)
        #expect(v2.angleRadians == -v1.angleRadians)
    }

    @Test("Version 1 renders exactly as before: OP-PERSPECTIVE-1's matrices are the card's formula bit for bit")
    func versionOneUnchanged() throws {
        let v1 = try PerspectiveValues(vertical: -60, horizontal: 35, rotateTenths: 25, aspect: 20, scale: 120, xTenths: -125, yTenths: 80, version: 1)
        let h = try #require(PerspectiveHomography(v1, sourceWidth: Self.width, sourceHeight: Self.height))
        // A = translate(x·W/200, y·H/200) · scale · diag(2^(a/200), 2^(−a/200)): its effect at the centre.
        let w = Double(Self.width), hh = Double(Self.height)
        let stretch = pow(2, 20.0 / 200)
        let a = ProjectiveMatrix.translation(-12.5 * w / 200, 8 * hh / 200).multiplied(by: .diagonal(1.2 * stretch, 1.2 / stretch))
        let f = PerspectiveModel.focalPixels(sourceWidth: Self.width, sourceHeight: Self.height)
        let tilt = PerspectiveModel.maximumTiltDegrees * .pi / 180
        let alpha = PerspectiveModel.verticalSign * -60.0 / 100 * tilt, beta = PerspectiveModel.horizontalSign * 35.0 / 100 * tilt
        let rx = ProjectiveMatrix([1, 0, 0, 0, cos(alpha), -sin(alpha), 0, sin(alpha), cos(alpha)])
        let ry = ProjectiveMatrix([cos(beta), 0, sin(beta), 0, 1, 0, -sin(beta), 0, cos(beta)])
        let forward = a.multiplied(by: .diagonal(f, f)).multiplied(by: rx).multiplied(by: ry).multiplied(by: .diagonal(1 / f, 1 / f))
        #expect(h.forward == forward)
        #expect(v1.rotateHundredths == 250)
    }

    @Test("Versions: new values are 2; an edit keeps the recorded version; identity carries 2; 3 is refused; the element writes its own")
    func versions() throws {
        #expect(PerspectiveValues.algorithmVersion == 2 && PerspectiveValues.renderableVersions == [1, 2])
        #expect(PerspectiveValues.identity.with(.x, 5).version == 2)
        let v1 = try PerspectiveValues(aspect: 10, version: 1)
        #expect(v1.with(.x, 5).version == 1 && v1.with(.aspect, 0).isIdentity && v1.with(.aspect, 0) == .identity)
        #expect(throws: PhotoError.self) { try PerspectiveValues(aspect: 10, version: 3) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let one = String(decoding: try encoder.encode(PerspectiveOperationElement(v1)), as: UTF8.self)
        let two = String(decoding: try encoder.encode(PerspectiveOperationElement(PerspectiveValues.identity.with(.aspect, 10))), as: UTF8.self)
        #expect(one.hasSuffix(#""version":1}"#) && two.hasSuffix(#""version":2}"#))
        #expect(one.dropLast(2) == two.dropLast(2), "the same parameters in both versions")
    }

    @Test("Lightroom's Transform fields import as version 2")
    func xmpImportIsVersionTwo() throws {
        let imported = try #require(PerspectiveXMPMapping.importPerspective(LightroomPerspectiveFields(rotate: 5, aspect: -50, x: 10, y: 10)))
        #expect(imported.perspective.version == 2 && imported.perspective.rotateTenths == 50 && imported.perspective.yTenths == 100)
    }
}
