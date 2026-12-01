import Foundation
import PhotoDomain

/// S18a: the camera looks this copy of the app can render (PhotoImaging's `CameraLookStore`: the
/// bundled manifest and look files, plus a test-launch folder under the UI-test guard; ADR-083
/// item 2). Loading and verifying happen off the main actor, once; a look whose file is missing,
/// altered or invalid is listed as refused and never offered, rendered or replaced.
public protocol CameraLookCatalogProviding: AnyObject, Sendable {
    func catalog() async -> CameraLookCatalogSnapshot
}

/// S18b: the bytes of the app-wide camera defaults (`CameraDefaults.json`; PhotoFiles
/// `CameraDefaultsStore`). Parsing is the caller's (PhotoParsers through the composition root).
public protocol CameraDefaultsFiles: Sendable {
    /// nil when there is no file yet.
    func read() throws(PhotoError) -> Data?
    /// Replaces the file durably (temporary file, fsync, atomic rename).
    func replace(_ bytes: Data) throws(PhotoError)
}

/// S18b: decides whether a look copied by Paste or Sync may be written onto a destination photo
/// (its own camera, provider and source kind; S18 brief section 7). Paste, Sync and presets never
/// write a look onto a photo it is not for (``CameraLookSettingsRows``).
public protocol CameraLookRecipeChecking: AnyObject, Sendable {
    /// nil when `recipe`'s look applies to `variant`; else the note of the skipped Profile row
    /// (the destination then keeps its own profile and the other settings still apply).
    func skippedProfileNote(for recipe: DevelopRecipe, variant: VariantID) async -> SettingsItemNote?
}
