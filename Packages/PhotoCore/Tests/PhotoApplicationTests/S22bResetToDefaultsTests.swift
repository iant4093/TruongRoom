import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S22b A14 (S22 brief section 9 item 9; ADR-049.3): Reset (⇧⌘R, S20a) returns a photo to its
/// import baseline — for a photo imported with a sidecar, the sidecar's settings — and the new Reset
/// to Defaults returns it to the neutral recipe. Both are develop batches: one Library undo step,
/// one history step per photo, the decoder pin kept. Against the in-memory store of S20a; the real
/// store and app are SidecarImportRealUseTests (RU-9) and the hosted test.
@Suite("S22b Reset vs Reset to Defaults", .serialized)
struct S22bResetToDefaultsTests {
    static let asset = S05EditServiceTests.asset

    /// An import baseline that holds a sidecar's Exposure (never pinned, graph 1).
    static func sidecarBaseline(hundredths: Int) throws -> Data {
        try RecipeEncoder.encode(DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: try ExposureValue(validating: Double(hundredths) / 100)))
    }

    @MainActor
    @Test("Reset returns to the sidecar baseline; Reset to Defaults to neutral; each one batch with one Library undo step")
    func resetVersusDefaults() async throws {
        let store = FakeEditStore()
        let sidecarPhoto = VariantID()
        store.addVariant(sidecarPhoto, asset: Self.asset, recipe: try Self.sidecarBaseline(hundredths: 50))
        let plainPhoto = VariantID()
        store.addVariant(plainPhoto, asset: Self.asset, recipe: S05EditServiceTests.baselineBytes())
        let service = await S20aSyncServiceTests.ready(store)
        await S20aSyncServiceTests.edit(service, store, sidecarPhoto, 120)
        #expect(store.exposure(sidecarPhoto) == 120)

        // Reset: back to the sidecar's +0.50.
        let reset = DevelopBatchRequest(kind: .reset, items: service.settingsRegistry.allItemIDs, source: .baseline, targets: [sidecarPhoto], scope: .active)
        let resetTicket = try #require(service.submitDevelopBatch(reset).ticket)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && service.developReport != nil })
        #expect(store.exposure(sidecarPhoto) == 50 && store.headLabel(sidecarPhoto) == "Reset")
        _ = resetTicket

        // Reset to Defaults: neutral, the pin kept, labeled; the never-edited photo is unchanged.
        let defaults = DevelopBatchRequest(
            kind: .resetToDefaults, items: service.settingsRegistry.allItemIDs, source: .defaults, targets: [sidecarPhoto, plainPhoto], scope: .selection
        )
        let ticket = try #require(service.submitDevelopBatch(defaults).ticket)
        #expect(ticket.label == "Reset to Defaults (2 Photos)")
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.exposure(sidecarPhoto) == 0 })
        #expect(store.headLabel(sidecarPhoto) == "Reset to Defaults")
        #expect(S20aCodec.isPinned(store.headRecipe(sidecarPhoto)!) == "9", "the edit's decoder pin stays")
        #expect(store.items(of: ticket.batchID).map(\.status) == [.applied, .unchanged])
        #expect(store.revisionCount(plainPhoto) == 1, "a neutral photo gets no revision")
        let value = try CanonicalJSON.decode(DevelopBatchValue.self, from: Data(try #require(store.header(of: ticket.batchID)).value.utf8))
        #expect(value.source.kind == "defaults" && value.source.revision == nil)

        // Library ⌘Z: back to the sidecar baseline value the Reset left.
        service.undoLibraryBatch()
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 && store.exposure(sidecarPhoto) == 50 })
    }

    @Test("The planner: a neutral destination is unchanged whatever its graph or pin; otherwise the neutral recipe, pinned")
    func planner() async throws {
        let digester = FakeDigester()
        let codec = S20aCodec()
        func head(_ bytes: Data) -> DevelopHead {
            DevelopHead(
                variantID: VariantID(), assetID: Self.asset, head: RevisionID(), generation: .initial, recipe: bytes, recipeHash: FakeDigester.digest(bytes),
                baselineRevision: nil, baselineRecipe: nil
            )
        }
        let neutral = await SettingsChunkPlanner.plan(
            itemIndex: 0, head: head(S05EditServiceTests.baselineBytes()), source: .defaults, items: [], registry: .current, codec: codec,
            digester: digester, pins: FakePinResolver(version: "10")
        )
        #expect(neutral.outcome == .unchanged)
        let edited = await SettingsChunkPlanner.plan(
            itemIndex: 0, head: head(try Self.sidecarBaseline(hundredths: -75)), source: .defaults, items: [], registry: .current, codec: codec,
            digester: digester, pins: FakePinResolver(version: "10")
        )
        guard case .apply(let bytes, _) = edited.outcome else {
            Issue.record("a non-neutral photo is reset: \(edited.outcome)")
            return
        }
        #expect(S20aCodec.hundredths(bytes) == 0 && S20aCodec.isPinned(bytes) == "10")
        let unresolved = await SettingsChunkPlanner.plan(
            itemIndex: 0, head: head(try Self.sidecarBaseline(hundredths: 30)), source: .defaults, items: [], registry: .current, codec: codec,
            digester: digester, pins: nil
        )
        #expect(unresolved.outcome == .skip(reason: SettingsSkipReason.decoderUnresolved.rawValue), "every edit revision pins its decoder")
    }
}
