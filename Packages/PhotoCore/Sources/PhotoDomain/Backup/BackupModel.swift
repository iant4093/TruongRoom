import Foundation

// Catalog backup values (S05b brief sections 2–4; document 30 "Recovery, backup and migration";
// ADR-043). Foundation value types only; the protocol lives in PhotoApplication, the bytes in
// PhotoFiles and the rows in PhotoCatalog.

public enum BackupEntityKind: EntityKind { public static let kindName = "backup" }
public enum RestoreEntityKind: EntityKind { public static let kindName = "restore" }
public enum CatalogEventEntityKind: EntityKind { public static let kindName = "catalog event" }

/// One backup run and its set (`backup_manifests.backup_id`; the set folder's suffix).
public typealias BackupID = EntityID<BackupEntityKind>
/// One restore attempt (its `staging/<restore-id>/` folder in the new package).
public typealias RestoreID = EntityID<RestoreEntityKind>
/// One `catalog_events` row (migration or restore lineage; informational).
public typealias CatalogEventID = EntityID<CatalogEventEntityKind>

/// Why a backup ran (`backup_manifests.reason`, the manifest's `reason`).
public enum BackupReason: String, Sendable, Hashable, Codable, CaseIterable {
    /// Started automatically when overdue and idle (ADR-043 item 1).
    case scheduled
    /// Catalog ▸ Back Up Catalog Now, or Retry.
    case manual
    /// Made before a catalog-format migration; exempt from rotation (ADR-043 item 2).
    case preMigration
}

/// `backup_manifests.state`. Only `running` may change, and only once (trigger
/// `backup_state_final`).
public enum BackupRunState: String, Sendable, Hashable, Codable, CaseIterable {
    case running, complete, failed, cancelled, abandoned

    public var isFinal: Bool { self != .running }
}

/// `backup_settings.trigger_mode`.
public enum BackupTriggerMode: String, Sendable, Hashable, Codable, CaseIterable {
    /// Back up automatically in the background when overdue and idle (ADR-043 item 1).
    case overdueIdle
    /// Only Back Up Now; the overdue banner still appears.
    case manual
}

/// Keep N daily / weekly / monthly sets (document 30; ADR-043 item 2: 7 / 4 / 3).
public struct BackupRetentionPolicy: Sendable, Hashable, Codable {
    public static let `default` = BackupRetentionPolicy(unchecked: 7, 4, 3)
    public static let maximumDaily = 366
    public static let maximumWeekly = 520
    public static let maximumMonthly = 1200

    public let keepDaily: Int
    public let keepWeekly: Int
    public let keepMonthly: Int

    /// The same bounds as the `backup_settings` CHECK constraints: each 0…max, at least one set.
    public init(keepDaily: Int, keepWeekly: Int, keepMonthly: Int) throws(PhotoError) {
        guard (0...Self.maximumDaily).contains(keepDaily), (0...Self.maximumWeekly).contains(keepWeekly),
              (0...Self.maximumMonthly).contains(keepMonthly), keepDaily + keepWeekly + keepMonthly >= 1
        else {
            throw PhotoError(.invalidInput, safeDiagnostic: "retention must keep 0...366 daily, 0...520 weekly, 0...1200 monthly, at least one in total")
        }
        self.keepDaily = keepDaily
        self.keepWeekly = keepWeekly
        self.keepMonthly = keepMonthly
    }

    private init(unchecked daily: Int, _ weekly: Int, _ monthly: Int) {
        keepDaily = daily
        keepWeekly = weekly
        keepMonthly = monthly
    }
}

/// The per-catalog backup settings (`backup_settings`, migration v5; C-4).
public struct BackupSettings: Sendable, Hashable, Codable {
    public static let defaultOverdueHours = 24
    public static let maximumOverdueHours = 8760

    /// App-scope security bookmark of the destination folder (document 34), or nil.
    public var destinationBookmark: Data?
    /// The destination folder's name only (never a path; docs/30 `display_path` rule).
    public var destinationDisplay: String?
    public var triggerMode: BackupTriggerMode
    public var overdueAfterHours: Int
    public var retention: BackupRetentionPolicy

