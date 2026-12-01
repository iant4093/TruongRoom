import Foundation
import PhotoDomain
import Testing

/// S19c domain values (S19 brief sections 2.4, 4 and 6.1): descriptive sets and patches with
/// tri-state fields, keyword names and their uniqueness key (checked on the fixture list the
/// independent verifier also uses), the keyword tree, the Keywording field's syntax and how typed
/// paths resolve against existing keywords, templates and the file's own values.
@Suite("S19c domain values: descriptive sets, keywords, templates")
struct S19cDomainTests {
    static func id(_ number: Int) -> KeywordID {
        try! KeywordID(string: String(format: "c0000000-0000-4000-8000-%012d", number))
    }

    static func entry(_ number: Int, _ name: String, parent: Int? = nil, direct: Int = 0, inclusive: Int = 0, deleted: Bool = false) -> KeywordListEntry {
        KeywordListEntry(
            keyword: Keyword(id: id(number), parentID: parent.map(id), attributes: KeywordAttributes(name: name), isDeleted: deleted),
            directCount: direct, inclusiveCount: inclusive
        )
    }

    /// Places > Japan > Kyoto, Places > Japan > Osaka, Travel, Kyoto (a second one at the root).
    static let tree = KeywordTree(entries: [
        entry(1, "Places"), entry(2, "Japan", parent: 1), entry(3, "Kyoto", parent: 2, direct: 4, inclusive: 4), entry(4, "Osaka", parent: 2),
        entry(5, "Travel", direct: 2, inclusive: 2), entry(6, "Kyoto"), entry(7, "Gone", deleted: true),
    ])

    // MARK: Text, sets and patches

    @Test("Field text: NFC, trimmed, CR/LF as LF, a line break only in the caption, at most 2000 scalars")
    func textNormalization() throws {
        #expect(try DescriptiveText.normalized("  Cafe\u{301} \n", for: .title) == "Café")
        #expect(try DescriptiveText.normalized("one\r\ntwo\rthree", for: .caption) == "one\ntwo\nthree")
        #expect(try DescriptiveText.normalized("   ", for: .caption) == "", "an emptied field is the explicitly empty value")
        #expect(caughtPhotoError { _ = try DescriptiveText.normalized("one\ntwo", for: .title) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DescriptiveText.normalized("tab\there", for: .caption) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DescriptiveText.normalized(String(repeating: "x", count: 2001), for: .caption) }?.code == .invalidInput)
        #expect(try DescriptiveText.normalized(String(repeating: "写", count: 2000), for: .caption).unicodeScalars.count == 2000)
        #expect(!DescriptiveText.isValid("Cafe\u{301}", for: .title) && !DescriptiveText.isValid(" x", for: .title))
        #expect(DescriptiveField.panelOrder == [.title, .caption, .creator, .copyright, .sublocation, .city, .state, .country])
        #expect(Set(DescriptiveField.allCases).count == 8)
    }

    @Test("A set keeps keyword IDs distinct in byte order; a patch sets, clears, adds and removes; tri-state values")
    func setsAndPatches() throws {
        let (a, b, c) = (Self.id(1), Self.id(2), Self.id(3))
        let set = try DescriptiveSet(fields: [.title: "Kamo", .caption: ""], keywords: [c, a])
        #expect(set.keywords == [a, c] && !set.isEmpty && DescriptiveSet.empty.isEmpty)
        #expect(caughtPhotoError { _ = try DescriptiveSet(keywords: [a, a]) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DescriptiveSet(fields: [.title: " padded "]) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DescriptiveSet(keywords: (0..<513).map(Self.id)) }?.code == .invalidInput)

        let patch = try DescriptivePatch(set: [.creator: "Ada"], clear: [.caption], addKeywords: [b], removeKeywords: [c])
        let updated = try set.applying(patch)
        #expect(updated.fields == [.title: "Kamo", .creator: "Ada"] && updated.keywords == [a, b])
        #expect(!patch.holds(in: set) && patch.holds(in: updated), "applying twice changes nothing more")
        #expect(try DescriptiveSet.empty.applying(try DescriptivePatch(removeKeywords: [a])) == .empty)
        #expect(caughtPhotoError { _ = try DescriptivePatch() }?.code == .invalidInput, "an empty change")
        #expect(caughtPhotoError { _ = try DescriptivePatch(set: [.title: "x"], clear: [.title]) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DescriptivePatch(addKeywords: [a], removeKeywords: [a]) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try DescriptivePatch(addKeywords: [a, a]) }?.code == .invalidInput)

        // Absent: the file's value. Present: the catalog's, even when empty.
        let file: [DescriptiveField: String] = [.title: "File title", .caption: "File caption", .city: "Kyoto"]
        #expect(set.effective(.title, file: file) == DescriptiveValue(text: "Kamo", source: .catalog))
        #expect(set.effective(.caption, file: file) == DescriptiveValue(text: "", source: .catalog), "explicitly empty hides the file's value")
        #expect(set.effective(.city, file: file) == DescriptiveValue(text: "Kyoto", source: .file))
        #expect(set.effective(.country, file: file) == DescriptiveValue(text: "", source: .unset))
    }

