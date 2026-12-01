import Foundation
import PhotoContracts
import PhotoDomain

/// One target of the Export draft (S06 brief 2.1): an explicit variant snapshot with the recipe
/// hash (never the revision ID as a key, docs/17:54) and revision captured when it was added.
public struct ExportDraftTarget: Sendable, Hashable, Identifiable {
    public let variantID: VariantID
    /// The head when the photo was added (nil until the catalog read returns).
    public var capturedRevisionID: RevisionID?
    public var capturedRecipeHash: SHA256Digest?
    /// Removed at preflight (a blocked row): recorded `skipped` at enqueue, never rendered.
    public var removed: Bool

    public var id: VariantID { variantID }

    public init(variantID: VariantID, capturedRevisionID: RevisionID? = nil, capturedRecipeHash: SHA256Digest? = nil, removed: Bool = false) {
        self.variantID = variantID
        self.capturedRevisionID = capturedRevisionID
        self.capturedRecipeHash = capturedRecipeHash
        self.removed = removed
    }
}

/// The draft: in memory per window (C6-11). First entry into Export snapshots the selection;
/// tab switches keep it; ⌘⇧E and "Use Current Selection" replace it visibly (C6-14).
public struct ExportDraft: Sendable, Hashable {
    public private(set) var targets: [ExportDraftTarget] = []
    /// Bumped whenever the target set changes (the UI's "Draft replaced: N photos").
    public private(set) var revision = 0

    public init() {}

    public var isEmpty: Bool { targets.isEmpty }
    public var activeTargets: [ExportDraftTarget] { targets.filter { !$0.removed } }
    public var variantIDs: [VariantID] { targets.map(\.variantID) }

    /// Replaces the targets with `ids` (deduplicated, order kept).
    public mutating func replace(with ids: [VariantID]) {
        var seen: Set<VariantID> = []
        targets = ids.filter { seen.insert($0).inserted }.map { ExportDraftTarget(variantID: $0) }
        revision += 1
    }

    /// Records the head read for a target that has none yet (the "as added" revision).
    public mutating func capture(_ variantID: VariantID, revision revisionID: RevisionID, recipeHash: SHA256Digest) {
        guard let index = targets.firstIndex(where: { $0.variantID == variantID }), targets[index].capturedRecipeHash == nil else { return }
        targets[index].capturedRevisionID = revisionID
        targets[index].capturedRecipeHash = recipeHash
    }

    public mutating func setRemoved(_ variantID: VariantID, _ removed: Bool) {
        guard let index = targets.firstIndex(where: { $0.variantID == variantID }) else { return }
        targets[index].removed = removed
    }
}

/// Why a draft row can or cannot be exported (S06 brief 3.6, 5; never color alone).
public enum ExportRowStatus: Sendable, Hashable {
    case ready
    /// The Saved head's recipe hash differs from the one captured at add time (ratings and labels
    /// keep the hash, ADR-041, so they never raise this).
    case editedSinceAdded
    /// Edits not yet durably saved, or a failed save (U6-4).
    case notSaved
    case offline
    case missing
    case changed
    /// The recipe uses an operation, version, mask, profile or accepted artifact this build cannot
    /// apply (the baseline is never rendered instead).
    case unsupportedEdit(String)
    case decoderUnavailable(String)
    case unsupportedRAW
    /// S19d-1: a rendered (non-RAW) file the rendered provider cannot develop, with its reason
    /// (CMYK, alpha channel, size…).
    case unsupportedFile(String)
    case tooLarge
    /// S21b: the size settings cannot be applied to this photo (enlarging over 4× or a side over
    /// 16,384 px; ADR-115 D-3: no output megapixel limit). The size is never silently reduced.
    case resizeRefused(String)
    case checking

    public var isBlocking: Bool {
        switch self {
        case .ready, .editedSinceAdded, .checking: false
        default: true
        }
    }

