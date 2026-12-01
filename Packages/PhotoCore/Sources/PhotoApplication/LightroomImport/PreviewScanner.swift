import Foundation
import PhotoContracts
import PhotoDomain

/// The Lightroom import preview (S23a; WF-22: "preview counts … before anything is written";
/// S23 brief sections 2 and 4, pass 1). It stages a private copy of the chosen catalog, reads
/// it through a hardened read-only source in pages of at most 32 photos, and returns a report.
///
/// It **writes nothing to the TruongRoom catalog** (it has no catalog store at all) and never
/// to the Lightroom catalog: the only files it creates are its own staged copy, removed when the
/// session closes. Blocking work runs on one dedicated worker, never on the main actor.

public enum LightroomPreviewProgress: Sendable, Hashable {
    case copying
    case checking
    case counting
    case readingPhotos(done: Int, total: Int)
    case checkingFolders
}

/// Cooperative cancellation of one preview run: polled between pages and file chunks, and it
/// interrupts a running SQLite statement (the integrity check, a long aggregate).
public final class LightroomPreviewCancellation: Sendable {
    private struct State {
        var cancelled = false
        var source: (any LightroomCatalogSource)?
    }

    private let state = LockedState(State())

    public init() {}

    public var isCancelled: Bool { state.withLock { $0.cancelled } }

    public func cancel() {
        let source = state.withLock { state -> (any LightroomCatalogSource)? in
            state.cancelled = true
            return state.source
        }
        source?.interrupt()
    }

    func attach(_ source: (any LightroomCatalogSource)?) {
        state.withLock { $0.source = source }
    }

    func check(_ operation: String) throws {
        if isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "\(operation) cancelled") }
    }
}

/// Aggregates the page scan into preview entries. Pure, so it is unit-tested without a catalog.
public struct LightroomDevelopTally: Sendable {
    public static let currentProcessVersion = "15.4"
    /// PV2012 starts at 6.7; anything older is PV2003/PV2010, whose develop settings are not
    /// converted (ADR-054).
    public static let firstSupportedProcessVersion = 6.7
    /// Distinct profile or look names listed separately; the rest are summed as "Other".
    public static let maximumNames = 32

    public enum ProcessClass: Sendable, Hashable { case current, legacy, other, unknown }

    private var counts: [LightroomPreviewItem: Int] = [:]
    private var profiles: [String: Int] = [:]
    private var looks: [String: Int] = [:]
    private var aiKinds: [String: Int] = [:]
    private var outcomes: [LightroomDevelopOutcome: Int] = [:]
    private var unverified = 0
    private var unknownFields = 0
    public private(set) var photosScanned = 0

    public init() {}

    public static func processClass(_ text: String?) -> ProcessClass {
        guard let text, let value = Double(text), value.isFinite else { return .unknown }
        if value < firstSupportedProcessVersion { return .legacy }
        return text == currentProcessVersion ? .current : .other
    }

    private mutating func bump(_ item: LightroomPreviewItem, by amount: Int = 1) {
        counts[item, default: 0] += amount
    }

