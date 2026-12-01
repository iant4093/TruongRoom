import AppKit
import Observation
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI
import UniformTypeIdentifiers

/// The Lens Corrections panel's state (S17a status; S17b corrections; S17 brief sections 7–9).
///
/// For the active photo it asks the lens service (off the main actor) which profile matches by
/// exact identity and what each component's correction status is, given the photo's **own edit**
/// (its `lensProfile` and `lensManual` operations). Its actions build one `edit.lens` command each
/// through Develop's durable path: Enable Profile Corrections, Apply Lens Defaults, Assign Lens…,
/// the per-photo aperture, Remove Lens Profile. Imported LCPs and lens rules are app-wide
/// (ADR-054 item 4): they live outside the catalog and never rewrite a photo by themselves.
/// Confirmations of offered profiles stay app-wide preferences, never part of a recipe.
@MainActor
@Observable
final class LensPanelModel {
    /// Preference key: the confirmed candidate IDs (an array of strings).
    static let confirmedKey = "TRLensConfirmedProfiles"
    /// Preference key of earlier builds: a bookmark of the folder last chosen in Import LCP…. ADR-129: no longer
    /// written or resolved (``importFolderPathKey`` replaces it); removed when a new folder is remembered.
    static let importFolderKey = "TRLensImportFolderBookmark"
    /// Preference key: the plain path of the folder last chosen in Import LCP… (ADR-129).
    static let importFolderPathKey = "TRLensImportFolderPath"
    /// Preference key: apply lens defaults to newly imported photos (U-12; default on).
    static let defaultsAtImportKey = "TRLensDefaultsAtImport"

    /// The active photo's report as the lens service built it; nil while it is being read or when no
    /// photo is open. The panel shows ``report`` (S17c: the CA row describes the one CA source).
    private(set) var baseReport: LensCorrectionReport?
    /// S17c: the report with its chromatic-aberration row describing Remove Chromatic Aberration when
    /// it is on (``AutoCAStatusOverlay``).
    var report: LensCorrectionReport? {
        baseReport.map { AutoCAStatusOverlay.apply(to: $0, caAuto: caAuto, runtimeEstimate: autoCAEstimate) }
    }
    private(set) var hasPhoto = false
    /// ADR-101: the "Built-in" row (the file's own lens correction as the photo decodes it) and its
    /// machine-readable value; nil line: no row.
    private(set) var builtInLine: String?
    private(set) var builtInValue = ""
    /// The coverage line's lens part (`develop.coverage`): what the photo's edit applies, by the
    /// report; nil while no report is read or when TruongRoom applies nothing.
    var coverageLinePart: String? {
        guard hasPhoto, let report else { return nil }
        return LensStatusText.coverageLinePart(report, profile: profile)
    }
    /// The photo's lens operations as Develop shows them (predicted head).
    private(set) var profile: LensProfileValues = .identity
    private(set) var manual: LensManualValues = .identity
    /// S17c: Remove Chromatic Aberration as Develop shows it, and the estimate Develop has for the
    /// photo while its recipe stores none yet (nil: none yet).
    private(set) var caAuto: CAAutoValues = .identity
    private(set) var autoCAEstimate: CAAutoResolution?
    /// S17b: Assign Lens… sheet state.
    var assignSheet: LensAssignSheetModel?
    /// S17b: the last Import LCP… result sheet.
    var importReport: LensProfileImportReport?
    /// S17b: Manage Lens Rules… sheet.
    var rulesSheet: LensRulesEditorModel?
    /// S17b: the last refusal or resolution problem (shown in the panel's note).
    var note = ""
    var manualExpanded = false

    @ObservationIgnored private let service: any LensProfileService
    @ObservationIgnored let resolver: (any LensCorrectionResolving)?
    @ObservationIgnored private let preferences: any PreferenceStore
    @ObservationIgnored private let ledger: FrameLedger?
    @ObservationIgnored weak var develop: DevelopController?
    @ObservationIgnored var lensBatch: LensDefaultsBatchJob?
    @ObservationIgnored private var variant: VariantID?
    @ObservationIgnored private var record: DevelopSourceRecord?
    @ObservationIgnored private var inspection: SourceInspection?
    @ObservationIgnored private var renderable = true
    @ObservationIgnored private var lastRequest: LensStatusRequest?
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var databaseRecorded = false

    /// The security-scoped bookmark calls Import LCP… could make. ADR-129: none is made on the main actor (none at all
    /// today); the seam lets the S17b test03 regression test prove it.
    @ObservationIgnored let folderBookmarks: any ImportFolderBookmarking

    init(service: any LensProfileService, resolver: (any LensCorrectionResolving)? = nil, preferences: any PreferenceStore, ledger: FrameLedger?,
         folderBookmarks: any ImportFolderBookmarking = SystemImportFolderBookmarking()) {
        self.service = service
        self.resolver = resolver ?? (service as? any LensCorrectionResolving)
        self.preferences = preferences
        self.ledger = ledger
        self.folderBookmarks = folderBookmarks
    }

    var confirmedIDs: Set<String> {
        Set((preferences.object(forKey: Self.confirmedKey) as? [String]) ?? [])
    }

    /// Whether the photo's file is a camera RAW, from the provider kind recorded for it (S19d-1):
    /// the kind of its recipe's provider configuration (the import writes the baseline from the
    /// type ImageIO reads from the file's bytes) and the provider that inspected the file. A
    /// rendered photo (JPEG, HEIC/HEIF, TIFF, PNG) by either fact is not a RAW; a photo with
    /// neither fact yet is not *stated* to be a RAW. Anything not stated to be a RAW reads
    /// "unknown" and is never corrected a second time (S17 brief section 7). It replaces batch
    /// B1-C's file-name rule; no caller tests a file extension. Batch B1-H: the one rule is
    /// ``LensSourceProviderKind/of(providerConfig:inspection:)``.
    nonisolated static func sourceIsRaw(recipe: RecipeProviderConfig?, inspection: RawInspection?) -> Bool {
        LensSourceProviderKind.of(providerConfig: recipe, inspection: inspection) == .raw
    }

