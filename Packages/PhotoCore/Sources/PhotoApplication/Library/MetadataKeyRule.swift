import Foundation
import PhotoDomain

/// One key-down event, reduced to what the flag/rating/label rule needs (AppKit maps
/// `NSEvent` to it; this module has no AppKit).
public struct MetadataKeyInput: Sendable, Hashable {
    /// `NSEvent.keyCode` (digits match on it: with Shift, `charactersIgnoringModifiers` is "#" for 3).
    public var keyCode: UInt16
    /// `characters(byApplyingModifiers: [])`: the key's character on the current layout with no modifier
    /// applied (so `]` with Shift is still `]`). Letters, backtick and the brackets match on it.
    public var characters: String?
    public var shift = false
    public var command = false
    public var option = false
    public var control = false
    public var function = false
    public var capsLock = false
    public var isRepeat = false

    public init(
        keyCode: UInt16, characters: String?, shift: Bool = false, command: Bool = false, option: Bool = false, control: Bool = false,
        function: Bool = false, capsLock: Bool = false, isRepeat: Bool = false
    ) {
        self.keyCode = keyCode
        self.characters = characters
        self.shift = shift
        self.command = command
        self.option = option
        self.control = control
        self.function = function
        self.capsLock = capsLock
        self.isRepeat = isRepeat
    }
}

/// The kind of view that has keyboard focus.
public enum MetadataKeyResponder: String, Sendable, Hashable, CaseIterable {
    /// The Library grid.
    case grid
    /// The Develop canvas.
    case canvas
    /// The Develop filmstrip.
    case filmstrip
    /// A Develop slider row (not a text editor; its value field is).
    case sliderRow
    /// A text editor: a field editor, an editable text view or text field (the filter field,
    /// the Exposure value field). Never receives a metadata command.
    case textEditor
    /// No view: the window itself is the first responder.
    case window
    /// Any other view (a button, a SwiftUI hosting view).
    case other
}

/// What a key press asks for: an absolute value, a label toggle (6–9), or a step relative to the
/// focused photo (the keymap pass, ADR-090.3: ⌘↑/⌘↓, backtick, `]`/`[`).
public enum MetadataKeyCommand: Sendable, Hashable {
    case set(MetadataValue)
    case toggleLabel(ColorLabel)
    /// ⌘↑: rejected → unflagged → picked (picked stays picked).
    case flagUp
    /// ⌘↓: picked → unflagged → rejected (rejected stays rejected).
    case flagDown
    /// Backtick: toggles picked ↔ unflagged; a rejected photo becomes picked (ADR-098 results item 2:
    /// Lightroom Classic observed toggling picked ↔ unflagged, never to rejected).
    case flagToggle
    /// `]`: one star more (5 stays 5).
    case ratingUp
    /// `[`: one star less (0 stays 0).
    case ratingDown
}

public struct MetadataKeyAction: Sendable, Hashable {
    public let command: MetadataKeyCommand
    /// Shift+key, Caps Lock or Photo ▸ Auto Advance: apply, then move to the next photo.
    public let advance: Bool

    public init(command: MetadataKeyCommand, advance: Bool) {
        self.command = command
        self.advance = advance
    }
}

/// The pure flag/rating/label key rule (S05a brief section 4.2; documents 02/33; ADR-041):
/// - P picked, X rejected, U unflagged; 0–5 rating; 6–9 Red/Yellow/Green/Blue (toggle). Digits
///   from the top row and the keypad match on the key code; letters on the layout's character.
/// - Never with ⌘, ⌥ or ⌃, never for a held-key repeat, never while a sheet is attached, never
///   in a text editor (with Shift or Caps Lock too), never in Export.
/// - Library: only while the grid (or the window itself) has focus. Develop: any focus that is
///   not a text editor (canvas, filmstrip, a slider row); the command affects the active photo.
/// - Shift always advances; Caps Lock and the Auto Advance preference also do (U5a-3).
/// - Keymap pass (ADR-090.3, Lightroom Classic's documented keys): ⌘↑ / ⌘↓ raise and lower the flag
///   (the only keys here that take ⌘; Caps Lock and Auto Advance advance), backtick toggles picked ↔ unflagged (ADR-098;
///   Shift advances), and `]` / `[` raise and lower the rating (never with Shift, which is the Library's stack
///   keys ⇧] / ⇧[, and never while a Develop tool owns the bracket keys as brush or spot size,
///   `toolOwnsBrackets`). The relative commands resolve against the focused photo like 6–9 do.
/// - Backtick and the brackets match on the layout's **character** (``MetadataKeyInput/characters``), not on
///   the ANSI key code (ADR-115 review SF-4): on German QWERTZ the `]`/`[` key codes type `+`/`ü` and the ISO key
///   code 50 types `<`, and `+` must reach Develop's selected slider (``SliderKeyRule``, which also matches
///   on the character). US layouts are unchanged: those keys type exactly `]`, `[` and `` ` ``. A layout without
///   such a character on an unmodified key has no bracket or backtick key here (they are never matched with ⌥).
///   Lightroom Classic's own behaviour on non-US layouts is **unverified** (not observed; the keymap pass's
///   "physical keys" note was an assumption).
public enum MetadataKeyRule {
    /// Top-row and keypad key codes of the digits 0–9 (ANSI layout positions; digits are the
    /// same on every Latin layout's top row, which the keymap pass verifies).
    public static let digitKeyCodes: [UInt16: Int] = [
        29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
        82: 0, 83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6, 89: 7, 91: 8, 92: 9,
    ]
    /// ↑ and ↓ (`kVK_UpArrow`, `kVK_DownArrow`).
    public static let upArrowKeyCode: UInt16 = 126
    public static let downArrowKeyCode: UInt16 = 125
    /// The characters of the toggle-flag and rating-step keys (matched on the unmodified layout character).
    public static let flagToggleCharacter = "`"
    public static let ratingUpCharacter = "]"
    public static let ratingDownCharacter = "["

