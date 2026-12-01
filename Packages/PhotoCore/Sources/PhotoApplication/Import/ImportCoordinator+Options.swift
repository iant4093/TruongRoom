import Foundation
import PhotoContracts
import PhotoDomain

/// S19d import options of ``ImportCoordinator`` (S19 brief sections 5.1, 5.3–5.6): companions,
/// renames and layouts, files copied alongside, the second copy, the steps applied at import,
/// Synchronize Folder's discovery and the eject when done.
extension ImportCoordinator {
    // MARK: Prepared options

    /// The frozen options of a job, read once per run from its intent.
    struct PreparedOptions: Sendable {
        /// The rename template (version 1), parsed by S21d's strict parser.
        var rename: FilenameTemplate?
        /// The preset's application; nil when the job has none or it cannot be applied any more.
        var presetApplication: PresetApplication?
        /// Why a frozen preset is not applied (`presetChanged`, `presetUnavailable`).
        var presetUnavailableReason: String?

        static let none = PreparedOptions()
    }

    func prepareOptions(job: JobID, intent: ImportJobIntent) async throws -> PreparedOptions {
        var options = PreparedOptions()
        if let rename = intent.rename {
            guard let codec = services.templateCodec else {
                throw PhotoError(.unsupportedOperation, safeDiagnostic: "this build cannot read the import's rename template")
            }
            do {
                options.rename = try codec.template(rename.template, version: rename.templateVersion)
            } catch {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the import's frozen rename template does not parse")
            }
        }
        if let spec = intent.preset {
            // The application chosen in this process, or the same version re-derived under this
            // build; it must hash to the frozen one, else the preset is not applied (never a
            // different preset or capability set than the one the user saw).
            var application = presetApplications[job]
            if application == nil, let presets = presetResolver {
                application = await presets.application(presetID: spec.presetID, versionID: spec.versionID)
            }
            if let application, let bytes = try? CanonicalJSON.encode(application), services.digester.sha256(of: bytes) == spec.applicationHash {
                options.presetApplication = application
            } else {
                options.presetUnavailableReason = application == nil ? "presetUnavailable" : "presetChanged"
            }
        }
        return options
    }

    // MARK: Names

    /// The candidate names of a photo: the layout folder, then the template's name (`-2`, `-3`, …
    /// on a collision, the engine's one policy) or the original name (` (2)`, S03's policy).
    func photoNames(_ plan: PhotoNamePlanner, _ c: JobContext) async throws -> NamePlanner {
        let item = plan.item
        let fileName = (item.relativePath as NSString).lastPathComponent
        let folder = c.intent.effectiveLayout.folder(
            captureTime: plan.metadata.captureTime, sourceRelativePath: item.relativePath, singleFolderName: c.intent.layoutFolder
        )
        // A Sendable closure (the candidate closure below is @Sendable), not a local function.
        let joined: @Sendable (String) -> String = { name in folder.isEmpty ? name : "\(folder)/\(name)" }
        guard let template = c.options.rename, let spec = c.intent.rename else {
            let planned = joined(fileName)
            return NamePlanner(candidate: { attempt in ImportPaths.candidate(planned, attempt: attempt) }, refusal: nil)
        }
        let index = try await c.optionsStore?.renamedCount(job: c.job) ?? 0
        let camera = plan.metadata.model
        switch ImportRenamePlanner.fileName(
            template: template, originalFileName: fileName, captureTime: plan.metadata.captureTime, camera: camera, custom: spec.custom,
            sequenceIndex: index, start: spec.start, attempt: 1
        ) {
        case .failure(let problem):
            return NamePlanner(candidate: { _ in nil }, refusal: problem == .emptyStem ? "renameEmptyName" : "renameRefused")
        case .success:
            return NamePlanner(candidate: { attempt in
                guard case .success(let name) = ImportRenamePlanner.fileName(
                    template: template, originalFileName: fileName, captureTime: plan.metadata.captureTime, camera: camera, custom: spec.custom,
                    sequenceIndex: index, start: spec.start, attempt: attempt
                ) else { return nil }
                return joined(name)
            }, refusal: nil)
        }
    }

    /// Floating local milliseconds (C-9) of a file's modification time in the local calendar:
    /// the date folder of a file copied alongside (non-photo files carry no capture time here).
    static func floatingTime(nanoseconds: Int64?, calendar: Calendar) -> Int64? {
        guard let nanoseconds else { return nil }
        let seconds = nanoseconds / 1_000_000_000
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        return (seconds + Int64(calendar.timeZone.secondsFromGMT(for: date))) * 1000
    }