    public var title: String {
        switch self {
        case .ready: "Ready"
        case .editedSinceAdded: "Edited since added"
        case .notSaved: "Not saved: Retry or Discard in Develop"
        case .offline: "Offline"
        case .missing: "Missing"
        case .changed: "Changed on disk"
        case .unsupportedEdit: "Unsupported edit"
        case .decoderUnavailable(let version): "RAW decoder \(version) unavailable"
        case .unsupportedRAW: "Unsupported RAW"
        case .unsupportedFile(let reason): "Unsupported file: \(reason)"
        case .tooLarge: "Too large to export on this Mac in this build"
        case .resizeRefused(let reason): reason
        case .checking: "Checking…"
        }
    }

    /// The accessibility value word (`export.draft.<n>` value `status=<word>`).
    public var word: String {
        switch self {
        case .ready: "ready"
        case .editedSinceAdded: "edited"
        case .notSaved: "notSaved"
        case .offline: "offline"
        case .missing: "missing"
        case .changed: "changed"
        case .unsupportedEdit: "unsupportedEdit"
        case .decoderUnavailable: "decoderUnavailable"
        case .unsupportedRAW: "unsupportedRAW"
        case .unsupportedFile: "unsupportedFile"
        case .tooLarge: "tooLarge"
        case .resizeRefused: "resizeRefused"
        case .checking: "checking"
        }
    }

    public var errorCode: PhotoErrorCode? {
        switch self {
        case .ready, .editedSinceAdded, .checking: nil
        case .notSaved: .invalidInput
        case .offline, .missing, .changed: .sourceUnavailable
        case .unsupportedEdit, .decoderUnavailable: .unsupportedOperation
        case .unsupportedRAW, .unsupportedFile: .unsupportedFormat
        case .tooLarge, .resizeRefused: .resourceUnavailable
        }
    }
}

/// One preflight row.
public struct ExportPreflightRow: Sendable, Hashable, Identifiable {
    public let variantID: VariantID
    public let fileName: String
    public let status: ExportRowStatus
    public let removed: Bool
    /// The head now (exported by default) and the captured one ("Export As Added").
    public let headRevisionID: RevisionID?
    public let headRecipeHash: SHA256Digest?
    public let sourceHash: SHA256Digest?
    public let artifactHashes: [SHA256Digest]
    public let stem: String
    /// The name the output will get ("IMG_0042.jpg", or "IMG_0042-2.jpg" after a collision).
    public let predictedName: String?
    public let orientedWidth: Int
    public let orientedHeight: Int
    /// INT-1: the frame after the head recipe's geometry node (crop, turns, perspective;
    /// ``ExportFrame``): what the size settings apply to. The oriented size without one.
    public let frameWidth: Int
    public let frameHeight: Int
    /// S21b: the size the output will have under the panel's size settings (the frame at
    /// original size, with Don't enlarge on a smaller photo, or when the size is refused).
    public let outputWidth: Int
    public let outputHeight: Int
    public let estimatedBytes: Int64
    public let headRecipeHashForDisplay: SHA256Digest?
    /// S21d: the original's source root and relative path ("same folder as original", naming).
    public let sourceRootID: SourceRootID?
    public let relativePath: String?
    /// The provider that renders this photo (S19d-1): part of the item's dependency hash.
    public let providerID: String

    public var id: VariantID { variantID }

