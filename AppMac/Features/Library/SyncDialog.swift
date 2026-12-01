import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Synchronize Folder… (WF-20; S19 brief 5.1; ADR-048 item 3; D7, D8): Folders panel context
/// menu and Library ▸ Synchronize Folder… on the selected folder. The dialog scans first (nothing
/// changes), shows the counts, then on Synchronize:
/// - marks missing, changed and returned files (availability only; one `folder.syncMark` op);
/// - imports the new photos and companions **directly** with the last import settings, or opens
///   the import sheet for this folder when "Show import dialog" is checked;
/// - "Remove missing photos from catalog" (off by default) runs the Library's Remove from Catalog
///   on them: a separate, undoable command; files are never deleted. Review B1 (ADR-115): every
///   missing photo is offered, also one an earlier Synchronize marked (major 3), and its live
///   virtual copies go with it, named here and expanded again on submission as the Remove dialog
///   does (major 4). Unreadable files are listed, never missing; a root that went away is refused
///   with nothing changed (minor 19).
/// Exports of this catalog found in the folder are listed as "Exported by TruongRoom" and never
/// offered as new photos. Edits, ratings, keywords and memberships are never touched.
@MainActor
@Observable
final class SyncDialogController {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
        case applying
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var plan: FolderSyncPlan?
    var importNew = true
    var showImportDialog = false
    var markFiles = true
    var removeMissing = false
    private(set) var lastResult: String = "idle"

    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var sheetWindow: NSWindow?
    @ObservationIgnored private var token: CancellationToken?
    @ObservationIgnored private let coordinator: FolderSyncCoordinator
    @ObservationIgnored private let imports: ImportController
    @ObservationIgnored private let collections: CollectionsController
    @ObservationIgnored private let ledger: FrameLedger?
    /// Catalogued paths changed (the grid and Folders tree are read again).
    @ObservationIgnored var onChanged: (() -> Void)?

    init(coordinator: FolderSyncCoordinator, imports: ImportController, collections: CollectionsController, ledger: FrameLedger?) {
        self.coordinator = coordinator
        self.imports = imports
        self.collections = collections
        self.ledger = ledger
    }

    var isPresented: Bool { sheetWindow != nil }

