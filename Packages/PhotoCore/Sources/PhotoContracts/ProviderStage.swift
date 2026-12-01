import Foundation
import PhotoDomain

/// Whether a render belongs to a live gesture on a provider-stage control (S08: Temperature and
/// Tint; S13: provider noise reduction).
public enum RenderInteraction: String, Sendable, Hashable {
    /// The accurate render: it needs the materialized surface of the request's provider
    /// overrides and fails (transient) when that surface does not exist.
    case settled
    /// A drag tick on a provider-stage control. When the exact fit surface of the request's
    /// overrides is not materialized, the renderer answers with the drag-preview path
    /// (``ProviderDragStrategy``) instead of failing; when it is, with the accurate render.
    case providerDrag
}

/// **The one strategy type of the provider drag preview** (E-WB-DRAG, the Q01 white-balance
/// drag-path experiment; `TestWork/S08-S09-prep/q01-wb-drag-experiment.md`).
///
/// Temperature and Tint are provider controls, so every drag tick invalidates the materialized
/// decode. What the canvas shows during the drag is decided by that experiment, which needs the
/// heavy lease and **has not run**. This build implements the accepted arm **A2** (an exact
/// provider render at half the canvas linear resolution, upsampled on present, replaced by the
/// exact fit render when the drag ends; C-5, document 04: approximate resolution, never color).
///
/// Callers never name an arm: the render engine reads its configuration's strategy, and a drag
/// request only says `interaction: .providerDrag`. Swapping the arm in phase 2 is one value
/// (``selected``), or `-TRProviderDragArm <A|A2|A2d>` under the UI-test guard for the measurement.
///
/// The color-approximation arms (B1/B2) are not here: they need their own passing color
/// thresholds (C1–C4) and a declared white source before any code exists; a B arm would be a new
/// case of ``Arm`` and one more branch in the engine's drag path, with no caller change.
public struct ProviderDragStrategy: Sendable, Hashable, CustomStringConvertible {
    public enum Arm: String, Sendable, Hashable, CaseIterable {
        /// Arm A: an exact provider render at the canvas resolution per coalesced tick.
        case exactCanvas = "A"
        /// Arm A2: the same at half the canvas linear resolution.
        case exactHalfCanvas = "A2"
        /// Arm A2d: A2 with the provider's draft mode.
        case exactHalfCanvasDraft = "A2d"
    }

    public let arm: Arm

    public init(arm: Arm) {
        self.arm = arm
    }

    /// The arm this build ships until E-WB-DRAG decides (accepted: A2).
    public static let selected = ProviderDragStrategy(arm: .exactHalfCanvas)

    /// The canvas linear resolution is divided by this.
    public var linearDivisor: Int { arm == .exactCanvas ? 1 : 2 }

    public var draftMode: Bool { arm == .exactHalfCanvasDraft }

    /// Every drag-preview frame is a resolution approximation of the accurate fit render (also
    /// arm A: it is not the materialized 2560 px surface), so the exact frame always replaces it.
    public var approximation: FrameApproximation { .scale }

    /// The provider scale factor of a drag frame: the fit frame's long edge on the canvas over
    /// the divisor, relative to the native long edge, never above 1 and never below 64 px.
    public func scale(canvasLongEdge: Int, nativeLongEdge: Int) -> Double {
        guard nativeLongEdge > 0 else { return 1 }
        let target = max(64, canvasLongEdge / linearDivisor)
        return min(1, Double(target) / Double(nativeLongEdge))
    }

    /// The label a drag frame carries (`PresentationFrame.approximation`).
    public var frameLabel: String {
        switch arm {
        case .exactCanvas: "provider drag preview (exact color, canvas resolution; refined when the drag ends)"
        case .exactHalfCanvas: "provider drag preview (exact color, half the canvas resolution; refined when the drag ends)"
        case .exactHalfCanvasDraft: "provider drag preview (draft decode, half the canvas resolution; refined when the drag ends)"
        }
    }

    public var description: String { arm.rawValue }