    var defaultsAtImport: Bool {
        // Absent: on. A launch argument (`-TRLensDefaultsAtImport NO`) or a stored Bool turns it off.
        get { preferences.object(forKey: Self.defaultsAtImportKey) == nil ? true : preferences.bool(forKey: Self.defaultsAtImportKey) }
        set {
            preferences.set(newValue, forKey: Self.defaultsAtImportKey)
            onDefaultsAtImportChanged?(newValue)
        }
    }

    /// Batch B1-H: called when the preference changes (the import coordinator's copy of it).
    @ObservationIgnored var onDefaultsAtImportChanged: ((Bool) -> Void)?

    /// Called by Develop whenever the active photo, its catalog record, its inspection or its
    /// source state changes.
    func update(variant: VariantID?, record: DevelopSourceRecord?, inspection: SourceInspection?, state: DevelopSourceState) {
        guard let variant, let record else {
            serial += 1
            self.variant = variant
            self.record = nil
            lastRequest = nil
            baseReport = nil
            builtInLine = nil
            builtInValue = ""
            autoCAEstimate = nil
            hasPhoto = variant != nil
            develop?.lensCoverageChanged()
            return
        }
        hasPhoto = true
        switch state {
        case .loading, .decodable, .failed: renderable = true
        default: renderable = false
        }
        if variant != self.variant {
            baseReport = nil
            autoCAEstimate = nil
            note = ""
        }
        self.variant = variant
        self.record = record
        self.inspection = inspection
        // ADR-101: the recorded value (the head recipe's provider configuration) and the decoder's support.
        let recorded = record.recipe?.providerConfig.builtInLensCorrection
        let decoder = inspection?.inspection.lensCorrection
        builtInLine = LensStatusText.builtInLine(
            recorded: recorded, decoder: decoder, sourceIsRaw: Self.sourceIsRaw(recipe: record.recipe?.providerConfig, inspection: inspection?.inspection)
        )
        builtInValue = LensStatusText.builtInValue(recorded: recorded, decoder: decoder)
        if let values = develop?.shownValues {
            profile = values.lensProfile
            manual = values.lensManual
            caAuto = values.caAuto
        } else if let recipe = record.recipe {
            profile = recipe.lensProfile
            manual = recipe.lensManual
            caAuto = recipe.caAuto
        }
        refreshIfChanged()
        develop?.lensCoverageChanged()
    }

    /// Develop showed other values (an edit, undo/redo, a paste): the status follows the edit.
    func valuesChanged(_ values: DevelopValues) {
        // S17c: the CA row is an overlay of the report: it follows `caAuto` without a new request.
        if values.caAuto != caAuto {
            caAuto = values.caAuto
            develop?.lensCoverageChanged()
        }
        guard values.lensProfile != profile || values.lensManual != manual else { return }
        profile = values.lensProfile
        manual = values.lensManual
        refreshIfChanged()
        develop?.lensCoverageChanged()
    }

    /// S17c: Develop has (or no longer has) the photo's automatic CA estimate.
    func autoCAEstimateChanged(_ resolution: CAAutoResolution?, variant: VariantID) {
        guard variant == self.variant else { return }
        autoCAEstimate = resolution
        develop?.lensCoverageChanged()
        recordAutoCA(variant)
    }

    /// uitest ledger: the CA row as the panel shows it.
    private func recordAutoCA(_ variant: VariantID) {
        guard let ledger, let report else { return }
        let state = AutoCARowState.of(caAuto, runtimeEstimate: autoCAEstimate)
        ledger.record("lensCAStatus", [
            "variant": variant.description, "state": state.token, "enabled": caAuto.enabled, "stored": caAuto.resolved != nil,
            "ca": report.status(.chromaticAberration).map(LensStatusText.componentValue) ?? "",
            "details": LensStatusText.autoCADetails(state), "coverage": LensStatusText.coverageText(report, profile: profile),
        ])
    }

    /// S17c: Remove Chromatic Aberration on or off (one `edit.lens` step, "Remove Chromatic
    /// Aberration"). Allowed on rendered files and decoder-corrected RAWs too (C17-3: the estimate
    /// measures the residual, so it never corrects twice).
    func setRemoveChromaticAberration(_ on: Bool) {
        guard hasPhoto, record != nil else {
            note = "Open a photo in Develop first"
            return NSSound.beep()
        }
        submit(LensCommands.setRemoveChromaticAberration(on, estimate: autoCAEstimate), cause: "removeCA")
    }

    private var request: LensStatusRequest? {
        guard let record else { return nil }
        // ADR-101: the state the photo decodes with (its recipe's recorded built-in correction included).
        return LensStatusRequest(
            shot: record.lensShot, decoder: inspection?.effectiveLensCorrection,
            providerKind: LensSourceProviderKind.of(recipe: record.recipe, inspection: inspection?.inspection), sourceRenderable: renderable,
            confirmedCandidateIDs: confirmedIDs, recipeLens: profile, recipeManual: manual,
            orientation: ExifOrientation(normalizing: record.orientation)
        )
    }

    private func refreshIfChanged() {
        guard let request, request != lastRequest else { return }
        lastRequest = request
        refresh()
    }

