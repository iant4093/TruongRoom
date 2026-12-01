import Foundation

// Catalog metadata in exports (S21e; S19 brief C19-16; S21 brief 5.5; ADR-045 item 2, ADR-052
// item 2). S19c lets the user set title, caption, creator, copyright, location text and keywords
// in the catalog; an export writes the **effective** value of each field its metadata policy
// admits: the catalog's value where the photo's frozen revision sets one, otherwise the value the
// original file carries (exactly what the export wrote before this slice).
//
// What is frozen when a job is queued: every item names one immutable revision
// (`job_items.revision_id`), and descriptive metadata travels on revisions, so the field values
// and the keyword assignment of an item are those of the Queue click (or of the moment the photo
// was added to the draft, with "Export As Added"). A later edit creates a new revision and never
// reaches a queued item. A keyword's **definition** (name, synonyms, export flags, parent) is a
// catalog row, not part of a revision: an item uses the definitions as they are when it renders.

/// Bounds of the descriptive values an output carries. Each field has the bound that fits it; a
/// value is written whole or not at all, never shortened.
///
/// | Field | Bound | Over the bound |
/// |---|---|---|
/// | title, creator, copyright, sublocation, city, state, country | 1,024 UTF-8 bytes (the bound the export already applies to the original's text and to a text value of the JPEG XL Exif stream) | not written; listed as not written; the original's value is never written in its place |
/// | caption | the catalog's own limit, 2,000 Unicode scalars (``DescriptiveText/maximumScalars``) | cannot occur for a catalog value; an original's longer caption is not written |
/// | caption in IPTC-IIM | 2,000 bytes (the standard's limit of dataset 2:120) | written as XMP `dc:description` only; recorded as "caption: XMP only, too long for IIM" |
/// | every other field in IPTC-IIM | its dataset's limit (``maximumIIMBytes(for:)``) | written whole in XMP only; recorded as "<field>: XMP only, too long for IIM" |
/// | keywords in IPTC-IIM | 64 bytes each (dataset 2:25), and in a JPEG the APP13 segment (``maximumJPEGIIMBytes``) | batch B1-J (ADR-096 item 3): JPEG and TIFF IIM carry the longest prefix of the list whose keywords fit 64 bytes each and the container; `dc:subject` carries all of them; a keyword over 64 bytes is also recorded as "keywords: XMP only, too long for IIM", and the item's note says "IPTC keywords limited to N; full list in XMP" (``ExportIPTCNote``) |
///
/// The IPTC-IIM bounds are the maximum octet counts of the record 2 datasets in the IPTC-NAA
/// Information Interchange Model 4.2 (chapter 6). **Source: IIM 4.2 from memory, unverified
/// against the spec text.** Measured on macOS 27.0.1 (batch B1-J): ImageIO's JPEG and TIFF writers
/// write a longer value whole (never cut, never dropped), from the IPTC dictionary and from the XMP
/// object alike, so the export hands neither of them such a value for IIM (the TIFF's IIM block is
/// the export's own; ``ExportIPTCNote``).
public enum ExportDescriptiveLimits {
    /// One text value other than the caption, in UTF-8 bytes.
    public static let maximumTextBytes = 1024
    /// The caption, in Unicode scalars: what the catalog accepts.
    public static let maximumCaptionScalars = DescriptiveText.maximumScalars
    /// The caption's IPTC-IIM carrier (dataset 2:120), in bytes.
    public static let maximumIIMCaptionBytes = 2000
    /// The provenance note of a caption that is too long for IPTC-IIM.
    public static let captionXMPOnlyNote = "caption: XMP only, too long for IIM"
    /// One keyword in IPTC-IIM (dataset 2:25 Keywords), in bytes.
    public static let maximumIIMKeywordBytes = 64
    /// Batch B1-J (measured on macOS 27.0.1): the largest IPTC-IIM block (record 1 and 2 datasets)
    /// ImageIO's JPEG writer stores correctly. Its APP13 segment is the 2 length bytes, the
    /// "Photoshop 3.0" signature (14), resource 0x0404's header (12), the IIM block padded to even, and
    /// resource 0x0425 (the block's MD5, 28): 65,535 bytes at most. One byte more and ImageIO writes
    /// the segment length modulo 65,536: a corrupt segment, or (from 65,536) a cut block. The export
    /// never hands it more (``ExportIPTCNote``).
    public static let maximumJPEGIIMBytes = 65_478
    /// Record 1 dataset 1:90 (UTF-8, 8 bytes) and record 2 dataset 2:00 (version, 7 bytes): the part
    /// of every IIM block ImageIO writes besides the values.
    public static let iimEnvelopeBytes = 15
    /// One IIM dataset of `valueBytes` (a standard dataset: 5 header bytes; an extended one beyond 32,767).
    public static func iimDatasetBytes(_ valueBytes: Int) -> Int { valueBytes < 32_768 ? 5 + valueBytes : 9 + valueBytes }
    /// 2:100 Country/Primary Location Code (three letters).
    public static let maximumIIMCountryCodeBytes = 3
    /// The provenance note of a keyword list with an entry too long for IPTC-IIM: `dc:subject` carries
    /// every keyword; since batch B1-J a JPEG's or TIFF's IIM carries the keywords before that entry
    /// (``ExportIPTCNote`` says how many).
    public static let keywordsXMPOnlyNote = "keywords: XMP only, too long for IIM"

