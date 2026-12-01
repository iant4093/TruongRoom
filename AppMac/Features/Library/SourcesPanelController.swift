import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The Library's left-panel sources and their commands (S19b; S19 brief section 4; document 33):
/// Catalog (All Photographs, Quick Collection, Previous Import), Folders and Collections, plus
/// `B`, Delete, the quick-collection shortcuts, the dialogs and the grid's drag onto a
/// collection. It owns no catalog logic: collection and membership commands go to
/// ``CollectionsController``, folder commands to ``FoldersController``, and the grid's source to
/// ``LibraryController``. Every command freezes its photos when the user issues it (WF-03).
///
/// The three removals are distinct commands and never confused (WF-04): Delete in a collection
/// removes photos from that collection; Delete elsewhere asks to Remove from Catalog ("Files stay
/// on disk"); nothing here deletes a file (no Delete from Disk in Beta 1, ADR-048).
@MainActor
@Observable
final class SourcesPanelController {
    static let includeSubfoldersKey = "TRLibraryIncludeSubfolders"
    /// The selected source (``LibrarySource/storedValue``) and the catalog it belongs to: window
    /// UI state, restored only for that catalog, never stored in the catalog's recipes or lists.
    static let sourceKey = "TRLibrarySource"
    static let sourceCatalogKey = "TRLibrarySourceCatalog"

    let collections: CollectionsController
    let folders: FoldersController
    @ObservationIgnored let library: LibraryController
    @ObservationIgnored private let workspaces: WorkspaceController
    @ObservationIgnored private weak var develop: DevelopController?
    @ObservationIgnored private let preferences: any PreferenceStore
    @ObservationIgnored let ledger: FrameLedger?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private(set) var sheetWindow: NSWindow?
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    /// The user chose a source since the catalog opened (a late restore must not override it).
    @ObservationIgnored private var choseSinceOpen = false

    /// Library ▸ Include Photos from Subfolders (a UI preference; on by default).
    private(set) var includeSubfolders = true
    /// Collection sets and folders the user collapsed (everything else is open).
    private(set) var collapsedSets: Set<CollectionID> = []
    private(set) var collapsedFolders: Set<String> = []
    /// Locate Missing Folder: the plan waiting for the user's confirmation.
    private(set) var relocationPlan: RelocationPlan?
    /// S19d: Synchronize Folder… (the composition root attaches the dialog).
    @ObservationIgnored var onSynchronizeFolder: ((SourceRootID, String) -> Void)?

    /// S19d: Synchronize Folder… of one folder (the Folders context menu).
    func synchronizeFolder(root: SourceRootID, path: String) {
        guard let onSynchronizeFolder else { return NSSound.beep() }
        onSynchronizeFolder(root, path)
    }

    /// S19d: Library ▸ Synchronize Folder… of the selected folder source.
    var selectedFolder: (root: SourceRootID, path: String)? {
        if case .folder(let root, let path, _) = library.source { return (root, path) }
        return nil
    }

    init(
        collections: CollectionsController, folders: FoldersController, library: LibraryController, workspaces: WorkspaceController,
        develop: DevelopController?, preferences: any PreferenceStore, ledger: FrameLedger?
    ) {
        self.collections = collections
        self.folders = folders
        self.library = library
        self.workspaces = workspaces
        self.develop = develop
        self.preferences = preferences
        self.ledger = ledger
        if preferences.object(forKey: Self.includeSubfoldersKey) != nil {
            includeSubfolders = preferences.bool(forKey: Self.includeSubfoldersKey)
        }
        collections.onNothingToChange = { NSSound.beep() }
        if let ledger {
            collections.onEvent = { event in Self.record(event, in: ledger) }
            folders.onEvent = { event in Self.record(event, in: ledger) }
        }
    }

    // MARK: Ledger (uitest launches only)

