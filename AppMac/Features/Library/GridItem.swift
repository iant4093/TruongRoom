import AppKit
import PhotoDomain

/// One reusable grid cell. It holds `(variantID, requestToken)`; reuse cancels its
/// thumbnail request and clears the image, and a late result for another variant or token
/// is never applied (stale-result rule).
///
/// Accessibility: identifier `grid.item.<variant-uuid>`, label "<file name> — <state>" and
/// value "<state>", for example "selected, focused, picked, 3 of 5 stars, red label, camera
/// preview" (state is never color-only; document 33). S05a adds the flag/rating/label badges
/// (a predicted value adds "saving") and dims rejected photos in addition to their glyph.
@MainActor
final class GridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("app.truongroom.grid.item")

    struct State: Equatable {
        var selected = false
        var focused = false
        var active = false
        /// S05a: the shown flag, rating and label (nil until the descriptor or a prediction exists).
        var metadata: PhotoMetadata?
        /// A command for this photo is not yet acknowledged (badges are a prediction).
        var saving = false
        /// The 84 pt Develop filmstrip: compact badges over the thumbnail.
        var compact = false
        /// S19b: "in Quick Collection" / "in target collection" (a glyph and this text; never
        /// color-only), from acknowledged membership.
        var collectionMark: String?
        /// S20c: the virtual copy / stack badge ("⧉ Copy 1", "▤ 3") and its spoken form.
        var variantBadge: VariantBadges.Badge?
    }

    enum ThumbnailState: String {
        case loading = "loading preview"
        /// A rendered preview of the persisted head recipe (S04, D4-14).
        case renderedPreview = "rendered preview"
        case cameraPreview = "camera preview"
        /// S16: the camera preview with the head's crop and turns applied approximately, until
        /// the rendered thumbnail exists.
        case cameraPreviewApproximate = "camera preview, crop approximated"
        case noCameraPreview = "no camera preview"
        /// S19d-1 (C19-6): ImageIO's bounded thumbnail of a rendered (JPEG/HEIC/TIFF/PNG) file.
        case filePreview = "file preview"
        case noFilePreview = "no file preview"
        case offline = "offline"
        /// S23c (ADR-054.2, U23-4): an offline Lightroom original shows Lightroom's own preview,
        /// marked so (it is Lightroom's render of Lightroom's edits, not ours).
        case lightroomPreview = "Lightroom preview"
        /// S23c: an offline Lightroom original without a kept preview.
        case offlineLightroom = "offline, no Lightroom preview"
    }

    private(set) var representedID: VariantID?
    private var token: Int?
    private weak var loader: ThumbnailLoader?
    private var cell: GridCellView { view as! GridCellView }
    /// The extra badge is the "Offline (Lightroom)" one this item set from its descriptor.
    private var showsLightroomBadge = false
    /// Set by the owning view (grid or filmstrip): a request of this cell was dropped, so the
    /// view rescans its visible cells soon (S03 RU-6 round 2; before, only a scroll did).
    var onThumbnailDropped: (() -> Void)?

    /// "grid.item." in the Library grid, "filmstrip.item." in the Develop filmstrip.
    var accessibilityPrefix: String {
        get { cell.identifierPrefix }
        set { cell.identifierPrefix = newValue }
    }

    /// An extra state badge ("Unsupported" in the filmstrip for Tier C files).
    func setBadge(_ text: String?) {
        cell.extraBadge = text
    }

    override func loadView() {
        view = GridCellView(frame: NSRect(x: 0, y: 0, width: 160, height: 160))
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelThumbnail()
        representedID = nil
        cell.reset()
    }

    func prepareForNewVariant(_ id: VariantID, loader: ThumbnailLoader) {
        cancelThumbnail()
        showsLightroomBadge = false
        representedID = id
        self.loader = loader
        cell.reset()
        cell.variantID = id
        cell.updateAccessibility()
    }

    func apply(_ descriptor: VariantDescriptor, loader: ThumbnailLoader) {
        guard descriptor.variantID == representedID else { return }
        // S20c: "IMG_0042.CR3 · Copy 1" for a virtual copy (the master keeps its file name).
        cell.fileName = descriptor.displayName
        cell.detail = [descriptor.camera, descriptor.lens].compactMap { $0 }.joined(separator: " · ")
        // S23c: "Offline (Lightroom)" (with "· Smart Preview") on an offline Lightroom original; its
        // thumbnail is Lightroom's preview when one was kept (requested below like any thumbnail).
        if let lightroom = descriptor.lightroomOffline {
            cell.extraBadge = lightroom.badge
            showsLightroomBadge = true
        } else if showsLightroomBadge {
            // Batch B1-I follow-up round 2 (decision 4): relinked — the descriptor read again after the relink
            // has no offline presentation, so the "Offline (Lightroom)" badge goes (only that badge: the
            // filmstrip's own "Unsupported" badge is set through setBadge and left alone).
            cell.extraBadge = nil
            showsLightroomBadge = false
        }
        if descriptor.lightroomOffline == nil, descriptor.availability != .available {
            cell.setThumbnail(nil, state: .offline)
            return
        }
        guard token == nil, cell.thumbnailState == .loading else {
            cell.updateAccessibility()
            return
        }
        let id = descriptor.variantID
        var issued: Int?
        var answered = false
        issued = loader.request(descriptor) { [weak self] outcome in
            guard let self, self.representedID == id, issued == nil || self.token == issued else { return }
            answered = true
            self.token = nil
            switch outcome {
            case .image(let image): self.cell.setThumbnail(image, state: .cameraPreview)
            case .approximated(let image): self.cell.setThumbnail(image, state: .cameraPreviewApproximate)
            case .rendered(let image): self.cell.setThumbnail(image, state: .renderedPreview)
            case .noCameraPreview: self.cell.setThumbnail(nil, state: .noCameraPreview)
            case .filePreview(let image): self.cell.setThumbnail(image, state: .filePreview)
            case .noFilePreview: self.cell.setThumbnail(nil, state: .noFilePreview)
            case .unavailable: self.cell.setThumbnail(nil, state: .offline)
            case .lightroomPreview(let image): self.cell.setThumbnail(image, state: .lightroomPreview)
            case .offlineLightroom: self.cell.setThumbnail(nil, state: .offlineLightroom)
            case .dropped:
                // Still loading, with no request: the owning view rescans its visible cells.
                self.onThumbnailDropped?()
            }
        }
        // A result (cached, or a drop) that completed synchronously leaves no request behind.
        token = answered ? nil : issued
    }

    /// Asks again for the thumbnail (S04: a rendered preview may exist now), keeping the
    /// current image until the answer arrives.
    func refreshThumbnail(_ descriptor: VariantDescriptor, loader: ThumbnailLoader) {
        guard descriptor.variantID == representedID, descriptor.availability == .available || descriptor.lightroomOffline != nil else { return }
        cancelThumbnail()
        cell.markNeedsRefresh()
        apply(descriptor, loader: loader)
    }

    /// True when the cell shows a variant but has neither a thumbnail nor a request.
    var needsThumbnailRequest: Bool {
        representedID != nil && token == nil && cell.thumbnailState == .loading
    }

    func applyState(_ state: State) {
        cell.state = state
    }

    private func cancelThumbnail() {
        if let token { loader?.cancel(token: token) }
        token = nil
    }
}

