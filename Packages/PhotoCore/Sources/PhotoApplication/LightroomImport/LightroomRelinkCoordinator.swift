import Foundation
import PhotoContracts
import PhotoDomain

/// Progress of a relink check (files looked at, of all).
public struct LightroomRelinkProgress: Sendable, Hashable {
    public let checked: Int
    public let total: Int

    public init(checked: Int, total: Int) {
        self.checked = checked
        self.total = total
    }
}

/// What a relink did, re-read from the acknowledgements.
public struct LightroomRelinkSummary: Sendable, Hashable {
    public var relinked = 0
    public var merged = 0
    /// Not offline any more, an identity that is not proven and not confirmed, a recipe that cannot be
    /// re-encoded, or a file that is another photo's changed original (decided again in the transaction).
    public var skipped = 0
    /// Changed on disk between the check and the relink (size, time or place): not relinked.
    public var changedSinceCheck = 0
    /// Candidates needing confirmation that were not ticked, files not found, unreadable or already taken.
    public var notApplied = 0
    /// Variants re-created by merges, old → new (the UI reloads them).
    public var mergedVariants: [VariantID: VariantID] = [:]
    /// The assets that are online now (the UI reloads their variants).
    public var relinkedAssets: [AssetID] = []
    /// The relink report: one line per candidate of the plan, saying what happened and how each binding
    /// was decided (``LightroomRelinkReportLine``). Lines of committed windows come from the catalog's
    /// recorded results.
    public var report: [LightroomRelinkReportLine] = []

    public init() {}

    /// Bindings made without asking (every fact matched), and bindings the user confirmed.
    public var automatic: Int { report.filter { ($0.outcome == .relinked || $0.outcome == .merged) && $0.decidedBy == .automatic }.count }
    public var confirmedByUser: Int { report.filter { ($0.outcome == .relinked || $0.outcome == .merged) && $0.decidedBy == .user }.count }
}