    /// Library op events for the independent verifier (opaque IDs, labels and counts; a
    /// collection name is what the user typed, never a path).
    static func record(_ event: CollectionsController.Event, in ledger: FrameLedger) {
        switch event {
        case let .submitted(kind, label, targets):
            ledger.record("libraryOpSubmitted", ["opKind": kind, "label": label, "count": targets])
        case let .queued(commands, op, kind, source, targets):
            ledger.record("libraryOpQueued", ["commands": commands.map(\.description), "command": commands.first?.description ?? "",
                                              "op": op.description, "opKind": kind, "sourceOp": source?.description ?? "", "count": targets])
        case let .acknowledged(op, kind, sequences, counts, outcome, latency):
            ledger.record("libraryOpAcknowledged", ["op": op.description, "opKind": kind, "sequences": sequences, "counts": counts,
                                                    "outcome": outcome ?? "", "latencyMs": latency * 1000])
        case let .failed(op, kind, code, diagnostic, chunks):
            ledger.record("libraryOpFailed", ["op": op?.description ?? "", "opKind": kind, "code": code.rawValue, "diagnostic": diagnostic,
                                              "acknowledgedChunks": chunks])
        case let .refused(kind, reason):
            ledger.record("libraryOpRefused", ["opKind": kind, "reason": reason])
        case .nothingToChange(let kind):
            ledger.record("libraryOpNothing", ["opKind": kind])
        }
    }

    /// Folder command events (no folder name or path: the journal row in the catalog has them).
    static func record(_ event: FoldersController.Event, in ledger: FrameLedger) {
        switch event {
        case let .began(op, kind, sequence):
            ledger.record("folderOpBegan", ["folderOp": op.description, "opKind": kind, "sequence": sequence])
        case let .diskDone(op, kind):
            ledger.record("folderOpDiskDone", ["folderOp": op.description, "opKind": kind])
        case let .finished(op, kind, state, sequence, rewritten, reconciled):
            ledger.record("folderOpFinished", ["folderOp": op.description, "opKind": kind, "state": state, "sequence": sequence,
                                               "rewritten": rewritten, "reconciled": reconciled])
        case let .refused(kind, reason):
            ledger.record("folderOpRefused", ["opKind": kind, "reason": reason])
        case let .failed(op, kind, code, diagnostic):
            ledger.record("folderOpFailed", ["folderOp": op?.description ?? "", "opKind": kind, "code": code.rawValue, "diagnostic": diagnostic])
        case let .relocated(root, sequence, rewritten, newRoot):
            ledger.record("folderRelocated", ["root": root.description, "sequence": sequence, "rewritten": rewritten, "newRoot": newRoot])
        }
    }

    // MARK: Catalog lifecycle and refreshes

    func catalogDidChange() {
        collapsedSets = []
        collapsedFolders = []
        relocationPlan = nil
        restoreTask?.cancel()
        restoreTask = nil
        choseSinceOpen = false
        dismissSheet()
    }

    /// After the collections and folders controllers got the new catalog: shows the source that
    /// was selected when this catalog was last open, once the panels can confirm it still exists;
    /// otherwise All Photographs stays.
    func restoreSelectedSource(for summary: CatalogSummary?) {
        restoreTask?.cancel()
        guard let summary else { return }
        let stored = preferences.string(forKey: Self.sourceKey)
        let storedCatalog = preferences.string(forKey: Self.sourceCatalogKey)
        restoreTask = Task { [weak self] in
            guard let self else { return }
            // The panels' first reads (bounded: a catalog that cannot be read keeps All Photographs).
            let deadline = ContinuousClock.now + .seconds(30)
            while !Task.isCancelled, ContinuousClock.now < deadline, self.collections.isAvailable, !(self.collections.isLoaded && self.folders.isLoaded) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, !self.choseSinceOpen, self.library.catalogSummary?.catalogID == summary.catalogID else { return }
            let source = Self.restoredSource(
                stored: stored, storedCatalog: storedCatalog, catalog: summary.catalogID, organizationAvailable: self.collections.isAvailable,
                collections: self.collections.snapshot, folders: self.folders.snapshot, includeSubfolders: self.includeSubfolders
            )
            self.ledger?.record("librarySourceRestored", ["source": Self.ledgerValue(source), "stored": stored.map { _ in true } ?? false])
            if source != self.library.source { self.applySource(source) }
        }
    }

