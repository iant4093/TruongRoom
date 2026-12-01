import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI
import UniformTypeIdentifiers

/// Settings ▸ Lens Profiles (ADR-142 items 1–4): the lens-profile sources in use and their counts, **Find Adobe
/// Lens Profiles on This Mac** (user-clicked only; it reads only Adobe's two Camera Raw lens-profile folders,
/// never the Lightroom application bundle), **Import LCP Files…**, a built-in guide when nothing is found
/// (Adobe's free DNG Converter; the link opens the browser only when clicked, and the app downloads nothing),
/// and the imported profiles with one-click removal. Imported profiles are copied into the app's own folder,
/// labelled "Adobe (imported by you)", used on this Mac only, and take precedence over Lensfun for the same
/// camera make, sensor format and lens.
@MainActor
@Observable
final class LensProfilesSettingsModel {
    /// Adobe's page for its free DNG Converter (opened in the browser only when the user clicks the link).
    static let dngConverterPage = URL(string: "https://helpx.adobe.com/camera-raw/using/adobe-dng-converter.html")!
    /// At most this many result lines are shown (the counts by reason always cover every file).
    static let detailLineLimit = 200

    private(set) var databaseLine = "Lensfun: reading…"
    private(set) var lensfunLensCount: Int?
    private(set) var entries: [ImportedLensProfileEntry] = []
    var search = ""
    private(set) var running = false
    private(set) var progress: LensProfileImportProgress?
    private(set) var findResult: AdobeLensProfileFindResult?
    private(set) var report: LensProfileImportReport?
    private(set) var lastAction: String?
    private(set) var cancelled = false
    var showGuide = false
    var notice: String?
    var confirmRemoveAll = false

    @ObservationIgnored private let service: any LensProfileSettingsService
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Called after imported profiles change (the Develop lens panel reads its status again).
    @ObservationIgnored var onProfilesChanged: (() -> Void)?

    init(service: any LensProfileSettingsService, ledger: FrameLedger?) {
        self.service = service
        self.ledger = ledger
    }

    var filteredEntries: [ImportedLensProfileEntry] {
        let words = search.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return entries }
        return entries.filter { entry in
            let text = "\(entry.displayName) \(entry.lensName) \(entry.cameraMake) \(entry.cameraModel ?? "")".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    /// "lensfun=<lenses>;imported=<profiles>" (the sources line's machine-readable value).
    var sourcesValue: String { "lensfun=\(lensfunLensCount.map(String.init) ?? "unavailable");imported=\(entries.count)" }

    func load() async {
        let status = await service.databaseStatus()
        switch status {
        case .available(_, let version, _, _, let lenses, _):
            lensfunLensCount = lenses
            databaseLine = "Lensfun \(version.prefix(8)) (bundled, CC BY-SA 3.0): \(lenses) lenses"
        case .loading:
            databaseLine = "Lensfun: reading…"
        case .unavailable(_, let reason):
            lensfunLensCount = nil
            databaseLine = "Lensfun: unavailable (\(reason))"
        }
        entries = await service.importedProfiles()
    }

    func find() {
        guard !running else { return NSSound.beep() }
        begin("find")
        ledger?.record("lensProfiles", ["action": "find", "phase": "began"])
        task = Task { [weak self, service] in
            let result = await service.findAdobeLensProfiles(progress: Self.progressSink(self))
            guard let self else { return }
            self.findResult = result
            self.report = result.report
            self.cancelled = result.cancelled
            self.showGuide = !result.foundAnyProfileFile
            self.ledger?.record("lensProfiles", [
                "action": "find", "phase": "ended", "imported": result.report.importedCount, "duplicates": result.report.duplicateCount,
                "rejected": result.report.rejectedCount, "cancelled": result.cancelled, "foundAny": result.foundAnyProfileFile,
                "folders": result.folders.map { "\($0.kind.rawValue)=\(Self.stateValue($0.state))" }.joined(separator: ","),
                "reasons": Self.reasonsValue(result.report),
            ])
            await self.end()
        }
    }

    func importFiles(window: NSWindow?) {
        guard !running else { return NSSound.beep() }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.allowedContentTypes = [UTType(filenameExtension: "lcp"), .folder].compactMap { $0 }
        panel.message = "Choose Adobe lens profiles (.lcp) or folders holding them. They are copied into TruongRoom for use on this Mac only."
        panel.prompt = "Import"
        UITestPanels.prepare(panel)
        let handle: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, UITestPanels.accepts(panel.urls) else { return }
            let urls = panel.urls
            self.begin("import")
            self.ledger?.record("lensProfiles", ["action": "import", "phase": "began", "chosen": urls.count])
            self.task = Task { [weak self, service] in
                let report = await service.importChosenProfiles(from: urls, progress: Self.progressSink(self))
                guard let self else { return }
                self.report = report
                self.cancelled = Task.isCancelled
                self.ledger?.record("lensProfiles", [
                    "action": "import", "phase": "ended", "imported": report.importedCount, "duplicates": report.duplicateCount,
                    "rejected": report.rejectedCount, "reasons": Self.reasonsValue(report),
                ])
                await self.end()
            }
        }
        if let window {
            panel.beginSheetModal(for: window) { response in MainActor.assumeIsolated { handle(response) } }
        } else {
            handle(panel.runModal())
        }
    }

