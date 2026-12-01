import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// State and commands of the Library's right panel sections Keywording, Keyword List and
/// Metadata (S19c; S19 brief section 4; ADR-048). It never touches the catalog itself: it reads
/// the **Saved** state through the durable edit service and submits every change as one batch.
///
/// - **Frozen targets.** A field edit acts on the selection as it was when editing began, so a
///   click on another photo commits the typed text to the photos it was typed for (never to the
///   newly selected ones). A keyword entry or checkbox acts on the selection at that moment.
/// - **What is shown.** Saved values only. A committed field keeps showing the typed text with
///   "Saving…" until its batch is acknowledged; then the panel reads the Saved state again.
/// - **Refresh.** After a selection change, an acknowledged batch or head move, an import chunk
///   and a catalog change. A newer refresh supersedes an older one.
@MainActor
@Observable
final class MetadataPanelController {
    static let refreshDebounce: Duration = .milliseconds(120)
    static let suggestionLimit = 8

    private let edits: DurableEditController
    private let library: LibraryController
    @ObservationIgnored private let ledger: FrameLedger?

    /// The Saved state of the selection (fields, keyword counts).
    private(set) var summary = DescriptiveSelectionSummary.empty
    private(set) var rows = MetadataPanelModel.rows(.empty)
    private(set) var tree = KeywordTree.empty
    /// Keywords the focused photo carries (a checkbox click is resolved against it).
    private(set) var focusedKeywords: Set<KeywordID> = []
    private(set) var templates: [MetadataTemplate] = []
    /// Photos the panel describes (the selection when it was last read).
    private(set) var selectionCount = 0
    /// False until the first read of the open catalog finished.
    private(set) var isLoaded = false
    /// An inline message about the last action ("Keyword 2 is not a valid name"), or nil.
    private(set) var notice: String?
    private(set) var suggestions: [Keyword] = []
    /// Bumped by ⌘K: the Keywording field takes focus.
    private(set) var keywordFocusRequest = 0
    /// Bumped whenever the Saved state was read again (`metadata.summary`).
    private(set) var revision = 0

    /// What the open catalog's stores allow, mirrored here when they are attached (``catalogChanged()``) because the
    /// edit service's stores are not observed. A view that drew between the catalog's summary and its stores (a
    /// launch, a relaunch, an open) read only unobserved state and was never drawn again: the Title field stayed
    /// disabled with a photo selected (S19c, batch B1-E).
    private(set) var descriptiveSupport = DescriptiveSupport.notAttached
    @ObservationIgnored private var storeAttachments = 0

    /// Typed text per field while it is edited; committed text until its batch is acknowledged.
    private(set) var drafts: [DescriptiveField: String] = [:]
    private(set) var savingFields: Set<DescriptiveField> = []
    /// The Keywording field's text (set through ``setKeywordText(_:)``).
    private(set) var keywordText = ""
    /// The Keyword List's filter text (narrows the list; it is not the grid filter).
    var listFilter = ""
    var templateSheetShown = false
    /// The keyword sheet (New, Rename, Edit), or nil.
    var keywordSheet: KeywordSheetState?
    var selectedTemplateID: MetadataTemplateID?

    private struct Editing {
        let field: DescriptiveField
        let targets: [VariantID]
        let row: MetadataPanelModel.FieldRow
    }

    @ObservationIgnored private var editing: Editing?
    /// Bumped by every scheduled refresh (read by the hosted wiring test).
    @ObservationIgnored private(set) var refreshToken = 0
    @ObservationIgnored private var suggestionToken = 0
    @ObservationIgnored private var catalogEpoch = 0

    init(edits: DurableEditController, library: LibraryController, ledger: FrameLedger?) {
        self.edits = edits
        self.library = library
        self.ledger = ledger
    }

    // MARK: What the views show

    /// Why the panel cannot change anything now, or nil. Every input is observed, so a view that shows it (or
    /// ``canEdit``) draws again when it changes: the catalog, the stores' support (``descriptiveSupport``), and the
    /// edit service's writability, failure and readiness (observed there); `batchStore`, `descriptiveStore` and the
    /// pending queue are not, so the attachment and `saveState` (which changes with every pending count) stand in.
    var blockedReason: String? {
        if library.catalogSummary == nil { return "No catalog is open" }
        switch descriptiveSupport {
        case .notAttached: return "Opening the catalog…"
        case .needsFormatUpgrade: return "This catalog needs a format upgrade for keywords and metadata"
        case .supported: break
        }
        _ = edits.saveState
        return edits.descriptiveBlockedReason
    }