    /// The source to show when a catalog opens (pure; the integration tests check it): the stored
    /// one when it was stored for this catalog and still exists, else All Photographs. A folder
    /// follows the current Include Photos from Subfolders setting.
    static func restoredSource(
        stored: String?, storedCatalog: String?, catalog: CatalogID, organizationAvailable: Bool, collections: CollectionsSnapshot,
        folders: FoldersSnapshot, includeSubfolders: Bool
    ) -> LibrarySource {
        guard let stored, storedCatalog == catalog.description, let source = LibrarySource(storedValue: stored) else { return .allPhotographs }
        switch source {
        case .allPhotographs, .previousImport:
            return source
        case .quickCollection:
            return organizationAvailable ? source : .allPhotographs
        case .collection(let id):
            return organizationAvailable && collections.collection(id) != nil ? source : .allPhotographs
        case .folder(let root, let path, _):
            guard organizationAvailable, folders.root(root)?.tree.node(at: path) != nil else { return .allPhotographs }
            return .folder(root: root, path: path, includeSubfolders: includeSubfolders)
        }
    }

    /// Keeps the shown source for this catalog (UI state only).
    private func persistSource(_ source: LibrarySource) {
        guard let catalog = library.catalogSummary?.catalogID else { return }
        preferences.set(source.storedValue, forKey: Self.sourceKey)
        preferences.set(catalog.description, forKey: Self.sourceCatalogKey)
    }

    /// Collection membership or definitions changed: counts and marks refresh; the grid asks
    /// again when its source is one of them (or stopped existing).
    func collectionsChanged(_ ids: Set<CollectionID>) {
        library.metadataChanged([])
        switch library.source {
        case .quickCollection:
            library.sourceContentChanged()
        case .collection(let id):
            if collections.snapshot.collection(id) == nil {
                // The shown collection was deleted (or its creation undone): back to All Photographs.
                select(.allPhotographs)
            } else if ids.contains(id) || collections.snapshot.collection(id)?.kind == .set {
                // A set shows what is inside it: any collection change may change its photos
                // (a collection moved in or out, created, deleted, or its membership).
                applySource(.collection(id))
                library.sourceContentChanged()
            }
        case .allPhotographs, .previousImport, .folder:
            break
        }
    }

    /// Photos were removed from the catalog or restored.
    func catalogContentChanged() {
        // S20c: a removal (or its undo) changes masters' variant counts and stack badges of photos
        // that stay, so cached descriptors are read again with the source.
        library.variantsChanged()
        folders.refresh()
    }

    /// Catalogued paths changed (a folder command or Locate Missing Folder).
    func locationsChanged() {
        if case .folder(let root, let path, _) = library.source, folders.snapshot.root(root)?.tree.node(at: path) == nil {
            // The shown folder has another path now: show the root instead of a stale prefix.
            select(.folder(root: root, path: "", includeSubfolders: includeSubfolders))
        }
        library.locationsChanged()
        // Develop reads its source again from the new location.
        if let develop, let active = develop.activeVariant {
            develop.activeVariantChanged(nil)
            develop.activeVariantChanged(active)
        }
    }

    // MARK: Sources

    /// Shows a source in the grid (and switches to the Library when another workspace is active).
    func select(_ source: LibrarySource) {
        if workspaces.active != .library { workspaces.activate(.library, source: .menuCommand) }
        choseSinceOpen = true
        applySource(source)
        persistSource(source)
        ledger?.record("librarySource", ["source": Self.ledgerValue(source)])
    }

