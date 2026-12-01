import Foundation
import PhotoDomain

/// The in-memory LRU of immutable materialized fit surfaces (ADR-021; S04 brief 3.1):
/// oriented provider output, RGBA16Float linear Rec.2020, 2560 px long edge, in memory
/// only (D4-5). Bounded by bytes (256 MiB); the active photo and at most two neighbors
/// hold leases and are never evicted (S08: only each leased photo's most recently used surface;
/// its other decode configurations are ordinary entries). A memory warning evicts every
/// unleased entry.
///
/// An entry is found by `(source hash, orientation, decode configuration hash)`: the
/// configuration hash covers the decoder version, OS RAW identity, adapter policy and
/// every provider control (S04 review: a surface decoded under another decoder or
/// configuration is never served). Scale, working space and cache format are fixed in one
/// process and recorded in the descriptor.
///
/// ADR-140 (plan §5.2, A-H4): a **scene-tap surface** X₀ is an entry of the same LRU and byte limit under its own key
/// (the scene-tap configuration's hash, ``DecodeConfig/sceneTap``), inserted with ``insertSceneTap(_:inspection:for:pairedWith:)``
/// and recorded with the render key it pairs with. It is never a photo's "most recently used surface"; it is protected
/// while its render surface is, and it is evicted **with** its render surface (never left without it, never the render
/// surface left without it by the LRU). A scene surface whose render surface is not cached is an ordinary LRU entry.
final class MaterializedPreviewCache: Sendable {
    static let defaultLimitBytes = 256 * 1024 * 1024
    static let cacheFormatVersion = 1

    struct Key: Hashable, Sendable {
        let sourceHash: SHA256Digest
        let orientation: Int
        /// The inspection's decode configuration hash (nil only for inspection lookups).
        var configHash: SHA256Digest?

        init(sourceHash: SHA256Digest, orientation: Int, configHash: SHA256Digest? = nil) {
            self.sourceHash = sourceHash
            self.orientation = orientation
            self.configHash = configHash
        }
    }

    private struct Entry {
        let lease: SurfaceLease
        let inspection: SourceInspection
        var lastUse: UInt64
        /// ADR-140: the render surface's key when this entry is a scene-tap surface; nil for a render surface.
        let pairedRenderKey: Key?
    }

    private struct State {
        var entries: [Key: Entry] = [:]
        var pinned: Set<SHA256Digest> = []
        var tick: UInt64 = 0
        var bytes = 0
        var evictions = 0
    }

    let limitBytes: Int
    private let state = Protected(State())

    init(limitBytes: Int = MaterializedPreviewCache.defaultLimitBytes) {
        self.limitBytes = limitBytes
    }

    func lookup(_ key: Key) -> (lease: SurfaceLease, inspection: SourceInspection)? {
        state.withLock { state in
            guard var entry = state.entries[key] else { return nil }
            state.tick += 1
            entry.lastUse = state.tick
            state.entries[key] = entry
            return (entry.lease, entry.inspection)
        }
    }

    func contains(_ key: Key) -> Bool {
        state.withLock { $0.entries[key] != nil }
    }

    /// Inserts (or replaces) an entry, then evicts least recently used unleased entries
    /// until the cache fits its limit. Leased entries are never evicted, even if they alone
    /// exceed it (at most three R7 entries, about 105 MB).
    func insert(_ lease: SurfaceLease, inspection: SourceInspection, for key: Key) {
        insert(lease, inspection: inspection, for: key, pairedWith: nil)
    }

    /// ADR-140: inserts (or replaces) the scene-tap surface `key` paired with the render surface `renderKey`, then evicts
    /// as ``insert(_:inspection:for:)`` does. The pair is evicted together.
    func insertSceneTap(_ lease: SurfaceLease, inspection: SourceInspection, for key: Key, pairedWith renderKey: Key) {
        precondition(key != renderKey, "a scene-tap surface has its own key")
        insert(lease, inspection: inspection, for: key, pairedWith: renderKey)
    }

