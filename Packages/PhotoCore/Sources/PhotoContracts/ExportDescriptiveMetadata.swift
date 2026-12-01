import Foundation
import PhotoDomain

// Catalog metadata in exports (S21e; C19-16). The catalog side of an export item's metadata and
// how it is laid over what the original file carries.

/// One revision an export item or a draft row names.
public struct FrozenRevisionKey: Sendable, Hashable {
    public let revisionID: RevisionID
    public let variantID: VariantID

    public init(revisionID: RevisionID, variantID: VariantID) {
        self.revisionID = revisionID
        self.variantID = variantID
    }
}

/// The descriptive metadata of one revision as the catalog stores it (an export item reads exactly
/// its frozen revision's; a damaged set fails the item, it is never replaced by the file's values).
public struct FrozenDescriptive: Sendable, Hashable {
    public let revisionID: RevisionID
    public let variantID: VariantID
    /// `revisions.descriptive_hash` (nil: the empty set).
    public let descriptiveHash: SHA256Digest?
    /// The explicit field values and the keyword IDs of the revision.
    public let set: DescriptiveSet
    /// The values the file declared at import (`assets.metadata`): what the Metadata panel shows
    /// for a field the catalog does not set.
    public let file: [DescriptiveField: String]
    /// The rows of the set's keywords and of every ancestor of them, tombstones included.
    public let keywords: [Keyword]

    public init(revisionID: RevisionID, variantID: VariantID, descriptiveHash: SHA256Digest?, set: DescriptiveSet,
                file: [DescriptiveField: String], keywords: [Keyword]) {
        self.revisionID = revisionID
        self.variantID = variantID
        self.descriptiveHash = descriptiveHash
        self.set = set
        self.file = file
        self.keywords = keywords
    }

    public var key: FrozenRevisionKey { FrozenRevisionKey(revisionID: revisionID, variantID: variantID) }

    /// What an output of this revision takes from the catalog.
    public var exportDescriptive: ExportDescriptive { ExportDescriptive(set: set, definitions: keywords) }

    /// The title the Metadata panel shows at this revision (the catalog's, else the file's), or nil
    /// when there is none: the filename template's `{title}`.
    public var effectiveTitle: String? {
        let value = set.effective(.title, file: file).text
        return value.isEmpty ? nil : value
    }
}

extension OutputExtendedMetadata {
    /// What ``carryOverIIMBoundsInXMPOnly()`` moved.
    public struct MovedToXMPOnly: Sendable, Hashable {
        public var fields: Set<DescriptiveField> = []
        public var keywords = false
    }

