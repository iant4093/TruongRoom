import AppKit
import Metal
import Observation
import os
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// Develop presentation state and commands (S04 brief sections 4–6), owned by the
/// composition root so the canvas, filmstrip and slider row survive SwiftUI rebuilds and
/// workspace switches.
///
/// It holds state and issues immutable render requests; it never touches Core Image,
/// CIRAWFilter or the GPU (the canvas only blits), never waits for GPU work and never reads
/// the catalog synchronously. Frames are shown only on an exact identity match
/// (`PresentationRule`). Exposure edits go through the durable command path (S05,
/// `DurableEditController`): one command per gesture, Saving…/Saved, checkpoints, ⌘Z/⇧⌘Z on
/// the active photo's persisted history (ADR-040). The Option diagnostic is display state only
/// (document 28) and never reaches a recipe. S20b: the History and Snapshots panels of the left
/// column show the active photo's persisted history and snapshots (``historyPanel``); a click on
/// a step and every snapshot command go through the same durable command path.
@MainActor
@Observable
final class DevelopController: SliderRowDelegate, CurveEditorDelegate, CurveSplitBarDelegate {
    // MARK: Observable UI state

    private(set) var activeVariant: VariantID?
    /// S22a campaign: when a queued preset's recipe is shown (``followQueuedPreset``).
    @ObservationIgnored private var queuedPresetDisplay = QueuedPresetDisplay()
    private(set) var fileName = ""
    private(set) var sourceState = DevelopSourceState.loading
    private(set) var coverageText = DevelopStatusText.coverageCaveat
    private(set) var coverageDetails: [String] = []
    /// S19d-1: why RAW-only controls are unavailable, shown while a rendered (non-RAW) photo is open.
    private(set) var rawOnlyControlsNote: String?
    /// S23c: an offline Lightroom original: what Develop shows (its Smart Preview as a labelled proxy,
    /// or nothing until the original is relinked) and what the proxy cannot do (docs/20).
    private(set) var lightroomProxyNote: String?
    private(set) var previewLabel = ""
    /// "Saved" / "Saving…" / "Save failed" / "Nothing to save" (S05).
    var saveStateText: String { edits.saveState.text }
    /// `saved seq=<n> rev=<uuid>` (documents 26/35; the UI tests read it).
    var saveStateValue: String { edits.saveState.accessibilityValue }
    /// The operation values shown (the predicted head's, or a gesture's transient values), as
    /// the one carrier (G3). Every render request and open context takes exactly this value.
    private(set) var values = DevelopValues.identity
    var exposure: ExposureValue { values.exposure }
    /// S09: the Basic tone values shown (all five fields since S09b).
    var tone: BasicToneValues { values.basicTone }
    /// S09: the persistent clipping indicators (`J`): a per-user view preference, default off.
    /// Display state only: never in a recipe, the history or an export.
    private(set) var clipIndicatorsOn = false
    /// S09: the histogram of the frame `histogramFrame` names (the first 8 characters of its
    /// request ID; "none" until one was computed for the active photo).
    private(set) var histogram: HistogramData?
    private(set) var histogramFrame = "none"
    /// S09: a one-line note under the Tone header ("Auto Tone: no change", why it could not run).
    private(set) var toneNote = ""
    /// S08: the white balance shown (the predicted head's, or a gesture's transient setting).
    var whiteBalance: WhiteBalanceSetting { values.whiteBalance }
    var whiteBalancePopupMode: WhiteBalancePopupMode { values.whiteBalance.popupMode }
    /// S08: the active photo's As-Shot values as its provider read them back (nil before the
    /// inspection, and for a provider with no kelvin white balance).
    private(set) var asShotWhiteBalance: AsShotWhiteBalance?
    /// S08: why the white balance controls are unavailable for the active photo, or nil. It is
    /// the provider's own answer (`RawInspection.whiteBalanceSupport`), never a file-name test.
    private(set) var whiteBalanceDisabledReason: String? = "Open a photo to adjust white balance"
    /// S08: a one-line note under the white balance rows (a rejected pick, a limit reached).
    private(set) var whiteBalanceNote = ""
    /// S08: the white balance selector (`W`) is waiting for a click on the photo.
    private(set) var whiteBalancePickerActive = false
    private(set) var whiteBalancePickRunning = false
    /// S08: the exact frame of the shown white balance is decoding (the last frame stays on screen).
    private(set) var providerUpdating = false
    /// S16: why a rotate, flip or Reset Crop outside the crop tool was not applied ("" when it was).
    private(set) var geometryNote = ""
    /// S16b: why a Transform action (Reset Transform, Constrain Crop) was not applied, or a note
    /// about Constrain ("" when there is nothing to say).
    private(set) var transformNote = ""
    private(set) var autoToneRunning = false
    /// S13: the sharpening and noise reduction values shown.
    var sharpen: SharpenValues { values.sharpen }
    /// S14: the Texture and Clarity values shown.
    var detailBand: DetailBandValues { values.detailBand }
    var noiseReduction: NoiseReductionValues { values.noiseReduction }
    /// S13: what each noise reduction row can do for the active photo (the provider's own answer,
    /// with the decoder rule for Luminance: `RawInspection.noiseReductionSupport`).
    private(set) var noiseReductionStates: [NoiseReductionField: NoiseReductionRowState] = DevelopController.noiseStates(hasPhoto: false, inspection: nil)
    /// S04b: the active photo's pinned decoder can be updated to its file's current default (the
    /// canvas banner and Photo ▸ Develop Settings ▸ "Update to Apple RAW decoder N…"); nil otherwise.
    private(set) var decoderUpgrade: DecoderUpgradeCandidate?
    /// S04b: the note after an update ("Updated from … to …: the look may have changed …").
    private(set) var decoderNote = ""
    /// S10: the color mixer tab shown (panel state only; never an edit).
    private(set) var mixerTab = MixerTab.hue
    /// S10: the Targeted Adjustment Tool's mode (nil: off). Display state only.
    private(set) var targetedMode: TargetedMode?
    /// S10: a one-line note in the color mixer panel ("Neutral area — no color to adjust", why a
    /// command could not run).
    private(set) var colorNote = ""
    /// S11: the tone curve channel the editor shows (panel state only; never an edit).
    private(set) var curveChannel = CurveKind.master
    /// S11: a one-line note in the Tone Curve panel (why a command could not run).
    private(set) var curveNote = ""
    /// S12: the collapsed range groups of the Color Grading panel (panel state only; never an
    /// edit). Changed only by `Panels/ColorGradingPanel.swift`.
    var gradeCollapsed: Set<GradeRange> = []
    /// S15: the reason every row is disabled now (nil: none), kept so that the Effects rows' own
    /// availability can be re-applied when their values change.
    @ObservationIgnored private var effectRowsBlockedReason: String?
    private(set) var zoom = ZoomLevel.fit
    private(set) var diagnosticActive = false
    private(set) var exposureDisabledReason: String? = "Open a photo to adjust Exposure"
    private(set) var presentedQuality: RenderQuality?
    private(set) var fullResolutionUpdating = false
    /// "1 active / N selected" (document 02).
    var selectionStatus: String { library.selectionStatus }
    /// S22a: "Preview: Name — not applied" while a preset's hover preview is on the canvas; empty otherwise.
    private(set) var presetPreviewBanner = ""

    // MARK: Owned views and services

    @ObservationIgnored let canvas: DevelopCanvasView
    /// The Exposure row (S04). S09 adds one row per Basic tone field (`toneRows`).
    @ObservationIgnored let slider: SliderRowView
    @ObservationIgnored let toneRows: [ToneField: SliderRowView]
    /// S08: the Temperature and Tint rows.
    @ObservationIgnored let whiteBalanceRows: [WhiteBalanceField: SliderRowView]
    /// S13: the Detail panel's rows (four sharpening rows, six noise reduction rows).
    @ObservationIgnored let detailRows: [DevelopControl: SliderRowView]
    /// S14: the Presence rows (Texture, Clarity) and, since ADR-130, Dehaze (labelled "approximate —
    /// not matching Lightroom"); every one edits through the same gesture path.
    @ObservationIgnored let presenceRows: [DevelopControl: SliderRowView]
    /// ADR-130: the Dehaze row (one of ``presenceRows``).
    var dehazeRow: SliderRowView { presenceRows[.dehaze] ?? slider }
    /// S08: set by the composition root under the UI-test guard only: the picker's phase-2
    /// acceptance run may use the picker before `WhiteBalanceFeatures.pickerQualified` is set.
    @ObservationIgnored var whiteBalancePickerUnderTest = false
    /// S10: the two Presence rows and the 32 color mixer rows, by control (TargetedAdjustmentTool.swift
    /// has their configuration; the panels in Panels/ host them). S12: also the 14 color grading
    /// rows (their configuration is in Panels/ColorGradingPanel.swift). S15: also the eight Effects rows
    /// (vignette and grain; Panels/EffectsPanel.swift), which take the same generic row path.
    @ObservationIgnored let colorRows: [DevelopControl: SliderRowView]
    /// S11: the point curve editor, the three split handles under it and the four region rows of
    /// the parametric curve (Panels/ToneCurvePanel.swift hosts them).
    @ObservationIgnored let curveEditor: CurveEditorView
    @ObservationIgnored let curveSplitBar: CurveSplitBarView
    @ObservationIgnored let parametricRows: [ParametricField: SliderRowView]
    /// S16b: one row per Transform slider (Vertical … Y Offset), same gesture machinery as Basic.
    @ObservationIgnored let transformRows: [PerspectiveField: SliderRowView]
    /// S16b: the crop when the live Transform gesture began (its transient refit starts from it,
    /// exactly as the command's patch will start from the predicted head's crop).
    @ObservationIgnored private var transformGestureCrop: CropValues?
    /// S17b: the Lens Corrections rows (profile Distortion and Vignetting amounts, the Manual tab's
    /// Distortion, Vignetting and Midpoint), same gesture machinery as Basic.
    @ObservationIgnored let lensRows: [DevelopControl: SliderRowView]
    /// S17b: the crop when a live lens gesture began (Constrain on refits it from there).
    @ObservationIgnored private var lensGestureCrop: CropValues?
    /// S17b: the Lens Corrections panel's note (a refused command and its reason).
    var lensNote = ""
    /// S17d: the fringe color selector (Lens Corrections ▸ Manual ▸ Defringe) is waiting for a click
    /// on the canvas. Display state only: entering or leaving it is never an edit.
    private(set) var fringeSelectorActive = false
    /// S17d: the serial of the newest fringe sample asked for (a sample that arrives after the tool
    /// left, or after a newer click, is dropped).
    @ObservationIgnored private var fringeSampleSerial = 0
    /// S09: where the `J` preference lives (the app's defaults; set by the composition root).
    @ObservationIgnored var preferences: (any PreferenceStore)? {
        didSet { clipIndicatorsOn = preferences?.bool(forKey: Self.clipIndicatorsKey) ?? false }
    }
    static let clipIndicatorsKey = "DevelopShowClippingIndicators"
    @ObservationIgnored let filmstrip: FilmstripViewController
    @ObservationIgnored let edits: DurableEditController
    /// S16: the crop tool (session, overlay, Angle row). Views observe it directly.
    @ObservationIgnored let cropTool = CropToolController()
    /// S16: `R` in Library asked for the crop tool; it opens once the photo can be edited.
    @ObservationIgnored private var pendingCropEntry = false
    /// S20b: the History and Snapshots panels' state for the active photo.
    @ObservationIgnored let historyPanel: HistoryPanelModel
    /// S20d: before/after (`\`, Y, ⌥Y, ⇧Y) with its own Before pane viewer (S20 brief section 6.3).
    @ObservationIgnored let beforeAfter: BeforeAfterController
    /// S20d: who holds the render service's one full-resolution surface (Develop or the Library loupe).
    @ObservationIgnored let fullResolutionClaim = FullResolutionClaim()
    @ObservationIgnored let ledger: FrameLedger?
    @ObservationIgnored private let service: any DevelopRenderService
    @ObservationIgnored private var coordinator: DevelopRenderCoordinator!
    /// S09b (ADR-063 item 1): refine on settle. The tier of the fit frame on screen and whether a
    /// refinement is running decide the fit view's label.
    @ObservationIgnored private var refineRunner: FitRefineRunner!
    @ObservationIgnored private var onScreenTier = RenderTier.fast
    /// S08 review: the recipe operation the last permanent render failure named (`unsupportedOperation`
    /// with its operation id); the coverage line names it. Cleared with every other source state.
    @ObservationIgnored private var refusedOperation: String?
    /// ADR-091: the active photo's decode waits for memory ("Waiting for memory…"), the newest
    /// wait report applied, the memory failure the coverage line names, and the one re-open.
    @ObservationIgnored private var memoryWaiting = false
    @ObservationIgnored private var memoryWaitSequence: UInt64 = 0
    @ObservationIgnored private var memoryFailure: PhotoError?
    @ObservationIgnored private var memoryReopen = MemoryFailureReopen()
    /// The effective memory-pressure level last forwarded (the coordinator reports changes only;
    /// it starts at normal). A memory failure at normal arms no re-open (ADR-091 item 3).
    @ObservationIgnored private var pressureLevel = MemoryPressureLevel.normal
    @ObservationIgnored private var refining = false
    @ObservationIgnored private let library: LibraryController
    @ObservationIgnored private let sessions: CatalogSessionController
    @ObservationIgnored private let digester: any ContentDigester
    /// Called when the save state changes (toolbar text and accessibility value).
    @ObservationIgnored var onSaveStateChanged: ((SaveState) -> Void)?
    /// S05b: every edit event counts as activity (the automatic backup waits for 60 s idle).
    @ObservationIgnored var onEditActivity: (() -> Void)?
    /// S07: gestures, navigation and 100 % input hold background preview building (ADR-044 item 2).
    @ObservationIgnored var scheduler: WorkScheduler?
    /// S17a: the Lens Corrections panel's state (status only); follows the active photo.
    @ObservationIgnored var lensPanel: LensPanelModel?
    /// S17c: the active photo's automatic lateral-CA estimate (asked for on open; `Lens/AutoCAEstimateRunner.swift`).
    @ObservationIgnored private let autoCARunner = AutoCAEstimateRunner()
    /// S18b: the Profile row's state (the camera profile menu); follows the active photo.
    @ObservationIgnored var profilePanel: CameraProfilePanelModel?
    /// S20a: Copy / Paste / Sync / Reset / Auto Tone (each photo) and the develop-batch bar.
    @ObservationIgnored var syncSettings: SyncSettingsController?
    /// S22a: the Presets section of the left panel (set by the composition root).
    @ObservationIgnored var presetsPanel: PresetsPanelController?
    /// S23b: an imported photo's read-only Lightroom history and its inline notes (History panel).
    @ObservationIgnored var lightroomHistory: LightroomHistoryGroupModel?
    /// S07: `request→frame` signpost intervals of requests not yet presented (bounded).
    @ObservationIgnored private var requestIntervals: [UUID: OSSignpostIntervalState] = [:]

    // MARK: Render state

    @ObservationIgnored private var generation: Int64 = 0
    /// Increases on every photo open (generation also moves on zoom, pan and resize).
    @ObservationIgnored private var openSerial = 0
    @ObservationIgnored private var requestSequence: UInt64 = 0
    @ObservationIgnored private var record: DevelopSourceRecord? {
        didSet { hasSourceRecord = record != nil }
    }
    /// S20b: observed twin of `record != nil`, so the panels' "+" and "Create Snapshot from This
    /// Step…" enable once the photo's record has loaded (the record itself is not observed).
    private(set) var hasSourceRecord = false
    @ObservationIgnored private var handle: RawSourceHandle?
    // Observed: the selector and Auto Tone reasons read it through exactSurfaceReady/wantedConfigHash (lease 5).
    private var inspection: SourceInspection?
    @ObservationIgnored private var recipeHash: SHA256Digest?
    // Observed (not @ObservationIgnored): the selector's and Auto Tone's reasons read them through
    // `exactSurfaceReady`, and SwiftUI must re-evaluate those when the surface arrives (B1-A stage 2).
    private var fitReady = false
    /// S08: the decode configuration hash of the fit surface the last `fitReady` announced, and
    /// the provider overrides whose surface is being materialized (nil: none pending).
    private var fitConfigHash: SHA256Digest?
    @ObservationIgnored private var pendingOverrides: ProviderOverrides?
    @ObservationIgnored private var wantedConfigCache: (overrides: ProviderOverrides, base: SHA256Digest?, hash: SHA256Digest?)?
    @ObservationIgnored private var fullStatus: FullResolutionStatus?
    @ObservationIgnored private var center = NormalizedPoint.center
    @ObservationIgnored private var canvasPixels = (width: 1600, height: 1200)
    @ObservationIgnored private var display = DisplaySpace.sRGBFallback
    @ObservationIgnored private var catalogID: CatalogID?
    @ObservationIgnored private var onScreen: FrameIdentity? {
        didSet {
            let exact = onScreen.flatMap { $0.isExact ? $0.variantID : nil }
            if exact != exactFrameVariant { exactFrameVariant = exact }
        }
    }
    /// The observable mirror of `onScreen`'s exactness: the variant of the frame on screen when it is
    /// exact (no approximation, not a placeholder), else nil. `onScreen` changes with every frame and is
    /// not observed; the White Balance Selector and Auto Tone read this one, so their buttons follow an
    /// exact frame arriving or leaving. B1-A stage 2 (S08 RU-3): the selector stayed "unavailable" after
    /// the photo had loaded, because nothing its reason observed changed after the exact frame came.
    private(set) var exactFrameVariant: VariantID?
    @ObservationIgnored private var lastNormalFrame: PresentationFrame?
    @ObservationIgnored private var lastIssued: RenderRequest?
    @ObservationIgnored private var requestedRegion: PixelRect?
    /// Head recipe hashes whose disk previews were stored this session (a head with edits has
    /// its own hash, so each Saved head is stored once).
    @ObservationIgnored private var storedPreviews: Set<SHA256Digest> = []
    @ObservationIgnored private var renderedThisSession: Set<VariantID> = []
    @ObservationIgnored private var tracker = SliderGestureTracker()
    /// S08: the white balance when a gesture on a white balance row began (Escape, or a gesture
    /// that ends where it started, returns to exactly it).
    @ObservationIgnored private var gestureStartWhiteBalance: WhiteBalanceSetting?
    /// S13: the refinement of a 100 % frame's sharpening mask statistic, and whether the last
    /// one could be computed (false: the estimate stays on screen, labeled).
    @ObservationIgnored private var maskRefineTask: Task<Void, Never>?
    @ObservationIgnored private var maskRefinable = true
    /// S10: the Targeted Adjustment Tool (one drag is one gesture), and a mouse-down whose sample
    /// has not arrived yet.
    @ObservationIgnored private var targeted = TargetedAdjustmentTracker()
    @ObservationIgnored private var targetedPending: TargetedPending?
    @ObservationIgnored private var targetedSerial = 0
    /// S11: one gesture on a point curve (a drag, a run of keys, a typed value, a deletion or a
    /// reset), and the targeted tool's drag in the tone curve mode.
    @ObservationIgnored private var curveGesture = CurveGestureTracker()
    @ObservationIgnored private var curveTargeted = TargetedCurveTracker()
    /// S09: the request ID of the frame on screen (the histogram names the frame it belongs to).
    @ObservationIgnored private var onScreenRequestID: UUID?
    /// What the grid thumbnail on the canvas is, while one is (``CanvasFrameRule/Thumbnail``).
    @ObservationIgnored private var thumbnailKind: CanvasFrameRule.Thumbnail?
    @ObservationIgnored private var histogramThrottle = HistogramThrottle()
    /// The newest presented frame still waiting for its histogram, and whether one is computing.
    @ObservationIgnored private var histogramPending: RenderRequest?
    @ObservationIgnored private var histogramRunning = false
    /// S22a: the transient preset preview (head recipe plus the preset's supported settings). It is
    /// display state only: no command, checkpoint, history event or revision, and no disk preview.
    @ObservationIgnored private var presetPreview: PresetRecipeDelta?
    /// S22a: called when a preview ends for a reason of Develop's own (another photo, a gesture, …).
    @ObservationIgnored var onPresetPreviewEnded: (() -> Void)?
    /// The slider row last clicked, dragged or focused (ADR-085, Lightroom Classic's selected slider):
    /// `+`/`=` and `-` step it whichever view has keyboard focus. Exactly one row is selected at a
    /// time across the panels. It stays selected across photos, until Escape or another row is selected.
    @ObservationIgnored private(set) weak var selectedSlider: SliderRowView?
    @ObservationIgnored private var diagnostic = DiagnosticMachine()
    @ObservationIgnored private var isWorkspaceVisible = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var heartbeat: Timer?
    @ObservationIgnored private var heartbeatLast: TimeInterval = 0
    @ObservationIgnored private var heartbeatMaxGap: TimeInterval = 0
    @ObservationIgnored private var heartbeatStalls = 0
    @ObservationIgnored private var heartbeatWindowStart: TimeInterval = 0
    @ObservationIgnored private var spaceHeld = false
    @ObservationIgnored private var pointerMonitor: Any?

    init(
        service: any DevelopRenderService, device: any RenderDeviceProvider, library: LibraryController,
        sessions: CatalogSessionController, edits: DurableEditController,
        resolve: @escaping DevelopRenderCoordinator.Resolve, fileAccess: any ImportFileAccess,
        digester: any ContentDigester, ledger: FrameLedger?, experiments: LatencyExperiments = LatencyExperiments()
    ) {
        self.service = service
        self.library = library
        self.sessions = sessions
        self.digester = digester
        self.ledger = ledger
        self.edits = edits
        historyPanel = HistoryPanelModel(edits: edits)
        beforeAfter = BeforeAfterController(
            viewer: PhotoViewerController(kind: .before, service: service, device: device, resolve: resolve, fileAccess: fileAccess,
                                          digester: digester, ledger: ledger, fullClaim: nil),
            sessions: sessions, digester: digester, ledger: ledger
        )
        canvas = DevelopCanvasView(device: device.metalDevice, queue: device.commandQueue)
        slider = SliderRowView(configuration: .exposure)
        slider.enabledToolTip = "Drag, or click the row and press + or − (Shift for a larger step). Hold Option for highlight clipping. "
            + "Double-click the label or thumb to reset."
        toneRows = Dictionary(uniqueKeysWithValues: ToneField.displayOrder.map { ($0, SliderRowView(configuration: .tone($0))) })
        whiteBalanceRows = Dictionary(uniqueKeysWithValues: WhiteBalanceField.allCases.map { ($0, SliderRowView(configuration: .whiteBalance($0))) })
        detailRows = DetailRows.make()
        presenceRows = PresenceRows.make()
        colorRows = Dictionary(uniqueKeysWithValues: (DevelopControl.presenceRows + DevelopControl.mixerRows).map {
            ($0, SliderRowView(configuration: .color($0)))
        } + Self.gradeRowEntries() + DevelopControl.effectsRows.map { ($0, SliderRowView(configuration: .effect($0))) })
        curveEditor = CurveEditorView()
        curveSplitBar = CurveSplitBarView()
        parametricRows = Dictionary(uniqueKeysWithValues: ParametricField.regions.map { ($0, SliderRowView(configuration: .parametric($0))) })
        transformRows = Dictionary(uniqueKeysWithValues: PerspectiveField.displayOrder.map { ($0, SliderRowView(configuration: .transform($0))) })
        // S17d: the six Defringe rows live with the other Lens Corrections rows (the Manual tab); ADR-096: none
        // while Defringe is inert until R1 (`DevelopControl.shownDefringeRows`).
        lensRows = Dictionary(uniqueKeysWithValues: (DevelopControl.lensProfileRows + DevelopControl.lensManualRows + DevelopControl.shownDefringeRows).map {
            ($0, SliderRowView(configuration: .lens($0)))
        })
        // ADR-085: every Develop row is stepped with + and − while it is the selected row (the rows of
        // batch B1-B: presence, colour mixer, colour grading, effects and the parametric curve rows; of
        // batch B1-C: the Transform rows; of batch B1-H: the Lens Corrections rows; the crop tool gives its
        // own Angle row the same style).
        for row in [slider] + toneRows.values + whiteBalanceRows.values + detailRows.values + presenceRows.values
            + colorRows.values + parametricRows.values + transformRows.values + lensRows.values {
            row.keyStyle = .plusMinusWhenSelected
        }
        filmstrip = FilmstripViewController(library: library)
        coordinator = DevelopRenderCoordinator(
            service: service, resolve: resolve, fileAccess: fileAccess,
            deliver: { [weak self] event in self?.handle(event) },
            experiments: DevelopRenderExperiments(startPendingBeforeDelivery: experiments.startPendingBeforeDelivery)
        )
        refineRunner = FitRefineRunner(service: service, deliver: { [weak self] event in self?.handleRefine(event) })
        canvas.applyExperiments(drawOnArrival: experiments.drawOnArrival, twoDrawables: experiments.twoDrawables)
        canvas.controller = self
        cropTool.host = self
        // S20d: the Before pane's clicks and drags zoom and pan this view (linked panes).
        beforeAfter.develop = self
        beforeAfter.viewer.onClick = { [weak self] point, timestamp in self?.beforePaneClicked(atDevicePoint: point, timestamp: timestamp) }
        beforeAfter.viewer.onPan = { [weak self] dx, dy, timestamp in self?.canvasPanned(deviceDeltaX: dx, deltaY: dy, timestamp: timestamp) }
        beforeAfter.viewer.onPanEnded = { [weak self] in self?.canvasPanEnded() }
        cropTool.ledger = ledger
        slider.delegate = self
        for (field, row) in toneRows {
            row.delegate = self
            row.enabledToolTip = SliderRowConfiguration.toneToolTip(field)
            // A field with no method in this build is shown unavailable, with why (none today:
            // Highlights and Shadows are available since S09b).
            if let reason = field.unavailableReason { row.setUnavailable(reason: reason) }
        }
        for (field, row) in whiteBalanceRows {
            row.delegate = self
            row.enabledToolTip = SliderRowConfiguration.whiteBalanceToolTip(field)
        }
        for row in detailRows.values { row.delegate = self }
        for row in presenceRows.values { row.delegate = self }
        for row in colorRows.values {
            row.delegate = self
            row.enabledToolTip = SliderRowConfiguration.colorToolTip
        }
        for row in parametricRows.values {
            row.delegate = self
            row.enabledToolTip = SliderRowConfiguration.colorToolTip
        }
        curveEditor.delegate = self
        curveEditor.enabledToolTip = "Click the curve to add a point and drag it. Drag a point out of the box or press Delete to remove it; "
            + "double-click a point to put it back on the diagonal. Tab steps through the points; ↑/↓ move its output by 1 (Shift for 5); ←/→ change the photo."
        curveSplitBar.delegate = self
        curveSplitBar.enabledToolTip = "The three splits between Shadows, Darks, Lights and Highlights. Drag, or Tab to a handle and use ↑/↓ "
            + "(right/left; Shift for steps of 1; ←/→ change the photo). Double-click a handle to reset it."
        // S12: a hue row's tooltip says that it wraps.
        for control in DevelopControl.gradeRows {
            if let row = colorRows[control] { row.enabledToolTip = SliderRowConfiguration.gradeToolTip(control) }
        }
        for (field, row) in transformRows {
            row.delegate = self
            row.enabledToolTip = SliderRowConfiguration.transformToolTip(field)
        }
        for (control, row) in lensRows {
            row.delegate = self
            row.enabledToolTip = SliderRowConfiguration.lensToolTip(control)
        }
        setRowsDisabled(reason: exposureDisabledReason)
        showWhiteBalanceRows() // no photo yet: "—", never a number that belongs to no photo
        edits.onEvent = { [weak self] event in
            self?.recordEditEvent(event)
            self?.followQueuedPreset(event)
            self?.onEditActivity?()
        }
        edits.onNothingToChange = { NSSound.beep() }
        observeSaveState()
        if let ledger {
            historyPanel.onLoaded = { [weak self] rows, seconds, firstPage in
                guard let self else { return }
                ledger.record("historyPanelLoaded", [
                    "variant": self.historyPanel.variantID?.description ?? "none", "rows": rows, "totalRows": self.historyPanel.rows.count,
                    "readMs": seconds * 1000, "firstPage": firstPage, "generation": self.historyPanel.generation ?? -1,
                    "head": self.historyPanel.head?.description ?? "none", "more": self.historyPanel.hasMore,
                ])
            }
            canvas.onPresented = { identity, requestID, input, presented in
                var fields: [String: any Sendable] = [
                    "variant": identity.variantID.description, "gen": identity.generation,
                    "quality": identity.quality.description, "diag": identity.diagnostic.description,
                    "recipe8": identity.recipeHash.map { String($0.hex.prefix(8)) } ?? "none",
                    "request": requestID.uuidString, "presentedTs": presented,
                ]
                // presentedTime 0: Metal skipped the drawable (never on screen), so it has no latency.
                if let input { fields["inputTs"] = input; if presented > 0 { fields["latencyMs"] = (presented - input) * 1000 } }
                ledger.record("presented", fields)
            }
            startHeartbeat()
            startPointerProbe()
        }
        installObservers()
    }

    // MARK: Library links

    func libraryOrderApplied(_ order: DisplayedOrder) {
        filmstrip.apply(order)
    }

