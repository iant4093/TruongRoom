import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S22a use cases: the hover-preview state machine (A9), the apply decision and the durable
/// `develop.applyPreset` command (A7/A8), and the import coordinator's phases (A3/A4) against a
/// fake library service. The real service is tested in PhotoInterchangeTests and, with the real
/// catalog and files, by the hosted integration test.
enum S22aSupport {
    static let capability = FakeDigester.digest(Data("capability".utf8))

    static func version(_ label: String = "v1") -> PresetVersionRecord {
        PresetVersionRecord(
            versionID: PresetVersionID(), ordinal: 1, origin: .xmpFile, sourceHash: FakeDigester.digest(Data(label.utf8)), byteLength: 100,
            typedHash: FakeDigester.digest(Data("typed \(label)".utf8)), tableVersion: "crs-fields/1", createdSequence: 1, classifications: []
        )
    }

    static func preset(_ name: String = "TV Preset", group: String = "Vectors", favorite: Bool = false) -> PresetRecord {
        let version = Self.version(name)
        return PresetRecord(
            presetID: PresetID(), name: name, group: group, favorite: favorite, externalUUID: nil, createdSequence: 1, deletedSequence: nil,
            currentVersionID: version.versionID, versions: [version]
        )
    }

    /// A report as PhotoInterchange would make it: `hundredths` nil means nothing is applicable.
    static func report(
        _ outcome: PresetOutcome, hundredths: Int?, deferred: Int = 0, adaptiveCorrections: Int = 0, destinationBlock: String? = nil
    ) -> PresetCompatibilityReport {
        var counts = PresetOutcomeCounts()
        counts.supported = hundredths == nil ? 0 : 1
        counts.deferred = deferred
        var fields: [PresetFieldReport] = []
        if hundredths != nil {
            fields.append(PresetFieldReport(name: "Exposure2012", rowID: "FT-037", outcome: .supported, reason: "", lexical: "+0.50", operation: "exposure", slice: nil))
        }
        for index in 0..<deferred {
            fields.append(PresetFieldReport(
                name: "Deferred\(index)", rowID: "FT-9\(index)", outcome: .deferred, reason: "operator not available in this build (arrives with S09)",
                lexical: "1", operation: "basicTone", slice: "S09"
            ))
        }
        let corrections = (0..<adaptiveCorrections).map {
            PresetCorrectionReport(index: $0 + 1, outcome: .deferred, reason: "needs adaptive masks (Beta 3)", adaptive: true, selectors: ["subject (candidate)"], fieldCount: 3)
        }
        return PresetCompatibilityReport(
            outcome: outcome, reasons: outcome == .unsupported ? ["requires RGB tables"] : [], fields: fields, corrections: corrections, counts: counts,
            warnings: [], capabilityHash: capability, tableVersion: "crs-fields/1",
            delta: PresetRecipeDelta(exposure: hundredths.map { ExposureValue.clamping(hundredths: $0) }),
            appliedRowIDs: hundredths == nil ? [] : ["FT-037"], destinationBlock: destinationBlock
        )
    }

    static func recipe(_ hundredths: Int = 0) -> DevelopRecipe {
        DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: S05EditServiceTests.asset), exposure: .clamping(hundredths: hundredths))
    }
}

@Suite("S22a hover preview state machine")
struct S22aHoverPreviewTests {
    @Test("The pointer must rest for the dwell: enter schedules, the elapsed dwell shows, leaving restores")
    func dwell() {
        #expect(PresetHoverPreview.dwell == 0.150)
        var machine = PresetHoverPreview()
        let first = PresetID()
        guard case .schedule(let token) = machine.enter(first) else {
            Issue.record("enter did not schedule a dwell")
            return
        }
        #expect(machine.hovered == first && machine.shown == nil, "nothing is shown before the dwell")
        #expect(machine.enter(first) == .none, "the same row does not restart the dwell")
        #expect(machine.dwellElapsed(token: token) == .show(first))
        #expect(machine.shown == first)
        #expect(machine.dwellElapsed(token: token) == .none, "already shown")
        #expect(machine.leave(first) == .restore)
        #expect(machine.hovered == nil && machine.shown == nil)
        #expect(machine.leave(first) == .none && machine.cancel() == .none, "nothing to restore twice")
    }

