import Foundation

/// When a catalog backup is overdue (S05b brief section 2.7, C-3; ADR-043 item 1): the newest
/// complete set of this catalog's chain is at least `overdueAfterHours` old **and** the catalog
/// committed changes after it; with no set yet, the catalog has had unbacked changes for that
/// long. Pure; the app supplies the clock (a UI-test run may offset it, C-8).
public enum OverduePolicy {
    public struct Input: Sendable, Hashable {
        public let now: Date
        /// The newest complete set's time (its finish time) and the committed sequence it holds.
        public let newestComplete: (time: Date, sourceSequence: Int64)?
        public let committedSequence: Int64
        /// When the app first saw changes not in any set (the no-set case), or nil.
        public let unbackedChangesSince: Date?
        public let overdueAfterHours: Int

        public init(
            now: Date, newestComplete: (time: Date, sourceSequence: Int64)?, committedSequence: Int64, unbackedChangesSince: Date?,
            overdueAfterHours: Int
        ) {
            self.now = now
            self.newestComplete = newestComplete
            self.committedSequence = committedSequence
            self.unbackedChangesSince = unbackedChangesSince
            self.overdueAfterHours = overdueAfterHours
        }

        public static func == (lhs: Input, rhs: Input) -> Bool {
            lhs.now == rhs.now && lhs.newestComplete?.time == rhs.newestComplete?.time
                && lhs.newestComplete?.sourceSequence == rhs.newestComplete?.sourceSequence
                && lhs.committedSequence == rhs.committedSequence && lhs.unbackedChangesSince == rhs.unbackedChangesSince
                && lhs.overdueAfterHours == rhs.overdueAfterHours
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(now)
            hasher.combine(newestComplete?.time)
            hasher.combine(newestComplete?.sourceSequence)
            hasher.combine(committedSequence)
            hasher.combine(unbackedChangesSince)
            hasher.combine(overdueAfterHours)
        }
    }

    public enum State: Sendable, Hashable {
        /// Nothing changed since the newest set (or nothing to back up yet).
        case upToDate
        /// Changes exist; the backup becomes overdue at `dueAt`.
        case changesPending(dueAt: Date)
        /// Overdue since `since`; `age` is the newest set's age, nil when there is no set.
        case overdue(since: Date, age: TimeInterval?)

        public var isOverdue: Bool {
            if case .overdue = self { return true }
            return false
        }
    }

    public static func evaluate(_ input: Input) -> State {
        let threshold = TimeInterval(max(1, input.overdueAfterHours)) * 3600
        if let newest = input.newestComplete {
            guard input.committedSequence > newest.sourceSequence else { return .upToDate }
            let due = newest.time.addingTimeInterval(threshold)
            return input.now >= due ? .overdue(since: due, age: input.now.timeIntervalSince(newest.time)) : .changesPending(dueAt: due)
        }
        guard input.committedSequence > 0 else { return .upToDate }
        guard let since = input.unbackedChangesSince else {
            // The caller records `now` as the first sighting of unbacked changes.
            return .changesPending(dueAt: input.now.addingTimeInterval(threshold))
        }
        let due = since.addingTimeInterval(threshold)
        return input.now >= due ? .overdue(since: due, age: nil) : .changesPending(dueAt: due)
    }
}

/// The promoted-orphan GC plan as a pure function (S05b brief section 5; document 30 "GC runs
/// only with exclusive writer coordination after a fresh reachability mark … 24-hour grace").
/// The caller marks R under the writer, inventories `artifacts/`, plans here, then re-checks each
/// candidate under the writer before unlinking it.
public enum StorageGCPlanner {
    public static let grace: TimeInterval = 24 * 3600

    public struct File: Sendable, Hashable {
        public let hash: SHA256Digest
        public let byteLength: Int64
        public let modified: Date

        public init(hash: SHA256Digest, byteLength: Int64, modified: Date) {
            self.hash = hash
            self.byteLength = byteLength
            self.modified = modified
        }
    }

    public struct Mark: Sendable, Hashable {
        /// Every `artifacts` row (all are referenced by immutable revisions; no pruning in R1).
        public let registered: Set<SHA256Digest>
        /// Live backup pins (`backup_artifacts`, running backups only).
        public let pinned: Set<SHA256Digest>
        /// Hashes held by commands still in memory (the edit committer).
        public let active: Set<SHA256Digest>

