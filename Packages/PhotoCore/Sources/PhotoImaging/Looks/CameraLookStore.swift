import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The camera-look store (S18a; S18 brief section 3.2): the manifest and the look files of this
/// copy of the app, verified and parsed **once**, at first use.
///
/// - **Bundled looks:** `<resources>/ProfileManifests/camera-looks.json` and the files it lists
///   under `<resources>/CameraLooks/`. S18a–c ship an empty manifest: no look is bundled until S18d.
/// - **Test looks (ADR-083 item 2):** a folder with its own `camera-looks.json`, given only by the
///   composition root when the app was launched with `-TRCameraLookTestDirectory <path>` **and** a
///   `…uitest-…` preferences suite. Every look from it is marked a test look, its name ends in
///   "(synthetic)", it is never `qualified`, and it can never replace a bundled look.
///
/// For each manifest row the file is read (at most 2 MiB), its SHA-256 compared with the row, the
/// bytes parsed and validated by PhotoParsers' bounded reader, and the row's labels compared with
/// the file. Anything that fails makes **that look** unavailable with a reason (`refused`); the
/// other looks still load; nothing is guessed and no other look is ever used in its place. A
/// recipe is served only by the exact bytes it names (id, version and hash).
///
/// Nothing is written, and no file outside the two folders is opened. Foundation only: the
/// Float32 textures of a look are built from these tables by `CameraLookRenderer`.
public final class CameraLookStore: CameraLookCatalogProviding, @unchecked Sendable {
    public struct Location: Sendable, Hashable {
        public let manifestURL: URL
        /// The folder the manifest rows' `path`s are relative to.
        public let lookRoot: URL
        public let isTest: Bool

        public init(manifestURL: URL, lookRoot: URL, isTest: Bool) {
            self.manifestURL = manifestURL
            self.lookRoot = lookRoot
            self.isTest = isTest
        }
    }

    public static let manifestPath = "ProfileManifests/camera-looks.json"
    public static let bundledLookFolder = "CameraLooks"
    static let maximumManifestBytes = CameraLookManifestParser.limits.maximumBytes

    /// The bundled manifest and look folder inside the app's resources.
    public static func bundledLocation(resources: URL) -> Location {
        Location(manifestURL: resources.appending(path: manifestPath, directoryHint: .notDirectory),
                 lookRoot: resources.appending(path: bundledLookFolder, directoryHint: .isDirectory), isTest: false)
    }

    /// A test-launch folder: its own manifest next to its look files.
    public static func testLocation(directory: URL) -> Location {
        Location(manifestURL: directory.appending(path: CameraLookManifestParser.fileName, directoryHint: .notDirectory),
                 lookRoot: directory, isTest: true)
    }

    /// One verified look: its labels and its tables.
    struct Entry: Sendable {
        let descriptor: CameraLookDescriptor
        let tables: CameraLookTables
    }

    struct Loaded: Sendable {
        var entries: [CameraLookReference: Entry] = [:]
        var refused: [CameraLookRefusal] = []
        var snapshot = CameraLookCatalogSnapshot.empty
    }

    private struct State {
        var loaded: Loaded?
        var loads = 0
        var tableRequests = 0
    }

    private let locations: [Location]
    private let state = Protected(State())

    /// `bundled` nil: this build has no look resources at all (tests). `test` nil: no test folder
    /// (every normal launch).
    public init(bundled: Location?, test: Location? = nil) {
        locations = [bundled, test].compactMap { $0 }
    }

    /// A store with no look: only Apple native exists.
    public static let empty = CameraLookStore(bundled: nil)

    // MARK: Reading

    public func catalog() async -> CameraLookCatalogSnapshot {
        await Task.detached(priority: .utility) { [self] in loaded().snapshot }.value
    }

    /// The verified looks (loaded at first use, under the lock; later calls only read).
    func loaded() -> Loaded {
        state.withLock { state in
            if let loaded = state.loaded { return loaded }
            let loaded = Self.load(locations)
            state.loaded = loaded
            state.loads += 1
            return loaded
        }
    }

    /// The snapshot, loading at first use (callers off the main actor).
    public var snapshot: CameraLookCatalogSnapshot { loaded().snapshot }

    /// The tables of exactly the bytes a recipe names. `missingProfile` when this copy has no look
    /// with that id, version and hash; `integrityFailure` when a file for that id and version was
    /// refused. **Never** another look and never Apple native (hard rules 4 and 5).
    public func tables(for reference: CameraLookReference) throws(PhotoError) -> CameraLookTables {
        let loaded = loaded()
        state.withLock { $0.tableRequests += 1 }
        if let entry = loaded.entries[reference] { return entry.tables }
        throw Self.unavailableError(loaded.snapshot.resolution(for: CameraLookValues(look: reference)), reference: reference)
    }

    public func descriptor(for reference: CameraLookReference) -> CameraLookDescriptor? {
        loaded().entries[reference]?.descriptor
    }