    public init(
        destinationBookmark: Data? = nil, destinationDisplay: String? = nil, triggerMode: BackupTriggerMode = .overdueIdle,
        overdueAfterHours: Int = BackupSettings.defaultOverdueHours, retention: BackupRetentionPolicy = .default
    ) throws(PhotoError) {
        if let destinationBookmark, !(1...65536).contains(destinationBookmark.count) {
            throw PhotoError(.invalidInput, safeDiagnostic: "a destination bookmark must be 1...65536 bytes")
        }
        if let destinationDisplay {
            guard (1...255).contains(destinationDisplay.utf8.count), !destinationDisplay.contains("/") else {
                throw PhotoError(.invalidInput, safeDiagnostic: "a destination display name must be 1...255 bytes and contain no slash")
            }
        }
        guard (1...Self.maximumOverdueHours).contains(overdueAfterHours) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the overdue threshold must be 1...8760 hours")
        }
        self.destinationBookmark = destinationBookmark
        self.destinationDisplay = destinationDisplay
        self.triggerMode = triggerMode
        self.overdueAfterHours = overdueAfterHours
        self.retention = retention
    }

    /// The settings a new v5 catalog starts with (the `INSERT INTO backup_settings(singleton)` row).
    public static let defaults: BackupSettings = try! BackupSettings()
}

/// The name of one set folder: `<yyyyMMdd-HHmmss>Z-<backup-uuid>` (brief section 2.1), UTC.
public struct BackupSetName: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let rawValue: String
    public let backupID: BackupID
    /// Whole seconds since 1970 (UTC), from the name.
    public let createdAtSeconds: Int64

    public init(createdAt: Date, backupID: BackupID) {
        let seconds = Int64(createdAt.timeIntervalSince1970.rounded(.down))
        let civil = CivilTime(secondsSince1970: seconds)
        rawValue = civil.compactStamp + "Z-" + backupID.description
        self.backupID = backupID
        createdAtSeconds = seconds
    }

    /// Parses a folder name; nil for anything else (foreign entries are left alone).
    public init?(parsing name: String) {
        let bytes = Array(name.utf8)
        guard bytes.count == 15 + 2 + 36, bytes[8] == UInt8(ascii: "-"), bytes[15] == UInt8(ascii: "Z"),
              bytes[16] == UInt8(ascii: "-")
        else { return nil }
        let stamp = String(decoding: bytes[0..<15], as: UTF8.self)
        let idText = String(decoding: bytes[17...], as: UTF8.self)
        guard idText == idText.lowercased(), let id = try? BackupID(string: idText),
              let civil = CivilTime(compactStamp: stamp)
        else { return nil }
        rawValue = name
        backupID = id
        createdAtSeconds = civil.secondsSince1970
    }

    public var createdAt: Date { Date(timeIntervalSince1970: TimeInterval(createdAtSeconds)) }
    public var description: String { rawValue }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.createdAtSeconds, lhs.rawValue) < (rhs.createdAtSeconds, rhs.rawValue)
    }
}

/// Proleptic Gregorian UTC date-time arithmetic without Foundation calendars (portable and
/// exact), shared by set names and the manifest's `createdAtUTC`.
public struct CivilTime: Sendable, Hashable {
    public let year: Int
    public let month: Int
    public let day: Int
    public let hour: Int
    public let minute: Int
    public let second: Int

    public init(secondsSince1970 seconds: Int64) {
        let days = Int(seconds >= 0 ? seconds / 86400 : (seconds - 86399) / 86400)
        let remainder = Int(seconds - Int64(days) * 86400)
        // Howard Hinnant's civil_from_days.
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        year = yoe + era * 400 + (m <= 2 ? 1 : 0)
        month = m
        day = d
        hour = remainder / 3600
        minute = remainder % 3600 / 60
        second = remainder % 60
    }

    public init?(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
        guard (1970...9999).contains(year), (1...12).contains(month), (0...23).contains(hour), (0...59).contains(minute),
              (0...59).contains(second), (1...Self.daysIn(month: month, year: year)).contains(day)
        else { return nil }
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second
    }

