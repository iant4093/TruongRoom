import Foundation
import PhotoDomain
import Testing

/// E-LRP batch 2 finding F3: Lightroom stores its Transform in the photo's **unrotated sensor frame**. On the
/// orientation-8 R7 file K2 (6,960 × 4,640 sensor, shown 4,640 × 6,960; Lightroom 15.5, installation;
/// the private feasibility lab, `map_LR`
/// of b2-K2-001…004) Aspect −50 narrowed the displayed width, Vertical +50 enlarged the displayed right side and
/// Rotate +5 turned the content as on a landscape file. ``PerspectiveXMPMapping/displayed(_:orientation:)`` takes
/// the numbers into our frame S by conjugating with the orientation (first principles), never by fitting.
@Suite("E-LRP F3: Lightroom's Transform numbers are in the sensor frame; every EXIF orientation")
struct LRPPerspectiveFrameTests {
    static let sensorWidth = 6960
    static let sensorHeight = 4640

    /// A sensor-frame point shown in S by `orientation` (continuous, centred coordinates through the matrix).
    static func oriented(_ point: GeometryPoint, _ orientation: ExifOrientation) -> GeometryPoint {
        let element = DihedralTransform(orientation)
        let size = element.outputSize(width: sensorWidth, height: sensorHeight)
        let moved = element.matrix.applied(toX: point.x - Double(sensorWidth) / 2, y: point.y - Double(sensorHeight) / 2)
        return GeometryPoint(x: moved.x + Double(size.width) / 2, y: moved.y + Double(size.height) / 2)
    }

    static func plan(_ perspective: PerspectiveValues, width: Int, height: Int) -> GeometryPlan {
        GeometryPlan(crop: CropValues.identity.with(constrain: false), perspective: perspective, sourceWidth: width, sourceHeight: height)
    }

