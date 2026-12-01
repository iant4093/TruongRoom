import Foundation
import os
import PhotoContracts
import PhotoDomain

/// S19d fakes: the import-options reads of ``MemoryImportStore`` (its state lives in
/// ImportFakes.swift), a template codec for the rename (PhotoApplicationTests cannot import
/// PhotoCatalog's strict parser), a decoder pin and a preset resolver. They implement the same
/// contracts; the real stack is covered by PhotoCatalogTests and ImportOptionsRealUseTests.
extension MemoryImportStore: ImportOptionsStore {
    func pendingItems(job: JobID, afterPosition position: ImportItemPosition?, limit: Int) async throws -> [PendingImportItem] {
        state.withLock { s in
            (s.jobs[job]?.items ?? []).filter { item in
                item.state == .pending && (position.map { ImportItemPosition(phase: item.phase, ordinal: item.ordinal) > $0 } ?? true)
            }
                .sorted { ($0.phase, $0.ordinal) < ($1.phase, $1.ordinal) }.prefix(min(limit, 32)).map {
                    PendingImportItem(
                        ordinal: $0.ordinal, relativePath: $0.relativePath, discoveredSize: $0.size, discoveredModificationNanoseconds: $0.mtime,
                        fileClass: $0.fileClass, commandID: $0.commandID, attempt: $0.attempt, destinationRootID: $0.destinationRoot,
                        destinationRelativePath: $0.destinationPath, phase: $0.phase, pairKey: $0.pairKey
                    )
                }
        }
    }

    func pairMembers(job: JobID, pairKey: String) async throws -> [ImportPairing.Member] {
        state.withLock { s in
            (s.jobs[job]?.items ?? []).filter { $0.pairKey == pairKey }.map {
                ImportPairing.Member(ordinal: $0.ordinal, fileClass: $0.fileClass, state: $0.state, assetID: $0.assetID, matchedAssetID: $0.matched,
                                     destinationRelativePath: $0.destinationPath)
            }
        }
    }

    func cataloguedRawSibling(rootID: SourceRootID, candidates: [String]) async throws -> AssetID? {
        state.withLock { s in s.assets.first { $0.value.rootID == rootID && candidates.contains($0.value.relativePath) }?.key }
    }

    /// Batch B1-H: every catalogued RAW of the stem, with the removal the test marked.
    func cataloguedRawSiblings(rootID: SourceRootID, candidates: [String]) async throws -> [CataloguedRawSibling] {
        state.withLock { s in
            s.assets.filter { $0.value.rootID == rootID && candidates.contains($0.value.relativePath) }
                .sorted { $0.value.relativePath < $1.value.relativePath }
                .map { CataloguedRawSibling(assetID: $0.key, removed: s.removedAssets.contains($0.key)) }
        }
    }

    func pairingFacts(of assets: [AssetID]) async throws -> [AssetID: ImportPairing.Facts] {
        state.withLock { s in
            Dictionary(uniqueKeysWithValues: assets.compactMap { asset in
                s.assets[asset].map { (asset, ImportPairing.Facts(model: "Canon EOS R7", captureTime: $0.captureTime)) }
            })
        }
    }

    /// Review B1 major 3: stores the availability a committed `folder.syncMark` wrote for this file's
    /// location (the Library store of these tests records the op; this fake holds the locations).
    func setAvailability(relativePath: String, _ availability: LocationAvailability) {
        state.withLock { s in
            if let asset = s.assets.first(where: { $0.value.relativePath == relativePath })?.key { s.availability[asset] = availability }
        }
    }

    /// The master variant of this file's photo.
    func variant(relativePath: String) -> VariantID? {
        state.withLock { s in s.assets.first { $0.value.relativePath == relativePath }?.value.variantID }
    }

    /// Batch B1-H: marks the photo of this file as removed from the catalog.
    func markRemoved(relativePath: String) {
        state.withLock { s in
            if let asset = s.assets.first(where: { $0.value.relativePath == relativePath })?.key { s.removedAssets.insert(asset) }
        }
    }

    func renamedCount(job: JobID) async throws -> Int {
        state.withLock { s in
            let items = s.jobs[job]?.items ?? []
            return items.filter { item in
                guard item.destinationPath != nil, item.fileClass == .raw || item.fileClass == .rendered,
                      item.detail != ImportOutcomeDetail.attachedSidecar, item.detail != ImportOutcomeDetail.copiedAlongside
                else { return false }
                guard item.phase == 1, let key = item.pairKey else { return true }
                return items.filter { $0.pairKey == key && $0.fileClass == .raw }.count != 1
            }.count
        }
    }

    func secondCopyRoot(id: OutputRootID) async throws -> OutputRootRecord? { state.withLock { $0.outputRoots[id] } }

    func chosenOutputRoots() async throws -> [OutputRootRecord] {
        state.withLock { s in s.outputRoots.values.sorted { $0.displayName < $1.displayName } }
    }

