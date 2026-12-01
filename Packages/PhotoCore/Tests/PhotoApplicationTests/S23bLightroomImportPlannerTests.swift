import Foundation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import Testing

/// S23b: the pure planning of the Lightroom import (S23 brief sections 5–9; ADR-050.1): the
/// collection tree (only sets hold collections, cycles and over-deep nesting broken to the top
/// level, the Quick Collection only when it has photos, system collections skipped, other modules
/// labeled), smart rules through the adapter, keywords (names normalized, cycles broken, too-deep
/// ones left out), per-photo metadata and fields, memberships, history rows, offline metadata, the
/// baseline recipe and the report CSV. Every decision is a report note.
@Suite("S23b Lightroom import planner")
struct S23bLightroomImportPlannerTests {
    struct FakeAdapter: LightroomInterchangeAdapting {
        var identity: String { "fake" }
        func adaptDevelopSettings(_ lua: [UInt8], cameraModel: String?) -> LightroomDevelopAdaptation {
            LightroomDevelopAdaptation(delta: .empty, report: LightroomPhotoReport(outcome: .fully), identity: identity)
        }
        func convertSmartRule(_ lua: [UInt8]) -> LightroomSmartRuleAdaptation {
            let text = String(decoding: lua, as: UTF8.self)
            return text.contains("rating")
                ? LightroomSmartRuleAdaptation(status: .converted, ruleBytes: Data(#"{"match":"all","rules":[],"v":1}"#.utf8), unsupportedItems: [])
                : LightroomSmartRuleAdaptation(status: lua.isEmpty ? .unreadable : .unsupported, ruleBytes: Data(#"{"match":"any","rules":[],"v":1}"#.utf8),
                                               unsupportedItems: ["captureTime inLast"])
        }
        func readMetadataPacket(_ xmp: [UInt8]) -> LightroomMetadataPacketFields { .none }
        func frame(_ decoded: [UInt8]) throws -> Data { Data(decoded) }
    }

    static func collection(_ id: Int64, _ role: LightroomCollectionRole, parent: Int64? = nil, name: String = "C", members: Int = 0,
                           rule: String? = nil, origin: String? = nil) -> LightroomCollectionRecord {
        LightroomCollectionRecord(id: id, parentID: parent, name: name, role: role, origin: origin, creationID: "com.adobe.ag.x", smartRule: rule.map { Array($0.utf8) },
                                  smartRuleUnreadable: role == .smart && rule == nil, memberCount: members)
    }

    static func keyword(_ id: Int64, _ name: String, parent: Int64? = nil) -> LightroomKeywordRecord {
        LightroomKeywordRecord(id: id, parentID: parent, name: name, isPerson: false, includeOnExport: true, exportParents: true, exportSynonyms: true,
                               synonyms: [" Spaced  Synonym "])
    }

    static func structure(collections: [LightroomCollectionRecord], keywords: [LightroomKeywordRecord] = []) -> LightroomCatalogStructure {
        LightroomCatalogStructure(identity: LightroomCatalogIdentity(value: "lr:x", source: .storeProvider), roots: [], folders: [], collections: collections,
                                  keywords: keywords, photoCount: 0, masterCount: 0, stackCount: 0)
    }

    @Test("collections: parents first; only sets hold collections; cycles to the top level; quick only with photos; system skipped; modules labeled")
    func collections() throws {
        let plan = LightroomImportPlanner.planStructure(Self.structure(collections: [
            Self.collection(10, .set, name: "Set"),
            Self.collection(11, .regular, parent: 10, name: "Inside"),
            Self.collection(12, .regular, parent: 11, name: "Under a collection"),
            Self.collection(13, .set, parent: 14, name: "Cycle A"),
            Self.collection(14, .set, parent: 13, name: "Cycle B"),
            Self.collection(15, .quick, members: 0),
            Self.collection(16, .quick, members: 2),
            Self.collection(17, .internalSystem),
            Self.collection(18, .otherModule, name: "Album", origin: "Book"),
            Self.collection(19, .smart, parent: 10, name: "Good", rule: "s = { rating }"),
            Self.collection(20, .smart, name: "Recent", rule: "s = { inLast }"),
            Self.collection(21, .regular, name: "  "),
        ]), adapter: FakeAdapter())
        let byID = Dictionary(uniqueKeysWithValues: plan.collections.map { ($0.lrID, $0) })
        #expect(byID[15] == nil && byID[17] == nil, "the empty quick collection and system collections are not imported")
        #expect(byID[16]?.name == LightroomImportPlanner.quickCollectionName && byID[16]?.kind == .manual)
        #expect(byID[11]?.parentLRID == 10 && byID[12]?.parentLRID == nil, "a collection is not a parent")
        #expect([byID[13]?.parentLRID, byID[14]?.parentLRID].compactMap { $0 }.count == 1, "the cycle is broken at one set")
        #expect(byID[18]?.kind == .manual && byID[18]?.source == "Book")
        #expect(byID[19]?.kind == .smart && byID[19]?.ruleStatus == .converted && byID[19]?.lrRule != nil)
        #expect(byID[20]?.ruleStatus == .unsupported && byID[20].map { String(decoding: $0.ruleBytes!, as: UTF8.self) } == #"{"match":"any","rules":[],"v":1}"#)
        #expect(byID[21]?.name == LightroomImportPlanner.untitledCollection)
        // Parents come before children.
        let order = plan.collections.map(\.lrID)
        let set = try #require(order.firstIndex(of: 10)), inside = try #require(order.firstIndex(of: 11))
        #expect(set < inside)
        #expect(plan.notes.contains { $0.contains("Quick Collection is empty") })
        #expect(plan.notes.contains { $0.contains("cannot express exactly") })
        #expect(plan.notes.contains { $0.contains("Book module") })
    }

    @Test("keywords: normalized names and synonyms, parents first, a cycle broken to the top level, invalid names left out with their children")
    func keywords() {
        let plan = LightroomImportPlanner.planStructure(Self.structure(collections: [], keywords: [
            Self.keyword(3, "Kyoto", parent: 2), Self.keyword(2, "Japan", parent: 1), Self.keyword(1, "  Places "),
            Self.keyword(5, "A", parent: 6), Self.keyword(6, "B", parent: 5),
            Self.keyword(7, "\u{0007}bell"), Self.keyword(8, "Child of invalid", parent: 7),
        ]), adapter: FakeAdapter())
        let order = plan.keywords.map(\.id)
        #expect(order.firstIndex(of: 1)! < order.firstIndex(of: 2)! && order.firstIndex(of: 2)! < order.firstIndex(of: 3)!)
        #expect(plan.keywords.first { $0.id == 1 }?.name == "Places")
        #expect(plan.keywords.first { $0.id == 1 }?.synonyms == ["Spaced Synonym"])
        #expect(!order.contains(7) && !order.contains(8))
        let cycle = plan.keywords.filter { [5, 6].contains($0.id) }
        #expect(cycle.count == 2 && cycle.filter { $0.parentID == nil }.count == 1)
        #expect(plan.notes.contains { $0.contains("cycle") })
    }

    static func record(pick: Double? = 0, rating: Double? = nil, label: String? = nil, caption: String? = nil, copyright: String? = nil,
                       memberships: [LightroomMembershipRecord] = [], history: [LightroomHistoryStepRecord] = [], gps: Bool = false) -> LightroomPhotoImportRecord {
        LightroomPhotoImportRecord(
            id: 1, globalID: "G", masterID: nil, masterGlobalID: nil, copyName: nil, file: nil, fileFormat: "RAW", captureTime: nil, orientation: "AB", width: 10,
            height: 10, rating: rating, pick: pick, colorLabel: label, develop: .absent, keywordIDs: [], memberships: memberships, caption: caption,
            copyright: copyright, hasGPS: gps, metadataPacket: .absent, snapshots: [], history: history
        )
    }

    @Test("flag, rating and label: Lightroom's encodings; a custom label text maps only through the options; odd values are noted")
    func metadata() {
        var report = LightroomPhotoReport(outcome: .fully)
        let mapped = LightroomImportPlanner.metadata(of: Self.record(pick: -1, rating: 4, label: "Approved"), labels: ["Approved": .green], report: &report)
        #expect(mapped.pick == .rejected && mapped.rating.stars == 4 && mapped.label == .green && report.notes.isEmpty)
        let odd = LightroomImportPlanner.metadata(of: Self.record(pick: 0.5, rating: 2.5, label: "To Print"), labels: [:], report: &report)
        #expect(odd.pick == .unflagged && odd.rating.stars == 0 && odd.label == ColorLabel.none)
        #expect(report.notes.count == 3)
        #expect(LightroomImportPlanner.metadata(of: Self.record(pick: nil, rating: nil, label: "Purple"), labels: [:], report: &report).label == .purple)
    }

    @Test("fields: IPTC caption and copyright win over the packet; text over the bound is not imported (noted, never cut); GPS stays in the packet")
    func fields() {
        var report = LightroomPhotoReport(outcome: .fully)
        let packet = LightroomMetadataPacketFields(fields: [.caption: "from packet", .title: "Title"], hasGPS: true, otherProperties: 2, unreadable: false)
        let fields = LightroomImportPlanner.fields(of: Self.record(caption: " A caption ", copyright: String(repeating: "x", count: 2001)), packet: packet, report: &report)
        #expect(fields[.caption] == "A caption" && fields[.title] == "Title" && fields[.copyright] == nil)
        #expect(report.notes.contains { $0.contains("copyright is longer than") })
        #expect(report.notes.contains { $0.contains("GPS coordinates: kept with the imported Lightroom metadata") })
        #expect(report.notes.contains { $0.contains("other IPTC/XMP metadata: kept with the imported Lightroom metadata") })
    }

    @Test("memberships deduplicated with their ranks; history rows keep names and dates, unreadable steps noted")
    func membershipsAndHistory() throws {
        let record = Self.record(memberships: [LightroomMembershipRecord(collectionID: 5, position: 2), LightroomMembershipRecord(collectionID: 5, position: 3),
                                               LightroomMembershipRecord(collectionID: 6, position: nil)],
                                 history: [LightroomHistoryStepRecord(name: "Import", dateCreated: 1.5, settingsSHA256: try SHA256Digest(bytes: [UInt8](repeating: 1, count: 32)),
                                                                      failureKind: nil),
                                           LightroomHistoryStepRecord(name: nil, dateCreated: nil, settingsSHA256: nil, failureKind: "integrity")])
        #expect(LightroomImportPlanner.memberships(of: record, ranks: [5: 7]) == [LightroomMembershipCommit(lrCollectionID: 5, position: 7),
                                                                                    LightroomMembershipCommit(lrCollectionID: 6, position: 0)])
        var report = LightroomPhotoReport(outcome: .fully)
        let rows = LightroomImportPlanner.history(of: record, report: &report)
        #expect(rows.map(\.name) == ["Import", "Untitled step"] && rows.map(\.position) == [0, 1] && rows[0].stepDate == "1.500" && rows[1].stepDate == nil)
        #expect(report.notes.contains { $0.contains("1 Lightroom history steps could not be read") })
    }

