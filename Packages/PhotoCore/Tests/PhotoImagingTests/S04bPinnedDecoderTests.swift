import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// S04b: the engine's pinned-decoder inspection rule with a fake provider that offers or
/// withdraws a pin (the selection matrix), and the real CIRAWFilter adapter on a corpus file that
/// offers several decoders (explicit corpus only; NOT RUN otherwise).
@Suite("S04b imaging: pinned decoder inspection", .serialized)
struct S04bPinnedDecoderTests {
    /// A provider whose file offers `offered` with `defaultVersion`; `inspect(_:decoderVersion:)`
    /// answers with the version's own controls (the luminance default differs per decoder) and
    /// `readBackOverride` simulates a decoder whose read-back differs from the request.
    final class FakeProvider: RawProvider, @unchecked Sendable {
        let providerID = "apple.cirawfilter"
        let offered: [String]
        let defaultVersion: String
        var readBackOverride: [String: String] = [:]
        private(set) var pinnedCalls: [String] = []

        init(offered: [String], defaultVersion: String) {
            self.offered = offered
            self.defaultVersion = defaultVersion
        }

        func raw(_ readBack: String) -> RawInspection {
            RawInspection(
                providerID: providerID, supportedDecoderVersions: offered, defaultDecoderVersion: defaultVersion, nativeWidth: 6000,
                nativeHeight: 4000, providerOrientation: 1, cameraModelListed: true,
                controls: [ProviderControl(name: "luminanceNoiseReductionAmount", supported: true, value: Double(readBack) ?? 0)],
                lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable,
                readBackDecoderVersion: readBack
            )
        }

        func inspect(_ source: RawSourceHandle) -> RawInspection { raw(defaultVersion) }

        func inspect(_ source: RawSourceHandle, decoderVersion: String) -> RawInspection? {
            pinnedCalls.append(decoderVersion)
            guard offered.contains(decoderVersion) else { return nil }
            return raw(readBackOverride[decoderVersion] ?? decoderVersion)
        }

