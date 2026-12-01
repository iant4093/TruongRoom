import Foundation
import PhotoDomain

/// `jobs.kind` values. From migration v6 the column is an open, bounded token (orchestrator note
/// for S06 phase 2, 2026-10-02): later slices add kinds (preview building, folder sync, backup,
/// denoise, selector inference, mask regeneration, Auto Tone batches) without a table rebuild, so
/// the DDL bounds only the text (`typeof`, 1…64 characters) and PhotoCatalog validates every kind
/// it writes with ``validate(_:)``. Queries always filter by their own kind, so a kind written by a
/// newer build is ignored, never misread.
enum JobKindName {
    static let `import` = "import"
    static let export = "export"
    /// S07 (migration v7): background preview-build intents (`preview_build_jobs`).
    static let previewBuild = "previewBuild"

    /// Longest kind accepted (the DDL's `length(kind) BETWEEN 1 AND 64`).
    static let maximumLength = 64

    /// The bounded text rule: 1…64 ASCII characters, starting with a lowercase letter, then
    /// letters, digits or `.` (for example `export`, `previewBuild`, `denoise.batch`).
    static func isValid(_ kind: String) -> Bool {
        let bytes = Array(kind.utf8)
        guard (1...maximumLength).contains(bytes.count), let first = bytes.first, (0x61...0x7A).contains(first) else {
            return false
        }
        return bytes.allSatisfy { byte in
            (0x61...0x7A).contains(byte) || (0x41...0x5A).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x2E
        }
    }

    static func validate(_ kind: String) throws {
        guard isValid(kind) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "job kind is not a 1…64 character token")
        }
    }
}
