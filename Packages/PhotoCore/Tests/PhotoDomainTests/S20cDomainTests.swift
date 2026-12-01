import Foundation
import Testing
@testable import PhotoDomain

/// S20c pure rules (S20 brief sections 4.3 and 5; ADR-051): copy names, labels, badges, the stack
/// display rule, the stack planner and its refusals, the export stem, and the Library op kinds.
@Suite("S20c domain: copy names, badges, stack display and planning")
struct S20cDomainTests {
    static func ids(_ count: Int) -> [VariantID] {
        (0..<count).map { VariantID(uuid: UUID(uuid: (UInt8($0 + 1), 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 0))) }
    }

    @Test("Copy names: the smallest unused 'Copy N' of the asset; typed names normalized (NFC, trimmed, 1…256, no control characters)")
    func copyNames() {
        #expect(VirtualCopyNames.next(used: [""]) == "Copy 1")
        #expect(VirtualCopyNames.next(used: ["", "Copy 1", "Copy 3"]) == "Copy 2")
        var used: Set<String> = [""]
        for expected in (1...12).map({ "Copy \($0)" }) {
            let label = VirtualCopyNames.next(used: used)
            #expect(label == expected)
            used.insert(label)
        }
        #expect(VirtualCopyNames.next(used: ["", "B&W"]) == "Copy 1", "a renamed copy frees its number")
        #expect(VirtualCopyNames.normalized("  B&W  ") == "B&W")
        #expect(VirtualCopyNames.normalized("e\u{301}") == "\u{e9}")
        #expect(VirtualCopyNames.normalized("   ") == nil && VirtualCopyNames.normalized("a\tb") == nil)
        #expect(VirtualCopyNames.normalized(String(repeating: "x", count: 257)) == nil)
        #expect(VirtualCopyNames.normalized(String(repeating: "x", count: 256))?.count == 256)
    }

