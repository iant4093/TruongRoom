import Foundation

/// The catalog facts Develop needs for one variant. Read by `DevelopQuery` from the head
/// revision, the asset and its primary location. S05 adds the variant's generation and the
/// head recipe decoded by the strict decoder; a head the decoder rejects carries
/// `recipeFailure` instead and blocks rendering, with its bytes retained (document 26 item 4).
public struct DevelopSourceRecord: Sendable, Hashable {
    public let variantID: VariantID
    public let assetID: AssetID
    /// `assets.source_hash` (nil only for catalogs that never recorded one).
    public let sourceHash: SHA256Digest?
    public let rootID: SourceRootID
    public let relativePath: String
    /// Catalog orientation (1…8): what the grid and camera preview show; rendering uses it.
    public let orientation: Int
    /// Metadata-declared unoriented size (C-6).
    public let declaredWidth: Int
    public let declaredHeight: Int
    public let verifiedSize: Int64
    public let verifiedModificationNanoseconds: Int64?
    public let availability: LocationAvailability
    public let headRevisionID: RevisionID
    public let headRecipe: Data
    public let headRecipeHash: SHA256Digest
    public let make: String?
    public let model: String?
    /// The primary location's volume UUID at import (nil when none was recorded): a root
    /// folder that is present on a different volume (an empty mount point) is offline.
    public let volumeUUID: String?
    /// `variants.generation` of the head read here (S05).
    public let generation: VariantGeneration
    /// The head recipe as the strict decoder read it; nil when it was rejected.
    public let recipe: DevelopRecipe?
    /// Why the head recipe cannot be used (`unsupportedOperation` for a newer recipe,
    /// `integrityFailure` for malformed bytes); nil when `recipe` is present.
    public let recipeFailure: PhotoError?
    /// The head revision's flag, rating and color label (S05a; `.unmarked` before schema 4).
    public let metadata: PhotoMetadata
    /// S17a: Exif `LensModel` exactly as imported (nil when the file has none), and the shot's
    /// focal length (mm) and f-number, from the asset metadata. Used for lens identity only.
    public let lensModel: String?
    public let focalLength: Double?
    public let fNumber: Double?
    /// S20c: `variants.label` ("" for a master; "Copy 1" or the name given to a virtual copy).
    /// Export names a copy `{originalStem}-{variantLabel}` (document 32).
    public let variantLabel: String
    /// S23c (ADR-054.2; docs/20 PROXY-1): an imported Lightroom photo whose original is offline.
    /// `availability` is then `.offline` and `rootID` a placeholder no root resolves. With a kept
    /// Smart Preview, Develop renders and edits that labelled proxy; export still waits for the
    /// original. nil for every photo with a location.
    public let lightroomOffline: DevelopLightroomOffline?

    public init(
        variantID: VariantID, assetID: AssetID, sourceHash: SHA256Digest?, rootID: SourceRootID, relativePath: String,
        orientation: Int, declaredWidth: Int, declaredHeight: Int, verifiedSize: Int64,
        verifiedModificationNanoseconds: Int64?, availability: LocationAvailability, headRevisionID: RevisionID,
        headRecipe: Data, headRecipeHash: SHA256Digest, make: String?, model: String?, volumeUUID: String? = nil,
        generation: VariantGeneration = .initial, recipe: DevelopRecipe?, recipeFailure: PhotoError? = nil,
        metadata: PhotoMetadata = .unmarked, lensModel: String? = nil, focalLength: Double? = nil, fNumber: Double? = nil,
        variantLabel: String = "", lightroomOffline: DevelopLightroomOffline? = nil
    ) {
        self.lightroomOffline = lightroomOffline
        self.variantID = variantID
        self.assetID = assetID
        self.sourceHash = sourceHash
        self.rootID = rootID
        self.relativePath = relativePath
        self.orientation = orientation
        self.declaredWidth = declaredWidth
        self.declaredHeight = declaredHeight
        self.verifiedSize = verifiedSize
        self.verifiedModificationNanoseconds = verifiedModificationNanoseconds
        self.availability = availability
        self.headRevisionID = headRevisionID
        self.headRecipe = headRecipe
        self.headRecipeHash = headRecipeHash
        self.make = make
        self.model = model
        self.volumeUUID = volumeUUID
        self.generation = generation
        self.recipe = recipe
        self.metadata = metadata
        self.lensModel = lensModel
        self.focalLength = focalLength
        self.fNumber = fNumber
        self.variantLabel = variantLabel
        self.recipeFailure = recipe == nil
            ? (recipeFailure ?? PhotoError(.unsupportedOperation, safeDiagnostic: "the head recipe was not decoded"))
            : nil
    }

