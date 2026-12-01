import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S19c: what the Metadata, Keywording and Keyword List panels show and what each action means
/// (S19 brief section 4): mixed values, the file's values, a commit as one patch or nothing,
/// keyword checkboxes resolved against the focused photo, and typed keywords.
@Suite("S19c panel model: mixed values, commits, keyword toggles and entries")
struct S19cPanelModelTests {
    static func entry(_ id: KeywordID, _ name: String, _ parent: KeywordID? = nil) -> KeywordListEntry {
        KeywordListEntry(keyword: Keyword(id: id, parentID: parent, attributes: KeywordAttributes(name: name)), directCount: 0, inclusiveCount: 0)
    }

    @Test("Rows: one value, ‹mixed› as the placeholder of an empty field, and the file's value marked \"from file\"")
    func rows() {
        let summary = DescriptiveSelectionSummary(photoCount: 20, fields: [
            .title: .same(DescriptiveValue(text: "Kamo", source: .catalog)), .caption: .mixed,
            .creator: .same(DescriptiveValue(text: "A. Photographer", source: .file)),
        ], keywordCounts: [:])
        let rows = MetadataPanelModel.rows(summary)
        #expect(rows.map(\.field) == DescriptiveField.panelOrder)
        let title = rows[0], caption = rows[1], creator = rows[2], copyright = rows[3]
        #expect(title.text == "Kamo" && !title.isMixed && !title.isFromFile && title.accessibilityValue == "Kamo" && title.placeholder == "")
        #expect(caption.text == "" && caption.isMixed && caption.placeholder == "‹mixed›" && caption.accessibilityValue == "mixed")
        #expect(creator.isFromFile && creator.accessibilityValue == "from file: A. Photographer")
        #expect(copyright.text == "" && !copyright.isMixed && copyright.accessibilityValue == "empty")
        #expect(MetadataPanelModel.rows(.empty).allSatisfy { $0.text.isEmpty && !$0.isMixed })
    }

    @Test("A commit is one patch, or nothing when the text is what the photos already show; a mixed field left empty changes nothing")
    func commits() throws {
        let same = MetadataPanelModel.FieldRow(field: .caption, text: "Trip", isMixed: false, isFromFile: false)
        #expect(MetadataPanelModel.commit(same, typed: "Trip") == .unchanged)
        #expect(MetadataPanelModel.commit(same, typed: "  Trip \n") == .unchanged, "white space around the text is not a change")
        #expect(MetadataPanelModel.commit(same, typed: "Trip\nDay 2") == .patch(try DescriptivePatch(set: [.caption: "Trip\nDay 2"])))
        #expect(MetadataPanelModel.commit(same, typed: "") == .patch(try DescriptivePatch(set: [.caption: ""])), "emptied: explicitly empty")
        let mixed = MetadataPanelModel.FieldRow(field: .title, text: "", isMixed: true, isFromFile: false)
        #expect(MetadataPanelModel.commit(mixed, typed: "") == .unchanged && MetadataPanelModel.commit(mixed, typed: "   ") == .unchanged)
        #expect(MetadataPanelModel.commit(mixed, typed: "One title") == .patch(try DescriptivePatch(set: [.title: "One title"])))
        // The file's value typed again makes it the catalog's own value? No: nothing changes.
        let fromFile = MetadataPanelModel.FieldRow(field: .creator, text: "A. Photographer", isMixed: false, isFromFile: true)
        #expect(MetadataPanelModel.commit(fromFile, typed: "A. Photographer") == .unchanged)
        #expect(MetadataPanelModel.commit(fromFile, typed: "") == .patch(try DescriptivePatch(set: [.creator: ""])), "emptying hides the file's value")
        if case .invalid(let message) = MetadataPanelModel.commit(mixed, typed: "a\nb") {
            #expect(message.contains("Title"))
        } else {
            Issue.record("a line break in a title must be refused")
        }
        #expect(MetadataPanelModel.clear(.title) == (try DescriptivePatch(set: [.title: ""])))
        #expect(MetadataPanelModel.revertToFile(.title) == (try DescriptivePatch(clear: [.title])))
    }

