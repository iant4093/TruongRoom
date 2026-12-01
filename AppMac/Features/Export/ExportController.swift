import AppKit
import Foundation
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// The remembered destination of a catalog (ADR-045 item 3: none until the user picks one, then
/// the last folder per catalog). Stored in the app's preferences, never in the catalog database
/// (S06 brief 5); the catalog records an `output_roots` row only when a job is queued.
struct StoredExportDestination: Codable, Hashable {
    let rootID: String
    let bookmark: Data
    let displayName: String
}

/// The edited-since-added review (S06 brief 2.1; U6-9): which recipe the changed rows export.
struct ExportReviewRequest: Identifiable {
    let id = UUID()
    let editedCount: Int
}

/// Main-actor state of the Export workspace (documents 02/33; S06 brief section 5): the frozen
/// draft, the panel settings, the destination, the preflight and the queue of persisted jobs.
/// Switching tabs never starts or stops a job (docs/33:11).
@MainActor
@Observable
final class ExportController {
    static let preferencePrefix = "TRExport."

    private(set) var draft = ExportDraft()
    private(set) var report = ExportPreflightReport.empty
    private(set) var jobs: [ExportJobSummary] = []
    /// Items of the visible jobs (≤ 200 rows each, newest jobs first).
    private(set) var jobItems: [JobID: [ExportItemRecord]] = [:]
    private(set) var stages: [JobID: ExportStage] = [:]
    /// Jobs whose cancel was asked for and is not durable yet (review R2).
    private(set) var cancelling: Set<JobID> = []
    /// Jobs whose cancel could not be saved (review F3): stopped in memory, not cancelled durably.
    private(set) var cancelNotSaved: Set<JobID> = []
    private(set) var settings = ExportSettings.jpegDefault
    var destination: ExportDestination?
    var destinationFacts: OutputDestinationFacts?
    /// A job-level stop: "Destination disk is full: 4 of 12 exported. Free space, then Retry."
    private(set) var banner: String?
    private(set) var bannerJob: JobID?
    /// The banner reports a cancel that could not be saved: its Retry repeats the cancel (review F3).
    private(set) var bannerRetriesCancel = false
    /// "Draft replaced: 12 photos" (⌘⇧E / Use Current Selection replace the draft visibly).
    private(set) var draftNotice: String?
    private(set) var interruptedNotice: String?
    private(set) var isQueueing = false
    var queueMessage: String?
    /// The review alert is showing (state only; the alert is an AppKit sheet).
    private(set) var review: ExportReviewRequest?
    var selectedRow: VariantID?
    private(set) var hiddenJobs: Set<JobID> = []
    /// S21b: the text of the Size section's fields (ExportController+OutputStage.swift).
    var sizeFields = ExportSizeFields()
    private(set) var catalogSummary: CatalogSummary?

    // S21d (ExportController+Presets.swift): presets, destination modes, naming and fan-out.
    /// The global preset folder's entries (presets and files that couldn't be read).
    var presetEntries: [ExportPresetEntry] = []
    /// Checked presets, in list order: each becomes one configuration of the job.
    var checkedPresets: [UUID] = []
    /// The preset last loaded into the panel (its name is shown; edits make it "modified").
    var loadedPresetID: UUID?
    var destinationMode: ExportDestinationMode = .specific
    var subfolderEnabled = false
    var subfolderText = ""
    var naming = ExportNamingSpec.standard
    /// The Naming field's text while it is being typed, and why it is not a valid template.
    var templateText = FilenameTemplate.defaultExport.text
    var templateProblem: String?
    var startText = "1"
    /// The fan-out preflight (bottom bar, grants, per-output names).
    var fanOut = ExportFanOutReport.empty
    var grantRows: [SourceFolderGrantRow] = []
    var presetMessage: String?
    var presetSheet: ExportPresetSheetRequest?
    var presetDeletion: ExportPresetEntry?
    var showsFolderPermissions = false
    var presetsExpanded = true

    @ObservationIgnored let coordinator: ExportCoordinator
    @ObservationIgnored private let sessions: CatalogSessionController
    @ObservationIgnored private let library: LibraryController
    @ObservationIgnored let edits: DurableEditController
    @ObservationIgnored private let preferences: any PreferenceStore
    @ObservationIgnored let ledger: FrameLedger?
    @ObservationIgnored private let makeBookmark: @Sendable (URL) throws -> Data
    /// Why a format has no encoder in this build (nil: it can be encoded). From the encoder registry.
    @ObservationIgnored private let formatUnavailable: @Sendable (ExportFormat) -> String?
    /// The last lossy quality the user set (kept across lossless formats).
    @ObservationIgnored private var lastQuality = ExportSettings.defaultQualityPercent
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored let qualitySlider: SliderRowView
    @ObservationIgnored private var preflightTask: Task<Void, Never>?
    /// Diagnostics (lease 12, orchestrator 2026-11-08, INDEX 167): a preflight's coordinator call is running.
    @ObservationIgnored var preflightInFlight = false
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var cancelAckMilliseconds: [JobID: Double] = [:]
    @ObservationIgnored var onJobsChanged: ((String) -> Void)?
    /// S21c: Export ▸ Watermark, Edit Watermarks… and the placement preview (set by the composition
    /// root; WatermarkSectionController.swift).
    @ObservationIgnored var watermarks: WatermarkSectionController?
    /// S21d: the global export presets (nil: presets are not available in this launch).
    @ObservationIgnored let presetLibrary: ExportPresetLibrary?

