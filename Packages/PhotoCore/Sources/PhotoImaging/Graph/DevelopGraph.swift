import CoreImage
import Foundation
import PhotoDomain

/// The Core Image kernels built from `Shaders/TRKernels.ci.metal` by
/// `Scripts/compile-metal.sh` (document 25: one build path, never compiled at runtime).
/// The composition root (or a test) supplies the `PhotoImaging.metallib` URL.
public struct PhotoImagingKernels: Sendable {
    public static let libraryName = "PhotoImaging.metallib"
    /// 3: set once for batch B1-A (ADR-082; main had 1). That batch added S09's `trBasicTone` and the
    /// clipping overlay, S13's detail kernels (`TRDetailKernels.ci.metal`) and S14's detail-band
    /// kernels (`TRDetailBandKernels.ci.metal`); the S04 kernels are unchanged.
    /// 4: set once for batch B1-B (the slice branches used their own values, S11 up to 4; none of
    /// them is kept). The batch adds S10's `trPresence` and `trColorMixer`
    /// (`TRColorKernels.ci.metal`, with the generated Oklab constants), S11's tone-curve kernels,
    /// S12's color-grading kernel and S15's vignette and grain kernels; earlier kernels are
    /// unchanged.
    /// 5: set once for batch B1-C (the S16 and S16b branches carried 2; not kept). The batch adds the
    /// geometry kernels: S16's inverse-mapped Catmull-Rom resample with coverage and its fill
    /// compose, and S16b's projective uniforms in the same kernel. S17a adds no kernel. Earlier
    /// kernels are unchanged. The next batch that adds or changes a kernel sets the next value
    /// once, at its integration.
    /// 6: set once for batch B1-J (ADR-083 item 6; the S18a and S17d branches left it at 5). The batch
    /// adds S18a's `trCameraLook` (`TRLookKernels.ci.metal`) and S17d's Defringe kernels
    /// (`TRDefringeKernels.ci.metal`). S17b's lens kernels and S17c's arrived with batch B1-H without a
    /// new value (recorded here; no earlier kernel changed). Earlier kernels are unchanged.
    /// 7: ADR-095.3 (detailBand v2, forward-ported onto B1-J): adds `TRDetailBandV2Kernels.ci.metal`
    /// (OP-DETAIL-BAND-2); every earlier kernel is unchanged, and a v1 recipe still renders
    /// OP-DETAIL-BAND-1. The next change that adds or changes a kernel sets the next value.
    /// ADR-140 (packet P5, 2026-11-15): stays 7. The scene-stage kernels (`TRSceneKernels.ci.metal`) and
    /// `trToneCurveV2` (`TRCurveV2Kernels.ci.metal`) are additions; every earlier kernel's source is unchanged (checked
    /// against main 71ec66de), and version-2 recipes have new recipe hashes, so no cached preview can be stale (item 6).
    /// 8: ADR-143. No kernel function changed, but every RGB-producing kernel now hands its
    /// output on at float32 in the half-float Develop/preview context (``rgbHandoffFormat``), so
    /// Develop frames and rendered previews differ (by up to about 0.18 ΔE00) from those cached
    /// under 7.
    /// 9: ADR-140 on ADR-143 (the integration of the two lines). ADR-140's RGB-producing kernels — the scene stage's
    /// `trSceneVignette` and `trSceneVignetteOracle` (`TRSceneKernels.ci.metal`) and `trToneCurveV2`
    /// (`TRCurveV2Kernels.ci.metal`) — load at ``rgbHandoffFormat``, and the tone process ships (ToneProcessV3), so
    /// renders cached under 7 (ADR-140's line) or 8 (ADR-143's) are not reused. No earlier kernel function changed.
    /// 10: ADR-144 (process bump 2, packet P5, 2026-11-23; the one bump ADR-144 item 2 mandates, with ``ProcessBump2``
    /// shipped). New colour/general kernels, each loaded at ``rgbHandoffFormat`` only: `trPresenceV2`
    /// (`TRPresenceV2Kernels.ci.metal`, presence v2), `trBasicToneT10` (`TRToneT10Kernels.ci.metal`, basicTone v2's T10
    /// Whites/Blacks), `trGrainApplyV5` and the blur-mix kernels `trGrainV5BlurH`/`trGrainV5BlurV`
    /// (`TRGrainV5Kernels.ci.metal`, grain v5); new compute functions `trGrainV5Horizontal`/`trGrainV5Vertical` appended
    /// to `TRCompute.metal` (float32 buffers, never float16). No earlier kernel function changed: the diff of every
    /// `.metal` file against main c4062334 has additions only (0 removed lines: 3 new files, 5 include lines in
    /// `TRKernels.ci.metal`, 110 lines appended to `TRCompute.metal`), so version-1/4 recipes compile to the same kernels.
    public static let kernelVersion = 10

    /// ADR-143: the output format of every kernel that produces the working RGB image: the five
    /// general kernels (`trCameraLook`, `trDetailBandApply`, `trToneCurve`, `trDetailSharpen`,
    /// `trGeometryResample`), the colour kernels between and after them (exposure, Basic tone,
    /// Presence, the mixer, grading, lens and post-crop vignetting, grain, Defringe, the fill compose,
    /// the clipping overlay and the Amount view), and every new RGB kernel. Core Image stores a
    /// program's output in the context's working format unless its last kernel names a format, so in
    /// Develop's half-float context the RGB image was truncated to half precision at each handoff to a
    /// later kernel's sampler (ΔE00 up to 0.18 against export; TestWork/halfprec-audit-2026-11-15/
    /// REPORT.md). A colour kernel concatenated after a general kernel sets the stored format too, so
    /// both kinds name it. `.RGBAf` stays float32 in both contexts. Packed-plane kernels keep the
    /// working format (their hi/lo or hi/mid/lo' packing survives a half store); never use a 1- or
    /// 2-channel format (`.Rf`, `.RGf`) for a value plane without a hi/lo split: Core Image stores
    /// those as `Rh`/`RGh` in every context (ADR143HalfPrecisionTests' guard).
    public static let rgbHandoffFormat: CIFormat = .RGBAf

