import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// S04b: Photo ▸ Develop Settings ▸ "Update to Current Apple RAW Decoder…" (documents 02/15; D4-2,
/// WF-05). In Develop it is the active photo's command (``DevelopController/upgradeDecoder(source:)``).
/// In the Library it freezes the selection (WF-03), asks the render coordinator which photos are
/// pinned to a decoder that is not their file's current default (availability-checked and
/// inspected with their pin), confirms with the count and the "the look may change" note, and
/// submits **one** S05a batch (`decoder.upgrade`, scope `selection`): one history step per photo,
/// Library ⌘Z undoes the whole update. It never touches the catalog itself and never re-renders a
/// photo with another decoder without this command.
@MainActor
final class DecoderUpgradeController {
    /// The plan inspects each photo (a provider call per file): a bounded selection.
    static let maximumTargets = 2_000

    private let edits: DurableEditController
    private let library: LibraryController
    private let workspaces: WorkspaceController
    private weak var develop: DevelopController?
    private let ledger: FrameLedger?
    private(set) var planning = false

    init(edits: DurableEditController, library: LibraryController, workspaces: WorkspaceController, develop: DevelopController?,
         ledger: FrameLedger?) {
        self.edits = edits
        self.library = library
        self.workspaces = workspaces
        self.develop = develop
        self.ledger = ledger
    }

    /// Why the menu item is disabled in this workspace, or nil.
    func disabledReason(in workspace: Workspace) -> String? {
        switch workspace {
        case .develop:
            return develop?.decoderUpgradeDisabledReason
        case .library:
            if planning { return "Checking the selected photos' RAW decoders…" }
            if let reason = edits.decoderUpgradeBlockedReason { return reason }
            let count = library.selectionSnapshot().variantIDs.count
            if count == 0 { return "Select photos first" }
            if count > Self.maximumTargets { return "Select at most \(Self.maximumTargets) photos" }
            return nil
        case .export:
            return "Not available in Export"
        }
    }

    func run(window: NSWindow?) {
        switch workspaces.active {
        case .develop:
            develop?.upgradeDecoder(source: "menu")
        case .library:
            Task { await self.upgradeSelection(window: window) }
        case .export:
            NSSound.beep()
        }
    }

    private func upgradeSelection(window: NSWindow?) async {
        guard disabledReason(in: .library) == nil, let develop else { return NSSound.beep() }
        let frozen = library.selectionSnapshot().variantIDs
        planning = true
        library.showFeedback("Checking the RAW decoders of \(MetadataLabels.photos(frozen.count).lowercased())…")
        ledger?.record("decoderUpgradePlan", ["targets": frozen.map(\.description), "count": frozen.count])
        let candidates = await develop.decoderUpgradeCandidates(for: frozen)
        planning = false
        let ordered = frozen.compactMap { id in candidates[id].map { (id, $0) } }
        let unavailable = ordered.filter { $0.1.pinnedUnavailable }.count
        ledger?.record("decoderUpgradePlanned", [
            "count": frozen.count, "candidates": ordered.count, "unavailable": unavailable,
            "items": ordered.map { "\($0.0.description):\($0.1.pinnedVersion)>\($0.1.targetVersion)" },
        ])
        guard !ordered.isEmpty else {
            library.showFeedback("No selected photo needs a RAW decoder update")
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Update \(MetadataLabels.photos(ordered.count).lowercased()) to the current Apple RAW decoder?"
        var details = ordered.count == frozen.count ? "" : "\(frozen.count - ordered.count) of the selected photos already use their current decoder and are left as they are. "
        if unavailable > 0 {
            details += unavailable == 1
                ? "1 photo was edited with a decoder this macOS no longer offers and is not rendered until it is updated. "
                : "\(unavailable) photos were edited with a decoder this macOS no longer offers and are not rendered until they are updated. "
        }
        details += "Updating re-renders each photo with its file's current decoder: colors, detail and noise may look different. "
            + "Each photo gets one history step; Edit ▸ Undo in the Library reverts the whole update."
        alert.informativeText = details
        alert.addButton(withTitle: "Update").setAccessibilityIdentifier("library.decoderUpgrade.confirm")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.setAccessibilityIdentifier("library.decoderUpgrade.cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.setAccessibilityIdentifier("library.decoderUpgrade.alert")
        let response: NSApplication.ModalResponse
        if let window, window.isVisible {
            response = await alert.beginSheetModal(for: window)
            for _ in 0..<40 where window.attachedSheet != nil {
                try? await Task.sleep(for: .milliseconds(25))
            }
        } else {
            response = alert.runModal()
        }
        guard response == .alertFirstButtonReturn else {
            ledger?.record("decoderUpgradeCancelled", ["count": ordered.count])
            return
        }
        let requests = ordered.map { variant, candidate in
            DecoderUpgradeRequest(
                variantID: variant, from: DecoderPin(providerID: candidate.providerID, decoderVersion: candidate.pinnedVersion),
                to: DecoderPin(providerID: candidate.providerID, decoderVersion: candidate.targetVersion)
            )
        }
        let submission = edits.upgradeDecoder(requests, scope: .selection)
        ledger?.record("decoderUpgrade", [
            "source": "library", "count": requests.count, "command": submission.ticket?.commandID.description ?? "refused",
            "batch": submission.ticket?.batchID.description ?? "", "targets": requests.map(\.variantID.description),
        ])
        guard let ticket = submission.ticket else {
            library.showFeedback(edits.decoderUpgradeBlockedReason ?? "The decoder update was not accepted")
            return NSSound.beep()
        }
        library.showFeedback("Updating \(MetadataLabels.photos(ticket.targetCount).lowercased()) to the current Apple RAW decoder")
    }
}
