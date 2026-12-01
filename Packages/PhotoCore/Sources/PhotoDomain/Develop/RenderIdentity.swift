import Foundation

/// How accurate a presented frame is. A lower quality never replaces a higher one of the
/// same presentation identity (S04 brief section 4.2).
public enum RenderQuality: Int, Sendable, Hashable, Comparable, CaseIterable, CustomStringConvertible {
    /// The camera's embedded JPEG ("Camera preview — not the RAW rendering").
    case embedded = 0
    /// A display-referred HEIC from the disk cache ("Cached preview"; EV 0 only).
    case cached = 1
    /// Rendered from the materialized fit surface (accurate fit view; an upsampled
    /// approximation while 100% is updating).
    case fit = 2
    /// Rendered from the full-resolution surface at 100%.
    case full = 3

    public static func < (lhs: RenderQuality, rhs: RenderQuality) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .embedded: "embedded"
        case .cached: "cached"
        case .fit: "fit"
        case .full: "full"
        }
    }

    /// Placeholder frames are not renders of a recipe (their recipe hash is nil).
    public var isPlaceholder: Bool { self == .embedded || self == .cached }
}

/// S20d (S20 brief section 6.3): which pane of a before/after comparison a frame belongs to.
/// `.after` is the current recipe (Develop's canvas, the Library loupe); `.before` is the import
/// baseline or a chosen snapshot shown beside or instead of it. Part of the presentation identity,
/// so a Before frame can never replace an After frame (or the reverse), whatever else matches.
/// Display state only: never in a recipe, history, export or disk cache key.
public enum FrameRole: String, Sendable, Hashable, CaseIterable, CustomStringConvertible {
    case after
    case before

    public var description: String { rawValue }
}

/// The momentary display diagnostic (document 28). It is part of the presentation identity
/// but never of a recipe, history, export or disk cache entry.
public enum DiagnosticKind: Sendable, Hashable, CustomStringConvertible {
    case none
    /// "SDR highlight clipping" while adjusting `controlID` in gesture `gestureID`.
    case highlightClipping(controlID: String, gestureID: UUID)
    /// "SDR shadow clipping" (S09: Blacks; Shadows when it becomes available).
    case shadowClipping(controlID: String, gestureID: UUID)
    /// S13 (DIAG-02): one of the sharpening views (eligibility, monochrome result, response)
    /// while adjusting a sharpening row.
    case sharpening(SharpenDiagnosticView, controlID: String, gestureID: UUID)
    /// S17d: the Defringe selection of one fringe colour (the operator's own `w_h · w_e · w_c`
    /// field) while adjusting a Defringe row.
    case defringe(DefringeDiagnosticView, controlID: String, gestureID: UUID)

    public var isActive: Bool { self != .none }

    /// S13: the sharpening view, nil for the clipping maps and for none.
    public var sharpenView: SharpenDiagnosticView? {
        if case .sharpening(let view, _, _) = self { return view }
        return nil
    }

    /// S17d: the Defringe view, nil for every other kind.
    public var defringeView: DefringeDiagnosticView? {
        if case .defringe(let view, _, _) = self { return view }
        return nil
    }

    /// True for a view that is the frame itself (a sharpening or Defringe field): no clipping map
    /// and no `J` overlay is drawn on top of it.
    public var isOperatorView: Bool { sharpenView != nil || defringeView != nil }

    /// True for the shadow map (per-channel `v ≤ 0`), false for the highlight map (`v ≥ 1`).
    public var isShadow: Bool {
        if case .shadowClipping = self { return true }
        return false
    }

    /// "none", "highlightClip" or "shadowClip"; S13: "sharpenMask", "sharpenAmount" or
    /// "sharpenResponse"; S17d: "defringePurple" or "defringeGreen" (ledgers and the canvas
    /// accessibility value).
    public var description: String {
        switch self {
        case .none: "none"
        case .highlightClipping: "highlightClip"
        case .shadowClipping: "shadowClip"
        case .sharpening(let view, _, _): view.identityName
        case .defringe(let view, _, _): view.identityName
        }
    }
}

/// Which SDR clipping map a slider row shows while Option is held (document 28; operator
/// sheet section 4). A row without one (Contrast) starts no diagnostic.
public enum ClippingDiagnostic: String, Sendable, Hashable {
    case highlight
    case shadow

    /// "SDR highlight clipping" / "SDR shadow clipping" (the label over the canvas).
    public var label: String {
        switch self {
        case .highlight: "SDR highlight clipping"
        case .shadow: "SDR shadow clipping"
        }
    }

