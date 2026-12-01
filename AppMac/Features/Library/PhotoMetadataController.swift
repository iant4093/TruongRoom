import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// Flags, ratings and color labels from keys and the Photo menu (S05a brief sections 2.5 and
/// 4; ADR-041). It freezes the targets at the key press (the Library selection in displayed
/// order, or Develop's active photo only), resolves a label toggle against the focused photo,
/// submits **one** batch through the durable command path, shows the footer feedback and,
/// when asked, advances to the next photo once the batch is submitted (never waiting for
/// fsync). It never touches the catalog itself.
@MainActor
final class PhotoMetadataController {
    /// Photo ▸ Auto Advance (persisted UI preference, off by default; U5a-3).
    static let autoAdvanceKey = "TRAutoAdvance"
    static let feedbackSeconds: Double = 2
    static let announcementInterval: Double = 1

    private let edits: DurableEditController
    private let library: LibraryController
    private let workspaces: WorkspaceController
    private weak var develop: DevelopController?
    private let preferences: any PreferenceStore
    private let ledger: FrameLedger?
    private var lastAnnouncement: Double = 0
    /// S20d: while the Library loupe is shown, flag, rating and label keys act on its photo only.
    weak var loupe: LibraryLoupeController?

    init(
        edits: DurableEditController, library: LibraryController, workspaces: WorkspaceController, develop: DevelopController?,
        preferences: any PreferenceStore, ledger: FrameLedger?
    ) {
        self.edits = edits
        self.library = library
        self.workspaces = workspaces
        self.develop = develop
        self.preferences = preferences
        self.ledger = ledger
    }

    var autoAdvance: Bool {
        get { preferences.bool(forKey: Self.autoAdvanceKey) }
        set { preferences.set(newValue, forKey: Self.autoAdvanceKey) }
    }

    struct Plan {
        let targets: [VariantID]
        let focused: VariantID?
        let scope: BatchScope
    }

    /// The frozen targets of a command in this workspace: the Library selection in displayed
    /// order (WF-03), or Develop's active photo only (U5a-2). Nil in Export or with nothing.
    func plan(in workspace: Workspace) -> Plan? {
        switch workspace {
        case .library:
            // S20d: the loupe's photo only (as Develop's active photo; recalled Lightroom behavior).
            if let shown = loupe?.metadataTarget {
                return Plan(targets: [shown], focused: shown, scope: .active)
            }
            let snapshot = library.selectionSnapshot()
            guard !snapshot.variantIDs.isEmpty else { return nil }
            return Plan(targets: snapshot.variantIDs, focused: snapshot.focused ?? snapshot.variantIDs.first, scope: .selection)
        case .develop:
            guard let active = develop?.activeVariant else { return nil }
            return Plan(targets: [active], focused: active, scope: .active)
        case .export:
            return nil
        }
    }

    /// Photo menu validation: the same scope and save-state rules as the keys.
    func canApply(in workspace: Workspace) -> Bool {
        self.plan(in: workspace) != nil && edits.metadataBlockedReason == nil
    }

    /// A key press or menu command. Returns true when it was accepted (or nothing needed to
    /// change); a refusal beeps and keeps the shown values.
    @discardableResult
    func apply(_ command: MetadataKeyCommand, advance: Bool, source: String) -> Bool {
        let workspace = workspaces.active
        // A metadata key first ends any active Develop gesture with commit, as ⌘Z does.
        if workspace == .develop { develop?.endInteractionWithCommit() }
        guard let frozen = self.plan(in: workspace) else {
            NSSound.beep()
            return false
        }
        let focusedMetadata = frozen.focused.map { displayedMetadata($0, workspace: workspace) }
        let value = MetadataCommandPlanner.resolve(command, focused: focusedMetadata)
        var known: [VariantID: PhotoMetadata] = [:]
        for id in frozen.targets {
            if let descriptor = library.cachedDescriptor(id) { known[id] = descriptor.metadata }
        }
        if workspace == .develop, let active = frozen.focused, let acknowledged = develop?.acknowledgedMetadata { known[active] = acknowledged }
        let submission = edits.setMetadata(value, on: frozen.targets, scope: frozen.scope, known: known)
        let ticket = submission.ticket
        let unchanged = submission == .unchanged
        ledger?.record("metadataCommand", [
            "source": source, "workspace": workspace.rawValue, "field": value.field.rawValue, "value": value.storedValue,
            "targets": frozen.targets.map(\.description), "count": frozen.targets.count, "advance": advance,
            "command": ticket?.commandID.description ?? (unchanged ? "unchanged" : "refused"), "batch": ticket?.batchID.description ?? "",
        ])
        if case .refused(let reason) = submission {
            library.showFeedback(edits.metadataBlockedReason ?? Self.refusalText(reason))
            NSSound.beep()
            return false
        }
        let feedback = unchanged
            ? "No change: \(MetadataLabels.photos(frozen.targets.count).lowercased()) already set (\(value.label))"
            : MetadataLabels.feedback(value, count: frozen.targets.count)
        library.showFeedback(feedback)
        announce(feedback)
        if advance { advanceAfterCommand(in: workspace, count: frozen.targets.count) }
        return true
    }

    static func refusalText(_ reason: String) -> String {
        switch reason {
        case "keptForRecovery": "A selected photo's edit is being restored; try again in a moment"
        case "queueFull": "Saving… waiting for disk"
        default: "The change was not accepted"
        }
    }

    func setMenuValue(_ value: MetadataValue) {
        apply(.set(value), advance: autoAdvance, source: "menu")
    }

    /// What the badge of `id` shows (prediction over the acknowledged value).
    func displayedMetadata(_ id: VariantID, workspace: Workspace) -> PhotoMetadata {
        if workspace == .develop, id == develop?.activeVariant, let acknowledged = develop?.acknowledgedMetadata,
           library.cachedDescriptor(id) == nil {
            return edits.displayedMetadata(id, acknowledged: acknowledged)
        }
        return library.displayedMetadata(id)
    }

    /// Advance follows **submission**, not Saved, so culling never waits on fsync. A
    /// multi-photo Library selection does not advance (the batch stays visible). Also ⇧B's advance
    /// after the target collection toggle (keymap pass, ADR-090.3).
    func advanceAfterCommand(in workspace: Workspace, count: Int) {
        switch workspace {
        case .library:
            guard count == 1 else { return }
            // In the loupe the next photo becomes the shown one (the loupe follows the focus).
            library.advanceAfterMetadata()
        case .develop:
            develop?.navigate(by: 1)
        case .export:
            break
        }
        ledger?.record("metadataAdvance", ["workspace": workspace.rawValue])
    }

    /// A throttled VoiceOver announcement (document 33).
    private func announce(_ text: String) {
        let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        guard now - lastAnnouncement >= Self.announcementInterval, let window = NSApp.mainWindow else { return }
        lastAnnouncement = now
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }
}