    let clipFlags: CIColorKernel
    let exposure: CIColorKernel
    /// S09: OP-TONE-BASIC-1 v1 and the persistent clipping overlay (`J`).
    let basicTone: CIColorKernel
    let clipOverlay: CIColorKernel
    /// S13: the shared local filter, OP-SHARPEN-BASELINE-1 and its diagnostic fields.
    let detail: DetailKernels
    /// S14: OP-DETAIL-BAND-1 (Clarity, Texture). The kernel version is set at integration (not per slice).
    let detailBand: DetailBandKernels
    /// S10: OP-PRESENCE-1 v1 and OP-HSL-1 v1 (HSL and Black & White).
    let presence: CIColorKernel
    let colorMixer: CIColorKernel
    /// S11: `toneCurve` v1. A general kernel: it reads its lookup tables through samplers.
    let toneCurve: CIKernel
    /// S12: OP-GRADE-1 v1 (`trColorGrade`, TRGradeKernels.ci.metal).
    let colorGrade: CIColorKernel
    /// S15: OP-VIGNETTE-PC-1 v1 (Highlight Priority) and OP-GRAIN-1 v1 (the per-pixel amplitude).
    let vignette: CIColorKernel
    let grainApply: CIColorKernel
    /// S16: the geometry resample and its compose stages; nil when the library has no S16 section
    /// (a geometry node then fails with a typed error; the other kernels keep working).
    let geometry: GeometryKernels?
    /// S17b: the lens vignetting gain (`TROpticsKernels.ci.metal`); nil when the library has no S17b
    /// section (a vignetting node then fails with a typed error; the other kernels keep working).
    let lensVignetting: LensVignettingKernels?
    /// S18a: OP-LOOK-1 v1 (`trCameraLook`, `Shaders/TRLookKernels.ci.metal`); nil when the library has
    /// no S18a section (a look node then fails with a typed error; the other kernels keep working).
    /// The kernel version above is set once at the batch that carries S18a (ADR-083 item 6), not here.
    let cameraLook: CameraLookKernels?
    /// S17d: OP-DEFRINGE-1 (`TRDefringeKernels.ci.metal`; a candidate until E-DF); nil when the
    /// library has no S17d section (a defringe node then fails with a typed error; the other
    /// kernels keep working). A kernel addition: earlier kernels are unchanged.
    let defringe: DefringeKernels?
    /// ADR-103: grain v4's per-pixel amplitude (a new function; every earlier kernel is unchanged, so
    /// ``kernelVersion`` and the preview caches keyed by it stay valid: only version-4 recipes use it).
    let grainApplyV4: CIColorKernel
    /// ADR-103 follow-up: grain v4's field on the GPU (`trGrainV4*` in the compute library next to this one); nil when
    /// that library or its kernels are missing, and the bit-identical CPU twin fills the field instead.
    let grainFieldV4: GrainFieldV4GPU?
    /// ADR-095: OP-DETAIL-BAND-2 (`detailBand` v2), the local-Laplacian pyramid.
    let detailBandV2: DetailBandV2Kernels
    /// ADR-140 (scaffold): the scene stage's kernels (`TRSceneKernels.ci.metal`, VG-1) and the optional tone curve
    /// version 2's `trToneCurveV2` (`TRCurveV2Kernels.ci.metal`, V5-PC). Nil while the library has no such kernel:
    /// a node that needs one then fails with a typed error, the other kernels keep working. Kernel additions only:
    /// every earlier kernel is unchanged, so ``kernelVersion`` stays (ADR-140 item 6).
    let sceneStage: SceneStageKernels?
    let toneCurveV2: CIKernel?
    /// ADR-144 (scaffold, packet P0): process bump 2's kernels. `trPresenceV2` (`TRPresenceV2Kernels.ci.metal`, vibrance
    /// v2 = VP-b⁺), `trBasicToneT10` (`TRToneT10Kernels.ci.metal`, a general kernel: it reads the T10 offset table through
    /// a sampler) and grain v5's kernels (``GrainV5Kernels``: `trGrainApplyV5` in `TRGrainV5Kernels.ci.metal`, plus the
    /// compute library's field kernels once packet P4 adds them). Nil while the library has no such kernel: a node that
    /// needs one then fails with a typed error, the other kernels keep working. Kernel additions only: every earlier
    /// kernel is unchanged (``kernelVersion`` is set once by the integration packet, P5).
    let presenceV2: CIColorKernel?
    let basicToneT10: CIKernel?
    let grainV5: GrainV5Kernels?