    public func kind(controlID: String, gestureID: UUID) -> DiagnosticKind {
        switch self {
        case .highlight: .highlightClipping(controlID: controlID, gestureID: gestureID)
        case .shadow: .shadowClipping(controlID: controlID, gestureID: gestureID)
        }
    }
}

/// A declared interaction approximation of a rendered frame (S08; document 04: "approximate
/// only spatial detail or resolution during interaction; preserve the same recipe and color
/// intent"). It is part of the frame's identity but not of the presentation state: like
/// ``RenderQuality``, an approximate frame never replaces an exact one of the same state, and
/// the exact frame replaces it as soon as it exists. Never exported, never stored.
public enum FrameApproximation: String, Sendable, Hashable, CaseIterable, CustomStringConvertible {
    /// The accurate render of the recipe.
    case none
    /// The exact recipe and color at a reduced spatial resolution: the provider drag preview
    /// (E-WB-DRAG arms A, A2 and A2d), upsampled on present and replaced when the drag ends.
    case scale
    /// A color approximation on the As-Shot surface (E-WB-DRAG arms B1/B2). Declared so the
    /// identity vocabulary is complete; **no code path produces it in this build**: a B arm
    /// needs its own passing color thresholds (C1–C4) first.
    case whiteBalance = "wb"
    /// S13: a 100 % frame whose sharpening mask threshold (θ_f, a whole-frame statistic of the
    /// full-resolution frame: ADR-062 item 3, ADR-063) is not known yet and was taken from the
    /// fit-scale frame instead. Everything else in the frame is exact. It is replaced by the exact
    /// frame once the full-resolution statistic exists.
    case maskStatistic = "maskStatistic"
    /// S17c: Remove Chromatic Aberration is on, the photo's estimate is not stored yet and the
    /// renderer does not have it yet: the frame shows no automatic lateral-CA removal. Everything
    /// else is exact. It is replaced once the estimate exists (Develop computes it on open).
    case autoCAPending = "autoCAPending"
    /// S17c: the frame removes lateral CA with the **fit-scale** estimate (E-CA arm A) while the
    /// selected full-resolution estimate is computed (ADR-063: the fast frame may use a fit-scale
    /// estimate, labelled). Never produced when E-CA selects arm A for every render.
    case autoCAFitEstimate = "autoCAFitEstimate"
    /// ADR-140: the scene stage ran its labelled oracle form ("approximate (no scene data)": R from L⁻¹ of the
    /// stage input) because the frame has no scene tap (a white-balance drag proxy). Everything else is exact;
    /// the settled frame with the scene tap replaces it. Declared by the ADR-140 scaffold; no path produces it yet.
    case sceneStageFallback = "sceneStageFallback"

    public var description: String { rawValue }

    /// True for a provider drag preview (the canvas says "Updating…" while one is on screen).
    public var isProviderPreview: Bool { self == .scale || self == .whiteBalance }
}

/// A point in oriented, uncropped source space normalized to 0…1 (upper-left origin).
public struct NormalizedPoint: Sendable, Hashable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let center = NormalizedPoint(x: 0.5, y: 0.5)

    public func clamped() -> NormalizedPoint {
        NormalizedPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }
}

public enum ZoomLevel: String, Sendable, Hashable, CustomStringConvertible {
    case fit
    /// One oriented source pixel per device pixel (Q-D4-18: unverified against Lightroom's
    /// 1:1 on Retina; labeled so).
    case actualPixels

    public var description: String { rawValue }
}

/// The view a frame is rendered for: zoom level, the normalized source point at the
/// canvas center (100% only) and the canvas size in device pixels.
public struct ViewTransform: Sendable, Hashable {
    public let zoom: ZoomLevel
    public let center: NormalizedPoint
    public let canvasPixelWidth: Int
    public let canvasPixelHeight: Int
    /// ADR-121 item 7 (Lightroom Classic): in fit, the device pixels kept free on every side of the
    /// fitted frame — the crop tool's margin, so its handles on the frame's edge are wholly on the
    /// canvas and clickable. The frame is still centered on the whole canvas; only its fit size
    /// uses ``fitCanvasWidth`` × ``fitCanvasHeight``. 0 outside the crop tool (no change). Ignored
    /// at 100 %.
    public let fitInset: Int

    public init(zoom: ZoomLevel, center: NormalizedPoint, canvasPixelWidth: Int, canvasPixelHeight: Int, fitInset: Int = 0) {
        self.zoom = zoom
        self.center = center
        self.canvasPixelWidth = max(1, canvasPixelWidth)
        self.canvasPixelHeight = max(1, canvasPixelHeight)
        // Never more than leaves one pixel of frame on the smaller side.
        self.fitInset = max(0, min(fitInset, (min(self.canvasPixelWidth, self.canvasPixelHeight) - 1) / 2))
    }

