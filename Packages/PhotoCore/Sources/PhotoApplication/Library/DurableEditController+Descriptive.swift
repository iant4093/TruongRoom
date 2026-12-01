import Foundation
import PhotoContracts
import PhotoDomain

/// The intents of S19c commands, encoded once as sorted-key JSON when the command is created; a
/// retry resubmits exactly those bytes (document 30). The patch, the keyword changes and a
/// template body are embedded as their canonical text, so their bytes are the strict codec's.
/// `recordedAtMilliseconds` is the informational edit time of ADR-048 item 4: wall-clock
/// milliseconds, never used to order anything.
enum DescriptiveIntents {
    struct Draft: Encodable {
        let id: KeywordID
        let name: String
        let parent: KeywordID?
    }

    /// One chunk of `descriptive.set` or `keyword.delete`.
    struct SetChunk: Encodable {
        let action: String
        let batchID: BatchID
        let chunk: EditIntents.BatchSet.Chunk
        let createKeywords: [Draft]
        /// `keyword.delete`, last chunk: the canonical keyword changes.
        let definition: String?
        let eventLabel: String
        let label: String
        let patch: String
        let recordedAtMilliseconds: Int64
        let scope: BatchScope
        /// `keyword.delete`: the keyword named by the command.
        let subject: KeywordID?
        let targetCount: Int
        let targets: [EditIntents.BatchSet.Target]
        /// The template whose application this batch is, if any.
        let template: MetadataTemplateID?
    }

    struct Definition: Encodable {
        let action: String
        let batchID: BatchID
        let changes: String
        let label: String
        let recordedAtMilliseconds: Int64
        let subject: KeywordID
    }

    struct TemplateSave: Encodable {
        let action = "template.save"
        let body: String
        let expectedVersion: Int?
        let name: String
        let recordedAtMilliseconds: Int64
        let template: MetadataTemplateID
    }

    struct TemplateDelete: Encodable {
        let action = "template.delete"
        let expectedVersion: Int
        let recordedAtMilliseconds: Int64
        let template: MetadataTemplateID
    }

    static func now() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}

/// Descriptive metadata, keywords and templates on the durable command path (S19c; S19 brief
/// sections 2.4 and 4; ADR-041, ADR-048). Everything here is a batch of the S05a kind:
///
/// - **One command, one admission slot.** A committed field, a keyword change or a template
///   application over the frozen targets is one batch, split into chunks of ≤500 targets.
/// - **Planned from the Saved state.** The step waits until every earlier command is
///   acknowledged, then reads the persisted heads and their descriptive sets, so each target's
///   new set and whether it changes are exact; the transaction recomputes both. Nothing is
///   predicted on screen: the panels show Saved values and "Saving…" until the acknowledgement.
/// - **Undo.** Each batch joins the persisted Library undo list (Library ⌘Z / ⇧⌘Z, the generic
///   S05a path); each changed photo gets one step in its own history (Develop ⌘Z).
/// - **Keyword definitions** (create, rename, move, edit, delete) are batches too. A delete
///   first removes the keyword and its descendants from every head that carries them, and
///   tombstones them in its last chunk.
extension DurableEditController {
    /// The outcome of a descriptive submission.
    public enum DescriptiveSubmission: Sendable, Hashable {
        case submitted(BatchTicket)
        /// Not accepted (`notWritable`, `saveFailureOutstanding`, `queueFull`, `keptForRecovery`,
        /// `noTargets`); nothing changes.
        case refused(reason: String)

        public var ticket: BatchTicket? {
            if case .submitted(let ticket) = self { return ticket }
            return nil
        }
    }

    /// A keyword definition command.
    public enum KeywordRequest: Sendable, Hashable {
        case create(name: String, parent: KeywordID?)
        case rename(KeywordID, to: String)
        case move(KeywordID, to: KeywordID?)
        case edit(KeywordID, KeywordAttributes)
        /// The keyword and its descendants, removed from every photo first.
        case delete(KeywordID)

        var changeNoun: String { "the keyword change" }
    }

    /// At most this many keywords in one delete (the keyword and its descendants).
    public static var maximumDeletedKeywords: Int { 1000 }

