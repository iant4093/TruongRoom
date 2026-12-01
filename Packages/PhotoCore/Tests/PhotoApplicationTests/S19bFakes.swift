import Foundation
import PhotoContracts
import PhotoDomain

/// S19b test doubles for the main-actor controllers (document 25: fakes never satisfy a
/// real-app release test; the real catalog is S19bCollectionStoreTests / S19bFolderJournalTests,
/// the real disk step S19bFolderRenameTests, and the real app the RU scenarios).

/// A rule codec whose bytes are stable per rule (the same rule always encodes to the same bytes).
final class S19bRuleCodec: LibraryRuleCodec, @unchecked Sendable {
    private let lock = NSLock()
    private var bytesOf: [LibraryRule: Data] = [:]
    private var ruleOf: [Data: LibraryRule] = [:]

    func encode(_ rule: LibraryRule) throws(PhotoError) -> Data {
        try rule.validate()
        lock.lock()
        defer { lock.unlock() }
        if let bytes = bytesOf[rule] { return bytes }
        let bytes = Data("rule-\(bytesOf.count)".utf8)
        bytesOf[rule] = bytes
        ruleOf[bytes] = rule
        return bytes
    }

    func decode(_ bytes: Data, context: LibraryRuleDecodeContext) throws(PhotoError) -> LibraryRule {
        lock.lock()
        defer { lock.unlock() }
        guard let rule = ruleOf[bytes] else { throw PhotoError(.integrityFailure, safeDiagnostic: "unknown bytes") }
        return rule
    }
}

/// An in-memory ``CollectionStore`` with the op semantics of the real one (chunks, statuses,
/// replay, tombstoned collections with dormant members, catalog tombstones, the generic undo
/// list), plus a gate and fault injection. Batches on the list are the ``FakeEditStore``'s:
/// the generic list is kept in step with its lists whenever it is read.
final class FakeCollectionStore: CollectionStore, @unchecked Sendable {
    struct Row {
        var kind: CollectionKind
        var parent: CollectionID?
        var name: String
        var rule: Data?
        var deleted = false
        let created: Int64
    }

    struct Op {
        let header: LibraryOpHeader
        var payload: LibraryOpPayload
        var items: [LibraryOpItemOutcome] = []
        var positions: [VariantID: Int64] = [:]
        let sequence: Int64
    }

    enum Entry: Hashable {
        case op(LibraryOpID)
        case batch(BatchID)
    }