    func librarySelectionChanged() {
        filmstrip.selectionChanged()
        if let ledger, isWorkspaceVisible {
            // After layout: which items exist, and whether the active one is among them.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                ledger.record("filmstrip", self.filmstrip.visibleSummary())
            }
        }
    }

    func libraryDescriptorsArrived(_ ids: Set<VariantID>) {
        filmstrip.descriptorsArrived(ids)
        if let active = activeVariant, ids.contains(active), let name = library.descriptor(active)?.displayName {
            fileName = name
        }
    }

    // MARK: Workspace, catalog, app focus

    func workspaceDidChange(to workspace: Workspace) {
        let visible = workspace == .develop
        guard visible != isWorkspaceVisible else { return }
        isWorkspaceVisible = visible
        // S20d: the Before pane renders only while Develop is visible.
        beforeAfter.developVisibilityChanged(visible)
        if !visible {
            endPresetPreview(reason: "workspace")
            pendingCropEntry = false
            cropTool.endForHost(commit: true, source: "workspaceChanged")
            endRowInteractions()
            endGesture(commit: true)
            applyDiagnostic(.workspaceChanged)
            exitWhiteBalancePicker(reason: "workspace")
            exitFringeSelector(reason: "workspace")
            // Rendered previews written this session replace camera previews in the grid.
            if !renderedThisSession.isEmpty {
                library.thumbnails.invalidate(renderedThisSession)
                library.grid.refreshThumbnails(renderedThisSession)
                renderedThisSession = []
            }
            Task { await coordinator.setPaused(.gesture, false) }
        } else if activeVariant != library.selection.active {
            activeVariantChanged(library.selection.active)
        } else {
            // S20d: the Library loupe may have pinned its own photos and used (or released) the one
            // full-resolution surface while Develop was hidden: pin again, and at 100 % materialize
            // this photo's surface again before any 100 % frame (the request below is fit-quality).
            Task { await coordinator.reassertPins() }
            if zoom == .actualPixels, !fullResolutionClaim.isHeld(by: .develop) {
                fullStatus = nil
                enterFullResolution()
            }
            requestRender(timestamp: nil)
            beginPendingCropEntryIfPossible()
        }
    }

    /// The catalog closed or changed (pending edits were saved or deliberately dropped first).
    func catalogDidChange(_ summary: CatalogSummary?) {
        catalogID = summary?.catalogID
        pendingCropEntry = false
        cropTool.endForHost(commit: false, source: "catalogChanged")
        endPresetPreview(reason: "catalog")
        endGesture(commit: false)
        exitWhiteBalancePicker(reason: "catalog")
        exitFringeSelector(reason: "catalog")
        storedPreviews = []
        renderedThisSession = []
        filmstrip.resetBadges()
        beforeAfter.catalogDidChange()
        fullResolutionClaim.release(.develop)
        Task { await coordinator.reset() }
        resetActive(to: nil)
    }

    /// Ends any active gesture **with commit** (⌘Z, quit, catalog close: document 02).
    func endInteractionWithCommit() {
        // S16: an open crop session is committed (one step) and the tool closes.
        cropTool.endForHost(commit: true, source: "interactionEnd")
        endRowInteractions()
        endGesture(commit: true)
    }

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endPresetPreview(reason: "appResigned")
                self?.endRowInteractions()
                self?.endGesture(commit: true)
                self?.applyDiagnostic(.appResigned)
            }
        })
        observers.append(center.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDisplaySpace() }
        })
        observers.append(center.addObserver(forName: NSWindow.didChangeScreenProfileNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDisplaySpace() }
        })
        // S07: memory pressure arrives from the central `MemoryPressureCoordinator` (one source,
        // the composition root forwards it here: `memoryPressureChanged`).
    }

    /// The effective memory-pressure level changed (OS, soft footprint or, in UI-test launches, a
    /// labeled simulation): the S04 effects, unchanged (prefetch pause, neighbor leases, eviction).
    func memoryPressureChanged(_ level: MemoryPressureLevel, simulated: Bool) {
        ledger?.record("memoryPressureEffective", ["level": level.rawValue, "simulated": simulated])
        pressureLevel = level
        Task { await coordinator.memoryPressure(level) }
        // ADR-091 item 3: a photo that failed for memory is re-opened once, back at normal.
        if sourceState == .failed(.resourceUnavailable), memoryFailure != nil,
           memoryReopen.pressureChanged(level, active: activeVariant) {
            reopenAfterMemory()
        }
    }

    /// Lane I (S07 metrics).
    var renderGauge: RenderPipelineGauge { coordinator.gauge }

    /// The window's screen color space (SDR). A change invalidates display frames only.
    func updateDisplaySpace() {
        guard let space = canvas.window?.screen?.colorSpace?.cgColorSpace ?? canvas.window?.colorSpace?.cgColorSpace else { return }
        let icc = space.copyICCData() as Data?
        let identifier: String
        if let name = space.name as String? {
            identifier = name
        } else if let icc {
            identifier = "icc-" + String(digester.sha256(of: icc).hex.prefix(16))
        } else {
            identifier = "unknown"
        }
        guard identifier != display.identifier else { return }
        display = DisplaySpace(identifier: identifier, iccData: icc)
        canvas.setDisplayColorSpace(space)
        if let ledger, let icc {
            ledger.writeAttachment(named: "display-\(identifier.replacingOccurrences(of: "/", with: "_")).icc", data: icc)
            ledger.record("display", ["id": identifier])
        }
        generation += 1
        requestRender(timestamp: nil)
    }

    // MARK: Active photo

    func activeVariantChanged(_ id: VariantID?) {
        guard id != activeVariant || record == nil else { return }
        let timestamp = NSApp.currentEvent?.timestamp
        endPresetPreview(reason: "photoChanged")
        cropTool.endForHost(commit: true, source: "photoChanged")
        endRowInteractions()
        endGesture(commit: true)
        applyDiagnostic(.photoChanged)
        exitWhiteBalancePicker(reason: "photo")
        exitFringeSelector(reason: "photo")
        resetActive(to: id)
        guard let id else { return }
        scheduler?.noteInteraction(.navigation)
        openSerial += 1
        let serial = openSerial
        ledger?.record("open", ["variant": id.description, "gen": generation, "inputTs": timestamp ?? -1])
        Task { [weak self] in
            // Launch recovery first: the recovered head is what Develop shows (ADR-040 item 2).
            await self?.edits.waitUntilReady()
            guard let self, let query = await self.sessions.currentStore?.developQuery else { return }
            let record = try? await query.developSource(for: id)
            guard self.openSerial == serial, self.activeVariant == id else { return }
            guard let record else {
                self.setSourceState(.missing)
                return
            }
            self.record = record
            self.lensPanel?.update(variant: id, record: record, inspection: self.inspection, state: self.sourceState)
            self.edits.prepare(record)
            // The predicted head (a pending edit of this photo, if any) is what the sliders show.
            self.show(self.edits.predictedRecipe(for: id) ?? record.recipe)
            self.refreshSliderAvailability()
            self.recipeHash = self.transientHash(record: record)
            // S16: photos differ in their shown frame (crop, turns), so the 100 % viewport is placed again.
            self.updateViewport()
            await self.coordinator.open(record, context: DevelopOpenContext(
                generation: self.generation, values: self.renderValues, view: self.currentView(), display: self.display,
                catalogID: self.catalogID, inputTimestamp: timestamp
            ))
            self.beginPendingCropEntryIfPossible()
            var neighbors: [DevelopSourceRecord] = []
            for neighbor in PrefetchPolicy.neighbors(of: id, in: self.library.displayed) {
                if let found = try? await query.developSource(for: neighbor) { neighbors.append(found) }
            }
            guard self.openSerial == serial else { return }
            await self.coordinator.setNeighbors(neighbors)
        }
    }

    private func resetActive(to id: VariantID?) {
        cancelRefine()
        autoCARunner.cancel()
        if zoom == .actualPixels { Task { await coordinator.leaveFullResolution() } }
        generation += 1
        activeVariant = id
        historyPanel.setActive(id)
        beforeAfter.activeChanged(id)
        record = nil
        handle = nil
        inspection = nil
        recipeHash = nil
        fitReady = false
        memoryWaiting = false
        memoryFailure = nil
        memoryReopen.userOpened(id)
        fitConfigHash = nil
        pendingOverrides = nil
        wantedConfigCache = nil
        providerUpdating = false
        asShotWhiteBalance = nil
        whiteBalanceNote = ""
        whiteBalanceDisabledReason = id == nil ? "Open a photo to adjust white balance" : DevelopStatusText.whiteBalanceInspecting
        noiseReductionStates = Self.noiseStates(hasPhoto: id != nil, inspection: nil)
        decoderUpgrade = nil
        decoderNote = ""
        maskRefineTask?.cancel()
        maskRefinable = true
        fullStatus = nil
        fullResolutionUpdating = false
        requestedRegion = nil
        lastNormalFrame = nil
        show(id.flatMap { edits.predictedRecipe(for: $0) })
        histogramPending = nil
        histogram = nil
        histogramFrame = "none"
        onScreenRequestID = nil
        toneNote = ""
        colorNote = ""
        curveNote = ""
        // S20c: a virtual copy shows its name with the file's ("IMG_0001.CR3 · Copy 1").
        fileName = id.flatMap { library.descriptor($0)?.displayName } ?? ""
        coverageDetails = []
        geometryNote = ""
        lensPanel?.update(variant: id, record: nil, inspection: nil, state: .loading)
        if id == nil {
            pendingCropEntry = false
            onScreen = nil
            presentedQuality = nil
            canvas.show(nil)
            canvas.showThumbnail(nil, of: nil)
            setSourceState(.loading)
            exposureDisabledReason = "Open a photo to adjust Exposure"
            setRowsDisabled(reason: exposureDisabledReason)
            previewLabel = ""
        } else {
            // ADR-115 review E/F finding 6: another photo's frame leaves the canvas at once (the name
            // and the flag/rating/label target are already this photo's). Orchestrator 2026-11-02: this
            // photo's own grid thumbnail shows instead, labeled "Loading…", until its placeholder or
            // render replaces it; the canvas is empty only when it has none in memory.
            clearStaleFrame(state: nil)
            showOwnThumbnail()
            setSourceState(.loading)
        }
        updateCanvasAccessibility()
    }

    /// Empties the canvas when its frame must not stay for the active photo in `state` (nil: the
    /// photo was just given) — ``CanvasFrameRule``.
    private func clearStaleFrame(state: DevelopSourceState?) {
        // The thumbnail follows the same rule as a frame: never another photo's; none for an original
        // that changed or went away.
        if CanvasFrameRule.mustClear(onScreen: canvas.thumbnailVariant, active: activeVariant, state: state) {
            canvas.showThumbnail(nil, of: nil)
            thumbnailKind = nil
        }
        guard CanvasFrameRule.mustClear(onScreen: onScreen?.variantID, active: activeVariant, state: state) else { return }
        onScreen = nil
        onScreenRequestID = nil
        presentedQuality = nil
        canvas.show(nil)
    }

    /// Shows the active photo's grid thumbnail when the Library holds one in memory and no frame of the
    /// photo is on screen (``CanvasFrameRule/onPhotoChange(onScreen:active:thumbnail:)``).
    private func showOwnThumbnail() {
        let (image, kind) = activeVariant.map { Self.thumbnail(library.thumbnails.cachedOutcome($0)) } ?? (nil, nil)
        let change = CanvasFrameRule.onPhotoChange(onScreen: onScreen?.variantID, active: activeVariant, thumbnail: kind)
        if change == .showThumbnail, let image {
            canvas.showThumbnail(image, of: activeVariant)
            thumbnailKind = kind
        } else {
            canvas.showThumbnail(nil, of: nil)
            thumbnailKind = nil
        }
        ledger?.record("canvasPhotoChange", ["variant": activeVariant?.description ?? "none", "shows": "\(change)",
                                             "thumbnail": kind.map { "\($0)" } ?? "none"])
    }

    /// The image and kind of a cached grid thumbnail (nil: none in memory).
    static func thumbnail(_ outcome: ThumbnailLoader.Outcome?) -> (CGImage?, CanvasFrameRule.Thumbnail?) {
        switch outcome {
        case .rendered(let image)?: (image, .rendered)
        case .image(let image)?, .approximated(let image)?, .filePreview(let image)?: (image, .cameraOrFile)
        default: (nil, nil)
        }
    }

    /// S19d-1: the open photo is a rendered (JPEG/HEIC/TIFF/PNG) file: its recipe names the
    /// rendered provider, or (before the record is read) the provider that inspected it.
    private var isRenderedSource: Bool {
        record?.recipe?.providerConfig.isRendered == true || inspection?.inspection.isRenderedSource == true
    }

    /// The decoder a first edit pins: the one that resolved for the presented photo (D4-2).
    private var currentPin: DecoderPin? {
        // S23c: an edit on a Lightroom Smart Preview proxy pins nothing (the proxy's decoder is not
        // the original's); the first edit after the relink pins (S23 brief section 8, S05 rule).
        if isLightroomProxy { return nil }
        return inspection?.config.map { DecoderPin(providerID: $0.providerID, decoderVersion: $0.decoderVersion) }
    }

    /// S23c: the open photo renders its kept Lightroom Smart Preview (the original is offline).
    private var isLightroomProxy: Bool { record?.lightroomOffline?.hasProxy == true }

    /// The reference every Develop gesture submits: the resolved pin, or (S23c, B1-J INDEX item
    /// 117, C3) a gesture explicitly marked as made on a Lightroom Smart Preview proxy, which the
    /// durable path accepts unpinned; before, the proxy's unmarked `pin: nil` was refused as
    /// `decoderUnresolved` and every edit snapped back.
    private func editReference(_ gestureID: GestureID, kind: EditGestureKind) -> GestureReference {
        Self.editReference(gestureID, kind: kind, pin: currentPin, lightroomProxy: isLightroomProxy)
    }

    static func editReference(_ gestureID: GestureID, kind: EditGestureKind, pin: DecoderPin?, lightroomProxy: Bool) -> GestureReference {
        lightroomProxy ? .unpinnedLightroomProxy(gestureID: gestureID, kind: kind) : GestureReference(gestureID: gestureID, kind: kind, pin: pin)
    }

    /// S23c (B1-J INDEX item 117, C3): why the open photo's last edit was refused (nothing was
    /// saved), shown beside the save state until an edit is accepted; never a silent snap-back.
    var editRefusalNote: String? {
        guard let refusal = edits.lastEditRefusal, refusal.variantID == activeVariant else { return nil }
        return refusal.message
    }

    /// S23c: the composition root hands Develop the resolver of kept Smart Previews (artifacts).
    func setLightroomProxyResolver(_ resolve: @escaping DevelopRenderCoordinator.ProxyResolve) {
        // Follow-up round 2 (app item 3): the Before pane renders the same proxy (not "offline").
        beforeAfter.viewer.setLightroomProxyResolver(resolve)
        guard let coordinator = self.coordinator else { return }
        Task { await coordinator.setProxyResolver(resolve) }
    }

    /// S23c: originals were relinked. An open offline photo that is online now opens again from its
    /// original (a merged one leaves the catalog; the Library moves the selection).
    func lightroomRelinked(_ merged: [VariantID: VariantID]) {
        guard let active = activeVariant, merged[active] == nil, record?.lightroomOffline != nil else { return }
        record = nil
        activeVariantChanged(active)
    }

    /// SHA-256 of the transient recipe's exact bytes, built exactly as the commit of a gesture
    /// ending now would build it (S05 brief 2.7), so a frame rendered during the drag is already
    /// keyed for the Saved head. At the head's own value it is the head recipe's hash.
    /// S09: the transient recipe carries every shown value (Exposure and Basic tone). A gesture
    /// changes one of them against the predicted head, so this is exactly the recipe its
    /// `setExposure`/`setTone` patch (or Auto Tone's) will write.
    private func transientHash(record: DevelopSourceRecord) -> SHA256Digest? {
        guard let base = edits.predictedRecipe(for: record.variantID) ?? record.recipe else { return nil }
        // S16: in the crop tool the canvas shows the tool view (the whole straightened frame), so
        // its frames are keyed by that view's recipe, never by the recipe a commit will write.
        let recipe = DurableEditController.edited(base, values: renderValues, pin: currentPin, autoCA: edits.autoCAEstimate(for: record.variantID))
        guard let bytes = try? recipe.encoded() else { return nil }
        return digester.sha256(of: bytes)
    }

    // MARK: Slider rows (S09: Exposure plus the five Basic tone rows)

    /// The rows that can be edited (every Basic row since S09b).
    private var editableRows: [(control: DevelopControl, row: SliderRowView)] {
        var rows: [(control: DevelopControl, row: SliderRowView)] = DevelopControl.basicPanel.filter(\.isAvailable).map { ($0, row(for: $0)) }
        // S10: the Presence rows and the color mixer rows.
        for entry in colorRows { rows.append((control: entry.key, row: entry.value)) }
        // S11: the four region rows of the parametric curve.
        for entry in parametricRows { rows.append((control: .parametric(entry.key), row: entry.value)) }
        // S16b: the Transform rows.
        for control in DevelopControl.transformPanel where control.isAvailable { rows.append((control: control, row: row(for: control))) }
        // S17b: the Lens Corrections rows.
        for control in DevelopControl.lensProfileRows + DevelopControl.lensManualRows { rows.append((control: control, row: row(for: control))) }
        // S17d: the Defringe rows (ADR-096: none while Defringe is inert).
        for control in DevelopControl.shownDefringeRows { rows.append((control: control, row: row(for: control))) }
        return rows
    }

    func row(for control: DevelopControl) -> SliderRowView {
        switch control {
        case .exposure: slider
        case .tone(let field): toneRows[field] ?? slider
        case .whiteBalance(let field): whiteBalanceRows[field] ?? slider
        case .sharpen, .noiseReduction: detailRows[control] ?? slider
        case .detailBand, .dehaze: presenceRows[control] ?? slider
        case .presence, .mixer, .grade, .vignette, .grain: colorRows[control] ?? slider
        // S11: a region value has a row; a split is a handle of the split bar (no row).
        case .parametric(let field): parametricRows[field] ?? slider
        case .perspective(let field): transformRows[field] ?? slider
        case .lensScale, .lensManual, .defringe: lensRows[control] ?? slider
        }
    }

    private func control(for row: SliderRowView) -> DevelopControl {
        if let field = toneRows.first(where: { $0.value === row })?.key { return .tone(field) }
        if let field = whiteBalanceRows.first(where: { $0.value === row })?.key { return .whiteBalance(field) }
        if let control = detailRows.first(where: { $0.value === row })?.key { return control }
        if let control = presenceRows.first(where: { $0.value === row })?.key { return control }
        if let control = colorRows.first(where: { $0.value === row })?.key { return control }
        if let field = parametricRows.first(where: { $0.value === row })?.key { return .parametric(field) }
        if let field = transformRows.first(where: { $0.value === row })?.key { return .perspective(field) }
        if let control = lensRows.first(where: { $0.value === row })?.key { return control }
        return .exposure
    }

    /// Every slider row of the Develop panels (Exposure, tone, white balance, detail, presence, Dehaze;
    /// S10/S12/S15: the colour, grading and effects rows; S11: the parametric curve rows; S16b: the
    /// Transform rows; S17b: the Lens Corrections rows; S16: the crop tool's Angle row).
    var allSliderRows: [SliderRowView] {
        [slider] + toneRows.values + whiteBalanceRows.values + detailRows.values + presenceRows.values
            + colorRows.values + parametricRows.values + transformRows.values + lensRows.values + [cropTool.angleRow]
    }

    /// S11: true for the curve editor, the split bar or one of their subviews.
    func isCurveControl(_ responder: NSResponder?) -> Bool {
        curveSelection(for: responder) != nil
    }

    /// nil when `responder` is not the curve editor or the split bar (or a subview of one); otherwise
    /// whether a curve point (or a split) is selected there, and so drawn as selected.
    func curveSelection(for responder: NSResponder?) -> Bool? {
        guard let view = responder as? NSView else { return nil }
        if view === curveEditor || view.isDescendant(of: curveEditor) { return curveEditor.selectedIndex != nil }
        if view === curveSplitBar || view.isDescendant(of: curveSplitBar) { return curveSplitBar.selectedIndex != nil }
        return nil
    }

    /// ADR-085.6 as amended by ADR-098 results item 5 (Lightroom Classic): the tone-curve editor and the
    /// split bar keep ↑/↓ (they nudge the selected point's Output by 1, or move the split) and Escape (it
    /// clears that selection) ONLY while they have keyboard focus and a point or split is selected.
    /// ←/→ are never theirs: they change the photo even with a point selected. With nothing selected —
    /// also after a click in the curve area that selected nothing, and after Escape — ↑/↓ are not theirs
    /// either. The rule is ``CurveKeyRule/controlKeepsKey(keyCode:hasSelection:)``.
    nonisolated static func curveControlKeepsKey(keyCode: UInt16, hasSelection: Bool) -> Bool {
        CurveKeyRule.controlKeepsKey(keyCode: keyCode, hasSelection: hasSelection)
    }

    /// A Develop tool that uses `[` and `]` as its own size keys while it is active (Lightroom's meaning there).
    enum BracketKeyTool: String, Sendable, Hashable, CaseIterable {
        /// A mask brush (B2 masks).
        case maskBrush
        /// The spot / Remove, Heal and Clone tool (B2 retouch).
        case spot
    }

    /// The tools that currently own `[`/`]` (ADR-115 review M-2). A tool claims the keys when it becomes active and
    /// releases them when it ends: ``setOwnsBracketKeys(_:tool:)``. No such tool exists on B1, so the set stays empty
    /// there; the B2 retouch and mask tools call the setter when they land.
    private(set) var bracketKeyTools: Set<BracketKeyTool> = []

    /// True while a Develop tool uses `[` and `]` as its own size keys (the brush and the spot tool,
    /// Lightroom's meaning there). Then `]`/`[` do not change the rating (keymap pass, ADR-090.3); the key
    /// router asks this on every key press in Develop (`WorkspaceKeyRouter.metadataAction`).
    var toolOwnsBracketKeys: Bool { !bracketKeyTools.isEmpty }

    /// Claims (`owns: true`) or releases the bracket keys for `tool`. Idempotent; each tool releases only its own claim.
    func setOwnsBracketKeys(_ owns: Bool, tool: BracketKeyTool) {
        if owns { bracketKeyTools.insert(tool) } else { bracketKeyTools.remove(tool) }
    }

    /// True for a Develop slider row, the curve editor, the split bar or one of their subviews.
    func isSliderRow(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return false }
        return allSliderRows.contains { view === $0 || view.isDescendant(of: $0) } || isCurveControl(responder)
    }

    private func value(of control: DevelopControl) -> Int {
        switch control {
        case .exposure: exposure.hundredths
        case .tone(let field): tone[field]
        case .whiteBalance(let field): asShotWhiteBalance.map { whiteBalance.shown(field, asShot: $0) } ?? 0
        case .sharpen(let field): sharpen[field]
        case .noiseReduction(let field): noiseReduction[field]
        case .detailBand(let field): detailBand[field]
        case .dehaze: values.dehaze.amount
        case .presence, .mixer, .parametric, .grade, .vignette, .grain: control.value(in: values)
        case .perspective(let field): values.perspective[field]
        case .lensScale, .lensManual, .defringe: control.value(in: values)
        }
    }

    /// Shows a recipe's values on every row (nil: the defaults). Never emits a change.
    private func show(_ recipe: DevelopRecipe?) {
        values = recipe?.values ?? .identity
        // S17b: the lens status follows the photo's own edit (undo, redo, paste, a lens command).
        lensPanel?.valuesChanged(values)
        // S17c: Remove Chromatic Aberration on with nothing stored: the estimate is asked for.
        startAutoCAIfNeeded()
        // S18b: the Profile row follows the photo's own edit too, and so does the coverage line: an undo, a redo,
        // a paste, a snapshot or a Reset may change the look, and the line never names a profile the photo no
        // longer has (nor "Apple native color" for a photo that has a look again).
        let profileBefore = profilePanel?.resolution
        profilePanel?.valuesChanged(values)
        if profilePanel?.resolution != profileBefore {
            // Batch B1-J: with the refused operation the render named (B1-A's coverage line), as the other call does.
            updateCoverageText()
        }
        slider.setValue(exposure.hundredths)
        for (field, row) in toneRows { row.setValue(tone[field]) }
        showWhiteBalanceRows()
        for (control, row) in detailRows { row.setValue(value(of: control)) }
        for (control, row) in presenceRows { row.setValue(value(of: control)) }
        showColorRows()
        showCurveControls()
        for (field, row) in transformRows { row.setValue(values.perspective[field]) }
        for (control, row) in lensRows { row.setValue(control.value(in: values)) }
    }

    /// S08: the white balance rows show the explicit numbers, or the As-Shot read-back rounded
    /// (WB-F2); their default marker is the As-Shot value. No value is shown while there is none.
    private func showWhiteBalanceRows() {
        for (field, row) in whiteBalanceRows {
            if let asShot = asShotWhiteBalance {
                row.defaultValueOverride = asShot.display(field)
                row.setValueShown(true)
                row.setValue(whiteBalance.shown(field, asShot: asShot))
            } else {
                row.defaultValueOverride = nil
                row.setValueShown(false)
            }
        }
    }

    private func endRowInteractions() {
        slider.endInteraction(commit: true)
        for row in toneRows.values { row.endInteraction(commit: true) }
        for row in whiteBalanceRows.values { row.endInteraction(commit: true) }
        for row in detailRows.values { row.endInteraction(commit: true) }
        for row in presenceRows.values { row.endInteraction(commit: true) }
        for row in colorRows.values { row.endInteraction(commit: true) }
        // S11: the parametric rows, the curve editor and the split bar.
        for row in parametricRows.values { row.endInteraction(commit: true) }
        curveEditor.endInteraction(commit: true)
        curveSplitBar.endInteraction(commit: true)
        for row in transformRows.values { row.endInteraction(commit: true) }
        for row in lensRows.values { row.endInteraction(commit: true) }
    }

    /// Disables every editable row with the reason worded for that row ("Exposure is
    /// unavailable: …" becomes "Contrast is unavailable: …"), or enables them (nil). S08: a
    /// white balance row is also disabled by the provider's own answer for the photo; S13: so is
    /// a noise reduction row (INT-2: for a rendered JPEG/HEIC/TIFF/PNG file both say "Not available
    /// for JPEG/HEIC/TIFF/PNG files"; they are never enabled-but-refused).
    private func setRowsDisabled(reason: String?) {
        for (control, row) in editableRows {
            // S15: an Effects row that does not apply to the shown values (Highlights at Amount ≥ 0;
            // grain Size and Roughness at Amount 0) stays disabled with its own reason.
            row.setDisabled(reason: reason?.replacingOccurrences(of: "Exposure", with: control.label)
                ?? control.effectInactiveReason(in: values))
        }
        for (field, row) in whiteBalanceRows {
            row.setDisabled(reason: reason?.replacingOccurrences(of: "Exposure", with: field.label) ?? whiteBalanceDisabledReason)
        }
        // S13: the sharpening rows follow the photo's state; a noise reduction row is also disabled
        // by the provider's own answer for the photo (then it shows "—": no value it could apply).
        for (control, row) in detailRows {
            let general = reason?.replacingOccurrences(of: "Exposure", with: control.label)
            guard case .noiseReduction(let field) = control else {
                row.setDisabled(reason: general)
                continue
            }
            let state = noiseReductionStates[field] ?? .enabled
            if case .disabledForPhoto(let photoReason) = state {
                row.setValueShown(false)
                row.setDisabled(reason: photoReason)
            } else {
                row.setValueShown(true)
                row.setDisabled(reason: general)
            }
        }
        // S14: Texture and Clarity (and, since ADR-130, Dehaze) follow the photo's state like the sharpening rows.
        for (control, row) in presenceRows {
            row.setDisabled(reason: reason?.replacingOccurrences(of: "Exposure", with: control.label))
        }
        // S11: the curve editor and the split bar follow the same reason.
        setCurveControlsDisabled(reason: reason)
        effectRowsBlockedReason = reason
    }

    /// S15: re-applies the Effects rows' own availability after their values changed (a gesture
    /// on Amount, undo, another photo). A row under the live gesture is never disabled.
    private func refreshEffectRowAvailability() {
        for control in DevelopControl.effectsRows where tracker.active?.control != control {
            let general = effectRowsBlockedReason?.replacingOccurrences(of: "Exposure", with: control.label)
            row(for: control).setDisabled(reason: general ?? control.effectInactiveReason(in: values))
        }
    }

    // MARK: Noise reduction availability (S13)

    /// Pure (no controller state): nonisolated, so the stored property's initial value does not
    /// depend on main-actor default-value isolation under `@Observable`.
    /// `renderingDecoder`: the decoder that renders the photo (the recipe's pin; nil when unpinned).
    nonisolated static func noiseStates(hasPhoto: Bool, inspection: RawInspection?, renderingDecoder: String? = nil)
        -> [NoiseReductionField: NoiseReductionRowState] {
        Dictionary(uniqueKeysWithValues: NoiseReductionField.allCases.map {
            ($0, NoiseReductionRowState.resolve($0, hasPhoto: hasPhoto, inspection: inspection, renderingDecoder: renderingDecoder))
        })
    }

    /// S13: derives each noise reduction row's state from the inspection (the provider's control
    /// inventory and, for Luminance, the decoder that renders the photo: the recipe's pinned
    /// decoder, else the one resolved for the file; ADR-060 item 2, orchestrator ruling 2026-10-02).
    private func refreshNoiseReductionAvailability() {
        let renderingDecoder = inspection?.inspection.renderingDecoder(for: record?.recipe?.providerConfig)
        noiseReductionStates = Self.noiseStates(hasPhoto: activeVariant != nil, inspection: inspection?.inspection,
                                                renderingDecoder: renderingDecoder)
        // S23c (docs/20): provider-stage noise reduction needs the original, never the proxy.
        if isLightroomProxy {
            for field in NoiseReductionField.allCases { noiseReductionStates[field] = .disabledForPhoto(reason: DevelopLightroomOffline.unavailableOnProxy) }
        }
        ledger?.record("noiseReductionAvailability", [
            "variant": activeVariant?.description ?? "none", "decoder": renderingDecoder ?? "",
            "luminance": noiseReductionStates[.luminance]?.reason ?? "enabled", "color": noiseReductionStates[.color]?.reason ?? "enabled",
            "contrast": noiseReductionStates[.luminanceContrast]?.reason ?? "enabled",
        ])
    }

    /// The note under the Noise Reduction rows: what they are, plus why a row is unavailable for
    /// this photo (Luminance with a decoder other than 8; every row on a file without the controls).
    var noiseReductionNoteText: String {
        var text = DetailStatusText.noiseReductionNote
        if activeVariant != nil, inspection != nil {
            let reasons = [NoiseReductionField.color, .luminance].compactMap { field -> String? in
                if case .disabledForPhoto(let reason) = noiseReductionStates[field] ?? .enabled { return reason }
                return nil
            }
            if let reason = reasons.first { text += " " + reason + "." }
        }
        return text
    }

    /// S08: derives the As-Shot values and the white balance availability from the inspection
    /// (the provider's control inventory decides: `RawInspection.whiteBalanceSupport`).
    private func refreshWhiteBalanceAvailability() {
        guard activeVariant != nil else {
            asShotWhiteBalance = nil
            whiteBalanceDisabledReason = "Open a photo to adjust white balance"
            return showWhiteBalanceRows()
        }
        guard let raw = inspection?.inspection else {
            asShotWhiteBalance = nil
            whiteBalanceDisabledReason = DevelopStatusText.whiteBalanceInspecting
            return showWhiteBalanceRows()
        }
        asShotWhiteBalance = AsShotWhiteBalance(inspection: raw)
        whiteBalanceDisabledReason = asShotWhiteBalance == nil ? (raw.whiteBalanceSupport.reason ?? WhiteBalanceSupport.notRawReason) : nil
        if whiteBalanceDisabledReason != nil { exitWhiteBalancePicker(reason: "unavailable") }
        // INT-2: the uitest ledger records the provider's answer (real-use RU-2 reads it for a JPEG).
        ledger?.record("whiteBalanceAvailability", [
            "variant": activeVariant?.description ?? "none", "provider": raw.providerID, "reason": whiteBalanceDisabledReason ?? "enabled",
        ])
        showWhiteBalanceRows()
    }

    // MARK: Events from the coordinator

    func handle(_ event: DevelopEvent) {
        let signpost = AppSignposts.main.beginInterval("developEvent")
        defer { AppSignposts.main.endInterval("developEvent", signpost) }
        switch event {
        case let .sourceState(variant, eventGeneration, state, inspection, handle):
            guard variant == activeVariant, eventGeneration <= generation else { return }
            if let inspection { self.inspection = inspection }
            if let handle { self.handle = handle }
            if inspection != nil {
                refreshWhiteBalanceAvailability()
                refreshNoiseReductionAvailability()
                refreshDecoderState()
            }
            // S08: a failed or refused re-materialization is no longer pending (the next change asks again).
            if case .failed = state { pendingOverrides = nil }
            if !state.allowsRendering { pendingOverrides = nil }
            setSourceState(state)
            if case .unsupported = state { filmstrip.markUnsupported(variant, true) }
            if let inspection, let config = inspection.config {
                ledger?.record("inspected", [
                    "variant": variant.description, "decoder": config.decoderVersion,
                    "defaultDecoder": inspection.inspection.defaultDecoderVersion,
                    "offered": inspection.inspection.supportedDecoderVersions.joined(separator: ","),
                    "osRawIdentity": config.osRawIdentity, "orientationMismatch": inspection.orientationMismatch,
                    "sizeMismatch": inspection.declaredSizeMismatch, "providerOrientation": inspection.inspection.providerOrientation,
                    "nativeWidth": inspection.inspection.nativeWidth, "nativeHeight": inspection.inspection.nativeHeight,
                ])
            }
        case .placeholder(let frame):
            // A rendered thumbnail of the Saved head stays over the camera's own (unedited) preview.
            if onScreen == nil, let kind = thumbnailKind, canvas.thumbnailVariant == frame.identity.variantID,
               !CanvasFrameRule.placeholderReplacesThumbnail(frame.identity.quality, thumbnail: kind) {
                ledger?.record("placeholderKeptThumbnail", ["variant": frame.identity.variantID.description,
                                                            "quality": frame.identity.quality.description])
                return
            }
            present(frame, request: nil)
        case let .fitReady(variant, eventGeneration, descriptor):
            guard variant == activeVariant, eventGeneration <= generation else { return }
            fitReady = true
            memoryWaiting = false
            // S08: which decode configuration this surface belongs to (a white balance change
            // announces a new one); the pending re-materialization, if this is it, is done.
            fitConfigHash = descriptor.sourceConfigHash
            if exactSurfaceReady { pendingOverrides = nil }
            ledger?.record("fitReady", ["variant": variant.description, "width": descriptor.width, "height": descriptor.height,
                                        "scale": descriptor.resolutionScale, "config8": String(descriptor.sourceConfigHash.hex.prefix(8)),
                                        "matchesShown": exactSurfaceReady])
            requestRender(timestamp: nil, cause: "fitReady")
            if zoom == .actualPixels { enterFullResolution() }
            // S17c: the fit surface exists, so the estimate can start (the fit-scale arm reads it).
            startAutoCAIfNeeded()
        case let .frame(request, frame):
            present(frame, request: request)
        case let .renderFailed(request, error):
            ledger?.record("renderFailed", ["request": request.requestID.uuidString, "code": error.code.rawValue])
            // ADR-091: a decode refused for TruongRoom's memory limit is never the evicted-surface
            // re-open below.
            if error.memoryAdmission != nil {
                // A drag tick's preview session (E-WB-DRAG A2) is an optional approximation: refused, the
                // drag keeps the last frame on screen and the gesture's exact decode at its end is admitted
                // as any fit decode (it waits for memory, ADR-091.2). It is not a failure of the photo:
                // B1-A stage 2 (S13 RU-L) showed "Not rendered … memory limit" while the exact frames of
                // the next gesture kept arriving.
                if request.interaction == .providerDrag {
                    let facts = error.memoryAdmission
                    ledger?.record("dragPreviewRefused", ["variant": request.variantID.description, "request": request.requestID.uuidString,
                                                          "footprint": facts?.footprintBytes ?? -1, "estimate": facts?.estimateBytes ?? -1,
                                                          "budget": facts?.budgetBytes ?? -1])
                    return
                }
                if request.variantID == activeVariant, request.generation == generation { memoryFailed(request.variantID, error) }
                return
            }
            // A transient failure (for example a fit surface evicted under memory pressure) is
            // retried by the next change; a permanent one is shown. The last frame stays.
            if request.variantID == activeVariant, request.generation == generation, error.code != .cancelled,
               error.retryability != .transient {
                refusedOperation = error.code == .unsupportedOperation ? error.refusedOperation : nil
                if let refusedOperation { ledger?.record("operationRefused", ["request": request.requestID.uuidString, "operation": refusedOperation]) }
                setSourceState(.failed(error.code))
            } else if request.variantID == activeVariant, error.code == .resourceUnavailable, error.retryability == .transient,
                      fitReady, let record {
                // The fit surface was evicted (memory pressure): materialize it again.
                fitReady = false
                fitConfigHash = nil
                pendingOverrides = nil
                let context = DevelopOpenContext(generation: generation, values: renderValues, view: currentView(),
                                                 display: display, catalogID: catalogID, inputTimestamp: nil)
                Task { await coordinator.open(record, context: context) }
            }
        case .superseded(let request):
            if let interval = requestIntervals.removeValue(forKey: request.requestID) {
                AppSignposts.develop.endInterval("requestToFrame", interval, "superseded")
            }
            ledger?.record("superseded", ["request": request.requestID.uuidString, "gen": request.generation])
        case let .fullResolution(variant, eventGeneration, status):
            ledger?.record("fullResolution", [
                "variant": variant.description, "gen": eventGeneration, "bandsDone": status.bandsDone,
                "bandsTotal": status.bandsTotal, "visibleSeconds": status.visibleSeconds ?? -1, "region": status.region.description,
            ])
            guard variant == activeVariant, zoom == .actualPixels else { return }
            fullStatus = status
            requestRender(timestamp: nil, cause: "fullReady")
        case let .fullResolutionFailed(variant, _, error):
            ledger?.record("fullResolutionFailed", ["variant": variant.description, "code": error.code.rawValue])
            if variant == activeVariant, error.code != .cancelled { fullResolutionUpdating = false; updatePreviewLabel() }
        case let .prefetched(variant, descriptor, seconds):
            ledger?.record("prefetched", ["variant": variant.description, "seconds": seconds, "width": descriptor.width])
        case let .memoryWait(variant, eventGeneration, wait):
            ledger?.record("memoryWait", ["variant": variant.description, "phase": wait.phase.rawValue, "seq": Int(wait.sequence),
                                          "footprint": wait.footprintBytes, "estimate": wait.estimateBytes])
            guard variant == activeVariant, eventGeneration <= generation, wait.sequence > memoryWaitSequence else { return }
            memoryWaitSequence = wait.sequence
            memoryWaiting = wait.isWaiting
            updatePreviewLabel()
        case let .memoryFailed(variant, eventGeneration, error):
            guard variant == activeVariant, eventGeneration <= generation else { return }
            memoryFailed(variant, error)
        }
    }

    /// The persistent coverage line. Its lens part names what the photo's own edit applies when the
    /// Lens Corrections panel's report says TruongRoom corrects something (batch B2-A lease 9: the
    /// line said "none applied (unknown)" beside an enabled RF 100-400 profile).
    private func updateCoverageText() {
        coverageText = DevelopStatusText.coverage(
            state: sourceState, inspection: inspection, record: record, refusedOperation: refusedOperation, look: profilePanel?.resolution,
            memoryFailure: memoryFailure, memoryRetryArmed: memoryReopen.isArmed(for: activeVariant), lens: lensPanel?.coverageLinePart
        )
    }

    /// The Lens Corrections panel's report or the values it describes changed.
    func lensCoverageChanged() {
        updateCoverageText()
    }

    /// ADR-091 item 3: the active photo's decode failed for TruongRoom's memory limit. The
    /// coverage line names that limit, and the photo is re-opened once when the effective
    /// pressure level is back to normal (`memoryPressureChanged`).
    private func memoryFailed(_ variant: VariantID, _ error: PhotoError) {
        let facts = error.memoryAdmission
        ledger?.record("memoryFailed", ["variant": variant.description, "footprint": facts?.footprintBytes ?? -1,
                                        "estimate": facts?.estimateBytes ?? -1, "budget": facts?.budgetBytes ?? -1])
        memoryWaiting = false
        memoryFailure = error
        // Armed only when a return to normal can still come; the coverage line promises a retry
        // only then (otherwise: "open the photo again to retry").
        let armed = memoryReopen.failedForMemory(variant, level: pressureLevel)
        ledger?.record("memoryReopenArmed", ["variant": variant.description, "armed": armed, "level": pressureLevel.rawValue])
        setSourceState(.failed(.resourceUnavailable))
    }

    /// ADR-091 item 3: the one automatic re-open of a photo that failed for memory.
    private func reopenAfterMemory() {
        guard let variant = activeVariant, let record, record.variantID == variant else { return }
        fitReady = false
        fitConfigHash = nil
        pendingOverrides = nil
        memoryFailure = nil
        setSourceState(.loading)
        ledger?.record("memoryReopen", ["variant": variant.description, "gen": generation])
        let context = DevelopOpenContext(generation: generation, values: values, view: currentView(), display: display,
                                         catalogID: catalogID, inputTimestamp: nil)
        Task { await coordinator.open(record, context: context) }
    }

    private func setSourceState(_ state: DevelopSourceState) {
        sourceState = state
        if state != .failed(.unsupportedOperation) { refusedOperation = nil }
        if state != .failed(.resourceUnavailable) { memoryFailure = nil }
        // S18b: the Profile row follows the record and the inspection (camera, decoder, source kind);
        // the coverage line names the photo's profile, or says that its look is not in this copy.
        profilePanel?.update(variant: activeVariant, record: record, inspection: inspection)
        updateCoverageText()
        coverageDetails = DevelopStatusText.coverageDetails(inspection: inspection, record: record)
        // S17a: the lens status follows the record, the decoder's own correction state and whether
        // the photo is rendered at all (the model ignores an unchanged request).
        if record != nil { lensPanel?.update(variant: activeVariant, record: record, inspection: inspection, state: state) }
        rawOnlyControlsNote = activeVariant != nil && isRenderedSource ? RenderedStatusText.rawOnlyControlsUnavailable : nil
        lightroomProxyNote = activeVariant == nil ? nil : record?.lightroomOffline.map {
            $0.hasProxy ? DevelopLightroomOffline.proxyNote : DevelopLightroomOffline.offlineNote
        }
        switch state {
        case .loading, .decodable, .failed:
            if activeVariant == nil {
                exposureDisabledReason = "Open a photo to adjust Exposure"
            } else if currentPin == nil, record?.recipe?.providerConfig.isPinned != true, !isLightroomProxy {
                // Every edit revision pins its decoder (D4-2): an unpinned photo waits for the
                // inspection that resolves the decoder (S05 review). A render that failed before
                // any inspection says so instead of promising one (S05 review note b). A rendered
                // file waits for its inspection too (S19d-1).
                if case .failed(let code) = state {
                    exposureDisabledReason = isRenderedSource
                        ? "Exposure is unavailable: this file could not be rendered (\(code.rawValue))"
                        : "Exposure is unavailable: this RAW could not be rendered (\(code.rawValue))"
                } else {
                    exposureDisabledReason = isRenderedSource
                        ? RenderedStatusText.exposureWaitsForInspection : "Inspecting the RAW… Exposure is available in a moment"
                }
            } else {
                exposureDisabledReason = nil
            }
        case .unsupported(let reason):
            exposureDisabledReason = RenderedStatusText.reason(reason).map(RenderedStatusText.exposureUnavailable)
                ?? "Exposure is unavailable: \(DevelopStatusText.osVersionText) can't decode this RAW"
        case .changed:
            exposureDisabledReason = "Exposure is unavailable: the original changed since import"
        case .offline, .missing:
            exposureDisabledReason = "Exposure is unavailable: the original is not available"
        case .unknownRecipe:
            exposureDisabledReason = "Exposure is unavailable: this photo's recipe needs a newer build"
        case .decoderUnavailable(let version):
            // S04b: the banner offers the explicit update (never a silent re-render).
            exposureDisabledReason = "Exposure is unavailable: \(DecoderUpgradeText.unavailable(version)) — update the decoder first"
        }
        refreshSliderAvailability()
        if !state.allowsRendering {
            // Back to fit.
            if zoom == .actualPixels { setZoom(.fit, center: .center, timestamp: nil) }
        }
        // No stale pixels: an original that changed or went away mid-session never shows a frame,
        // and an unsupported or failed photo keeps only its own labeled preview or last valid frame,
        // never another photo's (ADR-115 review E/F finding 6).
        clearStaleFrame(state: state)
        ledger?.record("sourceState", ["variant": activeVariant?.description ?? "none", "state": state.ledgerName,
                                       "coverage": coverageText])
        updatePreviewLabel()
        updateCanvasAccessibility()
        // S16: a photo that can no longer be rendered ends the crop tool (nothing is committed);
        // `R` from Library opens the tool once the photo can be edited.
        if !state.allowsRendering { cropTool.endForHost(commit: false, source: "sourceState") }
        beginPendingCropEntryIfPossible()
    }

    // MARK: Rendering

    private var diagnosticKind: DiagnosticKind {
        guard let context = diagnostic.state.context else { return .none }
        // S13: a sharpening row's view, else the row's clipping map.
        return context.diagnosticKind
    }

    /// S09: the `J` indicators are drawn unless an Option diagnostic is active (it takes
    /// precedence, and `J` returns when it ends).
    private var clipIndicatorsShown: Bool { clipIndicatorsOn && !diagnostic.state.isActive }

    private var presentationState: PresentationState {
        PresentationState(variantID: activeVariant, generation: generation, recipeHash: recipeHash, diagnostic: diagnosticKind,
                          displaySpaceID: display.identifier, clipIndicators: clipIndicatorsShown)
    }

    /// The oriented full-resolution size (from the provider once inspected).
    private var imageSize: (width: Int, height: Int)? {
        if let inspection, inspection.inspection.nativeWidth > 0, let handle {
            return handle.orientation.orientedSize(width: inspection.inspection.nativeWidth, height: inspection.inspection.nativeHeight)
        }
        if let record {
            return ExifOrientation(normalizing: record.orientation).orientedSize(width: record.declaredWidth, height: record.declaredHeight)
        }
        return nil
    }

    private func currentView() -> ViewTransform {
        ViewTransform(zoom: zoom, center: center, canvasPixelWidth: canvasPixels.width, canvasPixelHeight: canvasPixels.height,
                      fitInset: cropToolFitInset)
    }

    /// ADR-121 item 7 (Lightroom Classic): while the crop tool is open the fit leaves
    /// ``CropOverlayView/fitMargin`` points free around the frame, so every handle on the frame's
    /// edge is wholly on the canvas (visible and clickable). Device pixels; 0 outside the tool.
    private var cropToolFitInset: Int {
        guard cropTool.isActive, zoom == .fit else { return 0 }
        let scale = canvas.window?.backingScaleFactor ?? 2
        return Int((CropOverlayView.fitMargin * scale).rounded())
    }

    /// Issues a render of the current state. The coordinator keeps one request pending and
    /// replaces it with newer ones; stale results are rejected at presentation.
    func requestRender(timestamp: TimeInterval?, cause: String = "other") {
        guard isWorkspaceVisible, let variant = activeVariant, let handle, let recipeHash, fitReady,
              sourceState.allowsRendering, let size = shownSize
        else { return }
        // S04b: the shown (predicted) recipe pins another decoder than the one this photo was
        // opened with (a decoder update, its undo or redo is pending): never render the new recipe
        // with the old decoder; the photo re-opens with the right one once the step is saved.
        if let inspection, DecoderSelection.rendersDifferently(
            (edits.predictedRecipe(for: variant) ?? record?.recipe)?.providerConfig, than: inspection
        ) {
            ledger?.record("renderHeldForDecoder", ["variant": variant.description, "cause": cause])
            return
        }
        // S08: the shown white balance needs the surface decoded with it. During a drag on a
        // provider-stage row the renderer answers with the drag preview; otherwise the surface
        // is materialized first and the last frame stays on screen ("Updating…").
        var interaction = RenderInteraction.settled
        if !exactSurfaceReady {
            // Only a live drag or a run of key steps uses the drag preview; a typed value is one
            // settled change.
            if let active = tracker.active, active.control.isProviderStage, active.kind == .pointer || active.kind == .keyboard {
                interaction = .providerDrag
            } else {
                materializeShownOverrides()
                return
            }
        }
        let signpost = AppSignposts.main.beginInterval("requestRender")
        defer { AppSignposts.main.endInterval("requestRender", signpost) }
        let view = currentView()
        var region: PixelRect?
        var quality = RenderQuality.fit
        if zoom == .actualPixels {
            let wanted = ViewGeometry.requestRegion(view: view, imageWidth: size.width, imageHeight: size.height)
            region = wanted
            requestedRegion = wanted
            // S16: the surface holds source pixels; the wanted region is in the shown (output) frame.
            if let fullStatus, fullStatus.visibleReady, fullStatus.region.contains(sourceRegion(forShown: wanted)) { quality = .full }
        }
        requestSequence += 1
        let request = RenderRequest(
            variantID: variant, generation: generation, sequence: requestSequence, source: handle, values: renderValues,
            recipeHash: recipeHash, quality: quality, view: view, region: region, diagnostic: diagnosticKind,
            clipIndicators: clipIndicatorsShown, display: display, inputTimestamp: timestamp, interaction: interaction
        )
        lastIssued = request
        if let timestamp {
            AppSignposts.develop.emitEvent("input", "inputToRequestMs=\((Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 - timestamp) * 1000)")
        }
        if requestIntervals.count > 64 { requestIntervals.removeAll() }
        requestIntervals[request.requestID] = AppSignposts.develop.beginInterval("requestToFrame", id: AppSignposts.develop.makeSignpostID(),
                                                                                 "\(cause)")
        ledger?.record("request", [
            "request": request.requestID.uuidString, "cause": cause, "sequence": requestSequence, "variant": variant.description,
            "gen": generation, "quality": quality.description, "ev": renderedExposure.ev, "diag": diagnosticKind.description,
            "inputTs": timestamp ?? -1, "presetPreview": presetPreview != nil, "tone": toneLedgerValue, "clip": clipIndicatorsShown,
            "interaction": interaction.rawValue, "wb": whiteBalanceLedgerValue,
            "sharpen": sharpenLedgerValue, "noise": noiseLedgerValue, "band": detailBandLedgerValue,
            // S14 (orchestrator decision): the hash of the recipe this request renders, a live
            // gesture's transient recipe included, so V139 checks frames by hash.
            "recipe8": String(recipeHash.hex.prefix(8)),
            "geom": Self.geometrySummary(renderValues.crop), "tool": cropTool.isActive ? "crop" : "none",
            "persp": renderValues.perspective.summary,
        ])
        Task { await coordinator.render(request) }
        // S09b: a request issued while no gesture is active is settled and is refined; a gesture
        // tick cancels the running refinement.
        noteRefine(request)
        // S20d: the Before pane follows this view; it renders only when its own key changes, and
        // not at all while a gesture on this (the After) view is live.
        if let record {
            beforeAfter.afterRequested(
                BeforeAfterController.AfterState(request: request, record: record, crop: values.crop, clipIndicators: clipIndicatorsOn,
                                                 catalogID: catalogID),
                gestureActive: isAfterGestureActive
            )
        }
    }

    // MARK: Provider-stage surfaces (S08)

    /// The configuration hash of the decode the shown values need: the base inspection resolved
    /// for their provider overrides. nil before the inspection, or when the provider cannot
    /// apply them.
    private func wantedConfigHash() -> SHA256Digest? {
        guard let inspection else { return nil }
        let overrides = values.providerOverrides
        if let cached = wantedConfigCache, cached.overrides == overrides, cached.base == inspection.configHash { return cached.hash }
        let hash = (try? service.resolvedInspection(inspection, overrides: overrides))?.configHash
        wantedConfigCache = (overrides, inspection.configHash, hash)
        return hash
    }

    /// True when the materialized fit surface is the one the shown values need.
    private var exactSurfaceReady: Bool {
        guard fitReady, let fitConfigHash else { return false }
        return fitConfigHash == wantedConfigHash()
    }

    /// The canvas shows a drag preview, or the last frame while the exact frame of a new white
    /// balance decodes.
    private var isProviderUpdating: Bool {
        guard activeVariant != nil, sourceState.allowsRendering else { return false }
        // S13: only a provider drag preview is "updating"; a 100 % frame with the estimated
        // sharpening mask has its own label.
        if let onScreen, onScreen.approximation.isProviderPreview { return true }
        return pendingOverrides != nil
    }

    /// The shown values' provider overrides changed and no gesture is live: the coordinator
    /// materializes their surface (a cache hit for a recent value; else a decode, with a
    /// superseded one cancelled) and announces it with `fitReady`. Asked once per value.
    private func materializeShownOverrides() {
        let overrides = values.providerOverrides
        guard pendingOverrides != overrides else { return }
        pendingOverrides = overrides
        fullStatus = nil
        ledger?.record("providerMaterialize", ["variant": activeVariant?.description ?? "none", "gen": generation,
                                               "wb": whiteBalanceLedgerValue])
        updatePreviewLabel()
        updateCanvasAccessibility()
        let shown = values
        let generation = self.generation
        Task { await coordinator.materialize(shown, generation: generation) }
    }

    /// S13: `[amount, radiusTenths, detail, masking]` and `[luminance, luminanceDetail,
    /// luminanceContrast, color, colorDetail, colorSmoothness]` (ledgers).
    private var sharpenLedgerValue: [Int] { [sharpen.amount, sharpen.radiusTenths, sharpen.detail, sharpen.masking] }
    private var noiseLedgerValue: [Int] { NoiseReductionField.allCases.map { noiseReduction[$0] } }
    /// S14: `[texture, clarity]` (ledgers).
    private var detailBandLedgerValue: [Int] { [detailBand.texture, detailBand.clarity] }

    /// S13: a 100 % frame was rendered with the fit estimate of the sharpening mask statistic:
    /// the renderer computes the full-resolution one (it waits for the whole frame; no decode, no
    /// render slot), then the same state is rendered again and the exact frame replaces this one.
    /// Not during a gesture (its end asks again). When the statistic cannot be computed (a photo
    /// too large for a whole full-resolution surface) the estimate stays, and the label says so.
    private func refineSharpenMask(for request: RenderRequest) {
        // Any gesture (batch B1-B: the curve and targeted drags change the sharpen stage's input too).
        guard !isEditGestureLive else { return }
        maskRefineTask?.cancel()
        let service = self.service
        maskRefineTask = Task { [weak self] in
            let refined = await service.refineSharpenAnalysis(request)
            guard let self, !Task.isCancelled, self.lastIssued?.requestID == request.requestID else { return }
            self.maskRefinable = refined
            self.ledger?.record("sharpenMaskRefine", ["request": request.requestID.uuidString, "refined": refined, "gen": request.generation])
            if refined {
                self.requestRender(timestamp: nil, cause: "sharpenRefine")
            } else {
                self.updatePreviewLabel()
            }
        }
    }

    /// `"asShot"`, or `"custom 5300 16"` / `"auto 5300 16"` (ledgers).
    private var whiteBalanceLedgerValue: String {
        guard let explicit = whiteBalance.explicit else { return "asShot" }
        return "\(explicit.mode.rawValue) \(explicit.temperature) \(explicit.tint)"
    }

    private func present(_ frame: PresentationFrame, request: RenderRequest?) {
        let signpost = AppSignposts.develop.beginInterval("present")
        defer { AppSignposts.develop.endInterval("present", signpost) }
        if let interval = requestIntervals.removeValue(forKey: frame.requestID) {
            AppSignposts.develop.endInterval("requestToFrame", interval)
        }
        let state = presentationState
        // S09b: the tiers take part in the rule (a late fast frame never replaces the refined frame).
        let decision = PresentationRule.decide(frame.identity, current: state, onScreen: onScreen, tier: frame.tier, onScreenTier: onScreenTier)
        let identity = frame.identity
        guard decision == .present else {
            if case .reject(let reason) = decision {
                ledger?.record("rejected", [
                    "reason": reason.rawValue, "variant": identity.variantID.description, "gen": identity.generation,
                    "quality": identity.quality.description, "diag": identity.diagnostic.description,
                    "stateGen": state.generation, "request": frame.requestID.uuidString,
                    "tier": frame.tier.rawValue, "onScreenTier": onScreenTier.rawValue,
                ])
            }
            return
        }
        onScreen = identity
        onScreenRequestID = frame.requestID
        onScreenTier = frame.tier
        canvas.show(frame)
        presentedQuality = identity.quality
        if identity.diagnostic == .none, !identity.quality.isPlaceholder { lastNormalFrame = frame }
        // S18a: a photo that was not rendered because of its camera look (not in this copy, its file refused, or a
        // look that is not for this camera or provider) renders again once the look is gone or replaced (Use Apple
        // Native, an undo, a paste). A rendered frame is always of the current recipe (`PresentationRule`), so it
        // ends that state: the canvas state and the coverage line follow, instead of saying "not rendered" under a
        // rendered photo. The rule (which failure codes, which frames) is `CameraLookRenderRecovery`.
        if let recovered = CameraLookRenderRecovery.stateAfterPresentedFrame(sourceState, isPlaceholder: identity.quality.isPlaceholder) {
            setSourceState(recovered)
        }
        if !identity.quality.isPlaceholder {
            fullResolutionUpdating = zoom == .actualPixels && identity.quality != .full
        }
        updatePreviewLabel()
        updateCanvasAccessibility()
        var presentFields: [String: any Sendable] = [
            "variant": identity.variantID.description, "gen": identity.generation, "quality": identity.quality.description,
            "diag": identity.diagnostic.description, "recipe8": identity.recipeHash.map { String($0.hex.prefix(8)) } ?? "none",
            "display": identity.displaySpaceID, "request": frame.requestID.uuidString,
            "stateVariant": state.variantID?.description ?? "none", "stateGen": state.generation,
            "stateRecipe8": state.recipeHash.map { String($0.hex.prefix(8)) } ?? "none", "stateDiag": state.diagnostic.description,
            "ev": renderedExposure.ev, "zoom": zoom.rawValue, "inputTs": frame.inputTimestamp ?? -1, "presetPreview": presetPreview != nil,
            "completedTs": frame.completedTimestamp, "renderMs": frame.renderMilliseconds,
            "approximation": frame.approximation ?? "", "frameWidth": frame.texture.width, "frameHeight": frame.texture.height,
            "assetID": record?.assetID.description ?? "none", "tone": toneLedgerValue, "clip": identity.clipIndicators,
            "tier": frame.tier.rawValue,
            "approx": identity.approximation.rawValue, "wb": whiteBalanceLedgerValue,
            "sharpen": sharpenLedgerValue, "noise": noiseLedgerValue, "band": detailBandLedgerValue,
            "presence": presenceLedgerValue, "mixer": DevelopController.mixerLedgerValue(values.colorMixer),
            "curve": DevelopController.curveLedgerValue(values.toneCurve),
            "grade": DevelopController.gradeLedgerValue(values.colorGrade),
            "vignette": DevelopController.vignetteLedgerValue(values.postCropVignette), "grain": DevelopController.grainLedgerValue(values.grain),
        ]
        // S14 (orchestrator decision): the frame's own Texture and Clarity (the values of the request
        // it was rendered for), when the request is known; `band` above is what the panel shows.
        if let request, request.requestID == frame.requestID {
            presentFields["frameBand"] = [request.values.detailBand.texture, request.values.detailBand.clarity]
        }
        ledger?.record("present", presentFields)
        // S13: the exact sharpening mask for a 100 % frame that used the estimate.
        if identity.approximation == .maskStatistic, let request, request.requestID == lastIssued?.requestID {
            refineSharpenMask(for: request)
        } else if identity.approximation == .none {
            maskRefinable = true
        }
        storePreviewsIfSavedHead(identity)
        if let request { scheduleHistogram(for: request) }
        if let request, ledger != nil, request.requestID == lastIssued?.requestID { scheduleSample(frame, request: request) }
    }

    /// Settled frames (no newer request for 400 ms) record 5×5-mean samples at nine fixed
    /// points for the independent oracle (uitest ledgers only).
    private func scheduleSample(_ frame: PresentationFrame, request: RenderRequest) {
        let service = self.service
        // The asset is captured now: navigation may change `record` before the sample runs,
        // and a sample must never be attributed to the next photo.
        let assetID = record?.assetID.description ?? "none"
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, self.lastIssued?.requestID == request.requestID, self.onScreen == frame.identity,
                  self.record?.assetID.description == assetID, self.record?.variantID == request.variantID
            else { return }
            guard let samples = await service.sample(frame, request: request, points: ViewGeometry.samplePoints),
                  let data = try? JSONEncoder().encode(samples),
                  let object = try? JSONSerialization.jsonObject(with: data)
            else { return }
            self.ledger?.record("samples", [
                "variant": request.variantID.description, "gen": request.generation, "quality": frame.identity.quality.description,
                "ev": request.values.exposure.ev, "diag": request.diagnostic.description, "zoom": request.view.zoom.rawValue,
                "request": request.requestID.uuidString, "assetID": assetID, "clip": request.clipIndicators,
                "tone": [request.values.basicTone.contrast, request.values.basicTone.highlights, request.values.basicTone.shadows,
                         request.values.basicTone.whites, request.values.basicTone.blacks],
                "frameWidth": frame.texture.width, "frameHeight": frame.texture.height, "display": request.display.identifier,
                "wb": request.values.whiteBalance.explicit.map { [$0.temperature, $0.tint] } ?? [Int](),
                "wbMode": request.values.whiteBalance.mode?.rawValue ?? "asShot",
                "sharpen": [request.values.sharpen.amount, request.values.sharpen.radiusTenths, request.values.sharpen.detail,
                            request.values.sharpen.masking],
                "noise": NoiseReductionField.allCases.map { request.values.noiseReduction[$0] },
                "band": [request.values.detailBand.texture, request.values.detailBand.clarity],
                "presence": [request.values.presence.saturation, request.values.presence.vibrance],
                "mixer": DevelopController.mixerLedgerValue(request.values.colorMixer),
                "curve": DevelopController.curveLedgerValue(request.values.toneCurve),
                "grade": DevelopController.gradeLedgerValue(request.values.colorGrade),
                "vignette": DevelopController.vignetteLedgerValue(request.values.postCropVignette),
                "grain": DevelopController.grainLedgerValue(request.values.grain),
                "approx": frame.identity.approximation.rawValue,
                "samples": JSONValue(object), "tier": frame.tier.rawValue,
            ])
            let stats = service.statistics()
            if let statsData = try? JSONEncoder().encode(stats), let statsObject = try? JSONSerialization.jsonObject(with: statsData) {
                self.ledger?.record("stats", ["statistics": JSONValue(statsObject)])
            }
        }
    }

    private func updatePreviewLabel() {
        let signpost = AppSignposts.main.beginInterval("updatePreviewLabel")
        defer { AppSignposts.main.endInterval("updatePreviewLabel", signpost) }
        let label = basePreviewLabel()
        // S23c: the proxy state is always labelled (docs/20, WF-13). Follow-up round 2 (app item 3): also on the four
        // states that used to return before this line (an updating diagnostic map, a white-balance update, a
        // sharpening view, an estimated sharpening mask), which left a Smart Preview proxy shown without its label.
        if isLightroomProxy, sourceState.allowsRendering {
            previewLabel = DevelopLightroomOffline.proxyLabel + (label.isEmpty ? "" : " · " + label)
        } else {
            previewLabel = label
        }
    }

    /// The preview label without the proxy prefix (``updatePreviewLabel()`` adds it on every path).
    private func basePreviewLabel() -> String {
        // Orchestrator 2026-11-02: the photo's grid thumbnail, scaled up, while its preview loads.
        if onScreen == nil, canvas.thumbnailVariant != nil, canvas.thumbnailVariant == activeVariant, !memoryWaiting,
           sourceState == .loading || sourceState.allowsRendering {
            return DevelopStatusText.loadingFromThumbnail
        }
        // ADR-091 item 3: the photo's decode waits for memory on the heavy lane.
        if memoryWaiting, sourceState.allowsRendering {
            return DevelopStatusText.waitingForMemory
        }
        // A map that is not on screen yet says so: never a stale map (document 28).
        if diagnosticActive, onScreen?.diagnostic.isActive != true, sourceState.allowsRendering {
            return DevelopStatusText.updatingPreview
        }
        // S08: a drag preview, or the last frame while the exact frame of a new white balance
        // decodes, says so (never shown as the current, accurate frame).
        providerUpdating = isProviderUpdating
        if providerUpdating, onScreen?.quality.isPlaceholder != true {
            return DevelopStatusText.updatingWhiteBalance
        }
        // S13 (document 28): a sharpening view names itself, says so when Amount is 0, and at fit
        // that it is a reduced-resolution preview.
        if diagnosticActive, let view = diagnostic.state.context?.sharpen, sourceState.allowsRendering {
            return DetailStatusText.diagnosticLabel(view, zoom: zoom, amount: sharpen.amount)
        }
        // S17d (document 28): a Defringe view names itself, says so when the colour's Amount is 0,
        // and at fit that it is a reduced-resolution preview.
        if diagnosticActive, let view = diagnostic.state.context?.defringe, sourceState.allowsRendering {
            return DefringeControls.diagnosticLabel(view, zoom: zoom, values: values.defringe)
        }
        // S13: a 100 % frame whose sharpening mask is still the fit estimate says so.
        if onScreen?.approximation == .maskStatistic, sourceState.allowsRendering {
            return maskRefinable ? DetailStatusText.maskRefining : DetailStatusText.maskEstimated
        }
        return DevelopStatusText.previewLabel(
            quality: presentedQuality, state: sourceState, zoom: zoom, diagnostic: diagnosticActive,
            updatingFull: fullResolutionUpdating, diagnosticLabel: diagnostic.state.context?.kind ?? DevelopStatusText.diagnosticLabel,
            fitTier: onScreenTier, refining: refining, renderedSource: isRenderedSource
        )
    }

    /// `active=… variant=… gen=… recipe=<hash8> quality=… diag=… state=… zoom=…` (brief
    /// section 6): the on-screen frame's identity, plus the active photo and its state.
    private func updateCanvasAccessibility() {
        let signpost = AppSignposts.main.beginInterval("updateCanvasAccessibility")
        defer { AppSignposts.main.endInterval("updateCanvasAccessibility", signpost) }
        let identity = onScreen
        // Orchestrator 2026-11-02: with no frame yet, the photo's grid thumbnail is what the canvas shows.
        let thumbnail = identity == nil ? canvas.thumbnailVariant : nil
        let value = [
            "active=\(activeVariant?.description ?? "none")",
            "variant=\(identity?.variantID.description ?? thumbnail?.description ?? "none")",
            "gen=\(identity?.generation ?? 0)",
            "recipe=\(identity?.recipeHash.map { String($0.hex.prefix(8)) } ?? "none")",
            "quality=\(identity?.quality.description ?? (thumbnail == nil ? "none" : "thumbnail"))",
            "diag=\(identity?.diagnostic.description ?? "none")",
            "state=\(sourceState.ledgerName)",
            "zoom=\(zoom.rawValue)",
            // S09: the persistent clipping indicators on the on-screen frame, and the frame's
            // request (the histogram's accessibility value names the same one).
            "clip=\(identity?.clipIndicators == true ? "on" : "off")",
            "frame=\(onScreenRequestID.map { String($0.uuidString.prefix(8)) } ?? "none")",
            // S09b: which source produced the fit frame on screen (fast, fit2x or full).
            "tier=\(identity == nil ? "none" : onScreenTier.rawValue)",
            // S08: the on-screen frame's approximation (`scale` for a drag preview), whether the
            // exact frame of the shown white balance is still decoding, the shown mode and the picker.
            "approx=\(identity?.approximation.rawValue ?? "none")",
            "updating=\(isProviderUpdating ? "yes" : "no")",
            "wb=\(whiteBalancePopupMode.rawValue)",
            "picker=\(whiteBalancePickerActive ? "on" : "off")",
            // S04b: the decoder the photo renders with (`none` before inspection; `unavailable-8` for
            // a pinned decoder this Mac does not offer).
            "decoder=\(Self.decoderField(inspection))",
            // S17d: the fringe color selector (display state).
            "fringe=\(fringeSelectorActive ? "on" : "off")",
            // S10: the Targeted Adjustment Tool's mode (display state).
            "tat=\(targetedMode?.rawValue ?? "off")",
            // S16: the open tool, the shown frame's full-resolution size and the shown crop
            // (`left,top,right,bottom,angle,turns,flip`; edges in millionths, angle in hundredths).
            "tool=\(cropTool.isActive ? "crop" : "none")",
            "size=\(shownSize.map { "\($0.width)x\($0.height)" } ?? "none")",
            "geom=\(Self.geometrySummary(values.crop))",
            // S16b: the shown perspective (`vertical,horizontal,rotate,aspect,scale,x,y`; rotate, x
            // and y in tenths) or `none`.
            "persp=\(values.perspective.summary)",
        ].joined(separator: " ")
        canvas.setAccessibilityValue(value)
    }

    // MARK: Canvas geometry, zoom and pan

    var zoomIsActualPixels: Bool { zoom == .actualPixels }

    /// S14: the Presence fit hint is shown at fit while Texture or Clarity is not 0 (their radii
    /// are scaled to the fit view: a declared approximation).
    var showsPresenceFitHint: Bool { activeVariant != nil && !zoomIsActualPixels && !detailBand.isRenderIdentity }

    func canvasDrawableSizeChanged(width: Int, height: Int) {
        guard width > 0, height > 0, width != canvasPixels.width || height != canvasPixels.height else { return }
        canvasPixels = (width, height)
        if display.identifier == DisplaySpace.sRGBFallback.identifier { updateDisplaySpace() }
        generation += 1
        updateViewport()
        requestRender(timestamp: nil, cause: "resize")
    }

    private func updateViewport() {
        guard let size = shownSize else { return }
        let origin = ViewGeometry.viewportOrigin(center: center, imageWidth: size.width, imageHeight: size.height,
                                                 canvasWidth: canvasPixels.width, canvasHeight: canvasPixels.height)
        canvas.viewportOrigin = origin
        // Keep the stored center consistent with the clamped viewport.
        if size.width > canvasPixels.width || size.height > canvasPixels.height {
            center = NormalizedPoint(
                x: size.width > canvasPixels.width ? (Double(origin.x) + Double(canvasPixels.width) / 2) / Double(size.width) : 0.5,
                y: size.height > canvasPixels.height ? (Double(origin.y) + Double(canvasPixels.height) / 2) / Double(size.height) : 0.5
            )
        }
    }

    func canvasClicked(atDevicePoint point: CGPoint, timestamp: TimeInterval) {
        // S08: while the white balance selector is active a click picks; it never zooms.
        if whiteBalancePickerActive {
            pickWhiteBalance(atDevicePoint: point, timestamp: timestamp)
            return
        }
        // S17d: while the fringe color selector is active a click samples; it never zooms.
        if fringeSelectorActive {
            sampleFringe(atDevicePoint: point, timestamp: timestamp)
            return
        }
        if zoom == .fit {
            // S16: through the one canvas mapping, so the 100 % center is the clicked point of the
            // shown (cropped, turned) frame.
            guard let mapping = canvasMapping() else { return }
            let target = mapping.normalizedShownPoint(canvasX: Double(point.x), canvasY: Double(point.y))
            setZoom(.actualPixels, center: target, timestamp: timestamp)
        } else {
            setZoom(.fit, center: center, timestamp: timestamp)
        }
    }

    func toggleZoom(timestamp: TimeInterval?) {
        setZoom(zoom == .fit ? .actualPixels : .fit, center: zoom == .fit ? .center : center, timestamp: timestamp)
    }

    /// 100% (button, Z, ⌘=, a canvas click) only when the photo can be rendered: never for a
    /// changed, offline, missing, unsupported or unknown-recipe original (S04 review).
    /// S16: not while the crop tool is open (it shows the whole frame, fitted).
    var zoomAllowed: Bool { activeVariant != nil && sourceState.allowsRendering && !cropTool.isActive }

    func setZoom(_ level: ZoomLevel, center newCenter: NormalizedPoint, timestamp: TimeInterval?) {
        guard activeVariant != nil else { return }
        if level == .actualPixels, !zoomAllowed { return }
        endRowInteractions()
        endGesture(commit: true)
        applyDiagnostic(.panelChanged)
        let previous = zoom
        zoom = level
        center = newCenter
        maskRefineTask?.cancel()
        maskRefinable = true
        generation += 1
        scheduler?.noteInteraction(.fullResolution)
        updateViewport()
        canvas.window?.invalidateCursorRects(for: canvas)
        ledger?.record("zoom", ["zoom": level.rawValue, "gen": generation, "inputTs": timestamp ?? -1])
        if level == .fit, previous == .actualPixels {
            fullStatus = nil
            fullResolutionUpdating = false
            fullResolutionClaim.release(.develop)
            Task { await coordinator.leaveFullResolution() }
        }
        requestRender(timestamp: timestamp, cause: "zoom")
        if level == .actualPixels { enterFullResolution() }
        updatePreviewLabel()
    }

    private func enterFullResolution() {
        guard fitReady, let size = shownSize, sourceState.allowsRendering else { return }
        // S16: the visible part of the shown frame, as the source pixels it is resampled from.
        let visible = sourceRegion(forShown: ViewGeometry.visibleRect(view: currentView(), imageWidth: size.width, imageHeight: size.height))
        fullResolutionUpdating = true
        updatePreviewLabel()
        fullResolutionClaim.claim(.develop)
        let generation = self.generation
        Task { await coordinator.enterFullResolution(generation: generation, visible: visible) }
    }

    func canvasPanned(deviceDeltaX dx: CGFloat, deltaY dy: CGFloat, timestamp: TimeInterval) {
        guard zoom == .actualPixels, let size = shownSize else { return }
        scheduler?.noteInteraction(.fullResolution)
        center = ViewGeometry.panned(center: center, deltaX: Double(dx), deltaY: Double(dy), imageWidth: size.width, imageHeight: size.height)
        updateViewport()
        beforeAfter.afterPanned(center: center)
        let visible = ViewGeometry.visibleRect(view: currentView(), imageWidth: size.width, imageHeight: size.height)
        // Within the frame's ±512 px margin the view only shifts; beyond it, a new region.
        if let requestedRegion, requestedRegion.contains(visible) { return }
        generation += 1
        requestRender(timestamp: timestamp, cause: "pan")
        if let fullStatus, fullStatus.region.contains(sourceRegion(forShown: visible)) { return }
        enterFullResolution()
    }

    func canvasPanEnded() {
        ledger?.record("panEnded", ["gen": generation, "center": [center.x, center.y]])
    }

    // MARK: Navigation and keys

    /// ←/→ (ADR-085): the previous/next photo in displayed order, whether or not a slider was touched.
    @discardableResult
    func navigate(by delta: Int) -> Bool {
        library.developStep(delta)
    }

    /// Keys routed while Develop is visible and no text editor has focus (ADR-085, which follows
    /// Lightroom Classic and amends ADR-039 item 3). Which view has keyboard focus does not
    /// matter (`firstResponder` is kept for the router's call and is not consulted):
    /// - ←/→ always change the photo; they never step a slider. A gesture still open (a drag, or
    ///   key steps inside their 500 ms window) is committed by the photo change.
    /// - Escape cancels a slider gesture in progress (the value it started from returns); with no
    ///   gesture it leaves the explicit adjustment preview if that is on (document 28), and
    ///   otherwise clears the slider selection. It does nothing else.
    /// - `+`/`=` and `-` step the selected slider, with Shift by its large step; Option adds the
    ///   diagnostic. Not consumed when no slider is selected or the row is disabled.
    /// - `Z` toggles Fit/100 %, except while a slider gesture is active.
    func handleKey(_ event: NSEvent, firstResponder: NSResponder?) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // This batch's own keys come before the arrows, Escape and the selected slider's keys.
        // S09: `J` toggles the persistent clipping indicators (document 02).
        if flags.isEmpty, !event.isARepeat, event.charactersIgnoringModifiers?.lowercased() == "j" {
            toggleClipIndicators(source: "key")
            return true
        }
        // S08: `W` toggles the white balance selector (C-21); Escape leaves it (before it cancels a
        // gesture, leaves a preview or clears the slider selection).
        if flags.isEmpty, !event.isARepeat, event.charactersIgnoringModifiers?.lowercased() == "w" {
            // Keymap pass (ADR-090.3, row 8.9): from the crop tool, `W` applies the crop (one history
            // step, as `R` does) and then opens the selector, as Lightroom switches tools; Escape still
            // cancels the crop. Before, the selector refused with "Finish or cancel the crop first".
            if cropTool.isActive {
                cropTool.commit(source: "w")
                ledger?.record("toolSwitch", ["from": "crop", "to": "whiteBalancePicker", "cropClosed": !cropTool.isActive])
                guard !cropTool.isActive else { return true }
            }
            toggleWhiteBalancePicker(source: "key")
            return true
        }
        if event.keyCode == 53, flags.isEmpty, whiteBalancePickerActive {
            exitWhiteBalancePicker(reason: "escape")
            return true
        }
        // S17d: Escape leaves the fringe color selector (never an edit).
        if event.keyCode == 53, flags.isEmpty, fringeSelectorActive {
            exitFringeSelector(reason: "escape")
            return true
        }
        // S10: `V` toggles the treatment (document 02); Escape first cancels a targeted drag, then
        // leaves the targeted tool (before it cancels a slider gesture or clears the selection).
        if flags.isEmpty, !event.isARepeat, event.charactersIgnoringModifiers?.lowercased() == "v" {
            toggleTreatment(source: "key")
            return true
        }
        if event.keyCode == 53, flags.isEmpty, targetedHandleEscape() { return true }
        // S16: `R` opens the crop tool, or applies it and closes (document 02), whichever row is selected.
        // (The crop tool's other keys — X, A, O, ⇧O, Return, Escape — are asked by the key router before
        // the flag and rating keys: `handleCropToolKey`.)
        if flags.isEmpty, !event.isARepeat, event.charactersIgnoringModifiers?.lowercased() == "r" {
            toggleCropTool(source: "key")
            return true
        }
        // S11 (ADR-085.6, ADR-098 item 5): a focused curve editor or split bar keeps ↑/↓ and Escape only while a
        // point or a split is selected; ←/→ change the photo below even then.
        if let selected = curveSelection(for: firstResponder), Self.curveControlKeepsKey(keyCode: event.keyCode, hasSelection: selected) {
            return false
        }
        switch event.keyCode {
        case 123 where flags.isEmpty:
            ledger?.record("navigate", ["delta": -1, "inputTs": event.timestamp])
            navigate(by: -1)
            return true
        case 124 where flags.isEmpty:
            ledger?.record("navigate", ["delta": 1, "inputTs": event.timestamp])
            navigate(by: 1)
            return true
        case 53 where presetPreview != nil:
            // S22a: Escape ends a preset's hover preview (the photo's own frame returns).
            endPresetPreview(reason: "escape")
            return true
        case 53 where !flags.contains(.command) && !flags.contains(.control):
            return handleEscape()
        default:
            break
        }
        // Keymap pass (ADR-090.3, row 6.9): `.` and `,` select the next or previous slider in panel order
        // (wrapping); the selected slider then takes `+`/`−` (never ↑/↓, ADR-098 item 1).
        if flags.isEmpty, let base = event.characters(byApplyingModifiers: []), base == "." || base == "," {
            selectAdjacentSlider(base == "." ? 1 : -1, source: "key")
            return true
        }
        // ↑/↓ never step a slider (ADR-098 results item 1, Lightroom Classic observed; the keymap pass's §10 Q1
        // default is withdrawn): a list that moves with them keeps them (the presets list, a table), and
        // otherwise they do nothing to the selected row (`stepByKey` refuses every arrow).
        if event.keyCode == 125 || event.keyCode == 126, Self.listOwnsArrows(firstResponder) || presetsPanel?.listHasFocus == true {
            return false
        }
        if let row = selectedSlider, row.stepByKey(event) { return true }
        if flags.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "z" {
            // Not during a slider gesture (a drag in progress, or key steps their 500 ms idle timer
            // has not committed yet): the key is then left alone, as before.
            guard tracker.active == nil else { return false }
            toggleZoom(timestamp: event.timestamp)
            return true
        }
        return false
    }

    /// True when keyboard focus is in a table or outline view (a list whose rows ↑/↓ move through).
    static func listOwnsArrows(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if current is NSTableView { return true }
            view = current.superview
        }
        return false
    }

    /// The rows `.` and `,` move through: enabled Develop rows that are on screen in a panel (a collapsed
    /// group, another mixer tab or a panel that is not shown has none), in panel order (top to bottom,
    /// then left to right, in window coordinates).
    var sliderCycleRows: [SliderRowView] {
        let candidates = allSliderRows.filter {
            $0.keyStyle == .plusMinusWhenSelected && $0.window != nil && !$0.isHiddenOrHasHiddenAncestor && $0.disabledReason == nil
                && !$0.isUnavailable
        }
        let frames = candidates.map { $0.convert($0.bounds, to: nil) }
        return Self.panelOrder(frames).map { candidates[$0] }
    }

    /// Indices of `frames` (window coordinates, y up) in reading order: the highest first, then left to right.
    nonisolated static func panelOrder(_ frames: [NSRect]) -> [Int] {
        frames.indices.sorted { a, b in
            if abs(frames[a].maxY - frames[b].maxY) > 0.5 { return frames[a].maxY > frames[b].maxY }
            return frames[a].minX < frames[b].minX
        }
    }

    /// The index `direction` steps away from `current` in a ring of `count` rows; with nothing selected `.`
    /// starts at the first row and `,` at the last.
    nonisolated static func adjacentIndex(current: Int?, count: Int, direction: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let current else { return direction >= 0 ? 0 : count - 1 }
        return ((current + direction) % count + count) % count
    }

    /// `.` / `,` (ADR-090.3): selects the next or previous row. A key-step gesture on the row before ends
    /// with its commit first; keyboard focus does not move (ADR-085: the selection does not depend on it).
    @discardableResult
    func selectAdjacentSlider(_ direction: Int, source: String) -> Bool {
        let rows = sliderCycleRows
        let current = selectedSlider.flatMap { selected in rows.firstIndex { $0 === selected } }
        guard let index = Self.adjacentIndex(current: current, count: rows.count, direction: direction) else {
            NSSound.beep()
            return false
        }
        if let previous = selectedSlider, previous.interaction != nil { previous.endInteraction(commit: true) }
        let row = rows[index]
        row.setSelected(true)
        sliderRowDidSelect(row)
        row.scrollToVisible(row.bounds)
        ledger?.record("sliderCycle", ["control": row.configuration.controlID, "direction": direction, "source": source, "rows": rows.count])
        return true
    }

    /// Escape (see `handleKey`). Returns false when there was nothing for it to do. Cancels the
    /// gesture of whichever row has one (a drag, or key steps inside their 500 ms window).
    private func handleEscape() -> Bool {
        if let row = allSliderRows.first(where: { $0.interaction != nil }) {
            row.endInteraction(commit: false)
            return true
        }
        return escapeWithoutGesture()
    }

    private func escapeWithoutGesture() -> Bool {
        if diagnostic.explicitToggle {
            applyDiagnostic(.escape)
            return true
        }
        guard selectedSlider != nil else { return false }
        clearSliderSelection()
        return true
    }

    /// Escape with no gesture and no explicit preview: no slider is selected any more, so `+` and
    /// `-` do nothing until a row is touched again. Keyboard focus leaves the row with it (to the
    /// photo), so the row's focus ring goes too.
    private func clearSliderSelection() {
        guard let row = selectedSlider else { return }
        row.setSelected(false)
        selectedSlider = nil
        ledger?.record("sliderSelection", ["control": "none"])
        if let window = row.window, window.firstResponder === row { window.makeFirstResponder(canvas) }
    }

    // MARK: Gestures and the slider rows

    private func beginGesture(_ kind: EditGestureKind, control: DevelopControl) -> Bool {
        guard let variant = activeVariant, let record, control.isAvailable, !cropTool.isActive else { return false }
        endPresetPreview(reason: "gesture")
        // S08: a white balance row needs a provider that can apply it and the As-Shot values.
        var companion: Int?
        if case .whiteBalance(let field) = control {
            guard whiteBalanceDisabledReason == nil, asShotWhiteBalance != nil else { return false }
            companion = value(of: .whiteBalance(field.other))
        }
        // S13: a noise reduction row needs a decoder that can apply it for this photo.
        if case .noiseReduction(let field) = control, noiseReductionStates[field] != .enabled { return false }
        // A save failure, a full queue or a running recovery refuses new gestures visibly.
        if let reason = edits.editBlockedReason(for: variant) {
            setRowsDisabled(reason: reason)
            return false
        }
        // S11: one gesture at a time: a live gesture on a point curve ends with its commit first.
        curveEditor.endInteraction(commit: true)
        endCurveGesture(commit: true)
        let started = tracker.begin(kind: kind, variantID: variant, baseHeadRevisionID: record.headRevisionID, control: control,
                                    value: value(of: control), companion: companion)
        if control.isProviderStage {
            gestureStartWhiteBalance = whiteBalance
            whiteBalanceNote = ""
            exitWhiteBalancePicker(reason: "gesture")
        }
        if let ended = started.ended { accept(ended) }
        // S16b: a Transform gesture refits the crop from the crop it started with.
        if case .perspective = control { transformGestureCrop = values.crop } else { transformGestureCrop = nil }
        // S17b: a lens gesture refits the crop (Constrain on) from the crop it started with.
        switch control {
        case .lensScale, .lensManual: lensGestureCrop = values.crop
        default: lensGestureCrop = nil
        }
        Task { await coordinator.setPaused(.gesture, true) }
        scheduler?.setGestureActive(true)
        beforeAfter.afterGestureBegan()
        toneNote = ""
        ledger?.record("gestureBegan", ["gesture": started.gesture.id.description, "gestureKind": kind.rawValue, "ev": exposure.ev,
                                        "control": control.controlID, "value": value(of: control)])
        return true
    }

    private func endGesture(commit: Bool) {
        // S10: a live targeted drag ends wherever a slider gesture would (photo, workspace, zoom,
        // app focus, quit: with commit; a catalog change: without).
        endTargetedDrag(commit: commit)
        // S11: so does a live gesture on a point curve.
        endCurveGesture(commit: commit)
        guard let active = tracker.active else { return }
        if commit {
            if let intent = tracker.end() {
                accept(intent)
            } else {
                // Ended on its starting value: no command; its checkpoint (if any) goes.
                edits.gestureCancelled(active.id)
                // S08: the white balance before the gesture returns exactly (As Shot is not the
                // rounded numbers the row shows for it).
                if active.control.isProviderStage { restoreGestureStartWhiteBalance() }
            }
        } else if let cancelled = tracker.cancel() {
            edits.gestureCancelled(active.id)
            if case .whiteBalance = cancelled.control {
                restoreGestureStartWhiteBalance()
            } else {
                setValue(cancelled.before, of: cancelled.control, timestamp: NSApp.currentEvent?.timestamp)
            }
            ledger?.record("gestureCancelled", ["ev": exposure.ev, "control": cancelled.control.controlID, "value": cancelled.before])
        }
        Task { await coordinator.setPaused(.gesture, false) }
        scheduler?.setGestureActive(false)
        beforeAfter.afterGestureEnded()
        // S08: the drag on a provider-stage row ended: the drag preview's provider objects go, and
        // the exact frame of the final value is asked for (its surface is materialized first).
        if active.control.isProviderStage {
            gestureStartWhiteBalance = nil
            Task { await coordinator.endProviderDrag() }
            requestRender(timestamp: nil, cause: "providerSettle")
        } else if onScreen?.approximation == .maskStatistic, let lastIssued {
            // S13: the drag's frames at 100 % used the estimated mask statistic: now refine it.
            refineSharpenMask(for: lastIssued)
        }
        // S09b: the gesture settled on the last issued request: refine it. (Rehearsal: after S08's
        // provider settle, so a white-balance gesture refines the exact-WB request; phase 2 checks
        // that the refine path applies the provider override.)
        settleRefine()
    }

    /// S08: shows the white balance a gesture started from (no command was made).
    private func restoreGestureStartWhiteBalance() {
        guard let start = gestureStartWhiteBalance else { return }
        values.whiteBalance = start
        showWhiteBalanceRows()
        if let record { recipeHash = transientHash(record: record) }
    }

    private func accept(_ intent: SliderEditIntent) {
        let ticket = edits.submit(
            intent.patch(source: geometrySource), to: intent.variantID,
            gesture: editReference(intent.gestureID, kind: intent.kind)
        )
        // `before`/`after` stay in EV for Exposure (S04/S05 ledgers); every control also records
        // its integer values.
        let isExposure = intent.control == .exposure
        ledger?.record("intent", [
            "variant": intent.variantID.description, "gesture": intent.gestureID.description, "gestureKind": intent.kind.rawValue,
            "before": isExposure ? Double(intent.before) / 100 : Double(intent.before),
            "after": isExposure ? Double(intent.after) / 100 : Double(intent.after),
            "control": intent.control.controlID, "beforeValue": intent.before, "afterValue": intent.after,
            "command": ticket?.commandID.description ?? "refused", "newRevision": ticket?.newRevisionID?.description ?? "",
            "wb": whiteBalanceLedgerValue,
        ])
        if ticket == nil, intent.variantID == activeVariant {
            // Refused (queue full or a save failure outstanding): show the last predicted head.
            if let predicted = edits.predictedRecipe(for: intent.variantID) {
                show(predicted)
            } else {
                setShown(intent.before, of: intent.control)
            }
            if let record { recipeHash = transientHash(record: record) }
            requestRender(timestamp: nil, cause: "refused")
            refreshSliderAvailability()
        }
        // S17b test01: an accepted lens amount (Distortion/Vignetting Amount, a Manual row) moves the lens status with it
        // ("not applied: amount is 0"), as undo, redo, paste and the lens commands do (a refusal shows the head above).
        if ticket != nil, intent.variantID == activeVariant {
            switch intent.control {
            case .lensScale, .lensManual: lensPanel?.valuesChanged(values)
            default: break
            }
        }
    }

    /// Stores and shows one control's value (no gesture, no render).
    private func setShown(_ value: Int, of control: DevelopControl) {
        switch control {
        case .exposure: values.exposure = .clamping(hundredths: value)
        case .tone(let field): values.basicTone = values.basicTone.with(field, value)
        case .whiteBalance(let field):
            // A manual change is always Custom; the other number is the one its row shows.
            if let asShot = asShotWhiteBalance { values.whiteBalance = whiteBalance.setting(field, to: value, asShot: asShot) }
        case .sharpen(let field): values.sharpen = values.sharpen.with(field, value)
        case .noiseReduction(let field): values.noiseReduction = values.noiseReduction.with(field, value)
        case .detailBand(let field): values.detailBand = values.detailBand.with(field, value)
        // ADR-130: the recorded Dehaze version is kept, exactly as the command applies the patch.
        case .dehaze: values.dehaze = values.dehaze.with(amount: value)
        case .presence, .mixer, .grade: values = control.setting(value, in: values)
        case .parametric(let field):
            // S11: a region row or a split handle. A split is kept apart from its neighbors, and
            // the editor's dashed curve and split guides follow.
            values = control.setting(value, in: values)
            showCurveControls()
            if field.isSplit { return }
        case .vignette: values = control.setting(value, in: values, variantID: activeVariant)
        // S15: a grain row shows the predicted head's grain with this one field set, exactly as the
        // commit applies the patch (the same base as `transientHash`): a first grain change stores
        // the variant's seed, and a first grain gesture that returns to the defaults or is
        // cancelled with Escape leaves no seed in the shown values (the head has none).
        case .grain:
            var base = values
            if let record, let head = edits.predictedRecipe(for: record.variantID) ?? record.recipe { base.grain = head.grain }
            values = control.setting(value, in: base, variantID: activeVariant)
        case .perspective(let field):
            // S16b: the transient recipe is exactly what the command will write: the field, and the
            // crop refitted from the gesture's starting crop (Constrain on).
            let sizeBefore = shownSize
            values.perspective = values.perspective.with(field, value)
            values.crop = PerspectiveEditing.resolvedCrop(transformGestureCrop ?? values.crop, perspective: values.perspective,
                                                          lens: values.lens, source: geometrySource)
            if sizeBefore?.width != shownSize?.width || sizeBefore?.height != shownSize?.height {
                generation += 1
                updateViewport()
            }
        case .lensScale, .lensManual:
            // S17b: the transient recipe is exactly what the command will write: the value, and the
            // crop refitted from the gesture's starting crop (Constrain on; the lens edit's rule).
            let sizeBefore = shownSize
            values = control.setting(value, in: values)
            if let source = geometrySource, values.crop.constrain {
                values.crop = CropEditing.resolved(lensGestureCrop ?? values.crop, sourceWidth: source.width, sourceHeight: source.height,
                                                   perspective: values.perspective, lens: values.lens)
            }
            if sizeBefore?.width != shownSize?.width || sizeBefore?.height != shownSize?.height {
                generation += 1
                updateViewport()
            }
        // S17d: a Defringe row; a hue endpoint stops at the colour's other endpoint, exactly as the
        // command applies it (the row then shows the clamped value).
        case .defringe: values = control.setting(value, in: values)
        }
        row(for: control).setValue(self.value(of: control))
        if control.isEffect { refreshEffectRowAvailability() }
    }

    /// A control's transient value changed: show it, key the frame for the recipe the commit
    /// will write, checkpoint the gesture and render.
    private func setValue(_ value: Int, of control: DevelopControl, timestamp: TimeInterval?) {
        setShown(value, of: control)
        if let record { recipeHash = transientHash(record: record) }
        tracker.update(self.value(of: control))
        if let active = tracker.active, active.current != active.before {
            edits.gestureChanged(active.id, variantID: active.variantID, patch: active.patch(source: geometrySource),
                                 pin: currentPin)
        }
        requestRender(timestamp: timestamp, cause: "value")
    }

    /// The row whose gesture or focus the diagnostic belongs to: the live gesture's control,
    /// else the focused row, else Exposure.
    private var diagnosticControl: DevelopControl {
        if let active = tracker.active { return active.control }
        if let focused = (DevelopControl.basicPanel + DevelopControl.sharpenRows + DevelopControl.shownDefringeRows)
            .first(where: { row(for: $0).window?.firstResponder === row(for: $0) }) {
            return focused
        }
        return .exposure
    }

    private func applyDiagnostic(_ event: DiagnosticEvent, control: DevelopControl? = nil) {
        let changed = diagnostic.handle(event) { [self] in
            // A row without a clipping map (Contrast) starts no diagnostic (document 28).
            let target = control ?? diagnosticControl
            // S13 (DIAG-02): a sharpening row shows its own view (also while Amount is 0).
            if let variant = activeVariant, let record, let view = target.sharpenDiagnostic {
                return DiagnosticContext(
                    assetID: record.assetID, variantID: variant, controlID: target.controlID,
                    gestureID: tracker.active?.id.uuid ?? UUID(), kind: view.label,
                    transientGeneration: generation, zoom: zoom, sharpen: view
                )
            }
            // S17d (document 28): a Defringe row shows the selection field of its own colour (also
            // while that colour's Amount is 0). ADR-096: never while Defringe is inert (the row is unavailable).
            if let variant = activeVariant, let record, let view = target.defringeDiagnostic, target.isAvailable {
                return DiagnosticContext(
                    assetID: record.assetID, variantID: variant, controlID: target.controlID,
                    gestureID: tracker.active?.id.uuid ?? UUID(), kind: view.label,
                    transientGeneration: generation, zoom: zoom, defringe: view
                )
            }
            guard let variant = activeVariant, let record, let clipping = target.clippingDiagnostic, target.isAvailable else { return nil }
            return DiagnosticContext(
                assetID: record.assetID, variantID: variant, controlID: target.controlID,
                gestureID: tracker.active?.id.uuid ?? UUID(), kind: clipping.label,
                transientGeneration: generation, zoom: zoom, clipping: clipping
            )
        }
        guard changed else { return }
        diagnosticActive = diagnostic.state.isActive
        ledger?.record("diagnostic", ["active": diagnosticActive, "event": "\(event)", "gen": generation,
                                      "control": diagnostic.state.context?.controlID ?? "", "diag": diagnosticKind.description])
        if diagnosticActive, let context = diagnostic.state.context {
            NSAccessibility.post(element: row(for: control ?? diagnosticControl), notification: .announcementRequested, userInfo: [
                .announcement: "\(context.kind) preview", .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
        }
        updatePreviewLabel()
        // On exit, the latest valid normal frame returns at once; otherwise render.
        if !diagnosticActive, let frame = lastNormalFrame,
           PresentationRule.decide(frame.identity, current: presentationState, onScreen: nil) == .present {
            present(frame, request: nil)
        } else {
            requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "diagnostic")
        }
    }

    func sliderRow(_ row: SliderRowView, didBegin interaction: SliderInteraction, optionHeld: Bool, timestamp: TimeInterval) {
        let control = self.control(for: row)
        guard beginGesture(interaction == .pointer ? .pointer : .keyboard, control: control) else { return }
        applyDiagnostic(interaction == .pointer ? .pointerDown(option: optionHeld) : .keyStep(option: optionHeld), control: control)
    }

    func sliderRow(_ row: SliderRowView, didChange value: Int, timestamp: TimeInterval) {
        let signpost = AppSignposts.main.beginInterval("sliderChange")
        defer { AppSignposts.main.endInterval("sliderChange", signpost) }
        let control = self.control(for: row)
        // No gesture on this row (the photo's record is still loading): refused visibly.
        guard let active = tracker.active, active.control == control else {
            row.setValue(self.value(of: control))
            return
        }
        let flags = NSEvent.modifierFlags
        setValue(value, of: control, timestamp: timestamp)
        let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        ledger?.record("value", [
            "ev": exposure.ev, "inputTs": timestamp, "ackMs": (now - timestamp) * 1000,
            "shift": flags.contains(.shift), "option": flags.contains(.option), "gesture": tracker.active?.id.description ?? "none",
            "control": control.controlID, "value": self.value(of: control),
        ])
    }

    func sliderRow(_ row: SliderRowView, didEnd interaction: SliderInteraction, commit: Bool) {
        // A row whose gesture was already ended by another row's begin has nothing to end.
        if tracker.active?.control == control(for: row) { endGesture(commit: commit) }
        applyDiagnostic(commit ? (interaction == .pointer ? .pointerUp : .optionReleased) : .escape)
    }

    func sliderRow(_ row: SliderRowView, optionDidChange held: Bool, duringInteraction: Bool) {
        ledger?.record("modifier", ["option": held, "duringInteraction": duringInteraction, "control": control(for: row).controlID])
        if held {
            if duringInteraction { applyDiagnostic(.optionPressedDuringGesture, control: control(for: row)) }
        } else {
            applyDiagnostic(.optionReleased)
        }
    }

    func sliderRow(_ row: SliderRowView, didEnterValue value: Int) {
        let control = self.control(for: row)
        guard beginGesture(.text, control: control) else { return }
        setValue(value, of: control, timestamp: NSApp.currentEvent?.timestamp)
        endGesture(commit: true)
    }

    func sliderRowDidRequestReset(_ row: SliderRowView) {
        let control = self.control(for: row)
        // S08: a white balance reset returns that number to As Shot, and removes the operation
        // when both numbers are then the As-Shot pair (a single-shot command).
        if case .whiteBalance(let field) = control { return resetWhiteBalance(field) }
        guard value(of: control) != row.configuration.defaultValue, beginGesture(.reset, control: control) else { return }
        setValue(row.configuration.defaultValue, of: control, timestamp: NSApp.currentEvent?.timestamp)
        endGesture(commit: true)
    }

    func sliderRowDidToggleDiagnostic(_ row: SliderRowView) {
        applyDiagnostic(.accessibilityToggle, control: control(for: row))
    }

    func sliderRow(_ row: SliderRowView, focusDidChange focused: Bool) {
        if !focused {
            if tracker.active?.control == control(for: row) { endGesture(commit: true) }
            applyDiagnostic(.focusLost)
        }
    }

    func sliderRowDidPressEscape(_ row: SliderRowView) {
        _ = escapeWithoutGesture()
    }

    func sliderRowDidSelect(_ row: SliderRowView) {
        guard selectedSlider !== row else { return }
        selectedSlider?.setSelected(false)
        selectedSlider = row
        ledger?.record("sliderSelection", ["control": row.configuration.controlID])
    }

    // MARK: Auto Tone (S09; `⌘U`, Photo ▸ Develop Settings ▸ Auto Tone)

    /// Why Auto Tone cannot run now (the menu item and the button are disabled with it), or nil.
    var autoToneDisabledReason: String? {
        guard activeVariant != nil else { return "Open a photo in Develop to use Auto Tone" }
        if cropTool.isActive { return Self.cropActiveReason }
        if let reason = exposureDisabledReason { return reason.replacingOccurrences(of: "Exposure", with: "Auto Tone") }
        // An accurate frame is on screen (observable, so the Auto button follows it): the fit surface exists.
        if (presentedQuality != .fit && presentedQuality != .full) || exactFrameVariant != activeVariant || !exactSurfaceReady {
            return "Auto Tone is available when the photo has finished loading"
        }
        if autoToneRunning { return "Auto Tone is running" }
        return edits.editBlockedReason(for: activeVariant)
    }

    /// Auto Tone on the active photo (OP-AUTO-1): Exposure, Highlights, Shadows, Whites and Blacks
    /// from the photo's own statistics, committed as **one** revision ("Auto Tone"); a result
    /// equal to the shown values creates none. Contrast is set to 0. A single-shot command, not a
    /// gesture: no checkpoint.
    func autoTone(source: String) {
        endInteractionWithCommit()
        guard autoToneDisabledReason == nil, fitReady, let variant = activeVariant, let handle, let record else {
            toneNote = autoToneDisabledReason ?? ""
            ledger?.record("autoToneRefused", ["reason": autoToneDisabledReason ?? "notReady", "source": source])
            return NSSound.beep()
        }
        autoToneRunning = true
        toneNote = ""
        let serial = openSerial
        let timestamp = NSApp.currentEvent?.timestamp
        ledger?.record("autoToneRequested", ["variant": variant.description, "source": source])
        let service = self.service
        let analyzed = values
        let overrides = values.providerOverrides
        let run = AutoToneRun(openSerial: serial, variant: variant, overrides: overrides, look: values.cameraLook)
        Task { [weak self] in
            let outcome: Result<AutoToneResult, PhotoError>
            do {
                // S08 (C-8): the analysis of the decode with the shown white balance.
                // S18a (analysis node v3): after the shown camera look.
                outcome = .success(try await service.autoTone(handle, values: analyzed))
            } catch {
                outcome = .failure((error as? PhotoError) ?? PhotoError(.resourceUnavailable, safeDiagnostic: "Auto Tone failed"))
            }
            guard let self else { return }
            self.autoToneRunning = false
            // The photo changed while the analysis ran: nothing is applied to another photo. B1-A review
            // item 1 (C-8): nor to another white balance: the analysis is of the decode with the overrides
            // shown when it started, so a white balance changed meanwhile drops the result. Lease 12
            // (orchestrator): nor to another camera look / profile (the analysis runs after the shown look).
            if let reason = run.dropReason(openSerial: self.openSerial, activeVariant: self.activeVariant,
                                           gestureActive: self.tracker.active != nil, overrides: self.values.providerOverrides,
                                           look: self.values.cameraLook) {
                switch reason {
                case .providerOverridesChanged:
                    self.toneNote = "Auto Tone: the white balance changed during the analysis; nothing was applied"
                case .cameraLookChanged:
                    self.toneNote = "Auto Tone: the profile changed during the analysis; nothing was applied"
                case .photoOrGesture:
                    break
                }
                self.ledger?.record("autoToneDropped", ["variant": variant.description, "source": source, "reason": reason.rawValue])
                return
            }
            switch outcome {
            case .failure(let error):
                self.toneNote = "Auto Tone could not analyze this photo (\(error.code.rawValue))"
                self.ledger?.record("autoToneFailed", ["variant": variant.description, "code": error.code.rawValue])
                NSSound.beep()
            case .success(let result):
                self.applyAutoTone(result, variant: variant, record: record, timestamp: timestamp, source: source)
            }
        }
    }

    private func applyAutoTone(_ result: AutoToneResult, variant: VariantID, record: DevelopSourceRecord, timestamp: TimeInterval?,
                               source: String) {
        var fields: [String: any Sendable] = [
            "variant": variant.description, "source": source, "algorithm": AutoToneResult.algorithmVersion,
            "hundredths": result.exposure.hundredths,
            "tone": [result.tone.contrast, result.tone.highlights, result.tone.shadows, result.tone.whites, result.tone.blacks],
        ]
        if let data = try? JSONEncoder().encode(result.report), let object = try? JSONSerialization.jsonObject(with: data) {
            fields["report"] = JSONValue(object)
        }
        guard result.exposure != exposure || result.tone != tone else {
            // Idempotent (C-8): the same values again are no revision.
            fields["applied"] = false
            ledger?.record("autoTone", fields)
            toneNote = "Auto Tone: no change"
            return
        }
        let gesture = GestureID()
        let ticket = edits.submit(
            .applyAutoTone(result.exposure, result.tone), to: variant,
            gesture: editReference(gesture, kind: .command)
        )
        fields["applied"] = ticket != nil
        fields["command"] = ticket?.commandID.description ?? "refused"
        fields["newRevision"] = ticket?.newRevisionID?.description ?? ""
        ledger?.record("autoTone", fields)
        guard ticket != nil else {
            toneNote = "Auto Tone was not applied: \(edits.editBlockedReason(for: variant) ?? "the edit was refused")"
            refreshSliderAvailability()
            return NSSound.beep()
        }
        values.exposure = result.exposure
        values.basicTone = result.tone
        slider.setValue(exposure.hundredths)
        for (field, row) in toneRows { row.setValue(tone[field]) }
        recipeHash = transientHash(record: record)
        requestRender(timestamp: timestamp, cause: "autoTone")
    }

    // MARK: White balance (S08: the mode menu, resets, the selector `W`, Auto `⇧⌘U`)

    /// The note under the white balance rows: why the controls are unavailable for this photo
    /// (the provider has no kelvin white balance), else the last message (a rejected pick, a
    /// limit reached); nil when there is nothing to say.
    var whiteBalanceNoteText: String? {
        if activeVariant != nil, let reason = whiteBalanceDisabledReason, reason != DevelopStatusText.whiteBalanceInspecting,
           exposureDisabledReason == nil {
            return reason
        }
        return whiteBalanceNote.isEmpty ? nil : whiteBalanceNote
    }

    /// One white balance command outside a slider gesture (a row's reset, "As Shot", a pick):
    /// **one** revision through the durable path, then the surface of the new decode is
    /// materialized while the last frame stays on screen.
    private func commitWhiteBalance(_ setting: WhiteBalanceSetting, change: WhiteBalanceChange, kind: EditGestureKind, source: String) {
        endRowInteractions()
        endGesture(commit: true)
        guard let variant = activeVariant, let record, whiteBalanceDisabledReason == nil, exposureDisabledReason == nil else {
            return NSSound.beep()
        }
        let before = whiteBalanceLedgerValue
        let ticket = edits.submit(
            .setWhiteBalance(setting, change), to: variant,
            gesture: editReference(GestureID(), kind: kind)
        )
        var fields: [String: any Sendable] = [
            "variant": variant.description, "gestureKind": kind.rawValue, "control": "wb.\(change.rawValue)", "change": change.rawValue,
            "source": source, "beforeWB": before, "command": ticket?.commandID.description ?? "refused",
            "newRevision": ticket?.newRevisionID?.description ?? "",
        ]
        guard ticket != nil else {
            fields["afterWB"] = before
            ledger?.record("whiteBalanceCommand", fields)
            whiteBalanceNote = "White balance was not changed: \(edits.editBlockedReason(for: variant) ?? "the edit was refused")"
            refreshSliderAvailability()
            return NSSound.beep()
        }
        values.whiteBalance = setting
        showWhiteBalanceRows()
        fields["afterWB"] = whiteBalanceLedgerValue
        ledger?.record("whiteBalanceCommand", fields)
        recipeHash = transientHash(record: record)
        requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "whiteBalance")
    }

    /// A row's reset (double-click on the label or thumb, the context menu, the accessibility
    /// action): operator sheet 1.2.
    private func resetWhiteBalance(_ field: WhiteBalanceField) {
        guard let asShot = asShotWhiteBalance, whiteBalanceDisabledReason == nil else { return }
        let target = whiteBalance.resetting(field, asShot: asShot)
        guard target != whiteBalance else { return } // already at its As-Shot value: nothing to do
        whiteBalanceNote = ""
        commitWhiteBalance(target, change: field == .temperature ? .temperature : .tint, kind: .reset, source: "reset")
    }

    /// The "WB:" menu. As Shot removes the operation (one revision "White Balance: As Shot");
    /// choosing it when it is already As Shot does nothing (the menu shows the check mark).
    /// Custom is a state reached by changing a number or picking; Auto is `autoWhiteBalance`.
    func selectWhiteBalanceMode(_ mode: WhiteBalancePopupMode, source: String) {
        switch mode {
        case .asShot:
            guard !whiteBalance.isIdentity else { return }
            whiteBalanceNote = ""
            commitWhiteBalance(.asShot, change: .asShot, kind: .command, source: source)
        case .auto:
            autoWhiteBalance(source: source)
        case .custom:
            return
        }
    }

    /// Why Auto white balance cannot run. Never nil in this build: AWB-v1 is not implemented and
    /// stays disabled in Beta 1 (ADR-150 item 14).
    var autoWhiteBalanceDisabledReason: String? {
        WhiteBalanceFeatures.autoQualified ? "Auto white balance is not part of this build" : WhiteBalanceFeatures.autoUnavailableReason
    }

    /// `⇧⌘U`, the Auto button and the menu's Auto item. All three are disabled with the reason;
    /// this is the backstop behind them: it says why and changes nothing.
    func autoWhiteBalance(source: String) {
        let reason = autoWhiteBalanceDisabledReason ?? WhiteBalanceFeatures.autoUnavailableReason
        whiteBalanceNote = reason
        ledger?.record("autoWhiteBalanceRefused", ["reason": reason, "source": source])
        NSSound.beep()
    }

    /// Why the white balance selector cannot be used now, or nil. **The single flag**
    /// `WhiteBalanceFeatures.pickerQualified` decides whether it ships enabled; under the UI-test
    /// guard the acceptance run may enable it (`whiteBalancePickerUnderTest`).
    var whiteBalancePickerDisabledReason: String? {
        guard WhiteBalanceFeatures.pickerQualified || whiteBalancePickerUnderTest else { return WhiteBalanceFeatures.pickerUnqualifiedReason }
        guard activeVariant != nil else { return "Open a photo in Develop to use the white balance selector" }
        // Batch B1-C integration with S16: one canvas tool at a time. The crop tool owns the canvas
        // (its overlay takes every pointer event, and the rows are disabled while it is open).
        if cropTool.isActive { return Self.cropActiveReason }
        if let reason = exposureDisabledReason { return reason.replacingOccurrences(of: "Exposure", with: "The white balance selector") }
        if let reason = whiteBalanceDisabledReason { return reason }
        // The measured surface must be the one on screen: an accurate frame of the shown white balance.
        if exactFrameVariant != activeVariant || !exactSurfaceReady {
            return "The white balance selector is available when the photo has finished loading"
        }
        if whiteBalancePickRunning { return "Measuring the picked area…" }
        return edits.editBlockedReason(for: activeVariant)
    }

    /// `W`, the eyedropper button and the menu item: enters or leaves picker mode. Never an edit.
    func toggleWhiteBalancePicker(source: String) {
        if whiteBalancePickerActive { return exitWhiteBalancePicker(reason: source) }
        if let reason = whiteBalancePickerDisabledReason {
            whiteBalanceNote = reason
            ledger?.record("whiteBalancePicker", ["active": false, "refused": reason, "source": source])
            return NSSound.beep()
        }
        endInteractionWithCommit()
        applyDiagnostic(.panelChanged)
        // Batch B1-B integration with S10/S11: one canvas tool at a time. The targeted adjustment
        // tool owns the pointer while it is on, so the selector's click would never arrive.
        if targetedMode != nil { setTargetedMode(nil, source: "whiteBalancePicker") }
        // S17d: one canvas tool at a time: the fringe color selector leaves (neither is an edit).
        exitFringeSelector(reason: "whiteBalancePicker")
        whiteBalanceNote = ""
        whiteBalancePickerActive = true
        canvas.pickerActive = true
        ledger?.record("whiteBalancePicker", ["active": true, "source": source, "gen": generation])
        updateCanvasAccessibility()
    }

    /// Leaves picker mode (Escape, `W`, a pick, a photo or workspace change). Never an edit.
    func exitWhiteBalancePicker(reason: String) {
        guard whiteBalancePickerActive else { return }
        whiteBalancePickerActive = false
        canvas.pickerActive = false
        ledger?.record("whiteBalancePicker", ["active": false, "source": reason, "gen": generation])
        updateCanvasAccessibility()
    }

    /// A click on the canvas in picker mode (operator sheet 1.3): the click is converted through
    /// the view transform to a normalized point of the oriented photo; the renderer measures the
    /// 5×5 source-pixel patch there, rejects a clipped or too dark one (a message, no revision,
    /// the selector stays active), and otherwise returns the provider's neutral for it. The
    /// result is stored as Custom integers in one revision "White Balance (picker)", and the
    /// selector dismisses itself (ADR-046 item 2).
    private func pickWhiteBalance(atDevicePoint point: CGPoint, timestamp: TimeInterval) {
        guard whiteBalancePickerActive, let variant = activeVariant, let handle, imageSize != nil else { return }
        if let reason = whiteBalancePickerDisabledReason {
            whiteBalanceNote = reason
            return NSSound.beep()
        }
        // Batch B1-C integration with S16: through the one canvas mapping, so the measured patch is
        // the source pixel the clicked pixel was resampled from, with or without a crop, an angle,
        // turns, a flip or a perspective (G-10). Nil outside the frame and on fill.
        guard let normalized = normalizedSourcePoint(atDevicePoint: point) else {
            whiteBalanceNote = WhiteBalancePickRejection.outsideImage.message
            ledger?.record("whiteBalancePick", ["variant": variant.description, "result": "rejected", "reason": WhiteBalancePickRejection.outsideImage.rawValue,
                                                "canvas": [Double(point.x), Double(point.y)], "inputTs": timestamp])
            return NSSound.beep()
        }
        whiteBalancePickRunning = true
        whiteBalanceNote = ""
        let serial = openSerial
        let overrides = values.providerOverrides
        let service = self.service
        ledger?.record("whiteBalancePickRequested", ["variant": variant.description, "u": normalized.x, "v": normalized.y, "inputTs": timestamp,
                                                     "zoom": zoom.rawValue])
        Task { [weak self] in
            let outcome: Result<WhiteBalancePick, PhotoError>
            do {
                outcome = .success(try await service.pickWhiteBalance(handle, overrides: overrides, at: normalized))
            } catch {
                outcome = .failure((error as? PhotoError) ?? PhotoError(.resourceUnavailable, safeDiagnostic: "the pick failed"))
            }
            guard let self else { return }
            self.whiteBalancePickRunning = false
            // The photo or its white balance changed while the pick ran: nothing is applied.
            guard self.openSerial == serial, self.activeVariant == variant, self.tracker.active == nil,
                  self.values.providerOverrides == overrides
            else { return }
            var fields: [String: any Sendable] = ["variant": variant.description, "u": normalized.x, "v": normalized.y, "inputTs": timestamp]
            func patchFields(_ patch: WhiteBalancePatch?) {
                guard let patch else { return }
                fields["patchCenter"] = [patch.centerX, patch.centerY]
                fields["patchMean"] = patch.mean
                fields["patchLuminance"] = patch.luminance
                fields["patchSamples"] = patch.samples
                fields["patchClippedSamples"] = patch.clippedSamples
            }
            switch outcome {
            case .failure(let error):
                self.whiteBalanceNote = "The white balance could not be measured (\(error.code.rawValue))"
                fields["result"] = "failed"
                fields["code"] = error.code.rawValue
                self.ledger?.record("whiteBalancePick", fields)
                NSSound.beep()
            case .success(.rejected(let reason, let patch)):
                // A message and no revision; the selector stays active for another click.
                self.whiteBalanceNote = reason.message
                fields["result"] = "rejected"
                fields["reason"] = reason.rawValue
                patchFields(patch)
                self.ledger?.record("whiteBalancePick", fields)
                NSSound.beep()
            case .success(.neutral(let temperature, let tint, let patch)):
                let picked = WhiteBalanceSetting.fromPick(temperature: temperature, tint: tint)
                fields["result"] = "neutral"
                fields["providerTemperature"] = temperature
                fields["providerTint"] = tint
                fields["temperature"] = picked.setting.temperature ?? 0
                fields["tint"] = picked.setting.tint ?? 0
                fields["clamped"] = picked.clamped
                patchFields(patch)
                let unchanged = picked.setting == self.whiteBalance
                fields["applied"] = !unchanged
                self.ledger?.record("whiteBalancePick", fields)
                // The selector dismisses itself after a pick.
                self.exitWhiteBalancePicker(reason: "picked")
                if unchanged {
                    self.whiteBalanceNote = "White balance: no change"
                } else {
                    self.commitWhiteBalance(picked.setting, change: .picker, kind: .command, source: "picker")
                    if picked.clamped { self.whiteBalanceNote = WhiteBalanceSetting.limitReachedNote }
                }
            }
        }
    }

    // MARK: Clipping indicators (`J`) and the histogram (S09)

    /// Toggles the persistent clipping indicators (a view preference; never an edit).
    func toggleClipIndicators(source: String) {
        clipIndicatorsOn.toggle()
        preferences?.set(clipIndicatorsOn, forKey: Self.clipIndicatorsKey)
        ledger?.record("clipIndicators", ["on": clipIndicatorsOn, "source": source, "gen": generation])
        updateCanvasAccessibility()
        // The last frame without indicators returns at once when it still matches.
        if !clipIndicatorsOn, let frame = lastNormalFrame, !frame.identity.clipIndicators,
           PresentationRule.decide(frame.identity, current: presentationState, onScreen: nil) == .present {
            present(frame, request: nil)
        } else {
            requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "clipIndicators")
        }
    }

    /// `[contrast, highlights, shadows, whites, blacks]` for the ledgers.
    private var toneLedgerValue: [Int] { [tone.contrast, tone.highlights, tone.shadows, tone.whites, tone.blacks] }

    /// The histogram follows presented frames: at most 10 per second while frames keep arriving
    /// (a drag), and always one for the last frame (the settled one). It shows the final graph
    /// output of the frame's recipe values on the whole image, never the Option map or the
    /// `J` overlay.
    private func scheduleHistogram(for request: RenderRequest) {
        histogramPending = request
        pumpHistogram()
    }

    /// One computation at a time; it takes the newest waiting frame when it starts, so a frame
    /// that arrives during a computation is never lost and none is computed twice.
    private func pumpHistogram() {
        guard !histogramRunning, histogramPending != nil else { return }
        histogramRunning = true
        let delay = histogramThrottle.submit(at: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9)
        let service = self.service
        Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(Int((delay * 1000).rounded(.up)))) }
            guard let self else { return }
            guard let request = self.histogramPending else {
                self.histogramRunning = false
                return
            }
            self.histogramPending = nil
            let started = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
            self.histogramThrottle.started(at: started)
            let data = await service.histogram(request)
            if let data, self.activeVariant == request.variantID {
                self.histogram = data
                self.histogramFrame = String(request.requestID.uuidString.prefix(8))
                self.ledger?.record("histogram", [
                    "request": request.requestID.uuidString, "variant": request.variantID.description, "samples": data.sampleCount,
                    "width": data.width, "height": data.height, "highlightClipped": data.highlightClipped,
                    "shadowClipped": data.shadowClipped, "highlightPixels": data.highlightClippedPixels,
                    "shadowPixels": data.shadowClippedPixels, "nonFinite": data.nonFiniteSamples,
                    "red": data.red, "green": data.green, "blue": data.blue, "ev": request.values.exposure.ev,
                    "tone": [request.values.basicTone.contrast, request.values.basicTone.highlights, request.values.basicTone.shadows,
                         request.values.basicTone.whites, request.values.basicTone.blacks],
                    // When this computation started (the throttle's own clock): the rate rule (at most 10
                    // per second) is about starts; the record itself is written when the computation ends.
                    "started": started,
                ])
            }
            self.histogramRunning = false
            self.pumpHistogram()
        }
    }

    // MARK: Saved head previews (D4-14)

    /// An accurate fit frame of exactly the **Saved** head (the persisted record's hash, not a
    /// pending or failed edit) fills the disk preview cache once per head hash; the grid then
    /// shows it (rendered thumbnails only for Saved heads).
    private func storePreviewsIfSavedHead(_ identity: FrameIdentity) {
        guard presetPreview == nil, identity.quality == .fit, identity.approximation == .none, zoom == .fit, identity.diagnostic == .none, let record,
              identity.recipeHash == record.headRecipeHash, identity.variantID == record.variantID,
              !storedPreviews.contains(record.headRecipeHash)
        else { return }
        storedPreviews.insert(record.headRecipeHash)
        renderedThisSession.insert(record.variantID)
        let catalogID = self.catalogID
        Task { await coordinator.storePreviews(record: record, catalogID: catalogID) }
    }

    // MARK: Presets (S22a): transient hover preview and apply

    /// What the canvas renders: the previewed preset's exposure while a preview is shown, else the
    /// photo's own (possibly unsaved) value.
    private var renderedExposure: ExposureValue { renderValues.exposure }

    /// The active photo as a preset destination (per-photo dependencies: camera model, a rendered
    /// file, the decoder that renders it), once its record is loaded.
    var presetDestination: PresetDestination? {
        record.map { record in
            PresetDestination(
                cameraModel: record.model, isRenderedFile: isRenderedSource,
                renderingDecoder: inspection?.inspection.renderingDecoder(for: record.recipe?.providerConfig)
            )
        }
    }

    /// The active photo's frame for a preset (E-LRP batch 2, crs-map/7): its oriented size and the orientation that
    /// shows its sensor frame, where Lightroom keeps a preset's crop and Transform numbers. Nil before the photo's
    /// size is known (the preset then applies them in the displayed frame, as before).
    var presetFrame: PresetApplyFrame? {
        if let inspection, inspection.inspection.nativeWidth > 0, let handle {
            return PresetApplyFrame(storedWidth: inspection.inspection.nativeWidth, storedHeight: inspection.inspection.nativeHeight,
                                    orientation: handle.orientation)
        }
        if let record, record.declaredWidth > 0, record.declaredHeight > 0 {
            return PresetApplyFrame(storedWidth: record.declaredWidth, storedHeight: record.declaredHeight,
                                    orientation: ExifOrientation(normalizing: record.orientation))
        }
        return nil
    }

    /// The active photo's predicted head recipe (the base a preset would be applied to).
    var presetBaseRecipe: DevelopRecipe? {
        guard let variant = activeVariant else { return nil }
        return edits.predictedRecipe(for: variant) ?? record?.recipe
    }

    /// Why a preset cannot be previewed or applied on the active photo now, or nil.
    var presetBlockedReason: String? {
        guard activeVariant != nil else { return "Open a photo to use presets" }
        // Batch B1-F integration with S16: an open crop tool session is one gesture on the durable
        // path and owns the canvas (the rows, Auto Tone and the white balance selector wait for it
        // in the same way). A preset is neither previewed nor applied until it is finished.
        if cropTool.isActive { return Self.cropActiveReason }
        if let reason = exposureDisabledReason {
            // The photo's own state ("… can't decode this RAW", "the original changed since import").
            return reason.replacingOccurrences(of: "Exposure is", with: "Presets are")
        }
        return edits.editBlockedReason(for: activeVariant)
    }

    /// Shows the head recipe plus `delta` on the canvas, transiently. Nothing is submitted,
    /// checkpointed or stored; the frame is keyed by the transient recipe's own hash, so it can
    /// never be taken for the Saved head. Returns false when no preview can be shown now (a
    /// gesture, the crop tool or the Option diagnostic is active, or the photo cannot be rendered).
    @discardableResult
    func beginPresetPreview(_ delta: PresetRecipeDelta, banner: String) -> Bool {
        guard isWorkspaceVisible, let record, let variant = activeVariant, tracker.active == nil, !diagnosticActive,
              !cropTool.isActive, sourceState.allowsRendering, exposureDisabledReason == nil
        else { return false }
        presetPreview = delta
        presetPreviewBanner = banner
        recipeHash = transientHash(record: record)  // rehearsal: renderValues carry the preview
        ledger?.record("presetPreview", [
            "state": "begin", "variant": variant.description, "gen": generation, "ev": renderedExposure.ev,
            "recipe8": recipeHash.map { String($0.hex.prefix(8)) } ?? "none",
        ])
        requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "presetPreview")
        return true
    }

    /// Ends the preset preview and shows the photo's own frame again. `notify` is false when the
    /// panel itself ended it.
    func endPresetPreview(reason: String, notify: Bool = true) {
        guard presetPreview != nil else { return }
        presetPreview = nil
        presetPreviewBanner = ""
        if let record { recipeHash = transientHash(record: record) }
        ledger?.record("presetPreview", [
            "state": "end", "reason": reason, "variant": activeVariant?.description ?? "none", "gen": generation, "ev": exposure.ev,
            "recipe8": recipeHash.map { String($0.hex.prefix(8)) } ?? "none",
        ])
        requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "presetPreviewEnded")
        if notify { onPresetPreviewEnded?() }
    }

    /// Applies a preset to the active photo: one `develop.applyPreset` command through the durable
    /// path (one revision, one history step, ⌘Z steps back). Nil when it was refused; nothing
    /// changed then.
    func applyPreset(_ application: PresetApplication) -> CommandTicket? {
        endPresetPreview(reason: "apply", notify: false)
        endRowInteractions()  // rehearsal: every row's gesture (was the Exposure slider only)
        endGesture(commit: true)
        guard let variant = activeVariant, let record, presetBlockedReason == nil else { return nil }
        let ticket = PresetApplyCoordinator.submit(application, to: variant, pin: currentPin, lightroomProxy: isLightroomProxy, through: edits)
        ledger?.record("presetApply", [
            "variant": variant.description, "command": ticket?.commandID.description ?? "refused",
            "newRevision": ticket?.newRevisionID?.description ?? "", "preset": application.presetID.description,
            "version": application.versionID.description, "source": application.sourceHash.hex, "capability": application.capabilityHash.hex,
            "mode": application.mode.rawValue, "rows": application.appliedRowIDs, "hundredths": application.delta.exposure?.hundredths ?? Int.min,
        ])
        guard ticket != nil else { return nil }
        // The preset's recipe is predicted when its command is queued (``followQueuedPreset``),
        // which shows it before the commit lands; its acknowledgement follows (Saving… → Saved).
        // Until then the head as it was (the hover preview has just ended).
        if let predicted = edits.predictedRecipe(for: variant) { show(predicted) }
        recipeHash = transientHash(record: record)
        requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "presetApply")
        return ticket
    }

    /// S22a campaign (lease 12): a queued preset command on the active photo shows its predicted
    /// head (sliders and the canvas request) at once (``QueuedPresetDisplay``).
    private func followQueuedPreset(_ event: DurableEditController.Event) {
        guard let variant = queuedPresetDisplay.observe(event, active: activeVariant),
              let recipe = edits.predictedRecipe(for: variant)
        else { return }
        ledger?.record("presetQueuedShown", ["variant": variant.description])
        predictedHeadChanged(variant, recipe: recipe)
    }

    // MARK: Durable edits (S05)

    /// Re-registers on every save-state change: toolbar, slider availability, ledger.
    private func observeSaveState() {
        withObservationTracking {
            _ = edits.saveState
            _ = edits.failure
            _ = edits.isReady
            _ = edits.keptForRecovery
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.saveStateDidChange()
                    self.observeSaveState()
                }
            }
        }
    }

    private func saveStateDidChange() {
        let state = edits.saveState
        onSaveStateChanged?(state)
        refreshSliderAvailability()
        ledger?.record("saveState", ["text": state.text, "value": state.accessibilityValue, "pending": edits.pendingCount])
    }

    /// Disables the slider while edits cannot be accepted (a save failure, a full queue, launch
    /// recovery), with the reason; otherwise the photo's own state decides.
    func refreshSliderAvailability() {
        // S16: one gesture at a time on the durable path: the rows wait while the crop tool is open.
        if cropTool.isActive {
            setRowsDisabled(reason: Self.cropActiveReason)
            return
        }
        if let reason = exposureDisabledReason {
            setRowsDisabled(reason: reason)
            return
        }
        // Never disable a row under an active gesture; the gesture's commit decides.
        guard tracker.active == nil, curveGesture.active == nil else { return }
        setRowsDisabled(reason: activeVariant == nil ? nil : edits.editBlockedReason(for: activeVariant))
    }

    /// The active photo's acknowledged flag, rating and label (S05a), when its record is loaded.
    var acknowledgedMetadata: PhotoMetadata? { record?.metadata }

    /// S05a: a batch moved these photos' heads (flags/ratings/labels; the recipe hash is
    /// unchanged): the active photo's record is read again so its next edit has the new base.
    func metadataAcknowledged(_ variants: Set<VariantID>) {
        guard let active = activeVariant, variants.contains(active) else { return }
        reloadRecord(active)
    }

    /// S20a: a develop batch (Paste, Sync, Reset, Auto Tone) or a Library undo/redo of one changed
    /// the Saved settings of these photos. The active photo's record is read again and, unless a
    /// gesture is in progress, its new settings are shown (slider, canvas); a pending newer edit of
    /// the photo stays ahead (its prediction is kept).
    func recipesAcknowledged(_ variants: Set<VariantID>) {
        guard let active = activeVariant, variants.contains(active) else { return }
        let serial = openSerial
        Task { [weak self] in
            guard let self, let query = await self.sessions.currentStore?.developQuery,
                  let fresh = try? await query.developSource(for: active),
                  self.openSerial == serial, self.activeVariant == active
            else { return }
            self.record = fresh
            self.edits.prepare(fresh)
            if let recipe = self.edits.predictedRecipe(for: active) ?? fresh.recipe {
                self.predictedHeadChanged(active, recipe: recipe)
            }
            if let onScreen = self.onScreen { self.storePreviewsIfSavedHead(onScreen) }
            self.updateCanvasAccessibility()
        }
    }

    /// A head move of `variant` was durably acknowledged: the active photo's record (and so
    /// the Saved head hash) is read again; the grid was refreshed by the composition root.
    func headAcknowledged(_ variant: VariantID, _ acknowledgement: EditAcknowledgement) {
        guard variant == activeVariant else { return }
        reloadRecord(variant)
    }

    private func reloadRecord(_ variant: VariantID) {
        let serial = openSerial
        Task { [weak self] in
            guard let self, let query = await self.sessions.currentStore?.developQuery,
                  let fresh = try? await query.developSource(for: variant),
                  self.openSerial == serial, self.activeVariant == variant
            else { return }
            self.record = fresh
            // S13: the recipe's pin decides which decoder renders the photo (Luminance noise reduction).
            if self.inspection != nil {
                self.refreshNoiseReductionAvailability()
                self.refreshSliderAvailability()
                self.refreshDecoderState()
            }
            // S04b: the saved head now renders with another decoder (a decoder update, its undo or
            // redo): the photo re-opens with it (never the old decoder under the new recipe).
            if let inspection = self.inspection, DecoderSelection.rendersDifferently(fresh.recipe?.providerConfig, than: inspection) {
                self.reopenForDecoderChange(fresh)
                return
            }
            // The transient values stay (a newer gesture or pending edit may be ahead).
            self.recipeHash = self.transientHash(record: fresh)
            if let onScreen = self.onScreen { self.storePreviewsIfSavedHead(onScreen) }
            self.updateCanvasAccessibility()
        }
    }

    /// Undo/redo was queued (or a failed edit discarded): the active photo shows the new
    /// predicted head at once; its acknowledgement follows.
    func predictedHeadChanged(_ variant: VariantID, recipe: DevelopRecipe) {
        guard variant == activeVariant, tracker.active == nil, !cropTool.isActive else { return }
        queuedPresetDisplay.shown(variant)
        endPresetPreview(reason: "history")
        let sizeBefore = shownSize
        show(recipe)
        // S04b: a predicted decoder change (update, undo, redo) holds rendering until it is saved
        // (``requestRender``); the banner follows the predicted pin.
        if inspection != nil { refreshDecoderState() }
        // S16: an undo, redo or batch may change the crop, and with it the shown frame's size.
        if sizeBefore?.width != shownSize?.width || sizeBefore?.height != shownSize?.height {
            generation += 1
            updateViewport()
        }
        toneNote = ""
        whiteBalanceNote = ""
        if let record { recipeHash = transientHash(record: record) }
        ledger?.record("predictedHead", ["variant": variant.description, "ev": exposure.ev, "tone": toneLedgerValue,
                                         "wb": whiteBalanceLedgerValue, "presence": presenceLedgerValue,
                                         "mixer": DevelopController.mixerLedgerValue(values.colorMixer),
                                         "curve": DevelopController.curveLedgerValue(values.toneCurve),
                                         "grade": DevelopController.gradeLedgerValue(values.colorGrade),
                                         "vignette": DevelopController.vignetteLedgerValue(values.postCropVignette),
                                         "grain": DevelopController.grainLedgerValue(values.grain)])
        requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "history")
    }

    // MARK: Pinned decoder (S04b)

    /// The canvas value's `decoder=` field: the decoder the photo renders with, `unavailable-<v>` for a
    /// pinned decoder this Mac does not offer, `none` before inspection.
    nonisolated static func decoderField(_ inspection: SourceInspection?) -> String {
        guard let inspection else { return "none" }
        if let unavailable = inspection.unavailableDecoder { return "unavailable-" + unavailable }
        return inspection.config?.decoderVersion ?? "none"
    }

    /// The active photo's decoder state from its inspection and the shown (predicted) recipe: the
    /// upgrade candidate (pinned decoder ≠ the file's current default) for the banner and command.
    private func refreshDecoderState() {
        guard let variant = activeVariant, let inspection else {
            decoderUpgrade = nil
            return
        }
        let recipe = edits.predictedRecipe(for: variant) ?? record?.recipe
        decoderUpgrade = DecoderUpgradeCandidate.make(recipe?.providerConfig, inspection: inspection.inspection)
        ledger?.record("decoderState", [
            "variant": variant.description, "pinned": recipe?.providerConfig.decoderVersion ?? "",
            "rendering": inspection.config?.decoderVersion ?? "", "unavailable": inspection.unavailableDecoder ?? "",
            "defaultDecoder": inspection.inspection.defaultDecoderVersion,
            "offered": inspection.inspection.supportedDecoderVersions.joined(separator: ","),
            "upgradeTo": decoderUpgrade?.targetVersion ?? "", "pinnedUnavailable": decoderUpgrade?.pinnedUnavailable ?? false,
        ])
    }

    /// The banner's text: the unavailable state, or the note that an older pinned decoder renders.
    var decoderBannerText: String? {
        guard let candidate = decoderUpgrade else { return decoderNote.isEmpty ? nil : decoderNote }
        return candidate.pinnedUnavailable
            ? DecoderUpgradeText.unavailable(candidate.pinnedVersion)
            : DecoderUpgradeText.pinnedOlder(pinned: candidate.pinnedVersion, current: candidate.targetVersion)
    }

    /// Why the update command is not available now, or nil.
    var decoderUpgradeDisabledReason: String? {
        guard activeVariant != nil else { return "Open a photo first" }
        // S19d-1: a rendered file (JPEG, HEIC, TIFF, PNG) has no RAW decoder to update.
        if isRenderedSource { return "This photo is not a camera RAW file" }
        guard decoderUpgrade != nil else { return "This photo already uses the current Apple RAW decoder" }
        return edits.decoderUpgradeBlockedReason ?? edits.editBlockedReason(for: activeVariant)
    }

    /// "Update to Apple RAW decoder N…" (the banner button and the Photo menu): confirms with the
    /// before note, then submits one decoder upgrade of the active photo (one history step).
    func upgradeDecoder(source: String) {
        endInteractionWithCommit()
        guard let variant = activeVariant, let candidate = decoderUpgrade, decoderUpgradeDisabledReason == nil,
              let from = DecoderPin((edits.predictedRecipe(for: variant) ?? record?.recipe)?.providerConfig)
        else {
            ledger?.record("decoderUpgradeRefused", ["variant": activeVariant?.description ?? "none", "source": source,
                                                     "reason": decoderUpgradeDisabledReason ?? "noPin"])
            return NSSound.beep()
        }
        let serial = openSerial
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Update this photo to Apple RAW decoder \(candidate.targetVersion)?"
        alert.informativeText = DecoderUpgradeText.lookMayChange(from: candidate.pinnedVersion, to: candidate.targetVersion)
        alert.addButton(withTitle: "Update").setAccessibilityIdentifier("develop.decoderUpgrade.confirm")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("develop.decoderUpgrade.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("develop.decoderUpgrade.alert")
        ledger?.record("decoderUpgradeAsked", ["variant": variant.description, "source": source, "from": candidate.pinnedVersion,
                                               "to": candidate.targetVersion, "pinnedUnavailable": candidate.pinnedUnavailable])
        Task { [weak self] in
            guard let self else { return }
            let response = await self.runAlert(alert, window: self.canvas.window)
            guard response == .alertFirstButtonReturn, self.openSerial == serial, self.activeVariant == variant else {
                self.ledger?.record("decoderUpgradeCancelled", ["variant": variant.description])
                return
            }
            let request = DecoderUpgradeRequest(
                variantID: variant, from: from, to: DecoderPin(providerID: candidate.providerID, decoderVersion: candidate.targetVersion)
            )
            let submission = self.edits.upgradeDecoder([request], scope: .active)
            self.ledger?.record("decoderUpgrade", [
                "variant": variant.description, "source": source, "from": candidate.pinnedVersion, "to": candidate.targetVersion,
                "command": submission.ticket?.commandID.description ?? "refused", "batch": submission.ticket?.batchID.description ?? "",
            ])
            guard submission.ticket != nil else { return NSSound.beep() }
            self.decoderNote = DecoderUpgradeText.updated(
                from: candidate.pinnedVersion, to: candidate.targetVersion, fromOffered: !candidate.pinnedUnavailable
            )
            self.refreshDecoderState()
        }
    }

    /// S04b: the Library plan: each frozen photo's decoder-upgrade candidate (records read from the
    /// catalog; availability-checked and inspected with its pin by the render coordinator, at
    /// prefetch priority). Photos without a candidate are absent.
    func decoderUpgradeCandidates(for variants: [VariantID]) async -> [VariantID: DecoderUpgradeCandidate] {
        guard let query = await sessions.currentStore?.developQuery else { return [:] }
        var records: [DevelopSourceRecord] = []
        for variant in variants {
            if let record = try? await query.developSource(for: variant) { records.append(record) }
        }
        return await coordinator.decoderUpgradeCandidates(for: records)
    }

    /// The saved head renders with another decoder than the one the photo was opened with: open
    /// it again (the coordinator inspects with the new pin). The last frame is dropped with the
    /// generation, so no frame of the old decoder is presented under the new recipe.
    private func reopenForDecoderChange(_ fresh: DevelopSourceRecord) {
        guard let variant = activeVariant, fresh.variantID == variant else { return }
        if zoom == .actualPixels { Task { await coordinator.leaveFullResolution() } }
        generation += 1
        fitReady = false
        fitConfigHash = nil
        pendingOverrides = nil
        wantedConfigCache = nil
        inspection = nil
        fullStatus = nil
        requestedRegion = nil
        setSourceState(.loading)
        ledger?.record("decoderReopen", ["variant": variant.description, "gen": generation,
                                         "pinned": fresh.recipe?.providerConfig.decoderVersion ?? ""])
        // Batch B1-C integration with S16: what the canvas renders (in an open crop tool its tool
        // view), as in the other two open contexts; a re-open never shows the cropped output
        // under the crop overlay.
        let context = DevelopOpenContext(generation: generation, values: renderValues, view: currentView(), display: display,
                                         catalogID: catalogID, inputTimestamp: nil)
        Task { await coordinator.open(fresh, context: context) }
    }

    /// Edit ▸ Undo / Redo (⌘Z / ⇧⌘Z): first ends any active gesture with commit, then queues
    /// the head move on the active photo's own history (ADR-040 item 1).
    func undoEdit() {
        endPresetPreview(reason: "undo")
        endInteractionWithCommit()
        guard let variant = activeVariant else { return NSSound.beep() }
        ledger?.record("undoRequested", ["variant": variant.description])
        edits.undo(variant)
    }

    func redoEdit() {
        endPresetPreview(reason: "redo")
        endInteractionWithCommit()
        guard let variant = activeVariant else { return NSSound.beep() }
        ledger?.record("redoRequested", ["variant": variant.description])
        edits.redo(variant)
    }

    var undoMenuStep: HistoryMenuStep { edits.undoStep(for: activeVariant) }
    var redoMenuStep: HistoryMenuStep { edits.redoStep(for: activeVariant) }

    // MARK: History and Snapshots panels (S20b; S20 brief section 3, ADR-051 item 2)

    /// Why a History click or a snapshot command is not accepted now (the panels show it as
    /// help text on disabled rows), or nil.
    var historyBlockedReason: String? {
        guard activeVariant != nil else { return "Open a photo first" }
        return edits.historyBlockedReason(for: activeVariant)
    }

    /// A click on a History step: first ends any active gesture with commit (as ⌘Z does), then
    /// queues one command that moves the head there as repeated ⌘Z or ⇧⌘Z would. Later steps
    /// dim and return with ⇧⌘Z until a new edit is made; ratings set after the step are undone
    /// with it. The planned step is decided from the persisted history once earlier commands
    /// are saved, so a click on the current step after a just-committed gesture undoes it.
    func moveHistory(to row: HistoryPanelRow) {
        endInteractionWithCommit()
        guard let variant = activeVariant, historyPanel.variantID == variant else { return NSSound.beep() }
        ledger?.record("historyClick", ["variant": variant.description, "revision": row.revisionID.description, "state": row.state.name,
                                        "steps": row.state.distance, "rowKind": row.kind.rawValue])
        edits.moveHistory(variant, to: row.revisionID)
    }

    /// ⌘N in Develop, the Snapshots "+" button and a History row's "Create Snapshot from This
    /// Step…" are available for an open photo whose changes can be saved.
    var canCreateSnapshot: Bool {
        activeVariant != nil && hasSourceRecord && historyBlockedReason == nil
    }

    /// Asks for a name (default: the local date and time) and creates a snapshot of the current
    /// settings, or of `revision` (a History step). Any active gesture is committed first, so the
    /// snapshot pins what the canvas shows. No history step; the photo is not changed.
    func newSnapshot(pinning revision: RevisionID? = nil) {
        endInteractionWithCommit()
        guard let variant = activeVariant, canCreateSnapshot, let window = canvas.window, window.attachedSheet == nil else {
            return NSSound.beep()
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = revision == nil ? "New Snapshot" : "New Snapshot from This Step"
        alert.informativeText = revision == nil
            ? "Saves the photo's current develop settings under a name. The photo and its history are not changed."
            : "Saves that step's develop settings under a name. The photo and its history are not changed."
        let create = alert.addButton(withTitle: "Create")
        create.setAccessibilityIdentifier("snapshot.new.create")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("snapshot.new.cancel")
        cancel.keyEquivalent = "\u{1b}"
        let field = NSTextField(string: SnapshotNames.defaultName(at: Date()))
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 22)
        field.placeholderString = "Snapshot name"
        field.setAccessibilityIdentifier("snapshot.new.name")
        field.setAccessibilityLabel("Snapshot name")
        // Create is enabled only for a name of 1…256 bytes (nothing is created otherwise).
        let validator = SnapshotNameValidator(button: create)
        field.delegate = validator
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.window.setAccessibilityIdentifier("snapshot.new")
        ledger?.record("snapshotSheet", ["variant": variant.description, "pinning": revision?.description ?? "head"])
        Task { [weak self] in
            guard let self else { return }
            let response = await self.runPanelAlert(alert, window: window)
            _ = validator // kept alive while the sheet is up
            guard response == .alertFirstButtonReturn, self.activeVariant == variant else { return }
            if self.edits.createSnapshot(of: variant, named: field.stringValue, pinning: revision) == nil { NSSound.beep() }
        }
    }

    /// A click (or Return) on a snapshot: its settings become a new history step, "Apply
    /// Snapshot X"; ⌘Z returns. The photo's flag, rating and label stay as they are.
    func applySnapshot(_ snapshot: SnapshotRecord) {
        endInteractionWithCommit()
        guard let variant = activeVariant, snapshot.variantID == variant else { return NSSound.beep() }
        ledger?.record("snapshotApplyRequested", ["variant": variant.description, "snapshot": snapshot.snapshotID.description])
        if edits.applySnapshot(snapshot.snapshotID, to: variant) == nil { NSSound.beep() }
    }

    /// Inline rename. False when the name is empty or longer than 256 bytes, or nothing can be saved now.
    @discardableResult
    func renameSnapshot(_ snapshot: SnapshotRecord, to name: String) -> Bool {
        guard let variant = activeVariant, snapshot.variantID == variant, SnapshotNames.normalized(name) != snapshot.name else { return false }
        let accepted = edits.renameSnapshot(snapshot.snapshotID, of: variant, to: name)
        if !accepted { NSSound.beep() }
        return accepted
    }

    /// "Update with Current Settings": the snapshot keeps its name and now holds what the canvas
    /// shows (any active gesture is committed first).
    func updateSnapshot(_ snapshot: SnapshotRecord) {
        endInteractionWithCommit()
        guard let variant = activeVariant, snapshot.variantID == variant else { return NSSound.beep() }
        if edits.updateSnapshot(snapshot.snapshotID, of: variant) == nil { NSSound.beep() }
    }

    /// Delete asks first (snapshot commands are on no undo list). The photo's history is kept.
    func requestDeleteSnapshot(_ snapshot: SnapshotRecord) {
        guard let variant = activeVariant, snapshot.variantID == variant, historyBlockedReason == nil,
              let window = canvas.window, window.attachedSheet == nil
        else { return NSSound.beep() }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete snapshot “\(snapshot.name)”?"
        alert.informativeText = "The photo's history is kept. Deleting a snapshot cannot be undone."
        let delete = alert.addButton(withTitle: "Delete")
        delete.setAccessibilityIdentifier("snapshot.delete.confirm")
        delete.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("snapshot.delete.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("snapshot.delete")
        Task { [weak self] in
            guard let self else { return }
            let response = await self.runPanelAlert(alert, window: window)
            guard response == .alertFirstButtonReturn, self.activeVariant == variant else { return }
            if !self.edits.deleteSnapshot(snapshot.snapshotID, of: variant) { NSSound.beep() }
        }
    }

    /// A sheet on the main window; returns once the sheet has gone (as the quit alerts do).
    private func runPanelAlert(_ alert: NSAlert, window: NSWindow) async -> NSApplication.ModalResponse {
        let response = await alert.beginSheetModal(for: window)
        for _ in 0..<40 where window.attachedSheet != nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        return response
    }

    /// The uitest ledger of the durable command path (commands, acknowledgements with
    /// latency, checkpoints, recovery). Opaque IDs only; no file names.
    private func recordEditEvent(_ event: DurableEditController.Event) {
        guard let ledger else { return }
        switch event {
        case let .submitted(command, variant, kind, label, hundredths):
            ledger.record("editSubmitted", ["command": command.description, "variant": variant.description, "commandKind": kind,
                                            "label": label, "hundredths": hundredths ?? Int.min])
        case let .queued(command, variant, kind, base, expected, newRevision, recipeHash):
            ledger.record("editQueued", ["command": command.description, "variant": variant.description, "commandKind": kind,
                                         "base": base.description, "expectedGeneration": expected, "newRevision": newRevision.description,
                                         "recipeHash": recipeHash?.hex ?? ""])
        case let .acknowledged(ack, kind, latency):
            ledger.record("editAcknowledged", ["command": ack.commandID.description, "variant": ack.variantID.description,
                                               "commandKind": kind, "revision": ack.revisionID.description, "sequence": ack.sequence.rawValue,
                                               "generation": ack.generation.rawValue, "recipeHash": ack.recipeHash.hex,
                                               "replayed": ack.replayed, "latencyMs": latency * 1000])
        case let .failed(command, code, diagnostic):
            ledger.record("editFailed", ["command": command?.description ?? "", "code": code.rawValue, "diagnostic": diagnostic])
        case .refused(let reason):
            ledger.record("editRefused", ["reason": reason])
        case let .checkpoint(gesture, variant, outcome, sequence):
            ledger.record("checkpoint", ["gesture": gesture.description, "variant": variant.description, "outcome": outcome,
                                         "checkpointSequence": sequence])
        case let .recovered(ack, gesture):
            ledger.record("recovered", ["gesture": gesture.description, "variant": ack.variantID.description,
                                        "revision": ack.revisionID.description, "sequence": ack.sequence.rawValue,
                                        "recipeHash": ack.recipeHash.hex])
        case let .discardedCheckpoint(gesture, variant, reason):
            ledger.record("checkpointDiscarded", ["gesture": gesture.description, "variant": variant.description, "reason": reason])
        case let .checkpointDeleteFailed(gesture, variant, code):
            ledger.record("checkpointDeleteFailed", ["gesture": gesture.description, "variant": variant.description, "code": code])
        case let .recoveryFailed(code, diagnostic):
            ledger.record("recoveryFailed", ["code": code.rawValue, "diagnostic": diagnostic])
        case .retried(let count):
            ledger.record("saveRetried", ["pending": count])
        case let .discarded(count, preserved, deleted):
            ledger.record("saveDiscarded", ["count": count, "preservedRecovery": preserved, "checkpointsDeleted": deleted])
        case let .nothingToChange(kind, variant):
            ledger.record("nothingToChange", ["commandKind": kind, "variant": variant.description])
        // S05a: batches carry their frozen targets (opaque IDs) for the independent V49 replay.
        case let .batchSubmitted(command, batch, role, field, value, scope, targets, label):
            ledger.record("batchSubmitted", ["command": command.description, "batch": batch.description, "role": role.rawValue,
                                             "field": field, "value": value, "scope": scope?.rawValue ?? "", "targets": targets.map(\.description),
                                             "count": targets.count, "label": label])
        case let .batchQueued(commands, batch, role, source, items, moves, targets):
            ledger.record("batchQueued", ["commands": commands.map(\.description), "command": commands.first?.description ?? "",
                                          "batch": batch.description, "role": role.rawValue, "sourceBatch": source?.description ?? "",
                                          "items": items, "predictedMoves": moves, "targets": targets.map(\.description)])
        case let .batchAcknowledged(batch, role, sequences, counts, latency, replayed):
            ledger.record("batchAcknowledged", ["batch": batch.description, "role": role.rawValue, "sequences": sequences,
                                                "counts": counts, "latencyMs": latency * 1000, "replayed": replayed])
        case let .metadataUnchanged(field, value, targets):
            ledger.record("metadataUnchanged", ["field": field, "value": value, "count": targets])
        // S20b: a history move names its step commands (the move's k events carry those IDs), so
        // the independent trace check (V42c) finds every event of the move.
        case let .historyMoveQueued(command, variant, direction, from, to, expected, steps, recipeHash):
            ledger.record("editQueued", ["command": command.description, "variant": variant.description,
                                         "commandKind": EditCommandKind.historyMove, "base": from.description, "expectedGeneration": expected,
                                         "newRevision": to.description, "recipeHash": recipeHash.hex, "direction": direction,
                                         "steps": steps.count, "commands": steps.map(\.description)])
        // Snapshot names are user text: only their length is recorded.
        case let .snapshotQueued(command, variant, kind, snapshot, revision, name):
            ledger.record("snapshotQueued", ["command": command.description, "variant": variant.description, "commandKind": kind,
                                             "snapshot": snapshot.description, "revision": revision?.description ?? "",
                                             "nameBytes": name?.utf8.count ?? 0])
        case let .snapshotAcknowledged(command, variant, kind, snapshot, sequence, latency):
            ledger.record("snapshotAcknowledged", ["command": command.description, "variant": variant?.description ?? "", "commandKind": kind,
                                                   "snapshot": snapshot.description, "sequence": sequence, "latencyMs": latency * 1000])
        // S20a: develop batches. Each committed chunk is a ledger event (the kill scenarios
        // anchor on it); the end carries the report's counts.
        case let .developChunkCommitted(command, batch, chunkIndex, sequence, counts, cancelled):
            ledger.record("developChunkCommitted", ["command": command.description, "batch": batch.description, "chunk": chunkIndex,
                                                    "sequence": sequence, "counts": counts, "cancelled": cancelled])
        case let .developBatchFinished(batch, kind, total, counts, cancelled, latency):
            ledger.record("developBatchFinished", ["batch": batch.description, "commandKind": kind, "total": total, "counts": counts,
                                                   "cancelled": cancelled, "latencyMs": latency * 1000])
        }
    }

    // MARK: Pointer probe (uitest only)

    /// Records every left-mouse down/up the app receives: window point, the view AppKit's
    /// hit-testing picks there (class, accessibility identifier) and, for the slider row and
    /// the filmstrip, their window frames. Evidence for pointer-delivery diagnoses (RU-3,
    /// RU-2/4/5/8); it observes and never consumes the event.
    private func startPointerProbe() {
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated { self?.recordPointer(event) }
            return event
        }
    }

    private func recordPointer(_ event: NSEvent) {
        guard let ledger, let window = event.window, let content = window.contentView else { return }
        let point = event.locationInWindow
        let hit = content.hitTest(content.convert(point, from: nil))
        var chain: [String] = []
        var view = hit
        while let current = view, chain.count < 6 {
            let identifier = current.accessibilityIdentifier()
            chain.append(identifier.isEmpty ? String(describing: type(of: current)) : "\(type(of: current))#\(identifier)")
            view = current.superview
        }
        func frame(_ view: NSView) -> [Double] {
            guard view.window === window else { return [] }
            let rect = view.convert(view.bounds, to: nil)
            return [rect.minX, rect.minY, rect.width, rect.height].map { Double($0) }
        }
        ledger.record("pointer", [
            "type": event.type == .leftMouseDown ? "down" : "up", "x": Double(point.x), "y": Double(point.y),
            "clickCount": event.clickCount, "modifiers": Int(event.modifierFlags.rawValue & NSEvent.ModifierFlags.deviceIndependentFlagsMask.rawValue),
            "hitChain": chain.joined(separator: " < "), "sliderFrame": frame(slider), "filmstripFrame": frame(filmstrip.scrollView),
            "sheet": window.attachedSheet != nil, "key": window.isKeyWindow,
        ])
    }

    // MARK: Heartbeat (uitest only)

    /// A 10 ms main-run-loop heartbeat: records stalls over 100 ms and the worst gap per
    /// 5 s window (brief 4.3; measured, not claimed).
    private func startHeartbeat() {
        heartbeatLast = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        heartbeatWindowStart = heartbeatLast
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.beat() }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    private func beat() {
        let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        let gap = now - heartbeatLast
        heartbeatLast = now
        heartbeatMaxGap = max(heartbeatMaxGap, gap)
        if gap > 0.1 {
            heartbeatStalls += 1
            // S07 (brief 5.3 step 3): each stall's own window, for the AX-vs-app attribution pass.
            ledger?.record("stall", ["t0": now - gap, "gapMs": gap * 1000])
        }
        if now - heartbeatWindowStart >= 5 {
            ledger?.record("heartbeat", ["maxGapMs": heartbeatMaxGap * 1000, "stallsOver100ms": heartbeatStalls,
                                         "windowSeconds": now - heartbeatWindowStart])
            heartbeatWindowStart = now
            heartbeatMaxGap = 0
            heartbeatStalls = 0
        }
    }

    // MARK: Refine on settle (S09b; ADR-063 item 1)

    /// Every issued request goes to the runner. Settled means no slider gesture is active: the
    /// request then stands for an open, a committed edit, undo/redo, paste, a resize or a
    /// display-state change, and its fit view is refined. A gesture tick is not settled and
    /// cancels the running refinement (within one band).
    private func noteRefine(_ request: RenderRequest) {
        // Batch B1-B integration with S10/S11: a point-curve gesture and a targeted drag are
        // gestures too. With only the slider tracker asked, every tick of those drags counted as
        // settled and started a full-resolution refinement that the next tick cancelled.
        // B1-A review item 4: note, settle and cancel go through the runner's one ordered channel, so a
        // cancel never overtakes an earlier note (separate Tasks have no order between them).
        refineRunner.send(.note(request, settled: !isEditGestureLive))
    }

    /// Whether an edit gesture is live: a slider row's (`tracker`), S11's point-curve gesture, or a
    /// targeted drag (S10 mixer, S11 curve). While one is, frames are drag frames: the fit view is
    /// not refined (S09b) and the full-resolution mask statistic is not computed (S13).
    ///
    /// Batch B1-C integration with S16: an open crop tool session is one gesture on the durable
    /// path (one history step for the whole session), and its handle, rotate, level and Angle
    /// drags issue a request per tick through ``geometryViewChanged(sizeChanged:timestamp:cause:)``
    /// without the slider tracker. Counted as settled, every tick would start a full-resolution
    /// refinement that the next tick cancels. The tool view (the whole frame under the overlay)
    /// is therefore not refined; the tool's end issues a settled request of the output frame,
    /// which is. (The Transform rows are slider rows: the tracker covers them.)
    private var isEditGestureLive: Bool {
        tracker.active != nil || curveGesture.active != nil || targeted.drag != nil || curveTargeted.drag != nil || cropTool.isActive
    }

    /// Batch B1-B integration: what the end of a slider gesture does for the settled frame
    /// (``endGesture(commit:)``), for the gestures that are not slider rows: the exact sharpening
    /// mask statistic of a 100 % frame that used the estimate (S13), then refine on settle (S09b;
    /// ADR-063: the settled fit view of a curve or targeted edit is refined like any other).
    private func settleAfterCanvasGesture() {
        guard !isEditGestureLive else { return }
        if onScreen?.approximation == .maskStatistic, let lastIssued { refineSharpenMask(for: lastIssued) }
        settleRefine()
    }

    /// The gesture ended on the last issued request (its recipe hash is the commit's).
    private func settleRefine() {
        guard let request = lastIssued, request.variantID == activeVariant, request.generation == generation,
              request.recipeHash == recipeHash
        else { return }
        refineRunner.send(.settle(request))
    }

    private func cancelRefine() {
        refineRunner.send(.cancel)
        if refining {
            refining = false
            updatePreviewLabel()
            beforeAfter.developRefineIdle()
        }
    }

    /// The runner's events: ledger records (which tier, how long, what was tried) and the refined
    /// frame, which goes through the same exact-match presentation rule as every frame.
    private func handleRefine(_ event: FitRefineEvent) {
        switch event {
        case .started(let request):
            refining = request.variantID == activeVariant
            ledger?.record("refineStarted", ["request": request.requestID.uuidString, "variant": request.variantID.description,
                                             "gen": request.generation, "recipe8": String(request.recipeHash.hex.prefix(8))])
            updatePreviewLabel()
        case let .finished(request, outcome):
            refining = false
            var fields: [String: any Sendable] = [
                "request": request.requestID.uuidString, "variant": request.variantID.description, "gen": request.generation,
                "recipe8": String(request.recipeHash.hex.prefix(8)), "tier": outcome.report.tier.rawValue,
                "seconds": outcome.report.seconds, "frameWidth": outcome.report.width, "frameHeight": outcome.report.height,
                "bands": outcome.report.bands, "footprintBytes": outcome.report.footprintBytes, "frame": outcome.frame != nil,
            ]
            if let data = try? JSONEncoder().encode(outcome.report.attempts), let object = try? JSONSerialization.jsonObject(with: data) {
                fields["attempts"] = JSONValue(object)
            }
            ledger?.record("refine", fields)
            if let frame = outcome.frame {
                present(frame, request: request)
            } else {
                updatePreviewLabel()
            }
            beforeAfter.developRefineIdle()
        case let .cancelled(request, seconds):
            refining = false
            ledger?.record("refineCancelled", ["request": request.requestID.uuidString, "seconds": seconds])
            updatePreviewLabel()
            beforeAfter.developRefineIdle()
        case let .failed(request, error):
            refining = false
            ledger?.record("refineFailed", ["request": request.requestID.uuidString, "code": error.code.rawValue])
            updatePreviewLabel()
            beforeAfter.developRefineIdle()
        }
    }
}

