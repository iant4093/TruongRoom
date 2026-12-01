import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// Develop's before/after (S20d; S20 brief section 6.3; document 02 keymap `\`, Y, ⌥Y, ⇧Y; WF-08).
///
/// - **Before** is the active photo's import baseline (`baseline_revision`) by default, or a snapshot or
///   History step chosen with "Set as Before" (session UI state per photo, ``BeforeSourceMemory``).
/// - **Same geometry and zoom:** the Before recipe is rendered with the After's crop, straighten,
///   turns and flip (C20-20; Transform and lens corrections are its own, a real difference) at the
///   After's zoom and relative position; clicks and drags on the Before pane zoom and pan Develop's
///   view, so the panes stay linked.
/// - **Not re-rendered during an After gesture (D2):** the Before pane renders only when its
///   ``BeforeRenderKey`` changes, and the key is not even evaluated while a gesture on the After is
///   live (slider, curve, targeted tool); it is checked again when the gesture ends. The frame on
///   screen is kept (cached by its recipe hash in the frame itself).
/// - **Nothing is written (D3):** no command, history step, recipe, export or Saved state. The mode is
///   window UI state; the Option diagnostic shows on the After only (document 28).
/// - **Refine on settle (ADR-063):** the Before pane refines only while Develop's own refinement is
///   idle, so the two never run together for longer than one cancelled band.
@MainActor
@Observable
final class BeforeAfterController {
    // MARK: Observable state

    private(set) var mode = BeforeAfterMode.off
    /// "Before: Import", "Before: Snapshot Warm", "Before: <step label>".
    private(set) var beforeLabel = BeforeSource.importBaseline.label
    /// The Before is shown with the After's crop (the label's tooltip says so).
    private(set) var cropSubstituted = false
    /// Why the Before cannot be shown now (nil when it can).
    private(set) var unavailableReason: String?
    /// The chosen source's kind for the active photo ("baseline", "snapshot", "history").
    private(set) var sourceKind = BeforeSource.importBaseline.kindName

    // MARK: Objects

    @ObservationIgnored let viewer: PhotoViewerController
    @ObservationIgnored private let sessions: CatalogSessionController
    @ObservationIgnored private let digester: any ContentDigester
    @ObservationIgnored private let ledger: FrameLedger?
    /// Develop's view and gesture state, read when the key is evaluated.
    @ObservationIgnored weak var develop: DevelopController?

    // MARK: State

    @ObservationIgnored private var sources: [VariantID: BeforeSource] = [:]
    @ObservationIgnored private var sourceOrder: [VariantID] = []
    /// The decoded Before revision of the active photo and its source.
    @ObservationIgnored private var loaded: (variant: VariantID, source: BeforeSource, revision: ComparisonRevision)?
    /// The After facts the shown Before record was built from (the photo's file facts and crop).
    @ObservationIgnored private var builtFor: (file: FileFacts, crop: CropValues)?
    @ObservationIgnored private var loadSerial = 0
    /// The latest After request and its context (re-evaluated when a gesture ends).
    @ObservationIgnored private var lastAfter: AfterState?
    @ObservationIgnored private var requestedKey: BeforeRenderKey?
    @ObservationIgnored private var developVisible = false
    @ObservationIgnored private(set) var pairID: UUID?
    /// The split divider's position (fraction of the canvas width).
    static let splitFraction: CGFloat = 0.5

    struct AfterState {
        let request: RenderRequest
        let record: DevelopSourceRecord
        let crop: CropValues
        let clipIndicators: Bool
        let catalogID: CatalogID?
    }

    /// What the Before record takes from the After photo's record. A new head revision of the After
    /// (every Saved edit) is not among them, so a Saved edit never rebuilds the Before.
    struct FileFacts: Hashable {
        let variantID: VariantID
        let sourceHash: SHA256Digest?
        let rootID: SourceRootID
        let relativePath: String
        let availability: LocationAvailability
        let verifiedSize: Int64
        let verifiedModificationNanoseconds: Int64?
        let orientation: Int

        init(_ record: DevelopSourceRecord) {
            variantID = record.variantID
            sourceHash = record.sourceHash
            rootID = record.rootID
            relativePath = record.relativePath
            availability = record.availability
            verifiedSize = record.verifiedSize
            verifiedModificationNanoseconds = record.verifiedModificationNanoseconds
            orientation = record.orientation
        }
    }

    init(viewer: PhotoViewerController, sessions: CatalogSessionController, digester: any ContentDigester, ledger: FrameLedger?) {
        self.viewer = viewer
        self.sessions = sessions
        self.digester = digester
        self.ledger = ledger
        viewer.onNeedsRefresh = { [weak self] in self?.refresh(cause: "beforeReady") }
        viewer.refineAllowed = { [weak self] in self?.develop?.isRefiningFitView == false }
    }

