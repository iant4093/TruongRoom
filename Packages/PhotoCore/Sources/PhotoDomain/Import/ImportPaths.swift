import Foundation

/// Pure path rules for Copy import reservations (S03 brief section 2.3; WF-01/WF-18).
public enum ImportPaths {
    /// The uniqueness key of a destination path: Unicode NFC plus case folding, because the
    /// default APFS volume is case-insensitive and normalization-insensitive. Two relative
    /// paths with equal keys name the same file there.
    public static func destinationKey(_ relativePath: String) -> String {
        relativePath.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: nil)
    }

    /// The `n`-th collision candidate: `n == 1` is the planned name, then
    /// `name (2).ext`, `name (3).ext`… before the extension. Never an overwrite.
    public static func candidate(_ relativePath: String, attempt n: Int) -> String {
        guard n > 1 else { return relativePath }
        let directory = (relativePath as NSString).deletingLastPathComponent
        let fileName = (relativePath as NSString).lastPathComponent
        let ext = (fileName as NSString).pathExtension
        let stem = ext.isEmpty ? fileName : (fileName as NSString).deletingPathExtension
        let suffixed = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
        return directory.isEmpty ? suffixed : "\(directory)/\(suffixed)"
    }

    /// The only temporary name the app ever creates in a destination folder, and the only
    /// kind of file it ever removes there: `.truongroom-<command-id>.partial`.
    public static func partialName(commandID: CommandID) -> String {
        ".truongroom-\(commandID).partial"
    }

    /// True for names the app may remove: exactly its own `.partial` pattern.
    public static func isOwnPartialName(_ name: String) -> Bool {
        guard name.hasPrefix(".truongroom-"), name.hasSuffix(".partial") else { return false }
        let middle = name.dropFirst(".truongroom-".count).dropLast(".partial".count)
        return (try? CommandID(string: String(middle))) != nil
    }

    /// Rejects relative paths that could escape their root: absolute, empty, `.`/`..`
    /// segments, NUL or backslash.
    public static func isSafeRelativePath(_ relativePath: String) -> Bool {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), relativePath.utf8.count <= 4096,
              !relativePath.contains("\0"), !relativePath.contains("\\")
        else { return false }
        return relativePath.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { segment in
            !segment.isEmpty && segment != "." && segment != ".."
        }
    }
}

/// The immutable intent of an import job (`jobs.intent`, sorted-key JSON). The start
/// command's intent hash covers exactly these bytes.
///
/// Version 2 (S19d) adds the import options; every one of them is optional and **omitted when
/// absent**, so a plain Add or Copy still writes the exact version 1 bytes (`v` is 2 only when an
/// option is present). A build that does not know a field refuses the job (strict decode at the
/// verifier; `integrityFailure` here for an unknown version).
public struct ImportJobIntent: Sendable, Hashable, Codable {
    public static let currentVersion = 1
    /// The version of an intent that carries S19d options.
    public static let optionsVersion = 2

    public let v: Int
    public let mode: ImportMode
    public let duplicatePolicy: DuplicatePolicy
    /// Copy layout; nil for Add.
    public let layout: CopyLayout?
    public let sourceRootID: SourceRootID
    public let destinationRootID: SourceRootID?
    /// Last path component of the source folder (display only).
    public let sourceName: String

    // MARK: Version 2 (S19d), each omitted when absent

    /// The folder name of the `singleFolder` layout.
    public let layoutFolder: String?
    /// The rename template (Copy only).
    public let rename: ImportRenameSpec?
    /// The second copy (Copy only).
    public let secondCopy: ImportSecondCopySpec?
    /// Copy: non-photo files are copied alongside, verified, not catalogued (WF-19; default on, U19-2).
    /// Absent = false (S03 behavior: reported only).
    public let copyOtherFiles: Bool?
    /// A metadata template and/or keywords applied as a history step after the baseline.
    public let metadata: ImportMetadataSpec?
    /// A Fully supported develop preset applied as a history step after the baseline.
    public let preset: ImportPresetSpec?
    /// `folderSync` for Synchronize Folder; absent for the import sheet.
    public let origin: ImportOrigin?
    /// Synchronize Folder: the folder below the source root (`""`: the root itself).
    public let syncFolder: String?
    /// Eject the source volume when the job completes (offered for ejectable volumes only).
    public let ejectWhenDone: Bool?

