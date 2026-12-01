import Foundation
import PhotoContracts
import PhotoDomain

/// The use cases of the Edit Watermarks… sheet and the Export panel's Watermark section (S21c;
/// S21 brief section 4): list, save, save as, delete, choose an image, and the frozen reference a
/// job's settings carry. File work runs on this actor, never on the main actor.
///
/// Rules:
/// - names are unique after NFC and case folding (as preset names are, S21 brief 5.1);
/// - a chosen image is copied into the app-owned asset store first (size and header checked before
///   any decode); the spec then refers to it by hash only;
/// - deleting a watermark never touches a job: the job's settings hold a frozen copy of the spec
///   and the asset's hash, and assets are never deleted in Beta 1;
/// - a file that cannot be read is reported with its reason and left alone.
public actor WatermarkLibrary {
    private let files: any WatermarkFileStore
    private let assets: any ExportAssetStore
    private let digester: any ContentDigester

    public init(files: any WatermarkFileStore, assets: any ExportAssetStore, digester: any ContentDigester) {
        self.files = files
        self.assets = assets
        self.digester = digester
    }

    /// Every watermark file, readable ones first by name, then the ones that could not be read.
    public func entries() throws -> [WatermarkFileEntry] {
        try files.list()
    }

    /// Saves `record` (a new one or an update of the same id). Another watermark with the same name
    /// (after NFC and case folding) is refused with `invalidInput`.
    @discardableResult
    public func save(_ record: WatermarkRecord) throws -> WatermarkRecord {
        let normalized = WatermarkRecord(id: record.id, name: record.name.trimmingCharacters(in: .whitespaces), spec: record.spec.normalized())
        if let problem = normalized.validationProblem() { throw PhotoError(.invalidInput, safeDiagnostic: problem) }
        let key = WatermarkRecord.nameKey(normalized.name)
        let clash = try files.list().contains { entry in
            guard let other = entry.record, other.id != normalized.id else { return false }
            return WatermarkRecord.nameKey(other.name) == key
        }
        if clash { throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "Another watermark already has this name") }
        if let image = normalized.spec.image, !assets.contains(sha256: image.sha256) {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: WatermarkErrors.imageMissing)
        }
        try files.save(normalized)
        return normalized
    }

    public func delete(id: String) throws {
        try files.delete(id: id)
    }

    /// Copies a user-chosen PNG or JPEG into the asset store (refusals are typed and say why).
    public func importImage(from url: URL) throws -> ExportAssetFacts {
        try assets.importAsset(from: url)
    }

    public func assetAvailable(sha256: String) -> Bool {
        assets.contains(sha256: sha256)
    }

    /// The asset's bytes, verified (for the placement preview).
    public func assetBytes(sha256: String) throws -> Data {
        try assets.read(sha256: sha256)
    }

    /// The reference export settings carry for `record`: its id, a frozen copy of the spec and the
    /// spec's SHA-256 (and the image's hash).
    public nonisolated func reference(for record: WatermarkRecord) throws -> ExportWatermarkReference {
        let spec = record.spec.normalized()
        return ExportWatermarkReference(id: record.id, specHash: try specHash(spec), spec: spec)
    }

    /// Lowercase hex SHA-256 of the spec's canonical bytes.
    public nonisolated func specHash(_ spec: WatermarkSpec) throws -> String {
        digester.sha256(of: try spec.canonicalBytes()).hex
    }

    /// The folder for Reveal in Finder.
    public nonisolated var folderURL: URL { files.folderURL }
}
