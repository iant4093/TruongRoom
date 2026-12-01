import CoreImage
import Foundation
import ImageIO
import Metal
import PhotoContracts
import PhotoDomain

/// The experimental CIRAWFilter adapter (S04; Q01 keeps the final provider and color
/// decision). Every call runs on the imaging heavy lane; the CIRAWFilter objects it creates
/// never leave the call.
///
/// Rules (S04 brief section 2):
/// - every control is set explicitly to the value a fresh instance reads back, and
///   recorded; zero is never assumed to mean "untouched" (document 20);
/// - S08: a control with a recorded override (`DecodeConfig.overrides`: white balance) is set
///   to the override instead; nothing else differs, and no second white balance is applied
///   downstream (document 22);
/// - S13: the noise-reduction overrides (Luminance for decoder 8 only, Color, Luminance Contrast)
///   are set through the anchored mapping of `DecodeConfig.effectiveValue`; `sharpnessAmount`,
///   `detailAmount` and every other control stay at their read-back defaults (ADR-058 items 1 and 3:
///   our sharpening is added on top of the provider's own);
/// - `providerDefault` resolves at render time to the fresh instance's decoder version;
/// - S04b: a recipe's pinned decoder that is offered but not the default is selected first on a
///   fresh instance and read back (`inspect(_:decoderVersion:)`, `configuredFilter`); a read-back
///   other than the pin is refused, never decoded with another decoder;
/// - the provider's orientation is set to `up` and our transform applies the catalog
///   orientation (D4-13);
/// - the provider stage renders in Core Image's default working space (F1, D4-7) and is
///   stored as extended linear Rec.2020 RGBA16Float, oriented, upper-left origin.
public final class CIRAWFilterProvider: RawProvider, Sendable {
    public static let identifier = "apple.cirawfilter"
    public var providerID: String { Self.identifier }
    public static let maximumDimension = 131_072

    private let renderContext: MetalRenderContext
    /// S04b: a test-only decoder offer (UI-test guard only; nil in every normal launch): the
    /// provider then reports this default and withdraws these versions, as an OS update would.
    let simulation: DecoderOfferSimulation?

    init(renderContext: MetalRenderContext, simulation: DecoderOfferSimulation? = nil) {
        self.renderContext = renderContext
        self.simulation = simulation
    }

    /// Apple's supported-camera list, read once (informational only: Q13 found it does not
    /// predict decoding).
    private static let supportedModels: Set<String> = Set(CIRAWFilter.supportedCameraModels)

    // MARK: Inspection

    public func inspect(_ source: RawSourceHandle) -> RawInspection {
        inspect(source, selecting: nil) ?? Self.unsupported(.noDecoderVersion, listed: source.cameraModel.map { Self.supportedModels.contains($0) })
    }

    /// S04b: the inspection with `decoderVersion` selected first and read back (nil when it is not
    /// offered, its read-back differs, or the file does not decode with it).
    public func inspect(_ source: RawSourceHandle, decoderVersion: String) -> RawInspection? {
        guard let inspection = inspect(source, selecting: decoderVersion), inspection.decodability.isDecodable,
              inspection.readBackDecoderVersion == decoderVersion
        else { return nil }
        return inspection
    }

    /// The versions a fresh instance offers for the file and its default, after the test-only
    /// simulation (if any).
    private func offer(_ filter: CIRAWFilter) -> (offered: [String], defaultVersion: String?) {
        let versions = filter.supportedDecoderVersions.map(\.rawValue).filter { !$0.isEmpty && $0 != "None" }
        let providerDefault = filter.decoderVersion.rawValue
        guard let simulation else { return (versions, providerDefault) }
        return simulation.apply(offered: versions, providerDefault: providerDefault)
    }

