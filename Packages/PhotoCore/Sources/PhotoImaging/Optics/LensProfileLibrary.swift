import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The user's imported Adobe LCP lens profiles and the app-wide lens rules (S17b; S17 brief
/// sections 8 and 9; ADR-031 item 5, ADR-054 item 4), over the byte stores of PhotoFiles
/// (`ImportedLensProfileStore`, `LensRulesStore`). Parsing is PhotoParsers' (`LCPReader` inside its
/// parse pool, `ImportedLensIndexParser`, `LensRulesDocumentParser`); the parsed values become
/// Domain values through their validating initializers.
///
/// - **Import** is all or nothing per file: read (≤ 8 MiB) → parse → at least one rectilinear
///   sub-profile usable for distortion, vignetting or lateral CA (else `noUsableModel`; a
///   fisheye-only profile is not usable by this build) → SHA-256 → a duplicate when the hash is
///   already indexed → store the copy `imported/<sha256>.lcp` → index entry (the file's own name,
///   never a path). The index is replaced durably **once**, at the end; if that fails every file
///   newly imported in this call is reported `storeFailed` and the old index stays.
/// - **ADR-142:** Find Adobe Lens Profiles on This Mac (``importAdobeFolders(_:progress:)``) and the large
///   Import LCP Files… run the same per-file path with larger walk bounds (20,000 entries), a 1 GiB read
///   budget per operation, the library cap (5,000 profiles), progress and cancellation; Find imports RAW
///   profiles only. Nothing is parsed eagerly afterwards: a photo's lens selects the few index entries it
///   can use (``profiles(matchingLens:)``), and at most ``parsedCacheLimit`` parsed profiles stay in memory.
/// - **A damaged index** (unparsable, newer, inconsistent) is surfaced through ``indexError``;
///   imports and removals are then refused (`storeFailed`), so it is never overwritten silently.
/// - **Rules:** a missing file is the empty rule book; a damaged or newer file is surfaced
///   through ``rulesError`` and is never overwritten silently (``saveRules(_:)`` refuses until the
///   file reads again).
public actor LensProfileLibrary {
    private let files: any ImportedLensProfileFiles
    private let ruleFiles: any LensRuleFiles
    private let now: @Sendable () -> Int64

    private var index: ImportedLensProfileIndex?
    /// ADR-142: a bounded cache of parsed profiles (the library can hold 5,000; only the ones a photo's lens
    /// names are parsed, see ``profiles(matchingLens:)``). Least recently used first in ``parsedOrder``.
    private var parsedProfiles: [String: ImportedLensProfile] = [:]
    private var parsedOrder: [String] = []
    private var damaged: Set<String> = []
    private var cachedRules: LensRules?
    /// ADR-142: an import is running (it may yield between files): removals and other imports are refused
    /// meanwhile, so the index it writes at the end is never built from a stale copy.
    private var importRunning = false

    /// At most this many parsed profiles are kept in memory.
    public static let parsedCacheLimit = 64

    /// Why the index could not be read (nil when it reads or does not exist yet).
    public private(set) var indexError: PhotoError?
    /// Why the rule book could not be read (nil when it reads or does not exist yet).
    public private(set) var rulesError: PhotoError?

    public init(
        profiles: any ImportedLensProfileFiles, rules: any LensRuleFiles,
        now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }
    ) {
        files = profiles
        ruleFiles = rules
        self.now = now
    }

    // MARK: Imported profiles

    /// The index entries in import order (empty when the index is missing or damaged).
    public func importedEntries() -> [ImportedLensProfileEntry] {
        loadIndex()?.entries ?? []
    }

    /// Indexed profiles whose stored copy could not be read or parsed at the last listing.
    public var damagedCount: Int { damaged.count }

    /// Every indexed profile, parsed from its stored copy (cached). A copy that is missing or no
    /// longer parses is skipped and counted in ``damagedCount``.
    public func importedProfiles() -> [ImportedLensProfile] {
        guard let entries = loadIndex()?.entries else { return [] }
        var result: [ImportedLensProfile] = []
        result.reserveCapacity(entries.count)
        for entry in entries {
            if let profile = load(sha256: entry.sha256) { result.append(profile) }
        }
        return result
    }

    public func profile(sha256: String) -> ImportedLensProfile? {
        guard loadIndex()?.entry(sha256: sha256) != nil else { return nil }
        return load(sha256: sha256)
    }

    /// ADR-142: the imported profiles whose lens name (the LCP's `Lens`, else `LensPrettyName`, or its pretty
    /// name) is the same model as `lensModel` by the matcher's identity rule; only those are parsed. Nothing
    /// for an empty name. The matcher considers no other imported profile for that lens, so this filter
    /// changes no outcome; it bounds the work to the few profiles a photo can use.
    public func profiles(matchingLens lensModel: String?) -> [ImportedLensProfile] {
        guard let lensModel = lensModel?.trimmingCharacters(in: .whitespaces), !lensModel.isEmpty,
              let entries = loadIndex()?.entries
        else { return [] }
        var result: [ImportedLensProfile] = []
        for entry in entries where Self.entry(entry, namesLens: lensModel) {
            if let profile = load(sha256: entry.sha256) { result.append(profile) }
        }
        return result
    }

    /// ADR-142: the profile whose hash starts with `prefix` (the Assign Lens sheet's candidate IDs carry 16 hex
    /// digits); nil when none or several do.
    public func profile(hashPrefix prefix: String) -> ImportedLensProfile? {
        guard !prefix.isEmpty, let entries = loadIndex()?.entries else { return nil }
        let found = entries.filter { $0.sha256.hasPrefix(prefix) }
        guard found.count == 1 else { return nil }
        return load(sha256: found[0].sha256)
    }

    /// ADR-142: imported profiles for the Assign Lens sheet: with search words, the entries whose display or lens
    /// name holds every word; without, the entries for `cameraMake` (normalized). At most `limit` are parsed.
    public func profiles(searchWords words: [String], cameraMake: String?, limit: Int) -> [ImportedLensProfile] {
        guard limit > 0, let entries = loadIndex()?.entries else { return [] }
        let make = cameraMake.map(LensIdentityTokens.normalizedCameraText) ?? ""
        var result: [ImportedLensProfile] = []
        for entry in entries where result.count < limit {
            let wanted: Bool
            if words.isEmpty {
                wanted = !make.isEmpty && LensIdentityTokens.normalizedCameraText(entry.cameraMake) == make
            } else {
                let text = (entry.displayName + " " + entry.lensName).lowercased()
                wanted = words.allSatisfy { text.contains($0) }
            }
            if wanted, let profile = load(sha256: entry.sha256) { result.append(profile) }
        }
        return result
    }

    static func entry(_ entry: ImportedLensProfileEntry, namesLens lensModel: String) -> Bool {
        [entry.lensName, entry.displayName].contains { !$0.isEmpty && LensIdentityTokens.sameModel(lensModel, $0, makers: []) }
    }

    /// ADR-142: whether an import is running (Settings disables removal meanwhile).
    public var isImporting: Bool { importRunning }

    /// Parsed profiles held in memory (tests: the cache is bounded).
    var parsedCacheCount: Int { parsedProfiles.count }

    /// Removes the profile from the index (durably), then its stored copy. Renders never break:
    /// recipes hold their resolved terms. A missing entry is not an error.
    public func remove(sha256: String) throws(PhotoError) {
        guard !importRunning else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "lens profiles are being imported; try again when it ends") }
        guard let current = loadIndex() else {
            throw indexError ?? PhotoError(.integrityFailure, safeDiagnostic: "the imported lens profile index cannot be read")
        }
        guard current.entry(sha256: sha256) != nil else { return }
        let next = try ImportedLensProfileIndex(entries: current.entries.filter { $0.sha256 != sha256 })
        try files.replaceIndex(try next.encoded())
        index = next
        forget(sha256)
        damaged.remove(sha256)
        // The index no longer names the copy; a copy left behind is harmless (re-import reuses it).
        try? files.removeProfile(sha256: sha256)
    }

    /// ADR-142: removes every imported profile: the index first (durably, one write), then the copies.
    /// Recipes keep their resolved terms, so no render changes.
    public func removeAll() throws(PhotoError) {
        guard !importRunning else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "lens profiles are being imported; try again when it ends") }
        guard let current = loadIndex() else {
            throw indexError ?? PhotoError(.integrityFailure, safeDiagnostic: "the imported lens profile index cannot be read")
        }
        guard !current.entries.isEmpty else { return }
        try files.replaceIndex(try ImportedLensProfileIndex.empty.encoded())
        index = .empty
        parsedProfiles = [:]
        parsedOrder = []
        damaged = []
        for entry in current.entries { try? files.removeProfile(sha256: entry.sha256) }
    }

    public func importProfiles(from urls: [URL]) -> LensProfileImportReport {
        let (candidates, refused) = files.candidates(from: urls)
        return importSynchronously(candidates: candidates, refused: refused, options: .chosen)
    }

    /// ADR-142: how one import runs.
    public struct ImportOptions: Sendable, Hashable {
        /// Bounds of the folder walk.
        public var walk: LensProfileWalkLimits
        /// Skip profiles made for rendered files (`CameraRawProfile` false) as ``LensProfileImportReport/Rejection/notForRaw``.
        public var rawOnly: Bool
        /// Bytes read over the whole operation; later files are ``LensProfileImportReport/Rejection/readBudget``.
        public var readBudgetBytes: Int64

        public init(walk: LensProfileWalkLimits, rawOnly: Bool, readBudgetBytes: Int64) {
            self.walk = walk
            self.rawOnly = rawOnly
            self.readBudgetBytes = readBudgetBytes
        }

        /// S17b's Import LCP… in the Develop lens panel: unchanged (1,000 entries, every profile kind, no read budget
        /// beyond the walk's own bound of 1,000 files of at most 8 MiB).
        public static let chosen = ImportOptions(walk: .chosen, rawOnly: false, readBudgetBytes: .max)
        /// Settings ▸ Import LCP Files…: the large walk bound, every profile kind, 1 GiB read per operation.
        public static let chosenLarge = ImportOptions(walk: .large, rawOnly: false, readBudgetBytes: 1 << 30)
        /// Find Adobe Lens Profiles on This Mac: the large walk bound, RAW profiles only, 1 GiB read per operation.
        public static let adobeFolders = ImportOptions(walk: .large, rawOnly: true, readBudgetBytes: 1 << 30)
    }

    /// ADR-142: imports the chosen files or folders with `options`, reporting progress and stopping at the
    /// caller task's cancellation (what was imported before is kept and indexed). It yields between files, so
    /// lens status requests are answered while it runs.
    public func importProfiles(
        from urls: [URL], options: ImportOptions, progress: (@Sendable (LensProfileImportProgress) -> Void)? = nil
    ) async -> (report: LensProfileImportReport, cancelled: Bool) {
        let (candidates, refused) = files.candidates(from: urls, limits: options.walk)
        return await importCandidates(candidates, refused: refused, options: options, progress: progress)
    }

    /// ADR-142: Find Adobe Lens Profiles on This Mac. Reads only the located folders the locator validated;
    /// each is walked with the remaining share of the walk bound.
    public func importAdobeFolders(
        _ locations: [AdobeLensProfileFolderLocation], progress: (@Sendable (LensProfileImportProgress) -> Void)? = nil
    ) async -> AdobeLensProfileFindResult {
        var folders: [AdobeLensProfileFolderResult] = []
        var candidates: [URL] = []
        var refused: [(fileName: String, reason: LensProfileImportReport.Rejection)] = []
        var remaining = ImportOptions.adobeFolders.walk.maximumEntries
        for location in locations {
            guard let url = location.url else {
                folders.append(.init(kind: location.kind, displayPath: location.displayPath, state: location.unavailable ?? .notFound))
                continue
            }
            let walk = files.candidates(from: [url], limits: LensProfileWalkLimits(maximumEntries: remaining, maximumDepth: ImportOptions.adobeFolders.walk.maximumDepth))
            if walk.rejected.contains(where: { $0.reason == .unreadable }) && walk.files.isEmpty && walk.rejected.count == 1 {
                folders.append(.init(kind: location.kind, displayPath: location.displayPath, state: .unreadable("TruongRoom could not read this folder")))
                continue
            }
            folders.append(.init(kind: location.kind, displayPath: location.displayPath, state: .scanned(profileFiles: walk.files.count)))
            candidates += walk.files
            refused += walk.rejected
            remaining = max(1, remaining - walk.files.count - walk.rejected.count)
        }
        let (report, cancelled) = await importCandidates(candidates, refused: refused, options: .adobeFolders, progress: progress)
        return AdobeLensProfileFindResult(folders: folders, report: report, cancelled: cancelled)
    }

    private func importSynchronously(
        candidates: [URL], refused: [(fileName: String, reason: LensProfileImportReport.Rejection)], options: ImportOptions
    ) -> LensProfileImportReport {
        guard !importRunning else { return Self.busyReport(candidates, refused) }
        importRunning = true
        defer { importRunning = false }
        var run = ImportRun(entries: loadIndex()?.entries, options: options)
        for url in candidates { importOne(url, run: &run) }
        return finish(run, refused: refused)
    }

    private func importCandidates(
        _ candidates: [URL], refused: [(fileName: String, reason: LensProfileImportReport.Rejection)], options: ImportOptions,
        progress: (@Sendable (LensProfileImportProgress) -> Void)?
    ) async -> (report: LensProfileImportReport, cancelled: Bool) {
        guard !importRunning else { return (Self.busyReport(candidates, refused), false) }
        importRunning = true
        defer { importRunning = false }
        var run = ImportRun(entries: loadIndex()?.entries, options: options)
        var cancelled = false
        progress?(LensProfileImportProgress(done: 0, total: candidates.count))
        for (position, url) in candidates.enumerated() {
            if Task.isCancelled {
                cancelled = true
                break
            }
            importOne(url, run: &run)
            if position % 25 == 24 {
                progress?(LensProfileImportProgress(done: position + 1, total: candidates.count))
                // Lets status requests in (actor reentrancy); removals and imports are refused meanwhile.
                await Task.yield()
            }
        }
        if !cancelled { progress?(LensProfileImportProgress(done: candidates.count, total: candidates.count)) }
        return (finish(run, refused: refused), cancelled)
    }

    /// One import's working state: the index entries as they will be written, and the report so far.
    private struct ImportRun {
        let indexReadable: Bool
        var entries: [ImportedLensProfileEntry]
        var known: Set<String>
        var items: [LensProfileImportReport.Item] = []
        var newlyImported: [(item: Int, sha256: String)] = []
        var bytesRead: Int64 = 0
        let options: ImportOptions

        init(entries: [ImportedLensProfileEntry]?, options: ImportOptions) {
            indexReadable = entries != nil
            self.entries = entries ?? []
            known = Set(self.entries.map(\.sha256))
            self.options = options
        }
    }

    /// One file, all or nothing: read (≤ 8 MiB, within the read budget) → parse → usable (and RAW when asked)
    /// → SHA-256 → duplicate? → library cap → store the copy → index entry (written at the end). The parsed
    /// profile is not kept: a bulk import holds one file in memory at a time.
    private func importOne(_ url: URL, run: inout ImportRun) {
        let name = Self.recordedName(url.lastPathComponent)
        func reject(_ reason: LensProfileImportReport.Rejection, _ detail: String? = nil) {
            run.items.append(.init(fileName: name, outcome: .rejected(reason, detail: detail ?? reason.text)))
        }
        guard run.indexReadable else { return reject(.storeFailed, "the imported lens profile index cannot be read") }
        guard run.bytesRead < run.options.readBudgetBytes else { return reject(.readBudget) }
        let bytes: Data
        do throws(PhotoError) {
            bytes = try files.read(candidate: url)
        } catch {
            return reject(error.code == .invalidInput ? .tooLarge : .unreadable)
        }
        run.bytesRead += Int64(bytes.count)
        let profile: LCPProfile
        do throws(ParseFailure) {
            profile = try LCPReader.parse(bytes)
        } catch {
            return reject(.malformed, error.reason)
        }
        guard Self.isUsable(profile) else { return reject(.noUsableModel) }
        if run.options.rawOnly, profile.isCameraRawProfile == false { return reject(.notForRaw) }
        let sha256 = bytes.withUnsafeBytes { LensDatabaseStore.hex(ParserSHA256.digest($0)) }
        guard !run.known.contains(sha256) else {
            run.items.append(.init(fileName: name, outcome: .duplicate(sha256: sha256)))
            return
        }
        guard run.entries.count < ImportedLensProfileIndex.maximumEntries else { return reject(.profileLimit) }
        let entry: ImportedLensProfileEntry
        do {
            entry = try ImportedLensProfileEntry(
                sha256: sha256, lensName: profile.lensName, displayName: profile.displayLensName, cameraMake: profile.cameraMake,
                cameraModel: profile.cameraModel, subProfileCount: profile.subProfiles.count, importedAt: max(0, now()), sourceFileName: name
            )
        } catch {
            return reject(.malformed, "the profile's names are longer than 256 bytes")
        }
        do {
            try files.store(profile: bytes, sha256: sha256)
        } catch {
            return reject(.storeFailed)
        }
        run.entries.append(entry)
        run.known.insert(sha256)
        damaged.remove(sha256)
        run.newlyImported.append((run.items.count, sha256))
        run.items.append(.init(fileName: name, outcome: .imported(entry)))
    }

    /// Writes the index once (durably); if that fails every file newly imported in this run is reported
    /// `storeFailed`, its copy removed, and the old index stays.
    private func finish(_ run: ImportRun, refused: [(fileName: String, reason: LensProfileImportReport.Rejection)]) -> LensProfileImportReport {
        var items = run.items
        if !run.newlyImported.isEmpty {
            do {
                let next = try ImportedLensProfileIndex(entries: run.entries)
                try files.replaceIndex(try next.encoded())
                index = next
            } catch {
                for (position, sha256) in run.newlyImported {
                    items[position] = .init(
                        fileName: items[position].fileName,
                        outcome: .rejected(.storeFailed, detail: "the imported lens profile index could not be written")
                    )
                    forget(sha256)
                    try? files.removeProfile(sha256: sha256)
                }
            }
        }
        for rejection in refused {
            let reason = rejection.reason
            items.append(.init(fileName: Self.recordedName(rejection.fileName), outcome: .rejected(reason, detail: reason.text)))
        }
        return LensProfileImportReport(items: items)
    }

    private static func busyReport(_ candidates: [URL], _ refused: [(fileName: String, reason: LensProfileImportReport.Rejection)]) -> LensProfileImportReport {
        LensProfileImportReport(items: (candidates.map(\.lastPathComponent) + refused.map(\.fileName)).map {
            .init(fileName: recordedName($0), outcome: .rejected(.storeFailed, detail: "another lens profile import is running"))
        })
    }

    // MARK: Rules

    /// The rule book; empty when there is none yet, or when it cannot be read (see ``rulesError``).
    public func rules() -> LensRules {
        if let cachedRules { return cachedRules }
        do throws(PhotoError) {
            guard let bytes = try ruleFiles.read() else {
                rulesError = nil
                cachedRules = .empty
                return .empty
            }
            let rules = try Self.rules(from: bytes)
            rulesError = nil
            cachedRules = rules
            return rules
        } catch {
            rulesError = error
            return .empty
        }
    }

    /// Replaces the rule book durably. Refused while the stored file is damaged or newer
    /// (``rulesError``): it is never overwritten silently.
    public func saveRules(_ rules: LensRules) throws(PhotoError) {
        _ = self.rules()
        if let rulesError {
            throw PhotoError(
                rulesError.code == .unsupportedOperation ? .unsupportedOperation : .integrityFailure,
                safeDiagnostic: "the stored lens rules cannot be read, so they are not replaced: \(rulesError.safeDiagnostic)"
            )
        }
        try ruleFiles.replace(try rules.encoded())
        cachedRules = rules
    }

    /// Parsed → Domain. A newer format is `unsupportedOperation`; anything else unreadable is
    /// `integrityFailure` (ParseFailure's documented mapping for stored bytes).
    static func rules(from bytes: Data) throws(PhotoError) -> LensRules {
        let parsed: ParsedLensRules
        do throws(ParseFailure) {
            parsed = try LensRulesDocumentParser.parse([UInt8](bytes))
        } catch {
            throw storedFailure(error, "lens rules")
        }
        var rules: [LensRule] = []
        rules.reserveCapacity(parsed.rules.count)
        do throws(PhotoError) {
            for rule in parsed.rules {
                let lens: LensRuleLensMatch
                switch rule.lens {
                case .noLensData: lens = .noLensData
                case .exactModel(let model): lens = .exactModel(model)
                }
                guard let source = LensProfileSourceID(rawValue: rule.assignment.profileSource) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "a lens rule names an unknown profile source")
                }
                rules.append(try LensRule(
                    id: rule.id, name: rule.name,
                    match: try LensRuleMatch(cameraMake: rule.cameraMake, cameraModel: rule.cameraModel, lens: lens),
                    assignment: try LensRuleAssignment(
                        profileKey: rule.assignment.profileKey, profileSource: source, profileVersion: rule.assignment.profileVersion,
                        focalMM: rule.assignment.focalMM, defaultFNumber: rule.assignment.defaultFNumber, defaultDistanceM: rule.assignment.defaultDistanceM
                    ),
                    enable: rule.enable,
                    scales: try LensComponentScales(distortion: rule.distortionScale, tca: rule.tcaScale, vignetting: rule.vignettingScale),
                    version: rule.version
                ))
            }
            return try LensRules(rules: rules)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the stored lens rules are inconsistent: \(error.safeDiagnostic)")
        }
    }

    static func index(from bytes: Data) throws(PhotoError) -> ImportedLensProfileIndex {
        let parsed: ParsedImportedLensIndex
        do throws(ParseFailure) {
            parsed = try ImportedLensIndexParser.parse([UInt8](bytes))
        } catch {
            throw storedFailure(error, "imported lens profile index")
        }
        do throws(PhotoError) {
            var entries: [ImportedLensProfileEntry] = []
            entries.reserveCapacity(parsed.profiles.count)
            for entry in parsed.profiles {
                entries.append(try ImportedLensProfileEntry(
                    sha256: entry.sha256, lensName: entry.lensName, displayName: entry.displayName, cameraMake: entry.cameraMake,
                    cameraModel: entry.cameraModel, subProfileCount: entry.subProfileCount, importedAt: entry.importedAt,
                    sourceFileName: entry.sourceFileName
                ))
            }
            return try ImportedLensProfileIndex(entries: entries)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the imported lens profile index is inconsistent: \(error.safeDiagnostic)")
        }
    }

    private static func storedFailure(_ failure: ParseFailure, _ what: String) -> PhotoError {
        let code: PhotoErrorCode = failure.kind == .unsupported ? .unsupportedOperation : .integrityFailure
        return PhotoError(code, safeDiagnostic: "the stored \(what) cannot be read: \(failure.description)")
    }

    /// At least one rectilinear sub-profile usable for distortion, vignetting or lateral CA
    /// (the LCP evaluator uses only rectilinear sub-profiles).
    static func isUsable(_ profile: LCPProfile) -> Bool {
        profile.subProfiles.contains { sub in
            sub.geometryKind != .fisheye && (sub.usableForDistortion || sub.usableForVignetting || sub.usableForChromaticAberration)
        }
    }

    /// The file's own name as recorded: never a path, at most 256 UTF-8 bytes (whole characters).
    static func recordedName(_ name: String) -> String {
        var text = name.replacingOccurrences(of: "/", with: ":")
        if text.isEmpty { text = "(unnamed)" }
        while text.utf8.count > LensValueLimits.maximumTextBytes { text.removeLast() }
        return text
    }

    // MARK: Loading

    private func loadIndex() -> ImportedLensProfileIndex? {
        if let index { return index }
        do throws(PhotoError) {
            guard let bytes = try files.readIndex() else {
                indexError = nil
                index = .empty
                return .empty
            }
            let loaded = try Self.index(from: bytes)
            indexError = nil
            index = loaded
            return loaded
        } catch {
            indexError = error
            return nil
        }
    }

    private func load(sha256: String) -> ImportedLensProfile? {
        if let cached = parsedProfiles[sha256] {
            if let position = parsedOrder.firstIndex(of: sha256) { parsedOrder.remove(at: position) }
            parsedOrder.append(sha256)
            return cached
        }
        do {
            guard let bytes = try files.readProfile(sha256: sha256) else {
                damaged.insert(sha256)
                return nil
            }
            let profile = try LCPReader.parse(bytes)
            let imported = ImportedLensProfile(fileHash: sha256, profile: profile)
            parsedProfiles[sha256] = imported
            parsedOrder.append(sha256)
            while parsedOrder.count > Self.parsedCacheLimit { parsedProfiles[parsedOrder.removeFirst()] = nil }
            damaged.remove(sha256)
            return imported
        } catch {
            damaged.insert(sha256)
            return nil
        }
    }

    private func forget(_ sha256: String) {
        parsedProfiles[sha256] = nil
        if let position = parsedOrder.firstIndex(of: sha256) { parsedOrder.remove(at: position) }
    }
}