    @Test("Moving on within the dwell shows nothing: a stale dwell is ignored, and only the row under the pointer is shown")
    func staleDwell() {
        var machine = PresetHoverPreview()
        let first = PresetID(), second = PresetID()
        guard case .schedule(let firstToken) = machine.enter(first), case .schedule(let secondToken) = machine.enter(second) else {
            Issue.record("enter did not schedule")
            return
        }
        #expect(firstToken != secondToken)
        #expect(machine.leave(first) == .none, "the late leave of the earlier row changes nothing")
        #expect(machine.dwellElapsed(token: firstToken) == .none && machine.shown == nil)
        #expect(machine.dwellElapsed(token: secondToken) == .show(second))

        // Leaving before the dwell: nothing was shown, so nothing is restored, and the timer is stale.
        var quick = PresetHoverPreview()
        guard case .schedule(let token) = quick.enter(first) else { return }
        #expect(quick.leave(first) == .none)
        #expect(quick.dwellElapsed(token: token) == .none && quick.shown == nil && quick.hovered == nil)
    }

    @Test("From a shown row to the next: leave-then-enter restores first; enter-then-leave keeps the old preview until the new dwell")
    func rowToRow() {
        let first = PresetID(), second = PresetID()
        var machine = PresetHoverPreview()
        _ = machine.focus(first)
        #expect(machine.leave(first) == .restore)
        guard case .schedule(let token) = machine.enter(second) else { return }
        #expect(machine.dwellElapsed(token: token) == .show(second))

        var other = PresetHoverPreview()
        _ = other.focus(first)
        guard case .schedule(let next) = other.enter(second) else { return }
        #expect(other.leave(first) == .none && other.shown == first)
        #expect(other.dwellElapsed(token: next) == .show(second) && other.shown == second)
    }

    @Test("Keyboard focus shows at once; Escape (cancel) restores and makes a pending dwell stale")
    func focusAndCancel() {
        var machine = PresetHoverPreview()
        let first = PresetID(), second = PresetID()
        #expect(machine.focus(first) == .show(first))
        #expect(machine.focus(first) == .none)
        #expect(machine.focus(second) == .show(second), "arrowing to the next row replaces the preview without a restore in between")
        #expect(machine.cancel() == .restore && machine.shown == nil && machine.hovered == nil)

        guard case .schedule(let token) = machine.enter(first) else { return }
        #expect(machine.cancel() == .none, "nothing was shown yet")
        #expect(machine.dwellElapsed(token: token) == .none, "a dwell from before the cancel never shows")
    }
}

@Suite("S22a apply decision")
struct S22aApplyDecisionTests {
    @Test("A fully supported preset applies every setting; the application names the version by its source hash")
    func full() throws {
        let preset = S22aSupport.preset("TV Exposure")
        let report = S22aSupport.report(.fully, hundredths: 50)
        guard case .apply(let application) = PresetApplyCoordinator.decide(preset: preset, report: report, base: S22aSupport.recipe()) else {
            Issue.record("a fully supported preset was not applied")
            return
        }
        #expect(application.mode == .full && application.presetID == preset.presetID && application.versionID == preset.currentVersionID)
        #expect(application.sourceHash == preset.currentVersion?.sourceHash && application.capabilityHash == S22aSupport.capability)
        #expect(application.tableVersion == "crs-fields/1" && application.appliedRowIDs == ["FT-037"] && application.name == "TV Exposure")
        #expect(application.delta.exposure?.hundredths == 50 && application.historyLabel == "Preset: TV Exposure")
        #expect(EditPatch.applyPreset(application).applied(to: S22aSupport.recipe(-20)).exposure.hundredths == 50)
        #expect(EditPatch.applyPreset(application).commandKind == "develop.applyPreset")
    }

    @Test("Partial and needs-adaptive presets never apply by default: the user confirms 'supported settings only', and the label says so")
    func supportedOnly() {
        for report in [S22aSupport.report(.partial, hundredths: 25, deferred: 3), S22aSupport.report(.needsAdaptive, hundredths: -30, deferred: 1, adaptiveCorrections: 2)] {
            guard case .confirmSupportedOnly(let application) = PresetApplyCoordinator.decide(
                preset: S22aSupport.preset("TV Partial"), report: report, base: S22aSupport.recipe()
            ) else {
                Issue.record("\(report.outcome) did not ask for confirmation")
                continue
            }
            #expect(application.mode == .supportedOnly && application.historyLabel == "Preset: TV Partial (supported settings only)")
            #expect(application.delta == report.delta && report.omittedFields.count == report.counts.deferred)
        }
    }