    @Test("Labels: history 'Virtual Copy of <file>', Create Virtual Copy / Copies (N Photos), the removal question names the copies (U20-7)")
    func labels() {
        #expect(VirtualCopyLabels.history(fileName: "IMG_0042.CR3") == "Virtual Copy of IMG_0042.CR3")
        #expect(VirtualCopyLabels.create(count: 1) == "Create Virtual Copy")
        #expect(VirtualCopyLabels.create(count: 12) == "Create Virtual Copies (12 Photos)")
        #expect(VirtualCopyLabels.rename(from: "Copy 1", to: "B&W") == "Rename Virtual Copy “Copy 1” to “B&W”")
        #expect(VirtualCopyLabels.removalQuestion(fileName: "IMG_0042.CR3", photos: 1, copies: 2)
                == "Remove IMG_0042.CR3 and its 2 virtual copies from the catalog?")
        #expect(VirtualCopyLabels.removalQuestion(fileName: "IMG_0042.CR3", photos: 1, copies: 1) == "Remove IMG_0042.CR3 and its virtual copy from the catalog?")
        #expect(VirtualCopyLabels.removalQuestion(fileName: nil, photos: 3, copies: 4) == "Remove 3 photos and 4 virtual copies from the catalog?")
        #expect(VirtualCopyLabels.removalQuestion(fileName: nil, photos: 3, copies: 0) == "Remove 3 photos from the catalog?")
        #expect(StackLabels.group(count: 5) == "Group into Stack (5 Photos)")
        #expect(StackLabels.move(up: true) == "Move Up in Stack" && StackLabels.collapse(false) == "Expand Stack")
    }

    @Test("Badges: glyph and text, never color only; a copy, a master with copies, collapsed / expanded / flat stack members")
    func badges() {
        let stack = StackID()
        #expect(VariantBadges.badge(label: "", isCopy: false, variantCount: 1, stack: nil, flat: false) == nil)
        #expect(VariantBadges.badge(label: "Copy 1", isCopy: true, variantCount: 3, stack: nil, flat: false)?.text == "⧉ Copy 1")
        #expect(VariantBadges.badge(label: "Copy 1", isCopy: true, variantCount: 3, stack: nil, flat: false)?.accessibility == "virtual copy Copy 1")
        #expect(VariantBadges.badge(label: "", isCopy: false, variantCount: 3, stack: nil, flat: false)?.text == "⧉ 1/3")
        let collapsedTop = StackMembership(stack: stack, liveIndex: 0, liveCount: 3, collapsed: true)
        #expect(VariantBadges.badge(label: "", isCopy: false, variantCount: 1, stack: collapsedTop, flat: false)?.text == "▤ 3")
        #expect(VariantBadges.badge(label: "", isCopy: false, variantCount: 1, stack: collapsedTop, flat: false)?.accessibility == "stack of 3, collapsed")
        let expanded = StackMembership(stack: stack, liveIndex: 1, liveCount: 3, collapsed: false)
        #expect(VariantBadges.badge(label: "", isCopy: false, variantCount: 1, stack: expanded, flat: false)?.text == "▤ 2 of 3")
        #expect(VariantBadges.badge(label: "", isCopy: false, variantCount: 1, stack: expanded, flat: true)?.text == "▤ 2/3")
        let inactive = StackMembership(stack: stack, liveIndex: 0, liveCount: 1, collapsed: true)
        #expect(VariantBadges.badge(label: "", isCopy: false, variantCount: 1, stack: inactive, flat: false) == nil, "one live member is no stack")
    }

    @Test("Stack display: members together at the top's place in stack order; collapsed shows the top only; unstacked photos keep their places")
    func display() {
        let v = Self.ids(6)
        let s1 = StackID()
        let ordered = [v[0], v[1], v[2], v[3], v[4], v[5]]
        // Stack [v4 (top), v1, v3] collapsed: v4's place shows v4 only.
        var members: [VariantID: StackDisplayMember] = [
            v[4]: StackDisplayMember(stack: s1, position: 0, collapsed: true), v[1]: StackDisplayMember(stack: s1, position: 1, collapsed: true),
            v[3]: StackDisplayMember(stack: s1, position: 2, collapsed: true),
        ]
        #expect(StackDisplay.arrange(ordered, members: members) == [v[0], v[2], v[4], v[5]])
        for key in members.keys { members[key] = StackDisplayMember(stack: s1, position: members[key]!.position, collapsed: false) }
        #expect(StackDisplay.arrange(ordered, members: members) == [v[0], v[2], v[4], v[1], v[3], v[5]])
        // A descending order is the same rule: the group sits at the top's place.
        #expect(StackDisplay.arrange(ordered.reversed(), members: members) == [v[5], v[4], v[1], v[3], v[2], v[0]])
        // The top not in the list (another source): the lowest position present anchors.
        #expect(StackDisplay.arrange([v[0], v[1], v[3]], members: members) == [v[0], v[1], v[3]])
        #expect(StackDisplay.arrange(ordered, members: [:]) == ordered)
    }

    static func snapshot(_ members: [VariantID], removed: Set<VariantID> = [], collapsed: Bool = true, id: StackID = StackID()) -> StackSnapshot {
        StackSnapshot(state: StackState(stack: id, collapsed: collapsed, members: members), live: Set(members).subtracting(removed), createdSequence: 1)
    }

    @Test("Group: the top is the active photo, then the selection, then absorbed stacks' live members, dormant rows last; refusals")
    func group() throws {
        let v = Self.ids(6)
        let old = Self.snapshot([v[3], v[4], v[5]], removed: [v[5]])
        let new = StackID()
        let change = try StackPlanner.group(selected: [v[0], v[1], v[3]], top: v[1], existing: [old], newStack: new)
        #expect(change.before == [old.state])
        #expect(change.after == [StackState(stack: new, collapsed: true, members: [v[1], v[0], v[3], v[4], v[5]])])
        #expect(throws: StackRefusal.needsTwoPhotos) { try StackPlanner.group(selected: [v[0]], top: v[0], existing: [], newStack: new) }
        let big = (0..<StackLimits.maximumMembers).map { _ in VariantID() }
        #expect(throws: StackRefusal.tooManyPhotos) { try StackPlanner.group(selected: big + [v[0]], top: nil, existing: [], newStack: new) }
        // A top outside the selection: the first selected photo.
        #expect(try StackPlanner.group(selected: [v[2], v[0]], top: v[5], existing: [], newStack: new).after.first?.members == [v[2], v[0]])
    }

    @Test("Unstack, remove (dissolving below two live members), move to top, move up/down, and their refusals")
    func otherPlans() throws {
        let v = Self.ids(4)
        let stack = Self.snapshot([v[0], v[1], v[2]])
        #expect(try StackPlanner.unstack(selected: [v[1]], existing: [stack]) == StackChange(before: [stack.state], after: []))
        #expect(throws: StackRefusal.notStacked) { try StackPlanner.unstack(selected: [v[3]], existing: [stack]) }
        #expect(try StackPlanner.remove(selected: [v[1]], existing: [stack]).after.first?.members == [v[0], v[2]])
        #expect(try StackPlanner.remove(selected: [v[1], v[2]], existing: [stack]).after.isEmpty, "one photo left: dissolved")
        #expect(try StackPlanner.moveToTop(v[2], existing: [stack]).after.first?.members == [v[2], v[0], v[1]])
        #expect(throws: StackRefusal.alreadyTop) { try StackPlanner.moveToTop(v[0], existing: [stack]) }
        #expect(try StackPlanner.move(v[0], by: 1, existing: [stack]).after.first?.members == [v[1], v[0], v[2]])
        #expect(throws: StackRefusal.atEnd) { try StackPlanner.move(v[2], by: 1, existing: [stack]) }
        // Moves skip dormant rows: v1 removed, so v0 swaps with v2.
        let dormant = Self.snapshot([v[0], v[1], v[2]], removed: [v[1]])
        #expect(try StackPlanner.move(v[0], by: 1, existing: [dormant]).after.first?.members == [v[2], v[1], v[0]])
        #expect(throws: StackRefusal.notStacked) { try StackPlanner.moveToTop(v[0], existing: [Self.snapshot([v[0], v[1]], removed: [v[1]])]) }
    }

    @Test("Export stem {originalStem}-{variantLabel} for copies, the plain stem for masters; descriptors name copies")
    func exportStem() {
        #expect(OutputNaming.variantStem(originalStem: "IMG_0042", variantLabel: "") == "IMG_0042")
        #expect(OutputNaming.variantStem(originalStem: "IMG_0042", variantLabel: "Copy 1") == "IMG_0042-Copy 1")
        #expect(OutputNaming.candidate(stem: OutputNaming.variantStem(originalStem: "IMG_0042", variantLabel: "B/W"), suffix: 1, fileExtension: "jpg")
                == "IMG_0042-B_W.jpg", "the label is sanitized with the stem")
    }

    @Test("Op kinds: copies and stacking are on the Library undo list, collapse is not; command kind variant.createCopy; payloads without S20c fields keep their bytes")
    func opKinds() throws {
        #expect(LibraryOpKind.undoable.isSuperset(of: [LibraryOpKind.variantCreate, LibraryOpKind.variantRename, LibraryOpKind.stackGroup,
                                                      LibraryOpKind.stackUnstack, LibraryOpKind.stackRemove, LibraryOpKind.stackMoveToTop, LibraryOpKind.stackMove]))
        #expect(!LibraryOpKind.undoable.contains(LibraryOpKind.stackSetCollapsed) && LibraryOpKind.all.contains(LibraryOpKind.stackSetCollapsed))
        #expect(LibraryOpKind.itemKinds.contains(LibraryOpKind.variantCreate) && !LibraryOpKind.itemKinds.contains(LibraryOpKind.stackGroup))
        #expect(LibraryOpKind.commandKind(LibraryOpKind.variantCreate) == "variant.createCopy")
        #expect(LibraryOpKind.commandKind(LibraryOpKind.stackGroup) == "stack.group")
        let plain = String(decoding: try CanonicalJSON.encode(LibraryOpPayload(chunks: 1, collection: nil)), as: UTF8.self)
        #expect(plain == #"{"chunks":1,"v":1}"#)
        var stacked = LibraryOpPayload()
        stacked.stack = StackID()
        stacked.collapsed = false
        #expect(stacked.subjectBytes == stacked.stack?.networkOrderBytes)
        let result = String(decoding: try CanonicalJSON.encode(LibraryOpChunkResult(opID: LibraryOpID(), chunkIndex: 0, sequence: 1, outcome: nil, items: [])),
                            as: UTF8.self)
        #expect(!result.contains("created"), "results of earlier kinds keep their bytes")
    }

    @Test("The virtualCopy rule condition validates and never depends on head state")
    func ruleCondition() throws {
        let rule = LibraryRule(match: .all, rules: [.condition(.virtualCopy(true))])
        try rule.validate()
        #expect(!rule.dependsOnHeadState)
    }
}