    // MARK: Commands

    /// Why the before/after modes cannot be used now, or nil.
    var blockedReason: String? {
        guard let develop, develop.activeVariant != nil else { return ViewerStatusText.noPhoto }
        if develop.cropTool.isActive { return ViewerStatusText.cropToolOpen }
        return nil
    }

    /// Why "Set as Before" (a snapshot's or a History row's context menu) and "Use Import as
    /// Before" cannot be used now, or nil. Batch B1-H (orchestrator decision 2026-10-11): they are
    /// disabled while the crop tool is open, as the before/after modes are; setting the Before
    /// shows the comparison, which the open tool refuses.
    var setAsBeforeBlockedReason: String? {
        guard let develop, develop.activeVariant != nil else { return ViewerStatusText.noPhoto }
        if develop.cropTool.isActive { return ViewerStatusText.setAsBeforeCropToolOpen }
        return nil
    }

    /// A before/after key (from the key router; Develop only, never in a text field).
    func handleKey(_ key: BeforeAfterKey, source: String) {
        setMode(BeforeAfterKeyRule.mode(after: key, current: mode), source: source)
    }

    func setMode(_ newMode: BeforeAfterMode, source: String) {
        if newMode != .off, let reason = blockedReason {
            ledger?.record("beforeAfterRefused", ["mode": newMode.rawValue, "reason": reason, "source": source])
            NSSound.beep()
            return
        }
        guard newMode != mode else { return }
        let previous = mode
        mode = newMode
        // ⇧Y: the Before canvas lies over the After and shows its left half (divider at the middle;
        // a draggable divider is not in this slice).
        viewer.canvas.visibleWidthFraction = newMode == .split ? Self.splitFraction : nil
        if newMode == .off {
            pairID = nil
            viewer.pairID = nil
            requestedKey = nil
            viewer.setVisible(false)
        } else if previous == .off {
            pairID = UUID()
            viewer.pairID = pairID
            requestedKey = nil
            viewer.setVisible(developVisible)
            loadBefore(cause: "modeOn")
        } else {
            // Another layout: the pane sizes change (the canvases report it); same Before.
            requestedKey = nil
            refresh(cause: "layout")
        }
        ledger?.record("beforeAfterMode", [
            "mode": newMode.rawValue, "previous": previous.rawValue, "source": source, "pair": pairID?.uuidString ?? "",
            "variant": develop?.activeVariant?.description ?? "none", "before": sourceKind,
        ])
    }

    /// "Set as Before" (a snapshot's or a History row's context menu): the Before of the active photo
    /// for this session. Shows the side-by-side view when no comparison is shown yet.
    func setBefore(_ newSource: BeforeSource, for variant: VariantID, source: String) {
        // The controls are disabled while the crop tool is open; a call that still arrives changes nothing.
        guard develop?.cropTool.isActive != true else {
            ledger?.record("beforeSourceRefused", ["variant": variant.description, "source": source, "reason": "cropToolOpen"])
            return
        }
        let remembered = BeforeSourceMemory.remember(newSource, for: variant, in: sources, order: sourceOrder)
        sources = remembered.sources
        sourceOrder = remembered.order
        ledger?.record("beforeSourceSet", ["variant": variant.description, "kind": newSource.kindName,
                                           "revision": newSource.revision?.description ?? "baseline", "source": source])
        guard variant == develop?.activeVariant else { return }
        if mode == .off {
            setMode(.leftRight, source: "setAsBefore")
        } else {
            pairID = UUID()
            viewer.pairID = pairID
            loadBefore(cause: "setAsBefore")
        }
    }

    /// The Before source of `variant` in this session.
    func beforeSource(for variant: VariantID?) -> BeforeSource {
        variant.flatMap { sources[$0] } ?? .importBaseline
    }

    // MARK: Develop's events

    /// Develop issued an After request (every render: slider ticks too). The key is evaluated only
    /// when no gesture is live.
    func afterRequested(_ state: AfterState, gestureActive: Bool) {
        lastAfter = state
        guard mode.showsBefore, developVisible else { return }
        if gestureActive { return }
        // The After's crop or the photo record changed (an undo, a rotate, a crop, another photo): the
        // Before record is rebuilt with the new crop.
        if let loaded, loaded.variant == state.record.variantID,
           builtFor?.file != FileFacts(state.record) || builtFor?.crop != state.crop {
            build(loaded.revision, source: loaded.source, after: state, cause: "afterChanged")
            return
        }
        refresh(cause: "afterRequest")
    }

