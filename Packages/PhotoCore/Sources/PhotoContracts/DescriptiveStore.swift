import Foundation
import PhotoDomain

// Descriptive metadata, keywords and metadata templates on the catalog's durable command path
// (S19c; S19 brief sections 2.4 and 4; ADR-041, ADR-048). Everything that changes a photo is an
// S05a batch (`batches`, `batch_items`, the Library undo list): one chunk of ≤500 targets is one
// command and one writer transaction, and each changed photo gets a new revision that copies
// its base's recipe bytes, flag, rating and label and names a new descriptive set. A keyword
// definition change is a batch too (`definition_ops` holds what it changed), so Library ⌘Z
// covers it from the same list.

/// Where descriptive bytes are decoded.
public enum DescriptiveDecodeContext: Sendable, Hashable {
    /// Stored bytes: a rejection is `integrityFailure`, or `unsupportedOperation` for bytes a
    /// newer build wrote.
    case read
    /// Bytes about to be stored: every rejection is `invalidInput`, and nothing is written.
    case write
}

/// Canonical bytes of the descriptive formats (implemented by PhotoCatalog over PhotoParsers'
/// strict decoders, like ``RecipeCodec``). Every `encode` passes its bytes through the strict
/// decoder and requires the same value back (the write-time self-consistency gate).
public protocol DescriptiveCodec: Sendable {
    func encode(_ set: DescriptiveSet) throws(PhotoError) -> Data
    func decodeSet(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> DescriptiveSet
    func encode(_ patch: DescriptivePatch) throws(PhotoError) -> Data
    func decodePatch(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> DescriptivePatch
    func encode(_ body: MetadataTemplateBody) throws(PhotoError) -> Data
    func decodeTemplateBody(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> MetadataTemplateBody
    func encode(_ changes: [KeywordChange]) throws(PhotoError) -> Data
    func decodeKeywordChanges(_ bytes: Data, context: DescriptiveDecodeContext) throws(PhotoError) -> [KeywordChange]
    func digest(_ bytes: Data) -> SHA256Digest
    /// `batches.value` of a patch: its canonical text when that fits the column (≤4096
    /// characters), else `{"sha256":"<hex of the canonical bytes>","v":1}`; the whole patch is
    /// always in each chunk's command intent.
    func batchValue(for patch: DescriptivePatch) throws(PhotoError) -> String
}

/// `commands.kind` values written by S19c (the verifier lists the same set).
public enum DescriptiveCommandKind {
    /// One chunk of a descriptive batch.
    public static let set = DescriptiveBatchKind.set
    /// A keyword definition command (one transaction), or one chunk of a keyword delete.
    public static let keywordCreate = DescriptiveBatchKind.keywordCreate
    public static let keywordRename = DescriptiveBatchKind.keywordRename
    public static let keywordMove = DescriptiveBatchKind.keywordMove
    public static let keywordEdit = DescriptiveBatchKind.keywordEdit
    public static let keywordDelete = DescriptiveBatchKind.keywordDelete
    public static let templateSave = "template.save"
    public static let templateDelete = "template.delete"

    public static let all: Set<String> = DescriptiveBatchKind.all.union([templateSave, templateDelete])
}

/// What a batch did to a keyword definition (`definition_ops.status`).
public enum DefinitionStatus: String, Sendable, Hashable, CaseIterable, Codable {
    /// The command's changes were made.
    case applied
    /// Library ⌘Z put every keyword back as it was before the command.
    case reverted
    /// Library ⇧⌘Z made the command's changes again.
    case reapplied
    /// Already in the requested state: nothing changed.
    case skipped
    /// A keyword changed since (renamed, moved, deleted, or its name is taken again): kept and reported.
    case conflict
}

/// The definition change one command makes: every keyword it creates or changes, parents before
/// children, with the state before (nil: created) and after.
public struct KeywordDefinition: Sendable, Hashable {
    /// The keyword the command names (a delete's subtree root).
    public let subjectID: KeywordID
    public let changes: [KeywordChange]

    public init(subjectID: KeywordID, changes: [KeywordChange]) {
        self.subjectID = subjectID
        self.changes = changes
    }
}

/// One chunk of a descriptive batch: `descriptive.set` (field values and keyword assignments on
/// the frozen targets) or `keyword.delete` (the keyword's removal from every head that carries
/// it). `intent` is the exact sorted-key JSON it was first submitted with.
public struct DescriptiveSetChunk: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let header: BatchHeader
    public let patch: DescriptivePatch
    public let chunkIndex: Int
    /// The history event label of each changed photo: "Caption (batch of 20)".
    public let eventLabel: String
    public let targets: [MetadataSetTarget]
    /// Keywords the Keywording field creates with this change. Chunk 0 only: they exist before
    /// any photo names them, in the same transaction.
    public let createKeywords: [KeywordDraft]
    /// `keyword.delete`, the last chunk only: the tombstones. Photos lose the keyword first, so
    /// a crash mid-batch leaves a live keyword on fewer photos, never a tombstone still assigned
    /// by a half-finished delete.
    public let definition: KeywordDefinition?

    public init(
        commandID: CommandID, intent: Data, header: BatchHeader, patch: DescriptivePatch, chunkIndex: Int, eventLabel: String,
        targets: [MetadataSetTarget], createKeywords: [KeywordDraft] = [], definition: KeywordDefinition? = nil
    ) {
        self.commandID = commandID
        self.intent = intent
        self.header = header
        self.patch = patch
        self.chunkIndex = chunkIndex
        self.eventLabel = eventLabel
        self.targets = targets
        self.createKeywords = createKeywords
        self.definition = definition
    }
}

/// A keyword definition command without photo targets: create, rename, move, edit, or the
/// delete of a keyword no head carries. One command, one transaction, one batch row whose
/// `target_count` is 1 (the keyword) with no items.
public struct KeywordDefinitionChunk: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let header: BatchHeader
    public let definition: KeywordDefinition

    public init(commandID: CommandID, intent: Data, header: BatchHeader, definition: KeywordDefinition) {
        self.commandID = commandID
        self.intent = intent
        self.header = header
        self.definition = definition
    }
}

/// One chunk of an S19c batch as the committer runs it.
public enum LibraryBatchChunk: Sendable, Hashable {
    case descriptive(DescriptiveSetChunk)
    case definition(KeywordDefinitionChunk)

