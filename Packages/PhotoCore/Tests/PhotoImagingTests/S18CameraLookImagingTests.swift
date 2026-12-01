import CoreImage
import Foundation
import PhotoDomain
@testable import PhotoImaging
import Testing

/// S18a in PhotoImaging (S18 brief section 9, K-3…K-8; operator sheet sections 1, 4 and 5): the
/// look store, the `cameraLook` graph node and its preflight, the table texels, analysis node v3,
/// and — when the kernel library is built (`TR_PHOTOIMAGING_METALLIB`) — the GPU against the CPU
/// reference. The looks are the committed synthetic fixtures (`Tests/Fixtures/camera-looks/`);
/// nothing here is fitted to a camera and nothing claims colour fidelity.
@Suite("S18a: camera look store, graph node, analysis v3 and kernel", .serialized)
struct S18CameraLookImagingTests {
    static func fixtures(filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/camera-looks/valid", directoryHint: .isDirectory)
    }

    /// A private copy of the valid fixtures in a temporary folder (so a test can alter one).
    static func temporaryCopy() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "s18-looks-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: fixtures(), to: folder)
        return folder
    }

    static func store(_ folder: URL = fixtures()) -> CameraLookStore {
        CameraLookStore(bundled: nil, test: CameraLookStore.testLocation(directory: folder))
    }

    static func reference(_ store: CameraLookStore, id: String = "test.synthetic.a", version: Int = 1) throws -> CameraLookReference {
        try #require(store.snapshot.looks.first { $0.reference.id == id && $0.reference.version == version }?.reference)
    }

    static func inspection(providerID: String = "apple.cirawfilter") -> RawInspection {
        RawInspection(providerID: providerID, supportedDecoderVersions: ["8", "7"], defaultDecoderVersion: "8", nativeWidth: 6960, nativeHeight: 4640,
                      providerOrientation: 1, cameraModelListed: true, controls: [], lensCorrection: LensCorrectionState(supported: false, enabled: false),
                      decodability: .decodable)
    }

    // MARK: Store (K-7, K-8)

    @Test("K-8: the store loads every manifest row whose file matches its hash and labels; test looks are labelled synthetic and never qualified")
    func storeLoads() async throws {
        let store = Self.store()
        let snapshot = await store.catalog()
        #expect(snapshot.looks.count == 4 && snapshot.refused.isEmpty)
        #expect(snapshot.looks.allSatisfy { $0.isTestLook && $0.displayName.hasSuffix("(synthetic)") && $0.qualification == .unqualified && $0.substitutes.isEmpty })
        let a = try Self.reference(store)
        let tables = try store.tables(for: a)
        #expect(tables.residualSize == 17 && tables.toneMode == .perChannel && tables.tone.count == 1025)
        #expect(tables.matrix == [1.10, -0.06, -0.04, -0.05, 1.08, -0.03, -0.02, -0.08, 1.10])
        #expect(try store.tables(for: try Self.reference(store, id: "test.synthetic.b")).toneMode == .luminance)
        #expect(store.counts.loads == 1, "verified and parsed once")
        // The exact bytes or nothing: another hash of the same id and version is missing, never served.
        let other = try CameraLookReference(id: a.id, version: a.version, sha256: SHA256Digest(bytes: [UInt8](repeating: 7, count: 32)))
        #expect(caughtPhotoError { _ = try store.tables(for: other) }?.code == .missingProfile)
        #expect(caughtPhotoError { _ = try CameraLookStore.empty.tables(for: a) }?.code == .missingProfile)
        #expect(CameraLookStore.empty.snapshot == .empty)
        // A bundled location without a manifest (this build ships none) is simply no look.
        let none = CameraLookStore(bundled: CameraLookStore.bundledLocation(resources: FileManager.default.temporaryDirectory.appending(path: "no-such-\(UUID().uuidString)")))
        #expect(none.snapshot.looks.isEmpty && none.snapshot.refused.isEmpty)
    }

    @Test("K-7, K-8: one altered byte, a missing file or a manifest hash that does not match makes that look unavailable; the others still load")
    func storeRefuses() throws {
        let folder = try Self.temporaryCopy()
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = Self.store(folder)
        let a = try Self.reference(good)
        // One byte of TEST-LOOK-A changed (still JSON): its hash no longer matches the manifest.
        let file = folder.appending(path: "test.synthetic.a/1.trlook.json")
        var bytes = [UInt8](try Data(contentsOf: file))
        let index = try #require(bytes.indices.dropFirst(bytes.count / 2).first { bytes[$0] >= UInt8(ascii: "0") && bytes[$0] < UInt8(ascii: "9") })
        bytes[index] += 1
        try Data(bytes).write(to: file)
        try FileManager.default.removeItem(at: folder.appending(path: "test.synthetic.identity/1.trlook.json"))
        let store = Self.store(folder)
        let snapshot = store.snapshot
        #expect(snapshot.looks.map(\.reference.token).sorted() == ["test.synthetic.a@2", "test.synthetic.b@1"])
        #expect(snapshot.refused.count == 2 && snapshot.refused.contains { $0.id == "test.synthetic.a" && $0.version == 1 && $0.reason.contains("integrity") })
        #expect(snapshot.refused.contains { $0.id == "test.synthetic.identity" && $0.reason.contains("missing") })
        #expect(snapshot.resolution(for: CameraLookValues(look: a)) == .damaged(a, reason: try #require(snapshot.refused.first { $0.id == a.id }?.reason)))
        #expect(caughtPhotoError { _ = try store.tables(for: a) }?.code == .integrityFailure, "a tampered look is never rendered and never replaced")
        // A manifest that is not valid: every look of that folder is unavailable, with the reason.
        try Data("{\"looks\":[],\"schemaVersion\":7}".utf8).write(to: folder.appending(path: "camera-looks.json"))
        let broken = Self.store(folder).snapshot
        #expect(broken.looks.isEmpty && broken.refused.count == 1 && broken.refused[0].reason.contains("rejected"))
    }

    // MARK: Graph node and preflight (K-3, K-7)

    @Test("K-3: no cameraLook, no node (an exact bypass); with one, the node sits after lensVignette and before exposure")
    func compile() throws {
        let store = Self.store()
        let a = try Self.reference(store)
        #expect(DevelopGraph.nodes(DevelopValues()).isEmpty)
        #expect(DevelopGraph.compile(DevelopValues()).first { $0.slot == .cameraLook }?.node == nil)
        let values = DevelopValues(exposure: try ExposureValue(hundredths: 100), basicTone: try BasicToneValues(contrast: 10, highlights: 0, shadows: 0, whites: 0, blacks: 0),
                                   cameraLook: CameraLookValues(look: a))
        #expect(DevelopGraph.nodes(values) == [.cameraLook(a), .exposure(hundredths: 100), .basicTone(values.basicTone)],
                "the look precedes exposure; exposure and Basic tone still follow each other (their fusion is unchanged)")
        let image = CIImage(color: CIColor(red: 0.2, green: 0.3, blue: 0.4, colorSpace: WorkingSpaces.linearRec2020) ?? .gray)
            .cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        #expect(try DevelopGraph.apply(DevelopValues(), to: image, kernels: nil) === image, "identity returns the input object")
        #expect(try DevelopGraph.apply(values, to: image, kernels: nil, before: .cameraLook) === image, "the slot's input is the provider surface")
    }

    @Test("K-7: a look node never renders without its look — missing store, unknown hash, missing kernel, another camera, a rendered file")
    func refusals() throws {
        let store = Self.store()
        let looks = CameraLookRenderResources(store: store)
        let a = try Self.reference(store)
        let values = DevelopValues(cameraLook: CameraLookValues(look: a))
        let image = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        // The walker: without the look resources, or without the kernel, it throws; it never returns the input.
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(values, to: image, kernels: nil) }?.code == .missingProfile)
        #expect(caughtPhotoError { _ = try DevelopGraph.apply(values, to: image, kernels: nil, looks: looks) }?.code == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(values, kernels: nil) }?.code == .missingProfile)
        #expect(caughtPhotoError { try DevelopGraph.preflight(values, kernels: nil, looks: looks) }?.code == .resourceUnavailable)
        #expect(caughtPhotoError { try DevelopGraph.preflight(DevelopValues(), kernels: nil, looks: nil) } == nil, "Apple native needs nothing")
        let unknown = DevelopValues(cameraLook: CameraLookValues(look: try CameraLookReference(id: "canon-eos-r7.faithful", version: 1,
                                                                                               sha256: SHA256Digest(bytes: [UInt8](repeating: 3, count: 32)))))
        #expect(caughtPhotoError { try DevelopGraph.preflight(unknown, kernels: nil, looks: looks) }?.code == .missingProfile)
        #expect(caughtPhotoError { try DevelopGraph.preflight(unknown, kernels: nil, looks: CameraLookRenderResources(store: .empty)) }?.code == .missingProfile)
        // Applicability to the source (the fixtures are for the Canon EOS R7 on apple.cirawfilter).
        func check(_ model: String?, _ inspection: RawInspection = Self.inspection(), _ candidate: DevelopValues? = nil) -> PhotoErrorCode? {
            caughtPhotoError { try CameraLookGuard.check(candidate ?? values, inspection: inspection, cameraModel: model, looks: looks) }?.code
        }
        #expect(check("Canon EOS R7") == nil && check(" canon  eos r7") == nil)
        #expect(check("Canon EOS R10") == .unsupportedOperation && check(nil) == .unsupportedOperation)
        #expect(check("Canon EOS R7", Self.inspection(providerID: "other.provider")) == .unsupportedOperation)
        #expect(check("Canon EOS R7", Self.inspection(providerID: RenderedProviderIdentity.providerID)) == .unsupportedOperation)
        #expect(check("Canon EOS R10", Self.inspection(), DevelopValues()) == nil, "Apple native applies to every source")
        #expect(check("Canon EOS R7", Self.inspection(), unknown) == .missingProfile)
        #expect(caughtPhotoError { try CameraLookGuard.check(values, inspection: Self.inspection(), cameraModel: "Canon EOS R7", looks: nil) }?.code == .missingProfile)
    }

    /// A background preview is built from a surface and a recipe that arrive in two calls; the
    /// surface carries its source's facts so the same guard runs before the graph is built.
    @Test("K-7 (preview builds): the source facts of a preview surface refuse a look that is not for that source, and a look this copy does not have")
    func previewSourceFacts() throws {
        let store = Self.store()
        let looks = CameraLookRenderResources(store: store)
        let values = DevelopValues(cameraLook: CameraLookValues(look: try Self.reference(store)))
        func code(_ facts: PreviewSourceFacts, _ candidate: DevelopValues? = nil, withLooks: Bool = true) -> PhotoErrorCode? {
            caughtPhotoError { try facts.check(candidate ?? values, looks: withLooks ? looks : nil) }?.code
        }
        #expect(code(PreviewSourceFacts(inspection: Self.inspection(), cameraModel: "Canon EOS R7")) == nil)
        #expect(code(PreviewSourceFacts(inspection: Self.inspection(), cameraModel: "Canon EOS R10")) == .unsupportedOperation, "another camera")
        #expect(code(PreviewSourceFacts(inspection: Self.inspection(), cameraModel: nil)) == .unsupportedOperation, "no recorded model")
        #expect(code(PreviewSourceFacts(inspection: Self.inspection(providerID: "other.provider"), cameraModel: "Canon EOS R7")) == .unsupportedOperation)
        #expect(code(PreviewSourceFacts(inspection: Self.inspection(providerID: RenderedProviderIdentity.providerID), cameraModel: "Canon EOS R7"))
            == .unsupportedOperation, "a rendered file")
        #expect(code(PreviewSourceFacts(inspection: Self.inspection(), cameraModel: "Canon EOS R7"), withLooks: false) == .missingProfile)
        #expect(code(PreviewSourceFacts(inspection: Self.inspection(), cameraModel: "Canon EOS R10"), DevelopValues()) == nil, "Apple native applies to every source")
    }

    // MARK: Table texels

    @Test("The table texels carry each Float32 value as hi + lo; a residual node row is stored at rows r and 2N-1-r")
    func texels() throws {
        let store = Self.store()
        let tables = try store.tables(for: try Self.reference(store, version: 2))   // N = 9
        let tone = CameraLookTexels.tone(tables)
        #expect(tone.count == 1025 * 4)
        for index in stride(from: 0, to: 1025, by: 7) {
            #expect(tone[index * 4] + tone[index * 4 + 1] == tables.tone[index] && tone[index * 4] == Float(Float16(tables.tone[index])) && tone[index * 4 + 3] == 1)
        }
        let residual = CameraLookTexels.residual(tables)
        let n = tables.residualSize
        #expect(residual.width == n * n && residual.height == 2 * n && residual.high.count == n * n * 2 * n * 4)
        for (r, g, b) in [(0, 0, 0), (1, 2, 3), (8, 0, 5), (4, 8, 8), (8, 8, 8)] {
            let node = ((r * n + g) * n + b) * 3
            for row in [r, 2 * n - 1 - r] {
                let texel = (row * residual.width + g * n + b) * 4
                for channel in 0..<3 {
                    #expect(residual.high[texel + channel] + residual.low[texel + channel] == tables.residual[node + channel], "(\(r), \(g), \(b)) row \(row)")
                }
            }
        }
        let uniforms = CameraLookUniforms(tables)
        #expect(uniforms.shape == [9, 0, Float(CameraLookEvaluator.luminanceFloor), 0] && uniforms.transferA[3] == 1024)
        #expect(uniforms.row0 == [1.10, -0.06, -0.04, 0] && uniforms.weights == [0.2627, 0.6780, 0.0593, 0])
        let resources = CameraLookRenderResources(store: store)
        _ = try resources.textures(for: try Self.reference(store, version: 2))
        _ = try resources.textures(for: try Self.reference(store, version: 2))
        #expect(resources.counts.builds == 1 && resources.counts.hits == 1, "a look's textures are built once and cached by hash")
    }

    // MARK: Analysis node v3 (T-AN3…)

    static func analysisImage() -> ToneAnalysisImage {
        var state: UInt64 = 0x5118_0003
        func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        let width = 96, height = 64
        let samples = (0..<(width * height * 4)).map { index in index % 4 == 3 ? 1.0 : next() * 1.05 - 0.02 }
        return ToneAnalysis.make(width: width, height: height, channels: 4) { samples[$0] }
    }

    @Test("T-AN3: analysis node v3 with no look is the v2 content byte for byte; T-AN3-L: with a look it is the CPU reference applied to A0")
    func analysisNode() throws {
        #expect(AnalysisNode.version == 3 && ToneAnalysisImage.version == 1 && AnalysisNode.vignettingKeyNone == "none")
        let base = Self.analysisImage()
        #expect(ToneAnalysis.applying(look: nil, to: base).contentBytes == base.contentBytes)
        let store = Self.store()
        let tables = try store.tables(for: try Self.reference(store))
        let looked = ToneAnalysis.applying(look: tables, to: base)
        #expect(looked.rgb.map(\.bitPattern) == CameraLookEvaluator.apply(rgb: base.rgb, tables: tables).map(\.bitPattern))
        #expect(looked.contentBytes != base.contentBytes && looked.width == base.width && looked.height == base.height)
        for pixel in stride(from: 0, to: base.pixelCount, by: 97) {
            let y = BasicToneCurve.luminance(Double(looked.rgb[pixel * 3]), Double(looked.rgb[pixel * 3 + 1]), Double(looked.rgb[pixel * 3 + 2]))
            #expect(looked.logLuminance[pixel] == Float(BasicToneCurve.logLuminance(y)))
        }
        // The provider-clip plateau facts stay those of A0: clipping is a property of the provider's output.
        #expect(looked.clipped == base.clipped && looked.channelMaxima == base.channelMaxima && looked.plateauChannels == base.plateauChannels
            && looked.clippedCount == base.clippedCount && looked.plateauFractions == base.plateauFractions)
        // Clarity's coefficients follow the analysis input.
        #expect(AnalysisNode.make(looked, kinds: [.tone, .clarity]).clarity != nil)
    }

    @Test("T-AN3-K: changing only the look changes the analysis key and nothing in the materialized key")
    func analysisKeys() throws {
        let digester = TestDigester()
        let surface = MaterializedPreviewCache.Key(sourceHash: digester.sha256(of: Data([1])), orientation: 1)
        let a = try SHA256Digest(bytes: [UInt8](repeating: 0xA1, count: 32)), b = try SHA256Digest(bytes: [UInt8](repeating: 0xB2, count: 32))
        let native = ToneAnalysisCache.Key(surface: surface, version: ToneAnalysisImage.version)
        let lookA = ToneAnalysisCache.Key(surface: surface, version: ToneAnalysisImage.version, look: a)
        let lookB = ToneAnalysisCache.Key(surface: surface, version: ToneAnalysisImage.version, look: b)
        #expect(native != lookA && lookA != lookB && lookA.surface == native.surface && native.look == nil)
        #expect(lookA == ToneAnalysisCache.Key(surface: surface, version: ToneAnalysisImage.version, look: a))
    }

    // MARK: GPU (phase 2: needs the built kernel library)

    static func sweep(width: Int, height: Int) -> [Float] {
        // A gamut sweep: R along x, G along y, B in 16 bands, each from -0.1 to 1.3; alpha 0.5.
        var pixels = [Float](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                pixels[index] = Float(-0.1 + 1.4 * Double(x) / Double(width - 1))
                pixels[index + 1] = Float(-0.1 + 1.4 * Double(y) / Double(height - 1))
                pixels[index + 2] = Float(-0.1 + 1.4 * Double((x / 64 + (y / 64) * 4) % 16) / 15)
                pixels[index + 3] = 0.5
            }
        }
        return pixels
    }

    @Test("T-LK-5 (GPU): trCameraLook against the CPU reference on a 1024² gamut sweep, within 2e-4 encoded plus one half-float ulp; alpha passes; T-LK-TILE",
          .enabled(if: photoImagingMetallib != nil))
    func gpuAgainstReference() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        let store = Self.store()
        let looks = CameraLookRenderResources(store: store)
        let width = 1024, height = 1024
        let input = Self.sweep(width: width, height: height)
        let image = Pixels.image(input, width: width, colorSpace: WorkingSpaces.linearRec2020)
        for (id, version) in [("test.synthetic.a", 1), ("test.synthetic.b", 1), ("test.synthetic.a", 2), ("test.synthetic.identity", 1)] {
            let reference = try Self.reference(store, id: id, version: version)
            let tables = try store.tables(for: reference)
            let values = DevelopValues(cameraLook: CameraLookValues(look: reference))
            let output = Pixels.renderFloat(try DevelopGraph.apply(values, to: image, kernels: kernels, looks: looks),
                                            context: S04ExposureAndKernelTests.floatContext, width: width, height: height,
                                            colorSpace: WorkingSpaces.linearRec2020)
            var worst = 0.0, alphaChanged = 0
            for pixel in 0..<(width * height) {
                let index = pixel * 4
                let expected = CameraLookEvaluator.encoded((Double(input[index]), Double(input[index + 1]), Double(input[index + 2])), tables: tables)
                for (channel, want) in [expected.0, expected.1, expected.2].enumerated() {
                    worst = max(worst, abs(TransferTRC.encode(Double(output[index + channel])) - want))
                }
                if output[index + 3] != input[index + 3] { alphaChanged += 1 }
            }
            // The bound of operator sheet section 1: 2e-4 in the encoded value (the float render adds no half-float rounding).
            #expect(worst <= 2e-4, "\(id) v\(version): worst encoded difference \(worst)")
            #expect(alphaChanged == 0, "alpha passes through")
            // T-LK-TILE on the GPU: 512-row bands against the whole frame, within one half-float ulp.
            let whole = Pixels.renderHalf(try DevelopGraph.apply(values, to: image, kernels: kernels, looks: looks),
                                          context: S04ExposureAndKernelTests.floatContext, width: width, height: height, colorSpace: WorkingSpaces.linearRec2020)
            var differing = 0
            for band in 0..<2 {
                let rows = 512
                let bandInput = Array(input[(band * rows * width * 4)..<((band + 1) * rows * width * 4)])
                let bandImage = Pixels.image(bandInput, width: width, colorSpace: WorkingSpaces.linearRec2020)
                let rendered = Pixels.renderHalf(try DevelopGraph.apply(values, to: bandImage, kernels: kernels, looks: looks),
                                                 context: S04ExposureAndKernelTests.floatContext, width: width, height: rows, colorSpace: WorkingSpaces.linearRec2020)
                for index in 0..<rendered.count {
                    let a = rendered[index], b = whole[band * rows * width * 4 + index]
                    if a != b, abs(Float(a) - Float(b)) > max(abs(Float(a)), abs(Float(b))) * 0x1p-10 { differing += 1 }
                }
            }
            #expect(differing == 0, "\(id) v\(version): bands equal the whole frame within one half-float ulp")
        }
    }
}