    public static func action(
        _ input: MetadataKeyInput, responder: MetadataKeyResponder, workspace: Workspace, sheetAttached: Bool,
        autoAdvancePreference: Bool, toolOwnsBrackets: Bool = false
    ) -> MetadataKeyAction? {
        guard !sheetAttached, !input.isRepeat, !input.option, !input.control else { return nil }
        guard responder != .textEditor else { return nil }
        switch workspace {
        case .library:
            guard responder == .grid || responder == .window else { return nil }
        case .develop:
            break
        case .export:
            return nil
        }
        // ⌘↑ / ⌘↓ (arrow key events carry the function flag): the only ⌘ keys of this rule.
        if input.command {
            guard !input.shift, let command = flagStep(input) else { return nil }
            return MetadataKeyAction(command: command, advance: input.capsLock || autoAdvancePreference)
        }
        guard !input.function else { return nil }
        if input.characters == ratingUpCharacter || input.characters == ratingDownCharacter {
            guard !input.shift, !toolOwnsBrackets else { return nil }
            return MetadataKeyAction(command: input.characters == ratingUpCharacter ? .ratingUp : .ratingDown,
                                     advance: input.capsLock || autoAdvancePreference)
        }
        guard let command = command(input) else { return nil }
        return MetadataKeyAction(command: command, advance: input.shift || input.capsLock || autoAdvancePreference)
    }

    /// ⌘↑ raises, ⌘↓ lowers the flag; nil for any other ⌘ key.
    static func flagStep(_ input: MetadataKeyInput) -> MetadataKeyCommand? {
        switch input.keyCode {
        case upArrowKeyCode: .flagUp
        case downArrowKeyCode: .flagDown
        default: nil
        }
    }

    static func command(_ input: MetadataKeyInput) -> MetadataKeyCommand? {
        if let digit = digitKeyCodes[input.keyCode] {
            if let label = ColorLabel.forDigit(digit) { return .toggleLabel(label) }
            guard let rating = try? Rating(digit) else { return nil }
            return .set(.rating(rating))
        }
        if input.characters == flagToggleCharacter { return .flagToggle }
        switch input.characters?.lowercased() {
        case "p": return .set(.pick(.picked))
        case "x": return .set(.pick(.rejected))
        case "u": return .set(.pick(.unflagged))
        default: return nil
        }
    }
}

/// Turns a key or menu command into the absolute value a batch sets (S05a brief section 2.5
/// step 1: one batch per key press, never coalesced).
public enum MetadataCommandPlanner {
    /// 6–9 toggle off only when the focused photo already has that label; otherwise the label
    /// is set on every target (Lightroom behavior as recalled; the keymap pass verifies it).
    /// P/X/U and 0–5 are absolute. The flag and rating steps (ADR-090.3) start from the focused
    /// photo's value (unflagged and no stars without one) and set the result on every target as one
    /// absolute value, so a batch stays one value whatever the targets held.
    public static func resolve(_ command: MetadataKeyCommand, focused: PhotoMetadata?) -> MetadataValue {
        let current = focused ?? .unmarked
        switch command {
        case .set(let value):
            return value
        case .toggleLabel(let label):
            return focused?.colorLabel == label ? .colorLabel(.none) : .colorLabel(label)
        case .flagUp:
            return .pick(current.pick == .rejected ? .unflagged : .picked)
        case .flagDown:
            return .pick(current.pick == .picked ? .unflagged : .rejected)
        case .flagToggle:
            // ADR-098 item 2 (observed): picked ↔ unflagged, never rejected. From rejected it picks (Lightroom's
            // toggle from rejected was not observed; unverified).
            return .pick(current.pick == .picked ? .unflagged : .picked)
        case .ratingUp:
            return .rating((try? Rating(min(current.rating.stars + 1, Rating.range.upperBound))) ?? current.rating)
        case .ratingDown:
            return .rating((try? Rating(max(current.rating.stars - 1, Rating.range.lowerBound))) ?? current.rating)
        }
    }

    /// Consecutive chunks of at most `size` elements (≥1), in order.
    public static func chunks<Element>(_ elements: [Element], size: Int) -> [ArraySlice<Element>] {
        let size = max(1, size)
        return stride(from: 0, to: elements.count, by: size).map { elements[$0..<min($0 + size, elements.count)] }
    }

    /// The targets in order without duplicates (a frozen selection never repeats an ID, but a
    /// caller's list may).
    public static func distinct(_ targets: [VariantID]) -> [VariantID] {
        var seen = Set<VariantID>()
        return targets.filter { seen.insert($0).inserted }
    }
}
