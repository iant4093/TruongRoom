import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI
import UniformTypeIdentifiers

/// File ▸ Import Lightroom Catalog… (S23a; WF-22: "choose a `.lrcat` … then preview counts …
/// before anything is written"). Presentation only: the work runs in ``LightroomPreviewScanner``
/// off the main actor.
///
/// Flow: the open panel picks the `.lrcat`; a second panel asks for the catalog's **folder**,
/// because a sandboxed file pick grants only that file and the lock, journal and write-ahead-log
/// checks need its siblings (S23 brief C23-9). Without the folder the preview stops with an
/// explanation; it never skips the lock check. The sheet then shows progress and the report:
/// counts per family, the root folders with Locate… and a per-root choice, the "not imported"
/// list, and Save Report as CSV…. S23b adds the custom-label mapping (ADR-050.1) and Import,
/// which hands the choices to ``LightroomImportController`` (the import stages its own copy into
/// the TruongRoom catalog) and closes this preview.
///
/// Nothing here writes to a TruongRoom catalog (the controller has no catalog store) or to the
/// Lightroom catalog. Root choices and located folders live in this sheet until Import.
@MainActor
@Observable
final class LightroomImportPreviewController {
    enum Phase: Equatable {
        case idle
        case running(String)
        case ready
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var report: LightroomPreviewReport?
    private(set) var catalogName = ""
    private(set) var savedReportName: String?
    private(set) var locatingRoot: Int64?
    private(set) var notice: String?
    /// S23b: custom label text → the slot it becomes (ADR-050.1); absent = no label.
    private(set) var labelMapping: [String: ColorLabel] = [:]
    /// S23c: *Keep full Lightroom history* (ADR-050.5; off by default).
    var keepFullHistory = false
    /// S23c: Lightroom previews and Smart Previews for offline photos (ADR-054.2; on by default).
    var keepLightroomMedia = true
    /// S23b: the import that Import starts (nil in builds or tests without one).
    @ObservationIgnored var importer: LightroomImportController?
    @ObservationIgnored private var catalogURL: URL?
    @ObservationIgnored private var catalogFolder: URL?
    @ObservationIgnored private var locatedFolders: [Int64: URL] = [:]

    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private let scanner: LightroomPreviewScanner
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored private var sheetWindow: NSWindow?
    @ObservationIgnored private var session: LightroomPreviewSession?
    @ObservationIgnored private var cancellation: LightroomPreviewCancellation?
    @ObservationIgnored private var run = 0

    init(scanner: LightroomPreviewScanner, ledger: FrameLedger?) {
        self.scanner = scanner
        self.ledger = ledger
        // A staged copy left by a crash during an earlier preview is removed at launch.
        Task { await scanner.removeAbandonedStaging() }
    }

    var isPresented: Bool { sheetWindow != nil }

    /// Whether File ▸ Import Lightroom Catalog… is enabled.
    var canBegin: Bool { sheetWindow == nil && phase == .idle }

    /// The one-line state the UI tests read: `idle`, `running`, `ready` or `failed`.
    var statusValue: String {
        switch phase {
        case .idle: "idle"
        case .running: "running"
        case .ready: "ready"
        case .failed: "failed"
        }
    }

    var statusText: String {
        switch phase {
        case .idle: ""
        case .running(let text): text
        case .ready: "Preview ready"
        case .failed(let message): message
        }
    }

    /// Every count as `key=count` (named entries as `key|name=count`), `;`-separated: one value
    /// a UI test or VoiceOver summary can read without scrolling the sheet.
    var summaryValue: String {
        guard let report else { return "" }
        return report.entries.map { entry in
            (entry.name.map { "\(entry.item.rawValue)|\($0)" } ?? entry.item.rawValue) + "=\(entry.count)"
        }.joined(separator: ";")
    }

    // MARK: Choosing the catalog and its folder

