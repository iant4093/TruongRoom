import Foundation
import PhotoDomain

/// The kind of provider that decodes a photo, as the lens status needs it (S17a orchestrator note,
/// applied in S17b: "provider kind replaces `sourceIsRaw`"). A rendered file (JPEG, HEIC/HEIF,
/// TIFF, PNG; S19d-1 `imageio-rendered`) may have been corrected by its camera, so its components
/// are "unknown" and are never corrected a second time (S17 brief section 7).
public enum LensSourceProviderKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// A RAW provider (CIRAWFilter): its own lens-correction control is inspected.
    case raw
    /// The rendered-format provider (`imageio-rendered`).
    case rendered
    /// Nothing is recorded for the photo yet (no readable recipe, no inspection). Batch B1-C's
    /// rule, kept in B1-H: a file that is not *stated* to be a camera RAW reads "unknown" and is
    /// never corrected a second time; it is not assumed to be a RAW.
    case unknown

    /// The kind recorded for a photo: its recipe's provider configuration and the provider that
    /// inspected the file (S19d-1). Rendered by either fact is rendered; neither fact is
    /// ``unknown``; otherwise a RAW.
    public static func of(recipe: DevelopRecipe?, inspection: RawInspection?) -> LensSourceProviderKind {
        of(providerConfig: recipe?.providerConfig, inspection: inspection)
    }

    /// The same rule from a provider configuration alone (what the Lens panel holds).
    public static func of(providerConfig: RecipeProviderConfig?, inspection: RawInspection?) -> LensSourceProviderKind {
        if providerConfig?.isRendered == true || inspection?.isRenderedSource == true { return .rendered }
        return providerConfig != nil || inspection != nil ? .raw : .unknown
    }
}

/// What the Lens Corrections status needs to know about one photo (S17a; S17b adds the recipe).
public struct LensStatusRequest: Sendable, Hashable {
    public let shot: LensShotIdentity
    /// The provider's own lens-correction control as inspected; nil until the RAW is inspected.
    public let decoder: LensCorrectionState?
    /// The provider kind recorded for the photo (replaces S17a's `sourceIsRaw`). **The default is
    /// `unknown`** (batch B1-C): a caller that does not state that the file is a camera RAW gets
    /// "unknown" components, never one that looks correctable.
    public let providerKind: LensSourceProviderKind
    /// False when the photo cannot be rendered at all (offline, missing, changed, undecodable):
    /// the lens is still identified, and every component reads "not applied".
    public let sourceRenderable: Bool
    /// Candidate IDs the user confirmed (other-mount aliases, other-body profiles); app-wide.
    public let confirmedCandidateIDs: Set<String>
    /// S17b: the photo's own lens operations (its head recipe, or the predicted head).
    public let recipeLens: LensProfileValues
    public let recipeManual: LensManualValues
    /// S17b: the photo's EXIF orientation (resolutions are made for it).
    public let orientation: ExifOrientation

    public init(
        shot: LensShotIdentity, decoder: LensCorrectionState?, providerKind: LensSourceProviderKind = .unknown, sourceRenderable: Bool = true,
        confirmedCandidateIDs: Set<String> = [], recipeLens: LensProfileValues = .identity, recipeManual: LensManualValues = .identity,
        orientation: ExifOrientation = .up
    ) {
        self.shot = shot
        self.decoder = decoder
        self.providerKind = providerKind
        self.sourceRenderable = sourceRenderable
        self.confirmedCandidateIDs = confirmedCandidateIDs
        self.recipeLens = recipeLens
        self.recipeManual = recipeManual
        self.orientation = orientation
    }

    /// S17a's flag, now derived from the provider kind.
    public var sourceIsRaw: Bool { providerKind == .raw }

    /// Components the photo's recipe corrects in the graph (enabled, resolved, amount above 0).
    public var appliedByGraph: Set<LensComponent> { recipeLens.renderedComponents }

    /// The same request with other confirmations (the panel's Use This Profile…).
    public func with(confirmedCandidateIDs ids: Set<String>) -> LensStatusRequest {
        LensStatusRequest(
            shot: shot, decoder: decoder, providerKind: providerKind, sourceRenderable: sourceRenderable, confirmedCandidateIDs: ids,
            recipeLens: recipeLens, recipeManual: recipeManual, orientation: orientation
        )
    }
}

