import Foundation
import PhotoContracts
import PhotoDomain

/// S04b: the in-memory store's decoder-upgrade chunk (the same rules as the real transaction in
/// PhotoCatalog: head and generation CAS, a new revision per changed target with the base's
/// metadata, the batch on the Library undo list). The real store is S04bDecoderUpgradeStoreTests.
extension FakeEditStore: DecoderUpgradeStore {
    func commitDecoderUpgradeChunk(_ chunk: DecoderUpgradeChunk) async throws -> BatchChunkAcknowledgement {
        await passGate()
        return try withLock {
            if let recorded = batchCommands[chunk.commandID] {
                guard recorded.intent == chunk.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                return BatchChunkAcknowledgement(commandID: chunk.commandID, sequence: recorded.ack.sequence, result: recorded.ack.result, replayed: true)
            }
            if let failure = injectedFailure() { throw failure }
            guard chunk.header.kind == BatchKindName.decoderUpgrade else { throw PhotoError(.invalidInput, safeDiagnostic: "kind") }
            for target in chunk.targets {
                guard let variant = variants[target.variantID], variant.head == target.baseRevisionID,
                      variant.generation == target.expectedGeneration.rawValue
                else { throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale") }
            }
            sequence += 1
            var outcomes: [BatchItemOutcome] = []
            var records: [BatchItemRecord] = []
            for target in chunk.targets {
                var variant = variants[target.variantID]!
                let base = revisions[variant.head]!
                guard let bytes = target.recipe, let hash = target.recipeHash else {
                    outcomes.append(BatchItemOutcome(itemIndex: target.itemIndex, variantID: target.variantID, status: .unchanged,
                                                     beforeRevision: base.id, afterRevision: base.id, generation: variant.generation))
                    records.append(BatchItemRecord(itemIndex: target.itemIndex, variantID: target.variantID, status: .unchanged,
                                                   beforeRevision: base.id, afterRevision: base.id, beforeMetadata: base.metadata,
                                                   afterMetadata: base.metadata))
                    continue
                }
                revisions[target.newRevisionID] = Revision(id: target.newRevisionID, parent: base.id, recipe: bytes, hash: hash,
                                                           label: target.eventLabel, sequence: sequence, metadata: base.metadata)
                revisionVariant[target.newRevisionID] = target.variantID
                variant.head = target.newRevisionID
                variant.generation += 1
                variant.redo = []
                variants[target.variantID] = variant
                outcomes.append(BatchItemOutcome(itemIndex: target.itemIndex, variantID: target.variantID, status: .applied,
                                                 beforeRevision: base.id, afterRevision: target.newRevisionID, generation: variant.generation))
                records.append(BatchItemRecord(itemIndex: target.itemIndex, variantID: target.variantID, status: .applied,
                                               beforeRevision: base.id, afterRevision: target.newRevisionID, beforeMetadata: base.metadata,
                                               afterMetadata: base.metadata))
            }
            if chunk.chunkIndex == 0 {
                batches[chunk.header.batchID] = (chunk.header, sequence)
                undoList.append(chunk.header.batchID)
                redoList = []
            }
            batchItemRecords[chunk.header.batchID, default: []] += records
            let ack = BatchChunkAcknowledgement(
                commandID: chunk.commandID, sequence: try CommandSequence(sequence),
                result: BatchChunkResult(batchID: chunk.header.batchID, chunkIndex: chunk.chunkIndex, sequence: sequence, items: outcomes),
                replayed: false
            )
            batchCommands[chunk.commandID] = (chunk.intent, ack)
            return ack
        }
    }

    /// The label of a revision (test reads).
    func label(_ revision: RevisionID) -> String? { withLock { revisions[revision]?.label } }
    func parent(_ revision: RevisionID) -> RevisionID? { withLock { revisions[revision]?.parent } }
}

/// A Develop render service with the S04b pin rule over a file that offers `offered` with
/// `defaultVersion` (the engine's rule; the real one is tested in PhotoImagingTests): it records
/// the pin of every handle it is asked to inspect and the decoder of every materialization.
final class PinningRenderService: DevelopRenderService, @unchecked Sendable {
    struct Calls {
        var inspectedPins: [String?] = []
        var materializedDecoders: [String] = []
    }

