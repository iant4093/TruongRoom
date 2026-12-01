import AppKit
import Foundation
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import UniformTypeIdentifiers

/// The services the Watermark section gets from the composition root (S21c). AppMac never
/// imports Core Image, Metal, CoreText or ImageIO: the placement, the preview and the font list
/// come from PhotoImaging through these closures, and the files through `WatermarkLibrary`.
struct WatermarkServices {
    let library: WatermarkLibrary
    /// Installed font families (system fonts only; nothing is bundled).
    let fontFamilies: @Sendable () -> [String]
    /// The PostScript name the spec's font and weight resolve to on this Mac, or nil when not installed.
    let faceName: @Sendable (String?, WatermarkFontWeight) -> String?
    /// Where a mark goes on an output of a size (the same code as the export).
    let placement: @Sendable (WatermarkRenderInput, OutputPixelSize) -> Result<WatermarkPlacement, PhotoError>
    /// The mark composited over a preview image (the same layer and composite code as the export).
    let preview: @Sendable (CGImage, WatermarkRenderInput) -> Result<(image: CGImage, placement: WatermarkPlacement), PhotoError>
    /// `{year}` and `{copyright}` of one photo (from its own metadata until S19c).
    let tokens: @Sendable (VariantID) async -> WatermarkTokenValues
    /// The selected photo's cached preview: (image, "rendered preview" | "camera preview"), or nil.
    let thumbnail: @MainActor (VariantID, @escaping @MainActor (CGImage?, String) -> Void) -> Void
}

/// What the editor sheet is editing (S21c; S21 brief section 4).
struct WatermarkEditorDraft: Equatable {
    /// The watermark file being edited, or nil for a new one that is not saved yet.
    var recordID: String?
    var name: String
    var spec: WatermarkSpec
    /// Text of the numeric fields (what is typed is applied only when it is valid).
    var sizeText: String
    var opacityText: String
    var insetXText: String
    var insetYText: String
    var colorText: String
    var problem: String?

    init(recordID: String?, name: String, spec: WatermarkSpec) {
        self.recordID = recordID
        self.name = name
        self.spec = spec
        sizeText = Self.percent(spec.sizePermille)
        opacityText = "\(spec.opacity)"
        insetXText = Self.percent(spec.insetXPermille)
        insetYText = Self.percent(spec.insetYPermille)
        colorText = spec.color.description
    }

    /// "3", "2.5" (permille as percent with at most one decimal).
    static func percent(_ permille: Int) -> String {
        permille % 10 == 0 ? "\(permille / 10)" : "\(permille / 10).\(permille % 10)"
    }

    /// "2.5" → 25 permille; at most one decimal; nil otherwise.
    static func permille(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let whole = parts.first, !whole.isEmpty, whole.count <= 3,
              whole.allSatisfy({ $0.isASCII && $0.isNumber }), let wholeValue = Int(whole)
        else { return nil }
        var tenth = 0
        if parts.count == 2 {
            guard parts[1].count == 1, let digit = Int(parts[1]), parts[1].allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            tenth = digit
        }
        return wholeValue * 10 + tenth
    }
}

/// Main-actor state of Export ▸ Watermark, the Edit Watermarks… sheet and the centre pane's
/// placement preview (S21c; S21 brief section 4; ADR-052 item 4 defaults).
///
/// - The section offers None and every readable watermark file. Choosing one copies its spec
///   (frozen, with its hash and its image's hash) into the panel's settings; Queue Export freezes
///   those settings into the job, so editing or deleting the watermark later never changes a queued
///   job. When a watermark file is saved again, the panel follows the new spec.
/// - A chosen watermark that was deleted, or whose image is missing from the asset store, blocks
///   Queue Export with the reason; nothing is exported without the mark the panel shows.
/// - The placement line and the preview use the same placement and composite code as the export;
///   the preview is labeled "Preview, not the exported file".
@MainActor
@Observable
final class WatermarkSectionController {
    private(set) var entries: [WatermarkFileEntry] = []
    private(set) var listProblem: String?
    /// The folder has been listed at least once (until then nothing is judged missing).
    private(set) var listed = false
    /// The editor sheet's draft (the sheet is shown while this is non-nil).
    var editor: WatermarkEditorDraft?
    private(set) var editorPreview: CGImage?
    private(set) var editorMessage: String?
    /// A delete waiting for confirmation (the sheet's alert).
    var pendingDelete: WatermarkRecord?
    private(set) var previewImage: CGImage?
    private(set) var previewSource = ""
    private(set) var previewProblem: String?
    /// The selected photo's placement at its export size.
    private(set) var placementLine: String?
    private(set) var placementValue: String?
    private(set) var warningLines: [String] = []
    private(set) var assetAvailable = true
    private(set) var fontFamilies: [String] = []

