import Foundation
import PhotoContracts
import PhotoDomain

/// What Queue Export submits for a fan-out (S21 brief 5.6): the frozen configurations (checked
/// presets, or the panel's settings), the targets in draft order, and the recipe choice.
public struct ExportFanOutRequest: Sendable {
    public let commandID: CommandID
    public let jobID: JobID
    /// "Choose folder later" configurations carry the folder chosen at Queue Export.
    public let configs: [ExportPlanConfig]
    public let targets: [ExportQueueRequest.Target]
    public let recipeChoice: ExportRecipeChoice

    public init(commandID: CommandID = CommandID(), jobID: JobID = JobID(), configs: [ExportPlanConfig], targets: [ExportQueueRequest.Target],
                recipeChoice: ExportRecipeChoice) {
        self.commandID = commandID
        self.jobID = jobID
        self.configs = configs
        self.targets = targets
        self.recipeChoice = recipeChoice
    }
}

/// A "same folder as original" grant as the Destination section lists it.
public struct SourceFolderGrantRow: Sendable, Hashable, Identifiable {
    public let sourceRootID: SourceRootID
    public let sourceName: String
    public let revoked: Bool
    public var id: SourceRootID { sourceRootID }
}

/// S21d: presets fan out to several configurations, destinations per item (subfolders, "same
/// folder as original" grants, "choose folder later"), and the filename template engine v2.
extension ExportCoordinator {
    // MARK: Locations

