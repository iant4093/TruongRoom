import Foundation
import Observation
import PhotoContracts
import PhotoDomain

/// S18b: the per-photo camera-look command of Develop. The Profile menu (and "Use Apple Native")
/// builds one `edit.cameraLook` patch: one durable command, one revision, one history step
/// ("Profile: Faithful (matched)" / "Profile: Apple native"); undo, redo, snapshots, virtual copies
/// and Before/After work as for any edit.
public enum CameraLookCommands {
    public static func patch(_ selection: CameraLookSelection) -> EditPatch { .setCameraLook(selection) }

    /// "Use Apple Native" on a photo whose look this copy does not include: one history step; the
    /// earlier revision (with the look) stays in history.
    public static let useNative = EditPatch.setCameraLook(.useNative)
}

/// S18b: the app's ``CameraLookRecipeChecking`` for Paste and Sync: a copied look is written onto
/// a destination only when it is for that photo's own camera, provider and source kind, and only
/// when this copy of the app has the look at all (its catalog record gives the camera).
public final class CameraLookRecipeChecker: CameraLookRecipeChecking, @unchecked Sendable {
    private let record: @Sendable (VariantID) async -> DevelopSourceRecord?
    private let looks: any CameraLookCatalogProviding

    public init(record: @escaping @Sendable (VariantID) async -> DevelopSourceRecord?, looks: any CameraLookCatalogProviding) {
        self.record = record
        self.looks = looks
    }

    public func skippedProfileNote(for recipe: DevelopRecipe, variant: VariantID) async -> SettingsItemNote? {
        guard recipe.cameraLook.look != nil else { return nil }
        guard let look = await looks.catalog().resolution(for: recipe.cameraLook).descriptor else {
            return CameraLookSettingsRows.lookUnavailableNote
        }
        guard let record = await record(variant) else { return CameraLookSettingsRows.note(.cameraUnknown) }
        // This layer is the one that knows the make (the render engine's source handle carries the model only, so
        // its own guard compares models). A look is written only onto a photo whose recorded make AND model are the
        // look's: without a recorded make the camera cannot be confirmed and the destination keeps its own profile.
        guard !recipe.providerConfig.isRendered, let make = record.make, !make.isEmpty else {
            return CameraLookSettingsRows.note(recipe.providerConfig.isRendered ? .renderedFile : .cameraUnknown)
        }
        return CameraLookApplicability.reason(
            look, make: make, model: record.model, providerID: recipe.providerConfig.providerID,
            isRendered: recipe.providerConfig.isRendered
        ).map(CameraLookSettingsRows.note)
    }
}

/// S18b: the app-wide camera defaults (Settings ▸ Camera Defaults; S18 brief section 3.3): which
/// camera models start new photos with their look. Read at launch through the strict parser (the
/// composition root supplies `decode`, because PhotoApplication depends on no parser), written
/// atomically and durably. A file that cannot be read means **defaults off** with a visible
/// notice — never a crash and never a guess (test U-5); the next change writes a new file.
@MainActor
@Observable
public final class CameraDefaultsController {
    /// One row of the pane: a camera that has a look in this copy, and whether new photos start with it.
    public struct Row: Sendable, Hashable, Identifiable {
        public let look: CameraLookDescriptor
        public let isOn: Bool

        public var id: String { CameraDefaults.key(make: look.make, model: look.model) }
        public var title: String { CameraLookText.defaultCheckbox(lookName: look.displayName) }
        public var camera: String { "\(look.make) \(look.model)" }
    }

    public private(set) var defaults: CameraDefaults = .none
    public private(set) var catalog: CameraLookCatalogSnapshot = .empty
    /// The corrupt-file notice, or why the last change was not saved; nil when all is well.
    public private(set) var notice: String?
    public private(set) var isLoaded = false
    @ObservationIgnored public var onChange: ((_ make: String, _ model: String, _ lookID: String?, _ saved: Bool) -> Void)?
    @ObservationIgnored private let files: any CameraDefaultsFiles
    @ObservationIgnored private let decode: @Sendable (Data) -> CameraDefaults?
    @ObservationIgnored private let looks: any CameraLookCatalogProviding
    /// Whether a test look's camera is listed (a UI-test launch only).
    @ObservationIgnored private let includesTestLooks: Bool

    public init(files: any CameraDefaultsFiles, decode: @escaping @Sendable (Data) -> CameraDefaults?, looks: any CameraLookCatalogProviding,
                includesTestLooks: Bool = false) {
        self.files = files
        self.decode = decode
        self.looks = looks
        self.includesTestLooks = includesTestLooks
    }

    /// Reads the looks and the defaults file (off the main actor). A missing file is "no defaults".
    public func load() async {
        let files = self.files
        let decode = self.decode
        catalog = await looks.catalog()
        let read: (defaults: CameraDefaults, corrupt: Bool) = await Task.detached(priority: .utility) {
            let data: Data?
            do throws(PhotoError) {
                data = try files.read()
            } catch {
                return (.none, true)
            }
            guard let data else { return (.none, false) }
            guard let parsed = decode(data) else { return (.none, true) }
            return (parsed, false)
        }.value
        defaults = read.defaults
        notice = read.corrupt ? CameraLookText.cameraDefaultsCorrupt : nil
        isLoaded = true
    }

    /// One row per camera that has a look in this copy (none: the pane says so).
    public var rows: [Row] {
        catalog.camerasWithLooks(includingTestLooks: includesTestLooks).map { look in
            Row(look: look, isOn: defaults.lookID(make: look.make, model: look.model, fallback: look.reference.id) == look.reference.id)
        }
    }

    /// Switches a camera's default on (its look) or off (Apple native) and saves the file durably.
    /// The shown state changes only after the write succeeded.
    public func set(_ row: Row, on: Bool) async {
        let lookID: String? = on ? row.look.reference.id : nil
        let updated: CameraDefaults
        let bytes: Data
        do throws(PhotoError) {
            updated = try defaults.setting(lookID: lookID, make: row.look.make, model: row.look.model)
            bytes = try updated.encoded()
        } catch {
            notice = "The camera default was not changed (\(error.code.rawValue))."
            onChange?(row.look.make, row.look.model, lookID, false)
            return
        }
        let files = self.files
        let failure: PhotoError? = await Task.detached(priority: .userInitiated) {
            do throws(PhotoError) {
                try files.replace(bytes)
                return nil
            } catch {
                return error
            }
        }.value
        if let failure {
            notice = "The camera default was not saved (\(failure.code.rawValue)); it is unchanged."
            onChange?(row.look.make, row.look.model, lookID, false)
            return
        }
        defaults = updated
        notice = nil
        onChange?(row.look.make, row.look.model, lookID, true)
    }
}
