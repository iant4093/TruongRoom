import Foundation
import PhotoContracts
import PhotoDomain

/// S22b: the sidecar step of a RAW's import item (S22 brief section 9; WF-21; ADR-049.3, ADR-073).
///
/// It runs inside the RAW's own item step, after the duplicate and already-imported checks (so a
/// re-run never re-reads the sidecar of an original already in the catalog, ADR-037.2) and after
/// the Copy transfer, and before the registration is built:
///
/// 1. **Pairing** from the job's discovered files (S19d's pair key): `<dir>/<stem>.xmp` in the same
///    folder, the extension case-insensitive, the stem NFC-equal and case-insensitive only on a
///    case-insensitive volume (``SidecarPairing``). Two RAWs with the stem, or two sidecar
///    spellings, are reported and never guessed; `<stem>.<ext>.xmp` is reported as another
///    application's sidecar. Only RAW items read sidecars: a RAW+JPEG pair's sidecar is the RAW's.
/// 2. **Read once**, from the source (also for Copy), through one read-only open on the import
///    worker (``SidecarFileReading``): at most 8 MiB, its SHA-256 recorded; a file that changed
///    while it was read is reported. Nothing is ever written to a sidecar (R2). For Copy the
///    copied companion's verified hash is later compared with the hash read (the report's
///    `copiedSidecarDiffers`).
/// 3. **Adapt** on the worker (``SidecarInterchangeAdapting``): classification in sidecar context,
///    the state-document evaluation, the metadata decision and the retained bytes.
/// 4. **Baseline**: when the outcome applies develop settings, the registration's recipe is the
///    neutral baseline with the sidecar's values, through the write-time gate. It is the variant's
///    import-baseline revision (no earlier neutral revision; history label "Imported settings from
///    sidecar"), so S20a's Reset returns to it and Reset to Defaults returns to neutral.
///    **ADR-144 F1 (D4-2):** such a baseline is an edit revision, so a camera RAW's baseline is pinned
///    to the decoder its own inspection resolves now — the same resolver, value and provenance as a
///    first in-app edit — and a later OS default change never re-renders it silently. A rendered
///    file has no decoder to pin; a baseline whose values equal the neutral recipe is no edit and is
///    not pinned. When the decoder cannot be resolved at import the baseline stays unpinned (the
///    first edit pins) and the registration's intent says so (`baselinePinUnresolved`).
///
/// **Failure isolation:** every sidecar problem (unreadable, over a limit, a DTD, an encoding the
/// gate refuses) leaves the photo importing with the neutral baseline and the typed error in the
/// report; only a catalog read failure fails the item (it is retried like any other).
///
/// **ADR-073 (stated rule):** the sidecar baseline is written first, here. Lens defaults are a
/// separate Library batch after the import; it skips every photo whose sidecar stated a lens
/// setting (``SidecarReadStore/variantsWithSidecarLensSettings(among:)``, reason
/// ``SidecarLensRule/skipReason``).
extension ImportCoordinator {
    /// The sidecar adapter and file reader (set once by the app; without them sidecars are only
    /// tracked as S19d companions, never read).
    public func configureSidecars(adapter: (any SidecarInterchangeAdapting)?, files: (any SidecarFileReading)?) {
        sidecarAdapter = adapter
        sidecarFiles = files
    }

    /// What the step contributes to the registration.
    struct SidecarStepResult: Sendable {
        let record: SidecarReadRecord
        /// The baseline recipe bytes with the sidecar's settings (nil: the neutral baseline).
        let recipe: Data?
        /// ADR-144 F1: the decoder the baseline recipe is pinned to (nil when it is not pinned).
        var pin: DecoderPin? = nil
        /// ADR-144 F1: the sidecar's settings were applied to a camera RAW's baseline whose decoder
        /// could not be resolved now (the baseline is unpinned).
        var pinUnresolved = false
    }