    @ObservationIgnored let services: WatermarkServices
    @ObservationIgnored weak var export: ExportController?
    @ObservationIgnored private var tokenCache: [VariantID: WatermarkTokenValues] = [:]
    @ObservationIgnored private var assetBytes: (sha256: String, bytes: Data)?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var editorPreviewTask: Task<Void, Never>?
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    @ObservationIgnored private var previewBase: (variant: VariantID, image: CGImage, source: String)?

    init(services: WatermarkServices) {
        self.services = services
    }

    // MARK: Derived

    var records: [WatermarkRecord] { entries.compactMap(\.record) }
    var unreadable: [WatermarkFileEntry] { entries.filter { $0.record == nil } }
    var chosen: ExportWatermarkReference? { export?.settings.watermark }
    var chosenRecord: WatermarkRecord? { chosen.flatMap { reference in records.first { $0.id == reference.id } } }

    /// Why the chosen watermark cannot be exported now, or nil.
    var queueBlockReason: String? {
        guard let chosen else { return nil }
        if let listProblem { return "Watermarks can't be read (\(listProblem)): choose None or fix the folder" }
        if listed, chosenRecord == nil { return "The chosen watermark was deleted or can't be read: choose another watermark or None" }
        if chosen.spec.image != nil, !assetAvailable { return "The watermark image is missing: choose the image again in Edit Watermarks…" }
        return nil
    }

    /// `watermark=<id|none> kind=text anchor=bottomRight size=30 opacity=60 inset=20,20 rotation=0 shadow=false
    /// spec=<12 hex> asset=available|missing|none state=ok|blocked` (the section's accessibility value).
    var accessibilityValue: String {
        guard let chosen else { return "watermark=none" }
        let spec = chosen.spec
        let asset = spec.image == nil ? "none" : (assetAvailable ? "available" : "missing")
        return "watermark=\(chosen.id) kind=\(spec.kind.rawValue) anchor=\(spec.anchor.rawValue) size=\(spec.sizePermille) "
            + "opacity=\(spec.opacity) inset=\(spec.insetXPermille),\(spec.insetYPermille) rotation=\(spec.rotation) shadow=\(spec.shadow) "
            + "spec=\(chosen.specHash.prefix(12)) asset=\(asset) state=\(queueBlockReason == nil ? "ok" : "blocked")"
    }

    // MARK: Files

    func reload() {
        Task { @MainActor in
            do {
                entries = try await services.library.entries()
                listProblem = nil
                listed = true
            } catch {
                listProblem = (error as? PhotoError)?.safeDiagnostic ?? "The watermark folder could not be read"
            }
            followSavedChanges()
            refreshAsset()
            exportStateChanged()
        }
    }

    /// A saved change to the chosen watermark becomes the panel's choice (new jobs only).
    private func followSavedChanges() {
        guard let chosen, let record = chosenRecord, record.spec.normalized() != chosen.spec,
              let reference = try? services.library.reference(for: record)
        else { return }
        export?.applyWatermark(reference)
    }

    private func refreshAsset() {
        guard let sha = chosen?.spec.image?.sha256 else {
            assetAvailable = true
            return
        }
        Task { @MainActor in
            assetAvailable = await services.library.assetAvailable(sha256: sha)
        }
    }

    // MARK: The section's choice

    /// None, or the watermark file `id`.
    func choose(_ id: String?) {
        guard let id else {
            export?.applyWatermark(nil)
            exportStateChanged()
            return
        }
        guard let record = records.first(where: { $0.id == id }), let reference = try? services.library.reference(for: record) else { return }
        export?.applyWatermark(reference)
        refreshAsset()
        exportStateChanged()
    }

    // MARK: Placement, warnings and the preview

