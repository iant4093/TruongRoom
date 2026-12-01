import AppKit
import PhotoApplication
import PhotoDomain

/// Plain-key workspace shortcuts: `G` → Library, `D` → Develop (document 02 keymap), and
/// in Develop (S04; ADR-085, which follows Lightroom Classic and amends ADR-039 item 3): ←/→
/// always change the photo, `Z` toggles Fit/100%, `+`/`=` and `-` step the selected slider (the
/// row last clicked or dragged; Shift for its large step) and Escape cancels a slider gesture or
/// clears that selection. None of these depends on which view has keyboard focus. S05a: P/X/U,
/// 0–5 and 6–9 set flags, ratings and labels (``MetadataKeyRule``; Shift or Caps Lock advance). S09: `J`
/// toggles the clipping indicators. S10: `V` toggles the treatment (Color ↔ Black & White) and
/// Escape leaves the Targeted Adjustment Tool; both are Develop keys handled by
/// `DevelopController.handleKey`, so like every plain key here they never fire in a text field.
/// S19a: `\` shows or hides the Library filter bar (in Develop it stays free for before/after).
/// S19b: `B` toggles the frozen photos in the target collection (Library selection, or Develop's
/// active photo only) and Delete in the Library grid removes from the shown collection or asks to
/// Remove from Catalog.
/// S20d: `E` (Library or Develop) and Space (Library grid) open the Library loupe; in the loupe `G`
/// returns to the grid, `Z`/Space toggle Fit/100 %, ←/→ step, `D` opens Develop (``LoupeKeyRule``).
/// In Develop `\`, Y, ⌥Y and ⇧Y switch the before/after views (``BeforeAfterKeyRule``).
/// Keymap pass (ADR-090.3, Lightroom Classic's documented keys): ⌘↑/⌘↓ raise and lower the flag, backtick
/// toggles picked ↔ unflagged (ADR-098) and `]`/`[` raise and lower the rating (``MetadataKeyRule``); ⇧B toggles the
/// target collection and moves to the next photo; in Develop `.`/`,` select the
/// next or previous one, and from the crop tool `W` applies the crop and opens the white balance selector
/// (`DevelopController.handleKey`); `⇧A` takes the previous crop's aspect (`CropToolController.handleKey`).
/// ⌘D, ⌥⌘A, ⌘5–⌘7, ⌥⌘S and ⌥⇧⌘R are menu key equivalents (each key on exactly one item, macOS 27.0.1).
///
/// Plain keys cannot be menu key equivalents because those would also fire while a text
/// field is being edited. Instead a local key-down monitor handles them only when the main
/// window is key, no sheet is attached and no text editor has focus; otherwise the event
/// continues unchanged, so a focused field types the letter.
@MainActor
final class WorkspaceKeyRouter {
    private let controller: WorkspaceController
    private weak var window: NSWindow?
    private weak var develop: DevelopController?
    private let metadata: PhotoMetadataController?
    /// S19b: the sources panel's commands (`B`, Delete).
    private let sources: SourcesPanelController?
    /// S20d: the Library loupe.
    private weak var loupe: LibraryLoupeController?
    private var monitor: Any?

    init(
        controller: WorkspaceController, window: NSWindow, develop: DevelopController? = nil, metadata: PhotoMetadataController? = nil,
        sources: SourcesPanelController? = nil, loupe: LibraryLoupeController? = nil
    ) {
        self.controller = controller
        self.window = window
        self.develop = develop
        self.metadata = metadata
        self.sources = sources
        self.loupe = loupe
    }

