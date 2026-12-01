import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import UniformTypeIdentifiers

/// The catalog package type, declared in Info.plist (`UTExportedTypeDeclarations`).
enum CatalogFileType {
    static let identifier = "app.truongroom.catalog"
    static let catalog = UTType(exportedAs: identifier, conformingTo: .package)
}

/// Catalog locations for panels and the first-run chooser (document 34: default catalog
/// `~/Pictures/TruongRoom/TruongRoom Catalog.trcat`). Panels start in the last catalog
/// folder, else in `~/Pictures/TruongRoom`. Nothing here lists the contents of `~/Pictures`.
struct CatalogPanelPreferences {
    static let lastFolderKey = "TRLastCatalogFolder"
    static let defaultCatalogName = "TruongRoom Catalog"

    let defaults: any PreferenceStore
    let realHome: URL

    /// `~/Pictures/TruongRoom` of the real home (not the sandbox container).
    var defaultFolder: URL {
        realHome.appending(path: "Pictures", directoryHint: .isDirectory)
            .appending(path: "TruongRoom", directoryHint: .isDirectory)
    }

    var defaultCatalogURL: URL {
        defaultFolder.appending(path: "\(Self.defaultCatalogName).trcat", directoryHint: .isDirectory)
    }

    /// The default catalog path with the home folder shown as `~` (never the user name).
    var defaultCatalogDisplayPath: String {
        "~/Pictures/TruongRoom/\(Self.defaultCatalogName).trcat"
    }

    func initialDirectory() -> URL {
        if let stored = defaults.string(forKey: Self.lastFolderKey), stored.hasPrefix("/") {
            return URL(fileURLWithPath: stored, isDirectory: true)
        }
        return defaultFolder
    }

    func remember(folder: URL) {
        defaults.set(folder.standardizedFileURL.path(percentEncoded: false), forKey: Self.lastFolderKey)
    }
}

/// Main-actor presentation state and commands for File ▸ New Catalog…, Open Catalog…
/// and Open Recent: real NSSavePanel/NSOpenPanel sheets, actionable alerts and the
/// toolbar catalog name. All catalog work happens in ``CatalogSessionController`` off
/// the main actor.
@MainActor
@Observable
final class CatalogController {
    private(set) var summary: CatalogSummary?
    private(set) var isBusy = false

    @ObservationIgnored let recents: RecentCatalogs
    @ObservationIgnored private let sessions: CatalogSessionController
    @ObservationIgnored private let sourceAccess: any SourceAccess
    @ObservationIgnored private let panelPreferences: CatalogPanelPreferences
    /// ADR-153: refuses locations outside a UI-test run's allowed root; nil in every normal launch.
    @ObservationIgnored private let locationGuard: CatalogLocationGuard?
    /// Scoped access backing the open catalog when it was opened through a bookmark.
    @ObservationIgnored private var activeScope: (any ScopedSourceAccess)?
    @ObservationIgnored private var observers: [(CatalogSummary?) -> Void] = []
    @ObservationIgnored weak var window: NSWindow?
    /// Runs before the open catalog is closed or replaced (S03: a running import stops
    /// cooperatively and is left `interrupted`, never half-committed).
    @ObservationIgnored var beforeCatalogChange: (@MainActor () async -> Void)?
    /// Asked before a user command replaces the open catalog (S05: pending edits are saved
    /// first, up to 10 s, else Retry / Close Without Saving / Cancel). False cancels the command.
    @ObservationIgnored var confirmCatalogChange: (@MainActor () async -> Bool)?
    /// S05b (ADR-043 item 5): a writable open found an older catalog format. The backup UI shows
    /// the migration prompt (back up, then update) instead of the generic alert.
    @ObservationIgnored var onMigrationNeeded: (@MainActor (URL, (any ScopedSourceAccess)?) -> Void)?
    /// S05b (ADR-043 item 4): a catalog was created; the backup UI asks for a backup location.
    @ObservationIgnored var onCatalogCreated: (@MainActor (CatalogSummary) -> Void)?
    /// S05b: an open found an incomplete package; returns true when it was an interrupted
    /// restore and the backup UI took over (offering to remove that package only).
    @ObservationIgnored var onIncompleteCatalog: (@MainActor (URL) async -> Bool)?
    /// The open catalog's package (for the backup UI: restore targets must lie outside it).
    @ObservationIgnored private(set) var openPackageURL: URL?