/// Wraps a JSON object (already validated by JSONSerialization) as a Sendable ledger value.
struct JSONValue: @unchecked Sendable {
    let object: Any

    init(_ object: Any) {
        self.object = object
    }
}

// MARK: - S10: Presence, the color mixer, the treatment and the Targeted Adjustment Tool

/// In this file because it uses Develop's render and gesture state. The rows' configurations, the
/// tab and panel types and the pending mouse-down are in `TargetedAdjustmentTool.swift`; the
/// panels are `Panels/PresenceSection.swift` and `Panels/ColorMixerPanel.swift`; the state machine
/// is PhotoApplication's `TargetedAdjustmentTracker`.
extension DevelopController {
    /// The Presence values shown.
    var presence: PresenceValues { values.presence }
    /// The color mixer values shown (the values of both treatments are kept).
    var mixer: ColorMixerValues { values.colorMixer }
    /// The treatment shown: Color or Black & White.
    var treatment: MixerMode { values.colorMixer.mode }

    /// `[saturation, vibrance]` for the ledgers.
    private var presenceLedgerValue: [Int] { [values.presence.saturation, values.presence.vibrance] }

    /// `{mode, hue, sat, lum, gray}` for the ledgers.
    static func mixerLedgerValue(_ mixer: ColorMixerValues) -> JSONValue {
        let object: [String: Any] = [
            "mode": mixer.mode.rawValue, "hue": mixer.hue, "sat": mixer.saturation, "lum": mixer.luminance, "gray": mixer.gray,
        ]
        return JSONValue(object)
    }