    public mutating func add(_ record: LightroomPhotoScanRecord, classifier: (any LightroomDevelopClassifying)?) {
        photosScanned += 1
        switch record.develop {
        case .absent:
            bump(.editsWithoutSettings)
        case .blocked:
            bump(.editsBlocked)
        case .parsed(let facts):
            bump(.editsWithSettings)
            let process = Self.processClass(facts.processVersion)
            switch process {
            case .current: break
            case .legacy: bump(.editsLegacyProcess)
            case .other: bump(.editsOtherProcess)
            case .unknown: bump(.editsUnknownProcess)
            }
            if let profile = facts.cameraProfile, !profile.isEmpty { profiles[profile, default: 0] += 1 }
            if let look = facts.lookName { looks[look, default: 0] += 1 }
            if facts.lensProfileByName { bump(.editsLensProfile) }
            if facts.hasAppliedPresetRecord { bump(.editsPresetRecord) }
            if !facts.masks.isEmpty { bump(.masksPhotos) }
            if facts.masks.contains(where: { $0.shape == .aiSelection }) { bump(.masksPhotosAI) }
            for mask in facts.masks {
                switch mask.shape {
                case .radialGradient: bump(.masksRadial)
                case .linearGradient: bump(.masksLinear)
                case .brush: bump(.masksBrush)
                case .range: bump(.masksRange)
                case .unknown: bump(.masksUnknown)
                case .aiSelection:
                    bump(.masksAI)
                    aiKinds[LightroomImportText.aiSelectionName(subType: mask.subType, subCategory: mask.subCategory, inverted: mask.inverted), default: 0] += 1
                }
            }
            if let classifier {
                // Pre-2012 process versions use other field names: unsupported without asking.
                let result = process == .legacy
                    ? LightroomDevelopClassification(outcome: .unsupported, unverifiedMappings: 0, unknownFields: 0)
                    : classifier.classify(facts.document)
                outcomes[result.outcome, default: 0] += 1
                if result.unverifiedMappings > 0 { unverified += 1 }
                if result.unknownFields > 0 { unknownFields += 1 }
            }
        }
    }

    /// Named counts, largest first; names beyond the cap are summed under `otherName`.
    static func named(_ item: LightroomPreviewItem, _ values: [String: Int], otherName: String) -> [LightroomPreviewEntry] {
        let sorted = values.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        var entries = sorted.prefix(maximumNames).map { LightroomPreviewEntry(item, name: $0.key, count: $0.value) }
        let rest = sorted.dropFirst(maximumNames).reduce(0) { $0 + $1.value }
        if rest > 0 { entries.append(LightroomPreviewEntry(item, name: otherName, count: rest)) }
        return entries
    }

    /// The develop and mask entries in display order (every unnamed item appears, zero included,
    /// so the CSV report always has the same keys).
    public func entries() -> [LightroomPreviewEntry] {
        var entries: [LightroomPreviewEntry] = []
        for item in [LightroomPreviewItem.editsWithSettings, .editsWithoutSettings, .editsBlocked, .editsLegacyProcess, .editsOtherProcess, .editsUnknownProcess] {
            entries.append(LightroomPreviewEntry(item, count: counts[item] ?? 0))
        }
        entries += Self.named(.editsCameraProfile, profiles, otherName: "Other profiles")
        entries += Self.named(.editsLook, looks, otherName: "Other looks")
        for item in [LightroomPreviewItem.editsLensProfile, .editsPresetRecord, .masksPhotos, .masksPhotosAI, .masksRadial, .masksLinear, .masksBrush, .masksRange, .masksAI] {
            entries.append(LightroomPreviewEntry(item, count: counts[item] ?? 0))
        }
        entries += Self.named(.masksAIKind, aiKinds, otherName: "Other selections")
        entries.append(LightroomPreviewEntry(.masksUnknown, count: counts[.masksUnknown] ?? 0))
        return entries
    }

    public func classification(identity: String?) -> LightroomClassificationSummary? {
        guard let identity else { return nil }
        return LightroomClassificationSummary(
            classifierIdentity: identity, outcomes: outcomes, photosWithUnverifiedMappings: unverified, photosWithUnknownFields: unknownFields
        )
    }
}

/// One finished preview: the report plus the open staged source, kept for Locate… checks until
/// the sheet closes.
public final class LightroomPreviewSession: Sendable {
    public let report: LightroomPreviewReport
    let catalogURL: URL
    let staged: LightroomStagedCatalog
    let source: any LightroomCatalogSource
    let staging: any LightroomSourceStaging
    let worker: BlockingWorker
    private let closed = LockedState(false)

    init(
        report: LightroomPreviewReport, catalogURL: URL, staged: LightroomStagedCatalog, source: any LightroomCatalogSource,
        staging: any LightroomSourceStaging, worker: BlockingWorker
    ) {
        self.report = report
        self.catalogURL = catalogURL
        self.staged = staged
        self.source = source
        self.staging = staging
        self.worker = worker
    }

