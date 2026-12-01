import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// S19c: descriptive metadata, keywords and metadata templates on catalogs whose schema has
/// migration v10. Each commit is one writer transaction with the S05 error mapping; barrier B2
/// pauses after a chunk's rows are written and before COMMIT (UI-test launches only), exactly as
/// for S05a's batches, so the same crash points cover both.
extension GRDBCatalogStore: DescriptiveStore {
    /// The S19c tables exist (migration v10 or later).
    var hasDescriptiveTables: Bool { summary.schemaVersion.rawValue >= V9DescriptiveSchema.version }

    public var descriptiveStore: (any DescriptiveStore)? {
        hasDescriptiveTables ? self : nil
    }

    public var descriptiveCodec: any DescriptiveCodec { DescriptiveSets.codec }

    public func commitDescriptiveChunk(_ chunk: DescriptiveSetChunk) async throws -> BatchChunkAcknowledgement {
        try await editWrite("commit \(chunk.header.kind)", barrier: .b2) { db in
            try DescriptiveTransactions.commitSet(db, chunk)
        }
    }

    public func commitKeywordDefinition(_ chunk: KeywordDefinitionChunk) async throws -> BatchChunkAcknowledgement {
        try await editWrite("commit \(chunk.header.kind)", barrier: .b2) { db in
            try KeywordDefinitionTransactions.commit(db, chunk)
        }
    }

    public func descriptiveHeads(for variants: [VariantID]) async throws -> [DescriptiveHead] {
        try requireDescriptiveTables()
        guard !variants.isEmpty else { return [] }
        return try await read("read descriptive heads") { db in try DescriptiveQueries.heads(db, variants: variants) }
    }

    public func descriptiveSummary(for variants: [VariantID]) async throws -> DescriptiveSelectionSummary {
        guard hasDescriptiveTables, !variants.isEmpty else { return .empty }
        return try await read("read descriptive summary") { db in try DescriptiveQueries.summary(db, variants: variants) }
    }

    public func keywordList() async throws -> [KeywordListEntry] {
        guard hasDescriptiveTables else { return [] }
        return try await read("read the keyword list") { db in try DescriptiveQueries.keywordList(db) }
    }

    public func keywordSuggestions(prefix: String, limit: Int) async throws -> [Keyword] {
        guard hasDescriptiveTables else { return [] }
        return try await read("read keyword suggestions") { db in try DescriptiveQueries.suggestions(db, prefix: prefix, limit: limit) }
    }

    public func variantsCarrying(_ keywords: [KeywordID]) async throws -> [VariantID] {
        guard hasDescriptiveTables, !keywords.isEmpty else { return [] }
        return try await read("read keyword photos") { db in try DescriptiveQueries.variantsCarrying(db, keywords: keywords) }
    }

    public func metadataTemplates() async throws -> [MetadataTemplate] {
        guard hasDescriptiveTables else { return [] }
        return try await read("read metadata templates") { db in try TemplateTransactions.list(db) }
    }

    public func saveTemplate(_ command: TemplateSaveCommand) async throws -> TemplateAcknowledgement {
        try await editWrite("commit \(DescriptiveCommandKind.templateSave)") { db in
            try TemplateTransactions.save(db, command)
        }
    }

    public func deleteTemplate(_ command: TemplateDeleteCommand) async throws -> TemplateAcknowledgement {
        try await editWrite("commit \(DescriptiveCommandKind.templateDelete)") { db in
            try TemplateTransactions.delete(db, command)
        }
    }

    private func requireDescriptiveTables() throws {
        guard hasDescriptiveTables else {
            throw PhotoError(
                .unsupportedOperation, detail: .migrationRequiresBackup,
                safeDiagnostic: "descriptive metadata needs catalog schema \(V9DescriptiveSchema.version)"
            )
        }
    }
}
