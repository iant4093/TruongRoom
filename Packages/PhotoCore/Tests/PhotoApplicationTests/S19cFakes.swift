import Foundation
import PhotoContracts
import PhotoDomain

/// S19c: canonical-enough bytes for the facade tests (this target cannot import PhotoParsers or
/// PhotoCatalog; the strict codec is tested there). Keys are sorted, so equal values have equal
/// bytes; decoding is not needed by the main actor and is not provided.
struct FakeDescriptiveCodec: DescriptiveCodec {
    private static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    private static func fields(_ fields: [DescriptiveField: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: fields.map { ($0.key.rawValue, $0.value) })
    }

    func encode(_ set: DescriptiveSet) throws(PhotoError) -> Data {
        Self.json(["fields": Self.fields(set.fields), "keywords": set.keywords.map(\.description), "v": 1])
    }

    func decodeSet(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> DescriptiveSet {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "the fake codec does not decode")
    }

    func encode(_ patch: DescriptivePatch) throws(PhotoError) -> Data {
        Self.json([
            "addKeywords": patch.addKeywords.map(\.description), "clear": patch.clear.map(\.rawValue).sorted(),
            "removeKeywords": patch.removeKeywords.map(\.description), "set": Self.fields(patch.set), "v": 1,
        ])
    }

    func decodePatch(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> DescriptivePatch {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "the fake codec does not decode")
    }

    func encode(_ body: MetadataTemplateBody) throws(PhotoError) -> Data {
        Self.json(["fields": Self.fields(body.fields), "keywords": body.keywords.map(\.description), "v": 1])
    }

    func decodeTemplateBody(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> MetadataTemplateBody {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "the fake codec does not decode")
    }

    func encode(_ changes: [KeywordChange]) throws(PhotoError) -> Data {
        func state(_ state: KeywordState) -> [String: Any] {
            var object: [String: Any] = ["deleted": state.isDeleted, "id": state.id.description, "name": state.attributes.name,
                                         "synonyms": state.attributes.synonyms]
            if let parent = state.parentID { object["parent"] = parent.description } else { object["parent"] = NSNull() }
            return object
        }
        var list: [[String: Any]] = []
        for change in changes {
            var object: [String: Any] = ["after": state(change.after)]
            if let before = change.before { object["before"] = state(before) } else { object["before"] = NSNull() }
            list.append(object)
        }
        return Self.json(["changes": list, "v": 1])
    }

    func decodeKeywordChanges(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> [KeywordChange] {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "the fake codec does not decode")
    }

    func digest(_ bytes: Data) -> SHA256Digest {
        FakeDigester.digest(bytes)
    }

    func batchValue(for patch: DescriptivePatch) throws(PhotoError) -> String {
        let data = try encode(patch)
        return data.count <= 4096 ? String(decoding: data, as: UTF8.self) : "{\"sha256\":\"\(digest(data).hex)\",\"v\":1}"
    }
}

/// S19c: an in-memory model of the descriptive store for the facade tests. Heads, revisions,
/// batches and the Library lists are ``FakeEditStore``'s (one lock, one sequence), so descriptive
/// batches interleave with edits, ratings and Library undo exactly as on a real catalog; this
/// class adds each revision's descriptive set, the keyword rows and the templates. The real
/// store is tested in PhotoCatalogTests.
final class FakeDescriptiveStore: DescriptiveStore, @unchecked Sendable {
    let edits: FakeEditStore
    private let codec = FakeDescriptiveCodec()
    // Guarded by `edits.withLock`.
    private var sets: [RevisionID: DescriptiveSet] = [:]
    private var keywordRows: [KeywordID: KeywordState] = [:]
    private var keywordOrder: [KeywordID] = []
    private var definitions: [BatchID: [KeywordChange]] = [:]
    private var templateRows: [MetadataTemplateID: MetadataTemplate] = [:]
    private var committedChunks: [LibraryBatchChunk] = []

