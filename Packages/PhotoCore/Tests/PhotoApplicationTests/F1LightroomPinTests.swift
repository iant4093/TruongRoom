import Foundation
import os
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// ADR-144 F1 extended to the S23 Lightroom-catalog import (orchestrator ruling 2026-11-24): baselines, virtual copies and
/// snapshot revisions of an online camera RAW are pinned to the decoder a first edit would pin (the same resolver);
/// an offline original records `baselinePinUnresolved`; a rendered file and a settings-free revision are not pinned;
/// decision 10's Luminance pin is a subset. The coordinator's two decisions are the planner's `importDecoderPin` (which
/// decoder) and `baselineBuild` (whether a revision is pinned and what its intent records); both are tested here. The
/// commit of the markers and V-L21 are F1LightroomPinStoreTests (PhotoCatalogTests).
@Suite("ADR-144 F1: Lightroom-imported revisions pin their decoder (D4-2)")
struct F1LightroomPinTests {
    static let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "8")
    static let exposure = PresetRecipeDelta(settings: [PresetFieldTable.exposurePath: .integer(40)])

    /// Counts how often each source was asked (a rendered file or a photo without settings asks none).
    final class Asks: @unchecked Sendable {
        let lock = OSAllocatedUnfairLock(initialState: (file: 0, master: 0))
        var file: Int { lock.withLock { $0.file } }
        var master: Int { lock.withLock { $0.master } }
    }

    static func decide(
        kind: SourceMediaKind = .raw, settings: Bool = true, copy: Bool = false, masterRecipe: DevelopRecipe? = nil,
        master: DecoderPinDecision? = nil, file: DecoderPin? = F1LightroomPinTests.pin, asks: Asks = Asks()
    ) async -> DecoderPin? {
        await LightroomImportPlanner.importDecoderPin(
            kind: kind, bringsSettings: settings, isCopy: copy, masterRecipe: masterRecipe,
            masterDecision: { asks.lock.withLock { $0.master += 1 }; return master },
            filePin: { asks.lock.withLock { $0.file += 1 }; return file }
        )
    }

    @Test("Which decoder: an online RAW's own inspection; offline none; rendered and settings-free never ask")
    func whichDecoder() async {
        let asks = Asks()
        #expect(await Self.decide(asks: asks) == Self.pin, "online: the resolver's pin for the file")
        #expect(await Self.decide(file: nil) == nil, "offline (or not inspectable): unresolved")
        #expect(await Self.decide(kind: .rendered, asks: asks) == nil)
        #expect(await Self.decide(settings: false, asks: asks) == nil)
        #expect(asks.file == 1 && asks.master == 0, "only the online RAW with settings was inspected")
    }

    @Test("A virtual copy: its master's pin when the master is pinned; else the resolver's decision for the master's original; a proxy or unresolved master gives none")
    func virtualCopy() async throws {
        let asset = AssetID()
        let pinnedMaster = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: Self.exposure, pin: DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "7"))
        let asks = Asks()
        #expect(await Self.decide(copy: true, masterRecipe: pinnedMaster, master: .pin(Self.pin), asks: asks)
                == DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "7"), "the master's decode, never another decoder")
        #expect(asks.master == 0 && asks.file == 0)
        let neutralMaster = try LightroomImportPlanner.recipe(assetID: asset, kind: .raw, delta: .empty)
        #expect(await Self.decide(copy: true, masterRecipe: neutralMaster, master: .pin(Self.pin), asks: asks) == Self.pin)
        #expect(await Self.decide(copy: true, masterRecipe: neutralMaster, master: .unpinnedLightroomProxy) == nil, "an offline master on its Smart Preview")
        #expect(await Self.decide(copy: true, masterRecipe: neutralMaster, master: .unresolved) == nil)
        #expect(asks.file == 0, "a copy reads no file")
    }

    @Test("What is recorded: settings + pin → pinned; settings without a pin → unresolved; rendered, neutral → neither; Luminance a subset")
    func baselineBuild() throws {
        let asset = AssetID(), variant = VariantID()
        func build(_ kind: SourceMediaKind, _ delta: PresetRecipeDelta, pin: DecoderPin?, keep: Bool = false) throws -> LightroomImportPlanner.BaselineBuild {
            try LightroomImportPlanner.baselineBuild(assetID: asset, variantID: variant, kind: kind, delta: delta, source: nil, codec: nil, pin: pin,
                                                     keepPin: keep).get()
        }
        let online = try build(.raw, Self.exposure, pin: Self.pin)
        #expect(online.pin == Self.pin && online.needsPin)
        let offline = try build(.raw, Self.exposure, pin: nil)
        #expect(offline.pin == nil && offline.needsPin, "unresolved: the intent says baselinePinUnresolved")
        let rendered = try build(.rendered, Self.exposure, pin: Self.pin)
        #expect(rendered.pin == nil && !rendered.needsPin)
        let neutral = try build(.raw, .empty, pin: Self.pin)
        #expect(neutral.pin == nil && !neutral.needsPin, "a settings-free baseline is no edit")
        let luminance = try build(.raw, PresetRecipeDelta(settings: [PresetFieldTable.noisePath(.luminance): .integer(30)]), pin: Self.pin)
        #expect(luminance.pin == Self.pin, "decision 10's Luminance baseline is still pinned to its decoder")
        // A settings-free snapshot of a pinned baseline keeps the pin (V146); of an unpinned one it stays neutral.
        let keptSnapshot = try build(.raw, .empty, pin: Self.pin, keep: true)
        #expect(keptSnapshot.pin == Self.pin && !keptSnapshot.needsPin)
        let renderedKept = try build(.rendered, .empty, pin: Self.pin, keep: true)
        #expect(renderedKept.pin == nil, "a rendered file never takes a pin")
        // The bytes are the recipe's (the plain encoding without a codec), and the pinned one names the pin.
        let decoded = try JSONSerialization.jsonObject(with: online.bytes) as? [String: Any]
        #expect((decoded?["providerConfig"] as? [String: Any])?["decoderVersion"] as? String == "8")
    }

    @Test("ADR-147 item 1: a relink resolves the found file's decoder only for a predicted merge, with readable metadata and a resolver")
    func relinkMergePin() async throws {
        let original = LightroomOfflineOriginal(assetID: AssetID(), rootRowID: LightroomRootRowID(), relativePath: "2026/F1_0001.CR3",
                                                fileName: "F1_0001.CR3", width: 6960, height: 4640, liveVariants: 1)
        let file = LightroomOnlineOriginal(rootID: SourceRootID(), relativePath: "F1_0001.CR3", byteLength: 10, modificationNanoseconds: 1, volumeUUID: nil,
                                           locationKey: FakeDigester.digest(Data("k".utf8)), sourceHash: FakeDigester.digest(Data("h".utf8)))
        func candidate(merge: Bool) -> LightroomRelinkCandidate {
            LightroomRelinkCandidate(original: original, check: .matches, found: file, metadataJSON: nil, foundWidth: 6960, foundHeight: 4640,
                                     predictedMerge: merge ? AssetID() : nil, predictedMergeFileName: merge ? "IMG_0001.CR3" : nil)
        }
        guard case .photo(let metadata) = FakeMetadataReader(captureTimes: [:]).readMetadata(at: URL(fileURLWithPath: "/x/F1_0001.CR3")) else {
            Issue.record("fake metadata")
            return
        }
        let url = URL(fileURLWithPath: "/located/F1_0001.CR3")
        let pins: (any ImportDecoderPinning)? = FakeImportPins()
        let merged = await LightroomRelinkCoordinator.mergePin(candidate(merge: true), url: url, file: file, pins: pins, metadata: { metadata })
        #expect(merged == ImportBaselinePin(providerID: "apple.cirawfilter", decoderVersion: "test-1"), "the resolver's pin for the found file")
        #expect(await LightroomRelinkCoordinator.mergePin(candidate(merge: false), url: url, file: file, pins: pins, metadata: { metadata }) == nil,
                "a plain relink writes no revision: nothing to pin")
        #expect(await LightroomRelinkCoordinator.mergePin(candidate(merge: true), url: url, file: file, pins: nil, metadata: { metadata }) == nil)
        #expect(await LightroomRelinkCoordinator.mergePin(candidate(merge: true), url: url, file: file, pins: pins, metadata: { nil }) == nil)
        #expect(await LightroomRelinkCoordinator.mergePin(candidate(merge: true), url: URL(fileURLWithPath: "/located/nopin.CR3"), file: file,
                                                         pins: pins, metadata: { metadata }) == nil, "an undecodable file stays unresolved")
    }

    @Test("ADR-147 item 1: a photo placed on a catalogued asset resolves through that asset's original first, then the file read")
    func existingAssetPlacement() async {
        let asks = Asks()
        func decide(master: DecoderPinDecision?, file: DecoderPin?) async -> DecoderPin? {
            await LightroomImportPlanner.importDecoderPin(
                kind: .raw, bringsSettings: true, isCopy: false, masterRecipe: nil, onCataloguedAsset: true,
                masterDecision: { asks.lock.withLock { $0.master += 1 }; return master },
                filePin: { asks.lock.withLock { $0.file += 1 }; return file }
            )
        }
        let catalogued = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "7")
        #expect(await decide(master: .pin(catalogued), file: Self.pin) == catalogued, "the catalogued original first")
        #expect(asks.file == 0)
        #expect(await decide(master: .unresolved, file: Self.pin) == Self.pin, "then the file this import read")
        #expect(await decide(master: .unresolved, file: nil) == nil, "unresolved only when neither resolves")
    }
}

