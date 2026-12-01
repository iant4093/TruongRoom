import Foundation
import PhotoContracts
import PhotoDomain

/// One configuration of a fan-out (S21 brief 5.6): a checked preset, or the panel's current
/// settings when no preset is checked.
public struct ExportPlanConfig: Sendable, Hashable {
    public let preset: ExportJobPresetReference?
    public let settings: ExportSettings
    public let destination: ExportDestinationSpec
    public let naming: ExportNamingSpec
    /// The folder's catalog root: the specific folder (resolved to a recorded or new
    /// `output_roots` row), or the folder chosen at Queue Export for "Choose folder later". nil
    /// for "same folder as original" and for a folder not chosen yet.
    public let folder: ExportDestination?

    public init(preset: ExportJobPresetReference?, settings: ExportSettings, destination: ExportDestinationSpec, naming: ExportNamingSpec,
                folder: ExportDestination?) {
        self.preset = preset
        self.settings = settings
        self.destination = destination
        self.naming = naming
        self.folder = destination.mode == .sameAsOriginal ? nil : folder
    }

    /// "Current settings" or the preset's name.
    public var title: String { preset?.name ?? "Current settings" }

    public func with(folder newFolder: ExportDestination?) -> ExportPlanConfig {
        ExportPlanConfig(preset: preset, settings: settings, destination: destination, naming: naming, folder: newFolder)
    }
}

/// The facts of one draft target the planners need (read from the catalog, never from the UI).
public struct ExportPlanTarget: Sendable, Hashable {
    public let variantID: VariantID
    public let sourceRootID: SourceRootID?
    public let relativePath: String
    public let captureTime: Int64?
    public let camera: String?
    public let orientedWidth: Int
    public let orientedHeight: Int
    /// INT-1: the frame after the head recipe's geometry node (crop, turns, perspective;
    /// ``ExportFrame``), which the resize applies to; the oriented size without one.
    public let frameWidth: Int
    public let frameHeight: Int
    /// The target's own status (offline, unsupported edit, …); a blocking one blocks every output.
    public let status: ExportRowStatus
    /// Removed from the draft: every output is recorded `skipped`.
    public let removed: Bool
    /// S20c: a virtual copy's name ("Copy 1", "B&W"), empty or nil for a master. The naming
    /// template's `{variantSuffix}` renders it as `-<name>` (document 32), so a copy and its
    /// master get different names from the standard template.
    public let variantLabel: String?
    /// S21e: the effective title of the revision the output is made from (the catalog's, else the
    /// one the file declared at import); nil when there is none. The naming template's `{title}`.
    public let title: String?

    /// `frame` (INT-1): the size after the head recipe's geometry node; nil means the oriented size.
    public init(variantID: VariantID, sourceRootID: SourceRootID?, relativePath: String, captureTime: Int64?, camera: String?,
                orientedWidth: Int, orientedHeight: Int, status: ExportRowStatus, removed: Bool, variantLabel: String? = nil,
                frame: OutputPixelSize? = nil, title: String? = nil) {
        self.title = title
        self.variantLabel = variantLabel
        self.variantID = variantID
        self.sourceRootID = sourceRootID
        self.relativePath = relativePath
        self.captureTime = captureTime
        self.camera = camera
        self.orientedWidth = orientedWidth
        self.orientedHeight = orientedHeight
        frameWidth = frame?.width ?? orientedWidth
        frameHeight = frame?.height ?? orientedHeight
        self.status = status
        self.removed = removed
    }

    public var fileName: String { (relativePath as NSString).lastPathComponent }
}

/// What a "same folder as original" output needs from its source root.
public enum SourceFolderAccess: Sendable, Hashable {
    /// A write grant is recorded (its `output_roots` row).
    case granted(OutputRootID)
    /// The root is read-only for the app (imported with Add) and has no grant, or the grant was
    /// revoked: "Allow TruongRoom to save into ‹folder›" (Grant…).
    case needsGrant
    /// The root is not reachable (offline volume, missing folder).
    case unavailable
}

/// Batch B1-G (batch B1-E decision 5): where a pending item of a frozen job is written when it runs.
/// A job freezes each item's folder at Queue Export. For "same folder as original" that folder is a
/// fact about the original, and the original may have moved since (a folder renamed or moved in the
/// Library while the job was interrupted: folder commands are refused only while a job is queued or
/// running). Such an item follows its original; it is never written to the path it had at Queue.
public enum ExportRunLocation: Sendable, Hashable {
    /// The frozen location still holds (always for a chosen folder).
    case frozen
    /// The original is in another folder now: the output goes there (the item is moved before
    /// anything is rendered or created).
    case moved(ExportOutputLocation)
    /// The original's folder cannot be resolved now: the item fails with this reason and nothing
    /// is written anywhere.
    case refused(ExportRunRefusal)
}

