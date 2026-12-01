import Foundation
@testable import PhotoApplication
import PhotoContracts
import PhotoDomain
import Testing

/// A look catalog with fixed contents (the store is PhotoImaging's; these tests need its values only).
final class S18FakeLooks: CameraLookCatalogProviding, @unchecked Sendable {
    let snapshot: CameraLookCatalogSnapshot

    init(_ snapshot: CameraLookCatalogSnapshot) {
        self.snapshot = snapshot
    }

    func catalog() async -> CameraLookCatalogSnapshot { snapshot }
}

/// The camera defaults file in memory, with a switchable write failure.
final class S18MemoryDefaultsFiles: CameraDefaultsFiles, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var failWrites = false
    private var writeCount = 0

    init(_ stored: Data? = nil) {
        self.stored = stored
    }

    var data: Data? { lock.withLock { stored } }
    var writes: Int { lock.withLock { writeCount } }
    func setFailWrites(_ value: Bool) { lock.withLock { failWrites = value } }

    func read() throws(PhotoError) -> Data? { lock.withLock { stored } }

    func replace(_ bytes: Data) throws(PhotoError) {
        let refused = lock.withLock { () -> Bool in
            if failWrites { return true }
            stored = bytes
            writeCount += 1
            return false
        }
        if refused { throw PhotoError(.resourceUnavailable, safeDiagnostic: "the write was refused") }
    }
}

@Suite("S18b: the Profile menu, its labels, the coverage line, Paste checks and camera defaults")
struct S18CameraLookApplicationTests {
    static func look(_ id: String = "canon-eos-r7.faithful", version: Int = 1, byte: UInt8 = 0x11, name: String = "Faithful (matched)",
                     model: String = "Canon EOS R7", decoders: [String] = ["8"], isTest: Bool = false) -> CameraLookDescriptor {
        CameraLookDescriptor(
            reference: try! CameraLookReference(id: id, version: version, sha256: try! SHA256Digest(bytes: [UInt8](repeating: byte, count: 32))),
            displayName: name, style: "Faithful", make: "Canon", model: model, providerID: "apple.cirawfilter", decoderVersions: decoders,
            source: .projectMade, license: "MIT", qualification: .unqualified, evidence: nil, fittedOSBuild: "none", isTestLook: isTest
        )
    }

    static func context(model: String? = "Canon EOS R7", decoder: String? = "8", rendered: Bool = false, profile: String? = nil) -> CameraProfileContext {
        CameraProfileContext(hasPhoto: true, make: "Canon", model: model, providerID: rendered ? "imageio-rendered" : "apple.cirawfilter",
                             decoder: decoder, isRendered: rendered, renderedProfileName: profile)
    }

    static func titles(_ menu: CameraProfileMenuModel) -> [String] {
        menu.entries.map { entry in
            switch entry {
            case .header(let title): "[\(title)]"
            case .choice(_, let title, _, let isChecked): (isChecked ? "✓" : "") + title
            case .separator: "—"
            case .note(let title, let isChecked): (isChecked ? "✓" : "") + "(\(title))"
            }
        }
    }

    @Test("U-1: the menu for an R7 RAW (decoder 8), an R7 pinned to 7, an R10 RAW, a Tier B RAW and a JPEG")
    func menus() {
        let r7 = Self.look()
        let catalog = CameraLookCatalogSnapshot(looks: [r7])
        let native = CameraLookStatusText.menu(values: .identity, context: Self.context(), catalog: catalog)
        #expect(Self.titles(native) == ["[Apple]", "✓Apple native (RAW 8)", "[Matched to this camera]", "Faithful (matched)"])
        #expect(native.selectedTitle == "Apple native (RAW 8)" && native.isEnabled && !native.offersUseNative && native.statusLine == CameraLookText.nativeStatusLine)

        let looked = CameraLookStatusText.menu(values: CameraLookValues(look: r7.reference), context: Self.context(), catalog: catalog)
        #expect(Self.titles(looked) == ["[Apple]", "Apple native (RAW 8)", "[Matched to this camera]", "✓Faithful (matched)"])
        #expect(looked.selectedTitle == "Faithful (matched)" && looked.statusLine == "Canon EOS R7 · project-made · unqualified")
        #expect(looked.infoLines.contains("No absolute color accuracy is claimed.") && looked.infoLines.contains("This is not Lightroom's Camera Faithful."))

        let pinned = CameraLookStatusText.menu(values: CameraLookValues(look: r7.reference), context: Self.context(decoder: "7"), catalog: catalog)
        #expect(Self.titles(pinned).first { $0.contains("Apple native") } == "Apple native (RAW 7)")
        #expect(pinned.statusLine == "Canon EOS R7 · project-made · unqualified · not verified for decoder 7", "RU-12")

        let r10 = CameraLookStatusText.menu(values: .identity, context: Self.context(model: "Canon EOS R10"), catalog: catalog)
        #expect(Self.titles(r10) == ["[Apple]", "✓Apple native (RAW 8)", "—", "(No matched look for Canon EOS R10)"])
        #expect(r10.choices.count == 1 && r10.isEnabled)

        let tierB = CameraLookStatusText.menu(values: .identity, context: Self.context(model: "ILCE-7M3"), catalog: catalog)
        #expect(Self.titles(tierB).last == "(No matched look for ILCE-7M3)" && tierB.headers == ["Apple"])

        let jpeg = CameraLookStatusText.menu(values: .identity, context: Self.context(decoder: nil, rendered: true, profile: "sRGB IEC61966-2.1"), catalog: catalog)
        #expect(!jpeg.isEnabled && jpeg.selectedTitle == "Embedded color profile: sRGB IEC61966-2.1" && jpeg.choices.isEmpty)
        #expect(jpeg.reason == "Camera looks apply to RAW files; this file's own color profile is used")

        let none = CameraLookStatusText.menu(values: .identity, context: .none, catalog: catalog)
        #expect(!none.isEnabled && none.entries.isEmpty && none.reason != nil)
    }