    /// Opens the dialog for one folder and starts the scan.
    func present(root: SourceRootID, folder: String) {
        guard let window, window.attachedSheet == nil, sheetWindow == nil else { return NSSound.beep() }
        guard !imports.isRunning else {
            NSSound.beep()
            return
        }
        plan = nil
        phase = .scanning
        importNew = true
        showImportDialog = false
        markFiles = true
        removeMissing = false
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: SyncDialogView(sync: self)))
        sheet.styleMask = [.titled]
        sheet.title = "Synchronize Folder"
        sheet.setAccessibilityIdentifier("syncSheet")
        sheetWindow = sheet
        window.beginSheet(sheet) { _ in }
        let token = CancellationToken()
        self.token = token
        Task {
            do {
                let plan = try await coordinator.scan(rootID: root, folder: folder, token: token)
                guard !token.isCancelled else { return }
                self.plan = plan
                self.importNew = plan.summary.newPhotos + plan.summary.newCompanions > 0
                self.phase = .ready
                self.ledger?.record("folderSyncScan", Self.fields(plan))
            } catch {
                guard !token.isCancelled else { return }
                self.phase = .failed(Self.message(for: error))
            }
        }
    }

    func cancel() {
        token?.cancel()
        close()
    }

    private func close() {
        guard let sheet = sheetWindow else { return }
        window?.endSheet(sheet)
        sheetWindow = nil
        phase = .idle
    }

    /// The counts line (accessibility value `sync.counts`).
    var countsText: String {
        guard let summary = plan?.summary else { return "" }
        return "new=\(summary.newPhotos) companions=\(summary.newCompanions) exported=\(summary.exported) missing=\(summary.missing) "
            + "changed=\(summary.changed) restored=\(summary.restored) other=\(summary.nonPhotos) links=\(summary.symbolicLinks) "
            + "alreadyMissing=\(summary.alreadyMissing) missingPhotos=\(plan?.missingVariants.count ?? 0) "
            + "missingCopies=\(plan?.missingCopies.count ?? 0) unreadable=\(summary.unreadable)"
    }

    /// The failure text: a root that went away says that nothing changed (review B1 minor 19).
    static func message(for error: any Error) -> String {
        if FolderSyncCoordinator.isRootUnavailable(error) {
            return "The folder’s volume can’t be found. Nothing was changed. Reconnect it and synchronize again."
        }
        return ImportController.message(for: error)
    }

    func synchronize() {
        guard let plan, phase == .ready else { return }
        phase = .applying
        let showDialog = showImportDialog && importNew
        let removeMissing = self.removeMissing
        let markFiles = self.markFiles || removeMissing
        let importNew = self.importNew
        Task {
            var choice = await imports.lastAddSettings()
            choice.importNew = importNew
            choice.markFiles = markFiles
            choice.removeMissing = removeMissing
            do {
                let result = try await coordinator.apply(plan, choice: choice, showImportDialog: showDialog)
                self.lastResult = "synchronized marked=\(result.marked) job=\(result.importJob?.description ?? "none") remove=\(result.removeVariants.count)"
                    + " copies=\(result.removeCopies)"
                self.ledger?.record("folderSyncApply", [
                    "op": result.markOp?.description ?? "", "marked": result.marked, "job": result.importJob?.description ?? "",
                    "remove": result.removeVariants.count, "removeCopies": result.removeCopies, "importNew": importNew, "showImportDialog": showDialog,
                ])
                self.close()
                self.onChanged?()
                if result.importJob != nil { self.imports.jobStartedElsewhere() }
                if !result.removeVariants.isEmpty {
                    // Review B1 major 4: the Remove from Catalog dialog's expansion (U20-7), read in submission
                    // order: the masters take every live copy with them, one op, one ⌘Z.
                    let expanded = await self.collections.removalTargets(result.removeVariants)
                    self.ledger?.record("folderSyncRemove", [
                        "count": expanded.variants.count, "copies": result.removeCopies + expanded.copies,
                        "targets": expanded.variants.prefix(64).map(\.description),
                    ])
                    if let refusal = self.collections.removeFromCatalog(expanded.variants) {
                        self.lastResult += " removeRefused"
                        self.ledger?.record("folderSyncRemoveRefused", ["reason": refusal])
                    }
                }
                if showDialog {
                    self.imports.presentSyncSheet(rootID: plan.rootID, folder: plan.folder, name: plan.folderName)
                }
            } catch {
                self.lastResult = "failed"
                self.phase = .failed(Self.message(for: error))
            }
        }
    }

    static func fields(_ plan: FolderSyncPlan) -> [String: any Sendable] {
        let summary = plan.summary
        return [
            "root": plan.rootID.description, "folder": plan.folder, "new": summary.newPhotos, "companions": summary.newCompanions,
            "exported": summary.exported, "missing": summary.missing, "changed": summary.changed, "restored": summary.restored,
            "other": summary.nonPhotos, "links": summary.symbolicLinks, "alreadyMissing": summary.alreadyMissing,
            "missingPhotos": plan.missingVariants.count, "missingCopies": plan.missingCopies.count, "unreadable": summary.unreadable,
            "unreadableExamples": summary.examples["unreadable"] ?? [],
            "newExamples": summary.examples["newPhotos"] ?? [], "exportedExamples": summary.examples["exported"] ?? [],
            "missingExamples": summary.examples["missing"] ?? [], "changedExamples": summary.examples["changed"] ?? [],
        ]
    }
}

