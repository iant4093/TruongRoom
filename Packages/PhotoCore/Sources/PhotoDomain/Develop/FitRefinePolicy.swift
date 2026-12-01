import Foundation

/// Which source produced a fit-view frame (S09b; ADR-063 item 1). Recorded on every frame and
/// in the frame ledger, so the verifier and the real-use tests can tell a fast frame from a
/// refined one.
///
/// A slider gesture shows `fast` frames. When the gesture settles (and on open, after a
/// committed edit, undo/redo and paste), the fit view is rendered again from a finer source
/// and that frame replaces the fast one. Only `full` is the accurate fit view; `fast` and
/// `fit2x` stay labeled approximations.
public enum RenderTier: String, Sendable, Hashable, Codable, CaseIterable, Comparable {
    /// The graph on the fit surface (2560 px long edge), scaled to the view by the GPU: the
    /// frame during a gesture, and the floor when no finer tier is admitted.
    case fast
    /// The graph on a decode at twice the fit scale, resampled to the view with the export
    /// resampler. Finer than `fast`; still an approximation (the decode is not full resolution).
    case fit2x
    /// The graph on the full-resolution surface, resampled to the view with the export
    /// resampler (OP-RESIZE-1): the same graph and the same resampler as an export at the view's
    /// size.
    case full

    /// Fineness: `fast` < `fit2x` < `full`.
    public var rank: Int {
        switch self {
        case .fast: 0
        case .fit2x: 1
        case .full: 2
        }
    }

    public static func < (lhs: RenderTier, rhs: RenderTier) -> Bool { lhs.rank < rhs.rank }

    /// A frame rendered again after the gesture settled.
    public var isRefined: Bool { self != .fast }
    /// The settled frame that needs no approximation label.
    public var isAccurate: Bool { self == .full }

    /// The declared approximation of a fit-view frame of this tier (the frame's `approximation`
    /// tag; nil for the accurate tier).
    public var fitApproximation: String? {
        switch self {
        case .fast: "fit-scale render (refined when the edit settles)"
        case .fit2x: "2x fit-scale render resampled to the view (full resolution was not admitted)"
        case .full: nil
        }
    }
}

/// Why the policy does not attempt a tier for a photo and view.
public enum FitRefineSkip: String, Sendable, Hashable, Codable {
    /// The whole image at full resolution is above the S04 admission rule for one surface.
    case sizeClassNotAdmitted
    /// The tier's estimated time is above its time budget.
    case timeBudget
    /// The tier would use no finer data than a tier already available (the native image is not
    /// larger than the fit surface, or than the 2× decode).
    case notFiner
    /// Refinement is switched off.
    case disabled
}

/// What the policy needs to know about the photo and the view.
public struct FitRefineFacts: Sendable, Hashable {
    /// The oriented full-resolution size.
    public var fullWidth: Int
    public var fullHeight: Int
    /// The long edge of the fit surface (2560 unless the native image is smaller).
    public var fitLongEdge: Int
    /// Observed seconds per megapixel of each tier on this Mac in this session (empty until a
    /// refinement has completed).
    public var observedSecondsPerMegapixel: [RenderTier: Double]

    public init(fullWidth: Int, fullHeight: Int, fitLongEdge: Int, observedSecondsPerMegapixel: [RenderTier: Double] = [:]) {
        self.fullWidth = max(1, fullWidth)
        self.fullHeight = max(1, fullHeight)
        self.fitLongEdge = max(1, fitLongEdge)
        self.observedSecondsPerMegapixel = observedSecondsPerMegapixel
    }

    public var fullLongEdge: Int { max(fullWidth, fullHeight) }
    public var megapixels: Double { Double(fullWidth) * Double(fullHeight) / 1e6 }
}

