import Foundation
@_spi(Testing) @testable import PhotoDomain
import Testing

/// INT-3: Copy / Paste / Sync rows of every Beta 1 operator (S20 brief section 2.1, ADR-051 item 5)
/// and the native preset field table (S22a/S22c) that shares the registry's field paths.
@Suite("INT-3 settings rows and preset fields of every Beta 1 operator")
struct INT3SettingsRegistryTests {
    static let asset = AssetID()
    static let pinned8 = RecipeProviderConfig.pinned(providerID: "apple.cirawfilter", decoderVersion: "8")
    /// The profile assignment of Lens Profile Corrections: metadata, never a preset setting (ADR-031 item 5).
    static let lensAssignmentPath = SettingsFieldPath(operationID: LensProfileValues.operationID, paramKey: "profile")

    /// A Lensfun-style assignment with distortion and vignetting terms (no profile TCA: Remove
    /// Chromatic Aberration is the lateral-CA source of these recipes).
    static func lensProfile(
        key: String, selection: LensSelection, enabled: Bool, scales: LensComponentScales, fNumber: Double, k1: Double
    ) throws -> LensProfileValues {
        let reference = try LensProfileReference(calibAspect: 1.5, calibCrop: 1.6, key: key, mountRelation: .native, name: key,
                                                 source: .lensfun, sourceVersion: String(repeating: "0", count: 40))
        let resolution = try LensProfileResolution(distortion: .poly3(k1: k1), tca: nil, vignetting: .pa(k1: -0.2, k2: 0.05, k3: 0), flags: [],
                                                   imageCrop: 1.613, orientation: .up, realFocal: 50)
        let shot = try LensShotParameters(focalMM: 50, focalSource: .exif, fNumber: fNumber, apertureSource: .exif)
        return try LensProfileValues(enabled: enabled, profile: reference, resolved: resolution, scales: scales, selection: selection, shot: shot)
    }

    /// The source's lens was chosen by hand (Assign Lens…), so its assignment is copied (S17b rule).
    static func sourceLensProfile(_ selection: LensSelection? = nil) throws -> LensProfileValues {
        try lensProfile(key: "Synthetic|Synthetic 75mm", selection: selection ?? LensSelection(mode: .manual), enabled: true,
                        scales: try LensComponentScales(distortion: 120, tca: 80, vignetting: 60), fNumber: 1.2, k1: -0.01)
    }

    /// A source with a non-default value in every operation.
    static func source() throws -> DevelopRecipe {
        DevelopRecipe(
            sourceAssetID: AssetID(), providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
            exposure: .clamping(hundredths: 37), basicTone: try BasicToneValues(contrast: 10, highlights: -20, shadows: 30, whites: 5, blacks: -5),
            presence: try PresenceValues(saturation: 5, vibrance: 15),
            colorMixer: try ColorMixerValues(mode: .grayscale, hue: [1, 2, 3, 4, 5, 6, 7, 8], saturation: [-1, 0, 0, 0, 0, 0, 0, 9],
                                             luminance: [0, 0, 10, 0, 0, 0, 0, 0], gray: [5, -5, 0, 0, 0, 10, 0, 0]),
            toneCurve: try ToneCurveValues(master: [CurveKnot(x: 0, y: 10), CurveKnot(x: 128, y: 140), CurveKnot(x: 255, y: 245)],
                                           blue: [CurveKnot(x: 0, y: 0), CurveKnot(x: 255, y: 230)],
                                           parametric: try ParametricCurveValues(shadows: 10, darks: -5, splits: [20, 50, 80])),
            colorGrade: try ColorGradeValues(shadows: try GradeRangeValues(hue: 220, saturation: 10, luminance: -5),
                                             global: try GradeRangeValues(hue: 30, saturation: 4), balance: -15, blending: 70),
            postCropVignette: try VignetteValues(amount: -20, midpoint: 40, roundness: 10, feather: 60, highlights: 15),
            grain: try GrainValues(amount: 20, size: 30, roughness: 40, seed: 111), graphVersion: DevelopRecipe.currentGraphVersion,
            whiteBalance: try WhiteBalanceSetting(mode: .custom, temperature: 5600, tint: 8),
            noiseReduction: try NoiseReductionValues(luminance: 20, luminanceContrast: 10, color: 40),
            sharpen: try SharpenValues(amount: 50, radiusTenths: 12, detail: 30, masking: 15), detailBand: try DetailBandValues(texture: 10, clarity: 20),
            crop: try CropValues(left: 100_000, top: 50_000, right: 900_000, bottom: 950_000, angleHundredths: 150, aspect: .free),
            perspective: try PerspectiveValues(vertical: 10, rotateTenths: -5),
            lensProfile: try sourceLensProfile(),
            lensManual: try LensManualValues(distortion: 12, vignettingAmount: -30, vignettingMidpoint: 35),
            caAuto: CAAutoValues(enabled: true),
            // Batch B1-J: S18a's look (the Profile row) and S17d's Defringe row.
            cameraLook: CameraLookValues(look: try CameraLookReference(id: "test.synthetic.a", version: 1,
                                                                       sha256: SHA256Digest(bytes: [UInt8](repeating: 0x5E, count: 32)))),
            defringe: DefringeValues.identity.with(.purpleAmount, 5).with(.purpleHueLo, 25),
            // ADR-130: the Dehaze row.
            dehaze: try DehazeValues(amount: 12)
        )
    }