    private func applySource(_ source: LibrarySource) {
        switch source {
        case .allPhotographs:
            library.setSource(source)
        case .quickCollection:
            library.setSource(source, emptyText: "The quick collection is empty. Press B to add the selected photos.")
        case .previousImport:
            library.setSource(source, emptyText: "No photos were imported yet.")
        case .collection(let id):
            guard let record = collections.snapshot.collection(id) else { return }
            if record.kind == .set {
                // A set shows the photos of every collection and smart collection inside it; a
                // smart collection inside may follow flags, ratings, labels or edits.
                let inside = collections.snapshot.subtree(of: id).dropFirst().compactMap { collections.snapshot.collection($0) }
                library.setSource(
                    source, name: record.name, dependsOnHeadState: inside.contains { $0.rule?.dependsOnHeadState ?? false },
                    emptyText: inside.contains { $0.kind != .set }
                        ? "The collections in “\(record.name)” hold no photos."
                        : "“\(record.name)” holds no collections yet. Right-click it to create one inside.",
                    notice: Self.partlyShownNotice(collections.snapshot, set: id, name: record.name)
                )
                return
            }
            switch record.ruleState {
            case .none:
                library.setSource(source, name: record.name, emptyText: "“\(record.name)” has no photos. Drag photos onto it, or make it the target collection and press B.")
            case .readable:
                library.setSource(source, name: record.name, dependsOnHeadState: record.rule?.dependsOnHeadState ?? false,
                                  emptyText: "No photo matches the rule of “\(record.name)”.")
            case .needsNewerBuild:
                library.setSource(source, name: record.name,
                                  emptyText: "“\(record.name)” needs a newer TruongRoom: its rule uses something this version does not know. It is not shown partly.")
            case .damaged:
                library.setSource(source, name: record.name,
                                  emptyText: "The rule of “\(record.name)” cannot be read, so no photos are shown. Edit the smart collection to set a new rule.")
            }
        case .folder(let root, let path, _):
            let name = path.isEmpty ? (folders.snapshot.root(root)?.displayName ?? "This folder") : FolderPaths.lastComponent(of: path)
            library.setSource(source, name: name, emptyText: "“\(name)” holds no catalogued photos.")
        }
    }

    /// ADR-115 area review finding 10b: what the grid footer says when a smart collection inside
    /// the set cannot be evaluated (it adds nothing to the set; never silently).
    static func partlyShownNotice(_ snapshot: CollectionsSnapshot, set id: CollectionID, name: String) -> String? {
        switch snapshot.unreadableSmart(inside: id) {
        case .needsNewerBuild?:
            "“\(name)” is partly shown: a smart collection inside it needs a newer TruongRoom, so its photos are left out."
        case .damaged?:
            "“\(name)” is partly shown: the rule of a smart collection inside it cannot be read, so its photos are left out."
        default:
            nil
        }
    }

    /// The source without an ID a path could be read from (ledger records never hold paths).
    static func ledgerValue(_ source: LibrarySource) -> String {
        switch source {
        case .folder(let root, let path, let includeSubfolders):
            "folder:\(root):\(includeSubfolders ? "recursive" : "direct"):depth\(FolderPaths.depth(path))"
        default:
            source.storedValue
        }
    }

    func isSelected(_ source: LibrarySource) -> Bool {
        switch (source, library.source) {
        case (.folder(let rootA, let pathA, _), .folder(let rootB, let pathB, _)):
            rootA == rootB && pathA.utf8.elementsEqual(pathB.utf8)
        default:
            source == library.source
        }
    }

    func setIncludeSubfolders(_ include: Bool) {
        guard include != includeSubfolders else { return }
        includeSubfolders = include
        preferences.set(include, forKey: Self.includeSubfoldersKey)
        if case .folder(let root, let path, _) = library.source {
            applySource(.folder(root: root, path: path, includeSubfolders: include))
            persistSource(library.source)
        }
    }

    func toggleCollapsed(set id: CollectionID) {
        if collapsedSets.contains(id) { collapsedSets.remove(id) } else { collapsedSets.insert(id) }
    }

    func toggleCollapsed(folder id: String) {
        if collapsedFolders.contains(id) { collapsedFolders.remove(id) } else { collapsedFolders.insert(id) }
    }

    /// The grid mark of a photo in the target collection.
    func collectionMark(_ id: VariantID) -> String? {
        guard collections.targetMembers.contains(id) else { return nil }
        return collections.snapshot.targetID == nil ? "in Quick Collection" : "in target collection"
    }

    // MARK: Frozen targets

    /// The photos a command acts on: the Library selection in displayed order, or Develop's active
    /// photo only (the ADR-041 item 2 analogue).
    func frozenTargets() -> [VariantID] {
        switch workspaces.active {
        case .library: library.selectionSnapshot().variantIDs
        case .develop: develop?.activeVariant.map { [$0] } ?? []
        case .export: []
        }
    }

