import Foundation
import PhotoDomain

// S17c: the analysis cache of automatic lateral-CA estimates (S17 brief section 6 "Determinism and
// storage"; brief section 13 write path, additive). An estimate is a pure function of the source,
// its pinned decoder, the OS RAW identity, the `caAuto` version and the estimator constants, so it is keyed
// by exactly those (ADR-131: v1 estimates keep their `1.1` keys and files, v2 estimates use `2.2`) (the As-Shot decode configuration hash covers the source, the decoder, the OS
// RAW identity and the orientation). It is **reconstructible, never authoritative**: the recipe's
// `caAuto.resolved` is what renders on another Mac; this store only spares the work and lets
// preview and export agree before the next commit stores the numbers.
//
// Two levels: an in-memory LRU (128 entries of a few hundred bytes) and, when the composition root
// supplies a directory in the app's Caches, one small JSON file per key (atomic writes, bounded
// count, verified on read: a file whose key fields differ from the request is ignored and removed).

/// The identity of one estimate.
public struct AutoCAEstimateKey: Sendable, Hashable {
    public let sourceHash: SHA256Digest
    /// The hash of the source's As-Shot decode configuration (provider, decoder version, OS RAW
    /// identity, orientation; never the white balance or noise-reduction overrides).
    public let configHash: SHA256Digest
    public let arm: AutoCAArm
    public let algorithmVersion: Int
    public let constantsVersion: Int

    public init(sourceHash: SHA256Digest, configHash: SHA256Digest, arm: AutoCAArm, algorithmVersion: Int = CAAutoValues.algorithmVersion,
                constantsVersion: Int? = nil) {
        self.sourceHash = sourceHash
        self.configHash = configHash
        self.arm = arm
        self.algorithmVersion = algorithmVersion
        self.constantsVersion = constantsVersion ?? Self.constantsVersion(forAlgorithm: algorithmVersion)
    }

    /// The estimator constants of each `caAuto` version: v1's frozen constants (1), v2's current ones.
    public static func constantsVersion(forAlgorithm version: Int) -> Int {
        version == CAAutoValues.legacyVersion ? AutoCAConstantsV1.version : AutoCAConstants.version
    }

    /// Whether the key names the constants this build computes for its algorithm version.
    var isCurrentForItsVersion: Bool {
        CAAutoValues.renderableVersions.contains(algorithmVersion) && constantsVersion == Self.constantsVersion(forAlgorithm: algorithmVersion)
    }

    /// `<source hex>-<config hex prefix>-<arm>-v<algorithm>.<constants>.json`: printable, unique per key.
    var fileName: String {
        "\(sourceHash.hex)-\(configHash.hex.prefix(16))-\(arm.rawValue)-v\(algorithmVersion).\(constantsVersion).json"
    }
}

/// The store (memory LRU plus optional Caches directory). Thread-safe.
public final class AutoCAEstimateStore: Sendable {
    public static let memoryCapacity = 128
    /// At most this many files; beyond it the oldest tenth is removed at the next launch's prune.
    public static let diskCapacity = 20_000

    private struct State {
        var entries: [AutoCAEstimateKey: (estimate: AutoCAEstimate, lastUse: UInt64)] = [:]
        /// The last estimate of each source per arm this session (for callers that know only the
        /// source hash: the background preview build). Memory only, bounded.
        var latestBySource: [String: AutoCAEstimate] = [:]
        var tick: UInt64 = 0
        var computed = 0
        var memoryHits = 0
        var diskHits = 0
        var lastMilliseconds = 0.0
    }

    private let state = Protected(State())
    private let directory: URL?

