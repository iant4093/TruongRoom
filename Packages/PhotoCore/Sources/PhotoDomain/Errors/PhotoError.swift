import Foundation

/// The closed list of typed error codes (document 26, "Values, versions and errors", item 5).
///
/// Do not add codes here without a recorded decision. Finer distinctions that the UI needs
/// (for example "already open in another process") are ``PhotoErrorDetail`` subcodes
/// (orchestrator decision C-6, 2026-09-28).
public enum PhotoErrorCode: String, CaseIterable, Sendable, Hashable, Codable {
    case sourceUnavailable
    case permissionDenied
    case unsupportedFormat
    case unsupportedOperation
    case missingProfile
    case missingModel
    case invalidInput
    case integrityFailure
    case staleGeneration
    case cancelled
    case diskFull
    case ioFailure
    case databaseFailure
    case resourceUnavailable

    /// Retryability used when the thrower does not state one.
    public var defaultRetryability: Retryability {
        switch self {
        case .staleGeneration, .ioFailure, .resourceUnavailable: .transient
        case .sourceUnavailable, .permissionDenied, .missingProfile, .missingModel, .diskFull: .afterUserAction
        case .unsupportedFormat, .unsupportedOperation, .invalidInput, .integrityFailure, .cancelled,
             .databaseFailure: .permanent
        }
    }
}

/// Whether retrying the same operation can succeed.
public enum Retryability: String, Sendable, Hashable, Codable {
    /// The same request may succeed if simply retried (a lock or resource was busy).
    case transient
    /// The same request can succeed after the user changes something (reconnects a
    /// volume, grants access, frees space).
    case afterUserAction
    /// Retrying the same request cannot succeed.
    case permanent
}

/// Kinds of catalog location that are refused for writable catalogs (document 26:
/// "initially local APFS only"; network/cloud refused; external volumes need separate
/// qualification).
public enum LocationKind: String, CaseIterable, Sendable, Hashable, Codable {
    /// Not a local volume (SMB/AFP/NFS/WebDAV).
    case network
    /// iCloud Drive, Desktop & Documents in iCloud, or a File Provider sync folder.
    case cloudSynced
    /// A local but external, removable or ejectable volume (includes mounted disk images).
    case externalVolume
    /// A local internal volume whose file system is not APFS.
    case unqualifiedFilesystem
    /// A read-only volume: only read-only catalog access is possible.
    case readOnlyVolume
}

/// Subcodes that refine the 14 codes without extending the closed list (C-6).
public enum PhotoErrorDetail: Sendable, Hashable, Codable {
    /// `resourceUnavailable`: another process holds the catalog writer lock.
    case catalogInUse
    /// `permissionDenied`: a mutating command was sent to a read-only catalog session.
    case readOnlyCatalog
    /// `unsupportedOperation`: a writable catalog was requested at a refused location.
    case unsupportedLocation(LocationKind)
    /// `unsupportedFormat`: the catalog needs a newer TruongRoom. `readOnlyAvailable` is true
    /// when its declared minimum reader version allows read-only access.
    case newerCatalog(readOnlyAvailable: Bool)
    /// `unsupportedOperation`: the catalog needs a schema migration, which requires a
    /// verified backup first (documents 05/25/30; orchestrator decision C-8).
    case migrationRequiresBackup
    /// `unsupportedFormat`: the package or database was never completely created.
    case incompleteCatalog
    /// `unsupportedFormat`: the file is a database or folder that is not a TruongRoom catalog.
    case notACatalog
    /// `integrityFailure`: the manifest's catalog ID differs from the database's.
    case catalogIDMismatch
    /// `invalidInput`: a new catalog was requested where something already exists.
    case targetExists
    /// `databaseFailure`: the required durability settings are not in effect on every
    /// connection, so writes are refused (document 26).
    case durabilitySettingsUnavailable
    /// `sourceUnavailable`: a bookmark resolved as stale and could not be refreshed.
    case staleBookmark
    /// `sourceUnavailable`: an import source's size or modification time differs from what
    /// discovery recorded (S03 brief section 2.1).
    case changedDuringImport
    /// `integrityFailure`: a Copy import's independent re-read of the written file did not
    /// hash to the source's SHA-256.
    case transferVerificationFailed
    /// `invalidInput`: a file with identical bytes is already in the catalog (import skipped
    /// it as a suspected duplicate; ADR-037).
    case duplicateContent
    /// `invalidInput`: this exact original location is already in the catalog.
    case alreadyInCatalog
    /// `unsupportedOperation`: a backup destination folder is refused (S05b, ADR-043 item 3).
    case backupDestinationRefused(BackupDestinationRefusal)
    /// `unsupportedOperation`: a recipe operation the file's decoder cannot apply (S08 review):
    /// `operation` is the operation's `id` in recipe bytes (`whiteBalance`, `noiseReduction`).
    /// The photo is refused, never rendered without the operation; the status text names it.
    case operationRefused(operation: String)
    /// A chosen Lightroom catalog is not read (S23a): Lightroom has it open, it was not closed
    /// cleanly, it is not a catalog, or its version is not supported. The code is
    /// `resourceUnavailable` (lock, journal, changed while copying), `unsupportedFormat` (not a
    /// database, not a catalog, version), `permissionDenied` (folder access) or
    /// `integrityFailure` (damaged).
    case lightroomSource(LightroomSourceRefusal)
    /// `resourceUnavailable`: an active decode did not fit TruongRoom's own memory budget for
    /// editing after eviction and the bounded wait (ADR-091 items 2 and 4). `footprintBytes` is
    /// this process's physical footprint at refusal, `estimateBytes` the decode's own estimate and
    /// `budgetBytes` the budget it had to fit (3 GiB). Other processes' memory is never counted.
    case memoryAdmission(footprintBytes: Int, estimateBytes: Int, budgetBytes: Int)
}

