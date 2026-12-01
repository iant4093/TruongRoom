import Foundation

/// Synchronize Folder (WF-20; S19 brief 5.1; ADR-048 item 3), the pure part: how one file on disk
/// and one catalogued file compare. The scan walks the folder and the catalog in bounded windows
/// (PhotoApplication `FolderSyncCoordinator`); these functions decide each entry, so they can be
/// tested without a file system.
///
/// - A file on disk whose relative path no catalogued location or sidecar names (by the NFC +
///   case-folded key) is **new**: a photo (RAW or rendered), a companion/XMP candidate, a
///   non-photo file or a symbolic link (never followed).
/// - A catalogued file not on disk is **missing**.
/// - A catalogued file whose size or modification time differs from what import verified is
///   **changed**; it is never re-hashed silently and its edits are never touched.
/// - A catalogued file marked missing or changed that is back with the verified size and time is
///   **available** again.
/// Only `availability` changes (V91): no revision, recipe, rating, keyword or membership.
public enum FolderSyncDiff {
    /// One catalogued file under the synchronized folder.
    public struct CatalogEntry: Sendable, Hashable {
        public enum Reference: Sendable, Hashable {
            case location(AssetLocationID)
            case sidecar(SidecarID)
        }

        public let reference: Reference
        public let assetID: AssetID
        /// The asset's master variant (the item of the `folder.syncMark` op).
        public let variantID: VariantID
        public let relativePath: String
        public let verifiedSize: Int64
        public let verifiedModificationNanoseconds: Int64?
        public let availability: LocationAvailability

        public init(
            reference: Reference, assetID: AssetID, variantID: VariantID, relativePath: String, verifiedSize: Int64,
            verifiedModificationNanoseconds: Int64?, availability: LocationAvailability
        ) {
            self.reference = reference
            self.assetID = assetID
            self.variantID = variantID
            self.relativePath = relativePath
            self.verifiedSize = verifiedSize
            self.verifiedModificationNanoseconds = verifiedModificationNanoseconds
            self.availability = availability
        }

        public var isSidecar: Bool {
            if case .sidecar = reference { return true }
            return false
        }
    }

    /// What the disk shows for one catalogued file.
    public enum DiskState: Sendable, Hashable {
        case absent
        /// A regular file with this size and modification time.
        case file(size: Int64, modificationNanoseconds: Int64?)
        /// Something that is not a regular file (a folder, a link): never followed or read.
        case other
        /// Review B1 (ADR-115) minor 19: the file could not be read (permission refused, an I/O
        /// error, a link loop, a name too long…). Nothing is decided: it is neither missing nor
        /// changed, keeps its availability and is listed as unreadable.
        case unreadable
    }

    /// What a failed read of a catalogued file says about it (review B1 minor 19). Only "no such
    /// file" (ENOENT/ENOTDIR: `sourceUnavailable` without a detail) is absent, and "not a regular
    /// file" is `other`; every other failure is `unreadable`, never missing. A volume that goes
    /// away mid-scan also answers "no such file": the scan re-checks the root before its plan is
    /// shown and again before it is applied, so such a plan is refused, never applied.
    public static func diskState(readError error: PhotoError) -> DiskState {
        switch error.code {
        case .unsupportedFormat:
            return .other
        case .sourceUnavailable where error.detail == nil:
            return .absent
        default:
            return .unreadable
        }
    }

    /// The availability a catalogued file has on disk now, whatever is stored, or nil when the disk
    /// could not answer (`unreadable`). Review B1 major 3: a file already marked missing is still
    /// missing now (Remove missing photos needs it) although it needs no new mark.
    /// `offline` (a volume that is not mounted) is never decided here: the scan of an unmounted
    /// root does not run.
    public static func currentAvailability(for entry: CatalogEntry, disk: DiskState) -> LocationAvailability? {
        switch disk {
        case .absent, .other:
            return .missing
        case .unreadable:
            return nil
        case .file(let size, let time):
            let sameTime = entry.verifiedModificationNanoseconds == nil || time == entry.verifiedModificationNanoseconds
            return size == entry.verifiedSize && sameTime ? .available : .changed
        }
    }

    /// The availability a catalogued file should be marked with now (a mark to write), or nil when
    /// it keeps its current one.
    public static func availability(for entry: CatalogEntry, disk: DiskState) -> LocationAvailability? {
        guard let target = currentAvailability(for: entry, disk: disk) else { return nil }
        return target == entry.availability ? nil : target
    }

    /// The class of a file on disk that the catalog does not name.
    public enum NewFileClass: String, Sendable, Hashable, CaseIterable {
        case photo
        case companion
        case nonPhoto
        case symbolicLink
    }

    public static func newFileClass(_ file: DiscoveredFileClassInput) -> NewFileClass {
        switch file.fileClass {
        case .symlink: return .symbolicLink
        case .other: return .nonPhoto
        case .raw: return .photo
        case .rendered, .sidecar:
            if ImportPairing.companionKind(fileName: (file.relativePath as NSString).lastPathComponent, fileClass: file.fileClass) != nil,
               file.hasCataloguedRawSibling {
                return .companion
            }
            return file.fileClass == .sidecar ? .nonPhoto : .photo
        }
    }

    /// The inputs of ``newFileClass(_:)``.
    public struct DiscoveredFileClassInput: Sendable, Hashable {
        public let relativePath: String
        public let fileClass: ImportFileClass
        /// A RAW with the same folder and stem is catalogued, or is new in the same scan.
        public let hasCataloguedRawSibling: Bool

