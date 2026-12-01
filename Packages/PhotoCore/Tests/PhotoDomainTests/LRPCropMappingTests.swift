import Foundation
import PhotoDomain
import Testing

/// ADR-099.2a: Lightroom's `CropLeft/Top/Right/Bottom` + `CropAngle` are the turned rectangle's
/// top-left and bottom-right corners in the displayed frame (H4), shrunk about the centre when they
/// leave the photo. Lightroom's exports in E-LRP batch 1 (source A, 6,960 × 4,640; Lightroom 15.5,
/// installation) had these sizes; the comparison target is ±1 px.
@Suite("ADR-099.2a: Lightroom's angled crops (H4) have Lightroom's size")
struct LRPCropMappingTests {
    static let width = 6960
    static let height = 4640

    /// (left, top, right, bottom, angle) → Lightroom's exported width × height (A-211…A-215).
    static let lightroom: [(name: String, edges: (Double, Double, Double, Double), angle: Double, size: (Int, Int), shrunk: Bool)] = [
        ("A-211 centre50", (0.25, 0.25, 0.75, 0.75), 0, (3480, 2320), false),
        ("A-212 asym", (0.2, 0.1, 0.9, 0.7), 0, (4872, 2784), false),
        ("A-213 angle+5-inner", (0.1, 0.1, 0.9, 0.9), 5, (5870, 3212), false),
        ("A-214 angle-10-inner", (0.15, 0.15, 0.85, 0.85), -10, (4164, 3978), true),
        ("A-215 angle+5-full", (0, 0, 1, 1), 5, (6667, 3649), true),
    ]

    static func fields(_ row: (name: String, edges: (Double, Double, Double, Double), angle: Double, size: (Int, Int), shrunk: Bool))
        -> LightroomCropFields {
        LightroomCropFields(hasCrop: true, left: row.edges.0, top: row.edges.1, right: row.edges.2, bottom: row.edges.3, angle: row.angle)
    }

    @Test("Sidecar import: every E-LRP crop has Lightroom's output size within 1 px, with Lightroom's angle")
    func sidecarSizes() throws {
        for row in Self.lightroom {
            let imported = try #require(CropXMPMapping.importCrop(Self.fields(row), exifOrientation: .up, sourceWidth: Self.width,
                                                                  sourceHeight: Self.height), "\(row.name)")
            #expect(imported.hypothesis == .cornersSensor)
            let size = GeometryPlan.cropSize(imported.crop, sourceWidth: Self.width, sourceHeight: Self.height)
            #expect(abs(size.width - row.size.0) <= 1 && abs(size.height - row.size.1) <= 1, "\(row.name): \(size) vs Lightroom \(row.size)")
            #expect(imported.crop.angleHundredths == Int(row.angle * 100), "\(row.name)")
            #expect(imported.notes.contains(CropXMPMapping.shrunkNote) == row.shrunk, "\(row.name): \(imported.notes)")
            // A shrunk rectangle's corners lie on the photo (within the millionths' rounding).
            let plan = GeometryPlan(crop: imported.crop, sourceWidth: Self.width, sourceHeight: Self.height)
            for (x, y) in [(0.0, 0.0), (Double(plan.outputWidth), 0), (0, Double(plan.outputHeight)), (Double(plan.outputWidth), Double(plan.outputHeight))] {
                let p = plan.sourcePoint(output: GeometryPoint(x: x, y: y))
                #expect(p.x >= -1 && p.y >= -1 && p.x <= Double(Self.width) + 1 && p.y <= Double(Self.height) + 1, "\(row.name): corner \(p)")
            }
        }
    }

    @Test("Axis-aligned crops are H1's numbers bit for bit")
    func axisAlignedUnchanged() throws {
        for row in Self.lightroom where row.angle == 0 {
            let h4 = try #require(CropXMPMapping.importCrop(Self.fields(row), exifOrientation: .up, sourceWidth: Self.width, sourceHeight: Self.height))
            let h1 = try #require(CropXMPMapping.importCrop(Self.fields(row), exifOrientation: .up, sourceWidth: Self.width, sourceHeight: Self.height,
                                                            hypothesis: .rotatedFrameDisplayed))
            #expect(h4.crop == h1.crop, "\(row.name)")
        }
    }

    @Test("A preset or sidecar delta applied with the photo's size gives the same crop as the direct import; without it, H1 (unchanged)")
    func presetPathWithSize() throws {
        let source = GeometrySourceSize(width: Self.width, height: Self.height)
        for row in Self.lightroom {
            let preset = try #require(CropXMPMapping.presetCrop(Self.fields(row)))
            let applied = CropXMPMapping.applyingPresetCrop(preset, onto: .identity, source: source)
            let direct = try #require(CropXMPMapping.importCrop(Self.fields(row), exifOrientation: .up, sourceWidth: Self.width, sourceHeight: Self.height))
            #expect(applied.rect == direct.crop.rect && applied.angleHundredths == direct.crop.angleHundredths, "\(row.name)")
            if row.angle == 0 {
                #expect(CropXMPMapping.applyingPresetCrop(preset, onto: .identity) == applied)
            }
        }
        // Through the preset field table: the context's source size reaches the crop.
        let delta = PresetRecipeDelta(settings: [PresetFieldTable.cropPath: .crop(try #require(CropXMPMapping.presetCrop(Self.fields(Self.lightroom[2]))))])
        let values = delta.applied(to: DevelopValues.identity, geometrySource: source)
        let size = GeometryPlan.cropSize(values.crop, sourceWidth: Self.width, sourceHeight: Self.height)
        #expect(abs(size.width - 5870) <= 1 && abs(size.height - 3212) <= 1, "\(size)")
    }

    @Test("H4 (explicit): a quarter-turned photo converts in its displayed frame (sides exchanged), then through its turns")
    func turnedPhoto() throws {
        let fields = LightroomCropFields(hasCrop: true, left: 0.1, top: 0.1, right: 0.9, bottom: 0.9, angle: 5, tiffOrientation: 6)
        let imported = try #require(CropXMPMapping.importCrop(fields, exifOrientation: .up, sourceWidth: Self.width, sourceHeight: Self.height,
                                                              hypothesis: .cornersDisplayed))
        #expect(imported.crop.dihedral == DihedralTransform.turns(1))
        let plan = GeometryPlan(crop: imported.crop, sourceWidth: Self.width, sourceHeight: Self.height)
        // In the displayed (portrait) frame 4,640 × 6,960 the corners 0.1…0.9 at +5° give about 4,183 × 5,223 (H4's formula).
        let w = 0.8 * 4640 * cos(5 * Double.pi / 180) + 0.8 * 6960 * sin(5 * Double.pi / 180)
        let h = -0.8 * 4640 * sin(5 * Double.pi / 180) + 0.8 * 6960 * cos(5 * Double.pi / 180)
        #expect(abs(Double(plan.outputWidth) - w) <= 1 && abs(Double(plan.outputHeight) - h) <= 1, "\(plan.outputWidth) × \(plan.outputHeight)")
    }
}