    private func refresh() {
        guard let variant, let request = lastRequest else { return }
        serial += 1
        let mine = serial
        Task { [weak self, service] in
            let report = await service.report(for: request)
            guard let self else { return }
            self.recordDatabaseOnce(report.database)
            guard self.serial == mine else { return }
            self.baseReport = report
            self.develop?.lensCoverageChanged()
            self.ledger?.record("lensStatus", [
                "variant": variant.description, "lens": LensStatusText.lensValue(report),
                "lensLine": LensStatusText.lensLine(report),
                "distortion": report.status(.distortion).map(LensStatusText.componentValue) ?? "",
                "vignetting": report.status(.vignetting).map(LensStatusText.componentValue) ?? "",
                "ca": report.status(.chromaticAberration).map(LensStatusText.componentValue) ?? "",
                "candidateIDs": report.outcome.candidates.map(\.id).joined(separator: "\n"),
                "decoderSupported": request.decoder?.supported ?? false, "decoderEnabled": request.decoder?.enabled ?? false,
                "inspected": request.decoder != nil, "providerKind": request.providerKind.rawValue,
                "enabled": request.recipeLens.enabled, "profile": request.recipeLens.profile?.key ?? "",
                "mode": request.recipeLens.selection.mode.rawValue, "fNumber": request.recipeLens.shot.fNumber ?? 0,
                "flags": request.recipeLens.resolved?.flags.map(\.rawValue).joined(separator: ",") ?? "",
                "coverage": LensStatusText.coverageText(report, profile: request.recipeLens),
                // ADR-101: the recorded built-in lens correction and whether it is applied.
                "builtIn": self.builtInValue,
            ])
            self.recordAutoCA(variant)
        }
    }

    /// uitest ledger only: what this launch's lens database is, once it has loaded.
    private func recordDatabaseOnce(_ status: LensDatabaseStatus) {
        guard !databaseRecorded, let ledger else { return }
        switch status {
        case .loading:
            return
        case .available(let sourceID, let version, _, let fileCount, let lensCount, let cameraCount):
            ledger.record("lensDatabase", [
                "state": "available", "source": sourceID, "version": version, "files": fileCount, "lenses": lensCount, "cameras": cameraCount,
            ])
        case .unavailable(let code, let reason):
            ledger.record("lensDatabase", ["state": "unavailable", "code": code.rawValue, "reason": reason])
        }
        databaseRecorded = true
    }

    /// Remembers that the user confirmed an offered profile, and reads the status again.
    func confirm(_ candidate: LensCandidate) {
        setConfirmed(candidate.id, true)
    }

    /// Forgets a confirmation.
    func revoke(_ candidate: LensCandidate) {
        setConfirmed(candidate.id, false)
    }

    private func setConfirmed(_ id: String, _ confirmed: Bool) {
        var ids = confirmedIDs
        if confirmed { ids.insert(id) } else { ids.remove(id) }
        preferences.set(ids.sorted(), forKey: Self.confirmedKey)
        ledger?.record("lensConfirmation", ["candidate": id, "confirmed": confirmed, "count": ids.count])
        guard let request = lastRequest else { return }
        lastRequest = request.with(confirmedCandidateIDs: ids)
        refresh()
    }

    // MARK: S17b actions (one `edit.lens` command each)

    /// Why lens commands cannot act on this photo, or nil.
    var commandBlockedReason: String? {
        guard hasPhoto, record != nil else { return "Open a photo in Develop first" }
        if request?.providerKind == .rendered { return "Lens profile corrections apply to RAW files only (this file may already be corrected)" }
        // ADR-101.4: a photo whose built-in correction is on is not blocked: its profile is assigned without the
        // components that correction covers (distortion and lateral CA), so the profile's vignetting still applies.
        return nil
    }

    /// ADR-101.4: the components the photo's built-in correction covers (its recorded value, else the decoder's
    /// default): a profile assignment leaves them out. Empty when it does not correct, or before inspection.
    private var builtInCovered: Set<LensComponent> {
        inspection?.effectiveLensCorrection.builtInCoveredComponents ?? []
    }

    private var orientation: ExifOrientation { ExifOrientation(normalizing: record?.orientation ?? 1) }

    private func resolve(_ mode: LensAssignmentMode) async -> LensAssignmentResult? {
        guard let resolver, let record else { return nil }
        let covered = builtInCovered
        let result = await resolver.assignment(for: LensAssignmentRequest(
            shot: record.lensShot, orientation: orientation, confirmedCandidateIDs: confirmedIDs, mode: mode
        ))
        // ADR-101.4: never a component the built-in correction already corrects.
        if case .assigned(let assignment, let step) = result { return .assigned(assignment.excluding(covered), step: step) }
        return result
    }

    private func submit(_ patch: EditPatch, cause: String) {
        guard let develop else { return }
        if develop.submitLensPatch(patch, cause: cause) {
            note = ""
        } else {
            note = develop.lensNote
        }
    }

    private func explain(_ result: LensAssignmentResult?) -> String {
        switch result {
        case .notAssigned(let reason)?: "No lens profile was assigned: \(LensStatusText.reasonText(reason))"
        case .unavailable(let error)?: "The lens database could not be read: \(error.safeDiagnostic)"
        case .assigned?: ""
        case nil: "Lens profiles are not available in this build"
        }
    }

    /// Enable Profile Corrections. Turning it on for a photo without a profile resolves its
    /// defaults first (a rule, else the exact match); without any, it is stored on (Lightroom's
    /// behaviour: the switch stays on and the status says that no profile was found).
    func setEnabled(_ on: Bool) {
        if let reason = commandBlockedReason, on {
            note = reason
            return NSSound.beep()
        }
        let source = develop?.lensGeometrySource
        // ADR-101.4: a stored profile that still holds a component the built-in correction covers is re-resolved
        // without it (it was assigned while the photo's built-in correction was off, or pasted from another photo).
        let current = profile
        let holdsCovered = current.resolved.map { resolved in builtInCovered.contains(where: resolved.has) } ?? false
        guard on, current.profile == nil || holdsCovered else { return submit(LensCommands.setEnabled(on, source: source), cause: "enable") }
        Task { [weak self] in
            guard let self else { return }
            let result = await self.resolve(current.profile == nil ? .defaults : .reresolve(current, fNumber: nil, focalMM: nil))
            if case .assigned(let assignment, _) = result {
                self.submit(.lens(.assign(assignment, .enable, source: source)), cause: "enable")
            } else {
                self.submit(LensCommands.setEnabled(true, source: source), cause: "enable")
                self.note = self.explain(result)
            }
        }
    }