    // MARK: The predeclared E-WB-DRAG thresholds (q01-wb-drag-experiment.md section 5; never changed after a run)

    /// L1: input-to-frame p95 < 50 ms (docs/07:19).
    public static let inputToFrameP95BudgetMilliseconds = 50.0
    /// L2: image-update interval p95 ≤ 33.3 ms (≥ 30 fps image updates, docs/07:19).
    public static let imageUpdateIntervalP95BudgetMilliseconds = 33.3
    /// L3: peak footprint ≤ 3 GiB (hard, docs/26:68).
    public static let peakFootprintBudgetBytes = 3 << 30
    /// L4: gesture-end refinement p95 ≤ 1.5 s (docs/07:18).
    public static let refinementP95BudgetSeconds = 1.5
}

/// Why a white-balance pick was refused (operator sheet 1.3). No edit is made.
public enum WhiteBalancePickRejection: String, Sendable, Hashable, CaseIterable {
    /// A sample of the patch lies in the provider-clip plateau.
    case clipped
    /// The patch's luminance is below 0.18·2⁻⁷.
    case tooDark
    /// The point is not on the photo.
    case outsideImage

    /// The message shown under the white-balance rows.
    public var message: String {
        switch self {
        case .clipped: "Can't set white balance from a clipped area"
        case .tooDark: "Too dark to measure"
        case .outsideImage: "Click on the photo to set the white balance"
        }
    }
}

/// The patch the picker measured: 5×5 source pixels around the picked point, area-weighted on
/// the materialized fit surface of the current decode (linear Rec.2020, before our graph; the
/// provider's own tone rendering is in it, C-10).
public struct WhiteBalancePatch: Sendable, Hashable, Encodable {
    /// The patch center in oriented full-resolution pixels.
    public let centerX: Int
    public let centerY: Int
    /// The area-weighted mean (R, G, B).
    public let mean: [Double]
    /// Rec.2020 luminance of the mean.
    public let luminance: Double
    /// Surface samples the patch touched, and how many of them lie in the clip plateau.
    public let samples: Int
    public let clippedSamples: Int

    public init(centerX: Int, centerY: Int, mean: [Double], luminance: Double, samples: Int, clippedSamples: Int) {
        self.centerX = centerX
        self.centerY = centerY
        self.mean = mean
        self.luminance = luminance
        self.samples = samples
        self.clippedSamples = clippedSamples
    }
}

/// The result of one pick (operator sheet 1.3, candidate P1: the provider's `neutralLocation`).
public enum WhiteBalancePick: Sendable, Hashable {
    /// The provider's neutral for the picked patch, as read back (floats on the provider's
    /// scale; the caller rounds and clamps, and says so when it clamped).
    case neutral(temperature: Double, tint: Double, patch: WhiteBalancePatch)
    case rejected(WhiteBalancePickRejection, patch: WhiteBalancePatch?)
}

extension WhiteBalanceSetting {
    /// The setting a pick stores: `custom` with both numbers rounded half away from zero and
    /// clamped to the ranges; `clamped` is true when a range end was hit ("White balance limit
    /// reached", operator sheet 1.3 rule c).
    public static func fromPick(temperature: Double, tint: Double) -> (setting: WhiteBalanceSetting, clamped: Bool) {
        let roundedTemperature = temperature.rounded(.toNearestOrAwayFromZero)
        let roundedTint = tint.rounded(.toNearestOrAwayFromZero)
        let kelvin = Int(max(-1e9, min(1e9, roundedTemperature.isFinite ? roundedTemperature : 0)))
        let tintValue = Int(max(-1e9, min(1e9, roundedTint.isFinite ? roundedTint : 0)))
        let setting = WhiteBalanceSetting.clamping(mode: .custom, temperature: kelvin, tint: tintValue)
        return (setting, setting.temperature != kelvin || setting.tint != tintValue)
    }

    /// The note of a pick that hit a range end.
    public static let limitReachedNote = "White balance limit reached"
}
