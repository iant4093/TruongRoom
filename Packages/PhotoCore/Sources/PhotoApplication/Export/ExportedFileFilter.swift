import Foundation
import PhotoContracts
import PhotoDomain

/// The documented hook for S19d's Synchronize Folder (C21-16; S21 brief 5.4; acceptance D8).
/// S21d provides this interface and its catalog query; S19d's
/// `PhotoApplication/Import/FolderSync.swift` calls it before the sync dialog counts new photos
/// and (batch B1-H) before it counts a rendered file as a companion of its RAW:
///
/// ```swift
/// // S19d FolderSync, after hashing the added files it found:
/// let split = try await ExportedFileFilter(store: exportStore).partition(addedFiles)
/// // offer split.newPhotos for import; list split.exported as "Exported by TruongRoom (N)".
/// ```
///
/// A found file is an export of this catalog when a `succeeded` export output has the same name
/// (NFC + case fold), the same size and the same SHA-256, and either was written by a "same
/// folder as original" grant into that source root and relative folder, or into a chosen folder
/// (whose place relative to the source root is not resolved here; name, size and hash together
/// identify it). Such files are never offered as new photos (V115). Nothing is deleted or moved.
public struct ExportedFileFilter: Sendable {
    public struct Partition: Sendable, Hashable {
        public let newPhotos: [ExportedFileCandidate]
        public let exported: [ExportedFileCandidate]
    }

    /// Candidates per store call (one pass over the succeeded outputs each).
    public static let batchSize = 4096

    private let store: any ExportStore

    public init(store: any ExportStore) {
        self.store = store
    }

    public func partition(_ candidates: [ExportedFileCandidate]) async throws -> Partition {
        var newPhotos: [ExportedFileCandidate] = []
        var exported: [ExportedFileCandidate] = []
        var start = 0
        while start < candidates.count {
            let batch = Array(candidates[start..<min(start + Self.batchSize, candidates.count)])
            let matches = try await store.exportedOutputMatches(batch)
            guard matches.count == batch.count else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the exported-file query returned the wrong number of answers")
            }
            for (candidate, isExport) in zip(batch, matches) {
                if isExport { exported.append(candidate) } else { newPhotos.append(candidate) }
            }
            start += Self.batchSize
        }
        return Partition(newPhotos: newPhotos, exported: exported)
    }
}