    private func insert(_ lease: SurfaceLease, inspection: SourceInspection, for key: Key, pairedWith renderKey: Key?) {
        state.withLock { state in
            if let old = state.entries[key] { state.bytes -= old.lease.byteCount }
            state.tick += 1
            state.entries[key] = Entry(lease: lease, inspection: inspection, lastUse: state.tick, pairedRenderKey: renderKey)
            state.bytes += lease.byteCount
            Self.evict(&state, toFit: limitBytes)
        }
    }

    /// ADR-140: the scene-tap surfaces cached for the render surface `renderKey` (normally at most one: one scene-tap
    /// configuration per render configuration).
    func sceneTapKeys(pairedWith renderKey: Key) -> [Key] {
        state.withLock { state in state.entries.filter { $0.value.pairedRenderKey == renderKey }.map(\.key) }
    }

    /// ADR-140: bytes and entries of the scene-tap surfaces (report and lifecycle tests).
    var sceneTapStatistics: (bytes: Int, entries: Int) {
        state.withLock { state in
            let scene = state.entries.values.filter { $0.pairedRenderKey != nil }
            return (scene.reduce(0) { $0 + $1.lease.byteCount }, scene.count)
        }
    }

    /// Replaces the leased set (active photo plus prefetched neighbors).
    func pin(_ sourceHashes: Set<SHA256Digest>) {
        state.withLock { state in
            state.pinned = sourceHashes
            Self.evict(&state, toFit: limitBytes)
        }
    }

    /// Memory warning: every unleased entry goes (document 26).
    func evictUnleased() {
        state.withLock { Self.evict(&$0, toFit: 0) }
    }

    func removeAll() {
        state.withLock { state in
            state.entries = [:]
            state.bytes = 0
            state.pinned = []
        }
    }

    var statistics: (bytes: Int, entries: Int, pinned: Int, evictions: Int) {
        state.withLock { state in
            let pinned = state.pinned
            return (state.bytes, state.entries.count, state.entries.keys.filter { pinned.contains($0.sourceHash) }.count, state.evictions)
        }
    }

    /// The entries the leases protect: per leased source, only its most recently used surface.
    /// S08: a white balance (a provider override) is another decode configuration, so one photo
    /// can have several surfaces. The older ones stay for undo as ordinary LRU entries; protecting
    /// every surface of a leased photo would let them grow without bound, beyond memory warnings.
    /// ADR-140: scene-tap surfaces are never "most recently used"; those paired with a protected render surface are
    /// protected with it.
    private static func protectedKeys(_ state: State) -> Set<Key> {
        var newest: [SHA256Digest: (key: Key, lastUse: UInt64)] = [:]
        for (key, entry) in state.entries where entry.pairedRenderKey == nil && state.pinned.contains(key.sourceHash) {
            if let current = newest[key.sourceHash], current.lastUse >= entry.lastUse { continue }
            newest[key.sourceHash] = (key, entry.lastUse)
        }
        let renders = Set(newest.values.map(\.key))
        let scenes = state.entries.compactMap { key, entry in entry.pairedRenderKey.flatMap { renders.contains($0) ? key : nil } }
        return renders.union(scenes)
    }

    /// ADR-140: a scene-tap surface whose render surface is cached is evicted with it, so it is never a victim of its
    /// own; a render surface's victim group is itself plus its scene-tap surfaces.
    private static func evict(_ state: inout State, toFit limit: Int) {
        let protected = protectedKeys(state)
        while state.bytes > limit {
            let entries = state.entries
            guard let victim = entries
                .filter({ candidate in
                    guard !protected.contains(candidate.key) else { return false }
                    guard let pair = candidate.value.pairedRenderKey else { return true }
                    return entries[pair] == nil
                })
                .min(by: { $0.value.lastUse < $1.value.lastUse })
            else { return }
            var group = [victim.key]
            if victim.value.pairedRenderKey == nil {
                group += state.entries.filter { $0.value.pairedRenderKey == victim.key }.map(\.key)
            }
            for key in group {
                guard let entry = state.entries.removeValue(forKey: key) else { continue }
                state.bytes -= entry.lease.byteCount
                state.evictions += 1
            }
        }
    }
}
