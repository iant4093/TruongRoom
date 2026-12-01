import CoreGraphics
import CoreImage
import Foundation
import os
import PhotoContracts
import PhotoDomain

/// What a head recipe's source guards need to know about the photo a preview surface was decoded
/// from (S18a): its inspection (provider, RAW or rendered file, the decoder's lens state) and its
/// camera model. The canvas and the export check a recipe against the same facts before they
/// render (`DevelopRenderEngine.input(for:)`, `ExportRenderer`); a background preview is built
/// from a surface and a recipe that arrive in two calls, so the surface carries them.
struct PreviewSourceFacts {
    let inspection: RawInspection
    let cameraModel: String?

    /// The camera look guard, exactly as for the canvas and the export: a recipe whose look is not
    /// for this source (another camera, another provider, a rendered file) is `unsupportedOperation`
    /// and a look this copy does not have is `missingProfile`. Either way no preview is written;
    /// a preview is never built without the look or with a look that does not apply.
    ///
    /// For the batch integrator: S17b's `LensCorrectionGuard.check(values, inspection: inspection)`
    /// (never a double lens correction) is not run on this path either; it belongs here, beside
    /// this check, and needs nothing more than these facts.
    func check(_ values: DevelopValues, looks: CameraLookRenderResources?) throws(PhotoError) {
        try CameraLookGuard.check(values, inspection: inspection, cameraModel: cameraModel, looks: looks)
    }
}

/// One background preview item's decoded surface (S07 brief section 3). It lives only between the
/// decode and the encode of one item and is never inserted in the 256 MiB fit LRU, so bulk work
/// never evicts the user's surfaces.
final class PreviewSurfaceLease: PreviewSurface, @unchecked Sendable {
    let lease: SurfaceLease
    /// The source the surface was decoded from, for the head recipe's guards (S18a).
    let source: PreviewSourceFacts
    /// ADR-140 (packet P3b-2): what a scene-tap decode of the same source at the same scale needs, when the head recipe has
    /// a scene-stage node (the recipe arrives with the encode, after this decode). Nil for a surface made elsewhere (tests).
    let decode: (handle: RawSourceHandle, inspection: SourceInspection, longEdge: Int)?

    init(lease: SurfaceLease, source: PreviewSourceFacts, decode: (handle: RawSourceHandle, inspection: SourceInspection, longEdge: Int)? = nil) {
        self.lease = lease
        self.source = source
        self.decode = decode
    }

    var byteCount: Int { lease.byteCount }
}

/// Background preview building on the one heavy lane (S07 brief section 3; ADR-044 item 1): the
/// inspection and the decode run as `bulk.previewBuild` jobs (the lowest class: held while the
/// user edits, after exports, paused at memory warning); the graph and HEIC encode run on the
/// preview-cache writer, which this path **waits** for (never dropped). The graph is the same as
/// Develop's (the head recipe's exposure and Basic tone on the fit surface), so the files are the same previews
/// Develop writes after an accurate render, keyed by the head recipe hash.
extension DevelopRenderEngine: PreviewBuildRenderService {
    static let previewSignposts = OSSignposter(subsystem: "app.truongroom.TruongRoom", category: "previews")

    public func previewExists(_ key: RenderedPreviewKey) -> Bool {
        diskCache?.contains(key) ?? false
    }

    public func inspectForPreview(_ source: RawSourceHandle, requestKey: String) async throws -> SourceInspection {
        try await inspect(source, decoderSelection: RecipeProviderConfig.providerDefault, priority: .previewBuild)
    }

