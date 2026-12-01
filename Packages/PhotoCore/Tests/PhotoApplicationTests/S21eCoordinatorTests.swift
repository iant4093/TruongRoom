import Foundation
import os
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// S21e over the S06 in-memory fakes (C19-16; S21 brief 5.5): the catalog's descriptive metadata
/// of an item's **frozen revision** is laid over what the original file carries, per metadata
/// policy; a photo the catalog sets nothing for reaches the encoder exactly as before; an edit
/// made after Queue Export (or a crash and Resume) never changes a queued item; a set that cannot
/// be read fails the item; the `{copyright}` watermark token and the `{title}` filename token use
/// the effective values.
@Suite("S21e export coordinator: catalog metadata from the frozen revision (fakes)", .serialized)
struct S21eCoordinatorTests {
    typealias Harness = S06CoordinatorTests.Harness
    typealias Photo = S06CoordinatorTests.Photo

    /// The original's side, in the shape of the real reader: Artist and Copyright under the default
    /// policy; IPTC text, a serial number and (unless excluded) location under All supported.
    struct FileMetadataReader: OutputMetadataReader {
        func read(sourceAt url: URL, policy: ExportMetadataPolicy, software: String) -> OutputMetadata {
            read(sourceAt: url, settings: ExportMetadataSettings(policy: policy), software: software)
        }

        func read(sourceAt url: URL, settings: ExportMetadataSettings, software: String) -> OutputMetadata {
            S21eCoordinatorTests.fileMetadata(settings, software: software)
        }
    }

    static func fileMetadata(_ settings: ExportMetadataSettings, software: String = "TruongRoom test") -> OutputMetadata {
        var metadata = OutputMetadata.requiredOnly(software: software)
        guard settings.policy != .requiredOnly else { return metadata }
        metadata.artist = "File Artist"
        metadata.copyright = "© File"
        metadata.model = "Canon EOS R7"
        metadata.dateTimeOriginal = "2025:06:01 10:00:00"
        guard settings.policy == .allSupported else { return metadata }
        var extended = OutputExtendedMetadata()
        extended.bodySerialNumber = "FILE-SERIAL"
        var iptc = OutputIPTC(title: "File title", caption: "File caption", creators: ["File Artist", "Second Author"], city: "Nara",
                              provinceState: "Nara-ken", country: "Japan", countryCode: "JP", sublocation: "Todai-ji")
        if settings.includesLocation {
            extended.location = OutputLocation(latitude: 34.68, longitude: 135.83)
        } else {
            iptc = iptc.removingLocation()
        }
        extended.iptc = iptc
        metadata.extended = extended
        return metadata
    }

    static let allWithKeywords = ExportMetadataSettings(policy: .allSupported, keywords: true, ratingLabel: false, excludeLocation: false)

    static func keyword(_ name: String, parent: Keyword? = nil, synonyms: [String] = [], include: Bool = true) -> Keyword {
        Keyword(id: KeywordID(), parentID: parent?.id, attributes: KeywordAttributes(name: name, synonyms: synonyms, includeOnExport: include))
    }

    /// Records the descriptive metadata of `revision` as the catalog would answer it.
    @discardableResult
    static func describe(_ h: Harness, _ photo: Photo, revision: RevisionID? = nil, fields: [DescriptiveField: String] = [:],
                         keywords: [Keyword] = [], definitions: [Keyword] = [], file: [DescriptiveField: String] = [:]) throws -> FrozenDescriptive {
        let set = try DescriptiveSet(fields: fields, keywords: keywords.map(\.id))
        let frozen = FrozenDescriptive(
            revisionID: revision ?? photo.revision, variantID: photo.variant,
            descriptiveHash: set.isEmpty ? nil : FakeDigester.digest(Data("set-\(fields.count)-\(keywords.count)-\(fields.values.sorted())".utf8)),
            set: set, file: file, keywords: keywords + definitions
        )
        h.memory.state.withLock { $0.descriptives[frozen.revisionID] = frozen }
        return frozen
    }

    /// What the Library does to a queued photo afterwards: a new head revision with another set (and,
    /// as every descriptive change does, the same recipe bytes). Returns the new head.
    @discardableResult
    static func editAfterQueue(_ h: Harness, _ photo: Photo, fields: [DescriptiveField: String]) throws -> RevisionID {
        let head = RevisionID()
        try describe(h, photo, revision: head, fields: fields)
        h.memory.state.withLock { state in
            guard let record = state.records[photo.variant] else { return }
            if let recipe = state.frozen[record.headRevisionID] {
                state.frozen[head] = FrozenRecipe(revisionID: head, variantID: recipe.variantID, assetID: recipe.assetID,
                                                  recipeHash: recipe.recipeHash, recipe: recipe.recipe, failure: recipe.failure)
            }
            state.records[photo.variant] = DevelopSourceRecord(
                variantID: record.variantID, assetID: record.assetID, sourceHash: record.sourceHash, rootID: record.rootID,
                relativePath: record.relativePath, orientation: record.orientation, declaredWidth: record.declaredWidth,
                declaredHeight: record.declaredHeight, verifiedSize: record.verifiedSize,
                verifiedModificationNanoseconds: record.verifiedModificationNanoseconds, availability: record.availability,
                headRevisionID: head, headRecipe: record.headRecipe, headRecipeHash: record.headRecipeHash, make: record.make,
                model: record.model, recipe: record.recipe, recipeFailure: record.recipeFailure, metadata: record.metadata
            )
        }
        return head
    }

    /// Queue Export with the given revision per photo (the Saved head for "Export Current Saved
    /// Edits", the revision captured in the draft for "Export As Added").
    static func queue(_ h: Harness, _ targets: [(Photo, RevisionID)], settings: ExportSettings, choice: ExportRecipeChoice) async throws -> JobID {
        let request = ExportQueueRequest(
            settings: settings, destination: h.destinationValue,
            targets: targets.map { photo, revision in
                ExportQueueRequest.Target(variantID: photo.variant, revisionID: revision, recipeHash: photo.recipeHash, sourceHash: photo.sourceHash,
                                          artifactHashes: [], stem: "IMG_\(photo.index)", skipped: false)
            },
            recipeChoice: choice
        )
        return try await h.coordinator.enqueue(request, newRoot: NewOutputRoot(rootID: h.rootID, bookmark: Data("/dest".utf8), volumeUUID: "FAKE",
                                                                              displayName: "dest")).jobID
    }