    /// The size bound of a field's IPTC-IIM dataset in bytes (IIM 4.2, record 2): 2:05 Object Name
    /// 64, 2:120 Caption/Abstract 2,000, 2:80 By-line 32, 2:116 Copyright Notice 128, 2:92
    /// Sub-location 32, 2:90 City 32, 2:95 Province/State 32, 2:101 Country/Primary Location Name 64.
    public static func maximumIIMBytes(for field: DescriptiveField) -> Int {
        switch field {
        case .title: 64
        case .caption: maximumIIMCaptionBytes
        case .creator: 32
        case .copyright: 128
        case .sublocation: 32
        case .city: 32
        case .state: 32
        case .country: 64
        }
    }

    /// The value fits its field's IPTC-IIM dataset; a longer one is carried by XMP only, whole.
    public static func fitsIIM(_ text: String, for field: DescriptiveField) -> Bool {
        text.utf8.count <= maximumIIMBytes(for: field)
    }

    /// The provenance note of a value that is too long for its IPTC-IIM dataset
    /// ("title: XMP only, too long for IIM").
    public static func xmpOnlyNote(for field: DescriptiveField) -> String {
        field == .caption ? captionXMPOnlyNote : "\(field.rawValue): XMP only, too long for IIM"
    }

    /// The item fails with "metadata could not be written: <field>" when a value the policy and
    /// the item's record say is written cannot be set in the file's metadata.
    public static let metadataNotWrittenReasonPrefix = "metadata could not be written: "
    public static func metadataNotWrittenReason(_ field: String) -> String { metadataNotWrittenReasonPrefix + field }
    /// Entries of the flat keyword list (`dc:subject`).
    public static let maximumFlatKeywords = 1024
    /// Entries of the hierarchical list (`lr:hierarchicalSubject`): one per assigned keyword.
    public static let maximumHierarchicalKeywords = DescriptiveSet.maximumKeywords
    /// Bytes of the flat list's text as it is written into an XMP packet (``xmlEscapedByteCount(_:)``
    /// of every entry): 256 KiB.
    public static let maximumFlatKeywordBytes = 262_144
    /// Bytes of the hierarchy's text as written: 512 KiB.
    public static let maximumHierarchyBytes = 524_288
    /// A keyword list over an entry or byte bound is not written at all (never a partial list).
    public static let keywordsOverBoundNote = "keywords: over the export size bound"
    public static let hierarchyOverBoundNote = "keyword hierarchy: over the export size bound"
    /// The hierarchy never names a keyword the flat list leaves out, so it goes with it.
    public static let hierarchyWithoutKeywordsNote = "keyword hierarchy: not written without the keyword list"