    /// A destination whose every operation differs from the source's.
    static func destination(_ provider: RecipeProviderConfig = pinned8) throws -> DevelopRecipe {
        DevelopRecipe(
            sourceAssetID: asset, providerConfig: provider, exposure: .clamping(hundredths: -80),
            basicTone: try BasicToneValues(contrast: -3), presence: try PresenceValues(vibrance: -7),
            colorMixer: try ColorMixerValues(hue: [0, 0, 0, -9, 0, 0, 0, 0]),
            toneCurve: try ToneCurveValues(red: [CurveKnot(x: 0, y: 5), CurveKnot(x: 255, y: 255)]),
            colorGrade: try ColorGradeValues(midtones: try GradeRangeValues(hue: 90, saturation: 6)),
            postCropVignette: try VignetteValues(amount: 15), grain: try GrainValues(amount: 8, size: 25, roughness: 50, seed: 222),
            graphVersion: DevelopRecipe.currentGraphVersion, noiseReduction: try NoiseReductionValues(color: 10),
            sharpen: try SharpenValues(amount: 5), detailBand: try DetailBandValues(clarity: -4),
            crop: try CropValues(left: 10_000, right: 990_000, angleHundredths: -40, constrain: false),
            perspective: try PerspectiveValues(horizontal: -6),
            // The photo's own exact (Auto) match, with its own Remove Chromatic Aberration estimate.
            lensProfile: try lensProfile(key: "Synthetic|Synthetic 50mm", selection: .auto, enabled: false,
                                         scales: try LensComponentScales(distortion: 90, tca: 100, vignetting: 110), fNumber: 2.8, k1: 0.02),
            lensManual: try LensManualValues(distortion: -8, vignettingAmount: 15, vignettingMidpoint: 60),
            caAuto: CAAutoValues(enabled: false, resolved: try CAAutoResolution(status: .estimated, c1R: 0.0003, c3R: 0.0001, c1B: -0.0002, c3B: -0.0001)),
            // Apple native (identity cameraLook) and a green Defringe.
            defringe: DefringeValues.identity.with(.greenAmount, 3),
            dehaze: try DehazeValues(amount: -6)
        )
    }

    static func merged(_ outcome: MergeOutcome) -> (DevelopRecipe, [SettingsItemNote])? {
        if case .merged(let recipe, let notes) = outcome { return (recipe, notes) }
        return nil
    }

    // MARK: Copy / Paste / Sync, row by row and group by group

