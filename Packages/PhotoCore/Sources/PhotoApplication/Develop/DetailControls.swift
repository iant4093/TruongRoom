import Foundation
import PhotoDomain

/// The honest texts of the Detail panel (S13; documents 28 and 33; ADR-053 item 1, ADR-058
/// items 1 and 3, ADR-060 item 2). Nothing here says "AI" or "Denoise": the noise reduction is the
/// provider's conventional one (ML denoise is a different slice).
public enum DetailStatusText {
    public static let panelTitle = "Detail"
    public static let sharpeningTitle = "Sharpening"
    public static let noiseReductionTitle = "Noise Reduction"

    /// The hint under the panel at fit (brief section 7).
    public static let fitHint = "Zoom to 100% to judge sharpening and noise reduction"

    /// ADR-058 item 1, stated in the Amount row's help and under the Sharpening rows, not hidden:
    /// our sharpening is added to Apple's, and Apple's is absent at fit scale.
    public static let sharpeningNote = "Added on top of Apple's built-in RAW sharpening, which appears at 100% and in exports but not in the fit view."

    /// The note under the Noise Reduction rows.
    public static let noiseReductionNote = "Apple's RAW noise reduction (conventional). Luminance 0 is Apple's default for the photo, not none. Detail and Smoothness are not available yet."

    /// The rows' reason before the photo is inspected (the decoder is not known yet).
    public static let inspecting = "Inspecting the RAW… noise reduction is available in a moment"

    /// The coverage details line about sharpening.
    public static let sharpeningCoverage = "Sharpening: the Sharpening rows add to Apple's built-in RAW sharpening (sharpnessAmount above), which appears at 100% and in exports, not in the fit view"

    /// The coverage details line about noise reduction for one inspected photo.
    /// `renderingDecoder`: the decoder that renders the photo (the recipe's pin; nil when unpinned).
    public static func noiseReductionCoverage(_ inspection: RawInspection, renderingDecoder: String? = nil) -> String {
        let decoder = renderingDecoder ?? inspection.readBackDecoderVersion
        let luminance = inspection.noiseReductionSupport(.luminance, renderingDecoder: decoder)
        let color = inspection.noiseReductionSupport(.color, renderingDecoder: decoder)
        guard color.isSupported || luminance.isSupported else {
            return "Noise reduction: " + (color.reason ?? NoiseReductionSupport.notRawReason)
        }
        let luminanceText = luminance.isSupported
            ? "Luminance overrides luminanceNoiseReductionAmount (decoder \(decoder))"
            : "Luminance is unavailable for this photo (decoder \(decoder); decoder 8 only)"
        return "Noise reduction: Color and Luminance Contrast override colorNoiseReductionAmount and contrastAmount; \(luminanceText); 0…100 mapped from each control's default above"
    }

    /// The tooltip of an enabled sharpening row (what Option shows on it).
    public static func sharpenToolTip(_ field: SharpenField) -> String {
        let steps = field == .radius
            ? "Drag, or use ←/→ (0.5 px; Shift 0.1 px)."
            : "Drag, or use ←/→ (Shift for steps of 1)."
        let option: String
        switch field.diagnosticView {
        case .amount: option = "Hold Option for a monochrome view of the sharpened photo."
        case .response: option = "Hold Option to see what the sharpening adds (gray is unchanged)."
        case .mask: option = "Hold Option to see the mask: white is sharpened, black is protected."
        }
        let extra = field == .amount ? " " + sharpeningNote : ""
        return "\(steps) \(option) Double-click the label or thumb to reset.\(extra)"
    }

    /// The tooltip of an enabled noise reduction row (no Option view: document 28 lists none).
    public static func noiseReductionToolTip(_ field: NoiseReductionField) -> String {
        let meaning: String
        switch field {
        case .luminance: meaning = " 0 is Apple's default for this photo; higher values reduce more luminance noise."
        case .luminanceContrast: meaning = " 0 is Apple's default; higher values keep more local contrast."
        case .color: meaning = " 25 is Apple's default for this photo; lower values reduce less color noise, higher values more."
        case .luminanceDetail, .colorDetail, .colorSmoothness: meaning = ""
        }
        return "Drag, or use ←/→ (Shift for steps of 1).\(meaning) The photo is decoded again for each value. Double-click the label or thumb to reset."
    }

    /// The label over the canvas while a sharpening view is shown (document 28): the view, the
    /// Amount-0 note when it applies, and the reduced-resolution note at fit.
    public static func diagnosticLabel(_ view: SharpenDiagnosticView, zoom: ZoomLevel, amount: Int) -> String {
        var parts = [view.label]
        if amount == 0 { parts.append(SharpenDiagnosticView.amountZeroNote) }
        if zoom == .fit { parts.append(SharpenDiagnosticView.reducedResolutionNote) }
        return parts.joined(separator: " · ")
    }

    /// The label over a 100 % frame whose sharpening mask threshold is still the fit estimate.
    public static let maskRefining = "Updating the sharpening mask…"
    /// The same when the whole frame cannot be analysed here (a photo too large for a whole
    /// full-resolution surface): the estimate stays, and says so.
    public static let maskEstimated = "Sharpening mask estimated from the fit preview at 100% for this photo size"
}

/// What the Detail panel shows for one noise-reduction row and one photo.
public enum NoiseReductionRowState: Sendable, Hashable {
    /// The row is not implemented in this build (permanent, with the reason).
    case unavailable(reason: String)
    /// The row cannot be used for this photo (no photo, not inspected yet, the decoder rule).
    case disabledForPhoto(reason: String)
    case enabled

    /// - No photo: disabled, "Open a photo…".
    /// - Not inspected yet: disabled, ``DetailStatusText/inspecting``.
    /// - Else the provider's own answer for the field with the decoder that renders the photo
    ///   (``RawInspection/noiseReductionSupport(_:renderingDecoder:)``; nil: unpinned).
    public static func resolve(_ field: NoiseReductionField, hasPhoto: Bool, inspection: RawInspection?,
                               renderingDecoder: String? = nil) -> NoiseReductionRowState {
        if let reason = field.unavailableReason { return .unavailable(reason: reason) }
        guard hasPhoto else { return .disabledForPhoto(reason: "Open a photo to adjust noise reduction") }
        guard let inspection else { return .disabledForPhoto(reason: DetailStatusText.inspecting) }
        if let reason = inspection.noiseReductionSupport(field, renderingDecoder: renderingDecoder).reason {
            return .disabledForPhoto(reason: reason)
        }
        return .enabled
    }

    public var reason: String? {
        switch self {
        case .unavailable(let reason), .disabledForPhoto(let reason): reason
        case .enabled: nil
        }
    }
}
