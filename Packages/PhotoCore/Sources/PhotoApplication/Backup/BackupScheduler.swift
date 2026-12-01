import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// Key-value access to the app's own preferences (the composition root wires UserDefaults or the
/// UI-test suite). Per-catalog values are keyed by catalog ID; nothing here is a path.
@MainActor
public struct BackupPreferenceAccess {
    public let read: (String) -> Any?
    public let write: (String, Any?) -> Void

    public init(read: @escaping (String) -> Any?, write: @escaping (String, Any?) -> Void) {
        self.read = read
        self.write = write
    }

    static let lastDestinationKey = "TRBackupLastDestinationBookmark"
    static func snoozeKey(_ id: CatalogID) -> String { "TRBackupSnoozedUntil.\(id)" }
    static func unbackedKey(_ id: CatalogID) -> String { "TRBackupUnbackedSince.\(id)" }

    func date(_ key: String) -> Date? { (read(key) as? Double).map { Date(timeIntervalSince1970: $0) } }
    func setDate(_ date: Date?, _ key: String) { write(key, date?.timeIntervalSince1970) }
}

/// The main-actor face of catalog backups (S05b brief sections 2.7 and 7; ADR-043): status for
/// the toolbar chip, the overdue/failure banner (dismiss snoozes it 24 h), Back Up Now, Cancel,
/// destination and settings changes, the automatic run when overdue and idle, and Optimize
/// Catalog Storage…. Work happens in ``BackupRunner`` and ``StorageOptimizer``; nothing here
/// blocks editing or quitting (quit cancels a running backup and waits only for its current
/// step).
@MainActor
@Observable
public final class BackupScheduler {
    public enum Activity: Sendable, Hashable {
        case idle
        case running(backupID: BackupID?, phase: BackupRunner.Phase, fraction: Double, reason: BackupReason)
        case optimizing
    }

    public enum BannerAction: String, Sendable, Hashable {
        case backUpNow, settings, chooseAgain, showInFinder, retry, chooseLocation
        public var title: String {
            switch self {
            case .backUpNow: "Back Up Now"
            case .settings: "Settings…"
            case .chooseAgain: "Choose Again…"
            case .showInFinder: "Show in Finder"
            case .retry: "Retry"
            case .chooseLocation: "Choose Location…"
            }
        }
    }

    public struct Banner: Sendable, Hashable {
        public enum Kind: String, Sendable, Hashable { case overdue, noDestination, unavailable, failed }
        public let kind: Kind
        public let message: String
        public let actions: [BannerAction]
        /// The failure code (`failed`/`unavailable`), for the accessibility value.
        public let code: PhotoErrorCode?
    }

    @MainActor
    public struct Dependencies {
        public let runner: BackupRunner
        public let optimizer: StorageOptimizer
        public let files: any BackupDestinationAccess
        public let bookmarks: any SourceAccess
        public let preferences: BackupPreferenceAccess
        /// UI-test runs only (C-8, `-TRBackupClockOffsetHours`): shifts the clock of the overdue
        /// predicate and the snooze, nothing else. Zero in normal use.
        public let overdueClockOffset: TimeInterval
        /// True when no edit is pending and no import or export job runs (idle input).
        public let isQuiet: @MainActor () -> Bool
        /// The storage cleanup gate (the edit committer drained, no failure): in-memory hashes, or nil.
        public let cleanupGate: @MainActor () async -> Set<SHA256Digest>?

        public init(
            runner: BackupRunner, optimizer: StorageOptimizer, files: any BackupDestinationAccess, bookmarks: any SourceAccess,
            preferences: BackupPreferenceAccess, overdueClockOffset: TimeInterval = 0, isQuiet: @escaping @MainActor () -> Bool,
            cleanupGate: @escaping @MainActor () async -> Set<SHA256Digest>?
        ) {
            self.runner = runner
            self.optimizer = optimizer
            self.files = files
            self.bookmarks = bookmarks
            self.preferences = preferences
            self.overdueClockOffset = overdueClockOffset
            self.isQuiet = isQuiet
            self.cleanupGate = cleanupGate
        }
    }

