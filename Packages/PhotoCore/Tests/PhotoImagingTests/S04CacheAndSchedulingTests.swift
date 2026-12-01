import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// A deterministic 32-byte digest for cache keys (this target may not import CryptoKit).
struct TestDigester: ContentDigester {
    func sha256(of data: Data) -> SHA256Digest {
        var lanes: [UInt64] = [0xcbf2_9ce4_8422_2325, 0x1000_0000_01b3, 0x9E37_79B9_7F4A_7C15, 0xD6E8_FEB8_6659_FD93]
        for (index, byte) in data.enumerated() {
            lanes[index & 3] = (lanes[index & 3] ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 &+ UInt64(index)
        }
        var bytes: [UInt8] = []
        for lane in lanes { withUnsafeBytes(of: lane.bigEndian) { bytes += $0 } }
        return try! SHA256Digest(bytes: bytes)
    }
}

@Suite("S04 imaging: fit-surface LRU, disk cache, heavy lane, GPU gate, placement", .serialized)
struct S04CacheAndSchedulingTests {
    static let context = try! MetalRenderContext(computeLibraryURL: photoImagingComputeMetallib)

    static func lease(side: Int) throws -> SurfaceLease {
        let texture = try context.makeSurfaceTexture(width: side, height: side)
        let descriptor = BufferDescriptor(width: side, height: side, bytesPerRow: side * 8,
                                          sourceConfigHash: TestDigester().sha256(of: Data([1])), resolutionScale: 1,
                                          storageOwner: "test")
        return SurfaceLease(texture: texture, descriptor: descriptor, fullWidth: side, fullHeight: side)
    }

    static func key(_ n: UInt8) -> MaterializedPreviewCache.Key {
        MaterializedPreviewCache.Key(sourceHash: TestDigester().sha256(of: Data([n])), orientation: 1)
    }

    static let inspection = SourceInspection(
        inspection: RawInspection(providerID: "test", supportedDecoderVersions: ["8"], defaultDecoderVersion: "8", nativeWidth: 64,
                                  nativeHeight: 64, providerOrientation: 1, cameraModelListed: nil, controls: [],
                                  lensCorrection: LensCorrectionState(supported: false, enabled: false), decodability: .decodable),
        config: nil, configHash: nil, declaredSizeMismatch: false, orientationMismatch: false
    )

    @Test("Fit LRU: bounded by bytes, least recently used first, leased entries never evicted; warning evicts unleased")
    func fitCache() throws {
        let entry = 64 * 64 * 8 // 32 KiB
        let cache = MaterializedPreviewCache(limitBytes: entry * 3)
        for n in UInt8(1)...3 { cache.insert(try Self.lease(side: 64), inspection: Self.inspection, for: Self.key(n)) }
        #expect(cache.statistics.entries == 3)
        _ = cache.lookup(Self.key(1)) // 1 becomes most recent; 2 is the oldest
        cache.pin([Self.key(2).sourceHash])
        cache.insert(try Self.lease(side: 64), inspection: Self.inspection, for: Self.key(4))
        #expect(cache.contains(Self.key(2)), "leased: never evicted")
        #expect(!cache.contains(Self.key(3)), "oldest unleased evicted")
        #expect(cache.contains(Self.key(1)) && cache.contains(Self.key(4)))
        #expect(cache.statistics.bytes <= entry * 3)
        cache.pin([Self.key(1).sourceHash, Self.key(2).sourceHash, Self.key(4).sourceHash])
        cache.insert(try Self.lease(side: 64), inspection: Self.inspection, for: Self.key(5))
        #expect(cache.statistics.entries == 3 && !cache.contains(Self.key(5)),
                "with every other entry leased the newest unleased entry is the one evicted")
        cache.pin([Self.key(4).sourceHash])
        cache.evictUnleased()
        #expect(cache.statistics.entries == 1 && cache.contains(Self.key(4)), "memory warning: only the leased entry stays")
    }