    @Test("U-3: with no look in this copy only Apple native is offered and no empty group is drawn")
    func noLooks() {
        let menu = CameraLookStatusText.menu(values: .identity, context: Self.context(), catalog: .empty)
        #expect(Self.titles(menu) == ["[Apple]", "✓Apple native (RAW 8)"] && menu.headers == ["Apple"] && menu.notices.isEmpty)
    }

    @Test("K-7 (UI model): a missing or damaged look is named, never shown as Apple native, and offers Use Apple Native; refused looks are listed; versions")
    func unavailable() {
        let r7 = Self.look()
        let other = try! CameraLookReference(id: "canon-eos-r7.faithful", version: 1, sha256: try! SHA256Digest(bytes: [UInt8](repeating: 0x99, count: 32)))
        let refused = CameraLookRefusal(name: "test.synthetic.a v1", id: "test.synthetic.a", version: 1, reason: "its file failed the integrity check")
        let catalog = CameraLookCatalogSnapshot(looks: [r7], refused: [refused])
        let missing = CameraLookStatusText.menu(values: CameraLookValues(look: other), context: Self.context(), catalog: catalog)
        #expect(missing.offersUseNative && missing.selectedTitle == "canon-eos-r7.faithful v1 — not rendered")
        #expect(missing.statusLine == "Not rendered — this photo uses camera look canon-eos-r7.faithful v1, which this copy of TruongRoom does not include")
        #expect(Self.titles(missing).contains("Apple native (RAW 8)") && !Self.titles(missing).contains("✓Apple native (RAW 8)"))
        #expect(Self.titles(missing).last == "✓(canon-eos-r7.faithful v1 (not in this copy))")
        #expect(missing.notices == ["Camera look test.synthetic.a v1 is not offered: its file failed the integrity check"], "RU-8")
        let damagedReference = try! CameraLookReference(id: "test.synthetic.a", version: 1, sha256: try! SHA256Digest(bytes: [UInt8](repeating: 0x77, count: 32)))
        let damaged = CameraLookStatusText.menu(values: CameraLookValues(look: damagedReference), context: Self.context(), catalog: catalog)
        #expect(damaged.offersUseNative && damaged.statusLine.contains("failed its integrity check") && damaged.statusLine.hasPrefix("Not rendered — "))
        #expect(CameraLookStatusText.coverage(.missing(other), decoder: "8").hasPrefix("Not rendered — "))
        #expect(CameraLookStatusText.coverage(.native, decoder: "8") == "Apple native color")
        #expect(CameraLookStatusText.coverage(.available(r7), decoder: "8") == "Faithful (matched) v1 (unqualified)")
        // The photo's own older version stays listed next to the newest one.
        let v2 = Self.look(version: 2, byte: 0x22)
        let both = CameraLookStatusText.menu(values: CameraLookValues(look: r7.reference), context: Self.context(), catalog: CameraLookCatalogSnapshot(looks: [r7, v2]))
        #expect(Self.titles(both).suffix(2) == ["Faithful (matched)", "✓Faithful (matched) v1"] && both.selectedTitle == "Faithful (matched) v1")
        // A test look is labelled synthetic wherever it is named.
        let test = Self.look("test.synthetic.a", byte: 0x55, name: "TEST LOOK A", isTest: true)
        let testMenu = CameraLookStatusText.menu(values: CameraLookValues(look: test.reference), context: Self.context(), catalog: CameraLookCatalogSnapshot(looks: [test]))
        #expect(testMenu.selectedTitle == "TEST LOOK A (synthetic)" && testMenu.infoLines.contains { $0.contains("synthetic test data") })
        #expect(CameraLookStatusText.selection(for: test).historyLabel == "Profile: TEST LOOK A (synthetic)")
    }

