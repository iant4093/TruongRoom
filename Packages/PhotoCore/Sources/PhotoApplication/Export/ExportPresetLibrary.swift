import Foundation
import PhotoContracts
import PhotoDomain

/// The export presets of every catalog (S21d; ADR-052 item 3; S21 brief 5.1 and 5.6): global
/// files read through the strict codec. Save as Preset, Update with Current Settings, Rename,
/// Duplicate, Delete and Reveal are file operations; none of them touches a catalog or a job
/// (a job keeps its frozen copy).
///
/// - Names are unique after NFC and case folding; an optional group name is shown.
/// - A file that cannot be read (damaged, too large, or from a newer build) is listed as
///   "couldn't be read" with Reveal in Finder and is **never** updated, renamed or deleted here.
/// - Every write is compare-and-swap on the bytes this library last read, so an edit made
///   elsewhere meanwhile is never overwritten (`staleGeneration`: reload and try again).
/// - File I/O runs on a worker, never on the main actor.
public actor ExportPresetLibrary {
    private let storage: any ExportPresetStorage
    private let codec: any ExportPresetCodec
    private let worker = BlockingWorker(label: "app.truongroom.export.presets")
    private var entries: [ExportPresetEntry] = []

    public init(storage: any ExportPresetStorage, codec: any ExportPresetCodec) {
        self.storage = storage
        self.codec = codec
    }

    public nonisolated var folderURL: URL { storage.folderURL }
    public nonisolated var presetCodec: any ExportPresetCodec { codec }

    /// Reads the folder again. Presets sort by group, then name; unreadable files last.
    @discardableResult
    public func reload() async throws -> [ExportPresetEntry] {
        let storage = self.storage
        let codec = self.codec
        let records = try await worker.run { try storage.list() }
        var presets: [ExportPresetEntry] = []
        var unreadable: [ExportPresetEntry] = []
        for record in records {
            guard let bytes = record.bytes, let hash = record.contentHash else {
                unreadable.append(.unreadable(fileName: record.fileName, reason: record.problem ?? "couldn't be read", newer: false))
                continue
            }
            do {
                let preset = try codec.decode(bytes)
                guard preset.fileName == record.fileName else {
                    unreadable.append(.unreadable(fileName: record.fileName, reason: "its id does not match its file name", newer: false))
                    continue
                }
                presets.append(.preset(preset, contentHash: hash))
            } catch {
                let typed = (error as Any) as? PhotoError
                let newer = typed?.code == .unsupportedOperation
                unreadable.append(.unreadable(
                    fileName: record.fileName, reason: newer ? "needs a newer TruongRoom" : "the file is damaged", newer: newer
                ))
            }
        }
        presets.sort { a, b in
            let left = (a.preset?.group.map { ExportPreset.nameKey($0) } ?? "", a.preset?.nameKey ?? "")
            let right = (b.preset?.group.map { ExportPreset.nameKey($0) } ?? "", b.preset?.nameKey ?? "")
            return left < right
        }
        entries = presets + unreadable
        return entries
    }

    public var currentEntries: [ExportPresetEntry] { entries }

    public func preset(id: UUID) -> ExportPreset? {
        entries.lazy.compactMap(\.preset).first { $0.id == id }
    }

    // MARK: Commands

    /// Save as Preset…: a new file. The name must be unique (NFC + case fold).
    public func saveNew(name rawName: String, group: String?, settings: ExportSettings, destination: ExportDestinationSpec,
                        naming: ExportNamingSpec) async throws -> ExportPreset {
        let name = try Self.validName(rawName)
        try await requireUniqueName(name, except: nil)
        try settings.validate()
        let preset = ExportPreset(name: name, group: group.flatMap { try? Self.validName($0) }, settings: settings,
                                  destination: destination, naming: naming)
        let bytes = try codec.encode(preset)
        let storage = self.storage
        try await worker.run { try storage.create(fileName: preset.fileName, bytes: bytes) }
        try await reload()
        return preset
    }

    /// Update with Current Settings.
    public func update(id: UUID, settings: ExportSettings, destination: ExportDestinationSpec, naming: ExportNamingSpec) async throws
        -> ExportPreset {
        let (preset, hash) = try requireReadable(id)
        try settings.validate()
        return try await replace(preset.with(settings: settings, destination: destination, naming: naming), expecting: hash)
    }

    public func rename(id: UUID, to rawName: String) async throws -> ExportPreset {
        let (preset, hash) = try requireReadable(id)
        let name = try Self.validName(rawName)
        try await requireUniqueName(name, except: id)
        return try await replace(preset.with(name: name), expecting: hash)
    }

    /// Duplicate: "<name> copy" (then "copy 2" …), a new file and id.
    public func duplicate(id: UUID) async throws -> ExportPreset {
        let (preset, _) = try requireReadable(id)
        let taken = Set(entries.compactMap(\.preset).map(\.nameKey))
        var candidate = preset.name + " copy"
        var n = 2
        while taken.contains(ExportPreset.nameKey(candidate)) {
            candidate = preset.name + " copy \(n)"
            n += 1
        }
        let copy = ExportPreset(name: try Self.validName(candidate), group: preset.group, settings: preset.settings,
                                destination: preset.destination, naming: preset.naming)
        let bytes = try codec.encode(copy)
        let storage = self.storage
        try await worker.run { try storage.create(fileName: copy.fileName, bytes: bytes) }
        try await reload()
        return copy
    }

    /// Delete (after the user's confirmation): removes exactly the bytes last read.
    public func delete(id: UUID) async throws {
        let (preset, hash) = try requireReadable(id)
        let storage = self.storage
        try await worker.run { try storage.remove(fileName: preset.fileName, expecting: hash) }
        try await reload()
    }

    /// Reveal in Finder (presets and unreadable files alike).
    public nonisolated func fileURL(fileName: String) -> URL { storage.fileURL(fileName) }

    // MARK: Helpers

    private func replace(_ preset: ExportPreset, expecting hash: SHA256Digest) async throws -> ExportPreset {
        let bytes = try codec.encode(preset)
        let storage = self.storage
        try await worker.run { try storage.replace(fileName: preset.fileName, bytes: bytes, expecting: hash) }
        try await reload()
        return preset
    }

    private func requireReadable(_ id: UUID) throws -> (ExportPreset, SHA256Digest) {
        for entry in entries {
            if case .preset(let preset, let hash) = entry, preset.id == id { return (preset, hash) }
        }
        throw PhotoError(.invalidInput, safeDiagnostic: "That preset can't be changed: it couldn't be read or no longer exists.")
    }

    private func requireUniqueName(_ name: String, except: UUID?) async throws {
        try await reload()
        let key = ExportPreset.nameKey(name)
        if entries.compactMap(\.preset).contains(where: { $0.nameKey == key && $0.id != except }) {
            throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "A preset with this name already exists.")
        }
    }

    static func validName(_ raw: String) throws -> String {
        switch ExportPreset.validatedName(raw) {
        case .success(let name): return name
        case .failure(let error): throw error
        }
    }
}
