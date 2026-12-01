import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Main-actor presentation state for import (document 33): the import sheet, the Library
/// panel's job status (progress, Cancel, Resume/Discard for interrupted jobs, Retry Failed,
/// report) and the toolbar's jobs text. All work happens in ``ImportCoordinator`` off the
/// main actor; counts shown here are always the catalog's derived counts.
@MainActor
@Observable
final class ImportController {
    // Sheet state
    var mode: ImportMode = .add
    private(set) var source: URL?
    private(set) var destination: URL?
    var importIdenticalAsSeparate = false
    private(set) var preflight: ImportPreflight?
    private(set) var preflightError: String?
    private(set) var isCounting = false
    private(set) var isStarting = false

    // S19d import options (S19 brief 5.3–5.6; WF-18/19; ADR-048 items 2–3). Copy only: layout,
    // rename, second copy, other files. Any import: metadata template, keywords, develop preset.
    var copyLayout: CopyLayout = .byCaptureDate
    var layoutFolderName = ""
    var renameChoice: ImportRenameChoice = .none
    var customTemplateText = ""
    var customText = ""
    var startNumber = 1
    var makeSecondCopy = false
    private(set) var secondCopyFolder: URL?
    /// U19-2: on by default for Copy imports.
    var copyOtherFiles = true
    var templateID: MetadataTemplateID?
    var keywordsText = ""
    var presetID: PresetID?
    var ejectWhenDone = false
    private(set) var templates: [MetadataTemplate] = []
    /// Only Fully supported presets are offered (S22c A17; docs/33:30).
    private(set) var presets: [ImportPresetResolver.Entry] = []
    private(set) var sourceIsEjectable = false
    /// Synchronize Folder with "Show import dialog": the sheet imports one folder of a root (Add only).
    private(set) var syncTarget: SyncTarget?
    /// The last eject outcome ("ejected", "failed …", "notAvailable").
    private(set) var ejectStatus: String?

    struct SyncTarget: Equatable {
        let rootID: SourceRootID
        let folder: String
        let name: String
    }

    // Job state
    private(set) var catalogSummary: CatalogSummary?
    /// The job shown in the panel: the running one, else the most recent.
    private(set) var currentJob: ImportJobSummary?
    private(set) var isRunning = false
    private(set) var lastError: String?
    /// Set by ``showReport()`` (hosted tests set them to lay out a report).
    var reportRows: [ImportReportRow] = []
    var reportJob: ImportJobSummary?
    /// S22b: the report job's sidecar summary and first rows (ImportSidecarReport.swift).
    var sidecarSummary: SidecarImportSummary?
    var sidecarRows: [SidecarReportRow] = []
    var sidecarNotice: String?
    @ObservationIgnored var sidecarCSVTask: Task<Void, Never>?

    @ObservationIgnored var onAssetsCommitted: (() -> Void)?
    /// S17b: an import finished (lens defaults for the photos it added; CompositionRoot).
    /// Batch B1-H (ADR-083 item 3): the finished job, so the import-defaults step is scoped to the
    /// photos that job registered (never to an earlier import when this one added nothing).
    @ObservationIgnored var onImportJobFinished: ((ImportJobSummary) -> Void)?
    /// S18b: "2 photos started with Faithful (matched)" for the import job whose defaults step said
    /// so; shown beside that job's summary and report, never under another job's.
    private(set) var importDefaultsNote: (jobID: JobID, text: String)?
    @ObservationIgnored var onStatusChange: ((String, String) -> Void)?
    @ObservationIgnored weak var window: NSWindow?
    /// Follow-up round 2 (app item 1): the Lightroom import shown in the same Import panel (its progress, Cancel,
    /// Resume, Discard and the folder choice), so hiding its sheet frees the window. Set once by the composition root.
    @ObservationIgnored weak var lightroomImport: LightroomImportController?

