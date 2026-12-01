import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The production ``DescriptiveCodec``: PhotoParsers' strict decoders and canonical writers
/// mapped to Domain values (S19c; the arrangement of ``StrictLibraryRuleCodec``). PhotoParsers
/// depends on no project module, so the mapping lives here.
///
/// - **Write** (`encode`, and `decode…(context: .write)`): every rejection is `invalidInput`. The
///   encoded bytes pass through the strict decoder and must return the same value.
/// - **Read**: bytes a newer build wrote (another version, an unknown field) are
///   `unsupportedOperation`; anything else that is rejected is `integrityFailure`. Stored set and
///   template bodies must also be in canonical form (they are content-addressed by their bytes).
public struct StrictDescriptiveCodec: DescriptiveCodec {
    public init() {}

    // MARK: Sets

    public func encode(_ set: DescriptiveSet) throws(PhotoError) -> Data {
        let bytes = DescriptiveSetWriter.encodeSet(Self.parsed(fields: set.fields, keywords: set.keywords))
        guard bytes.count <= DescriptiveSet.maximumBodyBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "descriptive metadata is \(bytes.count) bytes; at most \(DescriptiveSet.maximumBodyBytes) allowed")
        }
        let data = Data(bytes)
        guard try decodeSet(data, context: .write) == set else {
            throw PhotoError(.invalidInput, safeDiagnostic: "descriptive metadata does not survive a strict decode")
        }
        return data
    }

    public func decodeSet(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> DescriptiveSet {
        let (fields, keywords) = try Self.decodeBody([UInt8](bytes), context: context, what: "descriptive set")
        do {
            return try DescriptiveSet(fields: fields, keywords: keywords)
        } catch {
            throw Self.rejected(context, "descriptive set is outside the version 1 bounds")
        }
    }

    // MARK: Template bodies (the same grammar as a set)

    public func encode(_ body: MetadataTemplateBody) throws(PhotoError) -> Data {
        let bytes = DescriptiveSetWriter.encodeSet(Self.parsed(fields: body.fields, keywords: body.keywords))
        guard bytes.count <= MetadataTemplateBody.maximumByteCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "metadata template is \(bytes.count) bytes; at most \(MetadataTemplateBody.maximumByteCount) allowed")
        }
        let data = Data(bytes)
        guard try decodeTemplateBody(data, context: .write) == body else {
            throw PhotoError(.invalidInput, safeDiagnostic: "metadata template does not survive a strict decode")
        }
        return data
    }

    public func decodeTemplateBody(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> MetadataTemplateBody {
        let (fields, keywords) = try Self.decodeBody([UInt8](bytes), context: context, what: "metadata template")
        do {
            return try MetadataTemplateBody(fields: fields, keywords: keywords)
        } catch {
            throw Self.rejected(context, "metadata template is outside the version 1 bounds")
        }
    }

    /// Strict decode of a set-shaped body; stored bytes must equal the canonical writer's output.
    static func decodeBody(
        _ bytes: [UInt8], context: DescriptiveDecodeContext, what: String
    ) throws(PhotoError) -> ([DescriptiveField: String], [KeywordID]) {
        let parsed: ParsedDescriptiveSet
        do {
            parsed = try DescriptiveSetDecoder.decodeSet(bytes)
        } catch {
            throw map((error as Any) as? ParseFailure, context: context, what: what)
        }
        guard DescriptiveSetWriter.encodeSet(parsed) == bytes else {
            throw rejected(context, "\(what) is not in canonical form")
        }
        var fields: [DescriptiveField: String] = [:]
        for field in parsed.fields {
            guard let name = DescriptiveField(rawValue: field.name) else { throw unmapped("field") }
            fields[name] = field.value
        }
        return (fields, try identifiers(parsed.keywords))
    }

    // MARK: Patches

    public func encode(_ patch: DescriptivePatch) throws(PhotoError) -> Data {
        let parsed = ParsedDescriptivePatch(
            set: patch.set.map { ParsedDescriptiveField(name: $0.key.rawValue, value: $0.value) },
            clear: patch.clear.map(\.rawValue), addKeywords: patch.addKeywords.map(\.description),
            removeKeywords: patch.removeKeywords.map(\.description)
        )
        let bytes = DescriptiveSetWriter.encodePatch(parsed)
        guard bytes.count <= DescriptivePatch.maximumByteCount else {
            throw PhotoError(.invalidInput, safeDiagnostic: "descriptive change is \(bytes.count) bytes; at most \(DescriptivePatch.maximumByteCount) allowed")
        }
        let data = Data(bytes)
        guard try decodePatch(data, context: .write) == patch else {
            throw PhotoError(.invalidInput, safeDiagnostic: "descriptive change does not survive a strict decode")
        }
        return data
    }

    public func decodePatch(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> DescriptivePatch {
        let parsed: ParsedDescriptivePatch
        do {
            parsed = try DescriptiveSetDecoder.decodePatch([UInt8](bytes))
        } catch {
            throw Self.map((error as Any) as? ParseFailure, context: context, what: "descriptive change")
        }
        var set: [DescriptiveField: String] = [:]
        for field in parsed.set {
            guard let name = DescriptiveField(rawValue: field.name) else { throw Self.unmapped("field") }
            set[name] = field.value
        }
        var clear = Set<DescriptiveField>()
        for name in parsed.clear {
            guard let field = DescriptiveField(rawValue: name) else { throw Self.unmapped("field") }
            clear.insert(field)
        }
        let added = try Self.identifiers(parsed.addKeywords)
        let removed = try Self.identifiers(parsed.removeKeywords)
        do {
            return try DescriptivePatch(set: set, clear: clear, addKeywords: added, removeKeywords: removed)
        } catch {
            throw Self.rejected(context, "descriptive change is outside the version 1 bounds")
        }
    }

    public func batchValue(for patch: DescriptivePatch) throws(PhotoError) -> String {
        let data = try encode(patch)
        // The column bound is 4096 characters; the stricter byte bound is what a chunk's shape check uses.
        if data.count <= 4096 { return String(decoding: data, as: UTF8.self) }
        return "{\"sha256\":\"\(digest(data).hex)\",\"v\":1}"
    }

    // MARK: Keyword changes

    public func encode(_ changes: [KeywordChange]) throws(PhotoError) -> Data {
        guard !changes.isEmpty, changes.count <= DescriptiveSetDecoder.maximumChanges else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a keyword command changes 1...\(DescriptiveSetDecoder.maximumChanges) keywords")
        }
        let bytes = DescriptiveSetWriter.encodeKeywordChanges(changes.map {
            ParsedKeywordChange(before: $0.before.map { Self.parsed($0) }, after: Self.parsed($0.after))
        })
        guard bytes.count <= DescriptiveSetDecoder.maximumChangesBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "keyword changes are \(bytes.count) bytes; at most \(DescriptiveSetDecoder.maximumChangesBytes) allowed")
        }
        let data = Data(bytes)
        guard try decodeKeywordChanges(data, context: .write) == changes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "keyword changes do not survive a strict decode")
        }
        return data
    }

    public func decodeKeywordChanges(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> [KeywordChange] {
        let parsed: [ParsedKeywordChange]
        do {
            parsed = try DescriptiveSetDecoder.decodeKeywordChanges([UInt8](bytes))
        } catch {
            throw Self.map((error as Any) as? ParseFailure, context: context, what: "keyword changes")
        }
        var changes: [KeywordChange] = []
        changes.reserveCapacity(parsed.count)
        for change in parsed {
            var before: KeywordState?
            if let state = change.before { before = try Self.state(state, context: context) }
            changes.append(KeywordChange(before: before, after: try Self.state(change.after, context: context)))
        }
        return changes
    }

    /// `keywords.synonyms` (NULL and `[]` both mean none).
    static func synonyms(_ stored: Data?) throws(PhotoError) -> [String] {
        guard let stored else { return [] }
        do {
            return try DescriptiveSetDecoder.decodeSynonyms([UInt8](stored))
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "stored keyword synonyms rejected by the strict decoder")
        }
    }

    /// The stored form of a synonym list: NULL for none, else the JSON array in the given order.
    static func storedSynonyms(_ synonyms: [String]) -> Data? {
        synonyms.isEmpty ? nil : Data(DescriptiveSetWriter.encodeSynonyms(synonyms))
    }

    public func digest(_ bytes: Data) -> SHA256Digest {
        Self.sha256(bytes)
    }

    static func sha256(_ bytes: Data) -> SHA256Digest {
        let digest = bytes.withUnsafeBytes { ParserSHA256.digest($0) }
        // 32 bytes by construction.
        return try! SHA256Digest(bytes: digest)
    }

    // MARK: Mapping helpers

    static func parsed(fields: [DescriptiveField: String], keywords: [KeywordID]) -> ParsedDescriptiveSet {
        ParsedDescriptiveSet(
            fields: fields.map { ParsedDescriptiveField(name: $0.key.rawValue, value: $0.value) },
            keywords: keywords.map(\.description)
        )
    }

    static func parsed(_ state: KeywordState) -> ParsedKeywordState {
        ParsedKeywordState(
            id: state.id.description, parent: state.parentID?.description, name: state.attributes.name, synonyms: state.attributes.synonyms,
            includeOnExport: state.attributes.includeOnExport, exportParents: state.attributes.exportParents,
            exportSynonyms: state.attributes.exportSynonyms, isPerson: state.attributes.isPerson, deleted: state.isDeleted
        )
    }

    static func state(_ parsed: ParsedKeywordState, context: DescriptiveDecodeContext) throws(PhotoError) -> KeywordState {
        let attributes = KeywordAttributes(
            name: parsed.name, synonyms: parsed.synonyms, includeOnExport: parsed.includeOnExport, exportParents: parsed.exportParents,
            exportSynonyms: parsed.exportSynonyms, isPerson: parsed.isPerson
        )
        guard attributes.isValid else { throw rejected(context, "a keyword name or synonym is not in its stored form") }
        let id: KeywordID
        var parent: KeywordID?
        do {
            id = try KeywordID(string: parsed.id)
            if let text = parsed.parent { parent = try KeywordID(string: text) }
        } catch {
            throw unmapped("keyword ID")
        }
        return KeywordState(id: id, parentID: parent, attributes: attributes, isDeleted: parsed.deleted)
    }

    static func identifiers(_ texts: [String]) throws(PhotoError) -> [KeywordID] {
        var ids: [KeywordID] = []
        ids.reserveCapacity(texts.count)
        for text in texts {
            do {
                ids.append(try KeywordID(string: text))
            } catch {
                throw unmapped("keyword ID")
            }
        }
        return ids
    }

    static func map(_ failure: ParseFailure?, context: DescriptiveDecodeContext, what: String) -> PhotoError {
        let reason = failure?.description ?? "unknown parser failure"
        switch context {
        case .write:
            return PhotoError(.invalidInput, safeDiagnostic: "\(what) rejected by the strict decoder: \(reason)")
        case .read:
            if failure?.kind == .unsupported {
                return PhotoError(.unsupportedOperation, safeDiagnostic: "\(what) needs a newer build: \(reason)")
            }
            return PhotoError(.integrityFailure, safeDiagnostic: "stored \(what) rejected by the strict decoder: \(reason)")
        }
    }

    static func rejected(_ context: DescriptiveDecodeContext, _ diagnostic: String) -> PhotoError {
        PhotoError(context == .write ? .invalidInput : .integrityFailure, safeDiagnostic: diagnostic)
    }

    /// The decoder validated the token against the same list, so this means the two modules
    /// disagree (a defect of this build), never a property of the bytes.
    private static func unmapped(_ what: String) -> PhotoError {
        PhotoError(.integrityFailure, safeDiagnostic: "descriptive \(what) has no domain value in this build")
    }
}