    /// The panel's settings, the draft, the selection or the preflight changed.
    func exportStateChanged() {
        analyze()
        refreshPreview()
    }

    private func tokens(_ variant: VariantID) async -> WatermarkTokenValues {
        if let cached = tokenCache[variant] { return cached }
        let values = await services.tokens(variant)
        tokenCache[variant] = values
        return values
    }

    private func input(_ reference: ExportWatermarkReference, tokens: WatermarkTokenValues, imageBytes: Data?) -> WatermarkRenderInput {
        WatermarkRenderInput(spec: reference.spec, specHash: reference.specHash,
                             text: reference.spec.kind == .text ? reference.spec.resolvedText(tokens) : nil, imageBytes: imageBytes)
    }

    /// The selected photo's placement at its export size and the warnings over every photo.
    private func analyze() {
        analysisTask?.cancel()
        guard let export, let chosen else {
            placementLine = nil
            placementValue = nil
            warningLines = []
            return
        }
        let rows = export.report.rows.filter { !$0.removed && !$0.status.isBlocking }
        let selected = export.selectedRow.flatMap(export.row) ?? rows.first
        let placement = services.placement
        analysisTask = Task { @MainActor in
            var counts: [WatermarkWarning: Int] = [:]
            var line: String?
            var value: String?
            for row in rows.prefix(500) {
                guard !Task.isCancelled else { return }
                let values = await tokens(row.variantID)
                let size = OutputPixelSize(width: row.outputWidth, height: row.outputHeight)
                let markInput = input(chosen, tokens: values, imageBytes: nil)
                switch placement(markInput, size) {
                case .success(let placed):
                    for warning in placed.warnings { counts[warning, default: 0] += 1 }
                    if row.variantID == selected?.variantID {
                        let rect = placed.rect
                        line = "This photo: mark \(rect.width) × \(rect.height) px at \(rect.x), \(rect.y) of \(size.width) × \(size.height)"
                        value = "variant=\(row.variantID) output=\(size.width)x\(size.height) rect=\(rect.x),\(rect.y),\(rect.width),\(rect.height) "
                            + "markSize=\(placed.markWidth)x\(placed.markHeight) margin=\(placed.margin) "
                            + "warnings=\(placed.warnings.map(\.rawValue).joined(separator: ",").ifEmpty("none"))"
                    }
                case .failure(let error):
                    if row.variantID == selected?.variantID {
                        line = "This photo: \(error.safeDiagnostic)"
                        value = "variant=\(row.variantID) error=\(error.code.rawValue)"
                    }
                }
            }
            guard !Task.isCancelled else { return }
            placementLine = line
            placementValue = value
            warningLines = WatermarkWarning.allCases.compactMap { warning in
                counts[warning].map { "\(warning.message): \($0) photo\($0 == 1 ? "" : "s")" }
            }
        }
    }