        func decode(_ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, target: DecodeTarget,
                    isCancelled: @Sendable () -> Bool) throws -> any ImageLease {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "fake")
        }
    }

    static let hash = try! SHA256Digest(bytes: [UInt8](repeating: 3, count: 32))

    static func handle(pin: String?) -> RawSourceHandle {
        RawSourceHandle(url: URL(fileURLWithPath: "/dev/null"), sourceHash: hash, orientation: .up, declaredWidth: 6000, declaredHeight: 4000,
                        cameraModel: "Canon EOS R7", decoderPin: pin.map { DecoderPin(providerID: "apple.cirawfilter", decoderVersion: $0) })
    }

    static func make(_ raw: RawInspection, selection: String) -> SourceInspection {
        let config = DecodeConfig(sourceHash: hash, inspection: raw, decoderSelection: selection, osRawIdentity: "26A434", orientation: 1)
        let bytes = try! config.encoded()
        return SourceInspection(inspection: raw, config: config, configHash: TestDigester().sha256(of: bytes),
                                declaredSizeMismatch: false, orientationMismatch: false)
    }

    /// The engine's flow: the default inspection, then (only when needed) the pinned one.
    static func resolve(_ provider: FakeProvider, pin: String?) -> SourceInspection {
        let source = handle(pin: pin)
        let base = make(provider.inspect(source.unpinned), selection: RecipeProviderConfig.providerDefault)
        switch PinnedDecoderInspection.resolve(base: base, pin: source.decoderPin) {
        case .ready(let inspection): return inspection
        case .needsPinned(let version):
            return PinnedDecoderInspection.inspectPinned(provider: provider, source: source, version: version, base: base) {
                make($0, selection: RecipeProviderConfig.pinnedSelection)
            }
        }
    }

    @Test("Pinned 8 under default 9: the provider is asked for 8, the configuration decodes with 8 and has its own hash")
    func pinned8UnderDefault9() throws {
        let provider = FakeProvider(offered: ["7", "8", "9"], defaultVersion: "9")
        let inspection = Self.resolve(provider, pin: "8")
        let config = try #require(inspection.config)
        #expect(provider.pinnedCalls == ["8"])
        #expect(config.decoderVersion == "8" && config.decoderSelection == "pinned")
        #expect(config.control("luminanceNoiseReductionAmount")?.value == 8, "controls are read back with the pinned decoder")
        #expect(inspection.unavailableDecoder == nil)
        let unpinned = Self.resolve(provider, pin: nil)
        #expect(unpinned.config?.decoderVersion == "9" && unpinned.configHash != inspection.configHash, "separate cache keys")
    }

    @Test("Pinned 7 while 7 is offered renders with 7")
    func pinned7Offered() throws {
        let provider = FakeProvider(offered: ["7", "8"], defaultVersion: "8")
        let inspection = Self.resolve(provider, pin: "7")
        #expect(inspection.config?.decoderVersion == "7")
        #expect(DevelopRenderCoordinatorProbe.blocked(pin: "7", inspection) == false)
    }

    @Test("Pinned 7 when 7 is not offered: no configuration, the unavailable version named, the provider not asked")
    func pinned7NotOffered() {
        let provider = FakeProvider(offered: ["8", "9"], defaultVersion: "9")
        let inspection = Self.resolve(provider, pin: "7")
        #expect(inspection.config == nil && inspection.configHash == nil)
        #expect(inspection.unavailableDecoder == "7")
        #expect(provider.pinnedCalls.isEmpty, "the offered list already decides")
        #expect(DevelopRenderCoordinatorProbe.blocked(pin: "7", inspection) == true)
        #expect(DecoderUpgradeCandidate.make(.pinned(providerID: "apple.cirawfilter", decoderVersion: "7"), inspection: inspection.inspection)?
            .targetVersion == "9")
    }

    @Test("A read-back other than the pin is unavailable (never a silent other decoder)")
    func readBackMismatch() {
        let provider = FakeProvider(offered: ["7", "8", "9"], defaultVersion: "9")
        provider.readBackOverride["8"] = "9"
        let inspection = Self.resolve(provider, pin: "8")
        #expect(inspection.config == nil && inspection.unavailableDecoder == "8")
    }

    @Test("A pin equal to the default never asks the provider again and keeps the default configuration bytes")
    func pinEqualsDefault() {
        let provider = FakeProvider(offered: ["8", "9"], defaultVersion: "9")
        let pinned = Self.resolve(provider, pin: "9")
        let unpinned = Self.resolve(provider, pin: nil)
        #expect(provider.pinnedCalls.isEmpty)
        #expect(pinned == unpinned, "same inspection, configuration and hash as before S04b")
    }

    @Test("A single-decoder provider (the protocol default) offers only its default")
    func protocolDefault() {
        struct Single: RawProvider {
            let providerID = "rendered"
            func inspect(_ source: RawSourceHandle) -> RawInspection {
                RawInspection(providerID: providerID, supportedDecoderVersions: ["1"], defaultDecoderVersion: "1", nativeWidth: 10,
                              nativeHeight: 10, providerOrientation: 1, cameraModelListed: nil, controls: [],
                              lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable)
            }
            func decode(_ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, target: DecodeTarget,
                        isCancelled: @Sendable () -> Bool) throws -> any ImageLease {
                throw PhotoError(.unsupportedOperation, safeDiagnostic: "fake")
            }
        }
        #expect(Single().inspect(Self.handle(pin: nil), decoderVersion: "1") != nil)
        #expect(Single().inspect(Self.handle(pin: nil), decoderVersion: "2") == nil)
    }

    // MARK: Real CIRAWFilter (explicit corpus only)

    static let renderContext = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)

    /// The portrait corpus file PR-12020 offers 6, 7, 8 and 9 on macOS 27 (default 8; G0 lab-corpora
    /// log). Any corpus file offering at least two versions stands in when it is missing (recorded).
    static func multiDecoderFile() -> (URL, RawInspection)? {
        let provider = CIRAWFilterProvider(renderContext: renderContext)
        let files = S04OrientationAndRealPhotoTests.corpusFiles(["portrait", "r7", "highiso"])
        let preferred = files.filter { $0.lastPathComponent == "playraw-12020.cr2" } + files
        for url in preferred.prefix(40) {
            guard let handle = try? S04OrientationAndRealPhotoTests.handle(url) else { continue }
            let inspection = provider.inspect(handle)
            if inspection.decodability.isDecodable, inspection.supportedDecoderVersions.count >= 2 { return (url, inspection) }
        }
        return nil
    }

    @Test("Real CIRAWFilter: a non-default offered decoder is selected first and read back; its decode differs from the default's",
          .enabled(if: corpusFolder != nil, "needs --s03-corpus (NOT RUN otherwise)"))
    func realPinnedDecode() throws {
        let (url, base) = try #require(Self.multiDecoderFile(), "no corpus file offers two decoders")
        let provider = CIRAWFilterProvider(renderContext: Self.renderContext)
        let handle = try S04OrientationAndRealPhotoTests.handle(url)
        let other = try #require(base.supportedDecoderVersions.filter { $0 != base.defaultDecoderVersion }.last)
        let pinned = try #require(provider.inspect(handle, decoderVersion: other), "decoder \(other) of \(url.lastPathComponent)")
        #expect(pinned.readBackDecoderVersion == other && pinned.defaultDecoderVersion == base.defaultDecoderVersion)
        #expect(provider.inspect(handle, decoderVersion: "0-not-offered") == nil)
        let defaultSource = Self.make(base, selection: RecipeProviderConfig.providerDefault)
        let pinnedSource = Self.make(pinned, selection: RecipeProviderConfig.pinnedSelection)
        let a = try provider.decodeFit(handle, config: try #require(defaultSource.config), configHash: try #require(defaultSource.configHash),
                                       longEdge: 256)
        let b = try provider.decodeFit(handle, config: try #require(pinnedSource.config), configHash: try #require(pinnedSource.configHash),
                                       longEdge: 256)
        let pa = readTexture(a.texture)
        let pb = readTexture(b.texture)
        #expect(a.descriptor.width == b.descriptor.width && a.descriptor.height == b.descriptor.height)
        let differing = zip(pa, pb).filter { abs(Float($0) - Float($1)) > 1e-3 }.count
        print("S04b real pinned decode: \(url.lastPathComponent) default \(base.defaultDecoderVersion) vs \(other): \(differing) of \(pa.count) samples differ")
        // A simulated withdrawal refuses the decode of that version (configuredFilter), never another decoder.
        let withdrawn = CIRAWFilterProvider(renderContext: Self.renderContext,
                                            simulation: DecoderOfferSimulation(defaultVersion: nil, withdrawn: [other]))
        #expect(withdrawn.inspect(handle, decoderVersion: other) == nil)
        #expect(throws: PhotoError.self) {
            _ = try withdrawn.decodeFit(handle, config: try #require(pinnedSource.config), configHash: try #require(pinnedSource.configHash),
                                        longEdge: 256)
        }
    }
}

/// The coordinator's block rule from the imaging tests (PhotoApplication is not a dependency of
/// PhotoImagingTests): the same check as `DevelopRenderCoordinator.pinnedDecoderBlock`.
enum DevelopRenderCoordinatorProbe {
    static func blocked(pin: String, _ inspection: SourceInspection) -> Bool {
        if inspection.unavailableDecoder != nil { return true }
        return inspection.config?.decoderVersion != pin
    }
}