    @ObservationIgnored let coordinator: ImportCoordinator
    @ObservationIgnored private let sessions: CatalogSessionController
    @ObservationIgnored private let defaults: any PreferenceStore
    @ObservationIgnored private var sheetWindow: NSWindow?
    @ObservationIgnored private(set) var reportWindow: NSWindow?
    @ObservationIgnored private var preflightToken: CancellationToken?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    /// S19d: S21d's strict template parser (through the preset codec) and the preset popup.
    @ObservationIgnored var templateCodec: (any ExportPresetCodec)?
    @ObservationIgnored var presetResolver: ImportPresetResolver?
    @ObservationIgnored var onLedger: ((String, [String: any Sendable]) -> Void)?

    static let lastSourceFolderKey = "TRLastImportSourceFolder"
    static let lastDestinationFolderKey = "TRLastImportDestinationFolder"
    static let lastSecondCopyFolderKey = "TRLastImportSecondCopyFolder"
    /// S19d: the last import settings Synchronize Folder reuses (ADR-048 item 3).
    static let lastDuplicatePolicyKey = "TRLastImportDuplicatePolicy"
    static let lastTemplateKey = "TRLastImportMetadataTemplate"
    static let lastKeywordsKey = "TRLastImportKeywords"
    static let lastPresetKey = "TRLastImportDevelopPreset"