    var canEdit: Bool { blockedReason == nil && selectionCount > 0 }
    /// `saveState` is the observed property every pending change updates.
    var isSaving: Bool {
        _ = edits.saveState
        return edits.isDescriptivePending
    }

    func shownText(_ row: MetadataPanelModel.FieldRow) -> String {
        drafts[row.field] ?? row.text
    }

    func row(_ field: DescriptiveField) -> MetadataPanelModel.FieldRow {
        rows.first { $0.field == field } ?? MetadataPanelModel.FieldRow(field: field, text: "", isMixed: false, isFromFile: false)
    }

    /// "Kyoto, Travel*" for the selection.
    var keywordSummaryText: String {
        MetadataPanelModel.keywordText(summary, tree: tree)
    }

    /// The Keyword List rows, narrowed by the list's filter text (a match keeps its ancestors).
    var listRows: [KeywordTree.Row] {
        let needle = KeywordName.normalized(listFilter).map(KeywordName.lookup)
        guard let needle else { return tree.rows }
        var keep = Set<KeywordID>()
        for row in tree.rows where row.entry.keyword.lookup.contains(needle) {
            var current: KeywordID? = row.id
            while let id = current, keep.insert(id).inserted { current = tree.keyword(id)?.parentID }
        }
        return tree.rows.filter { keep.contains($0.id) }
    }

    func check(_ keyword: KeywordID) -> MetadataPanelModel.KeywordCheck {
        MetadataPanelModel.check(keyword, in: summary)
    }

    /// `metadata.summary`: what the UI tests and VoiceOver read about the panel's state.
    var accessibilitySummary: String {
        "photos=\(selectionCount) keywords=\(tree.count) templates=\(templates.count) saving=\(isSaving) revision=\(revision)"
    }

    // MARK: Refresh

    /// The open catalog is about to change: its stores are attached later (``catalogChanged()``).
    func catalogWillChange() {
        descriptiveSupport = .notAttached
    }

    /// The edit service has the open catalog's stores (its `catalogChanged` ran first). Each attachment is a new value of
    /// ``descriptiveSupport``, so observers are told even when the support is the same as before.
    func catalogChanged() {
        storeAttachments += 1
        if !edits.isCatalogOpen {
            descriptiveSupport = .notAttached
        } else if edits.supportsDescriptive {
            descriptiveSupport = .supported(attachment: storeAttachments)
        } else {
            descriptiveSupport = .needsFormatUpgrade(attachment: storeAttachments)
        }
        catalogEpoch += 1
        refreshToken += 1
        summary = .empty
        rows = MetadataPanelModel.rows(.empty)
        tree = .empty
        focusedKeywords = []
        templates = []
        selectionCount = 0
        isLoaded = false
        notice = nil
        suggestions = []
        drafts = [:]
        savingFields = []
        editing = nil
        keywordText = ""
        suggestionToken += 1
        keywordSheet = nil
        templateSheetShown = false
        selectedTemplateID = nil
        scheduleRefresh(immediately: true)
    }

    /// The Library selection changed. A field still being edited is committed first, to the
    /// photos it was typed for.
    func selectionChanged() {
        if let editing { commit(editing.field) }
        scheduleRefresh(immediately: false)
    }

    /// A batch was acknowledged (applied, undone or redone), or a keyword definition changed.
    func batchAcknowledged(moved: Set<VariantID>, definitions: Bool) {
        savingFields = []
        for field in DescriptiveField.allCases where editing?.field != field { drafts[field] = nil }
        scheduleRefresh(immediately: true)
        // A keyword definition change (rename, move, delete) can change which photos a keyword
        // filter, or the filter text (it searches keyword names too), shows.
        if definitions, !library.filter.keywords.isEmpty || !library.filter.text.isEmpty { library.scheduleReload() }
    }

    /// The save state changed. A committed field whose batch ended without an acknowledgement
    /// (nothing to change, refused, discarded) stops saying "Saving…" and shows the Saved value.
    func saveStateChanged() {
        guard !edits.isDescriptivePending, !savingFields.isEmpty else { return }
        savingFields = []
        for field in DescriptiveField.allCases where editing?.field != field { drafts[field] = nil }
        scheduleRefresh(immediately: true)
    }

    /// A single photo's head moved (an edit, or Develop ⌘Z of a keyword step).
    func headsChanged() {
        scheduleRefresh(immediately: false)
    }