    init(
        sessions: CatalogSessionController, sourceAccess: any SourceAccess,
        recents: RecentCatalogs, panelPreferences: CatalogPanelPreferences, locationGuard: CatalogLocationGuard? = nil
    ) {
        self.sessions = sessions
        self.sourceAccess = sourceAccess
        self.recents = recents
        self.panelPreferences = panelPreferences
        self.locationGuard = locationGuard
    }

    /// Registers a callback for every catalog change (AppKit toolbar sync).
    func addObserver(_ observer: @escaping (CatalogSummary?) -> Void) {
        observers.append(observer)
        observer(summary)
    }

    // MARK: Commands

    /// Like Lightroom Classic's default "load most recent catalog": reopens the most recent
    /// catalog for editing at launch through its bookmark. The user default
    /// `TRReopenLastCatalogAtLaunch` (default YES) turns it off; a Preferences control for
    /// it arrives with the Preferences window. Failures show the normal actionable alert.
    static let reopenAtLaunchKey = "TRReopenLastCatalogAtLaunch"

    /// First run (documents 02/34): with no catalog open and nothing in Open Recent, offer
    /// the default catalog, another location, or an existing catalog. The user default
    /// `TRCatalogChooserAtLaunch` (default YES) turns it off for automated scenarios.
    static let chooserAtLaunchKey = "TRCatalogChooserAtLaunch"