    /// Apply Lens Defaults to this photo (a rule first, then the exact match).
    func applyDefaults() {
        if let reason = commandBlockedReason { note = reason; return NSSound.beep() }
        let source = develop?.lensGeometrySource
        Task { [weak self] in
            guard let self else { return }
            let result = await self.resolve(.defaults)
            if let patch = LensCommands.patch(for: result ?? .notAssigned(.noProfile), source: source) {
                self.submit(patch, cause: "defaults")
            } else {
                self.note = self.explain(result)
                NSSound.beep()
            }
        }
    }

    /// Update Lens Correction (this photo): its own profile re-resolved from the active database.
    func updateFromDatabase() {
        guard profile.profile != nil else { return NSSound.beep() }
        let source = develop?.lensGeometrySource
        let current = profile
        Task { [weak self] in
            guard let self else { return }
            let result = await self.resolve(.reresolve(current, fNumber: nil, focalMM: nil))
            if let patch = LensCommands.patch(for: result ?? .notAssigned(.noProfile), source: source) {
                self.submit(patch, cause: "update")
            } else {
                self.note = self.explain(result)
            }
        }
    }

    /// The per-photo aperture field ("Aperture f/1.2 (entered)"): one history step, vignetting
    /// re-resolved for the entered aperture.
    func setAperture(_ text: String) {
        guard let fNumber = LensCommands.fNumber(from: text) else {
            note = "Type an f-number such as 1.2 or f/4"
            return NSSound.beep()
        }
        guard profile.profile != nil else { note = "Assign a lens first"; return NSSound.beep() }
        let source = develop?.lensGeometrySource
        let current = profile
        Task { [weak self] in
            guard let self else { return }
            let result = await self.resolve(.reresolve(current, fNumber: fNumber, focalMM: nil))
            if let patch = LensCommands.patch(for: result ?? .notAssigned(.noProfile), source: source) {
                self.submit(patch, cause: "aperture")
            } else {
                self.note = self.explain(result)
                NSSound.beep()
            }
        }
    }

    func removeProfile() {
        guard profile.profile != nil else { return NSSound.beep() }
        submit(.lens(.removeProfile(source: develop?.lensGeometrySource)), cause: "remove")
    }

    // MARK: Assign Lens…

    func openAssignSheet() {
        if let reason = commandBlockedReason { note = reason; return NSSound.beep() }
        guard let record else { return }
        let sheet = LensAssignSheetModel(panel: self, shot: record.lensShot, cameraName: record.model ?? "this camera")
        sheet.includeOtherMounts = (record.lensModel?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
        assignSheet = sheet
        sheet.search()
        ledger?.record("lensAssignSheet", ["state": "open", "otherMounts": sheet.includeOtherMounts])
    }

    func assignOptions(search: String, includeOtherMounts: Bool) async -> [LensAssignOption] {
        guard let resolver, let record else { return [] }
        return await resolver.assignOptions(for: record.lensShot, search: search, includeOtherMounts: includeOtherMounts, limit: 200)
    }

    /// Applies the sheet's choice: this photo, the selected photos (each resolved for itself), or a
    /// new rule for photos of this camera with no lens data (then applied to this photo).
    func assign(_ option: LensAssignOption, focal: Double?, fNumber: Double?, scope: LensAssignScope) {
        let source = develop?.lensGeometrySource
        let mode = LensAssignmentMode.candidate(id: option.id, focalMM: focal, fNumber: fNumber, distanceM: nil)
        ledger?.record("lensAssign", ["candidate": option.id, "scope": scope.rawValue, "focal": focal ?? 0, "fNumber": fNumber ?? 0])
        switch scope {
        case .thisPhoto:
            Task { [weak self] in
                guard let self else { return }
                let result = await self.resolve(mode)
                if let patch = LensCommands.patch(for: result ?? .notAssigned(.noProfile), source: source) {
                    self.submit(patch, cause: "assign")
                } else {
                    self.note = self.explain(result)
                    NSSound.beep()
                }
            }
        case .selected:
            guard let lensBatch, let develop else { return NSSound.beep() }
            let targets = develop.selectedVariantsForBatch
            if lensBatch.start(.assign(candidateID: option.id, focalMM: focal, fNumber: fNumber), targets: targets, scope: .selection) == nil {
                note = lensBatch.unavailableReason ?? "The lens assignment could not start"
            }
        case .createRule:
            Task { [weak self] in
                guard let self, let resolver = self.resolver, let record = self.record else { return }
                let result = await self.resolve(mode)
                guard case .assigned(let assignment, _) = result else {
                    self.note = self.explain(result)
                    return NSSound.beep()
                }
                do {
                    let rule = try LensRule(
                        id: LensRulesEditorModel.newRuleID(), name: "\(record.model ?? "Camera") · no lens data → \(assignment.profile.name)",
                        match: try LensRuleMatch(cameraMake: record.make ?? "", cameraModel: record.model ?? "", lens: .noLensData),
                        assignment: try LensRuleAssignment(
                            profileKey: assignment.profile.key, profileSource: assignment.profile.source,
                            profileVersion: assignment.profile.sourceVersion, focalMM: focal ?? assignment.shot.focalMM ?? option.focalRange?.lowerBound ?? 50,
                            defaultFNumber: fNumber ?? assignment.shot.fNumber
                        )
                    )
                    let rules = await resolver.rules()
                    try await resolver.saveRules(try LensRules(rules: rules.rules + [rule]))
                    self.ledger?.record("lensRule", ["action": "create", "rule": rule.id, "profile": assignment.profile.key,
                                                     "fNumber": rule.assignment.defaultFNumber ?? 0, "count": rules.rules.count + 1])
                    let applied = await self.resolve(.rule(id: rule.id))
                    if let patch = LensCommands.patch(for: applied ?? .notAssigned(.noProfile), source: source) { self.submit(patch, cause: "rule") }
                } catch {
                    self.note = "The lens rule could not be saved: \((error as? PhotoError)?.safeDiagnostic ?? "unknown error")"
                    NSSound.beep()
                }
            }
        }
    }

    // MARK: Import LCP…

    /// Import LCP…: an open panel for `.lcp` files or folders, pre-navigated (presentation only;
    /// nothing is read until the user confirms) to the bookmarked last folder, else the user's own
    /// Camera Raw LensProfiles folder when it has profiles, else the system one (U-3, ADR-054 item 4).
    /// The Import LCP… panel's configuration: `.lcp` files or folders. Lease 12 round 3 (orchestrator 2026-11-08, INDEX 162):
    /// the content types allowed `.lcp` only, which made a folder unchoosable (selected, but Import stayed disabled)
    /// although the panel offers folders; folders (`public.folder`) are allowed too.
    static func makeImportPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.identifier = NSUserInterfaceItemIdentifier("develop.lens.importPanel")
        panel.title = "Import Lens Profiles"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = importContentTypes
        panel.message = "Choose Adobe lens profiles (.lcp) or folders. They are copied into TruongRoom for use on this Mac only."
        panel.prompt = "Import"
        return panel
    }

