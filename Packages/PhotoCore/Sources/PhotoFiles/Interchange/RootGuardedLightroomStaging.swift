import Foundation
import PhotoContracts
import PhotoDomain

/// ADR-153 item 6: the Lightroom source access of a UI-test run. The catalog must lie inside the allowed
/// root, and a folder that a catalog RECORDS (at its absolute path, or relative to the catalog) is looked
/// at only there: outside, it does not exist for the app. No entitlement widens what may be looked at.
public struct RootGuardedLightroomStaging: LightroomSourceStaging {
    private let base: any LightroomSourceStaging
    private let locations: UITestLocationGuard

    public init(base: any LightroomSourceStaging, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    public func stage(catalog: URL, stagingRoot: URL, isCancelled: @escaping @Sendable () -> Bool) throws -> LightroomStagedCatalog {
        try locations.check(catalog)
        return try base.stage(catalog: catalog, stagingRoot: stagingRoot, isCancelled: isCancelled)
    }

    public func currentSourceFiles(
        catalog: URL, like staged: LightroomStagedCatalog, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> [LightroomSourceFile] {
        try locations.check(catalog)
        return try base.currentSourceFiles(catalog: catalog, like: staged, isCancelled: isCancelled)
    }

    public func removeStaging(_ staged: LightroomStagedCatalog) { base.removeStaging(staged) }
    public func removeAbandonedStaging(in stagingRoot: URL) { base.removeAbandonedStaging(in: stagingRoot) }

    public func removeAbandonedStaging(in stagingRoot: URL, keeping runFolderNames: Set<String>, olderThan grace: TimeInterval) {
        base.removeAbandonedStaging(in: stagingRoot, keeping: runFolderNames, olderThan: grace)
    }

    public func removeDiscardedStaging(in stagingRoot: URL, runFolderName: String) {
        base.removeDiscardedStaging(in: stagingRoot, runFolderName: runFolderName)
    }

    /// A recorded folder outside is refused, recorded and never looked at; the scanner asks before it looks.
    public func refusesFolder(at url: URL) -> Bool { (try? locations.check(url)) == nil }
    public func folderExists(at url: URL) -> Bool { locations.isInside(url) && base.folderExists(at: url) }
    public func mountedVolumes() -> MountedVolumeSnapshot { base.mountedVolumes() }

    public func recordedPathAccess() -> RecordedPathAccess {
        let access = base.recordedPathAccess()
        return RecordedPathAccess(homeDirectory: access.homeDirectory, entitledFolders: [], grantedFolders: access.grantedFolders)
    }

    public func existingFileCount(in folder: URL, relativePaths: [String]) -> Int {
        guard locations.isInside(folder) else { return 0 }
        // Each file too: a symlink below the folder may lead out.
        let inside = relativePaths.filter { locations.isInside(folder.appending(path: $0, directoryHint: .notDirectory)) }
        return inside.isEmpty ? 0 : base.existingFileCount(in: folder, relativePaths: inside)
    }
}

/// The files next to a Lightroom catalog in a UI-test run: each by its resolved path.
public struct RootGuardedLightroomMediaFiles: LightroomMediaFiles {
    private let base: any LightroomMediaFiles
    private let locations: UITestLocationGuard

    public init(base: any LightroomMediaFiles, locations: UITestLocationGuard) {
        self.base = base
        self.locations = locations
    }

    private func place(_ catalogFolder: URL, _ name: String?, _ relativePath: String?) throws -> Bool {
        guard let name else { return false }
        let folder = catalogFolder.appending(path: name, directoryHint: .isDirectory)
        try locations.check(relativePath.map { folder.appending(path: $0, directoryHint: .notDirectory) } ?? folder)
        return true
    }

    public func stagePreviewsDatabase(
        catalogFolder: URL, catalogFileName: String, into stagedFolder: URL, isCancelled: @escaping @Sendable () -> Bool
    ) throws -> Result<LightroomStagedPreviews, LightroomPreviewsUnavailable> {
        guard (try? place(catalogFolder, LightroomMediaPaths.previewsFolderName(catalogFileName: catalogFileName), nil)) == true,
              (try? place(catalogFolder, LightroomMediaPaths.previewsFolderName(catalogFileName: catalogFileName), "previews.db")) == true
        else { return .failure(.absent) }
        return try base.stagePreviewsDatabase(
            catalogFolder: catalogFolder, catalogFileName: catalogFileName, into: stagedFolder, isCancelled: isCancelled
        )
    }

    public func readPreviewLevel(catalogFolder: URL, catalogFileName: String, relativePath: String) throws -> Data {
        _ = try place(catalogFolder, LightroomMediaPaths.previewsFolderName(catalogFileName: catalogFileName), relativePath)
        return try base.readPreviewLevel(catalogFolder: catalogFolder, catalogFileName: catalogFileName, relativePath: relativePath)
    }

    public func readSmartPreview(catalogFolder: URL, catalogFileName: String, relativePath: String) throws -> Data? {
        _ = try place(catalogFolder, LightroomMediaPaths.smartPreviewsFolderName(catalogFileName: catalogFileName), relativePath)
        return try base.readSmartPreview(catalogFolder: catalogFolder, catalogFileName: catalogFileName, relativePath: relativePath)
    }

    public func hasSmartPreviewsFolder(catalogFolder: URL, catalogFileName: String) -> Bool {
        (try? place(catalogFolder, LightroomMediaPaths.smartPreviewsFolderName(catalogFileName: catalogFileName), nil)) == true
            && base.hasSmartPreviewsFolder(catalogFolder: catalogFolder, catalogFileName: catalogFileName)
    }

    public func removeStagedPreviews(_ staged: LightroomStagedPreviews) { base.removeStagedPreviews(staged) }
}