    /// Shows the values on the S10 rows (never emits a change). A targeted mode of the other
    /// treatment is left: its values would be stored but inert.
    private func showColorRows() {
        for (control, row) in colorRows { row.setValue(control.value(in: values)) }
        refreshEffectRowAvailability()
        if let mode = targetedMode, let needed = mode.treatment, needed != treatment, targeted.drag == nil {
            setTargetedMode(nil, source: "treatment")
        }
    }

    // MARK: Panel state (never an edit)

    /// The fields the color mixer panel shows now: the B&W mix in Black & White, else the tab's.
    var mixerPanelFields: [MixerField] {
        treatment == .grayscale ? [.gray] : mixerTab.fields
    }

    /// Switches the color mixer tab. A live gesture on a row that leaves the panel ends with commit.
    func setMixerTab(_ tab: MixerTab) {
        guard tab != mixerTab else { return }
        endRowInteractions()
        endGesture(commit: true)
        mixerTab = tab
        ledger?.record("mixerTab", ["tab": tab.rawValue])
    }

    /// `⌘1`…`⌘8`: scrolls the adjustment stack so that the panel is in view (the panels have no
    /// disclosure control yet, so there is nothing to expand).
    func focusPanel(_ panel: DevelopPanel, source: String) {
        let rows: [SliderRowView]
        var headerRows: CGFloat = 1
        switch panel {
        case .basic:
            rows = [slider] + PresenceField.displayOrder.compactMap { colorRows[.presence($0)] }
        case .colorMixer:
            rows = mixerPanelFields.flatMap { field in HueBand.allCases.compactMap { colorRows[.mixer(field, $0)] } }
        case .toneCurve:
            // S11: the editor, then the last region row (the whole panel when it fits, else its top).
            if let last = parametricRows[.shadows] { last.scrollToVisible(last.bounds) }
            curveEditor.scrollToVisible(curveEditor.bounds.insetBy(dx: 0, dy: -(LayoutMetrics.sectionHeaderHeight + SliderRowView.rowHeight)))
            ledger?.record("panelFocus", ["panel": panel.rawValue, "source": source])
            return
        case .colorGrading:
            // S12 (Panels/ColorGradingPanel.swift): opens the collapsed groups, then scrolls.
            return focusColorGradingPanel(source: source)
        case .effects:
            rows = DevelopControl.effectsRows.compactMap { colorRows[$0] }
        // Keymap pass (ADR-090.3): ⌘5 Detail, ⌘6 Lens Corrections, ⌘7 Transform. Their controls above
        // the first row (the lens setup line and switches, the Upright buttons) get more room.
        case .detail:
            rows = DevelopControl.detailPanel.compactMap { detailRows[$0] }
        case .lensCorrections:
            rows = (DevelopControl.lensProfileRows + DevelopControl.lensManualRows).compactMap { lensRows[$0] }
            headerRows = 6
        case .transform:
            rows = PerspectiveField.displayOrder.compactMap { transformRows[$0] }
            headerRows = 3
        }
        // Rows a collapsed or switched-off part of the panel removed are skipped.
        let shown = rows.filter { $0.superview != nil }
        // The last row first, then the first with room for its header: the whole panel when it
        // fits, else its top.
        if let last = shown.last { last.scrollToVisible(last.bounds) }
        if let first = shown.first {
            first.scrollToVisible(first.bounds.insetBy(dx: 0, dy: -(LayoutMetrics.sectionHeaderHeight + headerRows * SliderRowView.rowHeight)))
        }
        ledger?.record("panelFocus", ["panel": panel.rawValue, "source": source, "rows": shown.count])
    }

