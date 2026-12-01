import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI
import UniformTypeIdentifiers

/// Catalog ▸ Restore Catalog from Backup… (S05b brief sections 3 and 7.4): choose a backup
/// folder (a destination, a catalog's backup folder or one set) → the sets with date, catalog,
/// format, photo count and the originals note → Restore… → a **new** `.trcat` (never in place)
/// → progress → the result with Open. The source backup and every existing catalog stay
/// unchanged; the restored catalog gets a new catalog ID and starts with empty caches.
@MainActor
@Observable
final class RestoreWizardModel {
    enum Stage: Equatable {
        case choosing
        case listing
        case restoring(String)
        case done(String)
        case failed(String)
    }

    var stage: Stage = .choosing
    var candidates: [RestoreCoordinator.Candidate] = []
    var selection: String?
    var folderName: String?
    var outcome: RestoreCoordinator.Outcome?

    var selected: RestoreCoordinator.Candidate? {
        candidates.first { $0.name.rawValue == selection }
    }

    var statusValue: String {
        switch stage {
        case .choosing: "choosing"
        case .listing: "listing count=\(candidates.count)"
        case .restoring(let phase): "restoring phase=\(phase)"
        case .done: "done catalog=\(outcome?.catalogID.description ?? "")"
        case .failed(let text): "failed \(text)"
        }
    }
}

@MainActor
final class RestoreWizardController {
    let model = RestoreWizardModel()
    let coordinator: RestoreCoordinator
    let catalogs: CatalogController
    let ledger: FrameLedger?
    weak var parent: NSWindow?
    private var sheet: NSWindow?
    private let finished: () -> Void
    private var cancel: BackupCancellation?

    init(coordinator: RestoreCoordinator, catalogs: CatalogController, ledger: FrameLedger?, parent: NSWindow, finished: @escaping () -> Void) {
        self.coordinator = coordinator
        self.catalogs = catalogs
        self.ledger = ledger
        self.parent = parent
        self.finished = finished
    }

    func present(preselected: URL?) {
        guard let parent else { return }
        let view = RestoreWizardView(model: model, controller: self)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Restore Catalog from Backup"
        window.setAccessibilityIdentifier("restoreWizardSheet")
        sheet = window
        parent.beginSheet(window)
        ledger?.record("restoreWizardShown", ["preselected": preselected != nil])
        if let preselected { list(preselected) }
    }

    func close() {
        cancel?.cancel()
        if let sheet { parent?.endSheet(sheet) }
        sheet = nil
        finished()
    }

    func chooseFolder() {
        guard let sheet else { return }
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("restore.folderPanel")
        panel.title = "Choose a Backup"
        panel.message = "Choose a backup location, a catalog’s backup folder or one backup."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        UITestPanels.prepare(panel)
        panel.beginSheetModal(for: sheet) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url, UITestPanels.accepts(url, backup: true) else { return }
                self.list(url)
            }
        }
    }

    func list(_ folder: URL) {
        model.folderName = folder.lastPathComponent
        model.stage = .listing
        Task { @MainActor in
            do {
                model.candidates = try await coordinator.candidates(under: folder)
                model.selection = model.candidates.first { $0.problem == nil }?.name.rawValue
                ledger?.record("restoreCandidates", ["count": model.candidates.count])
            } catch {
                model.stage = .failed(Self.failureText(BackupRunnerErrors.typed(error)))
            }
        }
    }

    func restoreSelected() {
        guard let sheet, let candidate = model.selected, candidate.problem == nil else { return NSSound.beep() }
        let panel = NSSavePanel()
        panel.identifier = NSUserInterfaceItemIdentifier("restore.savePanel")
        panel.title = "Restore to a New Catalog"
        panel.message = "The backup is restored as a new catalog; nothing existing is replaced."
        panel.prompt = "Restore"
        panel.nameFieldLabel = "Catalog name:"
        panel.nameFieldStringValue = (candidate.catalogName ?? "Catalog") + " Restored"
        panel.allowedContentTypes = [CatalogFileType.catalog]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        UITestPanels.prepare(panel)
        panel.beginSheetModal(for: sheet) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let chosen = panel.url, UITestPanels.accepts(chosen) else { return }
                self.restore(candidate, to: CatalogController.withCatalogExtension(chosen))
            }
        }
    }

    private func restore(_ candidate: RestoreCoordinator.Candidate, to target: URL) {
        let cancel = BackupCancellation()
        self.cancel = cancel
        model.stage = .restoring(RestoreCoordinator.Phase.verifying.rawValue)
        ledger?.record("restoreStarted", ["set": candidate.name.rawValue])
        let model = self.model
        Task { @MainActor in
            do {
                let outcome = try await coordinator.restore(
                    set: candidate.url, to: target, openCatalog: catalogs.openPackageURL, cancel: cancel
                ) { phase, _ in
                    Task { @MainActor in model.stage = .restoring(phase.rawValue) }
                }
                model.outcome = outcome
                let size = ByteCountText.text(outcome.artifactBytes)
                model.stage = .done(
                    "Restored “\(target.deletingPathExtension().lastPathComponent)” with \(outcome.artifactCount) mask file"
                        + (outcome.artifactCount == 1 ? "" : "s") + " (\(size)). " + RestoreCoordinator.Outcome.originalsNote
                        + " The backup and the original catalog were not changed."
                )
                ledger?.record("restoreCompleted", [
                    "catalog": outcome.catalogID.description, "sourceCatalog": outcome.sourceCatalogID.description,
                    "backup": outcome.sourceBackupID.description, "schema": outcome.schemaVersion, "artifacts": outcome.artifactCount,
                    "lineage": outcome.lineageRecorded,
                ])
            } catch {
                let typed = BackupRunnerErrors.typed(error)
                model.stage = .failed(Self.failureText(typed))
                ledger?.record("restoreFailed", ["code": typed.code.rawValue, "diagnostic": typed.safeDiagnostic])
            }
            self.cancel = nil
        }
    }

    /// The code, and in a UI-test run's refusal its text, which names the argument (ADR-153).
    static func failureText(_ error: PhotoError) -> String {
        error.safeDiagnostic.hasPrefix("UI-test mode: ") ? "\(error.code.rawValue): \(error.safeDiagnostic)" : error.code.rawValue
    }

    func openRestored() {
        guard let outcome = model.outcome else { return }
        close()
        Task { @MainActor in
            await catalogs.openCatalog(at: outcome.packageURL, request: .writable, scope: nil)
        }
    }
}