        public init(registered: Set<SHA256Digest>, pinned: Set<SHA256Digest>, active: Set<SHA256Digest>) {
            self.registered = registered
            self.pinned = pinned
            self.active = active
        }

        public var reachable: Set<SHA256Digest> { registered.union(pinned).union(active) }
    }

    public struct Plan: Sendable, Hashable {
        /// Unreferenced files older than the grace period (oldest first).
        public let candidates: [SHA256Digest]
        public let candidateBytes: Int64
        public let keptYoung: Int
        public let keptReferenced: Int
        public let keptPinned: Int
        public let keptActive: Int
        /// Registered rows whose file is absent: an integrity failure, reported, never "fixed".
        public let missing: [SHA256Digest]
    }

    public static func plan(files: [File], mark: Mark, now: Date, grace: TimeInterval = StorageGCPlanner.grace) -> Plan {
        var candidates: [File] = []
        var young = 0
        var referenced = 0
        var pinned = 0
        var active = 0
        for file in files {
            if mark.active.contains(file.hash) {
                active += 1
            } else if mark.pinned.contains(file.hash) {
                pinned += 1
            } else if mark.registered.contains(file.hash) {
                referenced += 1
            } else if now.timeIntervalSince(file.modified) > grace {
                candidates.append(file)
            } else {
                young += 1
            }
        }
        let present = Set(files.map(\.hash))
        let missing = mark.registered.subtracting(present).sorted { $0.hex < $1.hex }
        let ordered = candidates.sorted { ($0.modified, $0.hash.hex) < ($1.modified, $1.hash.hex) }
        return Plan(
            candidates: ordered.map(\.hash), candidateBytes: ordered.reduce(0) { $0 + $1.byteLength }, keptYoung: young,
            keptReferenced: referenced, keptPinned: pinned, keptActive: active, missing: missing
        )
    }
}

/// What Catalog ▸ Optimize Catalog Storage… and the automatic sweep report (brief section 5).
public struct StorageGCReport: Sendable, Hashable, Codable {
    public var removed: Int
    public var bytes: Int64
    public var keptYoung: Int
    public var keptPinned: Int
    public var keptReferenced: Int
    public var keptActive: Int
    /// Re-checked under the writer and found referenced after all (a commit raced the plan).
    public var keptOnRecheck: Int
    /// Entries in `artifacts/` that are not `<ab>/<64 hex>` files (reported only).
    public var unexpected: Int
    /// Registered artifacts whose file is missing (reported as an integrity failure).
    public var missing: Int
    public var failures: Int

    public init(
        removed: Int = 0, bytes: Int64 = 0, keptYoung: Int = 0, keptPinned: Int = 0, keptReferenced: Int = 0, keptActive: Int = 0,
        keptOnRecheck: Int = 0, unexpected: Int = 0, missing: Int = 0, failures: Int = 0
    ) {
        self.removed = removed
        self.bytes = bytes
        self.keptYoung = keptYoung
        self.keptPinned = keptPinned
        self.keptReferenced = keptReferenced
        self.keptActive = keptActive
        self.keptOnRecheck = keptOnRecheck
        self.unexpected = unexpected
        self.missing = missing
        self.failures = failures
    }

    public var summary: String {
        let size = ByteCountText.text(bytes)
        var parts = ["Removed \(removed) unused file\(removed == 1 ? "" : "s") (\(size))"]
        if keptYoung > 0 { parts.append("kept \(keptYoung) from the last 24 hours") }
        if keptPinned > 0 { parts.append("kept \(keptPinned) in use by a backup") }
        if missing > 0 { parts.append("\(missing) recorded file\(missing == 1 ? " is" : "s are") missing (restore from a backup)") }
        if unexpected > 0 { parts.append("\(unexpected) unexpected item\(unexpected == 1 ? "" : "s") left in place") }
        if failures > 0 { parts.append("\(failures) could not be removed") }
        return parts.joined(separator: "; ") + "."
    }
}

/// Decimal byte counts for status text ("1.2 GB"), without Foundation formatters.
public enum ByteCountText {
    public static func text(_ bytes: Int64) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB"]
        var value = Double(max(0, bytes))
        var unit = 0
        while value >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        if unit == 0 { return "\(Int(value)) bytes" }
        let rounded = (value * 10).rounded() / 10
        return "\(rounded) \(units[unit])"
    }
}
