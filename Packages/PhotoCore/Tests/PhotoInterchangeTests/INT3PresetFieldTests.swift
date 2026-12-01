import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// INT-3: every Beta 1 operator in the preset field table: the import mappings (public rows → native
/// settings, structural and labelled unverified where the table says so), the export encoders and the
/// native round trip (our export → our import → recipe byte-equal) for every newly encodable setting.
/// No Lightroom run is involved (ADR-049.5); nothing here claims a Lightroom look.
@Suite("INT-3 preset field table: import mappings, export encoders, native round trip")
struct INT3PresetFieldTests {
    static let uuid = "0000000000000000000000000000E1A3"
    static let asset = try! AssetID(string: "1b2c3d4e-5f60-4718-8293-a4b5c6d7e8f9")

    /// A pinned graph-3 recipe with values in several operations, so untouched parameters are visible.
    static func base() throws -> DevelopRecipe {
        DevelopRecipe(
            sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "8"),
            exposure: .clamping(hundredths: -40), basicTone: try BasicToneValues(contrast: 3, blacks: -9),
            presence: try PresenceValues(saturation: 4), colorGrade: ColorGradeValues.identity.with(.range(.midtones, .hue), 120),
            grain: try GrainValues(amount: 5, size: 25, roughness: 50, seed: 77), graphVersion: DevelopRecipe.currentGraphVersion,
            sharpen: try SharpenValues(amount: 20)
        )
    }

    /// Sample values of one native field: its extremes and a middle value (the import accepts only 50
    /// for the three noise-reduction fields that have no provider control).
    static func samples(_ field: PresetField) throws -> [PresetSettingValue] {
        switch field.kind {
        case .integer(let range):
            if [PresetFieldTable.noisePath(.luminanceDetail), PresetFieldTable.noisePath(.colorDetail), PresetFieldTable.noisePath(.colorSmoothness)]
                .contains(field.path) { return [.integer(50)] }
            return [.integer(range.lowerBound), .integer((range.lowerBound + range.upperBound) / 2 + 1), .integer(range.upperBound)]
        case .knots:
            return [.knots(ToneCurveValues.identityKnots),
                    .knots([CurveKnot(x: 0, y: 12), CurveKnot(x: 64, y: 50), CurveKnot(x: 128, y: 133), CurveKnot(x: 200, y: 215), CurveKnot(x: 255, y: 247)])]
        case .splits:
            return [.splits([1, 50, 99]), .splits([20, 45, 80])]
        case .token(let tokens):
            return tokens.map(PresetSettingValue.token)
        case .whiteBalance:
            return [.whiteBalance(.asShot), .whiteBalance(try WhiteBalanceSetting(mode: .custom, temperature: 2000, tint: -150)),
                    .whiteBalance(try WhiteBalanceSetting(mode: .custom, temperature: 50000, tint: 150)),
                    .whiteBalance(try WhiteBalanceSetting(mode: .custom, temperature: 5300, tint: 0))]
        case .crop:
            return []
        }
    }

    /// ADR-096: this build's capabilities with its inert operations rendered too (Defringe as R1 renders it). The
    /// structural round trips run against it whatever the switch says; the inert state itself is checked in
    /// `S17dPresetFieldTests` against ``DevelopCapabilitySet/current``.
    static let structural = DevelopCapabilitySet(operations: DevelopCapabilitySet.current.operations + DevelopCapabilitySet.inert.operations,
                                                 matchedLookCameras: DevelopCapabilitySet.current.matchedLookCameras)

    /// Native delta → native document → read → Lightroom-format bytes → strict import → report.
    static func roundTrip(
        _ delta: PresetRecipeDelta, capabilities: DevelopCapabilitySet = structural
    ) throws -> (plan: XMPPresetWriter.Plan, bytes: [UInt8]?, report: PresetCompatibilityReport?) {
        let document = try NativePresetFields.document(of: delta, presetUUID: uuid, versionID: PresetVersionID())
        let reading = try NativePresetFields.read(document)
        #expect(reading.delta == delta && reading.unknownPaths.isEmpty, "the native document reads back as itself")
        let plan = XMPPresetWriter.plan(reading, capabilities: capabilities)
        guard !plan.fields.isEmpty else { return (plan, nil, nil) }
        let bytes = try XMPPresetWriter.serialize(name: "TV INT-3 Round Trip", group: "", uuid: uuid, fields: plan.fields)
        #expect(XMPPresetWriter.verify(bytes, name: "TV INT-3 Round Trip", group: "", uuid: uuid, fields: plan.fields))
        let report = PresetCompatibility.evaluate(try CRSClassifierCore.classify(bytes: bytes, context: .presetFile), capabilities: capabilities)
        return (plan, bytes, report)
    }

    // MARK: Native round trip

    @Test("Every exportable setting at its extremes: our export → our import gives the same settings, and the applied recipe is byte-equal")
    func everyFieldRoundTrips() throws {
        let base = try Self.base()
        var trips = 0
        for field in NativePresetFields.all where field.operation != PerspectiveValues.operationID {
            let table = try #require(PresetFieldTable.field(field.path))
            for value in try Self.samples(table) {
                let delta = PresetRecipeDelta(settings: [field.path: value])
                let trip = try Self.roundTrip(delta)
                #expect(trip.plan.omitted.isEmpty, "\(field.path) \(value): \(trip.plan.omitted.map(\.reason))")
                guard let report = trip.report else {
                    Issue.record("\(field.path) \(value) was not written")
                    continue
                }
                #expect(report.outcome == .fully, "\(field.path) \(value): \(report.reasons) \(report.omittedFields.map(\.name))")
                #expect(report.delta == delta, "\(field.path) \(value): imported \(report.delta.settings)")
                #expect(Set(report.appliedRowIDs) == Set(trip.plan.fields.map(\.rowID)), "\(field.path): the applied rows are the written rows")
                let fromNative = try delta.applied(to: base).encoded(), fromImport = try report.delta.applied(to: base).encoded()
                #expect(fromNative == fromImport, "\(field.path) \(value): recipe bytes differ")
                trips += 1
            }
        }
        #expect(trips > 200, "\(trips)")
    }

    @Test("A preset of every exportable setting at once round-trips as one file")
    func wholePresetRoundTrips() throws {
        var settings: [String: PresetSettingValue] = [:]
        for field in NativePresetFields.all where field.operation != PerspectiveValues.operationID {
            let table = try #require(PresetFieldTable.field(field.path))
            settings[field.path] = try Self.samples(table).last
        }
        let delta = PresetRecipeDelta(settings: settings)
        let trip = try Self.roundTrip(delta)
        let report = try #require(trip.report)
        #expect(trip.plan.omitted.isEmpty && report.outcome == .fully && report.delta == delta)
        let base = try Self.base()
        let fromNative = try delta.applied(to: base).encoded(), fromImport = try report.delta.applied(to: base).encoded()
        #expect(fromNative == fromImport)
    }

    @Test("Not written, with the reason: the Transform (E-PERSP), an Auto white balance, a value the import cannot read back (Color Detail 70)")
    func omissions() throws {
        let transform = try Self.roundTrip(PresetRecipeDelta(settings: [PresetFieldTable.perspectivePath(.vertical): .integer(12)]))
        #expect(transform.plan.fields.isEmpty && transform.plan.omitted.map(\.reason) == [PerspectiveXMPMapping.exportStatus])
        let auto = try Self.roundTrip(PresetRecipeDelta(settings: [
            PresetFieldTable.whiteBalancePath: .whiteBalance(try WhiteBalanceSetting(mode: .auto, temperature: 5000, tint: 0)),
        ]))
        #expect(auto.plan.omitted.map(\.reason) == [XMPPresetWriter.Phrase.notEncodable])
        let detail = try Self.roundTrip(PresetRecipeDelta(settings: [PresetFieldTable.noisePath(.colorDetail): .integer(70)]))
        #expect(detail.plan.omitted.map(\.reason) == [XMPPresetWriter.Phrase.notEncodable], "never written as a value our own import refuses")
    }

    @Test("g-04: a native preset of every operator family equals the independent golden bytes and imports as the same settings")
    func goldenNativeExport() throws {
        let delta = PresetRecipeDelta(settings: [
            PresetFieldTable.whiteBalancePath: .whiteBalance(try WhiteBalanceSetting(mode: .custom, temperature: 5600, tint: 8)),
            PresetFieldTable.exposurePath: .integer(-15), PresetFieldTable.tonePath(.contrast): .integer(12),
            PresetFieldTable.detailBandPath(.clarity): .integer(7), PresetFieldTable.presencePath(.vibrance): .integer(9),
            PresetFieldTable.mixerModePath: .token("grayscale"), PresetFieldTable.mixerPath(.gray, .yellow): .integer(4),
            PresetFieldTable.curvePath(.master): .knots([CurveKnot(x: 0, y: 6), CurveKnot(x: 70, y: 64), CurveKnot(x: 190, y: 198), CurveKnot(x: 255, y: 250)]),
            PresetFieldTable.splitsPath: .splits([20, 50, 80]), PresetFieldTable.parametricPath(.shadows): .integer(5),
            PresetFieldTable.gradePath(.range(.shadows, .hue)): .integer(220), PresetFieldTable.gradePath(.balance): .integer(-10),
            PresetFieldTable.gradePath(.blending): .integer(60), PresetFieldTable.sharpenPath(.amount): .integer(40),
            PresetFieldTable.sharpenPath(.radius): .integer(12), PresetFieldTable.noisePath(.color): .integer(30),
            PresetFieldTable.noisePath(.luminanceDetail): .integer(50), PresetFieldTable.vignettePath(.amount): .integer(-12),
            PresetFieldTable.vignetteStylePath: .token(VignetteStyle.highlightPriority.rawValue), PresetFieldTable.grainPath(.amount): .integer(15),
        ])
        let reading = try NativePresetFields.read(try NativePresetFields.document(of: delta, presetUUID: Self.uuid, versionID: PresetVersionID()))
        let plan = XMPPresetWriter.plan(reading)
        #expect(plan.omitted.isEmpty)
        let bytes = try XMPPresetWriter.serialize(name: "TV INT-3 Native Export", group: "TV Export Group", uuid: Self.uuid, fields: plan.fields)
        let golden = try Vectors.bytes("export-golden/g-04-int3-native-export.xmp")
        #expect(bytes == golden)
        let report = PresetCompatibility.evaluate(try CRSClassifierCore.classify(bytes: bytes, context: .presetFile))
        #expect(report.outcome == .fully && report.delta == delta)
    }

    // MARK: Import mappings

    @Test("tv-21: every Beta 1 mapping lands in its recipe field (Lightroom numbers; hue 360 is 0; radius in tenths; splits together)")
    func everyMappingVector() throws {
        let report = try Vectors.report(try Vectors.bytes("presets/tv-21-int3-every-mapping.xmp"))
        #expect(report.outcome == .fully && report.canApplyFully)
        let after = report.delta.seeded(4242).applied(to: try Self.base())
        let whiteBalance = try WhiteBalanceSetting(mode: .custom, temperature: 5600, tint: 8)
        let tone = try BasicToneValues(contrast: 12, highlights: -30, shadows: 20, whites: 4, blacks: -6)
        let band = try DetailBandValues(texture: 5, clarity: 7)
        let presence = try PresenceValues(saturation: -2, vibrance: 9)
        let parametric = try ParametricCurveValues(shadows: 5, darks: -3, lights: 2, highlights: -4, splits: [20, 50, 80])
        let sharpen = try SharpenValues(amount: 40, radiusTenths: 12, detail: 30, masking: 10)
        let noise = try NoiseReductionValues(luminance: 10, luminanceDetail: 50, luminanceContrast: 5, color: 30)
        let vignette = try VignetteValues(amount: -12, midpoint: 40, roundness: 10, feather: 60, highlights: 20)
        #expect(after.whiteBalance == whiteBalance)
        #expect(after.exposure.hundredths == -15)
        #expect(after.basicTone == tone)
        #expect(after.detailBand == band)
        #expect(after.presence == presence)
        #expect(after.toneCurve.parametric == parametric)
        #expect(after.toneCurve.master == [CurveKnot(x: 0, y: 6), CurveKnot(x: 70, y: 64), CurveKnot(x: 190, y: 198), CurveKnot(x: 255, y: 250)])
        #expect(after.toneCurve.green == ToneCurveValues.identityKnots)
        #expect(after.colorMixer.mode == .color && after.colorMixer[.hue, .red] == -3 && after.colorMixer[.hue, .magenta] == 6)
        #expect(after.colorMixer[.saturation, .green] == -12 && after.colorMixer[.luminance, .orange] == 5 && after.colorMixer[.gray, .yellow] == 4)
        #expect(after.colorGrade[.range(.shadows, .hue)] == 0, "SplitToningShadowHue 360 is the same angle as 0")
        #expect(after.colorGrade[.range(.shadows, .saturation)] == 8 && after.colorGrade[.balance] == -10 && after.colorGrade[.blending] == 60)
        #expect(after.colorGrade[.range(.midtones, .hue)] == 30 && after.colorGrade[.range(.global, .hue)] == 200)
        #expect(after.sharpen == sharpen)
        #expect(after.noiseReduction == noise)
        #expect(after.postCropVignette == vignette)
        #expect(after.grain.amount == 15 && after.grain.size == 30 && after.grain.roughness == 55 && after.grain.seed == 77, "an existing seed is kept")
        #expect(after.perspective == .identity && after.crop == .identity, "PerspectiveVertical 0 sets 0 on an identity base; the preset has no crop")
        // Unverified mappings are labelled (ADR-049.5), applied or not.
        let unverified = Set(report.fields.filter(\.unverifiedMapping).map(\.name))
        #expect(unverified.isSuperset(of: ["SplitToningBalance", "Sharpness", "LuminanceSmoothing", "PostCropVignetteMidpoint"]))
        #expect(!unverified.contains("Contrast2012") && !unverified.contains("Temperature"))
    }

    @Test("tv-22: values with no counterpart are listed with their reason and never applied")
    func noCounterpartVector() throws {
        let report = try Vectors.report(try Vectors.bytes("presets/tv-22-int3-no-counterpart.xmp"))
        func line(_ name: String) -> PresetFieldReport? { report.fields.first { $0.name == name } }
        #expect(report.outcome == .partial && report.canApplySupportedOnly)
        #expect(line("WhiteBalance")?.outcome == .unsupported && line("Temperature")?.outcome == .inert)
        // ADR-130: Dehaze applies (approximate — not matching Lightroom).
        #expect(line("Dehaze")?.outcome == .supported && line("Dehaze")?.reason == DehazeStatus.importedNote && line("AutoTone")?.outcome == .deferred)
        #expect(line("ParametricShadowSplit")?.outcome == .unsupported)
        #expect(line("PostCropVignetteStyle")?.reason == VignetteValues.unsupportedStyleDiagnostic)
        #expect(line("ColorNoiseReductionDetail")?.outcome == .unsupported && line("ColorNoiseReductionSmoothness")?.outcome == .supported)
        #expect(report.delta.settings.keys.sorted() == [PresetFieldTable.exposurePath, PresetFieldTable.noisePath(.colorSmoothness),
                                                       PresetFieldTable.vignettePath(.amount), PresetFieldTable.dehazePath].sorted())
        #expect(report.delta.settings[PresetFieldTable.dehazePath] == .integer(15))
        #expect(report.omittedFields.count == 5, "ADR-130: Dehaze is no longer omitted")
    }

    @Test("tv-23/tv-24: the manual Transform and a crop are applied (unverified); Upright makes the Transform unsupported")
    func geometryVectors() throws {
        let geometry = try Vectors.report(try Vectors.bytes("presets/tv-23-int3-transform-crop.xmp"))
        #expect(geometry.outcome == .fully)
        let everyMappingUnverified = geometry.fields.filter { $0.outcome == .supported && $0.name != "PerspectiveScale" }.allSatisfy { $0.unverifiedMapping }
        #expect(everyMappingUnverified, "every Transform and crop mapping is unverified")
        let scale = try #require(geometry.fields.first { $0.name == "PerspectiveScale" })
        #expect(scale.outcome == .supported && !scale.unverifiedMapping, "Scale 100 is applied, and maps exactly (EF finding 5)")
        let after = geometry.delta.applied(to: try Self.base())
        let perspective = try PerspectiveValues(vertical: 12, rotateTenths: 13, xTenths: -25)
        #expect(after.perspective == perspective)
        #expect(after.crop.left == 100_000 && after.crop.top == 50_000 && after.crop.right == 900_000 && after.crop.bottom == 950_000)
        #expect(after.crop.angleHundredths == 250 && after.crop.aspect == .free && after.crop.constrain)
        let rotate = try #require(geometry.fields.first { $0.name == "PerspectiveRotate" })
        #expect(rotate.reason.contains("rounded"), "\(rotate.reason)")

        let upright = try Vectors.report(try Vectors.bytes("presets/tv-24-int3-upright.xmp"))
        #expect(upright.outcome == .partial && upright.delta.settings.keys.sorted() == [PresetFieldTable.exposurePath])
        #expect(upright.fields.first { $0.name == "PerspectiveVertical" }?.reason == PerspectiveXMPMapping.uprightNote)
    }

    // MARK: ADR-115 area review EF finding 5: explicit Transform zeros are applied

    /// The seven Transform fields as a preset with Transform checked writes them.
    static func transformFields(vertical: String = "0", horizontal: String = "0", rotate: String = "0", scale: String = "100",
                                aspect: String = "0", x: String = "0", y: String = "0") -> [(String, String)] {
        [("PerspectiveVertical", vertical), ("PerspectiveHorizontal", horizontal), ("PerspectiveRotate", rotate), ("PerspectiveScale", scale),
         ("PerspectiveAspect", aspect), ("PerspectiveX", x), ("PerspectiveY", y)]
    }

    @Test("A preset's Transform 0s and Scale 100 are applied onto a transformed photo, as Lightroom sets them (EF finding 5)")
    func transformZerosAreApplied() throws {
        let transformed = try Self.base().with(perspective: try PerspectiveValues(horizontal: 15, rotateTenths: 20, scale: 90, yTenths: -30))
        // The reviewer's case: Vertical 12 and an explicit Horizontal 0.
        let partial = try Vectors.report(Vectors.preset([("PerspectiveVertical", "12"), ("PerspectiveHorizontal", "0")]))
        #expect(partial.outcome == .fully && partial.counts.inert == 0)
        let afterPartial = partial.delta.applied(to: transformed)
        #expect(afterPartial.perspective.vertical == 12 && afterPartial.perspective.horizontal == 0, "Horizontal 0 is set, not skipped")
        #expect(afterPartial.perspective.rotateTenths == 20 && afterPartial.perspective.scale == 90, "fields the preset does not state are untouched")
        let horizontal = try #require(partial.fields.first { $0.name == "PerspectiveHorizontal" })
        #expect(horizontal.outcome == .supported && !horizontal.unverifiedMapping && horizontal.reason == PresetApplyPlan.Phrase.perspectiveNeutral)

        // Transform checked: all seven fields, most of them neutral.
        let checked = try Vectors.report(Vectors.preset(Self.transformFields(vertical: "+12")))
        #expect(checked.outcome == .fully && checked.appliedRowIDs.count == 7)
        let afterChecked = checked.delta.applied(to: transformed)
        #expect(afterChecked.perspective == (try PerspectiveValues(vertical: 12)), "every other Transform field returns to its default")

        // A "reset Transform" preset is a develop setting, not "no develop setting".
        let reset = try Vectors.report(Vectors.preset(Self.transformFields()))
        #expect(reset.outcome == .fully && !reset.reasons.contains(PresetCompatibility.Phrase.noSettings) && reset.counts.supported == 7)
        #expect(reset.delta.applied(to: transformed).perspective == .identity)
        // Every other operation of the photo is untouched.
        let afterReset = reset.delta.applied(to: transformed)
        #expect(afterReset.exposure == transformed.exposure && afterReset.grain == transformed.grain && afterReset.crop == transformed.crop)
    }

    @Test("A preset's Transform onto a version-1 Transform never takes version 1's meaning (EF finding 11)")
    func presetTransformOntoVersion1() throws {
        let legacy = try PerspectiveValues(horizontal: 15, rotateTenths: 20, version: 1)
        let photo = try Self.base().with(perspective: legacy)
        let checked = try Vectors.report(Vectors.preset(Self.transformFields(vertical: "+12", rotate: "1.5")))
        let after = checked.delta.applied(to: photo).perspective
        #expect(after == (try PerspectiveValues(vertical: 12, rotateTenths: 15)) && after.version == PerspectiveValues.algorithmVersion,
                "Lightroom's numbers are version 2's; the version-1 Rotate is not reinterpreted")
    }

    @Test("tv-25: Camera Monochrome is substituted by the Black & White treatment")
    func monochromeVector() throws {
        let report = try Vectors.report(try Vectors.bytes("presets/tv-25-int3-camera-monochrome.xmp"))
        #expect(report.outcome == .fullyWithSubstitutions && report.canApplyFully)
        #expect(report.delta.settings[PresetFieldTable.mixerModePath] == .token(MixerMode.grayscale.rawValue))
        let after = report.delta.applied(to: try Self.base())
        #expect(after.colorMixer.mode == .grayscale)
    }

    @Test("Per destination: Luminance noise reduction other than 0 is unsupported on a decoder that cannot apply it, and on a rendered file")
    func luminanceDecoderRule() throws {
        let bytes = Vectors.preset([("LuminanceSmoothing", "10"), ("ColorNoiseReduction", "30")])
        let decoder8 = try Vectors.report(bytes, destination: PresetDestination(cameraModel: "Canon EOS R7", renderingDecoder: "8"))
        #expect(decoder8.outcome == .fully)
        let decoder9 = try Vectors.report(bytes, destination: PresetDestination(cameraModel: "Canon EOS R10", renderingDecoder: "9"))
        #expect(decoder9.outcome == .partial && decoder9.fields.first { $0.name == "LuminanceSmoothing" }?.outcome == .unsupported)
        #expect(decoder9.delta.settings.keys.sorted() == [PresetFieldTable.noisePath(.color)])
        let zero = try Vectors.report(Vectors.preset([("LuminanceSmoothing", "0")]), destination: PresetDestination(cameraModel: nil, renderingDecoder: "9"))
        #expect(zero.outcome == .fully, "0 is the default: it changes nothing a decoder does")
        let rendered = try Vectors.report(bytes, destination: PresetDestination(cameraModel: nil, isRenderedFile: true))
        #expect(rendered.counts.unsupported == 2 && rendered.delta.isEmpty)
        // Without a destination (the stored classification) nothing per photo is decided.
        let stored = try Vectors.report(bytes)
        #expect(stored.outcome == .fully)
    }

    @Test("Every converter's target accepts the converted value; a row of an operation that is not rendered is never converted")
    func converterTargets() throws {
        for entry in XMPFieldMap.entries {
            // ADR-096: an inert operation (Defringe until R1) keeps its converters; its fields are still never applied.
            let rendered = DevelopCapabilitySet.current.renders(entry.operation, version: entry.version)
                || DevelopCapabilitySet.inert.renders(entry.operation, version: entry.version)
            #expect(PresetApplyPlan.hasConverter(rowID: entry.rowID) == rendered, "\(entry.rowID) \(entry.operation)")
            if rendered {
                for path in [PresetApplyPlan.integerRows[entry.rowID]].compactMap({ $0 }) {
                    #expect(PresetFieldTable.field(path)?.operation == entry.operation, "\(entry.rowID) → \(path)")
                }
            }
        }
        // Every storable field has export rows of its own operation (or is the Transform, which is never written).
        for field in NativePresetFields.all {
            #expect(!PresetApplyPlan.exportRows(for: field.path).isEmpty, "\(field.path)")
        }
    }
}
