import Foundation
import PhotoDomain
import Testing

/// Batch B1-H "second wave 2" (S17b, S17c, S19d, S22b on the integrated base), the PhotoDomain
/// half of the decided work:
/// - A: the lens operations in the settings registry and the preset table (INT-3's pattern), a
///   copied or reset warp refits a Constrain crop when the source size is known, and lens geometry
///   is geometry for the export frame;
/// - B: the import-defaults batch kind (ADR-083 item 3) and the same-photo lens assignment rule
///   that Reset to the import-defaults step needs (ADR-083 item 4).
@Suite("Batch B1-H domain: lens rows, presets, crop refit, import defaults")
struct B1HDomainTests {
    static let asset = AssetID()

    static func recipe(asset: AssetID = asset) -> DevelopRecipe {
        DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero).upgradedToCurrentGraph()
    }

    // MARK: A — registry, capabilities, preset table

    @Test("The registry, the capability set and the graph agree on the lens operations; the Lens Corrections group has its five rows (B1-J: Defringe)")
    func registryAndCapabilities() {
        let rendered = Set(GraphRegistry.renderedKinds.map(\.operationID))
        #expect(rendered.isSuperset(of: [LensProfileValues.operationID, LensManualValues.operationID, CAAutoValues.operationID]))
        // ADR-096: renderedVersions names every operation the graph carries (an inert one, Defringe until R1, too).
        #expect(Set(DevelopCapabilitySet.renderedVersions.keys) == Set(GraphRegistry.availableKinds.map(\.operationID)),
                "renderedVersions names exactly the operations the graph carries")
        #expect(SettingsRegistry.current.operationIDs == rendered)
        #expect(SettingsRegistry.current.defects.isEmpty, "\(SettingsRegistry.current.defects)")
        let lens = SettingsRegistry.current.groups.first { $0.id == .lensCorrections }
        // ADR-096: the Defringe row only when Defringe renders (inert until R1).
        let rows: [SettingsItemID] = [.lensProfileCorrections, .lensChromaticAberration] + (DefringeAvailability.isEnabled ? [.lensDefringe] : []) + [.lensManualDistortion, .lensVignetting]
        #expect(lens?.items.map(\.id) == rows)
        // Every registry field of the lens rows that holds plain numbers has its preset fields; the
        // profile assignment (`lensProfile.profile`) is never a preset setting (ADR-031 item 5).
        let presetPaths = Set(PresetFieldTable.all.filter { [LensProfileValues.operationID, LensManualValues.operationID, CAAutoValues.operationID].contains($0.operation) }
            .map(\.registryPath.description))
        #expect(presetPaths == ["lensProfile.enable", "lensProfile.scales", "lensManual.distortion", "lensManual.vignetting", "caAuto.enabled"])
        #expect(PresetFieldTable.fields(of: SettingsFieldPath(operationID: LensProfileValues.operationID, paramKey: "profile")).isEmpty)
    }

    @Test("Lens preset fields: read, accept their ranges, apply exactly; a preset never changes the photo's own profile or its CA estimate")
    func lensPresetFields() throws {
        let base = Self.recipe()
        let enable = try #require(PresetFieldTable.field(PresetFieldTable.lensEnablePath))
        #expect(enable.value(in: base.values) == .integer(0) && enable.accepts(.integer(1)) && !enable.accepts(.integer(2)) && !enable.accepts(.token("on")))
        for scale in LensScaleField.allCases {
            let field = try #require(PresetFieldTable.field(PresetFieldTable.lensScalePath(scale)))
            #expect(field.defaultValue == .integer(100) && field.accepts(.integer(0)) && field.accepts(.integer(200)) && !field.accepts(.integer(201)))
        }
        let midpoint = try #require(PresetFieldTable.field(PresetFieldTable.lensManualPath(.vignettingMidpoint)))
        #expect(midpoint.defaultValue == .integer(50) && !midpoint.accepts(.integer(-1)))
        let delta = PresetRecipeDelta(settings: [
            PresetFieldTable.lensEnablePath: .integer(1), PresetFieldTable.lensScalePath(.distortion): .integer(120),
            PresetFieldTable.lensScalePath(.tca): .integer(0), PresetFieldTable.lensManualPath(.distortion): .integer(-12),
            PresetFieldTable.lensManualPath(.vignettingAmount): .integer(25), PresetFieldTable.caAutoEnabledPath: .integer(1),
        ])
        #expect(delta.isValid)
        #expect(delta.operations == [LensProfileValues.operationID, LensManualValues.operationID, CAAutoValues.operationID])
        let applied = delta.applied(to: base)
        #expect(applied.lensProfile.enabled && applied.lensProfile.scales[.distortion] == 120 && applied.lensProfile.scales[.tca] == 0
            && applied.lensProfile.scales[.vignetting] == 100)
        #expect(applied.lensProfile.profile == nil && applied.lensProfile.resolved == nil, "a preset assigns no profile")
        #expect(applied.lensManual.distortion == -12 && applied.lensManual.vignettingAmount == 25 && applied.lensManual.vignettingMidpoint == 50)
        #expect(applied.caAuto == CAAutoValues(enabled: true, resolved: nil), "the switch only: this photo's estimate is made for it")
        #expect(applied.exposure == base.exposure && applied.crop == base.crop)
        // The delta's canonical JSON groups the paths by operation.
        let json = String(decoding: try CanonicalJSON.encode(PresetRecipeDelta(settings: [
            PresetFieldTable.lensManualPath(.vignettingAmount): .integer(25), PresetFieldTable.caAutoEnabledPath: .integer(1),
        ])), as: UTF8.self)
        #expect(json == #"{"caAuto":{"enabled":1},"lensManual":{"vignetting.amount":25}}"#, "\(json)")
    }

    // MARK: A — a changed warp refits a Constrain crop

    @Test("A warp change is the profile's rendered distortion or the Manual distortion; lateral CA and vignetting never are")
    func warpChanged() {
        let none = Self.recipe().values.lens
        let manual = Self.recipe().with(lensManual: LensManualValues.identity.with(.distortion, 30)).values.lens
        let vignette = Self.recipe().with(lensManual: LensManualValues.identity.with(.vignettingAmount, 30)).values.lens
        let ca = Self.recipe().with(caAuto: .defaultForNewPhotos).values.lens
        // Enabled without a resolved profile renders nothing, so it warps nothing.
        let enabledOnly = Self.recipe().with(lensProfile: LensProfileValues.identity.with(enabled: true)).values.lens
        #expect(LensGeometryRefit.warpChanged(from: none, to: manual))
        #expect(!LensGeometryRefit.warpChanged(from: none, to: vignette))
        #expect(!LensGeometryRefit.warpChanged(from: none, to: ca))
        #expect(!LensGeometryRefit.warpChanged(from: none, to: enabledOnly))
        #expect(!LensGeometryRefit.warpChanged(from: manual, to: manual))
    }

    @Test("A copied Manual distortion or Transform refits a crop whose Constrain is on when the source size is known, and only then")
    func copiedWarpRefitsAConstrainCrop() throws {
        let source = GeometrySourceSize(width: 6960, height: 4640)
        let constrained = try CropValues(constrain: true)
        let destination = Self.recipe(asset: AssetID()).with(crop: constrained)
        var refitted = 0
        // The sign that leaves uncovered corners is the operator's (candidate formula, unverified):
        // one of the two directions must need a smaller rectangle; neither may move a crop without
        // the source size, or one whose Constrain is off.
        for amount in [-100, 100] {
            let from = Self.recipe().with(lensManual: LensManualValues.identity.with(.distortion, amount))
            guard case .merged(let merged, _) = SettingsMerge.merge(destination: destination, source: from, items: [.lensManualDistortion], geometrySource: source)
            else {
                Issue.record("the Manual distortion row applies to every photo")
                continue
            }
            #expect(merged.lensManual.distortion == amount && merged.crop.constrain)
            if merged.crop != destination.crop {
                refitted += 1
                let expected = CropEditing.resolved(constrained, sourceWidth: source.width, sourceHeight: source.height, perspective: merged.perspective,
                                                    lens: merged.values.lens)
                #expect(merged.crop == expected, "the refit is the crop tool's own rule")
            }
            guard case .merged(let unknown, _) = SettingsMerge.merge(destination: destination, source: from, items: [.lensManualDistortion]) else {
                Issue.record("merged without a source size")
                continue
            }
            #expect(unknown.crop == destination.crop, "without the source size the crop is left as it is")
            let free = Self.recipe(asset: AssetID())
            guard case .merged(let unconstrained, _) = SettingsMerge.merge(destination: free, source: from, items: [.lensManualDistortion], geometrySource: source)
            else {
                Issue.record("merged onto an unconstrained crop")
                continue
            }
            #expect(unconstrained.crop == free.crop, "Constrain off: the crop is never moved")
        }
        #expect(refitted >= 1, "one direction of the Manual distortion leaves the full frame uncovered")
        // The same through a preset delta.
        let preset = PresetRecipeDelta(settings: [PresetFieldTable.lensManualPath(.distortion): .integer(100)])
        let withSize = preset.applied(to: destination.values, geometrySource: source)
        let again = PresetRecipeDelta(settings: [PresetFieldTable.lensManualPath(.distortion): .integer(-100)]).applied(to: destination.values, geometrySource: source)
        #expect(withSize.crop != constrained || again.crop != constrained)
        #expect(preset.applied(to: destination.values).crop == constrained)
    }

    @Test("Lens geometry is geometry for the export frame: the size is kept, the item takes the tile path; a pending automatic CA counts")
    func exportFrameWithLensGeometry() {
        let plain = Self.recipe().values
        let manual = Self.recipe().with(lensManual: LensManualValues.identity.with(.distortion, 30)).values
        let vignette = Self.recipe().with(lensManual: LensManualValues.identity.with(.vignettingAmount, 30)).values
        let pendingCA = Self.recipe().with(caAuto: .defaultForNewPhotos).values
        let skippedCA = Self.recipe().with(caAuto: CAAutoValues(enabled: true, resolved: .notApplied(.skippedLowEdges))).values
        #expect(!ExportFrame.hasGeometry(plain) && ExportFrame.hasGeometry(manual))
        #expect(!ExportFrame.hasGeometry(vignette), "lens vignetting is a gain before tone, not a geometry node")
        #expect(ExportFrame.hasGeometry(pendingCA), "a pending estimate is resolved before the render and may render tiles")
        #expect(!ExportFrame.hasGeometry(skippedCA), "a stored result that corrects nothing adds no geometry node")
        let size = ExportFrame.size(manual, orientedWidth: 6960, orientedHeight: 4640)
        #expect(size.width == 6960 && size.height == 4640, "a lens correction without a crop keeps the frame's size")
        let shown = GeometryPlan.shownSize(values: manual, sourceWidth: 6960, sourceHeight: 4640)
        #expect(shown.width == 6960 && shown.height == 4640)
        #expect(!GeometryPlan(values: manual, sourceWidth: 6960, sourceHeight: 4640).isRenderIdentity)
        #expect(GeometryPlan(values: vignette, sourceWidth: 6960, sourceHeight: 4640).isRenderIdentity)
    }

    // MARK: B — the import-defaults step

    @Test("develop.importDefaults is a streamed develop batch with its own labels; Reset keeps its name")
    func importDefaultsKind() {
        let kind = DevelopBatchKind.importDefaults
        #expect(kind.rawValue == "develop.importDefaults" && kind.isStreamed && !kind.isRelative)
        #expect(kind.eventLabel(count: 3, allItems: false) == "Import Defaults" && DevelopBatchKind.importDefaultsLabel == "Import Defaults")
        #expect(kind.batchLabel(count: 3, allItems: false).hasPrefix("Apply Import Defaults ("))
        #expect(EditCommandKind.developBatchKinds.contains("develop.importDefaults") && !EditCommandKind.developEdits.contains("develop.importDefaults"))
        #expect(DevelopBatchKind.lensDefaults.rawValue == "develop.lensDefaults", "Apply Lens Defaults to Selected stays its own batch")
    }

    @Test("The profile row between revisions of one photo takes that photo's own assignment exactly (Reset); another photo keeps its own for an Auto source")
    func samePhotoAssignment() throws {
        // Enable and the amounts follow the source in both cases; the assignment differs.
        let enabled = LensProfileValues.identity.with(enabled: true).with(.distortion, 80)
        let step = Self.recipe().with(lensProfile: enabled)
        let userOff = Self.recipe().with(lensProfile: LensProfileValues.identity.with(.distortion, 150))
        guard case .merged(let reset, _) = SettingsMerge.merge(destination: userOff, source: step, items: [.lensProfileCorrections]) else {
            Issue.record("the profile row applies to a RAW")
            return
        }
        #expect(reset.lensProfile == step.lensProfile, "the same photo returns to the step's lens settings exactly")
        let other = Self.recipe(asset: AssetID()).with(lensProfile: LensProfileValues.identity.with(.distortion, 150))
        guard case .merged(let pasted, _) = SettingsMerge.merge(destination: other, source: step, items: [.lensProfileCorrections]) else {
            Issue.record("the profile row applies to another RAW")
            return
        }
        #expect(pasted.lensProfile.enabled && pasted.lensProfile.scales[.distortion] == 80)
        #expect(pasted.lensProfile.profile == other.lensProfile.profile && pasted.lensProfile.selection == other.lensProfile.selection,
                "an Auto source never replaces another photo's own assignment")
        #expect(!LensSettingsRows.needsResolution(source: step, merged: reset))
    }

    @Test("The lens provider kind: nothing recorded is unknown, never assumed to be a RAW (batch B1-C's rule kept)")
    func rawOnlyReasonToken() {
        #expect(LensSettingsRows.rawOnlyReason == "lensProfileRawOnly")
        let rendered = SettingsMergeContext(sourceKind: RecipeProviderConfig.cameraRawKind, destinationKind: RecipeProviderConfig.renderedKind)
        let profileRow = SettingsRegistry.current.item(.lensProfileCorrections)
        #expect(profileRow?.applicability.reason(rendered) == LensSettingsRows.rawOnlyReason)
        let manualRow = SettingsRegistry.current.item(.lensManualDistortion)
        #expect(manualRow?.applicability.reason(rendered) == nil, "the Manual tab applies to rendered files too")
    }

    @Test("A preset or sidecar delta with grain needs the destination photo's seed: unseeded it leaves no grain; seeded per photo it applies (S15 rule)")
    func grainNeedsThePhotosSeed() throws {
        let delta = PresetRecipeDelta(settings: [PresetFieldTable.grainPath(.amount): .integer(25), PresetFieldTable.grainPath(.size): .integer(40)])
        let neutral = Self.recipe()
        #expect(delta.applied(to: neutral).grain == neutral.grain, "grain cannot exist without a seed: an unseeded delta changes nothing")
        let variant = VariantID()
        let seed = GrainSeed.newOperation(for: variant)
        let seeded = delta.seeded(seed).applied(to: neutral)
        #expect(seeded.grain[.amount] == 25 && seeded.grain[.size] == 40 && seeded.grain.seed == seed)
        #expect(seed == GrainSeed.lightroomLike && seeded.grain.version == GrainValues.algorithmVersion,
                "ADR-103: a new operation is grain v4 (ADR-144: the current version) with the fixed seed")
        // An application frozen for many photos (a preset chosen at import) is seeded for each photo.
        let application = PresetApplication(
            presetID: PresetID(), versionID: PresetVersionID(), sourceHash: try SHA256Digest(bytes: Data(repeating: 1, count: 32)),
            capabilityHash: try SHA256Digest(bytes: Data(repeating: 2, count: 32)), tableVersion: "test", mode: .full, name: "Grainy", appliedRowIDs: ["FT-148"],
            delta: delta
        )
        let own = application.seeded(seed)
        #expect(own.delta.grainSeed == seed && own.delta.settings == delta.settings && own.presetID == application.presetID
            && own.versionID == application.versionID && own.sourceHash == application.sourceHash && own.name == "Grainy" && own.mode == .full)
        #expect(application.delta.grainSeed == nil, "the frozen application is unchanged")
        // A delta without a grain field takes no seed.
        let plain = PresetRecipeDelta(settings: [PresetFieldTable.grainPath(.amount): .integer(25)]).seeded(nil)
        #expect(plain.grainSeed == nil)
        let exposureOnly = PresetRecipeDelta(exposure: try ExposureValue(hundredths: 50)).seeded(seed)
        #expect(exposureOnly.grainSeed == nil)
    }

    @Test("A bounded sidecar report keeps the names later rules read, and its overflow entry is never counted as a field")
    func boundedReportLists() {
        var report = SidecarReadReport(sidecarFileName: "IMG_1.xmp", outcome: .partial, tableVersion: "test")
        report.applied = (0..<(SidecarReadReport.maximumListEntries + 20)).map { "Field\($0)" } + ["LensProfileEnable", "AutoLateralCA"]
        report.defaultAssumed = (0..<(SidecarReadReport.maximumListEntries + 5)).map { "Assumed\($0)" }
        report.bound()
        #expect(report.applied.count == SidecarReadReport.maximumListEntries)
        #expect(report.applied.contains("LensProfileEnable") && report.applied.contains("AutoLateralCA"), "never cut away")
        // 86 names, 63 listed (the two kept names and 61 others) and the overflow entry: "+23 more" names the 23 left out
        // (batch B1-H: the earlier 21 did not count the two kept names among the 86).
        let total = SidecarReadReport.maximumListEntries + 20 + 2
        #expect(report.applied.last == SidecarReadReport.overflowEntry(total - (SidecarReadReport.maximumListEntries - 1)))
        #expect(SidecarReadReport.isOverflowEntry(report.applied.last ?? ""))
        #expect(!SidecarReadReport.isOverflowEntry("Exposure2012") && !SidecarReadReport.isOverflowEntry("+x more"))
        var summary = SidecarImportSummary()
        summary.add(SidecarReportRow(
            fileName: "IMG_1.CR3", variantID: VariantID(), outcome: .partial, reason: nil, error: nil, sidecarFileName: "IMG_1.xmp", sidecarSHA256: nil,
            processVersion: nil, counts: SidecarCounts(), rating: nil, label: nil, defaultAssumedFields: report.defaultAssumed
        ))
        #expect(summary.defaultAssumedByField.count == SidecarReadReport.maximumListEntries - 1, "the overflow entry is not a field")
        #expect(summary.defaultAssumedByField.keys.allSatisfy { $0.hasPrefix("Assumed") })
    }
}
