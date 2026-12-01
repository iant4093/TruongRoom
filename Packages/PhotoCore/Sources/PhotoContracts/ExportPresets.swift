import Foundation
import PhotoDomain

/// Reads and writes export preset bytes and filename templates with the strict parsers
/// (implemented by PhotoCatalog over PhotoParsers, as `RecipeCodec` is; S21d).
///
/// Errors: `decode` maps a newer preset or settings schema (or an enumeration value this build
/// does not know) to `unsupportedOperation` and anything malformed to `integrityFailure`;
/// `encode` and `template` refuse with `invalidInput`.
public protocol ExportPresetCodec: Sendable {
    func decode(_ bytes: Data) throws(PhotoError) -> ExportPreset
    /// The canonical bytes, after requiring that the strict decoder reads the same preset back.
    func encode(_ preset: ExportPreset) throws(PhotoError) -> Data
    /// Parses template text of `version` (the Naming field, a frozen intent's template).
    func template(_ text: String, version: Int) throws(PhotoError) -> FilenameTemplate
}

/// One file of the preset folder as stored: its name, its bytes (nil when it could not be read),
/// and why not.
public struct ExportPresetFileRecord: Sendable, Hashable {
    public let fileName: String
    public let bytes: Data?
    public let contentHash: SHA256Digest?
    /// Why the bytes were not read ("larger than 256 KiB", "not a regular file", an I/O error).
    public let problem: String?

    public init(fileName: String, bytes: Data?, contentHash: SHA256Digest?, problem: String?) {
        self.fileName = fileName
        self.bytes = bytes
        self.contentHash = contentHash
        self.problem = problem
    }
}

/// The global export preset folder (`Application Support/TruongRoom/Export/Presets`; a test
/// folder under `-TRExportPresetsLibrary`), ADR-052 item 3 and the ADR-059 durability pattern:
/// every write is a temporary file in the folder, `F_FULLFSYNC`, an atomic rename, then a folder
/// flush. Replacing and removing are compare-and-swap on the file's SHA-256 under the folder lock,
/// so a file changed by someone else since it was read is never overwritten (`staleGeneration`).
/// Nothing here interprets the bytes. Every call blocks: callers run it off the main actor.
public protocol ExportPresetStorage: Sendable {
    /// The folder, for Reveal in Finder.
    var folderURL: URL { get }
    /// Every `<uuid>.trexport.json` file (bounded count and size; other names are ignored).
    func list() throws(PhotoError) -> [ExportPresetFileRecord]
    /// A new file; refuses an existing name (`invalidInput`), never overwrites.
    func create(fileName: String, bytes: Data) throws(PhotoError)
    /// Replaces a file whose current bytes hash to `expecting`.
    func replace(fileName: String, bytes: Data, expecting: SHA256Digest) throws(PhotoError)
    /// Removes a file whose current bytes hash to `expecting` (the user's Delete).
    func remove(fileName: String, expecting: SHA256Digest) throws(PhotoError)
    /// The URL of one file, for Reveal in Finder.
    func fileURL(_ fileName: String) -> URL
}

/// Destination-folder operations S21d adds to S06's `OutputFileAccess` (PhotoFiles'
/// `OutputRootAccess`): subfolders made exclusively and safely, and folder identity.
public protocol OutputRootAccessing: Sendable {
    /// `root/<subpath>`, creating each missing component with `mkdirat` (0755). An existing
    /// component is accepted only when `fstatat(AT_SYMLINK_NOFOLLOW)` shows a directory; a
    /// symlink or a file there is refused (`permissionDenied`), never followed.
    func prepareSubfolder(_ subpath: String, in root: URL) throws(PhotoError) -> URL
    /// `root/<subpath>` when every component exists as a real directory; nil when one is
    /// missing; `permissionDenied` for a symlink or a file in the way. Creates nothing.
    func existingSubfolder(_ subpath: String, in root: URL) throws(PhotoError) -> URL?
    /// True when both URLs name the same folder (device and inode).
    func isSameFolder(_ first: URL, _ second: URL) -> Bool
}