/// The refine-on-settle policy (S09b; ADR-063 item 1): the candidate tiers in order, and the
/// rules that decide whether a tier is attempted. It is one small value so that phase 2 can
/// measure each tier and pick.
///
/// **Nothing in it is a measured threshold.** Every number marked *seed* is an unmeasured
/// starting value; the time budgets are empty, so no tier is skipped for time until phase 2
/// records real durations (ADR-063 item 2: no latency number is promised until measured).
/// Memory admission is not decided here: the S04 pre-decode admission and the S07 heavy-lane
/// policy decide it when the tier runs, and a refused tier falls through to the next.
public struct FitRefinePolicy: Sendable, Hashable {
    /// Refinement on or off (a later gate, for example battery or thermal state through the
    /// S07 scheduler, switches it here; no such rule exists yet: ADR-044).
    public var isEnabled: Bool
    /// The tiers to try, finest first. `fast` is never listed: it is what stays on screen when
    /// every candidate is skipped or refused.
    public var candidates: [RenderTier]
    /// The S04 admission rule for one whole-image full-resolution surface, in bytes of
    /// RGBA16Float (8 bytes per pixel): 300 MB admits the 32.3 MP R7 (258 MB). The same number
    /// as `DevelopRenderEngine.Configuration.fullSurfaceAdmissionBytes`.
    public var fullSurfaceAdmissionBytes: Int
    /// The `fit2x` decode's long edge as a multiple of the fit long edge.
    public var fit2xFactor: Int
    /// *Seed, unmeasured.* A tier whose estimated time exceeds its budget is skipped. Empty: no
    /// budget, every admitted tier is attempted.
    public var timeBudgetSeconds: [RenderTier: Double]
    /// *Seed, unmeasured.* Seconds per megapixel assumed for a tier before one has been observed
    /// in this session. Empty: unknown, so the time budget cannot skip a first attempt.
    public var seedSecondsPerMegapixel: [RenderTier: Double]
    /// *Seed, unmeasured.* Keep the full-resolution surface while the photo stays active, so the
    /// next settle pays only the graph and the resample (258 MB for the R7), or release it
    /// after every refinement and pay the provider render again.
    public var retainFullSurface: Bool
    /// *Seed, unmeasured.* The bound of the in-memory cache of refined frames, in bytes.
    public var refinedCacheLimitBytes: Int

    public init(
        isEnabled: Bool = true, candidates: [RenderTier] = [.full, .fit2x], fullSurfaceAdmissionBytes: Int = 300_000_000,
        fit2xFactor: Int = 2, timeBudgetSeconds: [RenderTier: Double] = [:], seedSecondsPerMegapixel: [RenderTier: Double] = [:],
        retainFullSurface: Bool = true, refinedCacheLimitBytes: Int = 128 * 1_048_576
    ) {
        self.isEnabled = isEnabled
        // Finest first, each tier once, never `fast`.
        var seen = Set<RenderTier>()
        self.candidates = candidates.filter { $0 != .fast && seen.insert($0).inserted }.sorted(by: >)
        self.fullSurfaceAdmissionBytes = max(0, fullSurfaceAdmissionBytes)
        self.fit2xFactor = max(2, fit2xFactor)
        self.timeBudgetSeconds = timeBudgetSeconds
        self.seedSecondsPerMegapixel = seedSecondsPerMegapixel
        self.retainFullSurface = retainFullSurface
        self.refinedCacheLimitBytes = max(0, refinedCacheLimitBytes)
    }

    /// The policy with every seed at its unmeasured default: full, then 2×, no time budget.
    public static let seed = FitRefinePolicy()
    /// Refinement off: the fast frame stays, labeled.
    public static let disabled = FitRefinePolicy(isEnabled: false)

    /// The estimated seconds of a tier for a photo: observed in this session, else the seed,
    /// else unknown (nil).
    public func estimatedSeconds(_ tier: RenderTier, facts: FitRefineFacts) -> Double? {
        guard let rate = facts.observedSecondsPerMegapixel[tier] ?? seedSecondsPerMegapixel[tier] else { return nil }
        return rate * megapixels(tier, facts: facts)
    }

    /// The megapixels a tier decodes: the full image, or the 2× decode (never above the full image).
    public func megapixels(_ tier: RenderTier, facts: FitRefineFacts) -> Double {
        switch tier {
        case .full: return facts.megapixels
        case .fit2x:
            let scale = min(1, Double(facts.fitLongEdge * fit2xFactor) / Double(facts.fullLongEdge))
            return facts.megapixels * scale * scale
        case .fast:
            let scale = min(1, Double(facts.fitLongEdge) / Double(facts.fullLongEdge))
            return facts.megapixels * scale * scale
        }
    }