    // MARK: Treatment (`V`) and the tab header's Reset

    /// Why the treatment (or a mixer field's Reset) cannot change now, or nil. The control and
    /// the menu item are disabled with it.
    var treatmentDisabledReason: String? {
        guard activeVariant != nil else { return "Open a photo in Develop to change the treatment" }
        if let reason = exposureDisabledReason { return reason.replacingOccurrences(of: "Exposure", with: "The treatment") }
        return edits.editBlockedReason(for: activeVariant)
    }

    func toggleTreatment(source: String) {
        setTreatment(treatment.toggled, source: source)
    }

    /// Color ↔ Black & White on the active photo: **one** revision ("Treatment: Black & White").
    /// The mixer values of both treatments are kept, so a B&W mix survives a round trip through
    /// Color. A single-shot command: no checkpoint.
    func setTreatment(_ mode: MixerMode, source: String) {
        endInteractionWithCommit()
        guard treatmentDisabledReason == nil, let variant = activeVariant, let record else {
            colorNote = treatmentDisabledReason ?? ""
            ledger?.record("treatmentRefused", ["reason": treatmentDisabledReason ?? "notReady", "source": source])
            return NSSound.beep()
        }
        guard mode != treatment else { return }
        submitColorCommand(.setTreatment(mode), variant: variant, record: record, cause: "treatment", source: source) { values in
            values.colorMixer = values.colorMixer.with(mode: mode)
        }
    }