    /// - Parameter directory: a folder in the app's Caches (created if missing); nil keeps memory only.
    public init(directory: URL?) {
        self.directory = directory
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            Self.prune(directory)
        }
    }

    public func lookup(_ key: AutoCAEstimateKey) -> AutoCAEstimate? {
        if let found: AutoCAEstimate = state.withLock({ state in
            guard var entry = state.entries[key] else { return nil }
            state.tick += 1
            state.memoryHits += 1
            entry.lastUse = state.tick
            state.entries[key] = entry
            return entry.estimate
        }) { return found }
        guard let directory, let estimate = Self.read(key, in: directory) else { return nil }
        state.withLock { state in
            state.diskHits += 1
            Self.remember(estimate, key, &state)
        }
        return estimate
    }

    public func insert(_ estimate: AutoCAEstimate, for key: AutoCAEstimateKey) {
        state.withLock { state in
            state.computed += 1
            state.lastMilliseconds = estimate.milliseconds
            Self.remember(estimate, key, &state)
        }
        if let directory { Self.write(estimate, key, in: directory) }
    }

    /// Memory pressure: the disk copies stay (they are tiny and verified on read).
    public func removeMemory() {
        state.withLock { state in
            state.entries = [:]
            state.latestBySource = [:]
        }
    }

    /// The last estimate of `sourceHash` with this arm and `caAuto` version (with that version's
    /// constants) seen this session.
    public func latest(sourceHash: SHA256Digest, arm: AutoCAArm, version: Int = CAAutoValues.algorithmVersion) -> AutoCAEstimate? {
        state.withLock { $0.latestBySource[Self.latestKey(sourceHash, arm, version)] }
    }

    static func latestKey(_ sourceHash: SHA256Digest, _ arm: AutoCAArm, _ version: Int) -> String {
        "\(sourceHash.hex)|\(arm.rawValue)|\(version).\(AutoCAEstimateKey.constantsVersion(forAlgorithm: version))"
    }

    public var counts: (entries: Int, computed: Int, memoryHits: Int, diskHits: Int, lastMilliseconds: Double) {
        state.withLock { ($0.entries.count, $0.computed, $0.memoryHits, $0.diskHits, $0.lastMilliseconds) }
    }

    private static func remember(_ estimate: AutoCAEstimate, _ key: AutoCAEstimateKey, _ state: inout State) {
        state.tick += 1
        state.entries[key] = (estimate, state.tick)
        if key.isCurrentForItsVersion {
            if state.latestBySource.count >= 1024 { state.latestBySource.removeAll() }
            state.latestBySource[latestKey(key.sourceHash, key.arm, key.algorithmVersion)] = estimate
        }
        while state.entries.count > memoryCapacity, let oldest = state.entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            state.entries[oldest.key] = nil
        }
    }

    // MARK: Files

    /// The file's content: every key field (checked on read) and the estimate.
    struct Record: Codable, Equatable {
        var sourceHash: String
        var configHash: String
        var arm: String
        var algorithmVersion: Int
        var constantsVersion: Int
        var status: String
        var c1R: Double
        var c3R: Double
        var c1B: Double
        var c3B: Double
        /// v2 (ADR-131): the translations; absent from v1 records (and from v1 files written before v2).
        var txR: Double?
        var tyR: Double?
        var txB: Double?
        var tyB: Double?
        var confidentTiles: [Int]
        var residualRMS: [Double]
        var milliseconds: Double
    }

    static func record(_ estimate: AutoCAEstimate, _ key: AutoCAEstimateKey) -> Record {
        let r = estimate.resolution
        let v2 = key.algorithmVersion >= 2
        return Record(sourceHash: key.sourceHash.hex, configHash: key.configHash.hex, arm: key.arm.rawValue, algorithmVersion: key.algorithmVersion,
                      constantsVersion: key.constantsVersion, status: r.status.rawValue, c1R: r.c1R, c3R: r.c3R, c1B: r.c1B, c3B: r.c3B,
                      txR: v2 ? r.txR : nil, tyR: v2 ? r.tyR : nil, txB: v2 ? r.txB : nil, tyB: v2 ? r.tyB : nil,
                      confidentTiles: estimate.confidentTiles, residualRMS: estimate.residualRMS, milliseconds: estimate.milliseconds)
    }

    static func estimate(_ record: Record, _ key: AutoCAEstimateKey) -> AutoCAEstimate? {
        guard record.sourceHash == key.sourceHash.hex, record.configHash == key.configHash.hex, record.arm == key.arm.rawValue,
              record.algorithmVersion == key.algorithmVersion, record.constantsVersion == key.constantsVersion,
              let status = CAAutoStatus(rawValue: record.status), record.confidentTiles.count == 2, record.residualRMS.count == 2,
              record.confidentTiles.allSatisfy({ (0...100_000).contains($0) }), record.residualRMS.allSatisfy(\.isFinite),
              record.milliseconds.isFinite
        else { return nil }
        let resolution: CAAutoResolution
        let version = key.algorithmVersion
        guard CAAutoValues.renderableVersions.contains(version) else { return nil }
        // A v2 record holds all four translations; a v1 record none.
        let translations = [record.txR, record.tyR, record.txB, record.tyB]
        guard version >= 2 ? translations.allSatisfy({ $0 != nil }) : translations.allSatisfy({ $0 == nil }) else { return nil }
        if status == .estimated {
            guard let checked = try? CAAutoResolution(
                status: status, c1R: record.c1R, c3R: record.c3R, c1B: record.c1B, c3B: record.c3B, txR: record.txR ?? 0, tyR: record.tyR ?? 0,
                txB: record.txB ?? 0, tyB: record.tyB ?? 0, version: version
            ) else { return nil }
            resolution = checked
        } else {
            resolution = .notApplied(status, version: version)
        }
        return AutoCAEstimate(resolution: resolution, arm: key.arm, confidentTiles: record.confidentTiles, residualRMS: record.residualRMS,
                              milliseconds: record.milliseconds)
    }

    /// A bounded read (≤ 4 KiB); a damaged or foreign file is removed.
    static func read(_ key: AutoCAEstimateKey, in directory: URL) -> AutoCAEstimate? {
        let url = directory.appending(path: key.fileName, directoryHint: .notDirectory)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
              let size = attributes[.size] as? Int, size > 0, size <= 4096,
              let data = try? Data(contentsOf: url)
        else { return nil }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), let estimate = estimate(record, key) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return estimate
    }

    static func write(_ estimate: AutoCAEstimate, _ key: AutoCAEstimateKey, in directory: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(record(estimate, key)), data.count <= 4096 else { return }
        try? data.write(to: directory.appending(path: key.fileName, directoryHint: .notDirectory), options: [.atomic])
    }

    /// Keeps the folder under ``diskCapacity`` files (the oldest tenth goes when it is over).
    static func prune(_ directory: URL) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path(percentEncoded: false)), names.count > diskCapacity else {
            return
        }
        let dated: [(url: URL, date: Date)] = names.filter { $0.hasSuffix(".json") }.compactMap { name in
            let url = directory.appending(path: name, directoryHint: .notDirectory)
            let date = (try? fileManager.attributesOfItem(atPath: url.path(percentEncoded: false))[.modificationDate] as? Date) ?? .distantPast
            return (url, date)
        }
        for entry in dated.sorted(by: { $0.date < $1.date }).prefix(max(1, dated.count / 10)) {
            try? fileManager.removeItem(at: entry.url)
        }
    }
}
