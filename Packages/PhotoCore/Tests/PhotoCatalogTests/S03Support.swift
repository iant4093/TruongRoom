import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Builders for S03 import-store tests. SHA-256 values that must be real (recipe hashes the
/// verifier re-checks) come from the system `shasum`, because this test target may not
/// import CryptoKit (document 25 allowlist).
enum S03 {
    static func digest(_ byte: UInt8) -> SHA256Digest {
        try! SHA256Digest(bytes: [UInt8](repeating: byte, count: 32))
    }

    static func digest(seed: Int) -> SHA256Digest {
        var bytes = [UInt8](repeating: 0, count: 32)
        var value = UInt64(truncatingIfNeeded: seed) &* 0x9E37_79B9_7F4A_7C15 &+ 1
        for index in 0..<32 {
            value ^= value << 13; value ^= value >> 7; value ^= value << 17
            bytes[index] = UInt8(truncatingIfNeeded: value)
        }
        return try! SHA256Digest(bytes: bytes)
    }

    /// SHA-256 of `data` by `/usr/bin/shasum` (independent implementation).
    static func sha256(_ data: Data, workspace: TestWorkspace) throws -> SHA256Digest {
        let file = workspace.url("hash-\(UUID().uuidString).bin")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try SHA256Digest(hex: try PhotoCatalogTests.sha256(of: file))
    }

    static func root(_ role: SourceRootRole = .addSource, name: String = "source") -> SourceRootRecord {
        SourceRootRecord(
            rootID: SourceRootID(), role: role, bookmark: Data([1, 2, 3]), readOnly: role != .copyDestination,
            volumeUUID: "TEST-VOLUME", displayName: name
        )
    }

    struct Job {
        let id: JobID
        let intent: ImportJobIntent
        let source: SourceRootRecord
        let destination: SourceRootRecord?
    }

    /// `import.start` with a source root (and a destination root for Copy).
    static func startJob(
        _ store: GRDBCatalogStore, mode: ImportMode = .add, policy: DuplicatePolicy = .skipSuspectedDuplicates,
        name: String = "source", workspace: TestWorkspace? = nil, reusing existingDestination: SourceRootRecord? = nil
    ) async throws -> Job {
        let source = root(mode == .add ? .addSource : .copySource, name: name)
        let destination = mode == .copy ? (existingDestination ?? root(.copyDestination, name: "destination")) : nil
        let intent = ImportJobIntent(
            mode: mode, duplicatePolicy: policy, layout: mode == .copy ? .byCaptureDate : nil,
            sourceRootID: source.rootID, destinationRootID: destination?.rootID, sourceName: name
        )
        let bytes = try CanonicalJSON.encode(intent)
        let job = JobID()
        try await store.startImportJob(ImportJobStart(
            jobID: job, commandID: CommandID(), intent: intent, intentBytes: bytes,
            // The verifier re-hashes intents, so tests that run it pass a workspace for shasum.
            intentHash: try workspace.map { try sha256(bytes, workspace: $0) } ?? digest(seed: bytes.count),
            // A reused destination root already exists; only new roots are inserted.
            roots: [source] + (existingDestination == nil ? (destination.map { [$0] } ?? []) : [])
        ))
        return Job(id: job, intent: intent, source: source, destination: destination)
    }

    static func discovered(_ paths: [String], size: Int64 = 1000, fileClass: ImportFileClass = .raw) -> [NewImportItem] {
        paths.map { NewImportItem(file: DiscoveredFile(relativePath: $0, byteLength: size, modificationNanoseconds: 1, fileClass: fileClass), commandID: CommandID()) }
    }

    /// Discovers `paths` (≤32) and finishes discovery. Returns the pending items.
    static func discoverAndRun(_ store: GRDBCatalogStore, _ job: Job, paths: [String], size: Int64 = 1000) async throws -> [PendingImportItem] {
        _ = try await store.appendDiscoveredItems(job: job.id, generation: 0, items: discovered(paths, size: size))
        try await store.finishDiscovery(job: job.id, generation: 0)
        return try await store.pendingItems(job: job.id, after: nil, limit: 32)
    }

    static func metadata(captureTime: Int64? = 1_750_000_000_000, lens: String? = "RF100-400mm F5.6-8 IS USM") -> SourceImageMetadata {
        SourceImageMetadata(
            width: 6960, height: 4640, orientation: 1, orientationInvalid: false, captureTime: captureTime,
            captureOffset: "-06:00", make: "Canon", model: "Canon EOS R7", lensModel: lens, lensMake: nil,
            focalLength: 100, fNumber: 5.6, exposureTime: 0.0025, iso: 100, typeIdentifier: "com.canon.cr3-raw-image"
        )
    }

    /// A complete registration of `item` whose recipe hash is the real SHA-256.
    static func registration(
        _ item: PendingImportItem, job: Job, workspace: TestWorkspace, sourceHash: SHA256Digest? = nil,
        locationKey: SHA256Digest? = nil, byteLength: Int64 = 1000, captureTime: Int64? = 1_750_000_000_000
    ) throws -> ImportRegistration {
        let assetID = AssetID()
        let recipe = try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: assetID))
        let hash = sourceHash ?? digest(seed: Int(item.ordinal) + 1000)
        let key = locationKey ?? digest(seed: Int(item.ordinal) + 5000)
        let intent = ImportRegistrationIntent(jobID: job.id, ordinal: item.ordinal, mode: job.intent.mode, sourceHash: hash, locationKey: key)
        let meta = metadata(captureTime: captureTime)
        return ImportRegistration(
            ordinal: item.ordinal, commandID: item.commandID, intent: intent, intentBytes: try CanonicalJSON.encode(intent),
            assetID: assetID, variantID: VariantID(), revisionID: RevisionID(), historyEventID: HistoryEventID(),
            locationID: AssetLocationID(), locationRootID: job.destination?.rootID ?? job.source.rootID,
            locationRelativePath: item.relativePath,
            locationFacts: SourceReadFacts(byteLength: byteLength, modificationNanoseconds: 1, volumeUUID: "TEST-VOLUME", locationKey: key, contentHash: hash),
            sourceHash: hash, sourceLocationKey: key, metadata: meta,
            metadataJSON: try AssetMetadataEncoding.encode(meta, originalFileName: (item.relativePath as NSString).lastPathComponent),
            recipe: recipe, recipeHash: try sha256(recipe, workspace: workspace), transferDetail: "referenced"
        )
    }
}
