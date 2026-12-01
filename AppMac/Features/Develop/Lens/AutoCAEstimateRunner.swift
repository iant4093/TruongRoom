import Foundation
import PhotoContracts
import PhotoDomain

/// S17c: asks the renderer for the active photo's automatic lateral-CA estimate when Develop opens
/// it with Remove Chromatic Aberration on and nothing stored yet (S17 brief section 6: "on Develop
/// open, the utility lane, cancellable"; never a background job over the library).
///
/// With the ring-tile arm selected (``AutoCAArm/selected``, provisional until E-CA), the fit-scale
/// arm runs first (the fit surface is in memory, so it is cheap): its frame is labelled
/// `autoCAFitEstimate`. The selected arm follows at the active full-resolution class (``priority(selected:)``).
/// Each result is handed to Develop, which stores the selected arm's numbers for the photo's next
/// commit and asks for the frame again. Changing photos cancels the run (between tiles).
@MainActor
final class AutoCAEstimateRunner {
    enum Event {
        /// One arm finished for the photo (`selected`: it is the arm the recipe will store).
        case estimated(VariantID, AutoCAEstimate, selected: Bool)
        case failed(VariantID, AutoCAArm, PhotoError)
    }

    private var task: Task<Void, Never>?
    private(set) var variant: VariantID?
    /// ADR-131: the `caAuto` version the run estimates for (the pending operation's own).
    private(set) var version: Int?

    var isRunning: Bool { task != nil }

    /// Starts (or keeps) the run for `variant`. A run for another photo is cancelled first.
    func begin(variant: VariantID, source: RawSourceHandle, version: Int, service: any DevelopRenderService, onEvent: @escaping (Event) -> Void) {
        if self.variant == variant, self.version == version, task != nil { return }
        cancel()
        self.variant = variant
        self.version = version
        task = Task { [weak self] in
            let arms: [AutoCAArm] = AutoCAArm.selected == .ringTiles ? [.fitScale, .ringTiles] : [AutoCAArm.selected]
            for arm in arms {
                if Task.isCancelled { break }
                let selected = arm == AutoCAArm.selected
                // A stored estimate of the selected arm makes the fast arm pointless.
                if !selected, service.cachedAutoCAEstimate(for: source, version: version) != nil { continue }
                do {
                    let estimate = try await service.estimateAutoCA(source, arm: arm, version: version, priority: Self.priority(selected: selected))
                    guard !Task.isCancelled else { break }
                    onEvent(.estimated(variant, estimate, selected: selected))
                } catch {
                    guard !Task.isCancelled else { break }
                    let typed = (error as Any) as? PhotoError ?? PhotoError(.resourceUnavailable, safeDiagnostic: "the estimate failed")
                    onEvent(.failed(variant, arm, typed))
                    if typed.code == .cancelled { break }
                }
            }
            guard let self, self.variant == variant else { return }
            self.task = nil
        }
    }

    /// ADR-129 (S17b test01): the active photo's arms run at interactive classes, never `.prefetch`. S07's scheduler
    /// drops a `nearby.prefetch` job before it starts whenever the footprint is above the normal-edit target (2.0086 GB
    /// against 2.0 GB in the campaign); the drop reached this runner as a cancellation and the estimate stayed
    /// "estimating" forever. The selected (ring-tile) arm reads full-resolution tiles of the photo being edited, so it
    /// takes the active full-resolution class; the in-job admission (evict, then refuse below the margin) still bounds it.
    nonisolated static func priority(selected: Bool) -> DecodePriority { selected ? .activeFull : .activeFit }

    func cancel() {
        task?.cancel()
        task = nil
        variant = nil
        version = nil
    }
}
