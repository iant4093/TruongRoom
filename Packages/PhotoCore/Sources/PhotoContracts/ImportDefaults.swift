import Foundation
import PhotoDomain

// Batch B1-H (ADR-083 items 3 and 4; amends ADR-073): the import-defaults step.
//
// Import baselines are fixed bytes, so what an import adds beyond them (the lens part: a rule or
// the exact match, and Remove Chromatic Aberration; with S18b the camera part: the camera's
// default look) is ONE Library batch right after the import, `develop.importDefaults`: one
// Library undo step, one history step per photo ("Import Defaults"). It is applied only to the
// photos the finished import job registered, and only where the photo's head is still its
// import baseline, so a relaunch after a kill finishes it without ever writing over a user's
// change, and an import that added nothing does nothing.
//
// **One Reset rule** for every slice (S17b lens rows, S18b Profile row, S22b sidecars):
// - Reset returns to the state after the photo's recorded import-defaults step when it has one
//   that still stands, otherwise to its import baseline (a sidecar's settings included);
// - Reset to Defaults (S22b) returns to neutral: Apple native, no lens correction.

/// The recipe a photo had right after its recorded import-defaults step (PhotoCatalog reads it
/// from the batch tables).
public protocol ImportDefaultsBaselineReading: AnyObject, Sendable {
    /// {variant: recipe bytes} for the variants whose Reset target (`variants.baseline_revision`;
    /// a virtual copy's is its master's import baseline) has a standing import-defaults step made
    /// on exactly that baseline: applied, or reapplied after a Library redo; not one whose batch
    /// was undone in Library.
    func importDefaultsRecipes(for variants: [VariantID]) async throws -> [VariantID: Data]
}

/// **The scope of the one import-defaults step** (ADR-083 item 3; orchestrator rules 2026-10-11, the
/// same for the lens part and S18b's camera part; the names are S18b's, whose copy on
/// `s18ab-camera-looks` is deleted at its integration): the photos the finished import job added,
/// changed only while they are still exactly as imported. The step never reaches a photo of an
/// earlier import, so an import that adds nothing applies nothing; it never changes a photo whose
/// head moved off its baseline, so a default the user removed is not applied again; and a photo is
/// in at most one item of such a batch, so a step that a quit or a kill interrupted goes on at the
/// next open, **as the same batch**, without applying anything twice.
public protocol ImportDefaultsTargetReading: AnyObject, Sendable {
    /// The photos import job `job` **added** that its import-defaults step has not reached yet.
    func importDefaultsPending(importedBy job: JobID) async throws -> ImportDefaultsPending
    /// The import-defaults batches that stopped before their last target and were not undone, oldest
    /// first: the durable record that a job's step was started and not finished.
    func unfinishedImportDefaults() async throws -> [UnfinishedImportDefaults]
}

/// The photos an import job added that its import-defaults step has not reached yet (catalog
/// state only): the variants of the job's `imported` items — not the files it found already in
/// the catalog, skipped or failed; not a companion it attached to an older photo; not a virtual
/// copy — that have **no item in any `develop.importDefaults` batch**, in the job's item order. A
/// photo is in at most one such item, ever, so the step can stop and go on without reaching a
/// photo twice.
///
/// Every pending photo gets an item, so a batch always reaches its frozen count: a photo that is
/// no longer exactly as imported is recorded `skipped` (`importDefaultsEditedSinceImport`) and a
/// photo removed from the catalog since (``removed``; batch B1-H) is recorded `skipped`
/// (`importDefaultsPhotoRemoved`). Neither is ever changed.
public struct ImportDefaultsPending: Sendable, Hashable {
    public let variants: [VariantID]
    /// How many of `variants` are still exactly as imported (the head revision is the baseline
    /// revision) and not removed. A step starts only when this is at least one.
    public let untouchedCount: Int
    /// The members of `variants` that are removed from the catalog (S19b tombstones).
    public let removed: Set<VariantID>
    /// The members of `variants` whose import-time state came from a Lightroom catalog import
    /// (batch B1-I; ADR-083, ADR-072): their develop state is Lightroom's, so the lens and camera
    /// defaults are never applied on top of it. Such a photo is recorded `skipped`
    /// (`importedFromLightroom`), is never counted in ``untouchedCount`` and is never changed.
    public let importedFromLightroom: Set<VariantID>

    public init(variants: [VariantID], untouchedCount: Int, removed: Set<VariantID> = [], importedFromLightroom: Set<VariantID> = []) {
        self.variants = variants
        self.untouchedCount = untouchedCount
        self.removed = removed
        self.importedFromLightroom = importedFromLightroom
    }

    public static let none = ImportDefaultsPending(variants: [], untouchedCount: 0)
}

/// An import-defaults batch that stopped before its last target — a quit, a kill or a catalog
/// close during the step — and was not undone in Library. Everything here is catalog state: the
/// `batches` row (its recorded target count against its recorded items) and the import job its
/// items' photos were added by.
public struct UnfinishedImportDefaults: Sendable, Hashable {
    public let batchID: BatchID
    public let importJob: JobID
    /// `batches.value`, `scope`, `label`, `target_count`, `chunk_count`: a later chunk of the batch
    /// must carry exactly these.
    public let value: String
    public let scope: BatchScope
    public let label: String
    public let targetCount: Int
    public let chunkCount: Int
    /// The items it recorded: indices 0 ..< `itemCount`.
    public let itemCount: Int