    func scheduleRefresh(immediately: Bool) {
        refreshToken += 1
        let token = refreshToken
        let epoch = catalogEpoch
        Task {
            if !immediately { try? await Task.sleep(for: Self.refreshDebounce) }
            guard token == self.refreshToken, epoch == self.catalogEpoch else { return }
            await self.refresh(token: token)
        }
    }

    private func refresh(token: Int) async {
        guard edits.supportsDescriptive else {
            isLoaded = true
            selectionCount = library.selection.selectedCount
            return
        }
        let snapshot = library.selectionSnapshot()
        let focused = snapshot.focused
        async let selectionSummary = edits.descriptiveSummary(for: snapshot.variantIDs)
        async let focusedSummary = edits.descriptiveSummary(for: focused.map { [$0] } ?? [])
        async let entries = edits.keywordEntries()
        async let storedTemplates = edits.metadataTemplates()
        let (read, focusedRead, list, templateList) = await (selectionSummary, focusedSummary, entries, storedTemplates)
        guard token == refreshToken else { return }
        summary = read ?? .empty
        rows = MetadataPanelModel.rows(summary)
        focusedKeywords = Set((focusedRead ?? .empty).keywordCounts.keys)
        tree = KeywordTree(entries: list ?? [])
        templates = templateList ?? []
        if let selected = selectedTemplateID, !templates.contains(where: { $0.id == selected }) { selectedTemplateID = nil }
        selectionCount = snapshot.count
        isLoaded = true
        revision += 1
        ledger?.record("metadataPanel", [
            "photos": snapshot.count, "keywords": tree.count, "templates": templates.count, "revision": revision,
        ])
    }

    // MARK: Fields

    /// A field gained focus: its targets are frozen now.
    func beginEditing(_ field: DescriptiveField) {
        if let editing, editing.field != field { commit(editing.field) }
        guard editing == nil else { return }
        editing = Editing(field: field, targets: library.selectionSnapshot().variantIDs, row: row(field))
    }

    func setDraft(_ field: DescriptiveField, _ text: String) {
        if editing?.field != field { beginEditing(field) }
        drafts[field] = text
    }

    /// Return or focus loss: one batch over the frozen targets, or nothing when the text is
    /// what the photos already show.
    func commit(_ field: DescriptiveField) {
        guard let editing, editing.field == field else { return }
        self.editing = nil
        guard let typed = drafts[field] else { return }
        switch MetadataPanelModel.commit(editing.row, typed: typed) {
        case .unchanged:
            drafts[field] = nil
        case .invalid(let message):
            drafts[field] = nil
            show(message)
        case .patch(let patch):
            submit(patch, on: editing.targets, step: nil, source: "field.\(field.rawValue)") { [weak self] accepted in
                if accepted { self?.savingFields.insert(field) } else { self?.drafts[field] = nil }
            }
        }
    }

    /// Escape: the typed text is dropped and nothing is saved.
    func cancelEditing(_ field: DescriptiveField) {
        if editing?.field == field { editing = nil }
        drafts[field] = nil
    }

    /// Context menu ▸ Clear (explicitly empty on every selected photo).
    func clear(_ field: DescriptiveField) {
        cancelEditing(field)
        guard let patch = MetadataPanelModel.clear(field) else { return }
        submit(patch, on: library.selectionSnapshot().variantIDs, step: "Clear \(field.displayName)", source: "clear.\(field.rawValue)")
    }

    /// Context menu ▸ Use File Value.
    func revertToFile(_ field: DescriptiveField) {
        cancelEditing(field)
        guard let patch = MetadataPanelModel.revertToFile(field) else { return }
        submit(patch, on: library.selectionSnapshot().variantIDs, step: "\(field.displayName) from File", source: "revert.\(field.rawValue)")
    }

    // MARK: Keywords

    /// ⌘K.
    func focusKeywording() {
        keywordFocusRequest += 1
    }

    func setKeywordText(_ text: String) {
        guard text != keywordText else { return }
        keywordText = text
        keywordTextChanged()
    }

    private func keywordTextChanged() {
        notice = nil
        suggestionToken += 1
        let token = suggestionToken
        let prefix = KeywordEntryParser.completionPrefix(keywordText)
        guard !prefix.isEmpty else {
            suggestions = []
            return
        }
        Task {
            let found = await edits.keywordSuggestions(prefix: prefix, limit: Self.suggestionLimit)
            guard token == self.suggestionToken else { return }
            self.suggestions = found
        }
    }