    /// K-7 (item 7 of the pre-build review's follow-ups): a recipe that carries a look for another
    /// camera (written by an older rule, or by hand) is refused by the render as
    /// `unsupportedOperation`. The row and the coverage line say why, Apple native stays selectable
    /// and Use Apple Native is offered; once the user picks it, the next rendered frame ends the
    /// failed state exactly as for a missing or damaged look.
    @Test("K-7 (recovery): a look for another camera reads 'not rendered', offers Apple native, and Develop leaves the failed state on the next rendered frame")
    func lookForAnotherCamera() {
        let r7 = Self.look()
        let catalog = CameraLookCatalogSnapshot(looks: [r7])
        let onR10 = CameraLookStatusText.menu(values: CameraLookValues(look: r7.reference), context: Self.context(model: "Canon EOS R10"), catalog: catalog)
        #expect(onR10.statusLine == "Not rendered — Faithful (matched) is for Canon EOS R7" && onR10.selectedTitle == "Faithful (matched) — not rendered")
        #expect(onR10.offersUseNative && onR10.isEnabled)
        #expect(Self.titles(onR10) == ["[Apple]", "Apple native (RAW 8)", "[Matched to this camera]", "✓Faithful (matched)"], "the photo's own look stays listed")
        #expect(onR10.choices.first { $0.id == CameraLookStatusText.nativeEntryID }?.selection == .native, "Apple native can be picked")
        let otherProvider = CameraProfileContext(hasPhoto: true, make: "Canon", model: "Canon EOS R7", providerID: "other.provider", decoder: "8", isRendered: false)
        let onOther = CameraLookStatusText.menu(values: CameraLookValues(look: r7.reference), context: otherProvider, catalog: catalog)
        #expect(onOther.statusLine == "Not rendered — Faithful (matched) was fitted on another RAW decoder provider" && onOther.offersUseNative)
        // The same photo and look where it applies: the usual line, no Use Apple Native.
        let onR7 = CameraLookStatusText.menu(values: CameraLookValues(look: r7.reference), context: Self.context(), catalog: catalog)
        #expect(!onR7.offersUseNative && onR7.statusLine == "Canon EOS R7 · project-made · unqualified")
        // A record without a make renders by the model (the engine's rule), so the row does not say "not rendered".
        let noMake = CameraProfileContext(hasPhoto: true, make: nil, model: "Canon EOS R7", providerID: "apple.cirawfilter", decoder: "8", isRendered: false)
        #expect(!CameraLookStatusText.menu(values: CameraLookValues(look: r7.reference), context: noMake, catalog: catalog).offersUseNative)

        // The coverage line of the refused render names the same reason; without a look it keeps S08's sentence.
        let r10Record = S04DevelopTests.record(model: "Canon EOS R10")
        let inspection = S04DevelopTests.inspection()
        let refused = DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: inspection, record: r10Record, look: .available(r7))
        #expect(refused.hasPrefix("Not rendered — Faithful (matched) is for Canon EOS R7 · ") && !refused.contains("Apple native"))
        #expect(DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: inspection, record: r10Record, look: .native).contains("white balance"))
        #expect(DevelopStatusText.coverage(state: .failed(.unsupportedOperation), inspection: inspection, record: S04DevelopTests.record(model: "Canon EOS R7"),
                                           look: .available(r7)).contains("white balance"), "a look that applies is not the reason")

        // Leaving the failed state: a rendered frame of the current recipe ends a recipe's refusal, for all three look codes alike.
        for code in [PhotoErrorCode.missingProfile, .integrityFailure, .unsupportedOperation] {
            #expect(CameraLookRenderRecovery.stateAfterPresentedFrame(.failed(code), isPlaceholder: false) == .decodable, "\(code)")
            #expect(CameraLookRenderRecovery.stateAfterPresentedFrame(.failed(code), isPlaceholder: true) == nil, "a placeholder is not a render: \(code)")
        }
        #expect(CameraLookRenderRecovery.recipeRefusalCodes == [.missingProfile, .integrityFailure, .unsupportedOperation])
        for code in PhotoErrorCode.allCases where !CameraLookRenderRecovery.recipeRefusalCodes.contains(code) {
            #expect(CameraLookRenderRecovery.stateAfterPresentedFrame(.failed(code), isPlaceholder: false) == nil, "another failure stays: \(code)")
        }
        for state in [DevelopSourceState.loading, .decodable, .changed, .offline, .missing, .unknownRecipe] {
            #expect(CameraLookRenderRecovery.stateAfterPresentedFrame(state, isPlaceholder: false) == nil)
        }
        // After the user picked Apple native the row is the native row again, and the recovered state's coverage line says so.
        let afterNative = CameraLookStatusText.menu(values: .identity, context: Self.context(model: "Canon EOS R10"), catalog: catalog)
        #expect(!afterNative.offersUseNative && afterNative.statusLine == CameraLookText.nativeStatusLine)
        #expect(DevelopStatusText.coverage(state: .decodable, inspection: inspection, record: r10Record, look: .native).contains("Apple native color"))
    }

    /// The scope of the one import-defaults step (ADR-083 item 3; decided with the pre-build review):
    /// a photo is reached only while its head is its import baseline; the report line counts per look.
    @Test("Import defaults scope: only a photo still exactly as imported is planned; the import note counts photos per look and is absent for none")
    func importDefaultsScope() throws {
        let baseline = try DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero).encoded()
        let other = try DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .clamping(hundredths: 50)).encoded()
        let first = RevisionID()
        func head(_ revision: RevisionID, _ recipe: Data, hasBaselineRevision: Bool = true, hasBaselineRecipe: Bool = true) throws -> DevelopHead {
            DevelopHead(variantID: VariantID(), assetID: AssetID(), head: revision, generation: try VariantGeneration(1), recipe: recipe,
                        recipeHash: FakeDigester.digest(recipe), baselineRevision: hasBaselineRevision ? first : nil,
                        baselineRecipe: hasBaselineRecipe ? baseline : nil)
        }
        #expect(ImportDefaultsScope.isUntouched(try head(first, baseline)), "never edited")
        #expect(!ImportDefaultsScope.isUntouched(try head(RevisionID(), other)), "edited, or already given its defaults")
        #expect(!ImportDefaultsScope.isUntouched(try head(RevisionID(), baseline)),
                "a later revision with the baseline's bytes (the user removed the default, or reset): not applied again")
        #expect(!ImportDefaultsScope.isUntouched(try head(first, other)), "a head that claims to be the baseline with other bytes")
        #expect(!ImportDefaultsScope.isUntouched(try head(first, baseline, hasBaselineRevision: false)), "a damaged history has no baseline")
        #expect(!ImportDefaultsScope.isUntouched(try head(first, baseline, hasBaselineRecipe: false)))

        #expect(ImportDefaultsScope.note(startedWith: [:]) == nil && ImportDefaultsScope.note(startedWith: ["Faithful (matched)": 0]) == nil,
                "nothing is shown when no photo started with a look")
        #expect(ImportDefaultsScope.note(startedWith: ["Faithful (matched)": 2]) == "2 photos started with Faithful (matched)")
        #expect(ImportDefaultsScope.note(startedWith: ["Faithful (matched)": 1]) == "1 photo started with Faithful (matched)")
        #expect(ImportDefaultsScope.note(startedWith: ["Vivid": 3, "Faithful (matched)": 2]) == "2 photos started with Faithful (matched) · 3 photos started with Vivid")

        let job = JobID()
        // Batch B1-J: the camera part runs inside the batch's single step (LensDefaultsBatchJob); its mode records both parts.
        #expect(LensDefaultsBatchJob.Mode.importDefaults(job: job, lens: true).importJob == job
            && LensDefaultsBatchJob.Mode.importDefaults(job: job, lens: true) == LensDefaultsBatchJob.Mode.importDefaults(job: job, lens: true, camera: true)
            && LensDefaultsBatchJob.Mode.importDefaults(job: job, lens: true, camera: false) != LensDefaultsBatchJob.Mode.importDefaults(job: job, lens: true))
        #expect(CameraLookStatusText.defaultsSkipText(ImportDefaultsScope.editedSinceImportReason) == ImportDefaultsScope.text(for: ImportDefaultsScope.editedSinceImportReason),
                "one wording for the import-defaults step's own reason")
        // The batch report row reads the one import-defaults step's own wording (batch B1-H's ImportDefaultsScope.text, which
        // the row asks first; B1HApplicationTests asserts the same sentence).
        #expect(DevelopBatchReport.Row(itemIndex: 0, variantID: VariantID(), status: .skipped, reason: ImportDefaultsScope.editedSinceImportReason, notes: []).reasonText
            == "developed since import; the import defaults were not applied over it")
    }

    /// A catalog that answers with a fixed pending list for a job and has no unfinished step.
    final class ScopeReader: ImportDefaultsTargetReading, @unchecked Sendable {
        let answers: [JobID: ImportDefaultsPending]
        init(_ answers: [JobID: ImportDefaultsPending]) { self.answers = answers }
        func importDefaultsPending(importedBy job: JobID) async throws -> ImportDefaultsPending {
            guard let answer = answers[job] else { throw PhotoError(.sourceUnavailable, safeDiagnostic: "no such job") }
            return answer
        }
        func unfinishedImportDefaults() async throws -> [UnfinishedImportDefaults] { [] }
    }

    @Test("Import defaults scope: an import that added nothing, or an unknown job, starts no batch, sends no event and leaves no note")
    @MainActor
    func importThatAddsNothing() async {
        let edits = DurableEditController(services: DurableEditController.Services(codec: FakeRecipeCodec(), digester: FakeDigester()))
        // Batch B1-J: the one import-defaults step is LensDefaultsBatchJob's, with S18b's camera part on its seam.
        let job = LensDefaultsBatchJob(edits: edits, codec: FakeRecipeCodec(), digester: FakeDigester(), record: { _ in nil },
                                       resolver: B1HImportDefaultsStepTests.FakeLensResolver())
        let part = ImportDefaultsCameraPart(record: { _ in nil }, looks: S18FakeLooks(.empty))
        job.cameraPartItems = [.cameraProfile]
        job.cameraPart = { recipe, variant in await part.apply(recipe, to: variant) }
        var events = 0, notes = 0
        job.onEvent = { _ in events += 1 }
        job.onImportDefaultsEvent = { _ in notes += 1 }
        let empty = JobID(), allEdited = JobID()
        let reader = ScopeReader([empty: .none, allEdited: ImportDefaultsPending(variants: [VariantID(), VariantID()], untouchedCount: 0)])
        #expect(await job.startImportDefaults(job: empty, lens: true, reader: reader) == nil, "the import added nothing")
        #expect(await job.startImportDefaults(job: allEdited, lens: true, reader: reader) == nil, "every photo it added has changed since")
        #expect(await job.startImportDefaults(job: JobID(), lens: true, reader: reader) == nil, "the catalog cannot answer for this job")
        #expect(await job.resumeInterrupted(lens: true, reader: reader) == nil, "no step is unfinished")
        #expect(events == 0 && notes == 0 && !job.isRunning)
        #expect(CameraLookText.importDefaultsResumed(count: 300) == "Import defaults finished after a restart: 300 photos"
            && CameraLookText.importDefaultsResumed(count: 1) == "Import defaults finished after a restart: 1 photo")
    }

    @Test("Batch B1-J: the camera part selects the camera's default look only where it applies; a look set at import wins; frozen per run")
    func cameraPart() async throws {
        let r7 = Self.look()
        let r7Record = S04DevelopTests.record(model: "Canon EOS R7")
        let r10Record = S04DevelopTests.record(model: "Canon EOS R10")
        let records = [r7Record.variantID: r7Record, r10Record.variantID: r10Record]
        let part = ImportDefaultsCameraPart(record: { records[$0] }, looks: S18FakeLooks(CameraLookCatalogSnapshot(looks: [r7])))
        let recipe = try #require(r7Record.recipe).upgradedToCurrentGraph()
        // Before a run is prepared nothing is applied (the step always prepares first).
        #expect(await part.apply(recipe, to: r7Record.variantID).recipe == recipe)
        await part.prepare(try CameraDefaults.none.setting(lookID: r7.reference.id, make: "Canon", model: "Canon EOS R7"))
        let onR7 = await part.apply(recipe, to: r7Record.variantID)
        #expect(onR7.recipe.cameraLook.look == r7.reference && onR7.note == nil)
        #expect(part.displayName(of: r7.reference) == "Faithful (matched)")
        let onR10 = await part.apply(try #require(r10Record.recipe).upgradedToCurrentGraph(), to: r10Record.variantID)
        #expect(onR10.recipe.cameraLook == .identity && onR10.note?.description == "profile.cameraLook:\(CameraDefaultDecision.noDefaultReason)")
        let unknown = await part.apply(recipe, to: VariantID())
        #expect(unknown.recipe == recipe && unknown.note?.description == "profile.cameraLook:\(CameraDefaultDecision.noRecordReason)")
        // A look in the import state (stated by an import-time step) is kept; so is a profile S18c's seam says was stated.
        let other = Self.look("test.synthetic.a", byte: 0x55)
        let stated = await part.apply(recipe.with(cameraLook: CameraLookValues(look: other.reference)), to: r7Record.variantID)
        #expect(stated.recipe.cameraLook.look == other.reference && stated.note?.reason == CameraDefaultDecision.statedAtImportReason)
        part.importStatedProfile = { _ in true }
        #expect(await part.apply(recipe, to: r7Record.variantID).recipe == recipe, "an explicit Apple native stated at import wins")
        part.importStatedProfile = nil
        // Frozen per run: new defaults apply from the next prepare only.
        #expect(CameraPartRule.isWanted(try CameraDefaults.none.setting(lookID: r7.reference.id, make: "Canon", model: "Canon EOS R7")))
        #expect(!CameraPartRule.isWanted(.none), "off out of the box (U18-8)")
        await part.prepare(.none)
        #expect(await part.apply(recipe, to: r7Record.variantID).recipe == recipe)
        #expect(CameraLookStatusText.noteText("profile.cameraLook:\(CameraDefaultDecision.noDefaultReason)") == "Profile unchanged: no camera default is set for this camera")
        #expect(CameraLookStatusText.defaultsSkipText(CameraDefaultDecision.statedAtImportReason) != nil)
    }

    @Test("The coverage line names the profile; a missing look is said before anything else")
    func coverage() {
        let record = S04DevelopTests.record(model: "Canon EOS R7")
        let inspection = S04DevelopTests.inspection()
        let r7 = Self.look()
        let native = DevelopStatusText.coverage(state: .decodable, inspection: inspection, record: record, look: .native)
        #expect(native.hasPrefix("Apple RAW decoder 8 · Apple native color · ") && native == DevelopStatusText.coverage(state: .decodable, inspection: inspection, record: record))
        let looked = DevelopStatusText.coverage(state: .decodable, inspection: inspection, record: record, look: .available(r7))
        #expect(looked.hasPrefix("Apple RAW decoder 8 · Faithful (matched) v1 (unqualified) · "))
        let seven = DevelopStatusText.coverage(state: .decodable, inspection: inspection, record: record, look: .available(Self.look(decoders: ["7"])))
        #expect(seven.contains("Faithful (matched) v1 (unqualified) · not verified for decoder 8"))
        for state in [DevelopSourceState.decodable, .loading, .failed(.missingProfile)] {
            let missing = DevelopStatusText.coverage(state: state, inspection: inspection, record: record, look: .missing(r7.reference))
            #expect(missing.hasPrefix("Not rendered — this photo uses camera look canon-eos-r7.faithful v1") && !missing.contains("Apple native"))
        }
        #expect(DevelopStatusText.coverage(state: .failed(.missingProfile), inspection: inspection, record: record).contains("camera look"))
        #expect(DevelopStatusText.coverage(state: .offline, inspection: inspection, record: record, look: .missing(r7.reference)).contains("offline"))
        let context = CameraProfileContext(record: record, inspection: inspection.inspection)
        #expect(context.make == "Canon" && context.model == "Canon EOS R7" && context.decoder == "8" && !context.isRendered && context.hasPhoto)
    }

    @Test("U-7 (app): a pasted look is checked against the destination's own camera; the report names the skip")
    func pasteCheck() async throws {
        let r7 = Self.look()
        let r7Record = S04DevelopTests.record(model: "Canon EOS R7")
        let r10Record = S04DevelopTests.record(model: "Canon EOS R10")
        let records = [r7Record.variantID: r7Record, r10Record.variantID: r10Record]
        let checker = CameraLookRecipeChecker(record: { variant in records[variant] }, looks: S18FakeLooks(CameraLookCatalogSnapshot(looks: [r7])))
        let looked = try #require(r7Record.recipe).upgradedToCurrentGraph().with(cameraLook: CameraLookValues(look: r7.reference))
        #expect(await checker.skippedProfileNote(for: looked, variant: r7Record.variantID) == nil)
        #expect(await checker.skippedProfileNote(for: looked, variant: r10Record.variantID)?.description == "profile.cameraLook:profileOtherCamera")
        #expect(await checker.skippedProfileNote(for: looked, variant: VariantID())?.description == "profile.cameraLook:profileCameraUnknown")
        #expect(await checker.skippedProfileNote(for: looked.with(cameraLook: .identity), variant: r10Record.variantID) == nil, "Apple native always applies")
        // The make is this layer's to check (the engine compares models only): the same model under another
        // maker's name is another camera, and a context without a make cannot confirm the look's camera.
        #expect(CameraLookApplicability.reason(r7, make: "Nikon", model: "Canon EOS R7", providerID: "apple.cirawfilter", isRendered: false)
            == .otherCamera(lookCamera: "Canon EOS R7"))
        let noMake = CameraProfileContext(hasPhoto: true, make: nil, model: "Canon EOS R7", providerID: "apple.cirawfilter", decoder: "8", isRendered: false)
        #expect(CameraLookStatusText.refusal(r7, context: noMake) == "Faithful (matched) cannot be used: this photo's camera is not recorded")
        #expect(CameraLookStatusText.refusal(r7, context: Self.context()) == nil)
        let absent = CameraLookRecipeChecker(record: { variant in records[variant] }, looks: S18FakeLooks(.empty))
        #expect(await absent.skippedProfileNote(for: looked, variant: r7Record.variantID)?.description == "profile.cameraLook:cameraLookUnavailable")
        #expect(CameraLookStatusText.noteText("profile.cameraLook:profileOtherCamera") == "Profile skipped: the copied look is for another camera")
        #expect(CameraLookStatusText.noteText("lens.profileCorrections:lensProfileRawOnly") == nil)
        let row = DevelopBatchReport.Row(itemIndex: 0, variantID: r10Record.variantID, status: .applied, reason: nil,
                                         notes: ["profile.cameraLook:profileOtherCamera", "lens.profileCorrections:lensProfileRawOnly"])
        #expect(row.reasonText == "not applied: lens.profileCorrections (lensProfileRawOnly); Profile skipped: the copied look is for another camera")
        #expect(CameraLookStatusText.defaultsSkipText("cameraNoDefault") == "no camera default is set for this camera")
        // The batch report shows the sentence of a defaults skip, and still the token of a reason it does not know.
        #expect(DevelopBatchReport.Row(itemIndex: 0, variantID: r10Record.variantID, status: .skipped, reason: "cameraNoDefault", notes: []).reasonText
            == "no camera default is set for this camera")
        #expect(DevelopBatchReport.Row(itemIndex: 0, variantID: r10Record.variantID, status: .skipped, reason: "someOtherToken", notes: []).reasonText
            == "someOtherToken")
    }

    @Test("U-7, U-8 (planner): a pasted look is kept only where it applies, with the row noted; Reset returns the Profile row to the recorded import-defaults step, else to the baseline")
    func plannerPasteAndReset() async throws {
        let r7 = Self.look()
        let asset = AssetID()
        let baseline = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero)
        let pinned = baseline.upgradedToCurrentGraph().pinning(providerID: "apple.cirawfilter", decoderVersion: "8")
        let looked = pinned.with(cameraLook: CameraLookValues(look: r7.reference))
        let codec = FakeRecipeCodec(), digester = FakeDigester()
        func head(_ recipe: DevelopRecipe, variant: VariantID = VariantID()) throws -> DevelopHead {
            let bytes = try recipe.encoded()
            return DevelopHead(variantID: variant, assetID: asset, head: RevisionID(), generation: try VariantGeneration(1), recipe: bytes,
                               recipeHash: digester.sha256(of: bytes), baselineRevision: RevisionID(), baselineRecipe: try baseline.encoded())
        }
        func look(of plan: DevelopTargetPlan) throws -> CameraLookValues? {
            guard case .apply(let bytes, _) = plan.outcome else { return nil }
            return try codec.decode(bytes, ownerAssetID: asset, context: .read).cameraLook
        }
        // Paste: the source's look and Exposure onto a photo; the checker decides about the look.
        let source = SettingsSource(variantID: VariantID(), revisionID: RevisionID(), recipeHash: digester.sha256(of: try looked.encoded()),
                                    recipe: looked.with(exposure: .clamping(hundredths: 50)), displayName: nil)
        let r7Record = S04DevelopTests.record(model: "Canon EOS R7"), r10Record = S04DevelopTests.record(model: "Canon EOS R10")
        let records = [r7Record.variantID: r7Record, r10Record.variantID: r10Record]
        let checker = CameraLookRecipeChecker(record: { records[$0] }, looks: S18FakeLooks(CameraLookCatalogSnapshot(looks: [r7])))
        func paste(_ target: DevelopHead, checker: (any CameraLookRecipeChecking)?) async -> DevelopTargetPlan {
            await SettingsChunkPlanner.plan(itemIndex: 0, head: target, source: .revision(source), items: [.exposure, .cameraProfile], registry: .current,
                                            codec: codec, digester: digester, pins: FakePinResolver(version: "8"), looks: checker)
        }
        let onR7 = await paste(try head(pinned, variant: r7Record.variantID), checker: checker)
        #expect(try look(of: onR7)?.look == r7.reference && onR7.notes.isEmpty)
        let onR10 = await paste(try head(pinned, variant: r10Record.variantID), checker: checker)
        #expect(try look(of: onR10) == .identity, "the R10 keeps its own profile; Exposure still applies")
        #expect(onR10.notes == ["profile.cameraLook:profileOtherCamera"])
        // Lease 12 (S18 RU-5, V100): a skipped look brings nothing else with it. A graph-1 photo from another
        // camera whose other checked rows already match is unchanged (no graph upgrade, pin or revision); one
        // whose Exposure differs takes the Exposure and keeps its own graph version.
        let graphOne = baseline.with(exposure: .clamping(hundredths: 50))
        let sameOnR10 = await paste(try head(graphOne, variant: r10Record.variantID), checker: checker)
        #expect(sameOnR10.outcome == .unchanged && sameOnR10.notes == ["profile.cameraLook:profileOtherCamera"])
        let lookOnlyOnR10 = await SettingsChunkPlanner.plan(itemIndex: 0, head: try head(baseline, variant: r10Record.variantID), source: .revision(source),
                                                            items: [.cameraProfile], registry: .current, codec: codec, digester: digester,
                                                            pins: FakePinResolver(version: "8"), looks: checker)
        #expect(lookOnlyOnR10.outcome == .unchanged && lookOnlyOnR10.notes == ["profile.cameraLook:profileOtherCamera"])
        let exposureOnR10 = await paste(try head(baseline, variant: r10Record.variantID), checker: checker)
        guard case .apply(let exposureBytes, _) = exposureOnR10.outcome else { Issue.record("Exposure still applies"); return }
        let exposureRecipe = try codec.decode(exposureBytes, ownerAssetID: asset, context: .read)
        #expect(exposureRecipe.graphVersion == baseline.graphVersion && exposureRecipe.cameraLook == .identity && exposureRecipe.exposure == .clamping(hundredths: 50))
        let noChecker = await paste(try head(pinned, variant: r7Record.variantID), checker: nil)
        #expect(try look(of: noChecker) == .identity && noChecker.notes == ["profile.cameraLook:cameraLookUnavailable"], "without the app's check a look is never written")
        // Reset (ADR-083 item 4): to the recorded import-defaults step when the photo has one, otherwise to the baseline.
        // The job passes the app's look check to every chunk (SettingsBatchJob.plans), Reset included; without it
        // no look is ever written (the case above).
        let edited = looked.with(cameraLook: .identity).with(exposure: .clamping(hundredths: 70))
        func reset(_ target: DevelopHead, step: Data?) async -> DevelopTargetPlan {
            await SettingsChunkPlanner.plan(itemIndex: 0, head: target, source: .baseline, items: [.exposure, .cameraProfile], registry: .current,
                                            codec: codec, digester: digester, pins: FakePinResolver(version: "8"), looks: checker,
                                            importDefaultsRecipe: step)
        }
        let withStep = await reset(try head(edited, variant: r7Record.variantID), step: try looked.encoded())
        #expect(try look(of: withStep)?.look == r7.reference, "Reset returns to the look the import-defaults step selected")
        let withoutStep = await reset(try head(looked.with(exposure: .clamping(hundredths: 70)), variant: r7Record.variantID), step: nil)
        #expect(try look(of: withoutStep) == .identity, "no recorded step: Reset returns to the import baseline (Apple native)")
        let unreadableStep = await reset(try head(looked, variant: r7Record.variantID), step: Data("{".utf8))
        #expect(try look(of: unreadableStep) == .identity, "an unreadable step is never guessed: the baseline")
        let reader = ImportDefaultsBaselineReader { variants in Dictionary(uniqueKeysWithValues: variants.map { ($0, Data([1])) }) }
        #expect(try await reader.importDefaultsRecipes(for: [r7Record.variantID]) == [r7Record.variantID: Data([1])])
    }

    @Test("U-5: camera defaults — a missing file is no defaults; a corrupt file means defaults off with a notice; a failed write changes nothing")
    @MainActor
    func defaultsController() async throws {
        let r7 = Self.look()
        let looks = S18FakeLooks(CameraLookCatalogSnapshot(looks: [r7, Self.look("test.synthetic.a", byte: 0x55, model: "Canon EOS R10", isTest: true)]))
        // The decode closure is PhotoImaging's `CameraDefaultsDecoding.decode` in the app; here a stand-in that
        // accepts only the canonical bytes these tests write (the strict reader has its own tests).
        let canonical = try CameraDefaults.none.setting(lookID: r7.reference.id, make: "Canon", model: "Canon EOS R7")
        let decode: @Sendable (Data) -> CameraDefaults? = { data in
            if data == (try? canonical.encoded()) { return canonical }
            if data == (try? CameraDefaults.none.encoded()) { return CameraDefaults.none }
            return nil
        }
        let files = S18MemoryDefaultsFiles()
        let controller = CameraDefaultsController(files: files, decode: decode, looks: looks)
        await controller.load()
        #expect(controller.isLoaded && controller.notice == nil && controller.defaults == .none)
        #expect(controller.rows.map(\.camera) == ["Canon Canon EOS R7"] && controller.rows.first?.isOn == false, "off out of the box; a test look's camera is not listed")
        #expect(controller.rows.first?.title == "Start new photos with Faithful (matched)")
        let row = try #require(controller.rows.first)
        await controller.set(row, on: true)
        // Batch B1-J: the throwing call is evaluated before #expect (a `try` inside && does not compile there).
        let canonicalBytes = try canonical.encoded()
        #expect(controller.rows.first?.isOn == true && files.data == canonicalBytes && files.writes == 1)
        // A write that fails leaves the shown state and the file as they were, with a notice.
        files.setFailWrites(true)
        await controller.set(try #require(controller.rows.first), on: false)
        #expect(controller.rows.first?.isOn == true && controller.notice?.contains("not saved") == true && files.writes == 1)
        // A corrupt file: defaults off, a visible notice, never a crash.
        let corrupt = CameraDefaultsController(files: S18MemoryDefaultsFiles(Data("{not json".utf8)), decode: decode, looks: looks)
        await corrupt.load()
        #expect(corrupt.defaults == .none && corrupt.notice == CameraLookText.cameraDefaultsCorrupt && corrupt.rows.first?.isOn == false)
        // A UI-test launch lists the test look's camera too.
        let withTest = CameraDefaultsController(files: S18MemoryDefaultsFiles(), decode: decode, looks: looks, includesTestLooks: true)
        await withTest.load()
        #expect(withTest.rows.map(\.look.model) == ["Canon EOS R10", "Canon EOS R7"])
    }
}
