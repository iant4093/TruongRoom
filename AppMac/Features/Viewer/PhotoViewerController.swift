import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// One read-only photo viewer (S20d; S20 brief section 6.1 "one viewer, three hosts"): a canvas,
/// zoom and pan, render requests through its own ``DevelopRenderCoordinator`` (one in flight, one
/// pending, newer replaces older), the exact-match presentation rule with the viewer's ``FrameRole``,
/// refine on settle (ADR-063) and the frame ledger. Develop's editing canvas keeps its own S04 path in
/// `DevelopController` (unchanged); this class hosts:
/// - **the Library loupe** (`kind == .loupe`, role `.after`): the focused photo's **Saved** head only
///   (D4-14; a pending or failed Develop edit never appears), with its own zoom (`Z`, a click, Space)
///   and pan, the open ladder of the coordinator (memory fit → cached preview of the head hash →
///   embedded camera preview, labeled → accurate fit render) and 100 % through the same full-resolution
///   path as Develop;
/// - **Develop's Before pane** (`kind == .before`, role `.before`): the Before recipe with the After's
///   crop, at the After's zoom and relative position. Its view follows Develop's (clicks and drags are
///   forwarded to Develop, so zoom and pan stay linked); it renders only when its ``BeforeRenderKey``
///   changes, never during a gesture on the After (``BeforeAfterController`` decides). Its coordinator
///   shares Develop's surfaces (`sharesActiveSurfaces`): it never pins, enters or releases full
///   resolution.
///
/// It never reads the catalog itself (the host passes the records), never commits, never creates
/// history and never touches Core Image or the GPU (the canvas only blits). Hidden, it releases its
/// frame and closes its coordinator (the memory budget of document 26).
@MainActor
@Observable
final class PhotoViewerController: PhotoCanvasHost {
    enum Kind: String, Sendable {
        case loupe
        case before
    }

    // MARK: Observable state

    private(set) var variantID: VariantID?
    private(set) var sourceState = DevelopSourceState.loading
    /// The label over the canvas ("Camera preview — …", "Rendering the Before…", "" when exact).
    private(set) var previewLabel = ""
    private(set) var zoom = ZoomLevel.fit
    private(set) var presentedQuality: RenderQuality?
    /// The first 8 hex digits of the recipe on screen ("none" before a render).
    private(set) var shownRecipe8 = "none"

    // MARK: Owned objects

    @ObservationIgnored let kind: Kind
    @ObservationIgnored let role: FrameRole
    @ObservationIgnored let canvas: DevelopCanvasView
    @ObservationIgnored private let service: any DevelopRenderService
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored private let fullClaim: FullResolutionClaim?
    @ObservationIgnored private var coordinator: DevelopRenderCoordinator!
    @ObservationIgnored private var refineRunner: FitRefineRunner!
    /// S07: navigation and 100 % input hold background preview building.
    @ObservationIgnored var scheduler: WorkScheduler?
    @ObservationIgnored let digester: any ContentDigester

    // MARK: Host hooks

    /// Before pane: a click or a drag on it zooms or pans **Develop's** view (linked panes).
    @ObservationIgnored var onClick: ((CGPoint, TimeInterval) -> Void)?
    @ObservationIgnored var onPan: ((CGFloat, CGFloat, TimeInterval) -> Void)?
    @ObservationIgnored var onPanEnded: (() -> Void)?
    /// Before pane: its canvas size, display space or surface changed (the host recomputes the
    /// wanted frame and issues it when it differs).
    @ObservationIgnored var onNeedsRefresh: (() -> Void)?
    /// Before pane: refine only while Develop's own refinement is idle (never two at once).
    @ObservationIgnored var refineAllowed: (() -> Bool)?
    /// Loupe: an accurate fit frame of exactly the Saved head was shown (the disk preview is stored).
    @ObservationIgnored var onSavedHeadRendered: ((VariantID) -> Void)?

    // MARK: Render state

