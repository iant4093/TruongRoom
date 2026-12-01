import Foundation
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging
import Testing

/// ADR-101: the per-component double-correction guard with the recorded built-in lens correction, the
/// status rows per component, and the engine's recorded-value layer (its own configuration and hash).
@Suite("ADR-101 per-component guard and the recorded value in the engine", .serialized)
struct ADR101LensGuardTests {
    static func profile(_ components: Set<LensComponent>) throws -> LensProfileValues {
        let reference = try LensProfileReference(calibAspect: 1.5, calibCrop: 1.6, key: "Test|Lens", mountRelation: .native, name: "Test lens",
                                                 source: .lensfun, sourceVersion: "v")
        let resolution = try LensProfileResolution(
            distortion: components.contains(.distortion) ? .poly3(k1: -0.01) : nil,
            tca: components.contains(.chromaticAberration) ? .linear(red: 1.0002, blue: 0.9998) : nil,
            vignetting: components.contains(.vignetting) ? .pa(k1: -0.3, k2: 0.1, k3: 0) : nil,
            flags: [], imageCrop: 1.6, orientation: .up, realFocal: 35
        )
        return try LensProfileValues(enabled: true, profile: reference, resolved: resolution)
    }

    static func refused(_ values: DevelopValues, _ state: LensCorrectionState, rendered: Bool = false) -> Bool {
        do throws(PhotoError) {
            try LensCorrectionGuard.check(values, decoder: state, renderedSource: rendered)
            return false
        } catch {
            return error.code == .unsupportedOperation
        }
    }

    @Test("Guard matrix: built-in on refuses profile distortion and CA, allows profile vignetting; off (recorded) allows everything")
    func guardMatrix() throws {
        let on = LensCorrectionState(supported: true, enabled: true)
        let sonyRecordedOff = on.effective(recorded: false)
        let r7 = LensCorrectionState(supported: false, enabled: true)
        let all = DevelopValues(lensProfile: try Self.profile([.distortion, .vignetting, .chromaticAberration]))
        let distortion = DevelopValues(lensProfile: try Self.profile([.distortion]))
        let vignetting = DevelopValues(lensProfile: try Self.profile([.vignetting]))
        let ca = DevelopValues(lensProfile: try Self.profile([.chromaticAberration]))
        #expect(Self.refused(all, on) && Self.refused(distortion, on) && Self.refused(ca, on))
        #expect(!Self.refused(vignetting, on), "ADR-101.4: profile vignetting stays allowed")
        for values in [all, distortion, vignetting, ca] {
            #expect(!Self.refused(values, sonyRecordedOff), "a profile on a policy-off file applies normally")
            #expect(!Self.refused(values, r7), "the R7: Apple corrects nothing")
            #expect(Self.refused(values, sonyRecordedOff, rendered: true), "a rendered file: unknown, refused")
        }
        // An enabled profile at amount 0 for distortion, or disabled, renders nothing to refuse.
        #expect(!Self.refused(DevelopValues(lensProfile: try Self.profile([.distortion]).with(.distortion, 0)), on))
        #expect(!Self.refused(DevelopValues(lensProfile: try Self.profile([.distortion]).with(enabled: false)), on))
        #expect(LensCorrectionGuard.builtInCovered(on) == [.distortion, .chromaticAberration] && LensCorrectionGuard.builtInCovered(r7).isEmpty)
    }