    /// Why a descriptive change cannot be accepted now, or nil.
    public var descriptiveBlockedReason: String? {
        if let reason = metadataBlockedReason { return reason }
        if descriptiveStore == nil { return "This catalog needs a format upgrade for keywords and metadata" }
        return nil
    }

    private func descriptiveRefusal(targets: [VariantID]?) -> String? {
        guard descriptiveBlockedReason == nil, committer != nil else {
            let full = pending.count >= EditCommitter.capacity
            let reason = failure != nil ? "saveFailureOutstanding" : (full ? "queueFull" : "notWritable")
            onEvent?(.refused(reason: reason))
            if full { updateSaveState(waitingForDisk: true) }
            return reason
        }
        guard let targets else { return nil }
        guard !targets.isEmpty, targets.count <= BatchLimits.maximumTargets else {
            onEvent?(.refused(reason: "noTargets"))
            return "noTargets"
        }
        guard keptForRecovery.isDisjoint(with: targets) else {
            onEvent?(.refused(reason: "keptForRecovery"))
            return "keptForRecovery"
        }
        return nil
    }

    // MARK: Field values and keyword assignments

    /// Applies `patch` to the frozen targets as **one** batch. `createKeywords` are new keywords
    /// the patch assigns (created in the same transaction as the first chunk). `step` names the
    /// batch ("Caption", "Template ©Ada"); by default it is derived from the patch.
    @discardableResult
    public func applyDescriptive(
        _ patch: DescriptivePatch, createKeywords: [KeywordDraft] = [], on frozen: [VariantID], scope: BatchScope, step: String? = nil,
        template: MetadataTemplateID? = nil
    ) -> DescriptiveSubmission {
        let targets = MetadataCommandPlanner.distinct(frozen)
        if let reason = descriptiveRefusal(targets: targets) { return .refused(reason: reason) }
        let stepName = step ?? DescriptiveLabels.step(patch)
        let commandID = CommandID()
        let batchID = BatchID()
        let label = Self.bounded(DescriptiveLabels.batch(stepName, count: targets.count))
        let eventLabel = Self.bounded(DescriptiveLabels.event(stepName, count: targets.count))
        var entry = PendingCommand(
            commandID: commandID, variantID: targets[0], kind: .batch, label: label, gestureID: nil, submittedAt: services.now(),
            targets: Set(targets), batchID: batchID, eventLabel: eventLabel, serial: nextSerial()
        )
        entry.changeNoun = "the metadata change"
        pending.append(entry)
        onEvent?(.batchSubmitted(commandID: commandID, batchID: batchID, role: .apply, field: DescriptiveBatchKind.descriptiveField,
                                 value: stepName, scope: scope, targets: targets, label: label))
        updateSaveState()
        let epoch = self.epoch
        enqueueStep { [weak self] in
            await self?.computeDescriptive(
                patch, createKeywords: createKeywords, targets: targets, scope: scope, commandID: commandID, batchID: batchID, label: label,
                eventLabel: eventLabel, stepName: stepName, template: template, epoch: epoch
            )
        }
        return .submitted(BatchTicket(commandID: commandID, batchID: batchID, targetCount: targets.count, label: label))
    }

    private struct PlannedTargets {
        var intents: [EditIntents.BatchSet.Target] = []
        var targets: [MetadataSetTarget] = []
        var moves = 0
    }