    /// The tab header's Reset: one field's eight values back to 0 in **one** revision ("Reset
    /// Hue"). Nothing happens (and no revision is made) when they are all 0 already.
    func resetMixerField(_ field: MixerField, source: String) {
        endInteractionWithCommit()
        guard values.colorMixer[field].contains(where: { $0 != 0 }) else { return }
        guard treatmentDisabledReason == nil, let variant = activeVariant, let record else {
            colorNote = (treatmentDisabledReason ?? "").replacingOccurrences(of: "The treatment", with: ColorEditLabels.reset(field))
            return NSSound.beep()
        }
        submitColorCommand(.resetMixer(field), variant: variant, record: record, cause: "mixerReset", source: source) { values in
            values.colorMixer = values.colorMixer.resetting(field)
        }
    }

    /// Submits a single-shot S10 command through the durable path and, when it is accepted, shows
    /// its values and renders them under the hash the commit will write.
    private func submitColorCommand(
        _ patch: EditPatch, variant: VariantID, record: DevelopSourceRecord, cause: String, source: String,
        apply: (inout DevelopValues) -> Void
    ) {
        let ticket = edits.submit(patch, to: variant, gesture: editReference(GestureID(), kind: .command))
        ledger?.record("colorCommand", [
            "variant": variant.description, "commandKind": patch.commandKind, "label": patch.historyLabel, "source": source,
            "command": ticket?.commandID.description ?? "refused", "newRevision": ticket?.newRevisionID?.description ?? "",
        ])
        guard ticket != nil else {
            colorNote = "\(patch.historyLabel) was not applied: \(edits.editBlockedReason(for: variant) ?? "the edit was refused")"
            refreshSliderAvailability()
            return NSSound.beep()
        }
        colorNote = ""
        var next = values
        apply(&next)
        values = next
        showColorRows()
        recipeHash = transientHash(record: record)
        requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: cause)
    }

    // MARK: Targeted Adjustment Tool (operator sheet 1.5)

    /// Why a targeted mode cannot be entered now, or nil. A mode of the other treatment is not
    /// offered: its values would be stored but would not change the photo.
    func targetedDisabledReason(_ mode: TargetedMode) -> String? {
        guard activeVariant != nil else { return "Open a photo in Develop to use the targeted adjustment tool" }
        // Batch B1-C integration with S16: one canvas tool at a time (the crop tool owns the canvas).
        if cropTool.isActive { return Self.cropActiveReason }
        if let needed = mode.treatment, needed != treatment {
            return "\(mode.label) works in the \(needed.label) treatment (press V to switch)"
        }
        return nil
    }

    /// The target button and the mode's key: enters the mode, or leaves the tool when it is on.
    func toggleTargeted(_ mode: TargetedMode, source: String) {
        setTargetedMode(targetedMode == mode ? nil : mode, source: source)
    }

    /// Enters a targeted mode (nil: leaves the tool). Display state only: never an edit, never
    /// Saving…. A live drag ends with commit first.
    func setTargetedMode(_ mode: TargetedMode?, source: String) {
        if let mode, let reason = targetedDisabledReason(mode) {
            setTargetedNote(reason, mode: mode)
            ledger?.record("targetedRefused", ["mode": mode.rawValue, "reason": reason, "source": source])
            return NSSound.beep()
        }
        guard mode != targetedMode else { return }
        endTargetedDrag(commit: true)
        // Batch B1-B integration with S08: one canvas tool at a time (the white balance selector
        // leaves when a targeted mode starts; neither is an edit).
        if mode != nil { exitWhiteBalancePicker(reason: "targetedMode") }
        // S17d: one canvas tool at a time: the fringe color selector leaves when a targeted mode starts.
        if mode != nil { exitFringeSelector(reason: "targetedMode") }
        if let mode {
            targeted.enter(mode)
            // The rows the drag moves are shown (the "All" tab already shows them).
            if let field = mode.field, treatment == .color, mixerTab != .all { mixerTab = MixerTab(field: field) }
        } else {
            targeted.exit()
        }
        targetedMode = mode
        colorNote = ""
        curveNote = ""
        canvas.window?.invalidateCursorRects(for: canvas)
        updateCanvasAccessibility()
        ledger?.record("targetedMode", ["mode": mode?.rawValue ?? "off", "source": source])
    }

    /// Escape: cancels a live targeted drag (its starting values return), else leaves the tool.
    /// False when the tool is off or a slider gesture is live (the row handles its own Escape).
    private func targetedHandleEscape() -> Bool {
        guard tracker.active == nil else { return false }
        if targeted.drag != nil || curveTargeted.drag != nil || targetedPending != nil {
            endTargetedDrag(commit: false)
            return true
        }
        guard targetedMode != nil else { return false }
        setTargetedMode(nil, source: "escape")
        return true
    }

    /// The request whose values and working surface the targeted sample uses: the current state,
    /// as `requestRender` would issue it. It is never issued, so nothing is presented from it.
    private func targetedSampleRequest() -> RenderRequest? {
        guard isWorkspaceVisible, let variant = activeVariant, let handle, let recipeHash, fitReady, sourceState.allowsRendering,
              let size = shownSize
        else { return nil }
        let view = currentView()
        var region: PixelRect?
        var quality = RenderQuality.fit
        if zoom == .actualPixels {
            // Batch B1-C integration with S16: as `requestRender` does, the region is in the shown
            // (output) frame and the surface must hold the source pixels it is resampled from.
            let wanted = ViewGeometry.requestRegion(view: view, imageWidth: size.width, imageHeight: size.height)
            region = wanted
            if let fullStatus, fullStatus.visibleReady, fullStatus.region.contains(sourceRegion(forShown: wanted)) { quality = .full }
        }
        return RenderRequest(
            variantID: variant, generation: generation, source: handle, values: values, recipeHash: recipeHash, quality: quality,
            view: view, region: region, diagnostic: .none, display: display, inputTimestamp: nil
        )
    }

    /// The normalized **source** point under a canvas point (device pixels from the canvas's
    /// top-left); nil outside the photo. The sample is the stage's input on the working surface,
    /// which is in the source frame (every targeted stage is before the geometry slot).
    private func targetedPoint(atDevicePoint point: CGPoint) -> NormalizedPoint? {
        normalizedSourcePoint(atDevicePoint: point)
    }

    /// Batch B1-C integration with S16 (the brief's section 3; test G-10): the white balance
    /// selector (S08) and the targeted adjustment tool (S10, S11) map a canvas point through **the
    /// one canvas ↔ source mapping**, so a click lands on the source pixel the shown pixel was
    /// resampled from, with or without a crop, an angle, turns, a flip or a perspective. The point
    /// is normalized by the oriented source size (what both samplers take). Nil outside the shown
    /// frame and where the frame shows fill.
    private func normalizedSourcePoint(atDevicePoint point: CGPoint) -> NormalizedPoint? {
        canvasMapping()?.normalizedSourcePoint(canvasX: Double(point.x), canvasY: Double(point.y))
    }

    /// Mouse-down on the canvas. True when the targeted tool owns the pointer (a mode is on): the
    /// canvas then neither zooms nor pans, and a plain click does nothing. The mixer's **input**
    /// is sampled under the pointer (a 5×5 region render of the shown values up to the mixer
    /// stage, off the main actor); the drag begins when the sample arrives, and pointer moves
    /// until then are kept and replayed.
    func targetedPointerDown(atDevicePoint point: CGPoint, timestamp: TimeInterval) -> Bool {
        guard let mode = targetedMode else { return false }
        endRowInteractions()
        endGesture(commit: true)
        targetedPending = nil
        guard let variant = activeVariant, let record, let request = targetedSampleRequest(),
              let target = targetedPoint(atDevicePoint: point)
        else { return true }
        // A save failure, a full queue or a running recovery refuses the gesture visibly.
        if let reason = exposureDisabledReason ?? edits.editBlockedReason(for: variant) {
            setTargetedNote(reason.replacingOccurrences(of: "Exposure", with: mode.label), mode: mode)
            refreshSliderAvailability()
            NSSound.beep()
            return true
        }
        targetedSerial += 1
        let serial = targetedSerial
        targetedPending = TargetedPending(serial: serial)
        let service = self.service
        let base = record.headRevisionID
        ledger?.record("targetedDown", ["mode": mode.rawValue, "u": target.x, "v": target.y, "inputTs": timestamp, "serial": serial])
        Task { [weak self] in
            // S10: the color mixer's input; S11: the tone curve's input in the tone curve mode.
            let sample = await service.sampleStageInput(request, stage: mode.stage, at: target)
            self?.targetedSampleArrived(sample, serial: serial, mode: mode, variant: variant, base: base, timestamp: timestamp)
        }
        return true
    }

    private func targetedSampleArrived(
        _ sample: StageSample?, serial: Int, mode: TargetedMode, variant: VariantID, base: RevisionID, timestamp: TimeInterval
    ) {
        guard let pending = targetedPending, pending.serial == serial else { return }
        targetedPending = nil
        guard activeVariant == variant, targetedMode == mode, tracker.active == nil, curveGesture.active == nil else { return }
        guard let sample else {
            setTargetedNote("Nothing to sample at this point", mode: mode)
            ledger?.record("targetedSample", ["result": "unavailable", "mode": mode.rawValue, "serial": serial])
            return
        }
        var fields: [String: any Sendable] = [
            "mode": mode.rawValue, "serial": serial, "u": sample.point.x, "v": sample.point.y, "surface": sample.surface,
            "x": sample.workingX, "y": sample.workingY, "rgb": sample.rgb, "hue": sample.hue, "chroma": sample.chroma,
            "weights": sample.bandWeights, "variant": variant.description,
        ]
        if mode == .toneCurve {
            // S11: the tone curve mode has its own state machine (a knot of the master curve).
            curveTargetedSampleArrived(sample, pending: pending, serial: serial, variant: variant, base: base, timestamp: timestamp)
            return
        }
        switch targeted.begin(sample: sample, values: values.colorMixer, variantID: variant, baseHeadRevisionID: base) {
        case .ignored:
            fields["result"] = "ignored"
            ledger?.record("targetedSample", fields)
        case .neutral:
            // Chroma below 0.02: no color to adjust. No gesture, no revision.
            colorNote = TargetedAdjustmentTracker.neutralNotice
            fields["result"] = "neutral"
            ledger?.record("targetedSample", fields)
        case .began(let drag):
            colorNote = ""
            fields["result"] = "began"
            fields["gesture"] = drag.gestureID.description
            fields["dominant"] = drag.dominant.name
            fields["start"] = drag.start
            ledger?.record("targetedSample", fields)
            ledger?.record("gestureBegan", ["gesture": drag.gestureID.description, "gestureKind": EditGestureKind.pointer.rawValue,
                                            "ev": exposure.ev, "control": mode.controlID, "value": 0])
            Task { await coordinator.setPaused(.gesture, true) }
            scheduler?.setGestureActive(true)
            beforeAfter.afterGestureBegan()
            for move in pending.moves { targetedApplyMove(points: move.points, fine: move.fine, timestamp: timestamp) }
            if pending.released { endTargetedDrag(commit: true) }
        }
    }

    /// The pointer moved vertically by `points` (positive = down) during a targeted drag.
    func targetedPointerDragged(pointsDown points: Double, fine: Bool, timestamp: TimeInterval) {
        if targeted.drag != nil || curveTargeted.drag != nil {
            targetedApplyMove(points: points, fine: fine, timestamp: timestamp)
        } else {
            targetedPending?.moves.append(TargetedPending.Move(points: points, fine: fine))
        }
    }

    /// Mouse-up: the drag ends with commit (one revision when a value changed, none otherwise).
    func targetedPointerUp() {
        if targeted.drag != nil || curveTargeted.drag != nil {
            endTargetedDrag(commit: true)
        } else {
            targetedPending?.released = true
        }
    }

    /// Applies one pointer move: the bands under the sampled hue get their new values, the frame
    /// is keyed for the recipe the commit will write, the gesture is checkpointed, and it renders.
    private func targetedApplyMove(points: Double, fine: Bool, timestamp: TimeInterval) {
        if curveTargeted.drag != nil {
            curveTargetedApplyMove(points: points, fine: fine, timestamp: timestamp)
            return
        }
        guard let next = targeted.move(byPoints: points, fine: fine), let drag = targeted.drag else { return }
        let field = drag.field
        values.colorMixer = values.colorMixer.with(field, values: next)
        for band in HueBand.allCases { colorRows[.mixer(field, band)]?.setValue(next[band.rawValue]) }
        if let record { recipeHash = transientHash(record: record) }
        if let change = drag.change {
            edits.gestureChanged(drag.gestureID, variantID: drag.variantID, patch: .applyTargeted(change), pin: currentPin)
        }
        requestRender(timestamp: timestamp, cause: "targeted")
        let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        ledger?.record("value", [
            "ev": exposure.ev, "inputTs": timestamp, "ackMs": (now - timestamp) * 1000, "shift": fine, "option": false,
            "gesture": drag.gestureID.description, "control": "targeted.\(field.token)", "value": drag.deltaUnits, "values": next,
        ])
    }

    /// Ends a live targeted drag. With commit: one command when a value changed ("Targeted: Orange
    /// Saturation"), none when it ended on its starting values. Without (Escape): the starting
    /// values return and the gesture's checkpoint is deleted. A mouse-down still waiting for its
    /// sample is dropped.
    private func endTargetedDrag(commit: Bool) {
        if curveTargeted.drag != nil {
            endCurveTargetedDrag(commit: commit)
            return
        }
        guard let live = targeted.drag else {
            targetedPending = nil
            return
        }
        if commit, let ended = targeted.end() {
            if let change = ended.change {
                let ticket = edits.submit(
                    .applyTargeted(change), to: live.variantID,
                    gesture: editReference(live.gestureID, kind: .pointer)
                )
                ledger?.record("intent", [
                    "variant": live.variantID.description, "gesture": live.gestureID.description,
                    "gestureKind": EditGestureKind.pointer.rawValue, "control": "targeted.\(change.field.token)", "label": change.label,
                    "before": 0.0, "after": Double(ended.drag.deltaUnits), "beforeValue": 0, "afterValue": ended.drag.deltaUnits,
                    "bands": change.values.map { $0.band.name }, "values": change.values.map { $0.value }, "start": live.start,
                    "hue": live.hue, "chroma": live.chroma, "weights": live.weights, "dominant": change.dominant.name,
                    "command": ticket?.commandID.description ?? "refused", "newRevision": ticket?.newRevisionID?.description ?? "",
                ])
                if ticket == nil, live.variantID == activeVariant {
                    // Refused (queue full or a save failure outstanding): show the last predicted head.
                    if let predicted = edits.predictedRecipe(for: live.variantID) { show(predicted) }
                    if let record { recipeHash = transientHash(record: record) }
                    requestRender(timestamp: nil, cause: "refused")
                    refreshSliderAvailability()
                }
            } else {
                // Ended on its starting values: no command; its checkpoint (if any) goes.
                edits.gestureCancelled(live.gestureID)
            }
        } else if let cancelled = targeted.cancel() {
            edits.gestureCancelled(live.gestureID)
            values.colorMixer = values.colorMixer.with(cancelled.field, values: cancelled.start)
            showColorRows()
            if let record { recipeHash = transientHash(record: record) }
            requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "targetedCancelled")
            ledger?.record("gestureCancelled", ["ev": exposure.ev, "control": cancelled.mode.controlID, "value": 0,
                                                "gesture": live.gestureID.description])
        }
        targetedPending = nil
        Task { await coordinator.setPaused(.gesture, false) }
        scheduler?.setGestureActive(false)
        settleAfterCanvasGesture()
        beforeAfter.afterGestureEnded()
    }
}