    @Test("Nothing applicable is blocked with its reason: adaptive only, deferred only, unsupported, a camera restriction, a substitution alone")
    func blocked() {
        let preset = S22aSupport.preset()
        func reason(_ report: PresetCompatibilityReport) -> String? {
            if case .blocked(let text) = PresetApplyCoordinator.decide(preset: preset, report: report, base: S22aSupport.recipe()) { return text }
            return nil
        }
        #expect(reason(S22aSupport.report(.needsAdaptive, hundredths: nil, adaptiveCorrections: 2)) == "Available when adaptive masks arrive (Beta 3)")
        #expect(reason(S22aSupport.report(.partial, hundredths: nil, deferred: 4)) == "No setting of this preset can be applied in this build")
        #expect(reason(S22aSupport.report(.needsAdaptive, hundredths: nil, deferred: 2, adaptiveCorrections: 1)) == "No setting of this preset can be applied in this build")
        #expect(reason(S22aSupport.report(.unsupported, hundredths: nil)) == "This preset is unsupported in this build")
        #expect(reason(S22aSupport.report(.fully, hundredths: 50, destinationBlock: "Camera mismatch: this preset is restricted to another camera model"))
            == "Camera mismatch: this preset is restricted to another camera model")
        #expect(reason(S22aSupport.report(.fullyWithSubstitutions, hundredths: nil)) == "This preset changes no setting in this build")

        var deleted = S22aSupport.preset()
        deleted = PresetRecord(
            presetID: deleted.presetID, name: deleted.name, group: deleted.group, favorite: false, externalUUID: nil, createdSequence: 1,
            deletedSequence: nil, currentVersionID: PresetVersionID(), versions: deleted.versions
        )
        #expect(PresetApplyCoordinator.decide(preset: deleted, report: S22aSupport.report(.fully, hundredths: 50), base: S22aSupport.recipe())
            == .blocked("This preset has no current version"))
    }

    @Test("A preset whose supported settings equal the photo's values makes no command")
    func unchanged() {
        let decision = PresetApplyCoordinator.decide(preset: S22aSupport.preset(), report: S22aSupport.report(.fully, hundredths: 50), base: S22aSupport.recipe(50))
        guard case .unchanged(let note) = decision else {
            Issue.record("an identical recipe made a command: \(decision)")
            return
        }
        #expect(note.contains("nothing was changed"))
    }

    @Test("The history label stays within 256 bytes for a long name, cut on a character boundary")
    func labelBound() {
        let long = String(repeating: "é", count: 300)
        let application = PresetApplication(
            presetID: PresetID(), versionID: PresetVersionID(), sourceHash: S22aSupport.capability, capabilityHash: S22aSupport.capability,
            tableVersion: "crs-fields/1", mode: .supportedOnly, name: long, appliedRowIDs: ["FT-200", "FT-037"], delta: PresetRecipeDelta(exposure: .zero)
        )
        #expect(application.historyLabel.utf8.count <= 256 && application.historyLabel.hasPrefix("Preset: é") && application.historyLabel.hasSuffix(" (supported settings only)"))
        #expect(application.appliedRowIDs == ["FT-037", "FT-200"], "row IDs are sorted (a canonical intent)")
    }
}

@Suite("S22a durable preset apply", .serialized)
struct S22aDurableApplyTests {
    final class Events: @unchecked Sendable {
        var kinds: [String] = []
        var labels: [String] = []
    }

