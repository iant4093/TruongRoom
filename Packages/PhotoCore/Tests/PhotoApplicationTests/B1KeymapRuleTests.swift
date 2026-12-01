import Foundation
import PhotoDomain
import Testing
@testable import PhotoApplication

/// The keymap pass's pure rules (`TestWork/plans-2026-10-17/keymap-pass.md` §11, ADR-090.3): the relative
/// flag and rating keys (⌘↑/⌘↓, backtick, `]`/`[`) with their routing table, their resolution against
/// the focused photo, Select None / Select Flagged on the ID selection, Crop to Original and the previous
/// crop's aspect (⇧A).
@Suite("B1 keymap pass: routing tables and pure commands")
struct B1KeymapRuleTests {
    static let up: UInt16 = 126, down: UInt16 = 125, backtick: UInt16 = 50, rightBracket: UInt16 = 30, leftBracket: UInt16 = 33

    static func action(
        _ input: MetadataKeyInput, _ responder: MetadataKeyResponder = .grid, _ workspace: Workspace = .library, sheet: Bool = false,
        auto: Bool = false, tool: Bool = false
    ) -> MetadataKeyAction? {
        MetadataKeyRule.action(input, responder: responder, workspace: workspace, sheetAttached: sheet, autoAdvancePreference: auto,
                               toolOwnsBrackets: tool)
    }

    /// ⌘↑ as AppKit reports it: the arrow carries the function flag.
    static func commandArrow(_ code: UInt16) -> MetadataKeyInput {
        MetadataKeyInput(keyCode: code, characters: code == up ? "\u{F700}" : "\u{F701}", command: true, function: true)
    }