    /// Why `tier` is not attempted for these facts, or nil when it is.
    public func skip(_ tier: RenderTier, facts: FitRefineFacts) -> FitRefineSkip? {
        guard isEnabled, candidates.contains(tier) else { return .disabled }
        switch tier {
        case .fast:
            return .disabled
        case .full:
            if facts.fullWidth * facts.fullHeight * 8 > fullSurfaceAdmissionBytes { return .sizeClassNotAdmitted }
        case .fit2x:
            // The fit surface already holds every native pixel: a 2× decode adds nothing.
            if facts.fullLongEdge <= facts.fitLongEdge { return .notFiner }
        }
        if let budget = timeBudgetSeconds[tier], let estimate = estimatedSeconds(tier, facts: facts), estimate > budget {
            return .timeBudget
        }
        return nil
    }

    /// The tiers to attempt for these facts, finest first (a tier may still be refused by
    /// memory admission when it runs; the next one is tried then).
    public func plan(_ facts: FitRefineFacts) -> [RenderTier] {
        candidates.filter { skip($0, facts: facts) == nil }
    }
}

/// The identity of one refined fit frame in the reconstructible cache: the decode, the recipe,
/// the graph and kernel versions, the view's frame size and the tier. Display state (the Option diagnostic,
/// the `J` overlay, the display space) is not part of it: those are applied on top of the cached
/// frame.
public struct RefinedFrameKey: Sendable, Hashable {
    public let sourceHash: SHA256Digest
    public let orientation: Int
    public let configHash: SHA256Digest?
    public let recipeHash: SHA256Digest
    public let graphVersion: UInt32
    /// `PhotoImagingKernels.kernelVersion` of the kernels that rendered it (B1-A review item 10).
    public let kernelVersion: Int
    /// The fit frame's size in device pixels.
    public let width: Int
    public let height: Int
    public let tier: RenderTier

    public init(sourceHash: SHA256Digest, orientation: Int, configHash: SHA256Digest?, recipeHash: SHA256Digest, graphVersion: UInt32,
                kernelVersion: Int, width: Int, height: Int, tier: RenderTier) {
        self.sourceHash = sourceHash
        self.orientation = orientation
        self.configHash = configHash
        self.recipeHash = recipeHash
        self.graphVersion = graphVersion
        self.kernelVersion = kernelVersion
        self.width = width
        self.height = height
        self.tier = tier
    }

    /// The same frame at another tier.
    public func with(tier: RenderTier) -> RefinedFrameKey {
        RefinedFrameKey(sourceHash: sourceHash, orientation: orientation, configHash: configHash, recipeHash: recipeHash,
                        graphVersion: graphVersion, kernelVersion: kernelVersion, width: width, height: height, tier: tier)
    }
}

/// One tier the refinement looked at, for the ledger.
public struct FitRefineAttempt: Sendable, Hashable, Encodable {
    public let tier: RenderTier
    /// `rendered`, `cached`, `skipped:<FitRefineSkip>`, `refused:<error code>` or `cancelled`.
    public let outcome: String
    public let seconds: Double?

    public init(tier: RenderTier, outcome: String, seconds: Double? = nil) {
        self.tier = tier
        self.outcome = outcome
        self.seconds = seconds
    }
}

/// What one refinement did (the ledger's `refine` record; nothing here is shown as a claim).
public struct FitRefineReport: Sendable, Hashable, Encodable {
    /// The tier of the frame the refinement ended with: `fast` when no finer tier was produced
    /// (the fast frame stays, labeled).
    public let tier: RenderTier
    public let attempts: [FitRefineAttempt]
    /// Wall-clock seconds from the request to the refined frame (or to giving up).
    public let seconds: Double
    /// The refined frame's size in device pixels.
    public let width: Int
    public let height: Int
    /// 512-row graph bands read for the frame (0 for a cache hit).
    public let bands: Int
    /// The process's physical footprint when the refinement ended, in bytes (informational; the
    /// external sampler is the peak oracle).
    public let footprintBytes: Int

    public init(tier: RenderTier, attempts: [FitRefineAttempt], seconds: Double, width: Int, height: Int, bands: Int, footprintBytes: Int) {
        self.tier = tier
        self.attempts = attempts
        self.seconds = seconds
        self.width = width
        self.height = height
        self.bands = bands
        self.footprintBytes = footprintBytes
    }
}
