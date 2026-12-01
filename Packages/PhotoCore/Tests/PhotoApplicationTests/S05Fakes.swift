import Foundation
import os
import PhotoContracts
import PhotoDomain

/// An in-memory ``EditStore`` with the S05 semantics (head CAS, parent undo, redo stack,
/// idempotent replay, checkpoints) plus fault injection and a gate that holds commits, for
/// the committer and facade tests. The real store is tested in PhotoCatalogTests.
final class FakeEditStore: EditStore, @unchecked Sendable {
    struct Revision {
        let id: RevisionID
        let parent: RevisionID?
        let recipe: Data
        let hash: SHA256Digest
        let label: String
        let sequence: Int64
        /// S05a: the revision's flag, rating and label.
        var metadata: PhotoMetadata = .unmarked
        /// S20b: the creating event's action (`history_events.action`), for the History panel.
        var action = "edit"
    }

    struct Variant {
        let assetID: AssetID
        var head: RevisionID
        var generation: Int64
        var redo: [RevisionID] = []
    }

    private let lock = NSLock()
    // Internal (not private) so the S05a batch extension (S05aFakes.swift) shares the state.
    var revisions: [RevisionID: Revision] = [:]
    var revisionVariant: [RevisionID: VariantID] = [:]
    var variants: [VariantID: Variant] = [:]
    // Internal (not private) so the S20b history extension (S20bFakes.swift) shares it.
    var commands: [CommandID: (intent: Data, ack: EditAcknowledgement)] = [:]
    /// S20b: snapshots and the recorded outcomes of snapshot commands (S20bFakes.swift).
    var snapshotRecords: [SnapshotID: SnapshotRecord] = [:]
    var snapshotCommands: [CommandID: (intent: Data, outcome: SnapshotCommandOutcome)] = [:]
    /// S20b: the step count of every committed history move, in order.
    var historyMoveStepCounts: [Int] = []
    private var checkpoints: [GestureID: GestureCheckpoint] = [:]
    var sequence: Int64 = 0
    /// S05a: recorded batch chunks, batches and the Library lists (S05aFakes.swift).
    var batchCommands: [CommandID: (intent: Data, ack: BatchChunkAcknowledgement)] = [:]
    var batches: [BatchID: (header: BatchHeader, firstSequence: Int64)] = [:]
    var batchItemRecords: [BatchID: [BatchItemRecord]] = [:]
    /// Batch B1-H: variants whose import state is a revision after the baseline (`markImportState`).
    var importStates: [VariantID: RevisionID] = [:]
    var undoList: [BatchID] = []
    var redoList: [BatchID] = []
    /// S05a (C19-1(b)): a top Library undo entry this version cannot undo (another entry kind).
    var unsupportedUndoTop: String?
    /// S19c: batches without items by design (keyword definition commands), and what a Library
    /// undo or redo does to a batch's keyword definition (S19cFakes.swift; called under the lock).
    var definitionOnlyBatches: Set<BatchID> = []
    var definitionMove: ((_ source: BatchID, _ undo: Bool) -> DefinitionStatus?)?
    /// Every executed command ID in order (successful or not).
    var attempts: [CommandID] = []
    /// The next N commits fail with this error (decremented per failure).
    var failures: [(PhotoError, Int)] = []
    /// While closed, commits wait for `openGate()` (to observe pending states).
    private var gateClosed = false
    private var waitingAtGate: [CheckedContinuation<Void, Never>] = []

    /// While closed, a checkpoint write (or delete) that has reached the store waits here before it
    /// takes effect: a write "in flight" (S05 Escape race), or a kill between a write and a delete.
    let checkpointWriteGate = FakeStoreGate()
    let checkpointDeleteGate = FakeStoreGate()
    /// When set, every checkpoint delete fails with it (B1-A review item 7).
    var checkpointDeleteFailure: PhotoError?
    private var checkpointWritesCompleted = 0
    private var checkpointDeletesCompleted = 0
    var completedCheckpointWrites: Int { withLock { checkpointWritesCompleted } }
    var completedCheckpointDeletes: Int { withLock { checkpointDeletesCompleted } }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Adds a variant whose baseline head has `recipe`.
    @discardableResult
    func addVariant(_ variant: VariantID, asset: AssetID, recipe: Data) -> RevisionID {
        withLock {
            sequence += 1
            let baseline = RevisionID()
            revisions[baseline] = Revision(id: baseline, parent: nil, recipe: recipe, hash: FakeDigester.digest(recipe), label: "Import", sequence: sequence,
                                           action: "import")
            revisionVariant[baseline] = variant
            variants[variant] = Variant(assetID: asset, head: baseline, generation: 0)
            return baseline
        }
    }