    func cancel() {
        task?.cancel()
    }

    func remove(_ entry: ImportedLensProfileEntry) {
        guard !running else { return NSSound.beep() }
        Task { [weak self, service] in
            do throws(PhotoError) {
                try await service.removeImportedProfile(sha256: entry.sha256)
                guard let self else { return }
                self.notice = "Removed \(entry.displayName)."
                self.ledger?.record("lensProfiles", ["action": "remove", "sha256": entry.sha256])
            } catch {
                self?.notice = "Could not remove \(entry.displayName): \(error.safeDiagnostic)"
            }
            await self?.reloadAfterChange()
        }
    }

    func removeAll() {
        guard !running else { return NSSound.beep() }
        Task { [weak self, service] in
            do throws(PhotoError) {
                try await service.removeAllImportedProfiles()
                self?.notice = "Removed every imported lens profile."
                self?.ledger?.record("lensProfiles", ["action": "removeAll"])
            } catch {
                self?.notice = "Could not remove the imported profiles: \(error.safeDiagnostic)"
            }
            await self?.reloadAfterChange()
        }
    }

    func openDNGConverterPage() {
        // Only on the user's click: the browser opens Adobe's page; TruongRoom downloads nothing (ADR-032).
        ledger?.record("lensProfiles", ["action": "openGuideLink"])
        NSWorkspace.shared.open(Self.dngConverterPage)
    }

    private func begin(_ action: String) {
        running = true
        cancelled = false
        progress = nil
        notice = nil
        lastAction = action
        report = nil
        if action == "find" { findResult = nil }
    }

    private func end() async {
        running = false
        task = nil
        progress = nil
        await reloadAfterChange()
    }

    private func reloadAfterChange() async {
        entries = await service.importedProfiles()
        onProfilesChanged?()
    }

    /// Progress reaches the main actor at most as often as the library reports it (every 25 files).
    nonisolated private static func progressSink(_ model: LensProfilesSettingsModel?) -> @Sendable (LensProfileImportProgress) -> Void {
        guard let model else { return { _ in } }
        // Held only while the import runs (the service drops the closure when it returns).
        return { value in Task { @MainActor in model.progress = value } }
    }

    static func stateValue(_ state: AdobeLensProfileFolderState) -> String {
        switch state {
        case .notFound: "notFound"
        case .refused: "refused"
        case .unreadable: "unreadable"
        case .scanned(let count): "scanned:\(count)"
        }
    }

    static func stateText(_ state: AdobeLensProfileFolderState) -> String {
        switch state {
        case .notFound: "not found (nothing is installed there)"
        case .refused(let why): "not read: \(why)"
        case .unreadable(let why): "could not be read: \(why)"
        case .scanned(let count): count == 1 ? "1 profile file found" : "\(count) profile files found"
        }
    }

    /// "Canon EOS R7" (the model when it already names the make), else "Canon EOS R7" from make and model.
    static func cameraText(_ entry: ImportedLensProfileEntry) -> String {
        guard let model = entry.cameraModel, !model.isEmpty else { return entry.cameraMake }
        return model.lowercased().hasPrefix(entry.cameraMake.lowercased()) ? model : "\(entry.cameraMake) \(model)"
    }

    static func reasonsValue(_ report: LensProfileImportReport) -> String {
        report.rejectionCounts.map { "\($0.reason.rawValue)=\($0.count)" }.joined(separator: ",")
    }

    static func resultValue(_ report: LensProfileImportReport, cancelled: Bool) -> String {
        "imported=\(report.importedCount) duplicates=\(report.duplicateCount) rejected=\(report.rejectedCount) cancelled=\(cancelled)"
    }
}