    @Test("Keyword checkboxes: on all, on some, off; a click is resolved against the focused photo; the Keywording text marks partial keywords")
    func keywordChecks() throws {
        let (kyoto, travel, family, gone) = (KeywordID(), KeywordID(), KeywordID(), KeywordID())
        let tree = KeywordTree(entries: [Self.entry(kyoto, "Kyoto"), Self.entry(travel, "Travel"), Self.entry(family, "Family")])
        let summary = DescriptiveSelectionSummary(photoCount: 20, fields: [:], keywordCounts: [kyoto: 20, travel: 15, gone: 3])
        #expect(MetadataPanelModel.check(kyoto, in: summary) == .on && MetadataPanelModel.check(travel, in: summary) == .mixed)
        #expect(MetadataPanelModel.check(family, in: summary) == .off && MetadataPanelModel.check(kyoto, in: .empty) == .off)
        #expect(MetadataPanelModel.KeywordCheck.mixed.accessibilityValue == "on some selected photos")
        #expect(MetadataPanelModel.keywordText(summary, tree: tree) == "Kyoto, Travel*", "a keyword the list does not know is not named")
        #expect(MetadataPanelModel.keywordText(.empty, tree: tree) == "")
        #expect(summary.keywords(onAll: true) == [kyoto] && Set(summary.keywords(onAll: false)) == [travel, gone])
        let add = try #require(MetadataPanelModel.toggle(travel, focusedCarries: false))
        let remove = try #require(MetadataPanelModel.toggle(travel, focusedCarries: true))
        let expectedAdd = try DescriptivePatch(addKeywords: [travel])
        let expectedRemove = try DescriptivePatch(removeKeywords: [travel])
        #expect(add == expectedAdd && remove == expectedRemove)
        #expect(MetadataPanelModel.keywordStep(add, tree: tree) == "Add Keyword Travel" && MetadataPanelModel.keywordStep(remove, tree: tree) == "Remove Keyword Travel")
        #expect(MetadataPanelModel.keywordStep(try DescriptivePatch(addKeywords: [travel, kyoto]), tree: tree) == "Keywords")
    }

    @Test("Typed keywords: existing ones are assigned, missing ones are created first; bad input is explained")
    func keywordEntry() throws {
        let (places, japan, travel) = (KeywordID(), KeywordID(), KeywordID())
        let tree = KeywordTree(entries: [Self.entry(places, "Places"), Self.entry(japan, "Japan", places), Self.entry(travel, "Travel")])
        guard case .add(let patch, let create) = MetadataPanelModel.entry("travel, Places > Japan > Kyoto", tree: tree) else {
            Issue.record("the entry must be accepted")
            return
        }
        #expect(create.map(\.name) == ["Kyoto"] && create[0].parentID == japan)
        #expect(Set(patch.addKeywords) == [travel, create[0].id] && patch.removeKeywords.isEmpty && patch.set.isEmpty)
        #expect(MetadataPanelModel.keywordStep(try DescriptivePatch(addKeywords: [create[0].id]), tree: tree, created: create) == "Add Keyword Kyoto")
        func message(_ text: String) -> String? {
            if case .invalid(let message) = MetadataPanelModel.entry(text, tree: tree) { return message }
            return nil
        }
        #expect(message(" , ") == "Type one or more keywords, separated by commas")
        #expect(message("Travel, > Kyoto")?.hasPrefix("Keyword 2 is not a valid name") == true)
        #expect(message("Kyoto < Japan") == "Write a hierarchy parent first: Places > Japan > Kyoto")
    }

    @Test("A template's change and its step name; an empty template applies nothing")
    func templateApply() throws {
        let keyword = KeywordID()
        let body = try MetadataTemplateBody(fields: [.copyright: "© 2026 Example", .creator: ""], keywords: [keyword])
        let template = MetadataTemplate(id: MetadataTemplateID(), name: "© Example", version: 1, body: body, bodyHash: FakeDigester.digest(Data("x".utf8)))
        let (patch, step) = try #require(MetadataPanelModel.apply(template))
        #expect(step == "Template © Example" && patch.set == [.copyright: "© 2026 Example", .creator: ""] && patch.addKeywords == [keyword])
        let empty = MetadataTemplate(id: MetadataTemplateID(), name: "Empty", version: 1, body: try MetadataTemplateBody(), bodyHash: FakeDigester.digest(Data()))
        #expect(MetadataPanelModel.apply(empty) == nil)
    }

    /// ADR-115 area review finding 2: keywords deleted since the template was saved are left out and counted.
    @Test("Applying a template against the live keywords leaves deleted keywords out and counts them; nothing left is no change")
    func templateApplyLiveKeywords() throws {
        let live = Keyword(id: KeywordID(), parentID: nil, attributes: KeywordAttributes(name: "Family"))
        let tree = KeywordTree(entries: [KeywordListEntry(keyword: live, directCount: 0, inclusiveCount: 0)])
        let gone = KeywordID()
        let body = try MetadataTemplateBody(fields: [.copyright: "© 2026 Example"], keywords: [gone, live.id])
        let template = MetadataTemplate(id: MetadataTemplateID(), name: "Trip", version: 1, body: body, bodyHash: FakeDigester.digest(Data("t".utf8)))
        let application = MetadataPanelModel.apply(template, liveIn: tree)
        #expect(application.droppedKeywords == 1 && application.step == "Template Trip")
        #expect(application.patch?.addKeywords == [live.id] && application.patch?.set == [.copyright: "© 2026 Example"])
        #expect(MetadataPanelModel.apply(template, liveIn: .empty).patch?.addKeywords == [])
        let keywordsOnly = MetadataTemplate(id: MetadataTemplateID(), name: "Tags", version: 1, body: try MetadataTemplateBody(keywords: [gone]),
                                            bodyHash: FakeDigester.digest(Data("k".utf8)))
        let nothing = MetadataPanelModel.apply(keywordsOnly, liveIn: tree)
        #expect(nothing.patch == nil && nothing.droppedKeywords == 1)
        #expect(DescriptiveLabels.templateDroppedKeywords(1) == "1 keyword of the template was deleted and is not applied")
    }
}