    public init(batchID: BatchID, importJob: JobID, value: String, scope: BatchScope, label: String, targetCount: Int, chunkCount: Int,
                itemCount: Int) {
        self.batchID = batchID
        self.importJob = importJob
        self.value = value
        self.scope = scope
        self.label = label
        self.targetCount = targetCount
        self.chunkCount = chunkCount
        self.itemCount = itemCount
    }
}

/// Which parts of the import-defaults step an import asked for (batch B1-H): the lens part
/// (S17b/S17c) and, from S18b on, the camera part. Stored as the token of the step's durable fact.
public struct ImportDefaultsParts: Sendable, Hashable {
    public let lens: Bool
    public let camera: Bool

    /// nil when no part is asked for (then no fact is written and no step runs).
    public init?(lens: Bool, camera: Bool) {
        guard lens || camera else { return nil }
        self.lens = lens
        self.camera = camera
    }

    public static let tokens = ["lens", "camera", "lens,camera"]

    public var token: String { lens && camera ? "lens,camera" : (lens ? "lens" : "camera") }

    public init?(token: String) {
        switch token {
        case "lens": self.init(lens: true, camera: false)
        case "camera": self.init(lens: false, camera: true)
        case "lens,camera": self.init(lens: true, camera: true)
        default: return nil
        }
    }
}

/// The durable fact "import defaults are pending for import job J" (batch B1-H; orchestrator rule
/// 2026-10-11): written **in the transaction that completes the import job**
/// (``ImportStore/completeImportJob(job:generation:importDefaults:)``), so a kill between the
/// import's completion and the step's first commit leaves the request in the catalog. It is
/// settled when the step has nothing left to do for the job: its batch reached its frozen count,
/// or no photo of the job is pending and untouched.
public struct ImportDefaultsStepRequest: Sendable, Hashable {
    public let importJob: JobID
    public let parts: ImportDefaultsParts

    public init(importJob: JobID, parts: ImportDefaultsParts) {
        self.importJob = importJob
        self.parts = parts
    }
}

/// The states of the fact (`import_defaults_steps.state`, migration v11).
public enum ImportDefaultsStepState: String, Sendable, Hashable, CaseIterable {
    /// The step still has to run or to finish.
    case pending
    /// Every photo the step could change has its item (applied, unchanged or skipped).
    case finished
    /// The job added no photo the step could change (nothing imported, or all changed before it ran).
    case notNeeded
}

/// The store of the durable fact (schema 11 and later; an older catalog has none: the reads are
/// empty and the settle is a no-op).
public protocol ImportDefaultsStepStore: AnyObject, Sendable {
    /// The import jobs whose step is recorded `pending`, oldest job first.
    func pendingImportDefaultsSteps() async throws -> [ImportDefaultsStepRequest]
    /// Settles the fact of `job` if it is pending and nothing is left to do: `finished` when a
    /// photo the job added has an import-defaults item, else `notNeeded`. Returns the state the
    /// fact has afterwards (nil: the job has no fact). A fact with an unfinished batch, or with a
    /// pending photo that is still as imported, stays `pending`.
    @discardableResult
    func settleImportDefaultsStep(job: JobID) async throws -> ImportDefaultsStepState?
    /// Records the fact as `pending` when `job` has none (a job that was cancelled after it added
    /// photos never completed, so nothing wrote its fact; the step that follows writes it first).
    /// An existing fact is left as it is.
    func recordImportDefaultsStep(job: JobID, parts: ImportDefaultsParts) async throws
}

/// Batch B1-H (orchestrator decisions 2 and 4): the lens fields an **import-time step** of a photo
/// stated — its sidecar (read into the baseline) or the import's preset step. Such a field wins
/// over the import default; the default fills only what the import-time steps left untouched.
/// Detected from the steps' own records, per field: the sidecar report's applied field names
/// (`LensProfileEnable`, `AutoLateralCA`) and the preset step's applied rows (FT-165, FT-177). A
/// field stated with its default value ("off") is detected too, which the recipe alone cannot show.
public struct ImportStatedLensFields: Sendable, Hashable {
    /// Enable Profile Corrections was stated (on or off).
    public var enable: Bool
    /// Remove Chromatic Aberration was stated (on or off).
    public var chromaticAberration: Bool

    public init(enable: Bool = false, chromaticAberration: Bool = false) {
        self.enable = enable
        self.chromaticAberration = chromaticAberration
    }

    public static let enableFieldName = "LensProfileEnable"
    public static let chromaticAberrationFieldName = "AutoLateralCA"
    public static let enableRowID = "FT-165"
    public static let chromaticAberrationRowID = "FT-177"
}

public protocol ImportStatedLensReading: AnyObject, Sendable {
    /// {variant: the lens fields its import-time steps stated}; a variant without any is absent.
    func importStatedLensFields(among variants: [VariantID]) async throws -> [VariantID: ImportStatedLensFields]
}
