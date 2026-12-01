import Foundation
import PhotoDomain
import Testing

/// S20a domain: the settings-group registry, the pure merge (S20 brief section 2.2), the
/// checklist with its remembered state (ADR-051 item 5), the clipboard and the batch labels.
@Suite("S20a domain: settings registry, merge truth table, checklist, labels")
struct S20aDomainTests {
    static let asset = AssetID()
    static let pinned = RecipeProviderConfig.pinned(providerID: "apple.cirawfilter", decoderVersion: "9")

    static func recipe(_ hundredths: Int, pinned isPinned: Bool = true, asset: AssetID = asset, artifacts: [AcceptedArtifactReference] = []) -> DevelopRecipe {
        DevelopRecipe(sourceAssetID: asset, providerConfig: isPinned ? pinned : RecipeProviderConfig(),
                      exposure: .clamping(hundredths: hundredths), acceptedArtifacts: artifacts)
    }

    /// A registry with two more (test-only) operations whose rows also act on the exposure field,
    /// so applicability, defaults and group order can be tested before those operators exist.
    static func threeOperations(graphRule: @escaping @Sendable (DevelopRecipe, DevelopRecipe) -> SettingsGraphDecision = { _, _ in .compatible })
        -> SettingsRegistry {
        func field(_ operation: String) -> SettingsField {
            SettingsField(path: SettingsFieldPath(operationID: operation, paramKey: "value"),
                          read: { .quantized($0.exposure.hundredths, scale: 100) },
                          assign: { source, destination in destination.with(exposure: source.exposure) })
        }
        let rawOnly = OperationSettings(operationID: "testWhiteBalance", recipeProperties: [], items: [
            SettingsItem(id: SettingsItemID("whiteBalance.test"), group: .whiteBalance, title: "White Balance (test)", fields: [field("testWhiteBalance")],
                         applicability: .rule { context in context.destinationKind == "cameraRaw" ? "rawOnly" : nil }),
        ])
        let crop = OperationSettings(operationID: "testCrop", recipeProperties: [], items: [
            SettingsItem(id: SettingsItemID("crop.test"), group: .crop, title: "Crop (test)", fields: [field("testCrop")], defaultChecked: false),
        ])
        return SettingsRegistry(operations: [crop, .exposure, rawOnly], graphRule: graphRule)
    }

    // MARK: Registry