    /// `.lcp` files and folders.
    static var importContentTypes: [UTType] { [UTType(filenameExtension: "lcp"), .folder].compactMap { $0 } }

    func importLCP(window: NSWindow?) {
        guard let resolver else { return NSSound.beep() }
        let panel = Self.makeImportPanel()
        UITestPanels.prepare(panel, start: initialImportFolder())
        let handle: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, UITestPanels.accepts(panel.urls) else { return }
            let urls = panel.urls
            self.rememberImportSelection(urls)
            Task { [weak self] in
                let report = await resolver.importProfiles(from: urls)
                guard let self else { return }
                self.importReport = report
                self.ledger?.record("lcpImport", [
                    "imported": report.importedCount, "duplicates": report.duplicateCount, "rejected": report.rejectedCount,
                    "items": report.items.map { item -> String in
                        switch item.outcome {
                        case .imported(let entry): "imported:\(entry.sha256)"
                        case .duplicate(let sha256): "duplicate:\(sha256)"
                        case .rejected(let reason, _): "rejected:\(reason.rawValue)"
                        }
                    }.joined(separator: "\n"),
                ])
                self.lastRequest = nil
                self.refreshIfChanged()
            }
        }
        if let window {
            panel.beginSheetModal(for: window) { response in MainActor.assumeIsolated { handle(response) } }
        } else {
            handle(panel.runModal())
        }
    }

    /// ADR-129 (S17b test03): remembers where the next Import LCP… panel opens, as a **plain path** (the chosen folder, or
    /// a chosen file's parent). The open panel granted only what the user chose, never a file's parent folder: a
    /// security-scoped bookmark of that folder waited on tccd's Desktop-access prompt on the main actor and froze the UI.
    /// Nothing is bookmarked (``folderBookmarks`` is never called on this path) and no file-system call is made; a
    /// bookmark stored by an earlier build is dropped, never resolved.
    func rememberImportSelection(_ urls: [URL]) {
        guard let first = urls.first else { return }
        let folder = first.hasDirectoryPath ? first : first.deletingLastPathComponent()
        preferences.set(folder.path(percentEncoded: false), forKey: Self.importFolderPathKey)
        preferences.removeObject(forKey: Self.importFolderKey)
    }

    /// The folder the panel opens at (presentation only: the panel is out of process, so a plain path never prompts).
    func initialImportFolder() -> URL? {
        if let path = preferences.string(forKey: Self.importFolderPathKey), !path.isEmpty {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        let fileManager = FileManager.default
        let user = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "Adobe/CameraRaw/LensProfiles/1.0", directoryHint: .isDirectory)
        if let user, let contents = try? fileManager.contentsOfDirectory(atPath: user.path(percentEncoded: false)), !contents.isEmpty {
            return user
        }
        let system = URL(filePath: "/Library/Application Support/Adobe/CameraRaw/LensProfiles/1.0", directoryHint: .isDirectory)
        return fileManager.fileExists(atPath: system.path(percentEncoded: false)) ? system : nil
    }

    // MARK: ADR-142: Settings ▸ Lens Profiles

    /// Opens Settings ▸ Lens Profiles (set by the composition root).
    @ObservationIgnored var openLensProfiles: (() -> Void)?

    /// ADR-142 item 1: the link is shown when the photo's lens has only a Lensfun profile or none (no imported
    /// Adobe profile is selected or assigned).
    var showsLensProfilesLink: Bool {
        guard hasPhoto, openLensProfiles != nil else { return false }
        if profile.profile?.source == .userLCP { return false }
        if profile.profile == nil, report?.outcome.selected?.sourceKind == .userLCP { return false }
        return true
    }

    /// Imported profiles changed (Settings ▸ Lens Profiles imported or removed some): the status is read again.
    func importedProfilesChanged() {
        lastRequest = nil
        refreshIfChanged()
    }

    // MARK: Lens rules

    func openRules() {
        guard let resolver else { return NSSound.beep() }
        let editor = LensRulesEditorModel(resolver: resolver, ledger: ledger)
        rulesSheet = editor
        editor.load()
    }
}

/// The security-scoped bookmark calls Import LCP… could make (ADR-129, S17b test03).
protocol ImportFolderBookmarking: Sendable {
    func bookmark(_ url: URL) throws -> Data
    func resolve(_ data: Data) throws -> URL
}

struct SystemImportFolderBookmarking: ImportFolderBookmarking {
    func bookmark(_ url: URL) throws -> Data {
        try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func resolve(_ data: Data) throws -> URL {
        var stale = false
        return try URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
    }
}

/// Where an assignment applies (S17 brief section 9 item 4).
enum LensAssignScope: String, CaseIterable, Identifiable {
    case thisPhoto
    case selected
    case createRule