        public init(relativePath: String, fileClass: ImportFileClass, hasCataloguedRawSibling: Bool) {
            self.relativePath = relativePath
            self.fileClass = fileClass
            self.hasCataloguedRawSibling = hasCataloguedRawSibling
        }
    }

    /// The comparison key of a relative path (the destination-key rule of import).
    public static func key(_ relativePath: String) -> String {
        ImportPaths.destinationKey(relativePath)
    }

    /// The root-relative path of a file found below `folder` (`""`: the root itself).
    public static func rootRelative(_ relativePath: String, inFolder folder: String) -> String {
        folder.isEmpty ? relativePath : "\(folder)/\(relativePath)"
    }
}

/// One `asset_sidecars` row (S19d, migration v11).
public enum SidecarEntityKind: EntityKind { public static let kindName = "sidecar" }
public typealias SidecarID = EntityID<SidecarEntityKind>

/// One availability change of a Synchronize Folder (the items of a `folder.syncMark` op).
public struct SyncMark: Sendable, Hashable, Codable {
    /// `location` or `sidecar`.
    public let kind: String
    /// The `asset_locations.location_id` or `asset_sidecars.sidecar_id`.
    public let id: UUID
    public let before: LocationAvailability
    public let after: LocationAvailability

    public init(reference: FolderSyncDiff.CatalogEntry.Reference, before: LocationAvailability, after: LocationAvailability) {
        switch reference {
        case .location(let id):
            kind = "location"
            self.id = id.uuid
        case .sidecar(let id):
            kind = "sidecar"
            self.id = id.uuid
        }
        self.before = before
        self.after = after
    }

    public static let locationKind = "location"
    public static let sidecarKind = "sidecar"
}

/// The counts and examples Synchronize Folder shows before anything changes.
public struct FolderSyncSummary: Sendable, Hashable {
    public var newPhotos = 0
    public var newCompanions = 0
    public var nonPhotos = 0
    public var symbolicLinks = 0
    /// New files that are exports of this catalog (C21-16): listed, never offered as photos.
    public var exported = 0
    /// Batch B1-H (decision 3): new companions of RAWs that were removed from the catalog: listed
    /// ("belongs to a removed photo"), never attached and never offered as photos.
    public var removedPhotoCompanions = 0
    /// Every catalogued file of the folder that is not on disk now, whether it is newly missing or
    /// was already marked missing by an earlier Synchronize (review B1 major 3).
    public var missing = 0
    /// Of ``missing``: the files already marked missing (no new mark is written for them).
    public var alreadyMissing = 0
    public var changed = 0
    public var restored = 0
    /// Catalogued files that could not be read (review B1 minor 19): not marked, not missing, never
    /// removed; listed so the user can check them.
    public var unreadable = 0
    /// At most 20 relative paths per class, for the dialog's lists.
    public var examples: [String: [String]] = [:]

    public init() {}

    public static let maximumExamples = 20

    public mutating func note(_ path: String, as key: String) {
        guard examples[key, default: []].count < Self.maximumExamples else { return }
        examples[key, default: []].append(path)
    }

    /// Nothing to import, nothing to mark and nothing to remove.
    public var isEmpty: Bool { newPhotos + newCompanions == 0 && missing + changed + restored == 0 }
}

/// The text of Synchronize Folder's "Remove missing photos" choice (review B1 major 4): the live
/// virtual copies of the missing photos are removed with them and named, as the Remove from
/// Catalog dialog names them (U20-7, ``VirtualCopyLabels/removalQuestion(fileName:photos:copies:)``).
public enum FolderSyncLabels {
    public static func removeMissing(photos: Int, copies: Int) -> String {
        let tail = " from catalog (files are not deleted; ⌘Z undoes it)"
        guard photos > 0 else { return "Remove missing photos" + tail }
        let photoText = photos == 1 ? "1 missing photo" : "\(photos) missing photos"
        let copyText: String
        switch (photos, copies) {
        case (_, 0): copyText = ""
        case (1, 1): copyText = " and its virtual copy"
        case (1, _): copyText = " and its \(copies) virtual copies"
        case (_, 1): copyText = " and 1 virtual copy"
        default: copyText = " and \(copies) virtual copies"
        }
        return "Remove \(photoText)\(copyText)" + tail
    }
}

// MARK: Folder operations and sidecars

/// One catalogued sidecar inside a folder (S19b's in-app rename/move and Locate Missing Folder
/// move sidecars with their photos, S19 brief 5.2 step 3).
public struct FolderSidecarRecord: Sendable, Hashable {
    public let sidecarID: SidecarID
    public let relativePath: String
    public let verifiedSize: Int64
    public let verifiedHash: SHA256Digest

    public init(sidecarID: SidecarID, relativePath: String, verifiedSize: Int64, verifiedHash: SHA256Digest) {
        self.sidecarID = sidecarID
        self.relativePath = relativePath
        self.verifiedSize = verifiedSize
        self.verifiedHash = verifiedHash
    }
}

/// The new path and location key of one catalogued sidecar.
public struct FolderSidecarRewrite: Sendable, Hashable {
    public let sidecarID: SidecarID
    public let relativePath: String
    public let locationKey: SHA256Digest

    public init(sidecarID: SidecarID, relativePath: String, locationKey: SHA256Digest) {
        self.sidecarID = sidecarID
        self.relativePath = relativePath
        self.locationKey = locationKey
    }
}