    private let lock = NSLock()
    let codec: S19bRuleCodec
    let edits: FakeEditStore?
    var rows: [CollectionID: Row] = [:]
    var members: [CollectionID: [VariantID: Int64]] = [:]
    var removed: [VariantID: LibraryOpID] = [:]
    var target: CollectionID?
    var ops: [LibraryOpID: Op] = [:]
    var undo: [Entry] = []
    var redo: [Entry] = []
    var commands: [CommandID: (intent: Data, ack: LibraryOpAcknowledgement)] = [:]
    /// Every chunk that committed, in order.
    var committed: [LibraryOpChunk] = []
    /// How many edit-store batch commands had committed when each chunk committed (the order of
    /// the two kinds of command in one ledger).
    var editCommandsAtCommit: [Int] = []
    var sequence: Int64 = 100
    /// Every variant of the catalog.
    var catalog: Set<VariantID> = []
    /// What a smart collection's rule matches (the fake does not evaluate rules).
    var smartCounts: [CollectionID: Int] = [:]
    /// Commit attempts (1-based) that fail with this error.
    var failAtAttempt: [Int: PhotoError] = [:]
    private(set) var attempts = 0
    private var gateClosed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(codec: S19bRuleCodec = S19bRuleCodec(), edits: FakeEditStore? = nil) {
        self.codec = codec
        self.edits = edits
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func closeGate() { withLock { gateClosed = true } }

    func openGate() {
        let resumed = withLock { () -> [CheckedContinuation<Void, Never>] in
            gateClosed = false
            defer { waiting = [] }
            return waiting
        }
        for continuation in resumed { continuation.resume() }
    }

    private func passGate() async {
        guard withLock({ gateClosed }) else { return }
        await withCheckedContinuation { continuation in
            let now = withLock { () -> Bool in
                if !gateClosed { return true }
                waiting.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    // MARK: Test reads

    var quickID: CollectionID? { withLock { rows.first { $0.value.kind == .quick }?.key } }
    func memberList(_ id: CollectionID) -> [VariantID] {
        withLock { (members[id] ?? [:]).filter { removed[$0.key] == nil }.sorted { $0.value < $1.value }.map(\.key) }
    }
    var commandCount: Int { withLock { committed.count } }
    var kinds: [String] { withLock { committed.filter { $0.chunkIndex == 0 }.map(\.header.kind) } }
    var lists: (undo: [Entry], redo: [Entry]) { withLock { syncBatches(); return (undo, redo) } }

    // MARK: The generic list

    /// Brings the batch entries in step with the edit store's lists (call with the lock held).
    private func syncBatches() {
        guard let edits else { return }
        let theirs = edits.libraryLists
        for id in theirs.redo where undo.contains(.batch(id)) {
            undo.removeAll { $0 == .batch(id) }
            redo.append(.batch(id))
        }
        for id in theirs.undo where redo.contains(.batch(id)) {
            redo.removeAll { $0 == .batch(id) }
            undo.append(.batch(id))
        }
        for id in theirs.undo where !undo.contains(.batch(id)) {
            undo.append(.batch(id))
            redo = []
        }
        redo.removeAll { entry in
            if case .batch(let id) = entry { return !theirs.redo.contains(id) }
            return false
        }
    }

    private func summary(_ entry: Entry?) throws -> LibraryUndoEntry? {
        switch entry {
        case nil:
            return nil
        case .op(let id)?:
            guard let op = ops[id] else { return nil }
            return .op(LibraryOpSummary(
                opID: id, kind: op.header.kind, payload: op.payload, label: op.header.label, targetCount: op.header.targetCount,
                itemCount: op.items.count, sequence: try CommandSequence(op.sequence)
            ))
        case .batch(let id)?:
            guard let edits, let batch = edits.withLock({ edits.batches[id] }) else { return nil }
            let items = edits.withLock { edits.batchItemRecords[id]?.count ?? 0 }
            return .batch(BatchSummary(
                batchID: id, kind: batch.header.kind, field: batch.header.field, value: batch.header.value, scope: batch.header.scope,
                label: batch.header.label, targetCount: batch.header.targetCount, itemCount: items, firstSequence: try CommandSequence(batch.firstSequence)
            ))
        }
    }

    // MARK: CollectionStore

    func commitLibraryOpChunk(_ chunk: LibraryOpChunk) async throws -> LibraryOpAcknowledgement {
        await passGate()
        return try withLock {
            if let recorded = commands[chunk.commandID] {
                guard recorded.intent == chunk.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                return LibraryOpAcknowledgement(commandID: chunk.commandID, sequence: recorded.ack.sequence, result: recorded.ack.result, replayed: true)
            }
            attempts += 1
            if let failure = failAtAttempt[attempts] { throw failure }
            syncBatches()
            let header = chunk.header
            if chunk.chunkIndex == 0 {
                guard ops[header.opID] == nil else { throw PhotoError(.invalidInput, safeDiagnostic: "op exists") }
            } else {
                guard ops[header.opID] != nil else { throw PhotoError(.invalidInput, safeDiagnostic: "first chunk missing") }
            }
            var payload = header.payload
            var outcome: BatchItemStatus?
            var items: [LibraryOpItemOutcome] = []
            var positions: [VariantID: Int64] = [:]
            let apply = try plan(chunk, payload: &payload, outcome: &outcome, items: &items, positions: &positions)
            sequence += 1
            if chunk.chunkIndex == 0 {
                ops[header.opID] = Op(header: header, payload: payload, sequence: sequence)
                switch header.kind {
                case LibraryOpKind.undo:
                    undo.removeAll { $0 == .op(header.sourceOpID!) }
                    redo.append(.op(header.sourceOpID!))
                case LibraryOpKind.redo:
                    redo.removeAll { $0 == .op(header.sourceOpID!) }
                    undo.append(.op(header.sourceOpID!))
                default:
                    if LibraryOpKind.undoable.contains(header.kind) {
                        redo = []
                        undo.append(.op(header.opID))
                    }
                }
            }
            apply(sequence)
            ops[header.opID]?.items += items
            ops[header.opID]?.positions.merge(positions) { _, new in new }
            let ack = LibraryOpAcknowledgement(
                commandID: chunk.commandID, sequence: try CommandSequence(sequence),
                result: LibraryOpChunkResult(opID: header.opID, chunkIndex: chunk.chunkIndex, sequence: sequence, outcome: outcome, items: items),
                replayed: false
            )
            commands[chunk.commandID] = (chunk.intent, ack)
            committed.append(chunk)
            editCommandsAtCommit.append(edits?.batchCommandCount ?? 0)
            return ack
        }
    }

    private func invalid(_ text: String, detail: PhotoErrorDetail? = nil) -> PhotoError {
        PhotoError(.invalidInput, detail: detail, safeDiagnostic: text)
    }

    private func liveSibling(_ name: String, parent: CollectionID?, excluding: CollectionID?) -> Bool {
        rows.contains { $0.key != excluding && !$0.value.deleted && $0.value.parent == parent && CollectionName.key($0.value.name) == CollectionName.key(name) }
    }

    private func subtree(_ id: CollectionID) -> [CollectionID] {
        var result = [id]
        var index = 0
        while index < result.count {
            result += rows.filter { $0.value.parent == result[index] && !$0.value.deleted && !result.contains($0.key) }.map(\.key)
            index += 1
        }
        return result
    }

    private func nextPosition(_ id: CollectionID) -> Int64 {
        ((members[id] ?? [:]).values.max() ?? -1) + 1
    }

    /// Checks everything and returns the writes (nothing is written when it throws).
    private func plan(
        _ chunk: LibraryOpChunk, payload: inout LibraryOpPayload, outcome: inout BatchItemStatus?, items: inout [LibraryOpItemOutcome],
        positions: inout [VariantID: Int64]
    ) throws -> (Int64) -> Void {
        let header = chunk.header
        let targets = chunk.targets
        func item(_ target: LibraryOpTarget, _ status: BatchItemStatus) -> LibraryOpItemOutcome {
            LibraryOpItemOutcome(itemIndex: target.itemIndex, variantID: target.variantID, status: status)
        }
        func addMembers(to id: CollectionID, fresh: Bool) -> (Int64) -> Void {
            var next = fresh ? 0 : nextPosition(id)
            var inserts: [(VariantID, Int64)] = []
            for target in targets {
                if !fresh, members[id]?[target.variantID] != nil {
                    items.append(item(target, .unchanged))
                } else {
                    items.append(item(target, .applied))
                    positions[target.variantID] = next
                    inserts.append((target.variantID, next))
                    next += 1
                }
            }
            return { [self] _ in for (variant, position) in inserts { members[id, default: [:]][variant] = position } }
        }
        switch header.kind {
        case LibraryOpKind.collectionCreate:
            guard let id = payload.collection, let kind = payload.kind, let name = payload.name else { throw invalid("create") }
            let first = chunk.chunkIndex == 0
            if first {
                guard rows[id] == nil else { throw invalid("exists") }
                guard !liveSibling(name, parent: payload.parent, excluding: nil) else { throw invalid("name", detail: .targetExists) }
                guard (kind == .smart) == (payload.rule != nil) else { throw invalid("rule") }
                outcome = .applied
            }
            let parent = payload.parent
            let rule = payload.rule
            let add = addMembers(to: id, fresh: first)
            return { [self] sequence in
                if first { rows[id] = Row(kind: kind, parent: parent, name: name, rule: rule, created: sequence) }
                add(sequence)
            }
        case LibraryOpKind.collectionAdd:
            guard let id = payload.collection else { throw invalid("add") }
            var createsQuick = false
            if let row = rows[id] {
                guard !row.deleted, row.kind.holdsMembers else { throw invalid("not a collection") }
            } else {
                guard payload.kind == .quick, !rows.contains(where: { $0.value.kind == .quick }) else { throw invalid("no such collection") }
                createsQuick = true
            }
            guard targets.allSatisfy({ catalog.contains($0.variantID) }) else { throw invalid("unknown photo") }
            let add = addMembers(to: id, fresh: createsQuick)
            return { [self] sequence in
                if createsQuick { rows[id] = Row(kind: .quick, parent: nil, name: CollectionName.quickCollection, rule: nil, created: sequence) }
                add(sequence)
            }
        case LibraryOpKind.collectionRemove, LibraryOpKind.collectionClear:
            guard let id = payload.collection, let row = rows[id], !row.deleted, row.kind.holdsMembers else { throw invalid("remove") }
            var removals: [VariantID] = []
            for target in targets {
                if let position = members[id]?[target.variantID] {
                    items.append(item(target, .applied))
                    positions[target.variantID] = position
                    removals.append(target.variantID)
                } else {
                    items.append(item(target, .unchanged))
                }
            }
            return { [self] _ in for variant in removals { members[id]?[variant] = nil } }
        case LibraryOpKind.catalogRemove:
            var tombstones: [VariantID] = []
            for target in targets {
                guard catalog.contains(target.variantID) else { throw invalid("unknown photo") }
                if removed[target.variantID] == nil {
                    items.append(item(target, .applied))
                    tombstones.append(target.variantID)
                } else {
                    items.append(item(target, .unchanged))
                }
            }
            let op = header.opID
            return { [self] _ in for variant in tombstones { removed[variant] = op } }
        case LibraryOpKind.collectionRename:
            guard let id = payload.collection, let name = payload.name, let row = rows[id], !row.deleted, row.name == payload.beforeName else { throw invalid("rename") }
            guard !liveSibling(name, parent: row.parent, excluding: id) else { throw invalid("name", detail: .targetExists) }
            outcome = .applied
            return { [self] _ in rows[id]?.name = name }
        case LibraryOpKind.collectionMove:
            guard let id = payload.collection, let row = rows[id], !row.deleted, row.parent == payload.beforeParent else { throw invalid("move") }
            if let parent = payload.parent { guard rows[parent]?.kind == .set, !subtree(id).contains(parent) else { throw invalid("parent") } }
            outcome = .applied
            let parent = payload.parent
            return { [self] _ in rows[id]?.parent = parent }
        case LibraryOpKind.collectionDelete:
            guard let id = payload.collection, let row = rows[id], !row.deleted, let deleted = payload.deleted, Set(deleted) == Set(subtree(id)) else {
                throw invalid("delete")
            }
            let clears = target.map { deleted.contains($0) } ?? false
            guard (payload.clearedTarget ?? false) == clears else { throw invalid("target") }
            outcome = .applied
            return { [self] _ in
                for collection in deleted { rows[collection]?.deleted = true }
                if clears { target = nil }
            }
        case LibraryOpKind.collectionSetRule:
            guard let id = payload.collection, let rule = payload.rule, let row = rows[id], !row.deleted, row.kind == .smart, row.rule == payload.beforeRule else {
                throw invalid("setRule")
            }
            outcome = .applied
            return { [self] _ in rows[id]?.rule = rule }
        case LibraryOpKind.collectionSetTarget:
            if let target = payload.target { guard rows[target]?.kind == .manual, rows[target]?.deleted == false else { throw invalid("target") } }
            outcome = .applied
            let newTarget = payload.target
            return { [self] _ in target = newTarget }
        case LibraryOpKind.undo, LibraryOpKind.redo:
            let isUndo = header.kind == LibraryOpKind.undo
            guard let sourceID = header.sourceOpID, let source = ops[sourceID] else { throw invalid("no source") }
            if chunk.chunkIndex == 0 {
                guard (isUndo ? undo.last : redo.last) == .op(sourceID) else { throw invalid("not on top") }
            }
            payload.collection = source.payload.collection
            let moved: BatchItemStatus = isUndo ? .reverted : .reapplied
            return try planMove(chunk, source: source, undo: isUndo, moved: moved, payload: &payload, outcome: &outcome, items: &items)
        default:
            throw invalid("unknown kind")
        }
    }

    private func planMove(
        _ chunk: LibraryOpChunk, source: Op, undo isUndo: Bool, moved: BatchItemStatus, payload: inout LibraryOpPayload,
        outcome: inout BatchItemStatus?, items: inout [LibraryOpItemOutcome]
    ) throws -> (Int64) -> Void {
        let sourceItems = Dictionary(uniqueKeysWithValues: source.items.map { ($0.variantID, $0.status) })
        func item(_ target: LibraryOpTarget, _ status: BatchItemStatus) -> LibraryOpItemOutcome {
            LibraryOpItemOutcome(itemIndex: target.itemIndex, variantID: target.variantID, status: status)
        }
        switch source.header.kind {
        case LibraryOpKind.collectionAdd, LibraryOpKind.collectionRemove, LibraryOpKind.collectionClear:
            guard let id = source.payload.collection else { throw invalid("source collection") }
            let memberAfter = isUndo != (source.header.kind == LibraryOpKind.collectionAdd)
            var writes: [(VariantID, Int64?)] = []
            for target in chunk.targets {
                guard sourceItems[target.variantID] == .applied else {
                    items.append(item(target, .skipped))
                    continue
                }
                let isMember = members[id]?[target.variantID] != nil
                if isMember == memberAfter {
                    items.append(item(target, .skipped))
                } else {
                    items.append(item(target, moved))
                    writes.append((target.variantID, memberAfter ? (source.positions[target.variantID] ?? nextPosition(id)) : nil))
                }
            }
            return { [self] _ in for (variant, position) in writes { members[id, default: [:]][variant] = position } }
        case LibraryOpKind.catalogRemove:
            var writes: [(VariantID, Bool)] = []
            for target in chunk.targets {
                guard sourceItems[target.variantID] == .applied else {
                    items.append(item(target, .skipped))
                    continue
                }
                let remover = removed[target.variantID]
                if isUndo {
                    let status: BatchItemStatus = remover == nil ? .skipped : (remover == source.header.opID ? moved : .conflict)
                    items.append(item(target, status))
                    if status == moved { writes.append((target.variantID, false)) }
                } else {
                    items.append(item(target, remover == nil ? moved : .skipped))
                    if remover == nil { writes.append((target.variantID, true)) }
                }
            }
            let op = source.header.opID
            return { [self] _ in for (variant, remove) in writes { removed[variant] = remove ? op : nil } }
        case LibraryOpKind.collectionCreate:
            guard let id = source.payload.collection, let row = rows[id] else { throw invalid("source collection") }
            guard row.deleted != isUndo else {
                outcome = .skipped
                payload.outcome = .skipped
                return { _ in }
            }
            outcome = moved
            payload.outcome = moved
            let wasTarget = target == id
            return { [self] _ in
                rows[id]?.deleted = isUndo
                if isUndo, wasTarget { target = nil }
            }
        case LibraryOpKind.collectionRename:
            guard let id = source.payload.collection, let after = source.payload.name, let before = source.payload.beforeName else { throw invalid("rename") }
            let name = isUndo ? before : after
            guard !liveSibling(name, parent: rows[id]?.parent, excluding: id) else {
                outcome = .conflict
                payload.outcome = .conflict
                return { _ in }
            }
            outcome = moved
            payload.outcome = moved
            return { [self] _ in rows[id]?.name = name }
        case LibraryOpKind.collectionMove:
            guard let id = source.payload.collection else { throw invalid("move") }
            let parent = isUndo ? source.payload.beforeParent : source.payload.parent
            outcome = moved
            payload.outcome = moved
            return { [self] _ in rows[id]?.parent = parent }
        case LibraryOpKind.collectionDelete:
            let deleted = source.payload.deleted ?? []
            outcome = moved
            payload.outcome = moved
            let restoreTarget = isUndo && source.payload.clearedTarget == true && target == nil ? source.payload.beforeTarget : nil
            return { [self] _ in
                for collection in deleted { rows[collection]?.deleted = !isUndo }
                if let restoreTarget { target = restoreTarget }
                if !isUndo, let current = target, deleted.contains(current) { target = nil }
            }
        case LibraryOpKind.collectionSetRule:
            guard let id = source.payload.collection else { throw invalid("setRule") }
            let rule = isUndo ? source.payload.beforeRule : source.payload.rule
            outcome = moved
            payload.outcome = moved
            return { [self] _ in rows[id]?.rule = rule }
        default:
            throw invalid("cannot be undone")
        }
    }

    func collectionsSnapshot() async throws -> CollectionsSnapshot {
        try withLock {
            var records: [CollectionRecord] = []
            var quick: CollectionID?
            var quickCount = 0
            for (id, row) in rows where !row.deleted {
                let count = (members[id] ?? [:]).keys.filter { removed[$0] == nil }.count
                switch row.kind {
                case .quick:
                    quick = id
                    quickCount = count
                case .set:
                    // The distinct photos of the collections inside (the fake evaluates no smart rule).
                    var inside = Set<VariantID>()
                    for child in subtree(id).dropFirst() where rows[child]?.kind == .manual {
                        inside.formUnion((members[child] ?? [:]).keys.filter { removed[$0] == nil })
                    }
                    records.append(CollectionRecord(id: id, kind: .set, parentID: row.parent, name: row.name, photoCount: inside.count,
                                                    createdSequence: row.created))
                case .manual:
                    records.append(CollectionRecord(id: id, kind: .manual, parentID: row.parent, name: row.name, photoCount: count, createdSequence: row.created))
                case .smart:
                    let rule = try row.rule.map { try codec.decode($0, context: .read) }
                    records.append(CollectionRecord(id: id, kind: .smart, parentID: row.parent, name: row.name, photoCount: smartCounts[id] ?? 0,
                                                    rule: rule, ruleState: .readable, createdSequence: row.created))
                }
            }
            return CollectionsSnapshot(
                collections: records, quickCollectionID: quick, quickCount: quickCount, targetID: target,
                allPhotographsCount: catalog.filter { removed[$0] == nil }.count, previousImportCount: 0
            )
        }
    }

    func libraryUndoTops() async throws -> LibraryUndoTops {
        try withLock {
            syncBatches()
            return LibraryUndoTops(undo: try summary(undo.last), redo: try summary(redo.last))
        }
    }

    func libraryOpItems(_ opID: LibraryOpID, from: Int, limit: Int) async throws -> [LibraryOpItemOutcome] {
        withLock { Array((ops[opID]?.items ?? []).sorted { $0.itemIndex < $1.itemIndex }.dropFirst(from).prefix(limit)) }
    }

    func collectionMembers(_ id: CollectionID) async throws -> [VariantID] {
        memberList(id)
    }

    func members(among variants: [VariantID], of id: CollectionID) async throws -> Set<VariantID> {
        withLock { Set(variants.filter { members[id]?[$0] != nil }) }
    }
}

// MARK: Folders

/// An in-memory folder tree per root (keyed by the root URL's path) with the confinement rules
/// of the real ``FolderFileAccess`` and injectable failures of the disk step.
final class FakeFolderFiles: FolderFileAccess, @unchecked Sendable {
    struct File: Equatable {
        var size: Int64
        var hash: SHA256Digest
    }

    private let lock = NSLock()
    private var folders: [String: Set<String>] = [:]
    private var files: [String: [String: File]] = [:]
    /// Thrown by the next rename or mkdir before anything changes.
    var failBeforeStep: PhotoError?
    /// Thrown by the next rename or mkdir after it changed the tree (a failed flush).
    var failAfterStep: PhotoError?
    /// Runs inside the next disk step before it changes anything (something else creates the target).
    var beforeStep: (@Sendable (FakeFolderFiles) -> Void)?
    private(set) var steps: [String] = []

    private func key(_ root: URL) -> String { root.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/") }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Adds a root with files (relative path → content); every folder above a file exists.
    func addRoot(_ root: URL, files contents: [String: String] = [:], folders extra: [String] = []) {
        withLock {
            let name = key(root)
            folders[name] = [""]
            files[name] = [:]
            for (path, content) in contents {
                files[name]?[path] = File(size: Int64(content.utf8.count), hash: FakeDigester.digest(Data(content.utf8)))
                for folder in FolderPaths.folders(above: path) { folders[name]?.insert(folder) }
            }
            for folder in extra {
                folders[name]?.insert(folder)
                for above in FolderPaths.folders(above: folder + "/x") { folders[name]?.insert(above) }
            }
        }
    }

    func removeRoot(_ root: URL) {
        withLock {
            folders[key(root)] = nil
            files[key(root)] = nil
        }
    }

    func addFolder(_ root: URL, _ path: String) { withLock { _ = folders[key(root)]?.insert(path) } }
    func removeFile(_ root: URL, _ path: String) { withLock { files[key(root)]?[path] = nil } }
    func setFile(_ root: URL, _ path: String, content: String) {
        withLock { files[key(root)]?[path] = File(size: Int64(content.utf8.count), hash: FakeDigester.digest(Data(content.utf8))) }
    }

    /// Moves a folder as Finder would (outside the app; no journal).
    func moveOutsideApp(_ root: URL, from: String, to: String) { withLock { move(key(root), from: from, to: to) } }

    func folderList(_ root: URL) -> [String] { withLock { (folders[key(root)] ?? []).filter { !$0.isEmpty }.sorted() } }
    func fileList(_ root: URL) -> [String] { withLock { (files[key(root)] ?? [:]).keys.sorted() } }
    var stepLog: [String] { withLock { steps } }

    private func move(_ name: String, from: String, to: String) {
        var moved = Set<String>()
        for folder in folders[name] ?? [] {
            moved.insert(FolderPaths.rewritten(folder, from: from, to: to) ?? folder)
        }
        for above in FolderPaths.folders(above: to + "/x") { moved.insert(above) }
        folders[name] = moved
        var renamed: [String: File] = [:]
        for (path, file) in files[name] ?? [:] { renamed[FolderPaths.rewritten(path, from: from, to: to) ?? path] = file }
        files[name] = renamed
    }

    private func state(_ name: String, _ path: String) -> FolderEntryState {
        guard let known = folders[name] else { return .absent }
        if known.contains(path) { return .folder }
        if files[name]?[path] != nil { return .other }
        return .absent
    }

    func entryState(root: URL, relativePath: String) throws -> FolderEntryState {
        guard FolderPaths.isValidFolderPath(relativePath) else { return .other }
        return withLock { state(key(root), relativePath) }
    }

    func preflightRename(root: URL, from: String, to: String) -> FolderOperationRefusal? {
        withLock { checkRename(key(root), from: from, to: to) }
    }

    private func checkRename(_ name: String, from: String, to: String) -> FolderOperationRefusal? {
        guard !from.isEmpty else { return .rootFolder }
        guard ImportPaths.isSafeRelativePath(from), ImportPaths.isSafeRelativePath(to) else { return .unsafePath }
        guard folders[name] != nil else { return .rootUnavailable }
        guard !FolderPaths.isSameOrInside(to, folder: from) else { return .intoItself }
        switch state(name, from) {
        case .absent: return .sourceMissing
        case .other: return .sourceNotAFolder
        case .folder: break
        }
        guard state(name, FolderPaths.parent(of: to)) == .folder else { return .targetParentMissing }
        return state(name, to) == .absent ? nil : .targetExists
    }

    func rename(root: URL, from: String, to: String, afterRename: () -> Void) throws {
        let hook = withLock { () -> (@Sendable (FakeFolderFiles) -> Void)? in
            defer { beforeStep = nil }
            return beforeStep
        }
        hook?(self)
        try withLock {
            steps.append("rename \(from) -> \(to)")
            if let failure = failBeforeStep {
                failBeforeStep = nil
                throw failure
            }
            if let refusal = checkRename(key(root), from: from, to: to) {
                throw PhotoError(.invalidInput, detail: refusal == .targetExists ? .targetExists : nil, safeDiagnostic: "refused")
            }
            move(key(root), from: from, to: to)
        }
        afterRename()
        try withLock {
            if let failure = failAfterStep {
                failAfterStep = nil
                throw failure
            }
        }
    }

    func preflightCreate(root: URL, relativePath: String) -> FolderOperationRefusal? {
        withLock { checkCreate(key(root), relativePath) }
    }

    private func checkCreate(_ name: String, _ path: String) -> FolderOperationRefusal? {
        guard ImportPaths.isSafeRelativePath(path) else { return .unsafePath }
        guard folders[name] != nil else { return .rootUnavailable }
        guard state(name, FolderPaths.parent(of: path)) == .folder else { return .targetParentMissing }
        return state(name, path) == .absent ? nil : .targetExists
    }

    func createFolder(root: URL, relativePath: String, afterCreate: () -> Void) throws {
        try withLock {
            steps.append("mkdir \(relativePath)")
            if let failure = failBeforeStep {
                failBeforeStep = nil
                throw failure
            }
            if let refusal = checkCreate(key(root), relativePath) {
                throw PhotoError(.invalidInput, detail: refusal == .targetExists ? .targetExists : nil, safeDiagnostic: "refused")
            }
            folders[key(root)]?.insert(relativePath)
        }
        afterCreate()
    }

    static func locationKey(_ root: String, _ path: String) -> SHA256Digest {
        FakeDigester.digest(Data("key:\(root)/\(path)".utf8))
    }

    func fileFacts(root: URL, relativePath: String, hashContent: Bool, isCancelled: @escaping @Sendable () -> Bool) throws -> FolderFileFacts? {
        if isCancelled() { throw PhotoError(.cancelled, safeDiagnostic: "cancelled") }
        return withLock {
            guard let file = files[key(root)]?[relativePath] else { return nil }
            return FolderFileFacts(byteLength: file.size, locationKey: Self.locationKey(key(root), relativePath), volumeUUID: "FAKE-VOLUME",
                                   contentHash: hashContent ? file.hash : nil)
        }
    }

    func derivedLocationKey(root: URL, relativePath: String) throws -> SHA256Digest {
        Self.locationKey(key(root), relativePath)
    }

    func relativePath(of inner: URL, inside outer: URL) -> String? {
        let innerPath = key(inner)
        let outerPath = key(outer)
        if innerPath == outerPath { return "" }
        guard innerPath.hasPrefix(outerPath + "/") else { return nil }
        return String(innerPath.dropFirst(outerPath.count + 1))
    }

    func isSameFolder(_ a: URL, _ b: URL) -> Bool { key(a) == key(b) }
    func volumeUUID(of url: URL) -> String? { "FAKE-VOLUME" }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        count > suffix.count && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}

/// An in-memory ``FolderStore``: catalogued locations per root, the journal, in-app folders and
/// relocations, with the begin/finish rules of the real one and injectable failures.
final class FakeFolderStore: FolderStore, @unchecked Sendable {
    struct Location: Equatable {
        let id: AssetLocationID
        var path: String
        var key: SHA256Digest
        var size: Int64
        var hash: SHA256Digest
    }

    struct Root {
        var name: String
        var readOnly: Bool
        var bookmark: Data?
    }

    private let lock = NSLock()
    var roots: [SourceRootID: Root] = [:]
    var locations: [SourceRootID: [Location]] = [:]
    var inAppFolders: [SourceRootID: Set<String>] = [:]
    var journal: [FolderOpRecord] = []
    var commands: [CommandID: FolderCommandResult] = [:]
    var relocations: [FolderRelocation] = []
    var sequence: Int64 = 10
    /// The next N finish commands fail with this error.
    var failFinish: (PhotoError, Int)?
    var failBegin: PhotoError?
    private(set) var finishes: [FolderOpFinish] = []

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Adds a root whose catalogued files are `contents` (relative path → content, as on the fake disk).
    func addRoot(_ id: SourceRootID, name: String, readOnly: Bool = false, url: URL, files contents: [String: String]) {
        withLock {
            roots[id] = Root(name: name, readOnly: readOnly)
            let root = url.standardizedFileURL.path(percentEncoded: false)
            let rootKey = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
            locations[id] = contents.keys.sorted().map { path in
                Location(id: AssetLocationID(), path: path, key: FakeFolderFiles.locationKey(rootKey, path),
                         size: Int64(contents[path]!.utf8.count), hash: FakeDigester.digest(Data(contents[path]!.utf8)))
            }
        }
    }

    func addPending(_ kind: FolderOpKind, root: SourceRootID, from: String, to: String) -> FolderOpID {
        withLock {
            sequence += 1
            let id = FolderOpID()
            journal.append(FolderOpRecord(id: id, kind: kind, rootID: root, fromPath: from, toPath: to, state: .pending,
                                          affectedCount: inside(root, from).count, sequence: sequence))
            return id
        }
    }

    func paths(_ root: SourceRootID) -> [String] { withLock { (locations[root] ?? []).map(\.path).sorted() } }
    func location(_ root: SourceRootID, _ path: String) -> Location? { withLock { locations[root]?.first { $0.path == path } } }
    var states: [String] { withLock { journal.map { "\($0.kind.rawValue):\($0.fromPath)>\($0.toPath):\($0.state.rawValue)" } } }
    var finishCount: Int { withLock { finishes.count } }
    var lastFinish: FolderOpFinish? { withLock { finishes.last } }

    private func inside(_ root: SourceRootID, _ folder: String) -> [Location] {
        (locations[root] ?? []).filter { folder.isEmpty || $0.path.utf8.starts(with: (folder + "/").utf8) }
    }

    func foldersSnapshot() async throws -> FoldersSnapshot {
        withLock {
            FoldersSnapshot(roots: roots.keys.sorted { roots[$0]!.name < roots[$1]!.name }.map { id in
                var counts: [String: Int] = [:]
                for location in locations[id] ?? [] { counts[FolderPaths.parent(of: location.path), default: 0] += 1 }
                return FolderRoot(
                    rootID: id, displayName: roots[id]!.name, role: .addSource, readOnly: roots[id]!.readOnly,
                    tree: FolderTreeBuilder.build(rootID: id, rootName: roots[id]!.name, directCounts: counts, explicitFolders: Array(inAppFolders[id] ?? []))
                )
            })
        }
    }

    func folderLocations(root: SourceRootID, folder: String) async throws -> [FolderLocationRecord] {
        withLock {
            inside(root, folder).sorted { $0.path < $1.path }.map {
                FolderLocationRecord(locationID: $0.id, relativePath: $0.path, verifiedSize: $0.size, verifiedHash: $0.hash)
            }
        }
    }

    func beginFolderOp(_ begin: FolderOpBegin) async throws -> FolderCommandResult {
        try withLock {
            if let recorded = commands[begin.commandID] { return recorded }
            if let failure = failBegin {
                failBegin = nil
                throw failure
            }
            guard roots[begin.rootID] != nil, !journal.contains(where: { $0.rootID == begin.rootID && $0.state == .pending }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "pending or unknown root")
            }
            guard inside(begin.rootID, begin.toPath).isEmpty else { throw PhotoError(.invalidInput, safeDiagnostic: "the catalog holds photos there") }
            sequence += 1
            journal.append(FolderOpRecord(id: begin.folderOpID, kind: begin.kind, rootID: begin.rootID, fromPath: begin.fromPath, toPath: begin.toPath,
                                          state: .pending, affectedCount: begin.kind == .create ? 0 : inside(begin.rootID, begin.fromPath).count,
                                          sequence: sequence))
            let result = FolderCommandResult(folderOp: begin.folderOpID, state: .pending, sequence: sequence, rewritten: 0)
            commands[begin.commandID] = result
            return result
        }
    }

    func finishFolderOp(_ finish: FolderOpFinish) async throws -> FolderCommandResult {
        try withLock {
            if let recorded = commands[finish.commandID] { return recorded }
            if let (failure, remaining) = failFinish {
                failFinish = remaining > 1 ? (failure, remaining - 1) : nil
                throw failure
            }
            guard let index = journal.firstIndex(where: { $0.id == finish.folderOpID && $0.state == .pending }), finish.state != .pending else {
                throw PhotoError(.invalidInput, safeDiagnostic: "not pending")
            }
            let op = journal[index]
            if finish.state == .completed, op.kind != .create {
                guard finish.rewrites.count == inside(op.rootID, op.fromPath).count else { throw PhotoError(.invalidInput, safeDiagnostic: "rewrites") }
                for rewrite in finish.rewrites {
                    guard let at = locations[op.rootID]?.firstIndex(where: { $0.id == rewrite.locationID }),
                          FolderPaths.rewritten(locations[op.rootID]![at].path, from: op.fromPath, to: op.toPath) == rewrite.relativePath
                    else { throw PhotoError(.invalidInput, safeDiagnostic: "rewrite") }
                }
                for rewrite in finish.rewrites {
                    let at = locations[op.rootID]!.firstIndex { $0.id == rewrite.locationID }!
                    locations[op.rootID]![at].path = rewrite.relativePath
                    locations[op.rootID]![at].key = rewrite.locationKey
                }
                inAppFolders[op.rootID] = Set((inAppFolders[op.rootID] ?? []).map { FolderPaths.rewritten($0, from: op.fromPath, to: op.toPath) ?? $0 })
            } else {
                guard finish.rewrites.isEmpty else { throw PhotoError(.invalidInput, safeDiagnostic: "rewrites") }
                if finish.state == .completed { inAppFolders[op.rootID, default: []].insert(op.toPath) }
            }
            sequence += 1
            journal[index] = FolderOpRecord(id: op.id, kind: op.kind, rootID: op.rootID, fromPath: op.fromPath, toPath: op.toPath, state: finish.state,
                                            affectedCount: op.affectedCount, sequence: op.sequence)
            finishes.append(finish)
            let result = FolderCommandResult(folderOp: op.id, state: finish.state, sequence: sequence, rewritten: finish.rewrites.count)
            commands[finish.commandID] = result
            return result
        }
    }

    func pendingFolderOps() async throws -> [FolderOpRecord] {
        withLock { journal.filter { $0.state == .pending } }
    }

    func relocateFolder(_ relocation: FolderRelocation) async throws -> FolderCommandResult {
        try withLock {
            if let recorded = commands[relocation.commandID] { return recorded }
            guard roots[relocation.rootID] != nil, !journal.contains(where: { $0.rootID == relocation.rootID && $0.state == .pending }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "pending or unknown root")
            }
            for rewrite in relocation.rewrites {
                guard let at = locations[relocation.rootID]?.firstIndex(where: { $0.id == rewrite.locationID }) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "not in this root")
                }
                locations[relocation.rootID]![at].path = rewrite.relativePath
                locations[relocation.rootID]![at].key = rewrite.locationKey
            }
            if let root = relocation.newRoot {
                roots[relocation.rootID]?.name = root.displayName
                roots[relocation.rootID]?.bookmark = root.bookmark
            }
            sequence += 1
            relocations.append(relocation)
            let result = FolderCommandResult(folderOp: nil, state: nil, sequence: sequence, rewritten: relocation.rewrites.count)
            commands[relocation.commandID] = result
            return result
        }
    }
}