    /// The centre pane's preview of the selected photo with the chosen mark.
    func refreshPreview() {
        previewTask?.cancel()
        guard let export, let chosen else {
            previewImage = nil
            previewProblem = nil
            return
        }
        guard let variant = export.selectedRow ?? export.report.rows.first?.variantID else {
            previewImage = nil
            previewProblem = "No photo selected"
            return
        }
        previewTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            guard let base = await baseImage(variant) else {
                previewImage = nil
                previewProblem = "No preview of this photo is cached yet"
                return
            }
            let values = await tokens(variant)
            let bytes = await imageBytes(chosen.spec.image?.sha256)
            if chosen.spec.image != nil, bytes == nil {
                previewImage = nil
                previewProblem = WatermarkErrors.imageMissing
                return
            }
            let markInput = input(chosen, tokens: values, imageBytes: bytes)
            let preview = services.preview
            let result = await Task.detached(priority: .userInitiated) { preview(base.image, markInput) }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let rendered):
                previewImage = rendered.image
                previewSource = base.source
                previewProblem = nil
            case .failure(let error):
                previewImage = nil
                previewProblem = error.safeDiagnostic
            }
        }
    }

    private func baseImage(_ variant: VariantID) async -> (image: CGImage, source: String)? {
        if let previewBase, previewBase.variant == variant { return (previewBase.image, previewBase.source) }
        let thumbnail = services.thumbnail
        let fetched: (CGImage, String)? = await withCheckedContinuation { (continuation: CheckedContinuation<(CGImage, String)?, Never>) in
            Task { @MainActor in
                thumbnail(variant) { image, source in continuation.resume(returning: image.map { ($0, source) }) }
            }
        }
        if let fetched { previewBase = (variant, fetched.0, fetched.1) }
        return fetched
    }

    private func imageBytes(_ sha256: String?) async -> Data? {
        guard let sha256 else { return nil }
        if let assetBytes, assetBytes.sha256 == sha256 { return assetBytes.bytes }
        guard let bytes = try? await services.library.assetBytes(sha256: sha256) else { return nil }
        assetBytes = (sha256, bytes)
        return bytes
    }

    // MARK: Editor sheet

    func openEditor() {
        if fontFamilies.isEmpty { fontFamilies = services.fontFamilies() }
        editorMessage = nil
        if let record = chosenRecord ?? records.first {
            editor = WatermarkEditorDraft(recordID: record.id, name: record.name, spec: record.spec)
        } else {
            editor = WatermarkEditorDraft(recordID: nil, name: uniqueName("Copyright"), spec: .defaultTextSpec)
        }
        refreshEditorPreview()
    }

    func closeEditor() {
        editor = nil
        editorPreview = nil
        editorPreviewTask?.cancel()
        reload()
    }

    func edit(_ id: String) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        editor = WatermarkEditorDraft(recordID: record.id, name: record.name, spec: record.spec)
        editorMessage = nil
        refreshEditorPreview()
    }

    func newText() {
        editor = WatermarkEditorDraft(recordID: nil, name: uniqueName("Copyright"), spec: .defaultTextSpec)
        editorMessage = nil
        refreshEditorPreview()
    }

    /// A new image watermark starts by choosing its image.
    func newImage() {
        chooseImage(forNew: true)
    }

    private func uniqueName(_ base: String) -> String {
        let keys = Set(records.map { WatermarkRecord.nameKey($0.name) })
        if !keys.contains(WatermarkRecord.nameKey(base)) { return base }
        var index = 2
        while keys.contains(WatermarkRecord.nameKey("\(base) \(index)")) { index += 1 }
        return "\(base) \(index)"
    }

    /// Applies a change to the draft's spec (always normalized; the preview follows).
    func update(_ change: (WatermarkSpec) -> WatermarkSpec) {
        guard var draft = editor else { return }
        draft.spec = change(draft.spec).normalized()
        draft.problem = draft.spec.validationProblem().map { "\($0.field): \($0.reason)" }
        editor = draft
        refreshEditorPreview()
    }

    func setName(_ name: String) { editor?.name = name }

    func setKind(_ kind: WatermarkKind) {
        guard let draft = editor, draft.spec.kind != kind else { return }
        if kind == .image, draft.spec.image == nil {
            chooseImage(forNew: false)
            return
        }
        update { $0.with(kind: kind, text: .some(kind == .text ? ($0.text ?? WatermarkSpec.defaultText) : nil)) }
    }

    func setText(_ text: String) { update { $0.with(text: .some(text)) } }

    /// A numeric field: applied when valid, explained otherwise (the last valid value stays).
    func setNumber(_ field: WritableKeyPath<WatermarkEditorDraft, String>, _ text: String) {
        guard var draft = editor else { return }
        draft[keyPath: field] = text
        editor = draft
        let size = WatermarkEditorDraft.permille(draft.sizeText)
        let insetX = WatermarkEditorDraft.permille(draft.insetXText)
        let insetY = WatermarkEditorDraft.permille(draft.insetYText)
        let opacity = Int(draft.opacityText.trimmingCharacters(in: .whitespaces))
        let color = WatermarkColor(hex: draft.colorText.trimmingCharacters(in: .whitespaces))
        guard let size, WatermarkLimits.sizePermilleRange.contains(size) else {
            return explain("Size must be 0.5 to 25 % of the short edge, with at most one decimal")
        }
        guard let opacity, WatermarkLimits.opacityRange.contains(opacity) else { return explain("Opacity must be a whole number from 1 to 100 %") }
        guard let insetX, let insetY, WatermarkLimits.insetPermilleRange.contains(insetX), WatermarkLimits.insetPermilleRange.contains(insetY) else {
            return explain("Insets must be 0 to 25 % of the short edge, with at most one decimal")
        }
        guard let color else { return explain("Color must be #RRGGBB, for example #FFFFFF") }
        update { $0.with(color: color, sizePermille: size, opacity: opacity, insetXPermille: insetX, insetYPermille: insetY) }
    }

    private func explain(_ text: String) {
        editor?.problem = text + ". The last valid value stays in use."
    }

    func setColor(_ color: WatermarkColor) {
        editor?.colorText = color.description
        update { $0.with(color: color) }
    }

    /// The face this Mac uses for the draft's font and weight ("Helvetica-Bold"), or nil when the
    /// family is not installed (the editor then says so; Save is refused).
    var editorFaceName: String? {
        guard let spec = editor?.spec, spec.kind == .text else { return nil }
        return services.faceName(spec.fontFamily, spec.fontWeight)
    }

    /// `kind=text text=… font=system weight=regular color=#FFFFFF shadow=false size=30 opacity=60 anchor=bottomRight
    /// inset=20,20 rotation=0 image=none valid=true` (the sheet's accessibility value).
    var editorAccessibilityValue: String {
        guard let draft = editor else { return "closed" }
        let spec = draft.spec
        return "record=\(draft.recordID ?? "new") name=\(draft.name) kind=\(spec.kind.rawValue) font=\(spec.fontFamily ?? "system") "
            + "weight=\(spec.fontWeight.rawValue) color=\(spec.color) shadow=\(spec.shadow) size=\(spec.sizePermille) opacity=\(spec.opacity) "
            + "anchor=\(spec.anchor.rawValue) inset=\(spec.insetXPermille),\(spec.insetYPermille) rotation=\(spec.rotation) "
            + "image=\(spec.image.map { "\($0.width)x\($0.height)-\($0.sha256.prefix(12))" } ?? "none") valid=\(draft.problem == nil) "
            + "text=\(spec.text ?? "")"
    }

    // MARK: Image

    /// NSOpenPanel for a PNG or JPEG; the file is copied into the app's asset store (its size and
    /// header are checked before anything is decoded).
    func chooseImage(forNew: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg]
        panel.prompt = "Choose"
        panel.message = "Choose a PNG or JPEG image for the watermark. TruongRoom keeps its own copy."
        panel.identifier = NSUserInterfaceItemIdentifier("watermark.imagePanel")
        UITestPanels.prepare(panel)
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return }
            Task { @MainActor in await self?.adoptImage(url, forNew: forNew) }
        }
        if let window = export?.window {
            panel.beginSheetModal(for: window.attachedSheet ?? window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    private func adoptImage(_ url: URL, forNew: Bool) async {
        do {
            let facts = try await services.library.importImage(from: url)
            let reference = facts.reference
            if forNew || editor == nil {
                editor = WatermarkEditorDraft(recordID: nil, name: uniqueName("Logo"), spec: .defaultImageSpec(reference))
            } else {
                update { $0.with(kind: .image, image: .some(reference)) }
            }
            editorMessage = "Image copied: \(reference.width) × \(reference.height) \(reference.format == .png ? "PNG" : "JPEG")"
            export?.ledger?.record("watermarkImageImported", ["sha256": facts.sha256, "width": reference.width, "height": reference.height,
                                                             "bytes": facts.byteCount])
            refreshEditorPreview()
        } catch {
            let reason = (error as? PhotoError)?.safeDiagnostic ?? "The image could not be used"
            editorMessage = "This image can't be used: \(reason)"
            export?.ledger?.record("watermarkImageRefused", ["code": (error as? PhotoError)?.code.rawValue ?? "unknown"])
        }
    }

    // MARK: Save, Save As, Delete

    func save() { persist(asNew: false) }
    func saveAs() { persist(asNew: true) }

    private func persist(asNew: Bool) {
        guard let draft = editor else { return }
        if let problem = draft.spec.validationProblem() {
            editorMessage = "Not saved: \(problem.field) \(problem.reason)"
            return
        }
        if draft.spec.kind == .text, services.faceName(draft.spec.fontFamily, draft.spec.fontWeight) == nil {
            editorMessage = "Not saved: the font is not installed on this Mac"
            return
        }
        let id = asNew || draft.recordID == nil ? UUID().uuidString.lowercased() : draft.recordID!
        let name = asNew && draft.recordID != nil ? uniqueName(draft.name) : draft.name
        let record = WatermarkRecord(id: id, name: name, spec: draft.spec)
        Task { @MainActor in
            do {
                let saved = try await services.library.save(record)
                editor = WatermarkEditorDraft(recordID: saved.id, name: saved.name, spec: saved.spec)
                editorMessage = "Saved “\(saved.name)”"
                export?.ledger?.record("watermarkSaved", ["id": saved.id, "asNew": asNew, "kind": saved.spec.kind.rawValue])
                entries = try await services.library.entries()
                if chosen?.id == saved.id || chosen == nil {
                    choose(saved.id)
                } else {
                    followSavedChanges()
                }
            } catch {
                editorMessage = "Not saved: " + ((error as? PhotoError)?.safeDiagnostic ?? "the file could not be written")
            }
        }
    }

    /// Delete… asks first (the sheet's alert). Queued and finished exports keep their own copy.
    func requestDelete() {
        guard let id = editor?.recordID, let record = records.first(where: { $0.id == id }) else { return }
        pendingDelete = record
    }

    /// What the confirmation says about where the watermark is in use.
    var deleteConsequence: String {
        var text = "Exports already queued keep their own copy of this watermark."
        if let pending = pendingDelete, chosen?.id == pending.id {
            text += " The Export panel uses it: Queue Export stays blocked until you choose another watermark or None."
        }
        // S21d: presets that use it will show "missing watermark" and block Queue Export.
        return text
    }

    func confirmDelete() {
        guard let record = pendingDelete else { return }
        pendingDelete = nil
        Task { @MainActor in
            do {
                try await services.library.delete(id: record.id)
                export?.ledger?.record("watermarkDeleted", ["id": record.id])
                entries = try await services.library.entries()
                editor = records.first.map { WatermarkEditorDraft(recordID: $0.id, name: $0.name, spec: $0.spec) }
                    ?? WatermarkEditorDraft(recordID: nil, name: uniqueName("Copyright"), spec: .defaultTextSpec)
                editorMessage = "Deleted"
                refreshEditorPreview()
                exportStateChanged()
            } catch {
                editorMessage = "Not deleted: " + ((error as? PhotoError)?.safeDiagnostic ?? "the file could not be removed")
            }
        }
    }

    func revealFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([services.library.folderURL])
    }

    // MARK: Editor preview

    /// The draft over the selected photo's preview (or a neutral grey 1200 × 800 frame).
    func refreshEditorPreview() {
        editorPreviewTask?.cancel()
        guard let draft = editor else { return }
        let variant = export?.selectedRow ?? export?.report.rows.first?.variantID
        editorPreviewTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            var base: (image: CGImage, source: String)?
            var values = WatermarkTokenValues(year: "2026", copyright: "Copyright holder")
            if let variant {
                base = await baseImage(variant)
                values = await tokens(variant)
            }
            guard let background = base?.image ?? Self.neutralFrame() else { return }
            let bytes = await imageBytes(draft.spec.image?.sha256)
            let hash = (try? services.library.specHash(draft.spec)) ?? String(repeating: "0", count: 64)
            let markInput = WatermarkRenderInput(spec: draft.spec, specHash: hash,
                                                 text: draft.spec.kind == .text ? draft.spec.resolvedText(values) : nil, imageBytes: bytes)
            guard draft.spec.validationProblem() == nil else { return }
            let preview = services.preview
            let result = await Task.detached(priority: .userInitiated) { preview(background, markInput) }.value
            guard !Task.isCancelled else { return }
            if case .success(let rendered) = result {
                editorPreview = rendered.image
            } else if case .failure(let error) = result {
                editorPreview = nil
                editorMessage = error.safeDiagnostic
            }
        }
    }

    /// A flat 18 % grey sRGB frame (no photo in the draft yet).
    static func neutralFrame() -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 1200 * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(red: 0.46, green: 0.46, blue: 0.46, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        return context.makeImage()
    }
}

private extension String {
    func ifEmpty(_ replacement: String) -> String { isEmpty ? replacement : self }
}