// MARK: - S11: the tone curve (point curves, the parametric curve, the targeted tool's curve mode)

/// In this file because it uses Develop's render and gesture state. The editor and the split bar
/// are `SharedUI/CurveEditor`; the panel is `Panels/ToneCurvePanel.swift`; the editing rules and
/// the state machines are PhotoApplication's `CurveEditing`, `CurveGestureTracker` and
/// `TargetedCurveTracker`; the curve functions are PhotoDomain's (`PointCurve`, `ParametricCurve`).
///
/// - A point curve gesture (a drag with its insertion or removal, a run of keys, a typed value, a
///   deletion, a reset) is **one** revision ("Tone Curve", "Red Channel Curve") through the S05
///   durable path: checkpoints during the gesture, Saving… then Saved, Escape restores.
/// - The four region rows and the three split handles are slider gestures like every other row
///   (`DevelopControl.parametric`): "Curve Highlights", "Curve Midtone Split".
/// - The channel popup, entering the targeted mode and `⌘2` are display state: never a command,
///   never Saving….
extension DevelopController {
    /// The tone curve values shown.
    var toneCurve: ToneCurveValues { values.toneCurve }

    /// `{master, red, green, blue, parametric, splits}` for the ledgers (knots as `[x, y]` pairs;
    /// parametric as `[shadows, darks, lights, highlights]`).
    static func curveLedgerValue(_ curve: ToneCurveValues) -> JSONValue {
        let object: [String: Any] = [
            "master": ToneCurveOperationElement.pairs(curve.master), "red": ToneCurveOperationElement.pairs(curve.red),
            "green": ToneCurveOperationElement.pairs(curve.green), "blue": ToneCurveOperationElement.pairs(curve.blue),
            "parametric": [curve.parametric.shadows, curve.parametric.darks, curve.parametric.lights, curve.parametric.highlights],
            "splits": curve.parametric.splits,
        ]
        return JSONValue(object)
    }

    /// Shows the values on the S11 controls (never emits a change): the editor shows the channel
    /// of the popup, the split bar the three splits, the region rows their values.
    private func showCurveControls() {
        curveEditor.show(knots: values.toneCurve[curveChannel], channel: curveChannel, parametric: values.toneCurve.parametric,
                         version: values.toneCurve.version)
        curveSplitBar.show(splits: values.toneCurve.parametric.splits)
        for (field, row) in parametricRows { row.setValue(values.toneCurve.parametric[field]) }
    }

    /// A reason worded for Exposure, worded for the tone curve.
    private static func curveWording(_ reason: String) -> String {
        reason.replacingOccurrences(of: "adjust Exposure", with: "edit the tone curve").replacingOccurrences(of: "Exposure", with: "The tone curve")
    }

    private func setCurveControlsDisabled(reason: String?) {
        let worded = reason.map(Self.curveWording)
        curveEditor.setDisabled(reason: worded)
        curveSplitBar.setDisabled(reason: worded)
    }

    /// A note of the targeted tool goes to the panel of its mode.
    private func setTargetedNote(_ text: String, mode: TargetedMode) {
        if mode == .toneCurve { curveNote = text } else { colorNote = text }
    }

    // MARK: Panel state (never an edit)

    /// The channel popup: RGB, Red, Green or Blue. A live gesture ends with commit first.
    func setCurveChannel(_ kind: CurveKind, source: String) {
        guard kind != curveChannel else { return }
        endRowInteractions()
        endGesture(commit: true)
        curveChannel = kind
        showCurveControls()
        ledger?.record("curveChannel", ["channel": kind.rawValue, "source": source])
    }

    /// Why the tone curve cannot be edited now, or nil (the Reset button is disabled with it).
    var curveDisabledReason: String? {
        guard activeVariant != nil else { return "Open a photo in Develop to edit the tone curve" }
        if let reason = exposureDisabledReason { return Self.curveWording(reason) }
        return edits.editBlockedReason(for: activeVariant)
    }

    // MARK: Point curve gestures

    /// "curve.point.master" (ledgers).
    private static func curveControlID(_ kind: CurveKind) -> String { "curve.point.\(kind.rawValue)" }

    private func beginCurveGesture(_ kind: EditGestureKind) -> Bool {
        guard let variant = activeVariant, let record else { return false }
        // A save failure, a full queue or a running recovery refuses new gestures visibly.
        if let reason = edits.editBlockedReason(for: variant) {
            curveNote = reason
            setRowsDisabled(reason: reason)
            return false
        }
        // One gesture at a time: a live slider or targeted gesture ends with its commit first.
        endGesture(commit: true)
        let knots = values.toneCurve[curveChannel]
        let started = curveGesture.begin(kind: kind, variantID: variant, baseHeadRevisionID: record.headRevisionID, curve: curveChannel,
                                         knots: knots)
        Task { await coordinator.setPaused(.gesture, true) }
        scheduler?.setGestureActive(true)
        beforeAfter.afterGestureBegan()
        curveNote = ""
        ledger?.record("gestureBegan", ["gesture": started.gesture.id.description, "gestureKind": kind.rawValue, "ev": exposure.ev,
                                        "control": Self.curveControlID(curveChannel), "value": knots.count,
                                        "knots": ToneCurveOperationElement.pairs(knots)])
        return true
    }

    /// The transient knots of the live curve gesture changed: show them, key the frame for the
    /// recipe the commit will write, checkpoint the gesture and render.
    private func setCurveKnots(_ knots: [CurveKnot], timestamp: TimeInterval?) {
        guard let live = curveGesture.active, ToneCurveValues.isValid(knots) else {
            showCurveControls()
            return
        }
        values.toneCurve = values.toneCurve.with(live.curve, knots: knots)
        curveGesture.update(knots)
        showCurveControls()
        if let record { recipeHash = transientHash(record: record) }
        if let active = curveGesture.active, active.current != active.before {
            edits.gestureChanged(active.id, variantID: active.variantID, patch: active.patch, pin: currentPin)
        }
        requestRender(timestamp: timestamp, cause: "curve")
        let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        ledger?.record("value", [
            "ev": exposure.ev, "inputTs": timestamp ?? -1, "ackMs": timestamp.map { (now - $0) * 1000 } ?? -1, "shift": false, "option": false,
            "gesture": live.id.description, "control": Self.curveControlID(live.curve), "value": knots.count,
            "knots": ToneCurveOperationElement.pairs(knots),
        ])
    }

    /// Ends a live point curve gesture. With commit: one command when the knots changed ("Tone
    /// Curve"), none when they ended as they started. Without (Escape, a catalog change): the
    /// starting knots return and the gesture's checkpoint is deleted.
    private func endCurveGesture(commit: Bool) {
        guard let active = curveGesture.active else { return }
        if commit {
            if let intent = curveGesture.end() {
                let ticket = edits.submit(
                    intent.patch, to: intent.variantID,
                    gesture: editReference(intent.gestureID, kind: intent.kind)
                )
                ledger?.record("intent", [
                    "variant": intent.variantID.description, "gesture": intent.gestureID.description, "gestureKind": intent.kind.rawValue,
                    "control": Self.curveControlID(intent.curve), "label": intent.patch.historyLabel,
                    "before": Double(intent.before.count), "after": Double(intent.after.count),
                    "beforeValue": intent.before.count, "afterValue": intent.after.count,
                    "beforeKnots": ToneCurveOperationElement.pairs(intent.before), "afterKnots": ToneCurveOperationElement.pairs(intent.after),
                    "command": ticket?.commandID.description ?? "refused", "newRevision": ticket?.newRevisionID?.description ?? "",
                ])
                if ticket == nil, intent.variantID == activeVariant {
                    // Refused (queue full or a save failure outstanding): show the last predicted head.
                    if let predicted = edits.predictedRecipe(for: intent.variantID) {
                        show(predicted)
                    } else {
                        values.toneCurve = values.toneCurve.with(intent.curve, knots: intent.before)
                        showCurveControls()
                    }
                    if let record { recipeHash = transientHash(record: record) }
                    requestRender(timestamp: nil, cause: "refused")
                    refreshSliderAvailability()
                }
            } else {
                // Ended on the knots it started from: no command; its checkpoint (if any) goes.
                edits.gestureCancelled(active.id)
            }
        } else if let cancelled = curveGesture.cancel() {
            edits.gestureCancelled(active.id)
            values.toneCurve = values.toneCurve.with(cancelled.curve, knots: cancelled.before)
            showCurveControls()
            if let record { recipeHash = transientHash(record: record) }
            requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "curveCancelled")
            ledger?.record("gestureCancelled", ["ev": exposure.ev, "control": Self.curveControlID(cancelled.curve),
                                                "value": cancelled.before.count, "gesture": active.id.description])
        }
        Task { await coordinator.setPaused(.gesture, false) }
        scheduler?.setGestureActive(false)
        settleAfterCanvasGesture()
        beforeAfter.afterGestureEnded()
    }

    // MARK: CurveEditorDelegate

    func curveEditor(_ editor: CurveEditorView, shouldBegin interaction: CurveEditorInteraction, timestamp: TimeInterval) -> Bool {
        beginCurveGesture(interaction == .pointer ? .pointer : .keyboard)
    }

    func curveEditor(_ editor: CurveEditorView, didChange knots: [CurveKnot], timestamp: TimeInterval) {
        setCurveKnots(knots, timestamp: timestamp)
    }

    func curveEditor(_ editor: CurveEditorView, didEnd interaction: CurveEditorInteraction, commit: Bool) {
        if curveGesture.active != nil { endGesture(commit: commit) }
    }

    func curveEditor(_ editor: CurveEditorView, didCommit knots: [CurveKnot], kind: CurveEditorCommit) {
        guard beginCurveGesture(kind == .text ? .text : .reset) else {
            showCurveControls()
            return
        }
        setCurveKnots(knots, timestamp: NSApp.currentEvent?.timestamp)
        endGesture(commit: true)
    }

    func curveEditor(_ editor: CurveEditorView, focusDidChange focused: Bool) {
        if !focused, curveGesture.active != nil { endGesture(commit: true) }
    }

    /// The panel's Reset: the shown channel's curve back to the identity in **one** revision.
    /// Nothing happens (and no revision is made) when it is the identity already.
    func resetCurve(_ kind: CurveKind, source: String) {
        endInteractionWithCommit()
        guard !values.toneCurve.isIdentity(kind) else { return }
        guard curveDisabledReason == nil, let variant = activeVariant, let record else {
            curveNote = curveDisabledReason ?? ""
            return NSSound.beep()
        }
        let patch = EditPatch.setToneCurve(kind, ToneCurveValues.identityKnots)
        let ticket = edits.submit(patch, to: variant, gesture: editReference(GestureID(), kind: .command))
        ledger?.record("curveCommand", [
            "variant": variant.description, "commandKind": patch.commandKind, "label": patch.historyLabel, "source": source,
            "curve": kind.rawValue, "command": ticket?.commandID.description ?? "refused",
            "newRevision": ticket?.newRevisionID?.description ?? "",
        ])
        guard ticket != nil else {
            curveNote = "\(patch.historyLabel) was not reset: \(edits.editBlockedReason(for: variant) ?? "the edit was refused")"
            refreshSliderAvailability()
            return NSSound.beep()
        }
        curveNote = ""
        values.toneCurve = values.toneCurve.with(kind, knots: ToneCurveValues.identityKnots)
        showCurveControls()
        recipeHash = transientHash(record: record)
        requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "curveReset")
    }

    // MARK: CurveSplitBarDelegate (the three splits are slider gestures on `DevelopControl.parametric`)

    func splitBar(_ bar: CurveSplitBarView, shouldBegin interaction: CurveEditorInteraction, on field: ParametricField,
                  timestamp: TimeInterval) -> Bool {
        beginGesture(interaction == .pointer ? .pointer : .keyboard, control: .parametric(field))
    }

    func splitBar(_ bar: CurveSplitBarView, didChange value: Int, of field: ParametricField, timestamp: TimeInterval) {
        let control = DevelopControl.parametric(field)
        guard let active = tracker.active, active.control == control else {
            showCurveControls()
            return
        }
        setValue(value, of: control, timestamp: timestamp)
        let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        ledger?.record("value", [
            "ev": exposure.ev, "inputTs": timestamp, "ackMs": (now - timestamp) * 1000, "shift": false, "option": false,
            "gesture": active.id.description, "control": control.controlID, "value": self.value(of: control),
        ])
    }

    func splitBar(_ bar: CurveSplitBarView, didEnd interaction: CurveEditorInteraction, on field: ParametricField, commit: Bool) {
        if tracker.active?.control == .parametric(field) { endGesture(commit: commit) }
    }

    func splitBar(_ bar: CurveSplitBarView, didRequestResetOf field: ParametricField) {
        let control = DevelopControl.parametric(field)
        guard value(of: control) != field.defaultValue, beginGesture(.reset, control: control) else { return }
        setValue(field.defaultValue, of: control, timestamp: NSApp.currentEvent?.timestamp)
        endGesture(commit: true)
    }

    func splitBar(_ bar: CurveSplitBarView, focusDidChange focused: Bool) {
        if !focused, case .parametric(let field)? = tracker.active?.control, field.isSplit { endGesture(commit: true) }
    }

    // MARK: Targeted Adjustment Tool, tone curve mode (operator sheet 2.3)

    /// The sample of the tone curve's input arrived: the drag begins on the master curve (the
    /// nearest knot within 6 units of the sampled tone, else a knot inserted on the curve), on the
    /// axis of the operation's recorded version (ADR-140: version 2 reads V5-PC's axis and inserts
    /// on the natural spline).
    private func curveTargetedSampleArrived(
        _ sample: StageSample, pending: TargetedPending, serial: Int, variant: VariantID, base: RevisionID, timestamp: TimeInterval
    ) {
        var fields: [String: any Sendable] = [
            "mode": TargetedMode.toneCurve.rawValue, "serial": serial, "u": sample.point.x, "v": sample.point.y, "surface": sample.surface,
            "x": sample.workingX, "y": sample.workingY, "rgb": sample.rgb, "variant": variant.description,
        ]
        let axis = TargetedCurveAxis(values.toneCurve)
        fields["axis"] = axis.token
        switch curveTargeted.begin(sample: sample, master: values.toneCurve.master, axis: axis, variantID: variant,
                                   baseHeadRevisionID: base) {
        case .ignored:
            curveNote = "Nothing to sample at this point"
            fields["result"] = "ignored"
            ledger?.record("targetedSample", fields)
        case .began(let drag):
            curveNote = ""
            fields["result"] = "began"
            fields["gesture"] = drag.gestureID.description
            fields["sampleX"] = drag.sampleX
            fields["targetX"] = drag.targetX
            fields["index"] = drag.index
            fields["inserted"] = drag.inserted
            fields["startKnots"] = ToneCurveOperationElement.pairs(drag.start)
            fields["originalKnots"] = ToneCurveOperationElement.pairs(drag.original)
            ledger?.record("targetedSample", fields)
            ledger?.record("gestureBegan", ["gesture": drag.gestureID.description, "gestureKind": EditGestureKind.pointer.rawValue,
                                            "ev": exposure.ev, "control": TargetedMode.toneCurve.controlID, "value": 0])
            Task { await coordinator.setPaused(.gesture, true) }
            scheduler?.setGestureActive(true)
            beforeAfter.afterGestureBegan()
            for move in pending.moves { curveTargetedApplyMove(points: move.points, fine: move.fine, timestamp: timestamp) }
            if pending.released { endTargetedDrag(commit: true) }
        }
    }

    /// Applies one pointer move of the curve drag: the master curve gets its new knots, the frame
    /// is keyed for the recipe the commit will write, the gesture is checkpointed, and it renders.
    private func curveTargetedApplyMove(points: Double, fine: Bool, timestamp: TimeInterval) {
        guard let next = curveTargeted.move(byPoints: points, fine: fine), let drag = curveTargeted.drag else { return }
        values.toneCurve = values.toneCurve.with(.master, knots: next)
        showCurveControls()
        if let record { recipeHash = transientHash(record: record) }
        if drag.hasMoved {
            edits.gestureChanged(drag.gestureID, variantID: drag.variantID, patch: .applyTargetedCurve(next), pin: currentPin)
        }
        requestRender(timestamp: timestamp, cause: "targeted")
        let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        ledger?.record("value", [
            "ev": exposure.ev, "inputTs": timestamp, "ackMs": (now - timestamp) * 1000, "shift": fine, "option": false,
            "gesture": drag.gestureID.description, "control": TargetedMode.toneCurve.controlID, "value": drag.deltaUnits,
            "knots": ToneCurveOperationElement.pairs(next),
        ])
    }

    /// Ends a live curve drag of the targeted tool. With commit: one command when the knot moved
    /// ("Tone Curve (targeted)"), none when it ended on its starting output. Without (Escape): the
    /// master curve returns to what it was and the gesture's checkpoint is deleted.
    private func endCurveTargetedDrag(commit: Bool) {
        guard let live = curveTargeted.drag else { return }
        if commit, let ended = curveTargeted.end() {
            if let knots = ended.knots {
                let ticket = edits.submit(
                    .applyTargetedCurve(knots), to: live.variantID,
                    gesture: editReference(live.gestureID, kind: .pointer)
                )
                ledger?.record("intent", [
                    "variant": live.variantID.description, "gesture": live.gestureID.description,
                    "gestureKind": EditGestureKind.pointer.rawValue, "control": TargetedMode.toneCurve.controlID,
                    "label": CurveEditLabels.targeted, "before": 0.0, "after": Double(ended.drag.deltaUnits), "beforeValue": 0,
                    "afterValue": ended.drag.deltaUnits, "sampleX": live.sampleX, "targetX": live.targetX, "index": live.index,
                    "inserted": live.inserted, "beforeKnots": ToneCurveOperationElement.pairs(live.original),
                    "afterKnots": ToneCurveOperationElement.pairs(knots),
                    "command": ticket?.commandID.description ?? "refused", "newRevision": ticket?.newRevisionID?.description ?? "",
                ])
                if ticket == nil, live.variantID == activeVariant {
                    // Refused (queue full or a save failure outstanding): show the last predicted head.
                    if let predicted = edits.predictedRecipe(for: live.variantID) { show(predicted) }
                    if let record { recipeHash = transientHash(record: record) }
                    requestRender(timestamp: nil, cause: "refused")
                    refreshSliderAvailability()
                }
            } else {
                // Ended on its starting output: no command; its checkpoint (if any) goes, and an
                // inserted knot is dropped.
                edits.gestureCancelled(live.gestureID)
                if values.toneCurve.master != live.original {
                    values.toneCurve = values.toneCurve.with(.master, knots: live.original)
                    showCurveControls()
                    if let record { recipeHash = transientHash(record: record) }
                    requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "targetedUnchanged")
                }
            }
        } else if let original = curveTargeted.cancel() {
            edits.gestureCancelled(live.gestureID)
            values.toneCurve = values.toneCurve.with(.master, knots: original)
            showCurveControls()
            if let record { recipeHash = transientHash(record: record) }
            requestRender(timestamp: NSApp.currentEvent?.timestamp, cause: "targetedCancelled")
            ledger?.record("gestureCancelled", ["ev": exposure.ev, "control": TargetedMode.toneCurve.controlID, "value": 0,
                                                "gesture": live.gestureID.description])
        }
        targetedPending = nil
        Task { await coordinator.setPaused(.gesture, false) }
        scheduler?.setGestureActive(false)
        settleAfterCanvasGesture()
        beforeAfter.afterGestureEnded()
    }
}

// MARK: - Crop and geometry (S16)

extension DevelopController: CropToolHost {
    static let cropActiveReason = "Finish or cancel the crop first (Return or Esc)"

    /// `left,top,right,bottom,angle,turns,flip` (edges in millionths, the angle in hundredths of a
    /// degree, flip 0 or 1), or `none` without a crop operation: the canvas accessibility value
    /// and the ledgers carry it.
    static func geometrySummary(_ crop: CropValues) -> String {
        crop.isIdentity ? "none"
            : "\(crop.left),\(crop.top),\(crop.right),\(crop.bottom),\(crop.angleHundredths),\(crop.quarterTurns),\(crop.flipH ? 1 : 0)"
    }

    /// What the canvas renders: the shown values, or in the crop tool their tool view (the whole
    /// straightened frame with the turns and flip; the crop rectangle is drawn by the overlay).
    fileprivate var renderValues: DevelopValues {
        var shown = values
        // S22a/INT-3: a preset's transient hover preview: every supported setting of its delta,
        // grain with the new-operation seed (ADR-103; the apply records the same seed).
        if let presetPreview {
            shown = presetPreview.seeded(activeVariant.map(GrainSeed.newOperation(for:))).applied(to: shown, geometrySource: presetFrame?.geometrySource)
        }
        guard cropTool.isActive else { return shown }
        shown.crop = values.crop.toolView
        return shown
    }

    /// The shown frame's full-resolution size: the output frame O (the source itself without a
    /// crop), or in the crop tool the straightened frame with the turns.
    fileprivate var shownSize: (width: Int, height: Int)? {
        guard let size = imageSize else { return nil }
        let plan = GeometryPlan(values: renderValues, sourceWidth: size.width, sourceHeight: size.height)
        return (plan.outputWidth, plan.outputHeight)
    }

    /// **The one canvas ↔ source mapping** of the current view (S16 brief section 3): Z and
    /// click-to-zoom use it here; the white-balance picker and the on-image adjustment tool adopt
    /// it at integration. Nil until the photo's size is known.
    func canvasMapping() -> CanvasSourceMapping? {
        guard let size = imageSize else { return nil }
        return CanvasSourceMapping(crop: values.crop, perspective: values.perspective, lens: values.lens, sourceWidth: size.width, sourceHeight: size.height,
                                   view: currentView(), showsCropTool: cropTool.isActive)
    }

    /// The source pixels a region of the shown frame is resampled from (the region itself
    /// without a geometry node): what the full-resolution surface must hold. S17d: with the halo of
    /// the operators after the geometry node (Defringe), by the rule the renderer applies to a frame
    /// (`GeometryPlan.sourceRegion(forFrame:)`), so a surface the canvas accepts is one the renderer uses.
    /// ADR-144: the halo is recipe-aware (grain v5's blur-mix adds its bound), the renderer's rule for the same values.
    fileprivate func sourceRegion(forShown shown: PixelRect) -> PixelRect {
        canvasMapping()?.plan.sourceRegion(forFrame: shown, outputHalo: ViewGeometry.outputOperatorHalo(for: values)) ?? shown
    }

    // MARK: The crop tool

    /// Why the crop tool, a rotate, a flip or Reset Crop cannot run now (shown on the control), or nil.
    var cropToolBlockedReason: String? {
        guard activeVariant != nil else { return "Open a photo in Develop to crop it" }
        if let reason = exposureDisabledReason { return reason.replacingOccurrences(of: "Exposure", with: "Crop") }
        if imageSize == nil { return "Crop is available when the photo has finished loading" }
        return edits.editBlockedReason(for: activeVariant)
    }

    /// `R`, the Crop button or Photo ▸ Crop: opens the tool, or applies the crop and closes it.
    func toggleCropTool(source: String) {
        cropTool.toggle(source: source)
    }

    /// `R` in Library (document 02): the focused photo opens in Develop with the crop tool, as
    /// soon as it can be edited.
    func enterCropToolFromLibrary() {
        guard library.selection.focused != nil else { return NSSound.beep() }
        pendingCropEntry = true
        library.openFocused()
        beginPendingCropEntryIfPossible()
    }

    fileprivate func beginPendingCropEntryIfPossible() {
        guard pendingCropEntry, isWorkspaceVisible, !cropTool.isActive, cropToolBlockedReason == nil else { return }
        pendingCropEntry = false
        cropTool.begin(source: "library")
    }

    /// The crop tool's keys (X, A, O, ⇧O, Return, Escape), asked by the key router **before** the
    /// flag and rating keys, so `X` swaps the aspect in the crop tool and stays Reject everywhere
    /// else (C16-6).
    /// ADR-085: none of them depends on keyboard focus (`firstResponder` is not consulted; the
    /// router has already left a text editor alone).
    func handleCropToolKey(_ event: NSEvent, firstResponder: NSResponder?) -> Bool {
        guard cropTool.isActive else { return false }
        return cropTool.handleKey(event)
    }

    func cropToolRowDidSelect(_ row: SliderRowView) {
        sliderRowDidSelect(row)
    }

    func cropToolContext() -> CropToolContext? {
        guard cropToolBlockedReason == nil, let variant = activeVariant, let size = imageSize else { return nil }
        // One gesture at a time on the durable path: a live slider gesture ends first. Batch B1-C
        // integration with S10/S11: so does a live targeted drag (its own gesture on that path).
        endRowInteractions()
        endGesture(commit: true)
        endTargetedDrag(commit: true)
        return CropToolContext(variantID: variant, crop: values.crop, sourceWidth: size.width, sourceHeight: size.height,
                               perspective: values.perspective, lens: values.lens)
    }

    func cropToolMapping(for crop: CropValues) -> CanvasSourceMapping? {
        guard let size = imageSize else { return nil }
        return CanvasSourceMapping(crop: crop, perspective: values.perspective, lens: values.lens, sourceWidth: size.width, sourceHeight: size.height,
                                   view: currentView(), showsCropTool: true)
    }

    func cropToolDidBegin(_ session: CropSession) {
        geometryNote = ""
        // S20d: the crop tool shows the whole frame; a before/after comparison ends.
        beforeAfter.cropToolBegan()
        applyDiagnostic(.panelChanged)
        // Batch B1-C integration with S08 and S10/S11: one canvas tool at a time. The white balance
        // selector and a targeted mode leave when the crop tool opens (neither is an edit; a live
        // targeted drag ended with its commit in ``cropToolContext()``).
        exitWhiteBalancePicker(reason: "cropTool")
        if targetedMode != nil { setTargetedMode(nil, source: "cropTool") }
        // Batch B1-F integration with S22a: a preset's hover preview ends too (`R` can be pressed
        // while the pointer rests on a preset); the tool shows the photo's own settings.
        endPresetPreview(reason: "cropTool")
        // S17d: one canvas tool at a time: the crop tool owns the canvas, so the fringe color selector leaves.
        exitFringeSelector(reason: "cropTool")
        // The tool shows the whole frame, fitted.
        if zoom == .actualPixels { setZoom(.fit, center: .center, timestamp: nil) }
        setRowsDisabled(reason: Self.cropActiveReason)
        geometryViewChanged(sizeChanged: true, timestamp: NSApp.currentEvent?.timestamp, cause: "cropBegan")
    }