    var id: String { rawValue }
}

/// The Lens Corrections section of Develop's right column (after Detail, before Transform;
/// document 33). S17b: Enable Profile Corrections, the profile's Distortion and Vignetting
/// amounts, the per-photo aperture of a lens without lens data, the Manual tab (Distortion,
/// Vignetting, Midpoint), Assign Lens…, Import LCP…, Manage Lens Rules…, and the per-component
/// status rows (who corrects each component, and under which label).
struct LensCorrectionsPanel: View {
    let model: LensPanelModel
    let develop: DevelopController
    @State private var showDetails = false
    @State private var pending: LensCandidate?
    @State private var apertureText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                PanelSectionHeader(title: "Lens Corrections")
                setupMenu
            }
            VStack(alignment: .leading, spacing: 5) {
                if !model.hasPhoto {
                    note(LensStatusText.noPhoto, identifier: "develop.lens.note")
                } else if let report = model.report {
                    content(report)
                } else {
                    note(LensStatusText.reading, identifier: "develop.lens.note")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.lens")
        .accessibilityLabel("Lens Corrections")
        .alert(
            pending.map(LensStatusText.confirmationTitle) ?? "",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            presenting: pending
        ) { candidate in
            Button(LensStatusText.confirmButton) {
                model.confirm(candidate)
                pending = nil
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: { candidate in
            Text(LensStatusText.confirmationMessage(candidate, cameraMount: model.report?.cameraMount))
        }
        .sheet(item: Binding(get: { model.assignSheet }, set: { model.assignSheet = $0 })) { sheet in
            AssignLensSheet(model: sheet)
        }
        .sheet(item: Binding(get: { model.rulesSheet }, set: { model.rulesSheet = $0 })) { editor in
            LensRulesEditor(model: editor)
        }
        .sheet(isPresented: Binding(get: { model.importReport != nil }, set: { if !$0 { model.importReport = nil } })) {
            if let report = model.importReport { LCPImportReportView(report: report) { model.importReport = nil } }
        }
    }

    /// Setup: Auto | Rule | Manual (shows how the lens was chosen) and the lens commands.
    private var setupMenu: some View {
        Menu("Setup: \(model.profile.profile == nil ? "Auto" : model.profile.selection.mode.displayName)") {
            Button("Apply Lens Defaults") { model.applyDefaults() }
                .accessibilityIdentifier("develop.lens.applyDefaults")
            Button("Assign Lens…") { model.openAssignSheet() }
                .accessibilityIdentifier("develop.lens.assignMenu")
            Button("Update Lens Correction to Current Database") { model.updateFromDatabase() }
                .disabled(model.profile.profile == nil)
            Button("Remove Lens Profile") { model.removeProfile() }
                .disabled(model.profile.profile == nil)
                .accessibilityIdentifier("develop.lens.removeProfile")
            Divider()
            Button("Import LCP…") { model.importLCP(window: NSApp.keyWindow) }
            Button("Lens Profiles…") { model.openLensProfiles?() }
                .disabled(model.openLensProfiles == nil)
            Button("Manage Lens Rules…") { model.openRules() }
                .accessibilityIdentifier("develop.lens.manageRules")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(Theme.secondaryFont)
        .padding(.trailing, 12)
        .accessibilityIdentifier("develop.lens.setup")
        .accessibilityValue(model.profile.selection.mode.rawValue)
    }

    @ViewBuilder
    private func content(_ report: LensCorrectionReport) -> some View {
        Toggle("Enable Profile Corrections", isOn: Binding(get: { model.profile.enabled }, set: { model.setEnabled($0) }))
            .toggleStyle(.checkbox)
            .font(Theme.secondaryFont)
            .help(model.commandBlockedReason ?? "Corrects distortion, vignetting and chromatic aberration with the photo's lens profile (unqualified until measured).")
            .accessibilityIdentifier("develop.lens.enable")
            .accessibilityValue(model.profile.enabled ? "on" : "off")
        // ADR-101: Lightroom's "built-in lens profile" note sits under the switch; no Off switch (ADR-101.3).
        if let line = model.builtInLine {
            row("Built-in", line, identifier: "develop.lens.builtIn", value: model.builtInValue)
        }
        row("Lens", model.profile.profile != nil ? LensStatusText.assignmentLabels(model.profile) : LensStatusText.lensLine(report),
            identifier: "develop.lens.lens", value: LensStatusText.lensValue(report))
        if let line = LensStatusText.assignedProfileLine(model.profile) ?? LensStatusText.profileLine(report) {
            row("Profile", line, identifier: "develop.lens.profile", value: model.profile.profile?.key ?? report.outcome.selected?.id ?? "")
        }
        // ADR-142 item 9: an imported Adobe profile passed over (no usable model for this photo), with the source in use.
        if let note = LensStatusText.notesLine(report) {
            row("Note", note, identifier: "develop.lens.note", value: note)
        }
        HStack(spacing: 8) {
            Button("Assign Lens…") { model.openAssignSheet() }
                .accessibilityIdentifier("develop.lens.assign")
            Button("Import LCP…") { model.importLCP(window: NSApp.keyWindow) }
                .accessibilityIdentifier("develop.lens.importLCP")
            // ADR-142 item 1: where Adobe's own profiles are found and imported.
            if model.showsLensProfilesLink {
                Button("Lens Profiles…") { model.openLensProfiles?() }
                    .help("Settings ▸ Lens Profiles: find Adobe's lens profiles on this Mac (used instead of Lensfun for the same camera make and lens)")
                    .accessibilityIdentifier("develop.lens.lensProfiles")
            }
            Spacer(minLength: 0)
        }
        .controlSize(.small)
        .padding(.leading, Self.labelWidth + 6)
        if model.profile.profile != nil {
            HStack(spacing: 6) {
                Text(LensStatusText.apertureLine(model.profile.shot))
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("develop.lens.apertureLine")
                    .accessibilityValue(model.profile.shot.fNumber.map { String($0) } ?? "none")
                TextField("f/", text: $apertureText)
                    .frame(width: 54)
                    .onSubmit { model.setAperture(apertureText) }
                    .help("Type the aperture this photo was taken at (for example 1.2). Vignetting is re-resolved for it.")
                    .accessibilityIdentifier("develop.lens.aperture")
            }
            .padding(.leading, Self.labelWidth + 6)
        }
        if case .candidatesNeedConfirmation(let candidates) = report.outcome, model.profile.profile == nil {
            ForEach(Array(candidates.prefix(4).enumerated()), id: \.element.id) { index, candidate in
                VStack(alignment: .leading, spacing: 3) {
                    Text(LensStatusText.candidateLine(candidate, cameraMount: report.cameraMount))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("develop.lens.candidate.\(index)")
                        .accessibilityValue(candidate.id)
                    Button(LensStatusText.confirmButton + "…") { pending = candidate }
                        .disabled(!candidate.cropUsable)
                        .accessibilityIdentifier("develop.lens.confirm.\(index)")
                }
                .padding(.leading, Self.labelWidth + 6)
            }
        }
        if case .confirmed(let candidate) = report.outcome {
            Button(LensStatusText.revokeButton) { model.revoke(candidate) }
                .accessibilityIdentifier("develop.lens.revoke")
                .padding(.leading, Self.labelWidth + 6)
        }
        ForEach(report.components, id: \.component) { status in
            row(
                Self.shortName(status.component), LensStatusText.componentLine(status),
                identifier: "develop.lens.status.\(Self.identifierName(status.component))", value: LensStatusText.componentValue(status),
                emphasized: status.labels.contains(.disputed)
            )
        }
        // S17c: Remove Chromatic Aberration (Lightroom's checkbox; the CA row above says what it does).
        Toggle("Remove Chromatic Aberration", isOn: Binding(get: { model.caAuto.enabled }, set: { model.setRemoveChromaticAberration($0) }))
            .toggleStyle(.checkbox)
            .font(Theme.secondaryFont)
            .help(LensStatusText.removeCAHelp)
            .accessibilityIdentifier("develop.lens.removeCA")
            .accessibilityValue(AutoCARowState.of(model.caAuto, runtimeEstimate: model.autoCAEstimate).token)
        ForEach(DevelopControl.lensProfileRows, id: \.self) { control in
            HostedAppKitView(view: develop.row(for: control))
                .frame(height: SliderRowView.rowHeight)
        }
        Toggle("Constrain Crop", isOn: Binding(get: { develop.constrainCrop }, set: { develop.setConstrainCrop($0, source: "lensPanel") }))
            .toggleStyle(.checkbox)
            .font(Theme.secondaryFont)
            .help("The same per-photo setting as the crop tool's Constrain to Image and Transform's Constrain Crop: on, the crop shrinks to keep the white fill out after a distortion correction.")
            .accessibilityIdentifier("develop.lens.constrain")
            .accessibilityValue(develop.constrainCrop ? "on" : "off")
        LensManualGroup(expanded: Binding(get: { model.manualExpanded }, set: { model.manualExpanded = $0 })) {
            ForEach(DevelopControl.lensManualRows, id: \.self) { control in
                HostedAppKitView(view: develop.row(for: control))
                    .frame(height: SliderRowView.rowHeight)
            }
            // S17d: Defringe sits in the Manual tab, as in Lightroom Classic: the fringe color
            // selector, then Purple (Amount, Hue) and Green (Amount, Hue). A candidate formula
            // until E-DF: the rows' help text and the Details popover say so (as the vignetting
            // route's "provisional" line does). ADR-096: E-DF failed, so the group is not shown while
            // Defringe is inert until R1 (`DefringeAvailability.isEnabled`).
            if DefringeControls.isShown {
                HStack(spacing: 6) {
                    Text(DefringeControls.title).font(Theme.secondaryFont).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Toggle(isOn: Binding(get: { develop.fringeSelectorActive }, set: { _ in develop.toggleFringeSelector(source: "button") })) {
                        Image(systemName: "eyedropper")
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help(develop.fringeSelectorDisabledReason ?? DefringeControls.eyedropperHelp)
                    .accessibilityIdentifier("develop.defringe.selector")
                    .accessibilityLabel(DefringeControls.eyedropperTitle)
                    .accessibilityValue(develop.fringeSelectorActive ? "on" : "off")
                }
                .padding(.top, 4)
                ForEach(DevelopControl.shownDefringeRows, id: \.self) { control in
                    HostedAppKitView(view: develop.row(for: control))
                        .frame(height: SliderRowView.rowHeight)
                }
            }
        }
        let message = model.note.isEmpty ? develop.lensNote : model.note
        if !message.isEmpty { note(message, identifier: "develop.lens.message") }
        if model.profile.profile == nil, report.outcome.selected != nil {
            note(LensStatusText.defaultsNote, identifier: "develop.lens.defaultsNote")
        }
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            note(LensStatusText.statusOnlyNote, identifier: "develop.lens.note")
            Spacer(minLength: 0)
            Button("Details") { showDetails.toggle() }
                .buttonStyle(.link)
                .accessibilityIdentifier("develop.lens.details")
                .popover(isPresented: $showDetails) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            // S17c: the automatic CA estimate's line follows the profile details.
                            let caLine = LensStatusText.autoCADetails(AutoCARowState.of(model.caAuto, runtimeEstimate: model.autoCAEstimate))
                            // S17d: the Defringe line (its numbers, and that the formula is a candidate) follows it.
                            // ADR-096: while Defringe is inert, a line only for a photo whose recipe holds Defringe
                            // values (they are kept and not applied).
                            let defringeLines = DefringeControls.detailsLines(develop.defringeValues)
                            ForEach(Array((LensStatusText.details(report) + [caLine] + defringeLines).enumerated()), id: \.offset) { _, line in
                                Text(line).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(width: 560, height: 360)
                    .accessibilityIdentifier("develop.lens.detailsPopover")
                }
        }
    }

    private static let labelWidth: CGFloat = 78

    private static func shortName(_ component: LensComponent) -> String {
        switch component {
        case .distortion: "Distortion"
        case .vignetting: "Vignetting"
        case .chromaticAberration: "Chromatic ab."
        }
    }

    private static func identifierName(_ component: LensComponent) -> String {
        switch component {
        case .distortion: "distortion"
        case .vignetting: "vignetting"
        case .chromaticAberration: "ca"
        }
    }

    /// A label and its wrapped text as one accessibility element: the label is the visible
    /// line, the value is the machine-readable status the real-use checks read.
    private func row(_ label: String, _ text: String, identifier: String, value: String, emphasized: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: Self.labelWidth, alignment: .leading)
            Text(text)
                .foregroundStyle(emphasized ? Color.orange : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(Theme.secondaryFont)
        .accessibilityElement(children: .ignore)
        // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel("\(label): \(text)")
        .accessibilityValue(value)
    }

    private func note(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(Theme.secondaryFont)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }
}

extension SliderRowConfiguration {
    /// One Lens Corrections row (S17b; Lightroom's labels and ranges, FT-171…176): the profile
    /// amounts 0…200 (default 100), the Manual tab's Distortion and Vignetting −100…+100 and Midpoint
    /// 0…100 (default 50). Accessibility identifier `develop.<controlID>` (`develop.lens.distortionScale`).
    /// No Option diagnostic (document 28 defines none; a grid shows while dragging). S17d: the six
    /// Defringe rows (`develop.defringe.purpleAmount`, …) with their Option view (the selection field).
    static func lens(_ control: DevelopControl) -> SliderRowConfiguration {
        let (label, minimum, maximum, defaultValue): (String, Int, Int, Int) = switch control {
        case .lensScale(let field): (field.label, LensScaleField.range.lowerBound, LensScaleField.range.upperBound, LensScaleField.defaultValue)
        case .lensManual(let field): (field.label, field.range.lowerBound, field.range.upperBound, field.defaultValue)
        // S17d: a Defringe row (Lightroom's ranges, FT-186…191: Amount 0…20, a hue endpoint 0…100).
        case .defringe(let field): (field.label, field.range.lowerBound, field.range.upperBound, field.defaultValue)
        default: (control.label, 0, 100, 0)
        }
        var step = LensControls.keyboardStep
        if case .defringe(let field) = control { step = field.keyboardStep }
        var configuration = SliderRowConfiguration(
            controlID: control.controlID, label: label, minimum: minimum, maximum: maximum, defaultValue: defaultValue, step: step, fineStep: 1, unit: "",
            format: { LensControls.displayText(control, $0) }, parse: { LensControls.parse($0) }
        )
        // ADR-085 / ADR-098 results item 1: Shift on the selected row. The profile and Manual rows step 5 and 20
        // (`LensControls.largeKeyboardStep`); a Defringe row takes `DefringeField.largeKeyboardStep`. Lightroom's 4× on a
        // 5-unit row, not observed on Lens Corrections (unverified). The row takes `.plusMinusWhenSelected` with every lens
        // row in DevelopController.
        configuration.largeStep = LensControls.largeKeyboardStep
        if case .defringe(let field) = control { configuration.largeStep = field.largeKeyboardStep }
        // S17d (document 28): the Defringe rows have an Option view (the selection of the row's colour);
        // the other lens rows have none.
        configuration.hasDiagnostic = control.defringeDiagnostic != nil
        // A Defringe row's visible label is already its full name ("Purple Hue Lo", "Purple Hue Hi"): no
        // `fullLabel`. (The history label "Purple Hue" is shared by the two endpoints, so as a full name it
        // would give two rows the same accessibility label and the same Reset item.)
        if case .lensManual(let field) = control {
            configuration.fullLabel = field.historyLabel
        } else if case .lensScale(let field) = control {
            configuration.fullLabel = field.historyLabel
        }
        return configuration
    }

    static func lensToolTip(_ control: DevelopControl) -> String {
        switch control {
        case .lensScale:
            "The profile's correction strength (100 = as calibrated, 0 = off, 200 = double). Drag, or click the row and press + or −. Double-click to reset."
        case .lensManual(.distortion):
            "Manual distortion: positive corrects barrel, negative pincushion (candidate formula; not checked against Lightroom)."
        case .lensManual(.vignettingAmount):
            "Manual lens vignetting: positive brightens the corners (candidate formula; not checked against Lightroom)."
        case .lensManual(.vignettingMidpoint):
            "Where the manual vignetting correction starts (candidate formula)."
        case .defringe(let field):
            DefringeControls.toolTip(field)
        default:
            ""
        }
    }
}

/// The Manual disclosure group of Lens Corrections (S17b).
///
/// Lease 12 round 3 (orchestrator 2026-11-08, INDEX 144/145): on macOS 27 a DisclosureGroup's own accessibility identifier
/// replaced the identifier of every element in its content: all of the Manual rows read `develop.lens.manual`, so
/// `develop.lens.manualDistortion` never existed with the group open (as the Lightroom history group's rows, S23c C2). The
/// rows sit in one `.contain` element; that element then carries the group's identifier, and the rows keep their own.
/// The 8 pt spacing is the group's observed row spacing.
struct LensManualGroup<Rows: View>: View {
    @Binding var expanded: Bool
    @ViewBuilder let rows: Rows

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                rows
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("develop.lens.manual.rows")
        } label: {
            Text("Manual").font(Theme.secondaryFont)
        }
        .accessibilityIdentifier("develop.lens.manual")
    }
}
