import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The develop preset registry (S22 brief section 4; documents 12, 26, 32; ADR-054.1).
///
/// **Shared by all catalogs.** The registry is the manifest `library.json` plus one immutable
/// source file per imported version, in the app's Application Support folder, behind
/// ``PresetLibraryStorage``. It holds no SQL and no catalog rows.
///
/// **Import** is two steps. ``prepareImport(of:)`` copies each chosen `.xmp` and extracts each
/// `.zip` (``SafeZipIngress``) into a staging folder, parses and classifies every member, and
/// registers nothing. ``commitImport(_:choices:)`` then writes the new source files and replaces
/// the manifest **once**:
///
/// - a **pack registers all of its develop presets or none**: one damaged or unsafe member
///   (not well-formed, over a limit, a DTD, invalid or conflicting values, or any ZIP violation)
///   rejects the whole pack;
/// - valid members that are not develop presets (looks/profiles, sidecars, unknown settings
///   files, non-XMP files) are listed and never registered, and the rest of the pack registers
///   (ADR-054.1);
/// - a develop preset this build cannot use at all (RGB tables, PV2003/PV2010) is listed as
///   unsupported and never registered;
/// - byte-identical reimport of a preset's **current** version changes nothing; identical bytes
///   of a deleted preset restore it with **that** version current, renamed "Name (2)" when a
///   live preset of its group now holds the name; the same `crs:UUID` with other bytes needs the
///   user's choice (replace as new version, keep both, skip); the same name in the same group is
///   kept as "Name (2)" and shown (review B1 finding 22).
/// - identical bytes of a live preset's **earlier** version need the same choice: Replace makes
///   that version current again (its bytes are stored once; later versions are kept), Skip
///   changes nothing, and Keep Both is not offered (one source cannot belong to two presets;
///   ADR-121 item 5). Lightroom replaces a preset whose UUID it already has; here it is asked first, as
///   for any same-UUID file.
/// - an imported preset changed with Update with Current Settings exports under a new UUID
///   (S22c); importing that export is recognized by it (the same choice), never registered as a
///   silent "Name (2)".
/// - the plan decides each member against the library as the earlier members of the import will
///   have changed it (a restore included), so the commit never needs a choice the plan did not ask.
///
/// The staging folder is removed on every path (commit, cancel, failure), and leftovers of a
/// killed import are swept at the next load. A kill before the manifest replace registers
/// nothing; source files nobody names are swept too.
///
/// **Classification** is stored per (version, capability hash). When a later build has another
/// capability set, ``load()`` classifies current versions again from their unchanged bytes and
/// records the new result beside the old one (at most four are kept per version).
public actor PresetLibrary: PresetLibraryService, PresetAuthoringService {
    public struct Configuration: Sendable {
        public var capabilities: DevelopCapabilitySet
        public var xmpLimits: XMPLimits
        public var zipLimits: SafeZipLimits
        /// Chosen files per import.
        public var maximumFiles: Int

        public init(
            capabilities: DevelopCapabilitySet = .current, xmpLimits: XMPLimits = .standard, zipLimits: SafeZipLimits = .standard,
            maximumFiles: Int = 1_000
        ) {
            self.capabilities = capabilities
            self.xmpLimits = xmpLimits
            self.zipLimits = zipLimits
            self.maximumFiles = maximumFiles
        }
    }

    private struct PendingMember {
        var face: PresetImportMember
        let stagedURL: URL?
        let typedHash: SHA256Digest?
        let externalUUID: String?
        let byteLength: Int
    }

    private struct PendingUnit {
        let index: Int
        let fileName: String
        let origin: PresetOrigin
        var rejection: String?
        var members: [PendingMember]
    }

    private struct PendingImport {
        let stagingFolder: URL
        var units: [PendingUnit]
    }

    private struct ReportKey: Hashable {
        let source: String
        /// Every per-destination fact (camera model, rendered file, rendering decoder; INT-3).
        let destination: PresetDestination?
    }

    public nonisolated let capabilityHash: SHA256Digest
    /// S22c: the settings this build can write to a Lightroom-format file.
    public nonisolated let exportableSettingTitles: [String]
    private let storage: any PresetLibraryStorage
    private let configuration: Configuration
    private let barriers: (any FaultBarrierHook)?
    private let onEvent: (@Sendable (PresetLibraryEvent) -> Void)?
    private var library = ParsedPresetLibrary.empty
    private var manifestHash: SHA256Digest?
    private var isLoaded = false
    private var imports: [PresetImportID: PendingImport] = [:]
    private var reports: [ReportKey: PresetCompatibilityReport] = [:]
    /// The export UUID of each native version read so far, by source SHA-256 (sources are
    /// immutable; at most one entry per stored version, ≤ 10,000).
    private var nativeUUIDs: [String: String] = [:]

    public init(
        storage: any PresetLibraryStorage, configuration: Configuration = Configuration(), barriers: (any FaultBarrierHook)? = nil,
        onEvent: (@Sendable (PresetLibraryEvent) -> Void)? = nil
    ) {
        self.storage = storage
        self.configuration = configuration
        self.barriers = barriers
        self.onEvent = onEvent
        capabilityHash = PresetCompatibility.capabilityHash(configuration.capabilities)
        exportableSettingTitles = Self.exportableTitles(configuration.capabilities)
    }

    // MARK: Load

    public func load() async throws -> PresetLibraryLoad {
        do {
            if let bytes = try storage.readManifest() {
                library = try Self.parse([UInt8](bytes))
                manifestHash = PresetCompatibility.digest([UInt8](bytes))
            } else {
                library = .empty
                manifestHash = nil
            }
            isLoaded = true
            var sweep = PresetLibrarySweep(removedSources: 0, removedStagingFolders: 0)
            if imports.isEmpty {
                let referenced = try referencedSources()
                sweep = try storage.sweep(referenced: referenced)
            }
            let (reclassified, unreadable) = try reclassify()
            let snapshot = try Self.snapshot(of: library)
            onEvent?(.loaded(
                sequence: library.sequence, presets: snapshot.visible.count, reclassified: reclassified,
                sweptSources: sweep.removedSources, sweptStaging: sweep.removedStagingFolders
            ))
            return PresetLibraryLoad(snapshot: snapshot, reclassified: reclassified, sweep: sweep, unreadable: unreadable)
        } catch {
            let typed = Self.typed(error, "the preset library could not be loaded")
            onEvent?(.loadFailed(code: typed.code, diagnostic: typed.safeDiagnostic))
            throw typed
        }
    }

    public func snapshot() async -> PresetLibrarySnapshot {
        (try? Self.snapshot(of: library)) ?? .empty
    }

    private func requireLoaded() throws(PhotoError) {
        guard isLoaded else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "the preset library is not loaded") }
    }

    private func referencedSources() throws(PhotoError) -> Set<SHA256Digest> {
        var result = Set<SHA256Digest>()
        for preset in library.presets {
            for version in preset.versions {
                let hash = try SHA256Digest(hex: version.sourceSHA256)
                result.insert(hash)
            }
        }
        return result
    }

    /// Classifies every live current version that has no result for this build's capability hash.
    private func reclassify() throws(PhotoError) -> (Int, [PresetID]) {
        var working = library
        let sequence = working.sequence + 1
        var changed = 0
        var unreadable: [PresetID] = []
        for presetIndex in working.presets.indices where working.presets[presetIndex].deletedSequence == nil {
            let preset = working.presets[presetIndex]
            guard let versionIndex = preset.versions.firstIndex(where: { $0.versionID == preset.currentVersion }) else { continue }
            let version = preset.versions[versionIndex]
            if version.classifications.contains(where: { $0.capabilityHash == capabilityHash.hex }) { continue }
            do {
                let source = try SHA256Digest(hex: version.sourceSHA256)
                let evaluated = try self.report(source: source, origin: version.origin, destination: nil)
                var classifications = version.classifications
                classifications.append(Self.parsed(evaluated.summary(classifiedSequence: sequence)))
                classifications.sort { $0.classifiedSequence < $1.classifiedSequence }
                let extra = classifications.count - PresetLibraryManifestParser.maximumClassificationsPerVersion
                if extra > 0 { classifications.removeFirst(extra) }
                working.presets[presetIndex].versions[versionIndex].classifications = classifications
                changed += 1
            } catch {
                // The stored bytes are missing or damaged: the preset stays listed, unclassified.
                let presetID = try PresetID(string: preset.presetID)
                unreadable.append(presetID)
            }
        }
        if changed > 0 {
            working.sequence = sequence
            try persist(working)
        }
        return (changed, unreadable)
    }

    // MARK: Import

    public func prepareImport(of urls: [URL]) async throws -> PresetImportPlan {
        try requireLoaded()
        let importID = PresetImportID()
        let folder = try storage.makeStagingFolder()
        var units: [PendingUnit] = []
        var nextIndex = 0
        for (unitIndex, url) in urls.enumerated() {
            let fileName = PresetIdentity.displayText(url.lastPathComponent)
            let isPack = url.pathExtension.lowercased() == "zip"
            var unit = PendingUnit(index: unitIndex, fileName: fileName, origin: isPack ? .zipPack : .xmpFile, rejection: nil, members: [])
            guard unitIndex < configuration.maximumFiles else {
                unit.rejection = "more than \(configuration.maximumFiles) files in one import"
                units.append(unit)
                continue
            }
            let unitFolder = folder.appending(path: "u\(unitIndex)", directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: unitFolder, withIntermediateDirectories: false)
            } catch {
                unit.rejection = "the staging folder could not be written"
                units.append(unit)
                continue
            }
            if isPack {
                do {
                    let pack = try SafeZipIngress.extract(archiveAt: url, into: unitFolder, limits: configuration.zipLimits)
                    for member in pack.members {
                        unit.members.append(classify(staged: member.stagedURL, fileName: member.path, index: nextIndex))
                        nextIndex += 1
                    }
                    for skipped in pack.skipped {
                        unit.members.append(PendingMember(
                            face: PresetImportMember(
                                index: nextIndex, fileName: PresetIdentity.displayText(skipped.path), status: .listedOnly(skipped.reason),
                                name: "", group: "", sourceHash: nil, summary: nil, duplicate: nil
                            ),
                            stagedURL: nil, typedHash: nil, externalUUID: nil, byteLength: 0
                        ))
                        nextIndex += 1
                    }
                    if let damaged = unit.members.firstIndex(where: { Self.isRejected($0.face.status) }) {
                        unit.rejection = "pack rejected: member \(damaged + 1) is damaged or unsafe (\(unit.members[damaged].face.status.reason))"
                    }
                } catch {
                    // Typed: SafeZipIngress throws only ZipRejection.
                    unit.rejection = "pack rejected: " + error.reason
                }
            } else if url.pathExtension.lowercased() == "xmp" {
                let staged = unitFolder.appending(path: "0000.xmp", directoryHint: .notDirectory)
                if let refusal = Self.copyBounded(from: url, to: staged, maximumBytes: configuration.xmpLimits.maximumBytes) {
                    unit.rejection = refusal
                } else {
                    let member = classify(staged: staged, fileName: fileName, index: nextIndex)
                    nextIndex += 1
                    if Self.isRejected(member.face.status) { unit.rejection = member.face.status.reason }
                    unit.members.append(member)
                }
            } else {
                unit.rejection = "not an .xmp file or a .zip pack"
            }
            units.append(unit)
        }
        resolveDuplicates(&units)
        imports[importID] = PendingImport(stagingFolder: folder, units: units)
        let plan = Self.plan(importID, units)
        onEvent?(.importPrepared(
            importID: importID, units: units.count, members: plan.members.count, registrable: plan.registrableCount,
            rejectedUnits: units.filter { $0.rejection != nil }.count
        ))
        return plan
    }

    public func commitImport(_ importID: PresetImportID, choices: [Int: PresetDuplicateChoice]) async throws -> PresetImportReport {
        try requireLoaded()
        guard let pending = imports[importID] else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no prepared preset import with this ID")
        }
        do {
            var working = library
            let sequence = working.sequence + 1
            var rows: [PresetImportRow] = []
            var sources: [(hash: SHA256Digest, url: URL)] = []
            var changed = 0
            let aliases = uuidAliases(of: working)
            for unit in pending.units {
                if let rejection = unit.rejection {
                    if unit.members.isEmpty {
                        rows.append(Self.row(rows.count, unit, fileName: unit.fileName, action: .rejected, name: "", group: "", reason: rejection, member: nil, presetID: nil))
                    }
                    for member in unit.members {
                        let rejected = Self.isRejected(member.face.status)
                        rows.append(Self.row(
                            rows.count, unit, fileName: member.face.fileName, action: rejected ? .rejected : .packRejected,
                            name: member.face.name, group: member.face.group, reason: rejected ? member.face.status.reason : rejection,
                            member: member, presetID: nil
                        ))
                    }
                    continue
                }
                for member in unit.members {
                    let face = member.face
                    func add(_ action: PresetImportAction, name: String? = nil, reason: String = "", presetID: String? = nil) throws(PhotoError) {
                        var id: PresetID?
                        if let presetID { id = try PresetID(string: presetID) }
                        rows.append(Self.row(
                            rows.count, unit, fileName: face.fileName, action: action, name: name ?? face.name, group: face.group,
                            reason: reason, member: member, presetID: id
                        ))
                    }
                    switch face.status {
                    case .listedOnly(let reason):
                        try add(.listedOnly, reason: reason)
                        continue
                    case .unsupported(let reason):
                        try add(.unsupported, reason: reason)
                        continue
                    case .rejected(let reason):
                        try add(.rejected, reason: reason)
                        continue
                    case .ready:
                        break
                    }
                    guard let hash = face.sourceHash, let summary = face.summary, let typedHash = member.typedHash, let staged = member.stagedURL
                    else { throw PhotoError(.integrityFailure, safeDiagnostic: "a prepared preset member lost its staged bytes") }
                    let version = ParsedPresetVersion(
                        versionID: PresetVersionID().description, ordinal: 1, origin: unit.origin.rawValue, sourceSHA256: hash.hex,
                        byteLength: Int64(member.byteLength), typedHash: typedHash.hex, tableVersion: CRSFieldTable.version,
                        createdSequence: sequence,
                        classifications: [Self.parsed(PresetClassificationSummary(
                            capabilityHash: summary.capabilityHash, outcome: summary.outcome, counts: summary.counts,
                            applicable: summary.applicable, corrections: summary.corrections, unverifiedMapping: summary.unverifiedMapping,
                            defaultAssumed: summary.defaultAssumed, warnings: summary.warnings, classifiedSequence: sequence
                        ))]
                    )
                    // The relation is decided again here, against the library as this commit has changed it.
                    switch Self.relation(
                        hash: hash, externalUUID: member.externalUUID, name: face.name, group: face.group, in: working, aliases: aliases
                    ) {
                    case .alreadyImported(let presetID), .repeatedInImport(let presetID):
                        try add(.alreadyImported, presetID: presetID)
                    case .restoresDeleted(let presetID, let versionID):
                        guard let index = working.presets.firstIndex(where: { $0.presetID == presetID }) else { continue }
                        let note = Self.restore(index, version: versionID, in: &working)
                        if let classification = version.classifications.first {
                            Self.addClassification(classification, toVersion: versionID, ofPresetAt: index, in: &working)
                        }
                        changed += 1
                        try add(.restored, name: working.presets[index].name, reason: note, presetID: presetID)
                    case .earlierVersion(let presetID, let versionID, _):
                        guard let choice = choices[face.index] else {
                            // It was the current version when the plan was made; an earlier member of this
                            // import made another version current since. Its bytes are in the library.
                            if !face.needsChoice {
                                try add(.alreadyImported, presetID: presetID)
                                continue
                            }
                            throw PhotoError(.invalidInput, safeDiagnostic: "a preset with the same external UUID needs a choice before the import")
                        }
                        switch choice {
                        case .skip:
                            try add(.skipped, reason: "an earlier version of a preset in the library; its current version is unchanged")
                        case .replaceAsNewVersion:
                            guard let index = working.presets.firstIndex(where: { $0.presetID == presetID }) else { continue }
                            // A source is stored once in the library: that version becomes current again and
                            // every later version is kept. Only the manifest changes.
                            working.presets[index].currentVersion = versionID
                            if let classification = version.classifications.first {
                                Self.addClassification(classification, toVersion: versionID, ofPresetAt: index, in: &working)
                            }
                            changed += 1
                            try add(
                                .newVersion, name: working.presets[index].name,
                                reason: "an earlier version of this preset; it is the current version again and the later versions are kept",
                                presetID: presetID
                            )
                        case .keepBoth:
                            // Never offered for an earlier version (ADR-121 item 5, PresetDuplicate.offeredChoices); a
                            // caller that passes it anyway gets the file skipped with the reason, never a second preset.
                            try add(.skipped, reason: "Keep Both is not possible for an earlier version of a preset in the library "
                                + "(its file is stored once); choose Replace as New Version to make it current again")
                        }
                    case .sameExternalUUID(let presetID, _):
                        guard let choice = choices[face.index] else {
                            throw PhotoError(.invalidInput, safeDiagnostic: "a preset with the same external UUID needs a choice before the import")
                        }
                        switch choice {
                        case .skip:
                            try add(.skipped, reason: "the same preset UUID is already in the library")
                        case .replaceAsNewVersion:
                            guard let index = working.presets.firstIndex(where: { $0.presetID == presetID }) else { continue }
                            try Self.requireRoom(in: working, addingPreset: false, versionsOf: index)
                            var added = version
                            added.ordinal = Int64(working.presets[index].versions.count + 1)
                            working.presets[index].versions.append(added)
                            working.presets[index].currentVersion = added.versionID
                            sources.append((hash, staged))
                            changed += 1
                            try add(.newVersion, name: working.presets[index].name, presetID: presetID)
                        case .keepBoth:
                            try Self.requireRoom(in: working, addingPreset: true, versionsOf: nil)
                            let preset = Self.newPreset(face: face, externalUUID: member.externalUUID, version: version, sequence: sequence, in: working)
                            working.presets.append(preset)
                            sources.append((hash, staged))
                            changed += 1
                            try add(.keptBoth, name: preset.name, presetID: preset.presetID)
                        }
                    case .sameNameInGroup, .none:
                        try Self.requireRoom(in: working, addingPreset: true, versionsOf: nil)
                        let preset = Self.newPreset(face: face, externalUUID: member.externalUUID, version: version, sequence: sequence, in: working)
                        working.presets.append(preset)
                        sources.append((hash, staged))
                        changed += 1
                        try add(
                            .registered, name: preset.name,
                            reason: preset.name == face.name ? "" : "another preset in this group has this name; kept as a second preset",
                            presetID: preset.presetID
                        )
                    }
                }
            }
            if changed > 0 {
                for source in sources {
                    let bytes = try Self.readStaged(source.url, maximumBytes: configuration.xmpLimits.maximumBytes)
                    guard PresetCompatibility.digest([UInt8](bytes)) == source.hash else {
                        throw PhotoError(.integrityFailure, safeDiagnostic: "a staged preset changed between classification and registration")
                    }
                    try storage.writeSource(bytes, hash: source.hash)
                }
                onEvent?(.sourcesWritten(importID: importID, count: sources.count))
                barriers?.reach(.p1)
                working.sequence = sequence
                try persist(working)
                barriers?.reach(.p2)
            }
            finish(importID, pending)
            let snapshot = try Self.snapshot(of: library)
            onEvent?(.importCommitted(importID: importID, sequence: library.sequence, changed: changed, sourceHashes: sources.map { $0.hash }))
            return PresetImportReport(importID: importID, rows: rows, snapshot: snapshot)
        } catch {
            finish(importID, pending)
            let typed = Self.typed(error, "the preset import failed")
            onEvent?(.importFailed(importID: importID, code: typed.code, diagnostic: typed.safeDiagnostic))
            throw typed
        }
    }

    public func cancelImport(_ importID: PresetImportID) async {
        guard let pending = imports[importID] else { return }
        finish(importID, pending)
        onEvent?(.importCancelled(importID: importID))
    }

    /// Forgets a prepared import and removes its staging folder (every path ends here).
    private func finish(_ importID: PresetImportID, _ pending: PendingImport) {
        imports[importID] = nil
        try? storage.removeStagingFolder(pending.stagingFolder)
    }

    /// Reads, parses and classifies one staged file.
    private func classify(staged url: URL, fileName: String, index: Int) -> PendingMember {
        let shown = PresetIdentity.displayText(fileName)
        func rejected(_ reason: String, hash: SHA256Digest? = nil, length: Int = 0) -> PendingMember {
            PendingMember(
                face: PresetImportMember(
                    index: index, fileName: shown, status: .rejected(reason), name: "", group: "", sourceHash: hash, summary: nil, duplicate: nil
                ),
                stagedURL: url, typedHash: nil, externalUUID: nil, byteLength: length
            )
        }
        guard let data = try? Self.readStaged(url, maximumBytes: configuration.xmpLimits.maximumBytes) else {
            return rejected("the staged file could not be read")
        }
        let bytes = [UInt8](data)
        let hash = PresetCompatibility.digest(bytes)
        let document: CRSClassifiedDocument
        do {
            document = try CRSClassifierCore.classify(bytes: bytes, context: .presetFile, limits: configuration.xmpLimits)
        } catch {
            // Typed: the classifier throws only ParseFailure.
            return rejected("not a usable XMP file (" + error.description + ")", hash: hash, length: bytes.count)
        }
        let report = PresetCompatibility.evaluate(document, capabilities: configuration.capabilities, destination: nil)
        let identity = PresetIdentity(document: document, fileName: fileName)
        let status: PresetImportMemberStatus
        if document.documentClass != .developPreset {
            status = .listedOnly(report.reasons.first ?? "not a develop preset")
        } else if !document.isValid {
            status = .rejected(report.reasons.last ?? "invalid values")
        } else if report.outcome == .unsupported {
            status = .unsupported(report.reasons.joined(separator: "; "))
        } else {
            status = .ready
        }
        return PendingMember(
            face: PresetImportMember(
                index: index, fileName: shown, status: status, name: identity.name, group: identity.group, sourceHash: hash,
                summary: status == .ready ? report.summary(classifiedSequence: max(library.sequence, 1)) : nil, duplicate: nil
            ),
            stagedURL: url, typedHash: PresetCompatibility.digest(Array(document.canonicalTypedText.utf8)), externalUUID: identity.externalUUID,
            byteLength: bytes.count
        )
    }

    /// Fills in each ready member's relation to the library and to earlier members of the import.
    private func resolveDuplicates(_ units: inout [PendingUnit]) {
        var working = library
        let aliases = uuidAliases(of: working)
        for unitIndex in units.indices where units[unitIndex].rejection == nil {
            for memberIndex in units[unitIndex].members.indices {
                let member = units[unitIndex].members[memberIndex]
                guard member.face.status == .ready, let hash = member.face.sourceHash else { continue }
                let relation = Self.relation(
                    hash: hash, externalUUID: member.externalUUID, name: member.face.name, group: member.face.group, in: working, aliases: aliases
                )
                let face = member.face
                units[unitIndex].members[memberIndex].face = PresetImportMember(
                    index: face.index, fileName: face.fileName, status: face.status, name: face.name, group: face.group, sourceHash: hash,
                    summary: face.summary, duplicate: relation.map(Self.duplicate)
                )
                // Later members are compared with this one too: a stand-in entry marks it.
                if relation == nil || relation.map(Self.isNameOnly) == true {
                    working.presets.append(ParsedPreset(
                        presetID: Self.pendingMarker, name: face.name, group: face.group, favorite: false, externalUUID: member.externalUUID,
                        createdSequence: 1, deletedSequence: nil, currentVersion: Self.pendingMarker,
                        versions: [ParsedPresetVersion(
                            versionID: Self.pendingMarker, ordinal: 1, origin: PresetOrigin.xmpFile.rawValue, sourceSHA256: hash.hex,
                            byteLength: 1, typedHash: hash.hex, tableVersion: CRSFieldTable.version, createdSequence: 1, classifications: []
                        )]
                    ))
                } else if case .restoresDeleted(let presetID, let versionID)? = relation,
                          let index = working.presets.firstIndex(where: { $0.presetID == presetID }) {
                    // The commit brings it back before it decides the later members, and so does the plan: a
                    // later member with its UUID asks for the choice now instead of failing at the commit (22b).
                    _ = Self.restore(index, version: versionID, in: &working)
                }
            }
        }
    }

    /// The export UUIDs of native versions (S22c), mapped to their preset's ID, where they differ
    /// from its external UUID: an imported preset changed with Update with Current Settings
    /// exports under a new UUID, and importing that export must be recognized as the same preset
    /// (review B1 finding 22c). Deleted presets are included (the relation itself only matches a
    /// live one). A source that cannot be read adds no alias (its preset is listed as unreadable).
    private func uuidAliases(of library: ParsedPresetLibrary) -> [String: String] {
        var result: [String: String] = [:]
        for preset in library.presets where preset.presetID != Self.pendingMarker {
            for version in preset.versions where version.origin == PresetOrigin.native.rawValue {
                var uuid = nativeUUIDs[version.sourceSHA256]
                if uuid == nil, let source = try? SHA256Digest(hex: version.sourceSHA256), let bytes = try? storage.readSource(source),
                   let document = try? Self.nativeDocument([UInt8](bytes)) {
                    uuid = document.presetUUID
                    nativeUUIDs[version.sourceSHA256] = document.presetUUID
                }
                if let uuid, uuid != preset.externalUUID, result[uuid] == nil { result[uuid] = preset.presetID }
            }
        }
        return result
    }

    // MARK: Reports

    public func report(for versionID: PresetVersionID, destination: PresetDestination?) async throws -> PresetCompatibilityReport {
        try requireLoaded()
        let wanted = versionID.description
        for preset in library.presets {
            if let version = preset.versions.first(where: { $0.versionID == wanted }) {
                let source = try SHA256Digest(hex: version.sourceSHA256)
                return try report(source: source, origin: version.origin, destination: destination)
            }
        }
        throw PhotoError(.invalidInput, safeDiagnostic: "no such preset version")
    }

    /// Classifies stored source bytes (verified against their hash by the storage). A native
    /// version (S22c) is read as a native preset document; every other origin as Camera Raw XMP.
    private func report(source: SHA256Digest, origin: String, destination: PresetDestination?) throws(PhotoError) -> PresetCompatibilityReport {
        let key = ReportKey(source: source.hex, destination: destination)
        if let cached = reports[key] { return cached }
        let bytes = try storage.readSource(source)
        if origin == PresetOrigin.native.rawValue {
            let evaluated = try Self.nativeReport([UInt8](bytes), capabilities: configuration.capabilities, destination: destination)
            if reports.count >= 64 { reports.removeAll() }
            reports[key] = evaluated
            return evaluated
        }
        let document: CRSClassifiedDocument
        do {
            document = try CRSClassifierCore.classify(bytes: [UInt8](bytes), context: .presetFile, limits: configuration.xmpLimits)
        } catch {
            // Typed: the classifier throws only ParseFailure.
            throw PhotoError(.integrityFailure, safeDiagnostic: "a stored preset source no longer parses (\(error.kind.rawValue))")
        }
        let evaluated = PresetCompatibility.evaluate(document, capabilities: configuration.capabilities, destination: destination)
        if reports.count >= 64 { reports.removeAll() }
        reports[key] = evaluated
        return evaluated
    }

    // MARK: Authoring (S22c: New Preset…, Update with Current Settings, Export Preset…)

    public func createPreset(name: String, group: String, settings: PresetRecipeDelta) async throws -> PresetAuthoringResult {
        do {
            try requireLoaded()
            let cleanedName = PresetIdentity.displayText(name)
            let cleanedGroup = PresetIdentity.displayText(group)
            guard !cleanedName.isEmpty else { throw PhotoError(.invalidInput, safeDiagnostic: "a preset name cannot be empty") }
            guard !settings.isEmpty else { throw PhotoError(.invalidInput, safeDiagnostic: "choose at least one setting for the preset") }
            let taken = library.presets.contains { preset in
                preset.deletedSequence == nil && PresetGroupName.same(preset.group, cleanedGroup)
                    && preset.name.lowercased() == cleanedName.lowercased()
            }
            guard !taken else {
                throw PhotoError(.invalidInput, safeDiagnostic: "a preset with this name is already in this group; choose another name, "
                    + "or use Update with Current Settings on that preset")
            }
            var working = library
            try Self.requireRoom(in: working, addingPreset: true, versionsOf: nil)
            let sequence = working.sequence + 1
            let exportUUID = Self.newExportUUID()
            let made = try nativeVersion(settings, presetUUID: exportUUID, ordinal: 1, sequence: sequence)
            let presetID = PresetID()
            // The export UUID is also the preset's external UUID: importing our own export later is
            // recognized as the same preset (the duplicate choice), never registered silently.
            working.presets.append(ParsedPreset(
                presetID: presetID.description, name: cleanedName, group: cleanedGroup, favorite: false, externalUUID: exportUUID,
                createdSequence: sequence, deletedSequence: nil, currentVersion: made.version.versionID, versions: [made.version]
            ))
            working.sequence = sequence
            try commitNative(working, bytes: made.bytes, hash: made.hash)
            let versionID = try PresetVersionID(string: made.version.versionID)
            onEvent?(.authored(kind: "create", presetID: presetID, versionID: versionID, sourceHash: made.hash, sequence: library.sequence))
            return PresetAuthoringResult(snapshot: try Self.snapshot(of: library), presetID: presetID, versionID: versionID)
        } catch {
            throw Self.typed(error, "the preset could not be created")
        }
    }

    public func updatePreset(_ presetID: PresetID, settings: PresetRecipeDelta) async throws -> PresetAuthoringResult {
        do {
            try requireLoaded()
            guard !settings.isEmpty else { throw PhotoError(.invalidInput, safeDiagnostic: "choose at least one setting for the preset") }
            guard let index = library.presets.firstIndex(where: { $0.presetID == presetID.description && $0.deletedSequence == nil }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "no such preset")
            }
            let preset = library.presets[index]
            guard let current = preset.versions.first(where: { $0.versionID == preset.currentVersion }) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the preset has no current version")
            }
            // A native preset keeps its export UUID across updates (it is the same preset). An
            // imported preset changed here is a modified preset: it gets a new UUID, so an export
            // never claims to be the original file's preset (S22 brief section 10).
            var exportUUID = Self.newExportUUID()
            if current.origin == PresetOrigin.native.rawValue {
                let document = try Self.nativeDocument([UInt8](try storage.readSource(SHA256Digest(hex: current.sourceSHA256))))
                exportUUID = document.presetUUID
                if let reading = try? NativePresetFields.read(document), reading.unknownPaths.isEmpty, reading.delta == settings {
                    return PresetAuthoringResult(snapshot: try Self.snapshot(of: library), presetID: presetID, versionID: nil)
                }
            }
            var working = library
            try Self.requireRoom(in: working, addingPreset: false, versionsOf: index)
            let sequence = working.sequence + 1
            let made = try nativeVersion(settings, presetUUID: exportUUID, ordinal: Int64(preset.versions.count + 1), sequence: sequence)
            working.presets[index].versions.append(made.version)
            working.presets[index].currentVersion = made.version.versionID
            working.sequence = sequence
            try commitNative(working, bytes: made.bytes, hash: made.hash)
            let versionID = try PresetVersionID(string: made.version.versionID)
            onEvent?(.authored(kind: "update", presetID: presetID, versionID: versionID, sourceHash: made.hash, sequence: library.sequence))
            return PresetAuthoringResult(snapshot: try Self.snapshot(of: library), presetID: presetID, versionID: versionID)
        } catch {
            throw Self.typed(error, "the preset could not be updated")
        }
    }

    public func exportPreset(_ presetID: PresetID, mode: PresetExportMode) async throws -> PresetExportResult {
        do {
            try requireLoaded()
            guard let preset = library.presets.first(where: { $0.presetID == presetID.description && $0.deletedSequence == nil }) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "no such preset")
            }
            guard let current = preset.versions.first(where: { $0.versionID == preset.currentVersion }) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the preset has no current version")
            }
            let stored = [UInt8](try storage.readSource(SHA256Digest(hex: current.sourceSHA256)))
            let fileName = XMPPresetWriter.suggestedFileName(for: preset.name)
            if current.origin != PresetOrigin.native.rawValue {
                // An unmodified imported preset: its original bytes, verbatim (nothing re-encoded,
                // nothing dropped, nothing spliced; document 32).
                var notes = ["This is the preset's original imported file, unchanged."]
                if let document = try? CRSClassifierCore.classify(bytes: stored, context: .presetFile, limits: configuration.xmpLimits) {
                    let identity = PresetIdentity(document: document, fileName: preset.name)
                    if identity.name != preset.name || identity.group != preset.group {
                        notes.append("It keeps the name and group stored in it (“\(identity.name)”); renaming in TruongRoom does not rewrite imported files.")
                    }
                }
                let report = PresetExportReport(presetID: presetID, mode: mode, verbatim: true, written: [], omitted: [], notes: notes)
                onEvent?(.exported(presetID: presetID, mode: mode, verbatim: true, outputHash: PresetCompatibility.digest(stored), written: [], omitted: 0))
                return .ready(bytes: Data(stored), suggestedFileName: fileName, report: report)
            }
            let document = try Self.nativeDocument(stored)
            let reading: NativePresetFields.Reading
            do {
                reading = try NativePresetFields.read(document)
            } catch {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a stored native preset holds a value its field does not accept")
            }
            let plan = XMPPresetWriter.plan(reading, capabilities: configuration.capabilities)
            if plan.written.isEmpty || (mode == .full && !plan.omitted.isEmpty) {
                let notes = plan.written.isEmpty ? ["Nothing in this preset can be written in Lightroom's format by this build."] : []
                let report = PresetExportReport(presetID: presetID, mode: mode, verbatim: false, written: plan.written, omitted: plan.omitted, notes: notes)
                onEvent?(.exportBlocked(presetID: presetID, omitted: plan.omitted.count))
                return .blocked(report)
            }
            let bytes: [UInt8]
            do {
                bytes = try XMPPresetWriter.serialize(name: preset.name, group: preset.group, uuid: document.presetUUID, fields: plan.fields)
            } catch {
                throw PhotoError(.invalidInput, safeDiagnostic: "the preset cannot be written in Lightroom's format (\(error))")
            }
            guard XMPPresetWriter.verify(bytes, name: preset.name, group: preset.group, uuid: document.presetUUID, fields: plan.fields) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the written preset does not read back as written")
            }
            let notes = plan.omitted.isEmpty ? [] : ["Only the settings listed as written are in the file (Export Supported Settings Only)."]
            let report = PresetExportReport(presetID: presetID, mode: mode, verbatim: false, written: plan.written, omitted: plan.omitted, notes: notes)
            onEvent?(.exported(
                presetID: presetID, mode: mode, verbatim: false, outputHash: PresetCompatibility.digest(bytes), written: plan.written.map(\.rowID),
                omitted: plan.omitted.count
            ))
            return .ready(bytes: Data(bytes), suggestedFileName: fileName, report: report)
        } catch {
            throw Self.typed(error, "the preset could not be exported")
        }
    }

    /// A new native version holding exactly `settings`: its document bytes (read back strictly
    /// before anything is written), their SHA-256 and the manifest entry with its classification.
    private func nativeVersion(
        _ settings: PresetRecipeDelta, presetUUID: String, ordinal: Int64, sequence: Int64
    ) throws(PhotoError) -> (version: ParsedPresetVersion, bytes: Data, hash: SHA256Digest) {
        let versionID = PresetVersionID()
        let document: NativePresetDocument
        do {
            document = try NativePresetFields.document(of: settings, presetUUID: presetUUID, versionID: versionID)
        } catch {
            throw PhotoError(.invalidInput, safeDiagnostic: "the preset's settings cannot be stored")
        }
        let bytes = NativePresetDocumentWriter.encode(document)
        guard let reread = try? NativePresetDocumentParser.parse(bytes), reread == document,
              let reading = try? NativePresetFields.read(reread), reading.unknownPaths.isEmpty, reading.delta == settings
        else { throw PhotoError(.integrityFailure, safeDiagnostic: "a native preset does not survive a strict read") }
        let report = try Self.nativeReport(bytes, capabilities: configuration.capabilities)
        let hash = PresetCompatibility.digest(bytes)
        let version = ParsedPresetVersion(
            versionID: versionID.description, ordinal: ordinal, origin: PresetOrigin.native.rawValue, sourceSHA256: hash.hex,
            byteLength: Int64(bytes.count), typedHash: PresetCompatibility.digest(Array(document.canonicalSettingsText.utf8)).hex,
            tableVersion: NativePresetFields.tableVersion, createdSequence: sequence,
            classifications: [Self.parsed(report.summary(classifiedSequence: sequence))]
        )
        return (version, Data(bytes), hash)
    }

    /// The source file first, then the one manifest replace (the import's barriers: P1 between
    /// the two, P2 after the replace). A kill at P1 leaves an unnamed source that the next load
    /// sweeps; a kill at P2 leaves the new preset registered.
    private func commitNative(_ working: ParsedPresetLibrary, bytes: Data, hash: SHA256Digest) throws(PhotoError) {
        try storage.writeSource(bytes, hash: hash)
        barriers?.reach(.p1)
        try persist(working)
        barriers?.reach(.p2)
    }

    static func nativeDocument(_ bytes: [UInt8]) throws(PhotoError) -> NativePresetDocument {
        do {
            return try NativePresetDocumentParser.parse(bytes)
        } catch {
            // Typed: the parser throws only ParseFailure.
            if error.kind == .unsupported {
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "a preset made by a newer TruongRoom (\(error.reason))")
            }
            throw PhotoError(.integrityFailure, safeDiagnostic: "a stored native preset no longer parses (\(error.kind.rawValue))")
        }
    }

    static func nativeReport(
        _ bytes: [UInt8], capabilities: DevelopCapabilitySet, destination: PresetDestination? = nil
    ) throws(PhotoError) -> PresetCompatibilityReport {
        let document = try nativeDocument(bytes)
        do {
            return try NativePresetCompatibility.evaluate(document, capabilities: capabilities, destination: destination)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a stored native preset holds a value its field does not accept")
        }
    }

    /// 32 uppercase hex digits: the `crs:UUID` form.
    static func newExportUUID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased()
    }

    /// The settings an export can write in this build (the writer's rule, without a preset).
    static func exportableTitles(_ capabilities: DevelopCapabilitySet) -> [String] {
        NativePresetFields.all.filter { XMPPresetWriter.isExportable($0, capabilities: capabilities) }.map(\.title)
    }

    // MARK: Registry operations

    public func rename(_ presetID: PresetID, to name: String) async throws -> PresetLibrarySnapshot {
        let cleaned = PresetIdentity.displayText(name)
        guard !cleaned.isEmpty else { throw PhotoError(.invalidInput, safeDiagnostic: "a preset name cannot be empty") }
        return try change(presetID, kind: "rename") { preset in
            guard preset.name != cleaned else { return false }
            preset.name = cleaned
            return true
        }
    }

    public func setGroup(_ presetID: PresetID, to group: String) async throws -> PresetLibrarySnapshot {
        let cleaned = PresetIdentity.displayText(group)
        return try change(presetID, kind: "group") { preset in
            // ADR-121 item 5: "User Presets" and no group are one group; moving between them changes nothing.
            guard preset.group != cleaned, !(PresetGroupName.key(preset.group).isEmpty && PresetGroupName.key(cleaned).isEmpty) else { return false }
            preset.group = cleaned
            return true
        }
    }

    public func setFavorite(_ presetID: PresetID, _ favorite: Bool) async throws -> PresetLibrarySnapshot {
        try change(presetID, kind: "favorite") { preset in
            guard preset.favorite != favorite else { return false }
            preset.favorite = favorite
            return true
        }
    }

    public func delete(_ presetID: PresetID) async throws -> PresetLibrarySnapshot {
        let sequence = library.sequence + 1
        return try change(presetID, kind: "delete") { preset in
            preset.deletedSequence = sequence
            return true
        }
    }

    /// One registry change of one live preset: a new sequence and one manifest replace.
    private func change(_ presetID: PresetID, kind: String, _ body: (inout ParsedPreset) -> Bool) throws(PhotoError) -> PresetLibrarySnapshot {
        try requireLoaded()
        var working = library
        guard let index = working.presets.firstIndex(where: { $0.presetID == presetID.description && $0.deletedSequence == nil }) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "no such preset")
        }
        if body(&working.presets[index]) {
            working.sequence += 1
            try persist(working)
            onEvent?(.changed(kind: kind, presetID: presetID, sequence: library.sequence))
        }
        return try Self.snapshot(of: library)
    }

    // MARK: Persistence

    /// Encodes, checks that the bytes survive the strict parser unchanged, and replaces the
    /// manifest durably. The in-memory library changes only after the replace succeeded.
    private func persist(_ new: ParsedPresetLibrary) throws(PhotoError) {
        let bytes = PresetLibraryManifestWriter.encode(new)
        guard let reparsed = try? PresetLibraryManifestParser.parse(bytes), reparsed == new else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the preset library manifest does not survive a strict parse")
        }
        try storage.replaceManifest(Data(bytes), expecting: manifestHash)
        library = new
        manifestHash = PresetCompatibility.digest(bytes)
    }

    // MARK: Pure helpers

    static let pendingMarker = "00000000-0000-0000-0000-000000000000"

    /// How new bytes relate to the library. The associated ID is the existing preset's.
    enum Relation: Hashable {
        /// Identical bytes of a live preset's current version.
        case alreadyImported(String)
        /// Identical bytes of one version of a deleted preset (that version becomes current).
        case restoresDeleted(String, versionID: String)
        /// Identical bytes of an earlier member of the same import.
        case repeatedInImport(String)
        case sameExternalUUID(String, name: String)
        /// Identical bytes of a live preset's earlier (not current) version: the user chooses, as
        /// for the same UUID (review B1 finding 22a).
        case earlierVersion(String, versionID: String, name: String)
        case sameNameInGroup
    }

    /// `aliases` maps further UUIDs a preset answers to (its native versions' export UUIDs,
    /// ``uuidAliases(of:)``) to its preset ID.
    static func relation(
        hash: SHA256Digest, externalUUID: String?, name: String, group: String, in library: ParsedPresetLibrary,
        aliases: [String: String] = [:]
    ) -> Relation? {
        let hex = hash.hex
        // A source is unique in the library, so at most one preset holds these bytes.
        for preset in library.presets {
            guard let version = preset.versions.first(where: { $0.sourceSHA256 == hex }) else { continue }
            if preset.presetID == pendingMarker { return .repeatedInImport(preset.presetID) }
            if preset.deletedSequence != nil { return .restoresDeleted(preset.presetID, versionID: version.versionID) }
            if version.versionID == preset.currentVersion { return .alreadyImported(preset.presetID) }
            return .earlierVersion(preset.presetID, versionID: version.versionID, name: preset.name)
        }
        let live = library.presets.filter { $0.deletedSequence == nil }
        if let externalUUID, let same = live.first(where: { $0.externalUUID == externalUUID || aliases[externalUUID] == $0.presetID }) {
            return .sameExternalUUID(same.presetID, name: same.name)
        }
        if live.contains(where: { PresetGroupName.same($0.group, group) && $0.name.lowercased() == name.lowercased() }) {
            return .sameNameInGroup
        }
        return nil
    }

    private static func duplicate(_ relation: Relation) -> PresetDuplicate {
        switch relation {
        case .alreadyImported(let id):
            guard let presetID = try? PresetID(string: id) else { return .repeatedInImport }
            return .alreadyImported(presetID)
        case .restoresDeleted(let id, _):
            guard let presetID = try? PresetID(string: id) else { return .repeatedInImport }
            return .restoresDeleted(presetID)
        case .repeatedInImport:
            return .repeatedInImport
        case .sameExternalUUID(_, let name):
            return .sameExternalUUID(existingName: name)
        case .earlierVersion(_, _, let name):
            // ADR-121 item 5: its own relation, whose sheet offers only Replace as New Version and Skip.
            return .earlierVersion(existingName: name)
        case .sameNameInGroup:
            return .sameNameInGroup
        }
    }

    private static func isNameOnly(_ relation: Relation) -> Bool {
        relation == .sameNameInGroup
    }

    private static func isRejected(_ status: PresetImportMemberStatus) -> Bool {
        if case .rejected = status { return true }
        return false
    }

    private static func newPreset(
        face: PresetImportMember, externalUUID: String?, version: ParsedPresetVersion, sequence: Int64, in library: ParsedPresetLibrary
    ) -> ParsedPreset {
        let live = library.presets.filter { $0.deletedSequence == nil && PresetGroupName.same($0.group, face.group) }
        let name = PresetIdentity.disambiguated(face.name) { candidate in
            live.contains { $0.name.lowercased() == candidate.lowercased() }
        }
        return ParsedPreset(
            presetID: PresetID().description, name: name, group: face.group, favorite: false, externalUUID: externalUUID,
            createdSequence: sequence, deletedSequence: nil, currentVersion: version.versionID, versions: [version]
        )
    }

    /// Brings a deleted preset back (review B1 finding 22a): the version whose bytes were imported
    /// becomes current (never a later version the file does not hold; later ones stay in the
    /// library), and the name becomes "Name (2)" when a live preset of its group now holds it, as
    /// for a new preset. Returns the report's note ("" when neither applies).
    static func restore(_ index: Int, version versionID: String, in library: inout ParsedPresetLibrary) -> String {
        let preset = library.presets[index]
        var taken = Set<String>()
        for (other, candidate) in library.presets.enumerated()
        where other != index && candidate.deletedSequence == nil && PresetGroupName.same(candidate.group, preset.group) {
            taken.insert(candidate.name.lowercased())
        }
        let name = PresetIdentity.disambiguated(preset.name) { taken.contains($0.lowercased()) }
        var notes: [String] = []
        if versionID != preset.currentVersion {
            notes.append("restored at the version in this file; its later versions are kept in the library")
        }
        if name != preset.name { notes.append("another preset in this group has this name; restored as “\(name)”") }
        library.presets[index].deletedSequence = nil
        library.presets[index].currentVersion = versionID
        library.presets[index].name = name
        return notes.joined(separator: "; ")
    }

    /// A version made current again by an import gets this build's classification of the same
    /// bytes when it has none for this capability set (``load()`` classifies current versions
    /// only), so the list never shows it as unclassified. At most four are kept, as there.
    static func addClassification(
        _ classification: ParsedPresetClassification, toVersion versionID: String, ofPresetAt index: Int, in library: inout ParsedPresetLibrary
    ) {
        guard let versionIndex = library.presets[index].versions.firstIndex(where: { $0.versionID == versionID }) else { return }
        var classifications = library.presets[index].versions[versionIndex].classifications
        guard !classifications.contains(where: { $0.capabilityHash == classification.capabilityHash }) else { return }
        classifications.append(classification)
        classifications.sort { $0.classifiedSequence < $1.classifiedSequence }
        let extra = classifications.count - PresetLibraryManifestParser.maximumClassificationsPerVersion
        if extra > 0 { classifications.removeFirst(extra) }
        library.presets[index].versions[versionIndex].classifications = classifications
    }

    /// The manifest's own bounds, checked before the library grows (never a manifest that the
    /// strict parser would refuse).
    private static func requireRoom(in library: ParsedPresetLibrary, addingPreset: Bool, versionsOf index: Int?) throws(PhotoError) {
        let versions = library.presets.reduce(0) { $0 + $1.versions.count }
        let full = (addingPreset && library.presets.count >= PresetLibraryManifestParser.maximumPresets)
            || versions >= PresetLibraryManifestParser.maximumVersions
            || (index.map { library.presets[$0].versions.count >= PresetLibraryManifestParser.maximumVersionsPerPreset } ?? false)
        if full { throw PhotoError(.invalidInput, safeDiagnostic: "the preset library is full") }
    }

    private static func plan(_ importID: PresetImportID, _ units: [PendingUnit]) -> PresetImportPlan {
        PresetImportPlan(importID: importID, units: units.map { unit in
            PresetImportUnit(
                index: unit.index, fileName: unit.fileName, origin: unit.origin, rejection: unit.rejection, members: unit.members.map(\.face)
            )
        })
    }

    private static func row(
        _ index: Int, _ unit: PendingUnit, fileName: String, action: PresetImportAction, name: String, group: String, reason: String,
        member: PendingMember?, presetID: PresetID?
    ) -> PresetImportRow {
        PresetImportRow(
            index: index, unitFileName: unit.fileName, fileName: fileName, origin: unit.origin, action: action, name: name, group: group,
            reason: reason, sourceHash: member?.face.sourceHash, summary: member?.face.summary, presetID: presetID
        )
    }

    /// Copies a chosen file into staging, refusing anything that is not a regular file of
    /// 1…`maximumBytes` bytes. Returns the refusal, or nil.
    private static func copyBounded(from source: URL, to destination: URL, maximumBytes: Int) -> String? {
        guard let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true else {
            return "the file could not be read"
        }
        guard let size = values.fileSize, size > 0 else { return "the file is empty" }
        guard size <= maximumBytes else { return "larger than \(maximumBytes) bytes" }
        guard let data = try? Data(contentsOf: source, options: [.uncached]), data.count <= maximumBytes, !data.isEmpty else {
            return "the file could not be read"
        }
        do {
            try data.write(to: destination, options: .withoutOverwriting)
        } catch {
            return "the staging folder could not be written"
        }
        return nil
    }

    private static func readStaged(_ url: URL, maximumBytes: Int) throws(PhotoError) -> Data {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
              let size = values.fileSize, size > 0, size <= maximumBytes, let data = try? Data(contentsOf: url, options: [.uncached]),
              data.count == size
        else { throw PhotoError(.ioFailure, safeDiagnostic: "a staged preset file could not be read") }
        return data
    }

    // MARK: Model conversion

    static func parse(_ bytes: [UInt8]) throws(PhotoError) -> ParsedPresetLibrary {
        do {
            return try PresetLibraryManifestParser.parse(bytes)
        } catch {
            // Typed: the manifest parser throws only ParseFailure.
            switch error.kind {
            case .unsupported:
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "the preset library needs a newer TruongRoom (\(error.reason))")
            case .malformed, .limitExceeded, .integrity:
                throw PhotoError(.integrityFailure, safeDiagnostic: "the preset library manifest is damaged (\(error.reason))")
            }
        }
    }

    static func typed(_ error: any Error, _ fallback: String) -> PhotoError {
        (error as? PhotoError) ?? PhotoError(.ioFailure, safeDiagnostic: fallback)
    }

    static func parsed(_ summary: PresetClassificationSummary) -> ParsedPresetClassification {
        ParsedPresetClassification(
            capabilityHash: summary.capabilityHash.hex, outcome: summary.outcome.rawValue,
            counts: ParsedPresetCounts(
                metadata: Int64(summary.counts.metadata), inert: Int64(summary.counts.inert), supported: Int64(summary.counts.supported),
                substituted: Int64(summary.counts.substituted), deferred: Int64(summary.counts.deferred),
                unsupported: Int64(summary.counts.unsupported), unknown: Int64(summary.counts.unknown), invalid: Int64(summary.counts.invalid)
            ),
            applicable: Int64(summary.applicable), corrections: Int64(summary.corrections), unverifiedMapping: Int64(summary.unverifiedMapping),
            defaultAssumed: Int64(summary.defaultAssumed), warnings: summary.warnings.map(\.rawValue).sorted(),
            classifiedSequence: summary.classifiedSequence
        )
    }

    static func summary(_ parsed: ParsedPresetClassification) throws(PhotoError) -> PresetClassificationSummary {
        guard let outcome = PresetOutcome(rawValue: parsed.outcome) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "unknown preset outcome in the manifest")
        }
        var counts = PresetOutcomeCounts()
        counts.metadata = Int(parsed.counts.metadata)
        counts.inert = Int(parsed.counts.inert)
        counts.supported = Int(parsed.counts.supported)
        counts.substituted = Int(parsed.counts.substituted)
        counts.deferred = Int(parsed.counts.deferred)
        counts.unsupported = Int(parsed.counts.unsupported)
        counts.unknown = Int(parsed.counts.unknown)
        counts.invalid = Int(parsed.counts.invalid)
        let capability = try SHA256Digest(hex: parsed.capabilityHash)
        return PresetClassificationSummary(
            capabilityHash: capability, outcome: outcome, counts: counts, applicable: Int(parsed.applicable),
            corrections: Int(parsed.corrections), unverifiedMapping: Int(parsed.unverifiedMapping), defaultAssumed: Int(parsed.defaultAssumed),
            warnings: parsed.warnings.compactMap(PresetWarning.init(rawValue:)), classifiedSequence: parsed.classifiedSequence
        )
    }

    static func snapshot(of library: ParsedPresetLibrary) throws(PhotoError) -> PresetLibrarySnapshot {
        var presets: [PresetRecord] = []
        presets.reserveCapacity(library.presets.count)
        for preset in library.presets {
            var versions: [PresetVersionRecord] = []
            for version in preset.versions {
                guard let origin = PresetOrigin(rawValue: version.origin) else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "unknown preset origin in the manifest")
                }
                var classifications: [PresetClassificationSummary] = []
                for classification in version.classifications {
                    let converted = try summary(classification)
                    classifications.append(converted)
                }
                let versionID = try PresetVersionID(string: version.versionID)
                let sourceHash = try SHA256Digest(hex: version.sourceSHA256)
                let typedHash = try SHA256Digest(hex: version.typedHash)
                versions.append(PresetVersionRecord(
                    versionID: versionID, ordinal: Int(version.ordinal), origin: origin, sourceHash: sourceHash,
                    byteLength: Int(version.byteLength), typedHash: typedHash, tableVersion: version.tableVersion,
                    createdSequence: version.createdSequence, classifications: classifications
                ))
            }
            let presetID = try PresetID(string: preset.presetID)
            let currentVersionID = try PresetVersionID(string: preset.currentVersion)
            presets.append(PresetRecord(
                presetID: presetID, name: preset.name, group: preset.group, favorite: preset.favorite,
                externalUUID: preset.externalUUID, createdSequence: preset.createdSequence, deletedSequence: preset.deletedSequence,
                currentVersionID: currentVersionID, versions: versions
            ))
        }
        return PresetLibrarySnapshot(sequence: library.sequence, presets: presets)
    }
}
