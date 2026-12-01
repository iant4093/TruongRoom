import Foundation
import PhotoContracts
import PhotoDomain

/// Display-referred rendered previews on disk (D4-5, D4-14; documents 04/20/26/34):
/// `<root>/<catalogID>/<aa>/<keyhex>.heic`, where `<root>` is the app's
/// `Caches/previews-v1` (or `previews-uitest-<run>` under the UI-test guard). 5 GiB LRU:
/// a read touches the file's modification time; above quota the oldest unleased files are
/// deleted down to 90 %. Writes are atomic (temporary file, then rename) on one utility
/// worker with at most one pending write; a write that finds the worker busy is dropped
/// (the file is reconstructible). A bounded scan rebuilds the size index at first use.
///
/// S07 (brief section 3): background preview building uses ``writeBatchAwaiting(_:retaining:protectCreatedSince:isCurrent:)``,
/// which **waits** for the single writer instead of dropping (still one pending write), and never
/// evicts a leased preview or one created at or after its job's creation time: when the next write
/// would need that, nothing is written or evicted and it reports `cacheFull` (ADR-044 item 1).
public final class RenderedPreviewDiskCache: RenderedPreviewCache, Sendable {
    public static let defaultQuotaBytes: Int64 = 5 * 1024 * 1024 * 1024
    /// The launch scan stops after this many files (the index then only counts them).
    public static let scanFileLimit = 200_000

    public let root: URL
    public let quotaBytes: Int64
    private let digester: any ContentDigester
    private let writer = DispatchQueue(label: "app.truongroom.previews.writer", qos: .utility)

    private struct Index {
        var scanned = false
        var files: [String: (bytes: Int64, touched: Date, created: Date)] = [:]
        var bytes: Int64 = 0
        var pendingWrites = 0
        /// Awaiting writers (S07 bulk builder), resumed in order when the writer frees.
        var waiters: [CheckedContinuation<Void, Never>] = []
        var awaitedWrites = 0
        var dropped = 0
        var leased: Set<String> = []
        /// Interrupted-write temporaries removed by the launch scan (evidence).
        var sweptPartials = 0
    }

    private let index = Protected(Index())

    public init(root: URL, quotaBytes: Int64 = RenderedPreviewDiskCache.defaultQuotaBytes, digester: any ContentDigester) {
        self.root = root
        self.quotaBytes = quotaBytes
        self.digester = digester
    }

    /// `<root>/<catalog or "no-catalog">/<aa>/<64 hex>.heic`.
    func fileURL(for key: RenderedPreviewKey) -> URL {
        let hex = digester.sha256(of: Data(key.canonicalText.utf8)).hex
        let catalog = key.catalogID?.description ?? "no-catalog"
        return root.appending(path: catalog, directoryHint: .isDirectory)
            .appending(path: String(hex.prefix(2)), directoryHint: .isDirectory)
            .appending(path: "\(hex).heic", directoryHint: .notDirectory)
    }