    static func diskFolder() throws -> URL {
        let folder = repositoryRoot.appending(path: "TestWork/S04/package-tests/disk-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func previewKey(_ n: UInt8, catalog: CatalogID) -> RenderedPreviewKey {
        RenderedPreviewKey(catalogID: catalog, sourceHash: TestDigester().sha256(of: Data([n])), recipeHash: TestDigester().sha256(of: Data([n, n])),
                           osRawIdentity: "26A434", providerID: "apple.cirawfilter", adapterPolicyVersion: 1, graphVersion: 1, kernelVersion: 1, longEdge: 1024)
    }

    @Test("Disk cache: atomic writes (no partial left), LRU eviction to 90 % of quota, read touches, corrupt entries discarded")
    func diskCache() throws {
        let folder = try Self.diskFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = CatalogID()
        let cache = RenderedPreviewDiskCache(root: folder, quotaBytes: 10_000, digester: TestDigester())
        for n in UInt8(1)...3 {
            #expect(cache.write(Data(repeating: n, count: 3000), for: Self.previewKey(n, catalog: catalog)))
            cache.drain()
        }
        #expect(cache.currentBytes() == 9000)
        _ = cache.read(Self.previewKey(1, catalog: catalog)) // 1 is now the most recent
        #expect(cache.write(Data(repeating: 4, count: 3000), for: Self.previewKey(4, catalog: catalog)))
        cache.drain()
        #expect(cache.currentBytes() <= 9000, "evicted down to at most 90 % of quota")
        #expect(!cache.contains(Self.previewKey(2, catalog: catalog)), "least recently used evicted")
        #expect(cache.contains(Self.previewKey(1, catalog: catalog)) && cache.contains(Self.previewKey(4, catalog: catalog)))
        let partials = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.lastPathComponent.hasSuffix(".partial") } ?? []
        #expect(partials.isEmpty)
        let path = cache.fileURL(for: Self.previewKey(4, catalog: catalog)).path(percentEncoded: false)
        #expect(path.contains("/\(catalog.description)/") && path.hasSuffix(".heic"))
        cache.discard(Self.previewKey(4, catalog: catalog))
        #expect(!cache.contains(Self.previewKey(4, catalog: catalog)))
        // A fresh instance rebuilds its size index with the bounded scan.
        let again = RenderedPreviewDiskCache(root: folder, quotaBytes: 10_000, digester: TestDigester())
        #expect(again.currentBytes() == cache.currentBytes())
    }

