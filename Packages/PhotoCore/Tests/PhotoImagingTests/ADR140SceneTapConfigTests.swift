import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-140 packet P3a, light part: the scene-tap configuration (``DecodeConfig/sceneTap``), its identity and the fit
/// LRU's pairing (A-H4's cache half: a scene surface is evicted with its render surface). No decode.
@Suite("ADR-140 scene tap: configuration derivation, identity, fit-cache pairing", .serialized)
struct ADR140SceneTapConfigTests {
    static let digester = TestDigester()

    /// The controls a fresh R7 instance reports (decoder 8 read-backs, tone v5 RUN-REPORT §1), sorted by the inspection.
    static func controls(boostSupported: Bool = true) -> [ProviderControl] {
        [
            ProviderControl(name: "baselineExposure", supported: true, value: 0.5),
            ProviderControl(name: "boostAmount", supported: boostSupported, value: 1),
            ProviderControl(name: "boostShadowAmount", supported: true, value: 0.9),
            ProviderControl(name: "colorNoiseReductionAmount", supported: true, value: 0.5),
            ProviderControl(name: "contrastAmount", supported: true, value: 0),
            ProviderControl(name: "exposure", supported: true, value: 0),
            ProviderControl(name: "extendedDynamicRangeAmount", supported: true, value: 0),
            ProviderControl(name: "gamutMapping", supported: true, value: 1),
            ProviderControl(name: "highlightRecovery", supported: true, value: 1),
            ProviderControl(name: "lensCorrection", supported: true, value: 1),
            ProviderControl(name: "luminanceNoiseReductionAmount", supported: true, value: 0.0000013548544757213676),
            ProviderControl(name: "neutralTemperature", supported: true, value: 5570.14892578125),
            ProviderControl(name: "neutralTint", supported: true, value: 15.742719650268555),
            ProviderControl(name: "shadowBias", supported: true, value: 3),
            ProviderControl(name: "sharpnessAmount", supported: true, value: 1),
        ]
    }

    static func config(decoder: String = "8", boostSupported: Bool = true) -> DecodeConfig {
        let inspection = RawInspection(
            providerID: CIRAWFilterProvider.identifier, supportedDecoderVersions: ["7", "8", "9"], defaultDecoderVersion: "8",
            nativeWidth: 6960, nativeHeight: 4640, providerOrientation: 1, cameraModelListed: true,
            controls: controls(boostSupported: boostSupported), lensCorrection: LensCorrectionState(supported: true, enabled: true),
            decodability: .decodable, readBackDecoderVersion: decoder
        )
        let hash = try! SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        return DecodeConfig(sourceHash: hash, inspection: inspection, decoderSelection: decoder == "8" ? "providerDefault" : "pinned",
                            osRawIdentity: "25A000", orientation: 6)
    }

    static func text(_ config: DecodeConfig) throws -> String { String(decoding: try config.encoded(), as: UTF8.self) }