    init(
        coordinator: ExportCoordinator, sessions: CatalogSessionController, library: LibraryController, edits: DurableEditController,
        preferences: any PreferenceStore, ledger: FrameLedger?, makeBookmark: @escaping @Sendable (URL) throws -> Data,
        formatUnavailable: @escaping @Sendable (ExportFormat) -> String? = { _ in nil }, presetLibrary: ExportPresetLibrary? = nil
    ) {
        self.presetLibrary = presetLibrary
        self.formatUnavailable = formatUnavailable
        self.coordinator = coordinator
        self.sessions = sessions
        self.library = library
        self.edits = edits
        self.preferences = preferences
        self.ledger = ledger
        self.makeBookmark = makeBookmark
        qualitySlider = SliderRowView(configuration: .exportQuality)
        qualitySlider.setAccessibilityIdentifier("export.quality")
        qualitySlider.setValue(ExportSettings.defaultQualityPercent)
        qualitySlider.delegate = QualitySliderDelegate.shared
        QualitySliderDelegate.shared.onValue = { [weak self] value in self?.setQuality(value) }
        startEvents()
    }

    // MARK: Derived state

    var hasDestination: Bool { destination != nil }
    var queueBlockReason: String? {
        if catalogSummary == nil { return "No catalog open" }
        if catalogSummary?.mode.isWritable != true { return "The catalog is read-only" }
        if isQueueing { return "Queueing…" }
        // S21d: with presets checked, each preset's frozen settings are judged by the fan-out
        // preflight; otherwise the panel's own settings, size fields, naming and (S21c) watermark
        // come first.
        if checkedPresets.isEmpty {
            if let reason = formatUnavailableReason(settings.format) { return reason }
            if let problem = sizeFields.problem { return problem }
            if let problem = settings.validationProblem { return problem }
            if let problem = templateProblem { return problem }
            if let problem = watermarks?.queueBlockReason { return problem }
        }
        if fanOut.configs.isEmpty { return report.queueBlockReason(hasDestination: hasDestination || destinationMode != .specific) }
        return fanOut.queueBlockReason
    }

    /// Why `format` cannot be chosen in this build ("The JPEG XL encoder is not installed in this
    /// build."), or nil. The Format menu shows such a format disabled with this text.
    func formatUnavailableReason(_ format: ExportFormat) -> String? { formatUnavailable(format) }

    /// `format=avif depth=10 space=displayP3 quality=90 lossless=false effort=none compression=none
    /// policy=copyrightCapture excludeLocation=true ratingLabel=false available=true` (the settings
    /// panel's accessibility value; the real-use tests read the frozen choice from it). S21e appends
    /// `removePersonInfo=true|false keywords=true|false` at the very end (`keywords=` stays last), so
    /// the earlier slices' substrings and the `keywords=` suffix the real-use tests read are unchanged.
    var settingsAccessibilityValue: String {
        let format: String = "format=\(settings.format.rawValue) depth=\(settings.bitDepth) space=\(settings.colorSpace.rawValue) "
            + "quality=\(settings.qualityPercent.map(String.init) ?? "none") lossless=\(settings.lossless) "
            + "effort=\(settings.effort.map(String.init) ?? "none") compression=\(settings.tiffCompression?.rawValue ?? "none") "
            + "policy=\(settings.metadata.policy.canonicalName) excludeLocation=\(settings.metadata.excludeLocation) "
            + "ratingLabel=\(settings.metadata.ratingLabel) available=\(formatUnavailableReason(settings.format) == nil)"
        // S21b: the size and sharpening choices follow (`resize=… sharpen=…`).
        return format + " " + outputStageAccessibilityValue + " removePersonInfo=\(settings.metadata.removePersonInfo)"
            + " keywords=\(settings.metadata.keywords)"
    }

    /// "Display P3 · AVIF 10-bit · quality 90" (the target summary and the job ledger).
    var settingsSummary: String {
        var parts = [settings.colorSpace.title, "\(settings.format.title) \(settings.bitDepth)-bit"]
        if settings.format == .jxl, settings.lossless {
            parts.append("lossless")
        } else if let quality = settings.qualityPercent {
            parts.append("quality \(quality)")
        }
        if let effort = settings.effort { parts.append("effort \(effort)") }
        parts.append(contentsOf: outputStageSummaryParts)
        return parts.joined(separator: " · ")
    }

    var visibleJobs: [ExportJobSummary] { jobs.filter { !hiddenJobs.contains($0.jobID) } }

    var runningJob: ExportJobSummary? { jobs.first { $0.state == .running } }

    /// The toolbar's "Jobs" text ("Exporting 4/12").
    var toolbarText: String? {
        ExportJobPresentation.toolbarText(jobs: jobs, cancelNotSaved: cancelNotSaved)
    }