/// How a lens assignment is asked for (S17 brief sections 3 and 9).
public enum LensAssignmentMode: Sendable, Hashable {
    /// Apply Lens Defaults: the first matching rule, else the exact native match (or the user's
    /// confirmed candidate), else nothing (order of selection, S17 brief section 3).
    case defaults
    /// Assign Lens…: this candidate (any source; other mounts allowed) with the entered shot
    /// values (nil: from the file, else the profile's calibration for a prime).
    case candidate(id: String, focalMM: Double?, fNumber: Double?, distanceM: Double?)
    /// A rule, by its ID (Apply Lens Rules; a re-applied rule).
    case rule(id: String)
    /// The photo's own assignment re-resolved: Update Lens Corrections to Current Database, or a
    /// new per-photo aperture or focal length (nil keeps the stored value).
    case reresolve(LensProfileValues, fNumber: Double?, focalMM: Double?)
}

public struct LensAssignmentRequest: Sendable, Hashable {
    public let shot: LensShotIdentity
    public let orientation: ExifOrientation
    public let confirmedCandidateIDs: Set<String>
    public let mode: LensAssignmentMode

    public init(shot: LensShotIdentity, orientation: ExifOrientation, confirmedCandidateIDs: Set<String> = [], mode: LensAssignmentMode) {
        self.shot = shot
        self.orientation = orientation
        self.confirmedCandidateIDs = confirmedCandidateIDs
        self.mode = mode
    }
}

/// The outcome of resolving a lens for one photo.
public enum LensAssignmentResult: Sendable, Hashable {
    /// The assignment to write (its `resolved` may be nil when nothing could be resolved, with the
    /// reason in its flags), and the step it is.
    case assigned(LensAssignment, step: LensAssignStep)
    /// Nothing to assign (no rule, no exact match, unknown candidate); the reason is shown.
    case notAssigned(LensNotAppliedReason)
    /// The database or the imported profile could not be read.
    case unavailable(PhotoError)
}

/// One row of the Assign Lens sheet (S17 brief section 9 item 2).
public struct LensAssignOption: Sendable, Hashable, Identifiable {
    public let candidate: LensCandidate
    /// "Fujifilm X, crop 1.5" or "Canon RF, crop 1.0".
    public let calibrationText: String
    /// Calibrated focal lengths, apertures (for vignetting) and whether each component exists.
    public let focalRange: ClosedRange<Double>?
    public let apertures: [Double]
    /// Rows failing the crop gate are shown disabled with this reason.
    public let disabledReason: String?

    public var id: String { candidate.id }

    public init(candidate: LensCandidate, calibrationText: String, focalRange: ClosedRange<Double>?, apertures: [Double], disabledReason: String?) {
        self.candidate = candidate
        self.calibrationText = calibrationText
        self.focalRange = focalRange
        self.apertures = apertures
        self.disabledReason = disabledReason
    }
}

/// Lens identity and per-component correction status from the bundled lens database and the
/// profile manifest. Reading and matching happen off the main actor.
public protocol LensProfileService: AnyObject, Sendable {
    /// Loads and verifies the bundled database on first use.
    func databaseStatus() async -> LensDatabaseStatus
    func report(for request: LensStatusRequest) async -> LensCorrectionReport
}

/// S17b: resolving and assigning profiles, imported LCPs and lens rules (S17 brief sections 3, 8, 9).
/// Implemented by PhotoImaging's `LensProfileProvider` over the bundled database, the imported-profile
/// store and the rule book.
public protocol LensCorrectionResolving: AnyObject, Sendable {
    func assignment(for request: LensAssignmentRequest) async -> LensAssignmentResult
    /// The Assign Lens sheet's rows for a photo: every source, other mounts included when
    /// `includeOtherMounts`, filtered by `search` (case-insensitive words; empty: all native
    /// candidates and imported profiles), at most `limit`.
    func assignOptions(for shot: LensShotIdentity, search: String, includeOtherMounts: Bool, limit: Int) async -> [LensAssignOption]
    /// Imports the chosen `.lcp` files or folders (the user's panel choice; nothing else is read).
    func importProfiles(from urls: [URL]) async -> LensProfileImportReport
    func importedProfiles() async -> [ImportedLensProfileEntry]
    /// Removing a profile never breaks a render: recipes keep their resolved terms.
    func removeImportedProfile(sha256: String) async throws(PhotoError)
    func rules() async -> LensRules
    /// Replaces the rule book durably (atomic). Never rewrites a photo.
    func saveRules(_ rules: LensRules) async throws(PhotoError)
}