struct SyncDialogView: View {
    @Bindable var sync: SyncDialogController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Synchronize Folder").font(.headline)
            switch sync.phase {
            case .idle, .scanning:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Comparing the folder with the catalog… Nothing is changed yet.")
                }
                .accessibilityIdentifier("sync.scanning")
            case .failed(let message):
                Text(message)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sync.error")
                    .accessibilityValue(message)
            case .ready, .applying:
                if let plan = sync.plan { details(plan) }
            }
            HStack {
                Spacer()
                Button("Cancel") { sync.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(sync.phase == .applying)
                    .accessibilityIdentifier("sync.cancel")
                Button("Synchronize") { sync.synchronize() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(sync.phase != .ready || !(sync.importNew || sync.markFiles || sync.removeMissing))
                    .accessibilityIdentifier("sync.start")
            }
        }
        .font(Theme.secondaryFont)
        .padding(20)
        .frame(width: 560)
    }

    @ViewBuilder
    private func details(_ plan: FolderSyncPlan) -> some View {
        let summary = plan.summary
        Text("“\(plan.folderName)”")
            .accessibilityIdentifier("sync.folder")
            .accessibilityValue(plan.folderName)
        Text(sync.countsText)
            .font(.caption.monospaced())
            .foregroundStyle(.tertiary)
            .accessibilityIdentifier("sync.counts")
            .accessibilityValue(sync.countsText)
        Toggle("Import \(summary.newPhotos) new \(summary.newPhotos == 1 ? "photo" : "photos")"
               + (summary.newCompanions > 0 ? " and attach \(summary.newCompanions) companion files" : ""), isOn: $sync.importNew)
            .disabled(summary.newPhotos + summary.newCompanions == 0)
            .accessibilityIdentifier("sync.importNew")
        Toggle("Show import dialog first", isOn: $sync.showImportDialog)
            .disabled(!sync.importNew)
            .padding(.leading, 18)
            .accessibilityIdentifier("sync.showImportDialog")
        if !sync.showImportDialog {
            Text("New files are added where they are, with the last import's duplicate, metadata and develop settings.")
                .foregroundStyle(.secondary)
                .padding(.leading, 18)
                .fixedSize(horizontal: false, vertical: true)
        }
        // Review B1 major 3: `missing` counts every file not on disk; those marked by an earlier
        // Synchronize need no new mark.
        Toggle("Mark \(summary.missing - summary.alreadyMissing) missing and \(summary.changed) changed files"
               + (summary.restored > 0 ? " (\(summary.restored) are back)" : ""), isOn: $sync.markFiles)
            .disabled(plan.markCount == 0)
            .accessibilityIdentifier("sync.markFiles")
        if summary.alreadyMissing > 0 {
            Text("\(summary.alreadyMissing) \(summary.alreadyMissing == 1 ? "file was" : "files were") already marked missing.")
                .foregroundStyle(.secondary)
                .padding(.leading, 18)
                .accessibilityIdentifier("sync.alreadyMissing")
                .accessibilityValue("\(summary.alreadyMissing)")
        }
        // Review B1 major 4: the missing photos' virtual copies are removed with them and named here.
        Toggle(FolderSyncLabels.removeMissing(photos: plan.missingVariants.count, copies: plan.missingCopies.count), isOn: $sync.removeMissing)
            .disabled(plan.missingVariants.isEmpty)
            .accessibilityIdentifier("sync.removeMissing")
        // Review B1 minor 19: files that could not be read are never taken as missing.
        if summary.unreadable > 0 {
            Text("\(summary.unreadable) \(summary.unreadable == 1 ? "file" : "files") could not be read: not marked missing and never removed.")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("sync.unreadable")
                .accessibilityValue("\(summary.unreadable)")
        }
        if summary.exported > 0 {
            Text("Exported by TruongRoom (\(summary.exported)): not imported as new photos.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("sync.exported")
                .accessibilityValue("\(summary.exported)")
        }
        // Batch B1-H (decision 3): companions of photos that were removed from the catalog are listed, not imported.
        if summary.removedPhotoCompanions > 0 {
            Text("Belongs to a removed photo (\(summary.removedPhotoCompanions)): not imported.")
                .accessibilityIdentifier("sync.removedPhotoCompanions")
        }
        if summary.nonPhotos + summary.symbolicLinks > 0 {
            Text("\(summary.nonPhotos) other files and \(summary.symbolicLinks) links are listed, not catalogued.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("sync.other")
        }
        Text("Edits, ratings, keywords and collections are never changed by synchronizing.")
            .foregroundStyle(.tertiary)
    }
}
