import Foundation
import PhotoContracts
import PhotoDomain

/// Resolves the decoder a photo's **own inspection** selects (S05 D4-2; S20 brief section 2.1),
/// for a develop batch whose destination still has its import baseline's `providerDefault`:
/// every edit revision pins its decoder, and a pasted or synced photo is no exception.
///
/// The original must be the file import verified (same size and modification time) and
/// decodable by the provider; otherwise the answer is nil and the item is skipped with
/// `decoderUnresolved`, exactly as a single edit of such a photo is refused. Inspections run on
/// the heavy lane as explicit user work (the export class), one at a time, and are remembered
/// per source hash for the session (an APFS-clone catalog inspects each distinct file once).
public actor SourceDecoderPinResolver: DecoderPinResolving {
    public static let cacheLimit = 4_096

    private let sessions: CatalogSessionController
    private let resolver: SourceRootResolver
    private let renderer: any ExportRenderService
    private let fileAccess: any ImportFileAccess
    /// Light stat checks of originals (never the heavy lane).
    private let files = BlockingWorker(label: "app.truongroom.settings.files", jobClass: .fileDevelop)
    private var cache: [SHA256Digest: DecoderPin] = [:]
    /// S17b: the provider's own lens-correction state, recorded by the same inspection.
    private var lensStates: [SHA256Digest: LensCorrectionState] = [:]
    /// Originals whose inspection failed this session: not inspected again (the chunk planner asks
    /// again inside the commit queue, and a failed inspection must not run there a second time).
    private var undecodable: Set<SHA256Digest> = []
    public private(set) var inspections = 0

    public init(sessions: CatalogSessionController, resolver: SourceRootResolver, renderer: any ExportRenderService, fileAccess: any ImportFileAccess) {
        self.sessions = sessions
        self.resolver = resolver
        self.renderer = renderer
        self.fileAccess = fileAccess
    }

    /// S23c (B1-J INDEX item 117, C3): an offline Lightroom original with a kept Smart Preview is
    /// edited on its proxy and pins nothing (Develop's rule); every other photo needs its pin.
    public func pinDecision(for variantID: VariantID) async -> DecoderPinDecision {
        guard let query = await sessions.currentStore?.developQuery, let record = try? await query.developSource(for: variantID) else {
            return .unresolved
        }
        // The record carries `lightroomOffline` only while the original is offline (DevelopQueries).
        if record.lightroomOffline?.hasProxy == true { return .unpinnedLightroomProxy }
        return await decoderPin(for: record).map(DecoderPinDecision.pin) ?? .unresolved
    }

    public func decoderPin(for variantID: VariantID) async -> DecoderPin? {
        guard let query = await sessions.currentStore?.developQuery,
              let record = try? await query.developSource(for: variantID)
        else { return nil }
        return await decoderPin(for: record)
    }

    private func decoderPin(for record: DevelopSourceRecord) async -> DecoderPin? {
        guard let sourceHash = record.sourceHash, record.availability == .available else { return nil }
        if let cached = cache[sourceHash] { return cached }
        if undecodable.contains(sourceHash) { return nil }
        guard let url = try? await resolver.fileURL(rootID: record.rootID, relativePath: record.relativePath) else { return nil }
        let fileAccess = self.fileAccess
        guard let facts = try? await files.run({ try fileAccess.readFacts(of: url, hashContent: false, isCancelled: { false }) }),
              facts.byteLength == record.verifiedSize,
              record.verifiedModificationNanoseconds == nil || facts.modificationNanoseconds == record.verifiedModificationNanoseconds
        else { return nil }
        let handle = RawSourceHandle(
            url: url, sourceHash: sourceHash, orientation: ExifOrientation(normalizing: record.orientation),
            declaredWidth: record.declaredWidth, declaredHeight: record.declaredHeight, cameraModel: record.model
        )
        // A thrown error may be transient (a cancelled or busy heavy lane): asked again next time.
        guard let inspection = try? await renderer.inspectForExport(handle) else { return nil }
        guard inspection.inspection.decodability.isDecodable, let config = inspection.config else {
            if undecodable.count >= Self.cacheLimit { undecodable.removeAll(keepingCapacity: true) }
            undecodable.insert(sourceHash)
            return nil
        }
        inspections += 1
        let pin = DecoderPin(providerID: config.providerID, decoderVersion: config.decoderVersion)
        if cache.count >= Self.cacheLimit {
            cache.removeAll(keepingCapacity: true)
            lensStates.removeAll(keepingCapacity: true)
        }
        cache[sourceHash] = pin
        lensStates[sourceHash] = inspection.inspection.isRenderedSource ? LensCorrectionState(supported: true, enabled: true) : inspection.inspection.lensCorrection
        return pin
    }

    /// S17b: whether the photo's own decoder corrects its lens (a rendered file counts as corrected:
    /// its camera may have done it). Nil when the original cannot be inspected now. Lens defaults
    /// never write a profile correction onto such a photo (never a double correction).
    public func decoderLensCorrection(for variantID: VariantID) async -> LensCorrectionState? {
        guard await decoderPin(for: variantID) != nil, let query = await sessions.currentStore?.developQuery,
              let record = try? await query.developSource(for: variantID), let sourceHash = record.sourceHash
        else { return nil }
        return lensStates[sourceHash]
    }

    /// Another catalog: nothing of the previous one is kept.
    public func reset() {
        lensStates = [:]
        cache = [:]
        undecodable = []
    }
}

// S19d: the preset step at import pins the decoder of a file that is not in the catalog yet. The
// same inspection and cache as a develop batch (keyed by the source hash, so an APFS-clone card
// inspects each distinct file once); nil when it cannot be decoded now.
extension SourceDecoderPinResolver: ImportDecoderPinning {
    public func decoderPin(forFile url: URL, sourceHash: SHA256Digest, metadata: SourceImageMetadata) async -> DecoderPin? {
        if let cached = cache[sourceHash] { return cached }
        if undecodable.contains(sourceHash) { return nil }
        let handle = RawSourceHandle(
            url: url, sourceHash: sourceHash, orientation: ExifOrientation(normalizing: metadata.orientation),
            declaredWidth: metadata.width, declaredHeight: metadata.height, cameraModel: metadata.model
        )
        guard let inspection = try? await renderer.inspectForExport(handle) else { return nil }
        guard inspection.inspection.decodability.isDecodable, let config = inspection.config else {
            if undecodable.count >= Self.cacheLimit { undecodable.removeAll(keepingCapacity: true) }
            undecodable.insert(sourceHash)
            return nil
        }
        inspections += 1
        let pin = DecoderPin(providerID: config.providerID, decoderVersion: config.decoderVersion)
        if cache.count >= Self.cacheLimit {
            cache.removeAll(keepingCapacity: true)
            lensStates.removeAll(keepingCapacity: true)
        }
        cache[sourceHash] = pin
        lensStates[sourceHash] = inspection.inspection.isRenderedSource ? LensCorrectionState(supported: true, enabled: true) : inspection.inspection.lensCorrection
        return pin
    }

    /// Batch B1-I: the lens state of the same inspection (see the protocol).
    public func decoderLensCorrection(forFile url: URL, sourceHash: SHA256Digest, metadata: SourceImageMetadata) async -> LensCorrectionState? {
        guard await decoderPin(forFile: url, sourceHash: sourceHash, metadata: metadata) != nil else { return nil }
        return lensStates[sourceHash]
    }
}