    static func exported(_ h: Harness, _ photo: Photo, _ metadata: ExportMetadataSettings, format: ExportFormat = .jpeg) async throws -> OutputMetadata {
        let before = h.encoderLog.calls.count
        let job = try await h.queue([photo], settings: ExportSettings(format: format).with(metadata: metadata)).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .succeeded, "\(item.outcomeCode ?? "") \(item.outcomeDetail ?? "")")
        return try #require(h.encoderLog.calls.dropFirst(before).first?.metadata)
    }

    // MARK: The pure overlay (policy × field)

    @Test("Overlay matrix: per policy, each field the catalog sets replaces the original's and nothing else changes; None writes nothing; location follows Exclude location; keywords follow their choice")
    func overlayMatrix() throws {
        let places = Self.keyword("Places")
        let kyoto = Self.keyword("Kyoto", parent: places, synonyms: ["京都"])
        let set = try DescriptiveSet(
            fields: [.title: "Dusk", .caption: "Evening\nlight", .creator: "Ada", .copyright: "© 2026 Ada", .city: "Kyoto", .country: "日本"],
            keywords: [kyoto.id]
        )
        let descriptive = ExportDescriptive(set: set, definitions: [kyoto, places])

        // None except required: the result is the input, whatever the catalog holds.
        let none = ExportMetadataSettings(policy: .requiredOnly)
        #expect(Self.fileMetadata(none).applying(descriptive, settings: none) == Self.fileMetadata(none))

        // Copyright and capture (default): creator and copyright only, in the carriers S06 already wrote.
        let standard = ExportMetadataSettings()
        let byDefault = Self.fileMetadata(standard).applying(descriptive, settings: standard)
        #expect(byDefault.artist == "Ada" && byDefault.copyright == "© 2026 Ada")
        #expect(byDefault.extended == nil, "no title, caption, location or keyword can be written: there is no extended part")
        #expect(byDefault.catalogFields == ["Creator", "Copyright"] && byDefault.catalogNotWritten.isEmpty)
        var expectedDefault = Self.fileMetadata(standard)
        expectedDefault.artist = "Ada"
        expectedDefault.copyright = "© 2026 Ada"
        expectedDefault.catalogFields = ["Creator", "Copyright"]
        #expect(byDefault == expectedDefault, "everything else (capture fields) is untouched")
        #expect(byDefault.presentFieldNames == Self.fileMetadata(standard).presentFieldNames, "the same fields are written; only their values differ")

        // All supported with keywords and location.
        let all = Self.fileMetadata(Self.allWithKeywords).applying(descriptive, settings: Self.allWithKeywords)
        let iptc = try #require(all.extended?.iptc)
        #expect(iptc.title == "Dusk" && iptc.caption == "Evening\nlight" && iptc.creators == ["Ada"] && iptc.copyrightNotice == "© 2026 Ada")
        #expect(iptc.city == "Kyoto" && iptc.country == "日本" && iptc.countryCode == nil, "the file's country code goes with its country")
        #expect(iptc.provinceState == "Nara-ken" && iptc.sublocation == "Todai-ji", "fields the catalog does not set keep the file's value")
        #expect(Set(iptc.keywords) == ["Kyoto", "京都", "Places"] && all.extended?.hierarchicalKeywords == ["Places|Kyoto"])
        #expect(all.artist == "Ada" && all.copyright == "© 2026 Ada")
        #expect(all.catalogFields == ["Title", "Caption", "Creator", "Copyright", "City", "Country", "Keywords"])
        #expect(all.extended?.bodySerialNumber == "FILE-SERIAL" && all.extended?.location != nil, "GPS and serial rules are untouched")
        #expect(Set(all.presentFieldNames).isSuperset(of: ["IPTC:Keywords", "IPTC:CopyrightNotice", "XMP:HierarchicalSubject"]))

        // All supported without the Keywords choice and with Exclude location.
        let quiet = ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: false, excludeLocation: true)
        let excluded = Self.fileMetadata(quiet).applying(descriptive, settings: quiet)
        let quietIPTC = try #require(excluded.extended?.iptc)
        #expect(quietIPTC.keywords.isEmpty && excluded.extended?.hierarchicalKeywords.isEmpty == true)
        #expect(!quietIPTC.hasLocationText && excluded.extended?.location == nil, "the catalog's city and country stay out with Exclude location")
        #expect(excluded.catalogFields == ["Title", "Caption", "Creator", "Copyright"])
    }

    @Test("Nothing from the catalog → the metadata is exactly the original's (every policy); an explicitly empty value removes the field; a value over 1,024 bytes is not written and is listed")
    func overlayIdentityAndRemoval() throws {
        for settings in [ExportMetadataSettings(), ExportMetadataSettings(policy: .requiredOnly), .defaults(for: .allSupported), Self.allWithKeywords] {
            let source = Self.fileMetadata(settings)
            #expect(source.applying(.none, settings: settings) == source)
            // Keywords on the photo, but the policy does not write them: still the original's exactly.
            let tagged = ExportDescriptive(overrides: [:], keywords: ExportKeywordList(flat: ["Kyoto"], hierarchical: ["Kyoto"]))
            if !ExportDescriptivePolicy.writesKeywords(settings) { #expect(source.applying(tagged, settings: settings) == source) }
            // A catalog title under a policy that does not write titles changes nothing either.
            let titled = ExportDescriptive(overrides: [.title: "Dusk"], keywords: .empty)
            if !ExportDescriptivePolicy.fields(settings).contains(.title) { #expect(source.applying(titled, settings: settings) == source) }
        }
        let long = String(repeating: "x", count: 1025)
        let cleared = ExportDescriptive(overrides: [.creator: "", .copyright: long, .title: "", .caption: long], keywords: .empty)
        let standard = Self.fileMetadata(ExportMetadataSettings()).applying(cleared, settings: ExportMetadataSettings())
        #expect(standard.artist == nil && standard.copyright == nil, "never the original's value in place of a cleared or oversized catalog value")
        #expect(standard.catalogFields == ["Creator", "Copyright"] && standard.catalogNotWritten == ["Copyright (longer than 1,024 bytes)"])
        let all = Self.fileMetadata(.defaults(for: .allSupported)).applying(cleared, settings: .defaults(for: .allSupported))
        let iptc = try #require(all.extended?.iptc)
        #expect(iptc.title == nil && iptc.creators.isEmpty && iptc.copyrightNotice == nil)
        #expect(iptc.caption == long, "a 1,025-byte caption is written: the caption's bound is the catalog's, not 1,024 bytes")
        #expect(iptc.city == "Nara", "the rest of the original's IPTC text stays")
        #expect(all.catalogNotWritten == ["Copyright (longer than 1,024 bytes)"] && all.catalogNotes.isEmpty)
        let record = all.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest)
        #expect(record?.notWritten.count == 1 && record?.notes == nil && record?.keywordList == nil && record?.keywordListSHA256 == nil)
        #expect(Self.fileMetadata(ExportMetadataSettings()).catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest) == nil)
    }

    @Test("A caption over IPTC-IIM's 2,000 bytes is carried whole as XMP only and noted; the longest caption the catalog accepts is never dropped; clearing it removes both carriers")
    func longCaptions() throws {
        let settings = ExportMetadataSettings.defaults(for: .allSupported)
        let fits = String(repeating: "a", count: 2000)
        let over = String(repeating: "京", count: 700)                                        // 2,100 bytes, 700 characters
        let longest = String(repeating: "𠀋", count: DescriptiveText.maximumScalars)          // 8,000 bytes, 2,000 characters
        let inIIM = Self.fileMetadata(settings).applying(ExportDescriptive(overrides: [.caption: fits], keywords: .empty), settings: settings)
        #expect(inIIM.extended?.iptc?.caption == fits && inIIM.extended?.xmpDescription == nil && inIIM.catalogNotes.isEmpty)
        for caption in [over, longest] {
            let descriptive = ExportDescriptive(set: try DescriptiveSet(fields: [.caption: caption]), definitions: [])
            let applied = Self.fileMetadata(settings).applying(descriptive, settings: settings)
            #expect(applied.extended?.xmpDescription == caption, "written whole")
            #expect(applied.extended?.iptc?.caption == nil, "not in the IPTC dictionary: IIM cannot hold it, and the file's caption is not written in its place")
            #expect(applied.catalogNotes == ["caption: XMP only, too long for IIM"] && applied.catalogNotWritten.isEmpty)
            #expect(applied.catalogFields == ["Caption"] && applied.presentFieldNames.contains("XMP:Description"))
            #expect(!applied.presentFieldNames.contains("IPTC:Caption"))
            let record = try #require(applied.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
            #expect(record.notes == ["caption: XMP only, too long for IIM"] && record.notWritten.isEmpty)
            // The default policy writes no caption at all, long or short.
            #expect(Self.fileMetadata(ExportMetadataSettings()).applying(descriptive, settings: ExportMetadataSettings())
                == Self.fileMetadata(ExportMetadataSettings()))
        }
        // An original's long caption (carried as XMP only by the reader) is removed by an explicitly empty catalog caption,
        // and replaced by a short catalog caption in the IPTC text.
        var source = Self.fileMetadata(settings)
        source.extended?.iptc?.caption = nil
        source.extended?.xmpDescription = over
        #expect(source.applying(.none, settings: settings) == source)
        let emptied = source.applying(ExportDescriptive(overrides: [.caption: ""], keywords: .empty), settings: settings)
        #expect(emptied.extended?.xmpDescription == nil && emptied.extended?.iptc?.caption == nil)
        let replaced = source.applying(ExportDescriptive(overrides: [.caption: "Short"], keywords: .empty), settings: settings)
        #expect(replaced.extended?.xmpDescription == nil && replaced.extended?.iptc?.caption == "Short")
    }

    @Test("Every field follows the caption's IPTC-IIM rule: a value longer than its dataset bound leaves the IPTC text and is written whole as XMP only, with a note per field; the Exif creator and copyright are untouched; a value at the bound stays")
    func valuesOverIIMBoundsAreXMPOnly() throws {
        let settings = ExportMetadataSettings(policy: .allSupported, keywords: false, ratingLabel: false, excludeLocation: false)
        func text(_ bytes: Int) -> String { String(repeating: "a", count: bytes) }
        // At the bound: in the IPTC text, no note.
        let atBound: [DescriptiveField: String] = [.title: text(64), .creator: text(32), .copyright: text(128), .sublocation: text(32),
                                                   .city: text(32), .state: text(32), .country: text(64)]
        let fits = Self.fileMetadata(settings).applying(ExportDescriptive(overrides: atBound, keywords: .empty), settings: settings)
        let fitting = try #require(fits.extended?.iptc)
        #expect(fits.extended?.xmpOnly == nil && fits.catalogNotes.isEmpty)
        #expect(fitting.title == text(64) && fitting.creators == [text(32)] && fitting.copyrightNotice == text(128) && fitting.sublocation == text(32)
            && fitting.city == text(32) && fitting.provinceState == text(32) && fitting.country == text(64))
        // One byte over, every field: XMP only, whole, noted in panel order.
        let overBound: [DescriptiveField: String] = [.title: text(65), .creator: text(33), .copyright: text(129), .sublocation: text(33),
                                                     .city: text(33), .state: text(33), .country: text(65)]
        let over = Self.fileMetadata(settings).applying(ExportDescriptive(overrides: overBound, keywords: .empty), settings: settings)
        let only = try #require(over.extended?.xmpOnly)
        #expect(only.title == text(65) && only.creators == [text(33)] && only.copyrightNotice == text(129) && only.sublocation == text(33)
            && only.city == text(33) && only.provinceState == text(33) && only.country == text(65), "never shortened")
        let left = try #require(over.extended?.iptc)
        #expect(left.title == nil && left.creators.isEmpty && left.copyrightNotice == nil && !left.hasLocationText, "nothing of them reaches the IPTC dictionary")
        #expect(left.caption == "File caption", "a field the catalog does not set keeps the file's value")
        #expect(over.artist == text(33) && over.copyright == text(129), "Exif Artist and Copyright have no such bound")
        #expect(over.catalogNotes == ["title", "creator", "copyright", "sublocation", "city", "state", "country"].map { "\($0): XMP only, too long for IIM" })
        #expect(over.catalogNotWritten.isEmpty && over.catalogNotWrittenNote == nil, "written, so nothing is \"not written\"")
        #expect(over.catalogFields == ["Title", "Creator", "Copyright", "Sublocation", "City", "State", "Country"])
        #expect(Set(over.presentFieldNames).isSuperset(of: ["XMP:Title", "XMP:Creator", "XMP:Rights", "XMP:Location", "IPTC:Caption"]))
        #expect(!over.presentFieldNames.contains("IPTC:Title") && !over.presentFieldNames.contains("IPTC:Creator")
            && !over.presentFieldNames.contains("IPTC:Location"))
        let record = try #require(over.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(record.notes == over.catalogNotes && record.notWritten.isEmpty)
        #expect(over.estimatedXMPPacketBytes > fits.estimatedXMPPacketBytes, "XMP-only text is in the packet estimate")
        // The default policy has no IPTC text at all: nothing to move, nothing to note.
        let standard = ExportMetadataSettings()
        let byDefault = Self.fileMetadata(standard).applying(ExportDescriptive(overrides: overBound, keywords: .empty), settings: standard)
        #expect(byDefault.extended == nil && byDefault.catalogNotes.isEmpty && byDefault.artist == text(33))

        // The original's own over-long value (moved by the reader) carries no note; a catalog value replaces it,
        // an explicitly empty one removes it, and a field the catalog does not set keeps it.
        var source = Self.fileMetadata(settings)
        source.extended?.iptc?.title = text(80)
        source.extended?.iptc?.city = text(40)
        let moved = source.extended?.carryOverIIMBoundsInXMPOnly()
        #expect(moved?.fields == [.title, .city] && moved?.keywords == false)
        #expect(source.extended?.xmpOnly?.title == text(80) && source.extended?.iptc?.title == nil && source.extended?.iptc?.city == nil)
        #expect(source.applying(.none, settings: settings) == source)
        let replaced = source.applying(ExportDescriptive(overrides: [.title: "Short"], keywords: .empty), settings: settings)
        #expect(replaced.extended?.iptc?.title == "Short" && replaced.extended?.xmpOnly?.title == nil && replaced.catalogNotes.isEmpty)
        #expect(replaced.extended?.xmpOnly?.city == text(40), "the file's own long city stays XMP only")
        let emptied = source.applying(ExportDescriptive(overrides: [.title: "", .city: ""], keywords: .empty), settings: settings)
        #expect(emptied.extended?.xmpOnly == nil && emptied.extended?.iptc?.title == nil && emptied.extended?.iptc?.city == nil)
        // Several by-lines move together when one is too long (never a partial IPTC-IIM list).
        var authors = Self.fileMetadata(settings)
        authors.extended?.iptc?.creators = ["Short", text(33)]
        authors.extended?.carryOverIIMBoundsInXMPOnly()
        #expect(authors.extended?.iptc?.creators.isEmpty == true && authors.extended?.xmpOnly?.creators == ["Short", text(33)])
    }

    @Test("Keywords and IPTC-IIM: one keyword over 64 bytes takes the whole list out of the IPTC text (XMP only, noted); the record still lists what was written")
    func keywordsOverIIMBoundAreXMPOnly() throws {
        let long = String(repeating: "京", count: 22)                                  // 66 bytes
        let fine = String(repeating: "k", count: 64)
        let short = ExportKeywordList(flat: ["Kyoto", fine], hierarchical: ["Kyoto"])
        let within = Self.fileMetadata(Self.allWithKeywords).applying(ExportDescriptive(overrides: [:], keywords: short), settings: Self.allWithKeywords)
        #expect(within.extended?.iptc?.keywords == ["Kyoto", fine] && within.extended?.xmpOnly == nil && within.catalogNotes.isEmpty)
        let mixed = ExportKeywordList(flat: ["Kyoto", long], hierarchical: ["Places|Kyoto"])
        let applied = Self.fileMetadata(Self.allWithKeywords).applying(ExportDescriptive(overrides: [:], keywords: mixed), settings: Self.allWithKeywords)
        #expect(applied.extended?.iptc?.keywords.isEmpty == true, "never a partial IPTC-IIM keyword list")
        #expect(applied.extended?.xmpOnly?.keywords == ["Kyoto", long] && applied.extended?.writtenKeywords == ["Kyoto", long])
        #expect(applied.extended?.hierarchicalKeywords == ["Places|Kyoto"])
        #expect(applied.catalogNotes == ["keywords: XMP only, too long for IIM"] && applied.catalogNotWritten.isEmpty)
        #expect(applied.presentFieldNames.contains("XMP:Subject") && !applied.presentFieldNames.contains("IPTC:Keywords"))
        let record = try #require(applied.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(record.keywordList == ["Kyoto", long] && record.hierarchyList == ["Places|Kyoto"] && record.flatKeywords == 2)
        #expect(record.notes == ["keywords: XMP only, too long for IIM"])
        // Without the Keywords choice the photo's keywords change nothing, whatever their length.
        let quiet = ExportMetadataSettings.defaults(for: .allSupported)
        #expect(Self.fileMetadata(quiet).applying(ExportDescriptive(overrides: [:], keywords: mixed), settings: quiet) == Self.fileMetadata(quiet))
    }

    static func person(_ name: String, parent: Keyword? = nil, synonyms: [String] = []) -> Keyword {
        Keyword(id: KeywordID(), parentID: parent?.id, attributes: KeywordAttributes(name: name, synonyms: synonyms, isPerson: true))
    }

    @Test("Remove person info in the overlay and the item's record: on (the default) nothing of a person keyword is written and the record counts the people left out without naming them; off they are written; a photo with only people still records the removal")
    func personInfoIsRemoved() throws {
        let people = Self.keyword("People")
        let ada = Self.person("Ada Lovelace", parent: people, synonyms: ["Countess of Lovelace"])
        let places = Self.keyword("Places")
        let kyoto = Self.keyword("Kyoto", parent: places)
        let definitions = [people, ada, places, kyoto]
        let descriptive = ExportDescriptive(set: try DescriptiveSet(fields: [.title: "Dusk"], keywords: [ada.id, kyoto.id]), definitions: definitions)
        let on = Self.allWithKeywords
        #expect(on.removePersonInfo, "on by default")
        let applied = Self.fileMetadata(on).applying(descriptive, settings: on)
        #expect(applied.extended?.iptc?.keywords == ["Kyoto", "Places"] && applied.extended?.hierarchicalKeywords == ["Places|Kyoto"])
        #expect(applied.catalogPersonInfo == OutputPersonInfo(removed: true, keywordsLeftOut: 1))
        #expect(applied.catalogFields == ["Title", "Keywords"] && applied.catalogNotWritten.isEmpty && applied.catalogNotes.isEmpty)
        let record = try #require(applied.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(record.personInfoRemoved == true && record.personKeywordsLeftOut == 1)
        #expect(record.flatKeywords == 2 && record.hierarchicalKeywords == 1 && record.keywordList == ["Kyoto", "Places"])
        #expect(record.keywordListSHA256 == FakeDigester.digest(Data("Kyoto\nPlaces\n\nPlaces|Kyoto".utf8)).hex, "the hash covers the list without the people")
        let recordText = String(decoding: try CanonicalJSON.encode(record), as: UTF8.self)
        #expect(recordText.contains(#""personInfoRemoved":true"#) && recordText.contains(#""personKeywordsLeftOut":1"#))
        for name in ["Ada", "Lovelace", "Countess", "People"] { #expect(!recordText.contains(name), "the record never names a person: \(name)") }
        // Off: a person keyword is written like any other, and the record says person info was kept.
        let off = on.with(removePersonInfo: false)
        let kept = Self.fileMetadata(off).applying(descriptive, settings: off)
        #expect(Set(kept.extended?.iptc?.keywords ?? []) == ["Ada Lovelace", "Countess of Lovelace", "People", "Kyoto", "Places"])
        #expect(kept.extended?.hierarchicalKeywords == ["People|Ada Lovelace", "Places|Kyoto"])
        let keptRecord = try #require(kept.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(keptRecord.personInfoRemoved == false && keptRecord.personKeywordsLeftOut == nil && keptRecord.flatKeywords == 5)
        // A photo with only people: no keyword is written, and the record still says people were left out.
        let onlyPeople = ExportDescriptive(set: try DescriptiveSet(keywords: [ada.id]), definitions: definitions)
        let empty = Self.fileMetadata(on).applying(onlyPeople, settings: on)
        #expect(empty.extended?.iptc?.keywords.isEmpty == true && empty.extended?.hierarchicalKeywords.isEmpty == true)
        #expect(empty.catalogFields == ["Keywords"] && !empty.presentFieldNames.contains("IPTC:Keywords"))
        let emptyRecord = try #require(empty.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(emptyRecord.personInfoRemoved == true && emptyRecord.personKeywordsLeftOut == 1 && emptyRecord.flatKeywords == 0)
        #expect(emptyRecord.keywordList == nil && emptyRecord.hierarchyList == nil)
        #expect(emptyRecord.keywordListSHA256 == FakeDigester.digest(Data("\n\n".utf8)).hex)
        // Where keywords are not written nothing changes and nothing is recorded, people or not.
        let quiet = ExportMetadataSettings.defaults(for: .allSupported)
        #expect(Self.fileMetadata(quiet).applying(onlyPeople, settings: quiet) == Self.fileMetadata(quiet))
        let standard = ExportMetadataSettings()
        #expect(Self.fileMetadata(standard).applying(onlyPeople, settings: standard) == Self.fileMetadata(standard))
        // A record without keywords has no person part.
        let titled = Self.fileMetadata(quiet).applying(ExportDescriptive(overrides: [.title: "Dusk"], keywords: .empty), settings: quiet)
        let titledRecord = try #require(titled.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(titledRecord.personInfoRemoved == nil && titledRecord.personKeywordsLeftOut == nil && titled.catalogPersonInfo == nil)
        #expect(!String(decoding: try CanonicalJSON.encode(titledRecord), as: UTF8.self).contains("person"), "no new key in such a record")
    }

    @Test("Remove person info through the coordinator: the choice is part of the frozen settings (another settings hash); the item's encoder metadata and provenance follow it")
    func personInfoThroughTheCoordinator() async throws {
        let h = Harness(formats: ExportFormat.allCases, metadataReader: FileMetadataReader())
        try await h.open()
        let photo = try h.photo(0)
        let people = Self.keyword("People")
        let ada = Self.person("Ada Lovelace", parent: people)
        let kyoto = Self.keyword("Kyoto")
        try Self.describe(h, photo, keywords: [ada, kyoto], definitions: [people])
        let on = ExportSettings(format: .jpeg).with(metadata: Self.allWithKeywords)
        let off = ExportSettings(format: .jpeg).with(metadata: Self.allWithKeywords.with(removePersonInfo: false))
        #expect(try on.canonicalBytes() != off.canonicalBytes())
        let removedJob = try await h.queue([photo], settings: on).jobID
        try await h.settle(removedJob)
        let removedItem = try #require(h.memory.items(removedJob).first)
        #expect(removedItem.state == .succeeded && removedItem.outcomeDetail == nil)
        let removed = try #require(h.encoderLog.calls.last?.metadata)
        #expect(removed.extended?.iptc?.keywords == ["Kyoto"] && removed.extended?.hierarchicalKeywords == ["Kyoto"])
        let removedRecord = try #require(try S21aCoordinatorTests.provenance(h, item: removedItem.itemID)["catalogMetadata"] as? [String: Any])
        #expect(removedRecord["personInfoRemoved"] as? Bool == true && removedRecord["personKeywordsLeftOut"] as? Int == 1)
        #expect(removedRecord["keywordList"] as? [String] == ["Kyoto"])
        let keptJob = try await h.queue([photo], settings: off).jobID
        try await h.settle(keptJob)
        let keptItem = try #require(h.memory.items(keptJob).first)
        let kept = try #require(h.encoderLog.calls.last?.metadata)
        #expect(Set(kept.extended?.iptc?.keywords ?? []) == ["Ada Lovelace", "People", "Kyoto"])
        #expect(Set(kept.extended?.hierarchicalKeywords ?? []) == ["People|Ada Lovelace", "Kyoto"])
        let keptRecord = try #require(try S21aCoordinatorTests.provenance(h, item: keptItem.itemID)["catalogMetadata"] as? [String: Any])
        #expect(keptRecord["personInfoRemoved"] as? Bool == false && keptRecord["personKeywordsLeftOut"] == nil)
        #expect(removedItem.settingsHash != keptItem.settingsHash, "each job is frozen with its own choice")
    }

    @Test("What the Export workspace says about a completed item with values that were not written: the row, its accessibility value, the job line; other items are unchanged")
    func notWrittenIsVisible() throws {
        func item(_ state: ExportItemState, _ detail: String?, name: String = "IMG_0001.jpg") -> ExportItemRecord {
            ExportItemRecord(jobID: JobID(), itemID: 1, itemToken: UUID(), variantID: VariantID(), revisionID: RevisionID(),
                             recipeHash: FakeDigester.digest(Data("r".utf8)), sourceHash: FakeDigester.digest(Data("s".utf8)),
                             dependencyHash: FakeDigester.digest(Data("d".utf8)), configIndex: 0, settingsHash: FakeDigester.digest(Data("c".utf8)),
                             outputRootID: OutputRootID(), outputName: name, nameSuffix: nil, state: state, attempt: 1, outputHash: nil,
                             outputBytes: nil, outputWidth: nil, outputHeight: nil, outcomeCode: nil, outcomeDetail: detail)
        }
        let one = "Not written: Title (longer than 1,024 bytes)."
        let two = "Not written: keywords: over the export size bound; keyword hierarchy: not written without the keyword list."
        func text(_ state: ExportItemState, _ detail: String?) -> String {
            ExportJobPresentation.itemText(state: state, outcomeDetail: detail, jobState: .completed, overlay: .none)
        }
        #expect(text(.succeeded, nil) == "Done" && text(.succeeded, ExportCoordinator.folderSyncNote) == "Done")
        #expect(text(.succeeded, one) == "Done · 1 metadata note" && text(.succeeded, two) == "Done · 2 metadata notes")
        #expect(text(.succeeded, ExportCoordinator.folderSyncNote + " " + one) == "Done · 1 metadata note")
        #expect(ExportJobPresentation.itemNote(state: .succeeded, outcomeDetail: ExportCoordinator.folderSyncNote + " " + one) == one)
        #expect(text(.failed, one) == one, "a failed item shows its own detail, as before")
        #expect(ExportJobPresentation.itemNote(state: .succeeded, outcomeDetail: one) == one)
        #expect(ExportJobPresentation.itemNote(state: .succeeded, outcomeDetail: nil) == nil)
        #expect(ExportJobPresentation.itemNote(state: .failed, outcomeDetail: one) == nil)
        #expect(ExportJobPresentation.itemAccessibilityValue(item(.succeeded, nil))
            == "state=succeeded name=IMG_0001.jpg attempt=1 code=none config=0 subpath=none notes=0")
        #expect(ExportJobPresentation.itemAccessibilityValue(item(.succeeded, one))
            == "state=succeeded name=IMG_0001.jpg attempt=1 code=none config=0 subpath=none notes=1 note=" + one)
        #expect(ExportJobPresentation.itemAccessibilityValue(item(.succeeded, two)).contains(" notes=2 note=Not written: keywords:"))
        let items = [item(.succeeded, one), item(.succeeded, nil, name: "b.jpg"), item(.succeeded, two, name: "c.jpg"), item(.failed, one, name: "d.jpg")]
        #expect(ExportJobPresentation.jobNotesText(items: items) == " · 3 metadata notes")
        #expect(ExportJobPresentation.jobNotesDetail(items: items) == "IMG_0001.jpg: " + one + "\nc.jpg: " + two)
        #expect(ExportJobPresentation.jobNotesText(items: [item(.succeeded, nil)]) == "" && ExportJobPresentation.jobNotesDetail(items: []) == nil)
        // The text the coordinator stores is the text read back here.
        let applied = Self.fileMetadata(Self.allWithKeywords).applying(
            ExportDescriptive(overrides: [.title: String(repeating: "t", count: 1025)], keywords: .empty), settings: Self.allWithKeywords
        )
        #expect(applied.catalogNotWrittenNote == one)
    }

    @Test("B1-J: the encoder's IPTC-IIM line reaches the completed item's note (after its not-written note) and its provenance; the Export workspace counts it as one metadata note")
    func iptcLineReachesTheItem() async throws {
        let line = "IPTC keywords limited to 948; full list in XMP"
        let h = Harness(formats: ExportFormat.allCases, metadataReader: FileMetadataReader(), iptcNote: line)
        try await h.open()
        let photo = try h.photo(0)
        try Self.describe(h, photo, fields: [.title: String(repeating: "t", count: 1025)], keywords: [])
        let job = try await h.queue([photo], settings: ExportSettings(format: .jpeg).with(metadata: Self.allWithKeywords)).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .succeeded)
        #expect(item.outcomeDetail == "Not written: Title (longer than 1,024 bytes). " + line + ".")
        #expect(ExportJobPresentation.itemText(state: item.state, outcomeDetail: item.outcomeDetail, jobState: .completed, overlay: .none)
            == "Done · 2 metadata notes")
        #expect(ExportJobPresentation.itemNote(state: item.state, outcomeDetail: item.outcomeDetail) == item.outcomeDetail)
        let provenance = try S21aCoordinatorTests.provenance(h, item: item.itemID)
        #expect(provenance["iptcNote"] as? String == line)
        // Without a line nothing changes: no key in the provenance, the note as before.
        let g = Harness(formats: ExportFormat.allCases, metadataReader: FileMetadataReader())
        try await g.open()
        let plain = try g.photo(1)
        let quiet = try await g.queue([plain]).jobID
        try await g.settle(quiet)
        let quietItem = try #require(g.memory.items(quiet).first)
        let quietProvenance = try S21aCoordinatorTests.provenance(g, item: quietItem.itemID)
        #expect(quietItem.outcomeDetail == nil && quietProvenance["iptcNote"] == nil)
    }

    @Test("Remedies: an unreadable frozen set, metadata that could not be written and metadata too large each have their own sentence; a catalog that cannot be read stays a database failure")
    func remedies() {
        let unreadable = ExportCoordinator.descriptiveReadFailure(PhotoError(.integrityFailure, safeDiagnostic: "a revision names a descriptive set that is not stored"))
        #expect(unreadable.code == .integrityFailure && unreadable.safeDiagnostic == "the photo's catalog metadata could not be read")
        #expect(ExportCoordinator.remedy(unreadable)
            == "This photo's catalog metadata could not be read. Open the catalog's Library, check the photo, then queue the export again.")
        #expect(ExportCoordinator.descriptiveReadFailure(PhotoError(.invalidInput, safeDiagnostic: "not canonical")).code == .integrityFailure)
        let database = ExportCoordinator.descriptiveReadFailure(PhotoError(.databaseFailure, safeDiagnostic: "catalog read failed"))
        #expect(database.code == .databaseFailure && ExportCoordinator.remedy(database) == "Export failed (databaseFailure). Retry.")
        #expect(ExportCoordinator.descriptiveReadFailure(CancellationError()).code == .databaseFailure)
        // The other integrity failures keep their sentences.
        #expect(ExportCoordinator.remedy(PhotoError(.integrityFailure, safeDiagnostic: "the frozen recipe hash does not match"))
            == "The written file did not verify; nothing was saved under its name. Retry.")
        let refused = OutputMetadata.metadataNotWritten("Title")
        #expect(refused.code == .ioFailure && refused.safeDiagnostic == "metadata could not be written: Title")
        #expect(ExportCoordinator.remedy(refused) == "Metadata could not be written (Title): no file was saved without it. Retry.")
        #expect(ExportCoordinator.remedy(PhotoError(.ioFailure, safeDiagnostic: "export render failed")) == "Export failed (ioFailure). Retry.")
        #expect(ExportCoordinator.remedy(OutputMetadata.metadataTooLarge) == ExportCoordinator.metadataTooLargeRemedy)
    }

    @Test("The provenance lists the keyword text actually written, with its count and hash; lists too long for the record are described by count and hash only")
    func provenanceKeywordLists() throws {
        let places = Self.keyword("Places")
        let kyoto = Self.keyword("Kyoto", parent: places)
        let descriptive = ExportDescriptive(set: try DescriptiveSet(keywords: [kyoto.id]), definitions: [kyoto, places])
        let applied = Self.fileMetadata(Self.allWithKeywords).applying(descriptive, settings: Self.allWithKeywords)
        let record = try #require(applied.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(record.keywordList == ["Kyoto", "Places"] && record.hierarchyList == ["Places|Kyoto"])
        #expect(record.flatKeywords == 2 && record.hierarchicalKeywords == 1)
        #expect(record.keywordListSHA256 == FakeDigester.digest(Data("Kyoto\nPlaces\n\nPlaces|Kyoto".utf8)).hex)
        let many = (0..<900).map { Self.keyword(String(format: "keyword-%04d-", $0) + String(repeating: "x", count: 40)) }
        let big = ExportDescriptive(set: try DescriptiveSet(keywords: Array(many.prefix(512)).map(\.id)), definitions: many)
        let bigRecord = try #require(Self.fileMetadata(Self.allWithKeywords).applying(big, settings: Self.allWithKeywords)
            .catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(bigRecord.keywordList == nil && bigRecord.hierarchyList == nil, "over the record's budget: no partial list")
        #expect(bigRecord.flatKeywords == 512 && bigRecord.hierarchicalKeywords == 512 && bigRecord.keywordListSHA256 != nil)
        let encoded = try CanonicalJSON.encode(record)
        #expect(encoded.count < 1024)
    }

    @Test("A keyword list over its size bound is not written at all and is recorded (counts and hash of the whole list); metadata that cannot fit one packet is refused by the estimate")
    func keywordBoundsAndPacketEstimate() throws {
        let names = (0..<257).map { String(format: "%04d", $0) + String(repeating: "n", count: 1020) }     // 263,168 bytes: over 256 KiB
        let keywords = ExportKeywordList(flat: names, hierarchical: ["Places|Kyoto"])
        let applied = Self.fileMetadata(Self.allWithKeywords).applying(ExportDescriptive(overrides: [.title: "Dusk"], keywords: keywords),
                                                                       settings: Self.allWithKeywords)
        #expect(applied.extended?.iptc?.keywords.isEmpty == true && applied.extended?.hierarchicalKeywords.isEmpty == true, "never a partial list")
        #expect(applied.extended?.iptc?.title == "Dusk", "the other catalog values are written")
        #expect(applied.catalogFields == ["Title", "Keywords"])
        #expect(applied.catalogNotWritten == ["keywords: over the export size bound", "keyword hierarchy: not written without the keyword list"])
        #expect(applied.catalogNotWrittenNote
            == "Not written: keywords: over the export size bound; keyword hierarchy: not written without the keyword list.")
        #expect(!applied.presentFieldNames.contains("IPTC:Keywords") && !applied.presentFieldNames.contains("XMP:HierarchicalSubject"))
        let record = try #require(applied.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(record.flatKeywords == 257 && record.hierarchicalKeywords == 1, "the counts describe the list that was not written")
        #expect(record.keywordList == nil && record.hierarchyList == nil)
        #expect(record.keywordListSHA256 == FakeDigester.digest(ExportCatalogMetadataProvenance.keywordListBytes(flat: names, hierarchy: ["Places|Kyoto"])).hex)
        #expect(record.notWritten == applied.catalogNotWritten)
        // The hierarchy alone over its bound: the flat list is written and recorded.
        let paths = (0..<512).map { String(format: "%04d|", $0) + String(repeating: "p", count: 1020) }
        let deep = Self.fileMetadata(Self.allWithKeywords).applying(
            ExportDescriptive(overrides: [:], keywords: ExportKeywordList(flat: ["Kyoto"], hierarchical: paths)), settings: Self.allWithKeywords
        )
        #expect(deep.extended?.iptc?.keywords == ["Kyoto"] && deep.extended?.hierarchicalKeywords.isEmpty == true)
        #expect(deep.catalogNotWritten == ["keyword hierarchy: over the export size bound"])
        let deepRecord = try #require(deep.catalogProvenance(descriptiveHash: nil, digest: FakeDigester.digest))
        #expect(deepRecord.keywordList == ["Kyoto"] && deepRecord.hierarchyList == nil && deepRecord.hierarchicalKeywords == 512)
        // Without the Keywords choice nothing of this is recorded, and nothing changes.
        let quiet = ExportMetadataSettings.defaults(for: .allSupported)
        #expect(Self.fileMetadata(quiet).applying(ExportDescriptive(overrides: [:], keywords: keywords), settings: quiet) == Self.fileMetadata(quiet))

        // The packet estimate: ordinary metadata is a few kilobytes; lists at their bounds stay under 1 MiB;
        // only metadata no bound allows is over it.
        #expect(Self.fileMetadata(Self.allWithKeywords).estimatedXMPPacketBytes < 16_384)
        #expect(applied.estimatedXMPPacketBytes < 16_384, "the over-bound list is not in the packet")
        let atBounds = ExportKeywordList(flat: Array(names.prefix(256)), hierarchical: Array(paths.prefix(511)))
        let largest = Self.fileMetadata(Self.allWithKeywords).applying(
            ExportDescriptive(overrides: [.caption: String(repeating: "&", count: 2000)], keywords: atBounds), settings: Self.allWithKeywords
        )
        // (Keywords of 1,024 bytes are over IPTC-IIM's 64: the whole list is carried by XMP only.)
        #expect(largest.extended?.writtenKeywords.count == 256 && largest.extended?.xmpOnly?.keywords.count == 256)
        #expect(largest.extended?.iptc?.keywords.isEmpty == true && largest.extended?.hierarchicalKeywords.count == 511)
        #expect(largest.catalogNotes == ["keywords: XMP only, too long for IIM"], "the 2,000-byte caption fits IPTC-IIM")
        #expect(largest.estimatedXMPPacketBytes > 780_000 && largest.estimatedXMPPacketBytes < ExportDescriptiveLimits.maximumXMPPacketBytes,
                "\(largest.estimatedXMPPacketBytes)")
        var impossible = largest
        impossible.extended?.iptc?.keywords = Array(repeating: String(repeating: "k", count: 1024), count: 1024)
        #expect(impossible.estimatedXMPPacketBytes > ExportDescriptiveLimits.maximumXMPPacketBytes)
        #expect(OutputMetadata.metadataTooLarge.code == .invalidInput && OutputMetadata.metadataTooLarge.safeDiagnostic == "metadata too large to write")
    }

    // MARK: Through the coordinator

    /// A reader whose All supported answer carries more keyword text than one packet may hold
    /// (no bound of the app allows this; it stands for a defect upstream).
    struct OversizeMetadataReader: OutputMetadataReader {
        func read(sourceAt url: URL, policy: ExportMetadataPolicy, software: String) -> OutputMetadata {
            read(sourceAt: url, settings: ExportMetadataSettings(policy: policy), software: software)
        }

        func read(sourceAt url: URL, settings: ExportMetadataSettings, software: String) -> OutputMetadata {
            var metadata = S21eCoordinatorTests.fileMetadata(settings, software: software)
            if settings.policy == .allSupported {
                metadata.extended?.iptc?.keywords = Array(repeating: String(repeating: "k", count: 1024), count: 1100)
            }
            return metadata
        }
    }

    @Test("Metadata too large to write fails the item with its typed reason before any render; nothing is promoted. An over-bound keyword list completes the item with a note")
    func oversizeMetadataFailsAndBoundsAreNoted() async throws {
        let h = Harness(formats: ExportFormat.allCases, metadataReader: OversizeMetadataReader())
        try await h.open()
        let photo = try h.photo(0)
        let job = try await h.queue([photo], settings: ExportSettings(format: .jxl).with(metadata: .defaults(for: .allSupported))).jobID
        try await h.settle(job)
        let failed = try #require(h.memory.items(job).first)
        #expect(failed.state == .failed && failed.outcomeCode == PhotoErrorCode.invalidInput.rawValue, "\(failed.state) \(failed.outcomeCode ?? "")")
        #expect(failed.outcomeDetail == ExportCoordinator.metadataTooLargeRemedy && failed.outcomeDetail?.hasPrefix("Metadata too large to write") == true)
        #expect(h.renderer.renders == 0 && h.encoderLog.calls.isEmpty && h.finals.isEmpty, "no render, no encode, no file")
        // The same photo under the default policy (no oversize text) exports.
        let fine = try await h.queue([photo]).jobID
        try await h.settle(fine)
        #expect(h.memory.items(fine).first?.state == .succeeded)

        // A photo whose keyword list is over its bound: the item succeeds, writes no keyword, and its note says so.
        let g = Harness(formats: ExportFormat.allCases, metadataReader: FileMetadataReader())
        try await g.open()
        let tagged = try g.photo(1)
        let many = (0..<64).map { index in
            Self.keyword(String(format: "keyword-%03d", index), synonyms: (0..<20).map { "synonym-\(index)-\($0)" })     // 1,344 names
        }
        try Self.describe(g, tagged, fields: [.title: "Dusk"], keywords: many)
        let noted = try await g.queue([tagged], settings: ExportSettings(format: .jpeg).with(metadata: Self.allWithKeywords)).jobID
        try await g.settle(noted)
        let item = try #require(g.memory.items(noted).first)
        #expect(item.state == .succeeded)
        #expect(item.outcomeDetail == "Not written: keywords: over the export size bound; keyword hierarchy: not written without the keyword list.")
        let written = try #require(g.encoderLog.calls.last?.metadata)
        #expect(written.extended?.iptc?.keywords.isEmpty == true && written.extended?.iptc?.title == "Dusk")
        let record = try #require(try S21aCoordinatorTests.provenance(g, item: item.itemID)["catalogMetadata"] as? [String: Any])
        #expect(record["flatKeywords"] as? Int == 1344 && record["hierarchicalKeywords"] as? Int == 64)
        #expect(record["notWritten"] as? [String] == ["keywords: over the export size bound", "keyword hierarchy: not written without the keyword list"])
        #expect(record["keywordList"] == nil && (record["keywordListSHA256"] as? String)?.count == 64)
        // An ordinary item has no note.
        let plain = try g.photo(2)
        let quiet = try await g.queue([plain]).jobID
        try await g.settle(quiet)
        #expect(g.memory.items(quiet).first?.outcomeDetail == nil)
    }


    @Test("An item writes its frozen revision's values under each policy; a photo the catalog sets nothing for reaches the encoder exactly as the reader gave it, with unchanged provenance keys")
    func frozenRevisionReachesTheEncoder() async throws {
        let h = Harness(formats: ExportFormat.allCases, metadataReader: FileMetadataReader())
        try await h.open()
        let plain = try h.photo(0)
        let edited = try h.photo(1)
        let places = Self.keyword("Places")
        let kyoto = Self.keyword("Kyoto", parent: places)
        let frozen = try Self.describe(h, edited, fields: [.title: "Dusk", .copyright: "© 2026 Ada", .creator: ""], keywords: [kyoto], definitions: [places])
        for settings in [ExportMetadataSettings(), ExportMetadataSettings(policy: .requiredOnly), .defaults(for: .allSupported), Self.allWithKeywords] {
            let untouched = try await Self.exported(h, plain, settings, format: .heic)
            #expect(untouched == Self.fileMetadata(settings), "\(settings): no catalog value → the reader's metadata, bit for bit")
            let written = try await Self.exported(h, edited, settings, format: .heic)
            #expect(written == Self.fileMetadata(settings).applying(frozen.exportDescriptive, settings: settings), "\(settings)")
            switch settings.policy {
            case .requiredOnly:
                #expect(written.copyright == nil && written.artist == nil && written.extended == nil)
            case .copyrightAndCapture:
                #expect(written.copyright == "© 2026 Ada" && written.artist == nil && written.extended == nil)
            case .allSupported:
                #expect(written.extended?.iptc?.title == "Dusk" && written.extended?.iptc?.creators.isEmpty == true)
                #expect((written.extended?.iptc?.keywords == ["Kyoto", "Places"]) == settings.keywords)
            }
        }
        // Provenance: the catalog's part is recorded for the edited photo and absent for the plain one.
        let job = try await h.queue([plain, edited], settings: ExportSettings(format: .jpeg).with(metadata: Self.allWithKeywords)).jobID
        try await h.settle(job)
        let items = h.memory.items(job)
        #expect(items.count == 2 && items.allSatisfy { $0.state == .succeeded })
        let plainProvenance = try S21aCoordinatorTests.provenance(h, item: items[0].itemID)
        #expect(plainProvenance["catalogMetadata"] == nil)
        let record = try #require(try S21aCoordinatorTests.provenance(h, item: items[1].itemID)["catalogMetadata"] as? [String: Any])
        #expect(record["fields"] as? [String] == ["Title", "Creator", "Copyright", "Keywords"])
        #expect(record["descriptiveHash"] as? String == frozen.descriptiveHash?.hex && record["flatKeywords"] as? Int == 2)
        #expect(record["keywordList"] as? [String] == ["Kyoto", "Places"] && record["hierarchyList"] as? [String] == ["Places|Kyoto"],
                "the record names the keyword text written into the file")
        #expect((record["keywordListSHA256"] as? String)?.count == 64)
        // Each read names exactly the item's revision and variant.
        let reads = h.memory.state.withLock { $0.descriptiveReads }
        #expect(reads.allSatisfy { $0.count == 1 })
        #expect(reads.last == [FrozenRevisionKey(revisionID: edited.revision, variantID: edited.variant)])
    }

    @Test("Frozen at Queue Export: a Library edit made while the job is running (a new head revision) does not change an item that has not rendered yet; a job queued afterwards exports the new values")
    func editAfterQueueDoesNotReachQueuedItems() async throws {
        let h = Harness(formats: ExportFormat.allCases, metadataReader: FileMetadataReader())
        try await h.open()
        let first = try h.photo(0)
        let second = try h.photo(1)
        try Self.describe(h, first, fields: [.copyright: "© Queued A"])
        try Self.describe(h, second, fields: [.copyright: "© Queued B", .title: "Queued title"])
        h.gates.arm("provider")
        let settings = ExportSettings(format: .jpeg).with(metadata: .defaults(for: .allSupported))
        let job = try await h.queue([first, second], settings: settings).jobID
        #expect(h.gates.waitUntilReached("provider"), "the first item is rendering; the second has not started")
        let headA = try Self.editAfterQueue(h, first, fields: [.copyright: "© Edited A"])
        let headB = try Self.editAfterQueue(h, second, fields: [.copyright: "© Edited B", .title: ""])
        h.gates.release("provider")
        try await h.settle(job)
        #expect(h.memory.items(job).allSatisfy { $0.state == .succeeded })
        let calls = h.encoderLog.calls
        #expect(calls.count == 2)
        #expect(calls.map(\.metadata.copyright) == ["© Queued A", "© Queued B"], "\(calls.map(\.metadata.copyright))")
        #expect(calls.last?.metadata.extended?.iptc?.title == "Queued title")
        // A job queued now with the photos' Saved heads ("Export Current Saved Edits") exports the
        // edited values; one queued with the revisions captured earlier ("Export As Added") still
        // exports the earlier ones. The choice is the revision each item names, nothing else.
        let current = try await Self.queue(h, [(first, headA), (second, headB)], settings: settings, choice: .currentSaved)
        try await h.settle(current)
        #expect(h.memory.items(current).allSatisfy { $0.state == .succeeded })
        let afterEdit = Array(h.encoderLog.calls.suffix(2))
        #expect(afterEdit.map(\.metadata.copyright) == ["© Edited A", "© Edited B"], "\(afterEdit.map(\.metadata.copyright))")
        #expect(afterEdit.last?.metadata.extended?.iptc?.title == nil, "the cleared title is not written, and the file's is not written in its place")
        let asAdded = try await Self.queue(h, [(first, first.revision), (second, second.revision)], settings: settings, choice: .asAdded)
        try await h.settle(asAdded)
        #expect(Array(h.encoderLog.calls.suffix(2)).map(\.metadata.copyright) == ["© Queued A", "© Queued B"])
    }

    @Test("Kill and Resume: an interrupted job finishes with the values frozen at Queue Export, although the photos were edited in between")
    func resumeKeepsFrozenValues() async throws {
        let h = Harness(formats: ExportFormat.allCases, metadataReader: FileMetadataReader())
        try await h.open()
        let first = try h.photo(0)
        let second = try h.photo(1)
        let kyoto = Self.keyword("Kyoto")
        try Self.describe(h, first, fields: [.title: "Frozen one", .copyright: "© Frozen"], keywords: [kyoto])
        try Self.describe(h, second, fields: [.title: "Frozen two"])
        h.gates.arm("promote")
        let job = try await h.queue([first, second], settings: ExportSettings(format: .tiff).with(metadata: Self.allWithKeywords)).jobID
        #expect(h.gates.waitUntilReached("promote"), "the first item is promoting when the process dies")
        // B1-J: the "dead" process is a coordinator that keeps running in this test process (a real
        // kill stops it). Its second item is rendered, encoded and verified while the first one is
        // promoting; it is let reach lane F, where it waits behind the blocked promotion, before the
        // relaunch. Otherwise it writes its temporary while the relaunched coordinator runs that
        // item (the same temporary name: EEXIST, a failed item). The removed temporary is the
        // promoting item's own (`temporaries.first` is ordered by a random token).
        let deadline = Date().addingTimeInterval(10)
        while await h.coordinator.finalizeHighWaterMark < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await h.coordinator.finalizeHighWaterMark == 2, "the dead process's second item waits behind the first one's promotion")
        let promoting = try #require(h.memory.items(job).first { $0.state == .promoting })
        let temporaryPath = try #require(h.destination.temporaries.first { $0.hasSuffix("/" + promoting.partialName) })
        h.destination.state.withLock { $0.files[temporaryPath] = nil }
        try Self.editAfterQueue(h, first, fields: [.title: "Edited one", .copyright: ""])
        try Self.editAfterQueue(h, second, fields: [.title: "Edited two"])
        let relaunched = Harness(sharing: h, formats: ExportFormat.allCases, metadataReader: FileMetadataReader())
        try await relaunched.open()
        let jobs = await relaunched.coordinator.reconcileAfterOpen()
        #expect(jobs.first?.state == .interrupted)
        _ = try await relaunched.coordinator.resume(job)
        try await relaunched.settle(job)
        #expect(h.memory.items(job).allSatisfy { $0.state == .succeeded }, "\(h.memory.items(job).map { "\($0.state) \($0.outcomeCode ?? "")" })")
        let written = relaunched.encoderLog.calls.map(\.metadata)
        #expect(written.count == 2)
        #expect(written.map { $0.extended?.iptc?.title } == ["Frozen one", "Frozen two"], "\(written.map { $0.extended?.iptc?.title })")
        #expect(written[0].copyright == "© Frozen" && written[0].extended?.iptc?.keywords == ["Kyoto"])
        h.gates.release("promote")
    }

    @Test("A descriptive set that cannot be read fails the item before any render; the original's values are never exported in its place")
    func damagedSetFailsTheItem() async throws {
        let h = Harness(formats: ExportFormat.allCases, metadataReader: FileMetadataReader())
        try await h.open()
        let photo = try h.photo(0)
        h.memory.state.withLock { $0.failDescriptives = PhotoError(.integrityFailure, safeDiagnostic: "a revision names a descriptive set that is not stored") }
        let job = try await h.queue([photo]).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .failed && item.outcomeCode == PhotoErrorCode.integrityFailure.rawValue, "\(item.state) \(item.outcomeCode ?? "")")
        #expect(item.outcomeDetail == ExportCoordinator.descriptiveUnreadableRemedy, "its own sentence, not \"the written file did not verify\"")
        #expect(h.renderer.renders == 0 && h.encoderLog.calls.isEmpty && h.finals.isEmpty)
    }

    @Test("The {copyright} watermark token is the effective copyright under every policy, None included; an explicitly empty catalog value draws nothing")
    func watermarkCopyrightToken() async throws {
        let h = Harness(formats: ExportFormat.allCases, metadataReader: FileMetadataReader())
        try await h.open()
        let plain = try h.photo(0)
        let owned = try h.photo(1)
        let cleared = try h.photo(2)
        try Self.describe(h, owned, fields: [.copyright: "Ada Lovelace"])
        try Self.describe(h, cleared, fields: [.copyright: ""])
        let reference = try S21cCoordinatorTests.reference(.defaultTextSpec)
        for policy in ExportMetadataPolicy.allCases {
            let settings = ExportSettings(format: .jpeg).with(metadata: .defaults(for: policy)).with(watermark: reference)
            let job = try await h.queue([plain, owned, cleared], settings: settings).jobID
            try await h.settle(job)
            #expect(h.memory.items(job).allSatisfy { $0.state == .succeeded })
            let texts = h.renderer.state.withLock { $0.requests.suffix(3).map { $0.watermark?.text } }
            #expect(texts == ["© 2025 © File", "© 2025 Ada Lovelace", "© 2025"], "\(policy): \(texts)")
        }
        // The pure rule, as the placement preview uses it.
        let file = Self.fileMetadata(ExportMetadataSettings())
        #expect(ExportCoordinator.watermarkTokenValues(file).copyright == "© File")
        let override = ExportDescriptive(overrides: [.copyright: "Ada Lovelace"], keywords: .empty)
        #expect(ExportCoordinator.watermarkTokenValues(file, descriptive: override) == WatermarkTokenValues(year: "2025", copyright: "Ada Lovelace"))
    }

    // MARK: {title} in names

    @Test("{title}: the planner renders each target's effective title; a title-only template blocks a photo without one; the title read is the frozen revision's (the catalog's value, else the file's; explicitly empty is none)")
    func titleInNames() async throws {
        let template = try FilenameTemplate(version: FilenameTemplate.exportVersion,
                                            segments: [.token(.title), .literal("_"), .token(.originalStem)])
        let titleOnly = try FilenameTemplate(version: FilenameTemplate.exportVersion, segments: [.token(.title)])
        func target(_ index: Int, title: String?) -> ExportPlanTarget {
            ExportPlanTarget(variantID: VariantID(), sourceRootID: S21dFanOutTests.sourceRoot, relativePath: "2026/IMG_\(index).CR3", captureTime: nil,
                             camera: "Canon EOS R7", orientedWidth: 6960, orientedHeight: 4640, status: .ready, removed: false, title: title)
        }
        let targets = [target(1, title: "Kyoto: Dusk"), target(2, title: nil), target(3, title: "Kyoto: Dusk")]
        let named = FanOutPlanner.plan(targets: targets, configs: [S21dFanOutTests.config("Titled", naming: ExportNamingSpec(template: template))],
                                       grants: S21dFanOutTests.grants)
        #expect(named.map(\.stem) == ["Kyoto_ Dusk_IMG_1", "_IMG_2", "Kyoto_ Dusk_IMG_3"], "\(named.map(\.stem))")
        let bare = FanOutPlanner.plan(targets: targets, configs: [S21dFanOutTests.config("Bare", naming: ExportNamingSpec(template: titleOnly))],
                                      grants: S21dFanOutTests.grants)
        #expect(bare[0].stem == "Kyoto_ Dusk" && bare[2].stem == "Kyoto_ Dusk", "equal titles get the existing -2 suffix at allocation")
        #expect(bare[1].status == .blocked(FilenameTemplate.RenderProblem.emptyStem.message), "\(bare[1].status)")
        let allocated = FanOutPlanner.allocate(bare, occupied: { _ in [] }, reserved: { _ in [] })
        #expect(allocated.compactMap(\.predictedName) == ["Kyoto_ Dusk.jpg", "Kyoto_ Dusk-2.jpg"], "\(allocated.compactMap(\.predictedName))")
        #expect(ExportCoordinator.usesTitle([S21dFanOutTests.config("Titled", naming: ExportNamingSpec(template: template))]))
        #expect(!ExportCoordinator.usesTitle([S21dFanOutTests.config("Plain")]))

        // The title of a revision, through the coordinator and the store.
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let set = try h.photo(0), fromFile = try h.photo(1), cleared = try h.photo(2), none = try h.photo(3)
        try Self.describe(h, set, fields: [.title: "Catalog title"], file: [.title: "File title"])
        try Self.describe(h, fromFile, file: [.title: "File title"])
        try Self.describe(h, cleared, fields: [.title: ""], file: [.title: "File title"])
        let keys = [set, fromFile, cleared, none].map { FrozenRevisionKey(revisionID: $0.revision, variantID: $0.variant) }
        let titles = try await h.coordinator.effectiveTitles(keys)
        #expect(titles == [keys[0]: "Catalog title", keys[1]: "File title"], "\(titles)")
        // A revision asked for under another variant is not answered.
        let crossed = FrozenRevisionKey(revisionID: set.revision, variantID: fromFile.variant)
        #expect(try await h.coordinator.effectiveTitles([crossed]).isEmpty)
        h.memory.state.withLock { $0.failDescriptives = PhotoError(.databaseFailure, safeDiagnostic: "catalog read failed") }
        await #expect(throws: PhotoError.self) { _ = try await h.coordinator.effectiveTitles(keys) }
    }
}
