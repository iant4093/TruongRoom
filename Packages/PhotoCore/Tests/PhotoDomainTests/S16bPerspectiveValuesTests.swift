import Foundation
import PhotoDomain
import Testing

/// S16b domain, values half: `perspective` v1 values, units and ranges, the slider fields' text,
/// the encoder against the independent goldens (written by make_recipe_fixtures.py with
/// json.dumps, not by the Swift encoder), the Transform patches (relative, crop refit with the
/// source size, labels, intent JSON), the recovered-step label and the Lightroom XMP mapping
/// (structural, unverified).
@Suite("S16b domain: perspective values, encoder goldens, Transform patches, XMP mapping")
struct S16bPerspectiveValuesTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }
    static let r7 = GeometrySourceSize(width: 6960, height: 4640)

    // MARK: Values

    @Test("Ranges are validated; with(_:_:) clamps; identity, homography and Rotate are told apart")
    func values() throws {
        #expect(PerspectiveValues.identity.isIdentity && !PerspectiveValues.identity.hasHomography && PerspectiveValues.identity.scale == 100)
        #expect(PerspectiveValues.identity.summary == "none")
        for (field, low, high) in [(PerspectiveField.vertical, -100, 100), (.horizontal, -100, 100), (.rotate, -100, 100), (.aspect, -100, 100),
                                   (.scale, 50, 150), (.x, -1000, 1000), (.y, -1000, 1000)] {
            #expect(field.minimum == low && field.maximum == high, "\(field)")
            #expect(PerspectiveValues.identity.with(field, high + 1)[field] == high && PerspectiveValues.identity.with(field, low - 1)[field] == low)
        }
        #expect(throws: PhotoError.self) { try PerspectiveValues(vertical: 101) }
        #expect(throws: PhotoError.self) { try PerspectiveValues(scale: 49) }
        #expect(throws: PhotoError.self) { try PerspectiveValues(xTenths: -1001) }
        // ADR-099.3: new values are version 2, whose Rotate turns the other way (Lightroom's sign); version 1 keeps the card's.
        let rotate = PerspectiveValues.identity.with(.rotate, 15)
        #expect(rotate.version == 2 && PerspectiveValues.identity.version == PerspectiveValues.algorithmVersion)
        #expect(!rotate.isIdentity && !rotate.hasHomography && rotate.rotateHundredths == -150, "Rotate alone is a rotation, no homography")
        #expect(abs(rotate.rotateRadians + 1.5 * .pi / 180) < 1e-15)
        let rotateV1 = try PerspectiveValues(rotateTenths: 15, version: 1)
        #expect(rotateV1.rotateHundredths == 150 && abs(rotateV1.rotateRadians - 1.5 * .pi / 180) < 1e-15)
        let warped = PerspectiveValues.identity.with(.scale, 120)
        #expect(warped.hasHomography && warped.summary == "0,0,0,0,120,0,0")
        #expect(PerspectiveField.displayOrder == [.vertical, .horizontal, .rotate, .aspect, .scale, .x, .y])
        #expect(PerspectiveField.vertical.controlID == "transform.vertical" && PerspectiveField.x.label == "X Offset")
        #expect(PerspectiveField.rotate.historyLabel == "Transform Rotate", "kept apart from Rotate Left/Right")
    }

    @Test("Row text: whole units, tenths with one decimal, Rotate in degrees; typed text parses and clamps")
    func text() {
        #expect(PerspectiveField.vertical.displayText(12) == "+12" && PerspectiveField.vertical.displayText(-3) == "-3")
        #expect(PerspectiveField.vertical.displayText(0) == "0" && PerspectiveField.scale.displayText(100) == "100")
        #expect(PerspectiveField.rotate.displayText(15) == "+1.5°" && PerspectiveField.rotate.displayText(-3) == "-0.3°")
        #expect(PerspectiveField.x.displayText(125) == "+12.5" && PerspectiveField.y.displayText(-1000) == "-100.0")
        #expect(PerspectiveField.vertical.parse("-24") == -24 && PerspectiveField.vertical.parse("1.5") == nil)
        #expect(PerspectiveField.rotate.parse("1.5°") == 15 && PerspectiveField.rotate.parse("−0.3") == -3 && PerspectiveField.rotate.parse("1.25") == nil)
        #expect(PerspectiveField.x.parse("12.5") == 125 && PerspectiveField.x.parse("+100") == 1000 && PerspectiveField.x.parse("abc") == nil)
        #expect(PerspectiveField.scale.parse("200") == 150 && PerspectiveField.vertical.parse("-400") == -100, "out of range clamps")
        #expect(PerspectiveField.vertical.parse("") == nil && PerspectiveField.rotate.parse("1.") == nil)
    }

    // MARK: Encoder goldens

    @Test("The app's encoder reproduces every S16b golden recipe byte for byte, in the canonical order")
    func goldenBytes() throws {
        let file = try S16bGoldenRecipes.load()
        #expect(file.asset == asset.description && file.recipes.count >= 7)
        let provider = RecipeProviderConfig.pinned(providerID: "apple.cirawfilter", decoderVersion: "9")
        for fixture in file.recipes {
            let perspective = try fixture.perspective.perspective
            let recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: provider, exposure: try ExposureValue(hundredths: fixture.exposureHundredths),
                basicTone: fixture.withTone ? (try BasicToneValues(contrast: 12, version: BasicToneValues.legacyVersion)) : .identity, graphVersion: 3,
                crop: fixture.withCrop ? try S16bGoldenRecipes.everythingCrop : .identity, perspective: perspective
            )
            let text = String(decoding: try recipe.encoded(), as: UTF8.self)
            #expect(text == fixture.bytes, "\(fixture.name)")
            #expect(text.contains(fixture.operation), "\(fixture.name): the operation element")
            #expect(perspective.hasHomography == fixture.perspective.hasHomography, "\(fixture.name)")
            #expect(recipe.disallowedOperationKinds.isEmpty && recipe.operationKinds.contains(.perspective), "\(fixture.name)")
        }
    }

    @Test("Identity has no operation; perspective is written after basicTone and before crop; the values carrier holds it")
    func operations() throws {
        let head = try baseline.encoded()
        #expect(try baseline.with(perspective: .identity).encoded() == head, "the baseline bytes are unchanged")
        let perspective = PerspectiveValues.identity.with(.vertical, -24)
        let recipe = baseline.with(crop: CropValues.identity.rotated(clockwise: true)).with(perspective: perspective)
            .with(basicTone: try BasicToneValues(contrast: 12)).with(exposure: .clamping(hundredths: 37)).upgradedToCurrentGraph()
        #expect(recipe.operationKinds == [.exposure, .basicTone, .perspective, .crop])
        #expect(recipe.values.perspective == perspective && baseline.with(values: recipe.values).perspective == perspective)
        #expect(recipe.with(crop: .identity).perspective == perspective, "every with(…) keeps the perspective")
        #expect(recipe.pinning(providerID: "x", decoderVersion: "1").perspective == perspective)
        #expect(GraphRegistry.isAvailable(.perspective) && GraphRegistry.entry(for: .perspective).slot == .geometry)
    }

    // MARK: Patches

    @Test("setPerspective is relative to the head; with the source size and Constrain on it refits the crop in the same revision; off (the default) keeps it")
    func patches() throws {
        // Constrain on (ADR-067: the per-photo flag is off by default).
        let head = baseline.with(crop: CropValues.identity.with(constrain: true)).with(perspective: PerspectiveValues.identity.with(.horizontal, 20))
            .upgradedToCurrentGraph()
        let framed = EditPatch.setPerspective(.vertical, -40, source: Self.r7)
        let applied = framed.applied(to: head)
        #expect(applied.perspective == PerspectiveValues.identity.with(.horizontal, 20).with(.vertical, -40), "the other fields come from the head")
        #expect(applied.crop.constrain && !applied.crop.isFullFrame, "Constrain on refits the crop")
        // Constrain off (the default, ADR-067): the crop is kept and the fill shows.
        let byDefault = baseline.with(perspective: PerspectiveValues.identity.with(.horizontal, 20)).upgradedToCurrentGraph()
        #expect(!byDefault.crop.constrain && framed.applied(to: byDefault).crop == byDefault.crop)
        let frame = CropFrame(applied.crop, sourceWidth: 6960, sourceHeight: 4640, perspective: applied.perspective)
        #expect(frame.isValid(applied.crop.rect), "the refitted crop shows no fill under the new warp")
        #expect(framed.commandKind == EditCommandKind.geometry && framed.historyLabel == "Transform Vertical")
        // Without the size the crop is kept (a patch built without the photo, never submitted by Develop).
        #expect(EditPatch.setPerspective(.vertical, -40, source: nil).applied(to: head).crop == head.crop)
        // Constrain off: the crop never changes.
        let free = head.with(crop: CropValues.identity.with(constrain: false))
        #expect(framed.applied(to: free).crop == free.crop)
        // Clamped like the row.
        #expect(EditPatch.setPerspective(.scale, 400, source: nil).applied(to: head).perspective.scale == 150)
        // Reset Transform: every field back, in one step.
        let reset = EditPatch.resetPerspective(source: Self.r7)
        #expect(reset.applied(to: applied).perspective == .identity && reset.historyLabel == "Reset Transform")
        #expect(reset.commandKind == EditCommandKind.geometry)
    }

    @Test("Intent JSON of the Transform patches (the verifier's V141 reads it)")
    func intentJSON() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let set = String(decoding: try encoder.encode(EditPatch.setPerspective(.x, 125, source: Self.r7)), as: UTF8.self)
        #expect(set == #"{"setPerspective":{"field":"x","source":{"h":4640,"w":6960},"value":125}}"#)
        let bare = String(decoding: try encoder.encode(EditPatch.setPerspective(.vertical, 5, source: nil)), as: UTF8.self)
        #expect(bare == #"{"setPerspective":{"field":"vertical","source":null,"value":5}}"#)
        let reset = String(decoding: try encoder.encode(EditPatch.resetPerspective(source: Self.r7)), as: UTF8.self)
        #expect(reset == #"{"resetPerspective":{"source":{"h":4640,"w":6960}}}"#)
    }

    @Test("Recovered-step label: one Transform field, a reset, several fields; a perspective change with a refit is still Transform")
    func recoveredLabels() throws {
        let base = baseline.with(crop: CropValues.identity.with(constrain: true)).with(perspective: PerspectiveValues.identity.with(.vertical, 10))
        let one = EditPatch.setPerspective(.vertical, -40, source: Self.r7).applied(to: base)
        #expect(one.crop != base.crop && HistoryLabels.gestureLabel(from: base, to: one) == "Transform Vertical")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(perspective: .identity)) == "Transform Vertical", "one field back to 0")
        let both = base.with(perspective: PerspectiveValues.identity.with(.aspect, 30))
        #expect(HistoryLabels.gestureLabel(from: base, to: both) == "Transform")
        let several = base.with(perspective: PerspectiveValues.identity.with(.aspect, 30).with(.horizontal, 5))
        #expect(HistoryLabels.gestureLabel(from: several, to: several.with(perspective: .identity)) == "Reset Transform")
        #expect(HistoryLabels.gestureLabel(from: base, to: base.with(perspective: .identity).with(exposure: .clamping(hundredths: 5))) == "Edit")
        // The S16 labels are unchanged without a perspective change.
        #expect(HistoryLabels.gestureLabel(from: baseline, to: baseline.with(crop: CropValues.identity.rotated(clockwise: true))) == "Rotate Right")
    }

    // MARK: XMP (structural, unverified)

    @Test("Lightroom Transform fields map to perspective v1 with the unverified label; Upright is unsupported, never dropped")
    func xmpMapping() throws {
        #expect(PerspectiveXMPMapping.importPerspective(LightroomPerspectiveFields()) == nil)
        let imported = try #require(PerspectiveXMPMapping.importPerspective(
            LightroomPerspectiveFields(vertical: -24, horizontal: 8, rotate: 0.3, scale: 100, aspect: 0, x: 12.5, y: -0.1, upright: 0)))
        #expect(imported.perspective == (try PerspectiveValues(vertical: -24, horizontal: 8, rotateTenths: 3, xTenths: 125, yTenths: -1)))
        #expect(imported.label == "perspective mapping unverified" && !imported.uprightUnsupported)
        let zeros = try #require(PerspectiveXMPMapping.importPerspective(LightroomPerspectiveFields(vertical: 0, scale: 100)))
        #expect(zeros.perspective.isIdentity, "the user's catalog: every Perspective* at its default is no operation")
        let clamped = try #require(PerspectiveXMPMapping.importPerspective(LightroomPerspectiveFields(vertical: 140, rotate: 0.25, scale: 30)))
        #expect(clamped.perspective.vertical == 100 && clamped.perspective.scale == 50 && clamped.perspective.rotateTenths == 3)
        #expect(clamped.notes.contains { $0.contains("clamped") } && clamped.notes.contains { $0.contains("rounded") })
        let upright = try #require(PerspectiveXMPMapping.importPerspective(LightroomPerspectiveFields(vertical: 10, upright: 2)))
        #expect(upright.uprightUnsupported && upright.perspective.isIdentity && upright.notes.contains(PerspectiveXMPMapping.uprightNote))
        let infinite = try #require(PerspectiveXMPMapping.importPerspective(LightroomPerspectiveFields(vertical: .infinity)))
        #expect(infinite.perspective.isIdentity && infinite.notes.contains { $0.contains("finite") })
        #expect(PerspectiveXMPMapping.exportStatus.hasPrefix("not written"))
    }

    @Test("The model's open choices are listed, and the card's constants are as written")
    func model() {
        #expect(PerspectiveModel.maximumTiltDegrees == 25 && PerspectiveModel.behindCameraW == 1e-6)
        let squaredDiagonal: Double = 6960.0 * 6960.0 + 4640.0 * 4640.0
        #expect(PerspectiveModel.focalPixels(sourceWidth: 6960, sourceHeight: 4640) == squaredDiagonal.squareRoot() / 2)
        #expect(PerspectiveModel.openChoices.count >= 6 && PerspectiveModel.openChoices.allSatisfy { $0.hasPrefix("O-") })
    }
}
