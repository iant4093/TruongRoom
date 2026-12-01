import Foundation
import PhotoDomain

/// Human-readable text for import report rows (review N8: the report showed raw codes).
public enum ImportOutcomeText {
    public static func state(_ state: ImportItemState) -> String {
        switch state {
        case .pending: "Pending"
        case .imported: "Imported"
        case .alreadyImported: "Already in catalog"
        case .duplicate: "Duplicate (skipped)"
        case .unsupported: "Unsupported"
        case .unavailable: "Unavailable"
        case .transferError: "Transfer error"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        }
    }

    /// The reason for one row, from its stored detail and code (never a path). An imported row's detail
    /// is its transfer ("referenced", "cloned"…), so its note code speaks for it.
    public static func reason(code: String?, detail: String?) -> String? {
        if let code, let note = ImportNoteCode(rawValue: code), let text = codes[note.rawValue] { return text }
        if let detail, let text = companionReason(detail) { return text }
        if let detail, let text = details[detail] { return text }
        if let code, let text = codes[code] { return text }
        return detail ?? code
    }

    /// S19d-1: `rawCompanion:<kind>:<RAW file name>` → "JPEG companion of IMG_0042.CR3: not imported
    /// separately yet" (the RAW is the photo; attaching companions is the rest of S19d).
    static func companionReason(_ detail: String) -> String? {
        let prefix = UnsupportedReason.rawCompanion.rawValue + ":"
        guard detail.hasPrefix(prefix) else { return nil }
        let parts = detail.dropFirst(prefix.count).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty else { return details[UnsupportedReason.rawCompanion.rawValue] }
        let kind = parts[0] == "image" ? "Companion" : "\(parts[0]) companion"
        return "\(kind) of \(parts[1]): not imported separately yet"
    }

    static let details: [String: String] = [
        UnsupportedReason.renderedFormat.rawValue: "This image format isn't supported (JPEG, HEIC/HEIF, TIFF, PNG and camera RAW are)",
        UnsupportedReason.rawCompanion.rawValue: "Companion of a RAW file: not imported separately yet",
        UnsupportedReason.formatAVIF.rawValue: "AVIF isn't supported as a source format",
        UnsupportedReason.formatJPEGXL.rawValue: "JPEG XL isn't supported as a source format",
        UnsupportedReason.formatWebP.rawValue: "WebP isn't supported as a source format",
        UnsupportedReason.formatGIF.rawValue: "GIF isn't supported as a source format",
        UnsupportedReason.formatBMP.rawValue: "BMP isn't supported as a source format",
        UnsupportedReason.formatPSD.rawValue: "PSD isn't supported as a source format",
        UnsupportedReason.sidecar.rawValue: "Sidecar file (not read yet)",
        UnsupportedReason.notAPhoto.rawValue: "Not a photo",
        UnsupportedReason.symbolicLink.rawValue: "Symbolic link (never followed)",
        UnsupportedReason.package.rawValue: "Package (not a photo)",
        UnsupportedReason.unreadable.rawValue: "The file cannot be read as an image",
        UnsupportedReason.notRaw.rawValue: "Not a camera RAW file", // written by builds before S19d-1
        UnsupportedReason.invalidDimensions.rawValue: "The file declares no valid image size",
        "duplicateContent": "Identical to a photo already in the catalog",
        "alreadyInCatalog": "This original is already in the catalog",
        "changedDuringImport": "The file changed while it was being imported",
        "transferVerificationFailed": "The copy did not match the original when re-read",
        "unexpectedFileAtReservation": "Another file already has the planned name",
        "targetExists": "A file with that name appeared at the destination",
        "noFreeDestinationName": "Every name planned for this file is already taken at the destination",
        "companionNameTaken": "The name beside its RAW is already taken at the destination",
        "unsafeRelativePath": "Unsafe file name",
        "staleBookmark": "The folder moved or can no longer be reached",
        // S19d import options.
        ImportOutcomeDetail.attachedSidecar: "Attached to its RAW (companion file)",
        ImportOutcomeDetail.copiedAlongside: "Copied alongside, verified; not a photo, so not in the catalog",
        ImportOutcomeDetail.copiedAlongsideEarlier: "Already copied alongside by an earlier import",
        ImportOutcomeDetail.rawNotImported: "Its RAW was not imported; retried together with it",
        ImportOutcomeDetail.companionOfSkippedRaw: "Its RAW was skipped (already in the catalog or a duplicate)",
        ImportOutcomeDetail.exportedByTruongRoom: "Exported by TruongRoom: never imported as a new photo",
        ImportOutcomeDetail.belongsToRemovedPhoto: "Belongs to a photo that was removed from the catalog; not imported",
        "renameEmptyName": "The file name template gives an empty name for this photo",
        "renameRefused": "The file name template could not name this photo",
        "secondCopyFolderUnavailable": "The second copy's folder could not be reached",
        "noFreeName": "No free name for the second copy",
    ]

