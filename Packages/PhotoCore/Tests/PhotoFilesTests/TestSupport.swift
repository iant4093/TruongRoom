import Darwin
import Foundation
import PhotoDomain

/// The repository root, found from this file's location
/// (`<root>/Packages/PhotoCore/Tests/PhotoFilesTests/TestSupport.swift`).
let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

/// A unique disposable folder under `TestWork/S02/package-tests/` (document 14: tests never
/// write outside TestWork, never touch ~/Pictures).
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

    /// Restores owner permissions (tests use chmod 000) and removes the folder. A symbolic link is never followed (batch
    /// B1-D: S21c's hostile-files test links to a committed fixture, and chmod through the link made that fixture executable).
    func remove() {
        if let enumerator = FileManager.default.enumerator(atPath: root.path(percentEncoded: false)) {
            chmod(root.path(percentEncoded: false), 0o755)
            while let relative = enumerator.nextObject() as? String {
                fchmodat(AT_FDCWD, root.appending(path: relative).path(percentEncoded: false), 0o755, AT_SYMLINK_NOFOLLOW)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }
}

/// The ``PhotoError`` thrown by `body`, or nil when it succeeds or throws something else.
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

/// A real second process (python3 from the OS) for lock and hashing cross-checks.
final class ExternalProcess {
    let process = Process()
    private let output = Pipe()
    private var buffer = Data()

    static func python(_ arguments: [String]) throws -> ExternalProcess {
        let external = ExternalProcess()
        external.process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        external.process.arguments = arguments
        external.process.standardOutput = external.output
        external.process.standardError = FileHandle.nullDevice
        try external.process.run()
        let fd = external.output.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        return external
    }

    static func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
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

    var pid: Int32 { process.processIdentifier }

    /// The next output line, or nil after `timeout` seconds.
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
            if count > 0 {
                buffer.append(contentsOf: chunk[0..<count])
            } else {
                usleep(20_000)
            }
        }
        return nil
    }

    /// SIGKILL (only this test's own recorded child) and reap it.
    func killHard() {
        if process.isRunning { kill(pid, SIGKILL) }
        process.waitUntilExit()
    }

    deinit {
        if process.isRunning {
            kill(pid, SIGKILL)
            process.waitUntilExit()
        }
    }
}

let flockTool = repositoryRoot.appending(path: "Tests/IndependentVerifier/flock_tool.py").path(percentEncoded: false)