    /// The XMP packet of one output (the encoders' existing bound; not raised by S21e).
    public static let maximumXMPPacketBytes = 1 << 20
    /// Allowances of the packet-size estimate (``xmpPacketEstimate(textBytes:fields:entries:)``): markup
    /// and indentation around one array entry and around one field, and the packet's fixed part
    /// (wrapper, namespaces, capture fields, padding).
    public static let xmpEntryAllowance = 40
    public static let xmpFieldAllowance = 150
    public static let xmpFixedAllowance = 8192
    /// The item fails with this reason when its metadata cannot fit one packet.
    public static let metadataTooLargeReason = "metadata too large to write"

    /// UTF-8 bytes of `text` as XML element content: `&` is 5 bytes, `<` and `>` are 4.
    public static func xmlEscapedByteCount(_ text: String) -> Int {
        var count = 0
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "&"): count += 5
            case UInt8(ascii: "<"), UInt8(ascii: ">"): count += 4
            default: count += 1
            }
        }
        return count
    }

    /// An upper estimate of a packet: its text as written, plus the allowances.
    public static func xmpPacketEstimate(textBytes: Int, fields: Int, entries: Int) -> Int {
        xmpFixedAllowance + textBytes + fields * xmpFieldAllowance + entries * xmpEntryAllowance
    }

    /// The largest packet the bounds allow: both keyword lists at their byte and entry bounds, a
    /// 2,000-character caption of `&` (10,000 bytes written), and the seven 1,024-byte fields, each
    /// of `&` (5,120 bytes written), the creator and the copyright carried twice (as IPTC and as
    /// TIFF properties). 913,644 bytes: 134,932 under the 1,048,576-byte bound.
    public static let worstCasePacketEstimate = xmpPacketEstimate(
        textBytes: maximumFlatKeywordBytes + maximumHierarchyBytes + maximumCaptionScalars * 5 + 9 * maximumTextBytes * 5,
        fields: 10, entries: maximumFlatKeywords + maximumHierarchicalKeywords
    )
    /// The separator of a hierarchical entry ("Places|Japan|Kyoto").
    public static let hierarchySeparator: Character = "|"
    /// UTF-8 bytes of keyword and hierarchy text an item's provenance lists in full (the record is
    /// bounded at 64 KiB); longer lists are recorded by count and SHA-256 only.
    public static let maximumProvenanceKeywordBytes = 24 * 1024

    /// The value may be written for `field`.
    public static func fits(_ text: String, for field: DescriptiveField) -> Bool {
        field == .caption ? text.unicodeScalars.count <= maximumCaptionScalars : text.utf8.count <= maximumTextBytes
    }

    /// A caption that fits IPTC-IIM's dataset; a longer one is carried by XMP only.
    public static func captionFitsIIM(_ text: String) -> Bool { fitsIIM(text, for: .caption) }

    /// The words of a field's bound, for the not-written record.
    public static func boundText(for field: DescriptiveField) -> String {
        field == .caption ? "longer than 2,000 characters" : "longer than 1,024 bytes"
    }
}

/// The note of a completed export item about metadata that was not written (a catalog value over
/// its bound, a keyword list over its size bound) and, batch B1-J (ADR-096 item 3), about what a
/// JPEG's or TIFF's IPTC-IIM left out (``ExportIPTCNote``): the text stored with the item
/// (`job_items.outcome_detail`, after a durability note when there is one) and what the Export
/// workspace reads back from it. One format, written and parsed here.
///
/// "Not written: Title (longer than 1,024 bytes); keywords: over the export size bound."
/// "Not written: Title (longer than 1,024 bytes). IPTC keywords limited to 75; full list in XMP."
/// "IPTC title, caption not written (too long); full values in XMP."
///
/// Each "Not written" reason is one entry, and so is the IPTC sentence (one line per item).
public enum ExportNotWrittenNote {
    public static let prefix = "Not written: "
    static let separator = "; "
    static let terminator = "."

