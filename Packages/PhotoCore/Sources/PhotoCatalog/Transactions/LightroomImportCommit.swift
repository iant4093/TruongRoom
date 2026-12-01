import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// Command kinds of the Lightroom import (S23b; migration v13). Every one records its own
/// sequence in its result (`{"sequence": n, …}`), so the verifier can check it (V39).
enum LightroomImportKind {
    /// Phase 0: job, import row, roots, collections, keywords.
    static let start = "lightroom.import.start"
    /// One imported `Adobe_images` row: its variant (and asset), baseline revision, history event,
    /// keyword links, memberships, Lightroom history rows, retained bytes and map row.
    static let photo = "lightroom.import.photo"
    /// One imported snapshot: its own revision (child of the baseline) and `snapshots` row.
    static let snapshot = "lightroom.import.snapshot"
    /// The window's own command, last in its transaction: the acknowledgement anchor.
    static let window = "lightroom.import.window"
    /// One chunk of folder stacks.
    static let stacks = "lightroom.import.stacks"
    static let phase = "lightroom.import.phase"
    static let finish = "lightroom.import.finish"
    static let cancel = "lightroom.import.cancel"
    static let discard = "lightroom.import.discard"
    static let resume = "lightroom.import.resume"
    static let interrupt = "lightroom.import.interrupt"
    static let staged = "lightroom.import.staged"

    static let all: Set<String> = [start, photo, snapshot, window, stacks, phase, finish, cancel, discard, resume, interrupt, staged]
}

extension JobKindName {
    /// S23b: one Lightroom catalog import (`lightroom_imports` names the job).
    static let lightroomImport = "lightroomImport"
}

/// The history label of an imported photo's first revision (S23 brief section 5).
enum LightroomImportLabels {
    static let baseline = "Imported from Lightroom"
    static let existingAssetVariant = "Lightroom"
}

/// The writes of a Lightroom import (S23 brief section 7): one writer transaction per call,
/// every row tied to a command of the S05 ledger, a retried command ID with the same intent
/// returns its recorded result. All-or-nothing per window.
enum LightroomImportTransactions {
    // MARK: Results (sorted-key JSON; the verifier reads them)

    struct CreatedCollection: Codable, Equatable {
        let collection: String
        let lr: Int64
        let kind: String
        let name: String
        let parent: String?
        /// Base64 of the stored rule bytes (smart collections).
        let rule: String?
        let source: String
    }

    /// A keyword the import created, with the state it was created in (V83 replays it).
    struct CreatedKeyword: Codable, Equatable {
        let keyword: String
        let lr: Int64
        let parent: String?
        let name: String
        let synonyms: [String]
        let includeOnExport: Bool
        let exportParents: Bool
        let exportSynonyms: Bool
        let isPerson: Bool
    }

    struct StartResult: Codable {
        let sequence: Int64
        let importID: String
        let jobID: String
        let collections: [CreatedCollection]
        let keywords: [CreatedKeyword]
        let keywordsReused: Int
        let roots: Int
        /// Follow-up round 2 (item 1): what a re-import of the same catalog reused from earlier imports (nil in a
        /// result recorded before: nothing).
        let reused: ReusedStructure?
        /// Batch B1-J (privacy): the Lightroom person keywords (`id_local`, ascending) this start matched or created by
        /// name, each on a person keyword (verifier V-L20). Nil when there is none and in every result recorded before.
        /// A keyword placed through an earlier import's map (`reused`) is not listed: it is the keyword the user kept.
        let personKeywords: [Int64]?
    }

    /// A Lightroom collection (by `id_local`) that Start placed on an earlier import's collection.
    struct ReusedCollection: Codable, Equatable {
        let collection: String
        let lr: Int64
    }

    struct ReusedStructure: Codable, Equatable {
        let collections: [ReusedCollection]
        /// Lightroom keywords (`id_local`) matched through an earlier import's keyword map.
        let keywords: [Int64]
        /// Lightroom roots (`id_local`) bound to an earlier import's `source_roots` row.
        let roots: [Int64]
    }

    struct Member: Codable, Equatable {
        let collection: String
        let position: Int64
    }

    struct PhotoResult: Codable {
        let sequence: Int64
        let lr: Int64
        let variant: String
        let asset: String
        let revision: String
        let placement: String
        let label: String
        let memberships: [Member]
        let keywords: Int
        let snapshots: Int
        let history: Int
        /// ADR-144 F1: the OS RAW identity when the photo's baseline or a snapshot was pinned at import (absent otherwise,
        /// so every earlier result encodes exactly as before).
        var osRawIdentity: String?
    }

    /// The same keys as S05's `snapshot.create` result.
    struct SnapshotResult: Codable {
        let snapshotID: SnapshotID
        let revisionID: RevisionID
        let sequence: Int64
        let name: String?
    }

    struct WindowResult: Codable {
        let sequence: Int64
        let importID: String
        let pass: String
        let imported: Int
        let skipped: Int
        let lastIDLocal: Int64
    }

    struct StackEntry: Codable {
        let stack: String
        let lr: Int64
        let members: [String]
        let collapsed: Bool
    }

    struct StacksResult: Codable {
        let sequence: Int64
        let importID: String
        let stacks: [StackEntry]
        let dropped: [Int64]
        let lastStackID: Int64
    }

    struct StateResult: Codable {
        let sequence: Int64
        let importID: String
        let jobID: String
        let state: String
        let generation: Int64
        let phase: String
    }

    static func hex<Kind>(_ id: EntityID<Kind>) -> String { id.description }

    // MARK: Job guard

    struct ImportRow {
        let importID: LightroomImportID
        let jobID: JobID
        let identity: String
        let phase: LightroomImportPhase
        let state: String
        let generation: Int64
    }

