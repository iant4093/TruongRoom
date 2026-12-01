import AppKit
import PhotoApplication
import PhotoDomain

/// Grid thumbnails: a rendered preview of exactly the variant's persisted head recipe when
/// the disk cache holds one (S04, D4-14; labeled "rendered preview"), else the camera's
/// embedded preview (S03 brief section 5; labeled "camera preview"), decoded by PhotoImaging
/// through closures the composition root injects. Unsaved edits never reach the grid.
///
/// Bounds (8 GB baseline):
/// - at most 2 concurrent decodes, off the main thread;
/// - a LIFO request queue limited to what every view sharing the loader shows plus a margin
///   (each view declares its own visible demand; older requests for items scrolled away are
///   dropped, and a dropped request completes as `.dropped`, so its cell asks again while it is
///   visible: S03 RU-6 round 2);
/// - a request whose resolve failed transiently is retried a bounded number of times after a
///   short delay (at most `queueLimit` retries wait at once);
/// - an in-memory `CGImage` LRU capped at 96 MB (within document 07's ~250 MB thumbnail
///   envelope), flushed at memory-pressure warning and critical (S07: the composition root
///   forwards the central `MemoryPressureCoordinator`'s level; this loader has no source of its
///   own any more, S07 brief 2.5; the effect is unchanged);
/// - results are applied only when the item still shows the same variant and token
///   (stale-result rule, document 26).
/// Camera previews are re-extracted at every launch; rendered thumbnails come from S04's
/// disk cache (written only after an accurate EV 0 render of the head in Develop).
@MainActor
final class ThumbnailLoader {
    typealias Decode = @Sendable (URL, Int) -> CGImage?
    /// S19d-1: a preview and what it is. A RAW file's embedded camera preview, or a rendered
    /// (JPEG/HEIC/TIFF/PNG) file's bounded ImageIO thumbnail, labeled "file preview" (C19-6).
    enum LabeledPreview: @unchecked Sendable {
        case cameraPreview(CGImage?)
        case filePreview(CGImage?)
    }
    typealias LabeledDecode = @Sendable (URL, Int) -> LabeledPreview
    /// Resolves a location (root + relative path) to a file URL (the SourceRootResolver).
    typealias Resolve = @Sendable (SourceRootID, String) async throws -> URL
    /// A rendered thumbnail for the descriptor's source hash and head recipe hash, or nil.
    typealias Rendered = @Sendable (SHA256Digest, SHA256Digest, Int) -> CGImage?
    /// S16: the camera preview with the head's crop, angle, turns and flip applied approximately
    /// (PhotoImaging's `GeometryPreviewApproximation`), or nil when there is no camera preview.
    typealias Approximate = @Sendable (URL, Int, CropValues) -> CGImage?
    /// S23c: Lightroom's kept preview of an offline Lightroom original (read from the open catalog's
    /// artifact store, hash-checked, decoded by PhotoImaging off the main thread), or nil.
    typealias LightroomPreview = @Sendable (LightroomMediaArtifact, Int) async -> CGImage?

    enum Outcome {
        case image(CGImage)
        /// S16: the camera preview with the head's crop and turns applied approximately (labeled).
        case approximated(CGImage)
        /// A rendered preview of the persisted head recipe (S04).
        case rendered(CGImage)
        /// The file embeds no preview ImageIO can return without a full RAW decode.
        case noCameraPreview
        /// S19d-1: ImageIO's bounded thumbnail of a rendered (non-RAW) file.
        case filePreview(CGImage)
        /// S19d-1: a rendered file ImageIO makes no bounded thumbnail of (over the pixel or
        /// memory limits, or unreadable).
        case noFilePreview
        /// The original's folder is not reachable (offline) or the file is missing.
        case unavailable
        /// S23c: an offline Lightroom original's kept Lightroom preview (labeled "Lightroom preview").
        case lightroomPreview(CGImage)
        /// S23c: an offline Lightroom original without a usable kept preview.
        case offlineLightroom
        /// The request was dropped by the queue limit before it ran (its item scrolled far
        /// away), its resolve kept failing transiently, or the catalog changed (`reset()`); the
        /// cell stays empty until it asks again, and the view that owns it rescans its visible
        /// cells soon after (review N1; S03 RU-6 round 2).
        case dropped
    }

