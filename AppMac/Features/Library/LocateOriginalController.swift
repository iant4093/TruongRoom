import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// S23c: relinking offline Lightroom originals and *Remove Imported Photos…* (S23 brief sections 7
/// and 10; ADR-050.3, ADR-050.4). Presentation only: the work runs in
/// ``LightroomRelinkCoordinator`` off the main actor.
///
/// - File ▸ *Lightroom Imports…* opens a sheet listing this catalog's Lightroom imports with their
///   offline folders. *Locate Folder…* on a Lightroom folder asks where it is on this Mac; every
///   offline photo of that folder is looked up by its path there and checked (name, pixel size,
///   capture time to the second, camera model where both sides have one; ``LightroomRelinkIdentity``). *Remove Imported Photos…* removes the import's photos from the catalog as one Library
///   undo step (files untouched; ADR-050.4).
/// - Photo ▸ *Locate Original…* (an offline Lightroom photo focused) asks for the folder that holds
///   that one file.
/// - The review lists what will happen before anything is written: relinked, added as a new
///   version of an existing photo (byte-identical, ADR-050.3), needing confirmation (another name,
///   pixel size, capture time or camera, or a capture time missing on either side: each shown with
///   both values, unticked), not found. Relink writes in windows of ≤32; the result lists the relink
///   report (how each binding was decided).
///
/// Status values the UI tests read: `lrRelink.status` = `idle | list | checking | review | relinking
/// | done | failed`, `lrRelink.plan` = `matches=…;nameDiffers=…;dimensionsDiffer=…;dimensionsUnknown=…;
/// captureTimeDiffers=…;captureTimeUnknown=…;cameraDiffers=…;notFound=…;unreadable=…;locationTaken=…;merge=…`,
/// `lrRelink.result` = `relinked=…;merged=…;skipped=…;changed=…;notApplied=…;automatic=…;confirmed=…`. Ledger records (UI-test launches only): `lightroomRelink` with `event`
/// planned, relinked, removeRequested (counts and IDs only, never names or paths).
@MainActor
@Observable
final class LocateOriginalController {
    enum Phase: Equatable {
        case idle
        case list
        case checking(Int, Int)
        case review
        case relinking(Int, Int)
        case done
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var roots: [LightroomOfflineRootSummary] = []
    private(set) var imports: [LightroomImportSummary] = []
    private(set) var plan: LightroomRelinkPlan?
    /// Batch B1-I: relinkable photos of the plan whose settings wait for their original (not applied by a relink; S23d).
    private(set) var settingsWaiting = 0
    private(set) var result: LightroomRelinkSummary?
    private(set) var notice: String?
    private(set) var catalogWritable = false
    /// Candidates needing confirmation that the user ticked (S23 brief section 10: "a mismatch asks"; none by default).
    var confirmed: Set<AssetID> = []

    @ObservationIgnored weak var window: NSWindow?
    /// Called after a relink with the assets now online and the variants re-created (grid, Develop).
    @ObservationIgnored var onRelinked: (([AssetID], [VariantID: VariantID]) -> Void)?
    /// *Remove Imported Photos…*: the Library's Remove from Catalog with this label (one undo step);
    /// returns a refusal reason or nil.
    @ObservationIgnored var removeFromCatalog: (([VariantID], String) -> String?)?
    @ObservationIgnored private let coordinator: LightroomRelinkCoordinator
    @ObservationIgnored private let importer: LightroomImportCoordinator
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored private var sheetWindow: NSWindow?
    @ObservationIgnored private var token = CancellationToken()

    init(coordinator: LightroomRelinkCoordinator, importer: LightroomImportCoordinator, ledger: FrameLedger?) {
        self.coordinator = coordinator
        self.importer = importer
        self.ledger = ledger
    }

    var isPresented: Bool { sheetWindow != nil }
    var isBusy: Bool {
        switch phase {
        case .checking, .relinking: true
        default: false
        }
    }

    var statusValue: String {
        switch phase {
        case .idle: "idle"
        case .list: "list"
        case .checking: "checking"
        case .review: "review"
        case .relinking: "relinking"
        case .done: "done"
        case .failed: "failed"
        }
    }

    var planValue: String {
        guard let plan else { return "" }
        var parts = LightroomRelinkCheck.allCases.map { "\($0.rawValue)=\(plan.count($0))" }
        parts.append("merge=\(plan.predictedMerges)")
        return parts.joined(separator: ";")
    }