    @Test("The guard on a configuration follows its recorded value; an earlier recipe follows the read-back default")
    func guardOnConfiguration() throws {
        let raw = RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: ["8"], defaultDecoderVersion: "8", nativeWidth: 6000, nativeHeight: 4000,
            providerOrientation: 1, cameraModelListed: true, controls: [ProviderControl(name: "lensCorrection", supported: true, value: 1)],
            lensCorrection: LensCorrectionState(supported: true, enabled: true), decodability: .decodable
        )
        let config = DecodeConfig(sourceHash: TestDigester().sha256(of: Data([1])), inspection: raw, decoderSelection: "providerDefault",
                                  osRawIdentity: "25A1", orientation: 1)
        let values = DevelopValues(lensProfile: try Self.profile([.distortion, .vignetting]))
        #expect(throws: PhotoError.self) { try LensCorrectionGuard.check(values, config: config) }
        try LensCorrectionGuard.check(values, config: config.with(builtInLensCorrection: false))
        #expect(throws: PhotoError.self) { try LensCorrectionGuard.check(values, config: config.with(builtInLensCorrection: true)) }
        let inspection = SourceInspection(inspection: raw, config: config.with(builtInLensCorrection: false), configHash: nil,
                                          declaredSizeMismatch: false, orientationMismatch: false)
        try LensCorrectionGuard.check(values, inspection: inspection)
        #expect(!inspection.effectiveLensCorrection.corrects)
    }

    @Test("Status rows per component: built-in on → distortion and CA by the decoder; vignetting is the photo's own")
    func statusRows() throws {
        let identity = LensShotIdentity(cameraMake: "SONY", cameraModel: "ILCE-7M3", lensModel: "FE 55mm F1.8 ZA", focalLength: 55, fNumber: 2,
                                        imageWidth: 6000, imageHeight: 4000)
        let recipe = try Self.profile([.distortion, .vignetting])
        func report(_ decoder: LensCorrectionState) -> LensCorrectionReport {
            LensCorrectionStatusBuilder.report(
                request: LensStatusRequest(shot: identity, decoder: decoder, providerKind: .raw, recipeLens: recipe), loaded: nil,
                databaseStatus: .unavailable(.integrityFailure, reason: "test")
            )
        }
        let on = report(LensCorrectionState(supported: true, enabled: true))
        #expect(on.status(.distortion)?.state == .appliedByDecoder && on.status(.chromaticAberration)?.state == .appliedByDecoder)
        #expect(on.status(.vignetting)?.state == .appliedByTruongRoom)
        let recordedOff = report(LensCorrectionState(supported: true, enabled: true).effective(recorded: false))
        #expect(recordedOff.status(.distortion)?.state == .appliedByTruongRoom && recordedOff.status(.vignetting)?.state == .appliedByTruongRoom)
    }

    static func engine() throws -> DevelopRenderEngine {
        try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib), digester: TestDigester(),
                                diskCache: nil, footprint: ScriptedFootprint.small())
    }

    @Test("Engine: a handle's recorded value gets its own configuration and hash; none keeps the inspection exactly")
    func engineLayer() throws {
        let engine = try Self.engine()
        let source = RawSourceHandle(url: URL(fileURLWithPath: "/synthetic/adr101"), sourceHash: TestDigester().sha256(of: Data([101])),
                                     orientation: .up, declaredWidth: 64, declaredHeight: 48, cameraModel: nil)
        let base = try engine.materializeTestPattern(for: source, width: 64, height: 48)
        let legacy = try #require(engine.cachedInspection(for: source))
        #expect(legacy == base, "an earlier recipe (nothing recorded): the inspection, its configuration and hash unchanged")
        let config = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID(), providerConfig: .baseline(
            for: .raw, builtInLensCorrection: BuiltInLensCorrection(enabled: false, policy: 1, rule: "sonyInterchangeable")
        )), exposure: .zero).providerConfig
        let recorded = source.pinned(to: config)
        #expect(recorded.builtInLensCorrection == false && recorded.decoderPin == nil)
        let off = try #require(engine.cachedInspection(for: recorded))
        #expect(off.config?.builtInLensCorrection == false && off.configHash != base.configHash)
        #expect(off.inspection == base.inspection)
        let again = try #require(engine.cachedInspection(for: recorded))
        #expect(again == off, "cached: the same configuration and hash")
        let on = try #require(engine.cachedInspection(for: source.pinned(to: config.with(builtInLensCorrection: BuiltInLensCorrection(
            enabled: true, policy: 1, rule: "fujifilmGeometry"
        )))))
        #expect(on.configHash != off.configHash && on.configHash != base.configHash)
        #expect(recorded.unpinned == source)
    }
}

/// ADR-101 on real files (explicit list only; NOT RUN otherwise): `TR_ADR101_SURVEY` names a text file
/// of RAW paths (read-only lab clones), `TR_ADR101_EVIDENCE` the JSON written: per file the facts our own
/// parser read and the policy v1 decision, for comparison with the E-EMBEDDED-LENS survey (ExifTool).
@Suite("ADR-101 real-file survey (explicit list only)")
struct ADR101RealFileSurveyTests {
    @Test("Facts and policy v1 for each listed file")
    func survey() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let list = environment["TR_ADR101_SURVEY"], !list.isEmpty else { return }
        let paths = try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        var rows: [[String: Any]] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard case .photo(let metadata) = ImageIOMetadataReader().readMetadata(at: url) else {
                rows.append(["file": url.lastPathComponent, "metadata": "unsupported"])
                continue
            }
            let facts = metadata.embeddedLens ?? EmbeddedLensFacts()
            let decision = EmbeddedLensPolicy.resolve(EmbeddedLensPolicy.Input(make: metadata.make, model: metadata.model, facts: facts))
            var row: [String: Any] = [
                "file": url.lastPathComponent, "make": metadata.make ?? "", "model": metadata.model ?? "", "format": facts.format.rawValue,
                "rule": decision.rule.rawValue, "on": decision.enabled, "verified": decision.verified,
            ]
            if let value = facts.sonyDistortionCorrection { row["sony7036"] = value }
            if let value = facts.nikonDistortionCorrection { row["nikonDistortion"] = value }
            if let value = facts.fujifilmGeometryNonZero { row["fujiGeometryNonZero"] = value }
            if let list = facts.dngOpcodeList3 { row["dngOpcodes"] = list.map { "\($0.id)\($0.optional ? "o" : "")" } }
            rows.append(row)
        }
        #expect(rows.count == paths.count)
        if let out = environment["TR_ADR101_EVIDENCE"], !out.isEmpty {
            let data = try JSONSerialization.data(withJSONObject: ["files": rows], options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: out))
        }
    }
}