    /// The canvas size a fit frame is fitted into (the canvas less ``fitInset`` on each side).
    public var fitCanvasWidth: Int { max(1, canvasPixelWidth - 2 * fitInset) }
    public var fitCanvasHeight: Int { max(1, canvasPixelHeight - 2 * fitInset) }
}

/// The display color space frames are rendered for. A change invalidates display frames
/// only (document 20), never decodes.
public struct DisplaySpace: Sendable, Hashable {
    public let identifier: String
    /// The screen profile, so a renderer (or an independent oracle) can reproduce it.
    public let iccData: Data?

    public init(identifier: String, iccData: Data?) {
        self.identifier = identifier
        self.iccData = iccData
    }

    public static let sRGBFallback = DisplaySpace(identifier: "sRGB", iccData: nil)
}

/// What the presenter compares a result with: a frame is shown only on an exact match
/// of variant, presentation generation, recipe, diagnostic, clipping indicators and display space.
public struct PresentationState: Sendable, Hashable {
    public let variantID: VariantID?
    public let generation: Int64
    public let recipeHash: SHA256Digest?
    public let diagnostic: DiagnosticKind
    public let displaySpaceID: String
    /// S09: the persistent clipping indicators (`J`) are drawn on the frame. Display state only
    /// (a per-user view preference); false while an Option diagnostic is active.
    public let clipIndicators: Bool
    /// S20d: the pane this presenter shows (`.after` everywhere except Develop's Before pane).
    public let role: FrameRole

    public init(variantID: VariantID?, generation: Int64, recipeHash: SHA256Digest?, diagnostic: DiagnosticKind, displaySpaceID: String,
                clipIndicators: Bool = false, role: FrameRole = .after) {
        self.variantID = variantID
        self.generation = generation
        self.recipeHash = recipeHash
        self.diagnostic = diagnostic
        self.displaySpaceID = displaySpaceID
        self.clipIndicators = clipIndicators
        self.role = role
    }
}

/// The identity of one rendered frame (echoed from its request).
public struct FrameIdentity: Sendable, Hashable {
    public let variantID: VariantID
    public let generation: Int64
    /// nil for placeholder frames (embedded/cached), which are not renders of the recipe.
    public let recipeHash: SHA256Digest?
    public let diagnostic: DiagnosticKind
    public let displaySpaceID: String
    public let quality: RenderQuality
    /// S09: the frame carries the persistent clipping indicators (`J`). Placeholders never do.
    public let clipIndicators: Bool
    /// S08: `.none` for the accurate render; `.scale` for a provider drag preview.
    public let approximation: FrameApproximation
    /// S20d: the pane the frame was rendered for (echoed from its request; placeholders too).
    public let role: FrameRole

    public init(variantID: VariantID, generation: Int64, recipeHash: SHA256Digest?, diagnostic: DiagnosticKind,
                displaySpaceID: String, quality: RenderQuality, clipIndicators: Bool = false,
                approximation: FrameApproximation = .none, role: FrameRole = .after) {
        self.variantID = variantID
        self.generation = generation
        self.recipeHash = recipeHash
        self.diagnostic = diagnostic
        self.displaySpaceID = displaySpaceID
        self.quality = quality
        self.clipIndicators = clipIndicators
        self.approximation = approximation
        self.role = role
    }

    /// True for the accurate render of its recipe (not a placeholder, not a drag preview).
    public var isExact: Bool { approximation == .none && !quality.isPlaceholder }

    /// True when this frame renders exactly the given state (quality and approximation aside).
    public func matches(_ state: PresentationState) -> Bool {
        role == state.role && variantID == state.variantID && generation == state.generation && recipeHash == state.recipeHash
            && diagnostic == state.diagnostic && displaySpaceID == state.displaySpaceID && clipIndicators == state.clipIndicators
    }
}

/// A pixel rectangle in oriented full-resolution coordinates (upper-left origin).
public struct PixelRect: Sendable, Hashable, CustomStringConvertible {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var isEmpty: Bool { width == 0 || height == 0 }

    public func intersection(_ other: PixelRect) -> PixelRect {
        let x0 = max(x, other.x), y0 = max(y, other.y)
        let x1 = min(maxX, other.maxX), y1 = min(maxY, other.maxY)
        return PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    public func contains(_ other: PixelRect) -> Bool {
        other.x >= x && other.y >= y && other.maxX <= maxX && other.maxY <= maxY
    }

    public func insetBy(_ amount: Int) -> PixelRect {
        PixelRect(x: x + amount, y: y + amount, width: width - 2 * amount, height: height - 2 * amount)
    }

    public var description: String { "\(x),\(y),\(width)x\(height)" }
}