    /// The note of `entries`, or nil when there is none.
    public static func text(_ entries: [String]) -> String? {
        entries.isEmpty ? nil : prefix + entries.joined(separator: separator) + terminator
    }

    /// The note of `entries` followed by the item's IPTC-IIM line (``ExportIPTCNote``), or nil when
    /// there is neither.
    public static func text(_ entries: [String], iptc: String?) -> String? {
        let parts = [text(entries), iptc.map { $0 + terminator }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The IPTC sentence at the end of a stored detail and the detail before it.
    private static func split(_ detail: String) -> (rest: Substring, iptc: Substring?) {
        guard detail.hasSuffix(ExportIPTCNote.suffix + terminator),
              let start = detail.range(of: ExportIPTCNote.prefix, options: .backwards),
              start.lowerBound == detail.startIndex || detail[detail.index(before: start.lowerBound)] == " "
        else { return (detail[...], nil) }
        var rest = detail[..<start.lowerBound]
        while rest.last == " " { rest = rest.dropLast() }
        return (rest, detail[start.lowerBound...])
    }

    /// The "Not written" sentence inside the part of a stored detail before its IPTC sentence.
    private static func notWritten(in detail: Substring) -> Substring? {
        guard let start = detail.range(of: prefix, options: .backwards), detail.hasSuffix(terminator) else { return nil }
        let note = detail[start.lowerBound...]
        return note.count > prefix.count + terminator.count ? note : nil
    }

    /// The note inside an item's stored detail (it is the detail's last part), or nil.
    public static func note(in detail: String?) -> String? {
        guard let detail else { return nil }
        let (rest, iptc) = split(detail)
        let parts = [notWritten(in: rest), iptc].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The entries of the note inside an item's stored detail (empty when there is none); the IPTC
    /// sentence is one entry, without its terminator.
    public static func entries(in detail: String?) -> [String] {
        guard let detail else { return [] }
        let (rest, iptc) = split(detail)
        var entries: [String] = []
        if let note = notWritten(in: rest) {
            entries = note.dropFirst(prefix.count).dropLast(terminator.count).components(separatedBy: separator).filter { !$0.isEmpty }
        }
        if let iptc { entries.append(String(iptc.dropLast(terminator.count))) }
        return entries
    }

    /// "1 metadata note", "2 metadata notes".
    public static func countText(_ count: Int) -> String { "\(count) metadata note\(count == 1 ? "" : "s")" }
}

/// Batch B1-J (ADR-096 item 3): the one line of an export item whose JPEG or TIFF IPTC-IIM left
/// something out. XMP is authoritative and complete; IPTC-IIM is best effort within its dataset
/// bounds (``ExportDescriptiveLimits/maximumIIMBytes(for:)``, 64 bytes per keyword) and its
/// container (``ExportDescriptiveLimits/maximumJPEGIIMBytes``), never an over-bound or cut entry.
///
/// - "IPTC keywords limited to 75; full list in XMP"
/// - "IPTC keywords not written (too long); full list in XMP" (the first keyword is over 64 bytes)
/// - "IPTC title, caption not written (too long); full values in XMP"
/// - "IPTC title not written (too long), keywords limited to 3; full values in XMP"
public enum ExportIPTCNote {
    public static let prefix = "IPTC "
    public static let suffix = " in XMP"

    /// The name of the original's country code (IIM 2:100, three bytes) in the line.
    public static let countryCodeName = "country code"

    /// The names of `fields` in the line, in panel order (the country code after the country).
    public static func names(_ fields: Set<DescriptiveField>, countryCode: Bool = false) -> [String] {
        var names: [String] = []
        for field in DescriptiveField.panelOrder where fields.contains(field) || (field == .country && countryCode) {
            if fields.contains(field) { names.append(field.rawValue) }
            if field == .country, countryCode { names.append(countryCodeName) }
        }
        return names
    }

    /// The line, or nil when IPTC-IIM left nothing out. `omitted` names the values too long for their
    /// dataset (XMP only; ``names(_:countryCode:)``); `keywordsWritten` of `keywordsTotal` keywords
    /// are in IIM, and `keywordTooLong` says the list stopped at a keyword over 64 bytes (rather than
    /// at the container).
    public static func text(omitted: [String], keywordsWritten: Int, keywordsTotal: Int, keywordTooLong: Bool) -> String? {
        var names = omitted
        var limited: String?
        if keywordsWritten < keywordsTotal {
            if keywordsWritten == 0 && keywordTooLong {
                names.append("keywords")
            } else {
                limited = "keywords limited to \(keywordsWritten)"
            }
        }
        let parts = [names.isEmpty ? nil : names.joined(separator: ", ") + " not written (too long)", limited].compactMap { $0 }
        guard !parts.isEmpty else { return nil }
        let onlyKeywords = names.allSatisfy { $0 == "keywords" }
        return prefix + parts.joined(separator: ", ") + "; " + (onlyKeywords ? "full list" : "full values") + suffix
    }
}

/// Which of two values a file declares for one descriptive field is "the file's value": the IPTC
/// one when the file has it, else the TIFF/Exif one. One rule for the import (what the Metadata
/// panel shows as "from file") and for the export's embedded side (S21e), so a photo the catalog
/// sets nothing for exports what the user sees. The arguments are the raw declared values; `nil`
/// means the file does not declare that one. With no IPTC value (or a blank one) the result **is**
/// the TIFF/Exif value, unchanged.
public enum FileDescriptiveValue {
    /// A blank IPTC value (empty, or only white space and control characters) counts as absent: it
    /// never hides the TIFF/Exif value, in the Library and in an export alike.
    public static func preferred(iptc: String?, exif: String?) -> String? {
        if let iptc, !isBlank(iptc) { return iptc }
        return exif
    }

    public static func isBlank(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }
    }

    /// IPTC repeatable values (by-lines) as the one text the panel shows.
    public static func joined(_ values: [String]) -> String { values.joined(separator: ", ") }
}

/// Which catalog fields each metadata policy writes (the policy × field matrix).
///
/// | Field | None except required | Copyright and capture (default) | All supported |
/// |---|---|---|---|
/// | creator, copyright | no | yes (S21 brief 5.5) | yes |
/// | title, caption | no | no | yes |
/// | sublocation, city, state, country | no | no | only without "Exclude location" (ADR-052 item 2) |
/// | keywords | no | no | only with the Keywords choice (settings `metadata.keywords`) |
public enum ExportDescriptivePolicy {
    public static let locationFields: Set<DescriptiveField> = [.sublocation, .city, .state, .country]

    /// The text fields whose effective value the policy writes.
    public static func fields(_ settings: ExportMetadataSettings) -> Set<DescriptiveField> {
        switch settings.policy {
        case .requiredOnly:
            return []
        case .copyrightAndCapture:
            return [.creator, .copyright]
        case .allSupported:
            var fields: Set<DescriptiveField> = [.title, .caption, .creator, .copyright]
            if settings.includesLocation { fields.formUnion(locationFields) }
            return fields
        }
    }

    /// Catalog keywords are written (All supported with the Keywords choice).
    public static func writesKeywords(_ settings: ExportMetadataSettings) -> Bool {
        settings.policy == .allSupported && settings.keywords
    }

    /// Person keywords are left out of the written keywords ("Remove person info"; only where
    /// keywords are written at all).
    public static func removesPersonInfo(_ settings: ExportMetadataSettings) -> Bool {
        writesKeywords(settings) && settings.removePersonInfo
    }

    /// What the workspace says about people where keywords are written.
    public static let personInfoSentence = "People's names are left out."

    /// What the Export workspace says will be written, per policy (never more than is true).
    public static func summary(_ settings: ExportMetadataSettings) -> String {
        switch settings.policy {
        case .requiredOnly:
            return "No title, caption, creator, copyright or keywords are written."
        case .copyrightAndCapture:
            return "Creator and copyright are the values you set in the Library; where you set none, the original file's. "
                + "Title, caption and keywords are not written. " + overLongSentence
        case .allSupported:
            let location = settings.includesLocation ? ", creator, copyright and location text" : ", creator and copyright"
            let keywords = settings.keywords
                ? "Keywords are written as a flat list and as a hierarchy; a keyword that is not set to export is left out."
                : "Keywords are not written."
            let people = removesPersonInfo(settings) ? personInfoSentence + " " : ""
            return "Title, caption\(location) are the values you set in the Library; where you set none, the original file's. \(keywords) "
                + people + overLongSentence
        }
    }

    /// What happens to a value over its bound (never shortened, never silent): said under every
    /// policy that writes catalog values.
    public static let overLongSentence = "A value that is too long to write is left out and noted on the exported item."
}

/// The keywords one output carries, flattened by each keyword's export flags (S19 brief 2.4:
/// `include_on_export`, `export_parents`, `export_synonyms`; S21 brief 5.5).
///
/// - A keyword on the photo is exported only if it is live and set to export. One that is not
///   contributes nothing: not its name, not its synonyms, not its parents.
/// - With "export containing keywords", each live ancestor that is itself set to export is
///   exported too; an ancestor that is not is skipped (the walk continues above it). A deleted or
///   missing parent ends the walk, as the Keyword List shows such a keyword at the root.
///   **Unverified against Lightroom:** this ancestor walk (in particular: an ancestor that is not
///   set to export is skipped and the walk continues, and whether an ancestor's own "export
///   containing keywords" flag matters) follows the S19 brief's reading of the three flags, not a
///   measured Lightroom Classic export. It is on the Lightroom comparison list (throw-away
///   catalog) and may change.
/// - **Remove person info** (the settings' privacy choice, on by default): a keyword marked as a
///   person counts as "not set to export" everywhere in these rules. On the photo it contributes
///   nothing (not its name, not its synonyms, not a path, and its ancestors are not added because
///   of it; an ancestor still appears when another exported keyword brings it in). As an ancestor
///   of an exported keyword it is skipped like a non-exporting ancestor: it is in no path and not
///   in the flat list. ``personKeywordsLeftOut`` counts such keywords, never their names. With
///   the choice off, a person keyword follows the rules above like any other.
/// - An exported keyword or ancestor with "export synonyms" adds its synonyms.
/// - The flat list: the names, distinct by lookup key (NFC + case folding; of two spellings with
///   one key the one first in UTF-8 byte order is kept), ordered by lookup key bytes.
/// - The hierarchy: per exported keyword on the photo, its exported components from the root,
///   joined with `|`, in the same order rule. Every component is also in the flat list, so the
///   hierarchy never names a keyword the flat list leaves out. A path with a component that holds
///   `|` is left out of the hierarchy (its names stay in the flat list).
///
/// Bounds (``ExportDescriptiveLimits``): 1,024 entries and 256 KiB of written text for the flat
/// list, 512 paths and 512 KiB for the hierarchy. A list over a bound is **not written at all**
/// (never a partial list) and ``notWritten`` says so; without the flat list the hierarchy is not
/// written either. `computedFlat` and `computedHierarchical` stay complete, for the item's record.
public struct ExportKeywordList: Sendable, Hashable {
    /// The flat list to write (empty when it is over a bound).
    public let flat: [String]
    /// The hierarchy to write (empty when it, or the flat list, is over a bound).
    public let hierarchical: [String]
    /// The lists as the flags give them, whole.
    public let computedFlat: [String]
    public let computedHierarchical: [String]
    /// Why a list is not written (``ExportDescriptiveLimits/keywordsOverBoundNote`` …); empty when both are.
    public let notWritten: [String]
    /// Distinct person keywords (live and set to export) this list leaves out because person info
    /// is removed: those on the photo, and those skipped as ancestors. 0 when person info is kept.
    public let personKeywordsLeftOut: Int

    public static let empty = ExportKeywordList(flat: [], hierarchical: [])

    /// Applies the bounds to the computed lists.
    public init(flat computedFlat: [String], hierarchical computedHierarchical: [String], personKeywordsLeftOut: Int = 0) {
        self.personKeywordsLeftOut = personKeywordsLeftOut
        self.computedFlat = computedFlat
        self.computedHierarchical = computedHierarchical
        let flatFits = computedFlat.count <= ExportDescriptiveLimits.maximumFlatKeywords
            && Self.writtenBytes(computedFlat) <= ExportDescriptiveLimits.maximumFlatKeywordBytes
        let hierarchyFits = computedHierarchical.count <= ExportDescriptiveLimits.maximumHierarchicalKeywords
            && Self.writtenBytes(computedHierarchical) <= ExportDescriptiveLimits.maximumHierarchyBytes
        var reasons: [String] = []
        if !flatFits { reasons.append(ExportDescriptiveLimits.keywordsOverBoundNote) }
        if !computedHierarchical.isEmpty {
            if !hierarchyFits {
                reasons.append(ExportDescriptiveLimits.hierarchyOverBoundNote)
            } else if !flatFits {
                reasons.append(ExportDescriptiveLimits.hierarchyWithoutKeywordsNote)
            }
        }
        flat = flatFits ? computedFlat : []
        hierarchical = flatFits && hierarchyFits ? computedHierarchical : []
        notWritten = reasons
    }

    /// No keyword to export (an over-bound list is not "empty": it is recorded as not written).
    public var isEmpty: Bool { computedFlat.isEmpty && computedHierarchical.isEmpty }

    /// Bytes of a list's text as written into a packet.
    public static func writtenBytes(_ entries: [String]) -> Int {
        entries.reduce(0) { $0 + ExportDescriptiveLimits.xmlEscapedByteCount($1) }
    }

    /// `assigned`: the keyword IDs of the photo's frozen revision. `definitions`: the rows of
    /// those keywords and of their ancestors (tombstones included; unknown IDs are ignored).
    /// `removingPersonInfo`: person keywords count as not set to export.
    public init(assigned: [KeywordID], definitions: [Keyword], removingPersonInfo: Bool = false) {
        var byID: [KeywordID: Keyword] = [:]
        for keyword in definitions { byID[keyword.id] = keyword }
        var names: [String: String] = [:]
        var paths = Set<String>()
        var leftOut = Set<KeywordID>()
        // A live keyword that is set to export and is not a person being removed. A person keyword
        // that would otherwise be exported is counted (by ID: never its name).
        func exports(_ keyword: Keyword) -> Bool {
            guard keyword.attributes.includeOnExport else { return false }
            if removingPersonInfo, keyword.attributes.isPerson {
                leftOut.insert(keyword.id)
                return false
            }
            return true
        }
        func add(_ name: String) {
            let key = KeywordName.lookup(name)
            if let existing = names[key] {
                if Self.precedes(name, existing) { names[key] = name }
            } else {
                names[key] = name
            }
        }
        for id in assigned {
            guard let keyword = byID[id], !keyword.isDeleted, exports(keyword) else { continue }
            var exported = [keyword]
            if keyword.attributes.exportParents {
                var visited: Set<KeywordID> = [keyword.id]
                var current = keyword.parentID
                while let next = current, let parent = byID[next], !parent.isDeleted, visited.count <= KeywordTree.maximumDepth,
                      visited.insert(next).inserted {
                    if exports(parent) { exported.append(parent) }
                    current = parent.parentID
                }
            }
            for entry in exported {
                add(entry.name)
                if entry.attributes.exportSynonyms {
                    for synonym in entry.attributes.synonyms where KeywordName.isValid(synonym) { add(synonym) }
                }
            }
            let components = exported.reversed().map(\.name)
            if !components.contains(where: { $0.contains(ExportDescriptiveLimits.hierarchySeparator) }) {
                paths.insert(components.joined(separator: String(ExportDescriptiveLimits.hierarchySeparator)))
            }
        }
        let orderedFlat = names.sorted { first, second in
            first.key == second.key ? Self.precedes(first.value, second.value) : Self.precedes(first.key, second.key)
        }.map(\.value)
        let orderedPaths = paths.sorted { first, second in
            let a = KeywordName.lookup(first), b = KeywordName.lookup(second)
            return a == b ? Self.precedes(first, second) : Self.precedes(a, b)
        }
        self.init(flat: orderedFlat, hierarchical: orderedPaths, personKeywordsLeftOut: leftOut.count)
    }

    /// Byte order of the UTF-8 forms (Swift's `<` on strings compares by canonical equivalence and
    /// is not the order an independent reader reproduces).
    static func precedes(_ a: String, _ b: String) -> Bool {
        Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8))
    }
}

