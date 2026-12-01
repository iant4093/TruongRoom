import Foundation

/// Display text of the Lightroom import commit (S23b; document 33: explicit states; ADR-049.5:
/// structural claims only, never "looks the same as in Lightroom"). Pure, so it is unit-tested.
public enum LightroomImportReportText {
    public static let sheetNote =
        "TruongRoom reads its private copy of the catalog; the Lightroom catalog and your photos are never changed."
    /// Replaces the preview's "importing arrives in a later build" once the import exists.
    public static let previewImportNote =
        "Import brings the photos, folders, collections, keywords, ratings, flags, labels, metadata, virtual copies, stacks, snapshots and develop settings shown here into the open TruongRoom catalog. You can cancel; what is already imported stays."
    public static let previewNeedsCatalog =
        "Open or create a TruongRoom catalog to import into (File ▸ New Catalog… or Open Catalog…)."
    public static let labelMappingNote =
        "Lightroom stores custom color-label names. Choose the TruongRoom label each one becomes; unmapped ones get no label and are listed in the report."
    public static let developNote =
        "Develop settings are mapped by name onto this build's tools; fields this build cannot apply yet are listed per photo. The look may differ from Lightroom’s."
    public static let masksPending =
        "local adjustments kept but not applied yet (radial, linear and brush need Beta 2; AI masks are regenerated in Beta 3)"
    public static let historyGroupTitle = "Lightroom history (read-only)"
    public static let historyGroupNote =
        "Imported names and dates only. These steps are not undo targets; “Imported from Lightroom” is this photo’s first step."

    /// The inline Develop note of a photo with local adjustments that are not applied yet.
    public static func masksNote(_ count: Int) -> String {
        "\(count) local adjustment\(count == 1 ? "" : "s") from Lightroom \(count == 1 ? "is" : "are") kept but not applied yet."
    }

    /// The inline Develop note of an offline original.
    public static let offlineNote = "The original of this photo is offline (imported from Lightroom). Relink its folder to render it."
}