    public init(
        mode: ImportMode, duplicatePolicy: DuplicatePolicy, layout: CopyLayout?, sourceRootID: SourceRootID,
        destinationRootID: SourceRootID?, sourceName: String, layoutFolder: String? = nil, rename: ImportRenameSpec? = nil,
        secondCopy: ImportSecondCopySpec? = nil, copyOtherFiles: Bool? = nil, metadata: ImportMetadataSpec? = nil,
        preset: ImportPresetSpec? = nil, origin: ImportOrigin? = nil, syncFolder: String? = nil, ejectWhenDone: Bool? = nil
    ) {
        let hasOptions = layoutFolder != nil || rename != nil || secondCopy != nil || copyOtherFiles != nil || metadata != nil
            || preset != nil || origin != nil || syncFolder != nil || ejectWhenDone != nil
            || (layout != nil && layout != .byCaptureDate)
        self.v = hasOptions ? Self.optionsVersion : Self.currentVersion
        self.mode = mode
        self.duplicatePolicy = duplicatePolicy
        self.layout = layout
        self.sourceRootID = sourceRootID
        self.destinationRootID = destinationRootID
        self.sourceName = sourceName
        self.layoutFolder = layoutFolder
        self.rename = rename
        self.secondCopy = secondCopy
        self.copyOtherFiles = copyOtherFiles
        self.metadata = metadata
        self.preset = preset
        self.origin = origin
        self.syncFolder = syncFolder
        self.ejectWhenDone = ejectWhenDone
    }

    /// The effective layout of a Copy (version 1 intents name `byCaptureDate`).
    public var effectiveLayout: CopyLayout { layout ?? .byCaptureDate }
    public var copiesOtherFiles: Bool { mode == .copy && copyOtherFiles == true }
    public var isFolderSync: Bool { origin == .folderSync }
}

/// Sorted-key UTF-8 JSON for command intents and results (same rules as recipes).
public enum CanonicalJSON {
    public static func encode<Value: Encodable>(_ value: Value) throws(PhotoError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .throw
        do {
            return try encoder.encode(value)
        } catch {
            throw PhotoError(.invalidInput, safeDiagnostic: "value is not encodable as canonical JSON")
        }
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws(PhotoError) -> Value {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "stored JSON does not decode as \(Value.self)")
        }
    }
}

/// The intent of one `import.registerAsset` command (S03 brief section 3.3). A retry with
/// the same command ID must carry exactly these bytes to get the recorded result.
public struct ImportRegistrationIntent: Sendable, Hashable, Codable {
    public let jobID: JobID
    public let ordinal: Int64
    public let mode: ImportMode
    public let sourceHash: SHA256Digest
    public let locationKey: SHA256Digest
    /// S22b: the SHA-256 of the sidecar bytes the baseline was built from (absent from the bytes
    /// when no sidecar was read, so earlier intents are unchanged).
    public let sidecarHash: SHA256Digest?
    /// ADR-144 F1 (D4-2): the decoder pin the sidecar-imported baseline records, exactly as an
    /// edit's intent names its pin. Present exactly when the baseline recipe is pinned; absent from
    /// the bytes otherwise, so every earlier intent (and every neutral import) is unchanged.
    public let baselinePin: ImportBaselinePin?
    /// ADR-144 F1: `true` when the sidecar's settings were applied to a camera RAW's baseline but its
    /// decoder could not be resolved at import (the file could not be inspected): the baseline is
    /// then unpinned and the first edit pins, as before F1. Absent otherwise. A registration with
    /// neither field and an applied, non-neutral sidecar baseline was written before F1 (legacy).
    public let baselinePinUnresolved: Bool?

    public init(
        jobID: JobID, ordinal: Int64, mode: ImportMode, sourceHash: SHA256Digest, locationKey: SHA256Digest, sidecarHash: SHA256Digest? = nil,
        baselinePin: ImportBaselinePin? = nil, baselinePinUnresolved: Bool? = nil
    ) {
        self.jobID = jobID
        self.ordinal = ordinal
        self.mode = mode
        self.sourceHash = sourceHash
        self.locationKey = locationKey
        self.sidecarHash = sidecarHash
        self.baselinePin = baselinePin
        self.baselinePinUnresolved = baselinePinUnresolved == true ? true : nil
    }
}

/// ADR-144 F1: the decoder a sidecar-imported baseline is pinned to (the same provider and version
/// the recipe's `providerConfig` names), recorded in the registration's intent.
public struct ImportBaselinePin: Sendable, Hashable, Codable {
    public let providerID: String
    public let decoderVersion: String

    public init(providerID: String, decoderVersion: String) {
        self.providerID = providerID
        self.decoderVersion = decoderVersion
    }
}

/// The recorded result of an `import.registerAsset` command.
public struct ImportRegistrationResult: Sendable, Hashable, Codable {
    public let assetID: AssetID
    public let variantID: VariantID
    public let revisionID: RevisionID
    /// ADR-144 F1: the OS RAW identity (`kern.osversion`) when a sidecar baseline was pinned at
    /// import, the provenance an edit's result records with its pin. Absent otherwise (every
    /// earlier result's bytes are unchanged).
    public let osRawIdentity: String?

    public init(assetID: AssetID, variantID: VariantID, revisionID: RevisionID, osRawIdentity: String? = nil) {
        self.assetID = assetID
        self.variantID = variantID
        self.revisionID = revisionID
        self.osRawIdentity = osRawIdentity
    }
}