    static func importRow(_ db: Database, importID: LightroomImportID) throws -> ImportRow? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT l.job_id, l.lr_catalog_identity, l.phase, j.state, j.generation FROM lightroom_imports l
            JOIN jobs j ON j.job_id = l.job_id WHERE l.import_id = ? AND j.kind = ?
            """, arguments: [StoredValues.blob(importID), JobKindName.lightroomImport]) else { return nil }
        guard let phase = LightroomImportPhase(rawValue: row["phase"]) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown Lightroom import phase")
        }
        return ImportRow(
            importID: importID, jobID: try StoredValues.entityID(row["job_id"], column: "job_id"), identity: row["lr_catalog_identity"], phase: phase,
            state: row["state"], generation: try StoredValues.integer(row["generation"], column: "generation")
        )
    }

    /// The import must exist, belong to `job`, be `running` at exactly `generation`.
    static func requireRunning(_ db: Database, importID: LightroomImportID, job: JobID, generation: Int64, commandID: CommandID) throws -> ImportRow {
        guard let row = try importRow(db, importID: importID), row.jobID == job else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "no such Lightroom import")
        }
        if row.state == "cancelled" {
            throw PhotoError(.cancelled, commandID: commandID, safeDiagnostic: "the Lightroom import was cancelled; nothing further commits")
        }
        guard row.generation == generation else {
            throw PhotoError(.staleGeneration, retryability: .permanent, commandID: commandID,
                             safeDiagnostic: "Lightroom import generation is \(row.generation), not \(generation)")
        }
        guard row.state == "running" else {
            throw PhotoError(.invalidInput, commandID: commandID, safeDiagnostic: "the Lightroom import is \(row.state)")
        }
        return row
    }

    // MARK: Phase 0

    static func start(_ db: Database, _ s: LightroomImportStart, stagedFolder: String, sourceBookmark: Data?) throws -> LightroomImportID {
        let importID = s.intent.importID
        if let recorded = try CommandLedger.replay(db, id: s.commandID, kind: LightroomImportKind.start, intent: s.intentBytes) {
            let result = try CanonicalJSON.decode(StartResult.self, from: recorded.result)
            guard result.importID == hex(importID) else {
                throw PhotoError(.integrityFailure, commandID: s.commandID, safeDiagnostic: "recorded Lightroom import start names another import")
            }
            return importID
        }
        guard try DescriptiveSchema.isPresent(db), try db.tableExists("lightroom_imports") else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, commandID: s.commandID,
                             safeDiagnostic: "Lightroom import needs catalog schema \(V13LightroomImportSchema.version)")
        }
        try JobKindName.validate(JobKindName.lightroomImport)
        guard s.intentBytes.count >= 2, s.intentBytes.count <= 65536, ParserSHA256.digest([UInt8](s.intentBytes)) == s.intentHash.bytes else {
            throw PhotoError(.invalidInput, commandID: s.commandID, safeDiagnostic: "Lightroom import intent bytes or hash are invalid")
        }
        let active = try Int.fetchOne(db, sql: "SELECT count(*) FROM jobs WHERE kind = ? AND state = 'running'", arguments: [JobKindName.lightroomImport]) ?? 0
        guard active == 0 else {
            throw PhotoError(.invalidInput, commandID: s.commandID, safeDiagnostic: "another Lightroom import is running")
        }
        // Follow-up round 2 (item 3): the root plan is not in the intent; its seal is. The plan travels with the
        // command (the intent's in-memory options) and is recorded as one `lightroom_roots` row per root below.
        let decisions = s.intent.options.decisions
        if let seal = s.intent.rootPlan {
            let plan = try LightroomRootPlan.canonicalBytes(s.intent.options.roots)
            guard seal.count == s.intent.options.roots.count, ParserSHA256.digest([UInt8](plan)) == seal.sha256.bytes,
                  Set(s.roots.map(\.id)) == Set(decisions.keys), decisions.count == s.roots.count
            else {
                throw PhotoError(.invalidInput, commandID: s.commandID, safeDiagnostic: "the Lightroom root plan does not match its seal or the catalog's roots")
            }
        }

        // Follow-up round 2 (item 1): a re-import of the same Lightroom catalog continues the earlier imports' tree.
        let shares = LightroomReimport.sharesStructure(s.intent.identity)
        let earlierCollections = try shares ? Self.earlierCollections(db, identity: s.intent.identity.value) : [:]
        let earlierKeywords = try shares ? Self.earlierKeywords(db, identity: s.intent.identity.value) : [:]
        var reusedKeywords: [Int64] = []

        // Keywords: reuse a live sibling with the same lookup key, else create (parents first).
        var keywordIDs: [Int64: KeywordID] = [:]
        var plannedKeywords: [(lr: Int64, state: KeywordState, created: Bool)] = []
        // Sibling key → the keyword placed there and whether it is a person keyword.
        var plannedLookups: [String: (id: KeywordID, isPerson: Bool)] = [:]
        // Batch B1-I (S23b × S19c × S21e): an existing keyword that a Lightroom keyword is matched to is never
        // changed. When Lightroom marks it as not exported and the existing one is exported, exports treat it as the
        // existing keyword says: counted, and said in the import's notes.
        // Batch B1-J (privacy): person and ordinary keywords are distinct keyword types, as in Lightroom. A Lightroom
        // person keyword is never matched to an ordinary keyword (Remove person info would not leave it out): when its
        // name is taken by an ordinary sibling it is created as its own person keyword named "Name (2)" (the smallest free
        // number; `personApart` keeps one per name), and the ordinary keyword stays as it is. The reverse, an ordinary
        // Lightroom keyword whose name is a person keyword here, is matched to the person keyword: exports then leave
        // it out with the people (never a name the catalog marks as a person's). Both are counted in the notes.
        var unexportedMatchedToExported = 0
        var personKeptApart = 0
        var ordinaryMatchedToPerson = 0
        var personApart: [String: KeywordID] = [:]
        // Sibling key → the live catalog keyword there (read once) and whether it is exported.
        var existingKeywords: [String: (id: KeywordID, exported: Bool)] = [:]
        var personKeywordLRIDs: [Int64] = []
        for keyword in s.keywords {
            guard KeywordName.isValid(keyword.name) else { continue }
            let parent: KeywordID? = keyword.parentID.flatMap { keywordIDs[$0] }
            if keyword.parentID != nil, parent == nil { continue }   // its parent was not importable
            // The keyword an earlier import of this catalog matched or created for this Lightroom keyword, while it is
            // live (even if renamed or moved here since): never a second one.
            if let earlier = earlierKeywords[keyword.id] {
                keywordIDs[keyword.id] = earlier
                reusedKeywords.append(keyword.id)
                plannedKeywords.append((keyword.id, KeywordState(id: earlier, parentID: parent, attributes: KeywordAttributes(name: keyword.name), isDeleted: false), false))
                continue
            }
            let parentPrefix = (parent?.description ?? "") + "\u{0}"
            let siblingKey = parentPrefix + KeywordName.lookup(keyword.name)
            // A match: the sibling with this name placed earlier in this start, else a live one in the catalog.
            var match: (id: KeywordID, isPerson: Bool)?
            if let planned = plannedLookups[siblingKey] {
                match = planned
            } else if let existingRow = try Self.liveKeyword(db, parent: parent, lookup: KeywordName.lookup(keyword.name)) {
                let existing: KeywordID = try StoredValues.entityID(existingRow["keyword_id"], column: "keyword_id")
                match = (id: existing, isPerson: (existingRow["is_person"] as Int64) != 0)
                existingKeywords[siblingKey] = (id: existing, exported: (existingRow["include_on_export"] as Int64) != 0)
                plannedLookups[siblingKey] = match
            }
            if keyword.isPerson, let taken = match, !taken.isPerson {
                // Never the ordinary keyword: the person keyword kept apart for this name in this start, else a new one.
                match = personApart[siblingKey].map { (id: $0, isPerson: true) }
                if match == nil { personKeptApart += 1 }
            }
            if let match {
                if !keyword.includeOnExport, let existing = existingKeywords[siblingKey], existing.id == match.id, existing.exported {
                    unexportedMatchedToExported += 1
                }
                if !keyword.isPerson, match.isPerson { ordinaryMatchedToPerson += 1 }
                if keyword.isPerson { personKeywordLRIDs.append(keyword.id) }
                keywordIDs[keyword.id] = match.id
                plannedKeywords.append((keyword.id, KeywordState(id: match.id, parentID: parent, attributes: KeywordAttributes(name: keyword.name), isDeleted: false), false))
                continue
            }
            // Created: under its own name, or (a person keyword whose name an ordinary sibling has) "Name (n)".
            var name = keyword.name
            if keyword.isPerson, plannedLookups[siblingKey] != nil {
                name = try Self.personKeywordName(db, keyword.name, parent: parent) { plannedLookups[parentPrefix + $0] != nil }
            }
            var synonyms: [String] = []
            var synonymKeys = Set<String>()
            for synonym in keyword.synonyms where KeywordName.isValid(synonym) && synonyms.count < KeywordName.maximumSynonyms {
                if synonymKeys.insert(KeywordName.lookup(synonym)).inserted { synonyms.append(synonym) }
            }
            let attributes = KeywordAttributes(
                name: name, synonyms: synonyms, includeOnExport: keyword.includeOnExport, exportParents: keyword.exportParents,
                exportSynonyms: keyword.exportSynonyms, isPerson: keyword.isPerson
            )
            let id = KeywordID()
            keywordIDs[keyword.id] = id
            plannedLookups[parentPrefix + KeywordName.lookup(name)] = (id: id, isPerson: keyword.isPerson)
            if name != keyword.name { personApart[siblingKey] = id }
            if keyword.isPerson { personKeywordLRIDs.append(keyword.id) }
            plannedKeywords.append((keyword.id, KeywordState(id: id, parentID: parent, attributes: attributes, isDeleted: false), true))
        }

        // Collections (follow-up round 2, items 1 and 5): an earlier import's live collection of the same Lightroom
        // collection and kind is reused; every other one gets a name unique among its live siblings (" (2)", " (3)" …),
        // decided in linear time: each parent's live siblings are read once (LightroomReimport.collectionSteps).
        for collection in s.collections {
            guard collection.kind != .quick, (collection.kind == .smart) == (collection.ruleBytes != nil) else {
                throw PhotoError(.invalidInput, commandID: s.commandID, safeDiagnostic: "a Lightroom collection has the wrong kind or rule")
            }
            if let rule = collection.ruleBytes { try CollectionRows.validateRule(rule, commandID: s.commandID) }
        }
        let (steps, _) = try LightroomReimport.collectionSteps(s.collections, earlier: earlierCollections) { parent in
            try Self.liveSiblingKeys(db, parent: parent)
        }
        var collectionIDs: [Int64: CollectionID] = [:]
        var created: [CreatedCollection] = []
        var reusedCollections: [ReusedCollection] = []
        for (collection, step) in zip(s.collections, steps) {
            switch step {
            case .skip:
                continue
            case .reuse(let existing):
                collectionIDs[collection.lrID] = existing
                reusedCollections.append(ReusedCollection(collection: hex(existing), lr: collection.lrID))
            case .create(let name, let parent):
                collectionIDs[collection.lrID] = collection.collectionID
                created.append(CreatedCollection(
                    collection: hex(collection.collectionID), lr: collection.lrID, kind: collection.kind.rawValue, name: name,
                    parent: parent.map(hex), rule: collection.ruleBytes?.base64EncodedString(), source: collection.source
                ))
            }
        }
        let reusedRoots = s.bindings.filter(\.reused).map(\.lrRootID).sorted()

        let createdKeywords = plannedKeywords.filter(\.created).map { planned in
            let attributes = planned.state.attributes
            return CreatedKeyword(
                keyword: hex(planned.state.id), lr: planned.lr, parent: planned.state.parentID.map(hex), name: attributes.name,
                synonyms: attributes.synonyms, includeOnExport: attributes.includeOnExport, exportParents: attributes.exportParents,
                exportSynonyms: attributes.exportSynonyms, isPerson: attributes.isPerson
            )
        }
        let reused = reusedCollections.isEmpty && reusedKeywords.isEmpty && reusedRoots.isEmpty
            ? nil : ReusedStructure(collections: reusedCollections, keywords: reusedKeywords, roots: reusedRoots)
        let result = StartResultBuilder(
            importID: hex(importID), jobID: hex(s.jobID), collections: created, keywords: createdKeywords,
            keywordsReused: plannedKeywords.filter { !$0.created }.count, roots: s.roots.count, reused: reused,
            personKeywords: personKeywordLRIDs.isEmpty ? nil : personKeywordLRIDs.sorted()
        )
        let sequence = try CommandLedger.insert(db, id: s.commandID, kind: LightroomImportKind.start, intent: s.intentBytes) { sequence in
            try CanonicalJSON.encode(result.build(sequence: sequence.rawValue))
        }

        try db.execute(sql: """
            INSERT INTO jobs(job_id, kind, state, generation, intent, intent_hash, priority, enqueue_sequence, start_command_id, error_code,
                             retry_count, discovery_complete)
            VALUES(?, ?, 'running', 0, ?, ?, 0, ?, ?, NULL, 0, 1)
            """, arguments: [
                StoredValues.blob(s.jobID), JobKindName.lightroomImport, s.intentBytes, StoredValues.blob(s.intentHash), sequence.rawValue,
                StoredValues.blob(s.commandID),
            ])
        let intent = s.intent
        try db.execute(sql: """
            INSERT INTO lightroom_imports(import_id, job_id, start_command_id, lr_catalog_identity, db_version, crs_version, catalog_file_name,
                source_sha256, open_mode, options, phase, last_committed_id_local, last_committed_stack_id, staged_folder, source_bookmark, notes,
                created_sequence)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'masters', NULL, NULL, ?, ?, ?, ?)
            """, arguments: [
                // Texts bounded in scalars, as the CHECKs count (follow-up round 2, item 2).
                StoredValues.blob(importID), StoredValues.blob(s.jobID), StoredValues.blob(s.commandID), intent.identity.value,
                Self.text(intent.databaseVersion, 16, empty: "unknown"), intent.cameraRawVersion.flatMap { Self.optionalText($0, 32) },
                Self.text(intent.catalogFileName, 255, empty: "catalog.lrcat"),
                StoredValues.blob(intent.sourceSHA256), intent.openMode.rawValue, try CanonicalJSON.encode(intent.options), stagedFolder, sourceBookmark,
                try CanonicalJSON.encode(LightroomPhotoReport.bounded(s.notes + Self.keywordMatchNotes(
                    personKeptApart: personKeptApart, ordinaryMatchedToPerson: ordinaryMatchedToPerson,
                    unexportedMatchedToExported: unexportedMatchedToExported
                ))), sequence.rawValue,
            ])

        // Batch B1-I (ADR-083; decided work B): this job's photos take their develop state from Lightroom, so its
        // import-defaults step is not needed, durably, from the job's first transaction.
        try ImportDefaultsTargetQueries.recordNotNeeded(db, lightroomImportJob: s.jobID)

        // Roots: a bound folder becomes a read-only Add source (or, re-importing the same catalog into the same
        // folder, stays the earlier import's); every Lightroom root is recorded with its decision (the rows the
        // intent's seal covers; follow-up round 2, item 3).
        let bindings = Dictionary(s.bindings.map { ($0.lrRootID, $0) }, uniquingKeysWith: { first, _ in first })
        for root in s.roots {
            let decision = decisions[root.id] ?? .importOffline
            var mapped: SourceRootID?
            if decision == .useFolder {
                guard let binding = bindings[root.id] else {
                    throw PhotoError(.invalidInput, commandID: s.commandID, safeDiagnostic: "a Lightroom root to use has no folder")
                }
                if binding.reused {
                    guard shares, try Self.isEarlierBinding(db, identity: intent.identity.value, lrRootID: root.id, sourceRoot: binding.sourceRootID) else {
                        throw PhotoError(.invalidInput, commandID: s.commandID, safeDiagnostic: "a reused Lightroom folder is not this catalog's earlier binding")
                    }
                } else {
                    try db.execute(sql: """
                        INSERT INTO source_roots(root_id, role, bookmark, read_only, volume_uuid, display_path, created_sequence)
                        VALUES(?, 'addSource', ?, 1, ?, ?, ?)
                        """, arguments: [
                            StoredValues.blob(binding.sourceRootID), binding.bookmark, binding.volumeUUID,
                            Self.text(binding.displayName, 255, empty: "Lightroom folder"), sequence.rawValue,
                        ])
                }
                mapped = binding.sourceRootID
            }
            try db.execute(sql: """
                INSERT INTO lightroom_roots(lr_root_id, import_id, lr_id_local, lr_absolute_path, lr_name, relative_from_catalog, decision, mapped_root_id)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    StoredValues.blob(LightroomImportID()), StoredValues.blob(importID), root.id, LightroomStoredText.prefix(root.absolutePath, maximumScalars: 4096),
                    LightroomStoredText.prefix(root.name, maximumScalars: 1024), root.relativePathFromCatalog.flatMap { Self.optionalText($0, 4096) },
                    decision.rawValue, mapped.map { StoredValues.blob($0) },
                ])
        }

        for planned in plannedKeywords {
            if planned.created { try KeywordRows.insert(db, planned.state, sequence: sequence) }
            try db.execute(
                sql: "INSERT OR IGNORE INTO lightroom_keyword_map(import_id, lr_id_local, keyword_id, created) VALUES(?, ?, ?, ?)",
                arguments: [StoredValues.blob(importID), planned.lr, StoredValues.blob(planned.state.id), planned.created ? 1 : 0]
            )
        }

        let commits = Dictionary(s.collections.map { ($0.lrID, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in created {
            // (A created collection's parent is the placed one: a created or a reused set.)
            guard let commit = commits[entry.lr] else { continue }
            let parent = commit.parentLRID.flatMap { collectionIDs[$0] }
            try db.execute(sql: """
                INSERT INTO collections(collection_id, kind, parent_id, name, name_key, rule, rule_version, rule_hash, created_sequence, deleted_sequence)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
                """, arguments: [
                    StoredValues.blob(commit.collectionID), commit.kind.rawValue, parent.map { StoredValues.blob($0) }, entry.name, CollectionName.key(entry.name),
                    commit.ruleBytes, commit.ruleBytes == nil ? nil : Int64(LibraryRule.formatVersion), commit.ruleBytes.map(CollectionRows.ruleHash),
                    sequence.rawValue,
                ])
            try db.execute(sql: """
                INSERT INTO collection_origins(collection_id, import_id, lr_id_local, source, lr_creation_id, rule_status, lr_rule)
                VALUES(?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    StoredValues.blob(commit.collectionID), StoredValues.blob(importID), commit.lrID, Self.text(commit.source, 64, empty: "Lightroom"),
                    Self.text(commit.creationID, 128, empty: "com.adobe.ag.library.collection"), commit.ruleStatus?.rawValue, commit.lrRule,
                ])
        }
        return importID
    }

    /// Notes of Lightroom keywords whose name meets a keyword of another type or with other export attributes (counts
    /// only, never a name: a person's name is not repeated in the report; the existing keyword is never changed).
    static func keywordMatchNotes(personKeptApart: Int, ordinaryMatchedToPerson: Int, unexportedMatchedToExported: Int) -> [String] {
        var notes: [String] = []
        if personKeptApart > 0 {
            notes.append("\(personKeptApart) Lightroom person keywords have the name of an existing keyword that is not a person keyword; "
                + "each was imported as its own person keyword with a number added, as \"Name (2)\", so Remove person info leaves it out "
                + "of exports; the existing keyword is unchanged")
        }
        if ordinaryMatchedToPerson > 0 {
            notes.append("\(ordinaryMatchedToPerson) Lightroom keywords that are not person keywords were matched to existing person keywords; "
                + "Remove person info leaves them out of exports")
        }
        if unexportedMatchedToExported > 0 {
            notes.append("\(unexportedMatchedToExported) Lightroom keywords set not to export were matched to existing keywords that are exported; "
                + "the existing setting is kept")
        }
        return notes
    }

    /// Builds the start result once the sequence is known.
    struct StartResultBuilder {
        let importID: String
        let jobID: String
        let collections: [CreatedCollection]
        let keywords: [CreatedKeyword]
        let keywordsReused: Int
        let roots: Int
        let reused: ReusedStructure?
        let personKeywords: [Int64]?

        func build(sequence: Int64) -> StartResult {
            StartResult(
                sequence: sequence, importID: importID, jobID: jobID, collections: collections, keywords: keywords, keywordsReused: keywordsReused,
                roots: roots, reused: reused, personKeywords: personKeywords
            )
        }
    }

    // MARK: Keyword matching (batch B1-J)

    /// The live keyword under `parent` with this lookup key, if any.
    static func liveKeyword(_ db: Database, parent: KeywordID?, lookup: String) throws -> Row? {
        try Row.fetchOne(db, sql: """
            SELECT keyword_id, is_person, include_on_export FROM keywords
            WHERE ifnull(parent_id, x'') = ifnull(?, x'') AND lookup = ? AND deleted_sequence IS NULL
            """, arguments: [parent.map { StoredValues.blob($0) }, lookup])
    }

    /// The name of a person keyword kept apart from an ordinary sibling with its name: "Name (n)" with the smallest
    /// n ≥ 2 that no live sibling and no keyword placed earlier in this start (`planned`, by lookup key) has. A name too
    /// long for its suffix is cut at a character boundary, so the result is a valid keyword name.
    static func personKeywordName(_ db: Database, _ name: String, parent: KeywordID?, planned: (String) -> Bool) throws -> String {
        var number = 2
        while true {
            let suffix = " (\(number))"
            let base = LightroomStoredText.prefix(name, maximumScalars: KeywordName.maximumScalars - suffix.unicodeScalars.count)
            if let candidate = KeywordName.normalized(base + suffix) {
                let lookup = KeywordName.lookup(candidate)
                if !planned(lookup), try liveKeyword(db, parent: parent, lookup: lookup) == nil { return candidate }
            }
            number += 1
        }
    }

    // MARK: Re-import of the same catalog (follow-up round 2, item 1)

    /// Live collections earlier imports of this identity created, by Lightroom `id_local` (the most recent import's).
    static func earlierCollections(_ db: Database, identity: String) throws -> [Int64: LightroomReimport.EarlierCollection] {
        var result: [Int64: LightroomReimport.EarlierCollection] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT o.lr_id_local, o.collection_id, c.kind FROM collection_origins o
            JOIN lightroom_imports l ON l.import_id = o.import_id JOIN collections c ON c.collection_id = o.collection_id
            WHERE l.lr_catalog_identity = ? AND c.deleted_sequence IS NULL ORDER BY l.created_sequence DESC
            """, arguments: [identity]) {
            let lr: Int64 = row["lr_id_local"]
            guard result[lr] == nil, let kind = CollectionKind(rawValue: row["kind"]) else { continue }
            result[lr] = LightroomReimport.EarlierCollection(collectionID: try StoredValues.entityID(row["collection_id"], column: "collection_id"), kind: kind)
        }
        return result
    }

    /// Live keywords earlier imports of this identity matched or created, by Lightroom `id_local` (the most recent import's).
    static func earlierKeywords(_ db: Database, identity: String) throws -> [Int64: KeywordID] {
        var result: [Int64: KeywordID] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT m.lr_id_local, m.keyword_id FROM lightroom_keyword_map m
            JOIN lightroom_imports l ON l.import_id = m.import_id JOIN keywords k ON k.keyword_id = m.keyword_id
            WHERE l.lr_catalog_identity = ? AND k.deleted_sequence IS NULL ORDER BY l.created_sequence DESC
            """, arguments: [identity]) {
            let lr: Int64 = row["lr_id_local"]
            guard result[lr] == nil else { continue }
            result[lr] = try StoredValues.entityID(row["keyword_id"], column: "keyword_id")
        }
        return result
    }

    /// Imports of `identity` share their structure (an empty catalog's identity, `lr-empty`, names no catalog).
    static func sharesStructure(_ identity: String) -> Bool { identity != "lr-empty" }

    /// The name keys of a parent's live children (nil: the top level), read once per parent by Start.
    static func liveSiblingKeys(_ db: Database, parent: CollectionID?) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: """
            SELECT name_key FROM collections WHERE ifnull(parent_id, x'') = ifnull(?, x'') AND deleted_sequence IS NULL
            """, arguments: [parent.map { StoredValues.blob($0) }]))
    }

    /// The folder binding an earlier import of this identity made for this Lightroom root: a read-only Add source.
    static func isEarlierBinding(_ db: Database, identity: String, lrRootID: Int64, sourceRoot: SourceRootID) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM lightroom_roots r JOIN lightroom_imports l ON l.import_id = r.import_id
                          JOIN source_roots s ON s.root_id = r.mapped_root_id
                          WHERE l.lr_catalog_identity = ? AND r.lr_id_local = ? AND r.mapped_root_id = ? AND s.role = 'addSource' AND s.read_only = 1)
            """, arguments: [identity, lrRootID, StoredValues.blob(sourceRoot)]) ?? false
    }

    /// The bindings earlier imports of this identity made, one per Lightroom root (the most recent import's).
    static func earlierBindings(_ db: Database, identity: String) throws -> [LightroomRootBinding] {
        var seen = Set<Int64>()
        var result: [LightroomRootBinding] = []
        for row in try Row.fetchAll(db, sql: """
            SELECT r.lr_id_local, s.root_id, s.bookmark, s.volume_uuid, s.display_path FROM lightroom_roots r
            JOIN lightroom_imports l ON l.import_id = r.import_id JOIN source_roots s ON s.root_id = r.mapped_root_id
            WHERE l.lr_catalog_identity = ? AND s.role = 'addSource' AND s.read_only = 1 ORDER BY l.created_sequence DESC, r.lr_id_local
            LIMIT 10000
            """, arguments: [identity]) {
            let lr: Int64 = row["lr_id_local"]
            guard seen.insert(lr).inserted else { continue }
            result.append(LightroomRootBinding(
                lrRootID: lr, sourceRootID: try StoredValues.entityID(row["root_id"], column: "root_id"), bookmark: row["bookmark"],
                volumeUUID: row["volume_uuid"], displayName: row["display_path"]
            ))
        }
        return result
    }

    // MARK: Bounded texts (follow-up round 2, item 2)

    /// A text for a `CHECK(length(x) BETWEEN 1 AND n)` column: bounded in scalars, never empty.
    static func text(_ value: String, _ maximum: Int, empty: String) -> String {
        let bounded = LightroomStoredText.prefix(value, maximumScalars: maximum)
        return bounded.isEmpty ? empty : bounded
    }

    /// A text for a `CHECK(x IS NULL OR length(x) BETWEEN 1 AND n)` column: bounded in scalars, nil when empty.
    static func optionalText(_ value: String, _ maximum: Int) -> String? {
        let bounded = LightroomStoredText.prefix(value, maximumScalars: maximum)
        return bounded.isEmpty ? nil : bounded
    }

    // MARK: Windows

    static func commitWindow(_ db: Database, _ w: LightroomImportWindow, package: CatalogPackagePaths? = nil) throws -> LightroomWindowAcknowledgement {
        let windowIntent = try CanonicalJSON.encode(WindowIntent(window: w))
        if let recorded = try CommandLedger.replay(db, id: w.commandID, kind: LightroomImportKind.window, intent: windowIntent) {
            let result = try CanonicalJSON.decode(WindowResult.self, from: recorded.result)
            return LightroomWindowAcknowledgement(sequence: recorded.sequence, imported: result.imported, skipped: result.skipped, replayed: true)
        }
        let row = try requireRunning(db, importID: w.importID, job: w.jobID, generation: w.generation, commandID: w.commandID)
        let expectedPhase: LightroomImportPhase = w.pass == .masters ? .masters : .copies
        guard row.phase == expectedPhase else {
            throw PhotoError(.invalidInput, commandID: w.commandID, safeDiagnostic: "the Lightroom import is in phase \(row.phase.rawValue), not \(expectedPhase.rawValue)")
        }
        guard w.photos.count + w.skipped.count <= LightroomImportLimits.windowSize else {
            throw PhotoError(.invalidInput, commandID: w.commandID, safeDiagnostic: "a Lightroom import window holds at most \(LightroomImportLimits.windowSize) photos")
        }
        if let last = try Int64.fetchOne(db, sql: "SELECT last_committed_id_local FROM lightroom_imports WHERE import_id = ?",
                                         arguments: [StoredValues.blob(w.importID)]), w.lastIDLocal <= last {
            throw PhotoError(.invalidInput, commandID: w.commandID, safeDiagnostic: "the window does not advance the import (\(w.lastIDLocal) ≤ \(last))")
        }
        var imported = 0
        var lateSkips: [LightroomSkippedPhoto] = []
        for photo in w.photos {
            if try mapped(db, identity: row.identity, globalID: photo.lrGlobalID) != nil {
                lateSkips.append(LightroomSkippedPhoto(lrIDLocal: photo.lrIDLocal, lrGlobalID: photo.lrGlobalID, reason: .alreadyImported))
                continue
            }
            try commitPhoto(db, photo, importID: w.importID, identity: row.identity, package: package)
            imported += 1
        }
        let skipped = w.skipped + lateSkips
        let sequence = try CommandLedger.insert(db, id: w.commandID, kind: LightroomImportKind.window, intent: windowIntent) { sequence in
            try CanonicalJSON.encode(WindowResult(
                sequence: sequence.rawValue, importID: hex(w.importID), pass: w.pass.rawValue, imported: imported, skipped: skipped.count,
                lastIDLocal: w.lastIDLocal
            ))
        }
        for skip in skipped {
            try db.execute(sql: """
                INSERT OR IGNORE INTO lightroom_import_skips(import_id, lr_id_local, lr_image_global_id, reason, command_id) VALUES(?, ?, ?, ?, ?)
                """, arguments: [
                    // An identity the column holds exactly, else none (follow-up round 2, item 2).
                    StoredValues.blob(w.importID), skip.lrIDLocal, skip.lrGlobalID.flatMap { LightroomStoredText.fits($0, maximumScalars: 64) ? $0 : nil },
                    skip.reason.rawValue,
                    StoredValues.blob(w.commandID),
                ])
        }
        try db.execute(sql: "UPDATE lightroom_imports SET last_committed_id_local = ? WHERE import_id = ?",
                       arguments: [w.lastIDLocal, StoredValues.blob(w.importID)])
        return LightroomWindowAcknowledgement(sequence: sequence, imported: imported, skipped: skipped.count, replayed: false)
    }

    /// The window command's intent: its identity and the photos' commands, never their bytes.
    struct WindowIntent: Codable {
        let importID: String
        let jobID: String
        let generation: Int64
        let pass: String
        let lastIDLocal: Int64
        let photoCommands: [String]
        let skipped: [Int64]

        init(window: LightroomImportWindow) {
            importID = window.importID.description
            jobID = window.jobID.description
            generation = window.generation
            pass = window.pass.rawValue
            lastIDLocal = window.lastIDLocal
            photoCommands = window.photos.map { $0.commandID.description }
            skipped = window.skipped.map(\.lrIDLocal)
        }
    }

    /// The photo command's intent: what the commit asks for, by identity and hash. S23c adds the
    /// kept media's artifact hashes and the kept history positions, only when there are any, so an
    /// S23b-era photo intent encodes exactly as before.
    struct PhotoIntent: Codable {
        let importID: String
        let lr: Int64
        let global: String
        let variant: String
        let revision: String
        let recipeHash: String
        let placement: String
        var media: [String]?
        var historySettings: [Int]?
        /// ADR-144 F1 (D4-2): the decoder pin the revision records, or that its decoder could not be resolved (absent
        /// otherwise, so every earlier intent encodes exactly as before).
        var baselinePin: ImportBaselinePin?
        var baselinePinUnresolved: Bool?
    }

    static func mapped(_ db: Database, identity: String, globalID: String) throws -> LightroomMappedVariant? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT m.variant_id, v.asset_id FROM lightroom_import_map m JOIN variants v ON v.variant_id = m.variant_id
            WHERE m.lr_catalog_identity = ? AND m.lr_image_global_id = ?
            """, arguments: [identity, globalID]) else { return nil }
        return LightroomMappedVariant(
            variantID: try StoredValues.entityID(row["variant_id"], column: "variant_id"), assetID: try StoredValues.entityID(row["asset_id"], column: "asset_id")
        )
    }

    /// A label unique among the asset's variants (`variants_label`): the preferred one, else
    /// "<preferred> 2", "<preferred> 3" …; an empty preferred label is "Copy N".
    static func uniqueLabel(_ db: Database, asset: AssetID, preferred: String) throws -> String {
        let taken = try VariantRows.labels(db, asset: asset)
        let base = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            var number = 1
            while taken.contains("Copy \(number)") { number += 1 }
            return "Copy \(number)"
        }
        let trimmed = String(base.prefix(200))
        if !taken.contains(trimmed) { return trimmed }
        var number = 2
        while taken.contains("\(trimmed) \(number)") { number += 1 }
        return "\(trimmed) \(number)"
    }

    static func commitPhoto(
        _ db: Database, _ p: LightroomPhotoCommit, importID: LightroomImportID, identity: String, package: CatalogPackagePaths? = nil
    ) throws {
        // Where the variant goes.
        let assetID: AssetID
        let placement: String
        var label = ""
        var copyOf: VariantID?
        var newAsset: (original: LightroomOriginalCommit, width: Int, height: Int, orientation: Int, captureTime: Int64?, metadata: Data)?
        switch p.placement {
        case .newAsset(let asset, let original, let width, let height, let orientation, let captureTime, let metadata):
            assetID = asset
            placement = "newAsset"
            guard width > 0, height > 0, (1...8).contains(orientation), metadata.count <= AssetMetadataEncoding.maximumByteCount else {
                throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "an imported photo has invalid dimensions, orientation or metadata")
            }
            newAsset = (original, width, height, orientation, captureTime, metadata)
        case .existingAsset(let asset, let preferred, _):
            guard let first = try DatabaseValue.fetchOne(db, sql: """
                SELECT variant_id FROM variants WHERE asset_id = ? ORDER BY created_sequence, variant_id LIMIT 1
                """, arguments: [StoredValues.blob(asset)]) else {
                throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "the existing asset of a Lightroom photo is not in the catalog")
            }
            assetID = asset
            placement = "existingAsset"
            copyOf = try StoredValues.entityID(first, column: "variant_id")
            label = try uniqueLabel(db, asset: asset, preferred: preferred)
        case .virtualCopy(let masterGlobal, let preferred):
            guard let master = try mapped(db, identity: identity, globalID: masterGlobal) else {
                throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "a Lightroom virtual copy's master is not imported")
            }
            assetID = master.assetID
            placement = "virtualCopy"
            copyOf = master.variantID
            label = try uniqueLabel(db, asset: master.assetID, preferred: preferred)
        }

        // The recipe: strictly decoded for its owner, no accepted artifact (retained bytes are not
        // recipe artifacts), its hash equal to SHA-256 of the bytes.
        let recipe = try RevisionWriter.codec.decode(p.recipe, ownerAssetID: assetID, context: .write)
        guard recipe.acceptedArtifacts.isEmpty, ParserSHA256.digest([UInt8](p.recipe)) == p.recipeHash.bytes else {
            throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "an imported recipe has artifacts or a wrong hash")
        }
        for snapshot in p.snapshots {
            let decoded = try RevisionWriter.codec.decode(snapshot.recipe, ownerAssetID: assetID, context: .write)
            guard decoded.acceptedArtifacts.isEmpty, ParserSHA256.digest([UInt8](snapshot.recipe)) == snapshot.recipeHash.bytes else {
                throw PhotoError(.invalidInput, commandID: snapshot.commandID, safeDiagnostic: "an imported snapshot recipe has artifacts or a wrong hash")
            }
        }

        // Keywords and collections of this import.
        var keywords: [KeywordID] = []
        for lr in p.lrKeywordIDs {
            if let value = try DatabaseValue.fetchOne(db, sql: """
                SELECT m.keyword_id FROM lightroom_keyword_map m JOIN keywords k ON k.keyword_id = m.keyword_id
                WHERE m.import_id = ? AND m.lr_id_local = ? AND k.deleted_sequence IS NULL
                """, arguments: [StoredValues.blob(importID), lr]) {
                let id: KeywordID = try StoredValues.entityID(value, column: "keyword_id")
                if !keywords.contains(id) { keywords.append(id) }
            }
        }
        keywords = Array(keywords.prefix(DescriptiveSet.maximumKeywords))
        var members: [(CollectionID, Int64)] = []
        for membership in p.memberships {
            // The live collection this catalog's imports made for the Lightroom collection: this import's own, else the
            // one Start reused from an earlier import of the same catalog (follow-up round 2, item 1), the most recent.
            guard let row = try Row.fetchOne(db, sql: """
                SELECT c.collection_id, c.kind FROM collection_origins o JOIN lightroom_imports l ON l.import_id = o.import_id
                JOIN collections c ON c.collection_id = o.collection_id
                WHERE l.lr_catalog_identity = ? AND o.lr_id_local = ? AND c.deleted_sequence IS NULL AND (o.import_id = ? OR ? = 1)
                ORDER BY o.import_id = ? DESC, l.created_sequence DESC LIMIT 1
                """, arguments: [identity, membership.lrCollectionID, StoredValues.blob(importID), Self.sharesStructure(identity) ? 1 : 0,
                                StoredValues.blob(importID)]),
                (row["kind"] as String) == CollectionKind.manual.rawValue
            else { continue }
            let collection: CollectionID = try StoredValues.entityID(row["collection_id"], column: "collection_id")
            guard !members.contains(where: { $0.0 == collection }) else { continue }
            var position = max(0, membership.position)
            if try CollectionRows.positionTaken(db, collection: collection, position: position) {
                // Someone added photos to the imported collection meanwhile: append after them.
                position = max(try CollectionRows.nextPosition(db, collection: collection), (members.filter { $0.0 == collection }.map(\.1).max() ?? -1) + 1)
            }
            members.append((collection, position))
        }

        var photoIntent = PhotoIntent(
            importID: hex(importID), lr: p.lrIDLocal, global: p.lrGlobalID, variant: hex(p.variantID), revision: hex(p.revisionID),
            recipeHash: p.recipeHash.hex, placement: placement
        )
        if !p.media.isEmpty { photoIntent.media = p.media.map { "\($0.kind.rawValue):\($0.artifact.hash.hex)" } }
        if !p.historySettings.isEmpty { photoIntent.historySettings = p.historySettings.map(\.position) }
        photoIntent.baselinePin = p.baselinePin
        photoIntent.baselinePinUnresolved = p.baselinePinUnresolved ? true : nil
        let intent = try CanonicalJSON.encode(photoIntent)
        let pinnedAny = p.baselinePin != nil || p.snapshots.contains { $0.pin != nil }
        let result = { (sequence: CommandSequence) in
            try CanonicalJSON.encode(PhotoResult(
                sequence: sequence.rawValue, lr: p.lrIDLocal, variant: hex(p.variantID), asset: hex(assetID), revision: hex(p.revisionID), placement: placement,
                label: label, memberships: members.map { Member(collection: hex($0.0), position: $0.1) }, keywords: keywords.count,
                snapshots: p.snapshots.count, history: p.history.count, osRawIdentity: pinnedAny ? p.osRawIdentity : nil
            ))
        }
        let sequence = try CommandLedger.insert(db, id: p.commandID, kind: LightroomImportKind.photo, intent: intent, result: result)

        // Asset and original (masters).
        if let newAsset {
            switch newAsset.original {
            case .offline:
                try db.execute(sql: """
                    INSERT INTO assets(asset_id, source_hash, byte_length, width, height, orientation, capture_time, metadata) VALUES(?, NULL, 0, ?, ?, ?, ?, ?)
                    """, arguments: [StoredValues.blob(assetID), newAsset.width, newAsset.height, newAsset.orientation, newAsset.captureTime, newAsset.metadata])
            case .online(let online):
                try db.execute(sql: """
                    INSERT INTO assets(asset_id, source_hash, byte_length, width, height, orientation, capture_time, metadata) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        StoredValues.blob(assetID), StoredValues.blob(online.sourceHash), online.byteLength, newAsset.width, newAsset.height,
                        newAsset.orientation, newAsset.captureTime, newAsset.metadata,
                    ])
                if try DatabaseValue.fetchOne(db, sql: "SELECT 1 FROM asset_locations WHERE location_key = ?", arguments: [StoredValues.blob(online.locationKey)]) != nil {
                    throw PhotoError(.invalidInput, detail: .alreadyInCatalog, commandID: p.commandID,
                                     safeDiagnostic: "a Lightroom original is already a catalogued location (planned as a new asset)")
                }
                let mappedRoot = try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM lightroom_roots WHERE import_id = ? AND mapped_root_id = ?
                    """, arguments: [StoredValues.blob(importID), StoredValues.blob(online.rootID)]) ?? 0
                guard mappedRoot == 1 else {
                    throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "an online original is not under a root of this import")
                }
                try db.execute(sql: """
                    INSERT INTO asset_locations(location_id, asset_id, root_id, relative_path, location_key, volume_uuid, verified_size, verified_mtime_ns,
                        verified_hash, verified_sequence, availability, is_primary)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'available', 1)
                    """, arguments: [
                        StoredValues.blob(AssetLocationID()), StoredValues.blob(assetID), StoredValues.blob(online.rootID), online.relativePath,
                        StoredValues.blob(online.locationKey), online.volumeUUID, online.byteLength, online.modificationNanoseconds,
                        StoredValues.blob(online.sourceHash), sequence.rawValue,
                    ])
            }
        }

        // Variant, baseline revision (pick/rating/label/descriptive set on it), history event.
        try db.execute(sql: """
            INSERT INTO variants(variant_id, asset_id, head_revision, generation, label, created_sequence, copy_of_variant, copy_of_revision, baseline_revision)
            VALUES(?, ?, ?, 0, ?, ?, ?, NULL, NULL)
            """, arguments: [
                StoredValues.blob(p.variantID), StoredValues.blob(assetID), StoredValues.blob(p.revisionID), label, sequence.rawValue,
                copyOf.map { StoredValues.blob($0) },
            ])
        let descriptive = try DescriptiveSets.store(db, try DescriptiveSet(fields: p.fields, keywords: keywords))
        try insertRevision(
            db, revision: p.revisionID, variant: p.variantID, parent: nil, command: p.commandID, sequence: sequence, graphVersion: recipe.graphVersion,
            recipe: p.recipe, recipeHash: p.recipeHash, pick: p.pick, rating: p.rating, label: p.colorLabel, descriptive: descriptive
        )
        // variants.baseline_revision is an immediate foreign key (v10): it is set once the revision exists, as the S03
        // import does (VirtualCopies.recordMasterOrigin). Batch B1-I: inserting it with the variant failed every window.
        try db.execute(sql: "UPDATE variants SET baseline_revision = ? WHERE variant_id = ?",
                       arguments: [StoredValues.blob(p.revisionID), StoredValues.blob(p.variantID)])
        for keyword in DescriptiveSet.canonicalOrder(keywords) {
            try db.execute(sql: "INSERT OR IGNORE INTO variant_keywords(variant_id, keyword_id) VALUES(?, ?)",
                           arguments: [StoredValues.blob(p.variantID), StoredValues.blob(keyword)])
        }
        try db.execute(sql: """
            INSERT INTO history_events(event_id, variant_id, command_id, sequence, before_revision, after_revision, action, label)
            VALUES(?, ?, ?, ?, NULL, ?, ?, ?)
            """, arguments: [
                StoredValues.blob(p.historyEventID), StoredValues.blob(p.variantID), StoredValues.blob(p.commandID), sequence.rawValue,
                StoredValues.blob(p.revisionID), newAsset != nil ? "import" : "variant.create", LightroomImportLabels.baseline,
            ])

        // The original's offline record (after the asset and the roots exist).
        if let newAsset, case .offline(let lrRoot, let relativePath, let fileName, let md5) = newAsset.original {
            // Follow-up round 2 (item 4): a path is stored exactly, never cut; the application skips a longer one
            // (pathTooLong) before the window, so this refusal is never the first.
            guard LightroomOriginalPath.isStorable(LightroomPhotoFile(rootID: lrRoot, folderID: 0, relativePath: relativePath, fileName: fileName, md5: md5)) else {
                throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "an offline original's path is longer than TruongRoom stores")
            }
            guard let root = try DatabaseValue.fetchOne(db, sql: "SELECT lr_root_id FROM lightroom_roots WHERE import_id = ? AND lr_id_local = ?",
                                                       arguments: [StoredValues.blob(importID), lrRoot]) else {
                throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "an offline original names an unknown Lightroom root")
            }
            try db.execute(sql: """
                INSERT INTO offline_originals(asset_id, lr_root_id, relative_path, file_name, lr_md5, state, relinked_sequence)
                VALUES(?, ?, ?, ?, ?, 'offline', NULL)
                """, arguments: [StoredValues.blob(assetID), root, relativePath, fileName, md5.flatMap { Self.optionalText($0, 64) }])
        }

        for (collection, position) in members {
            try CollectionRows.insertMember(db, collection: collection, variant: p.variantID, position: position, sequence: sequence)
        }
        for step in p.history {
            try db.execute(sql: """
                INSERT INTO lightroom_history(variant_id, position, name, step_date, settings_sha256, command_id) VALUES(?, ?, ?, ?, ?, ?)
                """, arguments: [
                    StoredValues.blob(p.variantID), Int64(step.position), Self.text(step.name, 1024, empty: "Untitled step"),
                    step.stepDate.flatMap { Self.optionalText($0, 64) }, step.settingsSHA256.map { StoredValues.blob($0) }, StoredValues.blob(p.commandID),
                ])
        }
        for retained in p.retained where retained.role != .snapshotSettings {
            try insertRetained(db, retained, command: p.commandID)
        }
        // S23c: the full history's settings texts and the kept Lightroom media (v14).
        if !p.historySettings.isEmpty || !p.media.isEmpty {
            try LightroomKeptMedia.insert(db, photo: p, assetID: assetID, importID: importID, package: package)
        }

        // Snapshots: their own command, revision (a child of the baseline that copies its flag,
        // rating, label and descriptive set: a snapshot pins develop settings, V46/V86) and row.
        for snapshot in p.snapshots {
            var snapshotPhotoIntent = PhotoIntent(
                importID: hex(importID), lr: snapshot.lrSnapshotID, global: p.lrGlobalID, variant: hex(p.variantID), revision: hex(snapshot.revisionID),
                recipeHash: snapshot.recipeHash.hex, placement: "snapshot"
            )
            snapshotPhotoIntent.baselinePin = snapshot.pin
            snapshotPhotoIntent.baselinePinUnresolved = snapshot.pinUnresolved ? true : nil
            let snapshotIntent = try CanonicalJSON.encode(snapshotPhotoIntent)
            let name = try SnapshotTransactions.validName(snapshot.name, commandID: snapshot.commandID)
            let snapshotSequence = try CommandLedger.insert(db, id: snapshot.commandID, kind: LightroomImportKind.snapshot, intent: snapshotIntent) { sequence in
                try CanonicalJSON.encode(SnapshotResult(snapshotID: snapshot.snapshotID, revisionID: snapshot.revisionID, sequence: sequence.rawValue, name: name))
            }
            let decoded = try RevisionWriter.codec.decode(snapshot.recipe, ownerAssetID: assetID, context: .write)
            try insertRevision(
                db, revision: snapshot.revisionID, variant: p.variantID, parent: p.revisionID, command: snapshot.commandID, sequence: snapshotSequence,
                graphVersion: decoded.graphVersion, recipe: snapshot.recipe, recipeHash: snapshot.recipeHash, pick: p.pick, rating: p.rating, label: p.colorLabel,
                descriptive: descriptive
            )
            try db.execute(sql: "INSERT INTO snapshots(snapshot_id, variant_id, revision_id, command_id, sequence, name) VALUES(?, ?, ?, ?, ?, ?)",
                           arguments: [
                               StoredValues.blob(snapshot.snapshotID), StoredValues.blob(p.variantID), StoredValues.blob(snapshot.revisionID),
                               StoredValues.blob(snapshot.commandID), snapshotSequence.rawValue, name,
                           ])
            for retained in p.retained where retained.role == .snapshotSettings && retained.ownerID == snapshot.snapshotID.uuid {
                try insertRetained(db, retained, command: snapshot.commandID)
            }
        }

        // The application stores the report's bounded form (follow-up round 2, item 2); a longer one is refused here.
        guard p.reportJSON.count <= LightroomPhotoReport.maximumStoredBytes else {
            throw PhotoError(.invalidInput, commandID: p.commandID, safeDiagnostic: "a Lightroom photo's report is larger than its stored form")
        }
        let report = try CanonicalJSON.decode(LightroomPhotoReportEnvelope.self, from: p.reportJSON)
        try db.execute(sql: """
            INSERT INTO lightroom_import_map(lr_catalog_identity, lr_image_global_id, import_id, variant_id, command_id, lr_id_local, placement, outcome,
                masks_pending, detail)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                identity, p.lrGlobalID, StoredValues.blob(importID), StoredValues.blob(p.variantID), StoredValues.blob(p.commandID), p.lrIDLocal, placement,
                p.outcome.rawValue, report.masksPendingTotal, p.reportJSON,
            ])
    }

    /// Only the masks total is read back from the report JSON (the rest is opaque to the catalog).
    struct LightroomPhotoReportEnvelope: Decodable {
        let masksPending: [String: Int]
        var masksPendingTotal: Int { masksPending.values.reduce(0) { $0 + max(0, $1) } }
    }

    static func insertRevision(
        _ db: Database, revision: RevisionID, variant: VariantID, parent: RevisionID?, command: CommandID, sequence: CommandSequence,
        graphVersion: UInt32, recipe: Data, recipeHash: SHA256Digest, pick: Pick, rating: Rating, label: ColorLabel, descriptive: SHA256Digest?
    ) throws {
        guard recipe.count >= RecipeEncoder.minimumByteCount, recipe.count <= RecipeEncoder.maximumByteCount else {
            throw PhotoError(.invalidInput, commandID: command, safeDiagnostic: "recipe size out of bounds")
        }
        try db.execute(sql: """
            INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, recipe, recipe_hash,
                pick, rating, color_label, descriptive_hash)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                StoredValues.blob(revision), StoredValues.blob(variant), parent.map { StoredValues.blob($0) }, StoredValues.blob(command), sequence.rawValue,
                Int64(graphVersion), Int64(BaselineRecipe.schemaVersion), recipe, StoredValues.blob(recipeHash), pick.rawValue, rating.stars, label.rawValue,
                descriptive.map { StoredValues.blob($0) },
            ])
    }

    static func insertRetained(_ db: Database, _ retained: LightroomRetainedBytes, command: CommandID) throws {
        try RetainedInterchange.insertLightroomFramed(
            db, owner: retained.ownerID, role: retained.role.rawValue, position: 0, framed: retained.framed, decodedSHA256: retained.decodedSHA256,
            decodedLength: retained.decodedLength, command: command, what: "retained Lightroom bytes"
        )
    }

    // MARK: Stacks

    static func commitStacks(_ db: Database, _ chunk: LightroomStackChunk) throws -> LightroomWindowAcknowledgement {
        let intent = try CanonicalJSON.encode(StacksIntent(
            importID: hex(chunk.importID), generation: chunk.generation, lastStackID: chunk.lastLRStackID,
            stacks: chunk.stacks.map { $0.lrStackID }
        ))
        if let recorded = try CommandLedger.replay(db, id: chunk.commandID, kind: LightroomImportKind.stacks, intent: intent) {
            let result = try CanonicalJSON.decode(StacksResult.self, from: recorded.result)
            return LightroomWindowAcknowledgement(sequence: recorded.sequence, imported: result.stacks.count, skipped: result.dropped.count, replayed: true)
        }
        let row = try requireRunning(db, importID: chunk.importID, job: chunk.jobID, generation: chunk.generation, commandID: chunk.commandID)
        guard row.phase == .stacks else {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the Lightroom import is not in its stacks phase")
        }
        if let last = try Int64.fetchOne(db, sql: "SELECT last_committed_stack_id FROM lightroom_imports WHERE import_id = ?",
                                         arguments: [StoredValues.blob(chunk.importID)]), chunk.lastLRStackID <= last {
            throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "the stack chunk does not advance the import")
        }
        var entries: [StackEntry] = []
        var states: [StackState] = []
        var dropped: [Int64] = []
        for stack in chunk.stacks.prefix(LightroomImportLimits.windowSize) {
            var members: [VariantID] = []
            for global in stack.memberGlobalIDs {
                guard let variant = try mapped(db, identity: row.identity, globalID: global)?.variantID, !members.contains(variant) else { continue }
                // A variant is in at most one folder stack (`UNIQUE(scope_key, variant_id)`).
                if try StackRows.stackOf(db, variant) != nil || states.contains(where: { $0.members.contains(variant) }) { continue }
                members.append(variant)
            }
            members = Array(members.prefix(StackLimits.maximumMembers))
            // Members split by a remap (some online, some offline, or two folders) are not stacked.
            guard members.count >= 2, try Set(members.map { try folderKey(db, $0) }).count == 1 else {
                dropped.append(stack.lrStackID)
                continue
            }
            states.append(StackState(stack: stack.stackID, collapsed: stack.collapsed, members: members))
            entries.append(StackEntry(stack: hex(stack.stackID), lr: stack.lrStackID, members: members.map(hex), collapsed: stack.collapsed))
        }
        dropped += chunk.stacks.dropFirst(LightroomImportLimits.windowSize).map(\.lrStackID)
        let finalEntries = entries
        let finalDropped = dropped
        let sequence = try CommandLedger.insert(db, id: chunk.commandID, kind: LightroomImportKind.stacks, intent: intent) { sequence in
            try CanonicalJSON.encode(StacksResult(
                sequence: sequence.rawValue, importID: hex(chunk.importID), stacks: finalEntries, dropped: finalDropped, lastStackID: chunk.lastLRStackID
            ))
        }
        for state in states {
            guard try StackRows.fetch(db, state.stack) == nil else {
                throw PhotoError(.invalidInput, commandID: chunk.commandID, safeDiagnostic: "a stack ID of the chunk already exists")
            }
            try StackRows.write(db, state, createdSequence: sequence.rawValue)
        }
        try db.execute(sql: "UPDATE lightroom_imports SET last_committed_stack_id = ? WHERE import_id = ?",
                       arguments: [chunk.lastLRStackID, StoredValues.blob(chunk.importID)])
        return LightroomWindowAcknowledgement(sequence: sequence, imported: states.count, skipped: dropped.count, replayed: false)
    }

    struct StacksIntent: Codable {
        let importID: String
        let generation: Int64
        let lastStackID: Int64
        let stacks: [Int64]
    }

    /// The folder of a variant's original: its primary location's folder, or for an offline
    /// original its Lightroom root and folder.
    static func folderKey(_ db: Database, _ variant: VariantID) throws -> String {
        if let online = try StackRows.folder(db, variant) { return "online:" + online }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT o.lr_root_id, o.relative_path FROM variants v JOIN offline_originals o ON o.asset_id = v.asset_id WHERE v.variant_id = ?
            """, arguments: [StoredValues.blob(variant)]) else { return "none:" + variant.description }
        let root: LightroomImportID = try StoredValues.entityID(row["lr_root_id"], column: "lr_root_id")
        let path: String = row["relative_path"]
        return "offline:" + root.description + "/" + FolderPaths.parent(of: path)
    }

    // MARK: Job state

    static func transition(
        _ db: Database, _ command: LightroomImportCommand, kind: String, from allowed: Set<String>, to state: String, bumpGeneration: Bool,
        phase newPhase: LightroomImportPhase? = nil
    ) throws {
        let intent = try CanonicalJSON.encode(StateIntent(importID: hex(command.importID), jobID: hex(command.jobID), generation: command.generation,
                                                           phase: newPhase?.rawValue))
        if try CommandLedger.replay(db, id: command.commandID, kind: kind, intent: intent) != nil { return }
        guard let row = try importRow(db, importID: command.importID), row.jobID == command.jobID else {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "no such Lightroom import")
        }
        guard row.generation == command.generation else {
            throw PhotoError(.staleGeneration, retryability: .permanent, commandID: command.commandID,
                             safeDiagnostic: "Lightroom import generation is \(row.generation), not \(command.generation)")
        }
        guard allowed.contains(row.state) else {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "the Lightroom import is \(row.state)")
        }
        let generation = bumpGeneration ? row.generation + 1 : row.generation
        let phase = newPhase ?? row.phase
        _ = try CommandLedger.insert(db, id: command.commandID, kind: kind, intent: intent) { sequence in
            try CanonicalJSON.encode(StateResult(
                sequence: sequence.rawValue, importID: hex(command.importID), jobID: hex(command.jobID), state: state, generation: generation, phase: phase.rawValue
            ))
        }
        try db.execute(sql: "UPDATE jobs SET state = ?, generation = ? WHERE job_id = ? AND kind = ?",
                       arguments: [state, generation, StoredValues.blob(command.jobID), JobKindName.lightroomImport])
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: command.commandID, safeDiagnostic: "Lightroom import job update changed \(db.changesCount) rows")
        }
        if let newPhase {
            try db.execute(sql: "UPDATE lightroom_imports SET phase = ?, last_committed_id_local = CASE WHEN ? = 'copies' THEN NULL ELSE last_committed_id_local END WHERE import_id = ?",
                           arguments: [newPhase.rawValue, newPhase.rawValue, StoredValues.blob(command.importID)])
        }
        if state == "completed" {
            try db.execute(sql: "UPDATE lightroom_imports SET staged_folder = NULL WHERE import_id = ?", arguments: [StoredValues.blob(command.importID)])
        }
    }

    struct StateIntent: Codable {
        let importID: String
        let jobID: String
        let generation: Int64
        let phase: String?
    }

    /// The pass order: masters → copies → stacks → finished. Only forward, one step at a time.
    static func advancePhase(_ db: Database, _ command: LightroomImportCommand, to phase: LightroomImportPhase) throws {
        guard let row = try importRow(db, importID: command.importID) else {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "no such Lightroom import")
        }
        let order: [LightroomImportPhase] = [.masters, .copies, .stacks, .finished]
        let intent = try CanonicalJSON.encode(StateIntent(importID: hex(command.importID), jobID: hex(command.jobID), generation: command.generation,
                                                           phase: phase.rawValue))
        if try CommandLedger.replay(db, id: command.commandID, kind: LightroomImportKind.phase, intent: intent) != nil { return }
        guard let current = order.firstIndex(of: row.phase), let next = order.firstIndex(of: phase), next == current + 1, phase != .finished else {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "the Lightroom import cannot move from \(row.phase.rawValue) to \(phase.rawValue)")
        }
        try transition(db, command, kind: LightroomImportKind.phase, from: ["running"], to: "running", bumpGeneration: false, phase: phase)
    }

    static func finish(_ db: Database, _ command: LightroomImportCommand) throws {
        guard let row = try importRow(db, importID: command.importID) else {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "no such Lightroom import")
        }
        let intent = try CanonicalJSON.encode(StateIntent(importID: hex(command.importID), jobID: hex(command.jobID), generation: command.generation,
                                                           phase: LightroomImportPhase.finished.rawValue))
        if try CommandLedger.replay(db, id: command.commandID, kind: LightroomImportKind.finish, intent: intent) != nil { return }
        guard row.phase == .stacks else {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "the Lightroom import finishes after its stacks")
        }
        try transition(db, command, kind: LightroomImportKind.finish, from: ["running"], to: "completed", bumpGeneration: false, phase: .finished)
    }

    static func cancel(_ db: Database, _ command: LightroomImportCommand) throws {
        try transition(db, command, kind: LightroomImportKind.cancel, from: ["running", "interrupted"], to: "cancelled", bumpGeneration: true)
    }

    /// Batch B1-I (orchestrator decision 4): Discard of an unfinished import (interrupted or cancelled), one
    /// command. The job ends as `cancelled` and is marked discarded (it never resumes, and a window of an older
    /// generation is refused as for any cancel); the name of its staged copy is forgotten, so nothing keeps the
    /// copy (the coordinator removes it at once; the staging sweep would otherwise). What the committed windows
    /// imported stays: every window is all-or-nothing, so nothing is half-imported, and Remove Imported Photos…
    /// removes it as one Library undo step (ADR-050.4). Nothing here reads or names the Lightroom folder.
    static func discard(_ db: Database, _ command: LightroomImportCommand) throws {
        if try isDiscarded(db, importID: command.importID),
           try DatabaseValue.fetchOne(db, sql: "SELECT 1 FROM commands WHERE command_id = ?", arguments: [StoredValues.blob(command.commandID)]) == nil {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "the Lightroom import was already discarded")
        }
        try transition(db, command, kind: LightroomImportKind.discard, from: ["interrupted", "cancelled"], to: "cancelled", bumpGeneration: true)
        try db.execute(sql: "UPDATE lightroom_imports SET discarded = 1, staged_folder = NULL WHERE import_id = ?",
                       arguments: [StoredValues.blob(command.importID)])
    }

    static func isDiscarded(_ db: Database, importID: LightroomImportID) throws -> Bool {
        (try Int64.fetchOne(db, sql: "SELECT discarded FROM lightroom_imports WHERE import_id = ?", arguments: [StoredValues.blob(importID)]) ?? 0) != 0
    }

    static func resume(_ db: Database, _ command: LightroomImportCommand) throws {
        if try isDiscarded(db, importID: command.importID) {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "the Lightroom import was discarded; it cannot be resumed")
        }
        try transition(db, command, kind: LightroomImportKind.resume, from: ["interrupted", "cancelled"], to: "running", bumpGeneration: true)
    }

    /// At open: every running Lightroom import → interrupted (one command for all of them).
    static func markInterrupted(_ db: Database, commandID: CommandID) throws -> [JobID] {
        let jobs = try DatabaseValue.fetchAll(db, sql: "SELECT job_id FROM jobs WHERE kind = ? AND state = 'running' ORDER BY enqueue_sequence",
                                              arguments: [JobKindName.lightroomImport]).map { value -> JobID in
            try StoredValues.entityID(value, column: "job_id")
        }
        guard !jobs.isEmpty else { return [] }
        let intent = try CanonicalJSON.encode(InterruptIntent(jobs: jobs.map(hex)))
        if try CommandLedger.replay(db, id: commandID, kind: LightroomImportKind.interrupt, intent: intent) != nil { return jobs }
        _ = try CommandLedger.insert(db, id: commandID, kind: LightroomImportKind.interrupt, intent: intent) { sequence in
            try CanonicalJSON.encode(InterruptResult(sequence: sequence.rawValue, jobs: jobs.map(hex)))
        }
        for job in jobs {
            try db.execute(sql: "UPDATE jobs SET state = 'interrupted', generation = generation + 1 WHERE job_id = ? AND kind = ?",
                           arguments: [StoredValues.blob(job), JobKindName.lightroomImport])
        }
        return jobs
    }

    struct InterruptIntent: Codable { let jobs: [String] }
    struct InterruptResult: Codable { let sequence: Int64; let jobs: [String] }

    /// The staged copy's folder name (nil: removed; resume stages again).
    static func setStagedFolder(_ db: Database, importID: LightroomImportID, folderName: String?) throws {
        if let folderName {
            guard folderName.utf8.count <= 64, !folderName.contains("/"), !folderName.hasPrefix(".") else {
                throw PhotoError(.invalidInput, safeDiagnostic: "invalid staged folder name")
            }
        }
        try db.execute(sql: "UPDATE lightroom_imports SET staged_folder = ? WHERE import_id = ?", arguments: [folderName, StoredValues.blob(importID)])
    }
}