    /// What this viewer shows: the record handed to its coordinator (for the Before pane its head
    /// recipe is the Before recipe), the values rendered and their recipe hash.
    @ObservationIgnored private(set) var record: DevelopSourceRecord?
    @ObservationIgnored private var values: DevelopValues?
    @ObservationIgnored private(set) var recipeHash: SHA256Digest?
    @ObservationIgnored private var catalogID: CatalogID?
    @ObservationIgnored private var handle: RawSourceHandle?
    @ObservationIgnored private var inspection: SourceInspection?
    @ObservationIgnored private var fitReady = false
    @ObservationIgnored private var fullStatus: FullResolutionStatus?
    @ObservationIgnored private var generation: Int64 = 0
    @ObservationIgnored private var requestSequence: UInt64 = 0
    @ObservationIgnored private var center = NormalizedPoint.center
    @ObservationIgnored private(set) var canvasPixels = (width: 1600, height: 1200)
    @ObservationIgnored private(set) var display = DisplaySpace.sRGBFallback
    @ObservationIgnored private(set) var onScreen: FrameIdentity?
    @ObservationIgnored private var onScreenRequestID: UUID?
    /// What the grid thumbnail on the canvas is, while one is (the loupe only; ``CanvasFrameRule/Thumbnail``).
    @ObservationIgnored private var thumbnailKind: CanvasFrameRule.Thumbnail?
    @ObservationIgnored private var onScreenTier = RenderTier.fast
    @ObservationIgnored private(set) var lastIssued: RenderRequest?
    @ObservationIgnored private var requestedRegion: PixelRect?
    @ObservationIgnored private var refining = false
    /// ADR-091 (batch B1-G): this viewer's decode waits for memory on the shared heavy lane, and the
    /// newest wait report taken (reports can arrive out of order).
    @ObservationIgnored private var memoryWaiting = false
    @ObservationIgnored private var memoryWaitSequence: UInt64 = 0
    @ObservationIgnored private(set) var isVisible = false
    /// Before pane: the quality the host asked for (`.full` only when the After's surface fits).
    @ObservationIgnored private var hostQuality = RenderQuality.fit
    /// Before pane: the comparison session the requests belong to (ledger).
    @ObservationIgnored var pairID: UUID?
    /// The persistent clipping indicators (`J`) drawn on this viewer's frames.
    @ObservationIgnored var clipIndicators = false
    /// The loupe shows the labeled camera preview while it renders; the Before pane does not (the
    /// camera's rendering is not the Before recipe).
    private var acceptsEmbeddedPlaceholder: Bool { kind == .loupe }
    @ObservationIgnored private var storedPreviews: Set<SHA256Digest> = []
    /// Loupe: variants whose rendered previews were stored while it was shown (the grid refreshes them).
    @ObservationIgnored private(set) var renderedThisSession: Set<VariantID> = []

    init(
        kind: Kind, service: any DevelopRenderService, device: any RenderDeviceProvider, resolve: @escaping DevelopRenderCoordinator.Resolve,
        fileAccess: any ImportFileAccess, digester: any ContentDigester, ledger: FrameLedger?, fullClaim: FullResolutionClaim?
    ) {
        self.kind = kind
        role = kind == .before ? .before : .after
        self.service = service
        self.digester = digester
        self.ledger = ledger
        self.fullClaim = fullClaim
        canvas = DevelopCanvasView(
            device: device.metalDevice, queue: device.commandQueue,
            identifier: kind == .loupe ? "library.loupe.canvas" : "develop.before.canvas",
            label: kind == .loupe ? "Loupe photo" : "Before photo"
        )
        coordinator = DevelopRenderCoordinator(
            service: service, resolve: resolve, fileAccess: fileAccess,
            deliver: { [weak self] event in self?.handle(event) }, role: role, sharesActiveSurfaces: kind == .before
        )
        refineRunner = FitRefineRunner(service: service, deliver: { [weak self] event in self?.handleRefine(event) })
        canvas.host = self
        if let ledger {
            let viewer = kind.rawValue
            canvas.onPresented = { identity, requestID, input, presented in
                var fields: [String: any Sendable] = [
                    "viewer": viewer, "role": identity.role.rawValue, "variant": identity.variantID.description, "gen": identity.generation,
                    "quality": identity.quality.description, "recipe8": identity.recipeHash.map { String($0.hex.prefix(8)) } ?? "none",
                    "request": requestID.uuidString, "presentedTs": presented,
                ]
                if let input { fields["inputTs"] = input; fields["latencyMs"] = (presented - input) * 1000 }
                ledger.record("viewerPresented", fields)
            }
        }
        updateCanvasAccessibility()
    }

    // MARK: Showing a photo

    /// Shows `record` rendering `values` (identity `recipeHash`): a new presentation generation, the
    /// coordinator's open ladder when visible. The loupe passes the Saved head (`record.recipe`); the
    /// Before pane a record whose recipe is the Before recipe.
    func show(record: DevelopSourceRecord, values: DevelopValues, recipeHash: SHA256Digest, catalogID: CatalogID?, timestamp: TimeInterval?,
              cause: String) {
        // Zoom and relative position are kept across photos, as in Develop (document 02: a deliberate
        // zoom policy when switching photos); the coordinator's open leaves full resolution first.
        let samePhoto = record.variantID == variantID
        cancelRefine()
        generation += 1
        // ADR-115 review E/F finding 6: another photo's frame leaves the canvas at once (the host's name
        // and flag/rating/label target are already this photo's); this photo's placeholder or render
        // fills it next, never the previous photo's pixels under its name.
        clearStaleFrame(active: record.variantID, state: nil)
        self.record = record
        self.values = values
        self.recipeHash = recipeHash
        self.catalogID = catalogID
        variantID = record.variantID
        if !samePhoto {
            handle = nil
            inspection = nil
            fullStatus = nil
            requestedRegion = nil
        }
        fitReady = false
        memoryWaiting = false
        sourceState = .loading
        ledger?.record("viewerOpen", [
            "viewer": kind.rawValue, "role": role.rawValue, "variant": record.variantID.description, "gen": generation,
            "recipe8": String(recipeHash.hex.prefix(8)), "head8": String(record.headRecipeHash.hex.prefix(8)), "cause": cause,
            "pair": pairID?.uuidString ?? "", "inputTs": timestamp ?? -1,
        ])
        if isVisible { open(timestamp: timestamp) }
        updatePreviewLabel()
        updateCanvasAccessibility()
    }