    /// Cancelling, or stopped with a cancel that could not be saved (G3: nothing then says the job
    /// still runs), on top of the catalog's state.
    func overlay(_ job: ExportJobSummary) -> ExportJobPresentation.Overlay {
        ExportJobPresentation.overlay(job, cancelling: cancelling.contains(job.jobID), cancelNotSaved: cancelNotSaved.contains(job.jobID))
    }

    /// A cancel the user asked for whose durable commit is still pending (review R2): the row says
    /// "Cancelling…" at once; "Cancelled" only after the catalog committed it.
    func isCancelling(_ job: ExportJobSummary) -> Bool {
        cancelling.contains(job.jobID) && (job.state == .queued || job.state == .running)
    }

    /// `job=<uuid> state=running done=4 failed=0 cancelled=0 total=12 stage=encoding` (S06 brief 5);
    /// `state=cancelling` between the click and the durable cancel.
    func accessibilityValue(_ job: ExportJobSummary) -> String {
        ExportJobPresentation.accessibilityValue(job, overlay: overlay(job), stage: stages[job.jobID])
    }

    /// "4 of 12 done · 0 failed": actual completed outputs, never a timer (docs/33:83).
    func progressText(_ job: ExportJobSummary) -> String {
        "\(job.counts.succeeded) of \(job.counts.outputs) done · \(job.counts.failed) failed"
            + (job.counts.cancelled > 0 ? " · \(job.counts.cancelled) cancelled" : "")
    }

    func stateText(_ job: ExportJobSummary) -> String {
        ExportJobPresentation.stateText(job, overlay: overlay(job), stage: stages[job.jobID])
    }

    func itemText(_ item: ExportItemRecord, of job: ExportJobSummary) -> String {
        ExportJobPresentation.itemText(state: item.state, outcomeDetail: item.outcomeDetail, jobState: job.state, overlay: overlay(job))
    }

    /// S21e: " · 2 metadata notes" for a job whose completed items list values that were not written.
    func notesText(_ job: ExportJobSummary) -> String { ExportJobPresentation.jobNotesText(items: items(of: job.jobID)) }

    /// S21e: those notes, one line per file (the status line's tooltip), or nil.
    func notesDetail(_ job: ExportJobSummary) -> String? { ExportJobPresentation.jobNotesDetail(items: items(of: job.jobID)) }

    // MARK: Catalog

    func catalogDidChange(_ summary: CatalogSummary?) {
        catalogSummary = summary
        draft = ExportDraft()
        report = .empty
        jobs = []
        jobItems = [:]
        stages = [:]
        banner = nil
        bannerJob = nil
        bannerRetriesCancel = false
        cancelNotSaved = []
        hiddenJobs = []
        interruptedNotice = nil
        fanOut = .empty
        grantRows = []
        loadPreferences()
        loadOutputPreferences()
        reloadPresets()
        guard summary != nil else { return }
        Task { @MainActor in
            let jobs = await coordinator.reconcileAfterOpen()
            apply(jobs)
            schedulePreflight()
        }
    }

    // MARK: Draft

    /// The workspace became visible: the first entry snapshots the selection (S06 brief 2.1).
    func workspaceDidChange(to workspace: Workspace) {
        guard workspace == .export else { return }
        if draft.isEmpty { snapshotSelection(announce: false) }
        schedulePreflight()
    }

    /// ⌘⇧E and "Use Current Selection": replaces the draft visibly (C6-14).
    func useCurrentSelection() {
        snapshotSelection(announce: true)
    }

    private func snapshotSelection(announce: Bool) {
        var ids = library.selection.selected
        if ids.isEmpty, let active = library.selection.active { ids = [active] }
        draft.replace(with: ids)
        selectedRow = draft.targets.first?.variantID
        if announce {
            draftNotice = "Draft replaced: \(ids.count) photo\(ids.count == 1 ? "" : "s")"
        }
        ledger?.record("exportDraft", [
            "count": ids.count, "variants": ids.map(\.description).joined(separator: ","), "announced": announce,
        ])
        captureHeads()
    }

    /// Records each target's head recipe hash and revision as "added" (never revision IDs as keys).
    private func captureHeads() {
        let targets = draft.targets.map(\.variantID)
        let revision = draft.revision
        Task { @MainActor in
            guard let query = await sessions.currentStore?.developQuery else { return }
            for id in targets {
                guard let record = try? await query.developSource(for: id), draft.revision == revision else { continue }
                draft.capture(id, revision: record.headRevisionID, recipeHash: record.headRecipeHash)
            }
            schedulePreflight()
        }
    }

    func removeRow(_ id: VariantID) {
        draft.setRemoved(id, true)
        schedulePreflight()
    }

    func restoreRow(_ id: VariantID) {
        draft.setRemoved(id, false)
        schedulePreflight()
    }

    func dismissDraftNotice() { draftNotice = nil }

    // MARK: Settings (per catalog, PreferenceStore)

    /// Applies panel settings: remembered per catalog; the quality row follows.
    func apply(_ next: ExportSettings) {
        guard next != settings else { return }
        settings = next
        if let quality = next.qualityPercent {
            lastQuality = quality
            qualitySlider.setValue(quality)
        }
        storePreferences()
        schedulePreflight()
        ledger?.record("exportSettings", ["value": settingsAccessibilityValue])
    }