    /// Checks one root's files under a folder the user chose with Locate… (`stat` only) and
    /// returns the updated row. Nothing is recorded anywhere: S23b persists root choices.
    public func locate(root: LightroomRootPreview, in folder: URL, cancellation: LightroomPreviewCancellation) async throws -> LightroomRootPreview {
        let source = self.source
        let staging = self.staging
        let record = root.root
        return try await worker.run { () throws -> LightroomRootPreview in
            let matched = try LightroomPreviewScanner.countFiles(of: record, in: folder, source: source, staging: staging, cancellation: cancellation)
            return LightroomRootPreview(
                root: record, status: .located, matchedFiles: matched.found, checkedFiles: matched.checked, decision: .useFolder,
                resolvedFolderName: folder.lastPathComponent
            )
        }
    }

    /// One photo's Lightroom history steps, decoded (names, dates and whether each step reads).
    public func historySteps(forImage idLocal: Int64) async throws -> [LightroomHistoryStepRecord] {
        let source = self.source
        return try await worker.run { try source.historySteps(forImage: idLocal) }
    }

    /// Closes the staged source and removes the staged copy. Idempotent.
    public func close() async {
        guard markClosed() else { return }
        let source = self.source
        let staging = self.staging
        let staged = self.staged
        _ = try? await worker.run {
            source.close()
            staging.removeStaging(staged)
        }
    }

    /// The same on the calling thread, for app termination (two closes and a few unlinks).
    public func closeNow() {
        guard markClosed() else { return }
        source.close()
        staging.removeStaging(staged)
    }

    /// True the first time only.
    private func markClosed() -> Bool {
        closed.withLock { value -> Bool in
            defer { value = true }
            return !value
        }
    }
}

public final class LightroomPreviewScanner: Sendable {
    public struct Services: Sendable {
        public let staging: any LightroomSourceStaging
        public let sources: any LightroomCatalogSourceFactory
        /// S22a's develop-settings classifier, once joined; nil reports "not evaluated".
        public let classifier: (any LightroomDevelopClassifying)?
        /// The app's own folder for staged copies (never inside the Lightroom catalog's folder).
        public let stagingRoot: URL
        /// Diagnostics (ADR-129 item 6(g)): every root decision of the folder phase as a neutral class — `probe` for a
        /// file system call actually made, `skip` for a candidate left offline without one. Never path text.
        public let probeObserver: (@Sendable (_ decision: String, _ probeClass: String) -> Void)?

        public init(
            staging: any LightroomSourceStaging, sources: any LightroomCatalogSourceFactory, classifier: (any LightroomDevelopClassifying)?,
            stagingRoot: URL, probeObserver: (@Sendable (_ decision: String, _ probeClass: String) -> Void)? = nil
        ) {
            self.staging = staging
            self.sources = sources
            self.classifier = classifier
            self.stagingRoot = stagingRoot
            self.probeObserver = probeObserver
        }
    }

    public static let pageSize = 32

    private let services: Services
    private let worker = BlockingWorker(label: "app.truongroom.lightroom-preview")

    public init(services: Services) {
        self.services = services
    }

    /// Removes staged copies left by an earlier launch (a crash during a preview).
    public func removeAbandonedStaging() async {
        let services = self.services
        _ = try? await worker.run { services.staging.removeAbandonedStaging(in: services.stagingRoot) }
    }

    /// Runs the preview of one chosen catalog. Throws `PhotoError`s; a refusal carries
    /// `PhotoErrorDetail.lightroomSource`. On any failure or cancellation nothing staged remains.
    public func preview(
        catalog: URL, cancellation: LightroomPreviewCancellation, progress: @escaping @Sendable (LightroomPreviewProgress) -> Void
    ) async throws -> LightroomPreviewSession {
        let services = self.services
        let worker = self.worker
        return try await worker.run {
            try LightroomPreviewScanner.scan(catalog: catalog, services: services, worker: worker, cancellation: cancellation, progress: progress)
        }
    }