    /// `yyyyMMdd-HHmmss`.
    init?(compactStamp text: String) {
        let b = Array(text.utf8)
        guard b.count == 15, b[8] == UInt8(ascii: "-") else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for index in range {
                let digit = Int(b[index]) - 48
                guard (0...9).contains(digit) else { return nil }
                value = value * 10 + digit
            }
            return value
        }
        guard let y = number(0..<4), let mo = number(4..<6), let d = number(6..<8), let h = number(9..<11),
              let mi = number(11..<13), let s = number(13..<15)
        else { return nil }
        self.init(year: y, month: mo, day: d, hour: h, minute: mi, second: s)
    }

    public static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    public var secondsSince1970: Int64 {
        // Howard Hinnant's days_from_civil.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = month > 2 ? month - 3 : month + 9
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        return Int64(days) * 86400 + Int64(hour * 3600 + minute * 60 + second)
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        let text = String(value)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }

    public var compactStamp: String {
        Self.pad(year, 4) + Self.pad(month, 2) + Self.pad(day, 2) + "-" + Self.pad(hour, 2) + Self.pad(minute, 2) + Self.pad(second, 2)
    }

    /// `yyyy-MM-ddTHH:mm:ssZ` (the manifest's `createdAtUTC`).
    public var iso8601: String {
        Self.pad(year, 4) + "-" + Self.pad(month, 2) + "-" + Self.pad(day, 2) + "T" + Self.pad(hour, 2) + ":" + Self.pad(minute, 2)
            + ":" + Self.pad(second, 2) + "Z"
    }
}

/// What a backup destination's volume can do, measured by a probe in a temporary folder on it
/// (never inferred from the format name). APFS and Mac OS Extended do everything; exFAT and FAT
/// have no exclusive rename, no hard links, no permission bits and no journal. The backup adapts
/// (S05b review F1, user decision "Support exFAT too"):
/// - no exclusive rename: a set is published under a name unique by construction (time + random
///   ID), checked absent immediately before a plain rename, and re-verified by its final name;
/// - no hard links: every artifact is copied;
/// - no permission bits: artifacts are not locked read-only, and the set says so;
/// - no `F_FULLFSYNC`: `fsync` only (a weaker flush), recorded in the set.
/// The set's manifest records these facts, so verification knows what to expect.
public struct BackupVolumeCapabilities: Sendable, Hashable {
    /// The file system type as the kernel reports it (`statfs.f_fstypename`, lowercase: "apfs",
    /// "hfs", "exfat", "msdos" …), for display and evidence only.
    public var format: String
    /// `renamex_np(…, RENAME_EXCL)` works and refuses an existing name.
    public var exclusiveRename: Bool
    /// `link(2)` works.
    public var hardLinks: Bool
    /// `fchmod(0444)` is kept (the artifacts can be locked read-only).
    public var lockedFileModes: Bool
    /// `fcntl(F_FULLFSYNC)` succeeds (the drive's write cache is flushed, not only the OS's).
    public var fullFsync: Bool
    /// The volume is journaled (APFS is copy-on-write; reported as journaled).
    public var journaled: Bool
    /// The largest file the volume can hold, when it is limited (FAT: 4 GiB − 1); nil when not.
    public var maximumFileBytes: Int64?

    public init(
        format: String, exclusiveRename: Bool, hardLinks: Bool, lockedFileModes: Bool, fullFsync: Bool, journaled: Bool,
        maximumFileBytes: Int64? = nil
    ) {
        self.format = format
        self.exclusiveRename = exclusiveRename
        self.hardLinks = hardLinks
        self.lockedFileModes = lockedFileModes
        self.fullFsync = fullFsync
        self.journaled = journaled
        self.maximumFileBytes = maximumFileBytes
    }

    /// An APFS volume: today's path, unchanged.
    public static let apfs = BackupVolumeCapabilities(
        format: "apfs", exclusiveRename: true, hardLinks: true, lockedFileModes: true, fullFsync: true, journaled: true
    )

    /// True when every guarantee of the APFS path holds.
    public var isComplete: Bool { exclusiveRename && hardLinks && lockedFileModes && fullFsync && journaled }

