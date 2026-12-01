import Foundation
import PhotoDomain
import Testing

/// S09b (ADR-063 item 1): the refine-on-settle policy is one small value: the candidate tiers
/// (full → 2× → the fast frame stays) and the rules that skip a tier. Nothing in it is a
/// measured threshold; the time budgets are empty until phase 2 measures.
@Suite("S09b domain: fit-refine tiers, policy and the refined-frame key")
struct S09bFitRefinePolicyTests {
    static let r7 = FitRefineFacts(fullWidth: 6960, fullHeight: 4640, fitLongEdge: 2560)
    /// A 45.4 MP body: 8256 × 5504.
    static let large = FitRefineFacts(fullWidth: 8256, fullHeight: 5504, fitLongEdge: 2560)
    /// A file no larger than the fit surface.
    static let small = FitRefineFacts(fullWidth: 2048, fullHeight: 1365, fitLongEdge: 2048)

    @Test("Tiers: fast < fit2x < full; only full is accurate; fast and fit2x carry an approximation tag")
    func tiers() {
        #expect(RenderTier.allCases.sorted() == [.fast, .fit2x, .full])
        #expect(RenderTier.fast < .fit2x && RenderTier.fit2x < .full)
        #expect(!RenderTier.fast.isRefined && RenderTier.fit2x.isRefined && RenderTier.full.isRefined)
        #expect(!RenderTier.fast.isAccurate && !RenderTier.fit2x.isAccurate && RenderTier.full.isAccurate)
        #expect(RenderTier.full.fitApproximation == nil)
        #expect(RenderTier.fast.fitApproximation?.isEmpty == false && RenderTier.fit2x.fitApproximation?.isEmpty == false)
        #expect(RenderTier.fast.fitApproximation != RenderTier.fit2x.fitApproximation)
        #expect(RenderTier.fast.rawValue == "fast" && RenderTier.fit2x.rawValue == "fit2x" && RenderTier.full.rawValue == "full")
        for tier in RenderTier.allCases {
            #expect(tier.fitApproximation?.localizedCaseInsensitiveContains("lightroom") != true)
        }
    }

    @Test("The seed policy: full, then 2×; no time budget and no time seed, so nothing is skipped for time")
    func seedPolicy() {
        let policy = FitRefinePolicy.seed
        #expect(policy.isEnabled && policy.candidates == [.full, .fit2x])
        #expect(policy.timeBudgetSeconds.isEmpty && policy.seedSecondsPerMegapixel.isEmpty, "unmeasured: no number is a threshold")
        #expect(policy.fullSurfaceAdmissionBytes == 300_000_000 && policy.fit2xFactor == 2 && policy.retainFullSurface)
        #expect(policy.estimatedSeconds(.full, facts: Self.r7) == nil)
        // Candidates are normalized: finest first, each once, never the fast tier.
        let messy = FitRefinePolicy(candidates: [.fast, .fit2x, .full, .fit2x])
        #expect(messy.candidates == [.full, .fit2x])
        #expect(FitRefinePolicy(candidates: [.fit2x]).candidates == [.fit2x])
        #expect(FitRefinePolicy(candidates: []).plan(Self.r7).isEmpty)
        #expect(FitRefinePolicy(fit2xFactor: 1).fit2xFactor == 2, "a factor below 2 is no refinement")
    }

    @Test("The S04 size rule: the R7 (258 MB) is admitted at full resolution; a 45 MP body (363 MB) falls back to 2×")
    func sizeClass() {
        let policy = FitRefinePolicy.seed
        #expect(Self.r7.fullWidth * Self.r7.fullHeight * 8 == 258_355_200)
        #expect(policy.skip(.full, facts: Self.r7) == nil && policy.plan(Self.r7) == [.full, .fit2x])
        #expect(Self.large.fullWidth * Self.large.fullHeight * 8 > 300_000_000)
        #expect(policy.skip(.full, facts: Self.large) == .sizeClassNotAdmitted)
        #expect(policy.plan(Self.large) == [.fit2x], "the finest admitted tier")
        // A file within the fit surface: a 2× decode adds nothing; full still gives the export resampler.
        #expect(policy.skip(.fit2x, facts: Self.small) == .notFiner && policy.plan(Self.small) == [.full])
        // The rule is exactly the byte count.
        let edge = FitRefinePolicy(fullSurfaceAdmissionBytes: 258_355_200)
        #expect(edge.skip(.full, facts: Self.r7) == nil)
        #expect(FitRefinePolicy(fullSurfaceAdmissionBytes: 258_355_199).skip(.full, facts: Self.r7) == .sizeClassNotAdmitted)
    }

    @Test("Megapixels per tier: full is the image; 2× is twice the fit long edge, never above the image")
    func megapixels() {
        let policy = FitRefinePolicy.seed
        #expect(abs(policy.megapixels(.full, facts: Self.r7) - 32.2944) < 1e-9)
        let scale = 5120.0 / 6960.0
        #expect(abs(policy.megapixels(.fit2x, facts: Self.r7) - 32.2944 * scale * scale) < 1e-9)
        #expect(abs(policy.megapixels(.fast, facts: Self.r7) - 32.2944 * (2560.0 / 6960.0) * (2560.0 / 6960.0)) < 1e-9)
        #expect(policy.megapixels(.fit2x, facts: Self.small) == policy.megapixels(.full, facts: Self.small))
    }

