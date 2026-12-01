import Foundation
import PhotoDomain
import Testing

/// S05b domain values (brief sections 2.4–2.7 and 5): set names and UTC times, retention (T4),
/// the overdue predicate (T5), the promoted-orphan GC planner (T6), settings bounds and texts.
@Suite("S05b domain: set names, retention, overdue, GC planner")
struct S05bDomainTests {
    static let utc = TimeZone(identifier: "UTC")!

    static func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    static func date(_ text: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)!
    }

    // MARK: Names and times

    @Test("Set names: <yyyyMMdd-HHmmss>Z-<uuid> in UTC; parse round-trips; foreign names are nil")
    func setNames() throws {
        let id = try BackupID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
        let name = BackupSetName(createdAt: Self.date("2026-10-01T12:34:56Z"), backupID: id)
        #expect(name.rawValue == "20261001-123456Z-0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
        let parsed = try #require(BackupSetName(parsing: name.rawValue))
        #expect(parsed == name && parsed.backupID == id && parsed.createdAt == Self.date("2026-10-01T12:34:56Z"))
        for foreign in ["notes.txt", "20261001-123456Z-NOT-A-UUID", "20261301-123456Z-0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0",
                        "20261001-123456Z-0E1D2C3B-4A59-4687-9786-A5B4C3D2E1F0", "20260229-000000Z-0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0", ""] {
            #expect(BackupSetName(parsing: foreign) == nil, "\(foreign)")
        }
        #expect(BackupSetName(parsing: "20240229-000000Z-0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0") != nil, "a leap day parses")
        #expect(name < BackupSetName(createdAt: Self.date("2026-10-01T12:34:57Z"), backupID: id))
    }

    @Test("Civil UTC time agrees with Foundation over 400 years of samples, both directions")
    func civilTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.utc
        var seconds: Int64 = 0
        while seconds < 13_000_000_000 {
            let civil = CivilTime(secondsSince1970: seconds)
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: TimeInterval(seconds)))
            #expect([civil.year, civil.month, civil.day, civil.hour, civil.minute, civil.second]
                == [parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second].map { $0 ?? -1 })
            #expect(civil.secondsSince1970 == seconds)
            seconds += 86_399 * 37 + 17
        }
        #expect(CivilTime(secondsSince1970: 1_759_321_496).iso8601 == "2025-10-01T12:24:56Z")
    }

    @Test("Settings bounds match the backup_settings CHECKs; defaults 7/4/3, 24 h, automatic")
    func settings() throws {
        #expect(BackupSettings.defaults.retention == .default)
        #expect(BackupRetentionPolicy.default.keepDaily == 7 && BackupRetentionPolicy.default.keepWeekly == 4
            && BackupRetentionPolicy.default.keepMonthly == 3)
        #expect(BackupSettings.defaults.overdueAfterHours == 24 && BackupSettings.defaults.triggerMode == .overdueIdle)
        #expect(caughtPhotoError { _ = try BackupRetentionPolicy(keepDaily: 0, keepWeekly: 0, keepMonthly: 0) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try BackupRetentionPolicy(keepDaily: 367, keepWeekly: 0, keepMonthly: 0) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try BackupSettings(overdueAfterHours: 0) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try BackupSettings(overdueAfterHours: 8761) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try BackupSettings(destinationBookmark: Data(), destinationDisplay: "x") }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try BackupSettings(destinationDisplay: "a/b") }?.code == .invalidInput, "a display name is never a path")
    }

    @Test("Texts: overdue days, location full, originals note")
    func texts() {
        #expect(BackupFailureText.overdue(age: 25 * 3600) == "Catalog not backed up for 1 day")
        #expect(BackupFailureText.overdue(age: 2.5 * 86400) == "Catalog not backed up for 2 days")
        #expect(BackupFailureText.overdue(age: nil) == "Catalog has not been backed up yet")
        #expect(BackupFailureText.message(for: .diskFull) == "Backup failed: the backup location is full")
        #expect(BackupFailureText.message(for: .sourceUnavailable) == "Backup location unavailable")
        #expect(BackupFailureText.originalsNote.contains("do not include your original photos"))
        for refusal in BackupDestinationRefusal.allCases { #expect(!BackupFailureText.refusalText(refusal).isEmpty) }
        // Review F6: below one day the banner counts hours.
        #expect(BackupFailureText.overdue(age: 3 * 3600 + 100) == "Catalog not backed up for 3 hours")
        #expect(BackupFailureText.overdue(age: 1800) == "Catalog not backed up for 1 hour")
        #expect(BackupFailureText.overdue(age: 23.9 * 3600) == "Catalog not backed up for 23 hours")
        // Review F1: the Settings note for a volume without a journal, none for APFS.
        #expect(BackupFailureText.destinationNote(.apfs) == nil)
        let exfat = BackupVolumeCapabilities(
            format: "exfat", exclusiveRename: false, hardLinks: false, lockedFileModes: false, fullFsync: true, journaled: false
        )
        #expect(BackupFailureText.destinationNote(exfat)?.hasPrefix("This exFAT disk isn’t journaled") == true)
        #expect(exfat.displayFormat == "exFAT" && !exfat.isComplete && BackupVolumeCapabilities.apfs.isComplete)
    }

    // MARK: T4 retention

    static func candidate(_ date: Date, _ reason: BackupReason = .scheduled, verified: Bool = true, tag: String = "") -> RetentionPlanner.Candidate {
        RetentionPlanner.Candidate(name: BackupSetName(createdAt: date, backupID: BackupID()).rawValue + tag, createdAt: date, reason: reason,
                                   verified: verified)
    }

    /// An independent GFS model: the newest of each of the N most recent days/weeks/months.
    static func model(_ sets: [RetentionPlanner.Candidate], calendar: Calendar) -> Set<String> {
        let ordered = sets.filter { $0.verified && $0.reason != .preMigration }.sorted { ($0.createdAt, $0.name) > ($1.createdAt, $1.name) }
        var keep = Set(sets.filter { $0.verified && $0.reason == .preMigration }.map(\.name))
        if let newest = sets.filter(\.verified).max(by: { ($0.createdAt, $0.name) < ($1.createdAt, $1.name) }) { keep.insert(newest.name) }
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = calendar.timeZone
        let keys: [(Int, (Date) -> String)] = [
            (7, { let c = calendar.dateComponents([.year, .month, .day], from: $0); return "\(c.year!)-\(c.month!)-\(c.day!)" }),
            (4, { let c = iso.dateComponents([.yearForWeekOfYear, .weekOfYear], from: $0); return "\(c.yearForWeekOfYear!)-W\(c.weekOfYear!)" }),
            (3, { let c = calendar.dateComponents([.year, .month], from: $0); return "\(c.year!)-\(c.month!)" }),
        ]
        for (limit, key) in keys {
            var buckets: [String] = []
            for set in ordered {
                let bucket = key(set.createdAt)
                if buckets.contains(bucket) { continue }
                if buckets.count == limit { break }
                buckets.append(bucket)
                keep.insert(set.name)
            }
        }
        return keep
    }

    @Test("T4: 120 simulated days of 1–3 backups a day (Europe/Berlin, across DST and year end) match the independent model")
    func retentionSimulation() {
        let calendar = Self.calendar("Europe/Berlin")
        var sets: [RetentionPlanner.Candidate] = []
        var rng = SplitMix(seed: 0x5EED_B4C0)
        var day = Self.date("2026-10-20T08:00:00Z")
        var maxKept = 0
        for _ in 0..<120 {
            for run in 0..<(1 + Int(rng.next() % 3)) {
                let time = day.addingTimeInterval(Double(run) * 3 * 3600 + Double(rng.next() % 600))
                let current = Self.candidate(time, run == 0 ? .scheduled : .manual)
                sets.append(current)
                let plan = RetentionPlanner.plan(sets, policy: .default, calendar: calendar, mustKeep: current.name)
                #expect(Set(plan.keep) == Self.model(sets, calendar: calendar).union([current.name]), "plan after \(current.name)")
                #expect(plan.keep.contains(current.name), "the set just verified is never deleted by its own run")
                sets.removeAll { plan.delete.contains($0.name) }
                maxKept = max(maxKept, sets.count)
            }
            day = day.addingTimeInterval(86400)
        }
        #expect(maxKept <= 14, "a union of at most 7 + 4 + 3 sets (plus the newest): \(maxKept)")
        #expect(sets.count >= 3)
    }

    @Test("T4: several sets on one day keep only the newest of that day")
    func sameDayCollapse() {
        let calendar = Self.calendar("UTC")
        let morning = Self.candidate(Self.date("2026-10-01T08:00:00Z"))
        let noon = Self.candidate(Self.date("2026-10-01T12:00:00Z"))
        let evening = Self.candidate(Self.date("2026-10-01T20:00:00Z"))
        let plan = RetentionPlanner.plan([morning, noon, evening], policy: .default, calendar: calendar)
        #expect(plan.keep == [evening.name])
        #expect(Set(plan.delete) == [morning.name, noon.name])
    }

    @Test("T4: week and month boundaries across a DST change and the year end (local calendar, ISO weeks)")
    func boundaries() {
        // Europe/Berlin leaves DST on 2026-10-25: 23:30 local on the 24th is 21:30Z, on the 25th 22:30Z.
        let berlin = Self.calendar("Europe/Berlin")
        let lateSaturday = Self.candidate(Self.date("2026-10-24T21:30:00Z"))
        let lateSunday = Self.candidate(Self.date("2026-10-25T22:30:00Z"))
        var plan = RetentionPlanner.plan([lateSaturday, lateSunday], policy: try! BackupRetentionPolicy(keepDaily: 0, keepWeekly: 1, keepMonthly: 0),
                                         calendar: berlin)
        #expect(plan.keep == [lateSunday.name], "both in ISO week 43 locally: one kept")
        // ISO week 53 of 2026 spans 2026-12-28 … 2027-01-03; months differ.
        let utc = Self.calendar("UTC")
        let december = Self.candidate(Self.date("2026-12-31T10:00:00Z"))
        let january = Self.candidate(Self.date("2027-01-02T10:00:00Z"))
        plan = RetentionPlanner.plan([december, january], policy: try! BackupRetentionPolicy(keepDaily: 0, keepWeekly: 1, keepMonthly: 0),
                                     calendar: utc)
        #expect(plan.keep == [january.name], "the same ISO week across the year end")
        plan = RetentionPlanner.plan([december, january], policy: try! BackupRetentionPolicy(keepDaily: 0, keepWeekly: 0, keepMonthly: 2),
                                     calendar: utc)
        #expect(Set(plan.keep) == [december.name, january.name], "two months")
    }

    @Test("T4: the newest verified set is never deleted; pre-migration sets are exempt; unverified sets are neither counted nor deleted")
    func exemptions() {
        let utc = Self.calendar("UTC")
        let old = Self.candidate(Self.date("2025-01-01T10:00:00Z"), .preMigration)
        let corrupt = Self.candidate(Self.date("2026-10-02T10:00:00Z"), verified: false)
        var sets = [old, corrupt]
        for offset in 0..<30 { sets.append(Self.candidate(Self.date("2026-09-01T10:00:00Z").addingTimeInterval(Double(offset) * 86400))) }
        let plan = RetentionPlanner.plan(sets, policy: try! BackupRetentionPolicy(keepDaily: 1, keepWeekly: 0, keepMonthly: 0), calendar: utc)
        #expect(plan.keep.contains(old.name), "a pre-migration set is kept until the user deletes it")
        #expect(!plan.delete.contains(old.name) && !plan.delete.contains(corrupt.name))
        #expect(plan.unverified == [corrupt.name])
        #expect(plan.keep.contains(sets.last!.name), "the newest verified set")
        #expect(plan.keep.count == 2 && plan.delete.count == 29)
    }

    // MARK: T5 overdue

    @Test("T5: overdue only with changes since the newest set, after the threshold; no set: after 24 h of unbacked changes")
    func overdue() {
        let now = Self.date("2026-10-02T12:00:00Z")
        func state(_ last: (TimeInterval, Int64)?, committed: Int64, since: TimeInterval? = nil, hours: Int = 24) -> OverduePolicy.State {
            OverduePolicy.evaluate(OverduePolicy.Input(
                now: now, newestComplete: last.map { (time: now.addingTimeInterval(-$0.0), sourceSequence: $0.1) }, committedSequence: committed,
                unbackedChangesSince: since.map { now.addingTimeInterval(-$0) }, overdueAfterHours: hours
            ))
        }
        #expect(state((25 * 3600, 10), committed: 10) == .upToDate, "no changes since the set: never overdue")
        #expect(state((25 * 3600, 10), committed: 11).isOverdue)
        if case .overdue(_, let age) = state((25 * 3600, 10), committed: 11) { #expect(age == TimeInterval(25 * 3600)) }
        #expect(state((23 * 3600, 10), committed: 11) == .changesPending(dueAt: now.addingTimeInterval(3600)))
        #expect(state((25 * 3600, 10), committed: 11, hours: 48).isOverdue == false, "a raised threshold")
        #expect(state((2 * 3600, 10), committed: 11, hours: 1).isOverdue, "a lowered threshold")
        #expect(state(nil, committed: 0) == .upToDate, "an empty catalog")
        #expect(state(nil, committed: 5) == .changesPending(dueAt: now.addingTimeInterval(24 * 3600)), "first sighting starts the clock")
        #expect(state(nil, committed: 5, since: 25 * 3600) == .overdue(since: now.addingTimeInterval(-3600), age: nil))
    }

    // MARK: T6 GC planner

    @Test("T6: candidates are unreferenced, unpinned, inactive files older than 24 h; missing files are reported, never swept")
    func gcPlanner() throws {
        let now = Self.date("2026-10-02T12:00:00Z")
        func hash(_ byte: UInt8) throws -> SHA256Digest { try SHA256Digest(bytes: [UInt8](repeating: byte, count: 32)) }
        let old = now.addingTimeInterval(-25 * 3600)
        let files = [
            StorageGCPlanner.File(hash: try hash(1), byteLength: 10, modified: old),        // referenced
            StorageGCPlanner.File(hash: try hash(2), byteLength: 20, modified: old),        // pinned only
            StorageGCPlanner.File(hash: try hash(3), byteLength: 30, modified: old),        // active command
            StorageGCPlanner.File(hash: try hash(4), byteLength: 40, modified: now.addingTimeInterval(-3600)), // young orphan
            StorageGCPlanner.File(hash: try hash(5), byteLength: 50, modified: old),        // old orphan
            StorageGCPlanner.File(hash: try hash(6), byteLength: 60, modified: old.addingTimeInterval(-3600)), // older orphan
        ]
        let mark = StorageGCPlanner.Mark(registered: [try hash(1), try hash(9)], pinned: [try hash(2)], active: [try hash(3)])
        let plan = StorageGCPlanner.plan(files: files, mark: mark, now: now)
        #expect(plan.candidates == [try hash(6), try hash(5)], "oldest first")
        #expect(plan.candidateBytes == 110)
        #expect(plan.keptReferenced == 1 && plan.keptPinned == 1 && plan.keptActive == 1 && plan.keptYoung == 1)
        #expect(plan.missing == [try hash(9)], "a registered row without its file is an integrity failure, reported")
        let exactlyGrace = StorageGCPlanner.plan(
            files: [StorageGCPlanner.File(hash: try hash(7), byteLength: 1, modified: now.addingTimeInterval(-24 * 3600))],
            mark: StorageGCPlanner.Mark(registered: [], pinned: [], active: []), now: now
        )
        #expect(exactlyGrace.candidates.isEmpty && exactlyGrace.keptYoung == 1, "the grace is strict (> 24 h)")
        #expect(StorageGCReport(removed: 2, bytes: 1_500_000, missing: 1).summary.contains("Removed 2 unused files (1.5 MB)"))
    }
}

/// A small deterministic generator for the simulations (SplitMix64).
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