    public init(
        variantID: VariantID, fileName: String, status: ExportRowStatus, removed: Bool, headRevisionID: RevisionID?, headRecipeHash: SHA256Digest?,
        sourceHash: SHA256Digest?, artifactHashes: [SHA256Digest], stem: String, predictedName: String?, orientedWidth: Int, orientedHeight: Int,
        estimatedBytes: Int64, outputWidth: Int? = nil, outputHeight: Int? = nil, sourceRootID: SourceRootID? = nil, relativePath: String? = nil,
        providerID: String = ExportQueueRequest.cameraRawProviderID, frame: OutputPixelSize? = nil
    ) {
        self.sourceRootID = sourceRootID
        self.relativePath = relativePath
        frameWidth = frame?.width ?? orientedWidth
        frameHeight = frame?.height ?? orientedHeight
        self.outputWidth = outputWidth ?? frame?.width ?? orientedWidth
        self.outputHeight = outputHeight ?? frame?.height ?? orientedHeight
        self.providerID = providerID
        self.variantID = variantID
        self.fileName = fileName
        self.status = status
        self.removed = removed
        self.headRevisionID = headRevisionID
        self.headRecipeHash = headRecipeHash
        self.sourceHash = sourceHash
        self.artifactHashes = artifactHashes
        self.stem = stem
        self.predictedName = predictedName
        self.orientedWidth = orientedWidth
        self.orientedHeight = orientedHeight
        self.estimatedBytes = estimatedBytes
        headRecipeHashForDisplay = headRecipeHash
    }
}

/// The preflight of a draft against settings and a destination (S06 brief 5 bottom bar):
/// "12 targets · 12 outputs · ≈168 MB · 1 issue".
public struct ExportPreflightReport: Sendable, Hashable {
    public let rows: [ExportPreflightRow]
    public let destinationAvailableBytes: Int64?
    public let destinationReserveBytes: Int64
    public let destinationRefusal: String?

    public init(rows: [ExportPreflightRow], destinationAvailableBytes: Int64?, destinationReserveBytes: Int64, destinationRefusal: String?) {
        self.rows = rows
        self.destinationAvailableBytes = destinationAvailableBytes
        self.destinationReserveBytes = destinationReserveBytes
        self.destinationRefusal = destinationRefusal
    }

    public static let empty = ExportPreflightReport(rows: [], destinationAvailableBytes: nil, destinationReserveBytes: 0, destinationRefusal: nil)

    public var targetCount: Int { rows.count }
    public var outputCount: Int { rows.filter { !$0.removed }.count }
    public var estimatedBytes: Int64 { rows.filter { !$0.removed }.reduce(0) { $0 + $1.estimatedBytes } }
    /// Blocked rows not removed by the user.
    public var issues: [ExportPreflightRow] { rows.filter { !$0.removed && $0.status.isBlocking } }
    public var editedRows: [ExportPreflightRow] { rows.filter { !$0.removed && $0.status == .editedSinceAdded } }

    /// The estimate exceeds the destination's free space minus the reserve (S06 brief 4.3).
    public var diskShortfall: Int64? {
        guard let available = destinationAvailableBytes else { return nil }
        let usable = available - destinationReserveBytes
        return estimatedBytes > usable ? estimatedBytes - usable : nil
    }

    /// Why Queue Export is disabled, or nil.
    public func queueBlockReason(hasDestination: Bool) -> String? {
        if rows.isEmpty { return "Nothing to export" }
        if outputCount == 0 { return "Every photo was removed from the draft" }
        if !hasDestination { return "Choose a destination folder" }
        if let refusal = destinationRefusal { return refusal }
        if !issues.isEmpty { return "\(issues.count) photo\(issues.count == 1 ? "" : "s") cannot be exported: fix or remove \(issues.count == 1 ? "it" : "them")" }
        if rows.contains(where: { !$0.removed && $0.status == .checking }) { return "Checking photos…" }
        if let shortfall = diskShortfall {
            return "Not enough space on the destination: \(ByteCountFormatter.string(fromByteCount: shortfall, countStyle: .file)) more needed"
        }
        return nil
    }

    /// "12 targets · 12 outputs · ≈168 MB · 1 issue".
    public var summaryText: String {
        let size = ByteCountFormatter.string(fromByteCount: estimatedBytes, countStyle: .file)
        let issueCount = issues.count
        return "\(targetCount) target\(targetCount == 1 ? "" : "s") · \(outputCount) output\(outputCount == 1 ? "" : "s") · ≈\(size) · "
            + "\(issueCount) issue\(issueCount == 1 ? "" : "s")"
    }
}