    /// - Parameter automatedRun: true when this launch runs under the UI-test guard
    ///   (`-TRPreferencesSuite app.truongroom.TruongRoom.uitest-<run>`, also used by the demo). The
    ///   chooser then has **no default button**: Return does nothing, so no test or demo keystroke
    ///   that lands on the sheet can create or open the default catalog in the user's own
    ///   `~/Pictures/TruongRoom`. A normal launch is unchanged (Return creates the default catalog).
    func presentFirstRunChooserIfNeeded(preferences: any PreferenceStore, automatedRun: Bool = CompositionRoot.uiTestSuite != nil) {
        let enabled = preferences.object(forKey: Self.chooserAtLaunchKey) == nil || preferences.bool(forKey: Self.chooserAtLaunchKey)
        guard enabled, summary == nil, !isBusy, recents.entries.isEmpty, let window, window.attachedSheet == nil else { return }
        let alert = makeFirstRunChooser(automatedRun: automatedRun)
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                switch response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue {
                case 0: self.createDefaultCatalog()
                case 1: self.newCatalog()
                case 2: self.openCatalogWithPanel()
                default: break
                }
            }
        }
    }

    /// The first-run chooser's alert, not yet shown. Button order: Create Default Catalog,
    /// Choose Location…, Open Existing…, Not Now (the response handler relies on it).
    func makeFirstRunChooser(automatedRun: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Create your TruongRoom catalog"
        alert.informativeText = "A catalog holds your library and every edit. Your photos stay where they are. "
            + "Create the default catalog shown below, choose another folder on this Mac’s internal disk, or open an existing catalog."
        let pathLabel = NSTextField(labelWithString: panelPreferences.defaultCatalogDisplayPath)
        pathLabel.setAccessibilityIdentifier("firstRun.defaultPath")
        pathLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        pathLabel.sizeToFit()
        alert.accessoryView = pathLabel
        let actions: [(String, String)] = [
            ("Create Default Catalog", "firstRun.createDefault"), ("Choose Location…", "firstRun.chooseLocation"),
            ("Open Existing…", "firstRun.openExisting"), ("Not Now", "firstRun.notNow"),
        ]
        for (title, identifier) in actions {
            alert.addButton(withTitle: title).setAccessibilityIdentifier(identifier)
        }
        alert.window.setAccessibilityIdentifier("firstRunChooser")
        if automatedRun {
            // NSAlert makes its first button the default (Return). Under the UI-test guard no button
            // is: not "Choose Location…" either, whose panel starts in the default folder when the
            // run's suite remembers none, so a second Return would create the catalog there.
            // The alert is laid out first, so nothing AppKit assigns during layout comes after this.
            alert.layout()
            for button in alert.buttons where button.keyEquivalent == "\r" { button.keyEquivalent = "" }
            alert.window.defaultButtonCell = nil
            // With the system's keyboard navigation on, Space presses the focused button: start on "Not Now".
            alert.window.initialFirstResponder = alert.buttons.last
        }
        return alert
    }

    /// Accept: creates `~/Pictures/TruongRoom/` if needed and the default catalog in it.
    func createDefaultCatalog() {
        let folder = panelPreferences.defaultFolder
        guard locationAllowed(panelPreferences.defaultCatalogURL, attempt: .create) else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
            // Already there: use it.
        } catch {
            let typed = PhotoError(.permissionDenied, safeDiagnostic: "could not create the default catalog folder")
            showAlert(for: typed, catalogName: CatalogPanelPreferences.defaultCatalogName, attempt: .create) { [weak self] action in
                if action == .chooseAnotherLocation { self?.newCatalog() }
            }
            return
        }
        panelPreferences.remember(folder: folder)
        Task { await create(at: panelPreferences.defaultCatalogURL) }
    }

    func reopenMostRecentAtLaunch(preferences: any PreferenceStore) {
        // Default on; `bool(forKey:)` also understands the argument-domain string "NO".
        let enabled = preferences.object(forKey: Self.reopenAtLaunchKey) == nil || preferences.bool(forKey: Self.reopenAtLaunchKey)
        guard enabled, summary == nil, let entry = recents.entries.first else { return }
        openRecent(id: entry.id)
    }

    func newCatalog() {
        guard !isBusy else { return }
        confirmingCatalogChange { [weak self] in self?.presentNewCatalogPanel() }
    }

    /// Runs `action` at once when no catalog is open, else after `confirmCatalogChange`.
    private func confirmingCatalogChange(_ action: @escaping @MainActor () -> Void) {
        guard summary != nil, let confirm = confirmCatalogChange else { return action() }
        Task { @MainActor in
            // The action may run a modal panel; it starts from the run loop, not inside this
            // main-actor job, so other main-actor work keeps running meanwhile.
            if await confirm() { RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { action() } } }
        }
    }

    private func presentNewCatalogPanel() {
        let panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("catalog.newCatalogPanel")
        panel.title = "New Catalog"
        panel.message = "Choose a folder on this Mac’s internal disk that iCloud or another sync service does not sync."
        panel.prompt = "Create"
        panel.nameFieldLabel = "Catalog name:"
        panel.nameFieldStringValue = "TruongRoom Catalog"
        panel.allowedContentTypes = [CatalogFileType.catalog]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        UITestPanels.prepare(panel, start: panelPreferences.initialDirectory())
        present(panel) { [weak self] response in
            guard let self, response == .OK, let chosen = panel.url else { return }
            self.chosenForNew(chosen)
        }
    }

    /// The save panel's choice. A refused one is not remembered (ADR-153).
    func chosenForNew(_ chosen: URL) {
        let url = Self.withCatalogExtension(chosen)
        guard locationAllowed(url, attempt: .create) else { return }
        panelPreferences.remember(folder: url.deletingLastPathComponent())
        Task { await create(at: url) }
    }

    func openCatalogWithPanel() {
        guard !isBusy else { return }
        confirmingCatalogChange { [weak self] in self?.presentOpenCatalogPanel() }
    }

    private func presentOpenCatalogPanel() {
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("catalog.openCatalogPanel")
        panel.title = "Open Catalog"
        panel.message = "Choose a TruongRoom catalog (.trcat)."
        panel.prompt = "Open"
        panel.allowedContentTypes = [CatalogFileType.catalog]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        UITestPanels.prepare(panel, start: panelPreferences.initialDirectory())
        present(panel) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.chosenForOpen(url)
        }
    }

    /// The open panel's choice. A refused one is not remembered (ADR-153).
    func chosenForOpen(_ url: URL) {
        guard locationAllowed(url, attempt: .openWritable) else { return }
        panelPreferences.remember(folder: url.deletingLastPathComponent())
        Task { await open(at: url, request: .writable, scope: nil) }
    }

    func openRecent(id: UUID) {
        guard !isBusy, recents.entries.contains(where: { $0.id == id }) else { return }
        confirmingCatalogChange { [weak self] in self?.openRecentConfirmed(id: id) }
    }

    private func openRecentConfirmed(id: UUID) {
        guard !isBusy, let entry = recents.entries.first(where: { $0.id == id }) else { return }
        do {
            let url = try recents.resolve(entry)
            guard locationAllowed(url, attempt: .openRecent) else { return }
            let scope = sourceAccess.beginScopedAccess(to: url)
            Task { await open(at: url, request: .writable, scope: scope) }
        } catch {
            let typed = error as? PhotoError
                ?? PhotoError(.sourceUnavailable, safeDiagnostic: "recent catalog bookmark could not be resolved")
            // Never pruned silently: the user decides whether the entry leaves the list.
            showAlert(for: typed, catalogName: entry.displayName, attempt: .openRecent) { [weak self] action in
                if action == .removeFromRecents { self?.recents.remove(id: entry.id) }
            }
        }
    }

    func clearRecents() {
        recents.clear()
    }

    /// Closes the open catalog (used when the app quits). Returns false when the closing WAL
    /// checkpoint failed: the session and its writer lock are kept, the committed WAL stays
    /// durable for SQLite to replay, and the caller offers Retry / Quit Without Saving / Cancel
    /// (S05, ADR-040 item 3). Never reports a failure as saved.
    @discardableResult
    func closeCatalog() async -> Bool {
        await beforeCatalogChange?()
        do {
            try await sessions.closeCatalog()
        } catch {
            return false
        }
        activeScope?.end()
        activeScope = nil
        openPackageURL = nil
        setSummary(nil)
        return true
    }

    // MARK: Flows

    /// ADR-153: true in every normal launch. In a UI-test run, a location outside the allowed root is
    /// refused here, before the open catalog is closed and before anything is read or written there
    /// (the package access refuses it again at each file operation).
    private func locationAllowed(_ url: URL, attempt: CatalogAttempt) -> Bool {
        guard let locationGuard else { return true }
        do {
            try locationGuard(url)
            return true
        } catch {
            let typed = error as? PhotoError ?? PhotoError(.unsupportedOperation, safeDiagnostic: "UI-test mode: catalog location refused")
            showAlert(for: typed, catalogName: Self.displayName(url), attempt: attempt) { _ in }
            return false
        }
    }

    func create(at url: URL) async {
        guard locationAllowed(url, attempt: .create) else { return }
        isBusy = true
        defer { isBusy = false }
        if summary != nil { await beforeCatalogChange?() }
        do {
            let summary = try await sessions.createCatalog(at: url)
            didOpen(summary, packageURL: url, scope: nil)
            onCatalogCreated?(summary)
        } catch {
            let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "create catalog failed")
            showAlert(for: typed, catalogName: Self.displayName(url), attempt: .create) { [weak self] action in
                if action == .chooseAnotherLocation { self?.newCatalog() }
            }
        }
    }

    /// Opens a catalog through the normal path (also used by the backup UI after a migration or a
    /// restore); failures show the actionable alert.
    func openCatalog(at url: URL, request: CatalogOpenRequest, scope: (any ScopedSourceAccess)?) async {
        await open(at: url, request: request, scope: scope)
    }

    private func open(at url: URL, request: CatalogOpenRequest, scope: (any ScopedSourceAccess)?) async {
        guard locationAllowed(url, attempt: .openWritable) else {
            if let scope, scope !== activeScope { scope.end() }
            return
        }
        isBusy = true
        if summary != nil { await beforeCatalogChange?() }
        do {
            let summary = try await sessions.openCatalog(at: url, request: request)
            isBusy = false
            didOpen(summary, packageURL: url, scope: scope)
        } catch {
            isBusy = false
            let typed = error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "open catalog failed")
            let attempt: CatalogAttempt = switch request {
            case .writable: .openWritable
            case .readOnly: .openReadOnly
            }
            if typed.detail == .migrationRequiresBackup, case .writable = request, let onMigrationNeeded {
                onMigrationNeeded(url, scope)
                return
            }
            if typed.detail == .incompleteCatalog, let onIncompleteCatalog, await onIncompleteCatalog(url) {
                if let scope, scope !== activeScope { scope.end() }
                return
            }
            showAlert(for: typed, catalogName: Self.displayName(url), attempt: attempt) { [weak self] action in
                guard let self else { return }
                switch action {
                case .openReadOnly:
                    Task { await self.open(at: url, request: .readOnly(Self.readOnlyReason(for: typed)), scope: scope) }
                case .tryAgain:
                    Task { await self.open(at: url, request: request, scope: scope) }
                case .backUpAndUpdate:
                    if let migrate = self.onMigrationNeeded { migrate(url, scope) }
                default:
                    if let scope, scope !== self.activeScope { scope.end() }
                }
            }
        }
    }

    private func didOpen(_ summary: CatalogSummary, packageURL: URL, scope: (any ScopedSourceAccess)?) {
        if let previous = activeScope, previous !== scope { previous.end() }
        activeScope = scope
        openPackageURL = packageURL
        recents.record(packageURL: packageURL, displayName: summary.displayName)
        setSummary(summary)
    }

    private func setSummary(_ summary: CatalogSummary?) {
        self.summary = summary
        for observer in observers { observer(summary) }
    }

    // MARK: Panels and alerts

    private func present(_ panel: NSSavePanel, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let window, window.isVisible {
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated { completion(response) }
            }
        } else {
            completion(panel.runModal())
        }
    }

    private func showAlert(
        for error: PhotoError, catalogName: String, attempt: CatalogAttempt,
        completion: @escaping @MainActor (CatalogAlertContent.Action) -> Void
    ) {
        guard let content = CatalogErrorPresentation.alert(for: error, catalogName: catalogName, attempt: attempt) else {
            return
        }
        let alert = NSAlert()
        alert.alertStyle = error.code == .integrityFailure ? .critical : .warning
        alert.messageText = content.title
        alert.informativeText = content.message + "\n\n" + content.reference
        for action in content.actions {
            let button = alert.addButton(withTitle: action.title)
            button.setAccessibilityIdentifier("catalogAlert.\(action.rawValue)")
            if action == .cancel { button.keyEquivalent = "\u{1b}" }
        }
        alert.window.setAccessibilityIdentifier("catalogAlert")
        let handle: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            let action = content.actions.indices.contains(index) ? content.actions[index] : .cancel
            completion(action)
        }
        if let window, window.isVisible {
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated { handle(response) }
            }
        } else {
            handle(alert.runModal())
        }
    }

    // MARK: Helpers

    static func withCatalogExtension(_ url: URL) -> URL {
        url.pathExtension.lowercased() == CatalogPackagePaths.packageExtension
            ? url : url.appendingPathExtension(CatalogPackagePaths.packageExtension)
    }

    static func displayName(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }

    static func readOnlyReason(for error: PhotoError) -> CatalogReadOnlyReason {
        switch error.detail {
        case .newerCatalog?: .newerCatalog
        case .migrationRequiresBackup?: .migrationPending
        default: .openInAnotherProcess
        }
    }
}