    /// S08: `inspection` is the one resolved for the head recipe's provider overrides (the
    /// coordinator resolves it), so a built preview carries the head's white balance.
    public func decodeForPreview(_ source: RawSourceHandle, inspection: SourceInspection, longEdge: Int, requestKey: String) async throws
        -> any PreviewSurface {
        guard let config = inspection.config, let configHash = inspection.configHash else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "this RAW cannot be decoded by the provider")
        }
        let pixels = inspection.inspection.nativeWidth * inspection.inspection.nativeHeight
        let job = jobDescriptor(.previewDecode, priority: .previewBuild, pixels: pixels, requestKey: requestKey)
        guard let provider = registry.provider(id: config.providerID) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "no provider is registered for this decode configuration")
        }
        let budget = configuration.memoryBudgetBytes
        let estimate = pixels * configuration.decodeBytesPerNativePixel
        let reader = footprintReader
        let lease: SurfaceLease = try await lane.run(priority: DecodePriority.previewBuild.rawValue, descriptor: job) { isCancelled in
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            // The in-job check of background work: it never evicts; it waits for a later admission.
            if reader.physicalFootprint() + estimate > budget {
                throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "not enough memory to build this preview now")
            }
            let interval = Self.previewSignposts.beginInterval("decode")
            defer { Self.previewSignposts.endInterval("decode", interval) }
            return try provider.decodeFit(source, config: config, configHash: configHash, longEdge: longEdge, ephemeralContext: true)
        }
        Self.decodeSignposts.emitEvent("ephemeralContextRelease")
        return PreviewSurfaceLease(lease: lease, source: PreviewSourceFacts(inspection: inspection.inspection, cameraModel: source.cameraModel),
                                   decode: (source, inspection, longEdge))
    }

    /// ADR-140 (packet P3b-2; orchestrator ruling 2026-11-15): the scene tap X₀ of a background preview whose head recipe has a
    /// scene-stage node: decoded now, as a `bulk.previewBuild` job like the surface's own decode (same source, configuration
    /// scale rule and long edge, so it is registered with the surface), never inserted in the fit LRU. Nil (the oracle form,
    /// as on the canvas) without scene data. A version-1 head decodes nothing.
    func previewSceneTap(_ preview: PreviewSurfaceLease, values: DevelopValues, requestKey: String) async throws
        -> (lease: SurfaceLease, input: SceneStageInput)? {
        guard Self.needsSceneTap(values), let decode = preview.decode, let scene = sceneTapConfiguration(decode.inspection),
              let sceneSource = registry.provider(id: CIRAWFilterProvider.identifier)?.sceneTapSource
        else { return nil }
        let inspection = decode.inspection
        let pixels = inspection.inspection.nativeWidth * inspection.inspection.nativeHeight
        let job = jobDescriptor(.previewDecode, priority: .previewBuild, pixels: pixels, requestKey: requestKey)
        let budget = configuration.memoryBudgetBytes
        let estimate = pixels * configuration.decodeBytesPerNativePixel
        let reader = footprintReader
        let longEdge = decode.longEdge, handle = decode.handle
        let lease: SurfaceLease? = try await lane.run(priority: DecodePriority.previewBuild.rawValue, descriptor: job) { isCancelled in
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            if reader.physicalFootprint() + estimate > budget {
                throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "not enough memory to build this preview now")
            }
            let interval = Self.previewSignposts.beginInterval("sceneDecode")
            defer { Self.previewSignposts.endInterval("sceneDecode", interval) }
            return try sceneSource.decodeSceneTapFit(handle, scene: scene, longEdge: longEdge, ephemeralContext: true)
        }
        guard let lease else { return nil }
        guard lease.descriptor.width == preview.lease.descriptor.width, lease.descriptor.height == preview.lease.descriptor.height else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the preview's scene tap is not registered with its surface")
        }
        return (lease, SceneStageInput(hi: context.topDownImage(lease.texture), lo: nil, identity: scene.identity))
    }

    public func encodeAndStorePreviews(_ surface: any PreviewSurface, request: PreviewWriteRequest) async throws -> PreviewWriteOutcome {
        guard let diskCache else { return .written(request.keys.map { _ in 0 }) }
        guard let preview = surface as? PreviewSurfaceLease else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the preview surface does not belong to this renderer")
        }
        let lease = preview.lease
        // S18a: the head recipe's look must apply to this source and be in this copy, as on the canvas
        // and in an export. A refusal throws before the graph is built: nothing is written for the item.
        try preview.source.check(request.values, looks: cameraLooks)
        // The same graph as the canvas (every operation value, no clamp) on the decoded
        // surface. A recipe the graph cannot render throws: no preview is written without it.
        // S13: the frame of the decoded surface and, when sharpening's Masking needs it, its statistic.
        // S17c: a pending automatic CA uses the source's estimate when Develop already made it this
        // session; otherwise the preview is rendered without it (the estimate is never a background
        // job over the library: S17 brief section 6; phase-1 question Q-S17c-3).
        var values = request.values
        if values.caAuto.needsEstimate, let sourceHash = request.keys.first?.sourceHash,
           let estimate = autoCAStore.latest(sourceHash: sourceHash, arm: AutoCAConstants.selectedArm, version: values.caAuto.version) {
            values.caAuto = values.caAuto.filling(estimate.resolution)
        }
        // ADR-140: a head with a scene-stage node reads the real X₀ (decoded here), in the statistic and in the graph.
        let scene = try await previewSceneTap(preview, values: values, requestKey: request.keys.first.map { "preview-scene-" + String($0.sourceHash.hex.prefix(12)) }
                                                  ?? "preview-scene")
        let local = try await frameContext(values: values, lease: lease, scene: scene?.input)
        // S16: a geometry node resamples into the output frame, so the files show the crop and turns.
        let image = try composedGraph(values, lease: lease, local: local, scene: scene?.input)
        let graphContext = context.graphContext
        let signposts = Self.previewSignposts
        let items: [(key: RenderedPreviewKey, encode: @Sendable () -> Data?)] = request.keys.map { key in
            let edge = key.longEdge
            let encode: @Sendable () -> Data? = {
                let interval = signposts.beginInterval("encode", "\(edge)")
                defer { signposts.endInterval("encode", interval) }
                let long = max(image.extent.width, image.extent.height)
                let scale = min(1, CGFloat(edge) / long)
                let scaled = scale < 1 ? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : image
                return graphContext.heifRepresentation(of: scaled, format: .RGBA8, colorSpace: WorkingSpaces.displayP3, options: [:])
            }
            return (key, encode)
        }
        let interval = signposts.beginInterval("write")
        let outcome = await diskCache.writeBatchAwaiting(
            items, retaining: lease, protectCreatedSince: request.protectCreatedSince, isCurrent: request.isCurrent
        )
        // ADR-140: X₀ outlives the encodes that read it.
        withExtendedLifetime(scene?.lease) {}
        signposts.endInterval("write", interval)
        if case .cacheFull = outcome { signposts.emitEvent("quotaStop") }
        return outcome
    }

    public func previewCacheUsage() -> (bytes: Int64, quota: Int64) {
        guard let diskCache else { return (0, 0) }
        return (diskCache.knownBytes(), diskCache.quotaBytes)
    }
}