    /// Nothing to show (no photo, or the Before cannot be shown): the canvas is empty.
    func clear(state: DevelopSourceState = .loading) {
        cancelRefine()
        generation += 1
        record = nil
        values = nil
        recipeHash = nil
        variantID = nil
        handle = nil
        inspection = nil
        fitReady = false
        memoryWaiting = false
        fullStatus = nil
        onScreen = nil
        onScreenRequestID = nil
        presentedQuality = nil
        shownRecipe8 = "none"
        sourceState = state
        canvas.show(nil)
        canvas.showThumbnail(nil, of: nil)
        thumbnailKind = nil
        Task { await coordinator.close() }
        updatePreviewLabel()
        updateCanvasAccessibility()
    }

    /// Empties the canvas when its frame must not stay for `active` in `state` (nil: the photo was just
    /// given) — ``CanvasFrameRule``, shared with Develop's canvas.
    private func clearStaleFrame(active: VariantID?, state: DevelopSourceState?) {
        // The thumbnail follows the same rule as a frame (never another photo's; none for an original
        // that changed or went away).
        if CanvasFrameRule.mustClear(onScreen: canvas.thumbnailVariant, active: active, state: state) {
            canvas.showThumbnail(nil, of: nil)
            thumbnailKind = nil
        }
        guard CanvasFrameRule.mustClear(onScreen: onScreen?.variantID, active: active, state: state) else { return }
        onScreen = nil
        onScreenRequestID = nil
        presentedQuality = nil
        shownRecipe8 = "none"
        canvas.show(nil)
    }

    /// Before pane (``BeforeAfterController``): Develop moved to `variant`. A viewer still showing or
    /// opening another photo is cleared now (its frame leaves, and its pending work is stale by generation
    /// and closed), not when the Before revision has been read and built (a catalog read and the After's
    /// first request later).
    ///
    /// Orchestrator 2026-11-02 (Lightroom's behaviour): `thumbnail`, the photo's own grid thumbnail held in
    /// memory, shows at once, labeled "Loading…", until the photo's placeholder or render replaces it; the
    /// canvas is empty only without one. The loupe passes it; the Before pane does not (its photo state is the
    /// Before, not the Saved head the grid thumbnail shows, so it stays empty until the Before's own frame).
    func photoChanged(to variant: VariantID, thumbnail: (image: CGImage, kind: CanvasFrameRule.Thumbnail)? = nil) {
        let opensAnother = variantID.map { $0 != variant } ?? false
        if opensAnother || CanvasFrameRule.mustClear(onScreen: onScreen?.variantID, active: variant, state: nil) { clear() }
        let change = CanvasFrameRule.onPhotoChange(onScreen: onScreen?.variantID, active: variant, thumbnail: thumbnail?.kind)
        if change == .showThumbnail, let thumbnail {
            canvas.showThumbnail(thumbnail.image, of: variant)
            thumbnailKind = thumbnail.kind
        } else if canvas.thumbnailVariant != variant || change == .keepFrame {
            canvas.showThumbnail(nil, of: nil)
            thumbnailKind = nil
        }
        ledger?.record("viewerPhotoChange", ["viewer": kind.rawValue, "variant": variant.description, "shows": "\(change)",
                                             "thumbnail": thumbnail.map { "\($0.kind)" } ?? "none"])
        updatePreviewLabel()
        updateCanvasAccessibility()
    }