    static func scan(
        catalog: URL, services: Services, worker: BlockingWorker, cancellation: LightroomPreviewCancellation,
        progress: @escaping @Sendable (LightroomPreviewProgress) -> Void
    ) throws -> LightroomPreviewSession {
        let staging = services.staging
        try cancellation.check("Lightroom preview")
        progress(.copying)
        let staged = try staging.stage(catalog: catalog, stagingRoot: services.stagingRoot, isCancelled: { cancellation.isCancelled })
        var source: (any LightroomCatalogSource)?
        var finished = false
        defer {
            cancellation.attach(nil)
            if !finished {
                source?.close()
                staging.removeStaging(staged)
            }
        }
        progress(.checking)
        let opened = try services.sources.open(staged)
        source = opened
        cancellation.attach(opened)
        try cancellation.check("Lightroom preview")
        guard try opened.passesIntegrityCheck() else {
            throw PhotoError(.integrityFailure, detail: .lightroomSource(.damaged), safeDiagnostic: "the staged Lightroom catalog failed quick_check")
        }

        progress(.counting)
        var entries = try opened.organizationCounts()
        let rootRecords = try opened.roots()
        let total = entries.first { $0.item == .photosTotal }?.count ?? 0

        var tally = LightroomDevelopTally()
        var after = Int64.min
        progress(.readingPhotos(done: 0, total: total))
        while true {
            try cancellation.check("Lightroom preview")
            let page = try opened.photoPage(after: after, limit: pageSize)
            guard let last = page.last else { break }
            for record in page { tally.add(record, classifier: services.classifier) }
            after = last.id
            progress(.readingPhotos(done: tally.photosScanned, total: max(total, tally.photosScanned)))
        }
        entries = Self.merge(organization: entries, develop: tally.entries())

        progress(.checkingFolders)
        let catalogFolder = catalog.deletingLastPathComponent()
        // ADR-129 item 6(e): the mounted-volume list is read once for every root; a root whose volume is not mounted
        // (or is an automounter / network volume) is offline without any file system call on its path.
        let volumes = staging.mountedVolumes()
        // ADR-129 item 6(g): a recorded root inside a privacy-protected location is looked at only when the app already
        // holds access (the catalog folder the user chose is granted for its next-to-catalog roots).
        let access = staging.recordedPathAccess().granting(catalogFolder.path(percentEncoded: false))
        var roots: [LightroomRootPreview] = []
        for record in rootRecords {
            try cancellation.check("Lightroom preview")
            roots.append(try Self.resolve(
                record, catalogFolder: catalogFolder, source: opened, staging: staging, volumes: volumes, access: access,
                cancellation: cancellation, observer: services.probeObserver
            ))
        }

        let filesAfter = try staging.currentSourceFiles(catalog: catalog, like: staged, isCancelled: { cancellation.isCancelled })
        let report = LightroomPreviewReport(
            catalogFileName: staged.catalogFileName, version: opened.version, openMode: staged.openMode, sourceFiles: staged.sourceFiles,
            sourceFilesAfter: filesAfter, entries: entries, roots: roots, skippedFamilies: opened.skippedFamilies,
            classification: tally.classification(identity: services.classifier?.classifierIdentity)
        )
        finished = true
        return LightroomPreviewSession(report: report, catalogURL: catalog, staged: staged, source: opened, staging: staging, worker: worker)
    }

    /// Family order of the report: the reader's organization entries, with the develop and mask
    /// entries placed before the history totals and the "not imported" list.
    static func merge(organization: [LightroomPreviewEntry], develop: [LightroomPreviewEntry]) -> [LightroomPreviewEntry] {
        var merged: [LightroomPreviewEntry] = []
        for family in LightroomPreviewFamily.allCases {
            if family == .edits {
                merged += develop.filter { $0.item.family == .edits }
            } else if family == .masks {
                merged += develop.filter { $0.item.family == .masks }
            }
            merged += organization.filter { $0.item.family == family }
        }
        return merged
    }