    /// Tier A is the Canon EOS R7 (document 11); every other decodable body is Tier B.
    public var isTierACamera: Bool {
        model?.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Canon EOS R7") == .orderedSame
    }

    /// The camera, lens and shot facts lens matching uses (S17a).
    public var lensShot: LensShotIdentity {
        LensShotIdentity(
            cameraMake: make, cameraModel: model, lensModel: lensModel, focalLength: focalLength, fNumber: fNumber,
            imageWidth: declaredWidth, imageHeight: declaredHeight
        )
    }
}

/// S23c: an offline Lightroom original in Develop, and its proxy when one was kept.
public struct DevelopLightroomOffline: Sendable, Hashable {
    /// The Smart Preview artifact (a lossy DNG ≤ 2560 px) and its size, when the import kept one.
    public let smartPreview: LightroomMediaArtifact?
    public let proxyWidth: Int
    public let proxyHeight: Int

    public init(smartPreview: LightroomMediaArtifact?, proxyWidth: Int, proxyHeight: Int) {
        self.smartPreview = smartPreview
        self.proxyWidth = proxyWidth
        self.proxyHeight = proxyHeight
    }

    public var hasProxy: Bool { smartPreview != nil }

    /// The label the canvas status shows while editing the proxy (docs/20: proxy state labelled).
    public static let proxyLabel = "Proxy (Lightroom Smart Preview)"
    /// Provider-stage controls (RAW noise reduction) on the proxy (docs/20).
    public static let unavailableOnProxy = "Unavailable on proxy (Lightroom Smart Preview): needs the original"
    /// What Develop says about an offline original without a proxy.
    public static let offlineNote = "The original is offline (imported from Lightroom). Use Photo ▸ Locate Original… to relink it."
    /// The proxy note: white balance runs on the Smart Preview's own color data (an approximation),
    /// RAW noise reduction waits for the original, and export waits for the original.
    public static let proxyNote = "Editing the Lightroom Smart Preview (a smaller proxy). White balance is approximate on the proxy, "
        + "RAW noise reduction needs the original, and export waits until the original is relinked."
}

/// Why the active photo cannot be rendered, or what it is waiting for (S04 brief 2.6).
public enum DevelopSourceState: Sendable, Hashable {
    case loading
    /// Decoded; rendering from the provider.
    case decodable
    /// Tier C: the provider cannot decode it (embedded preview only, labeled).
    case unsupported(RawUnsupportedReason)
    /// Size or modification time differs from what import verified: not rendered.
    case changed
    /// The source folder cannot be reached (volume offline, bookmark unresolvable).
    case offline
    /// The folder is reachable but the file is not there.
    case missing
    /// The head recipe is not one this build can render (a newer operation or version, or
    /// bytes the strict decoder rejects; S05).
    case unknownRecipe
    /// The head recipe pins a RAW decoder version this OS does not offer for the file
    /// (S05, D4-2): rendering is blocked, never a silent fallback to another decoder (WF-05).
    case decoderUnavailable(version: String)
    /// Rendering failed with a typed error (the last valid frame stays on screen).
    case failed(PhotoErrorCode)

    /// "ready", "unsupported", "changed", … (canvas accessibility value `state=`).
    public var ledgerName: String {
        switch self {
        case .loading: "updating"
        case .decodable: "ready"
        case .unsupported: "unsupported"
        case .changed: "changed"
        case .offline, .missing: "unavailable"
        case .unknownRecipe: "unknownRecipe"
        case .decoderUnavailable: "decoderUnavailable"
        case .failed: "failed"
        }
    }

    /// Renders may be requested (a failed render is retried by the next change).
    public var allowsRendering: Bool {
        switch self {
        case .loading, .decodable, .failed: true
        default: false
        }
    }
}