/// Relinks offline originals of imported Lightroom photos (S23c; S23 brief section 10; ADR-050.3;
/// C23-13), and reads what *Remove Imported Photos…* removes.
///
/// 1. **Check** (nothing written): the user points at a folder — *Locate Folder…* for a Lightroom
///    root (files matched by their path under the root) or Photo ▸ *Locate Original…* for one photo
///    (its file name, or its path, in the chosen folder). Every candidate file is read once through
///    a read-only handle: size, time, location key and SHA-256, and its metadata. The file is this
///    photo's original only when its name, its pixel size (either orientation of the sides) **and its
///    capture time, to the second,** equal Lightroom's, and its camera model where both sides have
///    one (``LightroomRelinkIdentity``: with one camera every photo has the same size, and a relink is
///    permanent). Anything else (a size that differs or cannot be read, a capture time that differs
///    or is missing on either side) is listed as needing the user's confirmation with both values
///    shown, unticked. A file whose bytes equal a catalogued photo is shown as "added as a new version
///    of IMG_x" (ADR-050.3); a file that is another photo's changed original is not relinked.
/// 2. **Relink**: the proven candidates and the ticked ones in windows of ≤32, each one writer
///    transaction (``LightroomRelinkStore/commitLightroomRelink(_:)``), after a light re-check that
///    the file did not change since step 1. The transaction decides each identity again from the
///    catalog's rows and records how it was decided. The located folder becomes a read-only Add source.
///
/// Relinking is not an undo step (like Locate Missing Folder); a merge's tombstones are a Library op
/// that is not on the undo list (proposed ADR-074). Nothing is written to any file.
public actor LightroomRelinkCoordinator {
    public struct Services: Sendable {
        public let fileAccess: any ImportFileAccess
        public let metadataReader: any SourceMetadataReader
        public let sourceAccess: any SourceAccess

        public init(fileAccess: any ImportFileAccess, metadataReader: any SourceMetadataReader, sourceAccess: any SourceAccess) {
            self.fileAccess = fileAccess
            self.metadataReader = metadataReader
            self.sourceAccess = sourceAccess
        }
    }

    /// Offline originals read per catalog query while checking a root.
    public static let pageSize = 500

    private let sessions: CatalogSessionController
    private let services: Services
    private let worker = BlockingWorker(label: "app.truongroom.lightroom-relink")

    public init(sessions: CatalogSessionController, services: Services) {
        self.sessions = sessions
        self.services = services
    }

    /// ADR-144 F1 (ADR-147 item 1): the decoder resolver (the app's one instance) and the OS RAW identity. A merge re-creates
    /// a Lightroom baseline that was unresolved at import (offline) pinned to the found file's decoder; without a resolver
    /// it stays unresolved.
    private var pins: (any ImportDecoderPinning)?
    private var osRawIdentity: @Sendable () -> String? = { nil }

    public func configure(pins: (any ImportDecoderPinning)?, osRawIdentity: @escaping @Sendable () -> String?) {
        self.pins = pins
        self.osRawIdentity = osRawIdentity
    }

    /// ADR-147 item 1: the found file's decoder for an item the plan predicts to merge (only a merge re-creates
    /// revisions; a plain relink writes none, and its photo's first edit pins). Nil when it cannot be resolved now.
    static func mergePin(
        _ candidate: LightroomRelinkCandidate, url: URL, file: LightroomOnlineOriginal, pins: (any ImportDecoderPinning)?,
        metadata: () -> SourceImageMetadata?
    ) async -> ImportBaselinePin? {
        guard candidate.predictedMerge != nil, let pins, let metadata = metadata() else { return nil }
        return await pins.decoderPin(forFile: url, sourceHash: file.sourceHash, metadata: metadata)
            .map { ImportBaselinePin(providerID: $0.providerID, decoderVersion: $0.decoderVersion) }
    }

    private func readStore() async throws -> any LightroomRelinkStore {
        guard let store = await sessions.currentStore?.lightroomRelinkStore else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot relink Lightroom originals")
        }
        return store
    }

    private func writableStore() async throws -> any LightroomRelinkStore {
        try await sessions.requireWritableSession(for: "Lightroom relink")
        return try await readStore()
    }

    public func offlineRoots() async throws -> [LightroomOfflineRootSummary] {
        guard let store = await sessions.currentStore?.lightroomRelinkStore else { return [] }
        return try await store.lightroomOfflineRoots()
    }

    /// Batch B1-I: among the photos this plan can relink, how many have settings waiting for their original.
    /// A relink does not apply them in this build (S23d); they stay listed in the import report.
    public func settingsWaitingCount(in plan: LightroomRelinkPlan) async -> Int {
        guard let store = await sessions.currentStore?.lightroomRelinkStore else { return 0 }
        let assets = plan.candidates.filter { $0.check.isRelinkable }.map(\.original.assetID)
        return (try? await store.lightroomSettingsWaitingCount(assets: assets)) ?? 0
    }

    public func offlineOriginal(_ asset: AssetID) async throws -> LightroomOfflineOriginal? {
        guard let store = await sessions.currentStore?.lightroomRelinkStore else { return nil }
        return try await store.lightroomOfflineOriginal(asset: asset)
    }

    /// *Remove Imported Photos…*: the import's live variants (a Remove from Catalog op removes them).
    public func importLiveVariants(_ importID: LightroomImportID) async throws -> [VariantID] {
        guard let store = await sessions.currentStore?.lightroomRelinkStore else { return [] }
        return try await store.lightroomImportLiveVariants(importID: importID)
    }

    // MARK: Check

    /// The located folder as a read-only Add source (its bookmark and last path component only).
    private func root(for folder: URL) throws -> LightroomRelinkRoot {
        let bookmark = try services.sourceAccess.makeBookmark(for: folder, readOnly: true)
        return LightroomRelinkRoot(
            sourceRootID: SourceRootID(), bookmark: bookmark.data,
            volumeUUID: try? folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString, displayName: folder.lastPathComponent
        )
    }

    /// *Locate Folder…* for one Lightroom root: every offline original of the root, looked up by its
    /// path under `folder`.
    public func planRoot(
        _ rootRowID: LightroomRootRowID, folder: URL, token: CancellationToken, progress: @escaping @Sendable (LightroomRelinkProgress) -> Void
    ) async throws -> LightroomRelinkPlan {
        let store = try await writableStore()
        let scope = services.sourceAccess.beginScopedAccess(to: folder)
        defer { scope.end() }
        let root = try root(for: folder)
        var originals: [LightroomOfflineOriginal] = []
        var after: AssetID?
        while true {
            let page = try await store.lightroomOfflineOriginals(root: rootRowID, after: after, limit: Self.pageSize)
            guard let last = page.last else { break }
            originals += page
            after = last.assetID
            if token.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "the relink check was cancelled") }
        }
        var candidates: [LightroomRelinkCandidate] = []
        for (index, original) in originals.enumerated() {
            if token.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "the relink check was cancelled") }
            candidates.append(try await candidate(original, in: folder, relativePaths: [original.relativePath], root: root, store: store, token: token))
            progress(LightroomRelinkProgress(checked: index + 1, total: originals.count))
        }
        return LightroomRelinkPlan(scope: .root(rootRowID), root: root, candidates: candidates)
    }

    /// Photo ▸ *Locate Original…* for one photo: its file name in `folder`, else its Lightroom path
    /// under `folder`.
    public func planOriginal(_ asset: AssetID, folder: URL, token: CancellationToken) async throws -> LightroomRelinkPlan {
        let store = try await writableStore()
        guard let original = try await store.lightroomOfflineOriginal(asset: asset) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "this photo is not an offline Lightroom original")
        }
        let scope = services.sourceAccess.beginScopedAccess(to: folder)
        defer { scope.end() }
        let root = try root(for: folder)
        let found = try await candidate(original, in: folder, relativePaths: [original.fileName, original.relativePath], root: root, store: store,
                                        token: token)
        return LightroomRelinkPlan(scope: .original(asset), root: root, candidates: [found])
    }

    /// One original checked against the first existing file among `relativePaths` under `folder`: the
    /// file is read once (facts, SHA-256, metadata) and the identity rule is applied to what was read.
    func candidate(
        _ original: LightroomOfflineOriginal, in folder: URL, relativePaths: [String], root: LightroomRelinkRoot,
        store: any LightroomRelinkStore, token: CancellationToken
    ) async throws -> LightroomRelinkCandidate {
        let services = self.services
        func unusable(_ check: LightroomRelinkCheck) -> LightroomRelinkCandidate {
            LightroomRelinkCandidate(original: original, check: check, found: nil, metadataJSON: nil, foundWidth: nil, foundHeight: nil,
                                     predictedMerge: nil, predictedMergeFileName: nil)
        }
        for relativePath in relativePaths where ImportPaths.isSafeRelativePath(relativePath) {
            let url = folder.appending(path: relativePath, directoryHint: .notDirectory)
            let read: (SourceReadFacts, SourceImageMetadata?)?
            do {
                read = try await worker.run { () throws -> (SourceReadFacts, SourceImageMetadata?)? in
                    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
                    let facts = try services.fileAccess.readFacts(of: url, hashContent: true, isCancelled: { token.isCancelled })
                    var metadata: SourceImageMetadata?
                    if case .photo(let value) = services.metadataReader.readMetadata(at: url) { metadata = value }
                    return (facts, metadata)
                }
            } catch let error as PhotoError where error.code == .cancelled {
                throw error
            } catch {
                return unusable(.unreadable)
            }
            guard let (facts, metadata) = read else { continue }
            guard let hash = facts.contentHash, facts.byteLength > 0 else { return unusable(.unreadable) }
            let file = LightroomOnlineOriginal(
                rootID: root.sourceRootID, relativePath: relativePath, byteLength: facts.byteLength, modificationNanoseconds: facts.modificationNanoseconds,
                volumeUUID: facts.volumeUUID, locationKey: facts.locationKey, sourceHash: hash
            )
            // Name, pixel size, capture time (to the second) and camera model: all proven, or the user is asked.
            let evidence = LightroomRelinkIdentity.evidence(for: original, found: LightroomRelinkFoundFacts(
                relativePath: relativePath, width: metadata?.width, height: metadata?.height, captureTime: metadata?.captureTime, cameraModel: metadata?.model
            ))
            var check = evidence.check
            let target = try await store.lightroomRelinkTarget(sourceHash: hash, locationKey: facts.locationKey, excluding: original.assetID)
            if target.locationOwner != nil, target.locationOwnerDiffers { check = .locationTaken }
            let metadataJSON = try metadata.map { try AssetMetadataEncoding.encode($0, originalFileName: original.fileName) }
            return LightroomRelinkCandidate(
                original: original, check: check, evidence: evidence, found: file, metadataJSON: metadataJSON, foundWidth: metadata?.width,
                foundHeight: metadata?.height, foundCaptureTime: metadata?.captureTime, foundCameraModel: metadata?.model,
                predictedMerge: check == .locationTaken ? nil : target.mergeInto, predictedMergeFileName: check == .locationTaken ? nil : target.mergeFileName
            )
        }
        return unusable(.notFound)
    }

    /// Whether `apply` sends this candidate to the catalog: a proven match always; a candidate that
    /// needs confirmation only when the user ticked it; nothing else. Pure, so tests read it.
    public static func isApplied(_ candidate: LightroomRelinkCandidate, confirmed: Set<AssetID>) -> Bool {
        guard candidate.found != nil else { return false }
        return candidate.check == .matches || (candidate.check.needsConfirmation && confirmed.contains(candidate.original.assetID))
    }

    /// The window item of an applied candidate: the found facts the transaction decides from again, and
    /// whether the user ticked it (never set for a proven match).
    public static func item(for candidate: LightroomRelinkCandidate, file: LightroomOnlineOriginal, confirmed: Set<AssetID>) -> LightroomRelinkItem {
        LightroomRelinkItem(
            assetID: candidate.original.assetID, file: file, metadataJSON: candidate.metadataJSON, foundWidth: candidate.foundWidth,
            foundHeight: candidate.foundHeight, foundCaptureTime: candidate.foundCaptureTime, foundCameraModel: candidate.foundCameraModel,
            confirmedMismatch: candidate.check.needsConfirmation && confirmed.contains(candidate.original.assetID)
        )
    }

    /// The report line of a candidate that never reached the catalog: left offline (not found,
    /// unreadable, taken, or needing a tick it did not get) or changed on disk after the check. How it
    /// would have been decided is named only for a candidate that could be relinked at all.
    public static func reportLine(_ candidate: LightroomRelinkCandidate, outcome: LightroomRelinkOutcome, confirmed: Set<AssetID>) -> LightroomRelinkReportLine {
        let decidedBy = candidate.check.isRelinkable
            ? candidate.evidence.map { LightroomRelinkIdentity.decidedBy($0, confirmedByUser: confirmed.contains(candidate.original.assetID)) }
            : nil
        return LightroomRelinkReportLine(
            assetID: candidate.original.assetID, fileName: candidate.original.fileName, outcome: outcome, evidence: candidate.evidence, decidedBy: decidedBy
        )
    }

    // MARK: Relink

    /// Relinks the plan's proven candidates and the ones the user ticked, in windows of ≤32.
    /// A window that fails stops the run (what is committed stays; checking again resumes).
    public func apply(
        _ plan: LightroomRelinkPlan, confirmed: Set<AssetID>, token: CancellationToken, progress: @escaping @Sendable (LightroomRelinkProgress) -> Void
    ) async throws -> LightroomRelinkSummary {
        let store = try await writableStore()
        let folder = try services.sourceAccess.resolve(SourceBookmark(data: plan.root.bookmark, readOnly: true)).url
        let scope = services.sourceAccess.beginScopedAccess(to: folder)
        defer { scope.end() }
        var summary = LightroomRelinkSummary()
        var chosen: [LightroomRelinkCandidate] = []
        for candidate in plan.candidates {
            if Self.isApplied(candidate, confirmed: confirmed) {
                chosen.append(candidate)
            } else {
                summary.notApplied += 1
                summary.report.append(Self.reportLine(candidate, outcome: .notApplied, confirmed: confirmed))
            }
        }
        let services = self.services
        var done = 0
        var start = 0
        while start < chosen.count {
            if token.isCancelled { throw PhotoError(.cancelled, safeDiagnostic: "the relink was cancelled; committed windows stay") }
            let slice = Array(chosen[start..<min(start + LightroomRelinkWindow.maximumItems, chosen.count)])
            start += slice.count
            var items: [LightroomRelinkItem] = []
            for candidate in slice {
                guard let file = candidate.found else { continue }
                let url = folder.appending(path: file.relativePath, directoryHint: .notDirectory)
                // A light re-check (no hash): size, time and place as when the user reviewed them.
                let now = try? await worker.run { try services.fileAccess.readFacts(of: url, hashContent: false, isCancelled: { token.isCancelled }) }
                guard let now, now.byteLength == file.byteLength, now.modificationNanoseconds == file.modificationNanoseconds,
                      now.locationKey == file.locationKey
                else {
                    summary.changedSinceCheck += 1
                    summary.report.append(Self.reportLine(candidate, outcome: .changedSinceCheck, confirmed: confirmed))
                    continue
                }
                var item = Self.item(for: candidate, file: file, confirmed: confirmed)
                if candidate.predictedMerge != nil {
                    let reader = services.metadataReader
                    let read: SourceImageMetadata? = try? await worker.run { () -> SourceImageMetadata? in
                        if case .photo(let metadata) = reader.readMetadata(at: url) { return metadata }
                        return nil
                    }
                    item.pin = await Self.mergePin(candidate, url: url, file: file, pins: pins, metadata: { read })
                    if item.pin != nil { item.osRawIdentity = osRawIdentity() }
                }
                items.append(item)
            }
            guard !items.isEmpty else { continue }
            let acknowledgement = try await store.commitLightroomRelink(LightroomRelinkWindow(commandID: CommandID(), root: plan.root, items: items))
            summary.relinked += acknowledgement.count(.relinked)
            summary.merged += acknowledgement.count(.merged)
            summary.skipped += acknowledgement.count(.skipped)
            summary.relinkedAssets += acknowledgement.results.filter { $0.value == .relinked }.map(\.key)
            summary.mergedVariants.merge(acknowledgement.mergedVariants) { first, _ in first }
            summary.report += acknowledgement.report
            done += items.count
            progress(LightroomRelinkProgress(checked: done, total: chosen.count))
        }
        return summary
    }
}