    func cropToolDidChange(_ session: CropSession, viewChanged: Bool, timestamp: TimeInterval?) {
        let sizeBefore = shownSize
        values.crop = session.current
        // The transient crop is checkpointed like a slider drag (at most once per second), so a
        // crash restores it as a "Recovered" step; a session back at its entry value has none.
        if session.hasChanges {
            edits.gestureChanged(session.gestureID, variantID: session.variantID, patch: session.patch, pin: currentPin)
        } else {
            edits.gestureCancelled(session.gestureID)
        }
        ledger?.record("cropValue", ["gesture": session.gestureID.description, "geom": Self.geometrySummary(session.current),
                                     "step": session.step.rawValue, "inputTs": timestamp ?? -1, "viewChanged": viewChanged])
        if viewChanged {
            let sizeChanged = sizeBefore?.width != shownSize?.width || sizeBefore?.height != shownSize?.height
            geometryViewChanged(sizeChanged: sizeChanged, timestamp: timestamp, cause: "crop")
        } else {
            updateCanvasAccessibility()
        }
    }

    func cropToolDidEnd(_ session: CropSession, end: CropSessionEnd, timestamp: TimeInterval?) -> Bool {
        var accepted = true
        switch end {
        case .commit(let patch):
            // One command for the whole session: its checkpoint is completed by the commit.
            let ticket = edits.submit(patch, to: session.variantID,
                                      gesture: editReference(session.gestureID, kind: .tool))
            ledger?.record("intent", [
                "variant": session.variantID.description, "gesture": session.gestureID.description, "gestureKind": EditGestureKind.tool.rawValue,
                "control": "crop", "label": patch.historyLabel, "before": Self.geometrySummary(session.entry),
                "after": Self.geometrySummary(session.current), "command": ticket?.commandID.description ?? "refused",
                "newRevision": ticket?.newRevisionID?.description ?? "",
            ])
            accepted = ticket != nil
            if ticket != nil {
                values.crop = session.current
            } else {
                // Refused (queue full or a save failure outstanding): the last predicted head stays.
                if let predicted = edits.predictedRecipe(for: session.variantID) { show(predicted) } else { values.crop = session.entry }
                geometryNote = "The crop was not applied: \(edits.editBlockedReason(for: session.variantID) ?? "the edit was refused")"
                NSSound.beep()
            }
        case .unchanged, .cancelled:
            edits.gestureCancelled(session.gestureID)
            values.crop = session.entry
        }
        refreshSliderAvailability()
        // The tool is closed: the canvas shows the output frame again.
        geometryViewChanged(sizeChanged: true, timestamp: timestamp, cause: "cropEnded")
        return accepted
    }

    /// The shown frame changed (the crop tool opened or closed, the angle, a turn or a flip):
    /// the frame's recipe key follows, a new size gets a new presentation generation and
    /// viewport, and the canvas renders.
    fileprivate func geometryViewChanged(sizeChanged: Bool, timestamp: TimeInterval?, cause: String) {
        if let record { recipeHash = transientHash(record: record) }
        if sizeChanged {
            generation += 1
            updateViewport()
        }
        updatePreviewLabel()
        updateCanvasAccessibility()
        requestRender(timestamp: timestamp, cause: cause)
        if sizeChanged, zoom == .actualPixels { enterFullResolution() }
    }

    // MARK: Rotate, flip and Reset Crop outside the crop tool (one history step each)

    /// ⌘] / ⌘[ and Photo ▸ Rotate Right / Left on the active photo. While the crop tool is open
    /// the turn is part of its session.
    func rotate(clockwise: Bool, source: String) {
        if cropTool.isActive { return cropTool.rotate(clockwise: clockwise) }
        submitGeometry(.rotateQuarter(clockwise ? 1 : -1), source: source)
    }

    /// Photo ▸ Flip Horizontal / Flip Vertical on the active photo.
    func flip(_ axis: CropFlipAxis, source: String) {
        if cropTool.isActive { return cropTool.flip(axis) }
        submitGeometry(.flip(axis), source: source)
    }

    /// Reset Crop (⌥⌘R; ADR-098 results item 3, Lightroom Classic): the rectangle back to the whole frame,
    /// the angle to 0 and the aspect to Original. The turns and the flip are kept (Lightroom's flip is not
    /// part of its crop), and so is Constrain, the per-photo flag (ADR-067). One "Reset Crop" step, stored
    /// as a `setCrop` carrying the result (the `resetCrop` patch keeps its earlier meaning for old histories).
    func resetCrop(source: String) {
        if cropTool.isActive { return cropTool.reset() }
        // S16b: under a warp with Constrain on (the per-photo flag, which Reset Crop keeps; ADR-067),
        // the reset crop is the refitted whole frame, so no fill appears; with Constrain off the whole
        // frame and its fill are kept.
        let size = geometrySource
        // B1 review F1: under the lens geometry too (Manual Distortion leaves fill at the corners).
        let target = size.map {
            CropEditing.resetFrame(values.crop, sourceWidth: $0.width, sourceHeight: $0.height, perspective: values.perspective, lens: values.lens)
        }
            ?? values.crop.frameReset
        guard target != values.crop else { return NSSound.beep() }
        submitGeometry(.setCrop(target, .reset), source: source)
    }

    /// Crop to Original (⌥⇧⌘R, keymap pass ADR-090.3): as Reset Crop (ADR-098 results item 3, Lightroom Classic
    /// observed): the whole frame at angle 0 and the Original aspect, the turns, flip and Constrain kept (refitted
    /// under a warp with Constrain on). Inside the crop tool it is part of the session; otherwise one "Reset Crop"
    /// history step.
    func cropToOriginal(source: String) {
        if cropTool.isActive { return cropTool.cropToOriginal() }
        guard let size = geometrySource else { return NSSound.beep() }
        let updated = CropEditing.cropToOriginal(values.crop, sourceWidth: size.width, sourceHeight: size.height,
                                                 perspective: values.perspective, lens: values.lens)
        guard updated != values.crop else { return NSSound.beep() }
        submitGeometry(.setCrop(updated, .reset), source: source)
    }

    /// True when Crop to Original would change the crop.
    var canCropToOriginal: Bool {
        if let current = cropTool.current, let session = cropTool.session {
            // The head's lens is the session's (Lens Corrections edits are refused while the crop tool is open).
            return CropEditing.cropToOriginal(current, sourceWidth: session.sourceWidth, sourceHeight: session.sourceHeight,
                                              perspective: session.perspective, lens: values.lens) != current
        }
        guard let size = geometrySource else { return false }
        return CropEditing.cropToOriginal(values.crop, sourceWidth: size.width, sourceHeight: size.height, perspective: values.perspective,
                                          lens: values.lens) != values.crop
    }

    /// True when Reset Crop has something to reset.
    var hasCrop: Bool { let crop = cropTool.current ?? values.crop; return crop != crop.frameReset }

    private func submitGeometry(_ patch: EditPatch, source: String) {
        endInteractionWithCommit()
        guard cropToolBlockedReason == nil, let variant = activeVariant, let record,
              let base = edits.predictedRecipe(for: variant) ?? record.recipe
        else {
            geometryNote = cropToolBlockedReason?.replacingOccurrences(of: "Crop", with: patch.historyLabel) ?? ""
            ledger?.record("geometryRefused", ["label": patch.historyLabel, "reason": geometryNote, "source": source])
            return NSSound.beep()
        }
        let updated = patch.applied(to: base.with(values: values)).crop
        guard updated != values.crop else { return NSSound.beep() }
        let timestamp = NSApp.currentEvent?.timestamp
        let gesture = GestureID()
        let ticket = edits.submit(patch, to: variant, gesture: editReference(gesture, kind: .command))
        ledger?.record("geometryCommand", [
            "variant": variant.description, "label": patch.historyLabel, "source": source, "before": Self.geometrySummary(values.crop),
            "after": Self.geometrySummary(updated), "command": ticket?.commandID.description ?? "refused",
            "newRevision": ticket?.newRevisionID?.description ?? "", "inputTs": timestamp ?? -1,
        ])
        guard ticket != nil else {
            geometryNote = "\(patch.historyLabel) was not applied: \(edits.editBlockedReason(for: variant) ?? "the edit was refused")"
            refreshSliderAvailability()
            return NSSound.beep()
        }
        geometryNote = ""
        values.crop = updated
        geometryViewChanged(sizeChanged: true, timestamp: timestamp, cause: "geometry")
    }
}

// MARK: - Transform (S16b: manual perspective)

extension DevelopController {
    /// The oriented source size a Transform patch carries (the command refits the crop with it).
    fileprivate var geometrySource: GeometrySourceSize? {
        imageSize.map { GeometrySourceSize(width: $0.width, height: $0.height) }
    }

    /// Why the Transform panel's buttons cannot act now (shown on them), or nil. The slider rows
    /// follow the Basic rows' availability (``refreshSliderAvailability()``).
    var transformBlockedReason: String? {
        if cropTool.isActive { return Self.cropActiveReason }
        return cropToolBlockedReason?.replacingOccurrences(of: "Crop", with: "Transform").replacingOccurrences(of: "crop", with: "transform")
    }

    /// True when Reset Transform has something to reset.
    var hasTransform: Bool { !values.perspective.isIdentity }

    /// Transform's "Constrain Crop": the crop's per-photo Constrain flag (`crop.params.constrain`),
    /// the same value as the crop tool's Constrain to Image (ADR-067; Lightroom's
    /// CropConstrainToWarp). Off by default.
    var constrainCrop: Bool { (cropTool.current ?? values.crop).constrain }

    /// Reset Transform: every Transform slider back to its default in one step (the crop refitted
    /// when Constrain is on).
    func resetTransform(source: String) {
        guard hasTransform else { return NSSound.beep() }
        submitTransform(.resetPerspective(source: geometrySource), source: source)
    }

    /// The Transform panel's Constrain Crop checkbox outside the crop tool: one "Constrain Crop"
    /// step (S16's `setCrop` patch, so the command path and the verifier stay S16's).
    ///
    /// ADR-067: on refits the crop to the current warp in the same step; off keeps the crop (and
    /// the white fill under a warp) and changes only the flag. Refused with a beep and the reason
    /// while Transform edits cannot be made.
    func setConstrainCrop(_ on: Bool, source: String) {
        guard transformBlockedReason == nil, let size = geometrySource else {
            transformNote = transformBlockedReason ?? ""
            return NSSound.beep()
        }
        guard on != values.crop.constrain else { return }
        // B1 review F1: the Lens Corrections panel's Constrain Crop and Transform's share this; the
        // refit runs under the perspective and the lens geometry, as the render's one resample does.
        let updated = CropEditing.setConstrain(on, in: values.crop, sourceWidth: size.width, sourceHeight: size.height, perspective: values.perspective,
                                               lens: values.lens)
        submitGeometry(.setCrop(updated, .constrain), source: source)
    }

    /// S17b: one Lens Corrections command outside a slider gesture (Enable, a lens assignment, the
    /// aperture, Remove Profile): one revision through the durable path, or the reason in the
    /// panel's note. Returns whether it was accepted.
    @discardableResult
    func submitLensPatch(_ patch: EditPatch, cause: String) -> Bool {
        endInteractionWithCommit()
        guard let variant = activeVariant, let record, let base = edits.predictedRecipe(for: variant) ?? record.recipe else {
            lensNote = "Open a photo in Develop first"
            NSSound.beep()
            return false
        }
        if let reason = cropTool.isActive ? Self.cropActiveReason : edits.editBlockedReason(for: variant) {
            lensNote = "\(patch.historyLabel) was not applied: \(reason)"
            NSSound.beep()
            return false
        }
        let current = base.with(values: values)
        let updated = patch.applied(to: current)
        guard updated.values != current.values else { return true }
        let timestamp = NSApp.currentEvent?.timestamp
        let ticket = edits.submit(patch, to: variant, gesture: editReference(GestureID(), kind: .command))
        ledger?.record("lensCommand", [
            "variant": variant.description, "label": patch.historyLabel, "commandKind": patch.commandKind, "cause": cause,
            "enabled": updated.lensProfile.enabled, "profile": updated.lensProfile.profile?.key ?? "",
            "mode": updated.lensProfile.selection.mode.rawValue, "fNumber": updated.lensProfile.shot.fNumber ?? 0,
            "scales": "\(updated.lensProfile.scales.distortion)/\(updated.lensProfile.scales.tca)/\(updated.lensProfile.scales.vignetting)",
            "manual": "\(updated.lensManual.distortion)/\(updated.lensManual.vignettingAmount)/\(updated.lensManual.vignettingMidpoint)",
            // S17d: `purple amount/lo/hi, green amount/lo/hi`.
            "defringe": "\(DefringeSettingsRows.token(updated.defringe[.purple])),\(DefringeSettingsRows.token(updated.defringe[.green]))",
            "command": ticket?.commandID.description ?? "refused", "newRevision": ticket?.newRevisionID?.description ?? "",
            "inputTs": timestamp ?? -1,
        ])
        guard ticket != nil else {
            lensNote = "\(patch.historyLabel) was not applied: \(edits.editBlockedReason(for: variant) ?? "the edit was refused")"
            refreshSliderAvailability()
            NSSound.beep()
            return false
        }
        lensNote = ""
        let sizeBefore = shownSize
        values = updated.values
        lensPanel?.valuesChanged(values)
        startAutoCAIfNeeded()
        for (control, row) in lensRows { row.setValue(control.value(in: values)) }
        let sizeChanged = sizeBefore?.width != shownSize?.width || sizeBefore?.height != shownSize?.height
        geometryViewChanged(sizeChanged: sizeChanged, timestamp: timestamp, cause: "lens")
        return true
    }

    // MARK: The fringe color selector (S17d)

    /// S17d: the Defringe values Develop shows (the Lens Corrections details read them).
    var defringeValues: DefringeValues { values.defringe }

    /// Why the fringe color selector cannot be used now, or nil. With the crop tool open it is
    /// refused with a note (one canvas tool at a time: the crop tool owns the canvas).
    var fringeSelectorDisabledReason: String? {
        // ADR-096: inert until R1 (the button is not shown; the tool is refused whatever calls it).
        guard GraphRegistry.isRendered(.defringe) else { return DefringeControls.inertReason }
        guard activeVariant != nil else { return DefringeControls.eyedropperNoPhoto }
        if cropTool.isActive { return Self.cropActiveReason }
        if let reason = exposureDisabledReason { return reason.replacingOccurrences(of: "Exposure", with: "The fringe color selector") }
        // The sampled stage input is rendered from the fit or the full-resolution surface on screen.
        if !fitReady || !sourceState.allowsRendering || onScreen?.variantID != activeVariant { return DefringeControls.eyedropperNotLoaded }
        return edits.editBlockedReason(for: activeVariant)
    }

    /// The eyedropper button of the Defringe group: enters or leaves the tool. Never an edit.
    func toggleFringeSelector(source: String) {
        if fringeSelectorActive { return exitFringeSelector(reason: source) }
        if let reason = fringeSelectorDisabledReason {
            lensNote = reason
            ledger?.record("fringeSelector", ["active": false, "refused": reason, "source": source])
            return NSSound.beep()
        }
        endInteractionWithCommit()
        applyDiagnostic(.panelChanged)
        // One canvas tool at a time: the white balance selector and a targeted mode leave (neither
        // is an edit; a live targeted drag ended with its commit above).
        exitWhiteBalancePicker(reason: "fringeSelector")
        if targetedMode != nil { setTargetedMode(nil, source: "fringeSelector") }
        lensNote = DefringeControls.eyedropperActiveNote
        fringeSelectorActive = true
        canvas.fringeSelectorActive = true
        ledger?.record("fringeSelector", ["active": true, "source": source, "gen": generation])
        updateCanvasAccessibility()
    }

    /// Leaves the tool (Escape, the button, a sample, another canvas tool, a photo or workspace
    /// change). Never an edit; a sample still on its way is dropped.
    func exitFringeSelector(reason: String) {
        guard fringeSelectorActive else { return }
        fringeSelectorActive = false
        fringeSampleSerial += 1
        canvas.fringeSelectorActive = false
        if lensNote == DefringeControls.eyedropperActiveNote { lensNote = "" }
        ledger?.record("fringeSelector", ["active": false, "source": reason, "gen": generation])
        updateCanvasAccessibility()
    }

    /// A click on the canvas while the tool is active (S17 brief section 11): the click is mapped
    /// through the one canvas mapping to a point of the shown (output) frame; the renderer samples
    /// the **defringe stage's own input** there (the 5×5 mean of the working surface on screen,
    /// off the main actor); the sample's hue then sets that colour's window to hue ± 10 and its
    /// Amount to 5 if it was 0, as one `edit.lens` command and one history step, and the tool
    /// leaves. A click outside the photo, on a neutral or on a color that is neither purple nor
    /// green fringing sets nothing: the note says why and the tool stays.
    private func sampleFringe(atDevicePoint point: CGPoint, timestamp: TimeInterval) {
        guard fringeSelectorActive, let variant = activeVariant else { return }
        if let reason = fringeSelectorDisabledReason {
            lensNote = reason
            return NSSound.beep()
        }
        guard let mapping = canvasMapping(), let shown = mapping.shownPoint(canvasX: Double(point.x), canvasY: Double(point.y)),
              let request = targetedSampleRequest()
        else {
            lensNote = DefringeControls.eyedropperOutside
            ledger?.record("fringeSample", ["variant": variant.description, "result": "refused", "reason": "outsideImage",
                                            "canvas": [Double(point.x), Double(point.y)], "inputTs": timestamp])
            return NSSound.beep()
        }
        let target = NormalizedPoint(x: shown.x / Double(mapping.shownWidth), y: shown.y / Double(mapping.shownHeight)).clamped()
        fringeSampleSerial += 1
        let serial = fringeSampleSerial
        let service = self.service
        ledger?.record("fringeSampleRequested", ["variant": variant.description, "u": target.x, "v": target.y, "inputTs": timestamp,
                                                 "zoom": zoom.rawValue, "serial": serial])
        Task { [weak self] in
            // The defringe stage's input, at the point of the output frame (after the geometry node).
            let sample = await service.sampleStageInput(request, stage: .defringe, at: target)
            self?.fringeSampleArrived(sample, serial: serial, variant: variant)
        }
    }

    private func fringeSampleArrived(_ sample: StageSample?, serial: Int, variant: VariantID) {
        guard serial == fringeSampleSerial, fringeSelectorActive, activeVariant == variant, tracker.active == nil else { return }
        var fields: [String: any Sendable] = ["variant": variant.description, "serial": serial]
        if let sample {
            fields["u"] = sample.point.x
            fields["v"] = sample.point.y
            fields["surface"] = sample.surface
            fields["x"] = sample.workingX
            fields["y"] = sample.workingY
            fields["rgb"] = sample.rgb
            fields["hue"] = sample.hue
            fields["chroma"] = sample.chroma
        }
        switch DefringeControls.result(of: sample, values: values.defringe) {
        case .refused(let message):
            fields["result"] = "refused"
            fields["reason"] = message
            ledger?.record("fringeSample", fields)
            lensNote = message
            NSSound.beep()
        case .unchanged(let color):
            fields["result"] = "unchanged"
            fields["color"] = color.rawValue
            ledger?.record("fringeSample", fields)
            exitFringeSelector(reason: "sampled")
            lensNote = DefringeControls.sampledNote(color, values.defringe[color])
        case .patch(let patch, let color, let window):
            fields["color"] = color.rawValue
            fields["window"] = DefringeSettingsRows.token(window)
            let accepted = submitLensPatch(patch, cause: "fringeSelector")
            fields["result"] = accepted ? "applied" : "refused"
            ledger?.record("fringeSample", fields)
            // A refused command leaves its reason in the note and the tool active.
            guard accepted else { return }
            exitFringeSelector(reason: "sampled")
            lensNote = DefringeControls.sampledNote(color, window)
        }
    }

    /// S17c: asks for the active photo's automatic CA estimate when Remove Chromatic Aberration is on
    /// and the photo stores none yet (a stored one is what renders; no estimate is ever recomputed
    /// for it). The renderer finds a previous estimate in its Caches store without decoding.
    private func startAutoCAIfNeeded() {
        guard let variant = activeVariant, let handle, fitReady, values.caAuto.needsEstimate else { return }
        // ADR-131: the estimate of the pending operation's own version (a v1 recipe keeps the v1 estimator).
        let version = values.caAuto.version
        if let cached = service.cachedAutoCAEstimate(for: handle, version: version) {
            edits.noteAutoCAEstimate(cached.resolution, for: variant)
            lensPanel?.autoCAEstimateChanged(cached.resolution, variant: variant)
            return
        }
        lensPanel?.autoCAEstimateChanged(nil, variant: variant)
        autoCARunner.begin(variant: variant, source: handle, version: version, service: service) { [weak self] event in
            self?.handleAutoCA(event)
        }
    }

    private func handleAutoCA(_ event: AutoCAEstimateRunner.Event) {
        switch event {
        case let .estimated(variant, estimate, selected):
            let r = estimate.resolution
            ledger?.record("autoCA", [
                "variant": variant.description, "arm": estimate.arm.rawValue, "selected": selected, "status": r.status.rawValue,
                "version": r.version, "c1R": r.c1R, "c3R": r.c3R, "c1B": r.c1B, "c3B": r.c3B, "txR": r.txR, "tyR": r.tyR, "txB": r.txB, "tyB": r.tyB,
                "tiles": estimate.confidentTiles.map { "\($0)" }.joined(separator: ","),
                "rms": estimate.residualRMS.map { String(format: "%.4f", $0) }.joined(separator: ","), "ms": estimate.milliseconds,
            ])
            // Only the selected arm's numbers are ever stored in a recipe (the fit-scale arm is a
            // labelled stand-in for the frame).
            if selected {
                edits.noteAutoCAEstimate(r, for: variant)
                lensPanel?.autoCAEstimateChanged(r, variant: variant)
            }
            guard variant == activeVariant else { return }
            requestRender(timestamp: nil, cause: selected ? "autoCA" : "autoCAFit")
        case let .failed(variant, arm, error):
            ledger?.record("autoCAFailed", ["variant": variant.description, "arm": arm.rawValue, "code": error.code.rawValue])
            if variant == activeVariant, error.code != .cancelled, arm == AutoCAArm.selected {
                lensNote = "The chromatic aberration estimate could not be made: \(error.safeDiagnostic)"
            }
        }
    }

    /// S17b: the source size a lens patch carries (a distortion change refits the crop when its
    /// Constrain flag is on).
    var lensGeometrySource: GeometrySourceSize? { geometrySource }

    /// S18b: the Profile menu's choice (or "Use Apple Native" on a photo whose look this copy does
    /// not include): **one** `edit.cameraLook` command, one revision, one history step ("Profile:
    /// Faithful (matched)" / "Profile: Apple native"). A single-shot command: no checkpoint. The
    /// materialized provider surface is reused (a look change never decodes); the frame is rendered
    /// under the hash the commit will write. Returns whether it was accepted (the reason is in the
    /// row's note otherwise).
    @discardableResult
    func submitCameraLook(_ selection: CameraLookSelection, source: String) -> Bool {
        endInteractionWithCommit()
        let patch = EditPatch.setCameraLook(selection)
        guard let variant = activeVariant, let record else {
            profilePanel?.note = "Open a photo in Develop first"
            NSSound.beep()
            return false
        }
        if let reason = cropTool.isActive ? Self.cropActiveReason : edits.editBlockedReason(for: variant) {
            profilePanel?.note = "\(patch.historyLabel) was not applied: \(reason)"
            ledger?.record("cameraLookCommand", ["variant": variant.description, "label": patch.historyLabel, "command": "refused", "reason": reason, "source": source])
            NSSound.beep()
            return false
        }
        guard selection.values != values.cameraLook else { return true }
        let timestamp = NSApp.currentEvent?.timestamp
        let ticket = edits.submit(patch, to: variant, gesture: GestureReference(gestureID: GestureID(), kind: .command, pin: currentPin))
        ledger?.record("cameraLookCommand", [
            "variant": variant.description, "label": patch.historyLabel, "commandKind": patch.commandKind, "source": source,
            "look": selection.values.token, "lookHash": selection.values.look?.sha256.hex ?? "", "previous": values.cameraLook.token,
            "step": selection.step.rawValue, "command": ticket?.commandID.description ?? "refused",
            "newRevision": ticket?.newRevisionID?.description ?? "", "inputTs": timestamp ?? -1,
        ])
        guard ticket != nil else {
            profilePanel?.note = "\(patch.historyLabel) was not applied: \(edits.editBlockedReason(for: variant) ?? "the edit was refused")"
            refreshSliderAvailability()
            NSSound.beep()
            return false
        }
        var next = values
        next.cameraLook = selection.values
        values = next
        profilePanel?.valuesChanged(values)
        updateCoverageText()
        recipeHash = transientHash(record: record)
        requestRender(timestamp: timestamp, cause: "cameraLook")
        return true
    }

    /// S18b: the look catalog finished loading (or changed): the coverage line is rebuilt with it.
    func cameraLookCatalogChanged() {
        profilePanel?.update(variant: activeVariant, record: record, inspection: inspection)
        updateCoverageText()
    }

    /// S17b: the values Develop shows (the predicted head with any live gesture).
    var shownValues: DevelopValues { values }

    /// S17b: the frozen Library selection for a lens batch (the active photo when none is selected).
    var selectedVariantsForBatch: [VariantID] {
        let ids = library.selectionSnapshot().variantIDs
        if !ids.isEmpty { return ids }
        return activeVariant.map { [$0] } ?? []
    }

    /// One Transform command outside a slider gesture (Reset Transform): one revision, or a beep
    /// with the reason when it cannot be applied.
    fileprivate func submitTransform(_ patch: EditPatch, source: String) {
        endInteractionWithCommit()
        guard transformBlockedReason == nil, let variant = activeVariant, let record,
              let base = edits.predictedRecipe(for: variant) ?? record.recipe
        else {
            transformNote = transformBlockedReason ?? ""
            ledger?.record("transformRefused", ["label": patch.historyLabel, "reason": transformNote, "source": source])
            return NSSound.beep()
        }
        let current = base.with(values: values)
        let updated = patch.applied(to: current)
        guard updated.values != current.values else { return NSSound.beep() }
        let timestamp = NSApp.currentEvent?.timestamp
        let ticket = edits.submit(patch, to: variant, gesture: editReference(GestureID(), kind: .command))
        ledger?.record("transformCommand", [
            "variant": variant.description, "label": patch.historyLabel, "source": source, "before": values.perspective.summary,
            "after": updated.perspective.summary, "geomBefore": Self.geometrySummary(values.crop), "geomAfter": Self.geometrySummary(updated.crop),
            "command": ticket?.commandID.description ?? "refused", "newRevision": ticket?.newRevisionID?.description ?? "",
            "inputTs": timestamp ?? -1,
        ])
        guard ticket != nil else {
            transformNote = "\(patch.historyLabel) was not applied: \(edits.editBlockedReason(for: variant) ?? "the edit was refused")"
            refreshSliderAvailability()
            return NSSound.beep()
        }
        transformNote = ""
        let sizeBefore = shownSize
        values.perspective = updated.perspective
        values.crop = updated.crop
        for (field, row) in transformRows { row.setValue(values.perspective[field]) }
        let sizeChanged = sizeBefore?.width != shownSize?.width || sizeBefore?.height != shownSize?.height
        geometryViewChanged(sizeChanged: sizeChanged, timestamp: timestamp, cause: "transform")
    }
}

// MARK: - Quit and catalog close with pending edits (ADR-040 item 3)

extension DevelopController {
    static let drainTimeout: Duration = .seconds(10)

    /// Before the catalog closes (quit, New/Open/Open Recent): ends any gesture with commit,
    /// then waits up to 10 s for every pending command while a sheet says "Saving N edits…".
    /// On failure or timeout it offers Retry / Quit (Close) Without Saving / Cancel. Returns
    /// true when the catalog may close. Nothing is ever labeled Saved that was not acknowledged.
    func prepareForCatalogClose(window: NSWindow?, quitting: Bool) async -> Bool {
        endInteractionWithCommit()
        while true {
            let pending = edits.pendingCount
            if pending == 0, edits.failure == nil { return true }
            ledger?.record("closeDrain", ["pending": pending, "quitting": quitting])
            let sheet = SavingSheet(count: max(pending, 1))
            sheet.present(on: window)
            let outcome = await edits.drain(timeout: Self.drainTimeout)
            await sheet.dismiss()
            ledger?.record("closeDrainOutcome", ["outcome": "\(outcome)", "pending": edits.pendingCount])
            if case .drained = outcome { return true }
            switch await askAfterFailedDrain(window: window, quitting: quitting, outcome: outcome) {
            case .retry:
                edits.retryFailed()
                continue
            case .withoutSaving:
                let deleted = await edits.dropAllPending()
                ledger?.record("closeWithoutSaving", ["checkpointsDeleted": deleted])
                if !deleted {
                    await informRecoveryNextLaunch(window: window)
                }
                return true
            case .cancel:
                return false
            }
        }
    }

    enum FailedDrainChoice {
        case retry
        case withoutSaving
        case cancel
    }

    private func askAfterFailedDrain(window: NSWindow?, quitting: Bool, outcome: DrainOutcome) async -> FailedDrainChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let count = edits.pendingCount
        alert.messageText = count == 1 ? "1 edit is not saved yet." : "\(count) edits are not saved yet."
        switch outcome {
        case .failed(let code):
            alert.informativeText = (edits.failure?.message ?? "Saving failed (\(code.rawValue)).")
                + " Retry, or \(quitting ? "quit" : "close the catalog") without saving them. Edits saved earlier are kept."
        default:
            alert.informativeText = "Saving is taking longer than 10 seconds. Retry, or \(quitting ? "quit" : "close the catalog") "
                + "without saving them. Edits saved earlier are kept."
        }
        let retry = alert.addButton(withTitle: "Retry")
        retry.setAccessibilityIdentifier("quit.alert.retry")
        let without = alert.addButton(withTitle: quitting ? "Quit Without Saving" : "Close Without Saving")
        without.setAccessibilityIdentifier("quit.alert.withoutSaving")
        without.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("quit.alert.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("quit.alert")
        let response = await runAlert(alert, window: window)
        let choice: FailedDrainChoice = switch response {
        case .alertFirstButtonReturn: .retry
        case .alertSecondButtonReturn: .withoutSaving
        default: .cancel
        }
        ledger?.record("closeAlert", ["choice": "\(choice)", "pending": count])
        return choice
    }

    private func informRecoveryNextLaunch(window: NSWindow?) async {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "The unfinished edit will be offered for recovery at the next launch."
        alert.informativeText = "It could not be removed now (the disk may be full). It is never shown as saved."
        alert.addButton(withTitle: "OK").setAccessibilityIdentifier("quit.recoveryNote.ok")
        _ = await runAlert(alert, window: window)
    }

    private func runAlert(_ alert: NSAlert, window: NSWindow?) async -> NSApplication.ModalResponse {
        let response: NSApplication.ModalResponse
        if let window, window.isVisible {
            response = await alert.beginSheetModal(for: window)
            // The completion runs while the sheet is still attached; AppKit ignores `terminate`
            // and panels started before it detaches (S04 RU-9). Wait (bounded) until it has gone.
            for _ in 0..<40 where window.attachedSheet != nil {
                try? await Task.sleep(for: .milliseconds(25))
            }
            await Task.yield()
        } else {
            response = alert.runModal()
        }
        return response
    }
}

/// "Saving N edits…" while quit or catalog close waits for pending commands (ADR-040 item 3).
@MainActor
final class SavingSheet {
    private let panel: NSPanel
    private weak var parent: NSWindow?

    init(count: Int) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 96), styleMask: [.titled], backing: .buffered, defer: false)
        panel.setAccessibilityIdentifier("quit.savingSheet")
        let label = NSTextField(labelWithString: count == 1 ? "Saving 1 edit…" : "Saving \(count) edits…")
        label.setAccessibilityIdentifier("quit.savingSheet.text")
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let stack = NSStackView(views: [spinner, label])
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        panel.contentView = stack
    }

    func present(on window: NSWindow?) {
        guard let window, window.isVisible, window.attachedSheet == nil else { return }
        parent = window
        window.beginSheet(panel)
    }

    func dismiss() async {
        guard let parent else { return }
        parent.endSheet(panel)
        for _ in 0..<40 where parent.attachedSheet != nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}

/// The histogram's rate limit (S09 brief section 4): a computation starts at once when the last
/// one started at least `interval` ago, else at that moment; a newer frame replaces a waiting
/// one, so the last presented frame always gets its histogram, exactly once.
struct HistogramThrottle {
    static let interval = 0.1
    private(set) var lastStart = -Double.infinity

    /// The delay (seconds) before a computation submitted at `now` may start.
    func submit(at now: Double) -> Double {
        max(0, lastStart + Self.interval - now)
    }

    mutating func started(at now: Double) {
        lastStart = now
    }
}

/// Enables the New Snapshot sheet's Create button only while the name is valid (1…256 bytes).
@MainActor
final class SnapshotNameValidator: NSObject, NSTextFieldDelegate {
    private weak var button: NSButton?

    init(button: NSButton) {
        self.button = button
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        button?.isEnabled = SnapshotNames.normalized(field.stringValue) != nil
    }
}

// MARK: - S20d: before/after hooks (S20 brief section 6.3)

extension DevelopController {
    /// A gesture on the After view is live (a slider row, a point curve, the targeted tool): the
    /// Before pane is never re-rendered meanwhile (D2).
    var isAfterGestureActive: Bool {
        tracker.active != nil || curveGesture.active != nil || targeted.drag != nil || curveTargeted.drag != nil
    }

    /// Develop's own fit refinement is running (the Before pane waits for it, ADR-063).
    var isRefiningFitView: Bool { refining }

    /// A click on the Before pane: Fit ↔ 100 % of Develop's view at that point (linked panes). Never a
    /// white balance pick or a targeted adjustment (those belong to the After).
    func beforePaneClicked(atDevicePoint point: CGPoint, timestamp: TimeInterval) {
        guard !whiteBalancePickerActive, targetedMode == nil else { return NSSound.beep() }
        canvasClicked(atDevicePoint: point, timestamp: timestamp)
    }
}
