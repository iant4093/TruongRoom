import Foundation
import PhotoContracts
import PhotoDomain

// S20d: the Library loupe (`E`, Space; `G` back to the grid) and Develop's before/after (`\`, Y,
// ⌥Y, ⇧Y; "Set as Before" from a snapshot or a History step). S20 brief section 6; document 02
// keymap; ADR-051 item 4 (double-click and Return keep opening Develop, the loupe opens with E);
// ADR-063 (refine on settle in every pane). Pure rules only: the AppKit hosts live in
// `AppMac/Features/Viewer` and `AppMac/Features/Library/LibraryLoupe*`.
//
// Nothing here creates history, changes a recipe, an export or the Saved state (D3): the modes and
// the chosen Before are window/session UI state, never persisted in a recipe or the catalog.

// MARK: Before/after modes and keys

/// Develop's before/after display (document 02: `\` Before only; Y left/right; ⌥Y top/bottom;
/// ⇧Y split). Window UI state (document 33 item 11), never a recipe or history change.
public enum BeforeAfterMode: String, Sendable, Hashable, CaseIterable {
    /// The normal canvas (After only).
    case off
    /// `\`: the whole canvas shows the Before.
    case beforeOnly
    /// Y: Before on the left, After on the right.
    case leftRight
    /// ⌥Y: Before on top, After below.
    case topBottom
    /// ⇧Y: one canvas, Before left of the divider, After right of it.
    case split

    /// The Before pane is visible.
    public var showsBefore: Bool { self != .off }
    /// Both panes are visible (Y, ⌥Y, ⇧Y).
    public var showsBoth: Bool { self == .leftRight || self == .topBottom || self == .split }

    /// The View ▸ Before/After item title (plain keys are carried in the title; the key router owns them).
    public var menuTitle: String {
        switch self {
        case .off: "After Only"
        case .beforeOnly: "Before Only (\\)"
        case .leftRight: "Before/After Left/Right (Y)"
        case .topBottom: "Before/After Top/Bottom (⌥Y)"
        case .split: "Before/After Split Screen (⇧Y)"
        }
    }
}

/// The keys of the before/after modes (document 02 keymap row; Lightroom Classic defaults as
/// recalled, **unverified**: the keymap pass and the user checklist confirm them).
public enum BeforeAfterKey: String, Sendable, Hashable, CaseIterable {
    case backslash
    case y
    case optionY
    case shiftY

    public var mode: BeforeAfterMode {
        switch self {
        case .backslash: .beforeOnly
        case .y: .leftRight
        case .optionY: .topBottom
        case .shiftY: .split
        }
    }
}

public enum BeforeAfterKeyRule {
    /// The before/after key of a key-down (Develop only; the caller checks the workspace).
    /// `characters` is `charactersIgnoringModifiers` (which keeps Shift: ⇧Y arrives as "Y").
    /// Never with ⌘ or ⌃, never a held-key repeat, never while a text editor has focus (there
    /// `\` and Y type text); ⌥ and ⇧ only with Y, and never both.
    public static func key(
        characters: String?, command: Bool, option: Bool, control: Bool, shift: Bool, function: Bool, isRepeat: Bool,
        textEditing: Bool
    ) -> BeforeAfterKey? {
        guard !textEditing, !isRepeat, !command, !control, !function, let characters else { return nil }
        if characters == "\\" { return option || shift ? nil : .backslash }
        guard characters.lowercased() == "y" else { return nil }
        switch (option, shift) {
        case (false, false): return .y
        case (true, false): return .optionY
        case (false, true): return .shiftY
        case (true, true): return nil
        }
    }

    /// The mode after `key`: its own mode, or back to the normal view when that mode is already
    /// shown (pressing Y again leaves left/right; recalled Lightroom behavior, unverified).
    public static func mode(after key: BeforeAfterKey, current: BeforeAfterMode) -> BeforeAfterMode {
        key.mode == current ? .off : key.mode
    }
}

// MARK: The Before source

/// What the Before pane shows (S20 brief section 6.3): the variant's import baseline by default
/// (`baseline_revision`; document 02 "History"), or a snapshot / History step the user chose with
/// "Set as Before". Session UI state per variant: never persisted, never in a recipe.
public enum BeforeSource: Sendable, Hashable {
    case importBaseline
    case snapshot(revision: RevisionID, name: String)
    case historyStep(revision: RevisionID, label: String)

    /// The chosen revision; nil for the import baseline (read from `baseline_revision`).
    public var revision: RevisionID? {
        switch self {
        case .importBaseline: nil
        case .snapshot(let revision, _): revision
        case .historyStep(let revision, _): revision
        }
    }