    /// Where a root's folder is on this Mac: at the recorded path, or at
    /// `relativePathFromCatalog` next to the chosen catalog (the catalog moved with its photos);
    /// otherwise not found (the user may locate it, import offline or skip).
    static func resolve(
        _ record: LightroomRootRecord, catalogFolder: URL, source: any LightroomCatalogSource, staging: any LightroomSourceStaging,
        volumes: MountedVolumeSnapshot, access: RecordedPathAccess, cancellation: LightroomPreviewCancellation,
        observer: (@Sendable (String, String) -> Void)? = nil
    ) throws -> LightroomRootPreview {
        for (status, folder, probeClass) in candidates(record, catalogFolder: catalogFolder, volumes: volumes, access: access, observer: observer) {
            guard !staging.refusesFolder(at: folder) else { observer?("skip", "refused-location"); continue }
            observer?("probe", probeClass)
            guard staging.folderExists(at: folder) else { continue }
            let matched = try countFiles(of: record, in: folder, source: source, staging: staging, cancellation: cancellation)
            return LightroomRootPreview(
                root: record, status: status, matchedFiles: matched.found, checkedFiles: matched.checked, decision: .useFolder,
                resolvedFolderName: folder.lastPathComponent
            )
        }
        return LightroomRootPreview(root: record, status: .notFound, decision: .importOffline)
    }

    /// The folders a root may be at, in order, keeping only those whose volume is mounted and local
    /// (``MountedVolumeSnapshot/allowsProbe(atPath:)``; ADR-129 item 6(e)). Both candidates are built and normalized
    /// lexically: `standardizedFileURL` may consult the file system, which an unmounted volume must never see.
    static func candidates(
        _ record: LightroomRootRecord, catalogFolder: URL, volumes: MountedVolumeSnapshot, access: RecordedPathAccess,
        observer: (@Sendable (String, String) -> Void)? = nil
    ) -> [(LightroomRootStatus, URL, String)] {
        var paths: [(LightroomRootStatus, String)] = []
        if record.absolutePath.hasPrefix("/"), let path = MountedVolumeSnapshot.lexicallyNormalized(record.absolutePath) {
            paths.append((.foundAtRecordedPath, path))
        }
        if let relative = record.relativePathFromCatalog, !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0"),
           let path = MountedVolumeSnapshot.lexicallyNormalized(catalogFolder.path(percentEncoded: false) + "/" + relative) {
            paths.append((.foundNextToCatalog, path))
        }
        var allowed: [(LightroomRootStatus, URL, String)] = []
        for (status, path) in paths {
            guard volumes.allowsProbe(atPath: path) else { observer?("skip", "unmounted-or-network"); continue }
            let decision = access.decision(forPath: path)
            guard decision.allowed else { observer?("skip", decision.probeClass); continue }
            allowed.append((status, URL(fileURLWithPath: path, isDirectory: true), decision.probeClass))
        }
        return allowed
    }

    /// Pages through a root's file records and counts those that exist under `folder`.
    static func countFiles(
        of record: LightroomRootRecord, in folder: URL, source: any LightroomCatalogSource, staging: any LightroomSourceStaging,
        cancellation: LightroomPreviewCancellation
    ) throws -> (found: Int, checked: Int) {
        var found = 0
        var checked = 0
        var after = Int64.min
        while true {
            try cancellation.check("Lightroom folder check")
            let page = try source.filePage(inRoot: record.id, after: after, limit: pageSize)
            guard let last = page.last else { break }
            let safe = page.map(\.relativePath).filter { ImportPaths.isSafeRelativePath($0) }
            checked += safe.count
            found += staging.existingFileCount(in: folder, relativePaths: safe)
            after = last.id
        }
        return (found, checked)
    }
}