    // MARK: Companions

    struct CompanionTarget: Sendable {
        let asset: AssetID
        /// The RAW's new folder and stem (Copy), nil for Add or a RAW imported earlier.
        let rawDestinationStem: String?
    }

    enum CompanionDecision {
        case attach(CompanionTarget)
        /// A final outcome (already imported, retried with its RAW, reported).
        case settled(ImportItemResult)
        /// Imports as its own photo (a JPEG/HEIF) or is reported (an XMP/THM), with this note.
        case standalone(String?)
    }

    /// Decides a JPEG/HEIF/XMP/THM companion candidate from its RAW's committed outcome
    /// (``ImportPairing``). Without the v11 tables (a test double or an older store) S19d-1's
    /// interim rule holds: a candidate with a RAW sibling on disk is reported, not imported.
    func companionDecision(_ item: PendingImportItem, _ c: JobContext) async throws -> CompanionDecision {
        let access = services.fileAccess
        let sourceRoot = c.sourceRoot
        guard let optionsStore = c.optionsStore else {
            guard item.fileClass == .rendered else { return .standalone(nil) }
            let candidates = ImportPairing.rawSiblingCandidates(of: item.relativePath)
            let rawSibling: String?
            do {
                rawSibling = try await worker.run {
                    try candidates.first { try access.occupancy(root: sourceRoot, relativePath: $0) == .regularFile }
                }
            } catch let error as PhotoError where error.code != .cancelled {
                return .settled(outcome(item, .unavailable, error.code.rawValue, Self.detailName(error)))
            }
            guard let rawSibling else { return .standalone(nil) }
            return .settled(outcome(item, .unsupported, PhotoErrorCode.unsupportedFormat.rawValue,
                                    Self.interimCompanionDetail(rendered: item.relativePath, rawSibling: rawSibling)))
        }
        // The same companion seen again: Add by its location, Copy by its source's provenance.
        let sourceURL = c.sourceRoot.appending(path: item.relativePath, directoryHint: .notDirectory)
        let token = c.token
        let facts: SourceReadFacts
        do {
            facts = try await worker.run { try access.readFacts(of: sourceURL, hashContent: false, isCancelled: { token.isCancelled }) }
        } catch let error as PhotoError where error.code != .cancelled {
            return .settled(outcome(item, error.code == .unsupportedFormat ? .unsupported : .unavailable, error.code.rawValue, Self.detailName(error)))
        }
        if c.intent.mode == .add {
            var existing = try await c.store.assetForLocation(key: facts.locationKey)
            if existing == nil { existing = try await optionsStore.assetForSidecarLocation(key: facts.locationKey) }
            if let existing {
                return .settled(outcome(item, .alreadyImported, nil, "alreadyInCatalog", locationKey: facts.locationKey, matched: existing))
            }
        } else if try await c.store.hasImportedSourceLocation(key: facts.locationKey) {
            var source = SourceHash(url: sourceURL, facts: facts, token: token)
            let digest = try await hash(&source)
            if let existing = try await c.store.assetImported(fromSourceLocation: facts.locationKey, sourceHash: digest) {
                return .settled(outcome(item, .alreadyImported, nil, "alreadyInCatalog", hash: digest, locationKey: facts.locationKey, matched: existing))
            }
        }
        guard let pairKey = item.pairKey ?? ImportPairing.pairKey(relativePath: item.relativePath) else { return .standalone(nil) }
        let members = try await optionsStore.pairMembers(job: c.job, pairKey: pairKey)
        // Decision 8: among several RAWs of one stem the companion's own metadata decides, or nothing does.
        func matched(among assets: [AssetID]) async throws -> AssetID? {
            guard item.fileClass == .rendered, assets.count > 1 else { return nil }
            let reader = services.metadataReader
            guard case .photo(let metadata) = try await worker.run({ reader.readMetadata(at: sourceURL) }) else { return nil }
            let known = try await optionsStore.pairingFacts(of: assets)
            return ImportPairing.match(
                companion: ImportPairing.Facts(model: metadata.model, captureTime: metadata.captureTime),
                raws: assets.compactMap { asset in known[asset].map { (asset: asset, facts: $0) } }
            )
        }
        switch ImportPairing.decide(members: members) {
        case .attach(let asset, _, let stem):
            return .attach(CompanionTarget(asset: asset, rawDestinationStem: c.intent.mode == .copy ? stem : nil))
        case .rawNotImported:
            // Retried together with its RAW (Retry Failed returns both; the RAW goes first).
            return .settled(outcome(item, .failed, nil, ImportOutcomeDetail.rawNotImported, locationKey: facts.locationKey))
        case .rawSkipped(_, let matched):
            return .settled(outcome(item, .unsupported, nil, ImportOutcomeDetail.companionOfSkippedRaw, locationKey: facts.locationKey, matched: matched))
        case .rawUnsupported:
            return .standalone(ImportOutcomeDetail.rawUnsupported)
        case .ambiguous:
            // Batch B1-H (decision 8): two RAWs of one stem in this job. The companion pairs with the
            // one RAW of its camera model and capture time; otherwise it is its own photo, with the note.
            let raws = members.filter { $0.fileClass == .raw }
            let assets = raws.compactMap { $0.assetID ?? $0.matchedAssetID }
            if assets.count == raws.count, let asset = try await matched(among: assets),
               let raw = raws.first(where: { ($0.assetID ?? $0.matchedAssetID) == asset }) {
                guard raw.state == .imported, raw.assetID != nil else {
                    return .settled(outcome(item, .unsupported, nil, ImportOutcomeDetail.companionOfSkippedRaw, locationKey: facts.locationKey, matched: asset))
                }
                let stem = raw.destinationRelativePath.map { ($0 as NSString).deletingPathExtension }
                return .attach(CompanionTarget(asset: asset, rawDestinationStem: c.intent.mode == .copy ? stem : nil))
            }
            return .standalone(ImportOutcomeDetail.ambiguousPair)
        case .noRaw:
            // Synchronize Folder (and any Add): a new JPEG/XMP beside a RAW the catalog holds.
            guard c.intent.mode == .add else { return .standalone(nil) }
            let siblings = try await optionsStore.cataloguedRawSiblings(
                rootID: c.intent.sourceRootID, candidates: ImportPairing.rawSiblingCandidates(of: item.relativePath)
            )
            guard !siblings.isEmpty else { return .standalone(nil) }
            let chosen: CataloguedRawSibling
            if siblings.count == 1 {
                chosen = siblings[0]
            } else if let asset = try await matched(among: siblings.map(\.assetID)), let sibling = siblings.first(where: { $0.assetID == asset }) {
                chosen = sibling
            } else {
                // Decision 8: no guess among several catalogued RAWs of the stem.
                return .standalone(ImportOutcomeDetail.ambiguousPair)
            }
            // Decision 3: a companion never attaches to a photo that was removed from the catalog, and is
            // not imported as something else: it is reported as belonging to that removed photo.
            if chosen.removed {
                return .settled(outcome(item, .unsupported, nil, ImportOutcomeDetail.belongsToRemovedPhoto, locationKey: facts.locationKey,
                                        matched: chosen.assetID))
            }
            return .attach(CompanionTarget(asset: chosen.assetID, rawDestinationStem: nil))
        }
    }

