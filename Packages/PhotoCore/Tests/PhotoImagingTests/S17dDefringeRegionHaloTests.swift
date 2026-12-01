import Foundation
import PhotoDomain
import Testing
@testable import PhotoImaging

/// S17d: a 100 % frame rendered from a surface that holds only a **region** of the photo (a very large
/// source: `DevelopRenderEngine.materializeFull` keeps the visible part ± the pan margin). On such a
/// surface the defringe kernels mirror at the surface's border, which is not the image border. The
/// renderer therefore renders a frame from a surface only when the surface holds the frame's source
/// region **with the operator's halo** (`GeometryPlan.sourceRegion(forFrame:)`,
/// `ViewGeometry.outputOperatorHalo` = r + 1 at scale 1), and the canvas asks for that region.
///
/// These are CPU tests (Float64 reference only, no Core Image, no GPU): the surface is modelled as the
/// kernels see it, an image of its own that mirrors at its own border.
@Suite("S17d imaging: a frame of a region surface equals the whole-frame render (the halo r + 1 is inside the surface)")
struct S17dDefringeRegionHaloTests {
    static let width = 96
    static let height = 72
    static let purple: [Double] = [0.211907, 0.072838, 0.628609] // the oracle's purple fringe, linear Rec. 2020
    static let green: [Double] = [0.308097, 0.567613, 0.101506]

