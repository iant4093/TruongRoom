import Foundation
import PhotoDomain
import Testing
@testable import PhotoApplication

/// ADR-099.2a: a sidecar's turned crop is converted from Lightroom's corners (H4) with the photo's
/// declared size in its displayed orientation, which the sidecar step now passes to the delta.
/// (The whole import path is exercised by the E-LRP harness re-run on real R7 sidecars.)
@Suite("ADR-099.2a: the sidecar step gives a turned Lightroom crop the photo's size")
struct LRPSidecarCropTests {
    static func metadata(width: Int, height: Int, orientation: Int) -> SourceImageMetadata {
        SourceImageMetadata(
            width: width, height: height, orientation: orientation, orientationInvalid: false, captureTime: nil, captureOffset: nil, make: "Canon",
            model: "Canon EOS R7", lensModel: nil, lensMake: nil, focalLength: nil, fNumber: nil, exposureTime: nil, iso: nil,
            typeIdentifier: "com.canon.cr3-raw-image"
        )
    }

    @Test("The size is the declared one, sides exchanged for EXIF 5…8, with the file's orientation (crs-map/7); none without a size")
    func size() {
        #expect(ImportCoordinator.geometrySource(Self.metadata(width: 6960, height: 4640, orientation: 1))
            == GeometrySourceSize(width: 6960, height: 4640, sensorOrientation: .up))
        #expect(ImportCoordinator.geometrySource(Self.metadata(width: 6960, height: 4640, orientation: 6))
            == GeometrySourceSize(width: 4640, height: 6960, sensorOrientation: .right))
        #expect(ImportCoordinator.geometrySource(Self.metadata(width: 0, height: 4640, orientation: 1)) == nil)
    }

    @Test("With that size the delta of Lightroom's A-213 crop (0.1…0.9 at +5°) has Lightroom's 5,870 × 3,212 (±1 px)")
    func turnedCropSize() throws {
        let fields = LightroomCropFields(hasCrop: true, left: 0.1, top: 0.1, right: 0.9, bottom: 0.9, angle: 5)
        let delta = PresetRecipeDelta(settings: [PresetFieldTable.cropPath: .crop(try #require(CropXMPMapping.presetCrop(fields)))])
        let source = ImportCoordinator.geometrySource(Self.metadata(width: 6960, height: 4640, orientation: 1))
        let values = delta.applied(to: DevelopValues.identity, geometrySource: source)
        let size = GeometryPlan.cropSize(values.crop, sourceWidth: 6960, sourceHeight: 4640)
        #expect(abs(size.width - 5870) <= 1 && abs(size.height - 3212) <= 1, "\(size)")
    }

    @Test("E-LRP F4: on an orientation-8 file the full-frame +7.5° crop has Lightroom's 3,243 × 6,593 (V1) and 2,796 × 5,684 (V2), ±1 px")
    func portraitCropSize() throws {
        let fields = LightroomCropFields(hasCrop: true, left: 0, top: 0, right: 1, bottom: 1, angle: 7.5)
        let delta = PresetRecipeDelta(settings: [PresetFieldTable.cropPath: .crop(try #require(CropXMPMapping.presetCrop(fields)))])
        for (stored, lightroom) in [((6960, 4640), (3243, 6593)), ((6000, 4000), (2796, 5684))] {
            let source = ImportCoordinator.geometrySource(Self.metadata(width: stored.0, height: stored.1, orientation: 8))
            let values = delta.applied(to: DevelopValues.identity, geometrySource: source)
            let size = GeometryPlan.cropSize(values.crop, sourceWidth: stored.1, sourceHeight: stored.0)
            #expect(abs(size.width - lightroom.0) <= 1 && abs(size.height - lightroom.1) <= 1, "\(size) vs Lightroom \(lightroom)")
        }
    }

    @Test("E-LRP F3: on an orientation-8 file Lightroom's Vertical +50 and Aspect −50 become our Horizontal +50 and Aspect +50")
    func portraitTransform() throws {
        let delta = PresetRecipeDelta(settings: [
            PresetFieldTable.perspectivePath(.vertical): .integer(50), PresetFieldTable.perspectivePath(.aspect): .integer(-50),
            PresetFieldTable.perspectivePath(.rotate): .integer(50),
        ])
        let source = ImportCoordinator.geometrySource(Self.metadata(width: 6960, height: 4640, orientation: 8))
        let p = delta.applied(to: DevelopValues.identity, geometrySource: source).perspective
        #expect(p.vertical == 0 && p.horizontal == 50 && p.aspect == 50 && p.rotateTenths == 50)
        let up = ImportCoordinator.geometrySource(Self.metadata(width: 6960, height: 4640, orientation: 1))
        let q = delta.applied(to: DevelopValues.identity, geometrySource: up).perspective
        #expect(q.vertical == 50 && q.horizontal == 0 && q.aspect == -50 && q.rotateTenths == 50, "a landscape file: Lightroom's numbers as given")
    }
}