/// The catalog's descriptive metadata of one export item at its frozen revision: the explicit
/// field values (an empty text is the explicitly empty value) and the keywords to export.
public struct ExportDescriptive: Sendable, Hashable {
    /// What an output does about one field.
    public enum Resolution: Sendable, Hashable {
        /// The catalog sets no value: the original's own value is written, as before S21e.
        case embedded
        /// The catalog's value.
        case write(String)
        /// The catalog's value is explicitly empty: the field is not written at all (never the original's).
        case remove
        /// The catalog's value is longer than the field's bound (``ExportDescriptiveLimits``): nothing
        /// is written for the field, and it is listed as not written.
        case tooLong
    }

    public let overrides: [DescriptiveField: String]
    /// The photo's keywords by their export flags, people included ("Remove person info" off).
    public let keywords: ExportKeywordList
    /// The same with person keywords left out ("Remove person info" on).
    public let keywordsWithoutPersonInfo: ExportKeywordList

    /// No catalog value and no keyword: every output is exactly what it was before S21e.
    public static let none = ExportDescriptive(overrides: [:], keywords: .empty)

    /// `keywords` as given under either person choice (a list built by hand holds no person keyword).
    public init(overrides: [DescriptiveField: String], keywords: ExportKeywordList) {
        self.init(overrides: overrides, keywords: keywords, keywordsWithoutPersonInfo: keywords)
    }