    func sidecarStep(
        _ item: PendingImportItem, _ c: JobContext, assetID: AssetID, variantID: VariantID, metadata: SourceImageMetadata,
        rawURL: URL? = nil, rawHash: SHA256Digest? = nil
    ) async throws -> SidecarStepResult? {
        guard item.fileClass == .raw, let adapter = sidecarAdapter, let files = sidecarFiles, let store = c.sidecarStore,
              let pairKey = item.pairKey ?? ImportPairing.pairKey(relativePath: item.relativePath)
        else { return nil }
        let otherKey = SidecarPairing.otherApplicationPairKey(rawRelativePath: item.relativePath)
        let members = try await store.sidecarPairMembers(job: c.job, pairKeys: [pairKey] + (otherKey.map { [$0] } ?? []))
        let caseSensitive = c.caseSensitiveSource
        let raws = members.filter { $0.fileClass == .raw && ImportPairing.pairKey(relativePath: $0.relativePath) == pairKey }
        let sidecars = members.filter {
            $0.fileClass == .sidecar && SidecarPairing.matches(raw: item.relativePath, sidecar: $0.relativePath, caseSensitiveVolume: caseSensitive)
        }
        let foreign = members.filter {
            $0.fileClass == .sidecar && SidecarPairing.isOtherApplicationSidecar(raw: item.relativePath, sidecar: $0.relativePath, caseSensitiveVolume: caseSensitive)
        }
        func notRead(_ member: SidecarPairMember, problem: SidecarFileProblem? = nil, reason: SidecarNotAppliedReason? = nil) -> SidecarStepResult {
            let adaptation = adapter.notRead(sidecarFileName: Self.fileName(member.relativePath), problem: problem, reason: reason)
            return SidecarStepResult(
                record: SidecarReadRecord(sidecarOrdinal: nil, report: adaptation.report, counts: adaptation.counts, metadata: .none, retained: nil),
                recipe: nil
            )
        }
        guard let sidecar = sidecars.first else {
            return foreign.first.map { notRead($0, reason: .otherApplicationSidecar) }
        }
        if raws.count > 1 { return notRead(sidecar, reason: .ambiguousPair) }
        if sidecars.count > 1 { return notRead(sidecar, reason: .ambiguousSidecar) }

        // Read once, from the source, on the import worker.
        let url = c.sourceRoot.appending(path: sidecar.relativePath, directoryHint: .notDirectory)
        let file: SidecarFileBytes
        do {
            file = try await worker.run { try files.readSidecar(at: url, maximumBytes: SidecarLimits.maximumBytes) }
        } catch let error as SidecarFileReadError {
            return notRead(sidecar, problem: error.problem)
        } catch let error as PhotoError where error.code == .cancelled {
            throw error
        } catch {
            return notRead(sidecar, problem: .unreadable)
        }
        let photo = SidecarPhotoContext(
            originalFileName: Self.fileName(item.relativePath), cameraModel: metadata.model, orientation: metadata.orientation,
            embeddedKeywords: metadata.embedded?.keywords ?? []
        )
        let sidecarName = Self.fileName(sidecar.relativePath)
        var adaptation = try await worker.run { adapter.adapt(file, sidecarFileName: sidecarName, photo: photo) }
        // Batch B1-H (orchestrator decision 10): Luminance noise reduction follows the rule of a manual
        // edit. Without a known decoder the adapter leaves it out; when the sidecar has it, the photo's
        // own decoder is resolved (as the preset step does) and the sidecar is adapted again: applied
        // with decoder 8, and then the baseline is pinned to it; otherwise reported with the reason.
        var pin: DecoderPin?
        var pinAsked = false
        let statesLuminance = (adaptation.report.unsupported + adaptation.report.deferred).contains { $0.hasPrefix(Self.luminanceFieldName) }
        if statesLuminance, let pins = pinning, let rawURL, let rawHash {
            pinAsked = true
            if let resolved = await pins.decoderPin(forFile: rawURL, sourceHash: rawHash, metadata: metadata) {
                pin = resolved
                let decoded = SidecarPhotoContext(
                    originalFileName: photo.originalFileName, cameraModel: photo.cameraModel, orientation: photo.orientation,
                    embeddedKeywords: photo.embeddedKeywords, renderingDecoder: resolved.decoderVersion
                )
                adaptation = try await worker.run { adapter.adapt(file, sidecarFileName: sidecarName, photo: decoded) }
            }
        }
        if let barriers = services.barriers { _ = try? await worker.run { barriers.reach(.sc1) } }

        var report = adaptation.report
        var counts = adaptation.counts
        var recipe: Data?
        var graphVersion = BaselineRecipe.graphVersion
        var pinned: DecoderPin?
        var pinUnresolved = false
        if report.outcome.appliesDevelopSettings, !adaptation.delta.isEmpty {
            // ADR-144 F1 (D4-2): the baseline is an edit revision, so a camera RAW's decoder is resolved
            // here exactly as for a first edit (the same resolver and cache as a develop batch and the
            // preset step), unless the Luminance step above already asked.
            if pin == nil, !pinAsked, metadata.mediaKind == .raw, let pins = pinning, let rawURL, let rawHash {
                pin = await pins.decoderPin(forFile: rawURL, sourceHash: rawHash, metadata: metadata)
            }
            // Batch B1-H (S22b × S15): a sidecar's grain is a new operation on the variant the registration
            // creates (ADR-103: grain v4 with the fixed seed, as Lightroom's); without a seed grain cannot
            // exist and would be dropped while the report says it was applied.
            // ADR-101: a Lightroom-imported edit uses the current policy (a "Camera Settings" lens profile turns it on).
            let builtIn = ImportCoordinator.builtInLensCorrection(for: metadata, lightroomLensProfileName: adaptation.lightroomLensProfileName)
            switch baselineRecipe(assetID: assetID, kind: metadata.mediaKind, delta: adaptation.delta.seeded(GrainSeed.newOperation(for: variantID)), pin: pin,
                                  geometrySource: Self.geometrySource(metadata), builtInLensCorrection: builtIn) {
            case .success(let built):
                recipe = built.bytes
                graphVersion = built.graphVersion
                pinned = built.pin
                pinUnresolved = built.needsPin && built.pin == nil
            case .failure:
                // Never a half-applied baseline: the neutral one, said in the report.
                report.outcome = .notApplied
                report.reason = SidecarNotAppliedReason.notAvailable.rawValue
                report.applied = []
                counts.applied = 0
            }
        }
        return SidecarStepResult(
            record: SidecarReadRecord(
                sidecarOrdinal: sidecar.ordinal, report: report, counts: counts, metadata: adaptation.metadata, retained: adaptation.retained,
                recipeGraphVersion: graphVersion
            ),
            recipe: recipe, pin: pinned, pinUnresolved: pinUnresolved
        )
    }

