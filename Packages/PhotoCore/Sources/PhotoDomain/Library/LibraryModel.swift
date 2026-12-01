import Foundation

/// Availability of an asset's primary location (document 30 `asset_locations.availability`).
public enum LocationAvailability: String, CaseIterable, Sendable, Hashable, Codable {
    case available
    case offline
    case missing
    case changed
}

/// The role of a user-chosen folder (`source_roots.role`).
public enum SourceRootRole: String, CaseIterable, Sendable, Hashable, Codable {
    case addSource
    case copySource
    case copyDestination
}

/// A user-chosen folder and the bookmark that grants access to it (C-3: one bookmark per
/// root; locations store a relative path).
public struct SourceRootRecord: Sendable, Hashable {
    public let rootID: SourceRootID
    public let role: SourceRootRole
    public let bookmark: Data
    public let readOnly: Bool
    public let volumeUUID: String?
    /// Last path component of the folder, for display only.
    public let displayName: String

    public init(rootID: SourceRootID, role: SourceRootRole, bookmark: Data, readOnly: Bool, volumeUUID: String?, displayName: String) {
        self.rootID = rootID
        self.role = role
        self.bookmark = bookmark
        self.readOnly = readOnly
        self.volumeUUID = volumeUUID
        self.displayName = displayName
    }
}

/// What the grid shows for one variant: fetched by ID for visible/prefetch ranges only,
/// into a bounded cache (S03 brief section 5). No live object per asset.
public struct VariantDescriptor: Sendable, Hashable, Identifiable {
    public let variantID: VariantID
    public let assetID: AssetID
    public let fileName: String
    public let rootID: SourceRootID
    public let relativePath: String
    public let captureTime: Int64?
    public let width: Int
    public let height: Int
    public let orientation: Int
    public let camera: String?
    public let lens: String?
    public let availability: LocationAvailability
    /// `assets.source_hash` and the head revision's recipe hash (S04): the grid shows a
    /// rendered preview only when the disk cache holds one for exactly this source and
    /// head recipe (D4-14). nil when not read.
    public let sourceHash: SHA256Digest?
    public let headRecipeHash: SHA256Digest?
    /// The head revision's flag, rating and color label (S05a; migration v4). A schema 2–3
    /// catalog reads `.unmarked`.
    public let metadata: PhotoMetadata
    /// The head recipe's crop, straighten angle, quarter turns and flip (S16), so a camera-preview
    /// thumbnail can show them approximately until the rendered thumbnail exists. Identity when
    /// the head has no `crop` operation or its recipe cannot be read.
    public let crop: CropValues
    /// S16b: the head recipe has a `perspective` operation. The camera-preview approximation
    /// cannot draw it, so such a thumbnail is still labeled approximated until the rendered one
    /// exists.
    public let hasPerspective: Bool
    /// S20c (schema 11): `variants.label` ("" for a master, "Copy 1" or the name given), the
    /// variant it is a virtual copy of, how many live variants its asset has, and its stack.
    public let variantLabel: String
    public let copyOf: VariantID?
    public let assetVariantCount: Int
    public let stack: StackMembership?
    /// S23c (ADR-054.2): set for a photo imported from Lightroom whose original has never been on
    /// this Mac (`offline_originals` state `offline`). Such a descriptor has no location: its
    /// `rootID` is a placeholder that no root resolves and `relativePath` is the file name, and its
    /// `availability` is `.offline`, so nothing ever tries to read an original for it.
    public let lightroomOffline: LightroomOfflinePresentation?

    public var id: VariantID { variantID }
    public var isVirtualCopy: Bool { copyOf != nil }
    /// "IMG_0042.CR3 · Copy 1" for a copy, the file name for a master.
    public var displayName: String { variantLabel.isEmpty ? fileName : "\(fileName) · \(variantLabel)" }

    public init(
        variantID: VariantID, assetID: AssetID, fileName: String, rootID: SourceRootID, relativePath: String,
        captureTime: Int64?, width: Int, height: Int, orientation: Int, camera: String?, lens: String?,
        availability: LocationAvailability, sourceHash: SHA256Digest? = nil, headRecipeHash: SHA256Digest? = nil,
        metadata: PhotoMetadata = .unmarked, crop: CropValues = .identity, hasPerspective: Bool = false,
        variantLabel: String = "", copyOf: VariantID? = nil, assetVariantCount: Int = 1, stack: StackMembership? = nil,
        lightroomOffline: LightroomOfflinePresentation? = nil
    ) {
        self.lightroomOffline = lightroomOffline
        self.variantID = variantID
        self.assetID = assetID
        self.fileName = fileName
        self.rootID = rootID
        self.relativePath = relativePath
        self.captureTime = captureTime
        self.width = width
        self.height = height
        self.orientation = orientation
        self.camera = camera
        self.lens = lens
        self.availability = availability
        self.sourceHash = sourceHash
        self.headRecipeHash = headRecipeHash
        self.metadata = metadata
        self.crop = crop
        self.hasPerspective = hasPerspective
        self.variantLabel = variantLabel
        self.copyOf = copyOf
        self.assetVariantCount = assetVariantCount
        self.stack = stack
    }

    /// The same descriptor with other metadata (an acknowledged metadata-only head move).
    public func with(metadata: PhotoMetadata) -> VariantDescriptor {
        VariantDescriptor(
            variantID: variantID, assetID: assetID, fileName: fileName, rootID: rootID, relativePath: relativePath,
            captureTime: captureTime, width: width, height: height, orientation: orientation, camera: camera, lens: lens,
            availability: availability, sourceHash: sourceHash, headRecipeHash: headRecipeHash, metadata: metadata, crop: crop,
            hasPerspective: hasPerspective, variantLabel: variantLabel, copyOf: copyOf, assetVariantCount: assetVariantCount, stack: stack,
            lightroomOffline: lightroomOffline
        )
    }
}

/// S23c: how the grid shows an offline Lightroom original (ADR-054.2: Lightroom's own preview,
/// marked "Lightroom preview", when the import kept one; never color-only).
public struct LightroomOfflinePresentation: Sendable, Hashable {
    /// The kept Lightroom preview of this variant (the grid thumbnail), if any.
    public let preview: LightroomMediaArtifact?
    /// The photo has a Smart Preview: Develop edits it as a labelled proxy.
    public let hasSmartPreview: Bool

    public init(preview: LightroomMediaArtifact?, hasSmartPreview: Bool) {
        self.preview = preview
        self.hasSmartPreview = hasSmartPreview
    }

    /// The grid badge text ("Offline (Lightroom)", with "· Smart Preview" when there is one).
    public var badge: String { hasSmartPreview ? "Offline (Lightroom) · Smart Preview" : "Offline (Lightroom)" }
}

/// The immutable selection a command receives (document 26; WF-03): the selected variant
/// IDs in displayed order, their count and the displayed-order generation they were taken
/// from. Later sorting, filtering or live inserts never change it.
public struct SelectionSnapshot: Sendable, Hashable {
    public let variantIDs: [VariantID]
    public let focused: VariantID?
    public let displayGeneration: Int64

    public var count: Int { variantIDs.count }

    public init(variantIDs: [VariantID], focused: VariantID?, displayGeneration: Int64) {
        self.variantIDs = variantIDs
        self.focused = focused
        self.displayGeneration = displayGeneration
    }
}