    /// "baseline", "snapshot" or "history" (ledgers, accessibility values).
    public var kindName: String {
        switch self {
        case .importBaseline: "baseline"
        case .snapshot: "snapshot"
        case .historyStep: "history"
        }
    }

    /// The pane's label: it names the role and the source (document 33: "Before/after labels
    /// name baseline/snapshot/current revision").
    public var label: String {
        switch self {
        case .importBaseline: "Before: Import"
        case .snapshot(_, let name): "Before: Snapshot \(name)"
        case .historyStep(_, let label): "Before: \(label)"
        }
    }
}

/// How many variants remember a chosen Before in one session (older choices fall back to the
/// import baseline; the memory is UI state only).
public enum BeforeSourceMemory {
    public static let limit = 256

    /// `sources` with `variant` set to `source` (the baseline is not stored) and at most `limit`
    /// entries, the oldest (`order` first) dropped.
    public static func remember(
        _ source: BeforeSource, for variant: VariantID, in sources: [VariantID: BeforeSource], order: [VariantID]
    ) -> (sources: [VariantID: BeforeSource], order: [VariantID]) {
        var sources = sources
        var order = order.filter { $0 != variant }
        if source == .importBaseline {
            sources[variant] = nil
        } else {
            sources[variant] = source
            order.append(variant)
        }
        while order.count > limit {
            sources[order.removeFirst()] = nil
        }
        return (sources, order)
    }
}

// MARK: Rendering the Before

/// What the Before frame depends on. The Before pane issues a request only when this changes, and
/// never while a gesture on the After is live (D2: "the Before pane is not re-rendered while
/// dragging an After slider"). The After's slider values are deliberately not part of it.
public struct BeforeRenderKey: Sendable, Hashable {
    public let variantID: VariantID
    /// The hash of the exact Before recipe rendered (with the After's crop substituted).
    public let recipeHash: SHA256Digest
    public let zoom: ZoomLevel
    public let canvasPixelWidth: Int
    public let canvasPixelHeight: Int
    /// 100 %: the requested region (visible plus margin) of the shown frame; nil at fit.
    public let region: PixelRect?
    public let quality: RenderQuality
    public let displaySpaceID: String
    public let clipIndicators: Bool

    public init(
        variantID: VariantID, recipeHash: SHA256Digest, zoom: ZoomLevel, canvasPixelWidth: Int, canvasPixelHeight: Int, region: PixelRect?,
        quality: RenderQuality, displaySpaceID: String, clipIndicators: Bool
    ) {
        self.variantID = variantID
        self.recipeHash = recipeHash
        self.zoom = zoom
        self.canvasPixelWidth = canvasPixelWidth
        self.canvasPixelHeight = canvasPixelHeight
        self.region = region
        self.quality = quality
        self.displaySpaceID = displaySpaceID
        self.clipIndicators = clipIndicators
    }
}

public enum BeforeRenderPolicy {
    /// C20-20 (WF-08, document 15): the Before is rendered with the After's crop, straighten angle,
    /// quarter turns and flip, so both panes show the same frame and align. Transform (perspective)
    /// and lens geometry are **not** substituted: they are real differences between the two.
    public static func aligned(_ before: DevelopRecipe, afterCrop: CropValues) -> DevelopRecipe {
        before.crop == afterCrop ? before : before.with(crop: afterCrop)
    }

    /// True when the Before recipe's own crop differs from the After's (the pane says it is shown
    /// with the current crop).
    public static func cropSubstituted(_ before: DevelopRecipe, afterCrop: CropValues) -> Bool {
        before.crop != afterCrop
    }

    /// The Before's quality at 100 %: the service holds one full-resolution surface, decoded for the
    /// After's provider overrides (white balance, provider noise reduction). The Before uses it only
    /// when its own overrides are the same decode; otherwise it renders from its own fit surface
    /// (upsampled, and labeled so). At fit both are `.fit`.
    public static func quality(afterQuality: RenderQuality, beforeOverrides: ProviderOverrides, afterOverrides: ProviderOverrides) -> RenderQuality {
        afterQuality == .full && beforeOverrides == afterOverrides ? .full : .fit
    }

    /// Whether the Before pane issues a request now: a wanted frame exists, it differs from the last
    /// one requested, and no gesture on the After is live (the key is checked again when it ends).
    public static func shouldRequest(wanted: BeforeRenderKey?, requested: BeforeRenderKey?, afterGestureActive: Bool) -> Bool {
        guard let wanted, !afterGestureActive else { return false }
        return wanted != requested
    }
}

// MARK: The Library loupe's keys