    public init(metallibURL: URL) throws(PhotoError) {
        let data: Data
        do {
            data = try Data(contentsOf: metallibURL)
        } catch {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "the imaging kernel library is missing")
        }
        do {
            clipFlags = try CIColorKernel(functionName: "trClipFlags", fromMetalLibraryData: data)
            exposure = try CIColorKernel(functionName: "trExposure", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            basicTone = try CIColorKernel(functionName: "trBasicTone", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            clipOverlay = try CIColorKernel(functionName: "trClipOverlay", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            detail = try DetailKernels(metalLibraryData: data)
            detailBand = try DetailBandKernels(metalLibraryData: data)
            presence = try CIColorKernel(functionName: "trPresence", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            colorMixer = try CIColorKernel(functionName: "trColorMixer", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            toneCurve = try CIKernel(functionName: "trToneCurve", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            colorGrade = try CIColorKernel(functionName: "trColorGrade", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            vignette = try CIColorKernel(functionName: "trVignette", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            grainApply = try CIColorKernel(functionName: "trGrainApply", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            geometry = GeometryKernels(metallibData: data)
            lensVignetting = LensVignettingKernels(metallibData: data)
            cameraLook = CameraLookKernels(metallibData: data)
            defringe = DefringeKernels(metallibData: data)
            grainApplyV4 = try CIColorKernel(functionName: "trGrainApplyV4", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            grainFieldV4 = GrainFieldV4GPU(computeLibraryURL: metallibURL.deletingLastPathComponent().appending(path: MetalRenderContext.computeLibraryName))
            detailBandV2 = try DetailBandV2Kernels(metalLibraryData: data)
            sceneStage = SceneStageKernels(metallibData: data)
            // ADR-143: at rgbHandoffFormat so the Develop (half working format) context hands the next kernel float32
            // values; loaded once with this one format (never two formats for one function).
            toneCurveV2 = try? CIKernel(functionName: "trToneCurveV2", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            // ADR-144 (scaffold): at rgbHandoffFormat (ADR-143), each with this one format.
            presenceV2 = try? CIColorKernel(functionName: "trPresenceV2", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            basicToneT10 = try? CIKernel(functionName: "trBasicToneT10", fromMetalLibraryData: data, outputPixelFormat: Self.rgbHandoffFormat)
            grainV5 = GrainV5Kernels(metallibData: data,
                                     computeLibraryURL: metallibURL.deletingLastPathComponent().appending(path: MetalRenderContext.computeLibraryName))
        } catch {
            throw PhotoError(.resourceUnavailable, safeDiagnostic: "the imaging kernel library has no usable kernels")
        }
    }
}

/// Graph v3 (`DevelopRecipe.currentGraphVersion`; S10–S15 operator sheets 0.7 as amended by
/// C16-1 and C17-1; ADR-053 item 5). Every slot is declared here once, so the slices that fill
/// them change neither the graph version nor the order nor a cache key.
///
///     provider decode   [whiteBalance; noiseReduction (S13)]            decode settings
///       -> materialized provider surface (linear Rec.2020, oriented)    ── the analysis node reads here
///       -> [lensVignette]      profile, then manual optical vignetting (route A or B: E-VIG)
///       -> [cameraLook]        OP-LOOK-1 v1 (S18a): matrix, tone table, residual table in TR-C; pointwise;
///                              the analysis node v3 reads after it (A3 = Look(Vig(A0)))
///       -> [exposure]          RGB × 2^EV, alpha unchanged, no clamp
///       -> [sceneStage]        ADR-140: × R per linear-ProPhoto channel, R from the scene tap through L
///                              (`postCropVignette` version 2, VG-1); declared, no node in this build
///       -> [dehaze]            `dehaze` v1 (ADR-130): card 5's H-c (+) / N-b (−), approximate — not matching
///                              Lightroom; CPU Float64 in bands (``DehazeProcessor``); needs a `LocalFilterContext`
///                              with the analysis fields of this slot's own input (fit surface A3 × 2^EV)
///       -> [detailBand]        Clarity and Texture, local operators on L = log2(max(Y, F)/0.18):
///                              v1 OP-DETAIL-BAND-1 (S14; Clarity's base from the analysis node v2) or
///                              v2 OP-DETAIL-BAND-2 (ADR-095; a local-Laplacian pyramid, no analysis),
///                              as the recipe recorded; needs a `LocalFilterContext` (v1 Clarity: and
///                              its clarity coefficients)
///       -> [basicTone]         OP-TONE-BASIC-1 v1 (Highlights and Shadows as one global curve,
///                              then Contrast, Whites, Blacks)
///       -> [presence]          Saturation, Vibrance (S10: `trPresence`, pinned Oklab)
///       -> [toneCurve]         parametric, then master, then R, G, B (S11: `trToneCurve`, 16,384-entry tables);
///                              version 2 (ADR-140, V5-PC): v1's parametric stage, then the point curves in sRGB-encoded
///                              ProPhoto (`trToneCurveV2`, 4,081-entry natural-spline tables)
///       -> [colorMixer]        HSL or the B&W mixer (S10: `trColorMixer`, pinned Oklab)
///       -> [colorGrade]        shadows, midtones, highlights and global tints (S12: `trColorGrade`, pinned Oklab)
///       -> [sharpen]           OP-SHARPEN-BASELINE-1 v1 (S13): a local operator on J = cbrt(Y), on
///                              top of the provider's own sharpening; needs a `LocalFilterContext`
///       -> [geometry]          ONE resample: crop, straighten, turns/flips, perspective,
///                              lens distortion, lateral CA (profile or estimated)
///       -> [defringe]          OP-DEFRINGE-1 v1 (S17d; inert until R1, ADR-096): purple and green fringes
///                              next to edges lose chroma in pinned Oklab; a local operator on the
///                              output frame (halo r + 1, r = 3 source px scaled by the render scale)
///       -> [postCropVignette]  Highlight Priority, on the crop frame (S15: `trVignette`)
///       -> [grain]             seeded; the field is cached (S15 v1: on Oklab L, `trGrainApply`;
///                              ADR-103 v4: pixel-aligned lattice, in Y^(1/γ), `trGrainApplyV4`)
///       -> compose over the fill color (when the geometry node leaves uncovered pixels)
///       -> display branch      (color matched to the screen, SDR; optional `J` clipping overlay)
///       -> diagnostic branch   (SDR highlight or shadow clipping flags; S13: the sharpening views)
///       -> histogram
///       export only: -> [output resize, output sharpening] -> encoder    (export settings, S21;
///                       never recipe operations)
///
/// A slot in brackets is **absent unless its operation is present and render-effective**, and
/// an absent slot is an exact byte bypass. So a graph-1 or graph-2 recipe renders bit-identically
/// under this code: it has no operation for any other slot.
///
/// | Slot | Recipe operations (canonical order) | Owner | This build |
/// |---|---|---|---|
/// | providerDecode | `whiteBalance`, `noiseReduction` | S08, S13 | both **available** as decode overrides (no node) |
/// | lensVignette | `lensProfile`, `lensManual` (vignetting part) | S17b | **available** (route B provisional until E-VIG; a node only when a vignetting part renders) |
/// | cameraLook | `cameraLook` | S18a | **available** (a node whenever the operation is present; its tables come from the look store by hash; a look this copy does not have is `missingProfile`, never Apple native) |
/// | exposure | `exposure` | S04 | **available** |
/// | sceneStage | `postCropVignette` (version 2 only) | ADR-140 | declared by the scaffold (packet P0); no node until version 2 exists and renders |
/// | dehaze | `dehaze` | S14 (ADR-130) | **available**, version 1, labelled approximate (a node only when the amount is not 0) |
/// | detailBand | `detailBand` | S14 | **available** (constants not frozen until E-DB steps 1–3) |
/// | basicTone | `basicTone` | S09 | **available** (all five fields since S09b) |
/// | presence | `presence` | S10 | **available** |
/// | toneCurve | `toneCurve` | S11 | **available** (a node only when render-effective: a point curve that is not the identity, or a non-zero region value) |
/// | colorMixer | `colorMixer` | S10 | **available** (a node only when render-effective: Black & White, or a non-zero HSL value) |
/// | colorGrade | `colorGrade` | S12 | **available** (a node only when a saturation or a luminance is not 0) |
/// | sharpen | `sharpen` | S13 | **available** (a node only when Amount is not 0; the provider's own sharpening applies either way) |
/// | geometry | `caAuto`, `perspective`, `crop` (+ distortion/CA of `lensProfile`, `lensManual`) | S17c, S16b, S16, S17b | **available** for `crop`, `perspective`, the lens hook 5 (S17b) and `caAuto` in hook 5 (S17c: one lateral-CA source; constants not frozen until E-CA) |
/// | defringe | `defringe` | S17d | **available, inert until R1** (ADR-096: E-DF failed; carried byte for byte, never a node while `DefringeAvailability.isEnabled` is off; with it on, a node only when an amount is not 0) |
/// | postCropVignette | `postCropVignette` | S15 | **available** (a node only when the amount is not 0; Highlight Priority only) |
/// | grain | `grain` | S15, ADR-103 | **available**, versions 1 and 4 (a node only when the amount is not 0; the seed and the version are stored in the recipe) |
///
/// The table of record is PhotoDomain's `GraphRegistry` (kind → slot → canonical order →
/// available in this build); `G3GraphSlotTests` checks this comment's slot list against it.
/// "Absent" above is not "ignored": a recipe that carries an operation whose row is not
/// available never reaches this graph. The strict recipe codec reports it as unsupported, so
/// Develop shows "not rendered" and export refuses the photo.
///
/// **Filling a slot.** Add the node case, its line in ``compile(_:)`` and its `case` in
/// ``apply(_:to:execution:kernels:)``; keep the kernel and its Swift in the slice's own files,
/// and switch the registry row to available last. Operation values arrive in the one carrier,
/// `DevelopValues`, so no signature here or in the render services changes. Do not change ``version``: the preview cache key and the export dependency
/// hash carry the graph version plus the recipe hash, and the recipe hash already changes
/// with every operation value.
///
/// Not declared here, because no accepted sheet places them: masks and local adjustments, heal
/// and remove, ML denoise. (The analysis node reads after the look since S18a: `analysisVersion` 3,
/// `ToneAnalysis.applying(look:to:)`.)
public enum DevelopGraph {
    public static let version: UInt32 = DevelopRecipe.currentGraphVersion

    /// The slots of graph v3 in execution order (PhotoDomain's ``GraphSlot``).
    public typealias Slot = GraphSlot

    /// Every slot, in execution order.
    public static let slots: [GraphSlot] = GraphSlot.allCases

    /// One slot of a compiled graph: its node, or nil when the slot is absent (an exact bypass).
    public struct CompiledSlot: Sendable, Hashable {
        public let slot: GraphSlot
        public let node: Node?

        public init(slot: GraphSlot, node: Node?) {
            self.slot = slot
            self.node = node
        }
    }

    /// The compiled operator list (identity has no node: an exact bypass).
    public enum Node: Sendable, Hashable {
        case exposure(hundredths: Int)
        case basicTone(BasicToneValues)
        /// S13: OP-SHARPEN-BASELINE-1 v1 (never at render identity: Amount 0).
        case sharpen(SharpenValues)
        /// S14: `detailBand` at its recorded version (v1 or v2; never at render identity: Clarity and Texture 0).
        case detailBand(DetailBandValues)
        /// S10: OP-PRESENCE-1 v1 (never at render identity).
        case presence(PresenceValues)
        /// S10: OP-HSL-1 v1 (never at render identity: Color with every HSL value 0).
        case colorMixer(ColorMixerValues)
        /// S11: OP-CURVE-PARAM-1 and OP-CURVE-1 v1 (never at render identity).
        case toneCurve(ToneCurveValues)
        /// S12: OP-GRADE-1 v1 (never at render identity: every saturation and luminance 0).
        case colorGrade(ColorGradeValues)
        /// S15: OP-VIGNETTE-PC-1 v1 (never at render identity: amount 0).
        case postCropVignette(VignetteValues)
        /// S15: OP-GRAIN-1 v1 (never at render identity: amount 0; it always has its seed).
        case grain(GrainValues)
        /// S16: the single inverse-mapped resample (crop, straighten, turns and flip; the lens
        /// hooks are the identity). S16b: with the perspective's Rotate in step 3 and its
        /// homography as hook 4 (identity by default, so `.geometry(crop)` is S16's node). S17b: the
        /// lens operations' distortion and lateral CA as hook 5 (identity by default).
        case geometry(CropValues, perspective: PerspectiveValues = .identity, lens: LensCorrectionValues = .identity)
        /// S17b: the optical vignetting correction (profile, then manual) on the materialized
        /// surface (route B of E-VIG; never present under route A, where the provider applies it).
        case lensVignette(LensCorrectionValues)
        /// S18a: OP-LOOK-1 v1 with the look the recipe names (present whenever the operation is:
        /// recipe identity is render identity).
        case cameraLook(CameraLookReference)
        /// S17d: OP-DEFRINGE-1 v1 (never at render identity: both amounts 0), on the output frame.
        case defringe(DefringeValues)
        /// ADR-130: `dehaze` v1 (never at render identity: amount 0).
        case dehaze(DehazeValues)
        /// ADR-140: the scene stage (``SceneStageValues``: the version-2 post-crop vignette and the exposure). No
        /// line of ``compile(_:)`` produces it in this build (scaffold); its executor throws `unsupportedOperation`.
        case sceneStage(SceneStageValues)
    }

    /// How the exposure multiply is executed. CIColorMatrix was the selected path (D4-3), with the
    /// one-line kernel as the recorded fallback; S04 B1 found the two exactly equal. ADR-143 selects
    /// the kernel (`trExposure`, loaded with ``PhotoImagingKernels/rgbHandoffFormat``): a built-in
    /// filter cannot name its output format, so in the half-float Develop context CIColorMatrix's
    /// output was stored as half before a following kernel read it. Without the kernel library the
    /// matrix path still runs (never an identity).
    public enum ExposureExecution: String, Sendable {
        case colorMatrix
        case kernel
    }

    /// The exposure operator's own node list (S04).
    public static func nodes(for exposure: ExposureValue) -> [Node] {
        exposure.isIdentity ? [] : [.exposure(hundredths: exposure.hundredths)]
    }

    /// The exposure operator alone (S04; the executor of the exposure node). At EV 0 the input
    /// object itself is returned (no node, no conversion).
    public static func apply(
        exposure: ExposureValue, to image: CIImage, execution: ExposureExecution = .kernel,
        kernels: PhotoImagingKernels? = nil
    ) -> CIImage {
        guard !exposure.isIdentity else { return image }
        let scale = CGFloat(exposure.linearScale)
        switch execution {
        case .colorMatrix:
            return image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: scale, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: scale, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: scale, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        case .kernel:
            if let kernel = kernels?.exposure,
               let output = kernel.apply(extent: image.extent, arguments: [image, NSNumber(value: exposure.linearScale)]) {
                return output
            }
            // Never an identity fallback: without the kernel, the selected matrix path runs.
            return apply(exposure: exposure, to: image, execution: .colorMatrix)
        }
    }

    /// ADR-096: whether the defringe slot can hold a node in this build (``GraphRegistry/isRendered(_:)``;
    /// false while Defringe is inert until R1, so a recipe's Defringe values render as identity).
    static var rendersDefringe: Bool { GraphRegistry.isRendered(.defringe) }

    /// Graph v3 compiled for these values: **every** slot in execution order, each with its node
    /// or nil. A slot whose operation is at identity, or has no implementation in this build, is
    /// nil. A slice that fills a slot replaces the `nil` on its own line with its node, built
    /// from its field of `values` (one slot per line, so parallel slices do not collide). The
    /// signature never changes: `values` is the one carrier.
    public static func compile(_ values: DevelopValues) -> [CompiledSlot] {
        slots.map { slot in
            let node: Node? = switch slot {
            // providerDecode — S08 (white balance), S13 (noise reduction), both available: decode
            // settings (`values.providerOverrides`), never a graph node
            case .providerDecode: nil
            // lensVignette — S17b (route B: a node; route A: a provider-stage setting, no node)
            case .lensVignette: values.lens.isVignettingIdentity || LensVignettingRoute.selected != .gainOnMaterializedSurface
                ? nil : Node.lensVignette(values.lens)
            // cameraLook — S18a (absent = Apple native: an exact bypass)
            case .cameraLook: values.cameraLook.look.map { Node.cameraLook($0) }
            // exposure — S04
            case .exposure: values.exposure.isIdentity ? nil : Node.exposure(hundredths: values.exposure.hundredths)
            // sceneStage — ADR-140 (postCropVignette version 2, VG-1; packet P3b): a version-2 vignette that renders compiles
            // here, with the exposure R carries and the crop, perspective and lens values of its output frame. A version-1
            // vignette keeps its node in the postCropVignette slot. Amount 0 (render identity): no node.
            case .sceneStage: values.postCropVignette.version != 2 || values.postCropVignette.isRenderIdentity ? nil
                : Node.sceneStage(SceneStageValues(vignette: values.postCropVignette, exposureHundredths: values.exposure.hundredths,
                                                   crop: values.crop, perspective: values.perspective, lens: values.lens))
            // dehaze — ADR-130 (approximate, labelled; recipe identity is render identity)
            case .dehaze: values.dehaze.isRenderIdentity ? nil : Node.dehaze(values.dehaze)
            // detailBand — S14 (Clarity, Texture)
            case .detailBand: values.detailBand.isRenderIdentity ? nil : Node.detailBand(values.detailBand)
            // basicTone — S09
            case .basicTone: values.basicTone.isIdentity ? nil : Node.basicTone(values.basicTone)
            // presence — S10
            case .presence: values.presence.isRenderIdentity ? nil : Node.presence(values.presence)
            // toneCurve — S11 (recipe identity is not render identity: moved splits with every region value 0 have no node)
            case .toneCurve: values.toneCurve.isRenderIdentity ? nil : Node.toneCurve(values.toneCurve)
            // colorMixer — S10 (recipe identity is not render identity: a stored B&W mix in Color has no node)
            case .colorMixer: values.colorMixer.isRenderIdentity ? nil : Node.colorMixer(values.colorMixer)
            // colorGrade — S12 (stored hues, Balance and Blending alone have no node)
            case .colorGrade: values.colorGrade.isRenderIdentity ? nil : Node.colorGrade(values.colorGrade)
            // sharpen — S13 (recipe identity is not render identity: a stored Radius with Amount 0 has no node)
            case .sharpen: values.sharpen.isRenderIdentity ? nil : Node.sharpen(values.sharpen)
            // geometry — S16, S16b, S17b, S17c
            case .geometry: values.crop.isRenderIdentity && values.perspective.isIdentity && values.lens.isGeometryIdentity
                ? nil : Node.geometry(values.crop, perspective: values.perspective, lens: values.lens)
            // defringe — S17d (recipe identity is not render identity: a moved hue window with both amounts 0 has no node).
            // ADR-096: inert until R1 (`DefringeAvailability.isEnabled`): no node whatever the recipe carries.
            case .defringe: !Self.rendersDefringe || values.defringe.isRenderIdentity ? nil : Node.defringe(values.defringe)
            // postCropVignette — S15 (recipe identity is not render identity: other fields stored at amount 0 have no node).
            // ADR-140: version 1 only; a version-2 vignette compiles in the sceneStage slot (fixed canonical recipe position).
            case .postCropVignette: values.postCropVignette.isRenderIdentity || values.postCropVignette.version == 2
                ? nil : Node.postCropVignette(values.postCropVignette)
            // grain — S15 (a stored seed at amount 0 has no node)
            case .grain: values.grain.isRenderIdentity ? nil : Node.grain(values.grain)
            }
            return CompiledSlot(slot: slot, node: node)
        }
    }

    /// The compiled operator list of graph v3 for these values, in slot order (absent slots
    /// left out).
    public static func nodes(_ values: DevelopValues) -> [Node] {
        compile(values).compactMap(\.node)
    }

    /// Applies graph v3 to the working image: the nodes of ``compile(_:)`` in slot order, which
    /// in this build are exposure, Basic tone, Presence, the tone curve, the color mixer, color grading, the
    /// post-crop vignette and grain (and the S13/S14 local operators). With no node the input
    /// object itself is returned.
    ///
    /// `frame` (S15) says where `image` sits in the output frame, for the two crop-relative stages
    /// (``EffectsFrame``). Nil means the image holds the whole oriented photo at its own size, which
    /// is right for an uncropped full-resolution image only: every render of a fit surface or of a
    /// region passes its frame. `storeGrainField` is false for export (its field tiles are not kept).
    ///
    /// `before` (S10, the Targeted Adjustment Tool's sample) stops the walk at that slot: only the
    /// nodes of earlier slots run, so the result is the slot's input for these values.
    ///
    /// With Basic tone at identity this is exactly the S04 path (`apply(exposure:to:…)`): a v1
    /// recipe renders bit-identically (and so does a v2 recipe under v3). When a Basic tone
    /// node directly follows the exposure node, both run in the one `trBasicTone` kernel, whose
    /// first statement is the exposure multiply, so no half-float intermediate sits between
    /// them (operator sheet 0.7). It never skips an operation silently:
    /// - a missing kernel library throws `resourceUnavailable`.
    ///
    /// A slice that fills a slot adds its node's `case` below (its executor lives in its own
    /// file). A node placed between exposure and Basic tone ends their fusion by itself: the
    /// exposure node then runs alone, as it does when there is no tone.
    ///
    /// `local` (S13) is the frame of the working image, with the sharpening mask threshold when
    /// one is needed: a local operator (sharpening) refuses to run without it (`invalidInput`),
    /// so a caller can never render it at the wrong scale by leaving the frame out. Pointwise
    /// operators ignore it. S14: Clarity and Texture read the frame too, and Clarity the analysis
    /// node's coefficients in it; without them they refuse (`invalidInput`).
    ///
    /// `before` stops the walk at that slot: only the nodes of earlier slots run, so the result
    /// is the slot's input for these values (S13: the input of the sharpen stage, which the mask
    /// statistic and the diagnostic fields read).
    ///
    /// S16: a geometry node resamples into the output frame and, when some output pixel is not
    /// fully covered, the result is composed over the fill color (linear white) last. `image` is
    /// taken to hold the whole source; a render whose input is a region, or that composes after
    /// its own display stages, uses ``applyStages(_:to:surface:anchor:execution:kernels:)``.
    ///
    /// `looks` (S18a) gives a `cameraLook` node its tables (the look store's, by the hash the recipe
    /// names). Without it a look node throws `missingProfile`: a caller can never render a looked
    /// photo as Apple native by leaving it out. Every other node ignores it.
    ///
    /// `scene` (ADR-140) is the scene tap paired with `image` for a scene-stage node; without it that node takes
    /// the labelled oracle form, never a silent skip. Every other node ignores it (scaffold: no node uses it yet).
    public static func apply(
        _ values: DevelopValues, to image: CIImage, execution: ExposureExecution = .kernel,
        kernels: PhotoImagingKernels? = nil, local: LocalFilterContext? = nil, before stop: GraphSlot? = nil,
        frame: EffectsFrame? = nil, storeGrainField: Bool = true, surface: GeometrySurface? = nil,
        looks: CameraLookRenderResources? = nil, scene: SceneStageInput? = nil
    ) throws(PhotoError) -> CIImage {
        let staged = try applyStages(values, to: image, surface: surface, anchor: nil, execution: execution, kernels: kernels, local: local,
                                     before: stop, frame: frame, storeGrainField: storeGrainField, looks: looks, scene: scene)
        return try composed(staged, kernels: kernels)
    }

    /// The node walker of ``apply(_:to:execution:kernels:local:before:frame:storeGrainField:)`` without
    /// the final compose (S16). `surface` describes the input image's pixel space for the geometry node
    /// (nil: the image holds the whole source at its own size); `anchor` is the output pixel the
    /// geometry map is evaluated at in Float64 (nil: the output's center). `local`, `before`, `frame`
    /// and `storeGrainField` are ``apply(_:to:execution:kernels:local:before:frame:storeGrainField:)``'s
    /// (rehearsal: S13/S14/S10/S15 parameters carried into S16's walker).
    public static func applyStages(
        _ values: DevelopValues, to image: CIImage, surface: GeometrySurface?, anchor: GeometryPoint?,
        execution: ExposureExecution = .kernel, kernels: PhotoImagingKernels? = nil, local: LocalFilterContext? = nil,
        before stop: GraphSlot? = nil, frame: EffectsFrame? = nil, storeGrainField: Bool = true,
        looks: CameraLookRenderResources? = nil, scene: SceneStageInput? = nil
    ) throws(PhotoError) -> StagedImage {
        let compiled = stop.map { stop in compile(values).filter { $0.slot < stop }.compactMap(\.node) } ?? nodes(values)
        var frame = frame
        var working = image
        var coverage: CIImage?
        var plan: GeometryPlan?
        var outputSize: (width: Int, height: Int)?
        var index = 0
        while index < compiled.count {
            let node = compiled[index]
            index += 1
            switch node {
            case .exposure:
                if index < compiled.count, case .basicTone(let tone) = compiled[index] {
                    // ADR-144: the recorded version picks the operator (2 = v1's H/S/C then T10 Whites/Blacks; 1 =
                    // `trBasicTone`, byte-unchanged). The exposure stays fused into the tone executor either way.
                    working = try tone.version == 2
                        ? applyBasicToneV2(tone, exposure: values.exposure, to: working, local: local, kernels: kernels)
                        : applyBasicTone(tone, exposure: values.exposure, to: working, kernels: kernels)
                    index += 1
                } else {
                    working = apply(exposure: values.exposure, to: working, execution: execution, kernels: kernels)
                }
            case .basicTone(let tone):
                working = try tone.version == 2 ? applyBasicToneV2(tone, exposure: .zero, to: working, local: local, kernels: kernels)
                                                : applyBasicTone(tone, exposure: .zero, to: working, kernels: kernels)
            case .sharpen(let sharpen):
                working = try applySharpen(sharpen, to: working, local: local, kernels: kernels)
            case .dehaze(let dehaze):
                // ADR-130: on the exposure node's output (graph v3's declared slot), with the fields of that input.
                working = try applyDehaze(dehaze, to: working, local: local)
            case .detailBand(let band):
                // S14: the stage input is the exposure node's output (and, since ADR-130, Dehaze's when it is
                // present; v1 Clarity's base still comes from the analysis node, exposure-equivariant through E).
                // ADR-095.3: the recorded version renders (1: OP-DETAIL-BAND-1, 2: OP-DETAIL-BAND-2,
                // which reads the stage input's L directly and needs no analysis).
                if band.version == 1 {
                    working = try applyDetailBand(band, exposure: values.exposure, to: working, local: local, kernels: kernels)
                } else {
                    working = try applyDetailBandV2(band, to: working, local: local, kernels: kernels)
                }
            case .presence(let presence):
                // ADR-144: version 2 = vibrance v2 (VP-b⁺ for Vibrance > 0); version 1 = `trPresence`, byte-unchanged.
                working = try presence.version == 2 ? applyPresenceV2(presence, to: working, kernels: kernels)
                                                    : applyPresence(presence, to: working, kernels: kernels)
            case .colorMixer(let mixer):
                working = try applyColorMixer(mixer, to: working, kernels: kernels)
            case .toneCurve(let curve):
                // ADR-140: the operation's recorded version picks the operator (version 2 = V5-PC, `trToneCurveV2`;
                // version 1 = S11's `trToneCurve`, byte-unchanged). Same slot, same node; only the executor differs.
                working = try curve.version == 2 ? applyToneCurveV2(curve, to: working, kernels: kernels)
                                                 : applyToneCurve(curve, to: working, kernels: kernels)
            case .colorGrade(let grade):
                working = try applyColorGrade(grade, to: working, kernels: kernels)
            case .postCropVignette(let vignette):
                working = try applyVignette(vignette, to: working, frame: frame, kernels: kernels)
            case .grain(let grain):
                // ADR-144: version 5 = G12; versions 1 and 4 keep `applyGrain`, byte-unchanged.
                working = try grain.version == 5
                    ? applyGrainV5(grain, to: working, frame: frame, kernels: kernels, storeField: storeGrainField)
                    : applyGrain(grain, to: working, frame: frame, kernels: kernels, storeField: storeGrainField)
            case .sceneStage(let stage):
                // ADR-140: right after exposure, before every rendered-value control (scaffold: throws).
                working = try applySceneStage(stage, to: working, scene: scene, frame: frame, kernels: kernels)
            case .cameraLook(let reference):
                // S18a: pointwise, on the materialized provider surface after the vignetting gain.
                working = try applyCameraLook(reference, to: working, kernels: kernels, looks: looks)
            case .defringe(let defringe):
                // S17d: on the geometry node's output (or, without one, the caller's frame): the frame
                // gives the render scale of the window radius.
                working = try applyDefringe(defringe, to: working, frame: frame, local: local, kernels: kernels)
            case .lensVignette(let lens):
                // The gain is a function of the source position: the image's place in S comes from
                // the caller's surface, else from the local filter frame (S13/S14 callers), else the
                // image is the whole source at its own size (an export surface).
                working = try applyLensVignette(lens, to: working, surface: surface ?? local.map { GeometrySurface(localFrame: $0.frame, image: working) },
                                                kernels: kernels)
            case .geometry(let crop, let perspective, let lens):
                let geometrySurface = surface ?? GeometrySurface.whole(imageWidth: Int(working.extent.width), imageHeight: Int(working.extent.height))
                let result = try applyGeometry(crop, perspective: perspective, lens: lens, to: working, surface: geometrySurface, anchor: anchor,
                                               kernels: kernels)
                working = result.image
                plan = result.plan
                outputSize = (result.width, result.height)
                // Later stages act on RGB and pass alpha; the compose reads the coverage from here.
                coverage = result.plan.isOpaque ? nil : result.image
                // S15 x S16 (the hookup EffectsFrame.swift describes): after the geometry node the
                // image is the whole output frame O at this render's scale, so the crop-relative
                // stages (post-crop vignette, grain) get O from the plan (``EffectsFrame/init(plan:outputWidth:outputHeight:)``:
                // the continuous crop rectangle, so the grain lattice coordinate of an output pixel is
                // exactly the straightened-frame point the resample reads there).
                frame = EffectsFrame(plan: result.plan, outputWidth: result.width, outputHeight: result.height)
            }
        }
        return StagedImage(image: working, coverage: coverage, plan: plan, outputSize: outputSize, effectsFrame: frame)
    }

    /// What ``apply(_:to:execution:kernels:)`` would refuse for these values, checked without an
    /// image, so a caller can refuse before expensive work (export checks it before the provider
    /// render). A slice whose operation can be unrenderable in some state adds its check here.
    /// - a Basic tone node without the kernel library: `kernelError`, or `resourceUnavailable`.
    /// (Until S09b a non-zero Highlights or Shadows value was refused here; both render now.)
    ///
    /// White balance (S08) and noise reduction (S13) are not checked here: they are decode
    /// overrides, and whether the source's provider can apply them is known only with the inspection. The render engine
    /// refuses it where it resolves the decode configuration (`resolvedInspection`), also
    /// before any render.
    /// - a geometry node (S16, S16b) without the geometry kernels: `kernelError`, or `resourceUnavailable`.
    /// - a look node (S18a) whose look the store cannot serve with the same hash: `missingProfile`
    ///   or `integrityFailure`; without the look kernel: `kernelError`, or `resourceUnavailable`.
    /// - a defringe node (S17d) without the defringe kernels: `kernelError`, or `resourceUnavailable`.
    public static func preflight(
        _ values: DevelopValues, kernels: PhotoImagingKernels?, kernelError: PhotoError? = nil,
        looks: CameraLookRenderResources? = nil
    ) throws(PhotoError) {
        // S18a: a look node needs its look (the exact bytes the recipe names) and its kernel. A look
        // this copy cannot load is `missingProfile` (`integrityFailure` for a refused file): the photo
        // is not rendered, never rendered as Apple native. Applicability to the source is checked
        // where the decode configuration is resolved (``CameraLookGuard``).
        if let reference = values.cameraLook.look {
            guard let looks else {
                throw PhotoError(.missingProfile, retryability: .permanent, safeDiagnostic: CameraLookText.missingDiagnostic(reference))
            }
            _ = try looks.tables(for: reference)
            guard kernels?.cameraLook != nil else {
                throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: cameraLookKernelUnavailable)
            }
        }
        guard (values.crop.isRenderIdentity && values.perspective.isIdentity && values.lens.isGeometryIdentity) || kernels?.geometry != nil else {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the geometry kernel is unavailable")
        }
        // S17b: a lens vignetting node (route B) needs its kernel.
        if !values.lens.isVignettingIdentity, LensVignettingRoute.selected == .gainOnMaterializedSurface, kernels?.lensVignetting == nil {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: lensVignettingKernelUnavailable)
        }
        guard values.basicTone.isIdentity || kernels != nil else {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the Basic tone kernel is unavailable")
        }
        // S13: a sharpen node needs the detail kernels (a stored but inert sharpen does not). Its
        // frame and mask threshold are the caller's to supply at render time.
        guard values.sharpen.isRenderIdentity || kernels != nil else {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: detailKernelsUnavailable)
        }
        // S14: a detail-band node needs its kernels. Its frame and (with Clarity) the analysis
        // node's coefficients are the caller's to supply at render time.
        guard values.detailBand.isRenderIdentity || kernels != nil else {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: detailBandKernelsUnavailable)
        }
        // S10: a Presence or color mixer node needs the color kernels (a stored but inert B&W mix does not).
        guard (values.presence.isRenderIdentity && values.colorMixer.isRenderIdentity) || kernels != nil else {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the color kernels are unavailable")
        }
        // S11: a tone curve node needs its kernel (moved splits with every region value 0 do not).
        guard values.toneCurve.isRenderIdentity || kernels != nil else {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: curveKernelUnavailable)
        }
        // S12: a color grading node needs its kernel (stored hues, Balance and Blending alone do not).
        guard values.colorGrade.isRenderIdentity || kernels != nil else {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: colorGradeKernelUnavailable)
        }
        // S15: another vignette style is never rendered as Highlight Priority (U-10); a vignette or
        // grain node needs the effects kernels (stored values at amount 0 do not).
        guard !values.postCropVignette.usesUnsupportedStyle else {
            throw PhotoError(.unsupportedOperation, retryability: .permanent, safeDiagnostic: VignetteValues.unsupportedStyleDiagnostic)
        }
        guard (values.postCropVignette.isRenderIdentity && values.grain.isRenderIdentity) || kernels != nil else {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: effectsKernelsUnavailable)
        }
        // ADR-130: a dehaze node needs no kernel (CPU in bands); a version this build does not render is refused.
        guard values.dehaze.isRenderIdentity || DehazeValues.renderableVersions.contains(values.dehaze.version) else {
            throw PhotoError(.unsupportedOperation, retryability: .permanent,
                             safeDiagnostic: "operation dehaze version \(values.dehaze.version) is not available in this build")
        }
        // S17d: a defringe node needs its kernels (a stored hue window with both amounts 0 does not; nor does
        // anything while Defringe is inert, ADR-096: there is no node).
        guard !rendersDefringe || values.defringe.isRenderIdentity || kernels?.defringe != nil else {
            throw kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: defringeKernelsUnavailable)
        }
        // ADR-144: a `basicTone`, `presence` or `grain` node at a version this build does not render (version 2 / 5 while
        // ProcessBump2 is off, or a later one) is refused, as for Dehaze above: never rendered as another version. A
        // version-2 / version-5 node needs its optional kernel (`trBasicToneT10`, `trPresenceV2`, grain v5's kernels);
        // without it the photo is refused with a typed error, never rendered by the version-1 / version-4 kernels.
        func versionRefused(_ operationID: String, _ version: Int) -> PhotoError {
            PhotoError(.unsupportedOperation, retryability: .permanent,
                       safeDiagnostic: "operation \(operationID) version \(version) is not available in this build")
        }
        func kernelMissing(_ diagnostic: String) -> PhotoError {
            kernelError ?? PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: diagnostic)
        }
        if !values.basicTone.isIdentity {
            let version = values.basicTone.version
            guard BasicToneValues.renderableVersions.contains(version) else { throw versionRefused(BasicToneValues.operationID, version) }
            guard version != 2 || kernels?.basicToneT10 != nil else {
                throw kernelMissing("the Basic tone version 2 kernel (trBasicToneT10) is unavailable")
            }
        }
        if !values.presence.isRenderIdentity {
            let version = values.presence.version
            guard PresenceValues.renderableVersions.contains(version) else { throw versionRefused(PresenceValues.operationID, version) }
            guard version != 2 || kernels?.presenceV2 != nil else {
                throw kernelMissing("the presence version 2 kernel (trPresenceV2) is unavailable")
            }
        }
        if !values.grain.isRenderIdentity {
            let version = values.grain.version
            guard GrainValues.renderableVersions.contains(version) else { throw versionRefused(GrainValues.operationID, version) }
            guard version != 5 || kernels?.grainV5 != nil else {
                throw kernelMissing("the grain version 5 kernels are unavailable")
            }
        }
    }

    /// OP-TONE-BASIC-1 v1 through `trBasicTone`, with the exposure multiply as the kernel's
    /// first statement (`exposure` is zero when the exposure node did not directly precede it).
    static func applyBasicTone(
        _ tone: BasicToneValues, exposure: ExposureValue, to image: CIImage, kernels: PhotoImagingKernels?
    ) throws(PhotoError) -> CIImage {
        let curve = try BasicToneCurve(tone)
        guard let kernels else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the Basic tone kernel is unavailable")
        }
        let parameters = curve.kernelParameters(exposureScale: exposure.linearScale)
        let p0 = CIVector(x: CGFloat(parameters.p0[0]), y: CGFloat(parameters.p0[1]), z: CGFloat(parameters.p0[2]), w: CGFloat(parameters.p0[3]))
        let p1 = CIVector(x: CGFloat(parameters.p1[0]), y: CGFloat(parameters.p1[1]), z: CGFloat(parameters.p1[2]), w: CGFloat(parameters.p1[3]))
        guard let output = kernels.basicTone.apply(extent: image.extent, arguments: [image, p0, p1]) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the Basic tone kernel could not be applied")
        }
        return output
    }