    @MainActor
    @Test("Apply is one develop.applyPreset command: one revision on the durable path, label 'Preset: Name', provenance in the intent; ⌘Z undoes it")
    func applyAndUndo() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05EditServiceTests.asset, recipe: S05EditServiceTests.baselineBytes())
        let service = S05EditServiceTests.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        service.prepare(S05EditServiceTests.record(variant, head: baseline))
        let events = Events()
        service.onEvent = { event in
            switch event {
            case .submitted(_, _, let kind, let label, _):
                events.kinds.append("submitted " + kind)
                events.labels.append(label)
            case .queued(_, _, let kind, _, _, _, _): events.kinds.append("queued " + kind)
            case .acknowledged(_, let kind, _): events.kinds.append("acknowledged " + kind)
            default: break
            }
        }
        let preset = S22aSupport.preset("TV Exposure")
        guard case .apply(let application) = PresetApplyCoordinator.decide(
            preset: preset, report: S22aSupport.report(.fully, hundredths: 50), base: S22aSupport.recipe()
        ) else {
            Issue.record("not applicable")
            return
        }
        let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")
        let submitted = PresetApplyCoordinator.submit(application, to: variant, pin: pin, through: service)
        let ticket = try #require(submitted)
        #expect(service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Preset: TV Exposure"), "while it is being saved")
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        guard case .saved(_, let revision) = service.saveState else {
            Issue.record("not saved: \(service.saveState)")
            return
        }
        let newRevision = try #require(ticket.newRevisionID)
        #expect(revision == newRevision && store.head(variant)?.0 == newRevision && store.head(variant)?.1 == 1, "one revision")
        #expect(events.kinds == ["submitted develop.applyPreset", "queued develop.applyPreset", "acknowledged develop.applyPreset"])
        #expect(events.labels == ["Preset: TV Exposure"] && store.label(newRevision) == "Preset: TV Exposure")
        let saved = String(decoding: store.recipe(newRevision) ?? Data(), as: UTF8.self)
        #expect(saved.contains(#""ev":0.5"#) && saved.contains(#""decoderSelection":"pinned""#), "the recipe holds the delta and pins its decoder: \(saved)")
        #expect(!saved.contains("preset") && !saved.contains("Preset"), "recipes gain no preset field (document 30)")

        // The intent is what the independent verifier reads (V-P3): provenance by content hash.
        let intentBytes = try #require(store.intent(ticket.commandID))
        let intent = try #require(try JSONSerialization.jsonObject(with: intentBytes) as? [String: Any])
        #expect(intent["action"] as? String == "edit" && intent["gestureKind"] as? String == "preset")
        let patch = try #require((intent["patch"] as? [String: Any])?["applyPreset"] as? [String: Any])
        #expect(patch["sourceHash"] as? String == preset.currentVersion?.sourceHash.hex)
        #expect(patch["capabilityHash"] as? String == S22aSupport.capability.hex && patch["tableVersion"] as? String == "crs-fields/1")
        #expect(patch["presetID"] as? String == preset.presetID.description && patch["versionID"] as? String == preset.currentVersionID.description)
        #expect(patch["mode"] as? String == "full" && patch["appliedRowIDs"] as? [String] == ["FT-037"] && patch["name"] as? String == "TV Exposure")
        #expect(((patch["delta"] as? [String: Any])?["exposure"] as? [String: Any])?["hundredths"] as? Int == 50)
        #expect(!String(decoding: intentBytes, as: UTF8.self).contains("Users"), "no path in the intent")

        // ⌘Z returns to the baseline; ⇧⌘Z reapplies; a second apply of the same preset is 'unchanged'.
        #expect(await S05EditServiceTests.waitUntil { service.undoStep(for: variant) == HistoryMenuStep(enabled: true, title: "Undo Preset: TV Exposure") })
        service.undo(variant)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == baseline)
        service.redo(variant)
        #expect(await S05EditServiceTests.waitUntil { service.pendingCount == 0 })
        #expect(store.head(variant)?.0 == newRevision)
        let predicted = try #require(service.predictedRecipe(for: variant))
        #expect(predicted.exposure.hundredths == 50)
        #expect(PresetApplyCoordinator.decide(preset: preset, report: S22aSupport.report(.fully, hundredths: 50), base: predicted)
            == .unchanged("This photo already has this preset's supported settings; nothing was changed"))
    }

    @MainActor
    @Test("Apply is refused like any edit while a save failure is outstanding; nothing is queued")
    func refusedWhileFailed() async throws {
        let store = FakeEditStore()
        let variant = VariantID()
        let baseline = store.addVariant(variant, asset: S05EditServiceTests.asset, recipe: S05EditServiceTests.baselineBytes())
        let service = S05EditServiceTests.service(store)
        #expect(await S05EditServiceTests.waitUntil { service.isReady })
        service.prepare(S05EditServiceTests.record(variant, head: baseline))
        store.failures = [(PhotoError(.diskFull, safeDiagnostic: "injected ENOSPC"), 1)]
        _ = service.submit(.setExposure(.clamping(hundredths: 30)), to: variant, gesture: S05EditServiceTests.gesture())
        #expect(await S05EditServiceTests.waitUntil { service.failure != nil })
        guard case .apply(let application) = PresetApplyCoordinator.decide(
            preset: S22aSupport.preset(), report: S22aSupport.report(.fully, hundredths: 50), base: S22aSupport.recipe()
        ) else { return }
        let pin = DecoderPin(providerID: "apple.cirawfilter", decoderVersion: "9")
        #expect(PresetApplyCoordinator.submit(application, to: variant, pin: pin, through: service) == nil)
        #expect(store.head(variant)?.0 == baseline)
    }
}