    @Test("Time budgets are policy seeds: a tier is skipped only when a budget is set and an estimate (observed, else seeded) exceeds it")
    func timeBudget() {
        var policy = FitRefinePolicy(timeBudgetSeconds: [.full: 2.0])
        // No estimate yet: the budget cannot skip a first attempt.
        #expect(policy.skip(.full, facts: Self.r7) == nil)
        // A seeded rate: 0.1 s per megapixel → 3.2 s for the R7 → over the 2 s budget.
        policy.seedSecondsPerMegapixel = [.full: 0.1]
        #expect(abs((policy.estimatedSeconds(.full, facts: Self.r7) ?? 0) - 3.22944) < 1e-9)
        #expect(policy.skip(.full, facts: Self.r7) == .timeBudget && policy.plan(Self.r7) == [.fit2x])
        // An observation of this session replaces the seed.
        var observed = Self.r7
        observed.observedSecondsPerMegapixel = [.full: 0.03]
        #expect(policy.skip(.full, facts: observed) == nil && policy.plan(observed) == [.full, .fit2x])
        observed.observedSecondsPerMegapixel = [.full: 0.5]
        #expect(policy.skip(.full, facts: observed) == .timeBudget)
        // A budget on the 2× tier leaves nothing: the fast frame stays.
        policy.timeBudgetSeconds[.fit2x] = 0.01
        policy.seedSecondsPerMegapixel[.fit2x] = 1
        #expect(policy.plan(Self.r7).isEmpty)
    }

    @Test("Disabled: no tier is attempted; a tier that is not a candidate is never attempted")
    func disabled() {
        #expect(FitRefinePolicy.disabled.plan(Self.r7).isEmpty)
        #expect(FitRefinePolicy.disabled.skip(.full, facts: Self.r7) == .disabled)
        #expect(FitRefinePolicy(candidates: [.fit2x]).skip(.full, facts: Self.r7) == .disabled)
        #expect(FitRefinePolicy.seed.skip(.fast, facts: Self.r7) == .disabled, "fast is the floor, not a refinement")
    }

    @Test("Key separation: recipe, graph version, kernel version, frame size, tier, decode and source each give another refined frame")
    func keySeparation() throws {
        func digest(_ byte: UInt8) throws -> SHA256Digest { try SHA256Digest(bytes: [UInt8](repeating: byte, count: 32)) }
        let base = RefinedFrameKey(sourceHash: try digest(1), orientation: 1, configHash: try digest(2), recipeHash: try digest(3),
                                   graphVersion: 3, kernelVersion: 3, width: 2000, height: 1333, tier: .full)
        let variants: [RefinedFrameKey] = [
            RefinedFrameKey(sourceHash: try digest(9), orientation: 1, configHash: try digest(2), recipeHash: try digest(3), graphVersion: 3, kernelVersion: 3,
                            width: 2000, height: 1333, tier: .full),
            RefinedFrameKey(sourceHash: try digest(1), orientation: 6, configHash: try digest(2), recipeHash: try digest(3), graphVersion: 3, kernelVersion: 3,
                            width: 2000, height: 1333, tier: .full),
            RefinedFrameKey(sourceHash: try digest(1), orientation: 1, configHash: try digest(9), recipeHash: try digest(3), graphVersion: 3, kernelVersion: 3,
                            width: 2000, height: 1333, tier: .full),
            RefinedFrameKey(sourceHash: try digest(1), orientation: 1, configHash: try digest(2), recipeHash: try digest(9), graphVersion: 3, kernelVersion: 3,
                            width: 2000, height: 1333, tier: .full),
            RefinedFrameKey(sourceHash: try digest(1), orientation: 1, configHash: try digest(2), recipeHash: try digest(3), graphVersion: 4, kernelVersion: 3,
                            width: 2000, height: 1333, tier: .full),
            RefinedFrameKey(sourceHash: try digest(1), orientation: 1, configHash: try digest(2), recipeHash: try digest(3), graphVersion: 3, kernelVersion: 3,
                            width: 2001, height: 1333, tier: .full),
            RefinedFrameKey(sourceHash: try digest(1), orientation: 1, configHash: try digest(2), recipeHash: try digest(3), graphVersion: 3, kernelVersion: 3,
                            width: 2000, height: 1334, tier: .full),
            RefinedFrameKey(sourceHash: try digest(1), orientation: 1, configHash: try digest(2), recipeHash: try digest(3), graphVersion: 3,
                            kernelVersion: 4, width: 2000, height: 1333, tier: .full),
            base.with(tier: .fit2x),
        ]
        var seen: Set<RefinedFrameKey> = [base]
        for key in variants {
            #expect(key != base)
            #expect(seen.insert(key).inserted)
        }
        #expect(base.with(tier: .full) == base && base.with(tier: .fit2x).with(tier: .full) == base)
        #expect(base.with(tier: .fit2x).tier == .fit2x && base.with(tier: .fit2x).recipeHash == base.recipeHash)
    }

    @Test("The report encodes for the ledger: the tier that ended on screen and every attempt with its outcome")
    func reportEncoding() throws {
        let report = FitRefineReport(
            tier: .fit2x,
            attempts: [FitRefineAttempt(tier: .full, outcome: "skipped:sizeClassNotAdmitted"),
                       FitRefineAttempt(tier: .fit2x, outcome: "rendered", seconds: 0.75)],
            seconds: 0.8, width: 2000, height: 1333, bands: 7, footprintBytes: 1_000_000
        )
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any]
        #expect(object?["tier"] as? String == "fit2x" && object?["bands"] as? Int == 7)
        let attempts = object?["attempts"] as? [[String: Any]]
        #expect(attempts?.map { $0["tier"] as? String } == ["full", "fit2x"])
        #expect(attempts?.first?["outcome"] as? String == "skipped:sizeClassNotAdmitted" && attempts?.first?["seconds"] == nil)
        #expect(FitRefineSkip.sizeClassNotAdmitted.rawValue == "sizeClassNotAdmitted" && FitRefineSkip.timeBudget.rawValue == "timeBudget")
    }
}