    func begin() {
        guard canBegin, let window else { return }
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("lightroomImport.catalogPanel")
        panel.title = "Import Lightroom Catalog"
        panel.message = "Choose a Lightroom Classic catalog (.lrcat). TruongRoom reads a private copy and never changes the Lightroom catalog."
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        if let type = UTType(filenameExtension: "lrcat") { panel.allowedContentTypes = [type] }
        UITestPanels.prepare(panel)
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return }
                // The folder panel starts from the run loop, after this sheet has closed.
                RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { self.askForFolder(of: url) } }
            }
        }
    }

    private func askForFolder(of catalog: URL) {
        guard let window else { return }
        let folder = catalog.deletingLastPathComponent()
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("lightroomImport.folderPanel")
        panel.title = "Allow Access to the Catalog’s Folder"
        panel.message = "Allow access to the folder that contains “\(catalog.lastPathComponent)”, so TruongRoom can check that Lightroom is closed. It only reads there."
        panel.prompt = "Allow"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        UITestPanels.prepare(panel, start: folder)
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                let chosen = response == .OK ? panel.url.flatMap { UITestPanels.accepts($0) ? $0 : nil } : nil
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated { self.folderChosen(chosen, catalog: catalog) }
                }
            }
        }
    }

    /// The granted folder must be the catalog's folder or one that contains it.
    static func covers(_ folder: URL, catalog: URL) -> Bool {
        let folderPath = folder.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let catalogPath = catalog.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let prefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
        return catalogPath.hasPrefix(prefix) && catalogPath.count > prefix.count
    }

    private func folderChosen(_ folder: URL?, catalog: URL) {
        catalogName = catalog.lastPathComponent
        report = nil
        savedReportName = nil
        notice = nil
        labelMapping = [:]
        keepFullHistory = false
        keepLightroomMedia = true
        locatedFolders = [:]
        catalogURL = catalog
        catalogFolder = folder
        guard let folder, Self.covers(folder, catalog: catalog) else {
            phase = .failed(LightroomImportText.refusal(.folderAccessRequired))
            ledger?.record("lightroomPreview", ["event": "refused", "refusal": LightroomImportText.referenceName(.folderAccessRequired)])
            presentSheet()
            return
        }
        start(catalog)
    }

    // MARK: Running the preview

    private func start(_ catalog: URL) {
        run += 1
        let token = run
        let cancellation = LightroomPreviewCancellation()
        self.cancellation = cancellation
        phase = .running(Self.text(for: .copying))
        presentSheet()
        ledger?.record("lightroomPreview", ["event": "started"])
        // The task holds the controller (explicitly) until the preview ends; progress callbacks hold it weakly.
        Task { [scanner, self] in
            do {
                let session = try await scanner.preview(catalog: catalog, cancellation: cancellation) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.run == token, case .running = self.phase else { return }
                        self.phase = .running(Self.text(for: progress))
                    }
                }
                guard self.run == token, self.sheetWindow != nil else {
                    await session.close()
                    return
                }
                self.session = session
                self.report = session.report
                self.phase = .ready
                self.ledger?.record("lightroomPreview", [
                    "event": "ready", "photos": session.report.count(.photosTotal), "openMode": session.report.openMode.rawValue,
                    "sourceUnchanged": session.report.sourceUnchanged, "roots": session.report.roots.count,
                ])
            } catch {
                guard self.run == token else { return }
                let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "Lightroom preview failed: \(type(of: error))")
                if typed.code == .cancelled {
                    self.ledger?.record("lightroomPreview", ["event": "cancelled"])
                    return
                }
                var fields: [String: any Sendable] = ["event": "failed", "code": typed.code.rawValue]
                if case .lightroomSource(let refusal)? = typed.detail {
                    fields = ["event": "refused", "refusal": LightroomImportText.referenceName(refusal)]
                }
                self.ledger?.record("lightroomPreview", fields)
                self.phase = .failed(LightroomImportText.message(for: typed))
            }
        }
    }

    static func text(for progress: LightroomPreviewProgress) -> String {
        switch progress {
        case .copying: "Making a private copy of the catalog…"
        case .checking: "Checking the copy…"
        case .counting: "Counting photos, folders, collections and keywords…"
        case .readingPhotos(let done, let total): "Reading develop settings: \(done) of \(total) photos…"
        case .checkingFolders: "Looking for the photo folders…"
        }
    }

    // MARK: Sheet

    private func presentSheet() {
        guard sheetWindow == nil, let window else { return }
        let hosting = NSHostingController(rootView: LightroomImportPreviewSheet(controller: self))
        let sheet = NSWindow(contentViewController: hosting)
        sheet.styleMask = [.titled, .resizable]
        sheet.title = "Import Lightroom Catalog"
        sheet.setAccessibilityIdentifier("lightroomImportSheet")
        sheetWindow = sheet
        window.beginSheet(sheet) { _ in }
    }

    /// Cancel (while running) or Close: stops the scan, closes the staged source and removes
    /// the staged copy.
    func close() {
        run += 1
        cancellation?.cancel()
        cancellation = nil
        let closing = session
        session = nil
        if let sheet = sheetWindow {
            window?.endSheet(sheet)
            sheetWindow = nil
        }
        report = nil
        phase = .idle
        notice = nil
        ledger?.record("lightroomPreview", ["event": "closed"])
        Task { await closing?.close() }
    }

    /// Quit: the staged copy is removed before the app ends. (A scan still running is
    /// cancelled; a copy it leaves behind is removed by the sweep at the next launch.)
    func closeForQuit() {
        cancellation?.cancel()
        session?.closeNow()
        session = nil
    }

    // MARK: Roots

    func setDecision(_ decision: LightroomRootDecision, for rootID: Int64) {
        guard var report, let index = report.roots.firstIndex(where: { $0.id == rootID }) else { return }
        // "Use this folder" needs a folder: an unresolved root stays offline until located.
        if decision == .useFolder, report.roots[index].status == .notFound { return }
        report.roots[index].decision = decision
        self.report = report
    }

    func locate(rootID: Int64) {
        guard let sheet = sheetWindow, let session, locatingRoot == nil, let root = report?.roots.first(where: { $0.id == rootID }) else { return }
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("lightroomImport.locatePanel")
        panel.title = "Locate Folder"
        panel.message = "Choose the folder that holds the photos of “\(root.root.name)” on this Mac. TruongRoom only checks which files are there."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        UITestPanels.prepare(panel)
        panel.beginSheetModal(for: sheet) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let folder = panel.url, UITestPanels.accepts(folder) else { return }
                self.locatingRoot = rootID
                self.notice = nil
                let token = self.run
                Task {
                    defer { if self.run == token { self.locatingRoot = nil } }
                    do {
                        let located = try await session.locate(root: root, in: folder, cancellation: LightroomPreviewCancellation())
                        guard self.run == token, var report = self.report, let index = report.roots.firstIndex(where: { $0.id == rootID }) else { return }
                        report.roots[index] = located
                        self.report = report
                        self.locatedFolders[rootID] = folder
                        self.ledger?.record("lightroomPreview", [
                            "event": "located", "matched": located.matchedFiles ?? -1, "checked": located.checkedFiles ?? -1,
                        ])
                    } catch {
                        guard self.run == token else { return }
                        let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "locate failed")
                        self.notice = "That folder could not be checked: " + LightroomImportText.message(for: typed)
                    }
                }
            }
        }
    }

    // MARK: Import (S23b)

    /// The custom label texts of the report (the preview's `photos.customLabel` entries).
    var customLabels: [String] {
        report?.entries.filter { $0.item == .photosCustomLabel }.compactMap(\.name) ?? []
    }

    func setLabel(_ label: ColorLabel?, for text: String) {
        labelMapping[text] = label == ColorLabel.none ? nil : label
    }

    /// Import is offered once the preview is ready and a writable catalog with the import tables
    /// is open.
    var canImport: Bool { phase == .ready && report != nil && importer?.canStart == true }

    /// The folder a root's photos are read from: the located one, or where the preview found it.
    func folder(for root: LightroomRootPreview) -> URL? {
        if let located = locatedFolders[root.id] { return located }
        switch root.status {
        case .foundAtRecordedPath:
            return URL(fileURLWithPath: root.root.absolutePath, isDirectory: true)
        case .foundNextToCatalog:
            guard let relative = root.root.relativePathFromCatalog, let base = catalogURL?.deletingLastPathComponent() else { return nil }
            return base.appending(path: relative, directoryHint: .isDirectory).standardizedFileURL
        case .located, .notFound:
            return nil
        }
    }

    /// Hands the choices to the import and closes the preview (its staged copy is removed; the
    /// import stages its own inside the TruongRoom catalog).
    func startImport() {
        guard canImport, let report, let catalogURL, let catalogFolder, let importer else { return }
        var plans: [LightroomRootPlan] = []
        var folders: [Int64: URL] = [:]
        for root in report.roots {
            var decision = root.decision
            if decision == .useFolder {
                if let folder = folder(for: root) { folders[root.id] = folder } else { decision = .importOffline }
            }
            plans.append(LightroomRootPlan(lrRootID: root.id, decision: decision))
        }
        let options = LightroomImportOptions(
            roots: plans, labelMapping: labelMapping.map { LightroomLabelMapping(text: $0.key, label: $0.value) },
            historyMode: keepFullHistory ? .full : .namesAndDates, keepLightroomMedia: keepLightroomMedia
        )
        let request = LightroomImportRequest(
            catalogURL: catalogURL, catalogFolder: catalogFolder, options: options, rootFolders: folders,
            previewedSHA256: report.sourceFiles.first { $0.role == .catalog }?.sha256
        )
        ledger?.record("lightroomPreview", [
            "event": "importRequested", "roots": plans.count, "labels": options.labelMapping.count, "historyMode": options.historyMode.rawValue,
            "keepLightroomMedia": options.keepLightroomMedia,
        ])
        close()
        importer.start(request)
    }

    // MARK: CSV

    func saveReport() {
        guard let sheet = sheetWindow, let report else { return }
        let panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("lightroomImport.csvPanel")
        panel.title = "Save Report as CSV"
        panel.prompt = "Save"
        panel.nameFieldStringValue = LightroomPreviewCSV.suggestedFileName(for: report)
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        UITestPanels.prepare(panel)
        let catalogURL = self.catalogURL
        panel.beginSheetModal(for: sheet) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return }
                // Follow-up round 2 (app item 2): never inside the Lightroom catalog's folder or a .lrdata package.
                if LightroomReportDestination.isRefused(
                    url, catalogFolder: catalogURL?.deletingLastPathComponent(), catalogFileName: catalogURL?.lastPathComponent
                ) {
                    self.savedReportName = nil
                    self.notice = LightroomReportDestination.refusal
                    self.ledger?.record("lightroomPreview", ["event": "csvRefused"])
                    return
                }
                // The report as it is shown now (root choices included).
                let current = self.report ?? report
                do {
                    try Data(LightroomPreviewCSV.render(current).utf8).write(to: url, options: .atomic) // lightroom-report-save-allowlist (the user's Save panel choice)
                    self.savedReportName = url.lastPathComponent
                    self.notice = nil
                    self.ledger?.record("lightroomPreview", ["event": "csvSaved", "bytes": LightroomPreviewCSV.render(current).utf8.count])
                } catch {
                    self.savedReportName = nil
                    self.notice = "The report could not be saved there. Choose another folder."
                }
            }
        }
    }
}
