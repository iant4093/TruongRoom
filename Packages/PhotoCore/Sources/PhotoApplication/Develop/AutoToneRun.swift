import Foundation
import PhotoDomain

/// What an Auto Tone analysis (S09, OP-AUTO-1) started from, and whether its result may still be
/// applied when it completes (B1-A review item 1; C-8): the same open of the same photo, no slider
/// gesture running, the same provider overrides (white balance, provider noise reduction) and the
/// same camera look / profile (S18a: the analysis runs after the shown look; Lightroom computes Auto
/// on the current settings, orchestrator decision on lease 12) as when it started. Anything else
/// drops the result; nothing is applied to another photo, white balance or look.
public struct AutoToneRun: Sendable, Hashable {
    public let openSerial: Int
    public let variant: VariantID
    public let overrides: ProviderOverrides
    public let look: CameraLookValues

    /// Why a completed analysis is not applied (the ledger's `autoToneDropped` reason).
    public enum DropReason: String, Sendable {
        case photoOrGesture
        case providerOverridesChanged
        case cameraLookChanged
    }

    public init(openSerial: Int, variant: VariantID, overrides: ProviderOverrides, look: CameraLookValues) {
        self.openSerial = openSerial
        self.variant = variant
        self.overrides = overrides
        self.look = look
    }

    /// nil when the result may be applied now, else why not.
    public func dropReason(openSerial: Int, activeVariant: VariantID?, gestureActive: Bool, overrides: ProviderOverrides,
                           look: CameraLookValues) -> DropReason? {
        guard openSerial == self.openSerial, activeVariant == variant, !gestureActive else { return .photoOrGesture }
        if overrides != self.overrides { return .providerOverridesChanged }
        if look != self.look { return .cameraLookChanged }
        return nil
    }

    public func accepts(openSerial: Int, activeVariant: VariantID?, gestureActive: Bool, overrides: ProviderOverrides,
                        look: CameraLookValues) -> Bool {
        dropReason(openSerial: openSerial, activeVariant: activeVariant, gestureActive: gestureActive, overrides: overrides, look: look) == nil
    }
}