/// Layer-backed cell: thumbnail, file name, state outline and badge text.
@MainActor
final class GridCellView: NSView {
    var variantID: VariantID?
    var identifierPrefix = "grid.item." {
        didSet { updateAccessibility() }
    }
    var extraBadge: String? {
        didSet { if extraBadge != oldValue { updateBadge(); updateAccessibility() } }
    }
    var fileName = "" {
        didSet { nameLabel.stringValue = fileName; updateAccessibility() }
    }
    var detail = "" {
        didSet { toolTip = detail.isEmpty ? fileName : "\(fileName)\n\(detail)" }
    }
    var state = GridItem.State() {
        didSet {
            guard state != oldValue else { return }
            needsDisplay = true
            if state.compact != oldValue.compact { needsLayout = true }
            updateLayers()
            updateMetadataBadges()
            updateAccessibility()
        }
    }
    private(set) var thumbnailState = GridItem.ThumbnailState.loading

    private let imageLayer = CALayer()
    private let nameLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    /// S05a: flag glyph, stars and label chip.
    private let metadataLabel = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.borderWidth = 0
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor
        layer?.addSublayer(imageLayer)
        for label in [nameLabel, badgeLabel] {
            label.font = .systemFont(ofSize: 10)
            label.lineBreakMode = .byTruncatingMiddle
            label.alignment = .center
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        nameLabel.textColor = .secondaryLabelColor
        badgeLabel.textColor = .tertiaryLabelColor
        metadataLabel.alignment = .center
        metadataLabel.lineBreakMode = .byClipping
        metadataLabel.setAccessibilityElement(false)
        metadataLabel.wantsLayer = true
        metadataLabel.layer?.cornerRadius = 3
        addSubview(metadataLabel)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("created in code")
    }

    override func layout() {
        super.layout()
        let inset: CGFloat = 6
        let labelHeight: CGFloat = 14
        if state.compact {
            // Filmstrip: the badge strip overlays the thumbnail's top edge.
            imageLayer.frame = NSRect(x: inset, y: inset + labelHeight + 2, width: bounds.width - 2 * inset, height: bounds.height - 2 * inset - labelHeight - 2)
            metadataLabel.frame = NSRect(x: inset, y: bounds.height - inset - labelHeight, width: bounds.width - 2 * inset, height: labelHeight)
        } else {
            // Grid: a strip above the file name (S05a brief section 4.1).
            let strip = labelHeight + 2
            imageLayer.frame = NSRect(x: inset, y: inset + labelHeight + strip + 2, width: bounds.width - 2 * inset,
                                      height: bounds.height - 2 * inset - labelHeight - strip - 2)
            metadataLabel.frame = NSRect(x: inset, y: inset + labelHeight + 1, width: bounds.width - 2 * inset, height: strip)
        }
        nameLabel.frame = NSRect(x: inset, y: inset, width: bounds.width - 2 * inset, height: labelHeight)
        badgeLabel.frame = NSRect(x: inset, y: bounds.midY, width: bounds.width - 2 * inset, height: labelHeight)
    }

