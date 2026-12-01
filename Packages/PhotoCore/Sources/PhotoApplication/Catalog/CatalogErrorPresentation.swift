import Foundation
import PhotoDomain

/// Actionable alert content for a failed catalog operation (document 26: "UI maps codes
/// to actionable text"; document 33 error states).
public struct CatalogAlertContent: Sendable, Hashable {
    public enum Action: String, Sendable, Hashable {
        case openReadOnly
        case tryAgain
        case chooseAnotherLocation
        case cancel
        case ok
        case removeFromRecents
        /// S05b: makes a verified backup, then updates the catalog's format (ADR-043 item 5).
        case backUpAndUpdate
        /// S05b: after a failed update, restores the pre-migration backup to a new package.
        case restoreBackup

        public var title: String {
            switch self {
            case .openReadOnly: "Open Read-Only"
            case .tryAgain: "Try Again"
            case .chooseAnotherLocation: "Choose Another Location…"
            case .cancel: "Cancel"
            case .ok: "OK"
            case .removeFromRecents: "Remove from Open Recent"
            case .backUpAndUpdate: "Back Up and Update…"
            case .restoreBackup: "Restore Backup to a New Location…"
            }
        }
    }

    public let title: String
    public let message: String
    /// The first action is the default button.
    public let actions: [Action]
    /// Shown in the alert so a report can quote it; contains no path.
    public let reference: String
}

/// What the user was doing when the error happened.
public enum CatalogAttempt: Sendable, Hashable {
    case create
    case openWritable
    case openReadOnly
    /// Opening an entry of File ▸ Open Recent.
    case openRecent
}

/// Maps every ``PhotoErrorCode`` (and the catalog subcodes) to alert text and actions.
public enum CatalogErrorPresentation {
    /// Returns nil for `cancelled`: cancellation is a terminal intent, not an error dialog
    /// (document 26, item 6).
    public static func alert(for error: PhotoError, catalogName: String, attempt: CatalogAttempt) -> CatalogAlertContent? {
        let name = "“\(catalogName)”"
        // The diagnostic is path-free by construction (PhotoError sanitizes it), so it can be
        // shown for support: it names the failing step and errno/SQLite code.
        let reference = "Error: \(error.code.rawValue)\(error.detail.map { " (\(detailName($0)))" } ?? "") · operation \(error.operationID)"
            + "\nDetails: \(error.safeDiagnostic)"
        let readOnlyOffer: [CatalogAlertContent.Action] = attempt == .openWritable || attempt == .openRecent
            ? [.openReadOnly, .cancel] : [.ok]
        func make(_ title: String, _ message: String, _ actions: [CatalogAlertContent.Action]) -> CatalogAlertContent {
            CatalogAlertContent(title: title, message: message, actions: actions, reference: reference)
        }

        switch (error.code, error.detail) {
        case (.cancelled, _):
            return nil

        case (.resourceUnavailable, .catalogInUse?):
            return make(
                "\(name) is already open in another TruongRoom process.",
                "Only one process can change a catalog at a time. You can open it read-only here to browse it; "
                    + "to make changes, quit the other process and open the catalog again.",
                readOnlyOffer
            )
        case (.resourceUnavailable, _):
            return make(
                "\(name) is busy.",
                "Another task is using the catalog. Try again in a moment.",
                [.tryAgain, .cancel]
            )

        case (.unsupportedOperation, .unsupportedLocation(let kind)?):
            return make(
                attempt == .create ? "TruongRoom can’t create a catalog here." : "TruongRoom can’t open \(name) for editing here.",
                locationExplanation(kind)
                    + " Nothing was created or changed. TruongRoom cannot detect every sync app, so also avoid folders that other sync tools watch.",
                attempt == .create ? [.chooseAnotherLocation, .cancel] : [.ok]
            )
        case (.unsupportedOperation, .migrationRequiresBackup?):
            // S05b (ADR-043 item 5): the update first makes a verified backup. The full prompt
            // with the format numbers is ``MigrationPromptText``; this is its fallback.
            return make(
                "\(name) was made by an earlier version of TruongRoom.",
                "Updating it to the current format first makes a verified backup. The update can’t be undone except by "
                    + "restoring that backup. The catalog was not changed. You can also open it read-only.",
                attempt == .openWritable || attempt == .openRecent ? [.backUpAndUpdate, .openReadOnly, .cancel] : [.ok]
            )
        case (.unsupportedOperation, .backupDestinationRefused(let refusal)?):
            return make(
                "TruongRoom can’t back up to this folder.",
                "Choose another folder: " + BackupFailureText.refusalText(refusal) + ". Nothing was written.",
                [.chooseAnotherLocation, .cancel]
            )
        case (.unsupportedOperation, _):
            return make("This action isn’t supported.", "The catalog was not changed.", [.ok])

        case (.unsupportedFormat, .newerCatalog(let readOnlyAvailable)?):
            return make(
                "\(name) was created by a newer version of TruongRoom.",
                readOnlyAvailable
                    ? "This version can only open it read-only. To make changes, use the newer version. The catalog was not changed."
                    : "This version cannot open it. Use the newer version. The catalog was not changed.",
                readOnlyAvailable ? readOnlyOffer : [.ok]
            )
        case (.unsupportedFormat, .incompleteCatalog?):
            return make(
                "\(name) is incomplete.",
                "It was never fully created, for example because creation was interrupted. TruongRoom did not change it.",
                [.ok]
            )
        case (.unsupportedFormat, _):
            return make(
                "\(name) is not a TruongRoom catalog.",
                "Choose a package with the .trcat extension that TruongRoom created. Nothing was changed.",
                [.ok]
            )

        case (.integrityFailure, _):
            return make(
                "\(name) appears to be damaged.",
                "TruongRoom stopped without changing it. Keep the package as it is and restore the catalog from a backup.",
                [.ok]
            )

        case (.invalidInput, .targetExists?):
            return make(
                "An item named \(name) already exists there.",
                "TruongRoom never replaces an existing item. Choose a different name or folder.",
                [.chooseAnotherLocation, .cancel]
            )
        case (.invalidInput, _):
            return make("The request was not valid.", "Nothing was changed.", [.ok])

        case (.sourceUnavailable, _):
            return make(
                "\(name) can’t be found.",
                "It may have been moved, renamed or be on a volume that is not connected. Locate it with File ▸ Open Catalog…."
                    + (attempt == .openRecent ? " You can remove it from Open Recent; nothing on disk is deleted." : ""),
                attempt == .openRecent ? [.removeFromRecents, .cancel] : [.ok]
            )

        case (.permissionDenied, .readOnlyCatalog?):
            return make(
                "\(name) is open read-only.",
                "Changes are disabled. Open the catalog again once no other process is using it.",
                [.ok]
            )
        case (.permissionDenied, _):
            return make(
                "TruongRoom doesn’t have permission to use \(name).",
                "Check the permissions of the catalog and its folder in Finder (File ▸ Get Info), then choose it again.",
                attempt == .create ? [.chooseAnotherLocation, .cancel] : [.ok]
            )

        case (.diskFull, _):
            return make(
                "There isn’t enough disk space for \(name).",
                "Free up space on the volume, then try again. Nothing was reported as saved.",
                attempt == .create ? [.chooseAnotherLocation, .cancel] : [.tryAgain, .cancel]
            )

        case (.ioFailure, _):
            return make(
                "A disk error occurred while using \(name).",
                "Check that the volume is connected and healthy, then try again.",
                [.tryAgain, .cancel]
            )

        case (.databaseFailure, .durabilitySettingsUnavailable?):
            return make(
                "\(name) can’t be opened safely.",
                "TruongRoom could not turn on the settings it needs to save every change durably, so it refused to open the catalog for editing. The catalog was not changed.",
                [.ok]
            )
        case (.databaseFailure, _):
            return make(
                "A database error occurred in \(name).",
                "The catalog was not changed by the failed step.",
                [.ok]
            )

        case (.staleGeneration, _):
            return make("\(name) changed while this action ran.", "Try the action again.", [.tryAgain, .cancel])
        case (.missingProfile, _):
            return make("A required profile is missing.", "Install or locate the profile, then try again.", [.ok])
        case (.missingModel, _):
            return make("A required model is not installed.", "Install the model pack, then try again.", [.ok])
        }
    }