    /// The persistent clipping indicators (`J`; operator sheet section 4; ADR-046 item 2) on the
    /// normal frame: opaque red where any linear-sRGB channel ≥ 1, else opaque blue (0, 0.4, 1)
    /// where any channel ≤ 0, else the pixel unchanged. The colors are sRGB display colors
    /// converted to the working space, so the display transform shows exactly them (in gamut).
    /// A pixel that is both (one channel ≥ 1, another ≤ 0) shows the highlight color.
    static func clippingOverlay(_ image: CIImage, kernels: PhotoImagingKernels,
                                matrix: [[Float]] = WorkingSpaces.rec2020ToLinearSRGB) -> CIImage? {
        let rows = matrix.map { CIVector(x: CGFloat($0[0]), y: CGFloat($0[1]), z: CGFloat($0[2]), w: 0) }
        func working(_ linearSRGB: [Float]) -> CIVector {
            let m = WorkingSpaces.linearSRGBToRec2020
            let rgb = (0..<3).map { row in m[row][0] * linearSRGB[0] + m[row][1] * linearSRGB[1] + m[row][2] * linearSRGB[2] }
            return CIVector(x: CGFloat(rgb[0]), y: CGFloat(rgb[1]), z: CGFloat(rgb[2]), w: 1)
        }
        return kernels.clipOverlay.apply(
            extent: image.extent,
            arguments: [image, rows[0], rows[1], rows[2], working(WorkingSpaces.clipHighlightLinearSRGB), working(WorkingSpaces.clipShadowLinearSRGB)]
        )
    }

    /// The SDR clipping map of `image` (document 28): per-channel flags of the linear sRGB
    /// values (Rec.2020 → sRGB matrix), shown as sRGB colors. `shadow` is S09's mode.
    static func clippingDiagnostic(_ image: CIImage, kernels: PhotoImagingKernels, shadow: Bool = false,
                                          matrix: [[Float]] = WorkingSpaces.rec2020ToLinearSRGB) -> CIImage? {
        let rows = matrix.map { CIVector(x: CGFloat($0[0]), y: CGFloat($0[1]), z: CGFloat($0[2]), w: 0) }
        guard let flags = kernels.clipFlags.apply(
            extent: image.extent, arguments: [image, rows[0], rows[1], rows[2], NSNumber(value: shadow ? 1.0 : 0.0)]
        ) else { return nil }
        // The flags are display colors meant as sRGB (black/white/primaries): tell Core Image
        // so, and the display transform shows exactly those colors.
        return flags.matchedToWorkingSpace(from: WorkingSpaces.sRGB)
    }
}
