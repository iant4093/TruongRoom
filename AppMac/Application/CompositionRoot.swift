import CoreGraphics
import Foundation
import os
import PhotoApplication
import PhotoCatalog
import PhotoContracts
import PhotoDomain
import PhotoFiles
import PhotoImaging
import PhotoInterchange
import Security

/// Wires concrete services and owns UI state (document 25). This is the only AppMac file
/// that imports the concrete PhotoFiles, PhotoCatalog, PhotoImaging and PhotoInterchange targets; everything
/// else talks to them through PhotoContracts protocols, PhotoApplication use cases or the
/// closures created here. No AppMac file imports GRDB or ImageIO, or contains SQL
/// (enforced by Scripts/verify-dependencies.sh).
@MainActor
final class CompositionRoot {
    static let uiTestSuitePrefix = "app.truongroom.TruongRoom.uitest-"

    let buildIdentity: BuildIdentity
    let workspaceController: WorkspaceController
    let catalogController: CatalogController
    let libraryController: LibraryController
    let importController: ImportController
    let developController: DevelopController
    /// S20d: the Library loupe (`E`, Space; `G` back) on its own photo viewer.
    let loupeController: LibraryLoupeController
    /// S05: the durable command path (Saving…/Saved, undo/redo, checkpoints, launch recovery).
    let editController: DurableEditController
    /// S05a: flags, ratings and color labels from keys and the Photo menu.
    let metadataController: PhotoMetadataController
    /// S04b: Photo ▸ Develop Settings ▸ "Update to Current Apple RAW Decoder…" (Develop and Library).
    let decoderUpgradeController: DecoderUpgradeController
    /// S19c: the Library right panel's Keywording, Keyword List and Metadata sections.
    let metadataPanel: MetadataPanelController
    /// S05b: catalog backups (status, banner, automatic runs, storage cleanup).
    let backupScheduler: BackupScheduler
    /// S05b: backup settings, restore wizard, migration prompt and Optimize Catalog Storage….
    let backupUI: BackupUIController
    /// S06: the Export workspace (draft, settings, queue) and its job runner.
    let exportController: ExportController
    /// S07: the one scheduling policy (heavy lease, fairness, holds, pressure, estimates).
    let scheduler: WorkScheduler
    /// S07: background preview building (Library footer, Photo ▸ Build Previews; ADR-044).
    let previewController: PreviewBuildController
    /// S07: test-only labels (simulated memory pressure).
    let diagnostics: DiagnosticsStatus
    /// S16: Library ⌘[ / ⌘] and Photo ▸ Flip on the selection. Its batch path is S20a's develop
    /// batches: the edit controller conforms to the recipe-batch seam (INT-2; one Library undo step
    /// per batch).
    let libraryTurns: LibraryRotateCommand
    /// S17a: lens identity and per-component correction status from the bundled lens database.
    let lensService: any LensProfileService
    /// S17b: Apply Lens Defaults / Update Lens Corrections over a frozen selection (and new imports).
    let lensBatchJob: LensDefaultsBatchJob
    /// S18b: Apply Camera Default to Selected (the camera part of the import-defaults step runs in
    /// `lensBatchJob`'s single `develop.importDefaults` step; batch B1-J).
    let cameraDefaultsJob: CameraDefaultsBatchJob
    /// S18b: Settings ▸ Camera Defaults (the app-wide per-camera default look).
    let cameraDefaultsUI: CameraDefaultsPaneController
    /// ADR-142: Settings ▸ Lens Profiles (find Adobe's lens profiles on this Mac, import, remove).
    let lensProfilesUI: LensProfilesPaneController
    /// S19b: the Library's sources (Catalog, Folders, Collections), their commands and the one
    /// Library undo list.
    let sourcesController: SourcesPanelController
    /// S20a: per-photo Auto Tone over a selection (unavailable until an Auto provider is registered).
    let autoToneJob: AutoToneBatchJob
    /// S20a: Copy / Paste / Sync / Reset / Auto Tone (each photo), their sheets, bar and report.
    let syncController: SyncSettingsController
    /// S22a: the Presets section of Develop's left panel (import, list, hover preview, apply, reports).
    let presetsPanel: PresetsPanelController
    /// S22c: New Preset… (⌘⇧N), Update with Current Settings… and Export… of develop presets.
    let presetDialogs: PresetDialogsController
    // rule-7e-lightroom-begin (Lightroom wiring: checked by Scripts/verify-dependencies.sh rule 7e)
    /// S23a: File ▸ Import Lightroom Catalog… (the read-only import preview).
    let lightroomImport: LightroomImportPreviewController
    /// S19d: Synchronize Folder… (Folders context menu and Library menu).
    let syncDialog: SyncDialogController
    /// S23b: the Lightroom import itself (progress, report, cancel, resume; ADR-050).
    let lightroomImporter: LightroomImportController
    /// S23c: File ▸ Lightroom Imports… and Photo ▸ Locate Original… (relink; Remove Imported Photos…).
    let locateOriginal: LocateOriginalController
    // rule-7e-lightroom-end
    let preferences: any PreferenceStore
    private var memorySource: SystemMemoryPressureSource?
    private var commandInbox: UITestCommandInbox?
    private var metricsSampler: AppMetricsSampler?
    private var schedulerSink: SchedulerJSONLSink?

    /// UI preferences normally live in the standard defaults. Automated real-use runs pass
    /// `-TRPreferencesSuite app.truongroom.TruongRoom.uitest-<run>` so they never read or
    /// change the real app's preferences (Open Recent, last folder, workspace); only suite
    /// names with that prefix are accepted.
    static func launchPreferences() -> any PreferenceStore {
        if let suite = uiTestSuite, let defaults = UserDefaults(suiteName: suite) {
            return defaults
        }
        return UserDefaults.standard
    }

    /// S18a (ADR-083 item 2): the synthetic test-look folder of a real-use run. Honoured **only**
    /// under the UI-test guard (a `…uitest-…` preferences suite) together with the launch argument
    /// `-TRCameraLookTestDirectory <path>`; nil for every normal launch, whatever its arguments say.
    /// Looks from it are labelled "(synthetic)", never qualified and never bundled.
    static func cameraLookTestDirectory(uiTestSuite: String? = CompositionRoot.uiTestSuite,
                                        argument: String? = LaunchArguments.current.string(forKey: "TRCameraLookTestDirectory")) -> URL? {
        guard uiTestSuite != nil, let argument, argument.hasPrefix("/"), !argument.contains("/../") else { return nil }
        return URL(fileURLWithPath: argument, isDirectory: true)
    }

    /// The run-scoped UI-test suite name, when this launch is an automated run. Read from the
    /// launch arguments only (B1-A review item 9): a value left in the persistent preferences never
    /// arms the guard.
    static var uiTestSuite: String? {
        guard let suite = LaunchArguments.current.string(forKey: "TRPreferencesSuite"), suite.hasPrefix(uiTestSuitePrefix),
              suite.count > uiTestSuitePrefix.count
        else { return nil }
        return suite
    }

