import Foundation
import GRDB
import PhotoDomain

/// Maps GRDB/SQLite failures to the typed codes of document 26.
///
/// Diagnostics carry result codes only. SQLite and GRDB messages are not copied because
/// some embed file paths or SQL text.
enum SQLiteErrorMapping {
    /// `constraintCode`: what a constraint violation means for the caller. Generic writes treat
    /// it as `invalidInput`; S05 edit transactions as `integrityFailure` (brief section 2.3:
    /// their inputs were validated before the transaction, so a violated constraint or
    /// trigger is a consistency failure).
    static func map(_ error: any Error, operation: String, constraintCode: PhotoErrorCode = .invalidInput) -> PhotoError {
        if let photoError = error as? PhotoError { return photoError }
        if error is CancellationError {
            return PhotoError(.cancelled, safeDiagnostic: "\(operation) cancelled before commit")
        }
        guard let databaseError = error as? DatabaseError else {
            return PhotoError(.databaseFailure, safeDiagnostic: "\(operation) failed: \(type(of: error))")
        }
        let primary = databaseError.resultCode
        let extended = databaseError.extendedResultCode
        let diagnostic = "\(operation) failed: SQLite \(primary.rawValue) (extended \(extended.rawValue))"
        switch primary {
        case .SQLITE_BUSY, .SQLITE_LOCKED:
            return PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: diagnostic)
        case .SQLITE_CONSTRAINT:
            return PhotoError(constraintCode, safeDiagnostic: diagnostic)
        case .SQLITE_MISMATCH, .SQLITE_RANGE, .SQLITE_TOOBIG:
            return PhotoError(.invalidInput, safeDiagnostic: diagnostic)
        case .SQLITE_FULL:
            return PhotoError(.diskFull, safeDiagnostic: diagnostic)
        case .SQLITE_IOERR:
            // A failed flush means the data may not be durable: never a blind retry.
            let flushFailure = extended == .SQLITE_IOERR_FSYNC || extended == .SQLITE_IOERR_DIR_FSYNC
            return PhotoError(.ioFailure, retryability: flushFailure ? .permanent : .transient, safeDiagnostic: diagnostic)
        case .SQLITE_READONLY:
            return PhotoError(.permissionDenied, safeDiagnostic: diagnostic)
        case .SQLITE_PERM, .SQLITE_AUTH:
            return PhotoError(.permissionDenied, safeDiagnostic: diagnostic)
        case .SQLITE_CANTOPEN:
            return PhotoError(.sourceUnavailable, safeDiagnostic: diagnostic)
        case .SQLITE_NOTADB, .SQLITE_CORRUPT:
            return PhotoError(.integrityFailure, safeDiagnostic: diagnostic)
        case .SQLITE_INTERRUPT, .SQLITE_ABORT:
            // Only a cancellation we requested is `cancelled`; otherwise it is a failure.
            return Task.isCancelled
                ? PhotoError(.cancelled, safeDiagnostic: diagnostic)
                : PhotoError(.databaseFailure, safeDiagnostic: diagnostic)
        case .SQLITE_NOMEM:
            return PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: diagnostic)
        default:
            return PhotoError(.databaseFailure, safeDiagnostic: diagnostic)
        }
    }
}

/// Runs a synchronous database step and maps every error.
func mappingDatabaseErrors<T>(_ operation: String, _ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch {
        throw SQLiteErrorMapping.map(error, operation: operation)
    }
}

/// Runs an asynchronous database step and maps every error.
func mappingDatabaseErrorsAsync<T>(
    _ operation: String, constraintCode: PhotoErrorCode = .invalidInput, _ body: () async throws -> T
) async throws -> T {
    do {
        return try await body()
    } catch {
        throw SQLiteErrorMapping.map(error, operation: operation, constraintCode: constraintCode)
    }
}