    /// The Camera Raw name of Luminance noise reduction (FT-135).
    static let luminanceFieldName = "LuminanceSmoothing"
    static let luminanceRowID = "FT-135"

    struct BuiltBaseline {
        let bytes: Data
        let graphVersion: UInt32
        /// ADR-144 F1: the decoder the recipe is pinned to (nil when unpinned).
        var pin: DecoderPin? = nil
        /// ADR-144 F1: the recipe is an edit of a camera RAW's baseline (it differs from the neutral
        /// recipe), so it needs a pin; with `pin` nil the decoder was not resolved.
        var needsPin = false
    }

    /// The photo's declared size in its displayed orientation (EXIF 5…8 exchange the sides): what a
    /// turned Lightroom crop needs to become our rectangle (ADR-099.2a, hypothesis H4). Nil without
    /// a size. E-LRP batch 2 (crs-map/7): it also names the file's EXIF orientation, which shows the
    /// unrotated sensor frame where Lightroom keeps its crop and Transform numbers (H5).
    static func geometrySource(_ metadata: SourceImageMetadata) -> GeometrySourceSize? {
        guard metadata.width > 0, metadata.height > 0 else { return nil }
        let swapped = (5...8).contains(metadata.orientation)
        return GeometrySourceSize(width: swapped ? metadata.height : metadata.width, height: swapped ? metadata.width : metadata.height,
                                  sensorOrientation: ExifOrientation(normalizing: metadata.orientation))
    }

