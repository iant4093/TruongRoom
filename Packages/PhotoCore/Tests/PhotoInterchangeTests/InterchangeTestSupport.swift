import Foundation
import PhotoContracts
import PhotoDomain
import PhotoInterchange
import PhotoParsers

/// The committed synthetic XMP test vectors and their hand-stated expectations
/// (`Tests/Fixtures/xmp`, made by `make_xmp_fixtures.py`). No private preset is read here.
enum Vectors {
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let root = repositoryRoot.appending(path: "Tests/Fixtures/xmp", directoryHint: .isDirectory)

    static func url(_ relative: String) -> URL {
        root.appending(path: relative, directoryHint: .notDirectory)
    }

    static func bytes(_ relative: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: url(relative)))
    }

    static func section(_ name: String) throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: url("MANIFEST.json"))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let section = object[name] as? [String: [String: Any]]
        else { throw CocoaError(.fileReadCorruptFile) }
        return section
    }

    static func document(_ relative: String) throws -> CRSClassifiedDocument {
        try CRSClassifierCore.classify(bytes: try bytes(relative), context: .presetFile)
    }

    /// A develop preset packet with the given Camera Raw attributes (invented values).
    static func preset(_ settings: [(String, String)], elements: String = "", process: String? = "15.4") -> [UInt8] {
        var attributes = [("PresetType", "Normal")]
        if let process { attributes.append(("ProcessVersion", process)) }
        let attributeText = (attributes + settings).map { " crs:\($0.0)=\"\($0.1)\"" }.joined()
        let text = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\">"
            + "<rdf:Description rdf:about=\"\" xmlns:crs=\"\(XMPNamespace.cameraRaw)\"\(attributeText)>\(elements)</rdf:Description></rdf:RDF></x:xmpmeta>"
        return Array(text.utf8)
    }

    static func report(
        _ bytes: [UInt8], capabilities: DevelopCapabilitySet = .current, destination: PresetDestination? = nil
    ) throws -> PresetCompatibilityReport {
        PresetCompatibility.evaluate(
            try CRSClassifierCore.classify(bytes: bytes, context: .presetFile), capabilities: capabilities, destination: destination
        )
    }

    static func sha256(_ bytes: [UInt8]) -> SHA256Digest {
        // 32 bytes always.
        try! SHA256Digest(bytes: ParserSHA256.digest(bytes))
    }
}

/// A per-test scratch folder under `TestWork/S22a/package-tests/` (document 14: tests never
/// write outside TestWork and never touch ~/Pictures), removed by `remove()`.
struct Scratch {
    let root: URL

    init(_ label: String) throws {
        root = Vectors.repositoryRoot
            .appending(path: "TestWork/S22a/package-tests/\(label)-\(UUID().uuidString.prefix(8).lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Every regular file under the folder, as paths relative to it ("staging/0000.xmp"), sorted.
    func files() -> [String] {
        let base = root.path(percentEncoded: false)
        let all = (try? FileManager.default.subpathsOfDirectory(atPath: base)) ?? []
        return all.filter { relative in
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: root.appending(path: relative).path(percentEncoded: false), isDirectory: &isDirectory)
            return exists && !isDirectory.boolValue
        }.sorted()
    }
}

/// A plain-file ``PresetLibraryStorage`` for the registry tests, with fault injection. It keeps
/// the contract's meaning (atomic manifest replace with compare-and-swap, content-addressed
/// sources, staging folders); the durable production implementation is PhotoFiles'
/// `PresetLibraryFiles`, tested in PhotoFilesTests and used by the hosted integration test.
final class TestPresetStorage: PresetLibraryStorage, @unchecked Sendable {
    enum Step: Hashable {
        case readManifest, replaceManifest, writeSource, readSource, makeStaging
    }

    let root: URL
    private let lock = NSLock()
    private var failing: [Step: PhotoErrorCode] = [:]
    private var counts: [Step: Int] = [:]

    init(root: URL) {
        self.root = root
    }

    var manifestURL: URL { root.appending(path: "library.json", directoryHint: .notDirectory) }
    var sourcesURL: URL { root.appending(path: "sources", directoryHint: .isDirectory) }
    var stagingURL: URL { root.appending(path: "staging", directoryHint: .isDirectory) }

    func fail(_ step: Step, with code: PhotoErrorCode?) {
        lock.lock()
        failing[step] = code
        lock.unlock()
    }

    func count(_ step: Step) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[step] ?? 0
    }

    private func enter(_ step: Step) throws(PhotoError) {
        lock.lock()
        counts[step, default: 0] += 1
        let code = failing[step]
        lock.unlock()
        if let code { throw PhotoError(code, safeDiagnostic: "injected failure") }
    }