    /// The user-facing name of the format.
    public var displayFormat: String {
        switch format {
        case "apfs": "APFS"
        case "hfs": "Mac OS Extended"
        case "exfat": "exFAT"
        case "msdos": "FAT"
        case "ntfs": "NTFS"
        default: format.isEmpty ? "unknown" : format
        }
    }
}

/// The content of `backup-manifest.json` v1 (brief section 2.4) as domain values. The strict
/// parser and the canonical writer live in PhotoParsers; adapters convert.
public struct BackupManifestRecord: Sendable, Hashable {
    public static let format = "app.truongroom.catalog-backup"
    public static let formatVersion = 1
    public static let databasePath = "catalog.sqlite"
    public static let excluded = ["originals", "caches", "previews"]

    public let backupID: BackupID
    public let sourceCatalogID: CatalogID
    public let sourceCatalogName: String
    public let sourceSchemaVersion: Int64
    public let sourceMinReader: Int64
    public let sourceMinWriter: Int64
    public let sourceCommittedSequence: Int64
    public let reason: BackupReason
    /// Whole seconds since 1970 (informational; orders retention only, never edits).
    public let createdAtSeconds: Int64
    public let appVersion: String
    public let appBuild: String
    public let databaseByteLength: Int64
    public let databaseSHA256: SHA256Digest
    public let artifactCount: Int64
    public let artifactTotalBytes: Int64
    public let artifactListSHA256: SHA256Digest
    public let artifactsLinked: Int64
    public let artifactsCopied: Int64
    /// The destination volume's measured capabilities when the set was written.
    public let volume: BackupVolumeCapabilities

    public init(
        backupID: BackupID, sourceCatalogID: CatalogID, sourceCatalogName: String, sourceSchemaVersion: Int64, sourceMinReader: Int64,
        sourceMinWriter: Int64, sourceCommittedSequence: Int64, reason: BackupReason, createdAtSeconds: Int64, appVersion: String,
        appBuild: String, databaseByteLength: Int64, databaseSHA256: SHA256Digest, artifactCount: Int64, artifactTotalBytes: Int64,
        artifactListSHA256: SHA256Digest, artifactsLinked: Int64, artifactsCopied: Int64, volume: BackupVolumeCapabilities = .apfs
    ) {
        self.backupID = backupID
        self.sourceCatalogID = sourceCatalogID
        self.sourceCatalogName = sourceCatalogName
        self.sourceSchemaVersion = sourceSchemaVersion
        self.sourceMinReader = sourceMinReader
        self.sourceMinWriter = sourceMinWriter
        self.sourceCommittedSequence = sourceCommittedSequence
        self.reason = reason
        self.createdAtSeconds = createdAtSeconds
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.databaseByteLength = databaseByteLength
        self.databaseSHA256 = databaseSHA256
        self.artifactCount = artifactCount
        self.artifactTotalBytes = artifactTotalBytes
        self.artifactListSHA256 = artifactListSHA256
        self.artifactsLinked = artifactsLinked
        self.artifactsCopied = artifactsCopied
        self.volume = volume
    }

    public var createdAt: Date { Date(timeIntervalSince1970: TimeInterval(createdAtSeconds)) }
}

/// One artifact row as a backup sees it (from the snapshot copy, never the live database).
public struct BackupArtifactRow: Sendable, Hashable, Comparable {
    public let hash: SHA256Digest
    public let byteLength: Int64
    public let formatID: String
    public let formatVersion: UInt32

    public init(hash: SHA256Digest, byteLength: Int64, formatID: String, formatVersion: UInt32) {
        self.hash = hash
        self.byteLength = byteLength
        self.formatID = formatID
        self.formatVersion = formatVersion
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.hash.hex < rhs.hash.hex }
}

/// SHA-256 of the sorted lowercase hex hashes joined by `\n` (the manifest's `listSHA256`),
/// computed by a caller-supplied hash function so the domain stays Foundation-only.
public enum BackupArtifactList {
    public static func canonicalBytes(_ rows: [BackupArtifactRow]) -> Data {
        Data(rows.map(\.hash.hex).sorted().joined(separator: "\n").utf8)
    }
}