    /// The typed error of a look that cannot be rendered.
    static func unavailableError(_ resolution: CameraLookResolution, reference: CameraLookReference) -> PhotoError {
        if case .damaged = resolution {
            return PhotoError(.integrityFailure, retryability: .permanent, safeDiagnostic: CameraLookText.damagedDiagnostic(reference))
        }
        return PhotoError(.missingProfile, retryability: .permanent, safeDiagnostic: CameraLookText.missingDiagnostic(reference))
    }

    /// Evidence counters (the ledger shows that a profile switch loads no file twice).
    public var counts: (loads: Int, tableRequests: Int, looks: Int, refused: Int) {
        state.withLock { state in
            (state.loads, state.tableRequests, state.loaded?.entries.count ?? 0, state.loaded?.refused.count ?? 0)
        }
    }

    // MARK: Loading

    static func load(_ locations: [Location]) -> Loaded {
        var loaded = Loaded()
        for location in locations {
            guard let manifestBytes = read(location.manifestURL, maximumBytes: maximumManifestBytes) else {
                // No manifest: a build without look resources, or an empty test folder. A test
                // folder that was asked for and has no manifest is worth saying.
                if location.isTest {
                    loaded.refused.append(CameraLookRefusal(name: "test look folder", reason: "the folder has no readable \(CameraLookManifestParser.fileName)"))
                }
                continue
            }
            let manifest: CameraLookManifest
            do throws(ParseFailure) {
                manifest = try CameraLookManifestParser.parse(manifestBytes)
            } catch {
                loaded.refused.append(CameraLookRefusal(
                    name: location.isTest ? "test look manifest" : "look manifest", reason: "the look manifest was rejected: \(error.reason)"
                ))
                continue
            }
            for row in manifest.looks {
                let name = "\(row.id) v\(row.version)"
                func refuse(_ reason: String) {
                    loaded.refused.append(CameraLookRefusal(name: name, id: row.id, version: row.version, reason: reason))
                }
                guard !loaded.entries.keys.contains(where: { $0.id == row.id && $0.version == row.version }) else {
                    refuse(location.isTest ? "a test look may not replace a bundled look" : "the look is listed twice")
                    continue
                }
                let url = location.lookRoot.appending(path: row.path, directoryHint: .notDirectory)
                guard let bytes = read(url, maximumBytes: CameraLookFileParser.maximumBytes) else {
                    refuse("its file is missing, unreadable or larger than 2 MiB")
                    continue
                }
                // The hash first: altered bytes are refused before anything interprets them.
                guard LensDatabaseStore.hex(ParserSHA256.digest(bytes)) == row.sha256 else {
                    refuse("its file failed the integrity check (the bytes do not match the manifest hash)")
                    continue
                }
                let parsed: ParsedCameraLook
                do throws(CameraLookFileFailure) {
                    parsed = try CameraLookFileParser.parse(bytes)
                } catch {
                    refuse("its file was rejected (\(error.outcome))")
                    continue
                }
                if let disagreement = row.disagreement(with: parsed) {
                    refuse(disagreement)
                    continue
                }
                do throws(PhotoError) {
                    let made = try Self.entry(parsed, substitutes: row.substitutes, isTest: location.isTest)
                    loaded.entries[made.descriptor.reference] = made
                } catch {
                    refuse("its values were rejected")
                }
            }
        }
        loaded.snapshot = CameraLookCatalogSnapshot(looks: loaded.entries.values.map(\.descriptor), refused: loaded.refused)
        return loaded
    }

    /// The Domain values of a parsed, validated look file.
    static func entry(_ parsed: ParsedCameraLook, substitutes: [String], isTest: Bool) throws(PhotoError) -> Entry {
        guard let toneMode = CameraLookTables.ToneMode(rawValue: parsed.toneMode), let source = CameraLookSource(rawValue: parsed.source),
              let qualification = CameraLookQualificationStatus(rawValue: parsed.qualificationStatus)
        else { throw PhotoError(.integrityFailure, safeDiagnostic: "a camera look has an unknown token") }
        let reference = try CameraLookReference(id: parsed.id, version: parsed.version, sha256: try SHA256Digest(hex: parsed.sha256))
        let tables = try CameraLookTables(matrix: parsed.matrix, toneMode: toneMode, tone: parsed.tone, residualSize: parsed.residualSize,
                                          residual: parsed.residual)
        let descriptor = CameraLookDescriptor(
            reference: reference, displayName: parsed.displayName, style: parsed.style, make: parsed.make, model: parsed.model,
            providerID: parsed.providerID, decoderVersions: parsed.decoderVersions, source: source, license: parsed.license,
            qualification: qualification, evidence: parsed.evidence, fittedOSBuild: parsed.osRawIdentity,
            // A test look never stands in for an imported profile name (S18c).
            substitutes: isTest ? [] : substitutes, isTestLook: isTest
        )
        return Entry(descriptor: descriptor, tables: tables)
    }

    /// The whole regular file, or nil when it is missing, not a regular file (a symbolic link is
    /// not followed to one), or larger than `maximumBytes` (checked before reading).
    static func read(_ url: URL, maximumBytes: Int) -> [UInt8]? {
        LensDatabaseStore.read(url, maximumBytes: maximumBytes)
    }
}