    public var commandID: CommandID {
        switch self {
        case .descriptive(let chunk): chunk.commandID
        case .definition(let chunk): chunk.commandID
        }
    }

    public var header: BatchHeader {
        switch self {
        case .descriptive(let chunk): chunk.header
        case .definition(let chunk): chunk.header
        }
    }
}

/// A variant's persisted head with its descriptive set (batch planning).
public struct DescriptiveHead: Sendable, Hashable {
    public let variantID: VariantID
    public let head: RevisionID
    public let generation: VariantGeneration
    public let metadata: PhotoMetadata
    public let set: DescriptiveSet
    /// The head's `descriptive_hash` (nil: the empty set).
    public let descriptiveHash: SHA256Digest?

    public init(variantID: VariantID, head: RevisionID, generation: VariantGeneration, metadata: PhotoMetadata, set: DescriptiveSet,
                descriptiveHash: SHA256Digest?) {
        self.variantID = variantID
        self.head = head
        self.generation = generation
        self.metadata = metadata
        self.set = set
        self.descriptiveHash = descriptiveHash
    }
}

/// What the Metadata and Keywording panels show for a selection, computed from the Saved heads.
public struct DescriptiveSelectionSummary: Sendable, Hashable {
    public enum FieldState: Sendable, Hashable {
        /// Every selected photo shows this value (from the catalog, the file, or nothing).
        case same(DescriptiveValue)
        /// The selected photos show different values ("‹mixed›").
        case mixed
    }

    /// Selected photos found in the catalog.
    public let photoCount: Int
    public let fields: [DescriptiveField: FieldState]
    /// How many selected photos carry each live keyword directly.
    public let keywordCounts: [KeywordID: Int]

    public init(photoCount: Int, fields: [DescriptiveField: FieldState], keywordCounts: [KeywordID: Int]) {
        self.photoCount = photoCount
        self.fields = fields
        self.keywordCounts = keywordCounts
    }

    public static let empty = DescriptiveSelectionSummary(photoCount: 0, fields: [:], keywordCounts: [:])

    public func state(_ field: DescriptiveField) -> FieldState {
        fields[field] ?? .same(DescriptiveValue(text: "", source: .unset))
    }