    // MARK: Observable state

    public private(set) var activity: Activity = .idle
    public private(set) var banner: Banner?
    public private(set) var settings: BackupSettings?
    public private(set) var sameVolumeWarning = false
    /// Review F1: a one-line note when the destination's volume gives weaker guarantees than APFS
    /// (not journaled, no full flush), from the write probe; nil otherwise.
    public private(set) var destinationNote: String?
    /// The destination volume the last probe measured (evidence and the Settings note).
    public private(set) var destinationVolume: BackupVolumeCapabilities?
    public private(set) var history: [BackupRunRecord] = []
    public private(set) var lastOutcome: BackupRunner.Outcome?
    public private(set) var lastFailure: PhotoError?
    /// A nonmodal note ("Catalog backed up (verified)"), cleared by the UI.
    public private(set) var notice: String?
    /// The last storage cleanup report.
    public private(set) var lastCleanup: StorageGCReport?
    /// Backups are possible: a writable schema-5 catalog is open.
    public private(set) var isAvailable = false
    /// Back Up Now arrived after a run finished but while its task still reloads and runs the
    /// post-backup storage cleanup: one request waits and starts when that task ends.
    public private(set) var isBackupQueued = false

    @ObservationIgnored public var onEvent: ((String, [String: String]) -> Void)?
    @ObservationIgnored let dependencies: Dependencies
    @ObservationIgnored private var store: (any BackupCatalogStore)?
    @ObservationIgnored private var summary: CatalogSummary?
    @ObservationIgnored private var package: CatalogPackagePaths?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var runToken: UUID?
    @ObservationIgnored private var cancellation: BackupCancellation?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var lastActivity = Date()
    @ObservationIgnored private var lastAutomaticFailure: Date?
    @ObservationIgnored private var generation = 0
    /// A storage cleanup is in flight in this scheduler (the catalog-open, post-backup and menu
    /// sweeps can overlap); a second one is refused before it touches `activity`.
    @ObservationIgnored private var cleanupInFlight = false

    public static let idleSeconds: TimeInterval = 60
    public static let tickSeconds: TimeInterval = 30
    public static let snoozeSeconds: TimeInterval = 24 * 3600
    /// After an automatic run fails, the next automatic attempt waits this long (explicit runs never wait).
    public static let automaticRetrySeconds: TimeInterval = 3600

    public init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// `backup state=<idle|running|optimizing|complete|failed> …` for the XCUITest ledger (brief 7.2).
    public var accessibilityValue: String {
        switch activity {
        case .running(let id, let phase, let fraction, let reason):
            return "backup state=running id=\(id.map { "\($0)" } ?? "pending") phase=\(phase.rawValue) progress=\(Int(fraction * 100)) reason=\(reason.rawValue)"
        case .optimizing:
            return "backup state=optimizing" + (isBackupQueued ? " queued=1" : "")
        case .idle:
            if let lastFailure { return "backup state=failed code=\(lastFailure.code.rawValue)" }
            if let lastOutcome {
                return "backup state=complete id=\(lastOutcome.backupID) seq=\(lastOutcome.sourceSequence)"
                    + (lastOutcome.resumed ? " resumed=1" : "")
            }
            return "backup state=idle"
        }
    }

    /// The chip's text ("Backing up… 42%"), or nil when there is nothing to show.
    public var chipText: String? {
        switch activity {
        case .running(_, let phase, let fraction, _):
            let percent = Int((fraction * 100).rounded())
            switch phase {
            case .verifying: return "Verifying backup…"
            case .retention, .finishing: return "Finishing backup…"
            default: return "Backing up… \(percent)%"
            }
        case .optimizing: return isBackupQueued ? "Optimizing storage… (backup queued)" : "Optimizing storage…"
        case .idle: return isBackupQueued ? "Backup queued…" : notice
        }
    }

    public var isRunning: Bool {
        if case .running = activity { return true }
        return false
    }

    // MARK: Catalog lifecycle

