import Foundation
import PhotoDomain

/// The momentary Option diagnostic's display state (document 28). It lives only here, in
/// AppMac/Develop: never in PhotoDomain, a recipe, history, an export or a cache entry.
struct DiagnosticContext: Equatable {
    let assetID: AssetID
    let variantID: VariantID
    let controlID: String
    let gestureID: UUID
    /// The label over the canvas: "SDR highlight clipping" or (S09) "SDR shadow clipping"; S13:
    /// the sharpening view's label; S17d: the Defringe view's label.
    let kind: String
    /// The presentation generation it started in.
    let transientGeneration: Int64
    let zoom: ZoomLevel
    /// S09: which clipping map the row shows (Exposure and Whites: highlights; Blacks: shadows).
    var clipping: ClippingDiagnostic = .highlight
    /// S13 (DIAG-02): the sharpening view of a sharpening row (Masking: eligibility; Amount: the
    /// monochrome result; Radius and Detail: the response). nil for a clipping map.
    var sharpen: SharpenDiagnosticView?
    /// S17d (document 28): the Defringe selection view of a Defringe row (the row's own colour). nil
    /// for every other row.
    var defringe: DefringeDiagnosticView?

    /// The diagnostic kind of the render request (presentation identity only).
    var diagnosticKind: DiagnosticKind {
        sharpen?.kind(controlID: controlID, gestureID: gestureID) ?? defringe?.kind(controlID: controlID, gestureID: gestureID)
            ?? clipping.kind(controlID: controlID, gestureID: gestureID)
    }
}

enum DiagnosticPreviewState: Equatable {
    case inactive
    case active(DiagnosticContext)

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    var context: DiagnosticContext? {
        if case .active(let context) = self { return context }
        return nil
    }
}

/// What can change the diagnostic (document 28, "Interaction state machine").
enum DiagnosticEvent: Equatable {
    /// A pointer drag begins on a supported slider (`option`: Option held at mouse-down).
    case pointerDown(option: Bool)
    /// Option pressed during a drag or key-step gesture: enters with the current value.
    case optionPressedDuringGesture
    /// Option released, even mid-drag: back to the photo.
    case optionReleased
    /// Mouse-up, even with Option still held.
    case pointerUp
    /// A key step on the selected slider (`option`: Option held with `+`/`-`; ADR-085).
    case keyStep(option: Bool)
    case focusLost
    case appResigned
    case photoChanged
    case workspaceChanged
    case panelChanged
    case escape
    /// The accessible "Show adjustment preview" action (explicit toggle).
    case accessibilityToggle
}

/// The literal document 28 lifecycle. An idle Option hover never starts it; everything
/// that ends a gesture context (focus, app, photo, workspace, panel, Escape) clears it,
/// including the explicit accessibility toggle.
struct DiagnosticMachine {
    private(set) var state = DiagnosticPreviewState.inactive
    /// The accessibility toggle keeps the map on until focus/photo/workspace change or Escape.
    private(set) var explicitToggle = false

    /// Applies an event; `makeContext` supplies the context when the diagnostic enters.
    /// Returns true when the state changed.
    @discardableResult
    mutating func handle(_ event: DiagnosticEvent, makeContext: () -> DiagnosticContext?) -> Bool {
        let before = state
        switch event {
        case .pointerDown(let option), .keyStep(let option):
            if option {
                if !state.isActive, let context = makeContext() { state = .active(context) }
            }
        case .optionPressedDuringGesture:
            if !state.isActive, let context = makeContext() { state = .active(context) }
        case .optionReleased, .pointerUp:
            if !explicitToggle { state = .inactive }
        case .focusLost, .appResigned, .photoChanged, .workspaceChanged, .panelChanged, .escape:
            explicitToggle = false
            state = .inactive
        case .accessibilityToggle:
            explicitToggle.toggle()
            if explicitToggle {
                if let context = makeContext() { state = .active(context) } else { explicitToggle = false }
            } else {
                state = .inactive
            }
        }
        return state != before
    }
}