    @Test("Labels name the step and its frozen count")
    func labels() throws {
        let caption = try DescriptivePatch(set: [.caption: "x"])
        let both = try DescriptivePatch(set: [.title: "x"], addKeywords: [Self.id(1)])
        let many = try DescriptivePatch(set: [.title: "x", .city: "y"], addKeywords: [Self.id(1)])
        #expect(DescriptiveLabels.step(caption) == "Caption" && DescriptiveLabels.step(both) == "Title and Keywords" && DescriptiveLabels.step(many) == "Metadata")
        #expect(DescriptiveLabels.batch("Caption", count: 20) == "Caption (20 Photos)" && DescriptiveLabels.batch("Caption", count: 1) == "Caption (1 Photo)")
        #expect(DescriptiveLabels.event("Caption", count: 1) == "Caption" && DescriptiveLabels.event("Caption", count: 20) == "Caption (batch of 20)")
        #expect(DescriptiveLabels.keywordDelete("Travel", photos: 0) == "Delete Keyword Travel")
        #expect(DescriptiveLabels.keywordDelete("Travel", photos: 20) == "Delete Keyword Travel (20 Photos)")
        #expect(DescriptiveLabels.bounded(String(repeating: "é", count: 200)).utf8.count <= 256)
        #expect(DescriptiveBatchKind.all.count == 6 && DescriptiveBatchKind.definitionKinds.contains(DescriptiveBatchKind.keywordDelete))
    }

    // MARK: Keyword names

