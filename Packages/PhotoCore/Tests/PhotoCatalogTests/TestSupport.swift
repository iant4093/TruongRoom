import Foundation
import GRDB
import os
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// `<root>/Packages/PhotoCore/Tests/PhotoCatalogTests/TestSupport.swift` → `<root>`.
let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
let fixturesFolder = repositoryRoot.appending(path: "Tests/Fixtures/catalog", directoryHint: .isDirectory)
let flockTool = repositoryRoot.appending(path: "Tests/IndependentVerifier/flock_tool.py").path(percentEncoded: false)

/// A unique disposable folder under `TestWork/S02/package-tests/`.
struct TestWorkspace {
    let root: URL

    init(_ name: String) throws {
        root = repositoryRoot
            .appending(path: "TestWork/S02/package-tests/\(name)-\(UUID().uuidString.prefix(8).lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func url(_ relative: String, directory: Bool = false) -> URL {
        root.appending(path: relative, directoryHint: directory ? .isDirectory : .notDirectory)
    }

    func remove() {
        if let enumerator = FileManager.default.enumerator(atPath: root.path(percentEncoded: false)) {
            chmod(root.path(percentEncoded: false), 0o755)
            while let relative = enumerator.nextObject() as? String {
                // Never through a symbolic link (it may point at a committed fixture; batch B1-D, as PhotoFilesTests).
                fchmodat(AT_FDCWD, root.appending(path: relative).path(percentEncoded: false), 0o755, AT_SYMLINK_NOFOLLOW)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    /// A package folder with the document 26 subfolders (PhotoFiles creates real ones; the
    /// catalog tests only need the folder) and a held test lease.
    func makePackage(_ name: String = "Test Catalog") throws -> (CatalogPackagePaths, TestLease) {
        let package = url("\(name).trcat", directory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        for sub in ["artifacts", "staging", "recovery"] {
            try FileManager.default.createDirectory(at: package.appending(path: sub), withIntermediateDirectories: false)
        }
        let paths = try CatalogPackagePaths(packageURL: package)
        return (paths, try TestLease(paths: paths))
    }
}

/// Test-only lease: the same flock protocol as PhotoFiles' FlockWriterLease, implemented
/// independently here because PhotoCatalogTests may not import PhotoFiles (document 25).
final class TestLease: CatalogWriterLease {
    let packageURL: URL
    private let descriptor: OSAllocatedUnfairLock<Int32>

    init(paths: CatalogPackagePaths) throws {
        packageURL = paths.packageURL
        let fd = open(paths.lockURL.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            throw PhotoError(.resourceUnavailable, detail: .catalogInUse, safeDiagnostic: "test lease busy")
        }
        descriptor = OSAllocatedUnfairLock(initialState: fd)
    }

    deinit { release() }

    var isHeld: Bool { descriptor.withLock { $0 >= 0 } }

    func release() {
        descriptor.withLock { fd in
            guard fd >= 0 else { return }
            flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
    }
}

/// The ``PhotoError`` thrown by `body`, or nil.
func caughtPhotoError(_ body: () throws -> Void) -> PhotoError? {
    do {
        try body()
        return nil
    } catch let error as PhotoError {
        return error
    } catch {
        return nil
    }
}

/// The ``PhotoError`` thrown by an async `body`, or nil.
func caughtPhotoErrorAsync(_ body: () async throws -> Void) async -> PhotoError? {
    do {
        try await body()
        return nil
    } catch let error as PhotoError {
        return error
    } catch {
        return nil
    }
}

/// SHA-256 by the system `shasum` (an independent implementation).
func sha256(of url: URL) throws -> String {
    let result = try runProcess("/usr/bin/shasum", ["-a", "256", url.path(percentEncoded: false)])
    return String(result.output.prefix(64))
}

/// SHA-256 of the database and its -wal (absent → "absent").
func databaseHashes(_ paths: CatalogPackagePaths) throws -> [String: String] {
    var result: [String: String] = [:]
    for suffix in ["", "-wal"] {
        let url = URL(fileURLWithPath: paths.databaseURL.path(percentEncoded: false) + suffix)
        result["catalog.sqlite" + suffix] = FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            ? try sha256(of: url) : "absent"
    }
    return result
}

/// Executes a SQL fixture file into a new database at `paths.databaseURL` (outside the app
/// code path: a plain GRDB queue with no catalog configuration).
func loadFixture(_ name: String, into paths: CatalogPackagePaths) throws {
    let sql = try String(contentsOf: fixturesFolder.appending(path: name), encoding: .utf8)
    let queue = try DatabaseQueue(path: paths.databaseURL.path(percentEncoded: false))
    try queue.writeWithoutTransaction { db in try db.execute(sql: sql) }
    try queue.close()
}

/// Runs a process to completion and returns status and combined output.
func runProcess(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

let independentReader = repositoryRoot.appending(path: "Tests/IndependentVerifier/read_catalog_sql.py").path(percentEncoded: false)

/// Result of the independent Python reader: rows (BLOBs as lowercase hex) or an error name.
struct IndependentRows {
    let rows: [[String]]
    let error: String?
}

/// Runs one read-only statement through `Tests/IndependentVerifier/read_catalog_sql.py`
/// (python3 stdlib sqlite3, `mode=ro`), independent of GRDB and the app code.
func independentQuery(_ database: URL, _ statement: String) throws -> IndependentRows {
    let result = try runProcess("/usr/bin/python3", [independentReader, database.path(percentEncoded: false), statement])
    guard result.status == 0,
          let object = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
    else { throw PhotoError(.ioFailure, safeDiagnostic: "independent reader failed: \(result.status)") }
    let rows = (object["rows"] as? [[Any]] ?? []).map { row in row.map { "\($0)" } }
    return IndependentRows(rows: rows, error: object["error"] as? String)
}

/// A long-running python child whose output lines can be awaited.
final class ChildProcess {
    let process = Process()
    private let output = Pipe()
    private var buffer = Data()

    init(_ arguments: [String]) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let fd = output.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }

    func readLine(timeout: TimeInterval = 10) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        let fd = output.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            if let newline = buffer.firstIndex(of: 0x0a) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                return String(decoding: line, as: UTF8.self)
            }
            let count = read(fd, &chunk, chunk.count)
            if count > 0 { buffer.append(contentsOf: chunk[0..<count]) } else { usleep(20_000) }
        }
        return nil
    }

    /// Polls instead of `waitUntilExit()`: that waits for a termination notification on the
    /// run loop, which never arrived once in S04 phase 2 (the child was already gone and the
    /// test process hung for 29 minutes in this call). Bounded at 10 s.
    func killHard() {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline { usleep(10_000) }
    }

    deinit { killHard() }
}

/// Creates a catalog through the production factory and returns the store.
func createCatalog(
    in paths: CatalogPackagePaths, lease: TestLease, id: CatalogID = CatalogID(),
    factory: GRDBCatalogStoreFactory = GRDBCatalogStoreFactory()
) async throws -> GRDBCatalogStore {
    let store = try await factory.createCatalog(in: paths, catalogID: id, lease: lease)
    return try #require(store as? GRDBCatalogStore)
}


/// What the schema tests expect of a catalog at the newest registered schema (S19c). Registered
/// versions need not be contiguous (S19 assigns migration numbers at dispatch), so the applied
/// identifiers and the golden file follow the production migration list instead of a number
/// repeated in every suite.
enum CurrentSchema {
    static var version: UInt32 { CatalogSchema.production.newest.version.rawValue }
    /// `grdb_migrations` identifiers in `ORDER BY identifier` order (text order).
    static var identifiers: [String] { CatalogSchema.production.knownIdentifiers.sorted() }
    /// `(schema_version, min_reader, min_writer)`.
    static var versionRecord: [Int64] { [Int64(version), 1, Int64(version)] }
    static var goldenName: String { "schema-v\(version).sql" }
    static var verifierArguments: [String] { ["--schema-version", String(version)] }
}
