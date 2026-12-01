import Foundation
import GRDB
import PhotoContracts
import PhotoDomain

/// Metadata template commands (S19c; S19 brief sections 2.4 and 4). A template is a catalog
/// definition, not photo state: `template.save` and `template.delete` are plain durable commands
/// (the command ledger with idempotent replay, one writer transaction each). They are not on
/// the Library undo list; applying a template is an ordinary descriptive batch and is.
///
/// - **save**: `expectedVersion == nil` creates version 1 (the ID must be new); otherwise the
///   live row must be at exactly that version (else `staleGeneration`) and becomes version + 1.
///   The name is unique among live templates by its lookup key (else `invalidInput` with
///   `targetExists`); every keyword of the body must be a live keyword.
/// - **delete**: a tombstone at the command's sequence; the row and its last body stay.
enum TemplateTransactions {
    static func save(_ db: Database, _ command: TemplateSaveCommand) throws -> TemplateAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: command.commandID, kind: DescriptiveCommandKind.templateSave, intent: command.intent) {
            return try acknowledgement(recorded, commandID: command.commandID)
        }
        guard try DescriptiveSchema.isPresent(db) else {
            throw PhotoError(
                .unsupportedOperation, detail: .migrationRequiresBackup, commandID: command.commandID,
                safeDiagnostic: "metadata templates need a newer catalog schema"
            )
        }
        guard KeywordName.isValid(command.name) else {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "template name is not in its stored form")
        }
        try KeywordRows.requireLive(db, command.body.keywords, commandID: command.commandID)
        let body = try DescriptiveSets.codec.encode(command.body)
        let hash = DescriptiveSets.codec.digest(body)
        let key = MetadataTemplate.nameKey(command.name)
        let stored = try Row.fetchOne(
            db, sql: "SELECT version, deleted_sequence FROM metadata_templates WHERE template_id = ?", arguments: [StoredValues.blob(command.templateID)]
        )
        let version: Int
        if let expected = command.expectedVersion {
            guard let stored, (stored["deleted_sequence"] as DatabaseValue).isNull else {
                throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "no such metadata template")
            }
            guard try StoredValues.integer(stored["version"], column: "version") == Int64(expected) else {
                throw PhotoError(.staleGeneration, retryability: .permanent, commandID: command.commandID, safeDiagnostic: "the template changed since it was read")
            }
            version = expected + 1
        } else {
            guard stored == nil else {
                throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "a template with this ID already exists")
            }
            version = 1
        }
        let taken = try Int.fetchOne(
            db, sql: "SELECT count(*) FROM metadata_templates WHERE name_key = ? AND deleted_sequence IS NULL AND template_id <> ?",
            arguments: [key, StoredValues.blob(command.templateID)]
        ) ?? 0
        guard taken == 0 else {
            throw PhotoError(.invalidInput, detail: .targetExists, commandID: command.commandID, safeDiagnostic: "a template with this name already exists")
        }
        let sequence = try CommandLedger.insert(db, id: command.commandID, kind: DescriptiveCommandKind.templateSave, intent: command.intent) { sequence in
            try CanonicalJSON.encode(TemplateCommandResult(templateID: command.templateID, version: version, sequence: sequence.rawValue))
        }
        if command.expectedVersion == nil {
            try db.execute(
                sql: """
                    INSERT INTO metadata_templates(template_id, name, name_key, version, body, body_hash, updated_sequence, deleted_sequence)
                    VALUES(?, ?, ?, ?, ?, ?, ?, NULL)
                    """,
                arguments: [StoredValues.blob(command.templateID), command.name, key, Int64(version), body, StoredValues.blob(hash), sequence.rawValue]
            )
        } else {
            try db.execute(
                sql: """
                    UPDATE metadata_templates SET name = ?, name_key = ?, version = ?, body = ?, body_hash = ?, updated_sequence = ?
                    WHERE template_id = ? AND deleted_sequence IS NULL
                    """,
                arguments: [command.name, key, Int64(version), body, StoredValues.blob(hash), sequence.rawValue, StoredValues.blob(command.templateID)]
            )
            guard db.changesCount == 1 else {
                throw PhotoError(.integrityFailure, commandID: command.commandID, safeDiagnostic: "template update changed \(db.changesCount) rows")
            }
        }
        return TemplateAcknowledgement(
            commandID: command.commandID, sequence: sequence,
            result: TemplateCommandResult(templateID: command.templateID, version: version, sequence: sequence.rawValue), replayed: false
        )
    }

    static func delete(_ db: Database, _ command: TemplateDeleteCommand) throws -> TemplateAcknowledgement {
        if let recorded = try CommandLedger.replay(db, id: command.commandID, kind: DescriptiveCommandKind.templateDelete, intent: command.intent) {
            return try acknowledgement(recorded, commandID: command.commandID)
        }
        guard try DescriptiveSchema.isPresent(db) else {
            throw PhotoError(
                .unsupportedOperation, detail: .migrationRequiresBackup, commandID: command.commandID,
                safeDiagnostic: "metadata templates need a newer catalog schema"
            )
        }
        guard let stored = try Row.fetchOne(
            db, sql: "SELECT version, deleted_sequence FROM metadata_templates WHERE template_id = ?", arguments: [StoredValues.blob(command.templateID)]
        ), (stored["deleted_sequence"] as DatabaseValue).isNull else {
            throw PhotoError(.invalidInput, commandID: command.commandID, safeDiagnostic: "no such metadata template")
        }
        guard try StoredValues.integer(stored["version"], column: "version") == Int64(command.expectedVersion) else {
            throw PhotoError(.staleGeneration, retryability: .permanent, commandID: command.commandID, safeDiagnostic: "the template changed since it was read")
        }
        let sequence = try CommandLedger.insert(db, id: command.commandID, kind: DescriptiveCommandKind.templateDelete, intent: command.intent) { sequence in
            try CanonicalJSON.encode(TemplateCommandResult(templateID: command.templateID, version: command.expectedVersion, sequence: sequence.rawValue))
        }
        try db.execute(
            sql: "UPDATE metadata_templates SET deleted_sequence = ? WHERE template_id = ? AND deleted_sequence IS NULL",
            arguments: [sequence.rawValue, StoredValues.blob(command.templateID)]
        )
        guard db.changesCount == 1 else {
            throw PhotoError(.integrityFailure, commandID: command.commandID, safeDiagnostic: "template delete changed \(db.changesCount) rows")
        }
        return TemplateAcknowledgement(
            commandID: command.commandID, sequence: sequence,
            result: TemplateCommandResult(templateID: command.templateID, version: command.expectedVersion, sequence: sequence.rawValue),
            replayed: false
        )
    }

    static func acknowledgement(_ recorded: CommandLedger.Recorded, commandID: CommandID) throws -> TemplateAcknowledgement {
        let result = try CanonicalJSON.decode(TemplateCommandResult.self, from: recorded.result)
        guard result.sequence == recorded.sequence.rawValue else {
            throw PhotoError(.integrityFailure, commandID: commandID, safeDiagnostic: "recorded template result differs from the command row")
        }
        return TemplateAcknowledgement(commandID: commandID, sequence: recorded.sequence, result: result, replayed: true)
    }

    /// Live templates by name key, then name.
    static func list(_ db: Database) throws -> [MetadataTemplate] {
        try Row.fetchAll(
            db, sql: "SELECT template_id, name, version, body, body_hash FROM metadata_templates WHERE deleted_sequence IS NULL ORDER BY name_key, name, template_id"
        ).map { row in
            let body: Data = row["body"]
            let hash = try StoredValues.digest(row["body_hash"], column: "body_hash")
            guard DescriptiveSets.codec.digest(body) == hash else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a metadata template's bytes do not match its hash")
            }
            return MetadataTemplate(
                id: try StoredValues.entityID(row["template_id"], column: "template_id"), name: row["name"],
                version: Int(try StoredValues.integer(row["version"], column: "version")),
                body: try DescriptiveSets.codec.decodeTemplateBody(body, context: .read), bodyHash: hash
            )
        }
    }
}