    /// The open catalog changed (nil when closed). Settings and history load; at a writable
    /// open a crashed run is settled (resumed or abandoned) right away (section 2.5).
    public func catalogChanged(store: (any BackupCatalogStore)?, summary: CatalogSummary?, package: CatalogPackagePaths?) {
        generation += 1
        cancellation?.cancel()
        self.store = store
        self.summary = summary
        self.package = package
        settings = nil
        history = []
        banner = nil
        notice = nil
        lastFailure = nil
        lastOutcome = nil
        isBackupQueued = false
        sameVolumeWarning = false
        isAvailable = store != nil && summary?.mode.isWritable == true
        lastActivity = Date()
        ticker?.cancel()
        guard isAvailable else { return }
        let current = generation
        Task { @MainActor in
            await self.reload()
            guard current == self.generation else { return }
            if let store, let row = try? await store.runningBackup(), self.settings?.destinationBookmark != nil {
                self.event("backupResumeAtOpen", ["backup": row.backupID.description])
                self.start(reason: row.reason == .scheduled ? .scheduled : .manual)
            }
            await self.evaluate()
            // The storage cleanup at writable open (brief section 5), after launch recovery: the
            // gate refuses while any edit (a recovery included) is pending; pins protect a backup.
            if self.running == nil, current == self.generation {
                try? await Task.sleep(for: .seconds(5))
                if current == self.generation { await self.optimizeStorage(automatic: true) }
            }
        }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.tickSeconds))
                guard let self, current == self.generation else { return }
                await self.evaluate()
            }
        }
    }

    /// Editing, imports and other work count as activity (the automatic run waits for 60 s idle).
    public func noteActivity() {
        lastActivity = Date()
    }

    /// Reloads settings, history and the same-volume warning.
    public func reload() async {
        guard let store else { return }
        do {
            let loaded = try await store.backupSettings()
            settings = loaded
            history = try await store.backupRuns(limit: 20)
            sameVolumeWarning = false
            destinationNote = nil
            destinationVolume = nil
            if loaded.destinationBookmark != nil, let package, let resolved = try? resolveDestination(loaded) {
                if let assessment = try? dependencies.files.assess(destination: resolved.0, catalogPackage: package.packageURL) {
                    noteAssessment(assessment)
                }
                resolved.1.end()
            }
        } catch {
            event("backupSettingsUnreadable", ["code": (error as? PhotoError)?.code.rawValue ?? "error"])
        }
    }

    // MARK: Commands

    public func backUpNow() {
        noteActivity()
        // The previous run finished (complete or failed) but its task still reloads and runs the
        // post-backup cleanup, so `start` would refuse; queue one request rather than drop it.
        if running != nil, !isRunning, isAvailable {
            if !isBackupQueued {
                isBackupQueued = true
                event("backupQueued", ["activity": accessibilityValue])
            }
            return
        }
        start(reason: .manual)
    }

    public func cancelBackup() {
        isBackupQueued = false
        cancellation?.cancel()
    }

    /// Quit / catalog close: cancels a running backup and waits until it stopped (its snapshot
    /// read ends within one 256-page step), so the closing WAL checkpoint can run (C-17).
    public func cancelForClose() async {
        isBackupQueued = false
        cancellation?.cancel()
        await running?.value
    }

    public func dismissBanner() {
        guard let summary else { return }
        dependencies.preferences.setDate(overdueNow().addingTimeInterval(Self.snoozeSeconds), BackupPreferenceAccess.snoozeKey(summary.catalogID))
        event("backupBannerSnoozed", ["kind": banner?.kind.rawValue ?? ""])
        banner = nil
    }

    public func dismissNotice() {
        notice = nil
    }

    /// Assesses and stores a destination folder chosen in the open panel (security-scoped).
    /// Returns the refusal or failure, or nil when stored.
    public func chooseDestination(_ url: URL) async -> PhotoError? {
        guard let store, let summary, summary.mode.isWritable else {
            return PhotoError(.permissionDenied, detail: .readOnlyCatalog, safeDiagnostic: "backup settings need a writable catalog")
        }
        do {
            let assessment = try dependencies.files.assess(destination: url, catalogPackage: package?.packageURL)
            if case .refused(let refusal) = assessment.verdict {
                event("backupDestinationRefused", ["refusal": refusal.rawValue])
                return PhotoError(.unsupportedOperation, detail: .backupDestinationRefused(refusal), safeDiagnostic: "backup destination refused (\(refusal.rawValue))")
            }
            let bookmark = try dependencies.bookmarks.makeBookmark(for: url, readOnly: false)
            var updated: BackupSettings
            if let settings { updated = settings } else { updated = try await store.backupSettings() }
            updated.destinationBookmark = bookmark.data
            updated.destinationDisplay = Self.displayName(url)
            try await store.saveBackupSettings(updated, commandID: CommandID())
            dependencies.preferences.write(BackupPreferenceAccess.lastDestinationKey, bookmark.data)
            noteAssessment(assessment)
            event("backupDestinationChosen", [
                "sameVolume": sameVolumeWarning ? "1" : "0", "volumeFormat": assessment.volume?.format ?? "unknown",
                "exclusiveRename": assessment.volume.map { $0.exclusiveRename ? "1" : "0" } ?? "?",
                "hardLinks": assessment.volume.map { $0.hardLinks ? "1" : "0" } ?? "?",
                "lockedFileModes": assessment.volume.map { $0.lockedFileModes ? "1" : "0" } ?? "?",
                "journaled": assessment.volume.map { $0.journaled ? "1" : "0" } ?? "?",
            ])
            await reload()
            lastFailure = nil
            await evaluate()
            return nil
        } catch {
            return BackupRunner.typed(error)
        }
    }

    /// Adopts a destination used for a pre-migration backup when the catalog has none yet.
    public func adoptDestinationIfUnset(bookmark: Data, display: String) async {
        guard let store, settings?.destinationBookmark == nil else { return }
        do {
            var updated: BackupSettings
            if let settings { updated = settings } else { updated = try await store.backupSettings() }
            updated.destinationBookmark = bookmark
            updated.destinationDisplay = display
            try await store.saveBackupSettings(updated, commandID: CommandID())
            await reload()
        } catch {
            event("backupDestinationAdoptFailed", ["code": BackupRunner.typed(error).code.rawValue])
        }
    }

    public func updateSettings(triggerMode: BackupTriggerMode, overdueAfterHours: Int, retention: BackupRetentionPolicy) async -> PhotoError? {
        guard let store, var updated = settings else {
            return PhotoError(.invalidInput, safeDiagnostic: "no backup settings are loaded")
        }
        guard (1...BackupSettings.maximumOverdueHours).contains(overdueAfterHours) else {
            return PhotoError(.invalidInput, safeDiagnostic: "the overdue threshold must be 1...8760 hours")
        }
        guard updated.triggerMode != triggerMode || updated.overdueAfterHours != overdueAfterHours || updated.retention != retention else {
            return nil
        }
        updated.triggerMode = triggerMode
        updated.overdueAfterHours = overdueAfterHours
        updated.retention = retention
        do {
            try await store.saveBackupSettings(updated, commandID: CommandID())
            await reload()
            await evaluate()
            return nil
        } catch {
            return BackupRunner.typed(error)
        }
    }

    /// The app-level last-used destination (C-4), for a migration of an older catalog.
    public func lastUsedDestination() -> (url: URL, display: String, bookmark: Data, scope: any ScopedSourceAccess)? {
        guard let data = dependencies.preferences.read(BackupPreferenceAccess.lastDestinationKey) as? Data,
              let resolved = try? dependencies.bookmarks.resolve(SourceBookmark(data: data, readOnly: false))
        else { return nil }
        let scope = dependencies.bookmarks.beginScopedAccess(to: resolved.url)
        return (resolved.url, Self.displayName(resolved.url), resolved.refreshed?.data ?? data, scope)
    }

    /// The policy verdict on a folder (the migration flow checks a chosen folder before using it).
    public func assessDestination(_ url: URL, catalogPackage: URL?) -> Result<BackupDestinationAssessment, PhotoError> {
        do {
            return .success(try dependencies.files.assess(destination: url, catalogPackage: catalogPackage))
        } catch {
            return .failure(BackupRunner.typed(error))
        }
    }

    /// The folder Show in Finder reveals: the run's set when it exists, else the catalog's chain
    /// folder, else the destination. Nil when the destination is unavailable.
    public func revealURL(for record: BackupRunRecord?) -> URL? {
        guard let settings, let summary, let resolved = try? resolveDestination(settings) else { return nil }
        defer { resolved.1.end() }
        guard let chain = (try? dependencies.files.chain(in: resolved.0, catalogID: summary.catalogID, catalogName: summary.displayName,
                                                          create: false)) ?? nil
        else { return resolved.0 }
        if let record, let name = BackupSetName(parsing: record.setName) {
            let set = chain.setFolder(name)
            if FileManager.default.fileExists(atPath: set.path(percentEncoded: false)) { return set }
        }
        return chain.chain
    }

    /// Records a destination chosen during a migration as the app-level default.
    public func rememberDestination(_ url: URL) -> Data? {
        guard let bookmark = try? dependencies.bookmarks.makeBookmark(for: url, readOnly: false) else { return nil }
        dependencies.preferences.write(BackupPreferenceAccess.lastDestinationKey, bookmark.data)
        return bookmark.data
    }

    /// Catalog ▸ Optimize Catalog Storage… (and the automatic sweep after open and backup).
    @discardableResult
    public func optimizeStorage(automatic: Bool = false) async -> Result<StorageGCReport, PhotoError> {
        guard let store, let package, isAvailable else {
            return .failure(PhotoError(.permissionDenied, detail: .readOnlyCatalog, safeDiagnostic: "storage cleanup needs a writable catalog"))
        }
        // One cleanup at a time: the catalog-open sweep can overlap the post-backup one. The
        // second is refused here, before it touches `activity`, so it cannot end the first one's
        // `.optimizing` while that one still works (the optimizer actor refuses it too).
        guard !cleanupInFlight else {
            let refused = PhotoError(.resourceUnavailable, safeDiagnostic: "storage cleanup is already running")
            event("storageCleanupFailed", ["code": refused.code.rawValue])
            return .failure(refused)
        }
        cleanupInFlight = true
        defer { cleanupInFlight = false }
        guard let active = await dependencies.cleanupGate() else {
            return .failure(PhotoError(.resourceUnavailable, safeDiagnostic: "edits are still being saved; storage cleanup waits"))
        }
        // Only the cleanup that entered `.optimizing` restores `.idle` (a run that started
        // meanwhile keeps its `.running`).
        var ownsActivity = false
        if case .idle = activity {
            activity = .optimizing
            ownsActivity = true
        }
        defer { if ownsActivity, case .optimizing = activity { activity = .idle } }
        do {
            let report = try await dependencies.optimizer.optimize(store: store, package: package, active: active)
            lastCleanup = report
            event("storageCleanup", [
                "automatic": automatic ? "1" : "0", "removed": "\(report.removed)", "bytes": "\(report.bytes)", "keptYoung": "\(report.keptYoung)",
                "keptPinned": "\(report.keptPinned)", "keptReferenced": "\(report.keptReferenced)", "missing": "\(report.missing)",
                "unexpected": "\(report.unexpected)", "keptOnRecheck": "\(report.keptOnRecheck)",
            ])
            return .success(report)
        } catch {
            let typed = BackupRunner.typed(error)
            event("storageCleanupFailed", ["code": typed.code.rawValue])
            return .failure(typed)
        }
    }

    // MARK: Runs

    private func start(reason: BackupReason) {
        guard running == nil, let store, let summary, let package, isAvailable else { return }
        guard let settings, settings.destinationBookmark != nil else {
            banner = Banner(kind: .noDestination, message: "Choose where to back up this catalog", actions: [.chooseLocation], code: nil)
            event("backupNoDestination", [:])
            return
        }
        let resolved: (URL, any ScopedSourceAccess)
        do {
            resolved = try resolveDestination(settings)
            let assessment = try dependencies.files.assess(destination: resolved.0, catalogPackage: package.packageURL)
            if case .refused(let refusal) = assessment.verdict {
                resolved.1.end()
                // A folder that is gone (an unplugged disk) is "unavailable", not a policy refusal.
                if refusal == .notAFolder {
                    throw PhotoError(.sourceUnavailable, safeDiagnostic: "the backup location is not available")
                }
                throw PhotoError(.unsupportedOperation, detail: .backupDestinationRefused(refusal), safeDiagnostic: "backup destination refused")
            }
        } catch {
            let typed = BackupRunner.typed(error)
            failed(typed, reason: reason)
            return
        }
        let cancel = BackupCancellation()
        cancellation = cancel
        isBackupQueued = false
        lastFailure = nil
        notice = nil
        activity = .running(backupID: nil, phase: .preparing, fraction: 0, reason: reason)
        event("backupStarted", ["reason": reason.rawValue])
        let request = BackupRunner.Request(
            catalogID: summary.catalogID, catalogName: summary.displayName, package: package, destination: resolved.0,
            destinationDisplay: settings.destinationDisplay ?? Self.displayName(resolved.0), reason: reason
        )
        let runner = dependencies.runner
        let scope = resolved.1
        let current = generation
        let token = UUID()
        runToken = token
        running = Task { @MainActor in
            defer {
                scope.end()
                if self.runToken == token {
                    self.running = nil
                    self.runToken = nil
                    self.cancellation = nil
                }
                // A Back Up Now that arrived during this task's tail starts now (for the catalog
                // open now: a catalog change or close clears the request).
                if self.running == nil, self.isBackupQueued {
                    self.isBackupQueued = false
                    self.start(reason: .manual)
                }
            }
            do {
                let outcome = try await runner.run(request, store: store, cancel: cancel) { step in
                    Task { @MainActor in self.progressed(step, reason: reason) }
                }
                guard current == self.generation else { return }
                await self.completed(outcome)
            } catch {
                guard current == self.generation else { return }
                self.failed(BackupRunner.typed(error), reason: reason)
                await self.reload()
            }
        }
    }

    /// "14:05" in the user's locale.
    static func shortTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private func noteAssessment(_ assessment: BackupDestinationAssessment) {
        sameVolumeWarning = assessment.verdict == .allowedSameVolume
        destinationVolume = assessment.volume
        destinationNote = assessment.volume.flatMap(BackupFailureText.destinationNote)
    }

    private func progressed(_ step: BackupRunner.Progress, reason: BackupReason) {
        guard case .running(let id, _, _, _) = activity else { return }
        activity = .running(backupID: id, phase: step.phase, fraction: step.fraction, reason: reason)
    }

    private func completed(_ outcome: BackupRunner.Outcome) async {
        activity = .idle
        lastOutcome = outcome
        lastFailure = nil
        lastAutomaticFailure = nil
        banner = nil
        // Review F5: the note says when, so it never reads as current after later edits.
        notice = "Catalog backed up (verified) at " + Self.shortTime(outcome.finishedAt)
        if let summary {
            dependencies.preferences.setDate(nil, BackupPreferenceAccess.unbackedKey(summary.catalogID))
        }
        event("backupCompleted", [
            "backup": outcome.backupID.description, "sequence": "\(outcome.sourceSequence)", "artifacts": "\(outcome.artifactCount)",
            "linked": "\(outcome.linked)", "copied": "\(outcome.copied)", "bytes": "\(outcome.databaseBytes + outcome.artifactBytes)",
            "resumed": outcome.resumed ? "1" : "0", "retired": "\(outcome.retired.count)", "unverifiedSets": "\(outcome.unverifiedSets.count)",
            "reconciled": outcome.reconciled.joined(separator: "; "),
        ])
        await reload()
        await optimizeStorage(automatic: true)
    }

    private func failed(_ error: PhotoError, reason: BackupReason) {
        activity = .idle
        lastFailure = error.code == .cancelled ? nil : error
        if reason == .scheduled { lastAutomaticFailure = Date() }
        event("backupFailed", ["code": error.code.rawValue, "reason": reason.rawValue, "diagnostic": error.safeDiagnostic])
        switch error.code {
        case .cancelled:
            notice = "Backup cancelled"
        case .sourceUnavailable, .permissionDenied:
            banner = Banner(kind: .unavailable, message: BackupFailureText.message(for: error.code, detail: error.detail),
                            actions: [.chooseAgain], code: error.code)
        case .unsupportedOperation:
            banner = Banner(kind: .unavailable, message: BackupFailureText.message(for: error.code, detail: error.detail),
                            actions: [.chooseAgain], code: error.code)
        case .diskFull:
            banner = Banner(kind: .failed, message: BackupFailureText.message(for: error.code), actions: [.showInFinder, .retry], code: error.code)
        default:
            banner = Banner(kind: .failed, message: BackupFailureText.message(for: error.code, detail: error.detail), actions: [.retry, .settings],
                            code: error.code)
        }
    }

    /// The overdue predicate, the banner and the automatic run (every 30 s and after changes).
    public func evaluate() async {
        guard let store, let summary, isAvailable, let settings else { return }
        let now = overdueNow()
        let committed: CatalogSequence
        let newest: BackupRunRecord?
        do {
            committed = try await store.committedSequence()
            newest = try await store.newestCompleteBackup()
        } catch {
            return
        }
        let unbackedKey = BackupPreferenceAccess.unbackedKey(summary.catalogID)
        var since = dependencies.preferences.date(unbackedKey)
        if newest == nil, committed.rawValue > 0, since == nil {
            since = now
            dependencies.preferences.setDate(now, unbackedKey)
        }
        let state = OverduePolicy.evaluate(OverduePolicy.Input(
            now: now, newestComplete: newest.map { (time: $0.finishedAt ?? $0.startedAt, sourceSequence: $0.sourceSequence) },
            committedSequence: committed.rawValue,
            unbackedChangesSince: since, overdueAfterHours: settings.overdueAfterHours
        ))
        let snoozed = dependencies.preferences.date(BackupPreferenceAccess.snoozeKey(summary.catalogID)).map { $0 > now } ?? false
        guard case .overdue(_, let age) = state else {
            if banner?.kind == .overdue || banner?.kind == .noDestination { banner = nil }
            return
        }
        if !snoozed, banner == nil || banner?.kind == .overdue {
            let actions: [BannerAction] = settings.destinationBookmark == nil ? [.chooseLocation, .settings] : [.backUpNow, .settings]
            let next = Banner(kind: .overdue, message: BackupFailureText.overdue(age: age), actions: actions, code: nil)
            if banner != next {
                banner = next
                event("backupOverdue", ["age": age.map { "\(Int($0))" } ?? "none", "message": next.message])
            }
        }
        // The automatic run (ADR-043 item 1): overdue, idle for 60 s, nothing pending, not
        // shortly after an automatic failure, and a destination set.
        guard settings.triggerMode == .overdueIdle, running == nil, settings.destinationBookmark != nil,
              Date().timeIntervalSince(lastActivity) >= Self.idleSeconds, dependencies.isQuiet()
        else { return }
        if let lastAutomaticFailure, Date().timeIntervalSince(lastAutomaticFailure) < Self.automaticRetrySeconds { return }
        start(reason: .scheduled)
    }

    // MARK: Helpers

    func overdueNow() -> Date {
        Date().addingTimeInterval(dependencies.overdueClockOffset)
    }

    private func resolveDestination(_ settings: BackupSettings) throws -> (URL, any ScopedSourceAccess) {
        guard let data = settings.destinationBookmark else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "no backup destination is set")
        }
        let resolved = try dependencies.bookmarks.resolve(SourceBookmark(data: data, readOnly: false))
        return (resolved.url, dependencies.bookmarks.beginScopedAccess(to: resolved.url))
    }

    static func displayName(_ url: URL) -> String {
        let name = url.lastPathComponent
        let cleaned = name.replacingOccurrences(of: "/", with: "-")
        return cleaned.isEmpty ? "Backup folder" : String(cleaned.prefix(255))
    }

    private func event(_ kind: String, _ fields: [String: String]) {
        onEvent?(kind, fields)
    }
}
