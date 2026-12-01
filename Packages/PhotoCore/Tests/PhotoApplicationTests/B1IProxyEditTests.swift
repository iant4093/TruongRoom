import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// Batch B1-I fix (B1-J INDEX item 117, S23c C3): an edit on a Lightroom Smart Preview proxy is
/// accepted unpinned through the durable controller (Develop marks the gesture explicitly), while
/// every other unpinned edit of an unpinned camera-RAW head is still refused (S05 D4-2); a refused
/// submission clears "Saving…" and says why. Develop batches (Paste, Sync, Reset, turns, presets
/// through ``SettingsChunkPlanner``) follow the same rule for a proxy.
@Suite("B1-I Lightroom proxy edits on the durable path", .serialized)
struct B1IProxyEditTests {
    typealias S05 = S05EditServiceTests

    static func proxyRecord(_ variant: VariantID, head: RevisionID, asset: AssetID = S05.asset) -> DevelopSourceRecord {
        let bytes = S05.baselineBytes(asset)
        let artifact = LightroomMediaArtifact(hash: FakeDigester.digest(Data("smart preview".utf8)), byteLength: 64,
                                              formatID: "lr-smart-preview-dng", formatVersion: 1)
        return DevelopSourceRecord(
            variantID: variant, assetID: asset, sourceHash: nil, rootID: SourceRootID(), relativePath: "G-201.CR3", orientation: 1,
            declaredWidth: 6960, declaredHeight: 4640, verifiedSize: 0, verifiedModificationNanoseconds: nil, availability: .offline,
            headRevisionID: head, headRecipe: bytes, headRecipeHash: FakeDigester.digest(bytes), make: nil, model: nil,
            generation: try! VariantGeneration(0), recipe: DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero),
            lightroomOffline: DevelopLightroomOffline(smartPreview: artifact, proxyWidth: 256, proxyHeight: 171)
        )
    }

    @MainActor
    @Test("A proxy gesture on an unpinned head is saved unpinned; the first pinned edit after the relink pins")
    func proxyEditIsSaved() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let service = S05.service(store)
        #expect(await S05.waitUntil { service.isReady })
        service.prepare(Self.proxyRecord(variant, head: baseline))
        let gesture = GestureID()
        service.gestureChanged(gesture, variantID: variant, patch: .setExposure(.clamping(hundredths: 50)), pin: nil)
        let ticket = try #require(service.submit(.setExposure(.clamping(hundredths: 50)), to: variant,
                                                 gesture: .unpinnedLightroomProxy(gestureID: gesture, kind: .pointer)))
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        guard case .saved(_, let revision) = service.saveState else {
            Issue.record("not saved: \(service.saveState)")
            return
        }
        #expect(revision == ticket.newRevisionID && store.head(variant)?.0 == ticket.newRevisionID)
        let saved = String(decoding: store.recipe(revision) ?? Data(), as: UTF8.self)
        #expect(saved.contains(#""ev":0.5"#) && !saved.contains(#""decoderSelection":"pinned""#), "the proxy edit pins nothing")
        #expect(service.lastEditRefusal == nil)

        // Relinked: Develop prepares the online record and its first edit pins the original's decoder.
        let headBytes = try #require(store.recipe(revision))
        let online = DevelopSourceRecord(
            variantID: variant, assetID: S05.asset, sourceHash: nil, rootID: SourceRootID(), relativePath: "G-201.CR3", orientation: 1,
            declaredWidth: 6960, declaredHeight: 4640, verifiedSize: 1, verifiedModificationNanoseconds: nil, availability: .available,
            headRevisionID: revision, headRecipe: headBytes, headRecipeHash: FakeDigester.digest(headBytes), make: nil, model: nil,
            generation: try VariantGeneration(1), recipe: try FakeRecipeCodec().decode(headBytes, ownerAssetID: S05.asset, context: .read)
        )
        service.prepare(online)
        #expect(service.submit(.setExposure(.clamping(hundredths: 60)), to: variant,
                               gesture: .unpinnedLightroomProxy(gestureID: GestureID(), kind: .pointer)) == nil,
                "a relinked photo is no proxy any more: an unpinned gesture is refused")
        let pinned = try #require(service.submit(.setExposure(.clamping(hundredths: 60)), to: variant, gesture: S05.gesture()))
        #expect(await S05.waitUntil { service.pendingCount == 0 })
        let after = String(decoding: store.recipe(pinned.newRevisionID!) ?? Data(), as: UTF8.self)
        #expect(after.contains(#""decoderSelection":"pinned""#) && after.contains(#""ev":0.6"#))
    }

    @MainActor
    @Test("A non-proxy unpinned edit is still refused; the refusal clears Saving… and says why; a proxy mark on a non-proxy photo is refused")
    func unpinnedRefusalClearsSaving() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05.asset, recipe: S05.baselineBytes())
        let service = S05.service(store)
        #expect(await S05.waitUntil { service.isReady })
        service.prepare(S05.record(variant, head: baseline))
        let gesture = GestureID()
        service.gestureChanged(gesture, variantID: variant, patch: .setExposure(.clamping(hundredths: 25)), pin: nil)
        #expect(service.saveState == .saving(pending: 0, waitingForDisk: false), "a gesture is active")
        #expect(service.submit(.setExposure(.clamping(hundredths: 25)), to: variant,
                               gesture: GestureReference(gestureID: gesture, kind: .pointer, pin: nil)) == nil)
        #expect(service.saveState == .nothingToSave, "the refused gesture ended: no Saving… left behind")
        let refusal = try #require(service.lastEditRefusal)
        #expect(refusal.variantID == variant && refusal.reason == "decoderUnresolved" && refusal.message.contains("not saved"))
        #expect(service.pendingCount == 0 && store.attempts.isEmpty)
        // The proxy mark is honoured only for a photo Develop prepared as a proxy.
        #expect(service.submit(.setExposure(.clamping(hundredths: 25)), to: variant,
                               gesture: .unpinnedLightroomProxy(gestureID: GestureID(), kind: .pointer)) == nil)
        #expect(store.attempts.isEmpty)
        // An accepted edit clears the refusal.
        _ = try #require(service.submit(.setExposure(.clamping(hundredths: 25)), to: variant, gesture: S05.gesture()))
        #expect(service.lastEditRefusal == nil)
        #expect(await S05.waitUntil { service.pendingCount == 0 })
    }

    /// A resolver that knows the proxies, as ``SourceDecoderPinResolver`` does from the Develop record.
    final class ProxyAwareResolver: DecoderPinResolving, @unchecked Sendable {
        let proxies: Set<VariantID>
        init(proxies: Set<VariantID>) { self.proxies = proxies }
        func decoderPin(for variantID: VariantID) async -> DecoderPin? { nil }
        func pinDecision(for variantID: VariantID) async -> DecoderPinDecision {
            proxies.contains(variantID) ? .unpinnedLightroomProxy : .unresolved
        }
    }

    @Test("Develop batches: a proxy destination is written unpinned; another unresolved destination is still skipped")
    func batchOnProxy() async throws {
        let asset = AssetID()
        let proxy = VariantID(), offline = VariantID()
        let pins = ProxyAwareResolver(proxies: [proxy])
        let bytes = Data("{}".utf8)
        func head(_ variant: VariantID) throws -> DevelopHead {
            DevelopHead(variantID: variant, assetID: asset, head: RevisionID(), generation: try VariantGeneration(0), recipe: bytes,
                        recipeHash: FakeDigester.digest(bytes), baselineRevision: nil, baselineRecipe: nil)
        }
        let edited = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero).with(exposure: .clamping(hundredths: 70))
        let plan = await SettingsChunkPlanner.finish(itemIndex: 0, recipe: edited, head: try head(proxy), notes: [], codec: FakeRecipeCodec(),
                                                     digester: FakeDigester(), pins: pins)
        guard case .apply(let written, _) = plan.outcome else {
            Issue.record("a proxy destination must be applied, got \(plan.outcome)")
            return
        }
        let recipe = try FakeRecipeCodec().decode(written, ownerAssetID: asset, context: .read)
        #expect(!recipe.providerConfig.isPinned && recipe.exposure.hundredths == 70)
        let skipped = await SettingsChunkPlanner.finish(itemIndex: 1, recipe: edited, head: try head(offline), notes: [], codec: FakeRecipeCodec(),
                                                        digester: FakeDigester(), pins: pins)
        #expect(skipped.outcome == .skip(reason: SettingsSkipReason.decoderUnresolved.rawValue))
        // A resolver without the proxy rule keeps the old behaviour (pin or skip).
        let legacy = await SettingsChunkPlanner.finish(itemIndex: 2, recipe: edited, head: try head(proxy), notes: [], codec: FakeRecipeCodec(),
                                                       digester: FakeDigester(), pins: FakePinResolver(unresolved: [proxy]))
        #expect(legacy.outcome == .skip(reason: SettingsSkipReason.decoderUnresolved.rawValue))
    }
}