/// The hashes of an export (S06 brief 2.1–2.2), all SHA-256 of canonical sorted-key JSON.
public enum ExportHashing {
    public static func settingsHash(_ settings: ExportSettings, digester: any ContentDigester) throws -> SHA256Digest {
        digester.sha256(of: try settings.canonicalBytes())
    }

    /// The job fingerprint of one item: never a revision ID (docs/17:54).
    public static func dependencyHash(
        recipeHash: SHA256Digest, sourceHash: SHA256Digest, artifactHashes: [SHA256Digest], providerID: String, graphVersion: UInt32,
        digester: any ContentDigester
    ) throws -> SHA256Digest {
        let input = ExportDependencyInput(
            artifactHashes: artifactHashes, graphVersion: graphVersion, providerID: providerID, recipeHash: recipeHash, sourceHash: sourceHash
        )
        return digester.sha256(of: try input.canonicalBytes())
    }

    public static func manifestHash(_ entries: [ExportManifestEntry], digester: any ContentDigester) throws -> SHA256Digest {
        digester.sha256(of: try CanonicalJSON.encode(entries))
    }
}

/// Classification of one row from catalog facts (pure; T8). `unsaved` comes from the durable
/// edit service after its drain; `inspection` only when a cached or bounded preflight inspection
/// exists.
public enum ExportRowClassifier {
    public static func status(
        record: DevelopSourceRecord?, frozen: FrozenRecipe?, capturedRecipeHash: SHA256Digest?, unsaved: Bool,
        inspection: SourceInspection?
    ) -> ExportRowStatus {
        guard let record else { return .missing }
        if unsaved { return .notSaved }
        switch record.availability {
        case .available: break
        case .offline: return .offline
        case .missing: return .missing
        case .changed: return .changed
        }
        let recipe = frozen?.recipe ?? record.recipe
        guard let recipe else {
            return .unsupportedEdit((frozen?.failure ?? record.recipeFailure)?.safeDiagnostic ?? "this edit needs a newer build")
        }
        if !recipe.acceptedArtifacts.isEmpty { return .unsupportedEdit("an accepted artifact this build cannot apply") }
        let orientation = ExifOrientation(normalizing: record.orientation)
        let size = orientation.orientedSize(width: record.declaredWidth, height: record.declaredHeight)
        // ADR-102: no megapixel ceiling; a row is too large only when no path (whole-frame or
        // tiled) can export it at all.
        if !ExportRenderPlanner.isExportable(width: size.width, height: size.height) {
            return .tooLarge
        }
        if let inspection {
            if case .unsupported(let reason) = inspection.inspection.decodability {
                if let text = RenderedStatusText.reason(reason) { return .unsupportedFile(text) }
                return .unsupportedRAW
            }
            // S04b: the pinned decoder is not offered for this file (the inspection of a pinned handle).
            if recipe.providerConfig.isPinned, let unavailable = inspection.unavailableDecoder { return .decoderUnavailable(unavailable) }
            if recipe.providerConfig.isPinned, let pinned = recipe.providerConfig.decoderVersion,
               let config = inspection.config, recipe.providerConfig.providerID != config.providerID || pinned != config.decoderVersion {
                return .decoderUnavailable(pinned)
            }
            // S08: a white balance (a provider override) on a file whose provider cannot apply it.
            // S13: or a noise reduction value (Luminance with a RAW decoder other than 8).
            // The decision uses the decoder that renders the photo (the recipe's pin), never the OS default.
            if !inspection.inspection.supports(recipe.values.providerOverrides,
                                               renderingDecoder: inspection.inspection.renderingDecoder(for: recipe.providerConfig)) {
                return .unsupportedEdit("a decode setting (white balance or noise reduction) that this file's decoder cannot apply")
            }
        }
        if let capturedRecipeHash, capturedRecipeHash != record.headRecipeHash { return .editedSinceAdded }
        return .ready
    }
}