    /// The IPTC-IIM rule every field shares with the caption (S21e): a value of ``iptc`` that is
    /// longer than its IPTC-IIM dataset bound leaves the IPTC text (so it never reaches ImageIO's
    /// IPTC dictionary, where it could be cut) and goes to ``xmpOnly``, whole. The by-lines move
    /// together when one of them is too long, and so do the keywords: an IPTC-IIM list is written
    /// whole or not at all. The caption is handled where it is set (``xmpDescription``); a country
    /// code longer than its three bytes moves too (batch B1-J). Returns what moved. (Since batch B1-J
    /// a JPEG's or TIFF's IIM carries the prefix of such a keyword list before its first keyword over
    /// 64 bytes: `IPTCIIM` in PhotoImaging.)
    @discardableResult
    public mutating func carryOverIIMBoundsInXMPOnly() -> MovedToXMPOnly {
        var moved = MovedToXMPOnly()
        guard var text = iptc else { return moved }
        var only = xmpOnly ?? OutputIPTC()
        func over(_ value: String?, _ field: DescriptiveField) -> Bool {
            value.map { !ExportDescriptiveLimits.fitsIIM($0, for: field) } ?? false
        }
        if over(text.title, .title) {
            only.title = text.title
            text.title = nil
            moved.fields.insert(.title)
        }
        if text.creators.contains(where: { !ExportDescriptiveLimits.fitsIIM($0, for: .creator) }) {
            only.creators = text.creators
            text.creators = []
            moved.fields.insert(.creator)
        }
        if over(text.copyrightNotice, .copyright) {
            only.copyrightNotice = text.copyrightNotice
            text.copyrightNotice = nil
            moved.fields.insert(.copyright)
        }
        if over(text.sublocation, .sublocation) {
            only.sublocation = text.sublocation
            text.sublocation = nil
            moved.fields.insert(.sublocation)
        }
        if over(text.city, .city) {
            only.city = text.city
            text.city = nil
            moved.fields.insert(.city)
        }
        if over(text.provinceState, .state) {
            only.provinceState = text.provinceState
            text.provinceState = nil
            moved.fields.insert(.state)
        }
        if over(text.country, .country) {
            only.country = text.country
            text.country = nil
            moved.fields.insert(.country)
        }
        // Batch B1-J: an original's country code longer than 2:100's three bytes (never a catalog value).
        if let code = text.countryCode, code.utf8.count > ExportDescriptiveLimits.maximumIIMCountryCodeBytes {
            only.countryCode = code
            text.countryCode = nil
        }
        if text.keywords.contains(where: { $0.utf8.count > ExportDescriptiveLimits.maximumIIMKeywordBytes }) {
            only.keywords = text.keywords
            text.keywords = []
            moved.keywords = true
        }
        iptc = text.isEmpty ? nil : text
        xmpOnly = only.isEmpty ? nil : only
        return moved
    }
}

extension OutputMetadata {
    /// The canonical name of a catalog field in ``catalogFields``.
    public static func catalogFieldName(_ field: DescriptiveField) -> String {
        switch field {
        case .title: "Title"
        case .caption: "Caption"
        case .creator: "Creator"
        case .copyright: "Copyright"
        case .sublocation: "Sublocation"
        case .city: "City"
        case .state: "State"
        case .country: "Country"
        }
    }

    public static let catalogKeywordsName = "Keywords"