    /// The neutral baseline with the sidecar's values, upgraded to the current graph only when a
    /// value needs an operation graph 1 does not declare, through the write-time gate. With the
    /// photo's size (`geometrySource`), a turned crop is converted from Lightroom's corners (H4).
    func baselineRecipe(
        assetID: AssetID, kind: SourceMediaKind, delta: PresetRecipeDelta, pin: DecoderPin? = nil, geometrySource: GeometrySourceSize? = nil,
        builtInLensCorrection: BuiltInLensCorrection? = nil
    ) -> Result<BuiltBaseline, PhotoError> {
        guard let codec = services.recipeCodec else {
            return .failure(PhotoError(.unsupportedOperation, safeDiagnostic: "no recipe codec for the sidecar baseline"))
        }
        let neutral = DevelopRecipe(
            baseline: BaselineRecipe(
                sourceAssetID: assetID, providerConfig: RecipeProviderConfig.baseline(for: kind, builtInLensCorrection: builtInLensCorrection)
            ),
            exposure: .zero
        )
        var recipe = neutral
        if !delta.isEmpty {
            let values = delta.applied(to: neutral.values, geometrySource: geometrySource)
            if values != neutral.values { recipe = neutral.with(values: values) }
        }
        // ADR-144 F1 (D4-2; supersedes ADR-075 item 3's "unpinned"): a baseline with the sidecar's settings is an
        // edit revision and is pinned to the photo's own decoder, as `DurableEditController.edited` pins a first
        // edit: only when it changes something (a sidecar that states only defaults is no edit), and never a
        // rendered file (`pinning` keeps its provider). Decision 10's Luminance baseline is one such case: it is
        // pinned to the decoder its Luminance was accepted for.
        let isEdit = recipe.values != neutral.values
        let needsPin = isEdit && recipe.providerConfig.needsDecoderPin
        if isEdit, let pin {
            recipe = recipe.pinning(providerID: pin.providerID, decoderVersion: pin.decoderVersion)
        }
        if !recipe.disallowedOperationKinds.isEmpty { recipe = recipe.upgradedToCurrentGraph() }
        guard recipe.disallowedOperationKinds.isEmpty else {
            return .failure(PhotoError(.invalidInput, safeDiagnostic: "a sidecar setting has no operation this build can render"))
        }
        do {
            return .success(BuiltBaseline(
                bytes: try codec.encodeForWrite(recipe), graphVersion: recipe.graphVersion, pin: DecoderPin(recipe.providerConfig), needsPin: needsPin
            ))
        } catch {
            return .failure(error)
        }
    }

    // MARK: Report (one summary and one CSV per import, ADR-049.3)

    /// The import's sidecar summary, or nil when the job read no sidecar (or the catalog predates
    /// schema 12).
    public func sidecarSummary(job: JobID) async throws -> SidecarImportSummary? {
        try await sessions.currentStore?.sidecarStore?.sidecarSummary(job: job)
    }

    /// The first `limit` per-photo rows (the sheet's list).
    public func sidecarReportRows(job: JobID, limit: Int = SidecarLimits.reportWindow) async throws -> [SidecarReportRow] {
        guard let store = await sessions.currentStore?.sidecarStore else { return [] }
        return try await store.sidecarReportRows(job: job, after: nil, limit: limit).map(\.row)
    }

    /// The import's CSV: every row, read in windows (S22 brief section 9 item 8).
    public func sidecarCSV(job: JobID) async throws -> String? {
        guard let store = await sessions.currentStore?.sidecarStore else { return nil }
        var rows: [SidecarReportRow] = []
        var after: Int64?
        while true {
            let page = try await store.sidecarReportRows(job: job, after: after, limit: SidecarLimits.reportWindow)
            rows += page.map(\.row)
            guard let last = page.last, page.count == SidecarLimits.reportWindow else { break }
            after = last.ordinal
        }
        return rows.isEmpty ? nil : SidecarImportReportCSV.render(rows)
    }

    /// A file name, never a path.
    static func fileName(_ relativePath: String) -> String {
        (relativePath as NSString).lastPathComponent
    }

    /// True when the source folder's volume distinguishes letter case (a sidecar's stem then has
    /// to match exactly); unknown is treated as case-insensitive, the default APFS volume.
    static func isCaseSensitiveVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
    }
}