    public init(overrides: [DescriptiveField: String], keywords: ExportKeywordList, keywordsWithoutPersonInfo: ExportKeywordList) {
        self.overrides = overrides
        self.keywords = keywords
        self.keywordsWithoutPersonInfo = keywordsWithoutPersonInfo
    }

    /// From a revision's set and the definitions of its keywords and their ancestors.
    public init(set: DescriptiveSet, definitions: [Keyword]) {
        overrides = set.fields
        keywords = ExportKeywordList(assigned: set.keywords, definitions: definitions)
        keywordsWithoutPersonInfo = ExportKeywordList(assigned: set.keywords, definitions: definitions, removingPersonInfo: true)
    }

    /// The keyword list an output with these settings writes.
    public func keywords(for settings: ExportMetadataSettings) -> ExportKeywordList {
        ExportDescriptivePolicy.removesPersonInfo(settings) ? keywordsWithoutPersonInfo : keywords
    }

    public var isEmpty: Bool { overrides.isEmpty && keywords.isEmpty }

    public func resolution(of field: DescriptiveField) -> Resolution {
        guard let value = overrides[field] else { return .embedded }
        if value.isEmpty { return .remove }
        return ExportDescriptiveLimits.fits(value, for: field) ? .write(value) : .tooLong
    }

    /// The effective text of a field for a token (a watermark's `{copyright}`): the catalog's value,
    /// else `embedded` (the original's); nil when there is none or the catalog's value is empty.
    public func effectiveText(_ field: DescriptiveField, embedded: String?) -> String? {
        switch resolution(of: field) {
        case .embedded:
            let trimmed = embedded?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        case .write(let value): return value
        case .remove, .tooLong: return nil
        }
    }

    /// The fields among `fields` whose catalog value is too long to be written.
    public func tooLongFields(among fields: Set<DescriptiveField>) -> [DescriptiveField] {
        DescriptiveField.panelOrder.filter { fields.contains($0) && resolution(of: $0) == .tooLong }
    }
}