/// What a key does for the Library loupe (S20 brief section 6.2; document 33 line 28).
public enum LoupeKeyAction: String, Sendable, Hashable {
    /// `E` (Library grid or Develop), Space (Library grid): show the loupe on the focused photo.
    case open
    /// `G` in the loupe: back to the grid with the selection and scroll position kept.
    case close
    /// `Z`, and Space in the loupe: Fit ↔ 100 %.
    case toggleZoom
    /// ← / →: the previous / next photo in Library display order.
    case previous
    case next
    /// `D` in the loupe: Develop on the photo the loupe shows.
    case develop
}

public enum LoupeKeyRule {
    public static let spaceKeyCode: UInt16 = 49
    public static let leftArrowKeyCode: UInt16 = 123
    public static let rightArrowKeyCode: UInt16 = 124

    /// The loupe action of a key-down. Plain keys only (arrows carry the function flag), once per
    /// press (arrows may repeat), never while a text editor has focus, never in Export.
    /// - `E`: Library (grid or loupe) and Develop → `open` (from Develop the workspace switches).
    /// - Space: Library grid → `open`; in the loupe → `toggleZoom` (recalled Lightroom; unverified).
    /// - In the loupe only: `G` → `close`, `Z` → `toggleZoom`, ← / → → `previous` / `next`, `D` → `develop`.
    public static func action(
        characters: String?, keyCode: UInt16, command: Bool, option: Bool, control: Bool, shift: Bool, isRepeat: Bool,
        textEditing: Bool, workspace: Workspace, loupeVisible: Bool
    ) -> LoupeKeyAction? {
        guard !textEditing, !command, !option, !control, !shift, workspace != .export else { return nil }
        let inLoupe = workspace == .library && loupeVisible
        if inLoupe, keyCode == leftArrowKeyCode { return .previous }
        if inLoupe, keyCode == rightArrowKeyCode { return .next }
        guard !isRepeat else { return nil }
        if keyCode == spaceKeyCode {
            guard workspace == .library else { return nil }
            return loupeVisible ? .toggleZoom : .open
        }
        switch characters?.lowercased() {
        case "e": return .open
        case "g": return inLoupe ? .close : nil
        case "z": return inLoupe ? .toggleZoom : nil
        case "d": return inLoupe ? .develop : nil
        default: return nil
        }
    }
}

// MARK: Labels

public enum ViewerStatusText {
    /// The After pane's label (document 33: labels name the role and the revision).
    public static let afterLabel = "After: current"
    /// The tooltip of a Before label whose recipe is shown with the After's crop (C20-20).
    public static let cropSubstitutedNote = "Before shown with the current crop, straighten and rotation so the panes line up; "
        + "its Transform and lens corrections are its own."
    public static let beforeRendering = "Rendering the Before…"
    /// The Before at 100 % from its own fit surface (its decode differs from the After's).
    public static let beforeUpsampled = "Before: fit-resolution preview at 100% (its white balance or noise reduction decode differs)"
    public static let cropToolOpen = "Close the crop tool to compare Before and After"
    /// Batch B1-H (orchestrator decision 2026-10-11): "Set as Before" and "Use Import as Before" are
    /// unavailable while the crop tool is open (they would turn the comparison on inside the tool).
    public static let setAsBeforeCropToolOpen = "Close the crop tool to set the Before"
    public static let noPhoto = "Open a photo to compare Before and After"
    /// The loupe shows the Saved settings only (D4-14): a pending or failed Develop edit never appears.
    public static let loupeSavedOnly = "Loupe: the photo's saved settings (an edit still saving is not shown)"

    /// Why the Before cannot be shown (never another recipe instead).
    public static func beforeUnavailable(_ failure: PhotoError?) -> String {
        switch failure?.code {
        case .unsupportedOperation?: "Before unavailable: its settings need a newer build"
        case .integrityFailure?: "Before unavailable: its stored settings are damaged"
        default: "Before unavailable: its settings could not be read"
        }
    }

    /// The Before pane's state line ("" when the frame on screen is the accurate render).
    public static func beforePane(quality: RenderQuality?, zoom: ZoomLevel, state: DevelopSourceState) -> String {
        guard state.allowsRendering else {
            return DevelopStatusText.previewLabel(quality: quality, state: state, zoom: zoom, diagnostic: false, updatingFull: false)
        }
        switch quality {
        case nil: return beforeRendering
        case .fit?: return zoom == .actualPixels ? beforeUpsampled : ""
        case .full?: return ""
        case .embedded?, .cached?:
            return DevelopStatusText.previewLabel(quality: quality, state: state, zoom: zoom, diagnostic: false, updatingFull: false)
        }
    }
}