    init(coordinator: ImportCoordinator, sessions: CatalogSessionController, defaults: any PreferenceStore) {
        self.coordinator = coordinator
        self.sessions = sessions
        self.defaults = defaults
        eventTask = Task { [weak self] in
            let events = await coordinator.events()
            for await event in events {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    var isSheetPresented: Bool { sheetWindow != nil }

    /// Whether File ▸ Import Photos… is enabled.
    var canImport: Bool {
        guard let catalogSummary, catalogSummary.mode.isWritable else { return false }
        return !isRunning && sheetWindow == nil && catalogSummary.schemaVersion.rawValue >= 2
    }

    // MARK: Catalog

    func catalogDidChange(_ summary: CatalogSummary?) {
        catalogSummary = summary
        currentJob = nil
        importDefaultsNote = nil
        isRunning = false
        lastError = nil
        reportRows = []
        reportJob = nil
        updateStatus()
        guard summary != nil else { return }
        Task {
            let jobs = await coordinator.reconcileAfterOpen()
            guard self.catalogSummary == summary else { return }
            self.currentJob = jobs.first
            self.updateStatus()
        }
    }

    // MARK: Sheet

    func presentSheet() {
        guard canImport, let window else { return }
        preflight = nil
        preflightError = nil
        isStarting = false
        syncTarget = nil
        loadApplyChoices()
        let hosting = NSHostingController(rootView: ImportSheetView(imports: self))
        let sheet = NSWindow(contentViewController: hosting)
        sheet.styleMask = [.titled]
        sheet.title = "Import Photos"
        sheet.setAccessibilityIdentifier("importSheet")
        sheetWindow = sheet
        window.beginSheet(sheet) { _ in }
        if source != nil { runPreflight() }
    }

    func dismissSheet() {
        preflightToken?.cancel()
        guard let sheet = sheetWindow else { return }
        window?.endSheet(sheet)
        sheetWindow = nil
        syncTarget = nil
    }

    /// Synchronize Folder with "Show import dialog" checked: the sheet for one folder of a root,
    /// Add only (nothing is copied or renamed), with the apply-during-import choices.
    func presentSyncSheet(rootID: SourceRootID, folder: String, name: String) {
        guard let window, sheetWindow == nil, catalogSummary?.mode.isWritable == true, !isRunning else { return }
        preflight = nil
        preflightError = nil
        isStarting = false
        mode = .add
        syncTarget = SyncTarget(rootID: rootID, folder: folder, name: name)
        loadApplyChoices()
        let hosting = NSHostingController(rootView: ImportSheetView(imports: self))
        let sheet = NSWindow(contentViewController: hosting)
        sheet.styleMask = [.titled]
        sheet.title = "Synchronize Folder"
        sheet.setAccessibilityIdentifier("importSheet")
        sheetWindow = sheet
        window.beginSheet(sheet) { _ in }
    }

    /// The metadata templates of the open catalog and the Fully supported presets, plus the last
    /// choices (a choice that no longer exists is dropped, never replaced by another).
    private func loadApplyChoices() {
        if let raw = defaults.string(forKey: Self.lastDuplicatePolicyKey), let policy = DuplicatePolicy(rawValue: raw) {
            importIdenticalAsSeparate = policy == .importIdenticalAsSeparate
        }
        keywordsText = defaults.string(forKey: Self.lastKeywordsKey) ?? keywordsText
        Task {
            let list = (try? await sessions.currentStore?.descriptiveStore?.metadataTemplates()) ?? []
            self.templates = list
            let lastTemplate = self.defaults.string(forKey: Self.lastTemplateKey).flatMap { try? MetadataTemplateID(string: $0) }
            self.templateID = list.contains(where: { $0.id == lastTemplate }) ? lastTemplate : nil
            let entries = await self.presetResolver?.fullySupported() ?? []
            self.presets = entries
            let lastPreset = self.defaults.string(forKey: Self.lastPresetKey).flatMap { try? PresetID(string: $0) }
            self.presetID = entries.contains(where: { $0.id == lastPreset }) ? lastPreset : nil
        }
    }

    func chooseSecondCopyFolder() {
        choose(directory: secondCopyFolder ?? folder(forKey: Self.lastSecondCopyFolderKey), title: "Choose Second Copy Folder",
               prompt: "Choose", identifier: "import.secondCopyPanel", canCreate: true) { [weak self] url in
            guard let self else { return }
            self.secondCopyFolder = url
            self.makeSecondCopy = true
            self.defaults.set(url.deletingLastPathComponent().path(percentEncoded: false), forKey: Self.lastSecondCopyFolderKey)
        }
    }

    // MARK: S19d options

    /// Why the sheet's rename template cannot be used (the text shown under the options).
    struct RenameProblem: Error, Equatable {
        let message: String
    }

    /// The rename template the sheet would use, or nil for "Filename" (no rename).
    var renameTemplate: Result<FilenameTemplate, RenameProblem>? {
        guard mode == .copy, syncTarget == nil else { return nil }
        let text: String
        switch renameChoice {
        case .none: return nil
        case .custom: text = customTemplateText
        default: text = renameChoice.templateText ?? ""
        }
        guard let codec = templateCodec else { return .failure(RenameProblem(message: "Renaming is not available in this build.")) }
        do {
            return .success(try codec.template(text, version: FilenameTemplate.importVersion))
        } catch {
            return .failure(RenameProblem(message: "The file name template is not valid: \(((error as Any) as? PhotoError)?.safeDiagnostic ?? "rejected")."))
        }
    }

    /// "Example: 20261003-IMG_0042.CR3" (a fixed sample; the real names are planned per photo).
    var renameExample: String? {
        guard case .success(let template)? = renameTemplate else { return nil }
        let sample = ImportRenamePlanner.fileName(
            template: template, originalFileName: "IMG_0042.CR3", captureTime: 1_791_027_000_000, camera: "Canon EOS R7",
            custom: customText, sequenceIndex: 0, start: max(0, startNumber), attempt: 1
        )
        switch sample {
        case .success(let name): return "Example: \(name)"
        case .failure(let problem): return problem.message
        }
    }

    /// Why the options cannot be used as set, or nil.
    var optionsProblem: String? {
        if case .failure(let problem)? = renameTemplate { return problem.message }
        if case .success(let template)? = renameTemplate, template.usesCustomText, customText.trimmingCharacters(in: .whitespaces).isEmpty {
            return "The file name template needs Custom Text."
        }
        if mode == .copy, syncTarget == nil, copyLayout == .singleFolder, ImportFolderName.normalized(layoutFolderName) == nil {
            return "Name the folder the photos go into."
        }
        if mode == .copy, syncTarget == nil, makeSecondCopy, secondCopyFolder == nil {
            return "Choose a folder for the second copy."
        }
        if !keywordsText.trimmingCharacters(in: .whitespaces).isEmpty, case .failure = KeywordEntryParser.parse(keywordsText) {
            return "The keywords are not valid (separate them with commas; use Parent > Child for a hierarchy)."
        }
        return nil
    }

    private func metadataSpec() throws -> ImportMetadataSpec? {
        let template = templateID.flatMap { id in templates.first { $0.id == id } }.map(ImportTemplateSpec.init(template:))
        var keywords: [[String]] = []
        if !keywordsText.trimmingCharacters(in: .whitespaces).isEmpty, case .success(let paths) = KeywordEntryParser.parse(keywordsText) {
            keywords = paths
        }
        guard template != nil || !keywords.isEmpty else { return nil }
        return try ImportMetadataSpec(template: template, keywords: keywords)
    }

    private var presetChoice: ImportPresetChoice? {
        presetID.flatMap { id in presets.first { $0.id == id }?.choice }
    }

    private func rememberSettings() {
        defaults.set(importIdenticalAsSeparate ? DuplicatePolicy.importIdenticalAsSeparate.rawValue : DuplicatePolicy.skipSuspectedDuplicates.rawValue,
                     forKey: Self.lastDuplicatePolicyKey)
        defaults.set(templateID?.description ?? "", forKey: Self.lastTemplateKey)
        defaults.set(keywordsText, forKey: Self.lastKeywordsKey)
        defaults.set(presetID?.description ?? "", forKey: Self.lastPresetKey)
    }

    /// The last import settings that apply to Add (Synchronize Folder imports with them directly,
    /// ADR-048 item 3). A template or preset that no longer exists is left out (the report says
    /// nothing was applied), never replaced by another.
    func lastAddSettings() async -> FolderSyncChoice {
        var choice = FolderSyncChoice()
        if let raw = defaults.string(forKey: Self.lastDuplicatePolicyKey), let policy = DuplicatePolicy(rawValue: raw) {
            choice.duplicatePolicy = policy
        }
        let list = (try? await sessions.currentStore?.descriptiveStore?.metadataTemplates()) ?? []
        let template = defaults.string(forKey: Self.lastTemplateKey).flatMap { try? MetadataTemplateID(string: $0) }
            .flatMap { id in list.first { $0.id == id } }.map(ImportTemplateSpec.init(template:))
        var keywords: [[String]] = []
        if let text = defaults.string(forKey: Self.lastKeywordsKey), case .success(let paths) = KeywordEntryParser.parse(text) { keywords = paths }
        if template != nil || !keywords.isEmpty { choice.metadata = try? ImportMetadataSpec(template: template, keywords: keywords) }
        if let presetID = defaults.string(forKey: Self.lastPresetKey).flatMap({ try? PresetID(string: $0) }), let resolver = presetResolver {
            choice.preset = await resolver.fullySupported().first { $0.id == presetID }?.choice
        }
        return choice
    }

    func chooseSource() {
        choose(directory: source ?? folder(forKey: Self.lastSourceFolderKey), title: "Choose Import Source", prompt: "Choose",
               identifier: "import.sourcePanel", canCreate: false) { [weak self] url in
            guard let self else { return }
            self.source = url
            self.refreshOverlap()
            self.defaults.set(url.deletingLastPathComponent().path(percentEncoded: false), forKey: Self.lastSourceFolderKey)
            let values = try? url.resourceValues(forKeys: [.volumeIsEjectableKey, .volumeIsRemovableKey])
            self.sourceIsEjectable = values?.volumeIsEjectable == true || values?.volumeIsRemovable == true
            if !self.sourceIsEjectable { self.ejectWhenDone = false }
            self.runPreflight()
        }
    }

    func chooseDestination() {
        choose(directory: destination ?? folder(forKey: Self.lastDestinationFolderKey), title: "Choose Copy Destination",
               prompt: "Choose", identifier: "import.destinationPanel", canCreate: true) { [weak self] url in
            guard let self else { return }
            self.destination = url
            self.refreshOverlap()
            self.defaults.set(url.deletingLastPathComponent().path(percentEncoded: false), forKey: Self.lastDestinationFolderKey)
            self.runPreflight()
        }
    }

    func modeChanged() {
        runPreflight()
    }

    var canStart: Bool {
        guard !isStarting, optionsProblem == nil else { return false }
        if syncTarget != nil { return true }
        guard source != nil, preflight != nil, overlapMessage == nil else { return false }
        return mode == .add || destination != nil
    }

    /// Refusal shown before Start when a Copy's source and destination overlap in either
    /// direction (the coordinator refuses it again at start; review MUST-FIX 2). The check
    /// touches the file system, so it runs once per choice of folder, never per render.
    var overlapMessage: String? {
        mode == .copy ? folderOverlapMessage : nil
    }

    private(set) var folderOverlapMessage: String?

    private func refreshOverlap() {
        guard let source, let destination else {
            folderOverlapMessage = nil
            return
        }
        do {
            try ImportCoordinator.requireSeparate(source: source, destination: destination)
            folderOverlapMessage = nil
        } catch {
            folderOverlapMessage = Self.message(for: error)
        }
    }

    /// The duplicate policy as chosen (review N8: the text must follow the toggle).
    var duplicatePolicyText: String {
        importIdenticalAsSeparate
            ? "Duplicates: files identical to a photo already in the catalog are imported as separate photos that share the same content. Nothing is ever deleted."
            : "Duplicates: files identical to a photo already in the catalog are skipped and listed in the report. Nothing is ever deleted."
    }

    /// The report's truncation note, when the list does not show every row.
    var reportTruncationNote: String? {
        guard let job = reportJob else { return nil }
        // S19d: the list also names imported companions and photos with a note.
        let listedImported = reportRows.filter { $0.state == .imported }.count
        return ImportOutcomeText.truncationNote(shown: reportRows.count - listedImported, total: job.counts.total - job.counts[.imported])
    }

    /// S19d: "Eject when done": the volume of `url` is unmounted and ejected (AppKit). Returns
    /// "ejected" or why not; never pretends.
    nonisolated static func ejectVolume(of url: URL) async -> String {
        guard let volume = try? url.resourceValues(forKeys: [.volumeURLKey]).volume else { return "noVolume" }
        return await MainActor.run {
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: volume)
                return "ejected"
            } catch {
                return "failed \((error as NSError).domain) \((error as NSError).code)"
            }
        }
    }

    /// "98 photos (3.0 GB) · 3 other files are reported, not imported · 25 GB free at destination"
    var estimateText: String {
        if isCounting { return "Counting files…" }
        if let preflightError { return preflightError }
        if let overlapMessage { return overlapMessage }
        guard let preflight else { return source == nil ? "Choose a source folder." : "" }
        let bytes = ByteCountFormatter.string(fromByteCount: preflight.rawBytes, countStyle: .file)
        var parts = ["\(preflight.rawCount) RAW photos (\(bytes))"]
        // S19d-1: JPEG, HEIC, TIFF and PNG files import as photos, except the companion of a RAW
        // and unsupported formats (decided per file from its content; the report lists those).
        if preflight.renderedCount > 0 {
            let renderedBytes = ByteCountFormatter.string(fromByteCount: preflight.renderedBytes, countStyle: .file)
            parts.append("\(preflight.renderedCount) JPEG/HEIC/TIFF/PNG and other image files (\(renderedBytes)): imported as photos unless a RAW's companion or an unsupported format")
        }
        let others = preflight.fileCount - preflight.rawCount - preflight.renderedCount
        if others > 0 { parts.append("\(others) other files are listed in the report, not imported") }
        if mode == .copy, destination != nil {
            if let free = preflight.destinationFreeBytes {
                parts.append("\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free at the destination")
                if free < preflight.photoCandidateBytes { parts.append("not enough space for every photo") }
            } else {
                parts.append("free space at the destination unknown")
            }
        }
        if mode == .copy, preflight.sameVolume == true {
            parts.append("same volume: copies may be APFS clones (disclosed in the report)")
        }
        return parts.joined(separator: " · ")
    }

    func start() {
        guard canStart else { return }
        let metadata: ImportMetadataSpec?
        let rename: ImportRenameSpec?
        do {
            metadata = try metadataSpec()
            if case .success(let template)? = renameTemplate {
                rename = try ImportRenameSpec(template: template, custom: customText, start: max(0, startNumber))
            } else {
                rename = nil
            }
        } catch {
            preflightError = Self.message(for: error)
            return
        }
        let policy: DuplicatePolicy = importIdenticalAsSeparate ? .importIdenticalAsSeparate : .skipSuspectedDuplicates
        let preset = presetChoice
        isStarting = true
        // Running from before the start command: a fast import can publish `finished` before
        // `start` returns, and must not leave Import disabled afterwards (review N7).
        isRunning = true
        rememberSettings()
        let starting: @Sendable () async throws -> JobID
        if let target = syncTarget {
            let coordinator = self.coordinator
            starting = { try await coordinator.startSync(rootID: target.rootID, folder: target.folder, duplicatePolicy: policy, metadata: metadata, preset: preset) }
        } else {
            guard let source else {
                isStarting = false
                isRunning = false
                return
            }
            let copy = mode == .copy
            let request = ImportRequest(
                mode: mode, source: source, destination: copy ? destination : nil, duplicatePolicy: policy,
                copyLayout: copy ? copyLayout : .byCaptureDate, layoutFolder: copy && copyLayout == .singleFolder ? ImportFolderName.normalized(layoutFolderName) : nil,
                rename: copy ? rename : nil, secondCopyFolder: copy && makeSecondCopy ? secondCopyFolder : nil, copyOtherFiles: copy && copyOtherFiles,
                metadata: metadata, preset: preset, ejectWhenDone: sourceIsEjectable && ejectWhenDone
            )
            let coordinator = self.coordinator
            starting = { try await coordinator.start(request) }
        }
        onLedger?("importStart", [
            "mode": mode.rawValue, "sync": syncTarget != nil, "layout": copyLayout.rawValue, "rename": rename?.template ?? "",
            "secondCopy": makeSecondCopy && secondCopyFolder != nil, "copyOtherFiles": copyOtherFiles, "template": templateID?.description ?? "",
            "keywords": metadata?.keywords.count ?? 0, "preset": preset?.application.presetID.description ?? "", "eject": ejectWhenDone,
        ])
        Task {
            do {
                let job = try await starting()
                self.lastError = nil
                self.dismissSheet()
                if let summary = try? await coordinator.summary(job: job) {
                    self.currentJob = summary
                    self.isRunning = await coordinator.activeJobID == job && summary.state.isActive
                }
                self.updateStatus()
            } catch {
                self.isRunning = false
                self.isStarting = false
                self.preflightError = Self.message(for: error)
            }
        }
    }

    /// A job started by Synchronize Folder (not from this sheet): the panel follows it.
    func jobStartedElsewhere() {
        isRunning = true
        Task {
            self.currentJob = (try? await coordinator.recentJobs(limit: 1))?.first ?? self.currentJob
            self.isRunning = self.currentJob?.state.isActive ?? false
            self.updateStatus()
        }
    }

    // MARK: Job commands

    func cancelImport() {
        guard let job = currentJob?.jobID else { return }
        Task {
            do {
                self.currentJob = try await coordinator.cancel(job: job)
                self.isRunning = false
            } catch {
                self.lastError = Self.message(for: error)
            }
            self.updateStatus()
        }
    }

    func resumeImport() {
        guard let job = currentJob?.jobID else { return }
        Task {
            do {
                try await coordinator.resume(job: job)
                self.isRunning = true
                self.lastError = nil
            } catch {
                self.lastError = Self.message(for: error)
            }
            self.updateStatus()
        }
    }

    func discardImport() {
        guard let job = currentJob?.jobID else { return }
        Task {
            do {
                self.currentJob = try await coordinator.discard(job: job)
            } catch {
                self.lastError = Self.message(for: error)
            }
            self.updateStatus()
        }
    }

    func retryFailed() {
        guard let job = currentJob?.jobID else { return }
        Task {
            do {
                try await coordinator.retryFailed(job: job)
                self.isRunning = await coordinator.activeJobID == job
                self.lastError = nil
            } catch {
                self.lastError = Self.message(for: error)
            }
            self.updateStatus()
        }
    }

    func showReport() {
        guard let job = currentJob, let window else { return }
        Task {
            self.reportRows = (try? await coordinator.reportRows(job: job.jobID)) ?? []
            self.reportJob = (try? await coordinator.summary(job: job.jobID)) ?? job
            await self.loadSidecarReport(job: job.jobID)
            guard self.reportWindow == nil else { return }
            // S19d campaign: never taller than the screen the window is on (Close stays inside).
            let height = ImportReportView.sheetHeight(hasSidecars: self.sidecarSummary != nil,
                                                      available: (window.screen ?? NSScreen.main)?.visibleFrame.height)
            let sheet = NSWindow(contentViewController: NSHostingController(rootView: ImportReportView(imports: self, height: height)))
            sheet.styleMask = [.titled, .resizable]
            sheet.title = "Import Report"
            sheet.setAccessibilityIdentifier("importReport")
            self.reportWindow = sheet
            window.beginSheet(sheet) { _ in }
        }
    }

    func closeReport() {
        guard let sheet = reportWindow else { return }
        window?.endSheet(sheet)
        reportWindow = nil
    }

    // MARK: Import defaults note (S18b)

    /// Set when a job's import-defaults step finished: its count of photos that started with a look
    /// (nil: none did, so nothing is shown).
    func setImportDefaultsNote(_ text: String?, for job: JobID) {
        importDefaultsNote = text.map { (jobID: job, text: $0) }
    }

    /// The note of `job`, when the last defaults step was that job's.
    func importDefaultsNoteText(for job: ImportJobSummary?) -> String? {
        guard let job, let note = importDefaultsNote, note.jobID == job.jobID else { return nil }
        return note.text
    }

    // MARK: Status text

    /// The Library panel's one-line status (accessibility value of `import.status`).
    var statusText: String {
        guard let job = currentJob else { return "No imports yet" }
        let c = job.counts
        let name = "“\(job.sourceName)”"
        switch job.state {
        case .discovering:
            return "Finding files in \(name)… \(c.total) found"
        case .running:
            return "Importing \(name): \(c.processed) of \(c.total) · \(c[.imported]) imported"
        case .interrupted:
            return "Import of \(name) was interrupted: \(c.processed) of \(c.total) done · \(c.pending) remaining"
        case .cancelled:
            return "Import of \(name) cancelled: \(c[.imported]) imported · \(c.cancelled) not imported"
        case .completed:
            return "Imported \(c[.imported]) of \(c.total) from \(name)" + (c.failed > 0 ? " · \(c.failed) failed" : "")
        case .failed:
            return "Import of \(name) failed"
        }
    }

    var canCancel: Bool { currentJob.map { $0.state.isActive } ?? false }
    var isInterrupted: Bool { currentJob?.state == .interrupted }
    var hasFailures: Bool { (currentJob?.counts.failed ?? 0) > 0 && (currentJob?.state.isTerminal ?? false) }
    var hasReport: Bool { currentJob.map { $0.state.isTerminal || $0.state == .interrupted } ?? false }

    // MARK: Events

    private func handle(_ event: ImportEvent) {
        switch event {
        case .progress(let summary):
            if currentJob == nil || currentJob?.jobID == summary.jobID { currentJob = summary }
            isRunning = summary.state.isActive
        case .assetsCommitted:
            onAssetsCommitted?()
        case .finished(let summary):
            if currentJob == nil || currentJob?.jobID == summary.jobID { currentJob = summary }
            isRunning = false
            onAssetsCommitted?()
            if summary.state == .completed || summary.state == .cancelled { onImportJobFinished?(summary) }
            Task { await self.loadSidecarReport(job: summary.jobID) }
            Task {
                if let outcome = await coordinator.ejectOutcome(job: summary.jobID) {
                    self.ejectStatus = outcome
                    self.onLedger?("importEject", ["job": summary.jobID.description, "outcome": outcome])
                }
            }
        case .failed(_, let error):
            lastError = Self.message(for: error)
            isRunning = false
        }
        updateStatus()
    }

    private func updateStatus() {
        let toolbar: String
        if let job = currentJob, job.state.isActive {
            toolbar = "Importing \(job.counts.processed)/\(job.counts.total)"
        } else if currentJob?.state == .interrupted {
            toolbar = "Import interrupted"
        } else {
            toolbar = "No jobs"
        }
        onStatusChange?(toolbar, statusText)
    }

    // MARK: Helpers

    private func runPreflight() {
        preflightToken?.cancel()
        preflight = nil
        preflightError = nil
        guard let source else { return }
        let token = CancellationToken()
        preflightToken = token
        isCounting = true
        let destination = mode == .copy ? self.destination : nil
        Task {
            do {
                let result = try await coordinator.preflight(source: source, destination: destination, token: token)
                guard !token.isCancelled else { return }
                self.preflight = result
            } catch {
                guard !token.isCancelled else { return }
                self.preflightError = Self.message(for: error)
            }
            self.isCounting = false
        }
    }

    private func folder(forKey key: String) -> URL? {
        guard let path = defaults.string(forKey: key), path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func choose(
        directory: URL?, title: String, prompt: String, identifier: String, canCreate: Bool,
        completion: @escaping @MainActor (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier(identifier)
        panel.title = title
        panel.message = title
        panel.prompt = prompt
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = canCreate
        panel.treatsFilePackagesAsDirectories = false
        UITestPanels.prepare(panel, start: directory)
        let handle: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return }
            completion(url)
        }
        if let sheet = sheetWindow {
            panel.beginSheetModal(for: sheet) { response in MainActor.assumeIsolated { handle(response) } }
        } else {
            handle(panel.runModal())
        }
    }

    static func message(for error: any Error) -> String {
        guard let typed = error as? PhotoError else { return "The import could not continue." }
        switch typed.code {
        case .resourceUnavailable: return "An import is already running."
        case .permissionDenied: return "TruongRoom doesn’t have permission to use that folder. Choose it again."
        case .sourceUnavailable: return "The folder can’t be found. Reconnect its volume or choose it again."
        case .invalidInput: return "That choice isn’t valid: \(typed.safeDiagnostic)."
        case .diskFull: return "There isn’t enough space at the destination."
        case .unsupportedOperation: return "This catalog can’t record imports (it needs a format upgrade)."
        default: return "The import could not continue (\(typed.code.rawValue))."
        }
    }
}

/// The rename choices of the import sheet (Copy only). The built-in templates use only version 1
/// tokens; their Lightroom-like names are unverified against Lightroom's import list.
enum ImportRenameChoice: String, CaseIterable, Identifiable {
    case none
    case dateFilename
    case filenameSequence
    case customSequence
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: "Filename (no rename)"
        case .dateFilename: "Date - Filename"
        case .filenameSequence: "Filename - Sequence"
        case .customSequence: "Custom Name - Sequence"
        case .custom: "Custom template…"
        }
    }

    var templateText: String? {
        switch self {
        case .none, .custom: nil
        case .dateFilename: "{date:YYYYMMDD}-{originalStem}"
        case .filenameSequence: "{originalStem}-{seq:3}"
        case .customSequence: "{custom}-{seq:4}"
        }
    }
}