    /// S19d-1's stored detail of a companion reported under the interim rule (stores without the
    /// v11 tables): `rawCompanion:<JPEG|HEIF|image>:<RAW file name>`.
    static func interimCompanionDetail(rendered relativePath: String, rawSibling: String) -> String {
        let kind: String
        switch (relativePath as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "jpe": kind = "JPEG"
        case "heic", "heif", "hif": kind = "HEIF"
        default: kind = "image"
        }
        return "\(UnsupportedReason.rawCompanion.rawValue):\(kind):\((rawSibling as NSString).lastPathComponent)"
    }

    /// Attaches a companion to its RAW's asset: Add references it where it is; Copy copies it,
    /// verified, beside the RAW's copy with the RAW's new stem, then its second copy.
    func attachCompanion(_ item: PendingImportItem, _ c: JobContext, to target: CompanionTarget, kind: ImportSidecarKind) async throws -> ImportItemResult {
        let sourceURL = c.sourceRoot.appending(path: item.relativePath, directoryHint: .notDirectory)
        let access = services.fileAccess
        let token = c.token
        let facts: SourceReadFacts
        do {
            facts = try await worker.run { try access.readFacts(of: sourceURL, hashContent: false, isCancelled: { token.isCancelled }) }
        } catch let error as PhotoError where error.code != .cancelled {
            return outcome(item, error.code == .unsupportedFormat ? .unsupported : .unavailable, error.code.rawValue, Self.detailName(error))
        }
        guard facts.byteLength == item.discoveredSize,
              item.discoveredModificationNanoseconds == nil || facts.modificationNanoseconds == item.discoveredModificationNanoseconds
        else {
            return outcome(item, .unavailable, PhotoErrorCode.sourceUnavailable.rawValue, "changedDuringImport", locationKey: facts.locationKey)
        }
        var source = SourceHash(url: sourceURL, facts: facts, token: token)
        // Batch B1-H (orchestrator decision 6; S21d × S19d, D8): an export of this catalog is never
        // attached as a companion, in any import path (Add, Copy, Synchronize Folder). An export
        // written beside its original has its RAW's name; it is listed as exported instead.
        if kind == .rendered {
            let exported: SHA256Digest
            do {
                exported = try await hash(&source)
            } catch let error as PhotoError where error.code != .cancelled {
                return outcome(item, .unavailable, error.code.rawValue, Self.detailName(error), locationKey: facts.locationKey)
            }
            if try await isExportOfThisCatalog(c, relativePath: item.relativePath, size: facts.byteLength, hash: exported) {
                return outcome(item, .unsupported, nil, ImportOutcomeDetail.exportedByTruongRoom, hash: exported, locationKey: facts.locationKey)
            }
        }
        let rootID: SourceRootID
        let relativePath: String
        let fileFacts: SourceReadFacts
        let detail: String
        let digest: SHA256Digest
        var secondCopy: SecondCopyOutcome?
        switch c.intent.mode {
        case .add:
            do {
                digest = try await hash(&source)
            } catch let error as PhotoError where error.code != .cancelled {
                return outcome(item, .unavailable, error.code.rawValue, Self.detailName(error), locationKey: facts.locationKey)
            }
            rootID = c.intent.sourceRootID
            relativePath = item.relativePath
            fileFacts = facts
            detail = "referenced"
        case .copy:
            let fileName = (item.relativePath as NSString).lastPathComponent
            let names: NamePlanner
            if let stem = target.rawDestinationStem {
                // Exactly the RAW's new stem (V88): a taken name fails this companion, never a " (2)".
                names = NamePlanner(candidate: { attempt in
                    attempt == 1 ? ImportPairing.companionPath(rawDestinationStem: stem, companionFileName: fileName, attempt: 1) : nil
                }, refusal: nil, exhaustedDetail: "companionNameTaken")
            } else {
                // The RAW was imported earlier: the companion goes into the layout's folder.
                let folder = c.intent.effectiveLayout.folder(
                    captureTime: Self.floatingTime(nanoseconds: facts.modificationNanoseconds, calendar: services.calendar),
                    sourceRelativePath: item.relativePath, singleFolderName: c.intent.layoutFolder
                )
                let planned = folder.isEmpty ? fileName : "\(folder)/\(fileName)"
                names = NamePlanner(candidate: { attempt in ImportPaths.candidate(planned, attempt: attempt) }, refusal: nil)
            }
            switch try await transferReserved(item, c, names: names, source: &source, allowClone: true) {
            case .failed(let result):
                return result
            case .done(let transfer, let destinationRootID):
                guard let hash = transfer.facts.contentHash else {
                    throw PhotoError(.integrityFailure, safeDiagnostic: "transfer returned no verified hash")
                }
                digest = hash
                rootID = destinationRootID
                relativePath = transfer.relativePath
                fileFacts = transfer.facts
                detail = transfer.method.rawValue
                secondCopy = try await makeSecondCopy(item, c, of: transfer)
            }
        }
        let intent = SidecarAttachmentIntent(
            jobID: c.job, ordinal: item.ordinal, assetID: target.asset, kind: kind, sourceHash: digest, locationKey: fileFacts.locationKey
        )
        return .attachedSidecar(SidecarAttachment(
            ordinal: item.ordinal, commandID: item.commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent), sidecarID: SidecarID(),
            assetID: target.asset, kind: kind, rootID: rootID, relativePath: relativePath,
            facts: SourceReadFacts(
                byteLength: fileFacts.byteLength, modificationNanoseconds: fileFacts.modificationNanoseconds, volumeUUID: fileFacts.volumeUUID,
                locationKey: fileFacts.locationKey, contentHash: digest
            ),
            sourceHash: digest, sourceLocationKey: facts.locationKey, transferDetail: detail, secondCopy: secondCopy
        ))
    }

    // MARK: Other files (WF-19)

    /// Copies a non-photo file (video, audio note, unknown file, an XMP without its RAW) into the
    /// destination, verified, never catalogued: `unsupported` with `copiedAlongside` and its
    /// destination columns set. It keeps its name; date layouts use its modification date.
    func copyAlongside(_ item: PendingImportItem, _ c: JobContext, note: String?) async throws -> ImportItemResult {
        let sourceURL = c.sourceRoot.appending(path: item.relativePath, directoryHint: .notDirectory)
        let access = services.fileAccess
        let token = c.token
        let facts: SourceReadFacts
        do {
            facts = try await worker.run { try access.readFacts(of: sourceURL, hashContent: false, isCancelled: { token.isCancelled }) }
        } catch let error as PhotoError where error.code != .cancelled {
            // A package (a folder that looks like a file) or another non-regular object is never copied.
            if error.code == .unsupportedFormat {
                return outcome(item, .unsupported, PhotoErrorCode.unsupportedFormat.rawValue, UnsupportedReason.package.rawValue)
            }
            return outcome(item, .unavailable, error.code.rawValue, Self.detailName(error))
        }
        guard facts.byteLength == item.discoveredSize,
              item.discoveredModificationNanoseconds == nil || facts.modificationNanoseconds == item.discoveredModificationNanoseconds
        else {
            return outcome(item, .unavailable, PhotoErrorCode.sourceUnavailable.rawValue, "changedDuringImport", locationKey: facts.locationKey)
        }
        var source = SourceHash(url: sourceURL, facts: facts, token: token)
        if let options = c.optionsStore, try await options.copiedAlongsideEarlier(sourceLocation: facts.locationKey, sourceHash: nil) {
            let digest = try await hash(&source)
            if try await options.copiedAlongsideEarlier(sourceLocation: facts.locationKey, sourceHash: digest) {
                return outcome(item, .unsupported, nil, ImportOutcomeDetail.copiedAlongsideEarlier, hash: digest, locationKey: facts.locationKey)
            }
        }
        let fileName = (item.relativePath as NSString).lastPathComponent
        let folder = c.intent.effectiveLayout.folder(
            captureTime: Self.floatingTime(nanoseconds: facts.modificationNanoseconds, calendar: services.calendar),
            sourceRelativePath: item.relativePath, singleFolderName: c.intent.layoutFolder
        )
        let planned = folder.isEmpty ? fileName : "\(folder)/\(fileName)"
        // A phase-1 XMP/THM without its RAW is copied under its own name, never a RAW companion's (ADR-129).
        let names = NamePlanner(
            candidate: { attempt in ImportPaths.candidate(planned, attempt: attempt) }, refusal: nil, avoidsCompanionNames: item.phase == 1
        )
        switch try await transferReserved(item, c, names: names, source: &source, allowClone: true) {
        case .failed(let result):
            return result
        case .done(let transfer, _):
            let secondCopy = try await makeSecondCopy(item, c, of: transfer)
            return outcome(item, .unsupported, nil, ImportOutcomeDetail.copiedAlongside, hash: transfer.facts.contentHash,
                           locationKey: facts.locationKey, note: note, secondCopy: secondCopy)
        }
    }

    // MARK: Second copy (WF-18)

    /// Writes the second copy of a file this job just copied (or adopted): reserved first, read
    /// again from the **original** (never from the primary copy), flushed, re-read
    /// independently and compared with the primary copy's verified hash, then renamed
    /// exclusively. A failure fails only this second copy; the photo's import is unchanged.
    /// Never an APFS clone (a clone would share the primary's storage), never an asset location.
    func makeSecondCopy(_ item: PendingImportItem, _ c: JobContext, of primary: TransferResult) async throws -> SecondCopyOutcome? {
        guard let spec = c.intent.secondCopy else { return nil }
        let barriers = services.barriers
        if let barriers { _ = try? await worker.run { barriers.reach(.i1) } }
        guard let root = c.secondCopyRoot, let options = c.optionsStore else {
            return .failed(relativePath: nil, code: "secondCopyFolderUnavailable")
        }
        guard let expected = primary.facts.contentHash else {
            return .failed(relativePath: nil, code: PhotoErrorCode.integrityFailure.rawValue)
        }
        let access = services.fileAccess
        let token = c.token
        let sourceURL = c.sourceRoot.appending(path: item.relativePath, directoryHint: .notDirectory)
        let partialName = ImportPaths.partialName(commandID: item.commandID)
        let planned = spec.relativePath(forDestination: primary.relativePath)
        var reserved: String?
        do {
            if let existing = try await options.secondCopyReservation(job: c.job, ordinal: item.ordinal),
               existing.outputRootID == spec.outputRootID, existing.state != .verified {
                reserved = existing.relativePath
            }
            if reserved == nil {
                for attempt in 1...999 {
                    let candidate = ImportPaths.candidate(planned, attempt: attempt)
                    let occupied = try await worker.run { try access.occupancy(root: root, relativePath: candidate) }
                    guard occupied == .absent else { continue } // never overwrite
                    if try await options.reserveSecondCopy(
                        job: c.job, generation: c.generation, ordinal: item.ordinal, outputRootID: spec.outputRootID, relativePath: candidate
                    ) {
                        reserved = candidate
                        break
                    }
                }
            }
        } catch let error as PhotoError where error.code != .cancelled && error.code != .staleGeneration {
            return .failed(relativePath: nil, code: error.code.rawValue)
        }
        guard let reserved else { return .failed(relativePath: nil, code: "noFreeName") }
        do {
            _ = try await worker.run { try access.removeOwnPartial(destinationRoot: root, relativePath: reserved, partialName: partialName) }
            if try await worker.run({ try access.occupancy(root: root, relativePath: reserved) }) == .regularFile {
                // An interrupted attempt of this item finished its second copy: adopted only when
                // it holds the original's bytes; anything else is never touched.
                guard let adopted = try await worker.run({
                    try access.adoptExisting(destinationRoot: root, relativePath: reserved, expectedHash: expected, isCancelled: { token.isCancelled })
                }), let hash = adopted.facts.contentHash else {
                    return .failed(relativePath: reserved, code: "unexpectedFileAtReservation")
                }
                if let barriers { _ = try? await worker.run { barriers.reach(.i2) } }
                return .verified(relativePath: reserved, hash: hash)
            }
            let written = try await worker.run {
                try access.transfer(
                    source: sourceURL, expectedHash: expected, destinationRoot: root, relativePath: reserved, partialName: partialName,
                    allowClone: false, isCancelled: { token.isCancelled }
                )
            }
            guard let hash = written.facts.contentHash, hash == expected else {
                return .failed(relativePath: reserved, code: PhotoErrorCode.integrityFailure.rawValue)
            }
            if let barriers { _ = try? await worker.run { barriers.reach(.i2) } }
            return .verified(relativePath: reserved, hash: hash)
        } catch let error as PhotoError where error.code != .cancelled {
            return .failed(relativePath: reserved, code: error.code.rawValue)
        }
    }

    /// The second copy's chosen folder: chosen in this process, else its stored bookmark.
    func secondCopyRootURL(job: JobID, intent: ImportJobIntent) async -> URL? {
        if let url = secondCopyURLs[job] { return url }
        guard let spec = intent.secondCopy, let options = await sessions.currentStore?.importOptionsStore,
              let record = try? await options.secondCopyRoot(id: spec.outputRootID), !record.isRevoked,
              let resolved = try? services.sourceAccess.resolve(SourceBookmark(data: record.bookmark, readOnly: false))
        else { return nil }
        secondCopyURLs[job] = resolved.url
        return resolved.url
    }

    /// The catalog's existing chosen output folder for the same folder, if any.
    func existingOutputRoot(for folder: URL, store: any ImportOptionsStore) async throws -> OutputRootRecord? {
        for record in try await store.chosenOutputRoots() where !record.isRevoked {
            guard let url = try? services.sourceAccess.resolve(SourceBookmark(data: record.bookmark, readOnly: false)).url else { continue }
            if FolderIdentity.same(url, folder) { return record }
        }
        return nil
    }

    // MARK: Steps applied at import

    enum PresetStepResult {
        case step(RevisionCommit)
        case skipped(String)
        /// Batch B1-H (decision 10): the step was made without one field, which the note names.
        case stepWithNote(RevisionCommit, String)
    }

    /// The preset step of one registration: S22's apply of the frozen application on the
    /// baseline, encoded exactly like a Develop `develop.applyPreset` command (the same patch,
    /// pin rule and write-time gate), labeled "Import: Preset …" and naming the import job.
    func presetStep(_ c: JobContext, registration r: ImportRegistration, sourceURL: URL) async -> PresetStepResult {
        guard let spec = c.intent.preset else { return .skipped("none") }
        guard let frozen = c.options.presetApplication else { return .skipped(c.options.presetUnavailableReason ?? "presetUnavailable") }
        guard let codec = services.recipeCodec else { return .skipped("notAvailable") }
        // Batch B1-H (S19d × S15): the job's frozen application is shared by its photos; each photo's
        // grain is a new operation with the new-operation seed (ADR-103: the fixed seed, grain v4), as a
        // Develop apply does (without one a preset's grain is dropped).
        // crs-map/7: the preset's crop and Transform are Lightroom's sensor-frame numbers on this photo's frame.
        let frame = r.metadata.width > 0 && r.metadata.height > 0
            ? PresetApplyFrame(storedWidth: r.metadata.width, storedHeight: r.metadata.height,
                               orientation: ExifOrientation(normalizing: r.metadata.orientation))
            : nil
        let application = frozen.seeded(GrainSeed.newOperation(for: r.variantID)).framed(frame)
        do {
            let base = try codec.decode(r.recipe, ownerAssetID: r.assetID, context: .write)
            guard application.applied(to: base) != base else { return .skipped("unchanged") }
            var pin: DecoderPin?
            if base.providerConfig.needsDecoderPin {
                guard let pins = pinning,
                      let resolved = await pins.decoderPin(forFile: sourceURL, sourceHash: r.sourceHash, metadata: r.metadata)
                else { return .skipped("decoderUnresolved") }
                pin = resolved
            }
            // Batch B1-H (orchestrator decision 10): Luminance noise reduction follows the rule of a manual
            // edit: applied only with a decoder that allows it (decoder 8), the photo's pin or the decoder
            // its recipe already names; otherwise this photo's step leaves that field out and says so.
            var application = application
            var fieldNote: String?
            let luminancePath = PresetFieldTable.noisePath(.luminance)
            if let luminance = application.delta.settings[luminancePath], luminance != .integer(0) {
                let decoder = pin?.decoderVersion ?? base.providerConfig.decoderVersion
                if decoder.map({ ProviderOverrides.Control.luminanceNoiseReductionAmount.isApplicable(decoderVersion: $0) }) != true {
                    application = application.without(path: luminancePath, rowID: Self.luminanceRowID)
                    fieldNote = NoiseReductionSupport.luminanceNotAppliedNote
                    guard application.applied(to: base) != base else { return .skipped(NoiseReductionSupport.luminanceNotAppliedNote) }
                }
            }
            let patch = EditPatch.applyPreset(application)
            let edited = await MainActor.run { DurableEditController.edited(base, patch: patch, pin: pin) }
            let bytes = try codec.encodeForWrite(edited)
            let hash = services.digester.sha256(of: bytes)
            let commandID = CommandID()
            let revision = RevisionID()
            let event = HistoryEventID()
            var edit = EditIntents.Edit(
                base: r.revisionID, event: event, expectedGeneration: 0, gesture: GestureID(), gestureKind: .preset, newRevision: revision,
                patch: patch, pin: pin, recipeHash: hash, variant: r.variantID
            )
            edit.importJob = c.job
            let commit = RevisionCommit(
                commandID: commandID, kind: patch.commandKind, intent: try EditIntents.encode(edit), variantID: r.variantID,
                baseRevisionID: r.revisionID, expectedGeneration: .initial, newRevisionID: revision, historyEventID: event, action: .edit,
                label: spec.label, recipe: bytes, recipeHash: hash, provenance: CommandProvenance(osRawIdentity: services.osRawIdentity())
            )
            return fieldNote.map { .stepWithNote(commit, $0) } ?? .step(commit)
        } catch {
            return .skipped("encodingFailed")
        }
    }

    // MARK: Synchronize Folder

    /// D8 (C21-16): a file found by Synchronize Folder that is an export of this catalog (the
    /// same name, size and SHA-256 as a succeeded export output) is never offered as a photo.
    func isExportOfThisCatalog(_ c: JobContext, relativePath: String, size: Int64, hash: SHA256Digest) async throws -> Bool {
        guard let exports = await sessions.currentStore?.exportStore else { return false }
        let candidate = ExportedFileCandidate(sourceRootID: c.intent.sourceRootID, relativePath: relativePath, byteCount: size, contentHash: hash)
        return try await !ExportedFileFilter(store: exports).partition([candidate]).exported.isEmpty
    }

    /// `import.start` of a Synchronize Folder job (WF-20; ADR-048 item 3): an Add job in the
    /// existing root, restricted to the files of `folder` the catalog does not name yet. The
    /// last import settings that apply to Add (duplicates, metadata, preset) come with it.
    public func startSync(
        rootID: SourceRootID, folder: String, duplicatePolicy: DuplicatePolicy = .skipSuspectedDuplicates, metadata: ImportMetadataSpec? = nil,
        preset: ImportPresetChoice? = nil
    ) async throws -> JobID {
        guard active == nil else {
            throw PhotoError(.resourceUnavailable, retryability: .transient, safeDiagnostic: "an import is already running")
        }
        try await sessions.requireWritableSession(for: "import")
        guard let store = await sessions.currentStore?.importStore, await sessions.currentStore?.importOptionsStore != nil else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot synchronize folders")
        }
        guard folder.isEmpty || ImportPaths.isSafeRelativePath(folder) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the folder to synchronize is not a safe relative path")
        }
        guard let root = try await store.sourceRoot(id: rootID) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the folder's root is not in the catalog")
        }
        _ = try await resolver.url(for: rootID)
        let name = folder.isEmpty ? root.displayName : (folder as NSString).lastPathComponent
        let presetSpec = try preset.map { choice in
            ImportPresetSpec(
                presetID: choice.application.presetID, versionID: choice.application.versionID, name: choice.application.name,
                sourceHash: choice.application.sourceHash, capabilityHash: choice.application.capabilityHash,
                applicationHash: services.digester.sha256(of: try CanonicalJSON.encode(choice.application))
            )
        }
        let intent = ImportJobIntent(
            mode: .add, duplicatePolicy: duplicatePolicy, layout: nil, sourceRootID: rootID, destinationRootID: nil, sourceName: name,
            metadata: metadata, preset: presetSpec, origin: .folderSync, syncFolder: folder
        )
        let intentBytes = try CanonicalJSON.encode(intent)
        let jobID = JobID()
        try await store.startImportJob(ImportJobStart(
            jobID: jobID, commandID: CommandID(), intent: intent, intentBytes: intentBytes,
            intentHash: services.digester.sha256(of: intentBytes), roots: []
        ))
        if let choice = preset { presetApplications[jobID] = choice.application }
        launch(jobID, store: store)
        return jobID
    }

    /// Discovery of a Synchronize Folder job: the folder's files the catalog does not name (as an
    /// asset location or a sidecar), in chunks of ≤32. Re-running it is idempotent.
    func discoverSync(
        _ job: JobID, generation: Int64, intent: ImportJobIntent, sourceRoot: URL, store: any ImportStore, token: CancellationToken
    ) async throws {
        guard let optionsStore = await sessions.currentStore?.importOptionsStore else {
            throw PhotoError(.unsupportedOperation, detail: .migrationRequiresBackup, safeDiagnostic: "this catalog cannot synchronize folders")
        }
        let folder = intent.syncFolder ?? ""
        let folderURL = folder.isEmpty ? sourceRoot : sourceRoot.appending(path: folder, directoryHint: .isDirectory)
        let rootID = intent.sourceRootID
        let access = services.fileAccess
        try await worker.run {
            try access.enumerate(sourceRoot: folderURL, chunkSize: ImportLimits.windowSize, isCancelled: { token.isCancelled }) { chunk in
                let files = chunk.map {
                    DiscoveredFile(
                        relativePath: FolderSyncDiff.rootRelative($0.relativePath, inFolder: folder), byteLength: $0.byteLength,
                        modificationNanoseconds: $0.modificationNanoseconds, fileClass: $0.fileClass
                    )
                }
                try BlockingBridge.wait {
                    let known = try await optionsStore.cataloguedKeys(rootID: rootID, among: files.map(\.relativePath))
                    let fresh = files.filter { !known.contains(FolderSyncDiff.key($0.relativePath)) }
                    if !fresh.isEmpty {
                        _ = try await store.appendDiscoveredItems(job: job, generation: generation, items: fresh.map { NewImportItem(file: $0, commandID: CommandID()) })
                    }
                }
            }
        }
    }

    // MARK: Eject

    /// "Eject when done": the app's handler ejects the source's volume. Its outcome is kept for
    /// the panel; an import without a handler says it could not eject, never pretends.
    func eject(job: JobID, sourceRoot: URL) async {
        guard let handler = ejectHandler else {
            lastEject = (job, "notAvailable")
            return
        }
        lastEject = (job, await handler(sourceRoot))
    }

    public func ejectOutcome(job: JobID) -> String? {
        lastEject?.job == job ? lastEject?.outcome : nil
    }
}