    @Test("offline metadata is version 1 with Lightroom's dimensions and no private key; the baseline recipe applies the delta on the provider default")
    func metadataAndRecipe() throws {
        let json = try LightroomImportPlanner.offlineMetadataJSON(width: 6960, height: 4640, typeIdentifier: "public.camera-raw-image", fileName: "SYN_0001.CR3")
        #expect(String(decoding: json, as: UTF8.self)
            == #"{"dimensionsSource":"lightroomCatalog","height":4640,"originalFileName":"SYN_0001.CR3","typeIdentifier":"public.camera-raw-image","v":1,"width":6960}"#)
        let asset = AssetID()
        let neutral = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: .empty)
        #expect(try neutral.encoded() == (try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset))), "no delta: exactly the S03 baseline bytes")
        let edited = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: PresetRecipeDelta(exposure: try ExposureValue(hundredths: 35)))
        #expect(edited.exposure.hundredths == 35 && !edited.providerConfig.isPinned)
        #expect(try LightroomImportPlanner.recipe(assetID: asset, kind: .rendered, delta: .empty).providerConfig.isRendered)
    }

    /// A codec whose write-time gate refuses every recipe that holds an operation (the neutral baseline passes).
    struct RefusingCodec: RecipeCodec {
        func decode(_ bytes: Data, ownerAssetID: AssetID, context: RecipeDecodeContext) throws(PhotoError) -> DevelopRecipe {
            let recipe = try FakeRecipeCodec().decode(bytes, ownerAssetID: ownerAssetID, context: context)
            guard recipe.values == DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: ownerAssetID), exposure: .zero).values else {
                throw PhotoError(.invalidInput, safeDiagnostic: "refused by the test gate")
            }
            return recipe
        }
    }

    // Batch B1-I (decided work A): the baseline of a Lightroom photo takes the steps a sidecar's takes.
    @Test("imported grain is grain v4 with the fixed seed on every variant (ADR-103, Lightroom's rule); no grain, no seed")
    func grainSeed() throws {
        let asset = AssetID(), first = VariantID(), second = VariantID()
        let grain = PresetRecipeDelta(settings: [PresetFieldTable.grainPath(.amount): .integer(30)])
        let one = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: grain, variantID: first)
        let two = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: grain, variantID: second)
        #expect(one.values.grain[.amount] == 30 && one.values.grain.seed == GrainSeed.newOperation(for: first) && one.values.grain.version == GrainValues.algorithmVersion)
        #expect(two.values.grain.seed == GrainSeed.lightroomLike && two.values.grain == one.values.grain, "two photos, the same grain")
        #expect(one.disallowedOperationKinds.isEmpty, "upgraded to the graph that declares grain")
        let plain = try LightroomImportPlanner.recipe(
            assetID: asset, kind: .raw, delta: PresetRecipeDelta(exposure: try ExposureValue(hundredths: 20)), variantID: first
        )
        #expect(plain.values.grain.seed == nil && plain.exposure.hundredths == 20)
    }

    // Orchestrator decision 10 (batch B1-H), adopted for Lightroom state at the B1-I merge; ADR-144 F1 (2026-11-24) made it a
    // subset: every baseline that holds settings is pinned to the photo's resolved decoder, Luminance included.
    @Test("a baseline that applies Luminance noise reduction is pinned to the decoder it was accepted for; F1: so is any baseline with settings, never a neutral one")
    func luminancePin() throws {
        let asset = AssetID(), variant = VariantID()
        let pin = DecoderPin(providerID: "apple.coreimage.raw", decoderVersion: "8")
        let luminance = PresetRecipeDelta(settings: [PresetFieldTable.noisePath(.luminance): .integer(30)])
        let pinned = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: luminance, variantID: variant, pin: pin)
        #expect(pinned.providerConfig.isPinned && pinned.providerConfig.decoderVersion == "8")
        #expect(pinned.values.noiseReduction[.luminance] == 30)
        // No resolved decoder: the coordinator never passes a Luminance value then (the adapter lists it instead).
        // ADR-144 F1: another setting is an edit revision too, pinned to the resolved decoder (before F1 it stayed unpinned).
        let color = PresetRecipeDelta(settings: [PresetFieldTable.noisePath(.color): .integer(60)])
        #expect(try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: color, variantID: variant, pin: pin).providerConfig.isPinned)
        #expect(try !LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: color, variantID: variant).providerConfig.isPinned)
        let off = PresetRecipeDelta(settings: [PresetFieldTable.noisePath(.luminance): .integer(0)])
        #expect(try !LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: off, variantID: variant, pin: pin).providerConfig.isPinned)
        #expect(try !LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: .empty, variantID: variant, pin: pin).providerConfig.isPinned)
        #expect(LightroomImportPlanner.luminanceFieldName == "LuminanceSmoothing")
    }

    // Orchestrator decision 1 (the rule of a sidecar): Lightroom's switch on gets the photo's own matched profile.
    @Test("a matched profile joins the imported state only with Lightroom's switch on, and keeps Lightroom's switch and amounts")
    func lensProfileInTheImportedState() throws {
        let asset = AssetID(), variant = VariantID()
        let matched = try S17bLensCommandsTests.assignment()
        let on = PresetRecipeDelta(settings: [PresetFieldTable.lensEnablePath: .integer(1)])
        let assigned = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: on, variantID: variant, lens: matched)
        #expect(assigned.lensProfile.enabled && assigned.lensProfile.profile == matched.profile && assigned.lensProfile.resolved == matched.resolved)
        #expect(assigned.disallowedOperationKinds.isEmpty)
        let stored = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: on, variantID: variant, lens: nil)
        #expect(stored.lensProfile.enabled && stored.lensProfile.profile == nil, "no match: the switch is stored")
        // Lightroom's switch off (or not stated): never a profile, whatever matched.
        let exposure = PresetRecipeDelta(exposure: try ExposureValue(hundredths: 20))
        let untouched = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: exposure, variantID: variant, lens: matched)
        #expect(!untouched.lensProfile.enabled && untouched.lensProfile.profile == nil)
        #expect(!LightroomImportPlanner.LensProfile.deferredEntry.contains("Adobe") && !LightroomImportPlanner.LensProfile.assigned.contains("Adobe"))
    }

    // Orchestrator decision 2026-10-12: a virtual copy shares its master's file and reuses its match.
    @Test("a virtual copy takes its master's matched profile with its own switch and amounts; an unmatched, deferred or switched-off master gives the copy that line")
    func virtualCopyLensProfile() throws {
        typealias Words = LightroomImportPlanner.LensProfile
        let asset = AssetID()
        let matched = try S17bLensCommandsTests.assignment()
        let on = PresetRecipeDelta(settings: [PresetFieldTable.lensEnablePath: .integer(1)])
        let master = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: on, variantID: VariantID(), lens: matched)
        let fromMaster = LightroomImportPlanner.copyLensPart(masterRecipe: master, masterReport: LightroomPhotoReport(outcome: .fully, notes: [Words.assigned]))
        #expect(fromMaster.assignment == matched && fromMaster.note == Words.copyAssigned && !fromMaster.deferred)
        // The copy's own amount (80) and switch stay; the profile is the master's.
        let copyDelta = PresetRecipeDelta(settings: [PresetFieldTable.lensEnablePath: .integer(1), PresetFieldTable.lensScalePath(.distortion): .integer(80)])
        let copy = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: copyDelta, variantID: VariantID(), lens: fromMaster.assignment)
        #expect(copy.lensProfile.profile == master.lensProfile.profile && copy.lensProfile.resolved == master.lensProfile.resolved)
        #expect(copy.lensProfile.enabled && copy.lensProfile.scales != master.lensProfile.scales)
        // A copy whose own switch is off never gets the profile.
        let offCopy = try LightroomImportPlanner.recipe(
            assetID: asset, kind: .raw, delta: PresetRecipeDelta(exposure: try ExposureValue(hundredths: 10)), variantID: VariantID(), lens: fromMaster.assignment
        )
        #expect(offCopy.lensProfile.profile == nil)
        let unmatched = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: on, variantID: VariantID())
        let none = LightroomImportPlanner.copyLensPart(masterRecipe: unmatched, masterReport: LightroomPhotoReport(outcome: .partial, notes: [Words.noneAvailable]))
        #expect(none.assignment == nil && none.note == Words.noneAvailable && !none.deferred)
        let waiting = LightroomImportPlanner.copyLensPart(
            masterRecipe: unmatched, masterReport: LightroomPhotoReport(outcome: .partial, deferred: [Words.deferredEntry], offline: true, notes: [Words.whenOnline])
        )
        #expect(waiting.assignment == nil && waiting.note == Words.whenOnline && waiting.deferred)
        // ADR-115 area review GJ M-4: a master online whose decoder lens state could not be read: the copy says the same,
        // not deferred (nothing waits for an original that is online).
        let unknown = LightroomImportPlanner.copyLensPart(
            masterRecipe: unmatched, masterReport: LightroomPhotoReport(outcome: .partial, notes: [Words.decoderLensUnknown])
        )
        #expect(unknown.assignment == nil && unknown.note == Words.decoderLensUnknown && !unknown.deferred)
        #expect(Words.decoderLensUnknown != Words.whenOnline)
        let neutral = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: .empty, variantID: VariantID())
        let switchedOff = LightroomImportPlanner.copyLensPart(masterRecipe: neutral, masterReport: LightroomPhotoReport(outcome: .fully))
        #expect(switchedOff.assignment == nil && switchedOff.note == Words.virtualCopy && !switchedOff.deferred)
        #expect(LightroomImportPlanner.copyLensPart(masterRecipe: nil, masterReport: nil).note == Words.virtualCopy)
    }

    @Test("settings waiting for the original: the lens entry, or Luminance of an offline photo; nothing else")
    func waitsForOriginal() {
        let lens = LightroomPhotoReport(outcome: .partial, deferred: [LightroomImportPlanner.LensProfile.deferredEntry])
        let luminanceOffline = LightroomPhotoReport(outcome: .partial, deferred: [LightroomImportPlanner.luminanceFieldName], offline: true)
        let luminanceOnline = LightroomPhotoReport(outcome: .partial, deferred: [LightroomImportPlanner.luminanceFieldName])
        let spots = LightroomPhotoReport(outcome: .partial, deferred: ["RetouchAreas (2 spots, Beta 2)"], offline: true)
        #expect(lens.waitsForOriginal && luminanceOffline.waitsForOriginal)
        #expect(!luminanceOnline.waitsForOriginal && !spots.waitsForOriginal && !LightroomPhotoReport(outcome: .fully, offline: true).waitsForOriginal)
    }

    @Test("the declared size in the displayed orientation: EXIF 5…8 swap the sides; it names the orientation (crs-map/7); an unknown size gives none")
    func geometrySource() {
        #expect(LightroomImportPlanner.geometrySource(width: 6960, height: 4640, orientation: 1)
            == GeometrySourceSize(width: 6960, height: 4640, sensorOrientation: .up))
        #expect(LightroomImportPlanner.geometrySource(width: 6960, height: 4640, orientation: 6)
            == GeometrySourceSize(width: 4640, height: 6960, sensorOrientation: .right))
        #expect(LightroomImportPlanner.geometrySource(width: 6960, height: 4640, orientation: 8)
            == GeometrySourceSize(width: 4640, height: 6960, sensorOrientation: .left))
        #expect(LightroomImportPlanner.geometrySource(width: 0, height: 4640, orientation: 1) == nil)
    }

    @Test("E-LRP F3/F4: a catalog photo placed with orientation 8 takes Lightroom's crop and Transform from the sensor frame")
    func sensorFrameNumbers() throws {
        let fields = LightroomCropFields(hasCrop: true, left: 0, top: 0, right: 1, bottom: 1, angle: 7.5)
        let delta = PresetRecipeDelta(settings: [
            PresetFieldTable.cropPath: .crop(try #require(CropXMPMapping.presetCrop(fields))),
            PresetFieldTable.perspectivePath(.aspect): .integer(-50),
        ])
        let source = LightroomImportPlanner.geometrySource(width: 6960, height: 4640, orientation: 8)
        let values = delta.applied(to: DevelopValues.identity, geometrySource: source)
        // Lightroom's export of this crop on an orientation-8 R7 file (batch 2, V1): 3,243 × 6,593.
        let size = GeometryPlan.cropSize(values.crop, sourceWidth: 4640, sourceHeight: 6960)
        #expect(abs(size.width - 3243) <= 1 && abs(size.height - 6593) <= 1, "\(size)")
        // Lightroom's Aspect −50 on such a file narrows the displayed width (batch 2, K2): our Aspect +50.
        #expect(values.perspective.aspect == 50)
    }

    // ADR-129 item 6 (S23 virtual-copy frame). Before it the coordinator gave a virtual copy, and a variant of an asset
    // already in the catalog, no frame (source nil): the copy's crop was kept as Lightroom wrote it, in the unrotated
    // sensor frame, while its master's was turned through the orientation. The coordinator now takes every photo's frame
    // from geometrySource(for:placedOn:), the copy's from its master's `assets` row (LightroomAssetFrame), so this test
    // states the rule the coordinator applies; the hosted import of the synthetic catalog (copy 115 of photo 110,
    // lr_import_oracle.py V-L3-developFields) checks the wiring end to end.
    @Test("ADR-129 item 6: a rotated master and its virtual copy with the same Lightroom crop get the same crop, turned from the sensor frame")
    func copyTakesMastersFrame() throws {
        // Photo 110 of the synthetic catalog: 6,960 × 4,640, Lightroom orientation BC (EXIF 6), a 0° crop in the sensor frame.
        let fields = LightroomCropFields(hasCrop: true, left: 0.1, top: 0.2, right: 0.7, bottom: 0.9, angle: 0)
        let delta = PresetRecipeDelta(settings: [PresetFieldTable.cropPath: .crop(try #require(CropXMPMapping.presetCrop(fields)))])
        let orientation = try #require(LightroomFieldMapping.orientation("BC"))
        let asset = AssetID()
        let master = LightroomVariantPlacement.newAsset(
            assetID: asset, original: .offline(lrRootID: 2, relativePath: "SYN_0010.CR3", fileName: "SYN_0010.CR3", md5: nil),
            width: 6960, height: 4640, orientation: orientation.value, captureTime: nil, metadataJSON: Data()
        )
        // What the window commit writes to the master's `assets` row, so what the store reads back for its copy.
        let placed = try #require(LightroomAssetFrame(newAsset: master))
        #expect(placed == LightroomAssetFrame(width: 6960, height: 4640, orientation: 6))
        let copy = LightroomVariantPlacement.virtualCopy(masterGlobalID: "G-110", preferredLabel: "")
        let masterFrame = try #require(LightroomImportPlanner.geometrySource(for: master, placedOn: nil))
        let copyFrame = LightroomImportPlanner.geometrySource(for: copy, placedOn: placed)
        #expect(masterFrame == GeometrySourceSize(width: 4640, height: 6960, sensorOrientation: .right))
        #expect(copyFrame == masterFrame, "the copy's frame is its master's")

        let masterCrop = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: delta, variantID: VariantID(), source: masterFrame).values.crop
        let copyCrop = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: delta, variantID: VariantID(), source: copyFrame).values.crop
        #expect(copyCrop == masterCrop, "the same Lightroom crop gives the copy its master's crop")
        // Turned: the sensor-frame 0.1…0.7 × 0.2…0.9 shown through EXIF 6 is 0.1…0.8 × 0.1…0.7 (lr_import_oracle.sensor_crop).
        let edges = [masterCrop.left, masterCrop.top, masterCrop.right, masterCrop.bottom]
        #expect(zip(edges, [100_000, 100_000, 800_000, 700_000]).allSatisfy { abs($0 - $1) <= 1 }, "\(masterCrop)")
        #expect(masterCrop.angleHundredths == 0 && masterCrop.dihedral == .identity)
        // The defect: without a frame (what the coordinator gave a copy) the crop stays as Lightroom wrote it, unlike its master's.
        let unframed = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: delta, variantID: VariantID(), source: nil).values.crop
        #expect(zip([unframed.left, unframed.top, unframed.right, unframed.bottom], [100_000, 200_000, 700_000, 900_000]).allSatisfy { abs($0 - $1) <= 1 })
        #expect(unframed != masterCrop)

        // A variant of an asset already in the catalog (or planned earlier in the window) takes that asset's frame likewise.
        let variant = LightroomVariantPlacement.existingAsset(assetID: asset, preferredLabel: "Lightroom", fileName: "SYN_0010.CR3")
        #expect(LightroomImportPlanner.geometrySource(for: variant, placedOn: placed) == masterFrame)
        // An unknown frame gives none (the coordinator then reports placedFrameUnknownNote); a new asset needs none.
        #expect(LightroomImportPlanner.geometrySource(for: copy, placedOn: nil) == nil)
        #expect(LightroomImportPlanner.geometrySource(for: master, placedOn: LightroomAssetFrame(width: 10, height: 10, orientation: 1)) == masterFrame)
        #expect(LightroomAssetFrame(newAsset: copy) == nil && LightroomAssetFrame(newAsset: variant) == nil)
    }

    @Test("a recipe the write-time gate refuses never stops the import: the result is a failure the caller turns into the neutral baseline and an editsBlocked report")
    func recipeGate() throws {
        let asset = AssetID(), variant = VariantID()
        let delta = PresetRecipeDelta(exposure: try ExposureValue(hundredths: 35))
        // The real shape: accepted by a codec that reads it back.
        let accepted = LightroomImportPlanner.baselineBytes(assetID: asset, variantID: variant, kind: .raw, delta: delta, source: nil, codec: FakeRecipeCodec())
        let bytes = try accepted.get()
        #expect(try FakeRecipeCodec().decode(bytes, ownerAssetID: asset, context: .write).exposure.hundredths == 35)
        // Refused: a failure, not a throw; the neutral baseline still passes the same gate.
        let refused = LightroomImportPlanner.baselineBytes(assetID: asset, variantID: variant, kind: .raw, delta: delta, source: nil, codec: RefusingCodec())
        guard case .failure(let error) = refused else {
            Issue.record("the gate's refusal is reported")
            return
        }
        #expect(error.code == .invalidInput)
        let neutral = try LightroomImportPlanner.baselineBytes(assetID: asset, variantID: variant, kind: .raw, delta: .empty, source: nil, codec: RefusingCodec()).get()
        #expect(neutral == (try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset))))
        let report = LightroomImportPlanner.refusedByRecipeGate(
            LightroomPhotoReport(outcome: .partial, applied: ["Exposure2012"], unsupported: ["Dehaze"], masksPending: ["radial": 1], offline: true)
        )
        #expect(report.outcome == .editsBlocked && report.applied.isEmpty)
        #expect(report.unsupported == ["Dehaze", "Exposure2012"], "what would have been applied is listed, never dropped")
        #expect(report.masksPending == ["radial": 1] && report.offline)
        #expect(report.notes == [LightroomImportPlanner.recipeRefusedNote])
    }

    @Test("the report CSV: one row per photo, file names only, neutralized text, skipped reasons and notes; RFC 4180 quoting")
    func csv() throws {
        let intent = LightroomImportIntent(
            importID: LightroomImportID(), catalogFileName: "My Catalog.lrcat", identity: LightroomCatalogIdentity(value: "lr:x", source: .storeProvider),
            databaseVersion: "1504001", cameraRawVersion: nil, sourceSHA256: try SHA256Digest(bytes: [UInt8](repeating: 0, count: 32)), openMode: .immutable,
            options: LightroomImportOptions(roots: [], labelMapping: [])
        )
        let summary = LightroomImportSummary(
            importID: intent.importID, jobID: JobID(), jobState: "completed", generation: 0, phase: .finished, intent: intent, lastCommittedIDLocal: 2,
            lastCommittedStackID: nil, importedVariants: 1, skipped: [.notAPhoto: 2], outcomes: [.partial: 1], offlineAssets: 1, stacks: 0, collections: 0,
            keywords: 0, historyRows: 0, snapshots: 0, masksPending: 3, notes: ["=cmd note"]
        )
        let report = LightroomPhotoReport(outcome: .partial, applied: ["Exposure2012"], deferred: ["Contrast2012 (S09)"], masksPending: ["radial": 2, "ai.subject": 1],
                                          offline: true, variantOf: "IMG_1.CR3", notes: ["a, quoted \"note\""])
        let text = LightroomImportReportCSV.render(summary: summary, rows: [LightroomReportRow(lrGlobalID: "G-1", fileName: "SYN_0001.CR3", variantLabel: "",
                                                                                              report: report)])
        let lines = text.components(separatedBy: "\r\n")
        #expect(lines[0] == LightroomImportReportCSV.header.joined(separator: ","))
        #expect(lines[1].hasPrefix("G-1,SYN_0001.CR3,,partial,Exposure2012,,Contrast2012 (S09),ai.subject=1; radial=2,,,,yes,"))
        #expect(lines[1].contains("\"added as a variant of IMG_1.CR3; a, quoted \"\"note\"\"\""))
        #expect(lines.contains { $0.contains("skipped:notAPhoto") && $0.contains("2 photos") })
        #expect(lines.contains { $0.contains("'=cmd note") }, "a leading formula character is neutralized")
        #expect(LightroomImportReportCSV.suggestedFileName(for: summary) == "My Catalog import report.csv")
        #expect(LightroomImportProgressText.window(3, of: 10, photos: 96) == "Window 3 of 10 · 96 photos")
    }

    // MARK: Follow-up round 2

    /// Item 2: texts bounded the way SQLite's CHECK counts them.
    @Test("stored texts are bounded in Unicode scalars (as SQLite counts), never in characters, and lose U+0000; whole characters when one fits")
    func storedTextBound() {
        // One character of 1 + 40 scalars: 1,024 characters of it are 41,984 scalars.
        let heavy = String(repeating: "e" + String(repeating: "\u{0301}", count: 40), count: 1024)
        #expect(heavy.count == 1024 && LightroomStoredText.length(heavy) == 41_984)
        let cut = LightroomStoredText.prefix(heavy, maximumScalars: 1024)
        #expect(LightroomStoredText.length(cut) <= 1024 && LightroomStoredText.length(cut) == 984, "24 whole characters of 41 scalars")
        #expect(LightroomStoredText.prefix("\u{0}abc", maximumScalars: 64) == "abc")
        #expect(!LightroomStoredText.fits("\u{0}abc", maximumScalars: 64) && !LightroomStoredText.fits("", maximumScalars: 64))
        let single = "a" + String(repeating: "\u{0301}", count: 300)
        #expect(LightroomStoredText.length(LightroomStoredText.prefix(single, maximumScalars: 128)) == 128, "a character longer than the bound is cut inside")
        #expect(LightroomStoredText.prefix(heavy, maximumScalars: 1024) == LightroomStoredText.prefix(heavy, maximumScalars: 1024))
        // History names and report entries use the bound.
        var report = LightroomPhotoReport(outcome: .fully)
        let rows = LightroomImportPlanner.history(of: Self.record(history: [LightroomHistoryStepRecord(name: heavy, dateCreated: nil, settingsSHA256: nil,
                                                                                                         failureKind: "integrity")]), report: &report)
        #expect(LightroomStoredText.length(rows[0].name) <= 1024 && !rows[0].name.isEmpty)
        #expect(LightroomPhotoReport.bounded([heavy]).allSatisfy { LightroomStoredText.length($0) <= LightroomPhotoReport.maximumEntryScalars })
    }

    /// Item 2: `lightroom_import_map.detail` is bounded before the transaction.
    @Test("a hostile per-photo report is stored within 61,440 bytes: whole entries in one fixed order, then one \"+N more\" count line per list that lost entries")
    func reportStorageBound() throws {
        // Seven lists of 64 entries of 128 scalars, each a control character (6 bytes in JSON): about 344 KB unbounded.
        func list(_ tag: String) -> [String] {
            (0..<64).map { index in tag + String(index) + String(repeating: "\u{1}", count: 120) }
        }
        let hostile = LightroomPhotoReport(
            outcome: .partial, applied: list("a"), substituted: list("s"), deferred: [LightroomImportPlanner.LensProfile.deferredEntry] + list("d"),
            unsupported: list("u"), defaultAssumed: list("x"), unverifiedMapping: list("v"), masksPending: ["radial": 3, "ai.subject": 2], offline: true,
            variantOf: String(repeating: "n", count: 5000), notes: list("n")
        )
        #expect((try CanonicalJSON.encode(hostile)).count > 300_000)
        let (stored, json) = try hostile.storageBounded()
        #expect(json.count <= LightroomPhotoReport.maximumStoredBytes && json.count > LightroomPhotoReport.maximumStoredBytes - 1_000)
        #expect(json == (try CanonicalJSON.encode(stored)), "the bytes are the stored report's own encoding")
        #expect(try hostile.storageBounded().json == json, "the same report always gives the same bytes")
        // Never cut: the outcome, the mask counts (masks_pending is their sum), offline; the lens entry comes first.
        #expect(stored.outcome == .partial && stored.masksPending == hostile.masksPending && stored.offline)
        #expect(stored.deferred.first == LightroomImportPlanner.LensProfile.deferredEntry && stored.waitsForOriginal)
        #expect(stored.variantOf.map(LightroomStoredText.length) == 1024)
        // One fixed sequence: lists in order, whole entries; the first that does not fit and every later one are left out.
        let lists = LightroomPhotoReport.storageOrder.map { stored[keyPath: $0] }
        let originals = LightroomPhotoReport.storageOrder.map { hostile[keyPath: $0] }
        var cutSeen = false
        for (kept, original) in zip(lists, originals) {
            let counted = kept.last.map(LightroomPhotoReport.isMoreLine) ?? false
            let entries = counted ? Array(kept.dropLast()) : kept
            #expect(entries == Array(original.prefix(entries.count)), "whole entries, in their order")
            #expect(kept.filter(LightroomPhotoReport.isMoreLine).count == (counted ? 1 : 0), "at most one count line, last")
            if counted { #expect(kept.last == LightroomPhotoReport.moreLine(original.count - entries.count)) }
            if cutSeen { #expect(entries.isEmpty, "after the cut list every list holds only its count line") }
            if counted { cutSeen = true }
            #expect(kept.count <= LightroomPhotoReport.maximumEntries)
        }
        #expect(cutSeen && lists[0].count > 1)
        // A report within the bound is stored as encoded, with no count line.
        let small = LightroomPhotoReport(outcome: .fully, applied: ["Exposure2012"], notes: ["a note"])
        #expect(try small.storageBounded().json == (try CanonicalJSON.encode(small)))
        // Lightroom's own text never reads as a count line.
        #expect(LightroomPhotoReport.bounded(["+3 more", "+0 more", "Exposure2012"]) == ["'+3 more", "+0 more", "Exposure2012"])
        #expect(LightroomPhotoReport.isMoreLine("+12 more") && !LightroomPhotoReport.isMoreLine("+012 more") && !LightroomPhotoReport.isMoreLine("+ more"))
        // A list set directly (not through `bounded`) is bounded in the stored form all the same.
        var raw = LightroomPhotoReport(outcome: .fully)
        raw.unsupported = ["+2 more", String(repeating: "x", count: 500)]
        #expect(try raw.storageBounded().report.unsupported == ["'+2 more", String(repeating: "x", count: 128)])
    }

    @Test("the stored report at the bound: within it nothing is cut; one note over it keeps every other entry and ends the notes with \"+N more\"")
    func reportStorageAtTheBound() throws {
        let maximum = LightroomPhotoReport.maximumStoredBytes
        func heavy(_ tag: String, _ index: Int) -> String { tag + String(index) + String(repeating: "\u{1}", count: 110) }
        let applied = (0..<64).map { heavy("a", $0) }
        let deferred = (0..<20).map { heavy("d", $0) }
        func report(_ notes: [String]) -> LightroomPhotoReport {
            LightroomPhotoReport(outcome: .partial, applied: applied, deferred: deferred, notes: notes)
        }
        // Plain notes of 128 scalars, added until the encoding passes the bound.
        var notes: [String] = []
        while notes.count < 64, (try CanonicalJSON.encode(report(notes))).count <= maximum {
            notes.append(String(format: "note %03d ", notes.count) + String(repeating: "n", count: 119))
        }
        let over = report(notes)
        #expect(try CanonicalJSON.encode(over).count > maximum, "the last note passes the bound")
        let within = report(Array(notes.dropLast()))
        #expect(try within.storageBounded().report == within, "at the bound nothing is cut")
        let (stored, json) = try over.storageBounded()
        #expect(json.count <= maximum)
        #expect(stored.applied == applied && stored.deferred == deferred, "the lists before the notes are whole")
        let line = try #require(stored.notes.last)
        #expect(line == LightroomPhotoReport.moreLine(1) || line == LightroomPhotoReport.moreLine(2), "one or two notes left out (room for the count line)")
        #expect(Array(stored.notes.dropLast()) == Array(notes.prefix(stored.notes.count - 1)))
    }

    /// Item 4: a path is stored exactly or not at all.
    @Test("an original's relative path over 4,096 or file name over 1,024 scalars is not storable (skipped as pathTooLong, never cut)")
    func longPaths() {
        func file(_ path: String, _ name: String) -> LightroomPhotoFile {
            LightroomPhotoFile(rootID: 1, folderID: 1, relativePath: path + name, fileName: name, md5: nil)
        }
        let folder4090 = String(repeating: "f", count: 4089) + "/"
        #expect(LightroomOriginalPath.isStorable(file(folder4090, "A.CR3")), "4,095 scalars")
        #expect(LightroomOriginalPath.isStorable(file(folder4090, "AB.CR3")), "4,096 scalars")
        #expect(!LightroomOriginalPath.isStorable(file(folder4090, "ABC.CR3")), "4,097 scalars")
        #expect(!LightroomOriginalPath.isStorable(file("", String(repeating: "n", count: 1021) + ".CR3")), "a 1,025-scalar file name")
        #expect(LightroomOriginalPath.isStorable(file("", String(repeating: "n", count: 1020) + ".CR3")))
        // Counted in scalars: 1,000 characters of 5 scalars each are 5,000.
        #expect(!LightroomOriginalPath.isStorable(file(String(repeating: "e\u{0301}\u{0302}\u{0303}\u{0304}", count: 1000) + "/", "A.CR3")))
        #expect(LightroomSkipReason(rawValue: "pathTooLong") == .pathTooLong)
        #expect(LightroomImportProgressText.skipReason(.pathTooLong).contains("4,096"))
    }

    /// Item 5: unique names among siblings in linear time.
    @Test("10,000 sibling collections of one name get unique names in linear time; live siblings are never reused; a long name is cut for its suffix")
    func tenThousandSiblings() throws {
        let parent = CollectionID()
        var reads = 0
        let existing: (CollectionID?) -> Set<String> = { id in
            reads += 1
            return id == parent ? [CollectionName.key("Trip"), CollectionName.key("trip (2)"), CollectionName.key("Trip (5)")] : []
        }
        var names = LightroomCollectionNames()
        var given: [String] = []
        for _ in 0..<10_000 { given.append(names.unique("Trip", parent: parent, existing: existing)) }
        #expect(Set(given.map(CollectionName.key)).count == 10_000, "every name unique")
        #expect(!given.contains("Trip") && !given.contains("Trip (2)") && !given.contains("Trip (5)"), "a live sibling's name is never given")
        #expect(given.prefix(4) == ["Trip (3)", "Trip (4)", "Trip (6)", "Trip (7)"])
        #expect(given.last == "Trip (10003)")
        #expect(reads == 1, "a parent's siblings are read once")
        #expect(names.probes <= 2 * 10_000 + 3, "linear: \(names.probes) key lookups for 10,000 names")
        // Another parent and the top level have their own names.
        #expect(names.unique("Trip", parent: nil, existing: existing) == "Trip")
        // A name at the 256-scalar bound is cut so that its suffix fits.
        let long = String(repeating: "L", count: CollectionName.maximumScalars)
        _ = names.unique(long, parent: nil, existing: existing)
        let second = names.unique(long, parent: nil, existing: existing)
        #expect(second.hasSuffix(" (2)") && second.unicodeScalars.count == CollectionName.maximumScalars && CollectionName.normalized(second) == second)
        // The steps of a Start use the same names (10,000 planned siblings under one set).
        let set = LightroomCollectionCommit(lrID: 1, collectionID: CollectionID(), kind: .set, parentLRID: nil, name: "Set", source: "Lightroom",
                                            creationID: "com.adobe.ag.library.group", ruleBytes: nil, ruleStatus: nil, lrRule: nil)
        let planned = [set] + (0..<10_000).map { index in
            LightroomCollectionCommit(lrID: Int64(index + 2), collectionID: CollectionID(), kind: .manual, parentLRID: 1, name: "Album", source: "Lightroom",
                                      creationID: "com.adobe.ag.library.collection", ruleBytes: nil, ruleStatus: nil, lrRule: nil)
        }
        let (steps, probes) = LightroomReimport.collectionSteps(planned, earlier: [:], existing: { _ in [] })
        var created: [String] = []
        for step in steps { if case .create(let name, _) = step { created.append(name) } }
        #expect(created.count == 10_001 && Set(created.dropFirst().map(CollectionName.key)).count == 10_000)
        #expect(probes <= 2 * 10_001, "linear: \(probes)")
    }

    static func commit(_ lr: Int64, _ kind: CollectionKind, parent: Int64? = nil, name: String) -> LightroomCollectionCommit {
        LightroomCollectionCommit(lrID: lr, collectionID: CollectionID(), kind: kind, parentLRID: parent, name: name, source: "Lightroom",
                                  creationID: "com.adobe.ag.x", ruleBytes: kind == .smart ? Data(#"{"match":"any","rules":[],"v":1}"#.utf8) : nil,
                                  ruleStatus: kind == .smart ? .unsupported : nil, lrRule: nil)
    }

    /// Item 1: a re-import of the same catalog continues the first one's tree.
    @Test("re-import of the same catalog (also after it changed: a new import): live collections of the earlier import are reused, never \"Name (2)\"; new ones are added; a different catalog gets its own tree")
    func reimportReusesTheTree() throws {
        // The first import created a set (10) with two collections (11, 12) and a smart collection (13).
        let set = CollectionID(), album = CollectionID(), smart = CollectionID()
        let taken: [CollectionID?: Set<String>] = [nil: [CollectionName.key("Trips"), CollectionName.key("Good")], set: [CollectionName.key("Kyoto")]]
        let existing: (CollectionID?) -> Set<String> = { taken[$0] ?? [] }
        // The catalog changed since: collection 12 was deleted by the user here (not listed as earlier), 14 is new in
        // Lightroom, 13 became a regular collection in Lightroom (another kind: not reused).
        let planned = [Self.commit(10, .set, name: "Trips"), Self.commit(11, .manual, parent: 10, name: "Kyoto"), Self.commit(12, .manual, parent: 10, name: "Osaka"),
                       Self.commit(13, .manual, name: "Good"), Self.commit(14, .manual, parent: 10, name: "Kyoto")]
        let earlier: [Int64: LightroomReimport.EarlierCollection] = [
            10: .init(collectionID: set, kind: .set), 11: .init(collectionID: album, kind: .manual), 13: .init(collectionID: smart, kind: .smart),
        ]
        let (steps, _) = LightroomReimport.collectionSteps(planned, earlier: earlier, existing: existing)
        #expect(steps[0] == .reuse(set) && steps[1] == .reuse(album), "the same catalog's live collections are reused, not \"Trips (2)\"")
        #expect(steps[2] == .create(name: "Osaka", parent: set), "one the user deleted is created again, inside the reused set")
        #expect(steps[3] == .create(name: "Good (2)", parent: nil), "another kind is not reused; its name is unique")
        #expect(steps[4] == .create(name: "Kyoto (2)", parent: set), "a new collection beside a reused one gets a unique name")
        // A different catalog with equal names: nothing earlier of its identity, so its own tree.
        let (other, _) = LightroomReimport.collectionSteps(planned, earlier: [:], existing: existing)
        #expect(other[0] == .create(name: "Trips (2)", parent: nil))
        #expect(other[1] == .create(name: "Kyoto", parent: planned[0].collectionID), "inside its own new set")
        // An empty catalog's identity names no catalog.
        #expect(!LightroomReimport.sharesStructure(LightroomCatalogIdentity(value: "lr-empty", source: .empty)))
        #expect(LightroomReimport.sharesStructure(LightroomCatalogIdentity(value: "lr:ABCDEFGH", source: .storeProvider)))
        #expect(LightroomReimport.sharesStructure(LightroomCatalogIdentity(value: "lr-first:G-1", source: .firstImage)))
        // A child of a set that is left out is left out (as before).
        let orphan = LightroomReimport.collectionSteps([Self.commit(20, .manual, parent: 99, name: "Lost")], earlier: [:], existing: existing)
        #expect(orphan.steps == [.skip])
    }

    @Test("re-import: a root bound to the same folder reuses the earlier binding (no second folder); another folder or root gets a new one; a missing folder is refused")
    func reimportBindings() throws {
        let old = SourceRootID()
        let earlier = [LightroomRootBinding(lrRootID: 1, sourceRootID: old, bookmark: Data([1]), volumeUUID: "V", displayName: "Photos")]
        let plans = [LightroomRootPlan(lrRootID: 1, decision: .useFolder), LightroomRootPlan(lrRootID: 2, decision: .useFolder),
                     LightroomRootPlan(lrRootID: 3, decision: .importOffline)]
        let folders: [Int64: URL] = [1: URL(filePath: "/Volumes/Disk/Photos/", directoryHint: .isDirectory), 2: URL(filePath: "/Volumes/Disk/Other")]
        let earlierFolder = URL(filePath: "/Volumes/Disk/Photos")
        var made: [Int64] = []
        let make: (Int64, URL) throws -> LightroomRootBinding = { id, folder in
            made.append(id)
            return LightroomRootBinding(lrRootID: id, sourceRootID: SourceRootID(), bookmark: Data([2]), volumeUUID: nil, displayName: folder.lastPathComponent)
        }
        let same = try LightroomImportPlanner.bindings(plans: plans, folders: folders, earlier: earlier,
                                                       sameFolder: { _, folder in LightroomImportPlanner.sameFolder(earlierFolder, folder) }, make: make)
        #expect(same.count == 2 && same[0].reused && same[0].sourceRootID == old && !same[1].reused && made == [2])
        made = []
        let moved = try LightroomImportPlanner.bindings(plans: plans, folders: folders, earlier: earlier, sameFolder: { _, _ in false }, make: make)
        #expect(moved.allSatisfy { !$0.reused } && made == [1, 2], "the user chose another folder: a new binding")
        #expect(throws: PhotoError.self) {
            _ = try LightroomImportPlanner.bindings(plans: plans, folders: [:], earlier: earlier, sameFolder: { _, _ in true }, make: make)
        }
    }

    /// Item 3: what scales with the roots is stored in rows.
    @Test("10,000 roots: the root plan is sealed in the intent (count and SHA-256 of its canonical bytes), the options stay small; a root without a choice imports offline")
    func rootPlanInRows() throws {
        let roots = (1...10_000).map { LightroomRootRecord(id: Int64($0), name: "R\($0)", absolutePath: "/R\($0)/", relativePathFromCatalog: nil, folderCount: 1,
                                                           photoCount: 1) }
        let options = LightroomImportOptions(roots: [LightroomRootPlan(lrRootID: 7, decision: .skip), LightroomRootPlan(lrRootID: 9, decision: .useFolder)],
                                             labelMapping: [LightroomLabelMapping(text: "Approved", label: .green)])
        let plans = LightroomImportPlanner.effectiveRootPlans(roots, options: options)
        #expect(plans.count == 10_000 && plans.map(\.lrRootID) == (1...10_000).map(Int64.init))
        #expect(plans[6].decision == .skip && plans[8].decision == .useFolder && plans[0].decision == .importOffline)
        var sealed = options
        sealed.roots = plans
        let encoded = try CanonicalJSON.encode(sealed)
        #expect(encoded.count < 200 && !String(decoding: encoded, as: UTF8.self).contains("lrRootID"), "the options carry no root list")
        let bytes = try LightroomRootPlan.canonicalBytes(plans)
        #expect(bytes.count > 400_000, "what the options used to carry")
        #expect(String(decoding: bytes.prefix(42), as: UTF8.self) == #"[{"decision":"importOffline","lrRootID":1}"#)
        let intent = LightroomImportIntent(
            importID: LightroomImportID(), catalogFileName: "C.lrcat", identity: LightroomCatalogIdentity(value: "lr:x", source: .storeProvider),
            databaseVersion: "1504001", cameraRawVersion: nil, sourceSHA256: try SHA256Digest(bytes: [UInt8](repeating: 0, count: 32)), openMode: .immutable,
            options: sealed, rootPlan: LightroomRootPlanSeal(count: plans.count, sha256: try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32)))
        )
        let intentBytes = try CanonicalJSON.encode(intent)
        #expect(intentBytes.count < 1_000 && intentBytes.count <= LightroomImportCoordinator.maximumIntentBytes)
        let decoded = try CanonicalJSON.decode(LightroomImportIntent.self, from: intentBytes)
        #expect(decoded.rootPlan?.count == 10_000 && decoded.options.roots.isEmpty && decoded.options.labelMapping == sealed.labelMapping)
        // An older encoding with its list still reads.
        let older = try CanonicalJSON.decode(LightroomImportOptions.self, from: Data(#"{"historyMode":"namesAndDates","labelMapping":[],"roots":[{"decision":"skip","lrRootID":4}]}"#.utf8))
        #expect(older.decisions == [4: .skip] && older.decision(forRoot: 5) == .importOffline)
    }
}

/// Batch B1-I follow-up round 2, the import-path items 1–4 of the fourth agent: Resume with a folder whose bookmark no
/// longer resolves, a snapshot's deferred fields, a virtual copy's RAW-or-rendered decision, and previews.db on a
/// nearly full volume. Pure helpers only (the coordinator's own flow needs the catalog and runs on the lease).
@Suite("S23b Lightroom import: follow-up round 2 import path")
struct S23bLightroomImportFollowupTests {
    // MARK: Item 1

    static func binding(_ root: Int64, _ name: String) -> LightroomRootBinding {
        LightroomRootBinding(lrRootID: root, sourceRootID: SourceRootID(), bookmark: Data([UInt8(truncatingIfNeeded: root)]), volumeUUID: nil, displayName: name)
    }

    @Test("Resume: a folder to use whose bookmark does not resolve (or has no binding) is unconnected; skipped, offline and connected roots are not")
    func unconnectedFolders() {
        let decisions: [Int64: LightroomRootDecision] = [1: .useFolder, 2: .useFolder, 3: .skip, 4: .importOffline, 5: .useFolder]
        let bindings = [Self.binding(1, "Card A"), Self.binding(2, "Card B")]
        // Root 1 resolved; 2's bookmark did not; 5 has no binding at all (named from Lightroom's root).
        let found = LightroomImportPlanner.unconnectedFolders(decisions: decisions, bindings: bindings, resolved: [1], rootNames: [5: "Archive", 2: "ignored"])
        #expect(found == [LightroomUnconnectedFolder(lrRootID: 2, displayName: "Card B"), LightroomUnconnectedFolder(lrRootID: 5, displayName: "Archive")])
        #expect(LightroomImportPlanner.unconnectedFolders(decisions: decisions, bindings: bindings, resolved: [1, 2, 5], rootNames: [:]).isEmpty)
        #expect(LightroomImportPlanner.unconnectedFolders(decisions: [9: .useFolder], bindings: [], resolved: [], rootNames: [:])
            == [LightroomUnconnectedFolder(lrRootID: 9, displayName: "Lightroom folder")])
    }

    @Test("Resume stops with the choice unless the user's choice covers every unconnected root; N = 0 (or a later phase) needs no choice")
    func resumeFolderStep() {
        typealias Planner = LightroomImportPlanner
        // Nothing unconnected, or nothing of those folders still to read: go on, nothing is offline by choice.
        #expect(Planner.resumeFolderStep(unconnected: [], remaining: 40, policy: .stopWhenNotConnected) == .proceed(offlineByChoice: []))
        #expect(Planner.resumeFolderStep(unconnected: [2], remaining: 0, policy: .stopWhenNotConnected) == .proceed(offlineByChoice: []))
        // Photos would become offline: never without the choice.
        #expect(Planner.resumeFolderStep(unconnected: [2], remaining: 1, policy: .stopWhenNotConnected) == .ask)
        // The choice covers the roots it names only: a second folder that went missing since asks again.
        #expect(Planner.resumeFolderStep(unconnected: [2, 5], remaining: 7, policy: .importOffline(lrRootIDs: [2])) == .ask)
        #expect(Planner.resumeFolderStep(unconnected: [2], remaining: 7, policy: .importOffline(lrRootIDs: [2, 5])) == .proceed(offlineByChoice: [2]))
        #expect(Planner.resumeFolderStep(unconnected: [2, 5], remaining: 7, policy: .importOffline(lrRootIDs: [2, 5])) == .proceed(offlineByChoice: [2, 5]))
    }

    @Test("the choice's words: the folder, connect and Resume, \"Continue and import the remaining N photos as offline\"; its policy names its roots")
    func resumeChoiceWords() {
        let one = LightroomResumeFolderChoice(importID: LightroomImportID(), folders: [LightroomUnconnectedFolder(lrRootID: 2, displayName: "Card B")],
                                              remainingPhotos: 37)
        #expect(one.message == "The folder “Card B” that this import reads originals from is not connected.")
        #expect(one.connectAdvice == "Connect the folder (or the disk it is on), then choose Resume.")
        #expect(one.continueTitle == "Continue and import the remaining 37 photos as offline")
        #expect(one.continuePolicy == .importOffline(lrRootIDs: [2]))
        #expect(one.accessibilityValue == "folders=1;remaining=37;roots=2")
        #expect(LightroomResumeText.continueTitle(remaining: 1) == "Continue and import the remaining 1 photo as offline")
        let many = LightroomResumeFolderChoice(importID: LightroomImportID(), folders: (1...5).map { LightroomUnconnectedFolder(lrRootID: Int64($0), displayName: "F\($0)") },
                                               remainingPhotos: 2)
        #expect(many.message == "5 folders this import reads originals from are not connected: “F1”, “F2”, “F3” and 2 more.")
        #expect(many.connectAdvice.hasPrefix("Connect the folders"))
        #expect(many.accessibilityValue == "folders=5;remaining=2;roots=1,2,3,4,5")
    }

    @Test("a photo imported offline by that choice says so in its report (first note, kept by the bound); its virtual copies say so; a connected or other root says nothing")
    func offlineByChoiceLines() {
        typealias Planner = LightroomImportPlanner
        #expect(Planner.notConnectedLine(rootID: 2, decision: .useFolder, connected: false, offlineByChoice: [2]) == LightroomResumeText.offlineByChoice)
        #expect(Planner.notConnectedLine(rootID: 2, decision: .useFolder, connected: false, offlineByChoice: []) == LightroomResumeText.folderNotConnected)
        #expect(Planner.notConnectedLine(rootID: 2, decision: .useFolder, connected: true, offlineByChoice: [2]) == nil)
        #expect(Planner.notConnectedLine(rootID: 4, decision: .importOffline, connected: false, offlineByChoice: [4]) == nil)
        #expect(Planner.notConnectedLine(rootID: 3, decision: .skip, connected: false, offlineByChoice: []) == nil)
        // ADR-115 area review GJ M-1: a connected folder to use with a path that is not a safe relative path says why it is offline.
        for unsafe in ["", "/abs/IMG_1.CR3", "a//IMG_1.CR3", "./IMG_1.CR3", "../IMG_1.CR3", "a/../IMG_1.CR3"] {
            #expect(Planner.unsafePathLine(decision: .useFolder, connected: true, relativePath: unsafe) == Planner.unsafePathText, "\(unsafe)")
        }
        #expect(Planner.unsafePathLine(decision: .useFolder, connected: true, relativePath: "2024/IMG_1.CR3") == nil, "a safe path is looked up")
        #expect(Planner.unsafePathLine(decision: .useFolder, connected: false, relativePath: "../IMG_1.CR3") == nil, "the not-connected line says why")
        #expect(Planner.unsafePathLine(decision: .importOffline, connected: true, relativePath: "../IMG_1.CR3") == nil, "offline by the user's decision")
        #expect(LightroomPhotoReport.bounded([Planner.unsafePathText]) == [Planner.unsafePathText])
        // The master's line first among 64 other notes: the bound keeps it, and the copy reads it from the stored report.
        let master = LightroomPhotoReport(outcome: .partial, offline: true, notes: [LightroomResumeText.offlineByChoice] + (0..<80).map { "note \($0)" })
        #expect(master.notes.first == LightroomResumeText.offlineByChoice)
        #expect(Planner.copyNotConnectedLine(masterReport: try? master.storageBounded().report) == LightroomResumeText.copyOfflineByChoice)
        #expect(Planner.copyNotConnectedLine(masterReport: LightroomPhotoReport(outcome: .fully, offline: true)) == nil)
        #expect(Planner.copyNotConnectedLine(masterReport: nil) == nil)
        for line in [LightroomResumeText.offlineByChoice, LightroomResumeText.copyOfflineByChoice, LightroomResumeText.folderNotConnected] {
            #expect(LightroomPhotoReport.bounded([line]) == [line], "\(line)")
        }
    }

    // MARK: Item 4

    @Test("previews.db refused for space: its own import note, with what it needs in the app's size units; the other reasons keep theirs")
    func previewsNoSpaceNote() {
        let needed: Int64 = (1 << 30) + 123_456_789
        let human = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
        #expect(LightroomMediaReportText.previewsNote(for: .insufficientSpace(neededBytes: needed))
            == "not enough free space to read Lightroom's previews (needs \(human))")
        #expect(!LightroomMediaReportText.previewsNoSpace(neededBytes: needed).contains("\(needed)"), "human units, never a raw byte count")
        #expect(LightroomMediaReportText.previewsNote(for: .absent) == LightroomMediaReportText.previewsAbsent)
        #expect(LightroomMediaReportText.previewsNote(for: .busy) == LightroomMediaReportText.previewsBusy)
        #expect(LightroomMediaReportText.previewsNote(for: .unreadable) == LightroomMediaReportText.previewsUnreadable)
        #expect(LightroomMediaReportText.previewsNoSpace(neededBytes: needed).unicodeScalars.count <= LightroomPhotoReport.maximumEntryScalars)
    }

    // MARK: Item 2

    @Test("an imported snapshot's masks, spots, Luminance with the decoder unknown and other deferred fields get fixed photo-report lines; many snapshots add each once")
    func snapshotDeferredLines() {
        typealias Planner = LightroomImportPlanner
        typealias Lines = Planner.SnapshotReport
        let luminance = Planner.luminanceFieldName
        let full = LightroomPhotoReport(outcome: .partial, deferred: [luminance, "RetouchAreas (2 spots, Beta 2)", "AutoTone"], masksPending: ["radial": 2])
        #expect(Planner.snapshotLines(full, photoOffline: false) == [Lines.localAdjustments, Lines.spots, Lines.luminanceDecoderUnknown, Lines.otherDeferred])
        // An offline photo: Luminance waits for the original, as the photo's own line says.
        #expect(Planner.snapshotLines(full, photoOffline: true).contains(Lines.luminanceWhenOnline))
        #expect(!Planner.snapshotLines(full, photoOffline: true).contains(Lines.luminanceDecoderUnknown))
        // Nothing deferred and no masks: no line (a Luminance the decoder applied is not deferred).
        #expect(Planner.snapshotLines(LightroomPhotoReport(outcome: .fully, applied: [luminance]), photoOffline: false).isEmpty)
        #expect(Planner.snapshotLines(LightroomPhotoReport(outcome: .partial, masksPending: ["ai.subject": 1]), photoOffline: true) == [Lines.localAdjustments])
        // 1,000 snapshots of one photo: each line once, within the report's bounds.
        var report = LightroomPhotoReport(outcome: .partial)
        for _ in 0..<1_000 { for line in Planner.snapshotLines(full, photoOffline: false) { report.note(line) } }
        #expect(report.notes == [Lines.localAdjustments, Lines.spots, Lines.luminanceDecoderUnknown, Lines.otherDeferred])
        for line in [Lines.localAdjustments, Lines.spots, Lines.luminanceDecoderUnknown, Lines.luminanceWhenOnline, Lines.otherDeferred] {
            #expect(LightroomPhotoReport.bounded([line]) == [line], "\(line)")
        }
    }

    // MARK: Item 3

    @Test("a virtual copy is RAW or rendered as its master's imported recipe is, whatever Lightroom's fileFormat says; an unreadable master falls back to the file format and says so")
    func copyKindFromMaster() throws {
        typealias Planner = LightroomImportPlanner
        let asset = AssetID()
        let rawMaster = try Planner.recipe(assetID: asset, kind: .raw, delta: .empty, variantID: VariantID())
        let renderedMaster = try Planner.recipe(assetID: asset, kind: .rendered, delta: .empty, variantID: VariantID())
        // The master decides, also against the copy's own fileFormat (a copy row whose format differs from its master's).
        for format in ["RAW", "DNG", "JPG", "TIFF", nil] as [String?] {
            let fromRaw = Planner.copyKind(masterRecipe: rawMaster, fileFormat: format)
            #expect(fromRaw.kind == .raw && fromRaw.note == nil)
            let fromRendered = Planner.copyKind(masterRecipe: renderedMaster, fileFormat: format)
            #expect(fromRendered.kind == .rendered && fromRendered.note == nil)
        }
        // A pinned RAW master is RAW.
        let pinned = rawMaster.pinning(providerID: "apple.raw", decoderVersion: "8")
        #expect(Planner.copyKind(masterRecipe: pinned, fileFormat: "JPG").kind == .raw)
        // The master's state could not be read: Lightroom's file format, with the report line.
        let unread = Planner.copyKind(masterRecipe: nil, fileFormat: "JPG")
        #expect(unread.kind == .rendered && unread.note == Planner.copyKindFromFileFormat)
        let unreadRaw = Planner.copyKind(masterRecipe: nil, fileFormat: nil)
        #expect(unreadRaw.kind == .raw && unreadRaw.note == Planner.copyKindFromFileFormat)
        // Every fixed lens line fits one report entry (128 scalars), so none is ever stored cut.
        typealias Words = Planner.LensProfile
        for line in [Words.assigned, Words.noneAvailable, Words.decoderCorrects, Words.renderedFile, Words.whenOnline, Words.copyAssigned, Words.virtualCopy,
                     Words.masterUnreadable, Words.luminanceWhenOnline, Planner.copyKindFromFileFormat, Words.decoderLensUnknown, Planner.unsafePathText] {
            #expect(line.unicodeScalars.count <= LightroomPhotoReport.maximumEntryScalars, "\(line)")
            #expect(LightroomPhotoReport.bounded([line]) == [line])
        }
    }
}
