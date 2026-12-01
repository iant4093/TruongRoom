import PhotoApplication
import PhotoDomain

/// When Develop shows the recipe of a preset just applied to the active photo.
///
/// Every other one-photo edit sets the shown values itself when it is submitted (a slider's
/// gesture, Auto Tone, a reset). A preset's recipe is built only when the durable controller
/// queues its command, after the submit call returns, so Develop shows the predicted head then:
/// before the commit lands, as Lightroom shows a preset at once (S22a campaign, lease 12; the
/// display used to stay at the old values until the photo was opened again).
///
/// Only the newest command submitted for the active photo refreshes the display. An edit made
/// after the preset but queued after it keeps its own shown values until its own queueing, which
/// then shows the head (the preset and that edit). Undo, redo, a history click, a snapshot, a
/// discarded failure and a decoder update show their predicted heads through
/// ``DurableEditController/onPredictedHeadChanged``; ``shown(_:)`` notes that.
struct QueuedPresetDisplay {
    private(set) var lastSubmitted: CommandID?
    /// The photo with a preset command queued whose recipe has not been shown yet.
    private(set) var awaiting: VariantID?

    /// The photo whose predicted head Develop shows now, or nil.
    mutating func observe(_ event: DurableEditController.Event, active: VariantID?) -> VariantID? {
        switch event {
        case let .submitted(command, variant, _, _, _):
            if variant == active { lastSubmitted = command }
            return nil
        case let .queued(command, variant, kind, _, _, _, _):
            guard let active, variant == active else { return nil }
            if kind == EditCommandKind.applyPreset { awaiting = variant }
            guard awaiting == variant, command == lastSubmitted else { return nil }
            return variant
        default:
            return nil
        }
    }

    /// The predicted head of `variant` is on screen (from here or another prediction).
    mutating func shown(_ variant: VariantID) {
        if awaiting == variant { awaiting = nil }
    }
}