    @Test("Each row copies exactly its own fields: every other registered field keeps the destination's value")
    func eachRowAssignsItsFields() throws {
        let registry = SettingsRegistry.current
        let source = try Self.source(), destination = try Self.destination()
        let sourceValues = registry.values(of: source), destinationValues = registry.values(of: destination)
        #expect(registry.items.count == (DefringeAvailability.isEnabled ? 29 : 28),
                "ADR-071.1's 22 rows, batch B1-H's four lens rows, S18b's Profile row (C18-18), ADR-130's Dehaze row and S17d's Defringe row (batch B1-J; ADR-096: not while Defringe is inert)")
        for item in registry.items {
            let result = try #require(Self.merged(SettingsMerge.merge(destination: destination, source: source, items: [item.id])), "\(item.id)")
            #expect(result.1.isEmpty, "\(item.id): \(result.1)")
            let values = registry.values(of: result.0)
            let own = Set(item.fields.map(\.path))
            for (path, value) in values {
                #expect(value == (own.contains(path) ? sourceValues[path] : destinationValues[path]), "\(item.id) → \(path)")
            }
            #expect(result.0.sourceAssetID == destination.sourceAssetID && result.0.providerConfig == destination.providerConfig)
            #expect(result.0.acceptedArtifacts == destination.acceptedArtifacts)
        }
    }

    @Test("A group's checkbox copies all of its rows, and only them")
    func eachGroupAssignsItsRows() throws {
        let registry = SettingsRegistry.current
        let source = try Self.source(), destination = try Self.destination()
        let sourceValues = registry.values(of: source), destinationValues = registry.values(of: destination)
        for group in registry.groups where !group.items.isEmpty {
            let ids = Set(group.items.map(\.id))
            let result = try #require(Self.merged(SettingsMerge.merge(destination: destination, source: source, items: ids)), "\(group.id)")
            let own = Set(group.items.flatMap(\.fields).map(\.path))
            for (path, value) in registry.values(of: result.0) {
                #expect(value == (own.contains(path) ? sourceValues[path] : destinationValues[path]), "\(group.id) → \(path)")
            }
        }
        // Sync with the default checklist copies everything but the crop.
        let all = try #require(Self.merged(SettingsMerge.merge(destination: destination, source: source, items: registry.defaultItemIDs)))
        #expect(all.0.crop == destination.crop && all.0.basicTone == source.basicTone && all.0.colorGrade == source.colorGrade)
        #expect(all.0.whiteBalance == source.whiteBalance && all.0.perspective == source.perspective)
    }

    @Test("Absolute assignment: an untouched source resets every checked row; Reset (baseline source) does the same")
    func identitySourceResets() throws {
        let registry = SettingsRegistry.current
        let destination = try Self.destination()
        let baseline = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .zero)
        let result = try #require(Self.merged(SettingsMerge.merge(destination: destination, source: baseline, items: registry.allItemIDs)))
        let identityValues = registry.values(of: baseline)
        for (path, value) in registry.values(of: result.0) {
            #expect(value == identityValues[path], "\(path)")
        }
        #expect(result.0.whiteBalance == .asShot && result.0.crop == .identity && result.0.perspective == .identity)
        #expect(result.0.grain.seed == 222 && result.0.grain.isRenderIdentity, "grain keeps the photo's seed at its defaults (S15 rule)")
        #expect(result.0.graphVersion == DevelopRecipe.currentGraphVersion)
    }

    @Test("Equal values are 'unchanged': no revision")
    func unchangedWhenEqual() throws {
        let source = try Self.source()
        var destination = try Self.destination()
        destination = destination.with(basicTone: source.basicTone).with(colorMixer: source.colorMixer)
        #expect(SettingsMerge.merge(destination: destination, source: source, items: [.tone(.contrast), .colorAdjustments, .treatment])
            == .unchanged(notApplied: []))
    }

    @Test("Lens rows: a hand-chosen assignment is copied and re-resolved; an Auto source leaves the photo's own; the CA estimate stays per photo")
    func lensAssignmentRule() throws {
        let source = try Self.source(), destination = try Self.destination()
        let manual = try #require(Self.merged(SettingsMerge.merge(destination: destination, source: source, items: [.lensProfileCorrections])))
        #expect(manual.0.lensProfile == source.lensProfile)
        #expect(LensSettingsRows.needsResolution(source: source, merged: manual.0), "a copied assignment is re-resolved for the destination")
        // An Auto source: the switch and the amounts are copied, the destination keeps its own exact match.
        let autoSource = source.with(lensProfile: try Self.sourceLensProfile(.auto))
        let auto = try #require(Self.merged(SettingsMerge.merge(destination: destination, source: autoSource, items: [.lensProfileCorrections])))
        #expect(auto.0.lensProfile.enabled && auto.0.lensProfile.scales == autoSource.lensProfile.scales)
        #expect(auto.0.lensProfile.profile == destination.lensProfile.profile && auto.0.lensProfile.resolved == destination.lensProfile.resolved)
        #expect(auto.0.lensProfile.selection == destination.lensProfile.selection && auto.0.lensProfile.shot == destination.lensProfile.shot)
        #expect(!LensSettingsRows.needsResolution(source: autoSource, merged: auto.0))
        // Remove Chromatic Aberration copies the switch; the destination keeps its own estimate.
        let ca = try #require(Self.merged(SettingsMerge.merge(destination: destination, source: source, items: [.lensChromaticAberration])))
        #expect(ca.0.caAuto.enabled && ca.0.caAuto.resolved == destination.caAuto.resolved)
        // A rendered destination notes the profile row (the camera may have corrected the file already).
        let rendered = try Self.destination(.rendered())
        #expect(SettingsMerge.merge(destination: rendered, source: source, items: [.lensProfileCorrections]) == .skipped(.notApplicable))
    }

    // MARK: Applicability

    @Test("White Balance and Noise Reduction are RAW-only: a rendered destination notes them and takes every other row")
    func rawOnlyRows() throws {
        let source = try Self.source()
        let destination = try Self.destination(.rendered())
        let items: Set<SettingsItemID> = [.whiteBalance, .noiseLuminance, .noiseColor, .tone(.contrast)]
        let result = try #require(Self.merged(SettingsMerge.merge(destination: destination, source: source, items: items)))
        #expect(Set(result.1) == [SettingsItemNote(item: .whiteBalance, reason: "rawOnly"), SettingsItemNote(item: .noiseLuminance, reason: "rawOnly"),
                                  SettingsItemNote(item: .noiseColor, reason: "rawOnly")])
        #expect(result.0.whiteBalance == .asShot && result.0.noiseReduction == destination.noiseReduction)
        #expect(result.0.basicTone.contrast == 10)
        #expect(SettingsMerge.merge(destination: destination, source: source, items: [.whiteBalance]) == .skipped(.notApplicable))
    }

    @Test("Luminance noise reduction is not copied onto a photo whose pinned decoder cannot apply it (ADR-060 item 2)")
    func luminanceDecoderRule() throws {
        let source = try Self.source()
        let decoder9 = try Self.destination(.pinned(providerID: "apple.cirawfilter", decoderVersion: "9"))
        #expect(SettingsMerge.merge(destination: decoder9, source: source, items: [.noiseLuminance]) == .skipped(.notApplicable))
        let decoder8 = try Self.destination()
        let applied = try #require(Self.merged(SettingsMerge.merge(destination: decoder8, source: source, items: [.noiseLuminance])))
        #expect(applied.0.noiseReduction.luminance == 20 && applied.0.noiseReduction.luminanceContrast == 10)
        // A source at the default 0 changes nothing a decoder does: allowed everywhere.
        let quiet = source.with(noiseReduction: try NoiseReductionValues(luminanceContrast: 10))
        let onNine = try #require(Self.merged(SettingsMerge.merge(destination: decoder9, source: quiet, items: [.noiseLuminance])))
        #expect(onNine.0.noiseReduction.luminanceContrast == 10 && onNine.1.isEmpty)
    }

    // MARK: Grain seed, geometry, graph version

    @Test("Grain copied onto a photo without grain is a new v4 operation with the fixed seed (ADR-103); a photo with grain keeps its seed and version")
    func grainSeed() throws {
        let source = try Self.source()
        let plain = try Self.destination().with(grain: .identity)
        let seeded = try #require(Self.merged(SettingsMerge.merge(destination: plain, source: source, items: [.grain], destinationGrainSeed: 999)))
        let expected = try GrainValues(amount: 20, size: 30, roughness: 40, seed: 999)
        #expect(seeded.0.grain == expected)
        #expect(seeded.0.grain.version == GrainValues.algorithmVersion, "a new operation is grain v4 (ADR-144: the current version)")
        let unknown = try #require(Self.merged(SettingsMerge.merge(destination: plain, source: source, items: [.grain])))
        #expect(unknown.0.grain.seed == GrainSeed.lightroomLike && unknown.0.grain.version == GrainValues.algorithmVersion,
                "a caller that does not know the variant: the fixed seed (ADR-103), never the source's")
        let withGrain = try #require(Self.merged(SettingsMerge.merge(destination: try Self.destination(), source: source, items: [.grain],
                                                                     destinationGrainSeed: 999)))
        #expect(withGrain.0.grain.seed == 222 && withGrain.0.grain.amount == 20)
        let legacyDestination = try Self.destination().with(grain: try GrainValues(amount: 8, size: 25, roughness: 50, seed: 222, version: 1))
        let legacy = try #require(Self.merged(SettingsMerge.merge(destination: legacyDestination, source: source, items: [.grain],
                                                                  destinationGrainSeed: 999)))
        #expect(legacy.0.grain.version == 1 && legacy.0.grain.seed == 222 && legacy.0.grain.amount == 20, "a version-1 destination keeps its version and seed")
        // EF finding 11: grain's numbers mean the same in v1 and v4 (Lightroom's numbers), so keeping the destination's
        // version is an edit at its own process (ADR-103.1), not a reinterpretation; the whole value says so.
        #expect(legacy.0.grain == (try GrainValues(amount: 20, size: 30, roughness: 40, seed: 222, version: 1)))
        #expect(GrainSeed.newOperation(for: VariantID()) == GrainSeed.newOperation(for: VariantID()), "ADR-103: one seed for every photo")
    }

    @Test("ADR-144 (the policy comment of SettingsGroups+Operators): presence v1/v2 and basicTone v1/v2 keep the destination's version, as grain v1/v4/v5")
    func processBump2KeepsDestinationVersion() throws {
        try ProcessBump2.$testOverride.withValue(true) {
            // Numbers keep their meaning across versions (Lightroom's numbers in both): field by field at the destination's version.
            let source = try Self.source().with(presence: try PresenceValues(saturation: 5, vibrance: 15, version: 2))
                .with(basicTone: try BasicToneValues(contrast: 10, highlights: -20, shadows: 30, whites: 5, blacks: -5, version: 2))
                .with(grain: try GrainValues(amount: 20, size: 30, roughness: 40, seed: GrainSeed.lightroomLike, version: 5))
            let items = Set<SettingsItemID>([.saturation, .vibrance, .grain] + ToneField.allCases.map { SettingsItemID.tone($0) })
            let legacy = try Self.destination().with(presence: try PresenceValues(vibrance: -7, version: 1))
                .with(basicTone: try BasicToneValues(contrast: -3, version: 1))
                .with(grain: try GrainValues(amount: 8, size: 25, roughness: 50, seed: 222, version: 4))
            let kept = try #require(Self.merged(SettingsMerge.merge(destination: legacy, source: source, items: items, destinationGrainSeed: 999)))
            #expect(kept.0.presence == (try PresenceValues(saturation: 5, vibrance: 15, version: 1)))
            #expect(kept.0.basicTone == (try BasicToneValues(contrast: 10, highlights: -20, shadows: 30, whites: 5, blacks: -5, version: 1)))
            #expect(kept.0.grain == (try GrainValues(amount: 20, size: 30, roughness: 40, seed: 222, version: 4)))
            // A destination without the operations creates them at the current versions (2 / 2 / 5).
            let empty = try Self.destination().with(presence: .identity).with(basicTone: .identity).with(grain: .identity)
            let created = try #require(Self.merged(SettingsMerge.merge(destination: empty, source: source, items: items, destinationGrainSeed: 999)))
            #expect(created.0.presence.version == 2 && created.0.basicTone.version == 2 && created.0.grain.version == 5 && created.0.grain.seed == 999)
        }
    }

    @Test("Sync, Paste and Reset between Transform versions take the source's Transform whole, at its version (EF finding 11)")
    func transformAcrossVersions() throws {
        let v1 = try PerspectiveValues(vertical: 10, rotateTenths: 25, aspect: 30, xTenths: 40, yTenths: -20, version: 1)
        let v2 = try PerspectiveValues(horizontal: -6, rotateTenths: -5, scale: 95)
        let identity = try Self.destination().with(perspective: .identity)
        // A version-1 Transform pasted onto an identity (version 2) photo keeps version 1's meaning.
        let onIdentity = try #require(Self.merged(SettingsMerge.merge(destination: identity, source: try Self.source().with(perspective: v1), items: [.transform])))
        #expect(onIdentity.0.perspective == v1 && onIdentity.0.perspective.version == 1)
        // A version-2 Transform onto a version-1 photo.
        let legacyPhoto = try Self.destination().with(perspective: v1)
        let onLegacy = try #require(Self.merged(SettingsMerge.merge(destination: legacyPhoto, source: try Self.source().with(perspective: v2), items: [.transform])))
        #expect(onLegacy.0.perspective == v2 && onLegacy.0.perspective.version == 2)
        // Reset (a baseline source) of a version-1 Transform: identity.
        let baseline = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .zero)
        let reset = try #require(Self.merged(SettingsMerge.merge(destination: legacyPhoto, source: baseline, items: [.transform])))
        #expect(reset.0.perspective == .identity)
        // Equal versions still copy field by field (the row copies all seven, so the result is the source's).
        let bothLegacy = try #require(Self.merged(SettingsMerge.merge(
            destination: legacyPhoto, source: try Self.source().with(perspective: try PerspectiveValues(horizontal: 7, version: 1)), items: [.transform]
        )))
        #expect(bothLegacy.0.perspective == (try PerspectiveValues(horizontal: 7, version: 1)))
        // The per-field rule itself.
        #expect(v2.assigning(.vertical, from: v1) == v1, "different versions: the source whole")
        #expect(v1.assigning(.vertical, from: try PerspectiveValues(vertical: -3, version: 1)) == (try PerspectiveValues(vertical: -3, rotateTenths: 25, aspect: 30,
                                                                                                                   xTenths: 40, yTenths: -20, version: 1)))
    }

    @Test("A copied Transform refits a crop whose Constrain is on when the source size is known; otherwise the crop is kept")
    func transformRefit() throws {
        let source = try Self.source().with(perspective: try PerspectiveValues(vertical: 40))
        // No lens geometry on the destination: the refit then depends on the Transform alone (a lens
        // warp is part of the same refit, S17b; its own tests cover it).
        let constrained = try Self.destination().with(crop: try CropValues(left: 0, right: 1_000_000, aspect: .free, constrain: true))
            .with(lensProfile: .identity).with(lensManual: .identity)
        let size = GeometrySourceSize(width: 6000, height: 4000)
        let refit = try #require(Self.merged(SettingsMerge.merge(destination: constrained, source: source, items: [.transform], geometrySource: size)))
        #expect(refit.0.perspective == source.perspective)
        #expect(refit.0.crop == PerspectiveEditing.resolvedCrop(constrained.crop, perspective: source.perspective, lens: constrained.values.lens, source: size))
        let kept = try #require(Self.merged(SettingsMerge.merge(destination: constrained, source: source, items: [.transform])))
        #expect(kept.0.crop == constrained.crop, "without the size the crop is left as it is (phase 2 passes it)")
    }

    @Test("A merge onto a graph-1 photo that gains a graph-2/3 operation is written at the current graph; Exposure alone keeps graph 1")
    func graphUpgrade() throws {
        let source = try Self.source()
        let old = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .clamping(hundredths: 5))
        #expect(old.graphVersion == 1)
        let tone = try #require(Self.merged(SettingsMerge.merge(destination: old, source: source, items: [.tone(.contrast)])))
        #expect(tone.0.graphVersion == DevelopRecipe.currentGraphVersion && tone.0.disallowedOperationKinds.isEmpty)
        let exposure = try #require(Self.merged(SettingsMerge.merge(destination: old, source: source, items: [.exposure])))
        #expect(exposure.0.graphVersion == 1 && exposure.0.exposure.hundredths == 37)
    }

    // MARK: Checklist rows

    @Test("Crop is unchecked by default; Dehaze (ADR-130) is an ordinary row, checked by default")
    func checklistDefaults() throws {
        var checklist = SettingsChecklist(registry: .current)
        #expect(!checklist.isChecked(.crop) && checklist.isChecked(.whiteBalance) && checklist.isChecked(.transform))
        #expect(checklist.isChecked(.dehaze))
        checklist.set(.dehaze, checked: false)
        #expect(!checklist.isChecked(.dehaze))
        checklist.checkAll()
        #expect(checklist.checked.contains(.dehaze) && checklist.isChecked(.crop))
        let dehaze = try #require(SettingsRegistry.current.groups.first { $0.id == .dehaze })
        #expect(dehaze.items.map(\.id) == [.dehaze] && dehaze.unavailable.isEmpty && dehaze.items.first?.title == DehazeStatus.label)
        // S18b (batch B1-J): Treatment & Profile holds Treatment and Profile, so it is no longer a single-row group.
        #expect(SettingsRegistry.current.groups.filter(\.isSingleRow).map(\.id) == [.whiteBalance, .toneCurve, .clarity, .texture,
                                                                                       .dehaze, .colorGrading, .sharpening, .transform, .crop])
        // ADR-096: S17d's Defringe row only when Defringe renders (inert until R1).
        // ADR-130: Dehaze adds one row.
        #expect(checklist.summary == (DefringeAvailability.isEnabled ? "29 of 29 settings" : "28 of 28 settings"))
    }

    // MARK: Preset field table

    @Test("Every registry field has its preset settings (Crop: import only); every preset field belongs to a registry field")
    func presetTableCoversRegistry() {
        let registry = SettingsRegistry.current
        let registryPaths = Set(registry.items.flatMap(\.fields).map(\.path))
        // S18b (batch B1-J): the Profile row (`cameraLook.look`) has no native preset field yet: a look is
        // resolved per destination camera, which is S18c's preset mapping (S18 brief section 7), so New
        // Preset does not offer the row until then (`CurrentBuildPresetChecklist` drops a row without fields).
        for path in registryPaths where path.operationID != CameraLookValues.operationID {
            let fields = PresetFieldTable.fields(of: path)
            // The one exception: the lens profile assignment (name, file, digest, resolved terms) is
            // metadata and is never written to a preset (ADR-031 item 5; batch B1-H decided work A).
            if path == Self.lensAssignmentPath {
                #expect(fields.isEmpty, "\(path) is never a preset setting")
                continue
            }
            #expect(!fields.isEmpty, "\(path) has no preset field")
            #expect(fields.allSatisfy(\.storable) == (path.operationID != CropValues.operationID), "\(path)")
        }
        // ADR-096: an inert operation's fields (Defringe until R1) belong to its entry in every Beta 1 entry's registry
        // (R1's) and are carried, not rendered: New Preset never offers them while it is inert.
        let everyEntryPaths = Set(SettingsRegistry(operations: OperationSettings.beta1).items.flatMap(\.fields).map(\.path))
        for field in PresetFieldTable.all {
            let inert = DevelopCapabilitySet.inert.renders(field.operation, version: field.version)
            #expect((inert ? everyEntryPaths : registryPaths).contains(field.registryPath), "\(field.path) → \(field.registryPath)")
            #expect(!inert || !registryPaths.contains(field.registryPath), "\(field.path): an inert operation has no row")
            #expect(field.accepts(field.defaultValue), "\(field.path)")
            #expect(DevelopCapabilitySet.current.renders(field.operation, version: field.version) || inert, "\(field.path)")
            #expect(inert == (field.operation == DefringeValues.operationID && !DefringeAvailability.isEnabled), "\(field.path)")
        }
        #expect(Set(PresetFieldTable.all.map(\.path)).count == PresetFieldTable.all.count, "paths are unique")
        // The default values are the identity recipe's own.
        for field in PresetFieldTable.all where field.storable {
            #expect(field.value(in: .identity) == field.defaultValue, "\(field.path)")
        }
    }

    @Test("New Preset's checklist is the registry without Crop; its settings applied to another photo copy exactly those rows")
    func presetChecklistRoundTrip() throws {
        let checklist = CurrentBuildPresetChecklist()
        let registry = SettingsRegistry.current
        #expect(checklist.items.map(\.id) == registry.items.map(\.id.rawValue).filter { $0 != SettingsItemID.crop.rawValue && $0 != SettingsItemID.cameraProfile.rawValue },
                "Crop is import-only; the Profile row waits for S18c's per-camera preset mapping")
        #expect(checklist.items.filter { !$0.defaultChecked }.map(\.id) == [SettingsItemID.transform.rawValue],
                "every row is checked by default but Transform, which an export cannot write yet (E-PERSP)")
        #expect(PresetFieldTable.all.filter { $0.storable && !$0.exportable }.allSatisfy { $0.operation == PerspectiveValues.operationID })
        let source = try Self.source(), destination = try Self.destination()
        let sourceValues = registry.values(of: source), destinationValues = registry.values(of: destination)
        for item in checklist.items {
            let delta = checklist.settings(of: source, checked: [item.id]).seeded(999)
            #expect(delta.isValid && !delta.isEmpty, "\(item.id)")
            let after = delta.applied(to: destination)
            let row = try #require(registry.item(SettingsItemID(item.id)))
            // A preset never carries the lens profile assignment: the photo keeps its own (ADR-031 item 5).
            let own = Set(row.fields.map(\.path)).subtracting([Self.lensAssignmentPath])
            for (path, value) in registry.values(of: after) {
                #expect(value == (own.contains(path) ? sourceValues[path] : destinationValues[path]), "\(item.id) → \(path)")
            }
        }
        // Everything checked: a preset of the whole photo (but its crop).
        let all = checklist.settings(of: source, checked: Set(checklist.items.map(\.id)))
        // S18b (batch B1-J): the Profile row has no native preset field until S18c, so New Preset leaves it out too.
        #expect(all.operations == Set(registry.operationIDs).subtracting([CropValues.operationID, CameraLookValues.operationID]))
    }

    @Test("A preset delta: absent paths untouched; grain takes the photo's seed only when it has none; settings apply in table order")
    func deltaApply() throws {
        let destination = try Self.destination()
        let delta = PresetRecipeDelta(settings: [
            PresetFieldTable.tonePath(.shadows): .integer(25), PresetFieldTable.grainPath(.amount): .integer(30),
            PresetFieldTable.mixerPath(.gray, .blue): .integer(-15), PresetFieldTable.splitsPath: .splits([10, 40, 90]),
        ])
        let after = delta.applied(to: destination)
        #expect(after.basicTone == destination.basicTone.with(.shadows, 25))
        #expect(after.grain.amount == 30 && after.grain.seed == 222)
        #expect(after.colorMixer[.gray, .blue] == -15 && after.colorMixer[.hue, .green] == -9)
        #expect(after.toneCurve.parametric.splits == [10, 40, 90] && after.toneCurve.red == destination.toneCurve.red)
        #expect(after.exposure == destination.exposure && after.whiteBalance == destination.whiteBalance && after.crop == destination.crop)
        let unseededGrain = destination.with(grain: .identity)
        #expect(delta.applied(to: unseededGrain).grain == .identity, "no seed known: grain cannot exist, nothing invented")
        #expect(delta.seeded(4242).applied(to: unseededGrain).grain.seed == 4242)
        #expect(PresetRecipeDelta(settings: ["future.setting": .integer(1)]).isValid == false)
        #expect(PresetRecipeDelta(settings: [PresetFieldTable.tonePath(.contrast): .integer(101)]).isValid == false)
    }

    @Test("A preset crop (H1) is taken into the photo's frame through its quarter turns, which are kept; HasCrop false clears it")
    func presetCropOntoTurnedPhoto() throws {
        let fields = LightroomCropFields(hasCrop: true, left: 0.1, top: 0.2, right: 0.6, bottom: 0.9, angle: 3)
        let preset = try #require(CropXMPMapping.presetCrop(fields))
        #expect(preset.left == 100_000 && preset.top == 200_000 && preset.right == 600_000 && preset.bottom == 900_000 && preset.angleHundredths == 300)
        let plain = CropXMPMapping.applyingPresetCrop(preset, onto: .identity)
        #expect(plain.rect == preset.rect && plain.dihedral == .identity && plain.aspect == .free)
        let turned = try CropValues(dihedral: DihedralTransform.identity.followed(by: .turns(1)), constrain: true)
        let onTurned = CropXMPMapping.applyingPresetCrop(preset, onto: turned)
        #expect(onTurned.dihedral == turned.dihedral && onTurned.constrain, "the photo's turns and Constrain are kept")
        let (expectedRect, expectedAngle) = CropXMPMapping.mapped(preset.rect, angle: 3, through: turned.dihedral.inverse)
        #expect(abs(onTurned.leftFraction - expectedRect.left) < 1e-6 && abs(onTurned.bottomFraction - expectedRect.bottom) < 1e-6)
        #expect(onTurned.angleHundredths == Int((expectedAngle * 100).rounded()))
        let cleared = CropXMPMapping.applyingPresetCrop(try #require(CropXMPMapping.presetCrop(LightroomCropFields(hasCrop: false))), onto: onTurned)
        #expect(cleared.isFullFrame && cleared.angleHundredths == 0 && cleared.dihedral == turned.dihedral)
        #expect(CropXMPMapping.presetCrop(LightroomCropFields(constrainToWarp: true)) == nil, "no crop described")
    }
}
