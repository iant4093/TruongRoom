import Foundation
import Testing
import PhotoDomain

/// S21e domain tests (C19-16; S21 brief 5.5): which catalog fields each metadata policy writes,
/// how keywords are flattened by their export flags, what an output does about one field
/// (the catalog's value, the original's, nothing), the bounds, the `{title}` filename token, and
/// that settings and provenance bytes of an export the catalog adds nothing to are unchanged.
@Suite("S21e catalog metadata in exports: policy matrix, keyword flattening, effective values, {title}")
struct S21eExportDescriptiveTests {
    static func keyword(_ name: String, parent: Keyword? = nil, synonyms: [String] = [], include: Bool = true, parents: Bool = true,
                        exportSynonyms: Bool = true, deleted: Bool = false, person: Bool = false) -> Keyword {
        Keyword(id: KeywordID(), parentID: parent?.id,
                attributes: KeywordAttributes(name: name, synonyms: synonyms, includeOnExport: include, exportParents: parents,
                                              exportSynonyms: exportSynonyms, isPerson: person),
                isDeleted: deleted)
    }

    // MARK: Policy matrix

    @Test("Policy × field: None writes nothing; the default writes creator and copyright only; All supported adds title and caption, location only without Exclude location, keywords only with the Keywords choice")
    func policyMatrix() {
        let none = ExportMetadataSettings(policy: .requiredOnly)
        let standard = ExportMetadataSettings()
        let all = ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: true, excludeLocation: false)
        let allNoLocation = ExportMetadataSettings(policy: .allSupported, keywords: true, ratingLabel: false, excludeLocation: true)
        #expect(ExportDescriptivePolicy.fields(none).isEmpty && !ExportDescriptivePolicy.writesKeywords(none))
        #expect(ExportDescriptivePolicy.fields(standard) == [.creator, .copyright] && !ExportDescriptivePolicy.writesKeywords(standard))
        #expect(ExportDescriptivePolicy.fields(all) == Set(DescriptiveField.allCases), "every field, the location text included")
        #expect(!ExportDescriptivePolicy.writesKeywords(all), "keywords are a separate choice, off in the policy's defaults")
        #expect(ExportDescriptivePolicy.fields(allNoLocation) == [.title, .caption, .creator, .copyright],
                "Exclude location also keeps the catalog's city, state, country and sublocation out (ADR-052 item 2)")
        #expect(ExportDescriptivePolicy.writesKeywords(allNoLocation))
        #expect(ExportDescriptivePolicy.locationFields == [.sublocation, .city, .state, .country])
        // A keywords flag outside All supported never writes keywords (and such settings do not validate).
        let stray = ExportMetadataSettings(policy: .copyrightAndCapture, keywords: true)
        #expect(!ExportDescriptivePolicy.writesKeywords(stray))
        // `with(metadata:)` normalizes (a policy other than All supported keeps only its defaults), so the stray flag is
        // judged on settings built exactly as given (the decoders' path).
        let d = ExportSettings.jpegDefault
        let unnormalized = ExportSettings(format: d.format, bitDepth: d.bitDepth, colorSpace: d.colorSpace, qualityPercent: d.qualityPercent,
                                          lossless: d.lossless, effort: d.effort, tiffCompression: d.tiffCompression, metadata: stray)
        #expect(unnormalized.validationFailure()?.code == .invalidInput)
        #expect(ExportSettings.jpegDefault.with(metadata: stray).metadata == ExportMetadataSettings(policy: .copyrightAndCapture),
                "the editing path drops the stray flag")
        #expect(ExportSettings.jpegDefault.with(metadata: allNoLocation).validationFailure() == nil)
    }

    @Test("The Export workspace's sentence per policy says what is written and what is not")
    func summaries() {
        let none = ExportDescriptivePolicy.summary(ExportMetadataSettings(policy: .requiredOnly))
        #expect(none.hasPrefix("No title, caption, creator, copyright or keywords"))
        let standard = ExportDescriptivePolicy.summary(ExportMetadataSettings())
        #expect(standard.contains("Creator and copyright") && standard.contains("Title, caption and keywords are not written"))
        let all = ExportDescriptivePolicy.summary(.defaults(for: .allSupported))
        #expect(all.contains("location text") && all.contains("Keywords are not written."))
        let chosen = ExportDescriptivePolicy.summary(ExportMetadataSettings(policy: .allSupported, keywords: true, excludeLocation: true))
        #expect(!chosen.contains("location text") && chosen.contains("flat list and as a hierarchy"))
        for text in [none, standard, all, chosen] { #expect(!text.contains("not exported in this build")) }
        // Over-long values: said under every policy that writes catalog values, and only there.
        let overLong = "A value that is too long to write is left out and noted on the exported item."
        #expect(ExportDescriptivePolicy.overLongSentence == overLong)
        #expect(standard.hasSuffix(overLong) && all.hasSuffix(overLong) && chosen.hasSuffix(overLong) && !none.contains("too long"))
    }

    @Test("IPTC-IIM dataset bounds per field (IIM 4.2 record 2): a value fits up to its dataset's octets, one byte more does not; the note names the field")
    func iimBounds() {
        let expected: [(DescriptiveField, Int, String)] = [
            (.title, 64, "title"), (.caption, 2000, "caption"), (.creator, 32, "creator"), (.copyright, 128, "copyright"),
            (.sublocation, 32, "sublocation"), (.city, 32, "city"), (.state, 32, "state"), (.country, 64, "country"),
        ]
        #expect(expected.map(\.0) == DescriptiveField.panelOrder, "every field has a bound")
        for (field, bound, name) in expected {
            #expect(ExportDescriptiveLimits.maximumIIMBytes(for: field) == bound, "\(field)")
            #expect(ExportDescriptiveLimits.fitsIIM(String(repeating: "a", count: bound), for: field))
            #expect(!ExportDescriptiveLimits.fitsIIM(String(repeating: "a", count: bound + 1), for: field))
            #expect(ExportDescriptiveLimits.xmpOnlyNote(for: field) == "\(name): XMP only, too long for IIM")
        }
        // Bytes, not characters: eleven CJK characters are 33 bytes, over a 32-byte dataset.
        #expect(!ExportDescriptiveLimits.fitsIIM(String(repeating: "京", count: 11), for: .city))
        #expect(ExportDescriptiveLimits.fitsIIM(String(repeating: "京", count: 10), for: .city))
        #expect(ExportDescriptiveLimits.maximumIIMKeywordBytes == 64)
        #expect(ExportDescriptiveLimits.keywordsXMPOnlyNote == "keywords: XMP only, too long for IIM")
        #expect(ExportDescriptiveLimits.captionXMPOnlyNote == ExportDescriptiveLimits.xmpOnlyNote(for: .caption))
        #expect(ExportDescriptiveLimits.metadataNotWrittenReason("Title") == "metadata could not be written: Title")
    }

    @Test("The not-written note of a completed item: one format written and read back (after a durability note too); no note, no entries")
    func notWrittenNoteFormat() {
        let entries = ["Title (longer than 1,024 bytes)", "keywords: over the export size bound",
                       "keyword hierarchy: not written without the keyword list"]
        let text = ExportNotWrittenNote.text(entries)
        #expect(text == "Not written: Title (longer than 1,024 bytes); keywords: over the export size bound; "
            + "keyword hierarchy: not written without the keyword list.")
        #expect(ExportNotWrittenNote.entries(in: text) == entries && ExportNotWrittenNote.note(in: text) == text)
        let afterDurability = "The folder could not be synced. " + (text ?? "")
        #expect(ExportNotWrittenNote.entries(in: afterDurability) == entries && ExportNotWrittenNote.note(in: afterDurability) == text)
        #expect(ExportNotWrittenNote.text([]) == nil)
        for detail in [nil, "", "The folder could not be synced.", "Not written: .", "Not written: Title (longer than 1,024 bytes)"] as [String?] {
            #expect(ExportNotWrittenNote.entries(in: detail).isEmpty && ExportNotWrittenNote.note(in: detail) == nil, "\(detail ?? "nil")")
        }
        // Every reason the export records is one entry: none holds the separator.
        let names = ["Title", "Caption", "Creator", "Copyright", "Sublocation", "City", "State", "Country"]
        let reasons = zip(names, DescriptiveField.panelOrder).map { "\($0) (\(ExportDescriptiveLimits.boundText(for: $1)))" }
            + [ExportDescriptiveLimits.keywordsOverBoundNote, ExportDescriptiveLimits.hierarchyOverBoundNote,
               ExportDescriptiveLimits.hierarchyWithoutKeywordsNote]
        #expect(reasons.allSatisfy { !$0.contains("; ") })
        #expect(ExportNotWrittenNote.entries(in: ExportNotWrittenNote.text(reasons)) == reasons)
        #expect(ExportNotWrittenNote.countText(1) == "1 metadata note" && ExportNotWrittenNote.countText(3) == "3 metadata notes")
    }

    @Test("B1-J: the IPTC-IIM line of an item: one line, its wording per case, stored after the not-written note and read back as one entry (after a durability note too)")
    func iptcLineFormat() {
        #expect(ExportIPTCNote.text(omitted: [], keywordsWritten: 75, keywordsTotal: 1024, keywordTooLong: false)
            == "IPTC keywords limited to 75; full list in XMP")
        #expect(ExportIPTCNote.text(omitted: [], keywordsWritten: 0, keywordsTotal: 3, keywordTooLong: true)
            == "IPTC keywords not written (too long); full list in XMP")
        #expect(ExportIPTCNote.text(omitted: ExportIPTCNote.names([.caption, .title]), keywordsWritten: 0, keywordsTotal: 0, keywordTooLong: false)
            == "IPTC title, caption not written (too long); full values in XMP")
        #expect(ExportIPTCNote.text(omitted: ["title"], keywordsWritten: 3, keywordsTotal: 4, keywordTooLong: true)
            == "IPTC title not written (too long), keywords limited to 3; full values in XMP")
        #expect(ExportIPTCNote.names([.country], countryCode: true) == ["country", "country code"])
        #expect(ExportIPTCNote.text(omitted: [], keywordsWritten: 4, keywordsTotal: 4, keywordTooLong: false) == nil)
        let line = "IPTC keywords limited to 75; full list in XMP"
        let alone = ExportNotWrittenNote.text([], iptc: line)
        #expect(alone == line + ".")
        #expect(ExportNotWrittenNote.entries(in: alone) == [line] && ExportNotWrittenNote.note(in: alone) == alone)
        let both = ExportNotWrittenNote.text(["Title (longer than 1,024 bytes)"], iptc: line)
        #expect(both == "Not written: Title (longer than 1,024 bytes). " + line + ".")
        #expect(ExportNotWrittenNote.entries(in: both) == ["Title (longer than 1,024 bytes)", line])
        let durable = "The folder could not be synced. " + (both ?? "")
        #expect(ExportNotWrittenNote.note(in: durable) == both && ExportNotWrittenNote.entries(in: durable).count == 2)
        #expect(ExportNotWrittenNote.text([], iptc: nil) == nil && ExportNotWrittenNote.text(["a"], iptc: nil) == ExportNotWrittenNote.text(["a"]))
        // A detail that merely mentions IPTC is not a line.
        #expect(ExportNotWrittenNote.entries(in: "IPTC is fine.").isEmpty && ExportNotWrittenNote.note(in: "IPTC is fine.") == nil)
    }

    @Test("Defaults keep S21a's bytes: Keywords is off in every policy's defaults, and switching it on changes the settings hash input")
    func settingsBytes() throws {
        // One constant decides the All supported default (off: S21a's bytes); the other policies never have keywords.
        #expect(ExportMetadataSettings.keywordsDefaultUnderAllSupported == false, "flipping it changes the pinned bytes below and in S21aSettingsTests")
        #expect(ExportMetadataSettings.defaults(for: .allSupported).keywords == ExportMetadataSettings.keywordsDefaultUnderAllSupported)
        #expect(!ExportMetadataSettings.defaults(for: .copyrightAndCapture).keywords && !ExportMetadataSettings.defaults(for: .requiredOnly).keywords)
        let base = ExportSettings(format: .jpeg).with(metadata: .defaults(for: .allSupported))
        let text = String(decoding: try base.canonicalBytes(), as: UTF8.self)
        #expect(text.contains(#""metadata":{"excludeLocation":false,"keywords":false,"policy":"all","ratingLabel":true}"#))
        let on = base.with(metadata: ExportMetadataSettings(policy: .allSupported, keywords: true, ratingLabel: true, excludeLocation: false))
        #expect(on.validationFailure() == nil)
        let onText = String(decoding: try on.canonicalBytes(), as: UTF8.self)
        #expect(onText.contains(#""keywords":true"#) && onText != text)
        let decoded = try JSONDecoder().decode(ExportSettings.self, from: try on.canonicalBytes())
        #expect(decoded == on && decoded.metadata.keywords)
        // Normalizing another policy drops a stray keywords flag, as it drops ratings and location.
        let stray = ExportSettings(format: .jpeg).with(metadata: ExportMetadataSettings(policy: .requiredOnly, keywords: true))
        #expect(!stray.normalized().metadata.keywords)
    }

    // MARK: Keyword flattening

    @Test("A keyword exports itself, its exporting ancestors and their synonyms; the hierarchy path holds the same components")
    func hierarchyAndSynonyms() {
        let places = Self.keyword("Places")
        let japan = Self.keyword("Japan", parent: places, synonyms: ["Nippon", "日本"])
        let kyoto = Self.keyword("Kyoto", parent: japan, synonyms: ["京都"])
        let list = ExportKeywordList(assigned: [kyoto.id], definitions: [kyoto, japan, places])
        #expect(Set(list.flat) == ["Kyoto", "京都", "Japan", "Nippon", "日本", "Places"])
        #expect(list.hierarchical == ["Places|Japan|Kyoto"] && list.notWritten.isEmpty)
        #expect(list.computedFlat == list.flat && list.computedHierarchical == list.hierarchical)
        // Ordered by lookup key bytes (NFC + case folding), so an independent reader reproduces it.
        #expect(list.flat == list.flat.sorted { Array(KeywordName.lookup($0).utf8).lexicographicallyPrecedes(Array(KeywordName.lookup($1).utf8)) })
        // Two assigned keywords under one parent: the parent once in the flat list, one path each.
        let osaka = Self.keyword("Osaka", parent: japan)
        let both = ExportKeywordList(assigned: [kyoto.id, osaka.id], definitions: [kyoto, osaka, japan, places])
        #expect(both.flat.filter { $0 == "Japan" }.count == 1)
        #expect(both.hierarchical == ["Places|Japan|Kyoto", "Places|Japan|Osaka"])
    }

    @Test("Export flags: a keyword not set to export contributes nothing; without containing keywords only the keyword; a non-exporting ancestor is skipped, not the ones above it; synonyms only with their flag")
    func exportFlags() {
        let places = Self.keyword("Places", synonyms: ["Locations"])
        let category = Self.keyword("[region]", parent: places, include: false)
        let kyoto = Self.keyword("Kyoto", parent: category, synonyms: ["京都"], exportSynonyms: false)
        let definitions = [places, category, kyoto]
        let skipping = ExportKeywordList(assigned: [kyoto.id], definitions: definitions)
        #expect(Set(skipping.flat) == ["Kyoto", "Places", "Locations"], "\(skipping.flat)")
        #expect(skipping.hierarchical == ["Places|Kyoto"], "the hierarchy never names a keyword the flat list leaves out")

        let alone = Self.keyword("Kyoto", parent: places, parents: false)
        let noParents = ExportKeywordList(assigned: [alone.id], definitions: [places, alone])
        #expect(noParents.flat == ["Kyoto"] && noParents.hierarchical == ["Kyoto"])

        let hidden = Self.keyword("Client X", parent: places, synonyms: ["Secret"], include: false)
        let nothing = ExportKeywordList(assigned: [hidden.id], definitions: [places, hidden])
        #expect(nothing.isEmpty, "not its name, not its synonyms, not its parents")

        // Assigned directly, a non-exporting category is left out although its child is exported.
        let mixed = ExportKeywordList(assigned: [category.id, kyoto.id], definitions: definitions)
        #expect(!mixed.flat.contains("[region]") && mixed.hierarchical == ["Places|Kyoto"])
        for list in [skipping, noParents, mixed] {
            let components = Set(list.hierarchical.flatMap { $0.split(separator: "|").map(String.init) })
            #expect(components.isSubset(of: Set(list.flat)))
        }
    }

    @Test("Tombstones and damaged chains: a deleted keyword is not exported; a deleted or missing parent ends the walk; a cycle terminates; an unknown ID is ignored")
    func tombstonesAndDamage() {
        let places = Self.keyword("Places", deleted: true)
        let japan = Self.keyword("Japan", parent: places)
        let kyoto = Self.keyword("Kyoto", parent: japan)
        let gone = Self.keyword("Gone", deleted: true)
        let list = ExportKeywordList(assigned: [kyoto.id, gone.id, KeywordID()], definitions: [places, japan, kyoto, gone])
        #expect(Set(list.flat) == ["Kyoto", "Japan"] && list.hierarchical == ["Japan|Kyoto"])
        let orphan = Keyword(id: KeywordID(), parentID: KeywordID(), attributes: KeywordAttributes(name: "Orphan"))
        #expect(ExportKeywordList(assigned: [orphan.id], definitions: [orphan]).flat == ["Orphan"])
        // A two-keyword cycle (the verifier's V83 reports such rows): the walk stops.
        let firstID = KeywordID(), secondID = KeywordID()
        let first = Keyword(id: firstID, parentID: secondID, attributes: KeywordAttributes(name: "A"))
        let second = Keyword(id: secondID, parentID: firstID, attributes: KeywordAttributes(name: "B"))
        let cyclic = ExportKeywordList(assigned: [firstID], definitions: [first, second])
        #expect(Set(cyclic.flat) == ["A", "B"] && cyclic.hierarchical == ["B|A"])
        #expect(ExportKeywordList(assigned: [], definitions: [kyoto]).isEmpty && ExportKeywordList.empty.isEmpty)
    }

    @Test("Names are distinct by lookup key (the first spelling in byte order is kept); a name with | stays in the flat list but has no hierarchy entry; a list over its entry bound is not written at all and says so")
    func dedupeSeparatorAndBounds() {
        let lower = Self.keyword("kyoto")
        let upper = Self.keyword("Temples", synonyms: ["KYOTO", "Kyoto"])
        let list = ExportKeywordList(assigned: [lower.id, upper.id], definitions: [lower, upper])
        #expect(list.flat == ["KYOTO", "Temples"], "\(list.flat)")
        let piped = Self.keyword("A|B")
        let pipedList = ExportKeywordList(assigned: [piped.id], definitions: [piped])
        #expect(pipedList.flat == ["A|B"] && pipedList.hierarchical.isEmpty)
        // Deterministic whatever the order of the IDs and the definitions.
        let shuffled = ExportKeywordList(assigned: [upper.id, lower.id], definitions: [upper, lower])
        #expect(shuffled == list)
        // 40 keywords with 30 synonyms each are 1,240 names: over the 1,024-entry bound, so the flat
        // list is not written at all (never a partial list), and the hierarchy goes with it.
        var many: [Keyword] = []
        for index in 0..<40 {
            let synonyms = (0..<30).map { "s\(index)-\($0)" }
            many.append(Self.keyword(String(format: "k%03d", index), synonyms: synonyms))
        }
        let big = ExportKeywordList(assigned: many.map(\.id), definitions: many)
        #expect(big.flat.isEmpty && big.hierarchical.isEmpty && !big.isEmpty)
        #expect(big.computedFlat.count == 1240 && big.computedHierarchical.count == 40)
        #expect(big.notWritten == ["keywords: over the export size bound", "keyword hierarchy: not written without the keyword list"])
    }

    @Test("Keyword byte bounds: the flat list's written text is at most 256 KiB and the hierarchy's 512 KiB, measured as written (XML-escaped); a list over its bound is not written and says so")
    func keywordByteBounds() {
        #expect(ExportDescriptiveLimits.maximumFlatKeywordBytes == 262_144 && ExportDescriptiveLimits.maximumHierarchyBytes == 524_288)
        #expect(ExportDescriptiveLimits.xmlEscapedByteCount("a&b<c>d") == 4 + 5 + 4 + 4)
        #expect(ExportDescriptiveLimits.xmlEscapedByteCount("京都") == 6 && ExportDescriptiveLimits.xmlEscapedByteCount("") == 0)
        // 256 names of 1,024 ASCII bytes are exactly 262,144 bytes: written. One byte more: not written.
        let names = (0..<256).map { String(format: "%04d", $0) + String(repeating: "n", count: 1020) }
        let atBound = ExportKeywordList(flat: names, hierarchical: ["a"])
        #expect(ExportKeywordList.writtenBytes(names) == 262_144 && atBound.flat == names && atBound.hierarchical == ["a"] && atBound.notWritten.isEmpty)
        let over = ExportKeywordList(flat: names + ["x"], hierarchical: ["a"])
        #expect(over.flat.isEmpty && over.hierarchical.isEmpty && over.computedFlat.count == 257)
        #expect(over.notWritten == [ExportDescriptiveLimits.keywordsOverBoundNote, ExportDescriptiveLimits.hierarchyWithoutKeywordsNote])
        // The measure is the text as written: 60,000 ampersands are 300,000 bytes in a packet.
        let ampersands = ExportKeywordList(flat: (0..<600).map { String($0) + String(repeating: "&", count: 100) }, hierarchical: [])
        #expect(ampersands.flat.isEmpty && ampersands.notWritten == ["keywords: over the export size bound"])
        // The hierarchy over its bound alone: the flat list is still written.
        let paths = (0..<512).map { String(format: "%04d|", $0) + String(repeating: "p", count: 1020) }
        #expect(ExportKeywordList.writtenBytes(paths) == 512 * 1025)
        let deep = ExportKeywordList(flat: ["Kyoto"], hierarchical: paths)
        #expect(deep.flat == ["Kyoto"] && deep.hierarchical.isEmpty && deep.notWritten == ["keyword hierarchy: over the export size bound"])
        let fitting = ExportKeywordList(flat: ["Kyoto"], hierarchical: Array(paths.prefix(511)))
        #expect(fitting.hierarchical.count == 511 && fitting.notWritten.isEmpty)
        #expect(ExportKeywordList.empty.isEmpty && ExportKeywordList.empty.notWritten.isEmpty)
    }

    @Test("The worst-case packet the bounds allow is under the 1 MiB packet bound with margin")
    func worstCasePacket() {
        // Both keyword lists at their byte and entry bounds, a 2,000-character caption of '&', seven
        // 1,024-byte fields of '&' (creator and copyright twice), wrappers and the fixed part.
        let text = 262_144 + 524_288 + 2000 * 5 + 9 * 1024 * 5
        #expect(text == 842_512)
        let estimate = ExportDescriptiveLimits.xmpPacketEstimate(textBytes: text, fields: 10, entries: 1024 + 512)
        #expect(estimate == 8192 + 842_512 + 10 * 150 + 1536 * 40 && estimate == 913_644)
        #expect(ExportDescriptiveLimits.worstCasePacketEstimate == 913_644)
        #expect(ExportDescriptiveLimits.maximumXMPPacketBytes == 1_048_576, "the encoders' bound is not raised")
        #expect(ExportDescriptiveLimits.maximumXMPPacketBytes - estimate == 134_932, "12.9 % of margin")
        #expect(ExportDescriptiveLimits.metadataTooLargeReason == "metadata too large to write")
    }

    // MARK: Remove person info (the privacy choice)

    @Test("Remove person info: a person keyword contributes nothing (name, synonyms, path, ancestors because of it); as an ancestor it is skipped like a non-exporting one; with the choice off it follows the normal rules; the count never names anyone")
    func personKeywordsAreLeftOut() throws {
        let people = Self.keyword("People")
        let ada = Self.keyword("Ada Lovelace", parent: people, synonyms: ["Countess of Lovelace"], person: true)
        let places = Self.keyword("Places")
        let kyoto = Self.keyword("Kyoto", parent: places, synonyms: ["京都"])
        let definitions = [people, ada, places, kyoto]
        // Off: a person keyword is a keyword like any other.
        let kept = ExportKeywordList(assigned: [ada.id, kyoto.id], definitions: definitions)
        #expect(Set(kept.flat) == ["Ada Lovelace", "Countess of Lovelace", "People", "Kyoto", "京都", "Places"])
        #expect(kept.hierarchical == ["People|Ada Lovelace", "Places|Kyoto"] && kept.personKeywordsLeftOut == 0)
        #expect(ExportKeywordList(assigned: [ada.id, kyoto.id], definitions: definitions, removingPersonInfo: false) == kept)
        // On: nothing of the person, and "People" is not added because of her.
        let removed = ExportKeywordList(assigned: [ada.id, kyoto.id], definitions: definitions, removingPersonInfo: true)
        #expect(Set(removed.flat) == ["Kyoto", "京都", "Places"] && removed.hierarchical == ["Places|Kyoto"])
        #expect(removed.personKeywordsLeftOut == 1 && removed.notWritten.isEmpty)
        for text in removed.flat + removed.hierarchical + removed.computedFlat + removed.computedHierarchical {
            #expect(!text.contains("Ada") && !text.contains("Lovelace") && !text.contains("People"), "\(text)")
        }
        // An ancestor still appears when another exported keyword brings it in.
        let family = Self.keyword("Family", parent: people)
        let withFamily = ExportKeywordList(assigned: [ada.id, family.id], definitions: definitions + [family], removingPersonInfo: true)
        #expect(Set(withFamily.flat) == ["Family", "People"] && withFamily.hierarchical == ["People|Family"] && withFamily.personKeywordsLeftOut == 1)
        // A person keyword as an ANCESTOR of an exported keyword is skipped in the walk: it is in no path and not in the flat list.
        let portrait = Self.keyword("Portrait session", parent: ada)
        let below = ExportKeywordList(assigned: [portrait.id], definitions: definitions + [portrait], removingPersonInfo: true)
        #expect(Set(below.flat) == ["Portrait session", "People"] && below.hierarchical == ["People|Portrait session"])
        #expect(below.personKeywordsLeftOut == 1, "the skipped ancestor is counted")
        let belowKept = ExportKeywordList(assigned: [portrait.id], definitions: definitions + [portrait])
        #expect(belowKept.hierarchical == ["People|Ada Lovelace|Portrait session"] && belowKept.flat.contains("Countess of Lovelace"))
        // Only people on the photo: nothing is left, and the list says how many were left out.
        let only = ExportKeywordList(assigned: [ada.id], definitions: definitions, removingPersonInfo: true)
        #expect(only.flat.isEmpty && only.hierarchical.isEmpty && only.isEmpty && only.personKeywordsLeftOut == 1)
        // A person keyword that is not set to export, or deleted, was never going to be written: not counted.
        let hidden = Self.keyword("Hidden Person", include: false, person: true)
        let gone = Self.keyword("Gone Person", deleted: true, person: true)
        let none = ExportKeywordList(assigned: [hidden.id, gone.id, kyoto.id], definitions: definitions + [hidden, gone], removingPersonInfo: true)
        #expect(none.personKeywordsLeftOut == 0 && Set(none.flat) == ["Kyoto", "京都", "Places"])
        // The same person on the photo and as an ancestor is one person.
        let both = ExportKeywordList(assigned: [ada.id, portrait.id], definitions: definitions + [portrait], removingPersonInfo: true)
        #expect(both.personKeywordsLeftOut == 1)
        // A descriptive set carries both lists; the settings choose.
        let descriptive = ExportDescriptive(set: try DescriptiveSet(keywords: [ada.id, kyoto.id]), definitions: definitions)
        #expect(descriptive.keywords == kept && descriptive.keywordsWithoutPersonInfo == removed)
        let on = ExportMetadataSettings(policy: .allSupported, keywords: true, ratingLabel: true, excludeLocation: false)
        #expect(on.removePersonInfo && descriptive.keywords(for: on) == removed)
        #expect(descriptive.keywords(for: on.with(removePersonInfo: false)) == kept)
        let handBuilt = ExportDescriptive(overrides: [:], keywords: kept)
        #expect(handBuilt.keywordsWithoutPersonInfo == kept, "a list built by hand holds no person keyword")
    }

    @Test("Remove person info in the settings: on by default where keywords are written; stored only as false, so every earlier settings value keeps its bytes; absent reads as on; it cannot be off where no keyword is written")
    func removePersonInfoSettings() throws {
        #expect(ExportMetadataSettings.removePersonInfoDefault, "one constant: flipping it changes the bytes of settings with Keywords on")
        #expect(ExportMetadataSettings.removePersonInfoWhenAbsent, "fixed: how everything stored before the field reads")
        for policy in ExportMetadataPolicy.allCases {
            #expect(ExportMetadataSettings.defaults(for: policy).removePersonInfo && ExportMetadataSettings(policy: policy).removePersonInfo)
        }
        let all = ExportMetadataSettings.defaults(for: .allSupported)
        let keywordsOn = all.with(keywords: true)
        #expect(keywordsOn.keywords && keywordsOn.removePersonInfo == ExportMetadataSettings.removePersonInfoDefault && keywordsOn.writesKeywords)
        #expect(ExportDescriptivePolicy.removesPersonInfo(keywordsOn) && !ExportDescriptivePolicy.removesPersonInfo(all),
                "without Keywords there is nothing of a person to remove")
        let kept = keywordsOn.with(removePersonInfo: false)
        #expect(!ExportDescriptivePolicy.removesPersonInfo(kept))
        // The other toggles keep the choice; switching Keywords off and on again starts from the default.
        #expect(!kept.with(excludeLocation: true).removePersonInfo && !kept.with(ratingLabel: false).removePersonInfo)
        #expect(kept.with(keywords: false).removePersonInfo && kept.with(keywords: false).with(keywords: true).removePersonInfo)
        #expect(!kept.with(keywords: true).removePersonInfo, "Keywords already on: the choice stays")

        // Canonical bytes. With person info removed (the default) the bytes are exactly what they were
        // before the field existed: no key.
        let base = ExportSettings(format: .jpeg)
        let pinned = [
            (base.with(metadata: ExportMetadataSettings()),
             #""metadata":{"excludeLocation":true,"keywords":false,"policy":"copyrightCapture","ratingLabel":false}"#),
            (base.with(metadata: ExportMetadataSettings(policy: .requiredOnly)),
             #""metadata":{"excludeLocation":true,"keywords":false,"policy":"none","ratingLabel":false}"#),
            (base.with(metadata: all), #""metadata":{"excludeLocation":false,"keywords":false,"policy":"all","ratingLabel":true}"#),
            (base.with(metadata: keywordsOn), #""metadata":{"excludeLocation":false,"keywords":true,"policy":"all","ratingLabel":true}"#),
            (base.with(metadata: kept),
             #""metadata":{"excludeLocation":false,"keywords":true,"policy":"all","ratingLabel":true,"removePersonInfo":false}"#),
        ]
        for (settings, metadata) in pinned {
            let text = String(decoding: try settings.canonicalBytes(), as: UTF8.self)
            #expect(text.contains(metadata), "\(text)")
            #expect(text.contains("removePersonInfo") == !settings.metadata.removePersonInfo)
            let decoded = try JSONDecoder().decode(ExportSettings.self, from: try settings.canonicalBytes())
            #expect(decoded == settings && decoded.metadata.removePersonInfo == settings.metadata.removePersonInfo)
            #expect(settings.validationFailure() == nil)
        }
        let onBytes = try base.with(metadata: keywordsOn).canonicalBytes()
        let offBytes = try base.with(metadata: kept).canonicalBytes()
        #expect(onBytes != offBytes, "the choice is part of the settings bytes, so of the settings hash")
        // Stored bytes with an explicit true (never written by the app) decode as on, and their canonical form has no key.
        let explicit = String(decoding: onBytes, as: UTF8.self).replacingOccurrences(of: #""ratingLabel":true}"#,
                                                                                         with: #""ratingLabel":true,"removePersonInfo":true}"#)
        let fromExplicit = try JSONDecoder().decode(ExportSettings.self, from: Data(explicit.utf8))
        let recanonical = try fromExplicit.canonicalBytes()
        #expect(fromExplicit.metadata.removePersonInfo && recanonical == onBytes)
        // It cannot be off where no keyword is written: normalizing restores it, and a crafted value is invalid.
        let stray = ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: true, excludeLocation: false, removePersonInfo: false)
        #expect(base.with(metadata: stray).metadata.removePersonInfo, "the panel's values are normalized")
        let craftedText = String(decoding: try base.with(metadata: all).canonicalBytes(), as: UTF8.self)
            .replacingOccurrences(of: #""ratingLabel":true}"#, with: #""ratingLabel":true,"removePersonInfo":false}"#)
        let crafted = try JSONDecoder().decode(ExportSettings.self, from: Data(craftedText.utf8))
        #expect(!crafted.metadata.removePersonInfo && !crafted.metadata.keywords, "decoded bytes keep what was stored")
        #expect(crafted.validationFailure()?.code == .invalidInput)
        #expect(crafted.validationFailure()?.safeDiagnostic.contains("metadata.removePersonInfo") == true)
        let strayDefault = ExportSettings(format: .jpeg).with(metadata: ExportMetadataSettings(removePersonInfo: false))
        #expect(strayDefault.metadata.removePersonInfo && strayDefault == ExportSettings.jpegDefault, "another policy drops it, as it drops keywords")

        // The workspace's sentence: said exactly where people's names are left out.
        #expect(ExportDescriptivePolicy.summary(keywordsOn).contains("People's names are left out."))
        for settings in [kept, all, ExportMetadataSettings(), ExportMetadataSettings(policy: .requiredOnly)] {
            #expect(!ExportDescriptivePolicy.summary(settings).contains("People"), "\(settings)")
        }
    }

    // MARK: Effective values

    @Test("A field's resolution: no catalog value → the original's; a value → written; explicitly empty → removed; longer than 1,024 UTF-8 bytes → not written, never shortened")
    func resolutions() throws {
        let fits = String(repeating: "é", count: 512)      // 1,024 bytes
        let tooLong = fits + "x"                            // 1,025 bytes
        let set = try DescriptiveSet(fields: [.title: "Dusk", .caption: "", .copyright: fits, .creator: tooLong])
        let descriptive = ExportDescriptive(set: set, definitions: [])
        #expect(descriptive.resolution(of: .title) == .write("Dusk"))
        #expect(descriptive.resolution(of: .caption) == .remove)
        #expect(descriptive.resolution(of: .copyright) == .write(fits))
        #expect(descriptive.resolution(of: .creator) == .tooLong)
        #expect(descriptive.resolution(of: .city) == .embedded)
        #expect(descriptive.tooLongFields(among: [.creator, .copyright, .title]) == [.creator])
        #expect(descriptive.tooLongFields(among: [.title]).isEmpty, "only fields the policy admits are reported")
        #expect(ExportDescriptiveLimits.fits(fits, for: .copyright) && !ExportDescriptiveLimits.fits(tooLong, for: .copyright))
        #expect(!descriptive.isEmpty && ExportDescriptive.none.isEmpty)
        #expect(ExportDescriptive.none.resolution(of: .title) == .embedded)
    }

    @Test("Per-field bounds: a caption is written up to the catalog's 2,000 characters, in any script; over 2,000 bytes it does not fit IPTC-IIM; the other fields keep 1,024 bytes; nothing is ever shortened")
    func perFieldBounds() throws {
        let fourByte = String(repeating: "𠀋", count: DescriptiveText.maximumScalars)       // 2,000 scalars, 8,000 bytes
        #expect(fourByte.utf8.count == 8000 && DescriptiveText.isValid(fourByte, for: .caption))
        let set = try DescriptiveSet(fields: [.caption: fourByte, .title: String(repeating: "t", count: 1025)])
        let descriptive = ExportDescriptive(set: set, definitions: [])
        #expect(descriptive.resolution(of: .caption) == .write(fourByte), "the longest caption the catalog accepts is written whole")
        #expect(descriptive.resolution(of: .title) == .tooLong, "a title keeps the 1,024-byte bound")
        #expect(descriptive.tooLongFields(among: [.caption, .title]) == [.title])
        #expect(ExportDescriptiveLimits.fits(fourByte, for: .caption) && !ExportDescriptiveLimits.fits(fourByte + "x", for: .caption))
        #expect(!ExportDescriptiveLimits.fits(fourByte, for: .title))
        // IPTC-IIM's caption dataset holds 2,000 bytes.
        #expect(ExportDescriptiveLimits.captionFitsIIM(String(repeating: "a", count: 2000)))
        #expect(!ExportDescriptiveLimits.captionFitsIIM(String(repeating: "a", count: 2001)) && !ExportDescriptiveLimits.captionFitsIIM(fourByte))
        #expect(ExportDescriptiveLimits.captionXMPOnlyNote == "caption: XMP only, too long for IIM")
        #expect(ExportDescriptiveLimits.boundText(for: .caption) == "longer than 2,000 characters"
            && ExportDescriptiveLimits.boundText(for: .copyright) == "longer than 1,024 bytes")
    }

    @Test("The file's value of a field is the IPTC one, else the TIFF/Exif one; with no IPTC value it is the TIFF/Exif value itself, unchanged")
    func fileValuePrecedence() {
        #expect(FileDescriptiveValue.preferred(iptc: "© IPTC", exif: "© Exif") == "© IPTC")
        #expect(FileDescriptiveValue.preferred(iptc: "© IPTC", exif: nil) == "© IPTC")
        #expect(FileDescriptiveValue.preferred(iptc: nil, exif: nil) == nil)
        // The identity that keeps a camera file with only the Exif field byte-identical: the chosen
        // text is the Exif text, scalar for scalar (not merely canonically equivalent), whatever it holds.
        for exif in ["© 2026 Camera Owner", "  padded  ", "e\u{301}", "", "a\nb", String(repeating: "x", count: 5000)] {
            let chosen = FileDescriptiveValue.preferred(iptc: nil, exif: exif)
            #expect(chosen.map { Array($0.unicodeScalars) } == Array(exif.unicodeScalars))
        }
        // One rule for a blank value: a blank IPTC value (empty, white space, control characters) is
        // absent. The full matrix {IPTC present, blank, absent} × {TIFF present, blank, absent}:
        let matrix: [(iptc: String?, exif: String?, expected: String?)] = [
            ("I", "E", "I"), ("I", "  ", "I"), ("I", nil, "I"),
            ("  ", "E", "E"), ("", "E", "E"), ("\t\n", "E", "E"), ("\u{0}", "E", "E"),
            ("  ", "  ", "  "), ("", nil, nil),
            (nil, "E", "E"), (nil, " ", " "), (nil, nil, nil),
        ]
        for row in matrix {
            #expect(FileDescriptiveValue.preferred(iptc: row.iptc, exif: row.exif) == row.expected, "\(String(describing: row))")
        }
        #expect(FileDescriptiveValue.isBlank("") && FileDescriptiveValue.isBlank(" \u{3000}\n") && !FileDescriptiveValue.isBlank(" x "))
        #expect(FileDescriptiveValue.joined(["A. Photographer", "B. Second"]) == "A. Photographer, B. Second")
        #expect(FileDescriptiveValue.joined(["Solo"]) == "Solo" && FileDescriptiveValue.joined([]) == "")
    }

    @Test("The {copyright} token value is the effective copyright: the catalog's, else the original's (trimmed); explicitly empty draws nothing")
    func effectiveTextForTokens() throws {
        let unset = ExportDescriptive.none
        #expect(unset.effectiveText(.copyright, embedded: "  © File  ") == "© File")
        #expect(unset.effectiveText(.copyright, embedded: nil) == nil && unset.effectiveText(.copyright, embedded: "  ") == nil)
        let overridden = ExportDescriptive(set: try DescriptiveSet(fields: [.copyright: "© Catalog"]), definitions: [])
        #expect(overridden.effectiveText(.copyright, embedded: "© File") == "© Catalog")
        let cleared = ExportDescriptive(set: try DescriptiveSet(fields: [.copyright: ""]), definitions: [])
        #expect(cleared.effectiveText(.copyright, embedded: "© File") == nil, "an explicitly empty catalog value never falls back to the file's")
    }

    // MARK: {title}

    @Test("{title} renders the effective title through the existing sanitizing; without a title it is empty, and a name made of nothing else is refused as before")
    func titleToken() throws {
        let template = try FilenameTemplate(version: FilenameTemplate.exportVersion,
                                            segments: [.token(.title), .literal(" - "), .token(.originalStem)])
        #expect(template.usesTitle && !FilenameTemplate.defaultExport.usesTitle)
        func stem(_ title: String?, _ template: FilenameTemplate) -> Result<String, FilenameTemplate.RenderProblem> {
            template.stem(FilenameTemplate.Values(originalFileName: "IMG_0042.CR3", title: title))
        }
        #expect(stem("Kyoto: Dusk/Blue", template) == .success("Kyoto_ Dusk_Blue - IMG_0042"), "/ and : become _ (ADR-045 item 1)")
        #expect(stem("e\u{301}te\u{301}", template) == .success("été - IMG_0042"), "NFC")
        #expect(stem(nil, template) == .success("- IMG_0042"), "no title: the token is empty and the rest stays")
        #expect(stem(".hidden", template) == .success("hidden - IMG_0042"), "no leading dot")
        let only = try FilenameTemplate(version: FilenameTemplate.exportVersion, segments: [.token(.title)])
        #expect(stem(nil, only) == .failure(.emptyStem), "an empty name is a preflight error, never replaced silently")
        #expect(stem("Dusk", only) == .success("Dusk"))
        // A very long title is cut by the existing 255-byte rule, on a character boundary.
        let long = String(repeating: "京", count: 2000)
        let rendered = try #require(try? stem(long, only).get())
        let name = FilenameTemplate.candidate(stem: rendered, suffix: 2, fileExtension: "jpg")
        #expect(name.utf8.count <= OutputNaming.maximumNameBytes && name.hasSuffix("-2.jpg") && name.hasPrefix("京"))
        // The import template version (1) has no {title}.
        #expect((try? FilenameTemplate(version: FilenameTemplate.importVersion, segments: [.token(.title)])) == nil)
    }

    // MARK: Provenance bytes

    @Test("An output the catalog adds nothing to keeps its provenance bytes; one that takes catalog values records which")
    func provenanceBytes() throws {
        func provenance(_ catalog: ExportCatalogMetadataProvenance?) -> ExportProvenance {
            ExportProvenance(providerID: "p", decoderVersion: "8", decoderSelection: "providerDefault", osBuild: "T", graphVersion: 1,
                             encoder: "e", iccSHA256: nil, chromaSubsampling: nil, renderPath: "wholeFrame", stageMilliseconds: [:],
                             metadataPolicy: "all", catalogMetadata: catalog)
        }
        let plain = String(decoding: try CanonicalJSON.encode(provenance(nil)), as: UTF8.self)
        #expect(!plain.contains("catalogMetadata"))
        let record = ExportCatalogMetadataProvenance(descriptiveHash: String(repeating: "a", count: 64), fields: ["Title", "Keywords"],
                                                     notWritten: [], flatKeywords: 3, hierarchicalKeywords: 1)
        let withCatalog = String(decoding: try CanonicalJSON.encode(provenance(record)), as: UTF8.self)
        #expect(withCatalog.contains(#""catalogMetadata":{"descriptiveHash":"aaaa"#) && withCatalog.contains(#""fields":["Title","Keywords"]"#))
        #expect(withCatalog.contains(#""flatKeywords":3"#) && withCatalog.contains(#""hierarchicalKeywords":1"#))
        #expect(!withCatalog.contains("keywordList") && !withCatalog.contains("notes"), "absent lists and notes are omitted")
        // The keyword text actually written and a note, when there are any.
        let listed = ExportCatalogMetadataProvenance(descriptiveHash: nil, fields: ["Caption", "Keywords"], notWritten: [], flatKeywords: 2,
                                                     hierarchicalKeywords: 1, keywordList: ["Kyoto", "Places"], hierarchyList: ["Places|Kyoto"],
                                                     keywordListSHA256: String(repeating: "b", count: 64),
                                                     notes: [ExportDescriptiveLimits.captionXMPOnlyNote])
        let text = String(decoding: try CanonicalJSON.encode(provenance(listed)), as: UTF8.self)
        #expect(text.contains(#""keywordList":["Kyoto","Places"]"#) && text.contains(#""hierarchyList":["Places|Kyoto"]"#))
        #expect(text.contains(#""notes":["caption: XMP only, too long for IIM"]"#))
        #expect(ExportCatalogMetadataProvenance.keywordListBytes(flat: ["Kyoto", "Places"], hierarchy: ["Places|Kyoto"])
            == Data("Kyoto\nPlaces\n\nPlaces|Kyoto".utf8))
        #expect(ExportCatalogMetadataProvenance.listsFit(flat: ["Kyoto"], hierarchy: []))
        let big = (0..<1024).map { String(format: "k%04d-", $0) + String(repeating: "x", count: 40) }
        #expect(!ExportCatalogMetadataProvenance.listsFit(flat: big, hierarchy: []), "46 KiB of names is recorded by count and hash only")
    }
}