/// A scripted ``PresetLibraryService``.
final class FakePresetLibrary: PresetLibraryService, @unchecked Sendable {
    private let lock = NSLock()
    let capabilityHash = S22aSupport.capability
    var library = PresetLibrarySnapshot.empty
    var loadError: PhotoError?
    var prepareError: PhotoError?
    var commitError: PhotoError?
    var changeError: PhotoError?
    var plan: PresetImportPlan?
    var reportToReturn: PresetCompatibilityReport?
    private(set) var calls: [String] = []
    private(set) var committedChoices: [[Int: PresetDuplicateChoice]] = []

    private func record(_ call: String) {
        lock.lock()
        calls.append(call)
        lock.unlock()
    }

    func load() async throws -> PresetLibraryLoad {
        record("load")
        if let loadError { throw loadError }
        return PresetLibraryLoad(snapshot: library, reclassified: 0, sweep: PresetLibrarySweep(removedSources: 0, removedStagingFolders: 0), unreadable: [])
    }

    func snapshot() async -> PresetLibrarySnapshot {
        record("snapshot")
        return library
    }

    func prepareImport(of urls: [URL]) async throws -> PresetImportPlan {
        record("prepare \(urls.count)")
        if let prepareError { throw prepareError }
        return plan ?? PresetImportPlan(importID: PresetImportID(), units: [])
    }

    func commitImport(_ importID: PresetImportID, choices: [Int: PresetDuplicateChoice]) async throws -> PresetImportReport {
        record("commit")
        // Scoped locking: NSLock.lock()/unlock() are unavailable in an async function (Swift 6).
        lock.withLock { committedChoices.append(choices) }
        if let commitError { throw commitError }
        let added = S22aSupport.preset("Imported \(library.presets.count + 1)")
        library = PresetLibrarySnapshot(sequence: library.sequence + 1, presets: library.presets + [added])
        let row = PresetImportRow(
            index: 0, unitFileName: "a.xmp", fileName: "a.xmp", origin: .xmpFile, action: .registered, name: added.name, group: added.group,
            reason: "", sourceHash: added.currentVersion?.sourceHash, summary: nil, presetID: added.presetID
        )
        return PresetImportReport(importID: importID, rows: [row], snapshot: library)
    }

    func cancelImport(_ importID: PresetImportID) async {
        record("cancel")
    }

    func report(for versionID: PresetVersionID, destination: PresetDestination?) async throws -> PresetCompatibilityReport {
        record("report \(destination?.cameraModel ?? "-")")
        guard let reportToReturn else { throw PhotoError(.sourceUnavailable, safeDiagnostic: "missing source") }
        return reportToReturn
    }

    private func change(_ call: String, _ presetID: PresetID, _ body: (PresetRecord) -> PresetRecord?) throws -> PresetLibrarySnapshot {
        record(call)
        if let changeError { throw changeError }
        let presets = library.presets.compactMap { $0.presetID == presetID ? body($0) : $0 }
        library = PresetLibrarySnapshot(sequence: library.sequence + 1, presets: presets)
        return library
    }

    private func copy(_ preset: PresetRecord, name: String? = nil, group: String? = nil, favorite: Bool? = nil) -> PresetRecord {
        PresetRecord(
            presetID: preset.presetID, name: name ?? preset.name, group: group ?? preset.group, favorite: favorite ?? preset.favorite,
            externalUUID: preset.externalUUID, createdSequence: preset.createdSequence, deletedSequence: preset.deletedSequence,
            currentVersionID: preset.currentVersionID, versions: preset.versions
        )
    }

    func rename(_ presetID: PresetID, to name: String) async throws -> PresetLibrarySnapshot {
        try change("rename", presetID) { self.copy($0, name: name) }
    }

    func setGroup(_ presetID: PresetID, to group: String) async throws -> PresetLibrarySnapshot {
        try change("group", presetID) { self.copy($0, group: group) }
    }