    /// The folder of a location: the root's folder (resolved once per session, inside its
    /// security scope), then the subfolder, created at first use when `create` (`mkdirat`, never
    /// through a symlink). Without `create`, a missing subfolder is `sourceUnavailable`.
    func folder(for location: ExportOutputLocation, create: Bool, store: any ExportStore) async throws -> URL {
        if let known = preparedLocations[location] { return known }
        let root = try await folder(for: location.rootID, store: store)
        guard let subpath = location.subpath else { return root }
        guard let access = services.rootAccess else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "export subfolders are not available in this build")
        }
        let url: URL? = try await ioWorker.run { () throws -> URL? in
            if create { return try access.prepareSubfolder(subpath, in: root) }
            return try access.existingSubfolder(subpath, in: root)
        }
        guard let url else { throw PhotoError(.sourceUnavailable, safeDiagnostic: "the export subfolder does not exist") }
        preparedLocations[location] = url
        return url
    }

    /// The folder of a configuration's destination: registered this session (a panel choice), a
    /// recorded root, or — a folder remembered in preferences or a preset but not yet recorded in
    /// this catalog — its own bookmark resolved now and held for the session.
    @discardableResult
    func ensureFolder(_ destination: ExportDestination, store: any ExportStore) async throws -> URL {
        if let known = folders[destination.rootID] { return known.url }
        if try await store.outputRoot(id: destination.rootID) != nil {
            return try await folder(for: destination.rootID, store: store)
        }
        let resolved: ResolvedSourceBookmark
        do {
            resolved = try services.sourceAccess.resolve(SourceBookmark(data: destination.bookmark, readOnly: false))
        } catch {
            throw PhotoError(.permissionDenied, safeDiagnostic: "the export destination folder is unavailable; choose it again")
        }
        register(destination, url: resolved.url)
        return resolved.url
    }

    /// The plain-name keys in a location's folder; empty when its subfolder does not exist yet.
    func listing(at location: ExportOutputLocation, store: any ExportStore) async throws -> Set<String> {
        do {
            return try await occupiedKeys(try await folder(for: location, create: false, store: store))
        } catch let error as PhotoError where error.code == .sourceUnavailable && location.subpath != nil {
            return []
        } catch let error as PhotoError where error.code == .permissionDenied || error.code == .sourceUnavailable {
            // A revoked or offline "same folder as original" grant refuses only its own items (at
            // run time, with the reason); it never fails a Retry of the whole job.
            if (try? await store.outputRoot(id: location.rootID))?.kind == .sourceFolder { return [] }
            throw error
        }
    }

    /// One listing per folder of a job (Retry keeps names unless they now collide there).
    func occupiedNames(job: JobID, store: any ExportStore) async throws -> ExportOccupiedNames {
        var names = ExportOccupiedNames()
        for location in try await store.exportLocations(job: job) {
            names.byLocation[location] = try await listing(at: location, store: store)
        }
        return names
    }

    // MARK: Preset folders

    /// A preset's folder as a catalog root: the recorded chosen folder that is the same folder
    /// (device and inode), or a new root recorded at Queue Export. The folder's security scope is
    /// held for the session.
    public func resolveFolder(_ reference: ExportFolderReference) async throws -> ExportDestination {
        if let known = resolvedFolderReferences[reference.bookmark] { return known }
        let resolved: ResolvedSourceBookmark
        do {
            resolved = try services.sourceAccess.resolve(SourceBookmark(data: reference.bookmark, readOnly: false))
        } catch {
            throw PhotoError(.permissionDenied, safeDiagnostic: "the preset's folder is unavailable; choose it again")
        }
        var destination = ExportDestination(rootID: OutputRootID(), bookmark: resolved.refreshed?.data ?? reference.bookmark,
                                            displayName: reference.displayName)
        var recorded = false
        if let store = await sessions.currentStore?.exportStore, let access = services.rootAccess {
            for record in (try? await store.outputRoots(limit: 256)) ?? [] where record.kind == .chosenFolder && !record.isRevoked {
                guard let url = try? await folder(for: record.rootID, store: store) else { continue }
                if access.isSameFolder(url, resolved.url) {
                    destination = ExportDestination(rootID: record.rootID, bookmark: record.bookmark, displayName: record.displayName)
                    recorded = true
                    break
                }
            }
        }
        // S21d phase-2 fix (pre-build review): a folder the catalog does not record yet is identified
        // by device and inode BEFORE a root ID is assigned, against the folders other presets
        // resolved to in this session too. Two presets that point at one folder (their bookmark bytes
        // differ) then share one root, so the fan-out preflight sees their name collisions.
        if !recorded, let access = services.rootAccess {
            for known in resolvedFolderReferences.values {
                if let url = folders[known.rootID]?.url, access.isSameFolder(url, resolved.url) {
                    destination = known
                    break
                }
            }
        }
        if folders[destination.rootID] == nil { register(destination, url: resolved.url) }
        resolvedFolderReferences[reference.bookmark] = destination
        return destination
    }

    // MARK: Grants ("same folder as original", C21-4)

    /// What each source root allows: a recorded grant; a read-write root (a Copy destination)
    /// needs no prompt and gets its grant row at Queue Export; otherwise Grant… is needed.
    public func sourceFolderAccess(_ roots: Set<SourceRootID>) async -> [SourceRootID: SourceFolderAccess] {
        guard let store = await sessions.currentStore?.exportStore else {
            return Dictionary(uniqueKeysWithValues: roots.map { ($0, SourceFolderAccess.unavailable) })
        }
        let records = (try? await sessions.currentStore?.libraryQuery?.sourceRootRecords()) ?? []
        var result: [SourceRootID: SourceFolderAccess] = [:]
        for root in roots {
            if let grant = try? await store.sourceFolderGrant(sourceRoot: root) {
                result[root] = grant.isRevoked ? .needsGrant : .granted(grant.rootID)
                continue
            }
            guard let record = records.first(where: { $0.rootID == root }) else {
                result[root] = .unavailable
                continue
            }
            if record.readOnly {
                result[root] = .needsGrant
            } else if let url = try? await resolver.url(for: root) {
                // A Copy destination is read-write already: its grant row is recorded at Queue
                // Export from the root's own bookmark; until then its folder is known by this ID.
                let provisional = provisionalGrants[root] ?? OutputRootID()
                provisionalGrants[root] = provisional
                if folders[provisional] == nil {
                    register(ExportDestination(rootID: provisional, bookmark: record.bookmark, displayName: record.displayName), url: url)
                }
                result[root] = .granted(provisional)
            } else {
                result[root] = .unavailable
            }
        }
        return result
    }

    /// Grant…: the user chose a folder in the panel pre-pointed at the source root. Accepted only
    /// when it is that root's folder itself (device and inode) on a qualified volume; the
    /// read-write bookmark is recorded as the root's grant (`export.grantSourceFolder`).
    public func grantSourceFolder(_ sourceRoot: SourceRootID, chosen: URL) async throws -> OutputRootRecord {
        let store = try await writableExportStore()
        guard let access = services.rootAccess else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "folder permissions are not available in this build")
        }
        let rootURL: URL
        do {
            rootURL = try await resolver.url(for: sourceRoot)
        } catch {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "the original's folder is offline")
        }
        guard access.isSameFolder(chosen, rootURL) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "That is not the original's folder. Choose exactly that folder to allow saving into it.")
        }
        let facts = try await qualify(folder: chosen, catalogPackage: await sessions.currentPackageURL)
        if let refusal = facts.refusal { throw PhotoError(.permissionDenied, safeDiagnostic: refusal) }
        let bookmark = try services.sourceAccess.makeBookmark(for: chosen, readOnly: false)
        let record = try await store.recordSourceFolderGrant(SourceFolderGrant(
            sourceRootID: sourceRoot, rootID: provisionalGrants[sourceRoot] ?? OutputRootID(), bookmark: bookmark.data,
            volumeUUID: facts.volumeUUID, displayName: facts.displayName
        ))
        provisionalGrants[sourceRoot] = nil
        // The chosen URL carries this session's access; later sessions resolve the bookmark.
        if let existing = folders[record.rootID] { existing.scope.end() }
        folders[record.rootID] = (chosen, services.sourceAccess.beginScopedAccess(to: chosen))
        preparedLocations = preparedLocations.filter { $0.key.rootID != record.rootID }
        return record
    }

    /// Revoke: the grant's bookmark is dropped (items still referencing it fail with the reason).
    public func revokeSourceFolderGrant(_ sourceRoot: SourceRootID) async throws -> Bool {
        let store = try await writableExportStore()
        let grant = try await store.sourceFolderGrant(sourceRoot: sourceRoot)
        let revoked = try await store.revokeSourceFolderGrant(sourceRoot: sourceRoot)
        if let grant, let entry = folders[grant.rootID] {
            entry.scope.end()
            folders[grant.rootID] = nil
            preparedLocations = preparedLocations.filter { $0.key.rootID != grant.rootID }
        }
        return revoked
    }

    /// A source root's folder (to pre-point the Grant panel), or nil when it is offline.
    public func sourceRootURL(_ root: SourceRootID) async -> URL? {
        try? await resolver.url(for: root)
    }

    /// The recorded grants, for the folder-permissions list (revocable).
    public func sourceFolderGrants() async -> [SourceFolderGrantRow] {
        guard let store = await sessions.currentStore?.exportStore else { return [] }
        let names = Dictionary(((try? await sessions.currentStore?.libraryQuery?.sourceRootRecords()) ?? []).map { ($0.rootID, $0.displayName) },
                               uniquingKeysWith: { first, _ in first })
        return ((try? await store.outputRoots(limit: 1000)) ?? []).compactMap { record in
            guard record.kind == .sourceFolder, let source = record.sourceRootID else { return nil }
            return SourceFolderGrantRow(sourceRootID: source, sourceName: names[source] ?? record.displayName, revoked: record.isRevoked)
        }
    }

    // MARK: Preflight

    /// The fan-out preflight: S06's per-target rows, then every target × configuration with its
    /// folder, size, rendered name and status, the grants it needs, and free space per volume.
    public func preflightFanOut(draft: ExportDraft, configs: [ExportPlanConfig], unsaved: Set<VariantID>, inspectionLimit: Int = 64) async
        -> ExportFanOutReport {
        // The per-target rows. With the panel as the only configuration they are exactly S06/S21b's
        // (its size and its folder's listing); with presets they are independent of any one
        // configuration (sizes and names are judged per output below).
        let single = configs.count == 1 && configs[0].preset == nil
        let rows = await preflight(
            draft: draft, settings: single ? configs[0].settings : .jpegDefault,
            destination: single && configs[0].destination.mode == .specific && configs[0].destination.subfolder == nil ? configs[0].folder : nil,
            unsaved: unsaved, inspectionLimit: inspectionLimit
        )
        guard !configs.isEmpty, let store = await sessions.currentStore?.exportStore else {
            return ExportFanOutReport(rows: rows, configs: [], outputs: [], grantsNeeded: [], volumes: [])
        }
        let targets = await planTargets(rows.rows, needsTitles: Self.usesTitle(configs))
        let configSummaries = configs.enumerated().map { index, config in
            ExportFanOutReport.Config(index: index, title: config.title, folderText: Self.folderText(config), problem: problem(of: config))
        }
        var sameFolderRoots: Set<SourceRootID> = []
        if configs.contains(where: { $0.destination.mode == .sameAsOriginal }) {
            sameFolderRoots = Set(targets.filter { !$0.removed }.compactMap(\.sourceRootID))
        }
        let grants = await sourceFolderAccess(sameFolderRoots)
        var refusedRoots: [OutputRootID: String] = [:]
        for folder in configs.compactMap(\.folder) where refusedRoots[folder.rootID] == nil {
            do {
                try await ensureFolder(folder, store: store)
            } catch {
                refusedRoots[folder.rootID] = (error as? PhotoError)?.safeDiagnostic ?? "The destination folder is unavailable; choose it again."
            }
        }
        let planned = FanOutPlanner.plan(targets: targets, configs: configs, grants: grants)
        let locations = Array(Set(planned.compactMap(\.location))).prefix(ExportLimits.maximumDestinationFolders)
        var listings: [ExportOutputLocation: Set<String>] = [:]
        var reserved: [ExportOutputLocation: Set<String>] = [:]
        var facts: [OutputRootID: OutputDestinationFacts] = [:]
        for location in locations {
            if refusedRoots[location.rootID] != nil { continue }
            do {
                if facts[location.rootID] == nil {
                    let rootFolder = try await folder(for: location.rootID, store: store)
                    let qualified = try await qualify(folder: rootFolder, catalogPackage: await sessions.currentPackageURL)
                    facts[location.rootID] = qualified
                    if let refusal = qualified.refusal {
                        refusedRoots[location.rootID] = refusal
                        continue
                    }
                }
                listings[location] = try await listing(at: location, store: store)
                let names = planned.filter { $0.location == location }.flatMap { FanOutPlanner.candidates($0) }
                reserved[location] = (try? await store.reservedOutputKeys(location: location, names: names)) ?? []
            } catch {
                let typed = error as? PhotoError
                refusedRoots[location.rootID] = typed?.code == .unsupportedOperation || typed?.code == .permissionDenied
                    ? typed?.safeDiagnostic : "The destination folder is unavailable; choose it again."
            }
        }
        // Outputs into a refused or unavailable folder are blocked with its reason.
        let screened = planned.map { output -> ExportPlannedOutput in
            guard let location = output.location, let refusal = refusedRoots[location.rootID], output.isCounted else { return output }
            return ExportPlannedOutput(
                itemIndex: output.itemIndex, targetIndex: output.targetIndex, configIndex: output.configIndex, variantID: output.variantID,
                location: output.location, stem: output.stem, fileExtension: output.fileExtension, predictedName: nil,
                crossConfigCollision: false, outputWidth: output.outputWidth, outputHeight: output.outputHeight, estimatedBytes: 0,
                status: .blocked(refusal)
            )
        }
        let outputs = FanOutPlanner.allocate(screened, occupied: { listings[$0] ?? [] }, reserved: { reserved[$0] ?? [] })
        // Each row shows the name its first configuration's output will get.
        let firstNames = Dictionary(outputs.filter { $0.configIndex == 0 }.map { ($0.variantID, $0) }, uniquingKeysWith: { first, _ in first })
        let namedRows = ExportPreflightReport(
            rows: rows.rows.map { row in
                guard let output = firstNames[row.variantID], let name = output.predictedName else { return row }
                return ExportPreflightRow(
                    variantID: row.variantID, fileName: row.fileName, status: row.status, removed: row.removed, headRevisionID: row.headRevisionID,
                    headRecipeHash: row.headRecipeHash, sourceHash: row.sourceHash, artifactHashes: row.artifactHashes, stem: output.stem ?? row.stem,
                    predictedName: name, orientedWidth: row.orientedWidth, orientedHeight: row.orientedHeight, estimatedBytes: row.estimatedBytes,
                    outputWidth: row.outputWidth, outputHeight: row.outputHeight, sourceRootID: row.sourceRootID, relativePath: row.relativePath,
                    providerID: row.providerID, frame: OutputPixelSize(width: row.frameWidth, height: row.frameHeight)
                )
            },
            destinationAvailableBytes: rows.destinationAvailableBytes, destinationReserveBytes: rows.destinationReserveBytes,
            destinationRefusal: rows.destinationRefusal
        )
        let rootNames = Dictionary(((try? await sessions.currentStore?.libraryQuery?.sourceRootRecords()) ?? []).map { ($0.rootID, $0.displayName) },
                                   uniquingKeysWith: { first, _ in first })
        var grantCounts: [SourceRootID: Int] = [:]
        for output in outputs { if case .needsGrant(let root) = output.status { grantCounts[root, default: 0] += 1 } }
        let grantsNeeded = grantCounts.keys.sorted { (rootNames[$0] ?? "") < (rootNames[$1] ?? "") }.map {
            ExportFanOutReport.GrantRequest(sourceRootID: $0, displayName: rootNames[$0] ?? "the original's folder", outputs: grantCounts[$0] ?? 0)
        }
        // Free space per volume (S06 brief 4.3: estimate + reserve within the free space).
        struct VolumeTally {
            var roots: [OutputRootID]
            let facts: OutputDestinationFacts
            var bytes: Int64
        }
        var volumes: [String: VolumeTally] = [:]
        for (root, rootFacts) in facts {
            let key = rootFacts.volumeUUID ?? root.description
            let bytes = outputs.filter { $0.location?.rootID == root }.reduce(Int64(0)) { $0 + $1.estimatedBytes }
            var entry = volumes[key] ?? VolumeTally(roots: [], facts: rootFacts, bytes: 0)
            entry.roots.append(root)
            entry.bytes += bytes
            volumes[key] = entry
        }
        var volumeList = volumes.values.map { entry in
            ExportFanOutReport.Volume(
                rootIDs: entry.roots, availableBytes: entry.facts.availableBytes,
                reserveBytes: ExportLimits.reserveBytes(volumeCapacity: entry.facts.capacityBytes), estimatedBytes: entry.bytes,
                refusal: entry.roots.compactMap { refusedRoots[$0] }.first
            )
        }
        // A folder that could not even be resolved is refused with its reason too.
        for (root, refusal) in refusedRoots where facts[root] == nil {
            volumeList.append(ExportFanOutReport.Volume(rootIDs: [root], availableBytes: 0, reserveBytes: 0, estimatedBytes: 0, refusal: refusal))
        }
        return ExportFanOutReport(rows: namedRows, configs: configSummaries, outputs: outputs, grantsNeeded: grantsNeeded, volumes: volumeList)
    }

    /// Why a configuration cannot be queued (its settings, naming or destination), or nil.
    func problem(of config: ExportPlanConfig) -> String? {
        // The settings' own refusal first (a crafted preset names its field, e.g. the effort cap).
        if let problem = config.settings.validationProblem { return problem }
        if (try? services.encoders.encoder(for: config.settings.format)) == nil {
            return "\(config.settings.format.title) can't be written by this build"
        }
        if let problem = config.naming.problem { return problem }
        if config.destination.mode == .specific, config.folder == nil { return "Choose a destination folder" }
        if config.destination.mode == .sameAsOriginal, services.rootAccess == nil { return "Same folder as original is not available in this build" }
        if config.destination.subfolder != nil, services.rootAccess == nil { return "Subfolders are not available in this build" }
        if let subfolder = config.destination.subfolder, case .failure(let refusal) = ExportDestinationSpec.validatedSubfolder(subfolder) {
            return refusal.message
        }
        return nil
    }

    static func folderText(_ config: ExportPlanConfig) -> String {
        let base: String
        switch config.destination.mode {
        case .specific: base = config.folder?.displayName ?? "No folder chosen"
        case .sameAsOriginal: base = "Same folder as original"
        case .chooseLater: base = config.folder?.displayName ?? "Folder chosen at Queue Export"
        }
        return config.destination.subfolder.map { base + " / " + $0 } ?? base
    }

    /// The planners' target facts from the rows and one batch of descriptors (capture time, camera).
    /// S21e: `{title}` is the effective title of the Saved head (what "Export Current Saved Edits"
    /// freezes); with "Export As Added" the queued name uses the as-added revision's title instead.
    func planTargets(_ rows: [ExportPreflightRow], needsTitles: Bool = false) async -> [ExportPlanTarget] {
        let descriptors = (try? await sessions.currentStore?.libraryQuery?.variantDescriptors(for: rows.map(\.variantID))) ?? []
        let byID = Dictionary(descriptors.map { ($0.variantID, $0) }, uniquingKeysWith: { first, _ in first })
        var titles: [FrozenRevisionKey: String] = [:]
        if needsTitles {
            let keys = rows.compactMap { row in row.headRevisionID.map { FrozenRevisionKey(revisionID: $0, variantID: row.variantID) } }
            titles = (try? await effectiveTitles(keys)) ?? [:]
        }
        return rows.map { row in
            ExportPlanTarget(
                variantID: row.variantID, sourceRootID: row.sourceRootID, relativePath: row.relativePath ?? row.fileName,
                captureTime: byID[row.variantID]?.captureTime, camera: byID[row.variantID]?.camera, orientedWidth: row.orientedWidth,
                orientedHeight: row.orientedHeight, status: row.status, removed: row.removed,
                variantLabel: byID[row.variantID]?.variantLabel,
                frame: OutputPixelSize(width: row.frameWidth, height: row.frameHeight),
                title: row.headRevisionID.flatMap { titles[FrozenRevisionKey(revisionID: $0, variantID: row.variantID)] }
            )
        }
    }

    /// S21e: the effective title of each revision that has one (the catalog's value at that
    /// revision, else the one the file declared at import).
    func effectiveTitles(_ revisions: [FrozenRevisionKey]) async throws -> [FrozenRevisionKey: String] {
        guard !revisions.isEmpty, let store = await sessions.currentStore?.exportStore else { return [:] }
        var titles: [FrozenRevisionKey: String] = [:]
        for frozen in try await store.frozenDescriptives(revisions) {
            if let title = frozen.effectiveTitle { titles[frozen.key] = title }
        }
        return titles
    }

    /// A configuration's file name template uses `{title}`.
    static func usesTitle(_ configs: [ExportPlanConfig]) -> Bool {
        configs.contains { $0.naming.template.usesTitle }
    }

    // MARK: Enqueue

    /// `export.enqueue` of a fan-out: every configuration is validated with its encoder; folders
    /// are qualified; "same folder as original" needs every grant (a read-write root's grant row is
    /// recorded first); names are resolved from one listing per folder plus the catalog's
    /// reservations; then one transaction records the job, its new folders and every item.
    public func enqueueFanOut(_ request: ExportFanOutRequest) async throws -> ExportJobSummary {
        let store = try await writableExportStore()
        guard (1...ExportLimits.maximumConfigsPerJob).contains(request.configs.count) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an export job has 1...\(ExportLimits.maximumConfigsPerJob) presets")
        }
        guard !request.targets.isEmpty, request.targets.count * request.configs.count <= ExportLimits.maximumOutputsPerJob else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an export job holds 1…\(ExportLimits.maximumOutputsPerJob) outputs")
        }
        var newRoots: [NewOutputRoot] = []
        for config in request.configs {
            let encoder = try services.encoders.encoder(for: config.settings.format)
            try encoder.validate(config.settings)
            if let problem = problem(of: config) { throw PhotoError(.invalidInput, safeDiagnostic: problem) }
            if config.destination.mode != .sameAsOriginal {
                guard let folder = config.folder else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "choose the folder for “\(config.destination.mode.title)” first")
                }
                let recorded = try await store.outputRoot(id: folder.rootID) != nil
                let url = try await ensureFolder(folder, store: store)
                let facts = try await qualify(folder: url, catalogPackage: await sessions.currentPackageURL)
                if let refusal = facts.refusal { throw PhotoError(.permissionDenied, safeDiagnostic: refusal) }
                if !recorded, !newRoots.contains(where: { $0.rootID == folder.rootID }) {
                    newRoots.append(NewOutputRoot(rootID: folder.rootID, bookmark: folder.bookmark, volumeUUID: facts.volumeUUID,
                                                  displayName: folder.displayName))
                }
            }
        }
        // The targets' catalog facts (never the UI's).
        guard let query = await sessions.currentStore?.developQuery else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "this catalog cannot export")
        }
        var records: [VariantID: DevelopSourceRecord] = [:]
        for target in request.targets where records[target.variantID] == nil {
            records[target.variantID] = try await query.developSource(for: target.variantID)
        }
        let descriptors = (try? await sessions.currentStore?.libraryQuery?.variantDescriptors(for: request.targets.map(\.variantID))) ?? []
        let byID = Dictionary(descriptors.map { ($0.variantID, $0) }, uniquingKeysWith: { first, _ in first })
        // S21e: `{title}` is rendered from each target's frozen revision, the one its item records, so
        // the queued name and the title written into the file come from the same revision. A catalog
        // read failure refuses the queue (a name is never rendered with a missing title silently).
        var titles: [FrozenRevisionKey: String] = [:]
        if Self.usesTitle(request.configs) {
            titles = try await effectiveTitles(request.targets.map { FrozenRevisionKey(revisionID: $0.revisionID, variantID: $0.variantID) })
        }
        let targets = request.targets.map { target -> ExportPlanTarget in
            let record = records[target.variantID]
            let size = ExifOrientation(normalizing: record?.orientation ?? 1)
                .orientedSize(width: record?.declaredWidth ?? 0, height: record?.declaredHeight ?? 0)
            return ExportPlanTarget(
                variantID: target.variantID, sourceRootID: record?.rootID, relativePath: record?.relativePath ?? target.stem,
                captureTime: byID[target.variantID]?.captureTime, camera: byID[target.variantID]?.camera ?? record?.model,
                orientedWidth: size.width, orientedHeight: size.height, status: record == nil ? .missing : .ready, removed: target.skipped,
                variantLabel: record?.variantLabel ?? byID[target.variantID]?.variantLabel,
                frame: ExportFrame.size(record?.recipe, orientedWidth: size.width, orientedHeight: size.height),
                title: titles[FrozenRevisionKey(revisionID: target.revisionID, variantID: target.variantID)]
            )
        }
        // Grants: a read-write root's row is recorded now; a missing one refuses the queue.
        var grants: [SourceRootID: SourceFolderAccess] = [:]
        if request.configs.contains(where: { $0.destination.mode == .sameAsOriginal }) {
            grants = await sourceFolderAccess(Set(targets.filter { !$0.removed }.compactMap(\.sourceRootID)))
            let records = (try? await sessions.currentStore?.libraryQuery?.sourceRootRecords()) ?? []
            for (root, access) in grants {
                guard case .granted(let rootID) = access, try await store.sourceFolderGrant(sourceRoot: root) == nil else { continue }
                guard let source = records.first(where: { $0.rootID == root }), !source.readOnly else { continue }
                _ = try await store.recordSourceFolderGrant(SourceFolderGrant(
                    sourceRootID: root, rootID: rootID, bookmark: source.bookmark, volumeUUID: source.volumeUUID, displayName: source.displayName
                ))
                provisionalGrants[root] = nil
            }
        }
        let planned = FanOutPlanner.plan(targets: targets, configs: request.configs, grants: grants)
        if let blocked = planned.first(where: { $0.status != .ready && $0.status != .skipped }) {
            throw PhotoError(.invalidInput, safeDiagnostic: "an output cannot be exported: \(blocked.status.title)")
        }
        // One listing per folder (bounded), then the reservations, in the enqueue transaction.
        let locations = Set(planned.compactMap(\.location))
        guard locations.count <= ExportLimits.maximumDestinationFolders else {
            throw PhotoError(.invalidInput, safeDiagnostic: "an export job writes into at most \(ExportLimits.maximumDestinationFolders) folders")
        }
        var occupied = ExportOccupiedNames()
        for location in locations {
            occupied.byLocation[location] = try await listing(at: location, store: store)
        }
        guard let primaryRoot = planned.compactMap(\.location).first?.rootID ?? request.configs.compactMap(\.folder).first?.rootID else {
            throw PhotoError(.invalidInput, safeDiagnostic: "every photo was removed from the draft")
        }
        var settingsHashes: [SHA256Digest] = []
        for config in request.configs {
            settingsHashes.append(try ExportHashing.settingsHash(config.settings, digester: services.digester))
        }
        var plans: [ExportItemPlan] = []
        var manifest: [ExportManifestEntry] = []
        for (targetIndex, target) in request.targets.enumerated() {
            // The same inputs as the one-configuration enqueue: the provider that renders the photo
            // (S19d-1: a rendered file's is not the RAW adapter) and the graph this build renders with.
            let dependency = try ExportHashing.dependencyHash(
                recipeHash: target.recipeHash, sourceHash: target.sourceHash, artifactHashes: target.artifactHashes,
                providerID: target.providerID, graphVersion: DevelopRecipe.currentGraphVersion, digester: services.digester
            )
            manifest.append(ExportManifestEntry(variantID: target.variantID, recipeHash: target.recipeHash))
            for configIndex in request.configs.indices {
                let output = planned[targetIndex * request.configs.count + configIndex]
                let config = request.configs[configIndex]
                // A skipped output reserves nothing; it still names a recorded root of the job.
                let root = output.location?.rootID ?? config.folder?.rootID ?? primaryRoot
                plans.append(ExportItemPlan(
                    variantID: target.variantID, revisionID: target.revisionID, recipeHash: target.recipeHash, sourceHash: target.sourceHash,
                    dependencyHash: dependency, configIndex: configIndex, settingsHash: settingsHashes[configIndex],
                    stem: output.stem ?? OutputNaming.sanitizedStem(target.stem), fileExtension: config.settings.format.fileExtension,
                    skipped: output.status == .skipped, outputRootID: root, outputSubpath: output.location?.subpath
                ))
            }
        }
        let intentConfigs = request.configs.enumerated().map { index, config in
            ExportJobConfig(
                index: index, preset: config.preset, settings: config.settings,
                destination: ExportJobDestination(
                    mode: config.destination.mode, rootID: config.folder?.rootID, name: config.folder?.displayName,
                    subfolder: config.destination.subfolder
                ),
                naming: ExportJobNaming(template: config.naming.template.text, custom: config.naming.custom, start: config.naming.start)
            )
        }
        let intent = ExportJobIntent(
            jobID: request.jobID, configs: intentConfigs, targetCount: request.targets.count,
            outputCount: planned.filter { $0.status == .ready }.count,
            targetManifestHash: try ExportHashing.manifestHash(manifest, digester: services.digester), recipeChoice: request.recipeChoice
        )
        let intentBytes = try CanonicalJSON.encode(intent)
        let result = try await store.enqueueExport(ExportEnqueue(
            commandID: request.commandID, jobID: request.jobID, intent: intent, intentBytes: intentBytes,
            intentHash: services.digester.sha256(of: intentBytes), rootID: primaryRoot, newRoot: nil, items: plans, occupiedKeys: [],
            additionalNewRoots: newRoots, occupiedByLocation: occupied
        ))
        if let barriers = services.barriers { try? await ioWorker.run { barriers.reach(.x1) } }
        await publishJobs()
        kick()
        return result.summary
    }
}