    func install() {
        guard monitor == nil else { return }
        // Local monitors run on the main thread.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return consumed ? nil : event
        }
    }

    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Returns true when the event was consumed as a workspace switch.
    func handle(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.isKeyWindow, window.attachedSheet == nil else {
            return false
        }
        // S16 (C16-6): while the crop tool is open its keys come first, so `X` swaps the aspect there
        // and stays Reject everywhere else; `A` locks the aspect, `O` cycles the guides, Return
        // applies and Escape cancels. Never while a text editor has focus.
        if controller.active == .develop, let develop, !Self.isTextEditing(window.firstResponder),
           develop.handleCropToolKey(event, firstResponder: window.firstResponder) {
            return true
        }
        // S16: `R` in Library opens the focused photo in Develop with the crop tool (document 02).
        if controller.active == .library, let develop, Self.isPlainKey(event, "r"), !Self.isTextEditing(window.firstResponder) {
            develop.enterCropToolFromLibrary()
            return true
        }
        if let metadata, let action = Self.metadataAction(
            event, firstResponder: window.firstResponder, window: window, workspace: controller.active,
            sheetAttached: window.attachedSheet != nil, autoAdvance: metadata.autoAdvance, develop: develop
        ) {
            metadata.apply(action.command, advance: action.advance, source: "key")
            return true
        }
        // S20d: the Library loupe's keys (E and Space open it; G, Z, Space, ←/→ and D inside it).
        if let loupe, let action = Self.loupeAction(event, firstResponder: window.firstResponder, workspace: controller.active,
                                                    loupeVisible: loupe.isVisible) {
            if controller.active == .develop, action == .open { develop?.endInteractionWithCommit() }
            if loupe.handle(action, source: "key") { return true }
        }
        // S20d: Develop's before/after keys (`\`, Y, ⌥Y, ⇧Y), also while a slider row has focus.
        if controller.active == .develop, let develop, let key = Self.beforeAfterKey(event, firstResponder: window.firstResponder) {
            develop.beforeAfter.handleKey(key, source: "key")
            return true
        }
        if controller.active == .develop, let develop, !Self.isTextEditing(window.firstResponder),
           develop.handleKey(event, firstResponder: window.firstResponder) {
            return true
        }
        // S19b: `B` (target collection) in Library and Develop; Delete in the Library grid. Keymap pass
        // (ADR-090.3): ⇧B does the same and then moves to the next photo, as Shift does for P.
        if let sources, let advance = Self.targetCollectionKey(
            characters: event.charactersIgnoringModifiers, modifierFlags: event.modifierFlags, isRepeat: event.isARepeat,
            firstResponder: window.firstResponder, workspace: controller.active
        ) {
            if controller.active == .develop { develop?.endInteractionWithCommit() }
            let count = sources.frozenTargets().count
            if sources.toggleTarget(source: advance ? "shiftKey" : "key"), advance {
                metadata?.advanceAfterCommand(in: controller.active, count: count)
            }
            return true
        }
        if let sources, controller.active == .library, Self.isRemoveKey(
            keyCode: event.keyCode, modifierFlags: event.modifierFlags, isRepeat: event.isARepeat, firstResponder: window.firstResponder
        ) {
            sources.deleteKey()
            return true
        }
        // S20c: S, ⇧S, ⇧[ and ⇧] act on the focused photo's stack (Library only).
        if controller.active == .library, let action = Self.stackKeyAction(
            characters: event.charactersIgnoringModifiers, modifierFlags: event.modifierFlags, isRepeat: event.isARepeat,
            firstResponder: window.firstResponder
        ), VariantsStacksMenu.shared.handle(action) {
            return true
        }
        if controller.active == .library, Self.isFilterBarKey(
            characters: event.charactersIgnoringModifiers, modifierFlags: event.modifierFlags, firstResponder: window.firstResponder
        ), LibraryMenuCommands.shared.handleBackslash() {
            return true
        }
        guard let target = Self.workspace(
            forCharacters: event.charactersIgnoringModifiers,
            modifierFlags: event.modifierFlags,
            firstResponder: window.firstResponder
        ) else { return false }
        // ADR-115 area review GJ SF-2: Lightroom's `G` always means Grid. From Develop (or Export) it first closes the
        // loupe Library was left in, so E → D → G lands on the grid; ⌥⌘1 and the tab keep the last Library view.
        if let loupe, Self.closesLoupe(switchingTo: target, from: controller.active, loupeVisible: loupe.isVisible) {
            loupe.close(source: "key")
        }
        controller.activate(target, source: .keyboardShortcut)
        return true
    }

    /// GJ SF-2: whether a plain workspace key closes the Library loupe before switching: `G` (to Library) from another
    /// workspace while the loupe is the remembered Library view. In Library the loupe's own `G` rule closes it.
    static func closesLoupe(switchingTo target: Workspace, from active: Workspace, loupeVisible: Bool) -> Bool {
        target == .library && active != .library && loupeVisible
    }

    /// A key-down of exactly this letter with no ⌘, ⌥, ⌃, ⇧ or fn, not a held-key repeat.
    static func isPlainKey(_ event: NSEvent, _ letter: String) -> Bool {
        event.type == .keyDown && !event.isARepeat
            && event.modifierFlags.intersection([.command, .option, .control, .shift, .function]).isEmpty
            && event.charactersIgnoringModifiers?.lowercased() == letter
    }

    /// Pure routing rule, shared by the monitor and the integration tests.
    static func workspace(
        forCharacters characters: String?,
        modifierFlags: NSEvent.ModifierFlags,
        firstResponder: NSResponder?
    ) -> Workspace? {
        let significant = modifierFlags.intersection([.command, .option, .control, .shift, .function])
        guard significant.isEmpty else { return nil }
        guard !isTextEditing(firstResponder) else { return nil }
        switch characters?.lowercased() {
        case "g": return .library
        case "d": return .develop
        default: return nil
        }
    }

    /// S20d: the pure loupe rule on a key-down event.
    static func loupeAction(_ event: NSEvent, firstResponder: NSResponder?, workspace: Workspace, loupeVisible: Bool) -> LoupeKeyAction? {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags
        return LoupeKeyRule.action(
            characters: event.charactersIgnoringModifiers, keyCode: event.keyCode, command: flags.contains(.command),
            option: flags.contains(.option), control: flags.contains(.control), shift: flags.contains(.shift), isRepeat: event.isARepeat,
            textEditing: isTextEditing(firstResponder), workspace: workspace, loupeVisible: loupeVisible
        )
    }

    /// S20d: the pure before/after rule on a key-down event (the caller checks for Develop).
    static func beforeAfterKey(_ event: NSEvent, firstResponder: NSResponder?) -> BeforeAfterKey? {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags
        return BeforeAfterKeyRule.key(
            characters: event.charactersIgnoringModifiers, command: flags.contains(.command), option: flags.contains(.option),
            control: flags.contains(.control), shift: flags.contains(.shift), function: flags.contains(.function), isRepeat: event.isARepeat,
            textEditing: isTextEditing(firstResponder)
        )
    }

    /// S20c stack keys (recalled Lightroom defaults, C20-16).
    enum StackKeyAction: String, Sendable, Hashable {
        case toggleCollapse
        case moveToTop
        case moveUp
        case moveDown
    }

    /// Pure rule of the stack keys (S20c): plain `S` collapses or expands; ⇧S moves to the top;
    /// ⇧[ / ⇧] move up / down. Once per press, never with ⌘, ⌥ or ⌃, never while a text editor has
    /// focus. (The workspace check is the caller's: Library only.)
    static func stackKeyAction(
        characters: String?, modifierFlags: NSEvent.ModifierFlags, isRepeat: Bool, firstResponder: NSResponder?
    ) -> StackKeyAction? {
        guard !isRepeat, !isTextEditing(firstResponder) else { return nil }
        let significant = modifierFlags.intersection([.command, .option, .control, .shift, .function])
        if significant.isEmpty { return characters == "s" ? .toggleCollapse : nil }
        guard significant == .shift else { return nil }
        switch characters {
        case "S": return .moveToTop
        case "{": return .moveUp
        case "}": return .moveDown
        default: return nil
        }
    }

    /// Pure rule of the Library's `\` key (S19a): the plain key, never while a text editor has
    /// focus (there it types a backslash).
    static func isFilterBarKey(characters: String?, modifierFlags: NSEvent.ModifierFlags, firstResponder: NSResponder?) -> Bool {
        let significant = modifierFlags.intersection([.command, .option, .control, .shift, .function])
        return significant.isEmpty && characters == "\\" && !isTextEditing(firstResponder)
    }

    /// Pure rule of `B` (S19b): the plain key, once per press, in Library or Develop, never
    /// while a text editor has focus (there it types the letter).
    static func isTargetCollectionKey(
        characters: String?, modifierFlags: NSEvent.ModifierFlags, isRepeat: Bool, firstResponder: NSResponder?, workspace: Workspace
    ) -> Bool {
        targetCollectionKey(characters: characters, modifierFlags: modifierFlags, isRepeat: isRepeat, firstResponder: firstResponder,
                            workspace: workspace) == false
    }

    /// `B` and ⇧B (ADR-090.3): nil when the key is neither; otherwise whether to advance afterwards (⇧B).
    /// Once per press, in Library or Develop, never with ⌘, ⌥, ⌃ or fn and never while a text editor has
    /// focus (there it types the letter).
    static func targetCollectionKey(
        characters: String?, modifierFlags: NSEvent.ModifierFlags, isRepeat: Bool, firstResponder: NSResponder?, workspace: Workspace
    ) -> Bool? {
        let significant = modifierFlags.intersection([.command, .option, .control, .shift, .function])
        guard significant.isEmpty || significant == .shift, !isRepeat, characters?.lowercased() == "b", workspace != .export,
              !isTextEditing(firstResponder)
        else { return nil }
        return significant == .shift
    }

    /// Pure rule of Delete in Library (S19b): Delete or Forward Delete without modifiers, once
    /// per press, only while the grid or the Library's own filmstrip has focus (never from a text
    /// field, a panel or a sheet).
    static func isRemoveKey(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, isRepeat: Bool, firstResponder: NSResponder?) -> Bool {
        // Forward Delete carries the function flag on its own, so it is not a significant modifier here.
        let significant = modifierFlags.intersection([.command, .option, .control, .shift])
        guard significant.isEmpty, !isRepeat, keyCode == 51 || keyCode == 117 else { return false }
        if firstResponder is GridCollectionView { return true }
        if let strip = firstResponder as? FilmstripCollectionView { return strip.filmstrip?.context == .library }
        return false
    }

    /// The flag/rating/label action of a key-down event, through the pure ``MetadataKeyRule``. In Develop, `]`/`[` are no
    /// rating keys while a Develop tool owns them (`develop.toolOwnsBracketKeys`, ADR-115 review M-2); the Library never
    /// asks the tool state.
    static func metadataAction(
        _ event: NSEvent, firstResponder: NSResponder?, window: NSWindow?, workspace: Workspace, sheetAttached: Bool, autoAdvance: Bool,
        develop: DevelopController?
    ) -> MetadataKeyAction? {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags
        let input = MetadataKeyInput(
            keyCode: event.keyCode, characters: event.characters(byApplyingModifiers: []), shift: flags.contains(.shift),
            command: flags.contains(.command), option: flags.contains(.option), control: flags.contains(.control),
            function: flags.contains(.function), capsLock: flags.contains(.capsLock), isRepeat: event.isARepeat
        )
        return MetadataKeyRule.action(
            input, responder: responder(firstResponder, window: window, develop: develop), workspace: workspace,
            sheetAttached: sheetAttached, autoAdvancePreference: autoAdvance,
            toolOwnsBrackets: workspace == .develop && develop?.toolOwnsBracketKeys == true
        )
    }

    /// The kind of the first responder for ``MetadataKeyRule``.
    static func responder(_ responder: NSResponder?, window: NSWindow?, develop: DevelopController?) -> MetadataKeyResponder {
        if isTextEditing(responder) { return .textEditor }
        guard let responder else { return .window }
        if let window, responder === window { return .window }
        if responder is GridCollectionView { return .grid }
        // The Library's own strip (S19a) shows the grid's selection: flag, rating and label keys
        // act on it exactly as from the grid. The Develop strip stays `.filmstrip`.
        if let strip = responder as? FilmstripCollectionView {
            return strip.filmstrip?.context == .library ? .grid : .filmstrip
        }
        // S20d: the Library loupe's canvas shows the Library's photo: its keys act as from the grid
        // (the metadata controller narrows the targets to the shown photo).
        if let canvas = responder as? DevelopCanvasView, (canvas.host as? PhotoViewerController)?.kind == .loupe { return .grid }
        if responder is DevelopCanvasView { return .canvas }
        // S09: the Exposure row or any Basic tone row.
        if develop?.isSliderRow(responder) == true {
            return .sliderRow
        }
        return .other
    }

    /// True when keyboard input belongs to a text editor (a field editor or editable text).
    static func isTextEditing(_ responder: NSResponder?) -> Bool {
        switch responder {
        case let textView as NSTextView:
            return textView.isEditable || textView.isFieldEditor
        case let text as NSText:
            return text.isEditable
        case let field as NSTextField:
            return field.isEditable
        default:
            return false
        }
    }
}