/// Why a destination folder is refused (ADR-043 item 3; brief section 2.2).
public enum BackupDestinationRefusal: String, Sendable, Hashable, Codable, CaseIterable {
    /// A network share (SMB/AFP/NFS/WebDAV) or a volume whose locality is not reported.
    case network
    /// iCloud Drive, Desktop & Documents in iCloud, or a File Provider (Dropbox …) folder.
    case cloudSynced
    case readOnlyVolume
    /// Inside a `.trcat` catalog package.
    case insideCatalog
    /// Inside (or being) a `TruongRoom Backups` folder.
    case insideBackupFolder
    case notAFolder
    /// The volume failed the write probe (it cannot create, rename or flush the files a set needs).
    case unsupportedFilesystem
    /// The volume's largest file is smaller than this catalog's database or largest mask file.
    case fileSizeLimit
}

/// Display text of a backup error for banners and alerts (document 26 item 5: codes map to
/// actionable text). Pure, so it is unit-tested.
public enum BackupFailureText {
    public static func message(for code: PhotoErrorCode, detail: PhotoErrorDetail? = nil) -> String {
        switch (code, detail) {
        case (.diskFull, _): "Backup failed: the backup location is full"
        case (.sourceUnavailable, .staleBookmark?), (.permissionDenied, _): "Backup location unavailable"
        case (.sourceUnavailable, _): "Backup location unavailable"
        case (.integrityFailure, _): "Backup failed: a catalog file did not match its record"
        case (.cancelled, _): "Backup cancelled"
        case (.unsupportedOperation, .backupDestinationRefused(let refusal)?): "Backup location not allowed: " + refusalText(refusal)
        case (.resourceUnavailable, _): "Backup is waiting: another backup is running"
        default: "Backup failed (\(code.rawValue))"
        }
    }

    public static func refusalText(_ refusal: BackupDestinationRefusal) -> String {
        switch refusal {
        case .network: "network shares are not supported for backups yet"
        case .cloudSynced: "folders synced by iCloud Drive, Dropbox or similar are not supported for backups"
        case .readOnlyVolume: "the volume is read-only"
        case .insideCatalog: "a backup cannot be stored inside a catalog"
        case .insideBackupFolder: "choose the folder that contains “TruongRoom Backups”, not a folder inside it"
        case .notAFolder: "choose a folder"
        case .unsupportedFilesystem: "this disk can’t hold a verified backup (a test write on it failed). Choose an APFS, Mac OS Extended or exFAT disk"
        case .fileSizeLimit: "this disk’s format limits the size of a file, and this catalog has a file that is too large for it. Choose an APFS, Mac OS Extended or exFAT disk"
        }
    }

    /// A one-line note for Catalog Settings when the destination gives weaker guarantees than APFS
    /// (S05b review F1); nil for APFS and Mac OS Extended.
    public static func destinationNote(_ volume: BackupVolumeCapabilities) -> String? {
        if !volume.journaled {
            return "This \(volume.displayFormat) disk isn’t journaled: a crash or unplugging during a backup can damage files on it. "
                + "Backups are verified after writing."
        }
        if !volume.fullFsync {
            return "This disk can’t confirm that its write cache was flushed; backups are verified after writing."
        }
        return nil
    }

    /// The overdue banner's text ("Catalog not backed up for 2 days").
    public static func overdue(age: TimeInterval?) -> String {
        guard let age else { return "Catalog has not been backed up yet" }
        // Below one day the banner counts hours (a lowered threshold can make it overdue sooner).
        if age < 86400 {
            let hours = max(1, Int(age / 3600))
            return "Catalog not backed up for \(hours) hour\(hours == 1 ? "" : "s")"
        }
        let days = Int(age / 86400)
        return "Catalog not backed up for \(days) day\(days == 1 ? "" : "s")"
    }

    /// The fixed note the settings, the restore wizard and the report show (ADR-043 item 3).
    public static let originalsNote = "Backups include your catalog, edits, history and masks. They do not include your original photos."
}