    var resultValue: String {
        guard let result else { return "" }
        return "relinked=\(result.relinked);merged=\(result.merged);skipped=\(result.skipped);changed=\(result.changedSinceCheck);notApplied=\(result.notApplied)"
            + ";automatic=\(result.automatic);confirmed=\(result.confirmedByUser)"
    }

    func catalogDidChange(_ summary: CatalogSummary?) {
        catalogWritable = summary?.mode.isWritable == true && (summary?.schemaVersion.rawValue ?? 0) >= 14
        token.cancel()
        if sheetWindow != nil { closeSheet() }
        roots = []
        imports = []
        plan = nil
        result = nil
    }

    // MARK: File ▸ Lightroom Imports…

    var canShowImports: Bool { catalogWritable && sheetWindow == nil }

    func showImports() {
        guard canShowImports else { return }
        phase = .list
        presentSheet()
        reloadList()
    }

    func reloadList() {
        Task {
            self.roots = (try? await coordinator.offlineRoots()) ?? []
            self.imports = (try? await importer.recentImports(limit: 50)) ?? []
        }
    }

    /// *Locate Folder…* for one Lightroom root.
    func locateFolder(_ root: LightroomOfflineRootSummary) {
        guard let sheet = sheetWindow, !isBusy else { return }
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("lightroomRelink.folderPanel")
        panel.title = "Locate Folder"
        panel.message = "Choose the folder on this Mac that holds the photos of the Lightroom folder “\(root.lrName)”."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        UITestPanels.prepare(panel)
        panel.beginSheetModal(for: sheet) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let folder = panel.url, UITestPanels.accepts(folder) else { return }
                self.check { token, progress in
                    try await self.coordinator.planRoot(root.rootRowID, folder: folder, token: token, progress: progress)
                }
            }
        }
    }

    // MARK: Photo ▸ Locate Original…

    func canLocate(_ descriptor: VariantDescriptor?) -> Bool {
        catalogWritable && sheetWindow == nil && descriptor?.lightroomOffline != nil
    }

    func locateOriginal(_ descriptor: VariantDescriptor) {
        guard canLocate(descriptor), let window else { return }
        let asset = descriptor.assetID
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("lightroomRelink.originalPanel")
        panel.title = "Locate Original"
        panel.message = "Choose the folder that holds “\(descriptor.fileName)”. TruongRoom reads the file to check it is the same photo."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        UITestPanels.prepare(panel)
        phase = .checking(0, 1)
        presentSheet()
        panel.beginSheetModal(for: sheetWindow ?? window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard response == .OK, let folder = panel.url, UITestPanels.accepts(folder) else {
                    self.closeSheet()
                    return
                }
                self.check { token, _ in try await self.coordinator.planOriginal(asset, folder: folder, token: token) }
            }
        }
    }

    // MARK: Check and relink

    private func check(_ body: @escaping @MainActor (CancellationToken, @escaping @Sendable (LightroomRelinkProgress) -> Void) async throws -> LightroomRelinkPlan) {
        token.cancel()
        let token = CancellationToken()
        self.token = token
        plan = nil
        result = nil
        confirmed = []
        notice = nil
        phase = .checking(0, 0)
        Task { [self] in
            do {
                let plan = try await body(token) { progress in
                    Task { @MainActor [weak self] in
                        guard let self, case .checking = self.phase else { return }
                        self.phase = .checking(progress.checked, progress.total)
                    }
                }
                let waiting = await self.coordinator.settingsWaitingCount(in: plan)
                guard !token.isCancelled else { return }
                self.settingsWaiting = waiting
                self.plan = plan
                self.phase = .review
                self.ledger?.record("lightroomRelink", [
                    "event": "planned", "candidates": plan.candidates.count, "matches": plan.count(.matches), "merge": plan.predictedMerges,
                    "mismatch": plan.needingConfirmation.count, "notFound": plan.count(.notFound),
                ])
            } catch {
                guard !token.isCancelled else { return }
                self.phase = .failed(LightroomImportText.message(for: error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "relink check failed")))
            }
        }
    }

    /// The candidates the review lists as needing a tick.
    var mismatches: [LightroomRelinkCandidate] { plan?.needingConfirmation ?? [] }

    var relinkCount: Int {
        guard let plan else { return 0 }
        return plan.candidates.filter { LightroomRelinkCoordinator.isApplied($0, confirmed: confirmed) }.count
    }

    func toggle(_ asset: AssetID) {
        if confirmed.contains(asset) { confirmed.remove(asset) } else { confirmed.insert(asset) }
    }

    func relink() {
        guard let plan, phase == .review, relinkCount > 0 else { return }
        let token = CancellationToken()
        self.token = token
        phase = .relinking(0, relinkCount)
        let confirmed = self.confirmed
        Task { [self] in
            do {
                let summary = try await coordinator.apply(plan, confirmed: confirmed, token: token) { progress in
                    Task { @MainActor [weak self] in self?.phase = .relinking(progress.checked, progress.total) }
                }
                self.result = summary
                self.phase = .done
                self.ledger?.record("lightroomRelink", [
                    "event": "relinked", "relinked": summary.relinked, "merged": summary.merged, "skipped": summary.skipped,
                    "changed": summary.changedSinceCheck, "notApplied": summary.notApplied, "mergedVariants": summary.mergedVariants.count,
                    "automatic": summary.automatic, "confirmedByUser": summary.confirmedByUser,
                ])
                self.onRelinked?(summary.relinkedAssets, summary.mergedVariants)
                self.reloadList()
            } catch {
                self.phase = .failed(LightroomImportText.message(for: error as? PhotoError ?? PhotoError(.ioFailure, safeDiagnostic: "relink failed")))
                self.reloadList()
            }
        }
    }

    func cancelCheck() {
        token.cancel()
        phase = roots.isEmpty && imports.isEmpty ? .idle : .list
        plan = nil
        if phase == .idle { closeSheet() }
    }

    func backToList() {
        plan = nil
        result = nil
        phase = .list
        reloadList()
    }

    // MARK: Remove Imported Photos…

    /// Asks, then removes every live photo of the import from the catalog: one Remove from Catalog
    /// op (one Library undo step, ADR-048.1/050.4); the files are never touched.
    func removeImportedPhotos(_ summary: LightroomImportSummary, from presenting: NSWindow? = nil) {
        guard catalogWritable, let host = presenting ?? sheetWindow ?? window else { return }
        Task { [self] in
            let variants = (try? await coordinator.importLiveVariants(summary.importID)) ?? []
            guard !variants.isEmpty else {
                self.notice = "No photo of this import is in the catalog any more."
                return
            }
            let alert = NSAlert()
            alert.messageText = "Remove \(variants.count) imported photo\(variants.count == 1 ? "" : "s") from the catalog?"
            alert.informativeText = "This removes the photos imported from “\(summary.intent.catalogFileName)” from this TruongRoom catalog, with their "
                + "virtual copies. The files on disk and the Lightroom catalog are not touched. Edit ▸ Undo (⌘Z in the Library) brings them back."
            alert.addButton(withTitle: "Remove")
            alert.addButton(withTitle: "Cancel")
            alert.buttons.first?.setAccessibilityIdentifier("lrRemoveImported.confirm")
            alert.window.setAccessibilityIdentifier("lrRemoveImported.alert")
            alert.beginSheetModal(for: host) { [weak self] response in
                MainActor.assumeIsolated {
                    guard let self, response == .alertFirstButtonReturn else { return }
                    let label = LightroomRelinkLabels.removeImported(count: variants.count, catalogFileName: summary.intent.catalogFileName)
                    self.ledger?.record("lightroomRelink", ["event": "removeRequested", "import": summary.importID.description, "variants": variants.count])
                    if let refusal = self.removeFromCatalog?(variants, label) {
                        self.notice = refusal
                    } else {
                        self.notice = "Removing \(variants.count) photos… Undo with ⌘Z in the Library."
                    }
                    self.reloadList()
                }
            }
        }
    }

    // MARK: Sheet

    private func presentSheet() {
        guard sheetWindow == nil, let window else { return }
        let hosting = NSHostingController(rootView: LocateOriginalSheet(controller: self))
        let sheet = NSWindow(contentViewController: hosting)
        sheet.styleMask = [.titled, .resizable]
        sheet.title = "Lightroom Imports"
        sheet.setAccessibilityIdentifier("lightroomRelinkSheet")
        sheetWindow = sheet
        window.beginSheet(sheet) { _ in }
    }

    func closeSheet() {
        token.cancel()
        guard let sheet = sheetWindow else { return }
        window?.endSheet(sheet)
        sheetWindow = nil
        phase = .idle
        plan = nil
    }
}