    func reserveSecondCopy(job: JobID, generation: Int64, ordinal: Int64, outputRootID: OutputRootID, relativePath: String) async throws -> Bool {
        let key = ImportPaths.destinationKey(relativePath)
        return state.withLock { s in
            for (otherJob, rows) in s.secondCopies {
                for (otherOrdinal, row) in rows where row.outputRootID == outputRootID && ImportPaths.destinationKey(row.relativePath) == key {
                    return otherJob == job && otherOrdinal == ordinal
                }
            }
            s.secondCopies[job, default: [:]][ordinal] = SecondCopyReservation(outputRootID: outputRootID, relativePath: relativePath, state: .pending)
            return true
        }
    }

    func secondCopyReservation(job: JobID, ordinal: Int64) async throws -> SecondCopyReservation? {
        state.withLock { $0.secondCopies[job]?[ordinal] }
    }

    func assetForSidecarLocation(key: SHA256Digest) async throws -> AssetID? {
        state.withLock { s in s.sidecars.first { $0.facts.locationKey == key }?.assetID }
    }

    func copiedAlongsideEarlier(sourceLocation key: SHA256Digest, sourceHash: SHA256Digest?) async throws -> Bool {
        state.withLock { s in
            s.jobs.values.flatMap(\.items).contains {
                $0.detail == ImportOutcomeDetail.copiedAlongside && $0.sourceLocationKey == key && (sourceHash == nil || $0.sourceHash == sourceHash)
            }
        }
    }

    func cataloguedKeys(rootID: SourceRootID, among relativePaths: [String]) async throws -> Set<String> {
        state.withLock { s in
            let known = Set(s.assets.values.filter { $0.rootID == rootID }.map { FolderSyncDiff.key($0.relativePath) })
                .union(s.sidecars.filter { $0.rootID == rootID }.map { FolderSyncDiff.key($0.relativePath) })
            return Set(relativePaths.map(FolderSyncDiff.key)).intersection(known)
        }
    }

    func syncCatalogEntries(rootID: SourceRootID, folder: String, after: String?, limit: Int) async throws -> [FolderSyncDiff.CatalogEntry] {
        state.withLock { s in
            let prefix = folder.isEmpty ? "" : folder + "/"
            let locations = s.assets.filter { $0.value.rootID == rootID && $0.value.relativePath.hasPrefix(prefix) }.map { asset in
                FolderSyncDiff.CatalogEntry(
                    reference: .location(AssetLocationID()), assetID: asset.key, variantID: asset.value.variantID, relativePath: asset.value.relativePath,
                    verifiedSize: asset.value.byteLength, verifiedModificationNanoseconds: 1, availability: s.availability[asset.key] ?? .available
                )
            }
            return Array(locations.filter { after == nil || $0.relativePath > after! }.sorted { $0.relativePath < $1.relativePath }.prefix(limit))
        }
    }

    // Test inspection
    var sidecarRows: [SidecarAttachment] { state.withLock { $0.sidecars } }
    var registrationRows: [ImportRegistration] { state.withLock { $0.registrations } }
    func secondCopyRows(_ job: JobID) -> [Int64: SecondCopyReservation] { state.withLock { $0.secondCopies[job] ?? [:] } }
}

/// Maps the template texts the tests use to typed templates (version 1 tokens only).
struct FakeTemplateCodec: ExportPresetCodec {
    func decode(_ bytes: Data) throws(PhotoError) -> ExportPreset {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "not used")
    }

    func encode(_ preset: ExportPreset) throws(PhotoError) -> Data {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "not used")
    }

    func template(_ text: String, version: Int) throws(PhotoError) -> FilenameTemplate {
        let segments: [FilenameTemplate.Segment]
        switch text {
        case "{date:YYYYMMDD}-{originalNumber}": segments = [.token(.date(.yearMonthDay)), .literal("-"), .token(.originalNumber)]
        case "{custom}-{seq:4}": segments = [.token(.custom), .literal("-"), .token(.sequence(digits: 4, start: nil))]
        case "{custom}": segments = [.token(.custom)]
        default: throw PhotoError(.invalidInput, safeDiagnostic: "fake: unknown template")
        }
        return try FilenameTemplate(version: version, segments: segments)
    }
}

/// A decoder pin for every RAW whose name does not contain "nopin".
struct FakeImportPins: ImportDecoderPinning {
    func decoderPin(forFile url: URL, sourceHash: SHA256Digest, metadata: SourceImageMetadata) async -> DecoderPin? {
        url.lastPathComponent.contains("nopin") ? nil : DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "test-1")
    }
}

/// Answers the frozen application while `available` (a resumed job re-derives it).
final class FakeImportPresets: ImportPresetResolving, @unchecked Sendable {
    let lock = OSAllocatedUnfairLock<PresetApplication?>(initialState: nil)

    func set(_ application: PresetApplication?) { lock.withLock { $0 = application } }

    func application(presetID: PresetID, versionID: PresetVersionID) async -> PresetApplication? {
        lock.withLock { $0 }.flatMap { $0.presetID == presetID && $0.versionID == versionID ? $0 : nil }
    }
}
