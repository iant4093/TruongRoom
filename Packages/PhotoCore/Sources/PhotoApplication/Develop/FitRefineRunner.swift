import Foundation
import PhotoContracts
import PhotoDomain

/// What the refinement runner reports to the main actor (S09b).
public enum FitRefineEvent: Sendable {
    /// A refinement of `request`'s recipe and view started (the fast frame is on screen).
    case started(request: RenderRequest)
    /// It ended. `outcome.frame` is the refined frame of `request` (the newest request of the
    /// same recipe and view, so its diagnostic and clipping-indicator state are current), or nil
    /// when no finer tier was admitted: the fast frame stays, labeled.
    case finished(request: RenderRequest, outcome: FitRefineOutcome)
    /// Superseded by a gesture, another photo, another view size or a reset before it finished.
    case cancelled(request: RenderRequest, seconds: Double)
    case failed(request: RenderRequest, error: PhotoError)
}

/// Refine on settle (S09b; ADR-063 item 1), beside ``DevelopRenderCoordinator``.
///
/// The controller tells it about every render request it issues and whether the edit is
/// **settled** (no gesture is active: an open, a committed edit, undo/redo, paste, a resize, or
/// the request a gesture ended on). The runner then:
/// - starts one refinement of a settled fit-view request;
/// - cancels the running refinement as soon as a request for another recipe, photo,
///   presentation generation or view size arrives (the next gesture tick, a photo change, a
///   resize): the engine stops within one band;
/// - never runs two at once: a new refinement waits for the cancelled one to return;
/// - delivers the refined frame as an ordinary frame of the newest request of that recipe and
///   view, so the presenter's exact-match rule decides whether it is shown.
///
/// It never touches the edit path: a commit does not wait for a frame, refined or not, so
/// refinement cannot delay `Saved`. Memory and time limits are the service's and the policy's;
/// a refinement that is not admitted ends with no frame and the fast frame stays, labeled.
public actor FitRefineRunner {
    public typealias Deliver = @MainActor @Sendable (FitRefineEvent) -> Void

    /// What makes two requests "the same settled view": everything the refined frame depends on,
    /// plus the presentation generation (a frame of an older generation is never shown).
    /// Display state (Option diagnostic, `J`, display space) is not part of it: it is applied on
    /// top of the cached refined frame.
    public struct Key: Sendable, Hashable {
        public let variantID: VariantID
        public let generation: Int64
        public let sourceHash: SHA256Digest
        public let recipeHash: SHA256Digest
        public let canvasPixelWidth: Int
        public let canvasPixelHeight: Int
        /// ADR-121 item 7: the crop tool's fit inset (another fit size).
        public let fitInset: Int

        /// Nil for a request that is not a fit view.
        public init?(_ request: RenderRequest) {
            guard request.view.zoom == .fit else { return nil }
            variantID = request.variantID
            generation = request.generation
            sourceHash = request.source.sourceHash
            recipeHash = request.recipeHash
            canvasPixelWidth = request.view.canvasPixelWidth
            canvasPixelHeight = request.view.canvasPixelHeight
            fitInset = request.view.fitInset
        }
    }

    public struct Snapshot: Sendable, Hashable {
        public var running: Bool
        public var started: Int
        public var finished: Int
        public var cancelled: Int
        public var failed: Int
        /// The most refinements that were inside the service at once (must stay ≤ 1).
        public var peakConcurrent: Int
    }

    private struct Running {
        let id: UInt64
        let key: Key
        let first: RenderRequest
        var latest: RenderRequest
        let task: Task<Void, Never>
    }

    /// What the controller tells the runner (B1-A review item 4), through ``send(_:)``: one ordered
    /// channel, so a cancel can never overtake an earlier note or settle (separate `Task`s calling the
    /// actor have no order between them).
    public enum Command: Sendable {
        case note(RenderRequest, settled: Bool)
        case settle(RenderRequest)
        case cancel
    }

    private let service: any DevelopRenderService
    private let deliver: Deliver
    /// The ordered command channel (``send(_:)``); one consumer handles each command to its end
    /// before the next.
    private nonisolated let inbox: AsyncStream<Command>.Continuation
    private let clock: @Sendable () -> TimeInterval
    private var policy: FitRefinePolicy
    private var running: Running?
    /// The newest refinement task, cancelled or not: the next one waits for it to return.
    private var lastTask: Task<Void, Never>?
    private var nextID: UInt64 = 0
    /// The highest request sequence seen: notes can arrive out of order between actors, and an
    /// older request must never cancel or replace a newer one.
    private var lastSequence: UInt64 = 0
    private var inService = 0
    private var counts = Snapshot(running: false, started: 0, finished: 0, cancelled: 0, failed: 0, peakConcurrent: 0)

    public init(
        service: any DevelopRenderService, policy: FitRefinePolicy = .seed, deliver: @escaping Deliver,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.service = service
        self.policy = policy
        self.deliver = deliver
        self.clock = clock
        let (commands, inbox) = AsyncStream.makeStream(of: Command.self, bufferingPolicy: .unbounded)
        self.inbox = inbox
        // The one consumer. It holds the runner weakly between commands; `deinit` finishes the stream.
        Task { [weak self] in
            for await command in commands {
                guard let self else { return }
                await self.handle(command)
            }
        }
    }

    deinit {
        inbox.finish()
    }

    /// Sends a command in order (callable from any context without waiting): every command sent
    /// before it has been handled when it is handled.
    public nonisolated func send(_ command: Command) {
        inbox.yield(command)
    }

    private func handle(_ command: Command) {
        switch command {
        case let .note(request, settled): note(request, settled: settled)
        case .settle(let request): settle(request)
        case .cancel: cancel()
        }
    }

    public func setPolicy(_ policy: FitRefinePolicy) {
        self.policy = policy
        if !policy.isEnabled { cancel() }
    }

    public func snapshot() -> Snapshot {
        var snapshot = counts
        snapshot.running = running != nil
        return snapshot
    }

    /// A render request was issued. `settled` is false while a gesture is active.
    public func note(_ request: RenderRequest, settled: Bool) {
        if request.sequence != 0 {
            guard request.sequence >= lastSequence else { return }
            lastSequence = request.sequence
        }
        let key = Key(request)
        if let current = running {
            if let key, key == current.key {
                // The same recipe and view (a diagnostic or `J` toggle, a re-issue): keep going
                // and deliver the frame for the newest request.
                running?.latest = request
                return
            }
            cancel()
        }
        guard settled, let key, policy.isEnabled else { return }
        start(request, key: key)
    }

    /// The edit settled on `request` (the request a gesture ended on, already issued).
    public func settle(_ request: RenderRequest) {
        note(request, settled: true)
    }

    /// Another photo, a reset, the workspace hidden: stop refining.
    public func cancel() {
        running?.task.cancel()
        running = nil
    }

    private func start(_ request: RenderRequest, key: Key) {
        nextID += 1
        let id = nextID
        let policy = self.policy
        let previous = lastTask
        let task = Task { [weak self] in
            // Never two at once: a cancelled predecessor returns within one band; wait for it.
            await previous?.value
            await self?.run(id: id, request: request, policy: policy)
        }
        lastTask = task
        running = Running(id: id, key: key, first: request, latest: request, task: task)
    }

    private func run(id: UInt64, request: RenderRequest, policy: FitRefinePolicy) async {
        guard !Task.isCancelled, running?.id == id else { return }
        inService += 1
        counts.started += 1
        counts.peakConcurrent = max(counts.peakConcurrent, inService)
        let began = clock()
        await deliver(.started(request: request))
        let result: Result<FitRefineOutcome, any Error>
        do {
            result = .success(try await service.refineFit(request, policy: policy))
        } catch {
            result = .failure(error)
        }
        inService -= 1
        let stillCurrent = running?.id == id
        let latest = running?.id == id ? running?.latest ?? request : request
        if stillCurrent { running = nil }
        switch result {
        case .success(var outcome):
            guard stillCurrent, !Task.isCancelled else {
                counts.cancelled += 1
                await deliver(.cancelled(request: request, seconds: clock() - began))
                return
            }
            // A newer request of the same recipe and view (the diagnostic or `J` changed
            // meanwhile): its frame comes from the refined source that is cached now. When that
            // render fails, the refined frame stays paired with the request it was rendered for
            // (B1-A review item 3): a frame is never delivered as another request's.
            var delivered = request
            if outcome.frame != nil, latest.requestID != request.requestID {
                if let frame = try? await service.render(latest) {
                    outcome = FitRefineOutcome(frame: frame, report: outcome.report)
                    delivered = latest
                }
            } else {
                delivered = latest
            }
            counts.finished += 1
            await deliver(.finished(request: delivered, outcome: outcome))
        case .failure(let error):
            let typed = error as? PhotoError
            if typed?.code == .cancelled || error is CancellationError || !stillCurrent {
                counts.cancelled += 1
                await deliver(.cancelled(request: request, seconds: clock() - began))
            } else {
                counts.failed += 1
                await deliver(.failed(request: request, error: typed ?? PhotoError(.resourceUnavailable, safeDiagnostic: "refinement failed")))
            }
        }
    }
}
