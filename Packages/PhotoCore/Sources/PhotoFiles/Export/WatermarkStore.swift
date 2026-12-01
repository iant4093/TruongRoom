import Darwin
import Foundation
import PhotoContracts
import PhotoDomain

/// The watermark folder (S21c; S21 brief 5.1): `<root>/Watermarks/<id>.trwatermark.json`, global
/// files shared by every catalog (as Lightroom's watermarks are). The user's Lightroom
/// `Watermarks` folder is empty (observed), so nothing is imported and no watermark is bundled.
///
/// - Listing reads every `*.trwatermark.json` (≤ 256 KiB each) through the strict codec. A file
///   that cannot be read (too large, malformed, a newer schema, an id that is not its name) is
///   listed with its reason and is **never deleted or rewritten**.
/// - Saving writes the canonical bytes to a hidden temporary, syncs it fully, renames it over the
///   file and syncs the folder (`FileDurability.replaceAtomically`), so a crash leaves the old or
///   the new file, never a mix.
/// - Deleting removes exactly `<id>.trwatermark.json` (the user confirmed it in the editor sheet;
///   a queued job keeps its frozen copy of the spec).
public struct FileWatermarkStore: WatermarkFileStore {
    public static let folderName = "Watermarks"
    public static let suffix = ".trwatermark.json"
    public static let maximumFiles = 1000

    public let root: URL
    private let codec: any WatermarkFileCodec

    public init(root: URL, codec: any WatermarkFileCodec) {
        self.root = root
        self.codec = codec
    }

    public var folderURL: URL { root.appending(path: Self.folderName, directoryHint: .isDirectory) }

    func url(for id: String) -> URL { folderURL.appending(path: id + Self.suffix, directoryHint: .notDirectory) }

    static func isLowercaseUUID(_ text: String) -> Bool {
        UUID(uuidString: text) != nil && text == text.lowercased() && text.utf8.count == 36
    }

    public func list() throws -> [WatermarkFileEntry] {
        guard try lstatIfPresent(folderURL, operation: "watermark folder")?.isDirectory == true else { return [] }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folderURL.path(percentEncoded: false))
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "watermark folder list")
        }
        var entries: [WatermarkFileEntry] = []
        for name in names.sorted() where name.hasSuffix(Self.suffix) && !name.hasPrefix(".") {
            guard entries.count < Self.maximumFiles else { break }
            let file = folderURL.appending(path: name, directoryHint: .notDirectory)
            do {
                let bytes = try FileExportAssetStore.readBounded(file, maximum: WatermarkLimits.maximumFileBytes, operation: "watermark file read")
                let record = try codec.decode(bytes)
                guard record.id + Self.suffix == name else {
                    entries.append(WatermarkFileEntry(fileName: name, record: nil, problem: "its id does not match its file name"))
                    continue
                }
                entries.append(WatermarkFileEntry(fileName: name, record: record, problem: nil))
            } catch {
                let reason = (error as? PhotoError)?.safeDiagnostic ?? "it could not be read"
                entries.append(WatermarkFileEntry(fileName: name, record: nil, problem: reason))
            }
        }
        return entries.sorted { lhs, rhs in
            switch (lhs.record, rhs.record) {
            case let (left?, right?):
                let order = WatermarkRecord.nameKey(left.name).compare(WatermarkRecord.nameKey(right.name))
                return order == .orderedSame ? left.id < right.id : order == .orderedAscending
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return lhs.fileName < rhs.fileName
            }
        }
    }

    public func save(_ record: WatermarkRecord) throws {
        if let problem = record.validationProblem() { throw PhotoError(.invalidInput, safeDiagnostic: problem) }
        let bytes = try codec.encode(record)
        guard bytes.count <= WatermarkLimits.maximumFileBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the watermark file would be larger than 256 KiB")
        }
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        } catch {
            throw POSIXErrorMapping.error(from: error, operation: "watermark folder create")
        }
        try FileDurability.replaceAtomically(bytes, at: url(for: record.id), temporaryDirectory: folderURL, operation: "watermark file save")
    }

    public func delete(id: String) throws {
        guard Self.isLowercaseUUID(id) else { throw PhotoError(.invalidInput, safeDiagnostic: "watermark id is not a lowercase UUID") }
        let file = url(for: id)
        guard let info = try lstatIfPresent(file, operation: "watermark file lookup") else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "the watermark file is already gone")
        }
        guard info.isRegularFile else { throw PhotoError(.invalidInput, safeDiagnostic: "the watermark entry is not a regular file") }
        let removed = try pathSyscall(file) { path in unlink(path) }
        guard removed.succeeded else { throw POSIXErrorMapping.error(errno: removed.errorNumber, operation: "watermark file delete") }
        try FileDurability.syncDirectory(folderURL, operation: "watermark file delete")
    }
}

/// Where the export files live (S21c; S21 brief 5.1): `Application Support/TruongRoom/Export` in the
/// app container, or `Application Support/TruongRoom/uitest-<run>/Export` under the UI-test guard,
/// so automated runs never read or change the user's watermarks (the hook removes that folder).
/// Nothing is created until something is saved or imported.
public enum ExportSupportFolder {
    public static func root(applicationSupport: URL, uiTestRun: String?) -> URL {
        if let run = uiTestRun?.filter({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }), !run.isEmpty {
            return applicationSupport.appending(path: "TruongRoom/uitest-\(run)/Export", directoryHint: .isDirectory)
        }
        return applicationSupport.appending(path: "TruongRoom/Export", directoryHint: .isDirectory)
    }
}
