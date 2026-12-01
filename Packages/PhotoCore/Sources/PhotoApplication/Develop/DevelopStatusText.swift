import Foundation
import PhotoDomain

/// The honest labels of the Develop workspace (S04 brief sections 2.6, 6; document 11 tiers).
/// No per-model Tier B claim is made while Q13 is partial; the R7 is "Tier A camera —
/// qualification incomplete"; every label ends with the coverage caveat.
public enum DevelopStatusText {
    public static let coverageCaveat = "Camera/profile coverage incomplete (engineering alpha)"
    /// Save states (S05; documents 12/26/33): `Saved` only after a durable acknowledgement and
    /// with nothing pending or failed; `Saving…` while a gesture is active or anything is
    /// pending; `Save failed` with a persistent banner. Before any edit in this session:
    /// "Nothing to save".
    public static let nothingToSave = "Nothing to save"
    public static let saved = "Saved"
    public static let saving = "Saving…"
    public static let savingWaitingForDisk = "Saving… waiting for disk"
    public static let saveFailed = "Save failed"
    /// Kept for the S04 label tests: Develop's line before any edit.
    public static let noEdits = "No edits"
    public static let cameraPreview = "Camera preview — not the RAW rendering"
    public static let cachedPreview = "Cached preview"
    public static let updatingFull = "Updating 100%…"
    public static let updatingPreview = "Updating preview"
    /// The photo's grid thumbnail is shown scaled up while its own preview and render load
    /// (Lightroom's "Loading…"; orchestrator 2026-11-02).
    public static let loadingFromThumbnail = "Loading…"
    public static let diagnosticLabel = "SDR highlight clipping"
    /// S09: Blacks and Shadows.
    public static let shadowDiagnosticLabel = "SDR shadow clipping"
    /// S09b (ADR-063 item 1): the fit view's honest state. The fast frame and the 2× frame are
    /// approximations and say so; the frame refined from full resolution carries no label.
    public static let fastPreview = "Fast preview (approximate)"
    public static let fastPreviewRefining = "Fast preview — refining…"
    public static let finerPreview = "Finer preview (approximate)"

    /// The fit view's label for the tier on screen; "" for the accurate (`full`) tier.
    public static func fitTierLabel(_ tier: RenderTier, refining: Bool) -> String {
        switch tier {
        case .fast: refining ? fastPreviewRefining : fastPreview
        case .fit2x: finerPreview
        case .full: ""
        }
    }

    /// S09: the histogram's domain (document 04: the label states it).
    public static let histogramDomain = "SDR output (sRGB)"
    public static let histogramPending = "Histogram: open a photo"
    /// S09b: the plain statement under the tone rows. It names what the controls are; it claims
    /// nothing about another application's rendering.
    public static let toneMethodNote = "Highlights and Shadows adjust the whole tone range (one curve for the photo)."
    /// S08: the coverage line's white-balance part (operator sheet 1.2: Apple's scale, no
    /// Lightroom equivalence claimed).
    public static let whiteBalanceCoverage = "White balance: Apple RAW neutral (Kelvin/tint on Apple's scale)"
    /// S08: the preview label while the canvas shows the drag preview, or the last frame while
    /// the exact frame of a new white balance decodes (A2: "Updating…"; docs/27:24).
    public static let updatingWhiteBalance = "Updating…"
    /// ADR-091 item 3: the preview label while the photo's decode waits for memory on the heavy lane.
    public static let waitingForMemory = "Waiting for memory…"

    /// ADR-091 item 3: the coverage line of a photo whose decode failed for TruongRoom's own memory
    /// limit (never "close other apps": other processes' memory is not counted). `retryArmed`: the
    /// one automatic re-open will come when pressure is back to normal; otherwise the text promises
    /// nothing and says to open the photo again.
    public static func memoryLimitText(budgetBytes: Int, footprintBytes: Int, retryArmed: Bool) -> String {
        let gib = { (bytes: Int) in String(format: "%.1f", Double(bytes) / 1_073_741_824) }
        let limit = "TruongRoom's own memory limit for editing (\(gib(budgetBytes)) GB; \(gib(footprintBytes)) GB in use)"
        guard retryArmed else {
            return "Not rendered: \(limit) was reached — open the photo again to retry"
        }
        return "Not rendered: this photo did not fit \(limit) after waiting. Develop tries again once when memory pressure is back "
            + "to normal; opening the photo again also retries"
    }

    /// S08: the rows' reason before the photo is inspected (the As-Shot values are not known yet).
    public static let whiteBalanceInspecting = "Inspecting the RAW… white balance is available in a moment"