/// Why a "same folder as original" item cannot be placed when it runs.
public enum ExportRunRefusal: String, Sendable, Hashable, CaseIterable {
    /// The photo's record is gone.
    case originalGone
    /// The source root the original is in now has no write grant (it was moved to another root).
    case noGrant
    /// The original's present folder is not a name the export writer may create.
    case unsafeFolder

    /// The text stored on the failed row (no paths, docs/34).
    public var message: String {
        switch self {
        case .originalGone: "The photo is no longer in the catalog; it was not exported."
        case .noGrant: "The original is now in a folder TruongRoom may not save into. Grant it in Destination, then Retry."
        case .unsafeFolder: "The original's folder can't be used as an export folder name."
        }
    }
}

/// Where each output of a configuration goes (S21 brief 5.4). Pure: the coordinator supplies the
/// grants it read. Refusal is per output with its reason; there is never a fallback to another
/// folder.
public enum DestinationPlanner {
    public enum Resolution: Sendable, Hashable {
        case location(ExportOutputLocation)
        /// The folder is chosen at Queue Export (preflight only).
        case chosenAtQueue
        case refused(String)
        case needsGrant(SourceRootID)
    }

    public static func resolve(config: ExportPlanConfig, target: ExportPlanTarget, grants: [SourceRootID: SourceFolderAccess]) -> Resolution {
        if let problem = config.destination.subfolder.flatMap({ subfolder -> String? in
            if case .failure(let refusal) = ExportDestinationSpec.validatedSubfolder(subfolder) { return refusal.message }
            return nil
        }) {
            return .refused(problem)
        }
        let subpath = ExportDestinationSpec.outputSubpath(mode: config.destination.mode, originalRelativePath: target.relativePath,
                                                          subfolder: config.destination.subfolder)
        if let subpath, !ExportDestinationSpec.isSafeSubpath(subpath) {
            return .refused("The original's folder can't be used as an export folder name.")
        }
        switch config.destination.mode {
        case .specific:
            guard let folder = config.folder else { return .refused("Choose a destination folder") }
            return .location(ExportOutputLocation(rootID: folder.rootID, subpath: subpath))
        case .chooseLater:
            guard let folder = config.folder else { return .chosenAtQueue }
            return .location(ExportOutputLocation(rootID: folder.rootID, subpath: subpath))
        case .sameAsOriginal:
            guard let root = target.sourceRootID else { return .refused("The original's folder is unknown") }
            switch grants[root] ?? .needsGrant {
            case .granted(let outputRoot): return .location(ExportOutputLocation(rootID: outputRoot, subpath: subpath))
            case .needsGrant: return .needsGrant(root)
            case .unavailable: return .refused("The original's folder is offline")
            }
        }
    }

    /// Batch B1-G: the location of one item at run time (see ``ExportRunLocation``).
    /// - `frozen`: the item's location as recorded at Queue Export (or by an earlier move).
    /// - `originalRootID`, `originalRelativePath`: the photo's primary location **now**; nil when
    ///   its record is gone.
    /// - `grant`: the "same folder as original" grant row of that source root (a revoked row
    ///   counts: writing into it is refused later with the revoked-permission reason, as for any
    ///   item); nil when that root has none.
    public static func runLocation(
        destination: ExportJobDestination, frozen: ExportOutputLocation, originalRootID: SourceRootID?, originalRelativePath: String?,
        grant: OutputRootID?
    ) -> ExportRunLocation {
        guard destination.mode == .sameAsOriginal else { return .frozen }
        guard originalRootID != nil, let originalRelativePath else { return .refused(.originalGone) }
        guard let grant else { return .refused(.noGrant) }
        let subpath = ExportDestinationSpec.outputSubpath(mode: .sameAsOriginal, originalRelativePath: originalRelativePath,
                                                          subfolder: destination.subfolder)
        if let subpath, !ExportDestinationSpec.isSafeSubpath(subpath) { return .refused(.unsafeFolder) }
        let now = ExportOutputLocation(rootID: grant, subpath: subpath)
        return now == frozen ? .frozen : .moved(now)
    }
}