    public func contains(_ key: RenderedPreviewKey) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(for: key).path(percentEncoded: false))
    }

    public func read(_ key: RenderedPreviewKey) -> Data? {
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), !data.isEmpty else { return nil }
        let now = Date()
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path(percentEncoded: false))
        index.withLock { index in
            let path = url.path(percentEncoded: false)
            if let entry = index.files[path] { index.files[path] = (entry.bytes, now, entry.created) }
        }
        return data
    }

    public func discard(_ key: RenderedPreviewKey) {
        let url = fileURL(for: key)
        let path = url.path(percentEncoded: false)
        try? FileManager.default.removeItem(at: url)
        index.withLock { index in
            if let entry = index.files.removeValue(forKey: path) { index.bytes -= entry.bytes }
        }
    }

    /// Keys the active photo uses are never evicted while leased.
    public func lease(_ keys: [RenderedPreviewKey]) {
        let paths = Set(keys.map { fileURL(for: $0).path(percentEncoded: false) })
        index.withLock { $0.leased = paths }
    }

    @discardableResult
    public func write(_ data: Data, for key: RenderedPreviewKey) -> Bool {
        let accepted = index.withLock { index -> Bool in
            guard index.pendingWrites == 0 else {
                index.dropped += 1
                return false
            }
            index.pendingWrites += 1
            return true
        }
        guard accepted else { return false }
        let url = fileURL(for: key)
        writer.async { [self] in
            defer { releaseWriter() }
            scanIfNeeded()
            store(data, at: url)
        }
        return true
    }

    /// One write job for several entries (a preview and its thumbnails): encodes and writes
    /// them on the writer queue, off the lane and the main actor. `retaining` keeps the
    /// source surface alive until encoding ends. Returns false (dropped) when busy.
    @discardableResult
    func writeBatch(_ items: [(key: RenderedPreviewKey, encode: @Sendable () -> Data?)], retaining: (any Sendable)?) -> Bool {
        let accepted = index.withLock { index -> Bool in
            guard index.pendingWrites == 0 else {
                index.dropped += 1
                return false
            }
            index.pendingWrites += 1
            return true
        }
        guard accepted else { return false }
        let targets = items.map { (url: fileURL(for: $0.key), encode: $0.encode) }
        writer.async { [self] in
            defer { releaseWriter() }
            withExtendedLifetime(retaining) {
                scanIfNeeded()
                for target in targets where !FileManager.default.fileExists(atPath: target.url.path(percentEncoded: false)) {
                    if let data = target.encode() { store(data, at: target.url) }
                }
            }
        }
        return true
    }

    /// S07: one write job for a background preview item that **waits** for the single writer
    /// (never dropped; still at most one pending write). Before each file it checks `isCurrent`
    /// (false → nothing more is written: `discarded`). If storing a file would push the cache over
    /// its quota and the only previews that could be evicted are leased or were created at or after
    /// `protectCreatedSince` (this job's own), it writes and evicts nothing and reports `cacheFull`.
    func writeBatchAwaiting(
        _ items: [(key: RenderedPreviewKey, encode: @Sendable () -> Data?)], retaining: (any Sendable)?, protectCreatedSince: Date,
        isCurrent: @escaping @Sendable () -> Bool
    ) async -> PreviewWriteOutcome {
        await acquireWriter()
        let targets = items.map { (url: fileURL(for: $0.key), encode: $0.encode) }
        return await withCheckedContinuation { (continuation: CheckedContinuation<PreviewWriteOutcome, Never>) in
            writer.async { [self] in
                defer { releaseWriter() }
                let outcome: PreviewWriteOutcome = withExtendedLifetime(retaining) {
                    scanIfNeeded()
                    var written: [Int] = []
                    for target in targets {
                        if FileManager.default.fileExists(atPath: target.url.path(percentEncoded: false)) {
                            written.append(0)
                            continue
                        }
                        guard isCurrent() else { return .discarded }
                        guard let data = target.encode() else {
                            written.append(0)
                            continue
                        }
                        guard isCurrent() else { return .discarded }
                        if let full = makeRoom(for: Int64(data.count), protecting: protectCreatedSince) { return full }
                        // Bytes are reported only for a file that is really there (pre-build review).
                        guard store(data, at: target.url, evict: false) else { return .writeFailed }
                        written.append(data.count)
                    }
                    return .written(written)
                }
                continuation.resume(returning: outcome)
            }
        }
    }

    /// Evicts unleased previews created before `protecting` (oldest touched first) until `incoming`
    /// fits under the quota; returns `cacheFull` (evicting nothing) when that is impossible.
    /// Writer queue only.
    private func makeRoom(for incoming: Int64, protecting: Date) -> PreviewWriteOutcome? {
        let plan: (victims: [String], full: PreviewWriteOutcome?) = index.withLock { index in
            guard index.bytes + incoming > quotaBytes else { return ([], nil) }
            // Down to 90 % when possible, as the LRU does; at least down to the quota.
            let target = min(quotaBytes / 10 * 9, quotaBytes - incoming)
            var bytes = index.bytes
            var chosen: [String] = []
            for (path, entry) in index.files.sorted(by: { $0.value.touched < $1.value.touched })
            where !index.leased.contains(path) && entry.created < protecting {
                if bytes <= target { break }
                chosen.append(path)
                bytes -= entry.bytes
            }
            if bytes + incoming > quotaBytes {
                return ([], .cacheFull(cacheBytes: index.bytes, quotaBytes: quotaBytes, neededBytes: incoming))
            }
            return (chosen, nil)
        }
        if let full = plan.full { return full }
        for path in plan.victims {
            try? FileManager.default.removeItem(atPath: path)
            index.withLock { index in
                if let entry = index.files.removeValue(forKey: path) { index.bytes -= entry.bytes }
            }
        }
        return nil
    }

    /// Takes the single writer slot, waiting (never dropping) while it is busy.
    private func acquireWriter() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let acquired = index.withLock { index -> Bool in
                index.awaitedWrites += 1
                if index.pendingWrites == 0 {
                    index.pendingWrites = 1
                    return true
                }
                index.waiters.append(continuation)
                return false
            }
            if acquired { continuation.resume() }
        }
    }

    /// Frees the writer slot, handing it to the next awaiting writer if any.
    private func releaseWriter() {
        let next: CheckedContinuation<Void, Never>? = index.withLock { index in
            if !index.waiters.isEmpty { return index.waiters.removeFirst() }
            index.pendingWrites -= 1
            return nil
        }
        next?.resume()
    }

    public func currentBytes() -> Int64 {
        writer.sync { scanIfNeeded() }
        return index.withLock { $0.bytes }
    }

    var droppedWrites: Int { index.withLock { $0.dropped } }
    /// Writes queued or running on the writer (0 or 1), for the metrics (lane W).
    var pendingWriteCount: Int { index.withLock { $0.pendingWrites } }
    /// Writes that waited for the writer instead of being dropped (S07 bulk builder).
    var awaitedWriteCount: Int { index.withLock { $0.awaitedWrites } }
    /// Bytes the index knows now, without the launch scan (metrics; never blocks).
    public func knownBytes() -> Int64 { index.withLock { $0.bytes } }
    var sweptPartials: Int { index.withLock { $0.sweptPartials } }

    /// Waits for the pending write (tests and evidence only).
    func drain() {
        writer.sync {}
    }

    // MARK: Writer queue only

    @discardableResult
    private func store(_ data: Data, at url: URL, evict: Bool = true) -> Bool {
        let manager = FileManager.default
        let folder = url.deletingLastPathComponent()
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let temporary = folder.appending(path: ".\(UUID().uuidString).partial", directoryHint: .notDirectory)
            try data.write(to: temporary, options: [.withoutOverwriting])
            if rename(temporary.path(percentEncoded: false), url.path(percentEncoded: false)) != 0 {
                try? manager.removeItem(at: temporary)
                return false
            }
        } catch {
            return false
        }
        let path = url.path(percentEncoded: false)
        let now = Date()
        index.withLock { index in
            if let old = index.files[path] { index.bytes -= old.bytes }
            index.files[path] = (Int64(data.count), now, now)
            index.bytes += Int64(data.count)
        }
        if evict { evictIfNeeded() }
        return true
    }

    private func scanIfNeeded() {
        guard !index.withLock({ $0.scanned }) else { return }
        var files: [String: (bytes: Int64, touched: Date, created: Date)] = [:]
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .creationDateKey, .isRegularFileKey]
        var swept = 0
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: []) {
            for case let url as URL in enumerator {
                guard files.count < Self.scanFileLimit else { break }
                // Our own temporary files (".<UUID>.partial") left by an interrupted write of an
                // earlier process: this scan runs on the single writer queue, so none is in use.
                let name = url.lastPathComponent
                if name.hasPrefix("."), name.hasSuffix(".partial"), UUID(uuidString: String(name.dropFirst().dropLast(".partial".count))) != nil {
                    if (try? FileManager.default.removeItem(at: url)) != nil { swept += 1 }
                    continue
                }
                guard url.pathExtension == "heic", let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true
                else { continue }
                let bytes = Int64(values.fileSize ?? 0)
                files[url.path(percentEncoded: false)] = (bytes, values.contentModificationDate ?? .distantPast,
                                                          values.creationDate ?? .distantPast)
            }
        }
        index.withLock { index in
            index.files.merge(files) { current, _ in current }
            index.bytes = index.files.values.reduce(0) { $0 + $1.bytes }
            index.scanned = true
            index.sweptPartials += swept
        }
        evictIfNeeded()
    }

    private func evictIfNeeded() {
        let victims: [String] = index.withLock { index in
            guard index.bytes > quotaBytes else { return [] }
            let target = quotaBytes / 10 * 9
            var bytes = index.bytes
            var chosen: [String] = []
            for (path, entry) in index.files.sorted(by: { $0.value.touched < $1.value.touched }) where !index.leased.contains(path) {
                if bytes <= target { break }
                chosen.append(path)
                bytes -= entry.bytes
            }
            return chosen
        }
        for path in victims {
            try? FileManager.default.removeItem(atPath: path)
            index.withLock { index in
                if let entry = index.files.removeValue(forKey: path) { index.bytes -= entry.bytes }
            }
        }
    }
}