    func sourceNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: sourcesURL.path(percentEncoded: false))) ?? []).sorted()
    }

    func stagingNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: stagingURL.path(percentEncoded: false))) ?? []).sorted()
    }

    func manifestBytes() -> Data? {
        try? Data(contentsOf: manifestURL)
    }

    // MARK: PresetLibraryStorage

    func readManifest() throws(PhotoError) -> Data? {
        try enter(.readManifest)
        guard FileManager.default.fileExists(atPath: manifestURL.path(percentEncoded: false)) else { return nil }
        guard let data = try? Data(contentsOf: manifestURL) else { throw PhotoError(.ioFailure, safeDiagnostic: "read failed") }
        return data
    }

    func replaceManifest(_ bytes: Data, expecting previous: SHA256Digest?) throws(PhotoError) {
        try enter(.replaceManifest)
        let current = (try? Data(contentsOf: manifestURL)).map { Vectors.sha256([UInt8]($0)) }
        guard current == previous else { throw PhotoError(.staleGeneration, safeDiagnostic: "the preset library changed on disk since it was read") }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try bytes.write(to: manifestURL, options: .atomic)
        } catch {
            throw PhotoError(.ioFailure, safeDiagnostic: "write failed")
        }
    }

    func writeSource(_ bytes: Data, hash: SHA256Digest) throws(PhotoError) {
        try enter(.writeSource)
        guard Vectors.sha256([UInt8](bytes)) == hash else { throw PhotoError(.invalidInput, safeDiagnostic: "hash mismatch") }
        do {
            try FileManager.default.createDirectory(at: sourcesURL, withIntermediateDirectories: true)
            try bytes.write(to: sourcesURL.appending(path: hash.hex + ".xmp"), options: .atomic)
        } catch {
            throw PhotoError(.ioFailure, safeDiagnostic: "write failed")
        }
    }

    func readSource(_ hash: SHA256Digest) throws(PhotoError) -> Data {
        try enter(.readSource)
        guard let data = try? Data(contentsOf: sourcesURL.appending(path: hash.hex + ".xmp")) else {
            throw PhotoError(.sourceUnavailable, safeDiagnostic: "missing source")
        }
        guard Vectors.sha256([UInt8](data)) == hash else { throw PhotoError(.integrityFailure, safeDiagnostic: "source hash mismatch") }
        return data
    }

    func makeStagingFolder() throws(PhotoError) -> URL {
        try enter(.makeStaging)
        let folder = stagingURL.appending(path: UUID().uuidString.lowercased(), directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw PhotoError(.ioFailure, safeDiagnostic: "staging failed")
        }
        return folder
    }

    func removeStagingFolder(_ folder: URL) throws(PhotoError) {
        do {
            if FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) { try FileManager.default.removeItem(at: folder) }
        } catch {
            throw PhotoError(.ioFailure, safeDiagnostic: "remove failed")
        }
    }

    func sweep(referenced: Set<SHA256Digest>) throws(PhotoError) -> PresetLibrarySweep {
        var staging = 0
        for name in stagingNames() {
            try? FileManager.default.removeItem(at: stagingURL.appending(path: name))
            staging += 1
        }
        var sources = 0
        let keep = Set(referenced.map { $0.hex + ".xmp" })
        for name in sourceNames() where !keep.contains(name) {
            try? FileManager.default.removeItem(at: sourcesURL.appending(path: name))
            sources += 1
        }
        return PresetLibrarySweep(removedSources: sources, removedStagingFolders: staging)
    }
}

/// Records the preset-library events of a test.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PresetLibraryEvent] = []

    func record(_ event: PresetLibraryEvent) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }

    var events: [PresetLibraryEvent] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// A pause-free fault barrier hook that records which barriers were reached and can run a
/// closure at one of them (a stand-in for the probe's SIGKILL: the test inspects the disk there).
final class BarrierLog: FaultBarrierHook, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [FaultBarrier] = []
    private let action: (@Sendable (FaultBarrier) -> Void)?

    init(action: (@Sendable (FaultBarrier) -> Void)? = nil) {
        self.action = action
    }

    func reach(_ barrier: FaultBarrier) {
        lock.lock()
        stored.append(barrier)
        lock.unlock()
        action?(barrier)
    }

    var reached: [FaultBarrier] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// SplitMix64 (Steele, Lea, Flood 2014): the tests' deterministic generator. The same generator
/// as PhotoParsersTests' (a test target cannot use another test target's helpers).
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
