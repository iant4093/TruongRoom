import Foundation
import PhotoDomain
import Testing

/// S16 crop tool rules as pure functions: the constrain solver (G-8), the straighten angle, handle
/// and move edits, aspect edits, the one canvas ↔ source mapping (G-10) and the Lightroom crop
/// mapping (X-1, structural and unverified).
@Suite("S16 domain: constrain solver, crop edits, canvas mapping, Lightroom crop mapping")
struct S16CropEditingTests {
    let fixtures = try! S16GeometryFixtures.load()
    let width = 6960
    let height = 4640

    func hundredths(_ degrees: Double) -> Int { Int((degrees * 100).rounded(.toNearestOrAwayFromZero)) }

    func isClose(_ a: CropRect, _ b: CropRect, _ tolerance: Double = 1e-9) -> Bool {
        abs(a.left - b.left) <= tolerance && abs(a.top - b.top) <= tolerance && abs(a.right - b.right) <= tolerance
            && abs(a.bottom - b.bottom) <= tolerance
    }

    // MARK: Constrain (G-8)

    @Test("G-8: the largest centered rectangle equals the oracle's closed form (R7 3:2 at 1.72° is 6663.015 × 4442.010)")
    func inscribed() throws {
        #expect(fixtures.analytic.inscribed.count >= 6)
        for fixture in fixtures.analytic.inscribed {
            let frame = CropFrame(sourceWidth: fixture.sourceWidth, sourceHeight: fixture.sourceHeight, angleHundredths: hundredths(fixture.angle))
            let rect = CropConstraint.largestCentered(aspect: fixture.aspect, frame: frame)
            #expect(abs(rect.width * Double(fixture.sourceWidth) - fixture.width) < 1e-6, "aspect \(fixture.aspect) at \(fixture.angle)")
            #expect(abs(rect.height * Double(fixture.sourceHeight) - fixture.height) < 1e-6)
            #expect(abs(rect.left - fixture.left) < 1e-9 && abs(rect.top - fixture.top) < 1e-9)
            #expect(frame.isValid(rect), "the solved rectangle is valid")
            let larger = CropRect(left: 0.5 - rect.width / 2 * 1.0001, top: 0.5 - rect.height / 2 * 1.0001,
                                  right: 0.5 + rect.width / 2 * 1.0001, bottom: 0.5 + rect.height / 2 * 1.0001)
            #expect(!frame.isValid(larger), "and nothing larger of that aspect is")
        }
        let first = CropConstraint.largestCentered(aspect: 1.5, frame: CropFrame(sourceWidth: width, sourceHeight: height, angleHundredths: 172))
        #expect(abs(first.width * 6960 - 6663.015) < 0.001 && abs(first.height * 4640 - 4442.010) < 0.001, "the brief's numbers")
        let unrotated = CropConstraint.largestCentered(aspect: 1.5, frame: CropFrame(sourceWidth: width, sourceHeight: height, angleHundredths: 0))
        #expect(isClose(unrotated, .full, 1e-12))
    }