    init(edits: FakeEditStore) {
        self.edits = edits
        // Library undo/redo of a batch with a definition (called under the edit store's lock).
        edits.definitionMove = { [unowned self] source, undo in
            guard let changes = self.definitions[source] else { return nil }
            let from = changes.map { undo ? $0.after : $0.reverted }
            let to = changes.map { undo ? $0.reverted : $0.after }
            if to.allSatisfy({ self.keywordRows[$0.id] == $0 }) { return .skipped }
            guard from.allSatisfy({ self.keywordRows[$0.id] == $0 }) else { return .conflict }
            for state in to { self.keywordRows[state.id] = state }
            return undo ? .reverted : .reapplied
        }
    }

    var descriptiveCodec: any DescriptiveCodec { codec }

    // MARK: Commits

    func commitDescriptiveChunk(_ chunk: DescriptiveSetChunk) async throws -> BatchChunkAcknowledgement {
        await edits.passGate()
        return try edits.withLock {
            if let recorded = edits.batchCommands[chunk.commandID] {
                guard recorded.intent == chunk.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                return BatchChunkAcknowledgement(commandID: chunk.commandID, sequence: recorded.ack.sequence, result: recorded.ack.result, replayed: true)
            }
            if let failure = edits.injectedFailure() { throw failure }
            for target in chunk.targets {
                guard let variant = edits.variants[target.variantID], variant.head == target.baseRevisionID,
                      variant.generation == target.expectedGeneration.rawValue
                else { throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale") }
            }
            if chunk.chunkIndex == 0 {
                for draft in chunk.createKeywords { insert(KeywordState(id: draft.id, parentID: draft.parentID, attributes: KeywordAttributes(name: draft.name), isDeleted: false)) }
            }
            guard chunk.patch.addKeywords.allSatisfy({ keywordRows[$0]?.isDeleted == false }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "unknown keyword")
            }
            edits.sequence += 1
            var outcomes: [BatchItemOutcome] = []
            var records: [BatchItemRecord] = []
            for target in chunk.targets {
                var variant = edits.variants[target.variantID]!
                let base = edits.revisions[variant.head]!
                let current = resolvedSet(base.id)
                let updated = try current.applying(chunk.patch)
                let changes = updated != current
                let after = changes ? target.newRevisionID : base.id
                if changes {
                    edits.revisions[after] = FakeEditStore.Revision(
                        id: after, parent: base.id, recipe: base.recipe, hash: base.hash, label: chunk.eventLabel, sequence: edits.sequence,
                        metadata: base.metadata
                    )
                    edits.revisionVariant[after] = target.variantID
                    sets[after] = updated
                    variant.head = after
                    variant.generation += 1
                    variant.redo = []
                    edits.variants[target.variantID] = variant
                }
                outcomes.append(BatchItemOutcome(itemIndex: target.itemIndex, variantID: target.variantID, status: changes ? .applied : .unchanged,
                                                 beforeRevision: base.id, afterRevision: after, generation: variant.generation))
                records.append(BatchItemRecord(itemIndex: target.itemIndex, variantID: target.variantID, status: changes ? .applied : .unchanged,
                                               beforeRevision: base.id, afterRevision: after, beforeMetadata: base.metadata, afterMetadata: base.metadata))
            }
            if chunk.chunkIndex == 0 {
                edits.batches[chunk.header.batchID] = (chunk.header, edits.sequence)
                edits.undoList.append(chunk.header.batchID)
                edits.redoList = []
            }
            edits.batchItemRecords[chunk.header.batchID, default: []] += records
            var status: DefinitionStatus?
            if let definition = chunk.definition {
                for change in definition.changes { keywordRows[change.keywordID] = change.after }
                definitions[chunk.header.batchID] = definition.changes
                status = .applied
            }
            committedChunks.append(.descriptive(chunk))
            let ack = BatchChunkAcknowledgement(
                commandID: chunk.commandID, sequence: try CommandSequence(edits.sequence),
                result: BatchChunkResult(batchID: chunk.header.batchID, chunkIndex: chunk.chunkIndex, sequence: edits.sequence, items: outcomes,
                                         definition: status),
                replayed: false
            )
            edits.batchCommands[chunk.commandID] = (chunk.intent, ack)
            return ack
        }
    }