    /// A gesture on the After began: a Before refinement still running stops (the drag's frames come
    /// first, and the Before is not re-rendered until the gesture ends).
    func afterGestureBegan() {
        // The window the independent check (V108b) uses: no Before request may fall inside it.
        ledger?.record("afterGestureBegan", ["mode": mode.rawValue, "pair": pairID?.uuidString ?? ""])
        guard mode.showsBefore else { return }
        viewer.cancelRefine()
    }

    /// A gesture on the After ended (slider, curve, targeted tool): the Before is checked again.
    func afterGestureEnded() {
        ledger?.record("afterGestureEnded", ["mode": mode.rawValue, "pair": pairID?.uuidString ?? ""])
        guard mode.showsBefore, let lastAfter else { return }
        afterRequested(lastAfter, gestureActive: false)
    }

    /// Develop's refinement became idle: the Before's settled request may refine now.
    func developRefineIdle() {
        guard mode.showsBefore else { return }
        viewer.settleRefine()
    }

    /// The active photo changed (or none): its own Before source is loaded when a mode is on.
    func activeChanged(_ variant: VariantID?) {
        loaded = nil
        builtFor = nil
        requestedKey = nil
        lastAfter = nil
        loadSerial += 1
        let source = beforeSource(for: variant)
        beforeLabel = source.label
        sourceKind = source.kindName
        cropSubstituted = false
        unavailableReason = nil
        guard let variant else {
            viewer.clear()
            return
        }
        // ADR-115 review E/F finding 6: the previous photo's Before leaves the pane now, not when this
        // photo's Before revision has been read and built.
        viewer.photoChanged(to: variant)
        if mode.showsBefore { loadBefore(cause: "photoChanged") }
    }

    func developVisibilityChanged(_ visible: Bool) {
        developVisible = visible
        requestedKey = nil
        viewer.setVisible(visible && mode.showsBefore)
    }

    /// The crop tool opened: it shows the whole frame, so the comparison ends (Lightroom recalled).
    func cropToolBegan() {
        if mode != .off { setMode(.off, source: "cropTool") }
    }

    func catalogDidChange() {
        sources = [:]
        sourceOrder = []
        loaded = nil
        builtFor = nil
        lastAfter = nil
        requestedKey = nil
        loadSerial += 1
        viewer.catalogDidChange()
        if mode != .off { setMode(.off, source: "catalog") }
    }

    // MARK: Loading and building the Before

    private func loadBefore(cause: String) {
        guard let develop, let variant = develop.activeVariant else { return }
        let source = beforeSource(for: variant)
        beforeLabel = source.label
        sourceKind = source.kindName
        unavailableReason = nil
        loadSerial += 1
        let serial = loadSerial
        Task { [weak self] in
            guard let self, let query = await self.sessions.currentStore?.developQuery else { return }
            let comparison: ComparisonRevision?
            do {
                comparison = try await query.comparisonRevision(for: variant, revision: source.revision)
            } catch {
                comparison = nil
            }
            guard self.loadSerial == serial, self.develop?.activeVariant == variant else { return }
            guard let comparison else {
                self.unavailable(ViewerStatusText.beforeUnavailable(nil), cause: cause)
                return
            }
            self.loaded = (variant, source, comparison)
            self.ledger?.record("beforeLoaded", [
                "variant": variant.description, "kind": source.kindName, "revision": comparison.revisionID.description,
                "recipe8": String(comparison.recipeHash.hex.prefix(8)), "baseline": comparison.isBaseline, "cause": cause,
                "decoded": comparison.recipe != nil,
            ])
            if let after = self.lastAfter, after.record.variantID == variant {
                self.build(comparison, source: source, after: after, cause: cause)
            }
            // Otherwise the next After request builds it.
        }
    }