    /// One inspection of a fresh instance. `selecting` nil: the (possibly simulated) default; else
    /// that version, which must be offered (nil otherwise). When the version to read back with is
    /// not the instance's own default, it is set **first** (it can reset controls) and read back:
    /// a read-back other than the requested version is nil (never a silent other decoder).
    private func inspect(_ source: RawSourceHandle, selecting: String?) -> RawInspection? {
        let listed = source.cameraModel.map { Self.supportedModels.contains($0) }
        guard let filter = CIRAWFilter(imageURL: source.url) else {
            return selecting == nil ? Self.unsupported(.providerRejectedFile, listed: listed) : nil
        }
        let (versions, reportedDefault) = offer(filter)
        let instanceDefault = filter.decoderVersion.rawValue
        let target = selecting ?? reportedDefault
        if let selecting, !versions.contains(selecting) { return nil }
        if let target, target != instanceDefault {
            guard let decoder = filter.supportedDecoderVersions.first(where: { $0.rawValue == target }) else { return nil }
            filter.decoderVersion = decoder
            guard filter.decoderVersion.rawValue == target else { return nil }
        }
        let readBack = filter.decoderVersion.rawValue
        let native = filter.nativeSize
        let width = Int(native.width.rounded())
        let height = Int(native.height.rounded())
        let lens = LensCorrectionState(supported: filter.isLensCorrectionSupported, enabled: filter.isLensCorrectionEnabled)
        var decodability = RawDecodability.decodable
        if versions.isEmpty || reportedDefault == nil {
            decodability = .unsupported(.noDecoderVersion)
        } else if !(1...Self.maximumDimension).contains(width) || !(1...Self.maximumDimension).contains(height) {
            decodability = .unsupported(.invalidNativeSize)
        } else {
            // A lazy output image at a tiny scale: its extent says whether the provider
            // produces anything, without decoding the full frame here.
            filter.scaleFactor = Float(min(1.0, 64.0 / Double(max(width, height))))
            let extent = filter.outputImage?.extent ?? .null
            if extent.isNull || extent.isInfinite || extent.width < 1 || extent.height < 1 {
                decodability = .unsupported(.emptyOutput)
            }
            filter.scaleFactor = 1
        }
        return RawInspection(
            providerID: Self.identifier, supportedDecoderVersions: versions,
            defaultDecoderVersion: reportedDefault ?? instanceDefault, nativeWidth: width, nativeHeight: height,
            providerOrientation: Int(filter.orientation.rawValue), cameraModelListed: listed,
            controls: Self.readControls(filter), lensCorrection: lens, decodability: decodability, readBackDecoderVersion: readBack
        )
    }

    private static func unsupported(_ reason: RawUnsupportedReason, listed: Bool?) -> RawInspection {
        RawInspection(
            providerID: identifier, supportedDecoderVersions: [], defaultDecoderVersion: "none", nativeWidth: 0,
            nativeHeight: 0, providerOrientation: 1, cameraModelListed: listed, controls: [],
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .unsupported(reason)
        )
    }

    /// Every control a fresh instance reports, with its support flag. Booleans are 0/1.
    static func readControls(_ filter: CIRAWFilter) -> [ProviderControl] {
        func number(_ name: String, _ supported: Bool, _ value: Float) -> ProviderControl {
            ProviderControl(name: name, supported: supported, value: Double(value))
        }
        func flag(_ name: String, _ supported: Bool, _ value: Bool) -> ProviderControl {
            ProviderControl(name: name, supported: supported, value: value ? 1 : 0)
        }
        return [
            number("baselineExposure", true, filter.baselineExposure),
            number("exposure", true, filter.exposure),
            number("shadowBias", true, filter.shadowBias),
            number("boostAmount", true, filter.boostAmount),
            number("boostShadowAmount", true, filter.boostShadowAmount),
            number("neutralTemperature", true, filter.neutralTemperature),
            number("neutralTint", true, filter.neutralTint),
            number("neutralChromaticityX", true, Float(filter.neutralChromaticity.x)),
            number("neutralChromaticityY", true, Float(filter.neutralChromaticity.y)),
            number("extendedDynamicRangeAmount", true, filter.extendedDynamicRangeAmount),
            number("luminanceNoiseReductionAmount", filter.isLuminanceNoiseReductionSupported, filter.luminanceNoiseReductionAmount),
            number("colorNoiseReductionAmount", filter.isColorNoiseReductionSupported, filter.colorNoiseReductionAmount),
            number("sharpnessAmount", filter.isSharpnessSupported, filter.sharpnessAmount),
            number("contrastAmount", filter.isContrastSupported, filter.contrastAmount),
            number("detailAmount", filter.isDetailSupported, filter.detailAmount),
            number("moireReductionAmount", filter.isMoireReductionSupported, filter.moireReductionAmount),
            number("localToneMapAmount", filter.isLocalToneMapSupported, filter.localToneMapAmount),
            flag("gamutMapping", true, filter.isGamutMappingEnabled),
            flag("highlightRecovery", filter.isHighlightRecoverySupported, filter.isHighlightRecoveryEnabled),
            flag("lensCorrection", filter.isLensCorrectionSupported, filter.isLensCorrectionEnabled),
        ].sorted()
    }

