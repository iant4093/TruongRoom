import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The app's ``LensProfileService`` and ``LensCorrectionResolving``: loads and verifies the bundled
/// lens database once, off the main actor (parsing the 56 XML files takes about two seconds), and
/// answers status, assignment and Assign Lens requests from memory afterwards. A load failure is
/// remembered: the database is reported unavailable and no correction is guessed (S17a brief
/// section 2). S17b: the user's imported LCPs and the app-wide lens rules come from a
/// ``LensProfileLibrary`` (nil in builds or tests without one: nothing imported, no rules).
/// ADR-142: imported profiles are looked up per photo (by its lens name, a stored key or a candidate ID)
/// and parsed on demand, so a library of thousands of Adobe profiles costs only the few a photo can use;
/// Settings ▸ Lens Profiles finds, imports and removes them (``LensProfileSettingsService``).
public actor LensProfileProvider: LensProfileService, LensCorrectionResolving, LensProfileSettingsService {
    private let resources: URL?
    private let library: LensProfileLibrary?
    /// ADR-142: the allowed Adobe folders (nil: Find reports nothing found).
    private let adobeFolders: (any AdobeLensProfileLocating)?
    /// The S17a test seam's profiles (``setImportedProfiles(_:)``); nil: the library's, looked up lazily.
    private var seeded: [ImportedLensProfile]?
    private var outcome: Result<LoadedLensDatabase, PhotoError>?
    private var loading: Task<Result<LoadedLensDatabase, PhotoError>, Never>?

    /// - Parameters:
    ///   - resources: the folder holding `ProfileManifests/` and `LensDatabase/` (the app bundle's
    ///     resources); nil when the bundle has none.
    ///   - library: the imported-profile store and rule book (S17b).
    ///   - adobeFolders: ADR-142's allowed Adobe Camera Raw folders, read only when the user clicks Find.
    public init(resources: URL?, library: LensProfileLibrary? = nil, adobeFolders: (any AdobeLensProfileLocating)? = nil) {
        self.resources = resources
        self.library = library
        self.adobeFolders = adobeFolders
    }

    /// S17a seam kept for tests: replaces the imported profiles (no library).
    public func setImportedProfiles(_ profiles: [ImportedLensProfile]) {
        seeded = profiles
    }

    // MARK: Imported profiles, looked up lazily (ADR-142)

    /// The imported profiles a photo with this lens name can use (parsed on demand; see
    /// ``LensProfileLibrary/profiles(matchingLens:)``).
    func importedModels(forLens lensModel: String?) async -> [ImportedLensProfile] {
        if let seeded { return seeded }
        guard let library else { return [] }
        return await library.profiles(matchingLens: lensModel)
    }

    /// The imported profile a stored key (`userLCP|<sha256>`) names.
    func importedModel(key: String) async -> ImportedLensProfile? {
        let prefix = LensProfileResolver.lcpKey(sha256: "")
        guard key.hasPrefix(prefix) else { return nil }
        let sha256 = String(key.dropFirst(prefix.count))
        if let seeded { return seeded.first { $0.fileHash == sha256 } }
        return await library?.profile(sha256: sha256)
    }

    /// The imported profile a candidate ID (`userLCP|<16 hex>|<mount>`) names.
    func importedModel(candidateID id: String) async -> ImportedLensProfile? {
        let parts = id.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == "userLCP", parts[1].count == 16 else { return nil }
        let prefix = String(parts[1])
        if let seeded {
            let found = seeded.filter { $0.fileHash.hasPrefix(prefix) }
            return found.count == 1 ? found[0] : nil
        }
        return await library?.profile(hashPrefix: prefix)
    }

    public func databaseStatus() async -> LensDatabaseStatus {
        Self.status(await database())
    }

    public func report(for request: LensStatusRequest) async -> LensCorrectionReport {
        let result = await database()
        var loaded: LoadedLensDatabase?
        if case .success(let value) = result { loaded = value }
        return LensCorrectionStatusBuilder.report(
            request: request, loaded: loaded, databaseStatus: Self.status(result), imported: await importedModels(forLens: request.shot.lensModel)
        )
    }

    // MARK: LensCorrectionResolving

    public func assignment(for request: LensAssignmentRequest) async -> LensAssignmentResult {
        let result = await database()
        guard case .success(let loaded) = result else {
            if case .failure(let error) = result { return .unavailable(error) }
            return .notAssigned(.databaseUnavailable)
        }
        let camera: LensfunCamera
        switch LensMatcher.camera(in: loaded.database, make: request.shot.cameraMake, model: request.shot.cameraModel) {
        case .found(let found): camera = found
        case .unidentified: return .notAssigned(.lensUnidentified)
        }
        switch request.mode {
        case .defaults:
            // Order of selection (S17 brief section 3): a rule first, then the exact native match (or
            // the user's confirmed candidate), then nothing.
            if let library, let rule = await library.rules().rule(for: request.shot) {
                return await ruleAssignment(rule, request: request, loaded: loaded, camera: camera)
            }
            let imported = await importedModels(forLens: request.shot.lensModel)
            let match = LensMatcher.match(shot: request.shot, loaded: loaded, imported: imported, confirmed: request.confirmedCandidateIDs)
            guard let selected = match.outcome.selected else {
                return .notAssigned(LensCorrectionStatusBuilder.reasonWithoutSelection(match.outcome))
            }
            let selection: LensSelection = selected.isAutomatic ? .auto : ((try? LensSelection(mode: .manual)) ?? .auto)
            guard let assignment = candidateAssignment(
                selected, lens: match.lenses[selected.id], loaded: loaded, camera: camera, imported: imported, orientation: request.orientation,
                shot: .exif(request.shot), selection: selection
            ) else { return .notAssigned(.unsupportedModel) }
            return .assigned(assignment, step: .defaults)
        case .rule(let id):
            guard let library, let rule = await library.rules().rule(id: id) else { return .notAssigned(.noProfile) }
            return await ruleAssignment(rule, request: request, loaded: loaded, camera: camera)
        case .candidate(let id, let focal, let fNumber, let distance):
            let imported = await importedModel(candidateID: id).map { [$0] } ?? []
            guard let (candidate, lens) = findCandidate(id: id, loaded: loaded, camera: camera, imported: imported) else { return .notAssigned(.noProfile) }
            guard candidate.cropUsable else { return .notAssigned(.calibrationDoesNotCoverSensor) }
            let shot = LensProfileResolver.Shot(
                focal: focal ?? request.shot.focalLength, focalSource: focal != nil ? .manual : .exif, fNumber: fNumber ?? request.shot.fNumber,
                apertureSource: fNumber != nil ? .manual : .exif, distance: distance
            )
            guard let selection = try? LensSelection(mode: .manual),
                  let assignment = candidateAssignment(candidate, lens: lens, loaded: loaded, camera: camera, imported: imported,
                                                       orientation: request.orientation, shot: shot, selection: selection)
            else { return .notAssigned(.unsupportedModel) }
            return .assigned(assignment, step: .assign)
        case .reresolve(let values, let fNumber, let focal):
            guard let profile = values.profile else { return .notAssigned(.noProfile) }
            let shot = LensProfileResolver.Shot(
                focal: focal ?? values.shot.focalMM, focalSource: focal != nil ? .manual : values.shot.focalSource,
                fNumber: fNumber ?? values.shot.fNumber, apertureSource: fNumber != nil ? .manual : values.shot.apertureSource,
                distance: values.shot.distanceM
            )
            let step: LensAssignStep = fNumber != nil ? .aperture : (focal != nil ? .focal : .update)
            switch profile.source {
            case .lensfun, .projectCalibration:
                // B1 review F2: the entry the key names (`maker|model#n` for the n-th calibration).
                guard let (lens, entry) = LensProfileResolver.lensfunLens(forKey: profile.key, in: loaded.database) else {
                    return .notAssigned(.noProfile)
                }
                guard let assignment = LensProfileResolver.lensfunAssignment(
                    lens: lens, entry: entry, mountRelation: profile.mountRelation, sourceVersion: loaded.source.version, imageCrop: camera.cropFactor,
                    orientation: request.orientation, shot: shot, selection: values.selection
                ) else { return .notAssigned(.unsupportedModel) }
                return .assigned(assignment, step: step)
            case .userLCP:
                guard let file = await importedModel(key: profile.key) else {
                    // The imported profile was removed: the photo keeps its pinned terms (renders unchanged).
                    return .notAssigned(.noProfile)
                }
                guard let assignment = LensProfileResolver.lcpAssignment(
                    file, mountRelation: profile.mountRelation, imageCrop: camera.cropFactor, orientation: request.orientation, shot: shot,
                    selection: values.selection
                ) else { return .notAssigned(.unsupportedModel) }
                return .assigned(assignment, step: step)
            }
        }
    }

    public func assignOptions(for shot: LensShotIdentity, search: String, includeOtherMounts: Bool, limit: Int) async -> [LensAssignOption] {
        guard case .success(let loaded) = await database(),
              case .found(let camera) = LensMatcher.camera(in: loaded.database, make: shot.cameraMake, model: shot.cameraModel)
        else { return [] }
        let words = search.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        func matches(_ text: String) -> Bool {
            let lower = text.lowercased()
            return words.allSatisfy { lower.contains($0) }
        }
        var options: [LensAssignOption] = []
        let compatible = loaded.database.compatibleMounts(of: camera.mount)
        // B1 review F2: each database entry is its own row with its own ID (the matcher's suffix).
        var entries = LensMatcher.EntryCounter()
        for lens in loaded.database.lenses where options.count < max(1, limit) {
            let entry = entries.next(lens)
            let name = LensProfileResolver.displayName(lens)
            guard !words.isEmpty ? matches(name) : lens.mounts.contains(camera.mount) else { continue }
            let candidate = LensMatcher.lensfunCandidate(
                lens, camera: camera, compatible: compatible, loaded: loaded, confirmed: [], suffix: LensProfileResolver.entrySuffix(entry)
            )
            guard includeOtherMounts || candidate.mountRelation != .otherMount else { continue }
            options.append(option(candidate, mount: lens.mounts.first ?? "", lens: lens))
        }
        let importedRows: [ImportedLensProfile]
        if let seeded {
            importedRows = seeded
        } else {
            importedRows = await library?.profiles(searchWords: words, cameraMake: shot.cameraMake, limit: max(0, max(1, limit) - options.count)) ?? []
        }
        for profile in importedRows where options.count < max(1, limit) {
            let name = profile.profile.displayLensName
            guard words.isEmpty || matches(name + " " + profile.profile.lensName) else { continue }
            var candidate = LensMatcher.importedCandidate(profile, shot: shot, camera: camera, confirmed: [])
            if !includeOtherMounts, candidate.bodyMismatch != nil { continue }
            candidate = LensCandidate(
                id: candidate.id, sourceKind: candidate.sourceKind, sourceID: candidate.sourceID, sourceVersion: candidate.sourceVersion,
                maker: candidate.maker, model: candidate.model, mounts: candidate.mounts,
                mountRelation: candidate.bodyMismatch == nil ? .native : .otherMount, aliasKind: candidate.aliasKind,
                aliasEvidence: candidate.aliasEvidence, confirmed: candidate.confirmed, calibrationCrop: candidate.calibrationCrop,
                cropUsable: candidate.cropUsable || profile.profile.sensorFormatFactor == nil, components: candidate.components,
                caveats: candidate.caveats, bodyMismatch: candidate.bodyMismatch
            )
            let text = "\(profile.profile.cameraMake) \(profile.profile.cameraModel ?? ""), crop "
                + (profile.profile.sensorFormatFactor.map { String(format: "%.3f", $0) } ?? "unknown")
            options.append(LensAssignOption(
                candidate: candidate, calibrationText: "Imported (Adobe LCP) · \(text)", focalRange: candidate.components.focalRange,
                apertures: profile.profile.fNumbers,
                // ADR-142 item 9: a profile with no usable model for this photo would assign nothing.
                disabledReason: LensMatcher.importedUsable(profile, shot: shot, imageCrop: camera.cropFactor)
                    ? nil : "Adobe profile has no usable model for this lens"
            ))
        }
        return options
    }

    public func importProfiles(from urls: [URL]) async -> LensProfileImportReport {
        guard let library else {
            return LensProfileImportReport(items: urls.map {
                LensProfileImportReport.Item(fileName: $0.lastPathComponent, outcome: .rejected(.storeFailed, detail: "no lens profile store in this build"))
            })
        }
        // ADR-142: nothing is parsed eagerly afterwards; lookups parse the profiles a photo's lens names.
        return await library.importProfiles(from: urls)
    }

    /// The index entries of the imported profiles (the Assign sheet and Settings list them).
    public func importedProfiles() async -> [ImportedLensProfileEntry] {
        guard let library else { return [] }
        return await library.importedEntries()
    }

    public func removeImportedProfile(sha256: String) async throws(PhotoError) {
        guard let library else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "no lens profile store in this build") }
        try await library.remove(sha256: sha256)
    }

    // MARK: LensProfileSettingsService (ADR-142)

    public func findAdobeLensProfiles(progress: @escaping @Sendable (LensProfileImportProgress) -> Void) async -> AdobeLensProfileFindResult {
        guard let library else {
            return AdobeLensProfileFindResult(folders: [], report: LensProfileImportReport(items: []), cancelled: false)
        }
        // Located and validated only now, on the user's click (never at launch or in the background).
        let locations = adobeFolders?.locate() ?? []
        return await library.importAdobeFolders(locations, progress: progress)
    }

    public func importChosenProfiles(from urls: [URL], progress: @escaping @Sendable (LensProfileImportProgress) -> Void) async -> LensProfileImportReport {
        guard let library else {
            return LensProfileImportReport(items: urls.map {
                LensProfileImportReport.Item(fileName: $0.lastPathComponent, outcome: .rejected(.storeFailed, detail: "no lens profile store in this build"))
            })
        }
        return await library.importProfiles(from: urls, options: .chosenLarge, progress: progress).report
    }

    public func removeAllImportedProfiles() async throws(PhotoError) {
        guard let library else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "no lens profile store in this build") }
        try await library.removeAll()
    }

    public func rules() async -> LensRules {
        guard let library else { return .empty }
        return await library.rules()
    }

    public func saveRules(_ rules: LensRules) async throws(PhotoError) {
        guard let library else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "no lens rule store in this build") }
        try await library.saveRules(rules)
    }

    // MARK: Pieces

    private func ruleAssignment(
        _ rule: LensRule, request: LensAssignmentRequest, loaded: LoadedLensDatabase, camera: LensfunCamera
    ) async -> LensAssignmentResult {
        guard let selection = try? LensSelection(mode: .rule, ruleID: rule.id) else { return .notAssigned(.noProfile) }
        let shot = LensProfileResolver.Shot(
            focal: request.shot.focalLength ?? rule.assignment.focalMM, focalSource: request.shot.focalLength != nil ? .exif : .rule,
            fNumber: request.shot.fNumber ?? rule.assignment.defaultFNumber, apertureSource: request.shot.fNumber != nil ? .exif : .rule,
            distance: rule.assignment.defaultDistanceM
        )
        let assignment: LensAssignment?
        switch rule.assignment.profileSource {
        case .lensfun, .projectCalibration:
            guard let (lens, entry) = LensProfileResolver.lensfunLens(forKey: rule.assignment.profileKey, in: loaded.database) else {
                return .notAssigned(.noProfile)
            }
            let relation: LensMountRelation = lens.mounts.contains(camera.mount) ? .native
                : (lens.mounts.contains(where: loaded.database.compatibleMounts(of: camera.mount).contains) ? .adaptedViaCompat : .otherMount)
            assignment = LensProfileResolver.lensfunAssignment(
                lens: lens, entry: entry, mountRelation: relation, sourceVersion: loaded.source.version, imageCrop: camera.cropFactor,
                orientation: request.orientation, shot: shot, selection: selection
            )
        case .userLCP:
            guard let file = await importedModel(key: rule.assignment.profileKey) else {
                return .notAssigned(.noProfile)
            }
            let candidate = LensMatcher.importedCandidate(file, shot: request.shot, camera: camera, confirmed: [])
            assignment = LensProfileResolver.lcpAssignment(
                file, mountRelation: candidate.bodyMismatch == nil ? .native : .otherMount, imageCrop: camera.cropFactor,
                orientation: request.orientation, shot: shot, selection: selection
            )
        }
        guard let assignment else { return .notAssigned(.unsupportedModel) }
        return .assigned(assignment, step: .rule)
    }

    private func candidateAssignment(
        _ candidate: LensCandidate, lens: LensfunLens?, loaded: LoadedLensDatabase, camera: LensfunCamera, imported: [ImportedLensProfile],
        orientation: ExifOrientation, shot: LensProfileResolver.Shot, selection: LensSelection
    ) -> LensAssignment? {
        if let lens {
            return LensProfileResolver.lensfunAssignment(
                lens: lens, entry: LensProfileResolver.lensfunEntry(lens, in: loaded.database), mountRelation: candidate.mountRelation, sourceVersion: loaded.source.version, imageCrop: camera.cropFactor,
                orientation: orientation, shot: shot, selection: selection
            )
        }
        guard let file = imported.first(where: { $0.fileHash == candidate.sourceVersion }) else { return nil }
        return LensProfileResolver.lcpAssignment(
            file, mountRelation: candidate.bodyMismatch == nil ? .native : .otherMount, imageCrop: camera.cropFactor, orientation: orientation,
            shot: shot, selection: selection
        )
    }

    /// A candidate by the ID the matcher or the Assign Lens sheet gave it.
    private func findCandidate(
        id: String, loaded: LoadedLensDatabase, camera: LensfunCamera, imported: [ImportedLensProfile]
    ) -> (LensCandidate, LensfunLens?)? {
        let compatible = loaded.database.compatibleMounts(of: camera.mount)
        if id.hasPrefix("userLCP|") {
            for file in imported {
                let candidate = LensMatcher.importedCandidate(file, shot: LensShotIdentity(
                    cameraMake: nil, cameraModel: nil, lensModel: nil, focalLength: nil, fNumber: nil, imageWidth: 0, imageHeight: 0
                ), camera: camera, confirmed: [])
                if candidate.id == id { return (candidate, nil) }
            }
            return nil
        }
        var entries = LensMatcher.EntryCounter()
        for lens in loaded.database.lenses {
            let entry = entries.next(lens)
            let candidate = LensMatcher.lensfunCandidate(
                lens, camera: camera, compatible: compatible, loaded: loaded, confirmed: [], suffix: LensProfileResolver.entrySuffix(entry)
            )
            if candidate.id == id { return (candidate, lens) }
        }
        return nil
    }

    private func option(_ candidate: LensCandidate, mount: String, lens: LensfunLens) -> LensAssignOption {
        let mountText = candidate.mountRelation == .native ? mount : "\(lens.mounts.joined(separator: ", ")) · other mount"
        return LensAssignOption(
            candidate: candidate, calibrationText: String(format: "Lensfun · %@, crop %.2f", mountText, lens.cropFactor),
            focalRange: candidate.components.focalRange, apertures: Array(Set(lens.vignetting.map(\.aperture))).sorted(),
            disabledReason: candidate.cropUsable ? nil : "calibrated on a smaller sensor: it does not cover this camera's frame"
        )
    }

    private func database() async -> Result<LoadedLensDatabase, PhotoError> {
        if let outcome { return outcome }
        if loading == nil {
            let resources = resources
            loading = Task.detached(priority: .utility) { () -> Result<LoadedLensDatabase, PhotoError> in
                guard let resources else {
                    return .failure(PhotoError(.missingProfile, safeDiagnostic: "this build has no lens database"))
                }
                do throws(PhotoError) {
                    return .success(try LensDatabaseStore.load(resources: resources))
                } catch {
                    return .failure(error)
                }
            }
        }
        let result = await loading!.value
        outcome = result
        return result
    }

    private static func status(_ result: Result<LoadedLensDatabase, PhotoError>) -> LensDatabaseStatus {
        switch result {
        case .success(let loaded): loaded.status
        case .failure(let error): .unavailable(error.code, reason: error.safeDiagnostic)
        }
    }
}
