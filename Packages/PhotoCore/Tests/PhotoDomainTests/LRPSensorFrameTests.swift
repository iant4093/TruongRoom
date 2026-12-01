import Foundation
import PhotoDomain
import Testing

/// E-LRP batch 2 findings F3/F4 (crs-map/7): Lightroom keeps crops and the Transform in the photo's **unrotated sensor
/// frame**. Its exports of the full-frame +7.5° crop on two orientation-8 portrait files were 3,243 × 6,593 (V1, R7,
/// sensor 6,960 × 4,640) and 2,796 × 5,684 (V2, A6000, sensor 6,000 × 4,000); converting in the displayed frame gave
/// 4,068 × 4,649 and 3,507 × 4,007 (Lightroom 15.5, installation;
/// the private feasibility lab). The other
/// orientations follow from first principles (no orientation-6 file was in batch 2).
@Suite("E-LRP F3/F4: Lightroom's crops and Transform are in the sensor frame (H5); every EXIF orientation")
struct LRPSensorFrameTests {
    static let full = LightroomCropFields(hasCrop: true, left: 0, top: 0, right: 1, bottom: 1, angle: 7.5)

    static func delta(_ fields: LightroomCropFields) throws -> PresetRecipeDelta {
        PresetRecipeDelta(settings: [PresetFieldTable.cropPath: .crop(try #require(CropXMPMapping.presetCrop(fields)))])
    }

    @Test("V1 and V2 (orientation 8): the full-frame +7.5° crop has Lightroom's size within 1 px, by import and by a sidecar delta")
    func portraitSizes() throws {
        for (name, sensor, lightroom) in [("V1", (6960, 4640), (3243, 6593)), ("V2", (6000, 4000), (2796, 5684))] {
            let s = (width: sensor.1, height: sensor.0)
            let imported = try #require(CropXMPMapping.importCrop(Self.full, exifOrientation: .left, sourceWidth: s.width, sourceHeight: s.height))
            #expect(imported.hypothesis == .cornersSensor && imported.notes.contains(CropXMPMapping.shrunkNote))
            let size = GeometryPlan.cropSize(imported.crop, sourceWidth: s.width, sourceHeight: s.height)
            #expect(abs(size.width - lightroom.0) <= 1 && abs(size.height - lightroom.1) <= 1, "\(name): \(size) vs Lightroom \(lightroom)")
            let source = GeometrySourceSize(width: s.width, height: s.height, sensorOrientation: .left)
            let values = try Self.delta(Self.full).applied(to: DevelopValues.identity, geometrySource: source)
            #expect(values.crop == imported.crop, "\(name): the sidecar path is the import")
            // crs-map/6 (no orientation): the displayed-frame conversion, batch 2's wrong size.
            let old = try Self.delta(Self.full).applied(to: DevelopValues.identity, geometrySource: GeometrySourceSize(width: s.width, height: s.height))
            let oldSize = GeometryPlan.cropSize(old.crop, sourceWidth: s.width, sourceHeight: s.height)
            #expect(abs(oldSize.width - lightroom.0) > 100, "\(name): \(oldSize)")
        }
    }

    @Test("V1: the crop's corners sit where Lightroom's are on the photo (its export's feature positions), within 2 px")
    func portraitPosition() throws {
        // Lightroom's map from its V1 export (3,243 × 6,593) to its baseline (4,640 × 6,960), pixel indices:
        // baseline_mapping_LR.H of b2-V1-031.
        let h = [0.9913, -0.130553, 1142.951811, 0.130568, 0.991529, -0.141249]
        let imported = try #require(CropXMPMapping.importCrop(Self.full, exifOrientation: .left, sourceWidth: 4640, sourceHeight: 6960))
        let plan = GeometryPlan(crop: imported.crop, sourceWidth: 4640, sourceHeight: 6960)
        for (i, j) in [(0.0, 0.0), (3242.0, 0.0), (0.0, 6592.0), (3242.0, 6592.0), (1621.0, 3296.0)] {
            let ours = plan.sourcePoint(output: GeometryPoint(x: i + 0.5, y: j + 0.5))
            let lx = h[0] * i + h[1] * j + h[2] + 0.5, ly = h[3] * i + h[4] * j + h[5] + 0.5
            let miss = ((ours.x - lx) * (ours.x - lx) + (ours.y - ly) * (ours.y - ly)).squareRoot()
            #expect(miss <= 2, "output \(i),\(j): ours \(ours.x),\(ours.y) vs Lightroom \(lx),\(ly)")
        }
    }

    /// The four corners of a crop's output on S (continuous pixels).
    static func corners(_ crop: CropValues, width: Int, height: Int) -> [GeometryPoint] {
        let plan = GeometryPlan(crop: crop.with(dihedral: .identity), sourceWidth: width, sourceHeight: height)
        return [(0.0, 0.0), (Double(plan.outputWidth), 0), (0, Double(plan.outputHeight)), (Double(plan.outputWidth), Double(plan.outputHeight))]
            .map { plan.sourcePoint(output: GeometryPoint(x: $0.0, y: $0.1)) }
    }

    @Test("Every orientation: the crop covers the sensor-frame crop's region shown through the orientation (first principles)")
    func everyOrientation() throws {
        let sensor = (width: 6960, height: 4640)
        let cases = [
            LightroomCropFields(hasCrop: true, left: 0.1, top: 0.05, right: 0.6, bottom: 0.7, angle: 0),
            LightroomCropFields(hasCrop: true, left: 0.2, top: 0.1, right: 0.8, bottom: 0.6, angle: -6),
            Self.full,
        ]
        for fields in cases {
            let reference = try #require(CropXMPMapping.importCrop(fields, exifOrientation: .up, sourceWidth: sensor.width, sourceHeight: sensor.height))
            let expectedSensor = Self.corners(reference.crop, width: sensor.width, height: sensor.height)
            for orientation in ExifOrientation.allCases {
                let element = DihedralTransform(orientation)
                let s = element.outputSize(width: sensor.width, height: sensor.height)
                let imported = try #require(CropXMPMapping.importCrop(fields, exifOrientation: orientation, sourceWidth: s.width, sourceHeight: s.height))
                #expect(abs(imported.crop.angleHundredths) == abs(reference.crop.angleHundredths))
                let expected = expectedSensor.map { p -> GeometryPoint in
                    let m = element.matrix.applied(toX: p.x - Double(sensor.width) / 2, y: p.y - Double(sensor.height) / 2)
                    return GeometryPoint(x: m.x + Double(s.width) / 2, y: m.y + Double(s.height) / 2)
                }
                let shown = Self.corners(imported.crop, width: s.width, height: s.height)
                for point in expected {
                    let nearest = shown.map { (($0.x - point.x) * ($0.x - point.x) + ($0.y - point.y) * ($0.y - point.y)).squareRoot() }.min() ?? .infinity
                    #expect(nearest < 0.05, "\(orientation) \(fields): corner \(point) missing; shown \(shown)")
                }
                // The preset path with the photo's frame is the import.
                let source = GeometrySourceSize(width: s.width, height: s.height, sensorOrientation: orientation)
                let applied = CropXMPMapping.applyingPresetCrop(try #require(CropXMPMapping.presetCrop(fields)), onto: .identity, source: source)
                #expect(applied.rect == imported.crop.rect && applied.angleHundredths == imported.crop.angleHundredths, "\(orientation)")
            }
        }
    }

    @Test("Orientation 1 is crs-map/6's rectangle bit for bit; a photo's own turns are kept and applied after the crop")
    func uprightUnchanged() throws {
        let fields = LightroomCropFields(hasCrop: true, left: 0.1, top: 0.1, right: 0.9, bottom: 0.9, angle: 5)
        let preset = try #require(CropXMPMapping.presetCrop(fields))
        let before = CropXMPMapping.applyingPresetCrop(preset, onto: .identity, source: GeometrySourceSize(width: 6960, height: 4640))
        let after = CropXMPMapping.applyingPresetCrop(preset, onto: .identity, source: GeometrySourceSize(width: 6960, height: 4640, sensorOrientation: .up))
        #expect(before == after)
        let turned = CropValues.identity.with(dihedral: .turns(1))
        let kept = CropXMPMapping.applyingPresetCrop(preset, onto: turned, source: GeometrySourceSize(width: 6960, height: 4640, sensorOrientation: .up))
        #expect(kept.dihedral == .turns(1) && kept.rect == after.rect && kept.angleHundredths == after.angleHundredths)
    }

    @Test("A sidecar delta's Transform fields are set in the sensor frame: K2's Vertical +50 is our Horizontal +50; the photo's other values stay")
    func transformDelta() throws {
        let delta = PresetRecipeDelta(settings: [PresetFieldTable.perspectivePath(.vertical): .integer(50)])
        let source = GeometrySourceSize(width: 4640, height: 6960, sensorOrientation: .left)
        let values = delta.applied(to: DevelopValues.identity, geometrySource: source)
        #expect(values.perspective.vertical == 0 && values.perspective.horizontal == 50 && values.perspective.version == 2)
        // A photo that already has Aspect +10 (displayed): Lightroom's sensor-frame value set, the displayed Aspect kept.
        var edited = DevelopValues.identity
        edited.perspective = PerspectiveValues.identity.with(.aspect, 10)
        let onEdited = delta.applied(to: edited, geometrySource: source)
        #expect(onEdited.perspective.horizontal == 50 && onEdited.perspective.aspect == 10 && onEdited.perspective.vertical == 0)
        // Without the orientation (a preset applied without a photo frame): Lightroom's numbers as before (crs-map/6).
        let plain = delta.applied(to: DevelopValues.identity, geometrySource: GeometrySourceSize(width: 4640, height: 6960))
        #expect(plain.perspective.vertical == 50 && plain.perspective.horizontal == 0)
        #expect(delta.applied(to: DevelopValues.identity, geometrySource: GeometrySourceSize(width: 6960, height: 4640, sensorOrientation: .up)) == plain)
    }

    @Test("The orientation is not part of a stored size: the encoding is unchanged and decodes without it")
    func sizeEncoding() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let with = String(decoding: try encoder.encode(GeometrySourceSize(width: 4640, height: 6960, sensorOrientation: .left)), as: UTF8.self)
        #expect(with == #"{"h":6960,"w":4640}"#)
        let decoded = try JSONDecoder().decode(GeometrySourceSize.self, from: Data(with.utf8))
        #expect(decoded == GeometrySourceSize(width: 4640, height: 6960) && decoded.sensorOrientation == nil)
    }
}