    // MARK: Decode

    /// A fresh filter configured exactly as `config` records: decoder version first (it
    /// can reset controls), then every supported control, then orientation `up`, draft off.
    func configuredFilter(_ source: RawSourceHandle, config: DecodeConfig) throws -> CIRAWFilter {
        guard let filter = CIRAWFilter(imageURL: source.url) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the RAW provider rejected the file")
        }
        // S04b: the version must be offered (after the test-only simulation, which withdraws
        // versions as an OS update would) and its read-back must equal it: never another decoder.
        guard offer(filter).offered.contains(config.decoderVersion),
              let decoder = filter.supportedDecoderVersions.first(where: { $0.rawValue == config.decoderVersion }) else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "decoder \(config.decoderVersion) is not offered for this file")
        }
        filter.decoderVersion = decoder
        guard filter.decoderVersion.rawValue == config.decoderVersion else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "decoder \(config.decoderVersion) did not read back as selected")
        }
        // The override when the configuration records one (S08), else the read-back default;
        // nil for a control the provider does not support (never set).
        func value(_ name: String) -> Float? {
            config.effectiveValue(name).map { Float($0) }
        }
        func flag(_ name: String) -> Bool? { value(name).map { $0 != 0 } }
        if let v = value("baselineExposure") { filter.baselineExposure = v }
        // Provider exposure stays at its default: it is never the graph exposure (document 20).
        if let v = value("exposure") { filter.exposure = v }
        if let v = value("shadowBias") { filter.shadowBias = v }
        if let v = value("boostAmount") { filter.boostAmount = v }
        if let v = value("boostShadowAmount") { filter.boostShadowAmount = v }
        // White balance: As Shot as read back, or the recipe's temperature and tint (S08).
        // Temperature first, then tint (E-WB-API: tint is 3000 × Duv from the temperature's locus).
        if let t = value("neutralTemperature"), let tint = value("neutralTint") {
            filter.neutralTemperature = t
            filter.neutralTint = tint
        }
        if let v = value("extendedDynamicRangeAmount") { filter.extendedDynamicRangeAmount = v }
        if let v = value("luminanceNoiseReductionAmount") { filter.luminanceNoiseReductionAmount = v }
        if let v = value("colorNoiseReductionAmount") { filter.colorNoiseReductionAmount = v }
        if let v = value("sharpnessAmount") { filter.sharpnessAmount = v }
        if let v = value("contrastAmount") { filter.contrastAmount = v }
        if let v = value("detailAmount") { filter.detailAmount = v }
        if let v = value("moireReductionAmount") { filter.moireReductionAmount = v }
        if let v = value("localToneMapAmount") { filter.localToneMapAmount = v }
        if let v = flag("gamutMapping") { filter.isGamutMappingEnabled = v }
        if let v = flag("highlightRecovery") { filter.isHighlightRecoveryEnabled = v }
        if let v = flag("lensCorrection") { filter.isLensCorrectionEnabled = v }
        filter.isDraftModeEnabled = false
        filter.orientation = .up
        return filter
    }

    /// Re-applies the overridable controls of `config` to an already configured filter (the
    /// reused drag-preview filter: E-WB-API measured a reused, reconfigured filter bit-identical
    /// to a fresh one). One line per overridable control family, in the order `configuredFilter`
    /// sets them; S13 adds its noise-reduction controls here.
    func applyOverridableControls(_ filter: CIRAWFilter, config: DecodeConfig) {
        if let t = config.effectiveValue(ProviderOverrides.Control.neutralTemperature.rawValue),
           let tint = config.effectiveValue(ProviderOverrides.Control.neutralTint.rawValue) {
            filter.neutralTemperature = Float(t)
            filter.neutralTint = Float(tint)
        }
        // S13: the provider's noise reduction (Luminance, Color, Luminance Contrast). The value is
        // the override through the anchored mapping, or the read-back default when the field is
        // back at its default (`DecodeConfig.effectiveValue`), in the order `configuredFilter` sets them.
        if let v = config.effectiveValue(ProviderOverrides.Control.luminanceNoiseReductionAmount.rawValue) {
            filter.luminanceNoiseReductionAmount = Float(v)
        }
        if let v = config.effectiveValue(ProviderOverrides.Control.colorNoiseReductionAmount.rawValue) {
            filter.colorNoiseReductionAmount = Float(v)
        }
        if let v = config.effectiveValue(ProviderOverrides.Control.contrastAmount.rawValue) {
            filter.contrastAmount = Float(v)
        }
    }

    /// One drag-preview frame (E-WB-DRAG arms A/A2/A2d): the session's filter, reconfigured with
    /// the overrides of `config`, rendered at `scale` through the session's own provider context
    /// into a new surface. Exact provider color at a reduced resolution; never inserted in the
    /// fit LRU. Heavy lane only.
    func decodeDragFrame(
        _ source: RawSourceHandle, session: ProviderDragSession, config: DecodeConfig, configHash: SHA256Digest, scale: Double,
        draft: Bool
    ) throws -> SurfaceLease {
        let filter = session.filter
        applyOverridableControls(filter, config: config)
        filter.isDraftModeEnabled = draft
        let native = filter.nativeSize
        let image = try orientedOutput(filter, orientation: source.orientation, scale: scale)
        let width = Int(image.extent.width)
        let height = Int(image.extent.height)
        let texture = try renderContext.makeSurfaceTexture(width: width, height: height)
        try autoreleasepool {
            try renderContext.renderProvider(image, into: texture, context: session.context)
        }
        session.renders += 1
        let orientedNative = source.orientation.orientedSize(width: Int(native.width.rounded()), height: Int(native.height.rounded()))
        let descriptor = BufferDescriptor(
            width: width, height: height, bytesPerRow: width * 8, sourceConfigHash: configHash,
            resolutionScale: 1 / min(1, scale), storageOwner: "PhotoImaging.ProviderDragFrame"
        )
        return SurfaceLease(texture: texture, descriptor: descriptor, fullWidth: orientedNative.width, fullHeight: orientedNative.height)
    }

    /// A new drag session for `source`: a filter configured as `base` records (decoder, every
    /// control at its read-back default) and a provider context that lives as long as the
    /// gesture (E-WB-API, indicative: a temperature change with a kept filter and context took
    /// 0.11–0.14 s against 1.95–3.13 s fresh). Heavy lane only.
    func makeDragSession(_ source: RawSourceHandle, base: DecodeConfig, key: MaterializedPreviewCache.Key) throws -> ProviderDragSession {
        ProviderDragSession(key: key, filter: try configuredFilter(source, config: base), context: renderContext.makeEphemeralProviderContext())
    }

    /// The provider's neutral temperature and tint for one patch of the photo (the white balance
    /// selector, operator sheet 1.3 P1; ADR-058 item 4). Facts from E-WB-API: `neutralLocation`
    /// is in bottom-left pixels of the provider's output at the current scale with the provider
    /// orientation `up` (native, unoriented); its footprint is one output pixel; temperature and
    /// tint read back immediately, with no render; a clipped patch is **not** rejected by the
    /// provider (the caller rejects it before calling this).
    ///
    /// The scale is set to `1 / patchSourcePixels`, so the one output pixel that contains the
    /// point covers a `patchSourcePixels`-square block of source pixels. `nativeX`/`nativeY` are
    /// the picked pixel in native, unoriented, top-left coordinates. Heavy lane only.
    func neutralReadback(_ source: RawSourceHandle, config: DecodeConfig, nativeX: Int, nativeY: Int, patchSourcePixels: Int)
        throws -> (temperature: Double, tint: Double) {
        let filter = try configuredFilter(source, config: config)
        let block = max(1, patchSourcePixels)
        filter.scaleFactor = Float(1.0 / Double(block))
        guard let extent = filter.outputImage?.extent, !extent.isNull, !extent.isInfinite, extent.width >= 1, extent.height >= 1 else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the RAW provider produced no image")
        }
        let column = min(max(nativeX / block, 0), Int(extent.width.rounded(.down)) - 1)
        let rowFromTop = min(max(nativeY / block, 0), Int(extent.height.rounded(.down)) - 1)
        // Bottom-left origin: the pixel center of that output pixel.
        let location = CGPoint(x: extent.minX + CGFloat(column) + 0.5, y: extent.minY + extent.height - CGFloat(rowFromTop) - 0.5)
        filter.neutralLocation = location
        let temperature = Double(filter.neutralTemperature)
        let tint = Double(filter.neutralTint)
        guard temperature.isFinite, tint.isFinite, temperature > 0 else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the RAW provider returned no neutral for the picked point")
        }
        return (temperature, tint)
    }

    /// The provider output at `scale` (≤ 1), oriented by our transform, with its extent at
    /// the origin and floored to whole pixels (so every pixel is fully covered: alpha 1).
    func orientedOutput(_ filter: CIRAWFilter, orientation: ExifOrientation, scale: Double) throws -> CIImage {
        filter.scaleFactor = Float(min(1, scale))
        guard let output = filter.outputImage else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the RAW provider produced no image")
        }
        let oriented = ImageOrientation.apply(orientation, to: output)
        let width = oriented.extent.width.rounded(.down)
        let height = oriented.extent.height.rounded(.down)
        guard !oriented.extent.isInfinite, width >= 1, height >= 1 else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the RAW provider produced an empty image")
        }
        return oriented.cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// The oriented full-resolution provider image (lazy; Develop renders it band by band, export
    /// renders it whole in one task — review R1).
    func fullResolutionImage(_ source: RawSourceHandle, config: DecodeConfig) throws -> CIImage {
        try orientedOutput(configuredFilter(source, config: config), orientation: source.orientation, scale: 1)
    }

    public func decode(
        _ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, target: DecodeTarget,
        isCancelled: @Sendable () -> Bool
    ) throws -> any ImageLease {
        switch target {
        case .fit(let longEdge):
            return try decodeFit(source, config: config, configHash: configHash, longEdge: longEdge)
        case .fullBands(let rows, let region, let visible):
            let full = try fullResolutionImage(source, config: config)
            return try renderBands(full, region: region, visible: visible, rows: rows, configHash: configHash, isCancelled: isCancelled)
        }
    }

    /// The canonical fit surface: `scale = min(1, longEdge / nativeLongEdge)`, one unbanded
    /// render (whether banding helps below scale 1 is unverified).
    /// Every decode renders through its own short-lived Core Image context by default:
    /// Core Image keeps decode buffers with the context that rendered them (measured,
    /// fit-decode-peak.json: a long-lived context held 1.9–2.3 GB after the corpus' largest
    /// bodies, short-lived contexts about 1.1–1.3 GB, with no slower decodes).
    func decodeFit(_ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, longEdge: Int,
                   ephemeralContext: Bool = true) throws -> SurfaceLease {
        let filter = try configuredFilter(source, config: config)
        let scale = try Self.fitScale(filter, longEdge: longEdge)
        guard ephemeralContext else {
            return try renderFit(filter, source: source, scale: scale, configHash: configHash, context: nil,
                                 storageOwner: "PhotoImaging.MaterializedPreviewCache")
        }
        // The short-lived context is created and released inside the pool, as before ADR-140.
        return try autoreleasepool {
            try renderFit(filter, source: source, scale: scale, configHash: configHash,
                          context: renderContext.makeEphemeralProviderContext(), storageOwner: "PhotoImaging.MaterializedPreviewCache")
        }
    }

    /// The canonical fit scale `min(1, longEdge / nativeLongEdge)` of a configured filter.
    static func fitScale(_ filter: CIRAWFilter, longEdge: Int) throws -> Double {
        let native = filter.nativeSize
        let nativeLong = max(native.width, native.height)
        guard nativeLong >= 1 else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "the RAW provider reports no native size")
        }
        return min(1.0, Double(longEdge) / Double(nativeLong))
    }

    /// One fit render of a configured filter's oriented output at `scale` into a new surface, through `context` (nil:
    /// the long-lived provider context).
    private func renderFit(_ filter: CIRAWFilter, source: RawSourceHandle, scale: Double, configHash: SHA256Digest, context: CIContext?,
                           storageOwner: String) throws -> SurfaceLease {
        let native = filter.nativeSize
        let image = try orientedOutput(filter, orientation: source.orientation, scale: scale)
        let width = Int(image.extent.width)
        let height = Int(image.extent.height)
        let texture = try renderContext.makeSurfaceTexture(width: width, height: height)
        try renderContext.renderProvider(image, into: texture, context: context)
        let orientedNative = source.orientation.orientedSize(width: Int(native.width.rounded()), height: Int(native.height.rounded()))
        let descriptor = BufferDescriptor(
            width: width, height: height, bytesPerRow: width * 8, sourceConfigHash: configHash,
            // The exact decode scale, not a ratio of rounded sizes (which is off by up to
            // ~0.03 % and would misplace the surface by about a pixel at 100 %).
            resolutionScale: 1 / scale, storageOwner: storageOwner
        )
        return SurfaceLease(texture: texture, descriptor: descriptor, fullWidth: orientedNative.width, fullHeight: orientedNative.height)
    }

    // MARK: ADR-140 scene tap

    /// ADR-140 (plan §11 risk 1, the P3a spike's route): y₀ and X₀ at the fit scale from **one** configured filter and
    /// one short-lived provider context: y₀ is rendered, then the scene-tap controls (``DecodeConfig/sceneTapControls``)
    /// are set on the same filter and X₀ is rendered through the same context, which keeps Core Image's decode state
    /// (the drag session's precedent, E-WB-API). `scene` must be the scene tap of `config`. Each surface is the same as
    /// the separate ``decodeFit(_:config:configHash:longEdge:ephemeralContext:)`` of its configuration (asserted on real
    /// files by ADR140SceneTapRealTests). Heavy lane only.
    func decodeFitWithSceneTap(_ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, scene: SceneTapConfiguration,
                               longEdge: Int) throws -> (render: SurfaceLease, scene: SurfaceLease) {
        guard scene.renderConfigHash == configHash, config.sceneTap == scene.config else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the scene-tap configuration does not belong to this decode configuration")
        }
        let filter = try configuredFilter(source, config: config)
        let scale = try Self.fitScale(filter, longEdge: longEdge)
        return try autoreleasepool {
            let context = renderContext.makeEphemeralProviderContext()
            let render = try renderFit(filter, source: source, scale: scale, configHash: configHash, context: context,
                                       storageOwner: "PhotoImaging.MaterializedPreviewCache")
            applySceneTapControls(filter, scene: scene.config)
            let sceneLease = try renderFit(filter, source: source, scale: scale, configHash: scene.hash, context: context,
                                           storageOwner: SceneTap.storageOwner)
            return (render, SceneTap.relabelled(sceneLease))
        }
    }

    /// ADR-140 (packet P3b-2): y₀ and X₀ of the **whole frame** at scale 1 from **one** configured filter, for the export's
    /// whole-frame path. `render` receives y₀ (the oriented scale-1 output of `config`, exactly ``fullResolutionImage(_:config:)``)
    /// and must finish rendering it before it returns; the scene tap's controls (``DecodeConfig/sceneTapControls``) are then
    /// set on the same filter and `renderScene` receives X₀. The caller renders both through the same short-lived provider
    /// context, which keeps Core Image's decode state between them (the fit pair's route, P3a). Each image renders the same
    /// pixels as a separate decode of its configuration (asserted on a real file by ADR140SceneExportPlumbingTests).
    /// The two images have the same extent (checked). Heavy lane only.
    func renderWholeFrameWithSceneTap(
        _ source: RawSourceHandle, config: DecodeConfig, configHash: SHA256Digest, scene: SceneTapConfiguration,
        render: (CIImage) throws -> Void, renderScene: (CIImage) throws -> Void
    ) throws {
        guard scene.renderConfigHash == configHash, config.sceneTap == scene.config else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the scene-tap configuration does not belong to this decode configuration")
        }
        let filter = try configuredFilter(source, config: config)
        let y0 = try orientedOutput(filter, orientation: source.orientation, scale: 1)
        try render(y0)
        applySceneTapControls(filter, scene: scene.config)
        let x0 = try orientedOutput(filter, orientation: source.orientation, scale: 1)
        guard x0.extent == y0.extent else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the scene tap's extent differs from the render's")
        }
        try renderScene(x0)
    }

    /// Sets the scene tap's controls of `scene` on an already configured filter (the order of ``configuredFilter``:
    /// boost before gamut mapping).
    func applySceneTapControls(_ filter: CIRAWFilter, scene: DecodeConfig) {
        if let v = scene.effectiveValue("boostAmount") { filter.boostAmount = Float(v) }
        if let v = scene.effectiveValue("gamutMapping") { filter.isGamutMappingEnabled = v != 0 }
    }

    /// Full resolution of `region` in `rows`-row bands, bands intersecting `visible` first
    /// (then by distance), cancellable between bands. Each band renders into a band-sized
    /// scratch texture that is blitted into place (no destination-offset ambiguity).
    func renderBands(
        _ full: CIImage, region: PixelRect, visible: PixelRect, rows: Int, configHash: SHA256Digest,
        isCancelled: @Sendable () -> Bool
    ) throws -> SurfaceLease {
        let imageHeight = Int(full.extent.height)
        let texture = try renderContext.makeSurfaceTexture(width: region.width, height: region.height)
        for band in Self.bandOrder(region: region, visible: visible, rows: rows) {
            if isCancelled() { throw PhotoErrorBridge.cancelled() }
            try renderContext.renderBand(full, imageHeight: imageHeight, band: band, region: region, into: texture)
        }
        let descriptor = BufferDescriptor(
            width: region.width, height: region.height, bytesPerRow: region.width * 8, sourceConfigHash: configHash,
            resolutionScale: 1, regionOriginX: region.x, regionOriginY: region.y, storageOwner: "PhotoImaging.FullResolutionSurface"
        )
        return SurfaceLease(texture: texture, descriptor: descriptor, fullWidth: Int(full.extent.width), fullHeight: imageHeight)
    }

    /// Bands of `rows` rows covering `region` (full-resolution coordinates): those that
    /// intersect `visible` first, then the rest by distance from the visible center.
    static func bandOrder(region: PixelRect, visible: PixelRect, rows: Int) -> [PixelRect] {
        var bands: [PixelRect] = []
        var y = region.y
        while y < region.maxY {
            let height = min(rows, region.maxY - y)
            bands.append(PixelRect(x: region.x, y: y, width: region.width, height: height))
            y += height
        }
        let center = Double(visible.y) + Double(visible.height) / 2
        return bands.sorted { a, b in
            let aVisible = !a.intersection(visible).isEmpty
            let bVisible = !b.intersection(visible).isEmpty
            if aVisible != bVisible { return aVisible }
            let da = abs(Double(a.y) + Double(a.height) / 2 - center)
            let db = abs(Double(b.y) + Double(b.height) / 2 - center)
            return da == db ? a.y < b.y : da < db
        }
    }
}