    @Test("The scene tap is the recipe's own configuration with boost 0 and gamut mapping off, and the token in its bytes")
    func derivation() throws {
        var overrides = ProviderOverrides()
        overrides[.neutralTemperature] = 4300
        overrides[.neutralTint] = 12
        overrides[.colorNoiseReductionAmount] = 0
        let base = try Self.config().applying(overrides).with(builtInLensCorrection: false)
        let scene = try #require(base.sceneTap)
        #expect(scene.isSceneTap && !base.isSceneTap && scene.sceneTapVersion == "sceneTap/1")
        #expect(scene.effectiveValue("boostAmount") == 0 && scene.effectiveValue("gamutMapping") == 0)
        #expect(base.effectiveValue("boostAmount") == 1 && base.effectiveValue("gamutMapping") == 1)
        // Every other control decodes exactly as the render: white balance, noise reduction, lens correction, the rest.
        for control in base.controls where !DecodeConfig.sceneTapControls.contains(where: { $0.name == control.name }) {
            #expect(scene.effectiveValue(control.name) == base.effectiveValue(control.name), "\(control.name)")
        }
        #expect(scene.effectiveValue("neutralTemperature") == 4300 && scene.effectiveValue("colorNoiseReductionAmount") == 0)
        #expect(scene.effectiveValue("lensCorrection") == 0)
        // Same decode identity fields; only the token differs.
        #expect(scene.sourceHash == base.sourceHash && scene.decoderVersion == base.decoderVersion
            && scene.decoderSelection == base.decoderSelection && scene.osRawIdentity == base.osRawIdentity
            && scene.orientation == base.orientation && scene.controls == base.controls && scene.overrides == base.overrides
            && scene.builtInLensCorrection == base.builtInLensCorrection && scene.draftMode == base.draftMode
            && scene.adapterPolicyVersion == base.adapterPolicyVersion)
        let sceneText = try Self.text(scene)
        let baseText = try Self.text(base)
        #expect(sceneText.contains("\"sceneTapVersion\":\"sceneTap/1\""))
        #expect(!baseText.contains("sceneTap"), "a render configuration's bytes carry no scene-tap key (ADR-100.1)")
        #expect(Self.digester.sha256(of: try scene.encoded()) != Self.digester.sha256(of: try base.encoded()))
        // Idempotent, and kept by the configuration's other derivations.
        #expect(scene.sceneTap == scene)
        #expect(scene.with(builtInLensCorrection: true).isSceneTap)
        #expect(try scene.applying(.none).isSceneTap)
    }

    @Test("Configurations that existed before ADR-140 keep their bytes")
    func renderBytesUnchanged() throws {
        let config = Self.config()
        let text = try Self.text(config)
        #expect(!text.contains("sceneTap"))
        // The exact key set of a pre-ADR-140 configuration.
        let object = try #require(try JSONSerialization.jsonObject(with: config.encoded()) as? [String: Any])
        #expect(Set(object.keys) == ["adapterPolicyVersion", "controls", "decoderSelection", "decoderVersion", "draftMode",
                                     "graphWorkingSpace", "lensCorrection", "orientation", "osRawIdentity", "overrides",
                                     "providerID", "providerOrientation", "providerWorkingSpace", "sourceHash"])
        #expect(DecodeConfig.adapterPolicyVersion == 2)
    }

    @Test("No scene data: another decoder, a provider without the controls, a rendered file")
    func noSceneData() throws {
        #expect(Self.config(decoder: "7").sceneTap == nil)
        #expect(Self.config(decoder: "9").sceneTap == nil)
        #expect(Self.config(boostSupported: false).sceneTap == nil)
        // A rendered file's inspection reports its own controls only (no boost, no gamut mapping).
        let inspection = RawInspection(
            providerID: ImageIORenderedProvider.identifier, supportedDecoderVersions: ["\(ImageIORenderedProvider.version)"],
            defaultDecoderVersion: "\(ImageIORenderedProvider.version)", nativeWidth: 64, nativeHeight: 48, providerOrientation: 1,
            cameraModelListed: nil,
            controls: [ProviderControl(name: "renderedAssumedSRGB", supported: true, value: 0),
                       ProviderControl(name: "renderedBitsPerComponent", supported: true, value: 8)],
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable
        )
        let rendered = DecodeConfig(sourceHash: try SHA256Digest(bytes: [UInt8](repeating: 3, count: 32)), inspection: inspection,
                                    decoderSelection: "providerDefault", osRawIdentity: "25A000", orientation: 1)
        #expect(rendered.sceneTap == nil)
        #expect(SceneTap.configuration(for: rendered, configHash: Self.digester.sha256(of: Data([1])), digester: Self.digester) == nil)
    }

    @Test("SceneTap.configuration: hash of the scene bytes, the paired render hash, and the identity with the token")
    func configurationAndIdentity() throws {
        let base = Self.config()
        let baseHash = Self.digester.sha256(of: try base.encoded())
        let tap = try #require(SceneTap.configuration(for: base, configHash: baseHash, digester: Self.digester))
        #expect(tap.config == base.sceneTap && tap.renderConfigHash == baseHash)
        #expect(tap.hash == Self.digester.sha256(of: try tap.config.encoded()) && tap.hash != baseHash)
        #expect(tap.identity.hasSuffix("/sceneTap/1") && tap.identity.contains(tap.hash.hex)
            && tap.identity.contains("decoder-8") && tap.identity.contains("os-25A000") && tap.identity.hasPrefix(CIRAWFilterProvider.identifier))
        // A scene-tap configuration has no scene tap of its own.
        #expect(SceneTap.configuration(for: tap.config, configHash: tap.hash, digester: Self.digester) == nil)
        // A different white balance is a different render and a different scene tap.
        var wb = ProviderOverrides()
        wb[.neutralTemperature] = 3200
        wb[.neutralTint] = 0
        let other = try base.applying(wb)
        let otherTap = try #require(SceneTap.configuration(for: other, configHash: Self.digester.sha256(of: try other.encoded()), digester: Self.digester))
        #expect(otherTap.hash != tap.hash && otherTap.identity != tap.identity)
        let source = RawSourceHandle(url: URL(fileURLWithPath: "/nonexistent.CR3"), sourceHash: base.sourceHash, orientation: .right,
                                     declaredWidth: 6960, declaredHeight: 4640, cameraModel: "Canon EOS R7")
        #expect(SceneTap.cacheKey(source, scene: tap) == MaterializedPreviewCache.Key(sourceHash: base.sourceHash, orientation: source.orientation.rawValue, configHash: tap.hash))
        #expect(SceneTap.renderKey(source, scene: tap) == MaterializedPreviewCache.Key(sourceHash: base.sourceHash, orientation: source.orientation.rawValue, configHash: baseHash))
    }

    // MARK: Fit cache pairing

    static func key(_ n: UInt8, config: UInt8) -> MaterializedPreviewCache.Key {
        MaterializedPreviewCache.Key(sourceHash: Self.digester.sha256(of: Data([n])), orientation: 1, configHash: Self.digester.sha256(of: Data([n, config])))
    }

    @Test("Fit LRU: a scene surface is protected with its render surface and evicted with it, never alone")
    func cachePairing() throws {
        let entry = try S04CacheAndSchedulingTests.lease(side: 32).byteCount
        let inspection = S04CacheAndSchedulingTests.inspection
        let cache = MaterializedPreviewCache(limitBytes: entry * 4)
        let renderA = Self.key(1, config: 0), sceneA = Self.key(1, config: 1)
        let renderB = Self.key(2, config: 0), sceneB = Self.key(2, config: 1)
        cache.insert(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: renderA)
        cache.insertSceneTap(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: sceneA, pairedWith: renderA)
        cache.insert(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: renderB)
        cache.insertSceneTap(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: sceneB, pairedWith: renderB)
        #expect(cache.statistics.entries == 4 && cache.sceneTapStatistics.entries == 2 && cache.sceneTapStatistics.bytes == entry * 2)
        #expect(cache.sceneTapKeys(pairedWith: renderA) == [sceneA])
        // Touch A's scene surface (most recent), then overflow: the oldest *pair* goes, B's render and scene together,
        // even though B's scene surface was used after A's render surface.
        _ = cache.lookup(sceneB)
        _ = cache.lookup(renderA)
        _ = cache.lookup(sceneA)
        let renderC = Self.key(3, config: 0)
        cache.insert(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: renderC)
        #expect(!cache.contains(renderB) && !cache.contains(sceneB), "B's pair is evicted together")
        #expect(cache.contains(renderA) && cache.contains(sceneA) && cache.contains(renderC))
        // Pinned A: its newest render surface and its scene surface survive a memory warning; C goes.
        cache.pin([renderA.sourceHash])
        cache.evictUnleased()
        #expect(cache.contains(renderA) && cache.contains(sceneA) && !cache.contains(renderC))
        #expect(cache.statistics.bytes == entry * 2 && cache.sceneTapStatistics.entries == 1)
        // A newer render surface of A (another white balance) becomes the protected one; the old pair is evictable.
        let renderA2 = Self.key(1, config: 2), sceneA2 = Self.key(1, config: 3)
        cache.insert(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: renderA2)
        cache.insertSceneTap(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: sceneA2, pairedWith: renderA2)
        cache.evictUnleased()
        #expect(cache.contains(renderA2) && cache.contains(sceneA2))
        #expect(!cache.contains(renderA) && !cache.contains(sceneA), "the older pair of a pinned photo is an ordinary LRU pair")
        // A scene surface inserted after its render surface was evicted is an ordinary LRU entry.
        cache.pin([])
        let orphan = Self.key(4, config: 1)
        cache.insertSceneTap(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: orphan, pairedWith: Self.key(4, config: 0))
        cache.evictUnleased()
        #expect(cache.statistics.entries == 0 && cache.statistics.bytes == 0 && cache.sceneTapStatistics.entries == 0)
    }

    @Test("Fit LRU: the newest-surface rule of a pinned photo ignores its scene surfaces (S08 rule unchanged)")
    func newestRuleIgnoresScene() throws {
        let entry = try S04CacheAndSchedulingTests.lease(side: 32).byteCount
        let inspection = S04CacheAndSchedulingTests.inspection
        let cache = MaterializedPreviewCache(limitBytes: entry)
        let render = Self.key(9, config: 0), scene = Self.key(9, config: 1)
        cache.pin([render.sourceHash])
        cache.insert(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: render)
        cache.insertSceneTap(try S04CacheAndSchedulingTests.lease(side: 32), inspection: inspection, for: scene, pairedWith: render)
        // Over the limit, but both are protected: the scene surface being newer must not unprotect the render surface.
        #expect(cache.contains(render) && cache.contains(scene) && cache.statistics.evictions == 0)
    }

    @Test("Buffer domain: the scene tap has its own scene-linear domain; the two existing domains keep their raw values")
    func sceneDomain() throws {
        #expect(BufferDescriptor.Domain.providerSceneLinear.rawValue == "providerSceneLinear")
        #expect(BufferDescriptor.Domain.providerRenderedLinear.rawValue == "providerRenderedLinear"
            && BufferDescriptor.Domain.renderedFileLinear.rawValue == "renderedFileLinear")
        let lease = try S04CacheAndSchedulingTests.lease(side: 8)
        #expect(lease.descriptor.domain == .providerRenderedLinear, "the default domain is unchanged")
        let scene = SceneTap.relabelled(lease)
        #expect(scene.descriptor.domain == .providerSceneLinear && scene.descriptor.storageOwner == SceneTap.storageOwner)
        #expect(scene.texture === lease.texture && scene.descriptor.width == 8 && scene.descriptor.sourceConfigHash == lease.descriptor.sourceConfigHash
            && scene.descriptor.resolutionScale == lease.descriptor.resolutionScale)
        let decoded = try JSONDecoder().decode(BufferDescriptor.Domain.self, from: Data("\"providerSceneLinear\"".utf8))
        #expect(decoded == .providerSceneLinear)
    }

    @Test("The rendered-file provider returns no scene data from every scene-tap call")
    func renderedProviderHasNoSceneData() throws {
        let context = try MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)
        let provider = ImageIORenderedProvider(renderContext: context)
        let base = Self.config()
        let tap = try #require(SceneTap.configuration(for: base, configHash: Self.digester.sha256(of: try base.encoded()), digester: Self.digester))
        let source = RawSourceHandle(url: URL(fileURLWithPath: "/nonexistent.jpg"), sourceHash: base.sourceHash, orientation: .up,
                                     declaredWidth: 10, declaredHeight: 10, cameraModel: nil)
        let asSurface: any SurfaceProvider = provider
        let sceneSource = try #require(asSurface.sceneTapSource)
        #expect(try sceneSource.decodeSceneTapFit(source, scene: tap, longEdge: 64, ephemeralContext: true) == nil)
        #expect(try sceneSource.decodeSceneTap(source, scene: tap, target: .fit(longEdge: 64), isCancelled: { false }) == nil)
        #expect(try sceneSource.sceneTapFullResolutionImage(source, scene: tap) == nil)
        let raw: any SurfaceProvider = CIRAWFilterProvider(renderContext: context)
        #expect(raw.sceneTapSource != nil)
    }
}
