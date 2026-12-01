import Foundation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import Testing

/// E-LRP batch 2 follow-up (crs-map/7): a Lightroom preset applied in the app to a turned photo takes its crop corners
/// and Transform fields in Lightroom's unrotated sensor frame, as sidecar and catalog imports do (Lightroom 15.5 on the
/// orientation-8 files K2 and V1). The application records the photo's frame in its intent, so the command applies the
/// same way wherever it is replayed; an application without one (every intent written before) is unchanged.
@Suite("E-LRP F3/F4: in-app presets on turned photos (orientations 6 and 8)")
struct LRPPresetFrameTests {
    static let stored = (width: 6960, height: 4640)

    static func delta() throws -> PresetRecipeDelta {
        let crop = LightroomCropFields(hasCrop: true, left: 0, top: 0, right: 1, bottom: 1, angle: 7.5)
        return PresetRecipeDelta(settings: [
            PresetFieldTable.perspectivePath(.vertical): .integer(50), PresetFieldTable.perspectivePath(.aspect): .integer(-50),
            PresetFieldTable.perspectivePath(.x): .integer(100),
            PresetFieldTable.cropPath: .crop(try #require(CropXMPMapping.presetCrop(crop))),
        ])
    }

    static func application(frame: PresetApplyFrame?) throws -> PresetApplication {
        let delta = try delta()
        let decision = PresetApplyCoordinator.decide(
            preset: S22aSupport.preset("TV Frame"), report: INT3PresetApplyTests.report(delta, rows: ["FT-152", "FT-192", "FT-196", "FT-197"]),
            base: S22aSupport.recipe(), variantID: VariantID(), frame: frame
        )
        guard case .apply(let application) = decision else { throw PhotoError(.invalidInput, safeDiagnostic: "\(decision)") }
        return application
    }

    @Test("Orientations 8 and 6: Vertical +50 → Horizontal ±50, Aspect −50 → +50, X +10 → Y ∓10; the +7.5° full-frame crop is 3,243 × 6,593")
    @MainActor
    func turnedPhotos() throws {
        for (orientation, horizontal, y) in [(ExifOrientation.left, 50, 100), (.right, -50, -100)] {
            let frame = PresetApplyFrame(storedWidth: Self.stored.width, storedHeight: Self.stored.height, orientation: orientation)
            #expect(frame.width == 4640 && frame.height == 6960)
            let application = try Self.application(frame: frame)
            #expect(application.frame == frame)
            let after = EditPatch.applyPreset(application).applied(to: S22aSupport.recipe())
            let p = after.values.perspective
            #expect(p.vertical == 0 && p.horizontal == horizontal && p.aspect == 50 && p.xTenths == 0 && p.yTenths == y, "\(orientation): \(p)")
            let size = GeometryPlan.cropSize(after.values.crop, sourceWidth: 4640, sourceHeight: 6960)
            #expect(abs(size.width - 3243) <= 1 && abs(size.height - 6593) <= 1, "\(orientation): \(size)")
            #expect(after.values.crop.angleHundredths == 750)
            // The durable path's edit is the same recipe.
            let edited = DurableEditController.edited(S22aSupport.recipe(), patch: .applyPreset(application), pin: nil)
            #expect(edited.values == after.values)
        }
    }

    @Test("Without a frame (intents written before crs-map/7) Lightroom's numbers apply as before; orientation 1 is the same recipe")
    func unchangedWithoutFrame() throws {
        let plain = EditPatch.applyPreset(try Self.application(frame: nil)).applied(to: S22aSupport.recipe())
        #expect(plain.values.perspective.vertical == 50 && plain.values.perspective.aspect == -50 && plain.values.perspective.xTenths == 100)
        let up = PresetApplyFrame(storedWidth: Self.stored.width, storedHeight: Self.stored.height, orientation: .up)
        let upright = EditPatch.applyPreset(try Self.application(frame: up)).applied(to: S22aSupport.recipe())
        #expect(upright.values.perspective == plain.values.perspective)
        // On an orientation-1 photo the frame gives batch 1's H4 rectangle (Lightroom's 6,667 × 3,649), bit for bit as a
        // sidecar of crs-map/6 with the photo's size.
        let preset = try #require(CropXMPMapping.presetCrop(LightroomCropFields(hasCrop: true, left: 0, top: 0, right: 1, bottom: 1, angle: 7.5)))
        let h4 = CropXMPMapping.applyingPresetCrop(preset, onto: S22aSupport.recipe().values.crop, source: GeometrySourceSize(width: 6960, height: 4640))
        #expect(upright.values.crop == h4)
        // Without a frame: H1's edges, as every application before (a turned crop's size is not Lightroom's then).
        #expect(plain.values.crop == CropXMPMapping.applyingPresetCrop(preset, onto: S22aSupport.recipe().values.crop))
    }

    @Test("A preset chosen at import takes each photo's frame (framed), and seeded/without keep it (orientation 6)")
    func importCopiesKeepFrame() throws {
        let frozen = try Self.application(frame: nil)
        let frame = PresetApplyFrame(storedWidth: Self.stored.width, storedHeight: Self.stored.height, orientation: .right)
        let framed = frozen.seeded(7).framed(frame)
        #expect(framed.frame == frame && framed.seeded(9).frame == frame)
        let without = framed.without(path: PresetFieldTable.perspectivePath(.x), rowID: "FT-197")
        #expect(without.frame == frame && without.delta.settings[PresetFieldTable.perspectivePath(.x)] == nil)
        let p = without.applied(to: S22aSupport.recipe()).values.perspective
        #expect(p.horizontal == -50 && p.vertical == 0 && p.aspect == 50 && p.yTenths == 0)
    }

    @Test("The intent records the frame only when known: \"frame\":{\"h\",\"orientation\",\"w\"}; without it the encoding is unchanged")
    func intentEncoding() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let frame = PresetApplyFrame(storedWidth: Self.stored.width, storedHeight: Self.stored.height, orientation: .left)
        let with = String(decoding: try encoder.encode(try Self.application(frame: frame)), as: UTF8.self)
        #expect(with.contains(#""frame":{"h":6960,"orientation":8,"w":4640}"#))
        let without = String(decoding: try encoder.encode(try Self.application(frame: nil)), as: UTF8.self)
        #expect(!without.contains("frame"))
    }
}