    /// `self` is what the original file carries under `settings` (already filtered by the policy).
    /// The result carries, for every field the policy admits and the catalog sets, the catalog's
    /// value instead (S21e):
    ///
    /// - **creator**: `artist` (Exif Artist, as before) and, with All supported, the IPTC creator;
    /// - **copyright**: `copyright` (Exif Copyright) and, with All supported, the IPTC copyright notice;
    /// - **title**, **caption** (All supported): the IPTC title and caption; a caption over IPTC-IIM's
    ///   2,000 bytes goes to ``OutputExtendedMetadata/xmpDescription`` instead (XMP only, whole) and
    ///   is noted in ``catalogNotes``;
    /// - every other value, and the keyword list, follows the same rule with its own IPTC-IIM
    ///   dataset bound (``OutputExtendedMetadata/carryOverIIMBoundsInXMPOnly()``): too long for
    ///   IPTC-IIM means XMP only, whole, and a note per field;
    /// - **sublocation**, **city**, **state**, **country** (All supported without "Exclude
    ///   location"): the IPTC location text; a catalog country also drops the original's country
    ///   code, which nothing in the catalog confirms;
    /// - **keywords** (All supported with the Keywords choice): the flat and the hierarchical list;
    ///   with "Remove person info" (``ExportMetadataSettings/removePersonInfo``) without the people.
    ///
    /// An explicitly empty catalog value removes the field from the output; a value over its field's
    /// bound (``ExportDescriptiveLimits``) removes it too and is listed in ``catalogNotWritten``. A
    /// field the catalog does not set keeps the original's value, and with nothing from the catalog
    /// the result equals `self`. GPS, serial numbers and every capture field are untouched.
    public func applying(_ descriptive: ExportDescriptive, settings: ExportMetadataSettings) -> OutputMetadata {
        let fields = ExportDescriptivePolicy.fields(settings)
        // The Keywords choice applies to a photo that has an exportable keyword at all; with "Remove
        // person info" the list written is the one without people (it may then be empty, and the
        // item's record still says that people were left out).
        let writesKeywords = ExportDescriptivePolicy.writesKeywords(settings) && !descriptive.keywords.isEmpty
        let keywordList = descriptive.keywords(for: settings)
        let touched = DescriptiveField.panelOrder.filter { fields.contains($0) && descriptive.overrides[$0] != nil }
        guard !touched.isEmpty || writesKeywords else { return self }
        var result = self
        let all = settings.policy == .allSupported
        var extended = result.extended ?? OutputExtendedMetadata()
        var iptc = extended.iptc ?? OutputIPTC()
        // A value the original carried as XMP only is replaced like any other: the catalog's value
        // is set in the IPTC text first and moves again below if it is too long itself.
        var only = extended.xmpOnly ?? OutputIPTC()
        var notWritten: [String] = []
        var captionXMPOnly = false
        for field in touched {
            let value: String?
            switch descriptive.resolution(of: field) {
            case .embedded: continue
            case .write(let text): value = text
            case .remove: value = nil
            case .tooLong:
                value = nil
                notWritten.append("\(Self.catalogFieldName(field)) (\(ExportDescriptiveLimits.boundText(for: field)))")
            }
            switch field {
            case .creator:
                result.artist = value
                iptc.creators = value.map { [$0] } ?? []
                only.creators = []
            case .copyright:
                result.copyright = value
                iptc.copyrightNotice = value
                only.copyrightNotice = nil
            case .title:
                iptc.title = value
                only.title = nil
            case .caption:
                if let value, !ExportDescriptiveLimits.captionFitsIIM(value) {
                    iptc.caption = nil
                    extended.xmpDescription = value
                    captionXMPOnly = true
                } else {
                    iptc.caption = value
                    extended.xmpDescription = nil
                }
            case .sublocation:
                iptc.sublocation = value
                only.sublocation = nil
            case .city:
                iptc.city = value
                only.city = nil
            case .state:
                iptc.provinceState = value
                only.provinceState = nil
            case .country:
                iptc.country = value
                iptc.countryCode = nil
                only.country = nil
                only.countryCode = nil
            }
        }
        var names = touched.map(Self.catalogFieldName)
        var notes: [String] = []
        if all {
            if writesKeywords {
                // A list over an entry or byte bound arrives empty: not written at all, and recorded.
                iptc.keywords = keywordList.flat
                only.keywords = []
                extended.hierarchicalKeywords = keywordList.hierarchical
                names.append(Self.catalogKeywordsName)
                notWritten.append(contentsOf: keywordList.notWritten)
                result.catalogKeywords = OutputCatalogKeywords(flat: keywordList.computedFlat, hierarchy: keywordList.computedHierarchical)
                result.catalogPersonInfo = OutputPersonInfo(removed: ExportDescriptivePolicy.removesPersonInfo(settings),
                                                            keywordsLeftOut: keywordList.personKeywordsLeftOut)
            }
            extended.iptc = iptc.isEmpty ? nil : iptc
            extended.xmpOnly = only.isEmpty ? nil : only
            // The IPTC-IIM rule: a catalog value longer than its dataset bound is XMP only, whole, and
            // noted. (A value of the original that is too long was moved by the reader, without a
            // note: the record describes the catalog's part.)
            let moved = extended.carryOverIIMBoundsInXMPOnly()
            for field in touched {
                if field == .caption ? captionXMPOnly : moved.fields.contains(field) {
                    notes.append(ExportDescriptiveLimits.xmpOnlyNote(for: field))
                }
            }
            if writesKeywords, moved.keywords { notes.append(ExportDescriptiveLimits.keywordsXMPOnlyNote) }
            result.extended = extended
        }
        result.catalogFields = names
        result.catalogNotWritten = notWritten
        result.catalogNotes = notes
        return result
    }