    func closeGate() { withLock { gateClosed = true } }

    func openGate() {
        let waiting = withLock { () -> [CheckedContinuation<Void, Never>] in
            gateClosed = false
            defer { waitingAtGate = [] }
            return waitingAtGate
        }
        for waiter in waiting { waiter.resume() }
    }

    func passGate() async {
        let closed = withLock { gateClosed }
        guard closed else { return }
        await withCheckedContinuation { continuation in
            let resumeNow = withLock { () -> Bool in
                if !gateClosed { return true }
                waitingAtGate.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func injectedFailure() -> PhotoError? {
        guard let first = failures.first else { return nil }
        failures[0].1 -= 1
        if failures[0].1 <= 0 { failures.removeFirst() }
        return first.0
    }

    func commitRevision(_ commit: RevisionCommit) async throws -> EditAcknowledgement {
        await passGate()
        return try withLock {
            attempts.append(commit.commandID)
            if let recorded = commands[commit.commandID] {
                guard recorded.intent == commit.intent else { throw PhotoError(.invalidInput, safeDiagnostic: "reused ID") }
                return EditAcknowledgement(commandID: recorded.ack.commandID, variantID: recorded.ack.variantID, revisionID: recorded.ack.revisionID,
                                           sequence: recorded.ack.sequence, generation: recorded.ack.generation, recipeHash: recorded.ack.recipeHash, replayed: true)
            }
            if let failure = injectedFailure() { throw failure }
            guard var variant = variants[commit.variantID] else { throw PhotoError(.invalidInput, safeDiagnostic: "no variant") }
            guard variant.head == commit.baseRevisionID, variant.generation == commit.expectedGeneration.rawValue else {
                throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale")
            }
            sequence += 1
            // S05a (V46): every non-metadata revision copies the base's flag, rating and label.
            revisions[commit.newRevisionID] = Revision(id: commit.newRevisionID, parent: commit.baseRevisionID, recipe: commit.recipe,
                                                       hash: commit.recipeHash, label: commit.label, sequence: sequence,
                                                       metadata: commit.metadata ?? revisions[commit.baseRevisionID]?.metadata ?? .unmarked,
                                                       action: commit.action.rawValue)
            revisionVariant[commit.newRevisionID] = commit.variantID
            variant.head = commit.newRevisionID
            variant.generation += 1
            variant.redo = []
            variants[commit.variantID] = variant
            if let gesture = commit.completesGesture { checkpoints[gesture] = nil }
            let ack = EditAcknowledgement(commandID: commit.commandID, variantID: commit.variantID, revisionID: commit.newRevisionID,
                                          sequence: try CommandSequence(sequence), generation: try VariantGeneration(variant.generation),
                                          recipeHash: commit.recipeHash, replayed: false)
            commands[commit.commandID] = (commit.intent, ack)
            return ack
        }
    }

    func moveHead(_ move: HeadMove) async throws -> EditAcknowledgement {
        await passGate()
        return try withLock {
            attempts.append(move.commandID)
            if let recorded = commands[move.commandID] { return recorded.ack }
            if let failure = injectedFailure() { throw failure }
            guard var variant = variants[move.variantID], variant.head == move.from, variant.generation == move.expectedGeneration.rawValue else {
                throw PhotoError(.staleGeneration, retryability: .permanent, safeDiagnostic: "stale")
            }
            switch move.direction {
            case .undo:
                guard revisions[move.from]?.parent == move.to else { throw PhotoError(.invalidInput, safeDiagnostic: "not parent") }
                variant.redo.append(move.from)
            case .redo:
                guard variant.redo.last == move.to else { throw PhotoError(.invalidInput, safeDiagnostic: "not redo top") }
                variant.redo.removeLast()
            }
            sequence += 1
            variant.head = move.to
            variant.generation += 1
            variants[move.variantID] = variant
            let ack = EditAcknowledgement(commandID: move.commandID, variantID: move.variantID, revisionID: move.to,
                                          sequence: try CommandSequence(sequence), generation: try VariantGeneration(variant.generation),
                                          recipeHash: revisions[move.to]!.hash, replayed: false)
            commands[move.commandID] = (move.intent, ack)
            return ack
        }
    }

    func historyState(for variantID: VariantID) async throws -> VariantHistoryState {
        try withLock {
            guard let variant = variants[variantID], let head = revisions[variant.head] else {
                throw PhotoError(.invalidInput, safeDiagnostic: "no variant")
            }
            let undo = head.parent.map { HistoryStep(target: $0, label: head.label) }
            let redo = variant.redo.last.map { HistoryStep(target: $0, label: revisions[$0]!.label) }
            return VariantHistoryState(
                variantID: variantID, assetID: variant.assetID, head: variant.head, generation: try VariantGeneration(variant.generation),
                headSequence: try CommandSequence(head.sequence), headRecipe: head.recipe, headRecipeHash: head.hash, undo: undo, redo: redo,
                headMetadata: head.metadata
            )
        }
    }

    func revisionRecord(_ revisionID: RevisionID) async throws -> RevisionRecord? {
        try withLock {
            guard let revision = revisions[revisionID], let variant = revisionVariant[revisionID] else { return nil }
            return RevisionRecord(revisionID: revisionID, variantID: variant, parentRevisionID: revision.parent,
                                  sequence: try CommandSequence(revision.sequence), recipe: revision.recipe, recipeHash: revision.hash,
                                  metadata: revision.metadata)
        }
    }

    func writeCheckpoint(_ checkpoint: GestureCheckpoint) async throws -> CheckpointWriteOutcome {
        await checkpointWriteGate.pass()
        defer { withLock { checkpointWritesCompleted += 1 } }
        return withLock {
            guard let variant = variants[checkpoint.variantID], variant.head == checkpoint.baseRevisionID,
                  variant.generation == checkpoint.baseGeneration.rawValue
            else { return .skippedStaleBase }
            if let existing = checkpoints[checkpoint.gestureID], existing.checkpointSequence >= checkpoint.checkpointSequence { return .superseded }
            checkpoints = checkpoints.filter { $0.value.variantID != checkpoint.variantID || $0.key == checkpoint.gestureID }
            checkpoints[checkpoint.gestureID] = checkpoint
            return .written
        }
    }

    func deleteCheckpoints(gestures: [GestureID]) async throws {
        await checkpointDeleteGate.pass()
        if let failure = withLock({ checkpointDeleteFailure }) { throw failure }
        withLock {
            for gesture in gestures { checkpoints[gesture] = nil }
            checkpointDeletesCompleted += 1
        }
    }

    func recoveryCheckpoints() async throws -> [GestureCheckpoint] { withLock { Array(checkpoints.values) } }

    func discardCheckpoint(_ discard: CheckpointDiscard) async throws -> CommandSequence {
        try withLock {
            checkpoints[discard.gestureID] = nil
            sequence += 1
            return try CommandSequence(sequence)
        }
    }

    // S20b: snapshots with the S05 semantics (create pins a revision of the variant and moves no
    // head; apply is a new revision copying the snapshot's recipe and keeping the head's
    // metadata; delete removes only the snapshot). Rename and update are in S20bFakes.swift.
    func createSnapshot(_ create: SnapshotCreate) async throws -> SnapshotRecord {
        await passGate()
        return try withLock {
            attempts.append(create.commandID)
            if let recorded = snapshotCommands[create.commandID] {
                guard recorded.intent == create.intent, let snapshot = recorded.outcome.snapshot else {
                    throw PhotoError(.invalidInput, safeDiagnostic: "reused ID")
                }
                return snapshot
            }
            if let failure = injectedFailure() { throw failure }
            guard let name = SnapshotNames.normalized(create.name) else { throw PhotoError(.invalidInput, safeDiagnostic: "name") }
            guard revisionVariant[create.revisionID] == create.variantID else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the pinned revision is not of the variant")
            }
            sequence += 1
            let record = SnapshotRecord(snapshotID: create.snapshotID, variantID: create.variantID, revisionID: create.revisionID, name: name,
                                        sequence: try CommandSequence(sequence))
            snapshotRecords[create.snapshotID] = record
            snapshotCommands[create.commandID] = (create.intent, SnapshotCommandOutcome(
                commandID: create.commandID, kind: EditCommandKind.snapshotCreate, sequence: record.sequence, snapshotID: create.snapshotID,
                snapshot: record
            ))
            return record
        }
    }

    func applySnapshot(_ apply: SnapshotApply) async throws -> EditAcknowledgement {
        guard let snapshot = withLock({ snapshotRecords[apply.snapshotID] }), snapshot.variantID == apply.variantID,
              let source = withLock({ revisions[snapshot.revisionID] })
        else { throw PhotoError(.invalidInput, safeDiagnostic: "no such snapshot of this variant") }
        return try await commitRevision(RevisionCommit(
            commandID: apply.commandID, kind: EditCommandKind.snapshotApply, intent: apply.intent, variantID: apply.variantID,
            baseRevisionID: apply.baseRevisionID, expectedGeneration: apply.expectedGeneration, newRevisionID: apply.newRevisionID,
            historyEventID: apply.historyEventID, action: .snapshotApply, label: HistoryLabels.snapshotApply(snapshot.name), recipe: source.recipe,
            recipeHash: source.hash
        ))
    }

    func deleteSnapshot(_ delete: SnapshotDelete) async throws -> CommandSequence {
        await passGate()
        return try withLock {
            attempts.append(delete.commandID)
            if let recorded = snapshotCommands[delete.commandID] { return recorded.outcome.sequence }
            if let failure = injectedFailure() { throw failure }
            guard snapshotRecords.removeValue(forKey: delete.snapshotID) != nil else { throw PhotoError(.invalidInput, safeDiagnostic: "no such snapshot") }
            sequence += 1
            let committed = try CommandSequence(sequence)
            snapshotCommands[delete.commandID] = (delete.intent, SnapshotCommandOutcome(
                commandID: delete.commandID, kind: EditCommandKind.snapshotDelete, sequence: committed, snapshotID: delete.snapshotID, snapshot: nil
            ))
            return committed
        }
    }

    func snapshots(for variantID: VariantID) async throws -> [SnapshotRecord] {
        withLock { snapshotRecords.values.filter { $0.variantID == variantID }.sorted { $0.sequence < $1.sequence } }
    }

    var checkpointCount: Int { withLock { checkpoints.count } }
    func head(_ variant: VariantID) -> (RevisionID, Int64)? { withLock { variants[variant].map { ($0.head, $0.generation) } } }
    func recipe(_ revision: RevisionID) -> Data? { withLock { revisions[revision]?.recipe } }
    /// S22a: the intent bytes a committed command recorded.
    func intent(_ command: CommandID) -> Data? { withLock { commands[command]?.intent } }
    // `label(_:)` is declared in S04bFakes.swift (S04b's and S22a's tests share it).
}

/// A test ``RecipeCodec`` (PhotoApplicationTests cannot import PhotoCatalog's strict codec):
/// reads the fields S05, S09, S16, S16b and S17b recipes have, with JSONSerialization.
struct FakeRecipeCodec: RecipeCodec {
    func decode(_ bytes: Data, ownerAssetID: AssetID, context: RecipeDecodeContext) throws(PhotoError) -> DevelopRecipe {
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              object["sourceAssetID"] as? String == ownerAssetID.description,
              let provider = object["providerConfig"] as? [String: Any]
        else { throw PhotoError(context == .write ? .invalidInput : .integrityFailure, safeDiagnostic: "fake decode failed") }
        // ADR-101: the recorded built-in lens correction, when present.
        var builtIn: BuiltInLensCorrection?
        if let member = provider["builtInLensCorrection"] as? [String: Any], let policy = (member["policy"] as? NSNumber)?.intValue,
           let rule = member["rule"] as? String, let value = member["value"] as? String {
            builtIn = BuiltInLensCorrection(enabled: value == "on", policy: policy, rule: rule)
        }
        let config: RecipeProviderConfig = provider["decoderSelection"] as? String == "pinned"
            ? .pinned(providerID: provider["providerID"] as? String ?? "", decoderVersion: provider["decoderVersion"] as? String ?? "",
                      builtInLensCorrection: builtIn)
            : RecipeProviderConfig(builtInLensCorrection: builtIn)
        var exposure = ExposureValue.zero
        var tone = BasicToneValues.identity
        var whiteBalance = WhiteBalanceSetting.asShot
        var detailBand = DetailBandValues.identity
        var presence = PresenceValues.identity
        var mixer = ColorMixerValues.identity
        var curve = ToneCurveValues.identity
        var grade = ColorGradeValues.identity
        var vignette = VignetteValues.identity
        var grain = GrainValues.identity
        var crop = CropValues.identity
        var perspective = PerspectiveValues.identity
        var lensProfile = LensProfileValues.identity
        var lensManual = LensManualValues.identity
        var cameraLook = CameraLookValues.identity
        var dehaze = DehazeValues.identity
        var sharpen = SharpenValues.defaults
        var noiseReduction = NoiseReductionValues.defaults
        for operation in object["operations"] as? [[String: Any]] ?? [] {
            // ADR-130: dehaze version 1 is read; a later version is refused like the strict codec, never skipped.
            if operation["id"] as? String == DehazeStatus.operationID {
                let version = (operation["version"] as? NSNumber)?.intValue ?? 0
                guard DehazeValues.renderableVersions.contains(version) else {
                    throw PhotoError(context == .write ? .invalidInput : .unsupportedOperation,
                                     safeDiagnostic: "fake: operation dehaze version \(version) is not available in this build")
                }
                let amount = ((operation["params"] as? [String: Any])?["amount"] as? NSNumber)?.intValue ?? 0
                dehaze = DehazeValues.identity.with(amount: amount)
            }
            guard let params = operation["params"] as? [String: Any] else { continue }
            // S08: whiteBalance v1 (mode, integer kelvin, integer tint).
            if operation["id"] as? String == "whiteBalance", let mode = (params["mode"] as? String).flatMap(WhiteBalanceMode.init(rawValue:)),
               let temperature = (params["temperature"] as? NSNumber)?.intValue, let tint = (params["tint"] as? NSNumber)?.intValue {
                whiteBalance = .clamping(mode: mode, temperature: temperature, tint: tint)
            }
            // S14: detailBand v1 (clarity, texture).
            if operation["id"] as? String == DetailBandValues.operationID {
                let value: (String) -> Int = { (params[$0] as? NSNumber)?.intValue ?? 0 }
                detailBand = DetailBandValues.identity.with(.clarity, value("clarity")).with(.texture, value("texture"))
            }
            // S13: sharpen v1 (amount, radiusTenths, detail, masking) and noiseReduction v1 (six fields).
            if operation["id"] as? String == SharpenValues.operationID {
                let value: (String, Int) -> Int = { (params[$0] as? NSNumber)?.intValue ?? $1 }
                sharpen = SharpenValues.defaults.with(.amount, value("amount", 0)).with(.radius, value("radiusTenths", 10))
                    .with(.detail, value("detail", 25)).with(.masking, value("masking", 0))
            }
            if operation["id"] as? String == NoiseReductionValues.operationID {
                for field in NoiseReductionField.allCases {
                    if let value = (params[field.rawValue] as? NSNumber)?.intValue { noiseReduction = noiseReduction.with(field, value) }
                }
            }
            if operation["id"] as? String == "exposure", let ev = params["ev"] as? Double {
                exposure = ExposureValue.clamping(hundredths: Int((ev * 100).rounded()))
            }
            // S09: basicTone v1 (all five fields since S09b).
            if operation["id"] as? String == "basicTone" {
                let value: (String) -> Int = { (params[$0] as? NSNumber)?.intValue ?? 0 }
                tone = BasicToneValues.identity.with(.contrast, value("contrast")).with(.highlights, value("highlights"))
                    .with(.shadows, value("shadows")).with(.whites, value("whites")).with(.blacks, value("blacks"))
            }
            // S10: presence v1 and colorMixer v1 (graph v3).
            if operation["id"] as? String == "presence" {
                let value: (String) -> Int = { (params[$0] as? NSNumber)?.intValue ?? 0 }
                presence = PresenceValues.identity.with(.saturation, value("saturation")).with(.vibrance, value("vibrance"))
            }
            if operation["id"] as? String == "colorMixer" {
                let list: (String) -> [Int] = { (params[$0] as? [NSNumber])?.map(\.intValue) ?? [] }
                mixer = ColorMixerValues.identity.with(mode: MixerMode(rawValue: params["mode"] as? String ?? "") ?? .color)
                    .with(.hue, values: list("hue")).with(.saturation, values: list("saturation"))
                    .with(.luminance, values: list("luminance")).with(.gray, values: list("gray"))
            }
            // S11: toneCurve v1 (graph v3).
            if operation["id"] as? String == "toneCurve" {
                let knots: (String) -> [CurveKnot] = { key in
                    (params[key] as? [[NSNumber]])?.compactMap { $0.count == 2 ? CurveKnot(x: $0[0].intValue, y: $0[1].intValue) : nil } ?? []
                }
                for kind in CurveKind.allCases { curve = curve.with(kind, knots: knots(kind.rawValue)) }
                let parametric = params["parametric"] as? [String: Any] ?? [:]
                let value: (String) -> Int = { (parametric[$0] as? NSNumber)?.intValue ?? 0 }
                let splits = (parametric["splits"] as? [NSNumber])?.map(\.intValue) ?? ParametricCurveValues.defaultSplits
                if let stored = try? ParametricCurveValues(shadows: value("shadows"), darks: value("darks"), lights: value("lights"),
                                                           highlights: value("highlights"), splits: splits) {
                    curve = curve.with(parametric: stored)
                }
            }
            // S12: colorGrade v1 (graph v3).
            if operation["id"] as? String == "colorGrade" {
                let number: (Any?) -> Int = { ($0 as? NSNumber)?.intValue ?? 0 }
                grade = ColorGradeValues.identity.with(.balance, number(params["balance"])).with(.blending, number(params["blending"]))
                for range in GradeRange.allCases {
                    let values = params[range.rawValue] as? [String: Any] ?? [:]
                    for component in GradeComponent.allCases {
                        grade = grade.with(.range(range, component), number(values[component.rawValue]))
                    }
                }
            }
            // S15: postCropVignette v1 and grain v1 (graph v3). Like the strict codec, another style is refused below.
            if operation["id"] as? String == "postCropVignette" {
                let value: (String) -> Int = { (params[$0] as? NSNumber)?.intValue ?? 0 }
                let style = VignetteStyle(rawValue: params["style"] as? String ?? "") ?? .highlightPriority
                vignette = (try? VignetteValues(amount: value("amount"), midpoint: value("midpoint"), roundness: value("roundness"),
                                                feather: value("feather"), highlights: value("highlights"), style: style)) ?? .identity
            }
            if operation["id"] as? String == "grain" {
                let value: (String) -> Int = { (params[$0] as? NSNumber)?.intValue ?? 0 }
                // ADR-103: the recorded version (1 or 4) is kept.
                grain = (try? GrainValues(amount: value("amount"), size: value("size"), roughness: value("roughness"),
                                          seed: (params["seed"] as? NSNumber)?.uint32Value,
                                          version: (operation["version"] as? NSNumber)?.intValue ?? 1)) ?? .identity
            }
            // S16: crop v1 (graph v3). Edges are millionths, the angle hundredths.
            if operation["id"] as? String == "crop" {
                let number: (String) -> Double = { (params[$0] as? NSNumber)?.doubleValue ?? 0 }
                let units: (String) -> Int = { Int((number($0) * 1_000_000).rounded()) }
                var aspect = CropAspect.original
                if let text = params["aspect"] as? String, text == "free" { aspect = .free }
                if let ratio = params["aspect"] as? [String: Any] {
                    aspect = .ratio(width: (ratio["w"] as? NSNumber)?.intValue ?? 0, height: (ratio["h"] as? NSNumber)?.intValue ?? 0)
                }
                guard let dihedral = try? DihedralTransform(quarterTurns: Int(number("quarterTurns")), flipH: params["flipH"] as? Bool ?? false),
                      let values = try? CropValues(
                          left: units("left"), top: units("top"), right: units("right"), bottom: units("bottom"),
                          angleHundredths: Int((number("angle") * 100).rounded()), aspect: aspect, dihedral: dihedral,
                          constrain: params["constrain"] as? Bool ?? false
                      )
                else { throw PhotoError(context == .write ? .invalidInput : .integrityFailure, safeDiagnostic: "fake: crop rejected") }
                crop = values
            }
            // S16b: perspective v1. Rotate, x and y are tenths.
            if operation["id"] as? String == "perspective" {
                let number: (String) -> Double = { (params[$0] as? NSNumber)?.doubleValue ?? 0 }
                guard let values = try? PerspectiveValues(
                    vertical: Int(number("vertical")), horizontal: Int(number("horizontal")), rotateTenths: Int((number("rotate") * 10).rounded()),
                    aspect: Int(number("aspect")), scale: Int(number("scale")), xTenths: Int((number("x") * 10).rounded()),
                    yTenths: Int((number("y") * 10).rounded()), version: (operation["version"] as? NSNumber)?.intValue ?? 1
                ) else { throw PhotoError(context == .write ? .invalidInput : .integrityFailure, safeDiagnostic: "fake: perspective rejected") }
                perspective = values
            }
            // S17b: lensProfile v1 and lensManual v1, through the Domain initializers (which validate).
            if operation["id"] as? String == LensProfileValues.operationID {
                guard let values = FakeLensParameters.profile(params) else {
                    throw PhotoError(context == .write ? .invalidInput : .integrityFailure, safeDiagnostic: "fake: lensProfile rejected")
                }
                lensProfile = values
            }
            if operation["id"] as? String == LensManualValues.operationID {
                let vignetting = params["vignetting"] as? [String: Any] ?? [:]
                guard let values = try? LensManualValues(
                    distortion: (params["distortion"] as? NSNumber)?.intValue ?? 0, vignettingAmount: (vignetting["amount"] as? NSNumber)?.intValue ?? 0,
                    vignettingMidpoint: (vignetting["midpoint"] as? NSNumber)?.intValue ?? 50
                ) else { throw PhotoError(context == .write ? .invalidInput : .integrityFailure, safeDiagnostic: "fake: lensManual rejected") }
                lensManual = values
            }
            // S18a: cameraLook v1, the reference only (as the strict codec reads it).
            if operation["id"] as? String == CameraLookValues.operationID {
                let look = params["look"] as? [String: Any] ?? [:]
                guard let hash = try? SHA256Digest(hex: look["sha256"] as? String ?? ""),
                      let reference = try? CameraLookReference(id: look["id"] as? String ?? "", version: (look["version"] as? NSNumber)?.intValue ?? 0, sha256: hash)
                else { throw PhotoError(context == .write ? .invalidInput : .integrityFailure, safeDiagnostic: "fake: cameraLook rejected") }
                cameraLook = CameraLookValues(look: reference)
            }
        }
        if vignette.usesUnsupportedStyle {
            throw PhotoError(context == .write ? .invalidInput : .unsupportedOperation, safeDiagnostic: VignetteValues.unsupportedStyleDiagnostic)
        }
        let graphVersion = (object["graphVersion"] as? NSNumber)?.uint32Value ?? BaselineRecipe.graphVersion
        return DevelopRecipe(sourceAssetID: ownerAssetID, providerConfig: config, exposure: exposure, basicTone: tone,
                             presence: presence, colorMixer: mixer, toneCurve: curve, colorGrade: grade, postCropVignette: vignette, grain: grain,
                             graphVersion: graphVersion, whiteBalance: whiteBalance, noiseReduction: noiseReduction, sharpen: sharpen,
                             detailBand: detailBand, crop: crop, perspective: perspective, lensProfile: lensProfile, lensManual: lensManual,
                             cameraLook: cameraLook, dehaze: dehaze)
    }
}

/// S17b: `lensProfile` v1 params (JSONSerialization objects) as Domain values, for the fake codec only.
enum FakeLensParameters {
    static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

    static func numbers(_ value: Any?) -> [Double] { (value as? [NSNumber])?.map(\.doubleValue) ?? [] }

    static func acm(_ value: Any?, count: Int) -> LensACMModel? {
        guard let object = value as? [String: Any] else { return nil }
        let focal = numbers(object["focal"]), center = numbers(object["imageCenter"])
        guard focal.count == 2, center.count == 2 else { return nil }
        return try? LensACMModel(focalX: focal[0], focalY: focal[1], centerX: center[0], centerY: center[1], terms: numbers(object["terms"]),
                                 termCount: count)
    }

    static func profile(_ params: [String: Any]) -> LensProfileValues? {
        var reference: LensProfileReference?
        if let profile = params["profile"] as? [String: Any] {
            guard let aspect = number(profile["calibAspect"]), let crop = number(profile["calibCrop"]), let key = profile["key"] as? String,
                  let mount = (profile["mountRelation"] as? String).flatMap(LensMountRelation.init(rawValue:)), let name = profile["name"] as? String,
                  let source = (profile["source"] as? String).flatMap(LensProfileSourceID.init(rawValue:)),
                  let version = profile["sourceVersion"] as? String,
                  let value = try? LensProfileReference(calibAspect: aspect, calibCrop: crop, key: key, mountRelation: mount, name: name,
                                                        source: source, sourceVersion: version)
            else { return nil }
            reference = value
        }
        var resolution: LensProfileResolution?
        if let resolved = params["resolved"] as? [String: Any] {
            var distortion: LensDistortionTerms?
            if let object = resolved["distortion"] as? [String: Any] {
                let terms = numbers(object["terms"])
                switch (object["model"] as? String, terms.count) {
                case ("poly3", 1): distortion = .poly3(k1: terms[0])
                case ("poly5", 2): distortion = .poly5(k1: terms[0], k2: terms[1])
                case ("ptlens", 3): distortion = .ptlens(a: terms[0], b: terms[1], c: terms[2])
                case ("acm", _): guard let model = acm(object, count: 5) else { return nil }; distortion = .acm(model)
                default: return nil
                }
            }
            var tca: LensTCATerms?
            if let object = resolved["tca"] as? [String: Any] {
                let terms = numbers(object["terms"])
                switch object["model"] as? String {
                case "linear": guard terms.count == 2 else { return nil }; tca = .linear(red: terms[0], blue: terms[1])
                case "poly3": tca = .poly3(terms)
                case "acm":
                    guard let red = acm(object["red"], count: 5), let blue = acm(object["blue"], count: 5),
                          let redScale = number((object["red"] as? [String: Any])?["scale"]),
                          let blueScale = number((object["blue"] as? [String: Any])?["scale"]),
                          let redChannel = try? LensACMChromatic(model: red, scale: redScale),
                          let blueChannel = try? LensACMChromatic(model: blue, scale: blueScale)
                    else { return nil }
                    tca = .acm(red: redChannel, blue: blueChannel)
                default: return nil
                }
            }
            var vignetting: LensVignettingTerms?
            if let object = resolved["vignetting"] as? [String: Any] {
                let terms = numbers(object["terms"])
                switch object["model"] as? String {
                case "pa": guard terms.count == 3 else { return nil }; vignetting = .pa(k1: terms[0], k2: terms[1], k3: terms[2])
                case "acm": guard let model = acm(object, count: 3) else { return nil }; vignetting = .acm(model)
                default: return nil
                }
            }
            let center = numbers(resolved["center"])
            let flags = (resolved["flags"] as? [String] ?? []).compactMap(LensResolutionFlag.init(rawValue:))
            guard center.count == 2, let orientation = (resolved["orientation"] as? NSNumber).flatMap({ ExifOrientation(rawValue: $0.intValue) }),
                  let crop = number(resolved["imageCrop"]), let focal = number(resolved["realFocal"]),
                  let value = try? LensProfileResolution(centerX: center[0], centerY: center[1], distortion: distortion, tca: tca, vignetting: vignetting,
                                                         flags: flags, imageCrop: crop, orientation: orientation, realFocal: focal)
            else { return nil }
            resolution = value
        }
        let scales = params["scales"] as? [String: Any] ?? [:]
        let selection = params["selection"] as? [String: Any] ?? [:]
        let shot = params["shot"] as? [String: Any] ?? [:]
        guard let componentScales = try? LensComponentScales(
                  distortion: (scales["distortion"] as? NSNumber)?.intValue ?? 100, tca: (scales["tca"] as? NSNumber)?.intValue ?? 100,
                  vignetting: (scales["vignetting"] as? NSNumber)?.intValue ?? 100),
              let mode = (selection["mode"] as? String).flatMap(LensSelectionMode.init(rawValue:)),
              let chosen = try? LensSelection(mode: mode, ruleID: selection["ruleID"] as? String),
              let focalSource = (shot["focalSource"] as? String).flatMap(LensValueSource.init(rawValue:)),
              let apertureSource = (shot["apertureSource"] as? String).flatMap(LensValueSource.init(rawValue:)),
              let shotValues = try? LensShotParameters(focalMM: number(shot["focalMM"]), focalSource: focalSource, fNumber: number(shot["fNumber"]),
                                                       apertureSource: apertureSource, distanceM: number(shot["distanceM"]))
        else { return nil }
        return try? LensProfileValues(enabled: params["enable"] as? Bool ?? false, profile: reference, resolved: resolution, scales: componentScales,
                                      selection: chosen, shot: shotValues)
    }
}

/// A gate a fake store call waits at while it is closed (open by default).
final class FakeStoreGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// The calls waiting at the closed gate now.
    var waiting: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.count
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    func open() {
        lock.lock()
        closed = false
        let resumed = waiters
        waiters = []
        lock.unlock()
        for waiter in resumed { waiter.resume() }
    }

    func pass() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if closed {
                waiters.append(continuation)
                lock.unlock()
            } else {
                lock.unlock()
                continuation.resume()
            }
        }
    }
}