    func setFavorite(_ presetID: PresetID, _ favorite: Bool) async throws -> PresetLibrarySnapshot {
        try change("favorite", presetID) { self.copy($0, favorite: favorite) }
    }

    func delete(_ presetID: PresetID) async throws -> PresetLibrarySnapshot {
        try change("delete", presetID) { _ in nil }
    }
}

@Suite("S22a preset import coordinator", .serialized)
struct S22aImportCoordinatorTests {
    static let files = [URL(fileURLWithPath: "/tmp/a.xmp"), URL(fileURLWithPath: "/tmp/b.zip")]

    static func planNeedingChoice() -> PresetImportPlan {
        let member = PresetImportMember(
            index: 0, fileName: "a.xmp", status: .ready, name: "TV Preset", group: "Vectors", sourceHash: S22aSupport.capability, summary: nil,
            duplicate: .sameExternalUUID(existingName: "TV Preset")
        )
        let plain = PresetImportMember(
            index: 1, fileName: "b.xmp", status: .ready, name: "TV Other", group: "Vectors", sourceHash: S22aSupport.capability, summary: nil, duplicate: nil
        )
        return PresetImportPlan(importID: PresetImportID(), units: [
            PresetImportUnit(index: 0, fileName: "a.xmp", origin: .xmpFile, rejection: nil, members: [member]),
            PresetImportUnit(index: 1, fileName: "b.xmp", origin: .xmpFile, rejection: nil, members: [plain]),
        ])
    }

    @MainActor
    @Test("Before the library is loaded, and when it cannot be read, importing is unavailable and says why; the files stay untouched")
    func loading() async {
        let service = FakePresetLibrary()
        let coordinator = PresetImportCoordinator(service: service)
        #expect(coordinator.importBlockedReason == "The preset library is loading…" && !coordinator.isLoaded)
        await coordinator.importFiles(Self.files)
        #expect(service.calls.isEmpty && coordinator.phase == .idle, "nothing is imported before the load")

        service.loadError = PhotoError(.unsupportedFormat, safeDiagnostic: "newer")
        await coordinator.load()
        #expect(coordinator.loadFailure?.contains("newer TruongRoom") == true && coordinator.loadFailure?.contains("untouched") == true)
        #expect(coordinator.importBlockedReason == coordinator.loadFailure && !coordinator.isLoaded)
        #expect(await coordinator.rename(PresetID(), to: "x") == coordinator.loadFailure)
        service.loadError = PhotoError(.integrityFailure, safeDiagnostic: "duplicate key")
        await coordinator.load()
        #expect(coordinator.loadFailure?.contains("damaged") == true && coordinator.loadFailure?.contains("duplicate key") == true)

        service.loadError = nil
        service.library = PresetLibrarySnapshot(sequence: 1, presets: [S22aSupport.preset()])
        await coordinator.load()
        #expect(coordinator.isLoaded && coordinator.loadFailure == nil && coordinator.importBlockedReason == nil)
        #expect(coordinator.snapshot == service.library && coordinator.capabilityHash == S22aSupport.capability)
    }

    @MainActor
    @Test("An import without duplicate choices registers at once and ends in the report; dismissing returns to idle")
    func importAtOnce() async {
        let service = FakePresetLibrary()
        let coordinator = PresetImportCoordinator(service: service)
        await coordinator.load()
        await coordinator.importFiles([])
        #expect(service.calls == ["load"], "no files: nothing happens")
        await coordinator.importFiles(Self.files)
        guard case .finished(let report) = coordinator.phase else {
            Issue.record("not finished: \(coordinator.phase)")
            return
        }
        #expect(service.calls == ["load", "prepare 2", "commit"] && service.committedChoices == [[:]])
        #expect(report.count(.registered) == 1 && coordinator.snapshot == report.snapshot && coordinator.snapshot.visible.count == 1)
        #expect(coordinator.importBlockedReason == nil, "a finished report does not block the next import")
        coordinator.dismissResult()
        #expect(coordinator.phase == .idle)
    }