    @Test("Disk cache: the launch scan removes our interrupted-write temporaries and leaves other files alone")
    func diskCacheSweepsPartials() throws {
        let folder = try Self.diskFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sub = folder.appending(path: "no-catalog/ab", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let ours = sub.appending(path: ".\(UUID().uuidString).partial")
        let foreign = sub.appending(path: ".notes.partial")
        try Data(repeating: 1, count: 500).write(to: ours)
        try Data(repeating: 2, count: 10).write(to: foreign)
        try Data(repeating: 3, count: 700).write(to: sub.appending(path: String(repeating: "a", count: 64) + ".heic"))
        let cache = RenderedPreviewDiskCache(root: folder, quotaBytes: 10_000, digester: TestDigester())
        #expect(cache.currentBytes() == 700, "temporaries are not counted as previews")
        #expect(cache.sweptPartials == 1)
        #expect(!FileManager.default.fileExists(atPath: ours.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: foreign.path(percentEncoded: false)), "only our UUID-named temporaries")
    }

    @Test("Disk cache: at most one pending write; a write that finds the worker busy is dropped (reconstructible)")
    func diskWriterDropsWhenBusy() throws {
        let folder = try Self.diskFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = CatalogID()
        let cache = RenderedPreviewDiskCache(root: folder, digester: TestDigester())
        let gate = DispatchSemaphore(value: 0)
        let encode: @Sendable () -> Data? = { gate.wait(); return Data([1]) }
        let first = cache.writeBatch([(Self.previewKey(1, catalog: catalog), encode)], retaining: nil)
        let second = cache.write(Data([2]), for: Self.previewKey(2, catalog: catalog))
        gate.signal()
        cache.drain()
        #expect(first && !second)
        #expect(cache.droppedWrites == 1)
        #expect(cache.contains(Self.previewKey(1, catalog: catalog)) && !cache.contains(Self.previewKey(2, catalog: catalog)))
    }

    @Test("Heavy lane: one job at a time, highest priority first, FIFO within a priority; promotion; cancel before start")
    func heavyLane() async throws {
        let lane = HeavyLane(name: "test.lane")
        defer { lane.stop() }
        let order = Protected<[String]>([])
        let release = DispatchSemaphore(value: 0)
        let blocker = Task { try await lane.run(priority: 0) { _ in release.wait(); order.withLock { $0.append("blocker") } } }
        try await Task.sleep(for: .milliseconds(50))
        let ticket = LaneTicket()
        let prefetchA = Task { try await lane.run(priority: DecodePriority.prefetch.rawValue) { _ in order.withLock { $0.append("prefetchA") } } }
        try await Task.sleep(for: .milliseconds(20))
        let prefetchB = Task { try await lane.run(priority: DecodePriority.prefetch.rawValue, ticket: ticket) { _ in order.withLock { $0.append("prefetchB") } } }
        try await Task.sleep(for: .milliseconds(20))
        let full = Task { try await lane.run(priority: DecodePriority.activeFull.rawValue) { _ in order.withLock { $0.append("full") } } }
        let active = Task { try await lane.run(priority: DecodePriority.activeFit.rawValue) { _ in order.withLock { $0.append("active") } } }
        let cancelled = Task { try await lane.run(priority: DecodePriority.prefetch.rawValue) { _ in order.withLock { $0.append("never") } } }
        try await Task.sleep(for: .milliseconds(50))
        lane.promote(ticket, to: DecodePriority.activeFit.rawValue)
        cancelled.cancel()
        release.signal()
        _ = try await (blocker.value, prefetchA.value, prefetchB.value, full.value, active.value)
        let error = await #expect(throws: PhotoError.self) { try await cancelled.value }
        #expect(error?.code == .cancelled)
        // The promoted prefetch keeps its place in line among active-fit jobs (it was queued first).
        #expect(order.withLock { $0 } == ["blocker", "prefetchB", "active", "full", "prefetchA"], "\(order.withLock { $0 })")
    }

    @Test("GPU gate: never more than two command buffers in flight")
    func gate() async throws {
        let gate = InFlightGate(limit: 2)
        let running = Protected(0)
        let peak = Protected(0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    await gate.acquire()
                    let now = running.withLock { $0 += 1; return $0 }
                    peak.withLock { $0 = max($0, now) }
                    try? await Task.sleep(for: .milliseconds(5))
                    running.withLock { $0 -= 1 }
                    gate.release()
                }
            }
        }
        #expect(peak.withLock { $0 } == 2 && gate.peak == 2)
    }

    @Test("Band order: bands intersecting the visible rows first, then by distance; they tile the region exactly")
    func bandOrder() {
        let region = PixelRect(x: 0, y: 0, width: 6960, height: 4640)
        let visible = PixelRect(x: 2000, y: 2100, width: 1840, height: 1464)
        let bands = CIRAWFilterProvider.bandOrder(region: region, visible: visible, rows: 512)
        #expect(bands.count == 10 && bands.map(\.height).reduce(0, +) == 4640)
        let visibleCount = bands.prefix { !$0.intersection(visible).isEmpty }.count
        #expect(visibleCount == 3, "bands 2048, 2560 and 3072 intersect rows 2100…3564")
        #expect(bands.dropFirst(visibleCount).allSatisfy { $0.intersection(visible).isEmpty })
        #expect(Set(bands.map(\.y)).count == 10)
    }

    @Test("Placement: fit frames are the fit size; 100% frames cover the region in full-resolution Core Image space")
    func placement() {
        let fit = BufferDescriptor(width: 2560, height: 1706, bytesPerRow: 2560 * 8, sourceConfigHash: TestDigester().sha256(of: Data()),
                                   resolutionScale: 6960.0 / 2560, storageOwner: "test")
        let image = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 2560, height: 1706))
        let view = ViewTransform(zoom: .fit, center: .center, canvasPixelWidth: 1840, canvasPixelHeight: 1464)
        let placed = DevelopRenderEngine.place(image, surface: fit, isFull: false, view: view, region: nil, fullWidth: 6960, fullHeight: 4640)
        #expect(placed.width == 1840 && placed.height == 1226 && placed.placement == .centered)
        #expect(abs(placed.image.extent.width - 1840) < 1)
        let actual = ViewTransform(zoom: .actualPixels, center: .center, canvasPixelWidth: 1840, canvasPixelHeight: 1464)
        let region = ViewGeometry.requestRegion(view: actual, imageWidth: 6960, imageHeight: 4640)
        let upsampled = DevelopRenderEngine.place(image, surface: fit, isFull: false, view: actual, region: region, fullWidth: 6960, fullHeight: 4640)
        #expect(upsampled.placement == .region(region) && upsampled.width == region.width)
        #expect(upsampled.rect == CGRect(x: region.x, y: 4640 - region.maxY, width: region.width, height: region.height))
        #expect(abs(upsampled.image.extent.width - 6960) < 1, "the fit surface is scaled to full resolution")
        let fullSurface = BufferDescriptor(width: 2864, height: 2488, bytesPerRow: 2864 * 8, sourceConfigHash: TestDigester().sha256(of: Data()),
                                           resolutionScale: 1, regionOriginX: region.x, regionOriginY: region.y, storageOwner: "test")
        let regionImage = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 2864, height: 2488))
        let full = DevelopRenderEngine.place(regionImage, surface: fullSurface, isFull: true, view: actual, region: region, fullWidth: 6960, fullHeight: 4640)
        #expect(full.image.extent == CGRect(x: region.x, y: 4640 - region.maxY, width: region.width, height: region.height),
                "a full-resolution region surface sits exactly at its region")
    }
}