    /// S21b: applies a size or output-sharpening choice from the Size and Sharpening sections
    /// (ExportController+OutputStage.swift), through the same path as every other setting.
    func applyOutputStage(resize: ExportResizeSettings? = nil, sharpening: ExportSharpeningSettings? = nil) {
        var next = settings
        if let resize { next = next.with(resize: resize) }
        if let sharpening { next = next.with(sharpening: sharpening) }
        apply(next)
    }

    /// S21c: another watermark (nil: none), through the same path as every other setting. The
    /// reference carries a frozen copy of the spec; Queue Export freezes it into the job.
    func applyWatermark(_ reference: ExportWatermarkReference?) {
        apply(settings.with(watermark: reference))
    }

    /// Another format. A format without an encoder in this build cannot be chosen (its menu item is
    /// disabled and explained). Depth and space follow the format's rules; AVIF starts in Display P3.
    func setFormat(_ format: ExportFormat) {
        guard format != settings.format, formatUnavailableReason(format) == nil else { return }
        var next = settings.with(format: format)
        if next.qualityPercent != nil { next = next.with(qualityPercent: lastQuality) }
        apply(next)
    }

    func setBitDepth(_ depth: Int) {
        guard settings.format.refusal(bitDepth: depth) == nil else { return }
        apply(settings.with(bitDepth: depth))
    }

    func setColorSpace(_ space: ExportColorSpace) {
        guard settings.format.refusal(colorSpace: space, bitDepth: settings.bitDepth) == nil else { return }
        apply(settings.with(colorSpace: space))
    }

    func setQuality(_ percent: Int) {
        guard settings.format.hasQuality, !settings.lossless else { return }
        let next = settings.with(qualityPercent: percent)
        // AVIF never encodes quality 100 (ADR-038): the row shows what is written.
        if let quality = next.qualityPercent, quality != percent { qualitySlider.setValue(quality) }
        apply(next)
    }

    func setLossless(_ lossless: Bool) {
        guard settings.format.offersLosslessChoice else { return }
        var next = settings.with(lossless: lossless)
        if !lossless { next = next.with(qualityPercent: lastQuality) }
        apply(next)
    }

    func setEffort(_ effort: Int) {
        guard settings.format.effortRange?.contains(effort) == true else { return }
        apply(settings.with(effort: effort))
    }

    func setTIFFCompression(_ compression: ExportTIFFCompression) {
        guard settings.format.qualifiedTIFFCompressions.contains(compression) else { return }
        apply(settings.with(tiffCompression: compression))
    }

    /// Choosing All supported metadata is the deliberate choice that includes GPS and serial numbers
    /// (ADR-052 item 2); the other policies always remove them.
    func setMetadataPolicy(_ policy: ExportMetadataPolicy) {
        guard policy != settings.metadata.policy else { return }
        apply(settings.with(metadata: .defaults(for: policy)))
    }

    func setExcludeLocation(_ exclude: Bool) {
        guard settings.metadata.policy == .allSupported else { return }
        apply(settings.with(metadata: settings.metadata.with(excludeLocation: exclude)))
    }

    func setRatingLabel(_ include: Bool) {
        guard settings.metadata.policy == .allSupported else { return }
        apply(settings.with(metadata: settings.metadata.with(ratingLabel: include)))
    }

    /// S21e: catalog keywords in the file (All supported metadata only; off until chosen).
    /// Switching them on starts with "Remove person info" on.
    func setKeywords(_ include: Bool) {
        guard settings.metadata.policy == .allSupported else { return }
        apply(settings.with(metadata: settings.metadata.with(keywords: include)))
    }

    /// S21e: "Remove person info" (only where keywords are written): keywords marked as a person
    /// are left out of the file.
    func setRemovePersonInfo(_ remove: Bool) {
        guard settings.metadata.writesKeywords else { return }
        apply(settings.with(metadata: settings.metadata.with(removePersonInfo: remove)))
    }

    // S21d helpers for ExportController+Presets.swift (the stores themselves stay private).
    func preferenceString(_ key: String) -> String? { preferences.string(forKey: key) }
    func setPreference(_ value: String, _ key: String) { preferences.set(value, forKey: key) }
    func makeBookmarkData(_ url: URL) throws -> Data { try makeBookmark(url) }
    func sessionsPackageURL() async -> URL? { await sessions.currentPackageURL }

    func key(_ name: String) -> String? {
        catalogSummary.map { Self.preferencePrefix + $0.catalogID.description + "." + name }
    }