/// S17b: re-resolves a copied lens assignment for the photo it is pasted or synced onto (its own
/// orientation and camera; the shot values travel with the hand-chosen assignment). Paste, Sync and
/// presets never write another photo's resolved terms (``LensSettingsRows``).
public protocol LensRecipeResolving: AnyObject, Sendable {
    /// The recipe with its lens assignment resolved for `variant`; nil when it cannot be resolved
    /// (the caller then keeps the photo's own assignment).
    func reresolved(_ recipe: DevelopRecipe, for variant: VariantID) async -> DevelopRecipe?
}

/// S17b: the bytes of the imported-profile store (PhotoFiles `ImportedLensProfileStore`). Parsing
/// and validation are the caller's (PhotoParsers through PhotoImaging): this store only lists,
/// reads and writes files, durably, inside its own folder.
public protocol ImportedLensProfileFiles: Sendable {
    /// The `.lcp` files among the chosen URLs (a folder is enumerated with bounds: at most 1,000
    /// files, depth ≤ 6, symbolic links never followed). Entries that are refused by those bounds
    /// come back as rejections with the file's own name.
    func candidates(from urls: [URL]) -> (files: [URL], rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)])
    /// ADR-142: the same walk with other bounds (Adobe's folder holds thousands of profiles). The default
    /// implementation ignores `limits` (test doubles); PhotoFiles' store honours them.
    func candidates(
        from urls: [URL], limits: LensProfileWalkLimits
    ) -> (files: [URL], rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)])
    /// The whole file, at most 8 MiB (checked before reading).
    func read(candidate: URL) throws(PhotoError) -> Data
    /// Stores `imported/<sha256>.lcp` durably (no-op when it already exists).
    func store(profile bytes: Data, sha256: String) throws(PhotoError)
    func readProfile(sha256: String) throws(PhotoError) -> Data?
    func removeProfile(sha256: String) throws(PhotoError)
    func readIndex() throws(PhotoError) -> Data?
    /// Replaces `index.json` durably (temporary file, fsync, atomic rename).
    func replaceIndex(_ bytes: Data) throws(PhotoError)
}

/// S17b: the bytes of the app-wide rule book (`LensRules.json`; PhotoFiles `LensRulesStore`).
public protocol LensRuleFiles: Sendable {
    func read() throws(PhotoError) -> Data?
    /// Replaces the file durably (temporary file, fsync, atomic rename).
    func replace(_ bytes: Data) throws(PhotoError)
}

public extension ImportedLensProfileFiles {
    func candidates(
        from urls: [URL], limits: LensProfileWalkLimits
    ) -> (files: [URL], rejected: [(fileName: String, reason: LensProfileImportReport.Rejection)]) {
        candidates(from: urls)
    }
}

// MARK: ADR-142: finding and importing Adobe lens profiles

/// The bounds of one walk over chosen or found folders: entries visited (files, folders and links, the
/// chosen items included) and depth (a file directly inside a chosen folder is at depth 1).
public struct LensProfileWalkLimits: Sendable, Hashable {
    public let maximumEntries: Int
    public let maximumDepth: Int

    public init(maximumEntries: Int, maximumDepth: Int) {
        self.maximumEntries = max(1, maximumEntries)
        self.maximumDepth = max(1, maximumDepth)
    }

    /// S17b: Import LCP… in the Develop lens panel (a few files or a folder).
    public static let chosen = LensProfileWalkLimits(maximumEntries: 1_000, maximumDepth: 6)
    /// ADR-142: Find Adobe Lens Profiles on This Mac and Settings ▸ Import LCP Files…: Adobe's folder holds
    /// thousands of profiles (Lightroom ships about 3,600 LCPs). Still bounded: 20,000 entries, depth 6.
    public static let large = LensProfileWalkLimits(maximumEntries: 20_000, maximumDepth: 6)
}

/// The two Adobe Camera Raw lens-profile folders ADR-142 item 2 allows (Adobe DNG Converter and Camera Raw
/// install their profiles there). Never the Lightroom Classic application bundle.
public enum AdobeLensProfileFolderKind: String, Sendable, Hashable, CaseIterable {
    /// `/Library/Application Support/Adobe/CameraRaw/LensProfiles`.
    case allUsers
    /// `~/Library/Application Support/Adobe/CameraRaw/LensProfiles`.
    case currentUser
}

