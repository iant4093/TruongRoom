import Foundation
import PhotoDomain
import Testing

/// S16 domain rules of the `crop` v1 operation: its values and validation, the recipe element
/// and the encoder goldens (written by make_recipe_fixtures.py independently of the Swift
/// encoder), the dihedral element (G-4) and its composition with EXIF orientation (O-1, O-2),
/// the geometry patches, their command kind and history labels.
@Suite("S16 domain: crop values, dihedral, recipe element, patches")
struct S16CropValuesTests {
    let asset = try! AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
    var baseline: DevelopRecipe { DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero) }

    // MARK: Values

    @Test("Defaults are the identity; aspect or constrain alone is tool state (no geometry node)")
    func identity() throws {
        #expect(try CropValues() == .identity)
        #expect(CropValues.identity.isIdentity && CropValues.identity.isRenderIdentity && CropValues.identity.isFullFrame)
        let aspectOnly = try CropValues(aspect: .ratio(width: 4, height: 5))
        #expect(!aspectOnly.isIdentity && aspectOnly.isRenderIdentity)
        // ADR-067: Constrain defaults to off, so Constrain on alone is the non-default tool state.
        let made = try CropValues()
        #expect(!CropValues.identity.constrain && !made.constrain)
        let constrainOnly = try CropValues(constrain: true)
        #expect(!constrainOnly.isIdentity && constrainOnly.isRenderIdentity)
        #expect(try !CropValues(angleHundredths: 1).isRenderIdentity)
        #expect(try !CropValues(left: 1).isRenderIdentity)
        #expect(try !CropValues(dihedral: .turns(1)).isRenderIdentity)
        #expect(try !CropValues(dihedral: .turns(0, flipH: true)).isRenderIdentity)
        #expect(CropValues.operationID == "crop" && CropValues.algorithmVersion == 1)
    }

    @Test("Validation: edges ordered within 0...1 000 000, angle within ±45°, a reduced ratio within 1...9999")
    func validation() throws {
        let invalid: [() throws -> CropValues] = [
            { try CropValues(left: -1) }, { try CropValues(left: 500_000, right: 500_000) }, { try CropValues(left: 600_000, right: 500_000) },
            { try CropValues(top: 700_000, bottom: 600_000) }, { try CropValues(right: 1_000_001) }, { try CropValues(bottom: 1_000_001) },
            { try CropValues(angleHundredths: 4501) }, { try CropValues(angleHundredths: -4501) },
            { try CropValues(aspect: .ratio(width: 4, height: 6)) }, { try CropValues(aspect: .ratio(width: 0, height: 1)) },
            { try CropValues(aspect: .ratio(width: 10_000, height: 1)) },
        ]
        for (index, make) in invalid.enumerated() {
            #expect(caughtPhotoError { _ = try make() }?.code == .invalidInput, "case \(index)")
        }
        #expect(caughtPhotoError { _ = try DihedralTransform(quarterTurns: 4, flipH: false) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DihedralTransform(quarterTurns: -1, flipH: false) }?.code == .invalidInput)
        let edge = try CropValues(left: 999_999, top: 999_999, angleHundredths: -4500, aspect: .ratio(width: 9999, height: 1))
        #expect(edge.left == 999_999 && edge.angleDegrees == -45)
    }

    @Test("Edges round to millionths: to the nearest, or inward so a valid rectangle stays valid")
    func rounding() throws {
        let exact = CropValues.identity.with(rect: CropRect(left: 0.25, top: 0.125, right: 0.75, bottom: 0.875), roundingInward: true)
        #expect([exact.left, exact.top, exact.right, exact.bottom] == [250_000, 125_000, 750_000, 875_000] as [Int], "binary noise never moves an exact edge")
        let rect = CropRect(left: 0.0213351, top: 0.0213359, right: 0.9786649, bottom: 0.9786641)
        let inward = CropValues.identity.with(rect: rect, roundingInward: true)
        #expect([inward.left, inward.top, inward.right, inward.bottom] == [21336, 21336, 978_664, 978_664] as [Int])
        let nearest = CropValues.identity.with(rect: rect, roundingInward: false)
        #expect([nearest.left, nearest.top, nearest.right, nearest.bottom] == [21335, 21336, 978_665, 978_664] as [Int])
        let outside = CropValues.identity.with(rect: CropRect(left: -0.5, top: -1, right: 1.5, bottom: 2), roundingInward: false)
        #expect(outside.isFullFrame, "edges clamp into the frame")
        let degenerate = CropValues.identity.with(rect: CropRect(left: 0.5, top: 1, right: 0.5, bottom: 1), roundingInward: true)
        #expect(degenerate.right - degenerate.left == 1 && degenerate.bottom - degenerate.top == 1 && degenerate.bottom == 1_000_000)
        #expect(CropValues.identity.with(angleHundredths: 9000).angleHundredths == 4500, "with(angle) clamps")
        #expect(CropValues.identity.with(aspect: .ratio(width: 4, height: 6)).aspect == .original, "an invalid ratio is ignored")
    }

    @Test("Angle text and typed angles")
    func angleText() {
        #expect(CropValues.angleText(172) == "+1.72°")
        #expect(CropValues.angleText(0) == "0.00°")
        #expect(CropValues.angleText(-1300) == "-13.00°")
        #expect(CropValues.angleText(5) == "+0.05°")
        #expect(CropValues.angleText(-4500) == "-45.00°")
        let parsed: [(String, Int?)] = [
            ("1.72", 172), ("-13", -1300), ("+0.5°", 50), (" 2.5 ° ", 250), ("60", 4500), ("-90", -4500), (".5", 50),
            ("\u{2212}1.5", -150), ("0", 0), ("abc", nil), ("1.234", nil), ("", nil), (".", nil), ("1.", nil), ("1e2", nil),
            ("--1", nil), ("1,5", nil), ("1234", nil),
        ]
        for (text, expected) in parsed {
            #expect(CropValues.parseAngle(text) == expected, "\"\(text)\"")
        }
    }

    @Test("Aspect: reduced ratios, the swap of X, the pixel value")
    func aspect() {
        #expect(CropAspect.reduced(width: 6000, height: 4000) == .ratio(width: 3, height: 2))
        #expect(CropAspect.reduced(width: 0, height: 1) == nil && CropAspect.reduced(width: 1, height: -1) == nil)
        #expect(CropAspect.reduced(width: 10_007, height: 10_009) == nil, "terms above 9999 cannot be stored")
        #expect(CropAspect.ratio(width: 4, height: 5).swapped(sourceWidth: 6960, sourceHeight: 4640) == .ratio(width: 5, height: 4))
        #expect(CropAspect.original.swapped(sourceWidth: 6960, sourceHeight: 4640) == .ratio(width: 2, height: 3))
        #expect(CropAspect.ratio(width: 2, height: 3).swapped(sourceWidth: 6960, sourceHeight: 4640) == .original, "back to the photo's own ratio")
        #expect(CropAspect.original.swapped(sourceWidth: 100, sourceHeight: 100) == .original)
        #expect(CropAspect.free.swapped(sourceWidth: 6960, sourceHeight: 4640) == .free)
        #expect(CropAspect.free.value(sourceWidth: 3, sourceHeight: 2) == nil && !CropAspect.free.isLocked)
        #expect(CropAspect.original.value(sourceWidth: 6960, sourceHeight: 4640) == 1.5)
        #expect(CropAspect.ratio(width: 4, height: 5).value(sourceWidth: 1, sourceHeight: 1) == 0.8)
        #expect(CropAspect.ratio(width: 4, height: 5).description == "4 × 5" && CropAspect.original.description == "Original")
    }

    // MARK: Dihedral (G-4, O-1, O-2)

    @Test("G-4: each of the eight elements permutes an asymmetric 5 × 3 grid exactly as the oracle's grid operations do")
    func dihedralGrids() throws {
        let fixtures = try S16GeometryFixtures.load()
        #expect(fixtures.dihedral.count == 8)
        let grid = Array(0..<15)
        var seen = Set<[Int]>()
        for fixture in fixtures.dihedral {
            let element = try DihedralTransform(quarterTurns: fixture.quarterTurns, flipH: fixture.flipH)
            let shown = element.apply(grid, width: 5, height: 3)
            #expect(shown.pixels == fixture.cells && shown.width == fixture.width && shown.height == fixture.height, "\(element)")
            seen.insert(shown.pixels)
        }
        #expect(seen.count == 8, "eight different pictures")
    }

    @Test("O-1, O-2: all 64 compositions of an EXIF orientation and a user element equal the oracle's two grid steps")
    func exifCompositions() throws {
        let fixtures = try S16GeometryFixtures.load()
        #expect(fixtures.compositions.count == 64)
        let stored = Array(0..<15)
        for fixture in fixtures.compositions {
            let orientation = try #require(ExifOrientation(rawValue: fixture.exif ?? 0))
            let user = try DihedralTransform(quarterTurns: fixture.quarterTurns, flipH: fixture.flipH)
            // The app's order: the provider orients (defines S), then the geometry node applies D.
            let displayed = orientation.orient(stored, width: 5, height: 3)
            let shown = user.apply(displayed.pixels, width: displayed.width, height: displayed.height)
            #expect(shown.pixels == fixture.cells && shown.width == fixture.width && shown.height == fixture.height,
                    "EXIF \(orientation.rawValue), \(user)")
            // The same as one element (the group law the Lightroom orientation import relies on).
            let single = DihedralTransform(orientation).followed(by: user).apply(stored, width: 5, height: 3)
            #expect(single.pixels == fixture.cells, "EXIF \(orientation.rawValue), \(user) as one element")
        }
    }

    @Test("The group: canonical form, inverse, composition, quarter turns and flips of the displayed image")
    func dihedralGroup() throws {
        #expect(DihedralTransform.allCases.count == 8 && Set(DihedralTransform.allCases).count == 8)
        for element in DihedralTransform.allCases {
            #expect(DihedralTransform(matrix: element.matrix) == element)
            #expect(element.followed(by: element.inverse) == .identity && element.inverse.followed(by: element) == .identity)
            #expect(DihedralTransform(element.exifOrientation) == element, "\(element)")
            #expect(abs(element.matrix.determinant) == 1 && (element.matrix.determinant < 0) == element.flipH)
            #expect(element.rotated(clockwise: true).rotated(clockwise: false) == element)
            #expect(element.rotated(clockwise: true).rotated(clockwise: true).rotated(clockwise: true).rotated(clockwise: true) == element)
            #expect(element.flippedHorizontally().flippedHorizontally() == element)
            #expect(element.flippedVertically().flippedVertically() == element)
            #expect(element.flippedHorizontally().flippedVertically() == element.rotated(clockwise: true).rotated(clockwise: true))
            for other in DihedralTransform.allCases {
                // Composition is the composition of the grid permutations.
                let grid = Array(0..<15)
                let first = element.apply(grid, width: 5, height: 3)
                let both = other.apply(first.pixels, width: first.width, height: first.height)
                #expect(element.followed(by: other).apply(grid, width: 5, height: 3).pixels == both.pixels, "\(element) then \(other)")
            }
        }
        for orientation in ExifOrientation.allCases {
            #expect(DihedralTransform(orientation).exifOrientation == orientation)
            #expect(DihedralTransform(orientation).swapsAxes == orientation.swapsAxes)
        }
        #expect(DihedralTransform.identity.rotated(clockwise: true) == DihedralTransform.turns(1))
        #expect(DihedralTransform.identity.rotated(clockwise: false) == DihedralTransform.turns(3))
        #expect(DihedralTransform.turns(-1) == DihedralTransform.turns(3) && DihedralTransform.turns(6) == DihedralTransform.turns(2))
        #expect(DihedralTransform.identity.flippedVertically() == DihedralTransform.turns(2, flipH: true), "a vertical flip in canonical form")
        #expect(DihedralTransform.turns(1).flippedVertically() == DihedralTransform.turns(3, flipH: true))
        let turnedSize = DihedralTransform.turns(1).outputSize(width: 5, height: 3)
        #expect(turnedSize.width == 3 && turnedSize.height == 5)
        // One clockwise quarter turn: the top-left of the output shows the bottom-left of the input.
        let turned = DihedralTransform.turns(1).sourcePixel(outputX: 0, outputY: 0, width: 5, height: 3)
        #expect(turned.x == 0 && turned.y == 2)
    }

    // MARK: Recipe element (encoder goldens)

    @Test("The app's encoder reproduces every S16 golden recipe byte for byte")
    func goldenBytes() throws {
        let file = try S16GoldenRecipes.load()
        #expect(file.asset == asset.description && file.recipes.count >= 13)
        let provider = RecipeProviderConfig.pinned(providerID: "apple.cirawfilter", decoderVersion: "9")
        for fixture in file.recipes {
            let crop = try fixture.crop.crop
            let recipe = DevelopRecipe(
                sourceAssetID: asset, providerConfig: provider, exposure: try ExposureValue(hundredths: fixture.exposureHundredths),
                basicTone: fixture.withTone ? (try BasicToneValues(contrast: 12, version: BasicToneValues.legacyVersion)) : .identity, graphVersion: 3, crop: crop
            )
            let text = String(decoding: try recipe.encoded(), as: UTF8.self)
            #expect(text == fixture.bytes, "\(fixture.name)")
            #expect(text.contains(fixture.operation), "\(fixture.name): the operation element")
            #expect(crop.isRenderIdentity == fixture.crop.renderIdentity, "\(fixture.name)")
            #expect(!crop.isIdentity && recipe.operationKinds.last == .crop && recipe.disallowedOperationKinds.isEmpty, "\(fixture.name)")
        }
    }

    @Test("Identity crop has no operation; crop is written after exposure and basicTone; values carry it")
    func operations() throws {
        let head = try baseline.encoded()
        #expect(try baseline.with(crop: .identity).encoded() == head, "the baseline bytes are unchanged")
        let crop = try CropValues(left: 100_000, top: 200_000, right: 900_000, bottom: 800_000, angleHundredths: 150)
        let tone = try BasicToneValues(contrast: 12)
        let recipe = baseline.with(crop: crop).with(basicTone: tone).with(exposure: .clamping(hundredths: 37)).upgradedToCurrentGraph()
        #expect(recipe.operationKinds == [.exposure, .basicTone, .crop])
        #expect(recipe.operations.last == .crop(CropOperationElement(crop)))
        #expect(recipe.with(crop: .identity).operationKinds == [.exposure, .basicTone])
        #expect(recipe.values.crop == crop)
        var values = recipe.values
        values.crop = crop.rotated(clockwise: true)
        #expect(recipe.with(values: values).crop.quarterTurns == 1 && recipe.with(values: values).exposure == recipe.exposure)
        // A graph-1 baseline cannot carry a crop: the recipe says so before the codec refuses it.
        #expect(baseline.with(crop: crop).disallowedOperationKinds == [.crop])
        #expect(GraphRegistry.entry(for: .crop).isAvailable)
    }

    // MARK: Patches, kinds, labels

    @Test("Geometry patches: one command kind, the step's label, the recipe after the patch, the intent bytes")
    func patches() throws {
        let crop = try CropValues(left: 21336, top: 21336, right: 978_664, bottom: 978_664, angleHundredths: 172, constrain: true)
        let recipe = baseline.upgradedToCurrentGraph()
        let patches: [(EditPatch, String)] = [
            (.setCrop(crop, .straighten), "Straighten"), (.setCrop(crop, .crop), "Crop"), (.setCrop(crop, .aspect), "Crop Aspect"),
            (.setCrop(crop, .constrain), "Constrain Crop"), (.rotateQuarter(1), "Rotate Right"), (.rotateQuarter(-1), "Rotate Left"),
            (.flip(.horizontal), "Flip Horizontal"), (.flip(.vertical), "Flip Vertical"), (.resetCrop, "Reset Crop"),
        ]
        for (patch, label) in patches {
            #expect(patch.commandKind == "edit.geometry" && patch.historyLabel == label)
            #expect(patch.autoToneAlgorithm == nil && !patch.setsUnavailableField(on: recipe))
        }
        #expect(EditCommandKind.geometry == "edit.geometry" && EditCommandKind.all.contains("edit.geometry"))
        #expect(EditCommandKind.developEdits.contains("edit.geometry"))
        #expect(EditPatch.setCrop(crop, .straighten).applied(to: recipe).crop == crop)
        let turned = EditPatch.rotateQuarter(1).applied(to: recipe.with(crop: crop))
        #expect(turned.crop == crop.rotated(clockwise: true) && turned.crop.left == crop.left, "a turn leaves the rectangle (in T) alone")
        #expect(EditPatch.rotateQuarter(-1).applied(to: turned).crop == crop)
        #expect(EditPatch.rotateQuarter(4).applied(to: recipe).crop.isIdentity)
        #expect(EditPatch.flip(.horizontal).applied(to: recipe).crop.dihedral == DihedralTransform.turns(0, flipH: true))
        #expect(EditPatch.flip(.vertical).applied(to: recipe).crop.dihedral == DihedralTransform.turns(2, flipH: true))
        // ADR-067: Reset Crop keeps the per-photo Constrain flag (here on).
        #expect(EditPatch.resetCrop.applied(to: turned).crop == CropValues.identity.with(constrain: true))
        #expect(EditPatch.resetCrop.applied(to: recipe.with(crop: crop.with(constrain: false))).crop.isIdentity)
        #expect(EditPatch.resetCrop.applied(to: turned.with(exposure: .clamping(hundredths: 50))).exposure.hundredths == 50, "only the crop resets")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func intent(_ patch: EditPatch) throws -> String { String(decoding: try encoder.encode(patch), as: UTF8.self) }
        #expect(try intent(.rotateQuarter(1)) == #"{"rotateQuarter":{"turns":1}}"#)
        #expect(try intent(.rotateQuarter(-1)) == #"{"rotateQuarter":{"turns":-1}}"#)
        #expect(try intent(.flip(.vertical)) == #"{"flip":{"axis":"vertical"}}"#)
        #expect(try intent(.resetCrop) == #"{"resetCrop":{}}"#)
        #expect(try intent(.setCrop(crop, .straighten)) == #"{"setCrop":{"crop":{"angle":1.72,"aspect":"original","bottom":0.978664,"constrain":true,"flipH":false,"left":0.021336,"quarterTurns":0,"right":0.978664,"top":0.021336},"step":"straighten"}}"#)
    }

    @Test("Steps are named from the values alone (launch recovery): turn, flip, straighten, aspect, constrain, reset, crop")
    func stepClassification() throws {
        let base = try CropValues(left: 100_000, top: 100_000, right: 900_000, bottom: 900_000, constrain: true)
        #expect(CropStep.classify(from: base, to: base.rotated(clockwise: true)) == .rotateRight)
        #expect(CropStep.classify(from: base, to: base.rotated(clockwise: false)) == .rotateLeft)
        #expect(CropStep.classify(from: base.rotated(clockwise: true), to: base.rotated(clockwise: true).flippedHorizontally()) == .flipHorizontal)
        #expect(CropStep.classify(from: base.rotated(clockwise: true), to: base.rotated(clockwise: true).flippedVertically()) == .flipVertical)
        #expect(CropStep.classify(from: base, to: base.rotated(clockwise: true).rotated(clockwise: true)) == .crop, "a half turn has no single name")
        #expect(CropStep.classify(from: base, to: base.with(angleHundredths: 150)) == .straighten)
        let refitted = base.with(angleHundredths: 150).with(rect: CropRect(left: 0.12, top: 0.12, right: 0.88, bottom: 0.88), roundingInward: true)
        #expect(CropStep.classify(from: base, to: refitted) == .straighten, "a straighten may refit the rectangle")
        #expect(CropStep.classify(from: base, to: base.with(aspect: .ratio(width: 1, height: 1))) == .aspect)
        #expect(CropStep.classify(from: base, to: base.with(constrain: false)) == .constrain)
        #expect(CropStep.classify(from: base, to: .identity) == .reset)
        #expect(CropStep.classify(from: base, to: base.cleared) == .reset, "Reset Crop keeps Constrain (ADR-067)")
        // ADR-067: a photo without a crop has Constrain OFF. Drawing a crop does not touch the flag …
        #expect(CropStep.classify(from: .identity, to: base.with(constrain: false)) == .crop)
        #expect(CropStep.classify(from: CropValues.identity.with(constrain: true), to: base) == .crop)
        // … and turning the flag on, with the refit of the rectangle that may come with it, is "Constrain Crop" (ADR-067 item 3).
        #expect(CropStep.classify(from: .identity, to: base) == .constrain)
        #expect(CropStep.classify(from: base, to: base.with(angleHundredths: 150).rotated(clockwise: true)) == .crop)
        #expect(Set(CropStep.allCases.map(\.label)).count == CropStep.allCases.count)

        let recipe = baseline.upgradedToCurrentGraph()
        #expect(HistoryLabels.gestureLabel(from: recipe, to: recipe.with(crop: base.with(constrain: false))) == "Crop")
        #expect(HistoryLabels.gestureLabel(from: recipe, to: recipe.with(crop: base)) == "Constrain Crop", "the flag turned on with its refit (ADR-067 item 3)")
        #expect(HistoryLabels.gestureLabel(from: recipe.with(crop: base), to: recipe.with(crop: base.with(angleHundredths: 150))) == "Straighten")
        #expect(HistoryLabels.gestureLabel(from: recipe.with(crop: base), to: recipe.with(crop: base.rotated(clockwise: true))) == "Rotate Right")
        #expect(HistoryLabels.gestureLabel(from: recipe.with(crop: base), to: recipe.with(exposure: .clamping(hundredths: 10))) == "Edit")
        #expect(HistoryLabels.undo(CropStep.straighten.label) == "Undo Straighten")
    }
}