    private func report(_ refusal: String?, done: String) {
        if let refusal {
            library.showFeedback(refusal)
            NSSound.beep()
        } else {
            library.showFeedback(done)
        }
    }

    /// ADR-115 area review finding 21: a refusal at once; the done text only when the op's last
    /// chunk was acknowledged (`onSaved`), never while it is merely queued. A failure says so in
    /// the collections notice instead.
    private func reportWhenSaved(_ refusal: String?) {
        guard let refusal else { return }
        library.showFeedback(refusal)
        NSSound.beep()
    }

    // MARK: Keys and menu commands

    /// `B`: toggles the frozen photos in the target collection.
    @discardableResult
    func toggleTarget(source: String) -> Bool {
        let targets = frozenTargets()
        ledger?.record("organizationCommand", ["command": "toggleTarget", "source": source, "count": targets.count,
                                               "targets": targets.prefix(64).map(\.description), "workspace": workspaces.active.rawValue])
        guard !targets.isEmpty else {
            NSSound.beep()
            return false
        }
        let refusal = collections.toggleTarget(targets)
        report(refusal, done: "\(collections.snapshot.targetName): \(MetadataLabels.photos(targets.count).lowercased())")
        return refusal == nil
    }

    /// Delete in the Library grid: removes from the shown collection, or asks to Remove from
    /// Catalog for any other source.
    func deleteKey() {
        guard workspaces.active == .library else { return NSSound.beep() }
        let targets = library.selectionSnapshot().variantIDs
        guard !targets.isEmpty else { return NSSound.beep() }
        switch library.source {
        case .quickCollection:
            removeFromCollection(targets, collection: nil)
        case .collection(let id):
            guard let record = collections.snapshot.collection(id) else { return NSSound.beep() }
            if record.kind == .smart {
                // A smart collection's photos follow its rule; nothing can be removed by hand.
                library.showFeedback("Photos cannot be removed from a smart collection. Change its rule, or use Library ▸ Remove from Catalog…")
                NSSound.beep()
            } else if record.kind == .set {
                // A set shows several collections at once: which one to remove from is not known.
                library.showFeedback("Photos cannot be removed from a collection set. Open the collection that holds them, or use Library ▸ Remove from Catalog…")
                NSSound.beep()
            } else {
                removeFromCollection(targets, collection: id)
            }
        case .allPhotographs, .previousImport, .folder:
            confirmRemoveFromCatalog(targets)
        }
    }

    private func removeFromCollection(_ targets: [VariantID], collection: CollectionID?) {
        ledger?.record("organizationCommand", ["command": "removeFromCollection", "count": targets.count,
                                               "targets": targets.prefix(64).map(\.description)])
        let name = collection.flatMap { collections.snapshot.collection($0)?.name } ?? CollectionName.quickCollection
        let done = "Removed \(MetadataLabels.photos(targets.count).lowercased()) from \(name). The photos stay in the catalog."
        reportWhenSaved(collections.remove(targets, from: collection) { [weak self] in self?.library.showFeedback(done) })
    }

    /// Library ▸ Remove from Catalog…: always the catalog removal, whatever the source.
    func removeSelectionFromCatalog() {
        let targets = frozenTargets()
        guard !targets.isEmpty else { return NSSound.beep() }
        confirmRemoveFromCatalog(targets)
    }

    /// "Remove N photos from the catalog? Files stay on disk." S20c (U20-7): masters among the
    /// photos take their live virtual copies with them, named in the one dialog ("Remove
    /// IMG_0042.CR3 and its 2 virtual copies from the catalog?") and removed by the same op.
    func confirmRemoveFromCatalog(_ selected: [VariantID]) {
        guard let window, window.attachedSheet == nil else { return NSSound.beep() }
        if let reason = collections.blockedReason {
            library.showFeedback(reason)
            return NSSound.beep()
        }
        Task { @MainActor in
            let expanded = await collections.removalTargets(selected)
            guard window.attachedSheet == nil else { return NSSound.beep() }
            self.presentRemoveFromCatalog(expanded.variants, photos: expanded.variants.count - expanded.copies, copies: expanded.copies,
                                          fileName: expanded.fileName, window: window)
        }
    }

