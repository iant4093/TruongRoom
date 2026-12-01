import Foundation
import PhotoContracts
import PhotoDomain

/// The pure planning steps of the Lightroom import (S23b; S23 brief sections 5–9): what the
/// catalog structure becomes at Start, and what one photo becomes in a window. No I/O; the
/// coordinator feeds it records and file facts and commits the result. Unit-tested.
public enum LightroomImportPlanner {
    public static let quickCollectionName = "Quick Collection (Lightroom)"
    public static let untitledCollection = "Untitled Collection"

    // MARK: Phase 0: collections and keywords

    public struct StructurePlan: Sendable {
        public let collections: [LightroomCollectionCommit]
        public let keywords: [LightroomKeywordRecord]
        public let notes: [String]
    }

    /// Collections (parents before children; cycles broken; deep sets moved to the top level;
    /// only sets hold collections), smart rules converted (never broadened), the Quick
    /// Collection kept only when it has photos, internal system collections skipped; keywords
    /// normalized, ordered parents first, cycles broken, too-deep or unnamed ones left out. Every
    /// such decision is a report note.
    public static func planStructure(_ structure: LightroomCatalogStructure, adapter: any LightroomInterchangeAdapting) -> StructurePlan {
        var notes: [String] = []
        let records = Dictionary(structure.collections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var included: [Int64: LightroomCollectionRecord] = [:]
        for record in structure.collections {
            switch record.role {
            case .internalSystem:
                notes.append("a Lightroom system collection (\(record.creationID.prefix(64))) was not imported")
            case .quick where record.memberCount == 0:
                notes.append("the Lightroom Quick Collection is empty and was not imported")
            default:
                included[record.id] = record
            }
        }
        // A parent must be an included set; otherwise the collection goes to the top level.
        var parents: [Int64: Int64] = [:]
        for record in included.values {
            guard let parent = record.parentID else { continue }
            if let candidate = included[parent], candidate.role == .set {
                parents[record.id] = parent
            } else if records[parent] != nil {
                notes.append("“\(displayName(record))” was placed at the top level (its Lightroom parent is not a collection set that is imported)")
            }
        }
        // Break cycles and enforce the nesting bound.
        for id in included.keys.sorted() {
            var seen: [Int64] = [id]
            var current = parents[id]
            while let next = current {
                if seen.contains(next) || seen.count >= LibraryOpLimits.maximumDepth {
                    parents[id] = nil
                    notes.append("“\(displayName(included[id]!))” was placed at the top level (its Lightroom sets form a cycle or nest too deep)")
                    break
                }
                seen.append(next)
                current = parents[next]
            }
        }
        // Parents first, in `id_local` order within a level.
        var ordered: [LightroomCollectionRecord] = []
        var placed = Set<Int64>()
        var pending = included.values.sorted { $0.id < $1.id }
        while !pending.isEmpty {
            var progressed = false
            pending.removeAll { record in
                guard parents[record.id].map(placed.contains) ?? true else { return false }
                ordered.append(record)
                placed.insert(record.id)
                progressed = true
                return true
            }
            if !progressed { break }   // unreachable after cycle breaking; never loops forever
        }
        var commits: [LightroomCollectionCommit] = []
        for record in ordered {
            let kind: CollectionKind
            var name = CollectionName.normalized(record.name) ?? untitledCollection
            var source = "Lightroom"
            var rule: LightroomSmartRuleAdaptation?
            switch record.role {
            case .set: kind = .set
            case .regular: kind = .manual
            case .quick:
                kind = .manual
                name = quickCollectionName
                source = "Lightroom Quick Collection"
            case .otherModule:
                kind = .manual
                source = record.origin ?? "Other"
            case .smart:
                kind = .smart
                if let bytes = record.smartRule, !record.smartRuleUnreadable {
                    rule = adapter.convertSmartRule(bytes)
                } else {
                    rule = adapter.convertSmartRule([])
                }
                if let rule, rule.status != .converted {
                    notes.append("the smart collection “\(name)” has a rule TruongRoom cannot express exactly; it shows no photos (Lightroom rule kept)"
                                 + (rule.unsupportedItems.isEmpty ? "" : ": " + rule.unsupportedItems.prefix(4).joined(separator: ", ")))
                }
            case .internalSystem:
                continue
            }
            if record.role == .otherModule {
                notes.append("“\(name)” came from Lightroom’s \(source) module; it is an ordinary collection here and its layout is not imported")
            }
            commits.append(LightroomCollectionCommit(
                lrID: record.id, collectionID: CollectionID(), kind: kind, parentLRID: parents[record.id], name: name, source: source,
                creationID: record.creationID, ruleBytes: rule?.ruleBytes, ruleStatus: rule?.status,
                lrRule: record.role == .smart ? record.smartRule.map { Data($0.prefix(65_536)) } : nil
            ))
        }
        let (keywords, keywordNotes) = planKeywords(structure.keywords)
        return StructurePlan(collections: commits, keywords: keywords, notes: LightroomPhotoReport.bounded(notes + keywordNotes))
    }

    static func displayName(_ record: LightroomCollectionRecord) -> String {
        CollectionName.normalized(record.name) ?? untitledCollection
    }

    /// Keywords with normalized names, parents before children; a cycle is broken at its lowest
    /// `id_local` (it becomes top-level); a keyword deeper than the keyword tree allows, or one
    /// whose name is not valid, is left out with its descendants.
    static func planKeywords(_ records: [LightroomKeywordRecord]) -> ([LightroomKeywordRecord], [String]) {
        var notes: [String] = []
        var valid: [Int64: LightroomKeywordRecord] = [:]
        var invalid = Set<Int64>()
        for record in records {
            guard let name = KeywordName.normalized(record.name) else {
                notes.append("a Lightroom keyword with an empty or invalid name was not imported")
                invalid.insert(record.id)
                continue
            }
            valid[record.id] = LightroomKeywordRecord(
                id: record.id, parentID: record.parentID, name: name, isPerson: record.isPerson, includeOnExport: record.includeOnExport,
                exportParents: record.exportParents, exportSynonyms: record.exportSynonyms,
                synonyms: record.synonyms.compactMap(KeywordName.normalized)
            )
        }
        var parents: [Int64: Int64] = [:]
        var excluded = Set<Int64>()
        for record in valid.values {
            guard let parent = record.parentID else { continue }
            if valid[parent] != nil {
                parents[record.id] = parent
            } else if invalid.contains(parent) {
                // A keyword under one that is not imported is left out with it (never re-parented).
                excluded.insert(record.id)
            }
        }
        var depth: [Int64: Int] = [:]
        for id in valid.keys.sorted() {
            var chain: [Int64] = [id]
            var current = parents[id]
            var broke = false
            while let next = current {
                if chain.contains(next) {
                    parents[id] = nil
                    notes.append("the Lightroom keyword “\(valid[id]!.name)” was placed at the top level (its parents form a cycle)")
                    broke = true
                    break
                }
                chain.append(next)
                // Bounded (pre-build review, batch B1-I): a chain already deeper than the keyword tree allows is
                // decided; walking on (a hostile catalog can nest 100,000 keywords) would make this quadratic.
                if chain.count > KeywordTree.maximumDepth { break }
                current = parents[next]
            }
            if !broke, chain.count > KeywordTree.maximumDepth {
                excluded.insert(id)
                notes.append("the Lightroom keyword “\(valid[id]!.name)” is nested deeper than \(KeywordTree.maximumDepth) levels and was not imported")
            }
            depth[id] = chain.count
        }
        var ordered: [LightroomKeywordRecord] = []
        var placed = Set<Int64>()
        var pending = valid.values.filter { !excluded.contains($0.id) }.sorted { $0.id < $1.id }
        while !pending.isEmpty {
            var progressed = false
            pending.removeAll { record in
                if let parent = parents[record.id] {
                    if excluded.contains(parent) {
                        excluded.insert(record.id)
                        progressed = true
                        return true
                    }
                    guard placed.contains(parent) else { return false }
                }
                ordered.append(LightroomKeywordRecord(
                    id: record.id, parentID: parents[record.id], name: record.name, isPerson: record.isPerson, includeOnExport: record.includeOnExport,
                    exportParents: record.exportParents, exportSynonyms: record.exportSynonyms, synonyms: record.synonyms
                ))
                placed.insert(record.id)
                progressed = true
                return true
            }
            if !progressed { break }
        }
        return (ordered, notes)
    }

    // MARK: Roots and folder bindings (follow-up round 2, items 1 and 3)

    /// Every Lightroom root of the catalog with the decision that applies to it (the user's, else import offline),
    /// in `id_local` order: what `lightroom_roots` records, and what the intent's seal covers.
    public static func effectiveRootPlans(_ roots: [LightroomRootRecord], options: LightroomImportOptions) -> [LightroomRootPlan] {
        let decisions = options.decisions
        return roots.map { LightroomRootPlan(lrRootID: $0.id, decision: decisions[$0.id] ?? .importOffline) }.sorted { $0.lrRootID < $1.lrRootID }
    }

    /// The folder bindings of a Start: for each root to read originals from, the folder the user chose. When an
    /// earlier import of the same Lightroom catalog bound that root to the same folder (`sameFolder`), its binding is
    /// reused (``LightroomRootBinding/reused``; no second `source_roots` row); otherwise a new one is made (`make`).
    public static func bindings(
        plans: [LightroomRootPlan], folders: [Int64: URL], earlier: [LightroomRootBinding], sameFolder: (LightroomRootBinding, URL) -> Bool,
        make: (Int64, URL) throws -> LightroomRootBinding
    ) throws -> [LightroomRootBinding] {
        let earlierByRoot = Dictionary(earlier.map { ($0.lrRootID, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [LightroomRootBinding] = []
        for plan in plans where plan.decision == .useFolder {
            guard let folder = folders[plan.lrRootID] else {
                throw PhotoError(.invalidInput, safeDiagnostic: "a Lightroom folder to use has not been found or located")
            }
            if let found = earlierByRoot[plan.lrRootID], sameFolder(found, folder) {
                result.append(LightroomRootBinding(
                    lrRootID: plan.lrRootID, sourceRootID: found.sourceRootID, bookmark: found.bookmark, volumeUUID: found.volumeUUID,
                    displayName: found.displayName, reused: true
                ))
            } else {
                result.append(try make(plan.lrRootID, folder))
            }
        }
        return result
    }

    /// Two folder URLs name the same folder (standardized, symbolic links resolved, a trailing "/" ignored).
    public static func sameFolder(_ a: URL, _ b: URL) -> Bool {
        func key(_ url: URL) -> String {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
            return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        return key(a) == key(b)
    }

    // MARK: One photo

    /// Lightroom's values on the variant's first revision, with the notes of what did not map.
    public static func metadata(
        of record: LightroomPhotoImportRecord, labels: [String: ColorLabel], report: inout LightroomPhotoReport
    ) -> (pick: Pick, rating: Rating, label: ColorLabel) {
        let pick = LightroomFieldMapping.pick(record.pick) ?? {
            report.note("the Lightroom flag value is not −1, 0 or 1; unflagged")
            return .unflagged
        }()
        let rating = LightroomFieldMapping.rating(record.rating) ?? {
            report.note("the Lightroom rating is not 0–5; no stars")
            return .none
        }()
        let (label, unmapped) = LightroomFieldMapping.label(record.colorLabel, mapping: labels)
        if unmapped != nil { report.note("the custom label text has no label slot in the import options; no color label") }
        return (pick, rating, label)
    }

    /// The descriptive fields: the IPTC caption and copyright win over the packet's; text that
    /// does not fit the descriptive bounds is not imported (noted, never cut).
    public static func fields(
        of record: LightroomPhotoImportRecord, packet: LightroomMetadataPacketFields, report: inout LightroomPhotoReport
    ) -> [DescriptiveField: String] {
        var fields = packet.fields
        for (field, value) in [(DescriptiveField.caption, record.caption), (.copyright, record.copyright)] {
            guard let value, !value.isEmpty else { continue }
            if let normalized = try? DescriptiveText.normalized(value, for: field), !normalized.isEmpty {
                fields[field] = normalized
            } else {
                report.note("the Lightroom \(field.rawValue) is longer than \(DescriptiveText.maximumScalars) characters or holds control characters; not imported")
            }
        }
        if packet.unreadable { report.note("the Lightroom metadata packet could not be read; it is kept as it was") }
        if record.hasGPS || packet.hasGPS { report.note("GPS coordinates: kept with the imported Lightroom metadata, not applied as fields") }
        if packet.otherProperties > 0 { report.note("other IPTC/XMP metadata: kept with the imported Lightroom metadata, not applied as fields") }
        return fields
    }

    public static func memberships(of record: LightroomPhotoImportRecord, ranks: [Int64: Int64]) -> [LightroomMembershipCommit] {
        var seen = Set<Int64>()
        var result: [LightroomMembershipCommit] = []
        for membership in record.memberships where seen.insert(membership.collectionID).inserted {
            result.append(LightroomMembershipCommit(lrCollectionID: membership.collectionID, position: ranks[membership.collectionID] ?? 0))
        }
        return result
    }

    /// Lightroom's history step names and dates, read-only (ADR-050.5). Unreadable steps keep
    /// their name and date with no settings hash.
    public static func history(of record: LightroomPhotoImportRecord, report: inout LightroomPhotoReport) -> [LightroomHistoryRow] {
        let unreadable = record.history.filter { $0.settingsSHA256 == nil }.count
        if unreadable > 0 { report.note("\(unreadable) Lightroom history steps could not be read; their names and dates are kept") }
        return record.history.enumerated().map { index, step in
            let name = (step.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // Bounded in scalars, as the column's CHECK counts (follow-up round 2, item 2).
            let stored = LightroomStoredText.prefix(name, maximumScalars: 1024)
            return LightroomHistoryRow(
                position: index, name: stored.isEmpty ? "Untitled step" : stored,
                stepDate: step.dateCreated.map { String(format: "%.3f", $0) }, settingsSHA256: step.settingsSHA256
            )
        }
    }

    /// S23c (*Keep full Lightroom history*): the settings text of every readable step, by its
    /// position, as the reader framed it. An unreadable step keeps only its name and date.
    public static func historySettings(of record: LightroomPhotoImportRecord) -> [LightroomHistorySettingsCommit] {
        record.history.enumerated().compactMap { index, step in
            guard let framed = step.framedSettings, let digest = step.settingsSHA256, let length = step.decodedLength, length > 0 else { return nil }
            return LightroomHistorySettingsCommit(position: index, framed: Data(framed), decodedSHA256: digest, decodedLength: length)
        }
    }

    /// Asset metadata JSON of an **offline** original: what Lightroom recorded (dimensions, type
    /// from `fileFormat`, file name), version 1, no private keys (V25).
    public static func offlineMetadataJSON(width: Int, height: Int, typeIdentifier: String, fileName: String) throws -> Data {
        struct Payload: Encodable {
            let v: Int
            let width: Int
            let height: Int
            let dimensionsSource: String
            let typeIdentifier: String
            let originalFileName: String
        }
        return try CanonicalJSON.encode(Payload(
            v: AssetMetadataEncoding.version, width: width, height: height, dimensionsSource: "lightroomCatalog", typeIdentifier: typeIdentifier,
            originalFileName: String(fileName.prefix(255))
        ))
    }

    /// The baseline recipe: the provider default (no decoder pin while offline; the first real
    /// edit after relink pins, S05) plus the adapter's delta, upgraded to the current graph only
    /// when the delta needs it.
    ///
    /// Batch B1-I (decided work A): the same steps a sidecar's baseline takes
    /// (``ImportCoordinator/baselineRecipe(assetID:kind:delta:)``): grain takes the destination
    /// variant's own seed (without a seed grain cannot exist and would be dropped while the report
    /// says it was applied), and a crop goes through the geometry plan: with the photo's declared
    /// size in its displayed orientation, a Constrain crop is refitted to the imported Transform and
    /// lens distortion (``PresetRecipeDelta/applied(to:geometrySource:)``).
    /// The Camera Raw name of Luminance noise reduction, as the adapter's report lists it (FT-135).
    public static let luminanceFieldName = LightroomPhotoReport.luminanceFieldName

    /// The lens-profile part of a Lightroom photo's imported state (orchestrator decision 1). Fixed
    /// report words: a note per outcome, and the `deferred` entry of a photo whose match waits for
    /// its original (with ``luminanceFieldName`` the record a later relink reads; decision 2).
    public enum LensProfile {
        public static let assigned = "lens profile requested by Lightroom: this photo's own matched profile was assigned (Lightroom's switch and amounts kept)"
        public static let noneAvailable = "lens profile requested by Lightroom, none available (the switch and amounts are stored)"
        public static let decoderCorrects = "lens profile requested by Lightroom: this file's decoder already corrects its lens; no profile assigned"
        /// ADR-115 area review GJ M-4: an online RAW whose decoder's own lens state could not be read. Not deferred: the
        /// original is online, so relinking will never decide it (no profile is assigned, never a double correction).
        public static let decoderLensUnknown = "lens profile requested by Lightroom: this file's decoder lens state could not be read; none assigned (switch and amounts stored)"
        public static let renderedFile = "lens profile requested by Lightroom: a rendered file is not corrected by a profile; none assigned"
        public static let whenOnline = "lens profile requested by Lightroom: decided when the original is online (the switch and amounts are stored)"
        public static let copyAssigned = "lens profile requested by Lightroom: its master's matched profile was assigned (this copy's switch and amounts kept)"
        public static let virtualCopy = "lens profile requested by Lightroom: none assigned, its master had the switch off at import (the switch and amounts are stored)"
        /// Follow-up round 2 (item 3): the copy's master's imported state could not be read. (Every phrase here fits a report
        /// entry's 128 scalars; `virtualCopy` was 149 and was stored cut.)
        public static let masterUnreadable = "lens profile requested by Lightroom: none assigned, its master's imported state could not be read (switch and amounts stored)"
        /// The `deferred` entry. Never a profile's name.
        public static let deferredEntry = LightroomPhotoReport.lensProfileWaitingEntry
        public static let luminanceWhenOnline = "Luminance noise reduction: decided when the original is online (kept, not applied)"
        /// ADR-115 area review G-J SF-1 (ADR-101): the built-in lens correction of an offline RAW (or a copy of one).
        public static let builtInWhenOnline =
            "built-in lens correction: decided when the original is online (until then the RAW decoder's default renders)"
    }

    /// ADR-115 area review G-J SF-1 (ADR-101 items 1 and 5): whether a photo's built-in lens correction waits for its
    /// original. A RAW whose import recorded no decision because its file could not be read (an offline original), or
    /// a virtual copy whose master waits for the same reason; never a rendered file, never a photo with a decision.
    public static func builtInLensWaits(
        kind: SourceMediaKind, builtIn: BuiltInLensCorrection?, offline: Bool, isCopy: Bool, masterReport: LightroomPhotoReport?
    ) -> Bool {
        guard kind == .raw, builtIn == nil else { return false }
        if isCopy { return masterReport?.deferred.contains(LightroomPhotoReport.builtInLensWaitingEntry) ?? false }
        return offline
    }

    /// ADR-115 area review G-J SF-3: the decoder a virtual copy's master is pinned to (its baseline applied Luminance
    /// noise reduction for that decoder, orchestrator decision 10), or nil when the master is unpinned, rendered or
    /// unreadable.
    public static func masterDecoderPin(_ masterRecipe: DevelopRecipe?) -> DecoderPin? {
        guard let config = masterRecipe?.providerConfig, config.isPinned, !config.isRendered,
              let providerID = config.providerID, let decoderVersion = config.decoderVersion
        else { return nil }
        return DecoderPin(providerID: providerID, decoderVersion: decoderVersion)
    }

    /// ADR-144 F1 (D4-2): the decoder a Lightroom-imported photo's revisions are pinned to, decided as a first edit's: only
    /// for a camera RAW that brings settings (its own or a snapshot's). A virtual copy renders from its master's decode:
    /// the master's pin when its baseline is pinned (ADR-115 G-J SF-3), else what the resolver decides for the master's
    /// catalogued original (`masterDecision`; a Smart Preview proxy or an unresolved original gives none). Any other photo:
    /// its own online original's inspection (`filePin`; nil for an offline original). Nil: unresolved (or nothing to pin).
    ///
    /// ADR-147 item 1 (orchestrator ruling 2026-11-24): a photo placed on an asset already in the catalog
    /// (`onCataloguedAsset`) is resolved through that asset's catalogued original first (`masterDecision`, as a virtual
    /// copy is), then through the file this import read; unresolved only when neither gives a pin.
    public static func importDecoderPin(
        kind: SourceMediaKind, bringsSettings: Bool, isCopy: Bool, masterRecipe: DevelopRecipe?, onCataloguedAsset: Bool = false,
        masterDecision: @Sendable () async -> DecoderPinDecision?, filePin: @Sendable () async -> DecoderPin?
    ) async -> DecoderPin? {
        guard kind == .raw, bringsSettings else { return nil }
        if isCopy {
            if let masterPin = masterDecoderPin(masterRecipe) { return masterPin }
            if case .pin(let resolved)? = await masterDecision() { return resolved }
            return nil
        }
        if onCataloguedAsset, case .pin(let resolved)? = await masterDecision() { return resolved }
        return await filePin()
    }

    /// A virtual copy shares its master's file, so it reuses the master's match and reads no file
    /// (orchestrator decision, 2026-10-12): the master's matched profile with the copy's own switch and
    /// amounts; a master without a match gives the copy the master's line; a master whose match waits
    /// for its original defers the copy the same way. A master whose own switch was off was never
    /// matched: the copy then says so.
    public static func copyLensPart(masterRecipe: DevelopRecipe?, masterReport: LightroomPhotoReport?) -> (assignment: LensAssignment?, note: String, deferred: Bool) {
        if let lens = masterRecipe?.lensProfile, let profile = lens.profile {
            return (LensAssignment(profile: profile, resolved: lens.resolved, selection: lens.selection, shot: lens.shot), LensProfile.copyAssigned, false)
        }
        guard let masterReport else { return (nil, LensProfile.virtualCopy, false) }
        if masterReport.deferred.contains(LensProfile.deferredEntry) { return (nil, LensProfile.whenOnline, true) }
        for line in [LensProfile.noneAvailable, LensProfile.decoderCorrects, LensProfile.decoderLensUnknown, LensProfile.renderedFile]
            where masterReport.notes.contains(line) {
            return (nil, line, false)
        }
        return (nil, LensProfile.virtualCopy, false)
    }

    /// Follow-up round 2 (item 3): a virtual copy shares its master's file, so it renders as its master does: RAW or
    /// rendered comes from the master's imported recipe (its provider configuration), never from the copy's own
    /// Lightroom `fileFormat`. When the master's state cannot be read (no row, a recipe that does not decode), the
    /// copy falls back to Lightroom's file format and its report says so with ``copyKindFromFileFormat``.
    public static func copyKind(masterRecipe: DevelopRecipe?, fileFormat: String?) -> (kind: SourceMediaKind, note: String?) {
        if let config = masterRecipe?.providerConfig { return (config.isRendered ? .rendered : .raw, nil) }
        return (LightroomFieldMapping.fileType(fileFormat)?.kind ?? .raw, copyKindFromFileFormat)
    }

    public static let copyKindFromFileFormat =
        "its master's imported state could not be read; RAW or rendered was decided from Lightroom's file format"

    /// Follow-up round 2 (item 2): what an imported snapshot's own settings leave unapplied, as the photo's report says it
    /// for the photo's settings. Fixed phrases (no snapshot name, no count), so many snapshots of one photo add each line
    /// once and the report's bounds hold. Each fits one report entry.
    public enum SnapshotReport {
        public static let localAdjustments = "Lightroom snapshots: local adjustments are kept with their Lightroom settings, not applied yet"
        public static let spots = "Lightroom snapshots: spot removals are kept with their Lightroom settings, not applied yet"
        public static let luminanceDecoderUnknown =
            "Lightroom snapshots: Luminance noise reduction is not applied (this photo's decoder could not be determined at import)"
        public static let luminanceWhenOnline =
            "Lightroom snapshots: Luminance noise reduction is decided when the original is online (kept, not applied)"
        public static let otherDeferred = "Lightroom snapshots: some settings are not applied yet (deferred); kept with their Lightroom settings"
    }

    /// The photo-report lines of one imported snapshot's adaptation report (item 2): its masks, its spot removals, its
    /// Luminance noise reduction left unwritten (the decoder not known: when the original is online for an offline photo,
    /// as ``LensProfile/luminanceWhenOnline`` says for the photo's own), and any other deferred field.
    public static func snapshotLines(_ snapshot: LightroomPhotoReport, photoOffline: Bool) -> [String] {
        var lines: [String] = []
        if snapshot.masksPendingTotal > 0 { lines.append(SnapshotReport.localAdjustments) }
        if snapshot.deferred.contains(where: { $0.hasPrefix("RetouchAreas") }) { lines.append(SnapshotReport.spots) }
        if snapshot.deferred.contains(where: { $0.hasPrefix(luminanceFieldName) }) {
            lines.append(photoOffline ? SnapshotReport.luminanceWhenOnline : SnapshotReport.luminanceDecoderUnknown)
        }
        if snapshot.deferred.contains(where: { !$0.hasPrefix(luminanceFieldName) && !$0.hasPrefix("RetouchAreas") }) {
            lines.append(SnapshotReport.otherDeferred)
        }
        return lines
    }

    /// The lens facts matching uses, from the file's own metadata (as `DevelopSourceRecord.lensShot`).
    public static func lensShot(_ metadata: SourceImageMetadata) -> LensShotIdentity {
        LensShotIdentity(
            cameraMake: metadata.make, cameraModel: metadata.model, lensModel: metadata.lensModel, focalLength: metadata.focalLength,
            fNumber: metadata.fNumber, imageWidth: metadata.width, imageHeight: metadata.height
        )
    }

    /// `pin`: the photo's own decoder (ADR-144 F1, D4-2). A recipe that holds settings is an edit revision and is pinned to
    /// it, as a first edit pins; a rendered file never is. `keepPin`: also pin a settings-free recipe (a snapshot whose
    /// baseline is pinned keeps its parent's pin, as every child revision does, V146).
    public static func recipe(
        assetID: AssetID, kind: SourceMediaKind, delta: PresetRecipeDelta, variantID: VariantID? = nil, source: GeometrySourceSize? = nil,
        pin: DecoderPin? = nil, lens: LensAssignment? = nil, builtInLensCorrection: BuiltInLensCorrection? = nil, keepPin: Bool = false
    ) throws(PhotoError) -> DevelopRecipe {
        // ADR-101: a Lightroom-imported edit records the current policy's built-in lens correction.
        let base = DevelopRecipe(
            baseline: BaselineRecipe(
                sourceAssetID: assetID, providerConfig: RecipeProviderConfig.baseline(for: kind, builtInLensCorrection: builtInLensCorrection)
            ),
            exposure: .zero
        )
        var recipe = base
        if !delta.isEmpty {
            // ADR-103: imported grain is a new operation, grain v4 with the fixed seed (Lightroom's rule).
            let seeded = variantID.map { delta.seeded(GrainSeed.newOperation(for: $0)) } ?? delta
            let values = base.values
            let after = seeded.applied(to: values, geometrySource: source)
            if after != values { recipe = base.with(values: after) }
        }
        // Orchestrator decision 1 (the rule of a sidecar, B1-H decision 2): Lightroom's switch is on and names no
        // profile of ours, so the photo's own matched profile is part of the imported state; Lightroom's switch
        // and amounts are kept (`enable: nil`). Never an Adobe profile, never its name.
        if let lens, recipe.lensProfile.enabled, recipe.lensProfile.profile == nil {
            recipe = recipe.with(lensProfile: recipe.lensProfile.with(lens, enable: nil))
        }
        // ADR-144 F1 (D4-2; supersedes "every other one stays unpinned"): imported settings are an edit revision, pinned to
        // the photo's own decoder exactly as a first edit pins (`DurableEditController.edited`: only a change pins).
        // Orchestrator decision 10's Luminance baseline is one such case (it needs the pin to be applied at all).
        if let pin, recipe.values != base.values || keepPin {
            recipe = recipe.pinning(providerID: pin.providerID, decoderVersion: pin.decoderVersion)
        }
        if !recipe.disallowedOperationKinds.isEmpty { recipe = recipe.upgradedToCurrentGraph() }
        guard recipe.disallowedOperationKinds.isEmpty else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an imported Lightroom setting has no operation this build can render")
        }
        return recipe
    }

    /// The declared size in the displayed orientation (EXIF 5…8 swap the sides), as a Develop head
    /// carries it (batch B1-H): what a crop refit needs. E-LRP batch 2 (crs-map/7): it also names the
    /// orientation the photo is placed with, which shows Lightroom's unrotated sensor frame as S, so the
    /// catalog's crop and Transform numbers are taken from that frame (H5, PerspectiveXMPMapping.displayed).
    public static func geometrySource(width: Int, height: Int, orientation: Int) -> GeometrySourceSize? {
        guard width > 0, height > 0 else { return nil }
        let swapped = (5...8).contains(orientation)
        return GeometrySourceSize(width: swapped ? height : width, height: swapped ? width : height,
                                  sensorOrientation: ExifOrientation(normalizing: orientation))
    }

    /// ADR-129 item 6 (S23 virtual-copy frame): the frame Lightroom's crop and Transform numbers of a photo are applied in,
    /// one rule for every placement. A new asset: its declared size and the orientation it is placed with (Lightroom's
    /// `Adobe_images` orientation, else the file's, else 1: the master path's order). A virtual copy (placed on its
    /// master's asset) or a variant of an asset already in the catalog or planned earlier in the window: the size and
    /// orientation that asset was placed with (`placedOn`, its `assets` row; for a Lightroom master exactly its
    /// placement's values), so a copy's crop is turned exactly as its master's: they share the file, and Lightroom keeps
    /// both crops in its unrotated sensor frame (crs-map/7 H5). Nil when that frame is unknown: Lightroom's numbers are
    /// then taken in S, and the report says so (``placedFrameUnknownNote``).
    public static func geometrySource(for placement: LightroomVariantPlacement, placedOn: LightroomAssetFrame?) -> GeometrySourceSize? {
        switch placement {
        case .newAsset(_, _, let width, let height, let orientation, _, _):
            return geometrySource(width: width, height: height, orientation: orientation)
        case .existingAsset, .virtualCopy:
            return placedOn.flatMap { geometrySource(width: $0.width, height: $0.height, orientation: $0.orientation) }
        }
    }

    /// ADR-129 item 6: the report line of a virtual copy or variant whose asset's placed size and orientation could not be read.
    public static let placedFrameUnknownNote =
        "the size and orientation of the photo this one is placed on could not be read; its Lightroom crop and Transform are taken as Lightroom wrote them"

    /// The bytes of a photo's (or a snapshot's) imported state, through the write-time gate
    /// (``RecipeCodec/encodeForWrite(_:)``: the strict decoder must accept them and reproduce them),
    /// so the catalog's own strict decode of the window can never be the first to refuse them.
    /// With `codec` nil (unit tests) the plain encoding is used.
    public static func baselineBytes(
        assetID: AssetID, variantID: VariantID, kind: SourceMediaKind, delta: PresetRecipeDelta, source: GeometrySourceSize?,
        codec: (any RecipeCodec)?, pin: DecoderPin? = nil, lens: LensAssignment? = nil, builtInLensCorrection: BuiltInLensCorrection? = nil
    ) -> Result<Data, PhotoError> {
        baselineBuild(assetID: assetID, variantID: variantID, kind: kind, delta: delta, source: source, codec: codec, pin: pin, lens: lens,
                      builtInLensCorrection: builtInLensCorrection).map(\.bytes)
    }

    /// ADR-144 F1: an imported state's bytes with what they record about the decoder.
    public struct BaselineBuild: Sendable, Hashable {
        public let bytes: Data
        /// The decoder the recipe is pinned to (nil: unpinned).
        public let pin: DecoderPin?
        /// The recipe holds settings on a camera RAW (an edit revision that needs a pin); with `pin` nil its decoder was
        /// not resolved.
        public let needsPin: Bool
    }

    /// ``baselineBytes(assetID:variantID:kind:delta:source:codec:pin:lens:builtInLensCorrection:)`` with its pin facts.
    public static func baselineBuild(
        assetID: AssetID, variantID: VariantID, kind: SourceMediaKind, delta: PresetRecipeDelta, source: GeometrySourceSize?,
        codec: (any RecipeCodec)?, pin: DecoderPin? = nil, lens: LensAssignment? = nil, builtInLensCorrection: BuiltInLensCorrection? = nil,
        keepPin: Bool = false
    ) -> Result<BaselineBuild, PhotoError> {
        do throws(PhotoError) {
            let recipe = try self.recipe(
                assetID: assetID, kind: kind, delta: delta, variantID: variantID, source: source, pin: pin, lens: lens,
                builtInLensCorrection: builtInLensCorrection, keepPin: keepPin
            )
            let neutral = DevelopRecipe(
                baseline: BaselineRecipe(sourceAssetID: assetID, providerConfig: RecipeProviderConfig.baseline(for: kind)), exposure: .zero
            )
            let needsPin = !recipe.providerConfig.isRendered && recipe.values != neutral.values
            let bytes: Data
            if let codec { bytes = try codec.encodeForWrite(recipe) } else { bytes = try recipe.encoded() }
            return .success(BaselineBuild(bytes: bytes, pin: DecoderPin(recipe.providerConfig), needsPin: needsPin))
        } catch {
            return .failure(error)
        }
    }

    /// The report of a photo whose mapped settings this build could not write as a recipe: never
    /// a half-applied baseline and never a failed window (one photo must not stop an import). The
    /// baseline is neutral, the fields that would have been applied are listed as not applied,
    /// and the Lightroom text is retained as for every photo.
    public static let recipeRefusedNote =
        "the mapped develop settings could not be written by this build; the baseline is neutral and the Lightroom settings are kept"

    public static func refusedByRecipeGate(_ report: LightroomPhotoReport) -> LightroomPhotoReport {
        var blocked = report
        blocked.outcome = .editsBlocked
        blocked.unsupported = LightroomPhotoReport.bounded(report.unsupported + report.applied)
        blocked.applied = []
        blocked.note(recipeRefusedNote)
        return blocked
    }

    /// The report of a photo without develop settings (Lightroom's defaults: our neutral baseline).
    public static let noSettingsReport = LightroomPhotoReport(outcome: .fully, notes: ["no Lightroom develop settings: the neutral baseline is used"])
}
