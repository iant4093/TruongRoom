import Foundation

/// The frame and interaction ledger of automated real-use runs (S04 brief section 6;
/// document 35 "frame identity and timings"). It exists **only** under the UI-test guard
/// (`-TRPreferencesSuite app.truongroom.TruongRoom.uitest-<run>`): a normal launch never
/// writes it. Lines are JSON objects appended to
/// `~/Library/Containers/app.truongroom.TruongRoom/Data/Library/Application Support/
/// TruongRoom/uitest-<run>/frames.jsonl`, read by the independent hook and probe.
///
/// Contents: presented and rejected frames with identities, the state at present time and
/// timestamps (seconds since boot: `NSEvent.timestamp`, GPU completion, drawable presented
/// time); slider values and modifiers; accepted intents; diagnostic transitions; source
/// states; prefetches; settled-frame samples; engine statistics; main-actor stalls. No file
/// names or paths: photos are identified by opaque variant and asset IDs.
///
/// `@unchecked Sendable`: the file handle is only used on the ledger's serial queue.
final class FrameLedger: @unchecked Sendable {
    let folder: URL
    private let queue = DispatchQueue(label: "app.truongroom.develop.ledger", qos: .utility)
    private let handle: FileHandle

    /// The ledger for this launch, or nil when not running under the UI-test guard.
    static func forUITestRun(suite: String?) -> FrameLedger? {
        let prefix = "app.truongroom.TruongRoom.uitest-"
        guard let suite, suite.hasPrefix(prefix), suite.count > prefix.count else { return nil }
        let run = String(suite.dropFirst(prefix.count))
        guard run.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let folder = support.appending(path: "TruongRoom/uitest-\(run)", directoryHint: .isDirectory)
        return try? FrameLedger(folder: folder)
    }

    init(folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "frames.jsonl", directoryHint: .notDirectory)
        if !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) {
            FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil)
        }
        handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
    }

    /// Appends one record (`kind` plus fields); `t` is seconds since boot, `wall` Unix time.
    func record(_ kind: String, _ fields: [String: any Sendable]) {
        let now = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        let wall = Date().timeIntervalSince1970
        queue.async { [handle] in
            var line: [String: Any] = fields.mapValues { value -> Any in
                if let wrapped = value as? JSONValue { return wrapped.object }
                return value
            }
            line["kind"] = kind
            line["t"] = now
            line["wall"] = wall
            guard JSONSerialization.isValidJSONObject(line),
                  var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
            else { return }
            data.append(0x0a)
            try? handle.write(contentsOf: data)
        }
    }

    /// Writes a small binary file next to the ledger once (the display ICC profile, so an
    /// independent oracle can reproduce the display transform).
    func writeAttachment(named name: String, data: Data) {
        let url = folder.appending(path: name, directoryHint: .notDirectory)
        queue.async {
            if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// Waits until every queued record is written (quit).
    func flush() {
        queue.sync { try? handle.synchronize() }
    }
}