    private func presentRemoveFromCatalog(_ targets: [VariantID], photos: Int, copies: Int, fileName: String?, window: NSWindow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = VirtualCopyLabels.removalQuestion(fileName: fileName, photos: photos, copies: copies)
        alert.informativeText = "Files stay on disk. The photos leave every folder view and collection in TruongRoom, with their edits kept; Edit ▸ Undo brings them back."
        alert.addButton(withTitle: "Remove from Catalog").setAccessibilityIdentifier("removeFromCatalog.confirm")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("removeFromCatalog.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("removeFromCatalog.alert")
        ledger?.record("removeFromCatalogDialog", ["count": targets.count, "copies": copies, "targets": targets.prefix(64).map(\.description)])
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.ledger?.record("removeFromCatalogResponse", ["confirmed": response == .alertFirstButtonReturn, "count": targets.count])
                guard response == .alertFirstButtonReturn else { return }
                let done = "Removed \(MetadataLabels.photos(targets.count).lowercased()) from the catalog. Files stay on disk."
                self.reportWhenSaved(self.collections.removeFromCatalog(targets) { [weak self] in self?.library.showFeedback(done) })
            }
        }
    }

    /// ⌘B.
    func showQuickCollection() {
        select(.quickCollection)
    }

    /// ⌘⇧B.
    func clearQuickCollection() {
        guard collections.snapshot.quickCount > 0 else {
            library.showFeedback("The quick collection is already empty.")
            return NSSound.beep()
        }
        let count = collections.snapshot.quickCount
        report(collections.clearQuickCollection(), done: "Cleared the quick collection (\(MetadataLabels.photos(count).lowercased())).")
    }

    func setTarget(_ id: CollectionID?) {
        let name = id.flatMap { collections.snapshot.collection($0)?.name } ?? CollectionName.quickCollection
        report(collections.setTarget(id), done: "Target collection: \(name). Press B to add photos.")
    }

    func add(_ targets: [VariantID], to collection: CollectionID?) {
        guard !targets.isEmpty else { return NSSound.beep() }
        ledger?.record("organizationCommand", ["command": "add", "count": targets.count, "targets": targets.prefix(64).map(\.description)])
        let name = collection.flatMap { collections.snapshot.collection($0)?.name } ?? CollectionName.quickCollection
        let done = "Added \(MetadataLabels.photos(targets.count).lowercased()) to \(name)."
        reportWhenSaved(collections.add(targets, to: collection) { [weak self] in self?.library.showFeedback(done) })
    }

    /// A drag from the grid was dropped on a collection row. False when no photo drag is under way.
    func dropDraggedPhotos(on collection: CollectionID?) -> Bool {
        guard let targets = library.draggedVariants, !targets.isEmpty else { return false }
        if let collection, collections.snapshot.collection(collection)?.kind != .manual { return false }
        ledger?.record("organizationCommand", ["command": "drop", "count": targets.count])
        add(targets, to: collection)
        return true
    }

    func moveCollection(_ id: CollectionID, under parent: CollectionID?) {
        let name = collections.snapshot.collection(id)?.name ?? "the collection"
        report(collections.move(id, under: parent), done: "Moved “\(name)”.")
    }

    func delete(_ id: CollectionID) {
        guard let window, window.attachedSheet == nil, let record = collections.snapshot.collection(id) else { return NSSound.beep() }
        let inside = collections.snapshot.subtree(of: id).count - 1
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete the \(record.kind.displayName.lowercased()) “\(record.name)”?"
        alert.informativeText = (inside > 0 ? "The \(inside) collection\(inside == 1 ? "" : "s") inside it \(inside == 1 ? "is" : "are") deleted too. " : "")
            + "No photo is removed from the catalog or from disk. Edit ▸ Undo brings it back."
        alert.addButton(withTitle: "Delete").setAccessibilityIdentifier("deleteCollection.confirm")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("deleteCollection.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("deleteCollection.alert")
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .alertFirstButtonReturn else { return }
                self.report(self.collections.delete(id), done: "Deleted “\(record.name)”.")
            }
        }
    }

    // MARK: Sheets

    @discardableResult
    func present<Content: View>(_ view: Content, title: String, identifier: String) -> Bool {
        guard let window, window.attachedSheet == nil else {
            NSSound.beep()
            return false
        }
        let hosting = NSHostingController(rootView: view)
        let sheet = NSWindow(contentViewController: hosting)
        sheet.styleMask = [.titled]
        sheet.title = title
        sheet.setAccessibilityIdentifier(identifier)
        sheetWindow = sheet
        window.beginSheet(sheet) { _ in }
        return true
    }

    func dismissSheet() {
        guard let sheet = sheetWindow else { return }
        window?.endSheet(sheet)
        sheetWindow = nil
    }

    /// Create Collection… (⌘N in Library), Create Smart Collection…, Create Collection Set….
    func presentCreate(_ kind: CollectionKind, parent: CollectionID? = nil) {
        if let reason = collections.blockedReason {
            library.showFeedback(reason)
            return NSSound.beep()
        }
        switch kind {
        case .smart:
            present(SmartCollectionSheet(sources: self, editing: nil, parent: parent), title: "Create Smart Collection", identifier: "smartCollectionSheet")
        case .manual, .set:
            let selection = workspaces.active == .library ? library.selectionSnapshot().variantIDs : []
            present(CollectionNameSheet(sources: self, mode: .create(kind, parent: parent, selection: selection)),
                    title: kind == .set ? "Create Collection Set" : "Create Collection", identifier: "collectionSheet")
        case .quick:
            NSSound.beep()
        }
    }

    func presentRename(_ id: CollectionID) {
        guard let record = collections.snapshot.collection(id) else { return NSSound.beep() }
        present(CollectionNameSheet(sources: self, mode: .rename(record)), title: "Rename \(record.kind.displayName)", identifier: "collectionSheet")
    }

    func presentEditSmart(_ id: CollectionID) {
        guard let record = collections.snapshot.collection(id), record.kind == .smart else { return NSSound.beep() }
        present(SmartCollectionSheet(sources: self, editing: record, parent: record.parentID), title: "Edit Smart Collection", identifier: "smartCollectionSheet")
    }

    /// Save Quick Collection….
    func presentSaveQuickCollection() {
        guard collections.snapshot.quickCount > 0 else {
            library.showFeedback("The quick collection is empty.")
            return NSSound.beep()
        }
        present(CollectionNameSheet(sources: self, mode: .saveQuick(count: collections.snapshot.quickCount)), title: "Save Quick Collection",
                identifier: "collectionSheet")
    }

    // MARK: Folders

    func presentFolderRename(root: SourceRootID, path: String) {
        present(FolderNameSheet(sources: self, mode: .rename(root: root, path: path)), title: "Rename Folder", identifier: "folderSheet")
    }

    func presentNewSubfolder(root: SourceRootID, parent: String) {
        present(FolderNameSheet(sources: self, mode: .newSubfolder(root: root, parent: parent)), title: "New Subfolder", identifier: "folderSheet")
    }

    func presentFolderMove(root: SourceRootID, path: String) {
        guard let tree = folders.snapshot.root(root)?.tree else { return NSSound.beep() }
        present(FolderMoveSheet(sources: self, root: root, path: path, tree: tree), title: "Move Folder", identifier: "folderMoveSheet")
    }

    /// Runs a folder command and reports it. Returns the refusal text for the sheet to show, or
    /// nil when the sheet may close. A root the app can only read first asks the user to choose it.
    func runFolderCommand(_ command: @escaping @MainActor () async -> FolderCommandOutcome, root: SourceRootID) async -> String? {
        switch await command() {
        case .completed:
            library.showFeedback("Folder changed on disk and in the catalog.")
            return nil
        case .refused(.needsWriteAccess):
            guard await askForWriteAccess(root: root) else {
                return FolderOperationRefusal.needsWriteAccess.message
            }
            return await runFolderCommand(command, root: root)
        case .refused(let refusal):
            return refusal.message
        case .failed(let message):
            return message
        }
    }

    /// "TruongRoom can only read this folder": the user chooses the root folder in a panel, which
    /// grants changes inside it for this session. Returns true when the right folder was chosen.
    private func askForWriteAccess(root: SourceRootID) async -> Bool {
        guard let name = folders.snapshot.root(root)?.displayName else { return false }
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("folders.grantPanel")
        panel.title = "Allow Changes in “\(name)”"
        panel.message = "TruongRoom can only read “\(name)”. Choose that folder to allow renaming and creating folders inside it."
        panel.prompt = "Allow"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        UITestPanels.prepare(panel, start: await folders.folderURL(root: root, path: ""))
        let response: NSApplication.ModalResponse
        if let host = sheetWindow ?? window {
            response = await panel.beginSheetModal(for: host)
        } else {
            response = panel.runModal()
        }
        guard response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return false }
        let granted = await folders.grantWriteAccess(root: root, chosen: url)
        ledger?.record("folderWriteGrant", ["granted": granted])
        if !granted { library.showFeedback("That is not the folder “\(name)”. Nothing was changed.") }
        return granted
    }

    func showInFinder(root: SourceRootID, path: String) {
        Task {
            guard let url = await folders.folderURL(root: root, path: path) else {
                library.showFeedback("The folder is not available.")
                return NSSound.beep()
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// Folder ▸ Remove from Catalog…: every photo of the folder (and of its subfolders).
    func removeFolderFromCatalog(root: SourceRootID, path: String) {
        Task {
            let request = LibraryQueryRequest(source: .folder(root: root, path: path, includeSubfolders: true))
            let ids = await library.variantIDs(for: request)
            guard !ids.isEmpty else {
                library.showFeedback("That folder holds no catalogued photos.")
                return NSSound.beep()
            }
            confirmRemoveFromCatalog(ids)
        }
    }

    /// Locate Missing Folder…: the user chooses where the folder is now; every catalogued file is
    /// checked there by size and SHA-256 before anything changes, and the result is confirmed.
    func locateMissingFolder(root: SourceRootID, path: String) {
        guard let window, window.attachedSheet == nil else { return NSSound.beep() }
        let name = path.isEmpty ? (folders.snapshot.root(root)?.displayName ?? "the folder") : FolderPaths.lastComponent(of: path)
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("folders.locatePanel")
        panel.title = "Locate “\(name)”"
        panel.message = "Choose the folder that holds the photos of “\(name)” now."
        panel.prompt = "Check"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        UITestPanels.prepare(panel)
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = panel.url, UITestPanels.accepts(url) else { return }
                // Lease 12 (S19b test08, 2026-10-24): the open panel is still attached while its completion runs, so
                // presenting the plan sheet here was refused (beep) and the plan ran with no sheet to confirm it. Wait
                // for the panel to leave (as DecoderUpgradeController does), and plan only when the sheet is up.
                Task {
                    for _ in 0..<40 where window.attachedSheet != nil {
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                    guard self.present(RelocationSheet(sources: self), title: "Locate Missing Folder", identifier: "relocationSheet") else {
                        self.ledger?.record("relocationSheetRefused", ["root": root.description, "attachedSheet": window.attachedSheet != nil])
                        return
                    }
                    switch await self.folders.planRelocation(root: root, folder: path, chosen: url) {
                    case .ok(let plan):
                        self.relocationPlan = plan
                    case .refused(let reason):
                        self.dismissSheet()
                        self.library.showFeedback(reason)
                        self.folders.showNotice(reason)
                    }
                }
            }
        }
    }

    func confirmRelocation() {
        guard let plan = relocationPlan else { return }
        Task {
            let outcome = await folders.applyRelocation(plan)
            relocationPlan = nil
            dismissSheet()
            if case .completed = outcome {
                library.showFeedback("Located \(plan.matched) of \(plan.total) photos. The catalog was updated; no file was changed.")
            }
        }
    }

    func cancelRelocation() {
        folders.cancelRelocation()
        relocationPlan = nil
        dismissSheet()
    }
}
