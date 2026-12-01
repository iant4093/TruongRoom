import Foundation
import os
import PhotoContracts
import PhotoDomain

/// Resource estimates refined from observed peaks (S07 brief 2.4; docs/17 "Refine estimates from
/// observed peaks"). Per (kind, size class, OS build, provider version) it keeps the largest
/// observed footprint delta; the estimate is `max(seed, observed p100 × 1.1)`. The book lives in
/// memory and is mirrored to the app's Caches folder as reconstructible data (never authoritative).
public final class EstimateBook: Sendable {
    /// The safety factor over the largest observed delta.
    public static let headroom = 1.1

    public struct Entry: Sendable, Hashable, Codable {
        public var maxObservedDelta: Int
        public var samples: Int
    }

    public let osBuild: String
    public let providerVersion: String
    private let entries: LockedState<[String: Entry]>
    private let persist: (@Sendable (Data) -> Void)?

    /// `persisted` is a previous mirror (ignored if it does not decode); `persist` receives the
    /// new mirror whenever an entry's maximum grows.
    public init(osBuild: String, providerVersion: String, persisted: Data? = nil, persist: (@Sendable (Data) -> Void)? = nil) {
        self.osBuild = osBuild
        self.providerVersion = providerVersion
        var loaded: [String: Entry] = [:]
        if let persisted, let decoded = try? JSONDecoder().decode([String: Entry].self, from: persisted) {
            loaded = decoded
        }
        entries = LockedState(loaded)
        self.persist = persist
    }

    public func key(_ kind: HeavyJobKind, sizeClass: SourceSizeClass?, variant: String? = nil) -> EstimateKey {
        EstimateKey(kind: kind, sizeClass: sizeClass, osBuild: osBuild, providerVersion: providerVersion, variant: variant)
    }

    public func key(for descriptor: HeavyJobDescriptor) -> EstimateKey {
        key(descriptor.kind, sizeClass: descriptor.sizeClass, variant: descriptor.estimateVariant)
    }

    /// The seed refined by observations: resident becomes `max(seed, observed × 1.1)` and the
    /// estimate counts as observed once a delta was recorded for this key.
    public func estimate(for key: EstimateKey, seed: ResourceEstimate) -> ResourceEstimate {
        guard let entry = entries.withLock({ $0[key.description] }) else { return seed }
        var refined = seed
        let observed = Int((Double(entry.maxObservedDelta) * Self.headroom).rounded(.up))
        refined.residentBytes = max(seed.residentBytes, observed - seed.scratchBytes)
        refined.observed = true
        return refined
    }

    /// Records one observed delta. Returns true when it exceeded `estimate` (`estimateExceeded`).
    @discardableResult
    public func record(_ key: EstimateKey, observedDelta: Int, estimate: ResourceEstimate) -> Bool {
        let delta = max(0, observedDelta)
        let (grew, snapshot): (Bool, [String: Entry]) = entries.withLock { entries in
            var entry = entries[key.description] ?? Entry(maxObservedDelta: 0, samples: 0)
            entry.samples += 1
            let grew = delta > entry.maxObservedDelta
            if grew { entry.maxObservedDelta = delta }
            entries[key.description] = entry
            return (grew, entries)
        }
        if grew, let persist, let data = try? JSONEncoder().encode(snapshot) { persist(data) }
        return delta > estimate.peakBytes
    }

    public func snapshot() -> [String: Entry] {
        entries.withLock { $0 }
    }

    /// The seed of a heavy job kind (``ResourceEstimate/seed(_:pixels:budget:)``).
    public static func seed(_ kind: HeavyJobKind, pixels: Int, budget: AdmissionBudget = .standard) -> ResourceEstimate {
        ResourceEstimate.seed(kind, pixels: pixels, budget: budget)
    }

    /// S06's export estimate (hook G) as a scheduling seed.
    public static func exportSeed(_ descriptor: ExportItemDescriptor) -> ResourceEstimate {
        ResourceEstimate.exportSeed(descriptor)
    }
}

/// The admission fit test (S07 brief 2.4, with the recorded deviation on the margin):
///
///     fits ⇔ footprint + resident + scratch + reserve.interactive ≤ budget − admissionMargin
///
/// where `budget` is 3 GiB, or 5 GiB for one export item (ADR-079 item 2: the item holds the one
/// heavy lease, so no other heavy work runs beside it),
///
/// and, for `nearby.prefetch` and `bulk.previewBuild`, also `footprint ≤ normal-edit target`
/// (docs/07: 2 GB), so background work never pushes an edit session past its target. Interactive
/// classes always "fit" here: the S04 sequence inside the job (evict unleased surfaces and the
/// texture pool, re-read, refuse below the 512 MiB margin) keeps deciding them, unchanged.
public struct ResourceGovernor: Sendable, Hashable {
    public enum Verdict: Sendable, Hashable {
        case fits
        case noFit(needBytes: Int, limitBytes: Int)
        case aboveNormalEditTarget(footprintBytes: Int)

        public var fits: Bool { self == .fits }
    }

    public let budget: AdmissionBudget

    public init(budget: AdmissionBudget = .standard) {
        self.budget = budget
    }

    public func verdict(_ descriptor: HeavyJobDescriptor, footprint: Int) -> Verdict {
        if descriptor.jobClass.isInteractive { return .fits }
        if descriptor.jobClass.isBackground, footprint > budget.normalEditTargetBytes {
            return .aboveNormalEditTarget(footprintBytes: footprint)
        }
        let fit = budget.nonInteractiveFit(footprint: footprint, peakBytes: descriptor.estimate.peakBytes, jobClass: descriptor.jobClass)
        return fit.fits ? .fits : .noFit(needBytes: fit.needBytes, limitBytes: fit.limitBytes)
    }
}