    @Test("⌘↑ / ⌘↓ raise and lower the flag; only with ⌘ alone; Caps Lock and Auto Advance advance")
    func flagArrows() {
        #expect(Self.action(Self.commandArrow(Self.up)) == MetadataKeyAction(command: .flagUp, advance: false))
        #expect(Self.action(Self.commandArrow(Self.down)) == MetadataKeyAction(command: .flagDown, advance: false))
        var caps = Self.commandArrow(Self.up); caps.capsLock = true
        #expect(Self.action(caps) == MetadataKeyAction(command: .flagUp, advance: true))
        #expect(Self.action(Self.commandArrow(Self.down), auto: true) == MetadataKeyAction(command: .flagDown, advance: true))
        // Plain arrows belong to the grid (moves) and to Develop's selected slider (ADR-090.3), never to flags.
        #expect(Self.action(MetadataKeyInput(keyCode: Self.up, characters: "\u{F700}", function: true)) == nil)
        var shifted = Self.commandArrow(Self.up); shifted.shift = true
        var option = Self.commandArrow(Self.up); option.option = true
        var control = Self.commandArrow(Self.up); control.control = true
        var repeated = Self.commandArrow(Self.up); repeated.isRepeat = true
        for input in [shifted, option, control, repeated] { #expect(Self.action(input) == nil) }
        // ⌘← / ⌘→ and other ⌘ keys stay out of this rule (⌘[ / ⌘] rotate; ⌘3 never rates).
        for code: UInt16 in [123, 124, Self.leftBracket, Self.rightBracket, 20, 35] {
            #expect(Self.action(MetadataKeyInput(keyCode: code, characters: "x", command: true)) == nil, "⌘ key \(code)")
        }
    }

    @Test("Backtick toggles the flag (the layout's backtick character, not the key code); Shift, Caps Lock and Auto Advance advance")
    func backtick() {
        #expect(Self.action(MetadataKeyInput(keyCode: Self.backtick, characters: "`")) == MetadataKeyAction(command: .flagToggle, advance: false))
        #expect(Self.action(MetadataKeyInput(keyCode: Self.backtick, characters: "<")) == nil,
                "ISO key code 50 typing < (German, French …) is not the flag key (ADR-115 review SF-4)")
        #expect(Self.action(MetadataKeyInput(keyCode: 10, characters: "`")) == MetadataKeyAction(command: .flagToggle, advance: false),
                "the layout's own backtick on another key (an ISO keyboard)")
        #expect(Self.action(MetadataKeyInput(keyCode: Self.backtick, characters: "`", shift: true))
                == MetadataKeyAction(command: .flagToggle, advance: true))
        #expect(Self.action(MetadataKeyInput(keyCode: Self.backtick, characters: "`", capsLock: true))
                == MetadataKeyAction(command: .flagToggle, advance: true))
        #expect(Self.action(MetadataKeyInput(keyCode: Self.backtick, characters: "`", command: true)) == nil, "⌘` is the window cycle")
    }

    @Test("] / [ raise and lower the rating; never with Shift (the stack keys) or while a Develop tool owns the brackets")
    func brackets() {
        #expect(Self.action(MetadataKeyInput(keyCode: Self.rightBracket, characters: "]")) == MetadataKeyAction(command: .ratingUp, advance: false))
        #expect(Self.action(MetadataKeyInput(keyCode: Self.leftBracket, characters: "[")) == MetadataKeyAction(command: .ratingDown, advance: false))
        #expect(Self.action(MetadataKeyInput(keyCode: Self.rightBracket, characters: "]", shift: true)) == nil, "⇧] moves down in the stack")
        #expect(Self.action(MetadataKeyInput(keyCode: Self.leftBracket, characters: "[", shift: true)) == nil, "⇧[ moves up in the stack")
        #expect(Self.action(MetadataKeyInput(keyCode: Self.rightBracket, characters: "]", capsLock: true))
                == MetadataKeyAction(command: .ratingUp, advance: true))
        #expect(Self.action(MetadataKeyInput(keyCode: Self.rightBracket, characters: "]"), auto: true)
                == MetadataKeyAction(command: .ratingUp, advance: true))
        // A brush or spot tool's size keys (Lightroom's meaning there) win in Develop.
        #expect(Self.action(MetadataKeyInput(keyCode: Self.rightBracket, characters: "]"), .canvas, .develop, tool: true) == nil)
        #expect(Self.action(MetadataKeyInput(keyCode: Self.rightBracket, characters: "]"), .canvas, .develop)
                == MetadataKeyAction(command: .ratingUp, advance: false))
        // ⌘[ / ⌘] are Rotate Left / Right (menu key equivalents), never ratings.
        #expect(Self.action(MetadataKeyInput(keyCode: Self.rightBracket, characters: "]", command: true)) == nil)
    }

    /// ADR-115 review SF-4: a non-US layout, simulated by key events whose key code and character differ (German
    /// QWERTZ: key code 30 types `+`, 33 types `ü`, 50 types `<`; Dvorak: `[`/`]` sit on key codes 27/24). The rule
    /// matches the character, so `+` goes on to Develop's selected slider instead of raising the rating. Lightroom
    /// Classic on non-US layouts is unverified; US behaviour is pinned by `backtick()` and `brackets()`.
    @Test("Non-US layouts: the bracket and backtick key codes typing other characters are no flag or rating keys")
    func nonUSLayouts() {
        let plus = MetadataKeyInput(keyCode: Self.rightBracket, characters: "+")
        let umlaut = MetadataKeyInput(keyCode: Self.leftBracket, characters: "ü")
        let less = MetadataKeyInput(keyCode: Self.backtick, characters: "<")
        for input in [plus, umlaut, less] {
            for responder in [MetadataKeyResponder.canvas, .sliderRow, .filmstrip, .grid, .window] {
                #expect(Self.action(input, responder, .develop) == nil, "\(input.characters ?? "nil") in Develop, \(responder)")
            }
            #expect(Self.action(input, .grid, .library) == nil, "\(input.characters ?? "nil") in the Library grid")
            #expect(Self.action(input, .grid, .library, auto: true) == nil)
            var shifted = input; shifted.shift = true
            #expect(Self.action(shifted, .canvas, .develop) == nil)
        }
        // German "+" (key code 30, no Shift) steps the selected slider: the slider rule is asked next and takes it.
        #expect(SliderKeyRule.step(base: plus.characters, keyCode: plus.keyCode, shift: false, command: false, control: false)?.direction == 1)
        // Dvorak: the keys that type ] and [ rate, wherever they sit.
        #expect(Self.action(MetadataKeyInput(keyCode: 24, characters: "]")) == MetadataKeyAction(command: .ratingUp, advance: false))
        #expect(Self.action(MetadataKeyInput(keyCode: 27, characters: "[")) == MetadataKeyAction(command: .ratingDown, advance: false))
        #expect(Self.action(MetadataKeyInput(keyCode: 24, characters: "]", shift: true)) == nil, "still never with Shift")
        // No character at all (not a key event a layout translated) is never a bracket or backtick key.
        for code in [Self.rightBracket, Self.leftBracket, Self.backtick] {
            #expect(Self.action(MetadataKeyInput(keyCode: code, characters: nil)) == nil, "key code \(code) without a character")
        }
    }

    @Test("Every new key follows the S05a responder table: text editors, sheets and Export never")
    func responders() {
        let inputs = [Self.commandArrow(Self.up), MetadataKeyInput(keyCode: Self.backtick, characters: "`"),
                      MetadataKeyInput(keyCode: Self.leftBracket, characters: "[")]
        let expectations: [Workspace: Set<MetadataKeyResponder>] = [
            .library: [.grid, .window],
            .develop: [.grid, .canvas, .filmstrip, .sliderRow, .window, .other],
            .export: [],
        ]
        for input in inputs {
            for workspace in Workspace.allCases {
                for responder in MetadataKeyResponder.allCases {
                    let allowed = expectations[workspace]!.contains(responder)
                    #expect((Self.action(input, responder, workspace) != nil) == allowed, "\(input.keyCode) \(workspace) \(responder)")
                }
            }
            #expect(Self.action(input, .grid, .library, sheet: true) == nil, "a sheet keeps every key")
        }
    }

    @Test("The relative commands resolve against the focused photo and clamp at the ends")
    func resolution() throws {
        func pick(_ value: Pick) -> PhotoMetadata { PhotoMetadata(pick: value) }
        func stars(_ value: Int) throws -> PhotoMetadata { PhotoMetadata(rating: try Rating(value)) }
        #expect(MetadataCommandPlanner.resolve(.flagUp, focused: pick(.rejected)) == .pick(.unflagged))
        #expect(MetadataCommandPlanner.resolve(.flagUp, focused: pick(.unflagged)) == .pick(.picked))
        #expect(MetadataCommandPlanner.resolve(.flagUp, focused: pick(.picked)) == .pick(.picked))
        #expect(MetadataCommandPlanner.resolve(.flagDown, focused: pick(.picked)) == .pick(.unflagged))
        #expect(MetadataCommandPlanner.resolve(.flagDown, focused: pick(.unflagged)) == .pick(.rejected))
        #expect(MetadataCommandPlanner.resolve(.flagDown, focused: pick(.rejected)) == .pick(.rejected))
        // ADR-098 item 2 (Lightroom Classic, observed): backtick toggles picked ↔ unflagged, never rejected.
        #expect(MetadataCommandPlanner.resolve(.flagToggle, focused: pick(.unflagged)) == .pick(.picked))
        #expect(MetadataCommandPlanner.resolve(.flagToggle, focused: pick(.picked)) == .pick(.unflagged))
        #expect(MetadataCommandPlanner.resolve(.flagToggle, focused: pick(.rejected)) == .pick(.picked))
        #expect(MetadataCommandPlanner.resolve(.flagToggle, focused: nil) == .pick(.picked), "no focused photo: unflagged → picked")
        // Pressed twice from unflagged: picked, then unflagged again (never rejected).
        #expect(MetadataCommandPlanner.resolve(.flagToggle, focused: pick(.picked)) != .pick(.rejected))
        #expect(MetadataCommandPlanner.resolve(.flagUp, focused: nil) == .pick(.picked), "no focused photo: from unflagged")
        for value in 0...5 {
            #expect(MetadataCommandPlanner.resolve(.ratingUp, focused: try stars(value)) == .rating(try Rating(min(value + 1, 5))))
            #expect(MetadataCommandPlanner.resolve(.ratingDown, focused: try stars(value)) == .rating(try Rating(max(value - 1, 0))))
        }
        #expect(MetadataCommandPlanner.resolve(.ratingDown, focused: nil) == .rating(.none))
        // The label stays out of it.
        let labelled = PhotoMetadata(pick: .picked, rating: try Rating(2), colorLabel: .red)
        #expect(MetadataCommandPlanner.resolve(.ratingUp, focused: labelled) == .rating(try Rating(3)))
    }

    // MARK: Selection (⌘D, ⌥⌘A)

    @Test("⌘D in Library deselects everything (the active photo stays active); in Develop only the active photo stays selected")
    func selectNone() {
        let ids = (0..<8).map { _ in VariantID() }
        let order = DisplayedOrder(ids: ids, generation: 1)
        var s = LibrarySelectionModel()
        s.open(ids[3])
        s.selectAll(displayed: order)
        #expect(s.selectedCount == 8 && s.active == ids[3])
        var library = s
        library.deselectAll()
        #expect(library.selectedCount == 0 && library.focused == nil && library.anchor == nil && library.active == ids[3])
        #expect(library.snapshot(displayed: order).variantIDs.isEmpty, "a command after ⌘D receives no photo")
        library.move(.right, extend: false, columns: 4, visibleRows: 2, displayed: order)
        #expect(library.selected == [ids[0]], "the next arrow starts from the first photo")
        var develop = s
        develop.selectOnlyActive(displayed: order)
        #expect(develop.selected == [ids[3]] && develop.focused == ids[3] && develop.active == ids[3])
        var noActive = LibrarySelectionModel()
        noActive.selectAll(displayed: order)
        noActive.selectOnlyActive(displayed: order)
        #expect(noActive.selectedCount == 0, "without an active photo it is Select None")
    }

    @Test("⌥⌘A selects exactly the displayed flagged photos in displayed order; the focus stays when it is one of them")
    func selectFlagged() {
        let ids = (0..<10).map { _ in VariantID() }
        let order = DisplayedOrder(ids: ids, generation: 1)
        let hidden = VariantID()
        var s = LibrarySelectionModel()
        s.click(ids[6])
        let flagged: Set<VariantID> = [ids[8], ids[2], ids[6], hidden]
        #expect(s.selectFlagged(flagged, displayed: order) == 3)
        #expect(s.selected == [ids[2], ids[6], ids[8]], "displayed order; a flagged photo that is not shown stays out")
        #expect(s.focused == ids[6], "the focused photo was flagged: it keeps the focus")
        s.click(ids[0])
        #expect(s.selectFlagged(flagged, displayed: order) == 3 && s.focused == ids[2], "else the first flagged photo")
        #expect(s.selectFlagged([hidden], displayed: order) == 0 && s.selectedCount == 0 && s.focused == nil, "none shown: nothing selected")
    }

    // MARK: Crop (⌥⇧⌘R, ⇧A)

    @Test("Crop to Original (ADR-098 item 3): as Reset Crop, the whole frame at angle 0 and the Original aspect; turns, flip and Constrain kept")
    func cropToOriginal() throws {
        let width = 6960, height = 4640
        let cropped = try CropValues(left: 100_000, top: 200_000, right: 700_000, bottom: 900_000, angleHundredths: 0,
                                     aspect: .ratio(width: 1, height: 1), dihedral: .identity, constrain: false).rotated(clockwise: true)
        let original = CropEditing.cropToOriginal(cropped, sourceWidth: width, sourceHeight: height, lens: .identity)
        #expect(original.isFullFrame && original.aspect == .original && original.dihedral == cropped.dihedral && !original.constrain)
        #expect(original == cropped.frameReset, "the same as Reset Crop")
        // Straightened (Constrain off or on): the angle goes back to 0 with the frame (Lightroom: ⌥⇧⌘R set angle 0).
        let straightened = try CropValues(left: 50_000, top: 50_000, right: 950_000, bottom: 950_000, angleHundredths: 500, aspect: .free)
        let free = CropEditing.cropToOriginal(straightened, sourceWidth: width, sourceHeight: height, lens: .identity)
        #expect(free.isFullFrame && free.angleHundredths == 0 && free.aspect == .original)
        let constrained = CropEditing.cropToOriginal(straightened.with(constrain: true), sourceWidth: width, sourceHeight: height, lens: .identity)
        #expect(constrained.isFullFrame && constrained.angleHundredths == 0 && constrained.constrain, "no warp: nothing to refit")
        #expect(CropFrame(constrained, sourceWidth: width, sourceHeight: height).isValid(constrained.rect))
        #expect(constrained == CropEditing.resolved(straightened.with(constrain: true).frameReset, sourceWidth: width, sourceHeight: height, lens: .identity),
                "Reset Crop's rule: the reset frame, resolved")
        // Inside a session it is one change named Reset Crop.
        // (A mutating call is never made inside an expectation: the results are collected first.)
        var session = CropSession(variantID: VariantID(), entry: cropped, sourceWidth: width, sourceHeight: height)
        let first = session.cropToOriginal()
        #expect(first && session.current == original && session.step == .reset && session.patch.historyLabel == "Reset Crop")
        let second = session.cropToOriginal()
        #expect(!second, "a second press changes nothing")
    }

    @Test("⇧A's previous aspect: a locked ratio exactly, else the rectangle's pixel ratio; applied in the rectangle's orientation")
    func previousAspect() throws {
        let width = 6000, height = 4000
        let square = try CropValues(left: 0, top: 0, right: 500_000, bottom: 750_000, aspect: .ratio(width: 1, height: 1))
        #expect(PreviousCropAspect(of: square, sourceWidth: width, sourceHeight: height) == PreviousCropAspect(short: 1, long: 1))
        let fourFive = try CropValues(aspect: .ratio(width: 5, height: 4))
        let ratio = try #require(PreviousCropAspect(of: fourFive, sourceWidth: width, sourceHeight: height))
        #expect(ratio.short == 4 && ratio.long == 5)
        #expect(ratio.aspect(landscape: true) == .ratio(width: 5, height: 4))
        #expect(ratio.aspect(landscape: false) == .ratio(width: 4, height: 5))
        // A free crop of 3000 × 2000 px: 3 : 2.
        let free = try CropValues(left: 0, top: 0, right: 500_000, bottom: 500_000, aspect: .free)
        #expect(PreviousCropAspect(of: free, sourceWidth: width, sourceHeight: height) == PreviousCropAspect(short: 2, long: 3))
        // The uncropped whole frame leaves nothing to repeat.
        #expect(PreviousCropAspect(of: .identity, sourceWidth: width, sourceHeight: height) == nil)
        // Terms above 9999 are rounded into range.
        let large = try CropValues(left: 0, top: 0, right: 1_000_000, bottom: 999_999, aspect: .free)
        let rounded = try #require(PreviousCropAspect(of: large, sourceWidth: 12_001, sourceHeight: 7_919))
        #expect(rounded.long <= CropAspect.maximumTerm && rounded.short >= 1)
    }
}
