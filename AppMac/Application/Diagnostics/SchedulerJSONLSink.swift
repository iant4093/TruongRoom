import Foundation
import PhotoApplication

/// `scheduler.jsonl` (S07 brief 4.3): one line per scheduler decision, next to the frame ledger,
/// **only** under the UI-test guard (like `frames.jsonl`). The verifier replays the docs/26:66
/// fairness rule from it (`Tests/IndependentVerifier/s07_scheduler_replay.py`).
///
/// `@unchecked Sendable`: the encoder is immutable after init (options only); the handle writes on the serial queue.
final class SchedulerJSONLSink: SchedulerEventSink, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.truongroom.scheduler.log", qos: .utility)
    private let handle: FileHandle
    private let encoder: JSONEncoder

    init(folder: URL, name: String = "scheduler.jsonl") throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name, directoryHint: .notDirectory)
        if !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) {
            FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil)
        }
        handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
    }

    func record(_ event: SchedulerLogEvent) {
        var stamped = event
        stamped.wall = Date().timeIntervalSince1970
        // Encoding is reentrant (the encoder holds only options); the write is serialized.
        guard var data = try? encoder.encode(stamped) else { return }
        data.append(0x0a)
        let line = data
        queue.async { [handle] in try? handle.write(contentsOf: line) }
    }

    func flush() {
        queue.sync { try? handle.synchronize() }
    }
}