    func commitKeywordDefinition(_ chunk: KeywordDefinitionChunk) async throws -> BatchChunkAcknowledgement {
        await edits.passGate()
        return try edits.withLock {
            if let recorded = edits.batchCommands[chunk.commandID] {
                guard recorded.intent == chunk.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                return BatchChunkAcknowledgement(commandID: chunk.commandID, sequence: recorded.ack.sequence, result: recorded.ack.result, replayed: true)
            }
            if let failure = edits.injectedFailure() { throw failure }
            for change in chunk.definition.changes {
                guard keywordRows[change.keywordID] == change.before else { throw PhotoError(.invalidInput, safeDiagnostic: "the keyword changed") }
            }
            edits.sequence += 1
            for change in chunk.definition.changes {
                if change.before == nil { insert(change.after) } else { keywordRows[change.keywordID] = change.after }
            }
            definitions[chunk.header.batchID] = chunk.definition.changes
            edits.batches[chunk.header.batchID] = (chunk.header, edits.sequence)
            edits.batchItemRecords[chunk.header.batchID] = []
            edits.definitionOnlyBatches.insert(chunk.header.batchID)
            edits.undoList.append(chunk.header.batchID)
            edits.redoList = []
            committedChunks.append(.definition(chunk))
            let ack = BatchChunkAcknowledgement(
                commandID: chunk.commandID, sequence: try CommandSequence(edits.sequence),
                result: BatchChunkResult(batchID: chunk.header.batchID, chunkIndex: 0, sequence: edits.sequence, items: [], definition: .applied),
                replayed: false
            )
            edits.batchCommands[chunk.commandID] = (chunk.intent, ack)
            return ack
        }
    }

    /// The descriptive set of a revision. As in the real store, a revision made by anything else (a rating, a flag, an edit)
    /// carries its parent's set (the catalog copies `descriptive_hash` forward): only descriptive commits record a set here,
    /// so an unrecorded revision inherits from the nearest recorded ancestor (batch B1-E: a rating committed between two
    /// descriptive batches otherwise read as an empty set and the next batch dropped the caption).
    private func resolvedSet(_ revision: RevisionID) -> DescriptiveSet {
        var current: RevisionID? = revision
        while let id = current {
            if let set = sets[id] { return set }
            current = edits.revisions[id]?.parent
        }
        return .empty
    }

    private func insert(_ state: KeywordState) {
        if keywordRows[state.id] == nil { keywordOrder.append(state.id) }
        keywordRows[state.id] = state
    }

    // MARK: Reads

    private func headSet(_ variant: VariantID) -> DescriptiveSet? {
        edits.variants[variant].map { resolvedSet($0.head) }
    }

    func descriptiveHeads(for variants: [VariantID]) async throws -> [DescriptiveHead] {
        try edits.withLock {
            try variants.compactMap { id in
                guard let variant = edits.variants[id], let head = edits.revisions[variant.head] else { return nil }
                let set = resolvedSet(head.id)
                return DescriptiveHead(variantID: id, head: head.id, generation: try VariantGeneration(variant.generation), metadata: head.metadata,
                                       set: set, descriptiveHash: set.isEmpty ? nil : FakeDigester.digest(try codec.encode(set)))
            }
        }
    }

    func descriptiveSummary(for variants: [VariantID]) async throws -> DescriptiveSelectionSummary {
        edits.withLock {
            var fields: [DescriptiveField: DescriptiveSelectionSummary.FieldState] = [:]
            var counts: [KeywordID: Int] = [:]
            var photos = 0
            for id in variants {
                guard let set = headSet(id) else { continue }
                photos += 1
                for field in DescriptiveField.allCases {
                    let value = set.effective(field, file: [:])
                    switch fields[field] {
                    case nil: fields[field] = .same(value)
                    case .same(let shown)?: if shown.text != value.text { fields[field] = .mixed }
                    case .mixed?: break
                    }
                }
                for keyword in set.keywords where keywordRows[keyword]?.isDeleted == false { counts[keyword, default: 0] += 1 }
            }
            return DescriptiveSelectionSummary(photoCount: photos, fields: fields, keywordCounts: counts)
        }
    }