struct LensProfilesPane: View {
    @Bindable var model: LensProfilesSettingsModel
    let window: () -> NSWindow?
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Lens Profiles").font(.headline)
            Text("TruongRoom corrects lenses with the bundled Lensfun database. Adobe lens profiles you import are used instead whenever one matches the photo's camera make, sensor format and lens; they are labelled \"\(LensStatusText.adobeImportedLabel)\" and stay on this Mac.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            sources
            actions
            if model.running { progressRow }
            if let notice = model.notice {
                Text(notice)
                    .font(Theme.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.lensProfiles.notice")
                    .accessibilityValue(notice)
            }
            if let report = model.report, !model.running { result(report) }
            if model.showGuide { guide }
            Divider()
            importedList
            HStack {
                Button(model.showGuide ? "Hide the Guide" : "How Do I Get Adobe's Lens Profiles?") { model.showGuide.toggle() }
                    .accessibilityIdentifier("settings.lensProfiles.guideToggle")
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.running)
                    .accessibilityIdentifier("settings.lensProfiles.done")
            }
        }
        .padding(16)
        .frame(width: 560, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.lensProfiles")
        .alert("Remove every imported lens profile?", isPresented: $model.confirmRemoveAll) {
            Button("Remove All", role: .destructive) { model.removeAll() }
                .accessibilityIdentifier("settings.lensProfiles.removeAll.confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Photos keep their current corrections. You can import the profiles again at any time.")
        }
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Sources in use").font(Theme.sectionHeaderFont)
            Text(model.databaseLine).font(Theme.secondaryFont)
            Text("\(LensStatusText.adobeImportedLabel): \(model.entries.count == 1 ? "1 profile" : "\(model.entries.count) profiles")")
                .font(Theme.secondaryFont)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.lensProfiles.sources")
        .accessibilityValue(model.sourcesValue)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button("Find Adobe Lens Profiles on This Mac") { model.find() }
                .disabled(model.running)
                .help("Looks only in Adobe's Camera Raw lens-profile folders (installed by Adobe DNG Converter or Camera Raw) and copies the profiles into TruongRoom")
                .accessibilityIdentifier("settings.lensProfiles.find")
            Button("Import LCP Files…") { model.importFiles(window: window()) }
                .disabled(model.running)
                .accessibilityIdentifier("settings.lensProfiles.importFiles")
        }
    }

    private var progressRow: some View {
        HStack(spacing: 8) {
            if let progress = model.progress, progress.total > 0 {
                ProgressView(value: Double(progress.done), total: Double(progress.total)).frame(width: 220)
                Text("\(progress.done) of \(progress.total) files").font(Theme.secondaryFont)
            } else {
                ProgressView().controlSize(.small)
                Text(model.lastAction == "find" ? "Looking in Adobe's folders…" : "Reading the chosen files…").font(Theme.secondaryFont)
            }
            Button("Cancel") { model.cancel() }
                .accessibilityIdentifier("settings.lensProfiles.cancel")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.lensProfiles.progress")
        .accessibilityValue(model.progress.map { "\($0.done)/\($0.total)" } ?? "starting")
    }

    @ViewBuilder
    private func result(_ report: LensProfileImportReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let find = model.findResult, model.lastAction == "find" {
                ForEach(find.folders, id: \.kind) { folder in
                    Text("\(folder.displayPath): \(LensProfilesSettingsModel.stateText(folder.state))")
                        .font(Theme.secondaryFont)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.lensProfiles.folder.\(folder.kind.rawValue)")
                        .accessibilityValue(LensProfilesSettingsModel.stateValue(folder.state))
                }
            }
            Text((model.cancelled ? "Cancelled. " : "") + report.summary)
                .font(Theme.secondaryFont.weight(.semibold))
                .accessibilityIdentifier("settings.lensProfiles.result")
                .accessibilityValue(LensProfilesSettingsModel.resultValue(report, cancelled: model.cancelled))
            if !report.rejectionCounts.isEmpty {
                Text("Not imported: " + report.rejectionCounts.map { "\($0.count) \($0.reason.text)" }.joined(separator: "; "))
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.lensProfiles.result.reasons")
                    .accessibilityValue(LensProfilesSettingsModel.reasonsValue(report))
            }
            DisclosureGroup("Details") {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(report.items.prefix(LensProfilesSettingsModel.detailLineLimit).enumerated()), id: \.offset) { index, item in
                            Text(LCPImportReportView.line(item))
                                .font(.system(size: 11))
                                .textSelection(.enabled)
                                .accessibilityIdentifier("settings.lensProfiles.result.item.\(index)")
                        }
                        if report.items.count > LensProfilesSettingsModel.detailLineLimit {
                            Text("… and \(report.items.count - LensProfilesSettingsModel.detailLineLimit) more (counted above)")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
            }
            .font(Theme.secondaryFont)
            .accessibilityIdentifier("settings.lensProfiles.result.details")
        }
    }

    private var guide: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.findResult.map { $0.foundAnyProfileFile ? "Getting Adobe's lens profiles" : "No Adobe lens profiles were found on this Mac" }
                 ?? "Getting Adobe's lens profiles")
                .font(Theme.sectionHeaderFont)
            Text("Adobe's lens profiles are free. To get them:")
            Text("1. Download Adobe DNG Converter (free) from Adobe's website.")
            Button("Open Adobe's DNG Converter Page in Your Browser") { model.openDNGConverterPage() }
                .help(LensProfilesSettingsModel.dngConverterPage.absoluteString)
                .accessibilityIdentifier("settings.lensProfiles.guide.dngConverter")
                .accessibilityValue(LensProfilesSettingsModel.dngConverterPage.absoluteString)
                .padding(.leading, 14)
            Text("2. Install it. It puts Adobe's lens profiles in \(AdobeLensProfileFoldersText.allUsers).")
            Text("3. Come back here and click Find Adobe Lens Profiles on This Mac.")
            Text("If you already have .lcp files somewhere else, click Import LCP Files… and choose them or their folder. TruongRoom never downloads or bundles Adobe files.")
                .foregroundStyle(.secondary)
        }
        .font(Theme.secondaryFont)
        .fixedSize(horizontal: false, vertical: true)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.contentBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.lensProfiles.guide")
    }

    private var importedList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Imported profiles").font(Theme.sectionHeaderFont)
                Spacer()
                TextField("Search", text: $model.search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .accessibilityIdentifier("settings.lensProfiles.search")
                Button("Remove All…") { model.confirmRemoveAll = true }
                    .disabled(model.entries.isEmpty || model.running)
                    .accessibilityIdentifier("settings.lensProfiles.removeAll")
            }
            if model.entries.isEmpty {
                Text("None yet.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.lensProfiles.empty")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(model.filteredEntries.enumerated()), id: \.element.id) { index, entry in
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.displayName).font(Theme.secondaryFont.weight(.medium))
                                    Text("\(LensProfilesSettingsModel.cameraText(entry)) · \(entry.subProfileCount) sub-profiles · \(LensStatusText.adobeImportedLabel)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("settings.lensProfiles.row.\(index)")
                                .accessibilityValue(entry.sha256)
                                Spacer()
                                Button("Remove") { model.remove(entry) }
                                    .controlSize(.small)
                                    .disabled(model.running)
                                    .help("Removes this imported profile from TruongRoom (photos keep their current corrections)")
                                    .accessibilityIdentifier("settings.lensProfiles.remove.\(index)")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 80, maxHeight: 220)
            }
        }
    }
}