/// A typed failure carrying its operation identity and retryability (document 26).
///
/// `safeDiagnostic` is for logs and evidence. It never contains file paths, pixel data,
/// EXIF location or preset payloads (document 34); every initializer passes it through
/// ``PhotoError/sanitizedDiagnostic(_:)`` as a safety net, but callers must still build
/// diagnostics from codes and numbers, never from paths.
public struct PhotoError: Error, Sendable, Hashable, CustomStringConvertible {
    public let code: PhotoErrorCode
    public let detail: PhotoErrorDetail?
    public let retryability: Retryability
    public let operationID: OperationID
    public let commandID: CommandID?
    public let safeDiagnostic: String

    public init(
        _ code: PhotoErrorCode,
        detail: PhotoErrorDetail? = nil,
        retryability: Retryability? = nil,
        operationID: OperationID = OperationID(),
        commandID: CommandID? = nil,
        safeDiagnostic: String
    ) {
        self.code = code
        self.detail = detail
        self.retryability = retryability ?? code.defaultRetryability
        self.operationID = operationID
        self.commandID = commandID
        self.safeDiagnostic = Self.sanitizedDiagnostic(safeDiagnostic)
    }

    /// The same error attributed to another operation (for example when a use case
    /// rethrows a lower-level error under its own operation ID).
    public func attributed(to operationID: OperationID, commandID: CommandID? = nil) -> PhotoError {
        PhotoError(
            code, detail: detail, retryability: retryability, operationID: operationID,
            commandID: commandID ?? self.commandID, safeDiagnostic: safeDiagnostic
        )
    }

    /// ADR-091: the memory admission facts of a decode refused for TruongRoom's own memory
    /// budget (``PhotoErrorDetail/memoryAdmission(footprintBytes:estimateBytes:budgetBytes:)``).
    public var memoryAdmission: (footprintBytes: Int, estimateBytes: Int, budgetBytes: Int)? {
        if case let .memoryAdmission(footprint, estimate, budget)? = detail { return (footprint, estimate, budget) }
        return nil
    }

    /// The recipe operation a decoder refused (``PhotoErrorDetail/operationRefused(operation:)``).
    public var refusedOperation: String? {
        if case .operationRefused(let operation)? = detail { return operation }
        return nil
    }

    public var description: String {
        var text = "\(code.rawValue)"
        if let detail { text += "(\(detail))" }
        text += " [\(retryability.rawValue)] op=\(operationID)"
        if let commandID { text += " cmd=\(commandID)" }
        return text + ": " + safeDiagnostic
    }

    /// Replaces anything that looks like a file path or a quoted file name.
    ///
    /// Whitespace-separated tokens containing `/` or starting with `~` become `<path>`, and
    /// text inside typographic or straight double quotes becomes `<name>`. This is a
    /// safety net; it cannot recognize a bare file name, so callers never pass names.
    public static func sanitizedDiagnostic(_ text: String) -> String {
        var output = ""
        var quoteClose: Character?
        for character in text {
            if let close = quoteClose {
                if character == close {
                    output += "<name>"
                    output.append(character)
                    quoteClose = nil
                }
                continue
            }
            output.append(character)
            if character == "\u{201C}" { quoteClose = "\u{201D}" }
            if character == "\"" { quoteClose = "\"" }
        }
        if quoteClose != nil { output += "<name>" }
        return output
            .split(separator: " ", omittingEmptySubsequences: false)
            .map { token in
                token.contains("/") || token.hasPrefix("~") || token.lowercased().hasPrefix("file:")
                    ? "<path>" : String(token)
            }
            .joined(separator: " ")
    }
}