    /// Shown or hidden with its workspace or pane. Hidden, its frame and coordinator are released;
    /// shown again, the photo is opened again (memory surfaces make that immediate).
    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        if visible {
            generation += 1
            if record != nil { open(timestamp: NSApp.currentEvent?.timestamp) }
        } else {
            cancelRefine()
            generation += 1
            fitReady = false
            fullStatus = nil
            onScreen = nil
            onScreenRequestID = nil
            presentedQuality = nil
            shownRecipe8 = "none"
            canvas.show(nil)
            canvas.showThumbnail(nil, of: nil)
            thumbnailKind = nil
            if zoom == .actualPixels { fullClaim?.release(.loupe) }
            Task { await coordinator.close() }
        }
        ledger?.record("viewerVisible", ["viewer": kind.rawValue, "visible": visible, "variant": variantID?.description ?? "none"])
        updatePreviewLabel()
        updateCanvasAccessibility()
    }

    /// The catalog closed or changed: forget everything (the shared service is reset by Develop).
    func catalogDidChange() {
        storedPreviews = []
        renderedThisSession = []
        clear()
    }

    /// Loupe: the variants whose rendered previews were stored while shown (and forgets them).
    func takeRenderedThisSession() -> Set<VariantID> {
        defer { renderedThisSession = [] }
        return renderedThisSession
    }

    private func open(timestamp: TimeInterval?) {
        guard let record, let values else { return }
        let context = DevelopOpenContext(generation: generation, values: values, view: currentView(), display: display, catalogID: catalogID,
                                         inputTimestamp: timestamp)
        scheduler?.noteInteraction(.navigation)
        Task { await coordinator.open(record, context: context) }
    }

    /// Loupe: the neighbors (Library display order) are prefetched by its coordinator.
    func setNeighbors(_ records: [DevelopSourceRecord]) {
        Task { await coordinator.setNeighbors(records) }
    }

    func reassertPins() {
        Task { await coordinator.reassertPins() }
    }

    /// S23c / follow-up round 2 (app item 3): an offline Lightroom original renders its kept Smart Preview here too
    /// (the Library loupe and Develop's Before pane), labelled as the proxy, never shown as offline when one is kept.
    func setLightroomProxyResolver(_ resolve: @escaping DevelopRenderCoordinator.ProxyResolve) {
        let coordinator: DevelopRenderCoordinator = self.coordinator
        Task { await coordinator.setProxyResolver(resolve) }
    }

    // MARK: Events from the coordinator

    private func handle(_ event: DevelopEvent) {
        switch event {
        case let .sourceState(variant, eventGeneration, state, inspection, handle):
            guard variant == variantID, eventGeneration <= generation else { return }
            if let inspection { self.inspection = inspection }
            if let handle { self.handle = handle }
            sourceState = state
            ledger?.record("viewerState", ["viewer": kind.rawValue, "variant": variant.description, "state": state.ledgerName])
            if !state.allowsRendering, zoom == .actualPixels { setZoom(.fit, center: .center, timestamp: nil) }
            // No stale pixels: a changed or missing original shows no frame, and an unsupported or failed
            // photo keeps only its own labeled preview or last frame, never another photo's (E/F finding 6).
            clearStaleFrame(active: variantID, state: state)
            updatePreviewLabel()
            updateCanvasAccessibility()
        case .placeholder(let frame):
            if frame.identity.quality == .embedded, !acceptsEmbeddedPlaceholder { return }
            // A rendered thumbnail of the Saved head stays over the camera's own (unedited) preview.
            if onScreen == nil, let kind = thumbnailKind, canvas.thumbnailVariant == frame.identity.variantID,
               !CanvasFrameRule.placeholderReplacesThumbnail(frame.identity.quality, thumbnail: kind) { return }
            present(frame, request: nil)
        case let .fitReady(variant, eventGeneration, _):
            guard variant == variantID, eventGeneration <= generation else { return }
            fitReady = true
            ledger?.record("viewerFitReady", ["viewer": kind.rawValue, "variant": variant.description, "gen": eventGeneration])
            if kind == .before {
                // The host decides when the Before renders (its key); a fresh surface makes it possible.
                onNeedsRefresh?()
            } else {
                requestRender(timestamp: nil, cause: "fitReady")
                if zoom == .actualPixels { enterFullResolution() }
            }
        case let .frame(request, frame):
            present(frame, request: request)
        case let .renderFailed(request, error):
            ledger?.record("viewerRenderFailed", ["viewer": kind.rawValue, "request": request.requestID.uuidString, "code": error.code.rawValue])
            if request.variantID == variantID, request.generation == generation, error.code != .cancelled, error.retryability != .transient {
                sourceState = .failed(error.code)
                updatePreviewLabel()
                updateCanvasAccessibility()
            } else if request.variantID == variantID, error.code == .resourceUnavailable, error.retryability == .transient, fitReady {
                // The fit surface was evicted (memory pressure): open again.
                fitReady = false
                open(timestamp: nil)
            }
        case .superseded(let request):
            ledger?.record("viewerSuperseded", ["viewer": kind.rawValue, "request": request.requestID.uuidString, "gen": request.generation])
        case let .fullResolution(variant, _, status):
            guard variant == variantID, zoom == .actualPixels, kind == .loupe else { return }
            fullStatus = status
            requestRender(timestamp: nil, cause: "fullReady")
        case let .fullResolutionFailed(variant, _, error):
            ledger?.record("viewerFullFailed", ["viewer": kind.rawValue, "variant": variant.description, "code": error.code.rawValue])
            updatePreviewLabel()
        case .prefetched:
            break
        case let .memoryWait(variant, eventGeneration, wait):
            // ADR-091 item 3: the decode waits for memory; the label says so (never a silent stall).
            ledger?.record("viewerMemoryWait", ["viewer": kind.rawValue, "variant": variant.description, "phase": wait.phase.rawValue,
                                                "seq": Int(wait.sequence), "footprint": wait.footprintBytes, "estimate": wait.estimateBytes])
            guard variant == variantID, eventGeneration <= generation, wait.sequence > memoryWaitSequence else { return }
            memoryWaitSequence = wait.sequence
            memoryWaiting = wait.isWaiting
            updatePreviewLabel()
        case let .memoryFailed(variant, eventGeneration, error):
            // The failed state follows as `.sourceState` (the coordinator reports the memory failure first).
            let facts = error.memoryAdmission
            ledger?.record("viewerMemoryFailed", ["viewer": kind.rawValue, "variant": variant.description,
                                                  "footprint": facts?.footprintBytes ?? -1, "estimate": facts?.estimateBytes ?? -1])
            guard variant == variantID, eventGeneration <= generation else { return }
            memoryWaiting = false
            updatePreviewLabel()
        }
    }

    // MARK: Rendering

    private var presentationState: PresentationState {
        PresentationState(variantID: variantID, generation: generation, recipeHash: recipeHash, diagnostic: .none,
                          displaySpaceID: display.identifier, clipIndicators: clipIndicators, role: role)
    }

    /// The oriented full-resolution size of the source (from the provider once inspected).
    private var imageSize: (width: Int, height: Int)? {
        if let inspection, inspection.inspection.nativeWidth > 0, let handle {
            return handle.orientation.orientedSize(width: inspection.inspection.nativeWidth, height: inspection.inspection.nativeHeight)
        }
        if let record {
            return ExifOrientation(normalizing: record.orientation).orientedSize(width: record.declaredWidth, height: record.declaredHeight)
        }
        return nil
    }

    /// The shown (output) frame's full-resolution size: the recipe's crop, perspective and (S17b, batch
    /// B1-H) lens geometry applied.
    var shownSize: (width: Int, height: Int)? {
        guard let size = imageSize, let values else { return nil }
        let plan = GeometryPlan(values: values, sourceWidth: size.width, sourceHeight: size.height)
        return (plan.outputWidth, plan.outputHeight)
    }

    private func currentView() -> ViewTransform {
        ViewTransform(zoom: zoom, center: center, canvasPixelWidth: canvasPixels.width, canvasPixelHeight: canvasPixels.height)
    }

    private func mapping() -> CanvasSourceMapping? {
        guard let size = imageSize, let values else { return nil }
        return CanvasSourceMapping(crop: values.crop, perspective: values.perspective, sourceWidth: size.width, sourceHeight: size.height,
                                   view: currentView())
    }

    private func sourceRegion(forShown shown: PixelRect) -> PixelRect {
        mapping()?.sourceRegion(forShown: shown) ?? shown
    }

    /// Loupe: issues a render of the current state (the coordinator keeps one pending).
    func requestRender(timestamp: TimeInterval?, cause: String) {
        guard kind == .loupe else { return issue(cause: cause) }
        guard isVisible, let variantID, let handle, let recipeHash, let values, fitReady, sourceState.allowsRendering, let size = shownSize
        else { return }
        let view = currentView()
        var region: PixelRect?
        var quality = RenderQuality.fit
        if zoom == .actualPixels {
            let wanted = ViewGeometry.requestRegion(view: view, imageWidth: size.width, imageHeight: size.height)
            region = wanted
            requestedRegion = wanted
            if let fullStatus, fullStatus.visibleReady, fullStatus.region.contains(sourceRegion(forShown: wanted)) { quality = .full }
        }
        send(RenderRequest(
            variantID: variantID, generation: generation, sequence: nextSequence(), source: handle, values: values, recipeHash: recipeHash,
            quality: quality, view: view, region: region, diagnostic: .none, clipIndicators: clipIndicators, display: display,
            inputTimestamp: timestamp, role: role, pairID: pairID
        ), cause: cause)
    }

    // MARK: The Before pane's view (linked to Develop's)

    /// Before pane: the frame it would render now at the After's zoom and relative position, with
    /// `quality` (``BeforeRenderPolicy/quality(afterQuality:beforeOverrides:afterOverrides:)``). Nil
    /// while nothing can be rendered.
    func wantedKey(zoom: ZoomLevel, center: NormalizedPoint, quality: RenderQuality) -> BeforeRenderKey? {
        guard kind == .before, isVisible, let variantID, let recipeHash, fitReady, sourceState.allowsRendering, let size = shownSize else {
            return nil
        }
        let view = ViewTransform(zoom: zoom, center: center, canvasPixelWidth: canvasPixels.width, canvasPixelHeight: canvasPixels.height)
        let region = zoom == .actualPixels ? ViewGeometry.requestRegion(view: view, imageWidth: size.width, imageHeight: size.height) : nil
        return BeforeRenderKey(
            variantID: variantID, recipeHash: recipeHash, zoom: zoom, canvasPixelWidth: canvasPixels.width, canvasPixelHeight: canvasPixels.height,
            region: region, quality: quality, displaySpaceID: display.identifier, clipIndicators: clipIndicators
        )
    }

    /// Before pane: follows Develop's view. A pan within the requested region's margin only moves the
    /// frame (no render); the host issues a render when the wanted key changes (``issue(cause:)``).
    func follow(zoom newZoom: ZoomLevel, center newCenter: NormalizedPoint, quality: RenderQuality) {
        guard kind == .before else { return }
        if newZoom != zoom { canvas.window?.invalidateCursorRects(for: canvas) }
        zoom = newZoom
        center = newCenter
        hostQuality = quality
        updateViewport()
    }

    /// Before pane: renders the current state (a new presentation generation: frames of an older view
    /// are never shown).
    func issue(cause: String) {
        guard kind == .before, isVisible, let variantID, let handle, let recipeHash, let values, fitReady, sourceState.allowsRendering,
              let size = shownSize
        else { return }
        generation += 1
        let view = currentView()
        var region: PixelRect?
        if zoom == .actualPixels {
            region = ViewGeometry.requestRegion(view: view, imageWidth: size.width, imageHeight: size.height)
            requestedRegion = region
        }
        send(RenderRequest(
            variantID: variantID, generation: generation, sequence: nextSequence(), source: handle, values: values, recipeHash: recipeHash,
            quality: zoom == .actualPixels ? hostQuality : .fit, view: view, region: region, diagnostic: .none,
            clipIndicators: clipIndicators, display: display, inputTimestamp: NSApp.currentEvent?.timestamp, role: role, pairID: pairID
        ), cause: cause)
    }

    private func nextSequence() -> UInt64 {
        requestSequence += 1
        return requestSequence
    }

    private func send(_ request: RenderRequest, cause: String) {
        lastIssued = request
        ledger?.record("viewerRequest", [
            "viewer": kind.rawValue, "role": role.rawValue, "request": request.requestID.uuidString, "cause": cause,
            "sequence": request.sequence, "variant": request.variantID.description, "gen": request.generation,
            "quality": request.quality.description, "zoom": request.view.zoom.rawValue, "recipe8": String(request.recipeHash.hex.prefix(8)),
            "head8": record.map { String($0.headRecipeHash.hex.prefix(8)) } ?? "none", "pair": request.pairID?.uuidString ?? "",
            "canvas": [request.view.canvasPixelWidth, request.view.canvasPixelHeight], "region": request.region?.description ?? "",
            "inputTs": request.inputTimestamp ?? -1,
        ])
        let coordinator: DevelopRenderCoordinator = self.coordinator
        Task { await coordinator.render(request) }
        noteRefine(request)
    }

    private func present(_ frame: PresentationFrame, request: RenderRequest?) {
        let state = presentationState
        // S09b (batch B1-G): the tiers take part in the rule here as in Develop's canvas: a fast frame
        // that finishes after the refined frame of the same state never replaces it (`lowerTier`).
        let decision = PresentationRule.decide(frame.identity, current: state, onScreen: onScreen, tier: frame.tier, onScreenTier: onScreenTier)
        let identity = frame.identity
        guard decision == .present else {
            if case .reject(let reason) = decision {
                ledger?.record("viewerRejected", [
                    "viewer": kind.rawValue, "reason": reason.rawValue, "role": identity.role.rawValue, "variant": identity.variantID.description,
                    "gen": identity.generation, "stateGen": state.generation, "quality": identity.quality.description,
                    "request": frame.requestID.uuidString, "tier": frame.tier.rawValue, "onScreenTier": onScreenTier.rawValue,
                ])
            }
            return
        }
        onScreen = identity
        onScreenRequestID = frame.requestID
        onScreenTier = frame.tier
        presentedQuality = identity.quality
        shownRecipe8 = identity.recipeHash.map { String($0.hex.prefix(8)) } ?? "none"
        canvas.show(frame)
        ledger?.record("viewerPresent", [
            "viewer": kind.rawValue, "role": identity.role.rawValue, "variant": identity.variantID.description, "gen": identity.generation,
            "quality": identity.quality.description, "recipe8": shownRecipe8, "approx": identity.approximation.rawValue,
            "head8": record.map { String($0.headRecipeHash.hex.prefix(8)) } ?? "none", "request": frame.requestID.uuidString,
            "tier": frame.tier.rawValue, "zoom": zoom.rawValue, "pair": pairID?.uuidString ?? "", "imageWidth": frame.imageWidth,
            "imageHeight": frame.imageHeight, "approximation": frame.approximation ?? "",
        ])
        storePreviewsIfSavedHead(identity)
        updatePreviewLabel()
        updateCanvasAccessibility()
    }

    /// Loupe: an accurate fit frame of exactly the Saved head fills the disk preview cache once per
    /// head hash (as Develop does, D4-14). The Before pane never stores previews (not a head).
    private func storePreviewsIfSavedHead(_ identity: FrameIdentity) {
        guard kind == .loupe, identity.quality == .fit, identity.approximation == .none, zoom == .fit, let record,
              identity.recipeHash == record.headRecipeHash, identity.variantID == record.variantID,
              !storedPreviews.contains(record.headRecipeHash)
        else { return }
        storedPreviews.insert(record.headRecipeHash)
        renderedThisSession.insert(record.variantID)
        let catalogID = self.catalogID
        let coordinator: DevelopRenderCoordinator = self.coordinator
        Task { await coordinator.storePreviews(record: record, catalogID: catalogID) }
        onSavedHeadRendered?(record.variantID)
    }

    private func updatePreviewLabel() {
        // Orchestrator 2026-11-02: the photo's grid thumbnail, scaled up, while its preview loads.
        if onScreen == nil, canvas.thumbnailVariant != nil, !memoryWaiting {
            previewLabel = DevelopStatusText.loadingFromThumbnail
            return
        }
        guard variantID != nil else { previewLabel = ""; return }
        let label: String
        // ADR-091 item 3: the photo's decode waits for memory on the heavy lane (the proxy prefix still applies).
        if memoryWaiting, sourceState.allowsRendering {
            label = DevelopStatusText.waitingForMemory
        } else {
            switch kind {
            case .before:
                label = ViewerStatusText.beforePane(quality: presentedQuality, zoom: zoom, state: sourceState)
            case .loupe:
                label = DevelopStatusText.previewLabel(
                    quality: presentedQuality, state: sourceState, zoom: zoom, diagnostic: false,
                    updatingFull: zoom == .actualPixels && presentedQuality == .fit,
                    fitTier: onScreenTier, refining: refining,
                    renderedSource: record?.recipe?.providerConfig.isRendered == true
                )
            }
        }
        // Follow-up round 2 (app item 3): a Smart Preview proxy is labelled as such, as in Develop (docs/20, WF-13).
        if record?.lightroomOffline?.hasProxy == true, sourceState.allowsRendering {
            previewLabel = DevelopLightroomOffline.proxyLabel + (label.isEmpty ? "" : " · " + label)
        } else {
            previewLabel = label
        }
    }

    /// `viewer=… active=… variant=… gen=… recipe=<hash8> head=<hash8> quality=… role=… state=… zoom=…
    /// tier=… approx=… frame=… mode=…` (the UI tests read it; document 35 frame identity).
    private func updateCanvasAccessibility() {
        let identity = onScreen
        // Orchestrator 2026-11-02: with no frame yet, the photo's grid thumbnail is what the canvas shows.
        let thumbnail = identity == nil ? canvas.thumbnailVariant : nil
        let value = [
            "viewer=\(kind.rawValue)",
            // While only the thumbnail shows (the record is still being read), the photo it belongs to is the one opening.
            "active=\(variantID?.description ?? thumbnail?.description ?? "none")",
            "variant=\(identity?.variantID.description ?? thumbnail?.description ?? "none")",
            "gen=\(identity?.generation ?? 0)",
            "recipe=\(identity?.recipeHash.map { String($0.hex.prefix(8)) } ?? "none")",
            "head=\(record.map { String($0.headRecipeHash.hex.prefix(8)) } ?? "none")",
            "quality=\(identity?.quality.description ?? (thumbnail == nil ? "none" : "thumbnail"))",
            "role=\(identity?.role.rawValue ?? role.rawValue)",
            "state=\(sourceState.ledgerName)",
            "zoom=\(zoom.rawValue)",
            "tier=\(identity == nil ? "none" : onScreenTier.rawValue)",
            "approx=\(identity?.approximation.rawValue ?? "none")",
            "frame=\(onScreenRequestID.map { String($0.uuidString.prefix(8)) } ?? "none")",
            "mode=\(kind == .loupe ? "loupe" : "before")",
            // The shown (output) frame's full-resolution size: the Before's equals the After's when
            // the crop is substituted (the panes line up).
            "size=\(shownSize.map { "\($0.width)x\($0.height)" } ?? "none")",
            "visible=\(isVisible ? "yes" : "no")",
        ].joined(separator: " ")
        canvas.setAccessibilityValue(value)
    }

    // MARK: PhotoCanvasHost

    /// The window's screen color space (SDR), as Develop's (a change re-renders display frames only).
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
        generation += 1
        if kind == .before { onNeedsRefresh?() } else { requestRender(timestamp: nil, cause: "display") }
    }

    func canvasDrawableSizeChanged(width: Int, height: Int) {
        guard width > 0, height > 0, width != canvasPixels.width || height != canvasPixels.height else { return }
        canvasPixels = (width, height)
        if display.identifier == DisplaySpace.sRGBFallback.identifier { updateDisplaySpace() }
        updateViewport()
        if kind == .before {
            onNeedsRefresh?()
        } else {
            generation += 1
            requestRender(timestamp: nil, cause: "resize")
        }
    }

    var zoomIsActualPixels: Bool { zoom == .actualPixels }

    var zoomAllowed: Bool { variantID != nil && sourceState.allowsRendering && kind == .loupe }

    func canvasClicked(atDevicePoint point: CGPoint, timestamp: TimeInterval) {
        if kind == .before {
            onClick?(point, timestamp)
            return
        }
        if zoom == .fit {
            guard let mapping = mapping() else { return }
            setZoom(.actualPixels, center: mapping.normalizedShownPoint(canvasX: Double(point.x), canvasY: Double(point.y)), timestamp: timestamp)
        } else {
            setZoom(.fit, center: center, timestamp: timestamp)
        }
    }

    func canvasPanned(deviceDeltaX dx: CGFloat, deltaY dy: CGFloat, timestamp: TimeInterval) {
        if kind == .before {
            onPan?(dx, dy, timestamp)
            return
        }
        guard zoom == .actualPixels, let size = shownSize else { return }
        scheduler?.noteInteraction(.fullResolution)
        center = ViewGeometry.panned(center: center, deltaX: Double(dx), deltaY: Double(dy), imageWidth: size.width, imageHeight: size.height)
        updateViewport()
        let visible = ViewGeometry.visibleRect(view: currentView(), imageWidth: size.width, imageHeight: size.height)
        if let requestedRegion, requestedRegion.contains(visible) { return }
        generation += 1
        requestRender(timestamp: timestamp, cause: "pan")
        if let fullStatus, fullStatus.region.contains(sourceRegion(forShown: visible)) { return }
        enterFullResolution()
    }

    func canvasPanEnded() {
        if kind == .before {
            onPanEnded?()
            return
        }
        ledger?.record("viewerPanEnded", ["viewer": kind.rawValue, "gen": generation, "center": [center.x, center.y]])
    }

    // MARK: Zoom (loupe)

    func toggleZoom(timestamp: TimeInterval?) {
        setZoom(zoom == .fit ? .actualPixels : .fit, center: zoom == .fit ? .center : center, timestamp: timestamp)
    }

    func setZoom(_ level: ZoomLevel, center newCenter: NormalizedPoint, timestamp: TimeInterval?) {
        guard kind == .loupe, variantID != nil else { return }
        if level == .actualPixels, !zoomAllowed { return }
        let previous = zoom
        zoom = level
        center = newCenter
        generation += 1
        scheduler?.noteInteraction(.fullResolution)
        updateViewport()
        canvas.window?.invalidateCursorRects(for: canvas)
        ledger?.record("viewerZoom", ["viewer": kind.rawValue, "zoom": level.rawValue, "gen": generation, "inputTs": timestamp ?? -1])
        if level == .fit, previous == .actualPixels {
            fullStatus = nil
            fullClaim?.release(.loupe)
            Task { await coordinator.leaveFullResolution() }
        }
        requestRender(timestamp: timestamp, cause: "zoom")
        if level == .actualPixels { enterFullResolution() }
        updatePreviewLabel()
        updateCanvasAccessibility()
    }

    private func enterFullResolution() {
        guard kind == .loupe, isVisible, fitReady, let size = shownSize, sourceState.allowsRendering else { return }
        let visible = sourceRegion(forShown: ViewGeometry.visibleRect(view: currentView(), imageWidth: size.width, imageHeight: size.height))
        fullClaim?.claim(.loupe)
        let generation = self.generation
        let coordinator: DevelopRenderCoordinator = self.coordinator
        Task { await coordinator.enterFullResolution(generation: generation, visible: visible) }
    }

    private func updateViewport() {
        guard let size = shownSize else { return }
        let origin = ViewGeometry.viewportOrigin(center: center, imageWidth: size.width, imageHeight: size.height,
                                                 canvasWidth: canvasPixels.width, canvasHeight: canvasPixels.height)
        canvas.viewportOrigin = origin
        guard kind == .loupe else { return }
        if size.width > canvasPixels.width || size.height > canvasPixels.height {
            center = NormalizedPoint(
                x: size.width > canvasPixels.width ? (Double(origin.x) + Double(canvasPixels.width) / 2) / Double(size.width) : 0.5,
                y: size.height > canvasPixels.height ? (Double(origin.y) + Double(canvasPixels.height) / 2) / Double(size.height) : 0.5
            )
        }
    }

    // MARK: Refine on settle (ADR-063 item 1)

    /// A viewer has no gestures: every request is settled. The Before pane refines only while
    /// Develop's own refinement is idle; ``settleRefine()`` is called again when it becomes idle.
    private func noteRefine(_ request: RenderRequest) {
        let settled = refineAllowed?() ?? true
        let runner: FitRefineRunner = refineRunner
        Task { await runner.note(request, settled: settled) }
    }

    /// The last issued request is settled now (Before pane: Develop's refinement went idle).
    func settleRefine() {
        guard let request = lastIssued, request.generation == generation, request.recipeHash == recipeHash, refineAllowed?() ?? true else { return }
        let runner: FitRefineRunner = refineRunner
        Task { await runner.settle(request) }
    }

    func cancelRefine() {
        let runner: FitRefineRunner = refineRunner
        Task { await runner.cancel() }
        if refining {
            refining = false
            updatePreviewLabel()
        }
    }

    /// True while this viewer's refinement runs.
    var isRefining: Bool { refining }

    private func handleRefine(_ event: FitRefineEvent) {
        switch event {
        case .started(let request):
            refining = request.variantID == variantID
            ledger?.record("viewerRefineStarted", ["viewer": kind.rawValue, "request": request.requestID.uuidString, "gen": request.generation])
            updatePreviewLabel()
        case let .finished(request, outcome):
            refining = false
            ledger?.record("viewerRefine", [
                "viewer": kind.rawValue, "request": request.requestID.uuidString, "gen": request.generation,
                "tier": outcome.report.tier.rawValue, "seconds": outcome.report.seconds, "frame": outcome.frame != nil,
            ])
            if let frame = outcome.frame { present(frame, request: request) } else { updatePreviewLabel() }
        case let .cancelled(request, seconds):
            refining = false
            ledger?.record("viewerRefineCancelled", ["viewer": kind.rawValue, "request": request.requestID.uuidString, "seconds": seconds])
            updatePreviewLabel()
        case let .failed(request, error):
            refining = false
            ledger?.record("viewerRefineFailed", ["viewer": kind.rawValue, "request": request.requestID.uuidString, "code": error.code.rawValue])
            updatePreviewLabel()
        }
    }
}
