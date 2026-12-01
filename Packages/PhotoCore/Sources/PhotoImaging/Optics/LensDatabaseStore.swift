import Foundation
import PhotoDomain
import PhotoParsers

/// The bundled lens database after verification: the profile manifest, its Lensfun source and
/// the parsed database.
public struct LoadedLensDatabase: Sendable {
    public let manifest: LensProfileManifest
    public let source: LensProfileManifest.Source
    public let database: LensfunDatabase

    public var status: LensDatabaseStatus {
        .available(
            sourceID: source.id, version: source.version, license: source.license, fileCount: source.files.count,
            lensCount: database.lenses.count, cameraCount: database.cameras.count
        )
    }
}

/// Loads the bundled Lensfun database (S17a brief section 2). The resources folder holds
/// `ProfileManifests/lens-profiles.json` and the source directory the manifest names
/// (`LensDatabase/lensfun-bbd4332a/`, copied into the app by the build from the committed,
/// hash-verified `Resources/LensDatabase/` copy).
///
/// Every file the manifest lists is read, its size and SHA-256 are compared with the manifest,
/// and only then is it parsed. A missing manifest or folder is `missingProfile` (this build has
/// no lens database); a missing, changed or unparseable listed file is `integrityFailure`. In
/// both cases the caller shows the database as unavailable and guesses no correction. Nothing is
/// written and no file outside the given folder is opened.
public enum LensDatabaseStore {
    public static let manifestPath = "ProfileManifests/lens-profiles.json"
    static let maximumManifestBytes = 1 << 20

    public static func load(resources: URL) throws(PhotoError) -> LoadedLensDatabase {
        let manifestURL = resources.appending(path: manifestPath, directoryHint: .notDirectory)
        guard let manifestBytes = read(manifestURL, maximumBytes: maximumManifestBytes) else {
            throw PhotoError(.missingProfile, safeDiagnostic: "the lens profile manifest is not in this build")
        }
        let manifest: LensProfileManifest
        do throws(ParseFailure) {
            manifest = try LensProfileManifestParser.parse(manifestBytes)
        } catch {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the lens profile manifest was rejected: \(error.reason)")
        }
        guard let source = manifest.sources.first(where: { $0.kind == .lensfun }) else {
            throw PhotoError(.missingProfile, safeDiagnostic: "the lens profile manifest names no Lensfun source")
        }
        guard source.files.count <= LensfunLimits.standard.maximumFiles else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the lens database lists more than \(LensfunLimits.standard.maximumFiles) files")
        }
        let folder = resources.appending(path: source.directory, directoryHint: .isDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue else {
            throw PhotoError(.missingProfile, safeDiagnostic: "the lens database folder is not in this build")
        }
        var database = LensfunDatabase()
        for (index, file) in source.files.enumerated() {
            let url = folder.appending(path: file.path, directoryHint: .notDirectory)
            guard let bytes = read(url, maximumBytes: LensfunLimits.standard.xml.maximumBytes) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "lens database file \(index + 1) of \(source.files.count) is missing or unreadable")
            }
            guard bytes.count == file.bytes, hex(ParserSHA256.digest(bytes)) == file.sha256 else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "lens database file \(index + 1) of \(source.files.count) differs from the manifest hash")
            }
            guard file.path.hasSuffix(".xml") else { continue }
            do throws(ParseFailure) {
                database.add(try LensfunReader.parse(bytes, fileName: file.path))
            } catch {
                throw PhotoError(.integrityFailure, safeDiagnostic: "lens database file \(index + 1) of \(source.files.count) was rejected: \(error.reason)")
            }
        }
        guard !database.lenses.isEmpty, !database.cameras.isEmpty else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the lens database holds no lenses or cameras")
        }
        return LoadedLensDatabase(manifest: manifest, source: source, database: database)
    }

    /// The whole regular file, or nil when it is missing, not a regular file, or larger than
    /// `maximumBytes` (checked before reading).
    static func read(_ url: URL, maximumBytes: Int) -> [UInt8]? {
        let path = url.path(percentEncoded: false)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, size <= maximumBytes,
              let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), data.count <= maximumBytes
        else { return nil }
        return [UInt8](data)
    }

    static func hex(_ digest: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var text = [UInt8]()
        text.reserveCapacity(digest.count * 2)
        for byte in digest {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }
}