/// Why an allowed folder was or was not read.
public enum AdobeLensProfileFolderState: Sendable, Hashable {
    /// The folder does not exist (nothing installed it).
    case notFound
    /// The folder exists but is not read: a symbolic link, reached through a link, not a folder, or inside an
    /// application bundle. The text says which.
    case refused(String)
    /// The folder exists but cannot be read (for example the sandbox or its permissions refuse it).
    case unreadable(String)
    /// Read: this many `.lcp` files were found in it (before parsing).
    case scanned(profileFiles: Int)
}

/// One allowed folder as located (not yet read): a validated URL to scan, or the reason it is not scanned.
public struct AdobeLensProfileFolderLocation: Sendable, Hashable {
    public let kind: AdobeLensProfileFolderKind
    /// The path as shown to the user, with the home folder as "~" (never the user's name).
    public let displayPath: String
    /// The validated folder to read; nil when ``unavailable`` says why not.
    public let url: URL?
    public let unavailable: AdobeLensProfileFolderState?

    public init(kind: AdobeLensProfileFolderKind, displayPath: String, url: URL?, unavailable: AdobeLensProfileFolderState?) {
        self.kind = kind
        self.displayPath = displayPath
        self.url = url
        self.unavailable = url == nil ? (unavailable ?? .notFound) : nil
    }
}

/// Locates and validates the allowed folders (PhotoFiles `AdobeLensProfileFolders`). Called only when the
/// user clicks Find; it never reads profile bytes.
public protocol AdobeLensProfileLocating: Sendable {
    func locate() -> [AdobeLensProfileFolderLocation]
}

public struct AdobeLensProfileFolderResult: Sendable, Hashable {
    public let kind: AdobeLensProfileFolderKind
    public let displayPath: String
    public let state: AdobeLensProfileFolderState

    public init(kind: AdobeLensProfileFolderKind, displayPath: String, state: AdobeLensProfileFolderState) {
        self.kind = kind
        self.displayPath = displayPath
        self.state = state
    }
}

/// Progress of a running import: `done` of `total` candidate files handled.
public struct LensProfileImportProgress: Sendable, Hashable {
    public let done: Int
    public let total: Int

    public init(done: Int, total: Int) {
        self.done = done
        self.total = total
    }
}

/// The outcome of Find Adobe Lens Profiles on This Mac.
public struct AdobeLensProfileFindResult: Sendable, Hashable {
    public let folders: [AdobeLensProfileFolderResult]
    public let report: LensProfileImportReport
    /// True when the user cancelled: what was imported before is kept (the index is consistent).
    public let cancelled: Bool

    public init(folders: [AdobeLensProfileFolderResult], report: LensProfileImportReport, cancelled: Bool) {
        self.folders = folders
        self.report = report
        self.cancelled = cancelled
    }

    /// Whether any allowed folder held at least one `.lcp` file; false shows the DNG Converter guide.
    public var foundAnyProfileFile: Bool {
        folders.contains { if case .scanned(let count) = $0.state { count > 0 } else { false } }
    }
}

/// Settings ▸ Lens Profiles (ADR-142 items 1–4): the profile sources in use, finding Adobe's profiles on this
/// Mac (user-clicked only), importing chosen files, and removing imported profiles. Implemented by
/// PhotoImaging's `LensProfileProvider`.
public protocol LensProfileSettingsService: AnyObject, Sendable {
    /// The bundled lens database's status (its lens count is the Lensfun source's count).
    func databaseStatus() async -> LensDatabaseStatus
    func importedProfiles() async -> [ImportedLensProfileEntry]
    /// Scans only the allowed Adobe folders, copies every usable RAW profile into the app's own store, and
    /// reports what was found, imported, skipped and why. Cancellable (Swift task cancellation).
    func findAdobeLensProfiles(progress: @escaping @Sendable (LensProfileImportProgress) -> Void) async -> AdobeLensProfileFindResult
    /// Imports the user's chosen `.lcp` files or folders with the large walk bound. Cancellable.
    func importChosenProfiles(from urls: [URL], progress: @escaping @Sendable (LensProfileImportProgress) -> Void) async -> LensProfileImportReport
    func removeImportedProfile(sha256: String) async throws(PhotoError)
    func removeAllImportedProfiles() async throws(PhotoError)
}