    /// The Before record: the After photo's record (file facts, decoder pin facts) with the Before
    /// recipe, aligned to the After's crop, as its head. Its hash is the stored revision's when nothing
    /// was substituted, else the hash of the aligned recipe's exact bytes.
    private func build(_ revision: ComparisonRevision, source: BeforeSource, after: AfterState, cause: String) {
        builtFor = (FileFacts(after.record), after.crop)
        guard let recipe = revision.recipe else {
            unavailable(ViewerStatusText.beforeUnavailable(revision.recipeFailure), cause: cause)
            return
        }
        let aligned = BeforeRenderPolicy.aligned(recipe, afterCrop: after.crop)
        let substituted = BeforeRenderPolicy.cropSubstituted(recipe, afterCrop: after.crop)
        let bytes: Data
        let hash: SHA256Digest
        if substituted {
            guard let encoded = try? aligned.encoded() else {
                unavailable(ViewerStatusText.beforeUnavailable(nil), cause: cause)
                return
            }
            bytes = encoded
            hash = digester.sha256(of: encoded)
        } else {
            bytes = revision.recipeBytes
            hash = revision.recipeHash
        }
        cropSubstituted = substituted
        unavailableReason = nil
        let photo = after.record
        let record = DevelopSourceRecord(
            variantID: photo.variantID, assetID: photo.assetID, sourceHash: photo.sourceHash, rootID: photo.rootID,
            relativePath: photo.relativePath, orientation: photo.orientation, declaredWidth: photo.declaredWidth,
            declaredHeight: photo.declaredHeight, verifiedSize: photo.verifiedSize,
            verifiedModificationNanoseconds: photo.verifiedModificationNanoseconds, availability: photo.availability,
            headRevisionID: revision.revisionID, headRecipe: bytes, headRecipeHash: hash, make: photo.make, model: photo.model,
            volumeUUID: photo.volumeUUID, generation: photo.generation, recipe: aligned, metadata: photo.metadata,
            lensModel: photo.lensModel, focalLength: photo.focalLength, fNumber: photo.fNumber, variantLabel: photo.variantLabel
        )
        requestedKey = nil
        viewer.clipIndicators = after.clipIndicators
        viewer.show(record: record, values: aligned.values, recipeHash: hash, catalogID: after.catalogID, timestamp: nil, cause: cause)
        follow(after)
    }

    private func unavailable(_ reason: String, cause: String) {
        unavailableReason = reason
        cropSubstituted = false
        requestedKey = nil
        viewer.clear(state: .unknownRecipe)
        ledger?.record("beforeUnavailable", ["reason": reason, "cause": cause, "variant": develop?.activeVariant?.description ?? "none"])
    }

    // MARK: Following the After's view

    private func follow(_ after: AfterState) {
        let quality = BeforeRenderPolicy.quality(
            afterQuality: after.request.quality, beforeOverrides: viewer.record?.recipe?.values.providerOverrides ?? .none,
            afterOverrides: after.request.values.providerOverrides
        )
        viewer.follow(zoom: after.request.view.zoom, center: after.request.view.center, quality: quality)
    }

    /// Develop's 100 % view moved within its frame's margin (no After request): the Before frame moves
    /// with it; a pan beyond the margin arrives as an After request.
    func afterPanned(center: NormalizedPoint) {
        guard mode.showsBefore, let after = lastAfter, after.request.view.zoom == .actualPixels else { return }
        let quality = BeforeRenderPolicy.quality(
            afterQuality: after.request.quality, beforeOverrides: viewer.record?.recipe?.values.providerOverrides ?? .none,
            afterOverrides: after.request.values.providerOverrides
        )
        viewer.follow(zoom: .actualPixels, center: center, quality: quality)
    }

    /// Evaluates the wanted Before frame and issues it when it changed (never during a gesture).
    private func refresh(cause: String) {
        guard mode.showsBefore, developVisible, let after = lastAfter, let develop, after.record.variantID == develop.activeVariant,
              loaded?.variant == after.record.variantID, unavailableReason == nil
        else { return }
        let gestureActive = develop.isAfterGestureActive
        guard !gestureActive else { return }
        follow(after)
        let quality = BeforeRenderPolicy.quality(
            afterQuality: after.request.quality, beforeOverrides: viewer.record?.recipe?.values.providerOverrides ?? .none,
            afterOverrides: after.request.values.providerOverrides
        )
        viewer.clipIndicators = after.clipIndicators
        let wanted = viewer.wantedKey(zoom: after.request.view.zoom, center: after.request.view.center, quality: quality)
        guard BeforeRenderPolicy.shouldRequest(wanted: wanted, requested: requestedKey, afterGestureActive: gestureActive) else { return }
        requestedKey = wanted
        viewer.issue(cause: cause)
        ledger?.record("beforeKey", [
            "cause": cause, "pair": pairID?.uuidString ?? "", "variant": after.record.variantID.description,
            "recipe8": wanted.map { String($0.recipeHash.hex.prefix(8)) } ?? "none", "zoom": after.request.view.zoom.rawValue,
            "quality": quality.description, "afterGen": after.request.generation,
        ])
    }

    // MARK: Accessibility

    /// `mode=… before=<kind> pair=<uuid8> crop=substituted|own unavailable=…` (the UI tests read it).
    var accessibilityValue: String {
        [
            "mode=\(mode.rawValue)",
            "before=\(sourceKind)",
            "pair=\(pairID.map { String($0.uuidString.prefix(8)) } ?? "none")",
            "crop=\(cropSubstituted ? "substituted" : "own")",
            "unavailable=\(unavailableReason == nil ? "no" : "yes")",
        ].joined(separator: " ")
    }
}