struct RestoreWizardView: View {
    let model: RestoreWizardModel
    let controller: RestoreWizardController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Restore Catalog from Backup")
                .font(.title3.weight(.semibold))
            Text("The backup is restored as a new catalog with its own identity. " + BackupFailureText.originalsNote)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Choose Backup Folder…") { controller.chooseFolder() }
                    .accessibilityIdentifier("restoreWizard.choose")
                if let folder = model.folderName {
                    Text(folder).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            List(selection: Binding(get: { model.selection }, set: { model.selection = $0 })) {
                ForEach(model.candidates, id: \.name.rawValue) { candidate in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(candidate.name.createdAt.formatted(date: .abbreviated, time: .shortened)
                            + " — " + (candidate.catalogName ?? "unreadable backup"))
                        Text(Self.detail(candidate))
                            .font(Theme.secondaryFont)
                            .foregroundStyle(candidate.problem == nil ? Color.secondary : Color.orange)
                    }
                    .tag(candidate.name.rawValue)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("restoreWizard.set.\(candidate.name.rawValue)")
                    .accessibilityValue(candidate.problem.map { "problem=\($0.rawValue)" } ?? "ok")
                }
            }
            .frame(minHeight: 180)
            .accessibilityIdentifier("restoreWizard.list")

            Text(Self.statusText(model.stage))
                .font(Theme.secondaryFont)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("restoreWizard.status")
                .accessibilityValue(model.statusValue)

            HStack {
                Button("Close") { controller.close() }
                    .accessibilityIdentifier("restoreWizard.close")
                Spacer()
                if case .done = model.stage {
                    Button("Open") { controller.openRestored() }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("restoreWizard.open")
                } else {
                    Button("Restore…") { controller.restoreSelected() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.selected?.problem != nil || model.selected == nil || Self.isBusy(model.stage))
                        .accessibilityIdentifier("restoreWizard.restore")
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("restoreWizard")
    }

    static func isBusy(_ stage: RestoreWizardModel.Stage) -> Bool {
        if case .restoring = stage { return true }
        return false
    }

    static func detail(_ candidate: RestoreCoordinator.Candidate) -> String {
        if let problem = candidate.problem {
            return candidate.newerFormat ? "Made by a newer TruongRoom; this version can’t restore it."
                : "Can’t be restored: it does not verify (\(problem.rawValue))."
        }
        var parts: [String] = []
        if let schema = candidate.schemaVersion { parts.append("format \(schema)") }
        if let photos = candidate.photoCount { parts.append("\(photos) photo\(photos == 1 ? "" : "s")") }
        if let bytes = candidate.bytes { parts.append(ByteCountText.text(bytes)) }
        if candidate.reason == .preMigration { parts.append("before a format update") }
        parts.append("originals not included")
        return parts.joined(separator: " · ")
    }

    static func statusText(_ stage: RestoreWizardModel.Stage) -> String {
        switch stage {
        case .choosing: "Choose the folder that holds your backups."
        case .listing: "Choose a backup, then Restore…"
        case .restoring(let phase): "Restoring (\(phase))…"
        case .done(let text): text
        case .failed(let code): "The restore did not complete (\(code)). What it had created was removed; the backup was not changed."
        }
    }
}