    static let cacheByteLimit = 96 * 1024 * 1024
    static let maximumConcurrentDecodes = 2
    /// The queue limit never falls below this (one grid screen at the default cell size).
    static let minimumQueueLimit = 24
    nonisolated static let maxPixelSize = 512

    private struct Request {
        let token: Int
        let id: VariantID
        let rootID: SourceRootID
        let relativePath: String
        let sourceHash: SHA256Digest?
        let headRecipeHash: SHA256Digest?
        /// S16: the head recipe's crop (identity when it has none).
        let crop: CropValues
        /// S16b: the head recipe has a perspective (never drawn by the approximation, but labeled).
        let hasPerspective: Bool
        /// S23c: set for an offline Lightroom original (its original is never read).
        var lightroom: LightroomOfflinePresentation?
        let completion: (Outcome) -> Void
        /// Transient resolve failures so far (bounded by `transientRetryLimit`).
        var transientFailures = 0
    }

    /// Not private: a test asks it directly (ADR-153). A function taken out of a Mirror is called wrongly.
    let resolve: Resolve
    private let decode: Decode
    private let labeledDecode: LabeledDecode?
    private let rendered: Rendered?
    private let approximate: Approximate?
    /// Variants whose cached image is a rendered preview.
    private var renderedIDs: Set<VariantID> = []
    /// S16: variants whose cached image is a camera preview with an approximated crop.
    private var approximatedIDs: Set<VariantID> = []
    /// Variants whose cached image is a rendered file's own preview ("file preview").
    private var filePreviewIDs: Set<VariantID> = []
    /// S23c: variants whose cached image is a kept Lightroom preview.
    private var lightroomPreviewIDs: Set<VariantID> = []
    /// S23c: set by the composition root (nil: offline Lightroom originals show a placeholder).
    var lightroomPreview: LightroomPreview?
    /// Called the first time a file preview is shown (footer note).
    var onFilePreview: (() -> Void)?
    /// Called the first time a rendered thumbnail is shown (footer note).
    var onRenderedThumbnail: (() -> Void)?
    private var cache = ImageCostCache(byteLimit: ThumbnailLoader.cacheByteLimit)
    private var outcomes: [VariantID: Outcome] = [:]
    /// When a remembered `.unavailable` outcome is asked for again (same interval as the resolver).
    private var unavailableUntil: [VariantID: ContinuousClock.Instant] = [:]
    var unavailableRecheckInterval: Duration = SourceRootResolver.defaultFailureRecheckInterval
    private var queue: [Request] = []
    private var inFlight = 0
    private var nextToken = 0
    private var epoch = 0
    /// S07: lane T for `app-metrics.jsonl`.
    let gauge = ThumbnailGauge()
    /// S07: both decode slots busy while requests wait (the Library is scrolling): background
    /// previews hold for 1 s (S07 brief section 3).
    var onSlotsBusy: (() -> Void)?

    /// Oldest requests beyond this are dropped. The views sharing the loader (grid, filmstrips)
    /// set it through ``setVisibleDemand(_:for:)`` to the sum of what each shows plus its margin;
    /// tests may set it directly.
    var queueLimit = 48
    /// Each view's visible cells plus its margin (at most one entry per view).
    private var visibleDemands: [ObjectIdentifier: Int] = [:]

    /// A transiently failed resolve is tried again this many times before the request completes
    /// as `.dropped` (S03 RU-6 round 2).
    var transientRetryLimit = 3
    var transientRetryDelay: Duration = .milliseconds(500)
    /// Requests waiting out `transientRetryDelay` (never more than `queueLimit`).
    private var retrying: [Int: Request] = [:]

    // Evidence counters (read by the UI's diagnostics line only).
    private(set) var decodeCount = 0
    var cacheBytes: Int { cache.bytes }
    /// Remembered cancelled in-flight tokens (bounded by the concurrency limit; tests).
    var cancelledTokenCount: Int { cancelledTokens.count }

    /// `labeledDecode`, when given, replaces `decode` and says what kind of preview it made.
    init(resolve: @escaping Resolve, decode: @escaping Decode, rendered: Rendered? = nil, approximate: Approximate? = nil,
         labeledDecode: LabeledDecode? = nil) {
        self.resolve = resolve
        self.decode = decode
        self.rendered = rendered
        self.approximate = approximate
        self.labeledDecode = labeledDecode
    }