    static let codes: [String: String] = [
        PhotoErrorCode.cancelled.rawValue: "Cancelled",
        PhotoErrorCode.diskFull.rawValue: "Not enough space at the destination",
        PhotoErrorCode.sourceUnavailable.rawValue: "The file could not be found",
        PhotoErrorCode.permissionDenied.rawValue: "No permission to read the file",
        PhotoErrorCode.ioFailure.rawValue: "A disk error occurred",
        PhotoErrorCode.integrityFailure.rawValue: "An integrity check failed",
        PhotoErrorCode.databaseFailure.rawValue: "The catalog could not record this file",
        PhotoErrorCode.invalidInput.rawValue: "The file could not be imported",
        PhotoErrorCode.unsupportedFormat.rawValue: "Unsupported file",
        // ADR-098 item 8: imported, with a note.
        ImportNoteCode.unsupportedRAW.rawValue: unsupportedRAWNote,
    ]

    /// S19d: the row's import-option note (`options_note`, `;`-separated), or nil.
    public static func note(_ note: String?) -> String? {
        guard let note, !note.isEmpty else { return nil }
        let parts = note.split(separator: ";").map { part -> String in
            let text = String(part)
            if text == ImportOutcomeDetail.ambiguousPair { return "Two RAW files share this name: imported as its own photo" }
            if text == ImportOutcomeDetail.rawUnsupported { return "Its RAW is not supported: imported as its own photo" }
            if text.hasPrefix(ImportOutcomeDetail.presetSkippedPrefix) {
                let reason = text.dropFirst(ImportOutcomeDetail.presetSkippedPrefix.count)
                switch reason {
                case "decoderUnresolved": return "Preset not applied: the RAW could not be inspected"
                case "unchanged": return "Preset not applied: the photo already has its settings"
                case "presetChanged": return "Preset not applied: the preset changed since the import started"
                case "presetUnavailable": return "Preset not applied: the preset is no longer available"
                default: return "Preset not applied (\(reason))"
                }
            }
            if text.hasPrefix(ImportOutcomeDetail.templateKeywordsDroppedPrefix) {
                return "\(text.dropFirst(ImportOutcomeDetail.templateKeywordsDroppedPrefix.count)) template keywords were deleted and not applied"
            }
            return text
        }
        return parts.joined(separator: "; ")
    }

    /// S19d: the second copy's state for the report.
    public static func secondCopy(_ state: ImportSecondCopyState?) -> String? {
        switch state {
        case .verified: "Second copy verified"
        case .failed: "Second copy failed"
        case .pending: "Second copy not finished"
        case .cancelled: "Second copy cancelled"
        case nil: nil
        }
    }

    /// Why an imported photo is an Unsupported RAW (ADR-098 results item 8).
    public static let unsupportedRAWNote =
        "Catalogued as Unsupported RAW: Apple's RAW decoder on this Mac can't read this file (it reports no image size), so it is shown but can't be edited"

    /// The state text of a report row: "Imported" for an imported photo, "Imported (Unsupported RAW)" for one
    /// with that note (ADR-098 item 8).
    public static func state(_ state: ImportItemState, code: String?) -> String {
        if state == .imported, code == ImportNoteCode.unsupportedRAW.rawValue { return "Imported (Unsupported RAW)" }
        return Self.state(state)
    }

    /// "Showing the first 2,000 of 2,345 files not imported." when the list is truncated.
    public static func truncationNote(shown: Int, total: Int) -> String? {
        guard total > shown else { return nil }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        let shownText = formatter.string(from: NSNumber(value: shown)) ?? "\(shown)"
        let totalText = formatter.string(from: NSNumber(value: total)) ?? "\(total)"
        return "Showing the first \(shownText) of \(totalText) files not imported."
    }
}