    func keywordList() async throws -> [KeywordListEntry] {
        edits.withLock {
            var direct: [KeywordID: Set<VariantID>] = [:]
            for variant in edits.variants.keys {
                for keyword in headSet(variant)?.keywords ?? [] { direct[keyword, default: []].insert(variant) }
            }
            var inclusive = direct
            for (keyword, variants) in direct {
                var parent = keywordRows[keyword]?.parentID
                var steps = 0
                while let next = parent, steps < 64 {
                    inclusive[next, default: []].formUnion(variants)
                    parent = keywordRows[next]?.parentID
                    steps += 1
                }
            }
            return keywordOrder.compactMap { id in
                guard let state = keywordRows[id], !state.isDeleted else { return nil }
                return KeywordListEntry(
                    keyword: Keyword(id: id, parentID: state.parentID, attributes: state.attributes),
                    directCount: direct[id]?.count ?? 0, inclusiveCount: inclusive[id]?.count ?? 0
                )
            }
        }
    }

    func keywordSuggestions(prefix: String, limit: Int) async throws -> [Keyword] {
        guard let name = KeywordName.normalized(prefix) else { return [] }
        let key = KeywordName.lookup(name)
        return edits.withLock {
            keywordOrder.compactMap { keywordRows[$0] }.filter { !$0.isDeleted && KeywordName.lookup($0.attributes.name).hasPrefix(key) }
                .prefix(limit).map { Keyword(id: $0.id, parentID: $0.parentID, attributes: $0.attributes) }
        }
    }

    func variantsCarrying(_ keywords: [KeywordID]) async throws -> [VariantID] {
        let wanted = Set(keywords)
        return edits.withLock {
            edits.variants.keys.filter { !(Set(headSet($0)?.keywords ?? []).isDisjoint(with: wanted)) }
                .sorted { $0.networkOrderBytes.lexicographicallyPrecedes($1.networkOrderBytes) }
        }
    }

    func metadataTemplates() async throws -> [MetadataTemplate] {
        edits.withLock { templateRows.values.sorted { $0.name < $1.name } }
    }

    func saveTemplate(_ command: TemplateSaveCommand) async throws -> TemplateAcknowledgement {
        try edits.withLock {
            if let failure = edits.injectedFailure() { throw failure }
            let existing = templateRows[command.templateID]
            guard existing?.version == command.expectedVersion else {
                throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale template")
            }
            let key = MetadataTemplate.nameKey(command.name)
            guard !templateRows.values.contains(where: { $0.id != command.templateID && MetadataTemplate.nameKey($0.name) == key }) else {
                throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "name taken")
            }
            edits.sequence += 1
            let version = (existing?.version ?? 0) + 1
            templateRows[command.templateID] = MetadataTemplate(
                id: command.templateID, name: command.name, version: version, body: command.body,
                bodyHash: FakeDigester.digest(try codec.encode(command.body))
            )
            return TemplateAcknowledgement(
                commandID: command.commandID, sequence: try CommandSequence(edits.sequence),
                result: TemplateCommandResult(templateID: command.templateID, version: version, sequence: edits.sequence), replayed: false
            )
        }
    }

    func deleteTemplate(_ command: TemplateDeleteCommand) async throws -> TemplateAcknowledgement {
        try edits.withLock {
            guard templateRows[command.templateID]?.version == command.expectedVersion else {
                throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale template")
            }
            edits.sequence += 1
            templateRows[command.templateID] = nil
            return TemplateAcknowledgement(
                commandID: command.commandID, sequence: try CommandSequence(edits.sequence),
                result: TemplateCommandResult(templateID: command.templateID, version: command.expectedVersion, sequence: edits.sequence), replayed: false
            )
        }
    }

    // MARK: Test reads

    func set(_ variant: VariantID) -> DescriptiveSet? { edits.withLock { headSet(variant) } }
    func keyword(_ id: KeywordID) -> KeywordState? { edits.withLock { keywordRows[id] } }
    func keyword(named name: String) -> KeywordState? { edits.withLock { keywordRows.values.first { $0.attributes.name == name } } }
    var chunks: [LibraryBatchChunk] { edits.withLock { committedChunks } }
}