    private func updateGauge() {
        gauge.update(inFlight: inFlight, queued: queue.count, cacheBytes: cache.bytes, decodes: decodeCount)
    }

    /// A cached result (image or a known "no preview"), without starting work.
    func cachedOutcome(_ id: VariantID) -> Outcome? {
        if let image = cache.get(id) {
            if renderedIDs.contains(id) { return .rendered(image) }
            if approximatedIDs.contains(id) { return .approximated(image) }
            if lightroomPreviewIDs.contains(id) { return .lightroomPreview(image) }
            return filePreviewIDs.contains(id) ? .filePreview(image) : .image(image)
        }
        // "Offline" is remembered for a short time only: a disk that came back is found by the
        // next request after it, without a relaunch (the resolver re-checks on the same interval).
        if let until = unavailableUntil[id], ContinuousClock.now >= until {
            unavailableUntil[id] = nil
            outcomes[id] = nil
        }
        return outcomes[id]
    }

    /// Forgets cached thumbnails of these variants (a rendered preview may now exist).
    func invalidate(_ ids: Set<VariantID>) {
        for id in ids {
            cache.remove(id)
            outcomes[id] = nil
            unavailableUntil[id] = nil
            renderedIDs.remove(id)
            approximatedIDs.remove(id)
            filePreviewIDs.remove(id)
            lightroomPreviewIDs.remove(id)
        }
    }

    /// S23c: after a relink, every kept-Lightroom-preview thumbnail and "offline (Lightroom)" outcome
    /// is forgotten, so a photo that is online now asks for its own thumbnail.
    func invalidateLightroomPreviews() {
        invalidate(lightroomPreviewIDs)
        for (id, outcome) in outcomes {
            if case .offlineLightroom = outcome { outcomes[id] = nil }
        }
    }

    /// A view sharing the loader declares how many cells it shows plus its margin (S03 RU-6 round
    /// 2: the grid and the filmstrip share one loader, and a limit sized for the grid alone dropped
    /// visible cells' requests at launch). The queue limit is the sum over views, never below
    /// ``minimumQueueLimit``. Views call it again when they are resized.
    func setVisibleDemand(_ count: Int, for owner: AnyObject) {
        visibleDemands[ObjectIdentifier(owner)] = max(0, count)
        queueLimit = max(Self.minimumQueueLimit, visibleDemands.values.reduce(0, +))
    }

    /// Queues a decode and returns its token. `completion` runs on the main actor.
    @discardableResult
    func request(_ descriptor: VariantDescriptor, completion: @escaping (Outcome) -> Void) -> Int {
        nextToken += 1
        let token = nextToken
        if let cached = cachedOutcome(descriptor.variantID) {
            completion(cached)
            return token
        }
        enqueue(Request(
            token: token, id: descriptor.variantID, rootID: descriptor.rootID,
            relativePath: descriptor.relativePath, sourceHash: descriptor.sourceHash,
            headRecipeHash: descriptor.headRecipeHash, crop: descriptor.crop, hasPerspective: descriptor.hasPerspective,
            lightroom: descriptor.lightroomOffline, completion: completion
        ))
        return token
    }

    private func enqueue(_ request: Request) {
        queue.append(request)
        if queue.count > queueLimit {
            let dropped = queue.prefix(queue.count - queueLimit)
            queue.removeFirst(dropped.count)
            // Every request completes: a dropped one tells its cell to ask again when it is
            // visible, so no visible cell can stay on "loading preview" (review N1).
            for request in dropped { request.completion(.dropped) }
        }
        pump()
    }

    /// Drops a queued request (item reused or scrolled away). An in-flight decode still
    /// completes into the cache, but its completion is not called.
    func cancel(token: Int) {
        queue.removeAll { $0.token == token }
        retrying[token] = nil
        // Only in-flight tokens need remembering, so the set holds at most two entries.
        if inFlightTokens.contains(token) { cancelledTokens.insert(token) }
    }

    private var cancelledTokens: Set<Int> = []
    private var inFlightTokens: Set<Int> = []

