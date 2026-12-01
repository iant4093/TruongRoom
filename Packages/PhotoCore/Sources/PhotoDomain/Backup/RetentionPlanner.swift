import Foundation

/// The backup retention plan as a pure function (S05b brief section 2.6; document 30; ADR-043
/// item 2): keep the newest set of each of the `keepDaily` most recent local calendar days that
/// have a set, the newest of each of the `keepWeekly` most recent ISO weeks and the newest of
/// each of the `keepMonthly` most recent months (a union); always keep the newest verified set
/// and the set the current run just verified; never rotate a pre-migration set (exempt until the
/// user deletes it); never count or delete a set that does not verify (it is reported).
///
/// Time comes from each set's manifest (`createdAtUTC`): it orders nothing an edit depends on
/// (document 26 item 2). Calendars are the caller's (the local time zone in the app; fixed ones in
/// tests, which cover DST and year ends).
public enum RetentionPlanner {
    public struct Candidate: Sendable, Hashable {
        public let name: String
        public let createdAt: Date
        public let reason: BackupReason
        /// The set's manifest parses strictly and its database hash matches.
        public let verified: Bool

        public init(name: String, createdAt: Date, reason: BackupReason, verified: Bool) {
            self.name = name
            self.createdAt = createdAt
            self.reason = reason
            self.verified = verified
        }
    }

    public struct Plan: Sendable, Hashable {
        /// Sets that stay (names, sorted).
        public let keep: [String]
        /// Sets to rotate out (names, oldest first).
        public let delete: [String]
        /// Sets that do not verify: neither counted nor deleted (reported).
        public let unverified: [String]
        /// Why each kept set stays (`daily`, `weekly`, `monthly`, `newest`, `current`, `preMigration`).
        public let reasons: [String: [String]]
    }

    /// - Parameters:
    ///   - calendar: local days and months; weeks use the same time zone with ISO 8601 rules.
    ///   - mustKeep: the set the current run just verified (never deleted by its own retention).
    public static func plan(
        _ candidates: [Candidate], policy: BackupRetentionPolicy, calendar: Calendar, mustKeep: String? = nil
    ) -> Plan {
        var reasons: [String: [String]] = [:]
        func keep(_ name: String, _ why: String) { reasons[name, default: []].append(why) }

        let verified = candidates.filter(\.verified)
        let unverified = candidates.filter { !$0.verified }.map(\.name).sorted()
        // Newest first; equal times break by name so the plan is deterministic.
        let newestFirst = verified.sorted { ($0.createdAt, $0.name) > ($1.createdAt, $1.name) }
        if let newest = newestFirst.first { keep(newest.name, "newest") }
        if let mustKeep, verified.contains(where: { $0.name == mustKeep }) { keep(mustKeep, "current") }
        for candidate in verified where candidate.reason == .preMigration { keep(candidate.name, "preMigration") }

        let rotating = newestFirst.filter { $0.reason != .preMigration }
        let iso: Calendar = {
            var weeks = Calendar(identifier: .iso8601)
            weeks.timeZone = calendar.timeZone
            return weeks
        }()
        let buckets: [(String, Int, (Date) -> [Int])] = [
            ("daily", policy.keepDaily, { date in
                let parts = calendar.dateComponents([.year, .month, .day], from: date)
                return [parts.year ?? 0, parts.month ?? 0, parts.day ?? 0]
            }),
            ("weekly", policy.keepWeekly, { date in
                let parts = iso.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
                return [parts.yearForWeekOfYear ?? 0, parts.weekOfYear ?? 0]
            }),
            ("monthly", policy.keepMonthly, { date in
                let parts = calendar.dateComponents([.year, .month], from: date)
                return [parts.year ?? 0, parts.month ?? 0]
            }),
        ]
        for (label, limit, key) in buckets where limit > 0 {
            var seen: [[Int]] = []
            for candidate in rotating {
                let bucket = key(candidate.createdAt)
                if seen.contains(bucket) { continue }
                guard seen.count < limit else { break }
                seen.append(bucket)
                // The first set seen in a bucket is that bucket's newest (newest-first order).
                keep(candidate.name, label)
            }
        }

        let kept = Set(reasons.keys)
        let delete = rotating.filter { !kept.contains($0.name) }.reversed().map(\.name)
        return Plan(keep: kept.sorted(), delete: Array(delete), unverified: unverified, reasons: reasons)
    }
}