    private func loadPreferences() {
        settings = .jpegDefault
        lastQuality = ExportSettings.defaultQualityPercent
        destination = nil
        destinationFacts = nil
        guard let settingsKey = key("settings") else { return }
        if let data = preferences.data(forKey: settingsKey), let stored = try? JSONDecoder().decode(ExportSettings.self, from: data) {
            // Schema 2 (S21a). Stored values are normalized again, so a format's rules always hold.
            settings = stored.normalized()
        } else {
            // S06's keys (format, quality, metadata), read once.
            let format = preferences.string(forKey: key("format")!).flatMap(ExportFormat.init(rawValue:)) ?? .jpeg
            let quality = (preferences.object(forKey: key("quality")!) as? Int) ?? ExportSettings.defaultQualityPercent
            let policy = preferences.string(forKey: key("metadata")!).flatMap(ExportMetadataPolicy.init(rawValue:)) ?? .copyrightAndCapture
            // S06 never offered All supported; a stored value of it is not a deliberate S21 choice.
            settings = ExportSettings(format: format, qualityPercent: quality,
                                      metadataPolicy: policy == .allSupported ? .copyrightAndCapture : policy)
        }
        if let quality = settings.qualityPercent { lastQuality = quality }
        qualitySlider.setValue(lastQuality)
        sizeFields = ExportSizeFields(settings.resize)
        if let data = preferences.data(forKey: key("destination")!),
           let stored = try? JSONDecoder().decode(StoredExportDestination.self, from: data),
           let rootID = try? OutputRootID(string: stored.rootID) {
            destination = ExportDestination(rootID: rootID, bookmark: stored.bookmark, displayName: stored.displayName)
        }
    }

    func storePreferences() {
        guard let settingsKey = key("settings") else { return }
        if let data = try? settings.canonicalBytes() { preferences.set(data, forKey: settingsKey) }
        if let destination,
           let data = try? JSONEncoder().encode(StoredExportDestination(rootID: destination.rootID.description, bookmark: destination.bookmark,
                                                                        displayName: destination.displayName)) {
            preferences.set(data, forKey: key("destination")!)
        }
    }