    @MainActor
    @Test("The same UUID with other bytes waits for the user's choice: nothing is registered before it, and cancel discards the import")
    func duplicateChoices() async {
        let service = FakePresetLibrary()
        service.plan = Self.planNeedingChoice()
        let coordinator = PresetImportCoordinator(service: service)
        await coordinator.load()
        await coordinator.importFiles(Self.files)
        guard case .awaitingChoices(let plan) = coordinator.phase else {
            Issue.record("did not wait for a choice: \(coordinator.phase)")
            return
        }
        #expect(plan.membersNeedingChoice.map(\.index) == [0] && !coordinator.choicesComplete)
        #expect(coordinator.importBlockedReason == "An import is in progress")
        await coordinator.commitChoices()
        await coordinator.importFiles(Self.files)
        #expect(service.calls == ["load", "prepare 2"], "no commit without the choice, and no second import meanwhile")

        coordinator.choices[0] = .replaceAsNewVersion
        #expect(coordinator.choicesComplete)
        await coordinator.commitChoices()
        #expect(service.committedChoices == [[0: .replaceAsNewVersion]])
        guard case .finished = coordinator.phase else {
            Issue.record("not finished: \(coordinator.phase)")
            return
        }
        #expect(coordinator.choices.isEmpty)

        // Cancel: the service discards the staged import; nothing is registered.
        coordinator.dismissResult()
        let before = coordinator.snapshot
        await coordinator.importFiles(Self.files)
        coordinator.choices[0] = .keepBoth
        await coordinator.cancelImport()
        #expect(coordinator.phase == .idle && coordinator.choices.isEmpty && coordinator.snapshot == before)
        #expect(service.calls.suffix(2) == ["prepare 2", "cancel"] && service.committedChoices.count == 1)
    }

    @MainActor
    @Test("A failed import says what happened and that nothing changed; the snapshot is re-read from the library")
    func failures() async {
        let service = FakePresetLibrary()
        let coordinator = PresetImportCoordinator(service: service)
        await coordinator.load()
        service.prepareError = PhotoError(.diskFull, safeDiagnostic: "ENOSPC")
        await coordinator.importFiles(Self.files)
        #expect(coordinator.phase == .failed("There isn't enough disk space for the preset library. Nothing was imported."))
        #expect(coordinator.importBlockedReason == nil)
        coordinator.dismissResult()

        service.prepareError = nil
        service.commitError = PhotoError(.staleGeneration, safeDiagnostic: "changed")
        await coordinator.importFiles(Self.files)
        #expect(coordinator.phase == .failed("The preset library changed in another window. Nothing was changed; try again."))
        #expect(service.calls.last == "snapshot" && coordinator.snapshot == service.library)
        #expect(PresetImportCoordinator.message(for: PhotoError(.permissionDenied, safeDiagnostic: "EACCES")).contains("can't write"))
        #expect(PresetImportCoordinator.message(for: CocoaError(.fileNoSuchFile)).contains("Nothing was changed"))
    }

    @MainActor
    @Test("Rename, group, favorite and delete update the snapshot; a failure returns its message and changes nothing; reports are typed results")
    func registryOperations() async {
        let service = FakePresetLibrary()
        let preset = S22aSupport.preset("TV One")
        service.library = PresetLibrarySnapshot(sequence: 1, presets: [preset])
        let coordinator = PresetImportCoordinator(service: service)
        await coordinator.load()
        #expect(await coordinator.rename(preset.presetID, to: "TV Renamed") == nil && coordinator.snapshot.visible.first?.name == "TV Renamed")
        #expect(await coordinator.setFavorite(preset.presetID, true) == nil && coordinator.snapshot.visible.first?.favorite == true)
        #expect(await coordinator.setGroup(preset.presetID, to: "Other") == nil && coordinator.snapshot.visible.first?.group == "Other")
        service.changeError = PhotoError(.invalidInput, safeDiagnostic: "a preset name cannot be empty")
        let before = coordinator.snapshot
        #expect(await coordinator.rename(preset.presetID, to: " ") == "That isn't possible: a preset name cannot be empty.")
        #expect(coordinator.snapshot == before)
        service.changeError = nil
        #expect(await coordinator.delete(preset.presetID) == nil && coordinator.snapshot.visible.isEmpty)

        let destination = PresetDestination(cameraModel: "Canon EOS R7")
        guard case .failure(let error) = await coordinator.report(for: preset, destination: destination) else {
            Issue.record("a missing source produced a report")
            return
        }
        #expect(error.code == .sourceUnavailable)
        service.reportToReturn = S22aSupport.report(.fully, hundredths: 50)
        #expect(await coordinator.report(for: preset, destination: destination) == .success(S22aSupport.report(.fully, hundredths: 50)))
        #expect(service.calls.suffix(2) == ["report Canon EOS R7", "report Canon EOS R7"])
    }
}