    @Test("G-8: off-center, the closed form is the largest valid rectangle; the general solver agrees and refuses a region that is not star-shaped")
    func offCenterAndGeneral() throws {
        var random = G3Random(seed: 0x16_08)
        for _ in 0..<200 {
            let frame = CropFrame(sourceWidth: width, sourceHeight: height, angleHundredths: Int.random(in: -4500...4500, using: &random))
            let aspect = Double.random(in: 0.3...3, using: &random)
            let dx = Double.random(in: -1500...1500, using: &random), dy = Double.random(in: -900...900, using: &random)
            let k = CropConstraint.largestHalfHeight(aspect: aspect, offsetX: dx, offsetY: dy, frame: frame)
            guard k > 1 else { continue }
            func rect(_ half: Double) -> CropRect {
                let cx = 0.5 + dx / 6960, cy = 0.5 + dy / 4640
                return CropRect(left: cx - aspect * half / 6960, top: cy - half / 4640, right: cx + aspect * half / 6960, bottom: cy + half / 4640)
            }
            #expect(frame.isValid(rect(k)), "angle \(frame.angleRadians), aspect \(aspect), offset \(dx),\(dy)")
            #expect(!frame.isValid(rect(k * 1.0001)), "angle \(frame.angleRadians), aspect \(aspect), offset \(dx),\(dy)")
        }
        for angle in [172, -1300, 4500] {
            let frame = CropFrame(sourceWidth: width, sourceHeight: height, angleHundredths: angle)
            let general = try CropConstraint.largestGeneral(aspect: 1.5, centerX: 3480, centerY: 2320, sourceWidth: 6960, sourceHeight: 4640) {
                frame.sourcePoint(x: $0.x / 6960, y: $0.y / 4640)
            }
            let closed = CropConstraint.largestHalfHeight(aspect: 1.5, offsetX: 0, offsetY: 0, frame: frame)
            #expect(abs(general.halfHeight - closed) < 1e-5 && abs(general.halfWidth - 1.5 * closed) < 1e-5, "at \(angle)")
        }
        // A valid ring around an invalid ring around a valid core: the search would land on the
        // outer answer, so the solver must refuse instead of returning a crop with a hole in it.
        let ring: (GeometryPoint) -> GeometryPoint = { point in
            let distance = max(abs(point.x - 500), abs(point.y - 500))
            return distance > 100 && distance < 200 ? GeometryPoint(x: -10, y: -10) : point
        }
        #expect(caughtPhotoError {
            _ = try CropConstraint.largestGeneral(aspect: 1, centerX: 500, centerY: 500, sourceWidth: 1000, sourceHeight: 1000, map: ring)
        }?.code == .invalidInput)
        #expect(caughtPhotoError {
            _ = try CropConstraint.largestGeneral(aspect: 1, centerX: 500, centerY: 500, sourceWidth: 1000, sourceHeight: 1000) { _ in
                GeometryPoint(x: -1, y: -1)
            }
        }?.code == .invalidInput, "the center is not valid")
        #expect(caughtPhotoError {
            _ = try CropConstraint.largestGeneral(aspect: 0, centerX: 500, centerY: 500, sourceWidth: 1000, sourceHeight: 1000) { $0 }
        }?.code == .invalidInput)
        let whole = try CropConstraint.largestGeneral(aspect: 2, centerX: 500, centerY: 250, sourceWidth: 1000, sourceHeight: 500) { $0 }
        #expect(abs(whole.halfWidth - 500) < 1e-5 && abs(whole.halfHeight - 250) < 1e-5)
    }

    @Test("Constrain on: a rectangle shrinks about its center, keeping its aspect, until valid; a valid one is unchanged")
    func fitted() throws {
        var random = G3Random(seed: 0xC0_45)
        var shrunk = 0, unchanged = 0
        for _ in 0..<400 {
            let frame = CropFrame(sourceWidth: width, sourceHeight: height, angleHundredths: Int.random(in: -4500...4500, using: &random))
            let cx = Double.random(in: 0.2...0.8, using: &random), cy = Double.random(in: 0.2...0.8, using: &random)
            let halfX = Double.random(in: 0.02...0.5, using: &random), halfY = Double.random(in: 0.02...0.5, using: &random)
            let rect = CropRect(left: cx - halfX, top: cy - halfY, right: cx + halfX, bottom: cy + halfY)
            let result = CropConstraint.fitted(rect, frame: frame)
            #expect(frame.isValid(result), "angle \(frame.angleRadians): \(rect) became \(result)")
            if frame.isValid(rect) {
                #expect(result == rect)
                unchanged += 1
            } else {
                #expect(abs(frame.pixelAspect(result) / frame.pixelAspect(rect) - 1) < 1e-9, "the aspect is kept")
                #expect(result.width <= rect.width + 1e-12 && result.height <= rect.height + 1e-12, "it never grows")
                shrunk += 1
            }
            let window = CropConstraint.fittedToWindow(rect, frame: frame)
            #expect(frame.isInsideWindow(window))
            if frame.isInsideWindow(rect) { #expect(window == rect) }
        }
        #expect(shrunk > 50 && unchanged > 20)
        let frame = CropFrame(sourceWidth: width, sourceHeight: height, angleHundredths: 1000)
        let start = CropConstraint.largestCentered(aspect: 1.5, frame: frame)
        let clamped = try #require(CropConstraint.clamped(from: start, to: .full, isValid: frame.isValid))
        #expect(frame.isValid(clamped) && isClose(clamped, start, 1e-9), "the largest rectangle cannot grow toward the full frame")
        #expect(CropConstraint.clamped(from: .full, to: start, isValid: frame.isValid) == start, "a valid candidate is taken as it is")
        let outside = CropRect(left: -0.2, top: 0, right: 0.5, bottom: 1)
        #expect(CropConstraint.clamped(from: .full, to: outside, isValid: frame.isValid) == nil, "an invalid start has no valid part")
    }

    // MARK: Straighten

    @Test("The level line: (0,0)→(1000,30) gives +1.72°, (0,0)→(20,1000) gives −1.15°; direction does not matter")
    func straightenAngle() throws {
        for fixture in fixtures.analytic.straighten {
            let angle = CropEditing.straightenAngle(from: GeometryPoint(x: fixture.line[0], y: fixture.line[1]),
                                                    to: GeometryPoint(x: fixture.line[2], y: fixture.line[3]))
            #expect(angle == fixture.hundredths, "\(fixture.line)")
            #expect(abs(fixture.degrees * 100 - Double(fixture.hundredths)) <= 0.5 + 1e-9, "the oracle's unrounded angle")
        }
        #expect(CropEditing.straightenAngle(from: GeometryPoint(x: 0, y: 0), to: GeometryPoint(x: 1, y: 1)) == nil, "shorter than 2 px")
        let short = CropEditing.straighten(from: GeometryPoint(x: 0, y: 0), to: GeometryPoint(x: 1, y: 0), in: .identity, sourceWidth: width, sourceHeight: height)
        #expect(short == .identity)
        let leveled = CropEditing.straighten(from: GeometryPoint(x: 0, y: 0), to: GeometryPoint(x: 1000, y: 30), in: .identity,
                                             sourceWidth: width, sourceHeight: height)
        #expect(leveled == CropEditing.setAngle(172, in: .identity, sourceWidth: width, sourceHeight: height))
        // Leveled: the line's direction in the output is horizontal.
        let plan = GeometryPlan(crop: leveled, sourceWidth: width, sourceHeight: height)
        let a = try #require(plan.outputPoint(source: GeometryPoint(x: 3000, y: 2000)))
        let b = try #require(plan.outputPoint(source: GeometryPoint(x: 4000, y: 2030)))
        #expect(abs(b.y - a.y) < 0.05 && b.x > a.x, "within the 0.01° rounding (0.03 px over 1000 px)")
    }

    @Test("Setting the angle: ±45° clamp, Constrain refits (the stored edges are the golden recipe's), the photo turns about the crop's center")
    func setAngle() throws {
        // Constrain on (ADR-067: off by default, so it is turned on here).
        let straightened = CropEditing.setAngle(172, in: CropValues.identity.with(constrain: true), sourceWidth: width, sourceHeight: height)
        let golden = try #require(try S16GoldenRecipes.load().recipes.first(where: { $0.name == "crop-straighten-constrained" }))
        let goldenCrop = try golden.crop.crop
        #expect(straightened == goldenCrop, "\(straightened)")
        #expect(CropFrame(straightened, sourceWidth: width, sourceHeight: height).isValid(straightened.rect))
        let plan = GeometryPlan(crop: straightened, sourceWidth: width, sourceHeight: height)
        #expect(plan.outputWidth == 6663 && plan.outputHeight == 4442 && plan.isOpaque)
        #expect(CropEditing.setAngle(9000, in: .identity, sourceWidth: width, sourceHeight: height).angleHundredths == 4500)
        #expect(CropEditing.setAngle(-9000, in: .identity, sourceWidth: width, sourceHeight: height).angleHundredths == -4500)
        #expect(CropEditing.setAngle(172, in: straightened, sourceWidth: width, sourceHeight: height) == straightened, "no change, no refit")
        // Back to 0 with Constrain on keeps the (valid) rectangle: constrain only ever shrinks.
        let back = CropEditing.setAngle(0, in: straightened, sourceWidth: width, sourceHeight: height)
        #expect(back.angleHundredths == 0 && back.left == straightened.left && back.bottom == straightened.bottom)

        let offCenter = try CropValues(left: 550_000, top: 500_000, right: 750_000, bottom: 700_000, aspect: .free, constrain: false)
        let turned = CropEditing.setAngle(1000, in: offCenter, sourceWidth: width, sourceHeight: height)
        let before = CropFrame(offCenter, sourceWidth: width, sourceHeight: height).sourcePoint(x: offCenter.rect.centerX, y: offCenter.rect.centerY)
        let after = CropFrame(turned, sourceWidth: width, sourceHeight: height).sourcePoint(x: turned.rect.centerX, y: turned.rect.centerY)
        #expect(abs(before.x - after.x) < 0.02 && abs(before.y - after.y) < 0.02, "the same source point stays at the crop's center")
        #expect(abs((turned.right - turned.left) - 200_000) <= 2 && abs((turned.bottom - turned.top) - 200_000) <= 2, "the size is kept")
        #expect(turned.left != offCenter.left, "an off-center crop moves in T")
        let centered = try CropValues(left: 300_000, top: 300_000, right: 700_000, bottom: 700_000, aspect: .free, constrain: false)
        let centeredTurned = CropEditing.setAngle(-2500, in: centered, sourceWidth: width, sourceHeight: height)
        #expect(centeredTurned.left == 300_000 && centeredTurned.bottom == 700_000, "a centered crop does not move")
    }

    // MARK: Handles and moves

    @Test("Handle drags: free edges and corners, the minimum size, Option about the center, locked aspect, Shift on a corner")
    func drags() throws {
        let free = try CropValues(aspect: .free)
        func drag(_ handle: CropHandle, from start: CropRect = .full, to point: (Double, Double), crop: CropValues, symmetric: Bool = false,
                  toggleLock: Bool = false) -> CropRect {
            CropEditing.drag(handle, from: start, to: (x: point.0, y: point.1), crop: crop, sourceWidth: width, sourceHeight: height,
                             symmetric: symmetric, toggleLock: toggleLock)
        }
        #expect(drag(.right, to: (0.6, 0.3), crop: free) == CropRect(left: 0, top: 0, right: 0.6, bottom: 1), "an edge handle ignores the other axis")
        #expect(drag(.topLeft, to: (0.2, 0.3), crop: free) == CropRect(left: 0.2, top: 0.3, right: 1, bottom: 1))
        #expect(drag(.bottom, to: (0.9, 0.5), crop: free) == CropRect(left: 0, top: 0, right: 1, bottom: 0.5))
        let frame = CropFrame(free, sourceWidth: width, sourceHeight: height)
        #expect(abs(frame.minimumSize.width * 6960 - 46.4) < 1e-9 && abs(frame.minimumSize.height * 4640 - 46.4) < 1e-9, "max(16 px, 1 % of the short side)")
        let smallest = drag(.right, to: (-5, 0.5), crop: free)
        #expect(abs(smallest.right - frame.minimumSize.width) < 1e-12 && smallest.left == 0)
        let inner = CropRect(left: 0.2, top: 0.2, right: 0.8, bottom: 0.8)
        #expect(isClose(drag(.right, from: inner, to: (0.9, 0.5), crop: free, symmetric: true), CropRect(left: 0.1, top: 0.2, right: 0.9, bottom: 0.8), 1e-12))
        #expect(isClose(drag(.topLeft, from: inner, to: (0.1, 0.15), crop: free, symmetric: true),
                        CropRect(left: 0.1, top: 0.15, right: 0.9, bottom: 0.85), 1e-12))

        // Locked to the photo's 3:2: a corner follows the pointer on its dominant axis.
        let locked = CropValues.identity
        let corner = drag(.bottomRight, to: (0.5, 0.9), crop: locked)
        #expect(isClose(corner, CropRect(left: 0, top: 0, right: 0.9, bottom: 0.9)), "\(corner)")
        #expect(abs(frame.pixelAspect(corner) - 1.5) < 1e-9)
        // An edge keeps the other axis centered.
        let edge = drag(.right, to: (0.6, 0.1), crop: locked)
        #expect(isClose(edge, CropRect(left: 0, top: 0.2, right: 0.6, bottom: 0.8)), "\(edge)")
        // Shift on a corner releases the lock for that drag; on an edge it does nothing.
        #expect(drag(.bottomRight, to: (0.5, 0.9), crop: locked, toggleLock: true) == CropRect(left: 0, top: 0, right: 0.5, bottom: 0.9))
        #expect(isClose(drag(.right, to: (0.6, 0.1), crop: locked, toggleLock: true), edge))
        // Shift on a corner of a free crop locks to the rectangle's own ratio.
        let shifted = drag(.bottomRight, from: inner, to: (0.6, 0.9), crop: free, toggleLock: true)
        #expect(abs(frame.pixelAspect(shifted) - frame.pixelAspect(inner)) < 1e-9 && isClose(shifted, CropRect(left: 0.2, top: 0.2, right: 0.9, bottom: 0.9)))
    }

    @Test("Constrain on clamps a drag at the valid boundary; Constrain off only keeps the rectangle inside the frame")
    func constrainedDrags() throws {
        let rotated = CropEditing.setAngle(1000, in: try CropValues(aspect: .free, constrain: true), sourceWidth: width, sourceHeight: height)
        let frame = CropFrame(rotated, sourceWidth: width, sourceHeight: height)
        let start = rotated.rect
        #expect(frame.isValid(start) && rotated.left > 90_000, "the refit after the turn")
        for handle in CropHandle.allCases {
            let target = (x: handle.horizontal < 0 ? -1.0 : (handle.horizontal > 0 ? 2.0 : 0.5), y: handle.vertical < 0 ? -1.0 : (handle.vertical > 0 ? 2.0 : 0.5))
            let on = CropEditing.drag(handle, from: start, to: target, crop: rotated, sourceWidth: width, sourceHeight: height)
            #expect(frame.isValid(on), "\(handle): \(on)")
            #expect(on.left <= start.left + 1e-12 && on.right >= start.right - 1e-12 && on.top <= start.top + 1e-12 && on.bottom >= start.bottom - 1e-12,
                    "dragging outward never shrinks")
            #expect(frame.isValid(CropEditing.setRect(on, in: rotated).rect), "still valid after the inward rounding to millionths")
            let off = CropEditing.drag(handle, from: start, to: target, crop: rotated.with(constrain: false), sourceWidth: width, sourceHeight: height)
            #expect(frame.isInsideWindow(off))
            if handle.horizontal < 0 { #expect(off.left == 0) }
            if handle.horizontal > 0 { #expect(off.right == 1) }
            if handle.vertical < 0 { #expect(off.top == 0) }
            if handle.vertical > 0 { #expect(off.bottom == 1) }
        }
        // Moving the frame over the photo keeps its size and stops at the boundary.
        let small = CropRect(left: 0.4, top: 0.4, right: 0.6, bottom: 0.6)
        let moved = CropEditing.move(small, byX: 0.05, y: -0.05, crop: rotated, sourceWidth: width, sourceHeight: height)
        #expect(isClose(moved, CropRect(left: 0.45, top: 0.35, right: 0.65, bottom: 0.55), 1e-12))
        let far = CropEditing.move(small, byX: 3, y: 3, crop: rotated, sourceWidth: width, sourceHeight: height)
        #expect(frame.isValid(far) && abs(far.width - 0.2) < 1e-9 && abs(far.height - 0.2) < 1e-9 && far.left > small.left && far.right < 1)
        let unrotated = try CropValues(aspect: .free)
        let corner = CropEditing.move(CropRect(left: 0.2, top: 0.2, right: 0.6, bottom: 0.6), byX: 1, y: 1, crop: unrotated, sourceWidth: width, sourceHeight: height)
        #expect(isClose(corner, CropRect(left: 0.6, top: 0.6, right: 1, bottom: 1), 1e-12))
    }

    @Test("Screen handles map to frame handles through the turns and flip")
    func frameHandles() {
        for handle in CropHandle.allCases {
            #expect(handle.frameHandle(for: .identity) == handle)
            #expect(CropHandle.handle(horizontal: handle.horizontal, vertical: handle.vertical) == handle)
        }
        #expect(CropHandle.handle(horizontal: 0, vertical: 0) == nil)
        #expect(Set(CropHandle.allCases.map(\.rawValue)) == ["tl", "t", "tr", "r", "br", "b", "bl", "l"])
        // After one clockwise quarter turn the frame's left edge is shown at the top.
        #expect(CropHandle.top.frameHandle(for: .turns(1)) == .left)
        #expect(CropHandle.right.frameHandle(for: .turns(1)) == .top)
        #expect(CropHandle.topLeft.frameHandle(for: .turns(1)) == .bottomLeft)
        #expect(CropHandle.left.frameHandle(for: .turns(0, flipH: true)) == .right)
        #expect(CropHandle.top.frameHandle(for: .turns(0, flipH: true)) == .top)
        #expect(CropHandle.top.frameHandle(for: .turns(2)) == .bottom)
        for element in DihedralTransform.allCases {
            #expect(Set(CropHandle.allCases.map { $0.frameHandle(for: element) }).count == 8, "\(element) permutes the handles")
        }
    }

    // MARK: Aspect

    @Test("Aspect edits: a locked aspect takes the largest rectangle inside the current one; X turns it; A toggles the lock")
    func aspectEdits() throws {
        let square = CropEditing.setAspect(.ratio(width: 1, height: 1), in: .identity, sourceWidth: width, sourceHeight: height)
        #expect([square.left, square.top, square.right, square.bottom] == [166_667, 0, 833_333, 1_000_000] && square.aspect == .ratio(width: 1, height: 1))
        let squareSize = GeometryPlan.cropSize(square, sourceWidth: width, sourceHeight: height)
        #expect(squareSize.width == 4640 && squareSize.height == 4640, "the locked-aspect rule makes the file exactly 1:1")
        let portrait = CropEditing.setAspect(.ratio(width: 4, height: 5), in: .identity, sourceWidth: width, sourceHeight: height)
        let portraitSize = GeometryPlan.cropSize(portrait, sourceWidth: width, sourceHeight: height)
        #expect(portraitSize.width == 3712 && portraitSize.height == 4640)
        let landscape = CropEditing.swapAspect(in: portrait, sourceWidth: width, sourceHeight: height)
        let landscapeSize = GeometryPlan.cropSize(landscape, sourceWidth: width, sourceHeight: height)
        #expect(landscape.aspect == .ratio(width: 5, height: 4) && landscapeSize.width == 4640 && landscapeSize.height == 3712)
        #expect(abs(landscape.rect.centerX - 0.5) < 1e-6 && abs(landscape.rect.centerY - 0.5) < 1e-6)
        let free = CropEditing.setAspect(.free, in: square, sourceWidth: width, sourceHeight: height)
        #expect(free.aspect == .free && free.left == square.left && free.right == square.right, "free keeps the rectangle")

        #expect(CropEditing.toggleLock(in: .identity, sourceWidth: width, sourceHeight: height).aspect == .free)
        #expect(CropEditing.toggleLock(in: try CropValues(aspect: .free), sourceWidth: width, sourceHeight: height).aspect == .original)
        let wide = try CropValues(left: 100_000, top: 200_000, right: 900_000, bottom: 800_000, aspect: .free)
        #expect(CropEditing.toggleLock(in: wide, sourceWidth: 6000, sourceHeight: 4000).aspect == .ratio(width: 2, height: 1))

        let invalid = try CropValues(angleHundredths: 1000, constrain: false)
        #expect(!CropFrame(invalid, sourceWidth: width, sourceHeight: height).isValid(invalid.rect))
        #expect(CropEditing.resolved(invalid, sourceWidth: width, sourceHeight: height) == invalid, "Constrain off stores the rectangle as it is")
        let constrained = CropEditing.setConstrain(true, in: invalid, sourceWidth: width, sourceHeight: height)
        #expect(constrained.constrain && CropFrame(constrained, sourceWidth: width, sourceHeight: height).isValid(constrained.rect))
        #expect(constrained == CropEditing.setAngle(1000, in: CropValues.identity.with(constrain: true), sourceWidth: width, sourceHeight: height))
        let released = CropEditing.setConstrain(false, in: constrained, sourceWidth: width, sourceHeight: height)
        #expect(!released.constrain && released.left == constrained.left && released.bottom == constrained.bottom)
    }

    // MARK: Canvas mapping (G-10)

    let fit = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1200, canvasPixelHeight: 800)
    let actual = ViewTransform(zoom: .actualPixels, center: .center, canvasPixelWidth: 1200, canvasPixelHeight: 800)

    @Test("G-10: a canvas point maps to the same source pixel with or without crop, straighten, turns and flips, at fit and at 100%")
    func canvasMapping() throws {
        let plain = CanvasSourceMapping(crop: .identity, sourceWidth: 6000, sourceHeight: 4000, view: fit)
        #expect(plain.shownWidth == 6000 && plain.shownHeight == 4000 && abs(plain.scale - 0.2) < 1e-12)
        let center = try #require(plain.sourcePoint(canvasX: 600, canvasY: 400))
        #expect(abs(center.x - 3000) < 1e-6 && abs(center.y - 2000) < 1e-6)
        let zoomed = CanvasSourceMapping(crop: .identity, sourceWidth: 6000, sourceHeight: 4000, view: actual)
        let zoomedCenter = try #require(zoomed.sourcePixel(canvasX: 600.5, canvasY: 400.5))
        #expect(zoomed.scale == 1 && zoomedCenter.x == 3000 && zoomedCenter.y == 2000)
        let corner = try #require(zoomed.sourcePixel(canvasX: 0.5, canvasY: 0.5))
        #expect(corner.x == 2400 && corner.y == 1600)

        let crops = [
            CropValues.identity,
            try CropValues(left: 200_000, top: 150_000, right: 800_000, bottom: 750_000, aspect: .free),
            try CropValues(left: 200_000, top: 150_000, right: 800_000, bottom: 750_000, angleHundredths: 172, aspect: .free),
            try CropValues(dihedral: .turns(1)),
            try CropValues(dihedral: .turns(0, flipH: true)),
            try CropValues(left: 200_000, top: 150_000, right: 800_000, bottom: 750_000, angleHundredths: -1300, aspect: .free,
                           dihedral: .turns(3, flipH: true), constrain: false),
            try CropValues(angleHundredths: 4500, dihedral: .turns(2), constrain: false),
        ]
        let source = GeometryPoint(x: 3000.5, y: 2000.5)
        for crop in crops {
            for view in [fit, actual] {
                for tool in [false, true] {
                    let mapping = CanvasSourceMapping(crop: crop, sourceWidth: 6000, sourceHeight: 4000, view: view, showsCropTool: tool)
                    let canvas = try #require(mapping.canvasPoint(source: source), "\(crop)")
                    let pixel = try #require(mapping.sourcePixel(canvasX: canvas.x, canvasY: canvas.y), "\(crop) \(view.zoom) tool \(tool)")
                    #expect(pixel.x == 3000 && pixel.y == 2000, "\(crop) \(view.zoom) tool \(tool)")
                    let back = try #require(mapping.sourcePoint(canvasX: canvas.x, canvasY: canvas.y))
                    #expect(abs(back.x - source.x) < 1e-6 && abs(back.y - source.y) < 1e-6)
                    let normalized = try #require(mapping.normalizedSourcePoint(canvasX: canvas.x, canvasY: canvas.y))
                    #expect(abs(normalized.x - 3000.5 / 6000) < 1e-9 && abs(normalized.y - 2000.5 / 4000) < 1e-9)
                    let shown = try #require(mapping.shownPoint(canvasX: canvas.x, canvasY: canvas.y))
                    let again = mapping.canvasPoint(shown: shown)
                    #expect(abs(again.x - canvas.x) < 1e-9 && abs(again.y - canvas.y) < 1e-9)
                }
            }
        }
    }

    @Test("Outside the frame and over fill there is no source pixel; the zoom point is normalized in the shown frame")
    func canvasEdges() throws {
        let tall = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1200, canvasPixelHeight: 1000)
        let letterboxed = CanvasSourceMapping(crop: .identity, sourceWidth: 6000, sourceHeight: 4000, view: tall)
        #expect(letterboxed.frameOrigin == GeometryPoint(x: 0, y: 100))
        #expect(letterboxed.sourcePoint(canvasX: 600, canvasY: 50) == nil && letterboxed.shownPoint(canvasX: 600, canvasY: 950) == nil)
        #expect(letterboxed.sourcePoint(canvasX: 600, canvasY: 500) != nil)
        let clampedPoint = letterboxed.normalizedShownPoint(canvasX: -50, canvasY: 5000)
        #expect(clampedPoint.x == 0 && clampedPoint.y == 1)
        let quarter = letterboxed.normalizedShownPoint(canvasX: 300, canvasY: 300)
        #expect(abs(quarter.x - 0.25) < 1e-12 && abs(quarter.y - 0.25) < 1e-12)

        let filled = CanvasSourceMapping(crop: try CropValues(angleHundredths: 1000, constrain: false), sourceWidth: 6000, sourceHeight: 4000, view: fit)
        #expect(filled.sourcePoint(canvasX: 1, canvasY: 1) == nil, "fill has no source pixel")
        #expect(filled.unclampedSourcePoint(canvasX: 1, canvasY: 1).y < 0, "the straighten line may start outside the photo")
        #expect(filled.sourcePoint(canvasX: 600, canvasY: 400) != nil)

        // A turned crop is fitted by its output size.
        let turned = CanvasSourceMapping(crop: try CropValues(dihedral: .turns(1)), sourceWidth: 6000, sourceHeight: 4000, view: fit)
        #expect(turned.shownWidth == 4000 && turned.shownHeight == 6000 && abs(turned.scale - 800.0 / 6000) < 1e-12)
        #expect(abs(turned.frameOrigin.x - (1200 - 533) / 2.0) < 1e-9 && turned.frameOrigin.y == 0)

        let identityRegion = plainRegion(CanvasSourceMapping(crop: .identity, sourceWidth: 6000, sourceHeight: 4000, view: actual))
        #expect(identityRegion == PixelRect(x: 0, y: 0, width: 90, height: 90))
        let rotated = CanvasSourceMapping(crop: try CropValues(angleHundredths: 172, constrain: false), sourceWidth: 6000, sourceHeight: 4000, view: actual)
        let shown = PixelRect(x: 2400, y: 1600, width: 1200, height: 800)
        #expect(rotated.sourceRegion(forShown: shown, halo: 4) == rotated.plan.sourceBounds(ofOutput: shown, halo: 4))
        #expect(rotated.sourceRegion(forShown: shown).width > 1200, "a rotated view needs more than its own rectangle")
    }

    func plainRegion(_ mapping: CanvasSourceMapping) -> PixelRect {
        mapping.sourceRegion(forShown: PixelRect(x: -10, y: -10, width: 100, height: 100))
    }

    @Test("The crop tool shows the whole frame T with the turns and flip: T points and canvas points map both ways, and T maps to the source by the angle alone")
    func cropToolMapping() throws {
        for element in DihedralTransform.allCases {
            let crop = try CropValues(left: 200_000, top: 150_000, right: 800_000, bottom: 750_000, angleHundredths: 500, aspect: .free, dihedral: element)
            let mapping = CanvasSourceMapping(crop: crop, sourceWidth: 6000, sourceHeight: 4000, view: fit, showsCropTool: true)
            let size = element.outputSize(width: 6000, height: 4000)
            #expect(mapping.shownWidth == size.width && mapping.shownHeight == size.height && mapping.shownCrop.isFullFrame, "\(element)")
            #expect(mapping.shownCrop.angleHundredths == 500 && mapping.shownCrop.dihedral == element)
            let frame = CropFrame(crop, sourceWidth: 6000, sourceHeight: 4000)
            for (x, y) in [(0.3, 0.7), (0.0, 0.0), (1.0, 1.0), (0.5, 0.5), (0.9, 0.1)] {
                let canvas = mapping.canvasPoint(frameX: x, frameY: y)
                let back = mapping.framePoint(canvasX: canvas.x, canvasY: canvas.y)
                #expect(abs(back.x - x) < 1e-9 && abs(back.y - y) < 1e-9, "\(element) at \(x),\(y)")
                let source = mapping.unclampedSourcePoint(canvasX: canvas.x, canvasY: canvas.y)
                let expected = frame.sourcePoint(x: x, y: y)
                #expect(abs(source.x - expected.x) < 1e-6 && abs(source.y - expected.y) < 1e-6, "\(element) at \(x),\(y)")
            }
            // The overlay rectangle of the stored crop, and of the whole frame.
            let whole = mapping.canvasRect(.full)
            #expect(abs(whole.width - Double(size.width) * mapping.scale) < 1e-9 && abs(whole.height - Double(size.height) * mapping.scale) < 1e-9)
            #expect(abs(whole.x - mapping.frameOrigin.x) < 1e-9 && abs(whole.y - mapping.frameOrigin.y) < 1e-9)
            let overlay = mapping.canvasRect(crop.rect)
            let expectedWidth = (element.swapsAxes ? 0.6 * 4000 : 0.6 * 6000) * mapping.scale
            #expect(abs(overlay.width - expectedWidth) < 1e-6, "\(element)")
        }
        // Outside the tool the same crop is shown as its output frame.
        let crop = try CropValues(left: 200_000, top: 150_000, right: 800_000, bottom: 750_000, aspect: .free)
        let normal = CanvasSourceMapping(crop: crop, sourceWidth: 6000, sourceHeight: 4000, view: fit)
        #expect(normal.shownWidth == 3600 && normal.shownHeight == 2400 && !normal.showsCropTool)
    }

    // MARK: Lightroom crop mapping (X-1: structural, unverified)

    @Test("X-1: Lightroom crop fields map to crop v1 (H5 by default since E-LRP batch 2; H1 below), always labeled unverified; nothing is exported")
    func lightroomCrop() throws {
        let fields = LightroomCropFields(hasCrop: true, left: 0.1, top: 0.2, right: 0.9, bottom: 0.8, angle: 1.5)
        let byDefault = try #require(CropXMPMapping.importCrop(fields, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000))
        #expect(byDefault.label == "crop mapping unverified" && byDefault.hypothesis == .cornersSensor)
        #expect(byDefault.notes.first?.contains("unverified") == true && byDefault.notes.first?.contains("H5") == true)
        let imported = try #require(CropXMPMapping.importCrop(fields, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000,
                                                              hypothesis: .rotatedFrameDisplayed))
        #expect(imported.hypothesis == .rotatedFrameDisplayed && imported.notes.first?.contains("H1") == true)
        let crop = imported.crop
        #expect([crop.left, crop.top, crop.right, crop.bottom] == [100_000, 200_000, 900_000, 800_000] as [Int])
        #expect(crop.angleHundredths == 150 && crop.aspect == .free && !crop.constrain && crop.dihedral.isIdentity,
                "no CropConstrainToWarp: off, Lightroom's default (ADR-067)")
        #expect(CropXMPMapping.exportStatus.contains("not written") && CropXMPMapping.defaultHypothesis == .cornersSensor)
        #expect(CropXMPHypothesis.allCases.map(\.rawValue) == ["H1", "H2", "H3", "H4", "H5"])

        let reversed = try #require(CropXMPMapping.importCrop(fields, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000, angleSign: -1))
        #expect(reversed.crop.angleHundredths == -150, "the sign is a parameter until E-XMP-CROP decides it")

        var steep = fields
        steep.angle = 60
        steep.left = -0.25
        let clamped = try #require(CropXMPMapping.importCrop(steep, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000,
                                                             hypothesis: .rotatedFrameDisplayed))
        #expect(clamped.crop.angleHundredths == 4500 && clamped.crop.left == 0 && clamped.notes.count == 3, "\(clamped.notes)")

        var lockedFields = fields
        lockedFields.constrainAspectRatio = true
        lockedFields.constrainToWarp = false
        let locked = try #require(CropXMPMapping.importCrop(lockedFields, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000,
                                                            hypothesis: .rotatedFrameDisplayed))
        #expect(locked.crop.aspect == .ratio(width: 2, height: 1) && !locked.crop.constrain)
        #expect(locked.crop.left == 100_000 && locked.crop.bottom == 800_000, "an import never runs the constrain solver")

        // No crop.
        #expect(CropXMPMapping.importCrop(LightroomCropFields(), exifOrientation: .right, sourceWidth: 4000, sourceHeight: 6000) == nil)
        var off = fields
        off.hasCrop = false
        #expect(CropXMPMapping.importCrop(off, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000) == nil, "HasCrop false wins")
        #expect(LightroomCropFields(left: 0.1).readsCrop && !LightroomCropFields(constrainToWarp: true).readsCrop)
        let whole = LightroomCropFields(hasCrop: true, left: 0, top: 0, right: 1, bottom: 1, angle: 0, constrainAspectRatio: true)
        #expect(CropXMPMapping.importCrop(whole, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000) == nil, "nothing to store")
    }

    @Test("X-1: a sidecar orientation becomes turns and flip; H1 takes the rectangle back through them; H2 and H3 differ as described")
    func lightroomOrientationAndHypotheses() throws {
        let turnedOnly = try #require(CropXMPMapping.importCrop(LightroomCropFields(tiffOrientation: 6), exifOrientation: .up,
                                                                sourceWidth: 6000, sourceHeight: 4000))
        #expect(turnedOnly.crop.dihedral == DihedralTransform.turns(1) && turnedOnly.crop.isFullFrame && turnedOnly.notes.count == 2)
        #expect(CropXMPMapping.importCrop(LightroomCropFields(tiffOrientation: 6), exifOrientation: .right, sourceWidth: 4000, sourceHeight: 6000) == nil,
                "the sidecar agrees with the file: no turn")
        let mirrored = try #require(CropXMPMapping.importCrop(LightroomCropFields(tiffOrientation: 2), exifOrientation: .up,
                                                              sourceWidth: 6000, sourceHeight: 4000))
        #expect(mirrored.crop.dihedral == DihedralTransform.turns(0, flipH: true))

        let fields = LightroomCropFields(hasCrop: true, left: 0.1, top: 0.2, right: 0.9, bottom: 0.8, angle: 2, tiffOrientation: 6)
        let h1 = try #require(CropXMPMapping.importCrop(fields, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000,
                                                        hypothesis: .rotatedFrameDisplayed))
        // Displayed (turned) frame → T: x′ = top, y′ = 1 − left.
        #expect([h1.crop.left, h1.crop.top, h1.crop.right, h1.crop.bottom] == [200_000, 100_000, 800_000, 900_000] as [Int], "\(h1.crop)")
        #expect(h1.crop.angleHundredths == 200 && h1.crop.dihedral == DihedralTransform.turns(1))

        let flipped = LightroomCropFields(hasCrop: true, left: 0.1, top: 0.2, right: 0.7, bottom: 0.8, angle: 2, tiffOrientation: 2)
        let h1Flipped = try #require(CropXMPMapping.importCrop(flipped, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000,
                                                               hypothesis: .rotatedFrameDisplayed))
        #expect([h1Flipped.crop.left, h1Flipped.crop.right] == [300_000, 900_000] && h1Flipped.crop.angleHundredths == -200, "a flip mirrors the edges and the angle")

        // H2: the numbers are in the sensor frame; the file's own EXIF orientation takes them into S.
        let sensor = LightroomCropFields(hasCrop: true, left: 0.1, top: 0.2, right: 0.9, bottom: 0.8, angle: 2)
        let h2 = try #require(CropXMPMapping.importCrop(sensor, exifOrientation: .right, sourceWidth: 4000, sourceHeight: 6000, hypothesis: .rotatedFrameSensor))
        // One clockwise quarter turn: x′ = 1 − y, y′ = x.
        #expect([h2.crop.left, h2.crop.top, h2.crop.right, h2.crop.bottom] == [200_000, 100_000, 800_000, 900_000] as [Int], "\(h2.crop)")
        #expect(h2.hypothesis == .rotatedFrameSensor && h2.crop.dihedral.isIdentity)
        let h1Upright = try #require(CropXMPMapping.importCrop(sensor, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000, hypothesis: .rotatedFrameSensor))
        #expect([h1Upright.crop.left, h1Upright.crop.top] == [100_000, 200_000] as [Int], "the hypotheses agree on an unrotated file")

        // H3: the edges are the bounding box of a 3000 × 2000 px rectangle turned by 10°.
        let theta = 10 * Double.pi / 180
        let boxWidth = (3000 * cos(theta) + 2000 * sin(theta)) / 6000, boxHeight = (3000 * sin(theta) + 2000 * cos(theta)) / 4000
        let box = LightroomCropFields(hasCrop: true, left: 0.5 - boxWidth / 2, top: 0.5 - boxHeight / 2, right: 0.5 + boxWidth / 2,
                                      bottom: 0.5 + boxHeight / 2, angle: 10)
        let h3 = try #require(CropXMPMapping.importCrop(box, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000, hypothesis: .boundingBox))
        for (found, expected) in zip([h3.crop.left, h3.crop.top, h3.crop.right, h3.crop.bottom], [250_000, 250_000, 750_000, 750_000]) {
            #expect(abs(found - expected) <= 1, "\(h3.crop)")
        }
        #expect(h3.crop.angleHundredths == 1000 && h3.notes.count == 1)
        var diagonal = box
        diagonal.angle = 45
        let undetermined = try #require(CropXMPMapping.importCrop(diagonal, exifOrientation: .up, sourceWidth: 6000, sourceHeight: 4000, hypothesis: .boundingBox))
        #expect(undetermined.notes.contains { $0.contains("no unique rectangle") } && undetermined.crop.angleHundredths == 4500)
    }
}