    static func locationExplanation(_ kind: LocationKind) -> String {
        switch kind {
        case .network:
            "The location is on a network volume. Catalogs must be on this Mac’s internal disk so every change can be saved safely."
        case .cloudSynced:
            "The folder is synced by iCloud Drive or a cloud storage provider. Syncing can copy a catalog while it is being written and damage it. Choose a folder that is not synced, such as one in Pictures."
        case .externalVolume:
            "The location is on an external, removable or disk-image volume. These are not qualified for catalogs yet; choose a folder on this Mac’s internal disk."
        case .unqualifiedFilesystem:
            "The volume does not use APFS. Catalogs are qualified only on APFS volumes."
        case .readOnlyVolume:
            "The volume is read-only."
        }
    }

    static func detailName(_ detail: PhotoErrorDetail) -> String {
        switch detail {
        case .catalogInUse: "catalogInUse"
        case .readOnlyCatalog: "readOnlyCatalog"
        case .unsupportedLocation(let kind): "unsupportedLocation.\(kind.rawValue)"
        case .newerCatalog: "newerCatalog"
        case .migrationRequiresBackup: "migrationRequiresBackup"
        case .incompleteCatalog: "incompleteCatalog"
        case .notACatalog: "notACatalog"
        case .catalogIDMismatch: "catalogIDMismatch"
        case .targetExists: "targetExists"
        case .durabilitySettingsUnavailable: "durabilitySettingsUnavailable"
        case .staleBookmark: "staleBookmark"
        case .changedDuringImport: "changedDuringImport"
        case .transferVerificationFailed: "transferVerificationFailed"
        case .duplicateContent: "duplicateContent"
        case .alreadyInCatalog: "alreadyInCatalog"
        case .backupDestinationRefused(let refusal): "backupDestinationRefused.\(refusal.rawValue)"
        case .operationRefused(let operation): "operationRefused.\(operation)"
        case .lightroomSource(let refusal): "lightroomSource.\(LightroomImportText.referenceName(refusal))"
        case .memoryAdmission: "memoryAdmission"
        }
    }
}