extension CIRAWFilterProvider: SceneTapSource {
    /// X₀ by the ordinary fit path of the scene-tap configuration: same native size, same scale rule, same orientation
    /// transform and floor as y₀, so the two surfaces have equal extents and descriptors apart from the hash and owner.
    func decodeSceneTapFit(_ source: RawSourceHandle, scene: SceneTapConfiguration, longEdge: Int, ephemeralContext: Bool) throws
        -> SurfaceLease? {
        SceneTap.relabelled(try decodeFit(source, config: scene.config, configHash: scene.hash, longEdge: longEdge,
                                          ephemeralContext: ephemeralContext))
    }

    func decodeSceneTap(_ source: RawSourceHandle, scene: SceneTapConfiguration, target: DecodeTarget,
                        isCancelled: @Sendable () -> Bool) throws -> SurfaceLease? {
        guard let lease = try decode(source, config: scene.config, configHash: scene.hash, target: target, isCancelled: isCancelled)
            as? SurfaceLease else { return nil }
        return SceneTap.relabelled(lease)
    }

    func sceneTapFullResolutionImage(_ source: RawSourceHandle, scene: SceneTapConfiguration) throws -> CIImage? {
        try fullResolutionImage(source, config: scene.config)
    }
}

/// The provider objects of one drag on a provider-stage control (S08): a configured filter that
/// is reconfigured per tick and the provider context that keeps its decode state. Created, used
/// and released only inside heavy-lane jobs (one at a time); `@unchecked Sendable` for that
/// reason. Dropping it returns the decode buffers Core Image keeps with the context.
final class ProviderDragSession: @unchecked Sendable {
    /// Source, orientation and the **base** configuration hash (the read-back defaults).
    let key: MaterializedPreviewCache.Key
    let filter: CIRAWFilter
    let context: CIContext
    var renders = 0