    /// The largest distance between "render in the sensor frame, then orient" and "orient, then render the converted
    /// values in S" over a grid of sensor points.
    static func worstMiss(_ sensor: PerspectiveValues, _ orientation: ExifOrientation) throws -> Double {
        let size = DihedralTransform(orientation).outputSize(width: sensorWidth, height: sensorHeight)
        let inSensor = plan(sensor, width: sensorWidth, height: sensorHeight)
        let inS = plan(PerspectiveXMPMapping.displayed(sensor, orientation: orientation), width: size.width, height: size.height)
        var worst = 0.0
        for i in 0...8 {
            for j in 0...8 {
                let p = GeometryPoint(x: Double(sensorWidth) * Double(i) / 8, y: Double(sensorHeight) * Double(j) / 8)
                let expected = oriented(try #require(inSensor.outputPoint(source: p)), orientation)
                let shown = try #require(inS.outputPoint(source: oriented(p, orientation)))
                worst = max(worst, ((shown.x - expected.x) * (shown.x - expected.x) + (shown.y - expected.y) * (shown.y - expected.y)).squareRoot())
            }
        }
        return worst
    }

    static let exactCases: [PerspectiveValues] = [
        PerspectiveValues.identity.with(.vertical, 50), PerspectiveValues.identity.with(.vertical, -35),
        PerspectiveValues.identity.with(.horizontal, 40), PerspectiveValues.identity.with(.rotate, 50),
        PerspectiveValues.identity.with(.x, 100), PerspectiveValues.identity.with(.y, -250), PerspectiveValues.identity.with(.scale, 120),
        PerspectiveValues.identity.with(.vertical, 30).with(.rotate, -35).with(.scale, 110).with(.x, 60).with(.y, 40),
        PerspectiveValues.identity.with(.horizontal, -20).with(.x, -80).with(.y, 75),
    ]

    @Test("Each orientation: the converted values render what Lightroom's numbers render in the sensor frame (single tilts, Rotate, Scale, offsets: exact)")
    func conjugationExact() throws {
        for orientation in ExifOrientation.allCases {
            for values in Self.exactCases {
                let miss = try Self.worstMiss(values, orientation)
                #expect(miss < 1e-6, "\(orientation) \(values): \(miss) px")
            }
            // Version 1 (exactly odd Aspect, Y down) is exact too, Aspect included.
            let v1 = try PerspectiveValues(vertical: 25, rotateTenths: 30, aspect: 40, xTenths: 70, yTenths: -90, version: 1)
            #expect(try Self.worstMiss(v1, orientation) < 1e-6, "\(orientation) v1")
            #expect(PerspectiveXMPMapping.displayed(v1, orientation: orientation).version == 1)
        }
    }

    @Test("Version 2's Aspect under a quarter turn is within 1.6 px at ±50 and 6.5 px at ±100 (its scales are not exactly odd); without one it is exact")
    func conjugationAspect() throws {
        for orientation in ExifOrientation.allCases {
            for aspect in [-50, 50, -100, 100] {
                let miss = try Self.worstMiss(PerspectiveValues.identity.with(.aspect, aspect).with(.y, 30), orientation)
                if orientation.swapsAxes {
                    #expect(miss < (abs(aspect) == 50 ? 1.6 : 6.5), "\(orientation) aspect \(aspect): \(miss) px")
                } else {
                    #expect(miss < 1e-6, "\(orientation) aspect \(aspect): \(miss) px")
                }
            }
        }
    }

    @Test("Round trip: sensor(displayed(v)) is v for every orientation and both versions; up is the identity")
    func roundTrip() throws {
        let cases = Self.exactCases + [
            PerspectiveValues.identity.with(.vertical, 60).with(.horizontal, -45).with(.aspect, 33).with(.rotate, 7),
            try PerspectiveValues(vertical: -10, horizontal: 20, rotateTenths: -5, aspect: -60, scale: 90, xTenths: 1000, yTenths: -1000, version: 1),
        ]
        for orientation in ExifOrientation.allCases {
            for values in cases {
                let shown = PerspectiveXMPMapping.displayed(values, orientation: orientation)
                #expect(PerspectiveXMPMapping.sensor(shown, orientation: orientation) == values, "\(orientation) \(values)")
                if orientation == .up { #expect(shown == values) }
            }
        }
        #expect(PerspectiveXMPMapping.displayed(.identity, orientation: .left) == .identity)
    }

    @Test("The quarter turns and flips by value: Vertical and Horizontal exchange, Aspect changes sign, a flip negates Rotate")
    func byValue() throws {
        let values = PerspectiveValues.identity.with(.vertical, 50).with(.rotate, 50).with(.aspect, -50).with(.x, 100)
        // Orientation 8 (left; K2): the sensor's bottom is shown on the right, its right side at the top.
        let left = PerspectiveXMPMapping.displayed(values, orientation: .left)
        #expect(left.vertical == 0 && left.horizontal == 50 && left.rotateTenths == 50 && left.aspect == 50 && left.xTenths == 0 && left.yTenths == 100)
        // Orientation 6 (right): the sensor's bottom is shown on the left, its right side at the bottom.
        let right = PerspectiveXMPMapping.displayed(values, orientation: .right)
        #expect(right.vertical == 0 && right.horizontal == -50 && right.rotateTenths == 50 && right.aspect == 50 && right.yTenths == -100)
        // Orientation 3 (down): a half turn.
        let down = PerspectiveXMPMapping.displayed(values, orientation: .down)
        #expect(down.vertical == -50 && down.horizontal == 0 && down.rotateTenths == 50 && down.aspect == -50 && down.xTenths == -100)
        // Orientation 2 (mirrored): a flip negates Rotate and X, keeps Vertical.
        let mirrored = PerspectiveXMPMapping.displayed(values, orientation: .upMirrored)
        #expect(mirrored.vertical == 50 && mirrored.rotateTenths == -50 && mirrored.aspect == -50 && mirrored.xTenths == -100)
    }

    /// Lightroom's displacements (px) of the displayed frame's corners TL, TR, BL, BR on K2 (4,640 × 6,960 shown), from `map_LR`.
    static let k2: [(field: PerspectiveField, value: Int, corners: [(dx: Double, dy: Double)])] = [
        (.aspect, -50, [(108.0, -169.8), (-107.9, -169.8), (108.0, 169.8), (-107.9, 169.8)]),
        (.aspect, 50, [(-113.2, 161.9), (113.2, 161.9), (-113.2, -161.9), (113.2, -162.0)]),
        (.rotate, 50, [(312.1, -188.9), (294.4, 215.4), (-294.4, -215.4), (-312.1, 188.9)]),
    ]

    @Test("K2 (orientation 8): Aspect ±50 and Rotate +5 move the corners as Lightroom's did, within 2 px (the target's p95 line)")
    func lightroomK2() throws {
        let size = (width: 4640, height: 6960)
        let corners = [(0.0, 0.0), (Double(size.width), 0.0), (0.0, Double(size.height)), (Double(size.width), Double(size.height))]
        for row in Self.k2 {
            let values = PerspectiveXMPMapping.displayed(PerspectiveValues.identity.with(row.field, row.value), orientation: .left)
            let plan = Self.plan(values, width: size.width, height: size.height)
            for (corner, lightroom) in zip(corners, row.corners) {
                let shown = try #require(plan.outputPoint(source: GeometryPoint(x: corner.0, y: corner.1)))
                let dx = shown.x - corner.0 - lightroom.dx, dy = shown.y - corner.1 - lightroom.dy
                #expect((dx * dx + dy * dy).squareRoot() <= 2, "\(row.field) \(row.value) at \(corner): moved \(shown.x - corner.0),\(shown.y - corner.1)")
            }
        }
    }

    @Test("K2 (orientation 8): Vertical +50 is a keystone of the displayed sides like Lightroom's (left side shorter, right side taller)")
    func lightroomK2Vertical() throws {
        // Lightroom: TL (−305.9, +388.3), TR (+1,060.0, −499.7), BL (−305.9, −388.2), BR (+1,060.1, +499.7). Our keystone's
        // centring and size are a card of their own (O-7, ADR-099.2c); the frame and the side it enlarges are this fix.
        let values = PerspectiveXMPMapping.displayed(PerspectiveValues.identity.with(.vertical, 50), orientation: .left)
        #expect(values.vertical == 0 && values.horizontal == 50)
        let plan = Self.plan(values, width: 4640, height: 6960)
        let tl = try #require(plan.outputPoint(source: GeometryPoint(x: 0, y: 0)))
        let bl = try #require(plan.outputPoint(source: GeometryPoint(x: 0, y: 6960)))
        let tr = try #require(plan.outputPoint(source: GeometryPoint(x: 4640, y: 0)))
        let br = try #require(plan.outputPoint(source: GeometryPoint(x: 4640, y: 6960)))
        #expect(tl.y > 0 && bl.y < 6960, "the left side is shorter")
        #expect(tr.y < 0 && br.y > 6960, "the right side is taller")
        #expect(abs(tl.y - tr.y) > 1 && abs((tl.y + bl.y) / 2 - 3480) < 1e-6, "symmetric about the horizontal centre line")
    }
}