    @Test("Keyword lookup keys equal the shared fixture list (NFC + case folding; also the import path rule)")
    func lookupKeysMatchTheSharedFixtureList() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/names/lookup-keys.json")
        let document = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entries = try #require(document["entries"] as? [[String: String]])
        #expect(entries.count >= 60)
        for entry in entries {
            let name = try #require(entry["name"]), expected = try #require(entry["lookup"])
            // Compared by scalars: Swift String equality would call canonically equivalent texts equal.
            #expect(Array(KeywordName.lookup(name).unicodeScalars) == Array(expected.unicodeScalars), "lookup of \(name.unicodeScalars.map { String($0.value, radix: 16) })")
            #expect(Array(ImportPaths.destinationKey(name).unicodeScalars) == Array(expected.unicodeScalars))
            #expect(Array(name.precomposedStringWithCanonicalMapping.unicodeScalars) == Array((entry["nfc"] ?? "").unicodeScalars))
        }
    }

    @Test("Names: NFC, trimmed, inner white space as one space, 1…256 scalars, no control characters; typed names hold no separators")
    func keywordNames() {
        #expect(KeywordName.normalized("  New   York \t") == "New York")
        #expect(KeywordName.normalized("Cafe\u{301}") == "Café")
        #expect(KeywordName.normalized("   ") == nil && KeywordName.normalized("a\u{1}b") == nil)
        #expect(KeywordName.normalized(String(repeating: "k", count: 256)) != nil && KeywordName.normalized(String(repeating: "k", count: 257)) == nil)
        #expect(KeywordName.isValid("Kyoto") && !KeywordName.isValid(" Kyoto") && !KeywordName.isValid("Cafe\u{301}") && !KeywordName.isValid(""))
        #expect(KeywordName.isTypable("Kyoto") && !KeywordName.isTypable("a,b") && !KeywordName.isTypable("a > b"))
        #expect(KeywordName.lookup("Straße") == KeywordName.lookup("STRASSE"))
        let valid = KeywordAttributes(name: "Japan", synonyms: ["Nippon", "日本"])
        #expect(valid.isValid)
        #expect(!KeywordAttributes(name: "Japan", synonyms: ["Nippon", "NIPPON"]).isValid, "synonyms are distinct by lookup key")
        #expect(!KeywordAttributes(name: "Japan", synonyms: (0..<65).map { "s\($0)" }).isValid)
        let state = KeywordState(id: Self.id(1), parentID: nil, attributes: valid, isDeleted: false)
        #expect(KeywordChange(before: nil, after: state).reverted == state.deleted(true), "an undone create is a tombstone, never a removed row")
        #expect(KeywordChange(before: state, after: state.deleted(true)).reverted == state)
    }

    // MARK: Tree

    @Test("The tree: parents before children, siblings by lookup key, tombstones left out, paths, subtrees and ancestry")
    func keywordTree() {
        let tree = Self.tree
        #expect(tree.rows.map { "\($0.depth):\($0.entry.keyword.name)" } == ["0:Kyoto", "0:Places", "1:Japan", "2:Kyoto", "2:Osaka", "0:Travel"])
        #expect(tree.count == 6 && tree.keyword(Self.id(7)) == nil)
        #expect(tree.rows.first { $0.id == Self.id(1) }?.hasChildren == true && tree.rows.first { $0.id == Self.id(5) }?.hasChildren == false)
        #expect(tree.path(of: Self.id(3)) == ["Places", "Japan", "Kyoto"] && tree.displayPath(of: Self.id(3)) == "Places > Japan > Kyoto")
        #expect(tree.child(of: Self.id(2), named: "KYOTO")?.id == Self.id(3) && tree.child(of: nil, named: "kyoto")?.id == Self.id(6))
        #expect(tree.keywords(named: "kyoto").count == 2 && tree.keywords(named: "Osaka").map(\.id) == [Self.id(4)])
        #expect(tree.subtree(of: Self.id(1)).map(\.name) == ["Places", "Japan", "Kyoto", "Osaka"])
        #expect(tree.isAncestor(Self.id(1), of: Self.id(3)) && tree.isAncestor(Self.id(3), of: Self.id(3)) && !tree.isAncestor(Self.id(3), of: Self.id(1)))
        #expect(tree.entry(Self.id(3))?.inclusiveCount == 4)
        // A live keyword whose parent is a tombstone is shown at the root, never hidden.
        let orphaned = KeywordTree(entries: [Self.entry(1, "Parent", deleted: true), Self.entry(2, "Child", parent: 1)])
        #expect(orphaned.rows.map { "\($0.depth):\($0.entry.keyword.name)" } == ["0:Child"])
        // A damaged cyclic chain terminates.
        let cyclic = KeywordTree(entries: [Self.entry(1, "A", parent: 2), Self.entry(2, "B", parent: 1)])
        #expect(cyclic.rows.isEmpty && cyclic.path(of: Self.id(1)).count <= KeywordTree.maximumDepth + 1)
    }

    // MARK: Keywording syntax and resolution

    @Test("Keywording text: commas separate entries, Parent > Child names a path; duplicates by key are dropped; bad input is named")
    func entryParser() {
        #expect(KeywordEntryParser.parse("Travel, Places > Japan >  Kyoto ,travel,") == .success([["Travel"], ["Places", "Japan", "Kyoto"]]))
        #expect(KeywordEntryParser.parse("  New   York ") == .success([["New York"]]))
        #expect(KeywordEntryParser.parse(" , ,") == .failure(.empty) && KeywordEntryParser.parse("") == .failure(.empty))
        #expect(KeywordEntryParser.parse("Travel, Places > > Kyoto") == .failure(.invalidName(entry: 2)))
        #expect(KeywordEntryParser.parse("Kyoto < Japan") == .failure(.unsupportedSeparator), "the child-first form is refused, never guessed")
        #expect(KeywordEntryParser.parse((0..<65).map { "k\($0)" }.joined(separator: ",")) == .failure(.tooManyEntries))
        #expect(KeywordEntryParser.parse((0..<34).map { "k\($0)" }.joined(separator: ">")) == .failure(.tooDeep(entry: 1)))
        #expect(KeywordEntryParser.completionPrefix("Travel, Places > Ky") == "Ky" && KeywordEntryParser.completionPrefix("Travel, ") == "")
        #expect(KeywordEntryParser.completionPrefix("tra") == "tra")
    }

    @Test("Typed paths resolve to existing keywords by lookup key and create only what is missing")
    func resolution() {
        let tree = Self.tree
        // An existing path, in another case: nothing is created.
        var result = KeywordResolution.resolve([["places", "JAPAN", "kyoto"]], in: tree)
        #expect(result.assign == [Self.id(3)] && result.create.isEmpty)
        // A single name: the root keyword of that name.
        result = KeywordResolution.resolve([["Kyoto"]], in: tree)
        #expect(result.assign == [Self.id(6)] && result.create.isEmpty)
        // A single name that exists once, deeper in the tree: that keyword.
        result = KeywordResolution.resolve([["osaka"]], in: tree)
        #expect(result.assign == [Self.id(4)] && result.create.isEmpty)
        // A new leaf under an existing path, and a new root: parents before children, shared between entries.
        result = KeywordResolution.resolve([["Places", "Japan", "Nara"], ["Places", "Korea", "Seoul"], ["Places", "Korea", "Busan"], ["Food"]], in: tree)
        #expect(result.create.map(\.name) == ["Nara", "Korea", "Seoul", "Busan", "Food"])
        #expect(result.create[0].parentID == Self.id(2) && result.create[1].parentID == Self.id(1))
        #expect(result.create[2].parentID == result.create[1].id && result.create[3].parentID == result.create[1].id && result.create[4].parentID == nil)
        #expect(result.assign == [result.create[0].id, result.create[2].id, result.create[3].id, result.create[4].id])
        // The same new keyword typed twice is one draft.
        result = KeywordResolution.resolve([["Food"], ["food"]], in: tree)
        #expect(result.create.count == 1 && result.assign == [result.create[0].id])
        #expect(KeywordResolution.resolve([], in: tree) == KeywordResolution(assign: [], create: []))
    }

    // MARK: Templates and file values

    @Test("A template body is a set to merge: its fields are set (an empty one explicitly empty), its keywords added")
    func templates() throws {
        let body = try MetadataTemplateBody(fields: [.copyright: "© 2026 Example", .creator: ""], keywords: [Self.id(2), Self.id(1)])
        let patch = try #require(try body.patch())
        #expect(patch.set == [.copyright: "© 2026 Example", .creator: ""] && patch.addKeywords == [Self.id(1), Self.id(2)] && patch.clear.isEmpty)
        #expect(try MetadataTemplateBody().patch() == nil && (try MetadataTemplateBody()).isEmpty)
        #expect(MetadataTemplate.normalizedName("  © Ada ") == "© Ada" && MetadataTemplate.nameKey("© ADA") == MetadataTemplate.nameKey("© ada"))
    }

    @Test("A file's own values are cleaned to the stored form; asset metadata stays version 1 without them and falls back when too large")
    func embeddedValuesAndAssetMetadata() throws {
        let embedded = EmbeddedDescriptive(
            fields: [.title: "  Golden\u{0} hour ", .caption: "one\r\ntwo\u{7}", .creator: "   ", .city: "Cafe\u{301}"],
            keywords: ["Travel", "travel", " Kyōto ", "a\u{1}b", ""]
        )
        #expect(embedded.fields == [.title: "Golden hour", .caption: "one\ntwo", .city: "Café"])
        #expect(embedded.keywords == ["Travel", "Kyōto", "ab"])
        #expect(EmbeddedDescriptive().isEmpty && EmbeddedDescriptive(fields: [.title: " "]).isEmpty)
        #expect(EmbeddedDescriptive.cleaned(String(repeating: "x", count: 3000), for: .caption)?.unicodeScalars.count == 2000)

        func metadata(_ embedded: EmbeddedDescriptive?) -> SourceImageMetadata {
            SourceImageMetadata(
                width: 6960, height: 4640, orientation: 1, orientationInvalid: false, captureTime: 1, captureOffset: nil, make: "Canon",
                model: "Canon EOS R7", lensModel: nil, lensMake: nil, focalLength: nil, fNumber: nil, exposureTime: nil, iso: 100,
                typeIdentifier: "com.canon.cr3-raw-image", embedded: embedded
            )
        }
        let plain = try AssetMetadataEncoding.encode(metadata(nil), originalFileName: "IMG_1.CR3")
        #expect(try AssetMetadataEncoding.encode(metadata(EmbeddedDescriptive()), originalFileName: "IMG_1.CR3") == plain, "no descriptive values: the version 1 bytes exactly")
        #expect(String(decoding: plain, as: UTF8.self).contains(#""v":1"#))
        let rich = String(decoding: try AssetMetadataEncoding.encode(metadata(embedded), originalFileName: "IMG_1.CR3"), as: UTF8.self)
        #expect(rich.contains(#""v":2"#) && rich.contains(#""title":"Golden hour""#) && rich.contains(#""keywords":["Travel","Kyōto","ab"]"#))
        #expect(!rich.contains("creator"), "an absent value has no key")
        // Too many keywords for 16 KiB: the fields are kept, the keywords left out; an import never fails for it.
        let many = EmbeddedDescriptive(fields: [.title: "T"], keywords: (0..<512).map { "keyword number \($0) with a long name to fill the space" })
        let trimmed = String(decoding: try AssetMetadataEncoding.encode(metadata(many), originalFileName: "IMG_1.CR3"), as: UTF8.self)
        #expect(trimmed.utf8.count <= AssetMetadataEncoding.maximumByteCount && trimmed.contains(#""title":"T""#) && !trimmed.contains("keywords"))
        // Fields alone over 16 KiB (four-byte scalars): the version 1 bytes.
        let huge = EmbeddedDescriptive(fields: Dictionary(uniqueKeysWithValues: DescriptiveField.allCases.map { ($0, String(repeating: "𝒳", count: 2000)) }))
        #expect(try AssetMetadataEncoding.encode(metadata(huge), originalFileName: "IMG_1.CR3") == plain)
    }
}