    /// The provenance record of the catalog's part (nil when it contributed nothing). The counts and
    /// the SHA-256 (`digest` of ``ExportCatalogMetadataProvenance/keywordListBytes(flat:hierarchy:)``)
    /// describe the keyword lists as the export flags give them, written or not; the lists actually
    /// written are recorded in full when they fit the record. A list that was not written is nil
    /// here and named in `notWritten`.
    public func catalogProvenance(descriptiveHash: SHA256Digest?, digest: (Data) -> SHA256Digest) -> ExportCatalogMetadataProvenance? {
        guard !catalogFields.isEmpty else { return nil }
        let computed = catalogKeywords
        let flat = extended?.writtenKeywords ?? []
        let hierarchy = extended?.hierarchicalKeywords ?? []
        let listed = computed != nil && ExportCatalogMetadataProvenance.listsFit(flat: flat, hierarchy: hierarchy)
        return ExportCatalogMetadataProvenance(
            descriptiveHash: descriptiveHash?.hex, fields: catalogFields, notWritten: catalogNotWritten,
            flatKeywords: computed?.flat.count ?? 0, hierarchicalKeywords: computed?.hierarchy.count ?? 0,
            keywordList: listed && !flat.isEmpty ? flat : nil, hierarchyList: listed && !hierarchy.isEmpty ? hierarchy : nil,
            keywordListSHA256: computed.map {
                digest(ExportCatalogMetadataProvenance.keywordListBytes(flat: $0.flat, hierarchy: $0.hierarchy)).hex
            },
            notes: catalogNotes, personInfoRemoved: catalogPersonInfo?.removed, personKeywordsLeftOut: catalogPersonInfo?.keywordsLeftOut
        )
    }

    /// An upper estimate of this output's XMP packet (S21e): every text it may carry, as written
    /// (XML-escaped), plus per-field and per-entry allowances and a fixed part. The export refuses
    /// an item whose estimate is over ``ExportDescriptiveLimits/maximumXMPPacketBytes`` before
    /// it renders; the encoders check the packet they actually serialize.
    public var estimatedXMPPacketBytes: Int {
        let escaped = ExportDescriptiveLimits.xmlEscapedByteCount
        var texts = [software, make, model, artist, copyright, dateTimeOriginal, subsecTimeOriginal, lensMake, lensModel].compactMap { $0 }
        var entries: [String] = []
        if let extended {
            texts += [extended.bodySerialNumber, extended.lensSerialNumber, extended.label, extended.xmpDescription].compactMap { $0 }
            if let iptc = extended.iptc {
                texts += [iptc.title, iptc.caption, iptc.city, iptc.provinceState, iptc.country, iptc.countryCode, iptc.sublocation,
                          iptc.copyrightNotice].compactMap { $0 }
                entries += iptc.creators + iptc.keywords
            }
            if let only = extended.xmpOnly {
                texts += [only.title, only.city, only.provinceState, only.country, only.countryCode, only.sublocation,
                          only.copyrightNotice].compactMap { $0 }
                entries += only.creators + only.keywords
            }
            entries += extended.hierarchicalKeywords
        }
        let textBytes = texts.reduce(0) { $0 + escaped($1) } + entries.reduce(0) { $0 + escaped($1) }
        return ExportDescriptiveLimits.xmpPacketEstimate(textBytes: textBytes, fields: texts.count, entries: entries.count)
    }

    /// The typed refusal of an item whose metadata cannot fit one packet (nothing is written for it).
    public static let metadataTooLarge = PhotoError(.invalidInput, safeDiagnostic: ExportDescriptiveLimits.metadataTooLargeReason)

    /// What a completed item's note says about catalog values that were not written, or nil
    /// (``ExportNotWrittenNote``: the Export workspace reads the entries back from it).
    public var catalogNotWrittenNote: String? { ExportNotWrittenNote.text(catalogNotWritten) }

    /// The typed refusal of an item one of whose values could not be set in the file's metadata
    /// ("metadata could not be written: Title"): nothing is promoted for it.
    public static func metadataNotWritten(_ field: String) -> PhotoError {
        PhotoError(.ioFailure, safeDiagnostic: ExportDescriptiveLimits.metadataNotWrittenReason(field))
    }
}