    init(key: MaterializedPreviewCache.Key, filter: CIRAWFilter, context: CIContext) {
        self.key = key
        self.filter = filter
        self.context = context
    }
}

/// A materialized surface (fit or full resolution). Immutable after the render that
/// filled it completed; `@unchecked Sendable` for that reason (see ImageLease).
final class SurfaceLease: ImageLease, @unchecked Sendable {
    let texture: any MTLTexture
    let descriptor: BufferDescriptor
    /// The oriented full-resolution size of the image this surface belongs to.
    let fullWidth: Int
    let fullHeight: Int

    init(texture: any MTLTexture, descriptor: BufferDescriptor, fullWidth: Int, fullHeight: Int) {
        self.texture = texture
        self.descriptor = descriptor
        self.fullWidth = fullWidth
        self.fullHeight = fullHeight
    }

    var byteCount: Int { descriptor.byteCount }
}

/// Our orientation transform (D4-13) for Core Image images, with the result's extent
/// moved to the origin. Verified by the eight orientation fixtures (A2).
enum ImageOrientation {
    static func apply(_ orientation: ExifOrientation, to image: CIImage) -> CIImage {
        guard let cg = CGImagePropertyOrientation(rawValue: UInt32(orientation.rawValue)) else { return image }
        let oriented = image.oriented(cg)
        return oriented.transformed(by: CGAffineTransform(translationX: -oriented.extent.minX, y: -oriented.extent.minY))
    }
}

extension CIRAWFilterProvider {
    /// B1-E follow-up (fix list item 2): the provider's native size of a file, read from its metadata (no pixel is decoded),
    /// for an import whose ImageIO properties declare no size. Nil when the provider does not open the file or reports no
    /// positive finite size (measured for the public Tier C samples on macOS 27.0.1: native size 0, decoder "None").
    static func nativeSize(of url: URL) -> (width: Int, height: Int)? {
        guard let filter = CIRAWFilter(imageURL: url) else { return nil }
        let native = filter.nativeSize
        guard native.width.isFinite, native.height.isFinite, native.width >= 1, native.height >= 1 else { return nil }
        return (Int(native.width.rounded()), Int(native.height.rounded()))
    }
}