    func reset() {
        variantID = nil
        extraBadge = nil
        fileName = ""
        detail = ""
        setThumbnail(nil, state: .loading)
        state = GridItem.State()
        updateLayers()
    }

    /// Back to "loading" without clearing the image (a refresh request is on its way).
    func markNeedsRefresh() {
        thumbnailState = .loading
        updateAccessibility()
    }

    func setThumbnail(_ image: CGImage?, state newState: GridItem.ThumbnailState) {
        thumbnailState = newState
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
        updateBadge()
        updateAccessibility()
    }

    private func updateBadge() {
        if let extraBadge {
            // Follow-up round 2 (app item 3): Lightroom's own preview is always marked as such when it is shown, also
            // under the "Offline (Lightroom)" badge (it is Lightroom's render of Lightroom's edits, not ours).
            badgeLabel.stringValue = thumbnailState == .lightroomPreview && !extraBadge.contains(GridItem.ThumbnailState.lightroomPreview.rawValue)
                ? extraBadge + " · " + GridItem.ThumbnailState.lightroomPreview.rawValue
                : extraBadge
            return
        }
        switch thumbnailState {
        case .cameraPreview, .renderedPreview, .filePreview, .loading: badgeLabel.stringValue = ""
        case .cameraPreviewApproximate: badgeLabel.stringValue = "Approximate crop"
        case .noCameraPreview: badgeLabel.stringValue = "No camera preview"
        case .noFilePreview: badgeLabel.stringValue = "No file preview"
        case .offline: badgeLabel.stringValue = "Offline"
        case .lightroomPreview: badgeLabel.stringValue = "Lightroom preview"
        case .offlineLightroom: badgeLabel.stringValue = "Offline (Lightroom)"
        }
    }

    private func updateMetadataBadges() {
        let metadata = state.metadata ?? .unmarked
        let badges = NSMutableAttributedString(attributedString: MetadataBadges.attributedText(metadata, compact: state.compact, saving: state.saving))
        if state.collectionMark != nil {
            // S19b: the target-collection mark, after the flag, stars and label.
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: state.compact ? 9 : 10, weight: .semibold), .foregroundColor: NSColor.labelColor,
            ]
            badges.append(NSAttributedString(string: badges.length > 0 ? " ◉" : "◉", attributes: attributes))
        }
        if let badge = state.variantBadge {
            // S20c: the copy / stack badge, glyph and text (never color-only).
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: state.compact ? 9 : 10, weight: .semibold), .foregroundColor: NSColor.labelColor,
            ]
            badges.append(NSAttributedString(string: (badges.length > 0 ? " " : "") + badge.text, attributes: attributes))
        }
        metadataLabel.attributedStringValue = badges
        let shown = metadataLabel.attributedStringValue.length > 0
        metadataLabel.isHidden = !shown
        metadataLabel.drawsBackground = state.compact && shown
        metadataLabel.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        // U5a-4: a rejected photo is dimmed in addition to its glyph (never brightness alone).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.opacity = metadata.pick == .rejected ? MetadataBadges.rejectedOpacity : 1
        CATransaction.commit()
    }

    private func updateLayers() {
        let accent = NSColor.controlAccentColor
        layer?.backgroundColor = state.selected ? accent.withAlphaComponent(0.28).cgColor : NSColor.clear.cgColor
        layer?.borderColor = (state.active ? NSColor.white : accent).cgColor
        layer?.borderWidth = state.focused || state.active ? 2 : 0
    }

    func updateAccessibility() {
        setAccessibilityIdentifier(variantID.map { "\(identifierPrefix)\($0)" } ?? "\(identifierPrefix)empty")
        var parts: [String] = []
        if state.selected { parts.append("selected") }
        if state.focused { parts.append("focused") }
        if state.active { parts.append("active") }
        if let metadata = state.metadata, !metadata.accessibilityText.isEmpty { parts.append(metadata.accessibilityText) }
        if state.saving { parts.append("saving") }
        if let mark = state.collectionMark { parts.append(mark) }
        if let badge = state.variantBadge { parts.append(badge.accessibility) }
        parts.append(thumbnailState.rawValue)
        if let extraBadge { parts.append(extraBadge.lowercased()) }
        let stateText = parts.joined(separator: ", ")
        // The state is in the label too: image elements do not reliably expose AXValue
        // to VoiceOver or UI automation (observed S03 RU-1: the value read back empty).
        setAccessibilityLabel("\(fileName.isEmpty ? "Photo" : fileName) — \(stateText)")
        setAccessibilityValue(stateText)
    }
}
