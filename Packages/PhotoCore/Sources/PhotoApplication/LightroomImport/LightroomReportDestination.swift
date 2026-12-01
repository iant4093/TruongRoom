import Foundation

// Follow-up round 2 (app item 2): Save Report (the import's and the preview's) never writes inside a Lightroom catalog's
// folder. The user picks the place in a Save panel, so the only writes of the Lightroom paths (rule 7e's two
// `lightroom-report-save-allowlist` lines) could otherwise land next to the catalog, in its previews package or in its
// Smart Previews package. Both save paths ask ``LightroomReportDestination/isRefused(_:catalogFolder:catalogFileName:)``
// before writing and show ``LightroomReportDestination/refusal`` instead.

/// Where a Lightroom report may be saved.
public enum LightroomReportDestination {
    /// What the sheet says when the destination is refused.
    public static let refusal = "Reports are not saved inside the Lightroom catalog's folder. Choose another place."

    /// A Lightroom package (previews, Smart Previews, helper data): `<catalog> Previews.lrdata`,
    /// `<catalog> Smart Previews.lrdata`, `<catalog> Helper.lrdata` and any other `.lrdata` folder.
    public static let packageSuffix = ".lrdata"

    /// The rule on resolved paths (absolute, symbolic links already resolved): refused when
    /// - any component of the destination ends with `.lrdata` (a previews or Smart Previews package, or any other), or
    /// - the destination is inside one of `catalogFolderPaths` at any depth.
    /// `caseSensitive` is the destination volume's own rule; on a case-insensitive volume `.LRDATA` and a folder spelt
    /// in another case are the same. Names compare in canonical (NFC) form on both kinds, as APFS does.
    public static func isRefused(resolvedDestination: String, catalogFolderPaths: [String], caseSensitive: Bool) -> Bool {
        let destination = components(resolvedDestination, caseSensitive: caseSensitive)
        let suffix = key(packageSuffix, caseSensitive: caseSensitive)
        // The file's own name counts too: a report named `x.lrdata` would be read as a package by Lightroom.
        if destination.contains(where: { $0.hasSuffix(suffix) }) { return true }
        for folderPath in catalogFolderPaths {
            let folder = components(folderPath, caseSensitive: caseSensitive)
            guard !folder.isEmpty, destination.count > folder.count else { continue }
            if Array(destination.prefix(folder.count)) == folder { return true }
        }
        return false
    }

    /// The rule for a Save panel's URL. Symbolic links are resolved in the destination's folder and in the known
    /// catalog folder (the destination file itself is replaced, never followed, by an atomic write). The catalog's
    /// folder is `catalogFolder` when the app knows it (the preview, or an import started in this session); otherwise,
    /// and in addition, every folder above the destination that holds a file named `catalogFileName` is taken for the
    /// catalog's folder (a check that reads, never writes; where the app may not look, it finds nothing).
    /// `caseSensitive` nil reads the destination volume's own rule (unknown: case-insensitive, which refuses more).
    public static func isRefused(
        _ destination: URL, catalogFolder: URL?, catalogFileName: String?, caseSensitive: Bool? = nil,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        let name = destination.lastPathComponent
        let parent = destination.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let resolved = parent.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false)
        let sensitive = caseSensitive
            ?? ((try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames ?? false)
        var folders: [String] = []
        if let catalogFolder {
            folders.append(catalogFolder.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false))
        }
        if let catalogFileName, !catalogFileName.isEmpty, !catalogFileName.contains("/") {
            var folder = parent
            // Bounded by the path's depth: each step removes one component.
            for _ in 0..<parent.pathComponents.count {
                if fileExists(folder.appending(path: catalogFileName, directoryHint: .notDirectory).path(percentEncoded: false)) {
                    folders.append(folder.path(percentEncoded: false))
                }
                let up = folder.deletingLastPathComponent()
                if up.path(percentEncoded: false) == folder.path(percentEncoded: false) { break }
                folder = up
            }
        }
        return isRefused(resolvedDestination: resolved, catalogFolderPaths: folders, caseSensitive: sensitive)
    }

    private static func components(_ path: String, caseSensitive: Bool) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true)
            .filter { $0 != "." }
            .map { key(String($0), caseSensitive: caseSensitive) }
    }

    private static func key(_ name: String, caseSensitive: Bool) -> String {
        let canonical = name.precomposedStringWithCanonicalMapping
        return caseSensitive ? canonical : canonical.folding(options: [.caseInsensitive], locale: nil)
    }
}