    /// Replaces the name being typed (after the last comma or `>`) with the suggestion.
    func accept(_ suggestion: Keyword) {
        let prefix = KeywordEntryParser.completionPrefix(keywordText)
        var text = keywordText
        // Trailing spaces after the typed prefix are dropped with it.
        while text.last == " " { text.removeLast() }
        if !prefix.isEmpty, text.hasSuffix(prefix) { text.removeLast(prefix.count) }
        // A single name means the keyword wherever it is; inside a typed path only the name fits.
        let entry = text.split(separator: ",", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let nameIsEnough = entry.contains(">") || tree.keywords(named: suggestion.name).count == 1
        // A name several keywords share is written as its whole path.
        keywordText = text + (nameIsEnough ? suggestion.name : tree.displayPath(of: suggestion.id))
        suggestionToken += 1
        suggestions = []
    }

    /// Return in the Keywording field: add the typed keywords (creating new ones) to the selection.
    func commitKeywordText() {
        let targets = library.selectionSnapshot().variantIDs
        guard !targets.isEmpty else { return show("Select photos to add keywords to") }
        switch MetadataPanelModel.entry(keywordText, tree: tree) {
        case .invalid(let message):
            show(message)
        case .add(let patch, let create):
            let step = MetadataPanelModel.keywordStep(patch, tree: tree, created: create)
            submit(patch, create: create, on: targets, step: step, source: "keywording") { [weak self] accepted in
                if accepted {
                    self?.setKeywordText("")
                    self?.suggestions = []
                }
            }
        }
    }

    /// A Keyword List checkbox: resolved against the focused photo.
    func toggle(_ keyword: KeywordID) {
        let targets = library.selectionSnapshot().variantIDs
        guard !targets.isEmpty, let patch = MetadataPanelModel.toggle(keyword, focusedCarries: focusedKeywords.contains(keyword)) else {
            return show("Select photos first")
        }
        submit(patch, on: targets, step: MetadataPanelModel.keywordStep(patch, tree: tree), source: "keywordList.check")
    }

    /// The → button: the grid shows the photos that have this keyword (or a keyword inside it).
    func filterGrid(by keyword: KeywordID) {
        library.setKeywordFilter(library.filter.keywords == [keyword] ? [] : [keyword])
        ledger?.record("keywordFilter", ["keyword": keyword.description, "on": library.filter.keywords == [keyword]])
    }

    func isFiltering(by keyword: KeywordID) -> Bool {
        library.filter.keywords.contains(keyword)
    }

    /// The name the filter bar shows for the keyword filter.
    func keywordFilterName() -> String? {
        guard let id = library.filter.keywords.first, library.filter.keywords.count == 1 else { return nil }
        return tree.keyword(id)?.name
    }

    func request(_ request: DurableEditController.KeywordRequest, source: String) {
        let submission = edits.changeKeyword(request)
        ledger?.record("keywordCommand", [
            "source": source, "command": submission.ticket?.commandID.description ?? "refused", "batch": submission.ticket?.batchID.description ?? "",
        ])
        if case .refused(let reason) = submission {
            show(edits.descriptiveBlockedReason ?? PhotoMetadataController.refusalText(reason))
            NSSound.beep()
        }
    }

    // MARK: Templates

    var selectedTemplate: MetadataTemplate? {
        templates.first { $0.id == selectedTemplateID }
    }

    /// Applies the chosen template to the selection as one batch.
    func applySelectedTemplate() {
        guard let template = selectedTemplate else { return show("Choose a template first") }
        let targets = library.selectionSnapshot().variantIDs
        guard !targets.isEmpty else { return show("Select photos to apply the template to") }
        // ADR-115 area review finding 2: keywords deleted since the template was saved are left
        // out (and said), never sent: a tombstone in the change is a permanent save failure.
        let application = MetadataPanelModel.apply(template, liveIn: tree)
        let dropped = application.droppedKeywords
        ledger?.record("templateApply", ["template": template.id.description, "droppedKeywords": dropped, "applies": application.patch != nil])
        guard let patch = application.patch else {
            return show(dropped > 0 ? DescriptiveLabels.templateDroppedKeywords(dropped) + "; the template sets nothing else" : "This template sets nothing")
        }
        submit(patch, on: targets, step: application.step, source: "template", template: template.id) { [weak self] accepted in
            guard accepted, dropped > 0 else { return }
            self?.show(DescriptiveLabels.templateDroppedKeywords(dropped))
        }
    }

    /// Saves a template from the sheet; returns the message to show when it fails.
    func saveTemplate(id: MetadataTemplateID?, name: String, fields: [DescriptiveField: String], keywordText: String) async -> String? {
        var cleaned: [DescriptiveField: String] = [:]
        for (field, text) in fields {
            guard let value = try? DescriptiveText.normalized(text, for: field) else {
                return "\(field.displayName) can hold at most \(DescriptiveText.maximumScalars) characters"
            }
            cleaned[field] = value
        }
        var keywords: [KeywordID] = []
        if !keywordText.trimmingCharacters(in: .whitespaces).isEmpty {
            switch MetadataPanelModel.entry(keywordText, tree: tree) {
            case .invalid(let message):
                return message
            case .add(let patch, let create):
                // A template names existing keywords only: it never creates one on its own.
                guard create.isEmpty else { return "A template can only use keywords that already exist (“\(create[0].name)” does not)" }
                keywords = patch.addKeywords
            }
        }
        guard let body = try? MetadataTemplateBody(fields: cleaned, keywords: keywords) else { return "The template is too large" }
        guard !body.isEmpty else { return "Check at least one field or add a keyword" }
        let existing = id.flatMap { id in templates.first { $0.id == id } }
        do {
            let acknowledgement = try await edits.saveTemplate(
                id: existing?.id ?? MetadataTemplateID(), name: name, body: body, expectedVersion: existing?.version
            )
            ledger?.record("templateCommand", [
                "action": "save", "command": acknowledgement.commandID.description, "sequence": acknowledgement.sequence.rawValue,
                "template": acknowledgement.result.templateID.description, "version": acknowledgement.result.version,
            ])
            selectedTemplateID = acknowledgement.result.templateID
            scheduleRefresh(immediately: true)
            return nil
        } catch {
            let typed = error as? PhotoError
            if typed?.detail == .targetExists { return "A template with this name already exists" }
            if typed?.code == .staleGeneration { return "The template changed; close and open it again" }
            return "The template could not be saved (\(typed?.code.rawValue ?? "error"))"
        }
    }

    func deleteTemplate(_ template: MetadataTemplate) async -> String? {
        do {
            let acknowledgement = try await edits.deleteTemplate(template)
            ledger?.record("templateCommand", [
                "action": "delete", "command": acknowledgement.commandID.description, "sequence": acknowledgement.sequence.rawValue,
                "template": template.id.description, "version": template.version,
            ])
            if selectedTemplateID == template.id { selectedTemplateID = nil }
            scheduleRefresh(immediately: true)
            return nil
        } catch {
            return "The template could not be deleted (\((error as? PhotoError)?.code.rawValue ?? "error"))"
        }
    }

    // MARK: Submission

    private func submit(
        _ patch: DescriptivePatch, create: [KeywordDraft] = [], on targets: [VariantID], step: String?, source: String,
        template: MetadataTemplateID? = nil, completion: ((Bool) -> Void)? = nil
    ) {
        guard !targets.isEmpty else {
            show("Select photos first")
            completion?(false)
            return
        }
        let submission = edits.applyDescriptive(patch, createKeywords: create, on: targets, scope: .selection, step: step, template: template)
        ledger?.record("descriptiveCommand", [
            "source": source, "targets": targets.map(\.description), "count": targets.count,
            "command": submission.ticket?.commandID.description ?? "refused", "batch": submission.ticket?.batchID.description ?? "",
        ])
        switch submission {
        case .submitted(let ticket):
            notice = nil
            library.showFeedback(ticket.label)
            completion?(true)
        case .refused(let reason):
            show(edits.descriptiveBlockedReason ?? PhotoMetadataController.refusalText(reason))
            NSSound.beep()
            completion?(false)
        }
    }

    private func show(_ message: String) {
        notice = message
    }

    func dismissNotice() {
        notice = nil
    }
}

/// What the open catalog's stores allow for keywords, IPTC fields and templates (``MetadataPanelController/descriptiveSupport``).
/// `attachment` numbers the store attachment, so a new attachment is never equal to the one before it.
enum DescriptiveSupport: Equatable {
    /// No stores are attached: no catalog is open, or one is opening.
    case notAttached
    /// The catalog has the S19c tables.
    case supported(attachment: Int)
    /// The catalog predates the S19c tables: it needs a format upgrade.
    case needsFormatUpgrade(attachment: Int)
}

/// What the keyword sheet edits.
struct KeywordSheetState: Identifiable, Hashable {
    enum Mode: Hashable {
        /// A new keyword inside `parent` (nil: at the top level).
        case new(parent: KeywordID?)
        case rename(KeywordID)
        case edit(KeywordID)
        case move(KeywordID)
    }

    let mode: Mode
    var id: Mode { mode }
}