    /// Keywords every selected photo carries, and those only some carry.
    public func keywords(onAll all: Bool) -> [KeywordID] {
        keywordCounts.filter { all ? $0.value == photoCount : $0.value < photoCount }.map(\.key)
    }
}

/// `template.save`: creates a template (`expectedVersion == nil`) or replaces the name and body of
/// version `expectedVersion` (else `staleGeneration`, nothing written).
public struct TemplateSaveCommand: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let templateID: MetadataTemplateID
    public let name: String
    public let body: MetadataTemplateBody
    public let expectedVersion: Int?

    public init(commandID: CommandID, intent: Data, templateID: MetadataTemplateID, name: String, body: MetadataTemplateBody, expectedVersion: Int?) {
        self.commandID = commandID
        self.intent = intent
        self.templateID = templateID
        self.name = name
        self.body = body
        self.expectedVersion = expectedVersion
    }
}

/// `template.delete`: a tombstone (the row stays; its name becomes free).
public struct TemplateDeleteCommand: Sendable, Hashable {
    public let commandID: CommandID
    public let intent: Data
    public let templateID: MetadataTemplateID
    public let expectedVersion: Int

    public init(commandID: CommandID, intent: Data, templateID: MetadataTemplateID, expectedVersion: Int) {
        self.commandID = commandID
        self.intent = intent
        self.templateID = templateID
        self.expectedVersion = expectedVersion
    }
}

/// The JSON recorded in `commands.result` of a template command, and its acknowledgement.
public struct TemplateCommandResult: Sendable, Hashable, Codable {
    public let templateID: MetadataTemplateID
    public let version: Int
    public let sequence: Int64

    public init(templateID: MetadataTemplateID, version: Int, sequence: Int64) {
        self.templateID = templateID
        self.version = version
        self.sequence = sequence
    }
}

public struct TemplateAcknowledgement: Sendable, Hashable {
    public let commandID: CommandID
    public let sequence: CommandSequence
    public let result: TemplateCommandResult
    public let replayed: Bool

    public init(commandID: CommandID, sequence: CommandSequence, result: TemplateCommandResult, replayed: Bool) {
        self.commandID = commandID
        self.sequence = sequence
        self.result = result
        self.replayed = replayed
    }
}

/// Descriptive metadata on the catalog's durable API (PhotoCatalog implements it on a catalog
/// whose schema has the S19c tables). Each commit runs in exactly one writer transaction and
/// returns only after COMMIT; replay and errors follow ``EditStore`` and ``BatchStore``.
public protocol DescriptiveStore: AnyObject, Sendable {
    var descriptiveCodec: any DescriptiveCodec { get }

    func commitDescriptiveChunk(_ chunk: DescriptiveSetChunk) async throws -> BatchChunkAcknowledgement
    func commitKeywordDefinition(_ chunk: KeywordDefinitionChunk) async throws -> BatchChunkAcknowledgement

    /// Persisted heads with their descriptive sets (any count; read in bounded slices). Unknown
    /// IDs are omitted.
    func descriptiveHeads(for variants: [VariantID]) async throws -> [DescriptiveHead]
    /// The panel summary of a selection (any count; read in bounded slices, off the main actor).
    func descriptiveSummary(for variants: [VariantID]) async throws -> DescriptiveSelectionSummary
    /// Every live keyword with its photo counts from the Saved heads.
    func keywordList() async throws -> [KeywordListEntry]
    /// Live keywords whose lookup key starts with the key of `prefix`, by lookup key (autocomplete).
    func keywordSuggestions(prefix: String, limit: Int) async throws -> [Keyword]
    /// Variants whose Saved head carries any of these keywords, in a stable order.
    func variantsCarrying(_ keywords: [KeywordID]) async throws -> [VariantID]

    /// Live templates by name.
    func metadataTemplates() async throws -> [MetadataTemplate]
    func saveTemplate(_ command: TemplateSaveCommand) async throws -> TemplateAcknowledgement
    func deleteTemplate(_ command: TemplateDeleteCommand) async throws -> TemplateAcknowledgement
}

/// How a new revision gets its descriptive set (`revisions.descriptive_hash`).
public enum DescriptiveAssignment: Sendable, Hashable {
    /// Every path except a descriptive command: the base revision's set (verifier V86).
    case copyBase
    /// A descriptive command: this set (nil = the empty set).
    case set(SHA256Digest?)
}