/// The folder names the guide shows (the same paths PhotoFiles' `AdobeLensProfileFolders` allows).
enum AdobeLensProfileFoldersText {
    static let allUsers = "/Library/Application Support/Adobe/CameraRaw/LensProfiles"
}

/// Presents Settings ▸ Lens Profiles as a sheet of the main window (as Camera Defaults).
@MainActor
final class LensProfilesPaneController {
    let model: LensProfilesSettingsModel
    private var sheet: NSWindow?

    init(model: LensProfilesSettingsModel) {
        self.model = model
    }

    var canPresent: Bool { sheet == nil }

    /// The Develop lens panel's link: the main window (the panel lives in it).
    func presentOnMainWindow() {
        present(on: NSApp.mainWindow ?? NSApp.keyWindow)
    }

    func present(on window: NSWindow?) {
        guard sheet == nil, let window, window.attachedSheet == nil else { return NSSound.beep() }
        let hosting = NSHostingController(rootView: LensProfilesPane(model: model, window: { [weak self] in self?.sheet }) { [weak self] in
            self?.dismiss()
        })
        let sheet = NSWindow(contentViewController: hosting)
        sheet.styleMask = [.titled]
        sheet.title = "Lens Profiles"
        sheet.setAccessibilityIdentifier("settings.lensProfiles.window")
        self.sheet = sheet
        Task {
            // The counts and the list are read again each time the pane opens (nothing is scanned here).
            await model.load()
            window.beginSheet(sheet) { _ in }
        }
    }

    func dismiss() {
        guard let sheet, !model.running else { return }
        sheet.sheetParent?.endSheet(sheet)
        self.sheet = nil
    }
}