    let calls = Protected(Calls())
    let offered: [String]
    let defaultVersion: String

    init(offered: [String], defaultVersion: String) {
        self.offered = offered
        self.defaultVersion = defaultVersion
    }

    static let hash = FakeDigester.digest(Data("s04b-source".utf8))

    func raw(readBack: String) -> RawInspection {
        RawInspection(
            providerID: "apple.cirawfilter", supportedDecoderVersions: offered, defaultDecoderVersion: defaultVersion, nativeWidth: 6960,
            nativeHeight: 4640, providerOrientation: 1, cameraModelListed: true, controls: [],
            lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable, readBackDecoderVersion: readBack
        )
    }

    func resolved(_ source: RawSourceHandle) -> SourceInspection {
        let base = raw(readBack: defaultVersion)
        switch DecoderSelection.resolve(pinnedProviderID: source.decoderPin?.providerID, pinnedVersion: source.decoderPin?.decoderVersion,
                                        inspection: base) {
        case .providerDefault:
            let config = DecodeConfig(sourceHash: Self.hash, inspection: base, decoderSelection: "providerDefault", osRawIdentity: "26A434",
                                      orientation: 1)
            return SourceInspection(inspection: base, config: config, configHash: FakeDigester.digest(Data("cfg-\(defaultVersion)".utf8)),
                                    declaredSizeMismatch: false, orientationMismatch: false)
        case .pinned(let version):
            let pinned = raw(readBack: version)
            let config = DecodeConfig(sourceHash: Self.hash, inspection: pinned, decoderSelection: "pinned", osRawIdentity: "26A434",
                                      orientation: 1)
            return SourceInspection(inspection: pinned, config: config, configHash: FakeDigester.digest(Data("cfg-\(version)".utf8)),
                                    declaredSizeMismatch: false, orientationMismatch: false)
        case .unavailable(let version):
            return SourceInspection(inspection: base, config: nil, configHash: nil, declaredSizeMismatch: false, orientationMismatch: false,
                                    unavailableDecoder: version)
        }
    }

    func inspect(_ source: RawSourceHandle, decoderSelection: String, priority: DecodePriority) async throws -> SourceInspection {
        calls.withLock { $0.inspectedPins.append(source.decoderPin?.decoderVersion) }
        return resolved(source)
    }

    func cachedInspection(for source: RawSourceHandle) -> SourceInspection? { nil }

    func materializeFit(_ source: RawSourceHandle, inspection: SourceInspection, priority: DecodePriority) async throws -> BufferDescriptor {
        guard let config = inspection.config, let hash = inspection.configHash else {
            throw PhotoError(.unsupportedFormat, safeDiagnostic: "no configuration")
        }
        calls.withLock { $0.materializedDecoders.append(config.decoderVersion) }
        return BufferDescriptor(width: 2560, height: 1706, bytesPerRow: 2560 * 8, sourceConfigHash: hash, resolutionScale: 2.71875,
                                storageOwner: "fake")
    }

    func hasFitSurface(for source: RawSourceHandle) -> Bool { false }
    func materializeFull(_ source: RawSourceHandle, inspection: SourceInspection, visible: PixelRect) async throws -> FullResolutionStatus {
        throw PhotoError(.unsupportedOperation, safeDiagnostic: "fake")
    }
    func fullResolutionStatus() -> FullResolutionStatus? { nil }
    func releaseFullResolution() {}
    func render(_ request: RenderRequest) async throws -> PresentationFrame { throw PhotoError(.cancelled, safeDiagnostic: "fake") }
    func renderEmbeddedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? { nil }
    func renderCachedPreview(_ request: PlaceholderRequest) async throws -> PresentationFrame? { nil }
    func storeRenderedPreviews(source: RawSourceHandle, inspection: SourceInspection, headRecipeHash: SHA256Digest, values: DevelopValues,
                               catalogID: CatalogID?) {}
    func pinSurfaces(for sourceHashes: Set<SHA256Digest>) {}
    func handleMemoryPressure(_ level: MemoryPressureLevel) {}
    func sample(_ frame: PresentationFrame, request: RenderRequest, points: [NormalizedPoint]) async -> FrameSamples? { nil }
    func statistics() -> RenderStatistics { RenderStatistics() }
    func resetSession() {}
}
