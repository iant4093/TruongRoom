import Foundation
import PhotoDomain
import Testing
@testable import PhotoApplication

/// T2 (the key rule truth table) and T3 (toggle resolution) of the S05a brief section 5.1.
@Suite("S05a key rule and command planning")
struct S05aKeyRuleTests {
    static let topRow: [Int: UInt16] = [0: 29, 1: 18, 2: 19, 3: 20, 4: 21, 5: 23, 6: 22, 7: 26, 8: 28, 9: 25]
    static let keypad: [Int: UInt16] = [0: 82, 1: 83, 2: 84, 3: 85, 4: 86, 5: 87, 6: 88, 7: 89, 8: 91, 9: 92]
    static let shiftedDigits = [0: ")", 1: "!", 2: "@", 3: "#", 4: "$", 5: "%", 6: "^", 7: "&", 8: "*", 9: "("]

    static func expected(_ digit: Int) -> MetadataKeyCommand {
        if let label = ColorLabel.forDigit(digit) { return .toggleLabel(label) }
        return .set(.rating(try! Rating(digit)))
    }

    static func action(
        _ input: MetadataKeyInput, _ responder: MetadataKeyResponder = .grid, _ workspace: Workspace = .library, sheet: Bool = false,
        auto: Bool = false
    ) -> MetadataKeyAction? {
        MetadataKeyRule.action(input, responder: responder, workspace: workspace, sheetAttached: sheet, autoAdvancePreference: auto)
    }

    @Test("T2: digits match on the key code (top row and keypad), with or without Shift")
    func digits() {
        for digit in 0...9 {
            for code in [Self.topRow[digit]!, Self.keypad[digit]!] {
                let plain = Self.action(MetadataKeyInput(keyCode: code, characters: String(digit)))
                #expect(plain == MetadataKeyAction(command: Self.expected(digit), advance: false), "digit \(digit) code \(code)")
                // With Shift the character is "#" for 3 on a US layout; the key code still matches.
                let shifted = Self.action(MetadataKeyInput(keyCode: code, characters: Self.shiftedDigits[digit], shift: true))
                #expect(shifted == MetadataKeyAction(command: Self.expected(digit), advance: true), "Shift+\(digit)")
            }
        }
    }

    @Test("T2: P/X/U follow the layout's characters; Caps Lock and Auto Advance advance; Shift always does")
    func letters() {
        let cases: [(String, MetadataKeyCommand)] = [("p", .set(.pick(.picked))), ("x", .set(.pick(.rejected))), ("u", .set(.pick(.unflagged)))]
        for (character, command) in cases {
            #expect(Self.action(MetadataKeyInput(keyCode: 0, characters: character)) == MetadataKeyAction(command: command, advance: false))
            #expect(Self.action(MetadataKeyInput(keyCode: 0, characters: character.uppercased(), shift: true))
                    == MetadataKeyAction(command: command, advance: true))
            #expect(Self.action(MetadataKeyInput(keyCode: 0, characters: character.uppercased(), capsLock: true))
                    == MetadataKeyAction(command: command, advance: true), "Caps Lock advances (U5a-3)")
            #expect(Self.action(MetadataKeyInput(keyCode: 0, characters: character), auto: true) == MetadataKeyAction(command: command, advance: true))
        }
        for other in ["g", "d", "z", "a", "e", "r", "q", " ", "", "pp"] {
            #expect(Self.action(MetadataKeyInput(keyCode: 0, characters: other)) == nil, "\(other) is no metadata key")
        }
        #expect(Self.action(MetadataKeyInput(keyCode: 0, characters: nil)) == nil)
    }

    @Test("T2: ⌘/⌥/⌃/fn, held-key repeats and attached sheets never match")
    func modifiers() {
        let p = MetadataKeyInput(keyCode: 35, characters: "p")
        var command = p; command.command = true
        var option = p; option.option = true
        var control = p; control.control = true
        var function = p; function.function = true
        var repeated = p; repeated.isRepeat = true
        for input in [command, option, control, function, repeated] { #expect(Self.action(input) == nil) }
        var three = MetadataKeyInput(keyCode: 20, characters: "3"); three.command = true
        #expect(Self.action(three) == nil, "⌥⌘-digits switch workspaces, ⌘3 never rates")
        #expect(Self.action(p, sheet: true) == nil)
        #expect(Self.action(p, .grid, .library) != nil)
    }

    @Test("T2: every responder in every workspace; text editors never (with Shift or Caps Lock too)")
    func responders() {
        let three = MetadataKeyInput(keyCode: 20, characters: "3")
        var shifted = three; shifted.shift = true
        var caps = three; caps.capsLock = true
        let expectations: [Workspace: Set<MetadataKeyResponder>] = [
            .library: [.grid, .window],
            .develop: [.grid, .canvas, .filmstrip, .sliderRow, .window, .other],
            .export: [],
        ]
        for workspace in Workspace.allCases {
            for responder in MetadataKeyResponder.allCases {
                let allowed = expectations[workspace]!.contains(responder)
                for input in [three, shifted, caps] {
                    #expect((Self.action(input, responder, workspace) != nil) == allowed, "\(workspace) \(responder)")
                }
            }
        }
        #expect(Self.action(three, .textEditor, .develop) == nil, "the Exposure value field types the digit")
        #expect(Self.action(shifted, .textEditor, .library) == nil, "the filter field's field editor types the character")
    }

    @Test("T3: 6–9 toggle off only when the focused photo has the label; P/X/U and 0–5 are absolute")
    func toggles() throws {
        let red = PhotoMetadata(colorLabel: .red)
        let blue = PhotoMetadata(colorLabel: .blue)
        #expect(MetadataCommandPlanner.resolve(.toggleLabel(.red), focused: red) == .colorLabel(.none))
        #expect(MetadataCommandPlanner.resolve(.toggleLabel(.red), focused: blue) == .colorLabel(.red))
        #expect(MetadataCommandPlanner.resolve(.toggleLabel(.red), focused: nil) == .colorLabel(.red))
        #expect(MetadataCommandPlanner.resolve(.toggleLabel(.green), focused: .unmarked) == .colorLabel(.green))
        let three = MetadataValue.rating(try Rating(3))
        #expect(MetadataCommandPlanner.resolve(.set(three), focused: PhotoMetadata(rating: try Rating(3))) == three, "a repeated digit keeps the value")
        #expect(MetadataCommandPlanner.resolve(.set(.pick(.picked)), focused: PhotoMetadata(pick: .picked)) == .pick(.picked))
    }

    @Test("Chunks of at most the size, in order; duplicate targets removed in order")
    func chunksAndDistinct() {
        let items = Array(0..<10)
        #expect(MetadataCommandPlanner.chunks(items, size: 4).map(Array.init) == [[0, 1, 2, 3], [4, 5, 6, 7], [8, 9]])
        #expect(MetadataCommandPlanner.chunks(items, size: 500).count == 1)
        #expect(MetadataCommandPlanner.chunks([Int](), size: 4).isEmpty)
        let a = VariantID(), b = VariantID()
        #expect(MetadataCommandPlanner.distinct([a, b, a, b, a]) == [a, b])
    }
}