    @Test("The registry table has no defects and lists the rows of every operation that exists, in Lightroom's groups (INT-3)")
    func registry() {
        let registry = SettingsRegistry.current
        // S17c: Chromatic Aberration sits between the profile row and the Manual rows (Lightroom's order). S17d: Defringe follows it
        // (ADR-096: only when Defringe renders; while it is inert until R1 there is no Defringe row).
        let lens: [SettingsItemID] = [.lensProfileCorrections, .lensChromaticAberration] + (DefringeAvailability.isEnabled ? [.lensDefringe] : [])
            + [.lensManualDistortion, .lensVignetting]
        #expect(registry.defects.isEmpty, "\(registry.defects)")
        #expect(registry.groups.map(\.id) == [
            .treatmentProfile, .whiteBalance, .basicTone, .toneCurve, .clarity, .texture, .dehaze, .color, .colorGrading, .sharpening,
            .noiseReduction, .lensCorrections, .transform, .effects, .crop,
        ], "S17b and S17c (batch B1-H), S17d (batch B1-J): the Lens Corrections group has its five rows")
        #expect(registry.groups.first { $0.id == .lensCorrections }?.items.map(\.id) == lens)
        // S18b (batch B1-J): the Profile row in Treatment & Profile.
        #expect(registry.groups.first { $0.id == .treatmentProfile }?.items.map(\.id).contains(.cameraProfile) == true)
        #expect(registry.operationIDs.contains(CameraLookValues.operationID))
        #expect(registry.groups.first { $0.id == .basicTone }?.items.map(\.title)
            == ["Exposure", "Contrast", "Highlights", "Shadows", "White Clipping", "Black Clipping"])
        #expect(registry.item(.exposure)?.fields.map(\.path.description) == ["exposure.ev"])
        #expect(registry.item(SettingsItemID("nope")) == nil)
        #expect(registry.values(of: Self.recipe(37))[SettingsFieldPath(operationID: "exposure", paramKey: "ev")] == .quantized(37, scale: 100))
        // S18b: the Profile row of a recipe without a look.
        #expect(registry.values(of: Self.recipe(37))[SettingsFieldPath(operationID: "cameraLook", paramKey: "look")] == .token("native"))
        // S17d: one field per colour, `amount/hueLo/hueHi` (the defaults). ADR-096: no Defringe field while it is inert.
        if DefringeAvailability.isEnabled {
            #expect(registry.values(of: Self.recipe(37))[SettingsFieldPath(operationID: "defringe", paramKey: "purple")] == .token("0/30/70"))
            #expect(registry.values(of: Self.recipe(37))[SettingsFieldPath(operationID: "defringe", paramKey: "green")] == .token("0/40/60"))
        } else {
            #expect(!registry.values(of: Self.recipe(37)).keys.contains { $0.operationID == DefringeValues.operationID }, "\(DefringeAvailability.deferredReason)")
        }
        #expect(SettingsItemID.exposure.isValidToken && !SettingsItemID("has space").isValidToken && !SettingsItemID("").isValidToken)
        #expect(registry.operationIDs == Set(GraphRegistry.renderedKinds.map(\.operationID)), "one entry per operation the graph renders")
        #expect(Set(GraphRegistry.availableKinds).subtracting(GraphRegistry.renderedKinds) == Set(GraphRegistry.inertKinds),
                "ADR-096: an available operation without an entry is an inert one")
        #expect(registry.defaultItemIDs == registry.allItemIDs.subtracting([.crop]), "everything except Crop (ADR-051 item 5)")
        // ADR-130: Dehaze is an ordinary row (no unavailable rows are left), a group of one.
        #expect(registry.unavailableRows.isEmpty && registry.allItemIDs.contains(.dehaze) && registry.defaultItemIDs.contains(.dehaze))
        #expect(registry.groups.first { $0.id == .dehaze }?.isSingleRow == true)
    }

    @Test("Completeness: every stored property of a recipe is claimed by a registry entry or is one that is never copied")
    func completeness() {
        // A slice that adds an operation to DevelopRecipe without a registry entry fails here:
        // its settings could otherwise never be copied, synced or reset.
        let properties = Set(Mirror(reflecting: Self.recipe(0)).children.compactMap(\.label))
        let registry = SettingsRegistry.current
        // ADR-096: an inert operation's property (Defringe until R1) is carried and never copied while it is inert; it is
        // exactly the property of the inert kinds, and a registry with every Beta 1 entry (R1's) claims it.
        let unclaimed = properties.subtracting(registry.claimedRecipeProperties).subtracting(SettingsRegistry.neverCopiedRecipeProperties)
            .subtracting(SettingsRegistry.inertRecipeProperties)
        #expect(unclaimed.isEmpty, "recipe properties without a settings row: \(unclaimed.sorted())")
        #expect(SettingsRegistry.inertRecipeProperties == (DefringeAvailability.isEnabled ? [] : ["defringe"]))
        #expect(SettingsRegistry.inertRecipeProperties.isDisjoint(with: registry.claimedRecipeProperties))
        let everyEntry = SettingsRegistry(operations: OperationSettings.beta1)
        #expect(properties.subtracting(everyEntry.claimedRecipeProperties).subtracting(SettingsRegistry.neverCopiedRecipeProperties).isEmpty)
        #expect(registry.claimedRecipeProperties.isSubset(of: properties), "a registry entry names a property the recipe does not have")
        #expect(registry.claimedRecipeProperties.isDisjoint(with: SettingsRegistry.neverCopiedRecipeProperties))
        #expect(SettingsRegistry.neverCopiedRecipeProperties == ["sourceAssetID", "providerConfig", "acceptedArtifacts", "graphVersion"])
    }

    @Test("Groups follow Lightroom's order whatever the registration order; defects of a bad table are reported")
    func groupOrderAndDefects() {
        let registry = Self.threeOperations()
        #expect(registry.groups.map(\.id) == [.whiteBalance, .basicTone, .crop])
        #expect(registry.defaultItemIDs == [.exposure, SettingsItemID("whiteBalance.test")], "everything except Crop (ADR-051 item 5)")
        #expect(registry.defects.isEmpty)
        let duplicate = SettingsRegistry(operations: [.exposure, .exposure])
        #expect(duplicate.defects.contains { $0.contains("registered twice") })
        let empty = SettingsRegistry(operations: [OperationSettings(operationID: "x", recipeProperties: [], items: [])])
        #expect(empty.defects == ["operation x has no rows"])
        let foreign = SettingsRegistry(operations: [OperationSettings(operationID: "other", recipeProperties: [], items: OperationSettings.exposure.items)])
        #expect(foreign.defects.contains { $0.contains("names a field of exposure") })
    }

    // MARK: Merge truth table

    @Test("Merge: a checked row takes the source's value; an identity source assigns identity; an unchecked row keeps the destination's")
    func mergeAssigns() {
        let destination = Self.recipe(-30)
        #expect(SettingsMerge.merge(destination: destination, source: Self.recipe(70), items: [.exposure]) == .merged(Self.recipe(70), notApplied: []))
        #expect(SettingsMerge.merge(destination: destination, source: Self.recipe(0), items: [.exposure]) == .merged(Self.recipe(0), notApplied: []),
                "absolute assignment: a source at identity assigns identity")
        #expect(SettingsMerge.merge(destination: destination, source: Self.recipe(70), items: []) == .unchanged(notApplied: []),
                "nothing checked: the destination keeps everything")
        #expect(SettingsMerge.merge(destination: destination, source: Self.recipe(-30), items: [.exposure]) == .unchanged(notApplied: []),
                "the value already holds: no revision")
    }

    @Test("Merge never touches the decoder pin, accepted artifacts or the asset: they stay the destination's own")
    func mergeKeepsWhatIsNeverCopied() throws {
        let artifact = AcceptedArtifactReference(hash: try SHA256Digest(bytes: Data(repeating: 3, count: 32)), role: "mask.subject", formatID: "PEALPHA",
                                                 formatVersion: 1)
        let otherAsset = AssetID()
        let source = DevelopRecipe(sourceAssetID: otherAsset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "8"),
                                   exposure: .clamping(hundredths: 120), acceptedArtifacts: [artifact])
        let destination = Self.recipe(5, pinned: false)
        guard case .merged(let merged, _) = SettingsMerge.merge(destination: destination, source: source, items: [.exposure]) else {
            Issue.record("not merged")
            return
        }
        #expect(merged.exposure.hundredths == 120)
        #expect(merged.sourceAssetID == Self.asset, "sourceAssetID is always the destination's own")
        #expect(merged.providerConfig == RecipeProviderConfig() && !merged.providerConfig.isPinned, "the source's decoder pin is never copied")
        #expect(merged.acceptedArtifacts.isEmpty, "the source's artifacts are never copied (C20-13)")
        let withArtifacts = Self.recipe(5, artifacts: [artifact])
        guard case .merged(let kept, _) = SettingsMerge.merge(destination: withArtifacts, source: Self.recipe(10), items: [.exposure]) else {
            Issue.record("not merged")
            return
        }
        #expect(kept.acceptedArtifacts == [artifact] && kept.providerConfig == Self.pinned, "the destination's own artifacts and pin stay")
    }

    @Test("A row that does not apply is left at the destination's value and noted; when no checked row applies the photo is skipped")
    func mergeApplicability() {
        let registry = Self.threeOperations()
        let whiteBalance = SettingsItemID("whiteBalance.test")
        let destination = Self.recipe(-30)
        let both = SettingsMerge.merge(destination: destination, source: Self.recipe(70), items: [.exposure, whiteBalance], registry: registry)
        #expect(both == .merged(Self.recipe(70), notApplied: [SettingsItemNote(item: whiteBalance, reason: "rawOnly")]))
        #expect(SettingsMerge.merge(destination: destination, source: Self.recipe(70), items: [whiteBalance], registry: registry) == .skipped(.notApplicable),
                "the destination's previous edit is not touched")
        let same = SettingsMerge.merge(destination: destination, source: Self.recipe(-30), items: [.exposure, whiteBalance], registry: registry)
        #expect(same == .unchanged(notApplied: [SettingsItemNote(item: whiteBalance, reason: "rawOnly")]))
    }

    @Test("A row this build does not know is reported, never dropped silently")
    func mergeUnknownRows() {
        let newer = SettingsItemID("toneCurve.parametric")
        let destination = Self.recipe(-30)
        #expect(SettingsMerge.merge(destination: destination, source: Self.recipe(70), items: [newer]) == .skipped(.notApplicable))
        #expect(SettingsMerge.merge(destination: destination, source: Self.recipe(70), items: [.exposure, newer])
            == .merged(Self.recipe(70), notApplied: [SettingsItemNote(item: newer, reason: SettingsItemNote.unknownItem)]))
        #expect(SettingsItemNote(item: newer, reason: "unknownItem").description == "toneCurve.parametric:unknownItem")
    }

    @Test("A paste between graph versions that is not additive is skipped: never a silent process upgrade (C20-11)")
    func mergeGraphRule() {
        let registry = Self.threeOperations(graphRule: { source, _ in source.exposure.hundredths > 100 ? .needsProcessUpdate : .compatible })
        #expect(SettingsMerge.merge(destination: Self.recipe(0), source: Self.recipe(150), items: [.exposure], registry: registry)
            == .skipped(.needsProcessUpdate))
        #expect(SettingsMerge.merge(destination: Self.recipe(0), source: Self.recipe(50), items: [.exposure], registry: registry)
            == .merged(Self.recipe(50), notApplied: []))
    }

    @Test("A field that assigned a property that is never copied leaves the destination untouched")
    func mergeRejectsBadField() {
        let bad = SettingsRegistry(operations: [OperationSettings(operationID: "bad", recipeProperties: [], items: [
            SettingsItem(id: SettingsItemID("bad.pin"), group: .sharpening, title: "Bad", fields: [
                SettingsField(path: SettingsFieldPath(operationID: "bad", paramKey: "pin"), read: { _ in .token("x") },
                              assign: { source, destination in
                                  DevelopRecipe(sourceAssetID: destination.sourceAssetID, providerConfig: source.providerConfig,
                                                exposure: destination.exposure, acceptedArtifacts: destination.acceptedArtifacts)
                              }),
            ]),
        ])])
        let source = DevelopRecipe(sourceAssetID: Self.asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "8"), exposure: .zero)
        #expect(SettingsMerge.merge(destination: Self.recipe(10), source: source, items: [SettingsItemID("bad.pin")], registry: bad)
            == .skipped(.encodingRejected))
    }

    // MARK: Checklist

    @Test("Checklist: defaults are everything except Crop; group tri-state; Check All / None; a group click")
    func checklist() {
        let registry = Self.threeOperations()
        let whiteBalance = SettingsItemID("whiteBalance.test"), crop = SettingsItemID("crop.test")
        var checklist = SettingsChecklist(registry: registry)
        #expect(checklist.checked == [.exposure, whiteBalance] && !checklist.isChecked(crop))
        #expect(checklist.state(of: .basicTone) == .on && checklist.state(of: .crop) == .off)
        #expect(checklist.summary == "2 of 3 settings")
        checklist.checkAll()
        #expect(checklist.checked == [.exposure, whiteBalance, crop])
        checklist.toggle(group: .basicTone)
        #expect(checklist.state(of: .basicTone) == .off && !checklist.isChecked(.exposure), "a fully checked group is cleared")
        checklist.toggle(group: .basicTone)
        #expect(checklist.state(of: .basicTone) == .on)
        checklist.checkNone()
        #expect(checklist.checked.isEmpty)
        checklist.set(SettingsItemID("unknown.row"), checked: true)
        #expect(checklist.checked.isEmpty, "a row outside the registry cannot be checked")
        // A group with two rows shows the mixed state.
        let two = SettingsRegistry(operations: [OperationSettings(operationID: "exposure", recipeProperties: ["exposure"], items: [
            OperationSettings.exposure.items[0],
            SettingsItem(id: SettingsItemID("basicTone.second"), group: .basicTone, title: "Second", fields: [
                SettingsField(path: SettingsFieldPath(operationID: "exposure", paramKey: "second"), read: { _ in .integer(0) }, assign: { _, destination in destination }),
            ]),
        ])])
        var mixed = SettingsChecklist(registry: two)
        mixed.toggle(.exposure)
        #expect(mixed.state(of: .basicTone) == .mixed)
        mixed.toggle(group: .basicTone)
        #expect(mixed.state(of: .basicTone) == .on, "a click on a mixed group checks all of it")
    }

    @Test("The checklist is remembered: rows that existed keep their state, a row that arrives later takes its default")
    func checklistMemory() throws {
        // An Exposure-only registry (the S20a build) stands for "a build with fewer rows".
        let exposureOnly = SettingsRegistry(operations: [.exposure])
        var first = SettingsChecklist(registry: exposureOnly)
        first.toggle(.exposure)
        let memory = first.memory
        // The registry holds only the operations it is given (INT-3): no lens rows here.
        #expect(memory == SettingsChecklistMemory(checked: [], known: [.exposure]))
        let data = try JSONEncoder().encode(memory)
        #expect(String(decoding: data, as: UTF8.self).contains("basicTone.exposure"))
        let restored = try JSONDecoder().decode(SettingsChecklistMemory.self, from: data)
        #expect(restored == memory)
        // The same catalog opened by a build with more rows: Exposure stays unchecked (remembered),
        // the new White Balance row is checked (its default), the new Crop row is not.
        let later = SettingsChecklist(registry: Self.threeOperations(), remembered: restored)
        #expect(later.checked == [SettingsItemID("whiteBalance.test")])
        // A remembered row that this build does not have is ignored.
        let older = SettingsChecklist(registry: exposureOnly, remembered: SettingsChecklistMemory(
            checked: [SettingsItemID("gone.row"), .exposure], known: [SettingsItemID("gone.row"), .exposure]))
        #expect(older.checked == [.exposure])
        // INT-3: a catalog remembered by the Exposure-only build, opened by this one: every new row takes its default.
        let upgraded = SettingsChecklist(registry: .current, remembered: restored)
        #expect(upgraded.checked == SettingsRegistry.current.defaultItemIDs.subtracting([.exposure]))
        #expect(!upgraded.isChecked(.crop), "Crop arrives unchecked (ADR-051 item 5)")
    }

    // MARK: Kinds, labels, clipboard

    @Test("Develop batch kinds: distinct commands and history labels for assignment and per-photo Auto; labels carry immutable counts")
    func kindsAndLabels() {
        #expect(DevelopBatchKind.allCases.map(\.rawValue) == ["develop.paste", "develop.pastePrevious", "develop.sync", "develop.reset", "develop.resetToDefaults",
                                                             "develop.autoTone", "develop.rotateLeft", "develop.rotateRight", "develop.flipHorizontal", "develop.flipVertical",
                                                             "develop.lensDefaults", "develop.lensUpdate", "develop.importDefaults", "develop.cameraDefaults", "develop.updateProcess"],
                "INT-2: S16's Library turns and flips are develop batches on the one batch path; S17b adds the two lens batches; S22b Reset to Defaults; batch B1-H the import-defaults step (ADR-083 item 3); S18b (batch B1-J) Apply Camera Default to Selected; ADR-100.1 Update to Current Process")
        #expect(EditCommandKind.developBatchKinds == Set(DevelopBatchKind.allCases.map(\.rawValue)))
        #expect(EditCommandKind.all.isSuperset(of: EditCommandKind.developBatchKinds))
        #expect(DevelopBatchKind.field == "settings")
        #expect(DevelopBatchKind.paste.eventLabel(count: 1, allItems: false) == "Paste Settings")
        #expect(DevelopBatchKind.paste.batchLabel(count: 12, allItems: false) == "Paste Settings (12 Photos)")
        #expect(DevelopBatchKind.pastePrevious.eventLabel(count: 1, allItems: false) == "Paste Settings from Previous")
        #expect(DevelopBatchKind.sync.eventLabel(count: 50, allItems: false) == "Sync Settings (batch of 50)")
        #expect(DevelopBatchKind.sync.batchLabel(count: 50, allItems: false) == "Sync Settings (50 Photos)")
        #expect(DevelopBatchKind.reset.eventLabel(count: 3, allItems: true) == "Reset" && DevelopBatchKind.reset.eventLabel(count: 3, allItems: false) == "Reset Settings")
        #expect(DevelopBatchKind.reset.batchLabel(count: 1, allItems: true) == "Reset (1 Photo)")
        #expect(DevelopBatchKind.autoTone.eventLabel(count: 20, allItems: false) == "Auto Tone")
        #expect(DevelopBatchKind.autoTone.batchLabel(count: 20, allItems: false) == "Auto Tone (each of 20 Photos)")
        #expect(DevelopBatchKind.autoTone.isStreamed && !DevelopBatchKind.sync.isStreamed)
        // INT-2: the relative kinds (S16's labels), and that a preset application is not a batch kind.
        #expect(DevelopBatchKind.allCases.filter(\.isRelative) == [.rotateLeft, .rotateRight, .flipHorizontal, .flipVertical])
        #expect(DevelopBatchKind.allCases.filter(\.isRelative).allSatisfy { !$0.isStreamed })
        #expect(DevelopBatchKind.rotateLeft.eventLabel(count: 1, allItems: false) == "Rotate Left")
        #expect(DevelopBatchKind.rotateLeft.eventLabel(count: 3, allItems: false) == "Rotate Left (batch of 3)")
        #expect(DevelopBatchKind.rotateRight.batchLabel(count: 3, allItems: false) == "Rotate Right (3 Photos)")
        #expect(DevelopBatchKind.flipHorizontal.batchLabel(count: 1, allItems: false) == "Flip Horizontal (1 Photo)")
        #expect(DevelopBatchKind.flipVertical.eventLabel(count: 2, allItems: false) == "Flip Vertical (batch of 2)")
        #expect(DevelopBatchKind.rotateLeft.reportName == "Rotate" && DevelopBatchKind.flipVertical.progressVerb == "Flipping")
        #expect(DevelopBatchKind(rawValue: EditCommandKind.applyPreset) == nil && !EditCommandKind.developBatchKinds.contains(EditCommandKind.applyPreset))
        // No new history action: a develop batch item is an `edit` revision of its photo.
        #expect(Set(HistoryAction.allCases.map(\.rawValue)) == ["import", "edit", "undo", "redo", "recover", "snapshot.apply", "metadata", "variant.create"])
        #expect(Set(SettingsSkipReason.allCases.map(\.rawValue)).count == SettingsSkipReason.allCases.count)
        #expect(SettingsSkipReason.allCases.allSatisfy { SettingsItemID($0.rawValue).isValidToken && !$0.text.isEmpty })
    }

    @Test("The clipboard names what Paste will assign")
    func clipboard() throws {
        let hash = try SHA256Digest(bytes: Data(repeating: 1, count: 32))
        let source = SettingsSource(variantID: VariantID(), revisionID: RevisionID(), recipeHash: hash, recipe: Self.recipe(70), displayName: "IMG_0042.CR3")
        #expect(SettingsClipboard(source: source, items: [.exposure]).menuTitle == "Paste Settings (1 setting from IMG_0042.CR3)")
        let unnamed = SettingsSource(variantID: VariantID(), revisionID: RevisionID(), recipeHash: hash, recipe: Self.recipe(70), displayName: nil)
        #expect(SettingsClipboard(source: unnamed, items: [.exposure, SettingsItemID("b")]).menuTitle == "Paste Settings (2 settings)")
    }
}