    /// Plans every target from its persisted head: the pre-assigned revision ID, and the
    /// predicted head of each photo the patch changes.
    private func planTargets(_ targets: [VariantID], patch: DescriptivePatch, read: [DescriptiveHead], commandID: CommandID) throws -> PlannedTargets {
        let byVariant = Dictionary(read.map { ($0.variantID, $0) }, uniquingKeysWith: { first, _ in first })
        var planned = PlannedTargets()
        var predictions: [VariantID: PredictedHead] = [:]
        for (index, variant) in targets.enumerated() {
            guard let head = byVariant[variant] else {
                throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "a target photo is no longer in the catalog")
            }
            let updated = try head.set.applying(patch)
            let newRevision = RevisionID()
            planned.intents.append(EditIntents.BatchSet.Target(
                baseRevision: head.head, expectedGeneration: head.generation.rawValue, index: index, newRevisionID: newRevision, variant: variant
            ))
            planned.targets.append(MetadataSetTarget(
                itemIndex: index, variantID: variant, baseRevisionID: head.head, expectedGeneration: head.generation, newRevisionID: newRevision
            ))
            // The recipe Develop loaded stays valid: a descriptive revision copies its bytes.
            let recipe = heads[variant].flatMap { $0.revision == head.head ? $0.recipe : nil }
            if updated != head.set {
                planned.moves += 1
                predictions[variant] = PredictedHead(revision: newRevision, generation: try head.generation.next(), recipe: recipe, metadata: head.metadata)
            } else {
                predictions[variant] = PredictedHead(revision: head.head, generation: head.generation, recipe: recipe, metadata: head.metadata)
            }
        }
        // Only a complete plan moves the predictions.
        for (variant, prediction) in predictions { heads[variant] = prediction }
        return planned
    }

    private func computeDescriptive(
        _ patch: DescriptivePatch, createKeywords: [KeywordDraft], targets: [VariantID], scope: BatchScope, commandID: CommandID,
        batchID: BatchID, label: String, eventLabel: String, stepName: String, template: MetadataTemplateID?, epoch: Int
    ) async {
        await waitForAllQuiescence(excluding: commandID)
        guard epoch == self.epoch, pending.contains(where: { $0.commandID == commandID }), let descriptiveStore else { return }
        guard failure == nil else {
            dropPending(commandID, event: .refused(reason: "saveFailureOutstanding"))
            return
        }
        do {
            let read = try await descriptiveStore.descriptiveHeads(for: targets)
            guard epoch == self.epoch else { return }
            // ADR-115 area review finding 2: a keyword the change names may have been deleted
            // since it was chosen (a template saved before the delete, a stale Keyword List
            // checkbox). The transaction refuses that with `invalidInput`, a permanent save
            // failure that blocks every later edit until Discard; planned against the live
            // keywords it is a refusal notice instead, and nothing is written or predicted.
            let created = Set(createKeywords.map(\.id))
            let named = patch.addKeywords.filter { !created.contains($0) }
            if !named.isEmpty {
                let live = Set(try await descriptiveStore.keywordList().map(\.keyword.id))
                guard epoch == self.epoch else { return }
                let gone = named.filter { !live.contains($0) }
                guard gone.isEmpty else {
                    dropPending(commandID, event: .refused(reason: "keywordDeleted"))
                    postBatchNotice(DescriptiveLabels.deletedKeywordsRefusal(gone.count))
                    return
                }
            }
            let planned = try planTargets(targets, patch: patch, read: read, commandID: commandID)
            guard planned.moves > 0 else {
                // Every target already shows it: no batch, nothing to save or undo.
                dropPending(commandID, event: .metadataUnchanged(field: DescriptiveBatchKind.descriptiveField, value: stepName, targets: targets.count))
                postBatchNotice("No change: \(MetadataLabels.photos(targets.count).lowercased()) already set (\(stepName))")
                return
            }
            let codec = descriptiveStore.descriptiveCodec
            let patchText = String(decoding: try codec.encode(patch), as: UTF8.self)
            let size = min(batchChunkSize, BatchLimits.maximumChunkSize)
            let intentChunks = MetadataCommandPlanner.chunks(planned.intents, size: size)
            let targetChunks = MetadataCommandPlanner.chunks(planned.targets, size: size)
            let header = BatchHeader(
                batchID: batchID, kind: DescriptiveBatchKind.set, role: .apply, field: DescriptiveBatchKind.descriptiveField,
                value: try codec.batchValue(for: patch), sourceBatchID: nil, scope: scope, targetCount: targets.count,
                chunkCount: intentChunks.count, label: label
            )
            let recordedAt = DescriptiveIntents.now()
            var chunks: [LibraryBatchChunk] = []
            for (index, (intentTargets, chunkTargets)) in zip(intentChunks, targetChunks).enumerated() {
                let drafts = index == 0 ? createKeywords : []
                let intent = try EditIntents.encode(DescriptiveIntents.SetChunk(
                    action: DescriptiveBatchKind.set, batchID: batchID, chunk: .init(count: intentChunks.count, index: index),
                    createKeywords: drafts.map { DescriptiveIntents.Draft(id: $0.id, name: $0.name, parent: $0.parentID) }, definition: nil,
                    eventLabel: eventLabel, label: label, patch: patchText, recordedAtMilliseconds: recordedAt, scope: scope, subject: nil,
                    targetCount: targets.count, targets: Array(intentTargets), template: template
                ))
                chunks.append(.descriptive(DescriptiveSetChunk(
                    commandID: index == 0 ? commandID : CommandID(), intent: intent, header: header, patch: patch, chunkIndex: index,
                    eventLabel: eventLabel, targets: Array(chunkTargets), createKeywords: drafts
                )))
            }
            markQueued(commandID)
            onEvent?(.batchQueued(commandIDs: chunks.map(\.commandID), batchID: batchID, role: .apply, sourceBatchID: nil, items: targets.count,
                                  predictedMoves: planned.moves, targets: targets))
            await hand(.libraryBatch(chunks))
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, commandID: commandID, safeDiagnostic: "the change could not be planned")
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            await reloadMetadataHeads(Set(targets))
            postBatchNotice("The change was not applied (\(typed.code.rawValue))")
        }
    }

    // MARK: Keyword definitions

    /// Creates, renames, moves, edits or deletes a keyword as one batch on the Library undo list.
    @discardableResult
    public func changeKeyword(_ request: KeywordRequest) -> DescriptiveSubmission {
        if let reason = descriptiveRefusal(targets: nil) { return .refused(reason: reason) }
        let commandID = CommandID()
        let batchID = BatchID()
        let label: String = switch request {
        case .create(let name, _): DescriptiveLabels.keywordCreate(name)
        case .rename: "Rename Keyword"
        case .move: "Move Keyword"
        case .edit: "Edit Keyword"
        case .delete: "Delete Keyword"
        }
        var entry = PendingCommand(
            commandID: commandID, variantID: VariantID(), kind: .batch, label: Self.bounded(label), gestureID: nil, submittedAt: services.now(),
            batchID: batchID, serial: nextSerial()
        )
        entry.changeNoun = request.changeNoun
        pending.append(entry)
        updateSaveState()
        let epoch = self.epoch
        enqueueStep { [weak self] in
            await self?.computeKeyword(request, commandID: commandID, batchID: batchID, epoch: epoch)
        }
        return .submitted(BatchTicket(commandID: commandID, batchID: batchID, targetCount: 0, label: label))
    }

    /// Why a keyword request is refused before any command exists, in the user's words.
    struct KeywordRefusal: Error, Hashable {
        let message: String
    }

    private func computeKeyword(_ request: KeywordRequest, commandID: CommandID, batchID: BatchID, epoch: Int) async {
        await waitForAllQuiescence(excluding: commandID)
        guard epoch == self.epoch, pending.contains(where: { $0.commandID == commandID }), let descriptiveStore else { return }
        guard failure == nil else {
            dropPending(commandID, event: .refused(reason: "saveFailureOutstanding"))
            return
        }
        var touched: Set<VariantID> = []
        do {
            let tree = KeywordTree(entries: try await descriptiveStore.keywordList())
            guard epoch == self.epoch else { return }
            let plan = try Self.plan(request, in: tree)
            let codec = descriptiveStore.descriptiveCodec
            let changesText = String(decoding: try codec.encode(plan.definition.changes), as: UTF8.self)
            let recordedAt = DescriptiveIntents.now()
            var carrying: [VariantID] = []
            if plan.kind == DescriptiveBatchKind.keywordDelete {
                carrying = try await descriptiveStore.variantsCarrying(plan.definition.changes.map(\.keywordID))
                guard epoch == self.epoch else { return }
            }
            let label = Self.bounded(plan.kind == DescriptiveBatchKind.keywordDelete
                ? DescriptiveLabels.keywordDelete(plan.subjectName, photos: carrying.count) : plan.label)
            var chunks: [LibraryBatchChunk] = []
            var predictedMoves = 0
            if carrying.isEmpty {
                let header = BatchHeader(
                    batchID: batchID, kind: plan.kind, role: .apply, field: DescriptiveBatchKind.keywordField,
                    value: plan.definition.subjectID.description, sourceBatchID: nil, scope: .selection, targetCount: 1, chunkCount: 1, label: label
                )
                let intent = try EditIntents.encode(DescriptiveIntents.Definition(
                    action: plan.kind, batchID: batchID, changes: changesText, label: label, recordedAtMilliseconds: recordedAt,
                    subject: plan.definition.subjectID
                ))
                chunks = [.definition(KeywordDefinitionChunk(commandID: commandID, intent: intent, header: header, definition: plan.definition))]
            } else {
                // A delete of a keyword photos carry: they lose it first; the last chunk tombstones.
                let patch = try DescriptivePatch(removeKeywords: plan.definition.changes.map(\.keywordID))
                let read = try await descriptiveStore.descriptiveHeads(for: carrying)
                guard epoch == self.epoch else { return }
                touched = Set(carrying)
                let planned = try planTargets(carrying, patch: patch, read: read, commandID: commandID)
                predictedMoves = planned.moves
                let patchText = String(decoding: try codec.encode(patch), as: UTF8.self)
                let size = min(batchChunkSize, BatchLimits.maximumChunkSize)
                let intentChunks = MetadataCommandPlanner.chunks(planned.intents, size: size)
                let targetChunks = MetadataCommandPlanner.chunks(planned.targets, size: size)
                let header = BatchHeader(
                    batchID: batchID, kind: plan.kind, role: .apply, field: DescriptiveBatchKind.keywordField,
                    value: plan.definition.subjectID.description, sourceBatchID: nil, scope: .selection, targetCount: carrying.count,
                    chunkCount: intentChunks.count, label: label
                )
                let eventLabel = Self.bounded(DescriptiveLabels.event(DescriptiveLabels.keywordDelete(plan.subjectName, photos: 0), count: carrying.count))
                for (index, (intentTargets, chunkTargets)) in zip(intentChunks, targetChunks).enumerated() {
                    let isLast = index == intentChunks.count - 1
                    let intent = try EditIntents.encode(DescriptiveIntents.SetChunk(
                        action: plan.kind, batchID: batchID, chunk: .init(count: intentChunks.count, index: index), createKeywords: [],
                        definition: isLast ? changesText : nil, eventLabel: eventLabel, label: label, patch: patchText,
                        recordedAtMilliseconds: recordedAt, scope: .selection, subject: plan.definition.subjectID, targetCount: carrying.count,
                        targets: Array(intentTargets), template: nil
                    ))
                    chunks.append(.descriptive(DescriptiveSetChunk(
                        commandID: index == 0 ? commandID : CommandID(), intent: intent, header: header, patch: patch, chunkIndex: index,
                        eventLabel: eventLabel, targets: Array(chunkTargets), definition: isLast ? plan.definition : nil
                    )))
                }
            }
            if let current = pending.firstIndex(where: { $0.commandID == commandID }) {
                pending[current].label = label
                pending[current].targets = Set(carrying)
            }
            markQueued(commandID)
            onEvent?(.batchSubmitted(commandID: commandID, batchID: batchID, role: .apply, field: DescriptiveBatchKind.keywordField,
                                     value: plan.kind, scope: .selection, targets: carrying, label: label))
            onEvent?(.batchQueued(commandIDs: chunks.map(\.commandID), batchID: batchID, role: .apply, sourceBatchID: nil, items: carrying.count,
                                  predictedMoves: predictedMoves, targets: carrying))
            await hand(.libraryBatch(chunks))
        } catch let refusal as KeywordRefusal {
            dropPending(commandID, event: .refused(reason: "keywordRefused"))
            postBatchNotice(refusal.message)
        } catch {
            let typed = (error as? PhotoError) ?? PhotoError(.databaseFailure, commandID: commandID, safeDiagnostic: "the keyword change could not be planned")
            dropPending(commandID, event: .failed(commandID: commandID, code: typed.code, diagnostic: typed.safeDiagnostic))
            await reloadMetadataHeads(touched)
            postBatchNotice("The keyword was not changed (\(typed.code.rawValue))")
        }
    }

    struct KeywordPlan {
        let kind: String
        let label: String
        let subjectName: String
        let definition: KeywordDefinition
    }

    /// The definition change a request means against the live keywords, or the reason it is
    /// refused (a name that is taken, a move into its own subtree, nothing to change).
    static func plan(_ request: KeywordRequest, in tree: KeywordTree) throws -> KeywordPlan {
        func existing(_ id: KeywordID) throws -> Keyword {
            guard let keyword = tree.keyword(id) else { throw KeywordRefusal(message: "The keyword does not exist any more") }
            return keyword
        }
        func requireFree(_ name: String, under parent: KeywordID?, except id: KeywordID?) throws {
            if let sibling = tree.child(of: parent, named: name), sibling.id != id {
                throw KeywordRefusal(message: "A keyword named “\(sibling.name)” already exists here")
            }
        }
        switch request {
        case .create(let typed, let parent):
            guard let name = KeywordName.normalized(typed) else { throw KeywordRefusal(message: "A keyword name has 1 to 256 characters") }
            if let parent { _ = try existing(parent) }
            try requireFree(name, under: parent, except: nil)
            let state = KeywordState(id: KeywordID(), parentID: parent, attributes: KeywordAttributes(name: name), isDeleted: false)
            return KeywordPlan(
                kind: DescriptiveBatchKind.keywordCreate, label: DescriptiveLabels.keywordCreate(name), subjectName: name,
                definition: KeywordDefinition(subjectID: state.id, changes: [KeywordChange(before: nil, after: state)])
            )
        case .rename(let id, let typed):
            let keyword = try existing(id)
            guard let name = KeywordName.normalized(typed) else { throw KeywordRefusal(message: "A keyword name has 1 to 256 characters") }
            guard name != keyword.name else { throw KeywordRefusal(message: "The keyword already has this name") }
            try requireFree(name, under: keyword.parentID, except: id)
            var after = keyword.state
            after.attributes.name = name
            return KeywordPlan(
                kind: DescriptiveBatchKind.keywordRename, label: DescriptiveLabels.keywordRename(keyword.name, to: name), subjectName: name,
                definition: KeywordDefinition(subjectID: id, changes: [KeywordChange(before: keyword.state, after: after)])
            )
        case .move(let id, let parent):
            let keyword = try existing(id)
            guard parent != keyword.parentID else { throw KeywordRefusal(message: "The keyword is already there") }
            if let parent {
                _ = try existing(parent)
                guard !tree.isAncestor(id, of: parent) else { throw KeywordRefusal(message: "A keyword cannot be moved inside itself") }
            }
            try requireFree(keyword.name, under: parent, except: id)
            var after = keyword.state
            after.parentID = parent
            return KeywordPlan(
                kind: DescriptiveBatchKind.keywordMove, label: DescriptiveLabels.keywordMove(keyword.name), subjectName: keyword.name,
                definition: KeywordDefinition(subjectID: id, changes: [KeywordChange(before: keyword.state, after: after)])
            )
        case .edit(let id, var attributes):
            let keyword = try existing(id)
            guard let name = KeywordName.normalized(attributes.name) else { throw KeywordRefusal(message: "A keyword name has 1 to 256 characters") }
            attributes.name = name
            var synonyms: [String] = []
            for synonym in attributes.synonyms {
                guard let cleaned = KeywordName.normalized(synonym) else { throw KeywordRefusal(message: "A synonym has 1 to 256 characters") }
                if !synonyms.contains(where: { KeywordName.lookup($0) == KeywordName.lookup(cleaned) }) { synonyms.append(cleaned) }
            }
            attributes.synonyms = synonyms
            guard attributes.isValid else { throw KeywordRefusal(message: "A keyword has at most \(KeywordName.maximumSynonyms) synonyms") }
            guard attributes != keyword.attributes else { throw KeywordRefusal(message: "Nothing changed") }
            try requireFree(name, under: keyword.parentID, except: id)
            var after = keyword.state
            after.attributes = attributes
            return KeywordPlan(
                kind: DescriptiveBatchKind.keywordEdit, label: DescriptiveLabels.keywordEdit(keyword.name), subjectName: name,
                definition: KeywordDefinition(subjectID: id, changes: [KeywordChange(before: keyword.state, after: after)])
            )
        case .delete(let id):
            let keyword = try existing(id)
            let subtree = tree.subtree(of: id)
            guard subtree.count <= maximumDeletedKeywords else {
                throw KeywordRefusal(message: "This keyword has more than \(maximumDeletedKeywords) keywords inside it; delete it in parts")
            }
            return KeywordPlan(
                kind: DescriptiveBatchKind.keywordDelete, label: DescriptiveLabels.keywordDelete(keyword.name, photos: 0), subjectName: keyword.name,
                definition: KeywordDefinition(subjectID: id, changes: subtree.map { KeywordChange(before: $0.state, after: $0.state.deleted(true)) })
            )
        }
    }

    // MARK: Templates

    /// Saves a template: a new one (`existing == nil`) or a new version of `existing`. A plain
    /// durable command (not on the Library undo list); the error, if any, is shown by the sheet.
    public func saveTemplate(id: MetadataTemplateID, name: String, body: MetadataTemplateBody, expectedVersion: Int?) async throws -> TemplateAcknowledgement {
        guard descriptiveBlockedReason == nil || pending.count >= EditCommitter.capacity, let descriptiveStore, isWritable, failure == nil else {
            throw PhotoError(.permissionDenied, detail: .readOnlyCatalog, safeDiagnostic: "templates cannot be saved now")
        }
        guard let cleaned = MetadataTemplate.normalizedName(name) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "a template name has 1 to 256 characters")
        }
        let commandID = CommandID()
        let bodyText = String(decoding: try descriptiveStore.descriptiveCodec.encode(body), as: UTF8.self)
        let intent = try EditIntents.encode(DescriptiveIntents.TemplateSave(
            body: bodyText, expectedVersion: expectedVersion, name: cleaned, recordedAtMilliseconds: DescriptiveIntents.now(), template: id
        ))
        return try await descriptiveStore.saveTemplate(TemplateSaveCommand(
            commandID: commandID, intent: intent, templateID: id, name: cleaned, body: body, expectedVersion: expectedVersion
        ))
    }

    public func deleteTemplate(_ template: MetadataTemplate) async throws -> TemplateAcknowledgement {
        guard let descriptiveStore, isWritable, failure == nil else {
            throw PhotoError(.permissionDenied, detail: .readOnlyCatalog, safeDiagnostic: "templates cannot be deleted now")
        }
        let intent = try EditIntents.encode(DescriptiveIntents.TemplateDelete(
            expectedVersion: template.version, recordedAtMilliseconds: DescriptiveIntents.now(), template: template.id
        ))
        return try await descriptiveStore.deleteTemplate(TemplateDeleteCommand(
            commandID: CommandID(), intent: intent, templateID: template.id, expectedVersion: template.version
        ))
    }

    // MARK: Reads for the panels (Saved state only)

    public func descriptiveSummary(for variants: [VariantID]) async -> DescriptiveSelectionSummary? {
        guard let descriptiveStore else { return nil }
        return try? await descriptiveStore.descriptiveSummary(for: variants)
    }

    public func keywordEntries() async -> [KeywordListEntry]? {
        guard let descriptiveStore else { return nil }
        return try? await descriptiveStore.keywordList()
    }

    public func metadataTemplates() async -> [MetadataTemplate]? {
        guard let descriptiveStore else { return nil }
        return try? await descriptiveStore.metadataTemplates()
    }

    /// Autocomplete for the Keywording field: live keywords whose name starts with `prefix`
    /// (NFC and case folded), read through the catalog's lookup index.
    public func keywordSuggestions(prefix: String, limit: Int = 8) async -> [Keyword] {
        guard let descriptiveStore else { return [] }
        return (try? await descriptiveStore.keywordSuggestions(prefix: prefix, limit: limit)) ?? []
    }

    /// True on a catalog with the S19c tables.
    public var supportsDescriptive: Bool { descriptiveStore != nil }

    /// True while a descriptive or keyword batch is not yet acknowledged (the panels say "Saving…").
    public var isDescriptivePending: Bool {
        pending.contains { $0.kind == .batch && $0.changeNoun != "the flag, rating or label change" }
    }
}