    /// A light-gray image with mild noise (so every pixel has its own value), a dark bar and purple and
    /// green columns placed by `columns` (x → colour).
    static func image(columns: [Int: [Double]], darkBar: Range<Int>) -> [Double] {
        var state: UInt64 = 0x17D9
        var rgb = [Double](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                var color: [Double] = darkBar.contains(x) ? [0.04, 0.04, 0.04] : [0.75, 0.75, 0.75]
                if let fringe = columns[x] { color = fringe }
                for channel in 0..<3 {
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    let noise = Double((state >> 11) & ((1 << 53) - 1)) / Double(UInt64(1) << 53)
                    rgb[(y * width + x) * 3 + channel] = color[channel] * (1 + 0.02 * (noise - 0.5))
                }
            }
        }
        return rgb
    }

    /// The rows and columns `region` of an image as an image of its own.
    static func cut(_ rgb: [Double], _ region: PixelRect) -> [Double] {
        var out: [Double] = []
        out.reserveCapacity(region.width * region.height * 3)
        for y in region.y..<region.maxY {
            out += rgb[((y * width + region.x) * 3)..<((y * width + region.maxX) * 3)]
        }
        return out
    }

    /// The values of the frame's pixels that differ, bit for bit, between the operator applied to the
    /// surface `surface` (mirroring at its own border) and applied to the whole image.
    static func differing(_ rgb: [Double], operation: DefringeOperator, frame: PixelRect, surface: PixelRect) -> Int {
        let whole = operation.apply(rgb: rgb, width: width, height: height)
        let part = operation.apply(rgb: cut(rgb, surface), width: surface.width, height: surface.height)
        var count = 0
        for y in frame.y..<frame.maxY {
            for x in frame.x..<frame.maxX {
                let a = y * width + x, b = (y - surface.y) * surface.width + (x - surface.x)
                if whole.edgeMaximum[a].bitPattern != part.edgeMaximum[b].bitPattern || whole.purpleField[a].bitPattern != part.purpleField[b].bitPattern
                    || whole.greenField[a].bitPattern != part.greenField[b].bitPattern || whole.strength[a].bitPattern != part.strength[b].bitPattern {
                    count += 1
                }
                for channel in 0..<3 where whole.rgb[a * 3 + channel].bitPattern != part.rgb[b * 3 + channel].bitPattern { count += 1 }
            }
        }
        return count
    }

    @Test("The shown-frame halo the renderer and the canvas ask for is the operator's own halo at scale 1")
    func haloIsTheOperators() {
        let operation = DefringeOperator(.identity, scale: 1)
        #expect(operation.radius == DefringeOperator.sourceRadius && operation.halo == DefringeOperator.sourceRadius + 1)
        #expect(ViewGeometry.outputOperatorHalo == operation.halo)
    }

    @Test("A frame with fringes just outside it: from a surface with the halo it equals the whole-frame render bit for bit; from the frame alone it does not")
    func regionFrameEqualsWholeFrame() throws {
        let values = try DefringeValues(purpleAmount: 20, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 20, greenHueLo: 0, greenHueHi: 100)
        let operation = DefringeOperator(values, scale: 1)
        let plan = GeometryPlan(values: DevelopValues(defringe: values), sourceWidth: Self.width, sourceHeight: Self.height)
        #expect(plan.isRenderIdentity)
        // The frame: columns 24 ..< 64, rows 16 ..< 52. A dark bar ends at column 20 and a purple band covers
        // columns 21 ... 26: its first three columns and the bar's edge lie outside the frame's left edge, its
        // last three inside. A green band covers columns 61 ... 66: its edge against the gray (between columns
        // 66 and 67) lies outside the frame's right edge. So pixels inside the frame are treated because of
        // edges that are outside it.
        let frame = PixelRect(x: 24, y: 16, width: 40, height: 36)
        var columns: [Int: [Double]] = [:]
        for x in 21...26 { columns[x] = Self.purple }
        for x in 61...66 { columns[x] = Self.green }
        let rgb = Self.image(columns: columns, darkBar: 8..<21)
        let surface = plan.sourceRegion(forFrame: frame)
        #expect(surface == PixelRect(x: 20, y: 12, width: 48, height: 44), "the frame widened by r + 1 = 4")
        #expect(Self.differing(rgb, operation: operation, frame: frame, surface: surface) == 0)
        // The comparison is not empty: the whole frame treats purple and green pixels inside the frame, and
        // a surface of the frame alone gets them wrong.
        let whole = operation.apply(rgb: rgb, width: Self.width, height: Self.height)
        var treatedPurple = 0, treatedGreen = 0
        for y in frame.y..<frame.maxY {
            for x in frame.x..<frame.maxX where whole.strength[y * Self.width + x] > 0 {
                if x <= 26 { treatedPurple += 1 } else if x >= 61 { treatedGreen += 1 }
            }
        }
        #expect(treatedPurple > 0 && treatedGreen > 0, "edges outside the frame treat pixels inside it: \(treatedPurple) purple, \(treatedGreen) green")
        #expect(Self.differing(rgb, operation: operation, frame: frame, surface: frame) > 0, "without the halo the surface's mirrored border shows")
        // One pixel less than the halo is not enough either.
        #expect(Self.differing(rgb, operation: operation, frame: frame, surface: surface.insetBy(1)) > 0)
    }

    @Test("At the image border the surface is clipped and the frame is still exact (the surface's border is the image's there)")
    func regionAtTheImageBorder() throws {
        let values = try DefringeValues(purpleAmount: 20, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 20, greenHueLo: 0, greenHueHi: 100)
        let operation = DefringeOperator(values, scale: 1)
        let plan = GeometryPlan(values: DevelopValues(defringe: values), sourceWidth: Self.width, sourceHeight: Self.height)
        var columns: [Int: [Double]] = [:]
        for x in 1...3 { columns[x] = Self.purple }
        for x in 41...43 { columns[x] = Self.green }
        let rgb = Self.image(columns: columns, darkBar: 4..<12)
        for frame in [PixelRect(x: 0, y: 0, width: 40, height: 30), PixelRect(x: 56, y: 42, width: 40, height: 30),
                      PixelRect(x: 0, y: 20, width: Self.width, height: 20)] {
            let surface = plan.sourceRegion(forFrame: frame)
            #expect(surface.contains(frame) && PixelRect(x: 0, y: 0, width: Self.width, height: Self.height).contains(surface), "\(frame)")
            #expect(Self.differing(rgb, operation: operation, frame: frame, surface: surface) == 0, "\(frame)")
        }
    }

    @Test("Every position of a frame in the image, and the reduced radius of a scaled render: the rule holds")
    func everyPosition() throws {
        let values = try DefringeValues(purpleAmount: 12, purpleHueLo: 0, purpleHueHi: 100, greenAmount: 7, greenHueLo: 0, greenHueHi: 100)
        let plan = GeometryPlan(values: DevelopValues(defringe: values), sourceWidth: Self.width, sourceHeight: Self.height)
        var columns: [Int: [Double]] = [:]
        for x in stride(from: 5, to: Self.width, by: 11) { columns[x] = (x / 11) % 2 == 0 ? Self.purple : Self.green }
        let rgb = Self.image(columns: columns, darkBar: 30..<34)
        // Scale 1 is what a 100 % frame uses; a smaller radius needs no more than the same halo.
        for scale in [1.0, 0.5] {
            let operation = DefringeOperator(values, scale: scale)
            #expect(operation.halo <= ViewGeometry.outputOperatorHalo)
            var differing = 0
            for top in stride(from: 0, through: Self.height - 20, by: 13) {
                for left in stride(from: 0, through: Self.width - 28, by: 17) {
                    let frame = PixelRect(x: left, y: top, width: 28, height: 20)
                    differing += Self.differing(rgb, operation: operation, frame: frame, surface: plan.sourceRegion(forFrame: frame))
                }
            }
            #expect(differing == 0, "scale \(scale)")
        }
    }
}