    // MARK: Destination (Choose…: the real NSOpenPanel, directories, Create Folder)

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder exported photos are saved in."
        panel.identifier = NSUserInterfaceItemIdentifier("export.destinationPanel")
        UITestPanels.prepare(panel)
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return }
            Task { @MainActor in await self?.adoptDestination(url) }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    private func adoptDestination(_ url: URL) async {
        do {
            let facts = try await coordinator.qualify(folder: url, catalogPackage: await sessions.currentPackageURL)
            if let refusal = facts.refusal {
                queueMessage = refusal
                return
            }
            let bookmark = try makeBookmark(url)
            let rootID = destination.flatMap { $0.displayName == facts.displayName && $0.bookmark == bookmark ? $0.rootID : nil } ?? OutputRootID()
            let chosen = ExportDestination(rootID: rootID, bookmark: bookmark, displayName: facts.displayName)
            await coordinator.register(chosen, url: url)
            destination = chosen
            destinationFacts = facts
            queueMessage = nil
            storePreferences()
            ledger?.record("exportDestination", ["root": rootID.description, "fileSystem": facts.fileSystem])
            schedulePreflight()
        } catch {
            queueMessage = (error as? PhotoError)?.safeDiagnostic ?? "This folder can't be used for export."
        }
    }

    // MARK: Preflight

    func schedulePreflight() {
        preflightTask?.cancel()
        let draft = self.draft
        let unsaved = edits.unsavedVariants()
        preflightTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            // S21d: every checked preset (or the panel) is one configuration of the fan-out.
            let configs = await planConfigs()
            guard !Task.isCancelled else { return }
            preflightInFlight = true
            let fanOut = await coordinator.preflightFanOut(draft: draft, configs: configs, unsaved: unsaved)
            preflightInFlight = false
            guard !Task.isCancelled, draft == self.draft else { return }
            self.fanOut = fanOut
            self.report = fanOut.rows
            ledger?.record("exportPreflight", [
                "targets": fanOut.rows.targetCount, "outputs": fanOut.rows.outputCount, "issues": fanOut.rows.issues.count,
                "statuses": fanOut.rows.rows.map { "\($0.variantID)=\($0.status.word)" }.joined(separator: ","),
            ])
            recordFanOut(fanOut)
        }
    }

    func row(_ id: VariantID) -> ExportPreflightRow? { report.rows.first { $0.variantID == id } }

    // MARK: Queue Export

    /// Queue Export (S06 brief 2.1; U6-4): waits up to 10 s for pending saves; a failed save
    /// blocks its row; changed rows ask Current Saved / As Added; then one `export.enqueue`.
    func queueExport() {
        guard queueBlockReason == nil else { return }
        isQueueing = true
        queueMessage = "Saving pending edits…"
        Task { @MainActor in
            defer { isQueueing = false }
            let drained = await edits.drain(timeout: .seconds(ExportLimits.saveDrainSeconds))
            ledger?.record("exportDrain", ["outcome": "\(drained)"])
            // S21d: "Choose folder later" asks once per such configuration, before names are resolved.
            var configs = await planConfigs()
            for index in configs.indices where configs[index].destination.mode == .chooseLater && configs[index].folder == nil {
                guard let chosen = await chooseLaterFolder(for: configs[index]) else {
                    queueMessage = "Export not queued: no folder was chosen for “\(configs[index].title)”."
                    ledger?.record("exportChooseLater", ["config": index, "chosen": false])
                    return
                }
                configs[index] = configs[index].with(folder: chosen)
                ledger?.record("exportChooseLater", ["config": index, "chosen": true, "root": chosen.rootID.description])
            }
            let fanOut = await coordinator.preflightFanOut(draft: draft, configs: configs, unsaved: edits.unsavedVariants())
            self.fanOut = fanOut
            self.report = fanOut.rows
            recordFanOut(fanOut)
            if let reason = fanOut.queueBlockReason {
                queueMessage = reason
                return
            }
            var choice = ExportRecipeChoice.currentSaved
            if !fanOut.rows.editedRows.isEmpty {
                guard let chosen = await askReview(edited: fanOut.rows.editedRows.count) else {
                    queueMessage = nil
                    return
                }
                choice = chosen
            }
            var targets: [ExportQueueRequest.Target] = []
            for row in fanOut.rows.rows {
                guard let head = row.headRevisionID, let headHash = row.headRecipeHash else { continue }
                var revision = head
                var hash = headHash
                if choice == .asAdded, let captured = draft.targets.first(where: { $0.variantID == row.variantID }),
                   let capturedRevision = captured.capturedRevisionID, let capturedHash = captured.capturedRecipeHash {
                    revision = capturedRevision
                    hash = capturedHash
                }
                targets.append(ExportQueueRequest.Target(
                    variantID: row.variantID, revisionID: revision, recipeHash: hash,
                    sourceHash: row.sourceHash ?? (try! SHA256Digest(bytes: [UInt8](repeating: 0, count: 32))),
                    artifactHashes: row.artifactHashes, stem: row.stem, skipped: row.removed, providerID: row.providerID
                ))
            }
            let request = ExportFanOutRequest(configs: configs, targets: targets, recipeChoice: choice)
            ledger?.record("exportQueue", [
                "command": request.commandID.description, "job": request.jobID.description, "format": settings.format.rawValue,
                "settings": settingsAccessibilityValue, "choice": choice.rawValue, "configs": configs.count,
                "presets": configs.map { $0.preset?.name ?? "current" }.joined(separator: "|"),
                "targets": targets.map { "\($0.variantID):\($0.recipeHash.hex):\($0.skipped ? "skipped" : "export")" }.joined(separator: ","),
            ])
            do {
                let summary = try await coordinator.enqueueFanOut(request)
                queueMessage = "Queued: \(summary.counts.outputs) output\(summary.counts.outputs == 1 ? "" : "s")"
                ledger?.record("exportQueued", ["job": summary.jobID.description, "outputs": summary.counts.outputs,
                                                "configs": configs.count, "total": summary.counts.total])
            } catch {
                queueMessage = "Export could not be queued: " + ((error as? PhotoError)?.safeDiagnostic ?? "\(error)")
                ledger?.record("exportQueueFailed", ["code": (error as? PhotoError)?.code.rawValue ?? "unknown"])
            }
        }
    }

    /// The edited-since-added review as a window sheet (an AppKit alert, as the app's other sheets:
    /// a SwiftUI `.sheet` inside the hosting view did not present in the S06 real-use run).
    /// Export Current Saved Edits is the default (Return); Escape cancels.
    private func askReview(edited: Int) async -> ExportRecipeChoice? {
        let alert = NSAlert()
        alert.messageText = "\(edited) photo\(edited == 1 ? " was" : "s were") edited since you added \(edited == 1 ? "it" : "them")"
        alert.informativeText = "Export the current saved edits, or the edits as they were when the photos were added to the draft."
        alert.addButton(withTitle: "Export Current Saved Edits").setAccessibilityIdentifier("export.review.useCurrent")
        alert.addButton(withTitle: "Export As Added").setAccessibilityIdentifier("export.review.asAdded")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("export.review.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("export.review")
        review = ExportReviewRequest(editedCount: edited)
        defer { review = nil }
        let response: NSApplication.ModalResponse
        if let window {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        ledger?.record("exportReview", ["edited": edited, "response": response.rawValue])
        switch response {
        case .alertFirstButtonReturn: return .currentSaved
        case .alertSecondButtonReturn: return .asAdded
        default: return nil
        }
    }

    // MARK: Job actions (per job and per failed output; C6-15)

    /// Review R2: the running item's token is cancelled and the row shows "Cancelling…" at once,
    /// from in-memory state (`exportCancelShown`, the in-app acknowledgement); the durable cancel
    /// follows without waiting for lane F's flush, and the row says "Cancelled" only after it
    /// committed (`exportCancelUIAck`).
    func cancel(_ job: JobID) {
        let started = Date()
        let requestedAt = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 // the coordinator's clock
        ledger?.record("exportCancelRequested", ["job": job.description])
        let tokenCancelled = coordinator.requestCancel(job)
        cancelling.insert(job)
        let laneF = coordinator.laneFState
        // The next main-queue turn runs after this change has been laid out and drawn.
        DispatchQueue.main.async { [weak self] in
            self?.ledger?.record("exportCancelShown", ["job": job.description, "ms": Date().timeIntervalSince(started) * 1000,
                                                       "token": tokenCancelled, "finalizing": laneF.finalizing,
                                                       "flushing": laneF.flushing])
        }
        Task { @MainActor in
            do {
                _ = try await coordinator.cancel(job, requestedAt: requestedAt)
                cancelling.remove(job)
                if bannerRetriesCancel, bannerJob == job { dismissBanner() }
                ledger?.record("exportCancelUIAck", ["job": job.description, "ms": Date().timeIntervalSince(started) * 1000])
            } catch {
                // Review F3: never a "Cancelling…" row with nothing behind it. The export's work has
                // stopped (the token is cancelled); the row says so and the banner offers Retry.
                cancelling.remove(job)
                cancelNotSaved.insert(job)
                // G3: the toolbar stops saying "Exporting" at once.
                onJobsChanged?(toolbarText ?? "")
                bannerJob = job
                bannerRetriesCancel = true
                banner = "The cancel could not be saved (\((error as? PhotoError)?.code.rawValue ?? "error")). The export has stopped. "
                    + "Retry to save the cancel; otherwise it shows as Interrupted at the next launch."
                ledger?.record("exportCancelFailed", ["job": job.description, "code": (error as? PhotoError)?.code.rawValue ?? "error"])
            }
        }
    }

    /// The banner's Retry: repeats a cancel that could not be saved, or retries a stopped job.
    func retryFromBanner(_ job: JobID) {
        if bannerRetriesCancel {
            cancelNotSaved.remove(job)
            onJobsChanged?(toolbarText ?? "")
            cancel(job)
        } else {
            retry(job)
        }
    }

    private func dismissBanner() {
        banner = nil
        bannerJob = nil
        bannerRetriesCancel = false
    }

    func retry(_ job: JobID) {
        dismissBanner()
        Task { @MainActor in
            do { _ = try await coordinator.retry(job) } catch { queueMessage = (error as? PhotoError)?.safeDiagnostic }
        }
    }

    func retryItem(_ job: JobID, _ item: Int64) {
        Task { @MainActor in
            do { _ = try await coordinator.retryItem(job, itemID: item) } catch { queueMessage = (error as? PhotoError)?.safeDiagnostic }
        }
    }

    func resume(_ job: JobID) {
        interruptedNotice = nil
        Task { @MainActor in
            do { _ = try await coordinator.resume(job) } catch { queueMessage = (error as? PhotoError)?.safeDiagnostic }
        }
    }

    func discard(_ job: JobID) {
        Task { @MainActor in
            do { _ = try await coordinator.discard(job) } catch { queueMessage = (error as? PhotoError)?.safeDiagnostic }
        }
    }

    func clearFinished() {
        hiddenJobs.formUnion(jobs.filter { $0.state == .completed || $0.state == .cancelled }.map(\.jobID))
    }

    /// Reveal in Finder: the output (per row) or the job's folder (its result is checked by the
    /// user checklist; XCUITest cannot observe Finder).
    func reveal(_ job: JobID, item: ExportItemRecord?) {
        Task { @MainActor in
            // S21d: an item is revealed in its own folder (subfolder, or beside its original).
            var target: URL?
            if let item {
                target = await coordinator.revealURL(item: item)
            } else {
                target = await coordinator.revealURL(job: job, itemName: nil)
            }
            guard let url = target else { return }
            // Batch B1-H: what was revealed and whether it is there (the uitest ledger; the last two
            // path components only), so a real-use run can check Reveal after a Library folder rename.
            ledger?.record("exportReveal", [
                "job": job.description, "item": item.map { Int($0.itemID) } ?? -1, "name": url.lastPathComponent,
                "folder": url.deletingLastPathComponent().lastPathComponent,
                "exists": FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
            ])
            if item?.state == .succeeded {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: Quit and close

    var hasActiveJob: Bool { jobs.contains { $0.state == .running || $0.state == .queued } }

    /// "Stop and Quit": the running item stops at its next safe point; the job is left
    /// Interrupted with Resume (ADR-045 item 4). Finished files stay.
    func stopForQuit() async {
        ledger?.record("exportStopForQuit", ["running": hasActiveJob])
        await coordinator.stopForClose()
    }

    // MARK: Events

    private func startEvents() {
        let coordinator = self.coordinator
        eventsTask = Task { @MainActor [weak self] in
            for await event in await coordinator.events() {
                self?.handle(event)
            }
        }
    }

    private func handle(_ event: ExportEvent) {
        switch event {
        case .jobs(let summaries):
            apply(summaries)
        case .stage(let job, let item, let stage):
            stages[job] = stage
            ledger?.record("exportStage", ["job": job.description, "item": Int(item), "stage": stage.rawValue])
            // A per-stage kind as well, so the probe's anchored kills can wait for exactly this stage.
            ledger?.record("exportStage.\(stage.rawValue)", ["job": job.description, "item": Int(item)])
        case .itemCompleted(let record):
            var items = jobItems[record.jobID] ?? []
            if let index = items.firstIndex(where: { $0.itemID == record.itemID }) { items[index] = record } else { items.append(record) }
            jobItems[record.jobID] = items
            ledger?.record("exportItemComplete", [
                "job": record.jobID.description, "item": Int(record.itemID), "variant": record.variantID.description,
                "name": record.outputName, "hash": record.outputHash?.hex ?? "", "bytes": Int(record.outputBytes ?? 0),
                "recipeHash": record.recipeHash.hex, "attempt": record.attempt,
                "catalog": catalogSummary?.catalogID.description ?? "",
            ])
            ledger?.flush()
        case .itemFailed(let job, let item, let code, _):
            ledger?.record("exportItemFailed", ["job": job.description, "item": Int(item), "code": code.rawValue])
            refreshItems(job)
        case .jobStopped(let summary, let error):
            bannerRetriesCancel = false
            bannerJob = summary.jobID
            banner = error.code == .diskFull
                ? "Destination disk is full: \(summary.counts.succeeded) of \(summary.counts.outputs) exported. Free space, then Retry."
                : ExportCoordinatorText.stopText(error, summary: summary)
            ledger?.record("exportJobStopped", ["job": summary.jobID.description, "code": error.code.rawValue,
                                                "done": summary.counts.succeeded, "pending": summary.counts.pending])
        case .cancelAcknowledged(let job, let milliseconds):
            cancelAckMilliseconds[job] = milliseconds
            ledger?.record("exportCancelAcked", ["job": job.description, "ms": milliseconds])
        case .cancelReachedSafePoint(let job, let item, let point, let milliseconds):
            var fields: [String: any Sendable] = ["job": job.description, "safePoint": point, "ms": milliseconds]
            if let item { fields["item"] = Int(item) }
            ledger?.record("exportCancelStopped", fields)
        case .cancelFailed:
            break // shown by `cancel(_:)`'s own failure path (banner + Retry)
        case .itemFootprint(let job, let item, let start, let afterProvider):
            ledger?.record("exportItemFootprint", ["job": job.description, "item": Int(item), "startBytes": start,
                                                   "afterProviderBytes": afterProvider])
        case .interruptedAtOpen(let count):
            interruptedNotice = "\(count) export\(count == 1 ? "" : "s") interrupted"
            ledger?.record("exportInterruptedAtOpen", ["count": count])
        }
    }

    private func apply(_ summaries: [ExportJobSummary]) {
        jobs = summaries
        for job in summaries.prefix(5) { refreshItems(job.jobID) }
        for job in summaries where job.state != .running { stages[job.jobID] = nil }
        onJobsChanged?(toolbarText ?? "")
        if let running = runningJob {
            ledger?.record("exportJob", ["value": accessibilityValue(running)])
        }
    }

    private func refreshItems(_ job: JobID) {
        Task { @MainActor in
            guard let store = await sessions.currentStore?.exportStore,
                  let items = try? await store.exportItems(job: job, after: nil, limit: 200)
            else { return }
            jobItems[job] = items
        }
    }

    func items(of job: JobID) -> [ExportItemRecord] { jobItems[job] ?? [] }
}

/// User-facing text of job-level stops (no paths).
enum ExportCoordinatorText {
    static func stopText(_ error: PhotoError, summary: ExportJobSummary) -> String {
        switch error.code {
        case .permissionDenied:
            "The destination folder can't be written: \(summary.counts.succeeded) of \(summary.counts.outputs) exported. Choose it again, then Retry."
        case .databaseFailure:
            "The catalog could not record the export: \(summary.counts.succeeded) of \(summary.counts.outputs) exported. Retry."
        default:
            "Export stopped (\(error.code.rawValue)): \(summary.counts.succeeded) of \(summary.counts.outputs) exported. Retry."
        }
    }
}

extension SliderRowConfiguration {
    /// Lossy quality 0…100 for JPEG, HEIC, AVIF and JPEG XL (ADR-045/052: 90), arrows ±5, Shift ±1.
    static let exportQuality = SliderRowConfiguration(
        controlID: "quality", label: "Quality", minimum: 0, maximum: 100, defaultValue: ExportSettings.defaultQualityPercent, step: 5,
        fineStep: 1, unit: "", format: { "\($0)" }, parse: { Int($0.trimmingCharacters(in: .whitespaces)) }
    )
}

/// The quality row only needs value changes (no gestures, diagnostics or history).
@MainActor
final class QualitySliderDelegate: SliderRowDelegate {
    static let shared = QualitySliderDelegate()
    var onValue: ((Int) -> Void)?

    func sliderRow(_ row: SliderRowView, didBegin interaction: SliderInteraction, optionHeld: Bool, timestamp: TimeInterval) {}
    func sliderRow(_ row: SliderRowView, didChange value: Int, timestamp: TimeInterval) { onValue?(value) }
    func sliderRow(_ row: SliderRowView, didEnd interaction: SliderInteraction, commit: Bool) { onValue?(row.value) }
    func sliderRow(_ row: SliderRowView, optionDidChange held: Bool, duringInteraction: Bool) {}
    func sliderRow(_ row: SliderRowView, didEnterValue value: Int) {
        row.setValue(value)
        onValue?(row.value)
    }
    func sliderRowDidRequestReset(_ row: SliderRowView) {
        row.setValue(ExportSettings.defaultQualityPercent)
        onValue?(ExportSettings.defaultQualityPercent)
    }
    func sliderRowDidToggleDiagnostic(_ row: SliderRowView) {}
    func sliderRow(_ row: SliderRowView, focusDidChange focused: Bool) {}
    func sliderRowDidPressEscape(_ row: SliderRowView) {}
}