    /// Catalog changed: forget everything. Every waiting request completes as `.dropped` (a cell
    /// still showing its variant asks again), and so does every in-flight one when it finishes; the
    /// in-flight and cancelled token sets are kept (they empty as those decodes finish).
    func reset() {
        epoch += 1
        let pending = queue + retrying.values.sorted { $0.token < $1.token }
        queue = []
        retrying = [:]
        outcomes = [:]
        unavailableUntil = [:]
        renderedIDs = []
        approximatedIDs = []
        filePreviewIDs = []
        lightroomPreviewIDs = []
        cache.removeAll()
        updateGauge()
        for request in pending { request.completion(.dropped) }
    }

    func flushCache() {
        cache.removeAll()
        updateGauge()
    }

    private func pump() {
        defer {
            updateGauge()
            if inFlight >= Self.maximumConcurrentDecodes, !queue.isEmpty { onSlotsBusy?() }
        }
        while inFlight < Self.maximumConcurrentDecodes, let request = queue.popLast() {
            inFlight += 1
            inFlightTokens.insert(request.token)
            let startEpoch = epoch
            let decode = self.decode
            let labeledDecode = self.labeledDecode
            let resolve = self.resolve
            let rendered = self.rendered
            let approximate = self.approximate
            let lightroomPreview = self.lightroomPreview
            Task {
                var outcome = Outcome.unavailable
                if let lightroom = request.lightroom {
                    // S23c: never the original (it is offline): Lightroom's kept preview, or a placeholder.
                    if let artifact = lightroom.preview, let lightroomPreview,
                       let image = await lightroomPreview(artifact, ThumbnailLoader.maxPixelSize) {
                        outcome = .lightroomPreview(image)
                    } else {
                        outcome = .offlineLightroom
                    }
                } else if let rendered, let source = request.sourceHash, let head = request.headRecipeHash,
                   let image = await Self.renderedOffMain(rendered, source: source, head: head) {
                    outcome = .rendered(image)
                } else {
                    do {
                        let url = try await resolve(request.rootID, request.relativePath)
                        // S16: a head with a crop or a turn never shows the unrotated, uncropped camera
                        // frame: until its rendered thumbnail exists, the camera preview is shown with
                        // the geometry applied approximately, and labeled so. S16b: a perspective is not
                        // drawn (only the crop is), but its camera preview carries the same label.
                        if let approximate, !request.crop.isRenderIdentity || request.hasPerspective {
                            let crop = request.crop
                            let image = await Self.decodeOffMain({ url, size in approximate(url, size, crop) }, url: url)
                            outcome = image.map(Outcome.approximated) ?? .noCameraPreview
                        } else if let labeledDecode {
                            // S19d-1: a rendered file's own preview is labeled "file preview".
                            switch await Self.labeledDecodeOffMain(labeledDecode, url: url) {
                            case .cameraPreview(let image): outcome = image.map(Outcome.image) ?? .noCameraPreview
                            case .filePreview(let image): outcome = image.map(Outcome.filePreview) ?? .noFilePreview
                            }
                        } else {
                            let image = await Self.decodeOffMain(decode, url: url)
                            outcome = image.map(Outcome.image) ?? .noCameraPreview
                        }
                    } catch let error where SourceRootResolver.isTransient(error) {
                        // Not an answer about the original (the catalog was busy or closing, the
                        // volume was busy; alpha review R1): never cached as offline; the cell asks
                        // again. The resolver's own classification decides, so the two cannot
                        // disagree about one error (review F4).
                        outcome = .dropped
                    } catch {
                        outcome = .unavailable
                    }
                }
                self.finish(request, outcome: outcome, epoch: startEpoch)
            }
        }
    }