    /// The rendered-preview cache folder in the app's Caches directory (document 34):
    /// `previews-v1`, or `previews-uitest-<run>` under the UI-test guard so automated runs
    /// start truly cold and never touch the real cache (S04 brief 3.2).
    static func previewCacheRoot() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        if let suite = uiTestSuite {
            let run = String(suite.dropFirst(uiTestSuitePrefix.count))
                .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            return caches.appending(path: "previews-uitest-\(run)", directoryHint: .isDirectory)
        }
        return caches.appending(path: "previews-v1", directoryHint: .isDirectory)
    }

    /// S17c: the Caches folder of automatic lateral-CA estimates (reconstructible; a UI-test run has
    /// its own, next to its previews, so a run never reads another run's estimates).
    static func autoCACacheRoot() -> URL {
        previewCacheRoot().deletingLastPathComponent()
            .appending(path: previewCacheRoot().lastPathComponent.replacingOccurrences(of: "previews", with: "auto-ca"), directoryHint: .isDirectory)
    }

    /// S05 (brief C5-5): the mount point of this UI-test run's disposable disk image, which may
    /// hold a writable catalog for the real ENOSPC scenario. Only under the UI-test guard, only
    /// `…/TestWork/…/ui-runs/<run>/full-mnt` of this run (`-TRUITestCatalogImageMount <path>`).
    static func uiTestDiskImageMount() -> URL? {
        guard let suite = uiTestSuite else { return nil }
        let run = String(suite.dropFirst(uiTestSuitePrefix.count))
        return CatalogLocationPolicy.uiTestDiskImageMountPoint(
            LaunchArguments.current.string(forKey: "TRUITestCatalogImageMount"), runName: run
        )
    }

    /// The one suite that is not a run of a test: the user's alpha demo (ADR-153 item 10). Its root is
    /// the user's demo folder, so no run name is demanded of it.
    static let alphaDemoSuite = uiTestSuitePrefix + "alphademo"
    static let catalogRootKey = "TRUITestCatalogRoot"
    static let backupVolumeKey = "TRUITestBackupVolume"
    static let backupVolumeUUIDKey = "TRUITestBackupVolumeUUID"

    /// ADR-153 items 1 and 6: in a UI-test run catalogs, import sources and every destination must lie
    /// strictly inside the folder given by `-TRUITestCatalogRoot <resolved absolute path>`; without it, or
    /// with an unusable one, every location is refused. The root's last component must be the run's name:
    /// what follows `…uitest-` in the suite's name (the suites use the run folder's name). Only the alpha
    /// demo's suite is exempt. Backup destinations and restore sources may also be on the run's own image,
    /// named by `-TRUITestBackupVolume /Volumes/<name>` and `-TRUITestBackupVolumeUUID <uuid>`.
    /// Nil (no check at all) in every normal launch, whatever its arguments say.
    static func uiTestLocations(uiTestSuite: String? = CompositionRoot.uiTestSuite,
                                arguments: LaunchArguments = .current) -> UITestLocationGuard? {
        guard let suite = uiTestSuite else { return nil }
        let run = suite == alphaDemoSuite ? nil : String(suite.dropFirst(uiTestSuitePrefix.count))
        return UITestLocationGuard(
            catalogs: CatalogRootGuard(allowedRoot: arguments.string(forKey: catalogRootKey), runName: run),
            backupVolume: UITestLocationGuard.Volume(
                mountPoint: arguments.string(forKey: backupVolumeKey), uuid: arguments.string(forKey: backupVolumeUUIDKey)
            )
        )
    }

    // The file access of this launch: the plain one, or in a UI-test run the plain one behind the location check.
    static func folderFiles(_ locations: UITestLocationGuard?) -> any FolderFileAccess {
        locations.map { RootGuardedFolderFileAccess(base: FolderOperations(), locations: $0) } ?? FolderOperations()
    }

    static func sourceMetadataReader(_ locations: UITestLocationGuard?) -> any SourceMetadataReader {
        locations.map { RootGuardedSourceMetadataReader(base: ImageIOMetadataReader(), locations: $0) } ?? ImageIOMetadataReader()
    }

    static func outputMetadataReader(_ locations: UITestLocationGuard?) -> any OutputMetadataReader {
        locations.map { RootGuardedOutputMetadataReader(base: OutputMetadataBuilder(), locations: $0) } ?? OutputMetadataBuilder()
    }

    static func outputFiles(_ locations: UITestLocationGuard?) -> any OutputFileAccess {
        locations.map { RootGuardedOutputFileAccess(base: AtomicOutputWriter(), locations: $0) } ?? AtomicOutputWriter()
    }

    static func outputRoots(_ locations: UITestLocationGuard?) -> any OutputRootAccessing {
        locations.map { RootGuardedOutputRootAccess(base: OutputRootAccess(), locations: $0) } ?? OutputRootAccess()
    }

    static func backupFiles(_ locations: UITestLocationGuard?) -> any BackupDestinationAccess {
        locations.map { RootGuardedBackupDestinationAccess(base: BackupSetFiles(), locations: $0) } ?? BackupSetFiles()
    }

    /// The catalog package access of this launch: the file access itself, or in a UI-test run the file
    /// access behind the allowed-root check.
    static func catalogPackageAccess(_ files: CatalogPackageFileAccess, rootGuard: CatalogRootGuard?) -> any CatalogPackageAccess {
        guard let rootGuard else { return files }
        return RootGuardedCatalogPackageAccess(base: files, rootGuard: rootGuard)
    }

    /// S05b (C-8): `-TRBackupClockOffsetHours <h>`, honored only under the UI-test guard, shifts
    /// the clock of the backup overdue predicate and its snooze (nothing else); listed in run.json.
    static func backupClockOffset() -> TimeInterval {
        let arguments = LaunchArguments.current
        guard uiTestSuite != nil, arguments.object(forKey: "TRBackupClockOffsetHours") != nil else { return 0 }
        let hours = arguments.double(forKey: "TRBackupClockOffsetHours")
        guard hours.isFinite, abs(hours) <= 24 * 400 else { return 0 }
        return hours * 3600
    }

    /// S05b: the backup-location prompt after New Catalog (ADR-043 item 4). Always on in normal
    /// launches; under the UI-test guard it is off unless `-TRBackupPromptAtCreate YES`, so the
    /// earlier slices' scenarios (S01–S05a) keep their flow (disclosed in run.json).
    static func backupPromptAtCreate(_ defaults: any PreferenceStore) -> Bool {
        guard uiTestSuite != nil else { return true }
        return LaunchArguments.current.bool(forKey: "TRBackupPromptAtCreate")
    }

    /// S07: the `EstimateBook` mirror in Caches (reconstructible; per run under the UI-test guard,
    /// so automated runs start from the measured seeds).
    static func estimateBookURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        if let suite = uiTestSuite {
            let run = String(suite.dropFirst(uiTestSuitePrefix.count)).filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            return caches.appending(path: "scheduler-estimates-uitest-\(run).json", directoryHint: .notDirectory)
        }
        return caches.appending(path: "scheduler-estimates-v1.json", directoryHint: .notDirectory)
    }

    /// S22a (ADR-054.1): the develop preset library is shared by all catalogs, so it lives in the
    /// app's Application Support folder: `TruongRoom/DevelopPresets`. Under the UI-test guard it
    /// is `TruongRoom/uitest-<run>/DevelopPresets` (next to the run's frame ledger), so automated
    /// runs never read or change the user's own presets and the hook removes it with the run.
    ///
    /// The Debug host of the integration tests is launched by the scheme's test action with
    /// `-TRDevelopPresetsLibrary test-host` and uses `TruongRoom/test-host/DevelopPresets`, for
    /// the same reason. Only that one value is accepted; it names no path.
    static func presetLibraryRoot() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let base = support.appending(path: "TruongRoom", directoryHint: .isDirectory)
        if let suite = uiTestSuite {
            let run = String(suite.dropFirst(uiTestSuitePrefix.count)).filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            return base.appending(path: "uitest-\(run)/DevelopPresets", directoryHint: .isDirectory)
        }
        if UserDefaults.standard.string(forKey: testHostPresetLibraryKey) == testHostPresetLibraryValue {
            return base.appending(path: "\(testHostPresetLibraryValue)/DevelopPresets", directoryHint: .isDirectory)
        }
        return base.appending(path: "DevelopPresets", directoryHint: .isDirectory)
    }

    static let testHostPresetLibraryKey = "TRDevelopPresetsLibrary"
    static let testHostPresetLibraryValue = "test-host"

    // rule-7e-lightroom-begin
    /// S23a: where a Lightroom preview stages its private copy of the chosen catalog: the app's
    /// Caches (never the Lightroom catalog's folder, never a TruongRoom catalog: the preview
    /// writes to neither). Per run under the UI-test guard.
    /// ADR-129 item 6(g): folders the app's own entitlements cover without a consent prompt, read from the running app's
    /// entitlements: `~/Pictures` (the account's home, not the container) with `com.apple.security.assets.pictures.*`.
    static func entitledRecordedPathFolders() -> [String] {
        guard let task = SecTaskCreateFromSelf(nil) else { return [] }
        func entitled(_ key: String) -> Bool { (SecTaskCopyValueForEntitlement(task, key as CFString, nil) as? Bool) == true }
        guard entitled("com.apple.security.assets.pictures.read-write") || entitled("com.apple.security.assets.pictures.read-only"),
              let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return [] }
        return [String(cString: directory) + "/Pictures"]
    }

    /// ADR-129 item 6(g) diagnostics: the folder phase's root decisions into the UI-test ledger (neutral classes only).
    static func previewProbeObserver(_ ledger: FrameLedger?) -> (@Sendable (String, String) -> Void)? {
        guard let ledger else { return nil }
        return { decision, probeClass in ledger.record("lrPreviewProbe", ["decision": decision, "class": probeClass]) }
    }

    /// The Lightroom source access of this launch, or in a UI-test run that access behind the location check (ADR-153 item 6).
    static func lightroomStaging(_ staging: LightroomStaging, _ locations: UITestLocationGuard?) -> any LightroomSourceStaging {
        locations.map { RootGuardedLightroomStaging(base: staging, locations: $0) } ?? staging
    }

    static func lightroomMediaFiles(_ locations: UITestLocationGuard?) -> any LightroomMediaFiles {
        locations.map { RootGuardedLightroomMediaFiles(base: LightroomSideFiles(), locations: $0) } ?? LightroomSideFiles()
    }

    static func lightroomStagingRoot() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        if let suite = uiTestSuite {
            let run = String(suite.dropFirst(uiTestSuitePrefix.count)).filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            return caches.appending(path: "lightroom-staging-uitest-\(run)", directoryHint: .isDirectory)
        }
        return caches.appending(path: "lightroom-staging", directoryHint: .isDirectory)
    }
    // rule-7e-lightroom-end

    /// S07 (ADR-044 item 1): rendered previews are always built in the background after import.
    /// Under the UI-test guard only, the earlier slices' scenarios keep their flow (camera previews
    /// until Develop renders) unless `-TRBackgroundPreviews YES` (S07's suite passes it); disclosed
    /// in run.json, as `-TRBackupPromptAtCreate` is for S05b.
    static func backgroundPreviewsEnabled() -> Bool {
        guard uiTestSuite != nil else { return true }
        return LaunchArguments.current.bool(forKey: "TRBackgroundPreviews")
    }

    /// S21d (ADR-052 item 3): the global export preset folder,
    /// `Application Support/TruongRoom/Export/Presets`, shared by every catalog. Automated runs
    /// never read or change the user's presets (the ADR-059 rule for develop presets): under the
    /// UI-test guard the run's own `TruongRoom/uitest-<run>/Export/Presets` (the hook reaches it in
    /// the app container and removes it with the run); the integration-test host launched with
    /// `-TRExportPresetsLibrary test-host` uses `TruongRoom/test-host/ExportPresets`. Only that one
    /// value is accepted; it names no path. Rehearsal (orchestrator rule): the export root is S21c's
    /// one `ExportSupportFolder` (watermarks, assets and presets under the same folder).
    static func exportPresetsFolder() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        if uiTestSuite == nil, UserDefaults.standard.string(forKey: "TRExportPresetsLibrary") == "test-host" {
            return support.appending(path: "TruongRoom/test-host/ExportPresets", directoryHint: .isDirectory)
        }
        let run = uiTestSuite.map { String($0.dropFirst(uiTestSuitePrefix.count)) }
        return ExportSupportFolder.root(applicationSupport: support, uiTestRun: run).appending(path: "Presets", directoryHint: .isDirectory)
    }

    /// The uitest ledger fields of a preset-library event.
    nonisolated static func ledgerFields(of event: PresetLibraryEvent) -> [String: any Sendable] {
        switch event {
        case let .loaded(sequence, presets, reclassified, sweptSources, sweptStaging):
            return ["event": "loaded", "sequence": sequence, "presets": presets, "reclassified": reclassified,
                    "sweptSources": sweptSources, "sweptStaging": sweptStaging]
        case let .loadFailed(code, diagnostic):
            return ["event": "loadFailed", "code": code.rawValue, "diagnostic": diagnostic]
        case let .importPrepared(importID, units, members, registrable, rejectedUnits):
            return ["event": "importPrepared", "import": importID.description, "units": units, "members": members,
                    "registrable": registrable, "rejectedUnits": rejectedUnits]
        case let .sourcesWritten(importID, count):
            return ["event": "sourcesWritten", "import": importID.description, "count": count]
        case let .importCommitted(importID, sequence, changed, sourceHashes):
            return ["event": "importCommitted", "import": importID.description, "sequence": sequence, "changed": changed,
                    "sources": sourceHashes.map(\.hex)]
        case let .importFailed(importID, code, diagnostic):
            return ["event": "importFailed", "import": importID.description, "code": code.rawValue, "diagnostic": diagnostic]
        case .importCancelled(let importID):
            return ["event": "importCancelled", "import": importID.description]
        case let .changed(kind, presetID, sequence):
            return ["event": "changed", "change": kind, "preset": presetID.description, "sequence": sequence]
        case let .authored(kind, presetID, versionID, sourceHash, sequence):
            return ["event": "authored", "change": kind, "preset": presetID.description, "version": versionID.description,
                    "source": sourceHash.hex, "sequence": sequence]
        case let .exported(presetID, mode, verbatim, outputHash, written, omitted):
            return ["event": "exported", "preset": presetID.description, "mode": mode.rawValue, "verbatim": verbatim,
                    "output": outputHash.hex, "written": written, "omitted": omitted]
        case let .exportBlocked(presetID, omitted):
            return ["event": "exportBlocked", "preset": presetID.description, "omitted": omitted]
        }
    }

    /// Flushes the S07 diagnostics files (quit).
    func flushDiagnostics() {
        schedulerSink?.flush()
        metricsSampler?.flush()
    }

    init(bundle: Bundle = .main, defaults: any PreferenceStore = CompositionRoot.launchPreferences()) {
        preferences = defaults
        buildIdentity = RuntimeIdentityReader.read(infoDictionary: bundle.infoDictionary ?? [:])
        let workspaces = WorkspaceController(preferences: WorkspacePreferences(defaults: defaults))
        workspaceController = workspaces

        // ADR-153: nil in every normal launch.
        let ledger = FrameLedger.forUITestRun(suite: Self.uiTestSuite)
        let diagnosticsStatus = DiagnosticsStatus()
        let reportRefusal: @Sendable (String) -> Void = { [weak diagnosticsStatus] text in
            ledger?.record("uiTestLocationRefused", ["diagnostic": text])
            Task { @MainActor in diagnosticsStatus?.setRefusedLocation(text) }
        }
        let locations = Self.uiTestLocations()?.reporting(to: reportRefusal)
        UITestPanels.reportRefusal = locations == nil ? nil : reportRefusal
        let sourceAccess = SecurityScopedSourceAccess(locationGuard: locations?.backupGuard)
        let digester = SHA256ContentDigester()
        let importFiles = FileImportAccess()
        let fileAccess: any ImportFileAccess = locations.map { RootGuardedImportFileAccess(base: importFiles, locations: $0) } ?? importFiles
        // UI-test runs only (the guard above): the frame ledger, pause-only fault barriers and
        // the run's disk-image catalog allowance. A normal launch has none of them.
        let barriers = UITestFaultBarriers.fromLaunchArguments(uiTestSuite: Self.uiTestSuite, ledger: ledger)
        let imageMount = Self.uiTestDiskImageMount()
        let rootGuard = locations?.catalogs
        let locationGuard = rootGuard?.locationGuard
        let packageAccess = Self.catalogPackageAccess(
            CatalogPackageFileAccess(policy: CatalogLocationPolicy(uiTestDiskImageMountPoint: imageMount)), rootGuard: rootGuard
        )
        let sessions = CatalogSessionController(packageAccess: packageAccess, storeFactory: GRDBCatalogStoreFactory(barriers: barriers))
        // S07: the scheduler, the central memory-pressure coordinator and the shared lane F.
        let footprint = RusageFootprintReader()
        let pressure = MemoryPressureCoordinator()
        let schedulerLog = ledger.flatMap { try? SchedulerJSONLSink(folder: $0.folder) }
        let estimatesURL = Self.estimateBookURL()
        let estimates = EstimateBook(
            osBuild: OSRawIdentity.current, providerVersion: "\(CIRAWFilterProvider.identifier)|policy\(DecodeConfig.adapterPolicyVersion)",
            persisted: try? Data(contentsOf: estimatesURL), persist: { data in try? data.write(to: estimatesURL, options: .atomic) }
        )
        let workScheduler = WorkScheduler(footprint: footprint, pressure: pressure, estimates: estimates, sink: schedulerLog)
        scheduler = workScheduler
        let fileLane = FileLane(label: "app.truongroom.files", defaultClass: .fileImport)
        let experiments = LatencyExperiments.fromLaunchArguments(uiTestSuite: Self.uiTestSuite)
        diagnosticsStatus.setExperiments(experiments.names)
        diagnostics = diagnosticsStatus
        let edits = DurableEditController(services: DurableEditController.Services(
            codec: StrictRecipeCodec(), digester: digester, barriers: barriers, osRawIdentity: { OSRawIdentity.current }
        ))
        editController = edits
        libraryTurns = LibraryRotateCommand(service: edits)
        let resolver = SourceRootResolver(sessions: sessions, sourceAccess: sourceAccess)
        // Batch B1-H: the parts of the import-defaults step the settings ask for now (set below, once the
        // lens panel exists; read by the import coordinator when a job completes).
        let importDefaultsParts = OSAllocatedUnfairLock<ImportDefaultsParts?>(initialState: nil)
        let coordinator = ImportCoordinator(
            sessions: sessions, resolver: resolver,
            services: ImportCoordinator.Services(
                fileAccess: fileAccess, metadataReader: Self.sourceMetadataReader(locations),
                digester: digester, sourceAccess: sourceAccess,
                // S19d: the rename template (S21d's strict parser), the preset step's write gate,
                // the I1/I2 barriers (uitest launches only) and the provenance of the preset step.
                templateCodec: StrictExportPresetCodec(), recipeCodec: StrictRecipeCodec(), barriers: barriers,
                osRawIdentity: { OSRawIdentity.current },
                // Batch B1-H: the import-defaults step's parts, recorded with each import's completion
                // (the lens part while the preference `TRLensDefaultsAtImport` is on; S18b adds the camera part).
                importDefaults: { importDefaultsParts.withLock { $0 } }
            ),
            fileLane: fileLane, scheduler: workScheduler
        )
        let catalogs = CatalogController(
            sessions: sessions,
            sourceAccess: sourceAccess,
            recents: RecentCatalogs(defaults: defaults, sourceAccess: sourceAccess),
            panelPreferences: CatalogPanelPreferences(
                defaults: defaults, realHome: CatalogLocationPolicy.realHomeDirectory()
            ),
            locationGuard: locationGuard
        )
        catalogController = catalogs

        // S04 renderer: one Metal device and command queue, the heavy lane, the fit-surface
        // LRU and the 5 GiB HEIC disk cache. The kernel library is built by
        // Scripts/compile-metal.sh into the app's resources.
        let diskCache = RenderedPreviewDiskCache(root: Self.previewCacheRoot(), digester: digester)
        // S08: UI-test-guard switches only (the drag arm of the E-WB-DRAG measurement; the picker
        // under its acceptance run). A normal launch uses the selected arm and the picker's flag.
        let whiteBalanceOptions = WhiteBalanceTestOptions.fromLaunchArguments(uiTestSuite: Self.uiTestSuite)
        var engineConfiguration = DevelopRenderEngine.Configuration(
            kernelLibraryURL: bundle.url(forResource: "PhotoImaging", withExtension: "metallib")
        )
        if let strategy = whiteBalanceOptions.dragStrategy { engineConfiguration.providerDragStrategy = strategy }
        // S04b: a simulated OS decoder offer, under the UI-test guard only
        // (`-TRDecoderSimulation "default=9;withdraw=8"`): the real-use run's stand-in for an OS
        // update that changes a camera's default decoder. Never read in a normal launch.
        if Self.uiTestSuite != nil, let argument = LaunchArguments.current.string(forKey: "TRDecoderSimulation"),
           let simulation = DecoderOfferSimulation(argument: argument) {
            engineConfiguration.decoderOfferSimulation = simulation
        }
        // S17c: automatic CA estimates persist in the app's Caches (never authoritative).
        engineConfiguration.autoCACacheDirectory = Self.autoCACacheRoot()
        // S18a: the camera looks of this copy — the bundled manifest (empty until S18d ships a look) and,
        // under the UI-test guard only, the synthetic test-look folder (ADR-083 item 2). Verified and
        // parsed once, off the main actor, at first use.
        let cameraLookTestFolder = Self.cameraLookTestDirectory()
        let cameraLookStore = CameraLookStore(
            bundled: bundle.resourceURL.map { CameraLookStore.bundledLocation(resources: $0) },
            test: cameraLookTestFolder.map { CameraLookStore.testLocation(directory: $0) }
        )
        engineConfiguration.cameraLookStore = cameraLookStore
        let engine: DevelopRenderEngine
        do {
            engine = try DevelopRenderEngine(
                configuration: engineConfiguration,
                digester: digester, diskCache: diskCache, policy: workScheduler, footprint: footprint
            )
        } catch {
            // Apple Silicon on macOS 27 always has Metal (ADR-031); without it nothing can render.
            fatalError("TruongRoom requires Metal: \(error)")
        }
        // Isolation and jobs that do not fit yet: the same eviction as S04's admission.
        workScheduler.setEvictionHandler { engine.evictReconstructibleCaches() }
        let currentCatalogID = OSAllocatedUnfairLock<CatalogID?>(initialState: nil)

        // Grid thumbnails: a rendered preview of the saved head when the disk cache has one
        // (S04, D4-14), else the camera's embedded preview; never a full RAW decode here.
        // S19d-1: a rendered (JPEG/HEIC/TIFF/PNG) file shows ImageIO's bounded thumbnail, labeled
        // "file preview"; the reader refuses files over the pixel or memory limits before decoding.
        let previews = EmbeddedPreviewReader()
        let filePreviews = FilePreviewReader()
        let thumbnails = ThumbnailLoader(
            resolve: { root, relativePath in
                let url = try await resolver.fileURL(rootID: root, relativePath: relativePath)
                try locations?.check(url)
                return url
            },
            decode: { url, maxPixelSize in previews.embeddedPreview(at: url, maxPixelSize: maxPixelSize) },
            rendered: { sourceHash, headRecipeHash, maxPixelSize in
                engine.renderedThumbnail(
                    catalogID: currentCatalogID.withLock { $0 }, sourceHash: sourceHash, headRecipeHash: headRecipeHash,
                    maxPixelSize: maxPixelSize
                )
            },
            // S16: a cropped or turned head's camera preview, with the geometry applied
            // approximately (labeled in the cell) until its rendered thumbnail exists.
            // Rehearsal: through S19d-1's reader, so a rendered file's own preview is approximated too.
            approximate: { url, maxPixelSize, crop in
                filePreviews.preview(at: url, maxPixelSize: maxPixelSize).image.flatMap { GeometryPreviewApproximation.apply(crop, to: $0) }
            },
            labeledDecode: { url, maxPixelSize in
                let preview = filePreviews.preview(at: url, maxPixelSize: maxPixelSize)
                switch preview.kind {
                case .cameraPreview: return .cameraPreview(preview.image)
                case .filePreview: return .filePreview(preview.image)
                }
            }
        )
        // S07: both thumbnail slots busy while requests wait (Library scrolling) holds bulk work 1 s.
        thumbnails.onSlotsBusy = { workScheduler.noteInteraction(.libraryScroll) }
        // S19a: the filter bar's rule codec (strict decoder), the displayed-ID digest and the UI
        // preferences of the filter, sort and thumbnail size; `libraryQuery` ledger records in
        // uitest launches only.
        let library = LibraryController(
            sessions: sessions, thumbnails: thumbnails, preferences: defaults, ruleCodec: StrictLibraryRuleCodec(), digester: digester,
            ledger: ledger
        )
        libraryController = library
        LibraryMenuCommands.shared.attach(library: library, workspaces: workspaces)
        let imports = ImportController(coordinator: coordinator, sessions: sessions, defaults: defaults)
        importController = imports
        // S19d: the rename template parser, the import ledger records (uitest launches only) and
        // "Eject when done" (NSWorkspace; the outcome is reported, never assumed). A local, because
        // `self` cannot be read before every stored property is set.
        imports.templateCodec = StrictExportPresetCodec()
        imports.onLedger = { kind, fields in ledger?.record(kind, fields) }
        Task { await coordinator.setEjectHandler { url in await ImportController.ejectVolume(of: url) } }
        // rule-7e-lightroom-begin
        // S23a: the Lightroom import preview. It gets no catalog store, so it cannot write to a
        // TruongRoom catalog. `classifier: nil` until S22a's develop-settings classifier is
        // joined through `LightroomDevelopClassifying` (the sheet says "not evaluated").
        lightroomImport = LightroomImportPreviewController(
            scanner: LightroomPreviewScanner(services: .init(
                staging: Self.lightroomStaging(LightroomStaging(entitledFolders: Self.entitledRecordedPathFolders()), locations), sources: GRDBLightroomCatalogSourceFactory(),
                classifier: nil, stagingRoot: Self.lightroomStagingRoot(),
                // ADR-129 item 6(g): every root decision of the folder phase, as a neutral class (UI-test ledgers only).
                probeObserver: Self.previewProbeObserver(ledger)
            )),
            ledger: ledger
        )
        // S23b: the import commit. It stages its own copy into the open TruongRoom catalog's
        // `staging/` (the job resumes from it), reads it with the same hardened reader, adapts
        // develop settings with S22's classifier in state-document mode (PhotoInterchange), and
        // commits one window of ≤32 photos per transaction (barriers LR1/LR2 in uitest launches).
        // S23c: for offline originals the import also keeps Lightroom's preview (grid thumbnail) and
        // Smart Preview (proxy) when one decodes (ADR-054.2): previews.db staged and read with the
        // ADR-057 hardening, files read bounded and validated, kept as artifacts of the catalog.
        let lightroomMedia = LightroomMediaServices(
            files: Self.lightroomMediaFiles(locations), previews: GRDBLightroomPreviewsDatabaseFactory(), validator: LightroomMediaValidator(),
            decodeCheck: SmartPreviewDecodeProbe(), artifacts: { PackageArtifactStore(paths: $0) }
        )
        let lightroomCoordinator = LightroomImportCoordinator(sessions: sessions, services: LightroomImportCoordinator.Services(
            staging: Self.lightroomStaging(LightroomStaging(), locations), sources: GRDBLightroomCatalogSourceFactory(), adapter: LightroomInterchangeAdapter(),
            fileAccess: fileAccess, metadataReader: Self.sourceMetadataReader(locations), digester: digester, sourceAccess: sourceAccess,
            media: lightroomMedia, recipeCodec: StrictRecipeCodec(),
            // ADR-144 F1: the provenance recorded with a decoder pin made at import.
            osRawIdentity: { OSRawIdentity.current }
        ))
        let lightroomImporter = LightroomImportController(coordinator: lightroomCoordinator, ledger: ledger)
        self.lightroomImporter = lightroomImporter
        lightroomImport.importer = lightroomImporter
        // Follow-up round 2 (app item 1): the Library's Import panel shows the Lightroom import too (not window-modal).
        imports.lightroomImport = lightroomImporter
        // S23c: relink of offline originals (barriers LR3/LR4 in uitest launches) and the removal reads.
        let relinkCoordinator = LightroomRelinkCoordinator(sessions: sessions, services: LightroomRelinkCoordinator.Services(
            fileAccess: fileAccess, metadataReader: Self.sourceMetadataReader(locations), sourceAccess: sourceAccess
        ))
        let locateOriginal = LocateOriginalController(coordinator: relinkCoordinator, importer: lightroomCoordinator, ledger: ledger)
        self.locateOriginal = locateOriginal
        lightroomImporter.locateOriginal = locateOriginal
        // S23c: an offline Lightroom original's grid thumbnail is its kept Lightroom preview, read
        // from the open catalog's artifact store (hash-checked) and decoded off the main thread.
        let lightroomCodec = LightroomPreviewCodec()
        thumbnails.lightroomPreview = { artifact, maxPixelSize in
            guard let paths = await sessions.currentPaths else { return nil }
            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let store = PackageArtifactStore(paths: paths)
                    guard (try? store.read(hash: artifact.hash, byteLength: artifact.byteLength, codec: lightroomCodec)) != nil else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: filePreviews.preview(at: paths.promotedArtifactURL(artifact.hash), maxPixelSize: maxPixelSize).image)
                }
            }
        }
        // rule-7e-lightroom-end

        let develop = DevelopController(
            service: engine, device: engine, library: library, sessions: sessions, edits: edits,
            resolve: { root, relativePath in try await resolver.fileURL(rootID: root, relativePath: relativePath) },
            fileAccess: fileAccess, digester: digester, ledger: ledger, experiments: experiments
        )
        develop.scheduler = workScheduler
        // S09: the `J` clipping-indicator preference (per user; the UI-test suite under the guard).
        develop.preferences = defaults
        develop.whiteBalancePickerUnderTest = whiteBalanceOptions.pickerUnderTest
        // S17a: lens identity and per-component correction status from the bundled, hash-verified
        // Lensfun database (loaded off the main actor when the first photo opens in Develop, never
        // at launch). Status only: no correction is
        // applied yet. Confirmations of offered profiles are app-wide preferences (ADR-054 item 4).
        // S17b: imported Adobe LCPs and lens rules are app-wide files in Application Support
        // (ADR-054 item 4), run-scoped under the UI-test guard (`TruongRoom/uitest-<run>/…`); the user's
        // own folders are never touched by automated runs.
        let lensSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        // The integration-test host (`-TRLensLibrary test-host`, the scheme's test action) uses
        // `TruongRoom/uitest-test-host/…` so hosted tests never read or write the user's own profiles or rules.
        let lensTestHost = Self.uiTestSuite == nil && UserDefaults.standard.string(forKey: "TRLensLibrary") == "test-host"
        let lensRun = lensTestHost ? "test-host" : Self.uiTestSuite.map { String($0.dropFirst(Self.uiTestSuitePrefix.count)) }
        let lensLibrary = LensProfileLibrary(
            profiles: ImportedLensProfileStore(root: ImportedLensProfileStore.defaultRoot(applicationSupport: lensSupport, uiTestRun: lensRun)),
            rules: LensRulesStore(root: LensRulesStore.defaultRoot(applicationSupport: lensSupport, uiTestRun: lensRun))
        )
        // ADR-142: Find Adobe Lens Profiles on This Mac reads only Adobe's two Camera Raw lens-profile folders, and only
        // when the user clicks it. Under the UI-test guard the folders are the run's fixture folders, which must resolve
        // inside the app's container (`-TRAdobeLensProfilesAllUsers`, `-TRAdobeLensProfilesCurrentUser`): an automated run
        // never reads the user's own Adobe folders.
        // ADR-142 item 8: `-TRAdobeLensProfilesRealAllUsers YES` (UI-test runs only) reads the real all-users folder alone,
        // never the account's own per-user folder (the lease-12 real-use Find run); ignored outside the UI-test guard.
        let adobeFolders = AdobeLensProfileFolders.forLaunch(
            uiTestRun: Self.uiTestSuite != nil,
            fixtureAllUsers: LaunchArguments.current.string(forKey: "TRAdobeLensProfilesAllUsers"),
            fixtureCurrentUser: LaunchArguments.current.string(forKey: "TRAdobeLensProfilesCurrentUser"),
            realAllUsersOnly: LaunchArguments.current.bool(forKey: "TRAdobeLensProfilesRealAllUsers"),
            container: NSHomeDirectory()
        )
        let lensProfiles = LensProfileProvider(resources: bundle.resourceURL, library: lensLibrary, adobeFolders: adobeFolders)
        lensService = lensProfiles
        let lensPanel = LensPanelModel(service: lensProfiles, resolver: lensProfiles, preferences: defaults, ledger: ledger)
        lensPanel.develop = develop
        develop.lensPanel = lensPanel
        // Batch B1-H: what an import's completion records as pending follows the preference (S18b, batch B1-J:
        // and the camera defaults, once they are loaded; see `updateImportDefaultsParts` below).
        let lensDefaultsAtImport = lensPanel.defaultsAtImport  // read on the main actor, outside the lock's Sendable closure
        importDefaultsParts.withLock { $0 = ImportDefaultsParts(lens: lensDefaultsAtImport, camera: false) }
        // rule-7e-lightroom-begin
        // S23b: an imported photo's read-only Lightroom history and its notes (History panel).
        develop.lightroomHistory = LightroomHistoryGroupModel(load: { variant in
            try? await sessions.currentStore?.lightroomImportStore?.lightroomVariantInfo(variant: variant)
        })
        // S23c: an offline Lightroom original's kept Smart Preview is Develop's proxy (docs/20), and (follow-up round 2,
        // app item 3) the Library loupe's: a proxy photo is shown there as the labelled proxy, not as offline.
        let lightroomProxy: DevelopRenderCoordinator.ProxyResolve = { hash in
            guard let paths = await sessions.currentPaths else { return nil }
            return paths.promotedArtifactURL(hash)
        }
        develop.setLightroomProxyResolver(lightroomProxy)
        // rule-7e-lightroom-end
        // S18b: the Profile row (the camera profile menu) and the app-wide camera defaults, run-scoped
        // under the UI-test guard like the lens files.
        let profilePanel = CameraProfilePanelModel(looks: cameraLookStore, ledger: ledger)
        profilePanel.develop = develop
        develop.profilePanel = profilePanel
        Task { await profilePanel.loadCatalog() }
        let cameraDefaults = CameraDefaultsController(
            files: CameraDefaultsStore(root: LensRulesStore.defaultRoot(applicationSupport: lensSupport, uiTestRun: lensRun)),
            decode: { CameraDefaultsDecoding.decode($0) }, looks: cameraLookStore, includesTestLooks: cameraLookTestFolder != nil
        )
        cameraDefaultsUI = CameraDefaultsPaneController(model: cameraDefaults)
        // ADR-142: Settings ▸ Lens Profiles, also opened from the Develop lens panel's link.
        let lensProfilesSettings = LensProfilesSettingsModel(service: lensProfiles, ledger: ledger)
        lensProfilesSettings.onProfilesChanged = { [weak lensPanel] in lensPanel?.importedProfilesChanged() }
        let lensProfilesUI = LensProfilesPaneController(model: lensProfilesSettings)
        self.lensProfilesUI = lensProfilesUI
        lensPanel.openLensProfiles = { [weak lensProfilesUI] in lensProfilesUI?.presentOnMainWindow() }
        // S18b (batch B1-J): the camera part of the import-defaults step is asked for when Settings ▸ Camera
        // Defaults has a look for a camera; what an import's completion records as pending follows it and the
        // lens preference (ImportDefaultsParts(lens:camera:)).
        let updateImportDefaultsParts = { [weak lensPanel, weak cameraDefaults] in
            let camera = cameraDefaults.map { CameraPartRule.isWanted($0.defaults) } ?? CameraLookText.newPhotosStartWithLookByDefault
            let lens = lensPanel?.defaultsAtImport ?? true
            importDefaultsParts.withLock { $0 = ImportDefaultsParts(lens: lens, camera: camera) }
        }
        lensPanel.onDefaultsAtImportChanged = { _ in updateImportDefaultsParts() }
        cameraDefaults.onChange = { make, model, lookID, saved in
            ledger?.record("cameraDefault", ["make": make, "model": model, "look": lookID ?? "native", "saved": saved])
            updateImportDefaultsParts()
        }
        Task {
            await cameraDefaults.load()
            updateImportDefaultsParts()
        }
        developController = develop
        // S20d: the Library loupe: its own viewer and render coordinator on the same engine (only the
        // visible workspace's viewer renders), sharing Develop's claim on the one full-resolution surface.
        let loupeViewer = PhotoViewerController(
            kind: .loupe, service: engine, device: engine,
            resolve: { root, relativePath in try await resolver.fileURL(rootID: root, relativePath: relativePath) },
            fileAccess: fileAccess, digester: digester, ledger: ledger, fullClaim: develop.fullResolutionClaim
        )
        loupeViewer.scheduler = workScheduler
        // rule-7e-lightroom-begin
        loupeViewer.setLightroomProxyResolver(lightroomProxy)
        // rule-7e-lightroom-end
        develop.beforeAfter.viewer.scheduler = workScheduler
        let loupe = LibraryLoupeController(viewer: loupeViewer, library: library, sessions: sessions, workspaces: workspaces, ledger: ledger)
        loupeController = loupe
        library.loupe = loupe
        ViewerMenuCommands.shared.attach(loupe: loupe, develop: develop, workspaces: workspaces)
        // S22a: the shared develop preset library (files in Application Support; no catalog rows).
        // Its events reach the uitest ledger only (opaque IDs, hashes and counts; no names, no paths).
        let presetLibrary = PresetLibrary(
            storage: PresetLibraryFiles(root: Self.presetLibraryRoot()), barriers: barriers,
            onEvent: { event in ledger?.record("presetLibrary", Self.ledgerFields(of: event)) }
        )
        let presetCoordinator = PresetImportCoordinator(service: presetLibrary)
        let presets = PresetsPanelController(library: presetCoordinator, develop: develop, workspaces: workspaces, ledger: ledger)
        develop.presetsPanel = presets
        presetsPanel = presets
        // S22c: the checklist is this build's (Exposure); S20a's settings-group registry replaces
        // CurrentBuildPresetChecklist at integration through PresetSettingsChecklistSource.
        let authoring = PresetAuthoringCoordinator(
            service: presetLibrary, library: presetCoordinator, checklist: CurrentBuildPresetChecklist()
        )
        let dialogs = PresetDialogsController(authoring: authoring, develop: develop, panel: presets, workspaces: workspaces, ledger: ledger)
        presets.dialogs = dialogs
        presetDialogs = dialogs
        Task { await presetCoordinator.load() }
        let metadata = PhotoMetadataController(
            edits: edits, library: library, workspaces: workspaces, develop: develop, preferences: defaults, ledger: ledger
        )
        metadata.loupe = loupe
        metadataController = metadata
        decoderUpgradeController = DecoderUpgradeController(
            edits: edits, library: library, workspaces: workspaces, develop: develop, ledger: ledger
        )
        // S19b: collections, the quick and target collections, Remove from Catalog and the one
        // Library undo list (ADR-048); the Folders tree with journaled rename, move and new
        // subfolder, and Locate Missing Folder. Barriers L1–L3 and F0–F3 exist in uitest launches only.
        let collections = CollectionsController(ruleCodec: StrictLibraryRuleCodec(), edits: edits, barriers: barriers)
        let folders = FoldersController(
            services: FoldersController.Services(files: Self.folderFiles(locations), sourceAccess: sourceAccess, digester: digester, barriers: barriers),
            resolver: resolver
        )
        let sources = SourcesPanelController(
            collections: collections, folders: folders, library: library, workspaces: workspaces, develop: develop, preferences: defaults,
            ledger: ledger
        )
        sourcesController = sources
        library.sources = sources
        library.collectionMark = { [weak sources] id in sources?.collectionMark(id) }
        SourcesPanelMenu.shared.attach(sources: sources, workspaces: workspaces)
        collections.onCollectionsChanged = { [weak sources] ids in sources?.collectionsChanged(ids) }
        folders.onLocationsChanged = { [weak sources] in sources?.locationsChanged() }
        // S19c: keywords, IPTC fields and templates (one batch per change on the durable path).
        let panel = MetadataPanelController(edits: edits, library: library, ledger: ledger)
        metadataPanel = panel
        // Remove from Catalog and its undo change which photos a keyword has: the Keyword List's counts follow them
        // (ADR-115 area review finding 8; S19c campaign RU-4e), as the Sources panels do.
        collections.onCatalogContentChanged = { [weak sources, weak panel] in
            sources?.catalogContentChanged()
            panel?.headsChanged()
        }
        library.metadataPanel = panel
        MetadataMenuCommands.shared.attach(panel: panel, workspaces: workspaces)
        // S20a: develop batches. A destination that still has its import baseline gets its own
        // decoder pinned from its own inspection (D4-2), on the heavy lane as explicit user work.
        let pins = SourceDecoderPinResolver(sessions: sessions, resolver: resolver, renderer: engine, fileAccess: fileAccess)
        edits.pinResolver = pins
        // S19d / S22c A17: a develop preset at import (Fully supported only) pins each RAW's decoder
        // from its own inspection, like a develop batch.
        let importPresets = ImportPresetResolver(library: presetLibrary)
        imports.presetResolver = importPresets
        Task { await coordinator.configureOptions(pins: pins, presets: importPresets) }
        // rule-7e-lightroom-begin
        // Batch B1-I (orchestrator decision 10): the Lightroom import resolves an online RAW's decoder with the same resolver.
        Task { await lightroomCoordinator.configure(pins: pins) }
        // ADR-147 item 1: a relink merge pins a Lightroom baseline that was unresolved at import with the same resolver.
        Task { await relinkCoordinator.configure(pins: pins, osRawIdentity: { OSRawIdentity.current }) }
        // rule-7e-lightroom-end
        // S22b (WF-21): a RAW's XMP sidecar is read once at import (read-only, never written) and
        // becomes its import baseline; the report is one summary and one CSV per import.
        let sidecarFiles: any SidecarFileReading = locations.map { RootGuardedSidecarFileReading(base: importFiles, locations: $0) } ?? importFiles
        Task { await coordinator.configureSidecars(adapter: SidecarInterchangeAdapter(), files: sidecarFiles) }
        // S19d: Synchronize Folder (WF-20). Its marks are a Library op (L1/L3 and S1/S2 barriers in
        // uitest launches only); its import is an Add job of the existing root.
        let folderSync = FolderSyncCoordinator(
            sessions: sessions, resolver: resolver, imports: coordinator, fileAccess: fileAccess, barriers: barriers, fileLane: fileLane
        )
        let syncDialogController = SyncDialogController(coordinator: folderSync, imports: imports, collections: collections, ledger: ledger)
        syncDialog = syncDialogController
        sources.onSynchronizeFolder = { [weak syncDialogController] root, path in syncDialogController?.present(root: root, folder: path) }
        syncDialogController.onChanged = { [weak collections, weak folders, weak panel] in
            library.scheduleReload()
            collections?.scheduleRefresh()
            folders?.scheduleRefresh()
            panel?.headsChanged()
        }
        let autoTone = AutoToneBatchJob(edits: edits, codec: StrictRecipeCodec(), digester: digester, scheduler: workScheduler)
        autoToneJob = autoTone
        // S17b: lens defaults, rules and database updates as one Library batch each (every photo
        // resolved for itself from its own catalog record).
        let lensBatch = LensDefaultsBatchJob(
            edits: edits, codec: StrictRecipeCodec(), digester: digester,
            record: { [sessions] variant in try? await sessions.currentStore?.developQuery?.developSource(for: variant) },
            resolver: lensProfiles
        )
        lensBatch.confirmedCandidateIDs = { [weak lensPanel] in lensPanel?.confirmedIDs ?? [] }
        // Never a double correction: a photo whose own decoder corrects its lens is skipped.
        lensBatch.decoderLensState = { [pins] variant in await pins.decoderLensCorrection(for: variant) }
        // rule-7e-lightroom-begin
        // Batch B1-I (orchestrator decision 1): a Lightroom photo whose lens switch is on gets its own matched profile
        // as part of its imported state (same matcher, same confirmed candidates as Lens Defaults).
        Task { [weak lensPanel] in
            await lightroomCoordinator.configure(lens: lensProfiles, confirmedCandidateIDs: { @MainActor in lensPanel?.confirmedIDs ?? [] })
        }
        // rule-7e-lightroom-end
        lensBatch.onEvent = { event in
            switch event {
            case .started(let batchID, let mode, let targets):
                ledger?.record("lensBatch", ["phase": "started", "batch": batchID.description, "mode": mode, "targets": targets.count])
            case .item(let batchID, let index, let variantID, let status, let reason, let hash, let step):
                ledger?.record("lensBatch", ["phase": "item", "batch": batchID.description, "index": index, "variant": variantID.description,
                                             "status": status, "reason": reason ?? "", "recipeHash": hash?.hex ?? "", "step": step ?? ""])
            case .finished(let batchID, let total, let committed, let cancelled, let stopped):
                ledger?.record("lensBatch", ["phase": "finished", "batch": batchID.description, "total": total, "committed": committed,
                                             "cancelled": cancelled, "stopped": stopped])
            case .resumed(let batchID, let job, let after, let firstIndex):
                // Batch B1-H: an import-defaults step that a kill interrupted goes on (the same batch, from this item).
                ledger?.record("lensBatch", ["phase": "resumed", "batch": batchID.description, "job": job.description, "after": after.description,
                                             "firstIndex": firstIndex])
            }
        }
        // ADR-075 item 5 (S22b × S17b, batch B1-H): a sidecar's explicit lens choice is kept by the import-defaults step.
        lensBatch.sidecarLensSettings = { [sessions] variants in
            guard let store = await sessions.currentStore?.sidecarStore else { return [] }
            return (try? await store.variantsWithSidecarLensSettings(among: variants)) ?? []
        }
        // Orchestrator decisions 2 and 4: a lens field the sidecar or the import's preset stated wins over the default.
        lensBatch.importStatedLens = { [sessions] variants in
            guard let store = (await sessions.currentStore) as? any ImportStatedLensReading else { return [:] }
            return (try? await store.importStatedLensFields(among: variants)) ?? [:]
        }
        // ADR-083 item 4 (batch B1-H): Reset returns to the photo's recorded import-defaults step when it has one.
        edits.importDefaultsBaseline = ImportDefaultsBaselineReader { [sessions] variants in
            guard let store = (await sessions.currentStore) as? any ImportDefaultsBaselineReading else { return [:] }
            return try await store.importDefaultsRecipes(for: variants)
        }
        lensBatchJob = lensBatch
        lensPanel.lensBatch = lensBatch
        // S18b (ADR-083 item 3; batch B1-J): the camera part of the ONE import-defaults step, plugged into the lens
        // job's seam (one history step per photo "Import Defaults", one Library undo). The camera defaults and the
        // look catalog are frozen per run. Its records keep S18b's `defaultsBatch` shape (mode `defaults/import`,
        // the import job, `resumedAt`, the looks), beside the lens job's own `lensBatch` records.
        let cameraPart = ImportDefaultsCameraPart(
            record: { [sessions] variant in try? await sessions.currentStore?.developQuery?.developSource(for: variant) }, looks: cameraLookStore
        )
        lensBatch.cameraPartItems = [.cameraProfile]
        lensBatch.cameraPart = { recipe, variant in await cameraPart.apply(recipe, to: variant) }
        lensBatch.prepareCameraPart = { [weak cameraDefaults] in await cameraPart.prepare(cameraDefaults?.defaults ?? .none) }
        lensBatch.lookDisplayName = { reference in cameraPart.displayName(of: reference) }
        // S18b: Apply Camera Default to Selected (`develop.cameraDefaults`, its own Library batch).
        let cameraDefaultsBatch = CameraDefaultsBatchJob(
            edits: edits, codec: StrictRecipeCodec(), digester: digester,
            record: { [sessions] variant in try? await sessions.currentStore?.developQuery?.developSource(for: variant) }, looks: cameraLookStore
        )
        cameraDefaultsBatch.cameraDefaults = { [weak cameraDefaults] in cameraDefaults?.defaults ?? .none }
        cameraDefaultsBatch.onEvent = { event in
            switch event {
            case .started(let batchID, let mode, let targets):
                ledger?.record("defaultsBatch", ["phase": "started", "batch": batchID.description, "mode": mode, "targets": targets.count,
                                                 "importJob": "", "resumedAt": -1, "camera": true])
            case .item(let batchID, let index, let variantID, let status, let reason, let hash, let look):
                ledger?.record("defaultsBatch", ["phase": "item", "batch": batchID.description, "index": index, "variant": variantID.description,
                                                 "status": status, "reason": reason ?? "", "recipeHash": hash?.hex ?? "", "look": look ?? "",
                                                 "lensStep": ""])
            case .finished(let batchID, let total, let committed, let startedWithLook, let lookName, let cancelled, let stopped):
                ledger?.record("defaultsBatch", ["phase": "finished", "batch": batchID.description, "total": total, "committed": committed,
                                                 "startedWithLook": startedWithLook, "lookName": lookName ?? "", "cancelled": cancelled,
                                                 "stopped": stopped, "importJob": ""])
            }
        }
        cameraDefaultsJob = cameraDefaultsBatch
        // S18b: Paste and Sync write a copied look only onto a photo it is for.
        edits.cameraLookChecker = CameraLookRecipeChecker(
            record: { [sessions] variant in try? await sessions.currentStore?.developQuery?.developSource(for: variant) }, looks: cameraLookStore
        )
        // S17b: Paste and Sync re-resolve a copied, hand-chosen lens assignment for each photo.
        edits.lensResolver = LensRecipeResolver(
            record: { [sessions] variant in try? await sessions.currentStore?.developQuery?.developSource(for: variant) }, resolver: lensProfiles
        )
        let sync = SyncSettingsController(
            edits: edits, autoTone: autoTone, library: library, workspaces: workspaces, develop: develop, preferences: defaults, ledger: ledger
        )
        syncController = sync
        develop.syncSettings = sync
        // ADR-100.1 / ADR-101: Photo ▸ Develop Settings ▸ Update to Current Process (each photo's facts read from its
        // verified original with the import's metadata reader).
        let processUpdate = ProcessUpdateBatchJob(
            edits: edits, codec: StrictRecipeCodec(), digester: digester,
            inputs: SourceProcessInputsResolver(sessions: sessions, resolver: resolver, fileAccess: fileAccess, metadataReader: Self.sourceMetadataReader(locations))
        )
        processUpdate.onEvent = { event in
            switch event {
            case .started(let batchID, let targets):
                ledger?.record("processUpdate", ["phase": "started", "batch": batchID.description, "targets": targets.count])
            case .item(let batchID, let index, let variantID, let status, let reason, let hash, let steps):
                ledger?.record("processUpdate", ["phase": "item", "batch": batchID.description, "index": index, "variant": variantID.description,
                                                 "status": status, "reason": reason ?? "", "recipeHash": hash?.hex ?? "", "steps": steps])
            case .finished(let batchID, let total, let committed, let cancelled, let stopped):
                ledger?.record("processUpdate", ["phase": "finished", "batch": batchID.description, "total": total, "committed": committed,
                                                 "cancelled": cancelled, "stopped": stopped])
            }
        }
        sync.processUpdate = processUpdate
        // The real Auto provider is registered by the Basic tone operator's slice (S09). UI-test
        // launches may ask for the labeled test double (never a real Auto Tone; shown in the window).
        let testAutoProvider = UITestAutoToneProvider.fromLaunchArguments(uiTestSuite: Self.uiTestSuite)
        if let testAutoProvider {
            autoTone.register(testAutoProvider)
            sync.setTestProviderLabel(UITestAutoToneProvider.label)
        }
        // S20c: virtual copies and stacks (Photo ▸ Create Virtual Copy, Stacking ▸ …, keys S ⇧S ⇧[ ⇧]).
        VariantsStacksMenu.shared.attach(sources: sources, workspaces: workspaces, develop: develop)
        collections.onVariantsChanged = { [weak library] change in
            // A new copy is selected and becomes the active photo, in Library and in Develop (brief
            // section 4.2; a collapsed stack of its source was expanded first, so it is shown).
            library?.variantsChanged(select: change.created, activate: !change.created.isEmpty)
        }
        library.onSelectStack = { id in VariantsStacksMenu.shared.selectStack(of: id) }
        if let ledger {
            ledger.record("settingsSetup", [
                "rows": SettingsRegistry.current.items.map(\.id.rawValue), "defaults": SettingsRegistry.current.defaultItemIDs.sorted().map(\.rawValue),
                "autoProvider": testAutoProvider?.identifier ?? "none", "autoProviderIsTestDouble": testAutoProvider != nil,
                "chunkSize": edits.batchChunkSize,
            ])
            ledger.record("launch", [
                "kernels": engine.kernelError == nil ? "loaded" : "unavailable", "osRawIdentity": OSRawIdentity.current,
                "providerDragArm": engine.configuration.providerDragStrategy.arm.rawValue,
                "whiteBalancePicker": WhiteBalanceFeatures.pickerQualified ? "qualified" : (whiteBalanceOptions.pickerUnderTest ? "underTest" : "disabled"),
                // ADR-096: whether this build renders and offers Defringe ("deferredR1" while it is inert until R1).
                "defringe": GraphRegistry.isRendered(.defringe) ? "enabled" : "deferredR1",
                "previewCache": "previews-uitest", "fitCacheLimitBytes": engine.configuration.fitCacheLimitBytes,
                "diskQuotaBytes": diskCache.quotaBytes,
                // uitest label only (argument domain): which scenario launched this session.
                "scenario": LaunchArguments.current.string(forKey: "TRUITestScenario") ?? "",
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
                "faultBarriers": barriers.map { $0.armed.map(\.rawValue).sorted().joined(separator: ",") } ?? "",
                "diskImageAllowance": imageMount != nil,
                // S07: what this launch enables (disclosed in run.json by the hook).
                "backgroundPreviews": Self.backgroundPreviewsEnabled(),
                "latencyExperiments": experiments.names.joined(separator: ","),
                "schedulerLog": schedulerLog != nil,
                // S04b: the simulated decoder offer of this launch ("" when none).
                "decoderSimulation": engine.configuration.decoderOfferSimulation?.description ?? "",
            ])
        }

        // Opening Develop from the grid (double-click / Return) switches the workspace.
        library.onOpenInDevelop = { _ in workspaces.activate(.develop, source: .keyboardShortcut) }
        // Develop follows the Library's active variant, order, descriptors and selection.
        library.onActiveChanged = { [weak develop, weak sync] id in
            develop?.activeVariantChanged(id)
            // rule-7e-lightroom-begin
            develop?.lightroomHistory?.setActive(id)
            // rule-7e-lightroom-end
            sync?.focusChanged(id)
        }
        library.onOrderApplied = { [weak develop] order in develop?.libraryOrderApplied(order) }
        library.onDescriptorsArrived = { [weak develop, weak loupe] ids in
            develop?.libraryDescriptorsArrived(ids)
            loupe?.descriptorsArrived(ids)
        }
        library.onSelectionChanged = { [weak develop, weak panel, weak sync, weak library, weak loupe] in
            develop?.librarySelectionChanged()
            // S20d: the loupe follows the focused photo.
            loupe?.selectionChanged()
            panel?.selectionChanged()
            // S20a: the most-selected photo before the current one is ⌥⌘V's source.
            sync?.focusChanged(library?.selection.focused)
        }
        workspaces.addObserver { [weak develop, weak loupe] _ in
            develop?.workspaceDidChange(to: workspaces.active)
            loupe?.workspaceDidChange(to: workspaces.active)
        }
        develop.workspaceDidChange(to: workspaces.active)
        // Batch B1-E (prep report §10.2): UI-test runs record the frontmost workspace with its wall time, at launch and
        // at every switch, so the real-use hooks can judge the 600 MB Library line on the Library-only windows.
        if let ledger {
            ledger.record("workspace", ["workspace": workspaces.active.rawValue, "source": "launch"])
            workspaces.addObserver { _ in ledger.record("workspace", ["workspace": workspaces.active.rawValue, "source": "switch"]) }
        }
        // S05 (ADR-040 item 3): pending edits are saved before the catalog closes (up to 10 s),
        // else Retry / Close Without Saving / Cancel. A failed write is never labeled Saved.
        catalogs.confirmCatalogChange = { [weak develop, weak catalogs, weak sync] in
            // S20a: a running batch finishes what it is saving and stops (see `prepareForClose`).
            sync?.prepareForClose()
            return await develop?.prepareForCatalogClose(window: catalogs?.window, quitting: false) ?? true
        }
        // Acknowledged head moves refresh the grid by the persisted head hash only (D4-14);
        // Develop reloads the active photo's record.
        edits.onHeadAcknowledged = { [weak develop, weak library, weak collections, weak panel, weak loupe] variant, acknowledgement in
            // A metadata-only move keeps the recipe hash: no thumbnail is invalidated (A9).
            library?.headsChanged([variant], recipeHashes: [variant: acknowledgement.recipeHash])
            develop?.headAcknowledged(variant, acknowledgement)
            // S20d: the loupe shows the newly Saved head (never before its acknowledgement).
            loupe?.headsChanged([variant])
            // S19b: a saved edit can change what a smart collection counts.
            collections?.scheduleRefresh()
            // S19c: Develop ⌘Z of a keyword step changes what the panels and the Keyword List show.
            panel?.headsChanged()
        }
        edits.onBatchAcknowledged = { [weak panel] moved, definitions in panel?.batchAcknowledged(moved: moved, definitions: definitions) }
        // S05a: badges show predictions at once ("saving"); acknowledged batches re-read the
        // descriptors (recipe hashes unchanged, so thumbnails and previews stay).
        library.metadataDisplay = { [weak edits] variant, acknowledged in
            edits?.displayedMetadata(variant, acknowledged: acknowledged) ?? acknowledged
        }
        library.metadataSaving = { [weak edits] variant in edits?.isMetadataPending(variant) ?? false }
        // The Library undo conflict notice names the photos it kept.
        edits.photoName = { [weak library] variant in library?.cachedDescriptor(variant)?.fileName }
        library.onMetadataChanged = { [weak develop] _ in develop?.filmstrip.metadataChanged() }
        edits.onPredictedMetadataChanged = { [weak library] variants in library?.metadataChanged(variants) }
        edits.onMetadataAcknowledged = { [weak develop, weak library, weak collections] variants in
            library?.refreshDescriptors(variants)
            library?.metadataChanged(variants)
            develop?.metadataAcknowledged(variants)
            // S19b: a batch changed the generic Library list and may change smart collection counts.
            collections?.libraryListsChanged()
        }
        edits.onPredictedHeadChanged = { [weak develop] variant, recipe in
            develop?.predictedHeadChanged(variant, recipe: recipe)
        }
        // S20a: a develop batch (or a Library undo/redo of one) changed recipes: the grid looks up
        // thumbnails by the new Saved head hashes, badges lose "saving", and Develop reads the
        // active photo's record again (its new settings are shown through `onPredictedHeadChanged`).
        edits.onRecipesAcknowledged = { [weak develop, weak library, weak collections, weak loupe] variants, hashes in
            library?.headsChanged(variants, recipeHashes: hashes)
            library?.metadataChanged(variants)
            develop?.recipesAcknowledged(variants)
            // S19b: like a flag, rating or label batch, a develop batch (or its Library undo/redo)
            // changes the top of the one Library undo list and what a smart collection counts
            // ("Edited"): the Sources panel and the Edit menu's Library titles read both again.
            collections?.libraryListsChanged()
            // S20d: an open Library loupe renders the new head of the photo it shows.
            loupe?.headsChanged(variants)
        }
        // S06: export jobs (brief sections 2–5; ADR-045). The renderer is the same engine and heavy
        // lane as Develop (one heavy lease at a time); lane F is the coordinator's own file worker.
        // S21a: the encoders of this build (JPEG, TIFF, PNG, HEIC, AVIF through ImageIO; JPEG XL only
        // when the pinned libjxl is linked). The panel asks the same registry why a format is missing.
        let encoderRegistry = EncoderRegistry()
        // S21c: the export files of every catalog (watermarks and their images) in the container's
        // Application Support, run-scoped under the UI-test guard; created only when first written.
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let exportSupportRoot = ExportSupportFolder.root(
            applicationSupport: applicationSupport, uiTestRun: Self.uiTestSuite.map { String($0.dropFirst(Self.uiTestSuitePrefix.count)) }
        )
        let watermarkAssets = FileExportAssetStore(root: exportSupportRoot, inspector: ImageIOExportAssetInspector())
        let watermarkLibrary = WatermarkLibrary(
            files: FileWatermarkStore(root: exportSupportRoot, codec: StrictWatermarkFileCodec()), assets: watermarkAssets, digester: digester
        )
        let exportCoordinator = ExportCoordinator(
            sessions: sessions, resolver: resolver,
            services: ExportCoordinator.Services(
                renderer: engine, encoders: encoderRegistry, inspector: ImageIOOutputInspector(),
                metadataReader: Self.outputMetadataReader(locations), files: Self.outputFiles(locations), fileAccess: fileAccess,
                sourceAccess: sourceAccess, digester: digester, barriers: barriers,
                software: "TruongRoom \(buildIdentity.appVersion)", osBuild: OSRawIdentity.current,
                // S07: the item boundary SP0 asks the scheduler (critical pressure → "Waiting for
                // memory"), else S06's interim eviction and fit test; finalize on the shared lane F.
                admission: { item in workScheduler.exportBoundary(item, interim: { engine.admitExport($0) },
                                                                   laneDescriptor: { engine.exportLaneDescriptor(for: $0) }) },
                fileLane: fileLane, scheduler: workScheduler, watermarkAssets: watermarkAssets,
                // S21d: subfolders and "same folder as original" grants.
                rootAccess: Self.outputRoots(locations)
            )
        )
        // S21d: export presets are global files read through the strict codec (ADR-052 item 3).
        let exportPresets = ExportPresetLibrary(
            storage: ExportPresetFiles(folder: Self.exportPresetsFolder()), codec: StrictExportPresetCodec()
        )
        let export = ExportController(
            coordinator: exportCoordinator, sessions: sessions, library: library, edits: edits, preferences: defaults, ledger: ledger,
            makeBookmark: { url in try sourceAccess.makeBookmark(for: url, readOnly: false).data },
            formatUnavailable: { format in encoderRegistry.unavailableReason(for: format) },
            presetLibrary: exportPresets
        )
        exportController = export
        workspaces.addObserver { [weak export] _ in export?.workspaceDidChange(to: workspaces.active) }
        // S21c: Export ▸ Watermark. Placement, preview and fonts come from PhotoImaging (the export's
        // own layer and composite code); the preview is drawn on the Library's cached thumbnail.
        let previewRenderer = WatermarkPreviewRenderer()
        let watermarks = WatermarkSectionController(services: WatermarkServices(
            library: watermarkLibrary,
            fontFamilies: { WatermarkTextServices.availableFontFamilies() },
            faceName: { family, weight in WatermarkTextServices.faceName(family: family, weight: weight) },
            placement: { input, size in
                Result { try WatermarkTextServices.placement(input, outputSize: size) }
                    .mapError { $0 as? PhotoError ?? PhotoError(.invalidInput, safeDiagnostic: "the watermark cannot be placed") }
            },
            preview: { base, input in
                Result { try previewRenderer.render(base: base, input: input) }
                    .map { (image: $0.image, placement: $0.placement) }
                    .mapError { $0 as? PhotoError ?? PhotoError(.invalidInput, safeDiagnostic: "the watermark preview cannot be drawn") }
            },
            tokens: { variant in await exportCoordinator.watermarkTokens(for: variant) },
            thumbnail: { [weak library] variant, done in
                guard let library, let descriptor = library.descriptor(variant) ?? library.cachedDescriptor(variant) else {
                    done(nil, "")
                    return
                }
                library.thumbnails.request(descriptor) { outcome in
                    // Every outcome of the grid's loader, with the grid's own labels (S16: a camera
                    // preview with the crop approximated; S19d-1: a rendered file's own preview).
                    switch outcome {
                    case .rendered(let image): done(image, "rendered preview")
                    case .image(let image): done(image, "camera preview")
                    case .approximated(let image): done(image, "camera preview, crop approximated")
                    case .filePreview(let image): done(image, "file preview")
                    // rule-7e-lightroom-begin
                    // S23c (batch B1-I): an offline Lightroom original's kept preview, with the grid's label.
                    case .lightroomPreview(let image): done(image, GridItem.ThumbnailState.lightroomPreview.rawValue)
                    case .noCameraPreview, .noFilePreview, .unavailable, .offlineLightroom, .dropped: done(nil, "")
                    // rule-7e-lightroom-end
                    }
                }
            }
        ))
        watermarks.export = export
        export.watermarks = watermarks

        // S05b: backups, restore, migration and storage cleanup (brief sections 2–5; ADR-043).
        let backupFiles = Self.backupFiles(locations)
        let maintenance = GRDBCatalogMaintenance(barriers: barriers)
        let manifestCodec = StrictBackupManifestCodec()
        let maskCodec = PEALPHAArtifactCodec()
        let codecs: [String: any ArtifactFormatCodec] = [maskCodec.formatID: maskCodec]
        let runner = BackupRunner(services: BackupRunner.Services(
            files: backupFiles, maintenance: maintenance, manifests: manifestCodec, digester: digester, codecs: codecs, barriers: barriers,
            appVersion: buildIdentity.appVersion, appBuild: buildIdentity.buildNumber
        ))
        let restoreCoordinator = RestoreCoordinator(
            runner: runner, files: backupFiles, restoreFiles: PackageRestoreFiles(), packageAccess: packageAccess, maintenance: maintenance,
            manifests: manifestCodec, codecs: codecs, locationGuard: locationGuard
        )
        let migrationCoordinator = MigrationCoordinator(
            sessions: sessions, runner: runner, maintenance: maintenance, files: backupFiles, locationGuard: locationGuard
        )
        let clockOffset = Self.backupClockOffset()
        let importForQuiet = importController
        let backups = BackupScheduler(dependencies: BackupScheduler.Dependencies(
            runner: runner, optimizer: StorageOptimizer(sweeper: PackageArtifactSweep()), files: backupFiles, bookmarks: sourceAccess,
            preferences: BackupPreferenceAccess(read: { defaults.object(forKey: $0) }, write: { defaults.set($1, forKey: $0) }),
            overdueClockOffset: clockOffset,
            isQuiet: { [weak edits] in (edits?.pendingCount ?? 0) == 0 && !importForQuiet.isRunning },
            cleanupGate: { [weak edits] in await edits?.storageCleanupGate() }
        ))
        backupScheduler = backups
        if let ledger {
            backups.onEvent = { kind, fields in ledger.record(kind, fields.mapValues { $0 as any Sendable }) }
        }
        let backupInterface = BackupUIController(
            scheduler: backups, restore: restoreCoordinator, migration: migrationCoordinator, catalogs: catalogs, ledger: ledger
        )
        backupUI = backupInterface
        develop.onEditActivity = { [weak backups] in backups?.noteActivity() }
        catalogs.onMigrationNeeded = { [weak backupInterface] url, scope in backupInterface?.promptMigration(url, scope: scope) }
        if Self.backupPromptAtCreate(defaults) {
            catalogs.onCatalogCreated = { [weak backupInterface] summary in backupInterface?.askForDestinationAfterCreate(summary) }
        }
        catalogs.onIncompleteCatalog = { [weak backupInterface] url in await backupInterface?.handleIncompleteCatalog(url) ?? false }
        // A running import stops cooperatively (its finished items commit) and is left
        // `interrupted` before any catalog closes; the next open reconciles and reloads.
        // S07: background preview building (ADR-044). Each committed import chunk ensures the
        // import's preview job; the coordinator walks its scope on the heavy lane at the lowest class.
        let previewCoordinator = PreviewBuildCoordinator(
            sessions: sessions, resolver: resolver,
            services: PreviewBuildCoordinator.Services(
                renderer: engine, fileAccess: fileAccess, digester: digester, scheduler: workScheduler,
                enabled: Self.backgroundPreviewsEnabled()
            )
        )
        let previewBuild = PreviewBuildController(coordinator: previewCoordinator, library: library, ledger: ledger)
        previewController = previewBuild
        Task {
            for await event in await coordinator.events() {
                switch event {
                case .assetsCommitted(let job, _):
                    await previewCoordinator.importCommitted(job)
                case .finished(let summary) where summary.counts[.imported] > 0:
                    await previewCoordinator.importCommitted(summary.jobID)
                default:
                    break
                }
            }
        }
        catalogs.beforeCatalogChange = { [weak backups, weak collections, weak folders] in
            // S19b: accepted collection commands and a running folder command finish first (every
            // chunk and the folder's catalog step are durable before the catalog closes).
            _ = await collections?.drain()
            _ = await folders?.drain()
            // S05b (C-17): a running backup stops first (its snapshot read ends within one step),
            // so the closing WAL checkpoint can run; then imports stop.
            await backups?.cancelForClose()
            // S07: background preview building stops at its next stage; its jobs resume at the next open.
            await previewCoordinator.stopForClose()
            // S20a: a running Auto Tone job stops before its next photo; saved items stay.
            await autoTone.stopForClose()
            // ADR-100.1: a running Update to Current Process stops before its next photo; saved items stay.
            await processUpdate.stopForClose()
            // Batch B1-H: a running lens or import-defaults batch stops before its next photo; an
            // import-defaults step is continued at the next open.
            await lensBatch.stopForClose()
            await coordinator.stopForClose()
            // rule-7e-lightroom-begin
            // S23b: a running Lightroom import stops at its next window boundary and is left interrupted.
            await lightroomImporter.stopForClose()
            // rule-7e-lightroom-end
            // S06: a running export stops at its next safe point and is left Interrupted.
            await exportCoordinator.stopForClose()
        }
        ledger?.record("backupSetup", [
            "clockOffsetHours": clockOffset / 3600, "promptAtCreate": Self.backupPromptAtCreate(defaults),
        ])

        let importUI = importController
        catalogs.addObserver { summary in
            currentCatalogID.withLock { $0 = summary?.catalogID }
            // Launch recovery runs before Develop reads any variant (ADR-040 item 2).
            edits.catalogWillChange()
            // S19c (B1-E): the Metadata panel says the catalog is opening until its stores are attached below.
            panel.catalogWillChange()
            library.catalogDidChange(summary)
            importUI.catalogDidChange(summary)
            // rule-7e-lightroom-begin
            lightroomImporter.catalogDidChange(summary)
            locateOriginal.catalogDidChange(summary)
            develop.lightroomHistory?.setActive(nil)
            // rule-7e-lightroom-end
            develop.catalogDidChange(summary)
            loupe.catalogDidChange()
            export.catalogDidChange(summary)
            previewBuild.catalogDidChange(summary)
            sources.catalogDidChange()
            sync.catalogDidChange(summary)
            Task { await pins.reset() }
            Task { @MainActor in
                var store: (any EditStore)?
                var batches: (any BatchStore)?
                var collectionStore: (any CollectionStore)?
                var folderStore: (any FolderStore)?
                var descriptive: (any DescriptiveStore)?
                var variantStackStore: (any VariantStackStore)?
                var history: (any HistoryStore)?
                if summary != nil {
                    variantStackStore = await sessions.currentStore?.variantStackStore
                    store = await sessions.currentStore?.editStore
                    batches = await sessions.currentStore?.batchStore
                    collectionStore = await sessions.currentStore?.collectionStore
                    folderStore = await sessions.currentStore?.folderStore
                    descriptive = await sessions.currentStore?.descriptiveStore
                    history = await sessions.currentStore?.historyStore
                }
                edits.catalogChanged(
                    store: store, writable: summary?.mode.isWritable == true, catalogOpen: summary != nil, batchStore: batches,
                    descriptiveStore: descriptive, historyStore: history
                )
                panel.catalogChanged()
                // S19b: schema 8 catalogs (S19b's v9, renumbered) have collections and the folder journal; a pending
                // folder operation is reconciled before the tree shows.
                collections.catalogChanged(store: collectionStore, writable: summary?.mode.isWritable == true, catalogOpen: summary != nil)
                // S20c: schema 10 catalogs (dispatched as 11) have virtual copies and stacks.
                collections.setVariantStackStore(variantStackStore)
                folders.catalogChanged(store: folderStore, writable: summary?.mode.isWritable == true)
                // S19b: the source last shown in this catalog, once the panels confirm it exists.
                sources.restoreSelectedSource(for: summary)
                // S20a: a batch that was running when the app quit or the catalog closed is not
                // resumed; the bar says how far it got.
                await sync.checkInterruptedBatch()
                let backupStore = summary != nil ? await sessions.currentStore?.backupStore : nil
                let paths = summary != nil ? await sessions.currentPaths : nil
                backups.catalogChanged(store: backupStore, summary: summary, package: paths)
                // Batch B1-H (orchestrator rules 2026-10-11; the shape is S18b's): an import-defaults step
                // that a kill, a quit or a catalog close interrupted goes on for the photos it had not
                // reached, as the same Library undo entry; an import whose step is recorded pending and
                // never committed an item (a kill right after the import) starts it. It waits for launch
                // recovery; the catalog must still be the one that opened.
                if summary?.mode.isWritable == true {
                    await edits.waitUntilReady()
                    if currentCatalogID.withLock({ $0 }) == summary?.catalogID,
                       let reader = (await sessions.currentStore) as? any ImportDefaultsTargetReading {
                        // S18b (batch B1-J): a pending fact keeps its own parts; `camera` is for a step rebuilt as a second batch.
                        await lensBatch.resumeInterrupted(lens: lensPanel.defaultsAtImport, camera: CameraPartRule.isWanted(cameraDefaults.defaults),
                                                          reader: reader)
                    }
                }
            }
        }
        // S17b (U-12, U-13): newly imported photos get their lens defaults (a rule, else the exact
        // match), labeled unqualified, after the import; photos already in the catalog keep their
        // look. The preference `TRLensDefaultsAtImport` (default on) turns it off.
        // ADR-083 item 3 (batch B1-H): it is the lens part of the ONE import-defaults step
        // (`develop.importDefaults`, "Apply Import Defaults"; S18b adds the camera part through
        // `lensBatch.cameraPart`), scoped by `ImportDefaultsScope`: the photos THIS job added whose
        // head revision IS their baseline revision and that are not removed. An import that added
        // nothing starts nothing; running it again for the same job (a resumed import, Retry
        // Failed) reaches only the photos not yet reached and never writes over a change.
        importController.onImportJobFinished = { [weak lensBatch, weak lensPanel, weak cameraDefaults, sessions] summary in
            let lens = lensPanel?.defaultsAtImport ?? true
            // S18b (batch B1-J): the camera part runs when Settings ▸ Camera Defaults has a look for a camera.
            let camera = cameraDefaults.map { CameraPartRule.isWanted($0.defaults) } ?? CameraLookText.newPhotosStartWithLookByDefault
            // Also for an import that added nothing: its pending fact, if any, is settled by the step.
            guard let lensBatch else { return }
            Task { @MainActor in
                guard let reader = (await sessions.currentStore) as? any ImportDefaultsTargetReading else { return }
                await lensBatch.startImportDefaults(job: summary.jobID, lens: lens, camera: camera, reader: reader)
            }
        }
        // S18b (batch B1-J): the import-defaults step's records in S18b's `defaultsBatch` shape (mode `defaults/import`,
        // the import job, `resumedAt`, the looks) beside the lens job's own `lensBatch` records, and the import summary's note.
        lensBatch.onImportDefaultsEvent = { [weak importUI] event in
            switch event {
            case .started(let batchID, let importJob, let mode, let targets, let resumedAt, let camera):
                ledger?.record("defaultsBatch", ["phase": "started", "batch": batchID.description, "mode": mode, "targets": targets,
                                                 "importJob": importJob.description, "resumedAt": resumedAt ?? -1, "camera": camera])
            case .item(let batchID, let index, let variantID, let status, let reason, let hash, let look, let lensStep):
                ledger?.record("defaultsBatch", ["phase": "item", "batch": batchID.description, "index": index, "variant": variantID.description,
                                                 "status": status, "reason": reason ?? "", "recipeHash": hash?.hex ?? "", "look": look ?? "",
                                                 "lensStep": lensStep ?? ""])
            case .finished(let batchID, let importJob, let total, let committed, let startedWithLook, let lookName, let note, let cancelled, let stopped):
                ledger?.record("defaultsBatch", ["phase": "finished", "batch": batchID.description, "total": total, "committed": committed,
                                                 "startedWithLook": startedWithLook, "lookName": lookName ?? "", "cancelled": cancelled,
                                                 "stopped": stopped, "importJob": importJob.description, "note": note ?? ""])
                // The import summary: "2 photos started with Faithful (matched)", or the continuation after a restart.
                importUI?.setImportDefaultsNote(note, for: importJob)
            }
        }
        importController.onAssetsCommitted = { [weak collections, weak folders, weak panel] in
            library.scheduleReload()
            // S19b: counts in the Catalog, Folders and Collections panels follow the import.
            collections?.scheduleRefresh()
            folders?.scheduleRefresh()
            // S19c: keywords a file declares become catalog keywords at import.
            panel?.headsChanged()
        }
        // rule-7e-lightroom-begin
        // S23b: a committed Lightroom window reloads the grid and the panels' counts, as an import chunk does.
        lightroomImporter.onCommitted = { [weak collections, weak folders, weak panel] in
            library.scheduleReload()
            collections?.scheduleRefresh()
            folders?.scheduleRefresh()
            panel?.headsChanged()
        }
        // S23c: Remove Imported Photos… is one Remove from Catalog op (one Library undo step); a
        // relink brings originals online (descriptors and thumbnails again) and may re-create
        // variants on existing photos (the grid reloads; Develop reads its record again).
        locateOriginal.removeFromCatalog = { [weak collections] variants, label in
            // nil is success (pre-build review: `?? "…"` on the optional chain turned every success into this refusal).
            guard let collections else { return "The Library is not ready." }
            return collections.removeFromCatalog(variants, label: label)
        }
        locateOriginal.onRelinked = { [weak collections, weak folders, weak develop] _, merged in
            thumbnails.invalidateLightroomPreviews()
            library.locationsChanged()
            library.scheduleReload()
            collections?.scheduleRefresh()
            folders?.scheduleRefresh()
            develop?.lightroomRelinked(merged)
            develop?.lightroomHistory?.reload()
        }
        // S19b: a folder command waits while an import or export reads the folders.
        folders.activity = { [weak importUI, weak export, weak lightroomImporter] in
            if importUI?.isRunning == true { return "An import" }
            if lightroomImporter?.isRunning == true { return "A Lightroom import" }
            if export?.hasActiveJob == true { return "An export" }
            return nil
        }
        // rule-7e-lightroom-end

        // S07 (brief 2.5): one memory-pressure source; the effective level reaches Develop (S04's
        // effects, unchanged), the thumbnail cache (flushed at warning and critical, as before) and
        // the scheduler (holds, admission, cooperative cancel).
        pressure.addObserver { [weak develop, weak thumbnails] change in
            Task { @MainActor in
                develop?.memoryPressureChanged(change.effective, simulated: change.simulated != nil)
                if change.effective >= .warning { thumbnails?.flushCache() }
            }
        }
        memorySource = SystemMemoryPressureSource(coordinator: pressure, ledger: ledger)
        if let ledger {
            // UI-test launches only: the labeled pressure simulation, scheduler.jsonl and app-metrics.jsonl.
            commandInbox = UITestCommandInbox(ledger: ledger, pressure: pressure, status: diagnosticsStatus)
            schedulerSink = schedulerLog
            let sampler = try? AppMetricsSampler(folder: ledger.folder, sources: AppMetricsSampler.Sources(
                footprint: footprint, scheduler: workScheduler, pressure: pressure, render: engine, thumbnails: thumbnails.gauge,
                interactive: develop.renderGauge, thumbnailCacheLimitBytes: ThumbnailLoader.cacheByteLimit
            ))
            sampler?.start()
            metricsSampler = sampler
        }
    }
}