    /// "macOS 27.0.1".
    public static var osVersionText: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion)" + (version.patchVersion > 0 ? ".\(version.patchVersion)" : "")
    }

    public static var unsupportedPreview: String {
        "Camera preview — this RAW can't be decoded by \(osVersionText) (unsupported)"
    }

    /// The recipe operations of `record`'s head that `inspection`'s decoder cannot apply (S08
    /// review): the same one decision as the decode (`ProviderOverrides.Control.decision`), so the
    /// line names what was refused even when the failure reached Develop as a state without its
    /// error. Empty when either is unknown or nothing is refused.
    public static func refusedOperations(inspection: SourceInspection?, record: DevelopSourceRecord?) -> [RecipeOperationKind] {
        guard let raw = inspection?.inspection, let recipe = record?.recipe else { return [] }
        let decoder = raw.renderingDecoder(for: recipe.providerConfig)
        let refused = recipe.values.providerOverrides.controls.filter { !raw.supports($0, renderingDecoder: decoder) }
        return Array(Set(refused.map(\.operation))).sorted()
    }

    /// What the coverage line says about one refused operation (its `id` in recipe bytes).
    static func refusedOperationText(_ operation: String) -> String? {
        switch RecipeOperationKind(rawValue: operation) {
        case .whiteBalance?: "white balance: this file's decoder offers no kelvin white balance"
        case .noiseReduction?: "noise reduction that this file's decoder does not offer"
        default: nil
        }
    }

    /// The persistent line under the canvas (accessibility id `develop.coverage`).
    ///
    /// `look` (S18b) is what this copy can do with the head's camera look; nil means Apple native
    /// (a caller without a look catalog). A look this copy does not have is said first, whatever
    /// the render state: the photo is not rendered and is never described as Apple native.
    /// `refusedOperation`: the operation a failed render named (`PhotoError.refusedOperation`).
    /// `memoryFailure` (ADR-091): the error of a decode refused for TruongRoom's memory limit;
    /// `memoryRetryArmed`: Develop's one re-open of it is armed (``MemoryFailureReopen``).
    ///
    /// `lens`: what the photo's own edit applies (``LensStatusText/coverageLinePart(_:profile:)``);
    /// it replaces the decoder's lens statement on a rendered photo. nil keeps that statement.
    public static func coverage(
        state: DevelopSourceState, inspection: SourceInspection?, record: DevelopSourceRecord?, refusedOperation: String? = nil,
        look: CameraLookResolution? = nil, memoryFailure: PhotoError? = nil, memoryRetryArmed: Bool = false, lens: String? = nil
    ) -> String {
        if let look, look.isUnavailable, let text = CameraLookText.unavailableText(look) {
            switch state {
            case .loading, .decodable, .failed:
                return "\(text) · \(coverageCaveat)"
            case .unsupported, .changed, .offline, .missing, .unknownRecipe, .decoderUnavailable:
                break
            }
        }
        switch state {
        case .unsupported(let reason):
            // S19d-1: a rendered file states its own reason (CMYK, alpha, size…).
            if let text = RenderedStatusText.reason(reason) { return RenderedStatusText.unsupportedCoverage(text) }
            return "Unsupported RAW: \(osVersionText) can't decode this file · \(coverageCaveat)"
        case .changed:
            return "Original changed since import — not rendered · \(coverageCaveat)"
        case .offline:
            return "Original offline — not rendered · \(coverageCaveat)"
        case .missing:
            return "Original missing — not rendered · \(coverageCaveat)"
        case .unknownRecipe:
            // S13: a head with a Luminance Detail, Color Detail or Color Smoothness value says exactly that.
            if record?.recipeFailure?.safeDiagnostic.contains(NoiseReductionValues.unavailableFieldsDiagnostic) == true {
                return "This photo's edits use a noise reduction Detail or Smoothness value, which this build cannot render yet — not rendered · \(coverageCaveat)"
            }
            // ADR-130: a head with a Dehaze version this build does not render (a later process) says so.
            if record?.recipeFailure?.safeDiagnostic.contains(PresenceStatusText.dehazeDiagnosticMarker) == true {
                return "This photo's edits use a newer Dehaze version than this build renders — not rendered · \(coverageCaveat)"
            }
            return "This photo's edit recipe needs a newer build — not rendered · \(coverageCaveat)"
        case .decoderUnavailable(let version):
            // S04b: the honest state; Develop offers "Update to Apple RAW decoder N…" next to it.
            return "\(DecoderUpgradeText.unavailable(version, osVersion: osVersionText)) — not rendered; update the decoder to render it · \(coverageCaveat)"
        case .failed(.missingProfile), .failed(.integrityFailure):
            // S18a: the head's camera look is not in this copy (or its file failed its integrity check).
            return "Not rendered: this photo's edits use a camera look that this copy of TruongRoom cannot load; it is never shown with another rendering · \(coverageCaveat)"
        case .failed(.unsupportedOperation):
            // S18a: the head's camera look is in this copy but is not for this photo (another camera or
            // provider): the line names that reason, by the render engine's own rule (model and provider).
            if case .available(let descriptor)? = look,
               let reason = CameraLookApplicability.reason(descriptor, make: nil, model: record?.model, providerID: inspection?.inspection.providerID,
                                                           isRendered: false) {
                return "\(CameraLookText.notRendered(reason, lookName: descriptor.displayName)) · \(coverageCaveat)"
            }
            // S08: the head's white balance on a file whose decoder cannot apply it (a rendered
            // file reached through a later import or sync): refused, never rendered without it.
            // S13: or its Luminance noise reduction with a RAW decoder other than 8 (ADR-060 item 2).
            // S08 review: the line names the operation actually refused (carried by the error, else
            // found by the decode's own decision); the general text only when neither is known.
            let named = (refusedOperation.map { [$0] } ?? refusedOperations(inspection: inspection, record: record).map(\.operationID))
                .compactMap(refusedOperationText)
            if !named.isEmpty {
                return "Not rendered: this photo's edits use a setting its decoder cannot apply (\(named.joined(separator: "; "))) · \(coverageCaveat)"
            }
            return "Not rendered: this photo's edits use a setting its decoder cannot apply (white balance or noise reduction that this file's decoder does not offer) · \(coverageCaveat)"
        case .failed(.resourceUnavailable):
            // ADR-091: the decode did not fit TruongRoom's own memory limit after the bounded wait;
            // otherwise a render resource (the bundled compute kernels) is missing. Never a crash,
            // never a wrong frame.
            if let facts = memoryFailure?.memoryAdmission {
                return memoryLimitText(budgetBytes: facts.budgetBytes, footprintBytes: facts.footprintBytes, retryArmed: memoryRetryArmed)
                    + " · \(coverageCaveat)"
            }
            return "Not rendered: a render resource is unavailable · \(coverageCaveat)"
        case .failed(let code):
            return "Rendering failed (\(code.rawValue)); the last valid frame stays on screen · \(coverageCaveat)"
        case .loading, .decodable:
            guard let inspection, let config = inspection.config else {
                let rendered = record?.recipe?.providerConfig.isRendered == true
                return "\(rendered ? RenderedStatusText.inspecting : "Inspecting RAW…") · \(coverageCaveat)"
            }
            if let facts = inspection.inspection.rendered { return RenderedStatusText.coverage(facts, lens: lens) }
            // ADR-101: the state the photo decodes with; a recorded built-in correction is named as such.
            let decoded = inspection.effectiveLensCorrection
            let lens = lens ?? (decoded.corrects
                ? (config.builtInLensCorrection == nil
                    ? "Lens corrections: applied by the Apple decoder (components unknown)"
                    : "Lens corrections: built-in (camera data), applied by the Apple decoder")
                : "Lens corrections: none applied (unknown)")
            let tier = record?.isTierACamera == true ? "Tier A camera — qualification incomplete" : "Decoded (camera not qualified)"
            // S18b: the colour part names the photo's profile: Apple native, or its look with its
            // qualification (and "not verified for decoder N" on a decoder it was not fitted on).
            var parts = ["Apple RAW decoder \(config.decoderVersion)", CameraLookStatusText.coverage(look ?? .native, decoder: config.decoderVersion)]
            if inspection.inspection.whiteBalanceSupport.isSupported { parts.append(whiteBalanceCoverage) }
            return (parts + [lens, tier, coverageCaveat]).joined(separator: " · ")
        }
    }

    /// The coverage popover: the recorded decode configuration, the correction components
    /// and the orientation/size comparisons (reported, never overwritten; D4-13, D4-16).
    public static func coverageDetails(inspection: SourceInspection?, record: DevelopSourceRecord?) -> [String] {
        guard let inspection else { return ["Not inspected yet."] }
        if inspection.inspection.isRenderedSource { return RenderedStatusText.coverageDetails(inspection: inspection, record: record) }
        var lines: [String] = []
        let raw = inspection.inspection
        lines.append("Provider: \(raw.providerID) (experimental adapter)")
        lines.append("Decoders offered: \(raw.supportedDecoderVersions.joined(separator: ", ")); default \(raw.defaultDecoderVersion)")
        if let unavailable = inspection.unavailableDecoder {
            lines.append("Decoder pinned by this photo's edits: \(unavailable) (not offered here: not rendered until updated)")
        }
        if let config = inspection.config {
            // S04b: a pinned decoder is named as the photo's own; an unpinned photo resolves the default.
            lines.append(config.decoderSelection == RecipeProviderConfig.pinnedSelection
                ? "Decoder used: \(config.decoderVersion) (pinned by this photo's edits; the default here is \(raw.defaultDecoderVersion))"
                : "Decoder used: \(config.decoderVersion) (\(config.decoderSelection) resolved at render time)")
            lines.append("OS RAW identity: \(config.osRawIdentity)")
            lines.append("Provider working space: \(config.providerWorkingSpace); graph: \(config.graphWorkingSpace)")
            for control in config.controls {
                let value = abs(control.value) >= 100 ? String(format: "%.1f", control.value) : String(format: "%.4f", control.value)
                lines.append("\(control.name): \(value)\(control.supported ? "" : " (not supported)")")
            }
            // ADR-101: the recorded built-in lens correction replaces lensCorrection's read-back default.
            if let builtIn = config.builtInLensCorrection {
                let recorded = record?.recipe?.providerConfig.builtInLensCorrection
                let rule = recorded.map { " (policy v\($0.policy), \($0.knownRule?.summary ?? $0.rule)\($0.verified ? "" : ", unverified"))" } ?? ""
                lines.append("Built-in lens correction: \(builtIn ? "on" : "off") — recorded by this photo's process\(rule); "
                    + (config.lensCorrection.supported ? "set on the decoder" : "the decoder has no such correction for this file"))
            } else if config.lensCorrection.supported {
                lines.append("Built-in lens correction: the decoder's default (this photo's earlier process, kept until it is updated to the current process)")
            }
            // S08: the read-back defaults above are the As-Shot values; an edit's white balance
            // is an override of them (the inspection here is the base one).
            if inspection.inspection.whiteBalanceSupport.isSupported {
                lines.append("White balance: As Shot = the neutralTemperature/neutralTint read back above; Temperature/Tint edits override them")
            } else if let reason = inspection.inspection.whiteBalanceSupport.reason {
                lines.append(reason)
            }
            // S13: what the Detail panel's rows do to the decode (ADR-058 items 1 and 3; ADR-060 item 2).
            lines.append(DetailStatusText.sharpeningCoverage)
            lines.append(DetailStatusText.noiseReductionCoverage(
                inspection.inspection, renderingDecoder: inspection.inspection.renderingDecoder(for: record?.recipe?.providerConfig)
            ))
        }
        let status = raw.correctionStatus
        lines.append("Distortion: \(status.distortion.rawValue); vignette: \(status.vignette.rawValue); lateral CA: \(status.chromaticAberration.rawValue)")
        if raw.cameraModelListed == false {
            lines.append("Camera model not in Apple's supported list (informational; the list does not predict decoding)")
        }
        if inspection.orientationMismatch, let record {
            lines.append("Orientation differs: file header \(record.orientation), decoder \(raw.providerOrientation) (rendered with the catalog value)")
        }
        if inspection.declaredSizeMismatch, let record {
            lines.append("Size differs: declared \(record.declaredWidth)×\(record.declaredHeight), decoder \(raw.nativeWidth)×\(raw.nativeHeight) (rendered at the decoder size; not written back)")
        }
        return lines
    }

    /// The label over the canvas for the presented frame. `fitTier` (S09b) is the tier of the
    /// fit frame on screen; nil keeps the earlier behaviour (no fit-view label).
    /// `renderedSource`: the photo is a rendered (non-RAW) file (S19d-1), so a placeholder is
    /// ImageIO's file preview, not a camera preview.
    public static func previewLabel(
        quality: RenderQuality?, state: DevelopSourceState, zoom: ZoomLevel, diagnostic: Bool, updatingFull: Bool,
        diagnosticLabel: String = DevelopStatusText.diagnosticLabel, fitTier: RenderTier? = nil, refining: Bool = false,
        renderedSource: Bool = false
    ) -> String {
        if case .unsupported(let reason) = state {
            if let text = RenderedStatusText.reason(reason) {
                return RenderedStatusText.unsupportedPreview(text, previewShown: quality == .embedded)
            }
            return unsupportedPreview
        }
        if diagnostic { return diagnosticLabel + (zoom == .fit ? " (fit resolution)" : "") }
        switch quality {
        case .embedded?: return renderedSource ? RenderedStatusText.filePreview : cameraPreview
        case .cached?: return cachedPreview
        case .fit?:
            if zoom == .actualPixels { return updatingFull ? Self.updatingFull : "" }
            return fitTier.map { fitTierLabel($0, refining: refining) } ?? ""
        case .full?: return ""
        case nil: return state.allowsRendering ? updatingPreview : ""
        }
    }
}