    private func finish(_ request: Request, outcome: Outcome, epoch startEpoch: Int) {
        inFlight -= 1
        decodeCount += 1
        inFlightTokens.remove(request.token)
        let cancelled = cancelledTokens.remove(request.token) != nil
        if startEpoch != epoch {
            // Started for the previous catalog: nothing is cached, and the cell asks again.
            if !cancelled { request.completion(.dropped) }
        } else if case .dropped = outcome, !cancelled, request.transientFailures < transientRetryLimit,
                  retrying.count < queueLimit {
            // A transient resolve failure: tried again after a short delay, still as this request
            // (its cell keeps waiting on the same token).
            var retry = request
            retry.transientFailures += 1
            retrying[request.token] = retry
            let delay = transientRetryDelay
            let token = request.token
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                self?.retryDue(token, epoch: startEpoch)
            }
        } else {
            switch outcome {
            case .image(let image): cache.insert(image, for: request.id)
            case .approximated(let image):
                cache.insert(image, for: request.id)
                approximatedIDs.insert(request.id)
            case .rendered(let image):
                cache.insert(image, for: request.id)
                renderedIDs.insert(request.id)
                onRenderedThumbnail?()
            case .filePreview(let image):
                cache.insert(image, for: request.id)
                filePreviewIDs.insert(request.id)
                onFilePreview?()
            case .lightroomPreview(let image):
                cache.insert(image, for: request.id)
                lightroomPreviewIDs.insert(request.id)
            case .noCameraPreview, .noFilePreview, .offlineLightroom: outcomes[request.id] = outcome
            case .unavailable:
                outcomes[request.id] = outcome
                unavailableUntil[request.id] = ContinuousClock.now + unavailableRecheckInterval
            case .dropped: break
            }
            if !cancelled { request.completion(outcome) }
        }
        pump()
    }

    private func retryDue(_ token: Int, epoch startEpoch: Int) {
        guard startEpoch == epoch, let request = retrying.removeValue(forKey: token) else { return }
        // Another view's request for the same photo may have answered meanwhile.
        if let cached = cachedOutcome(request.id) {
            request.completion(cached)
            return
        }
        enqueue(request)
    }

    /// The rendered-thumbnail lookup (disk read + HEIC decode) off the main thread.
    nonisolated private static func renderedOffMain(_ rendered: @escaping Rendered, source: SHA256Digest, head: SHA256Digest) async -> CGImage? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: rendered(source, head, ThumbnailLoader.maxPixelSize))
            }
        }
    }

    nonisolated private static func labeledDecodeOffMain(_ decode: @escaping LabeledDecode, url: URL) async -> LabeledPreview {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: decode(url, ThumbnailLoader.maxPixelSize))
            }
        }
    }

    /// ImageIO work runs on a global queue, never on the main thread or Swift's pool.
    nonisolated private static func decodeOffMain(_ decode: @escaping Decode, url: URL) async -> CGImage? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: decode(url, ThumbnailLoader.maxPixelSize))
            }
        }
    }
}

/// An LRU of images bounded by decoded bytes.
struct ImageCostCache {
    let byteLimit: Int
    private(set) var bytes = 0
    private var images: [VariantID: CGImage] = [:]
    private var order: [VariantID] = []

    init(byteLimit: Int) {
        self.byteLimit = byteLimit
    }

    static func cost(_ image: CGImage) -> Int { image.bytesPerRow * image.height }

    mutating func get(_ id: VariantID) -> CGImage? {
        guard let image = images[id] else { return nil }
        if let index = order.lastIndex(of: id) { order.remove(at: index) }
        order.append(id)
        return image
    }

    mutating func insert(_ image: CGImage, for id: VariantID) {
        if let old = images.updateValue(image, forKey: id) {
            bytes -= Self.cost(old)
            if let index = order.lastIndex(of: id) { order.remove(at: index) }
        }
        order.append(id)
        bytes += Self.cost(image)
        while bytes > byteLimit, !order.isEmpty {
            let evicted = order.removeFirst()
            if let image = images.removeValue(forKey: evicted) { bytes -= Self.cost(image) }
        }
    }

    mutating func removeAll() {
        images = [:]
        order = []
        bytes = 0
    }

    mutating func remove(_ id: VariantID) {
        guard let image = images.removeValue(forKey: id) else { return }
        bytes -= Self.cost(image)
        if let index = order.lastIndex(of: id) { order.remove(at: index) }
    }
}

/// The debounced "visible cells ask again" pass shared by the Library grid and the filmstrip:
/// after a scroll, a resize or a dropped request (``ThumbnailLoader/Outcome/dropped``), every
/// visible cell that still waits without a request asks once more (S03 RU-6 round 2: a drop
/// left cells on "loading preview" until the next scroll). One pass at a time; it holds no
/// requests itself, so the loader's queue stays the only bound.
@MainActor
final class VisibleThumbnailRescan {
    static let delay: TimeInterval = 0.15
    private var scheduled = false
    private let pass: @MainActor () -> Void

    init(_ pass: @escaping @MainActor () -> Void) {
        self.pass = pass
    }

    var isScheduled: Bool { scheduled }

    func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduled = false
                self.pass()
            }
        }
    }
}
