import Foundation
import PhotoDomain

/// What the Export workspace says about one job (the row's text, its accessibility value, its
/// items' text and the toolbar's Jobs text), as pure functions so the wording is unit-tested.
///
/// Two states exist only in the interface, on top of the catalog's job state, while the job is
/// still `queued` or `running` in the catalog:
/// - **cancelling**: the user asked to cancel and the durable cancel is being saved (review R2);
/// - **cancelNotSaved**: the cancel could not be saved (review F3). The export's work **has
///   stopped** (its token is cancelled), so nothing here may still say it is running, rendering,
///   saving or exporting (G3 of the S06 re-check): the row says "Stopped (cancel not saved)", the
///   accessibility value `state=stopped stage=none`, open items "Stopped", and the toolbar
///   "Export stopped 0/3 (cancel not saved)".
public enum ExportJobPresentation {
    public enum Overlay: Sendable, Hashable {
        case none
        case cancelling
        case cancelNotSaved
    }

    /// The overlay that applies: only a job the catalog still records as open can be cancelling
    /// or stopped-without-a-saved-cancel.
    public static func overlay(_ job: ExportJobSummary, cancelling: Bool, cancelNotSaved: Bool) -> Overlay {
        guard job.state == .queued || job.state == .running else { return .none }
        if cancelling { return .cancelling }
        return cancelNotSaved ? .cancelNotSaved : .none
    }

    /// The `state=` word of the accessibility value.
    public static func stateWord(_ job: ExportJobSummary, overlay: Overlay) -> String {
        switch overlay {
        case .cancelling: "cancelling"
        case .cancelNotSaved: "stopped"
        case .none: job.state.rawValue
        }
    }

    /// `job=<uuid> state=running done=4 failed=0 cancelled=0 pending=8 skipped=0 total=12
    /// stage=encoding error=none` (S06 brief 5). The stage is reported only while the job really
    /// runs: a stopped job has `stage=none`.
    public static func accessibilityValue(_ job: ExportJobSummary, overlay: Overlay, stage: ExportStage?) -> String {
        let shownStage = job.state == .running && overlay != .cancelNotSaved ? (stage?.rawValue ?? "none") : "none"
        return "job=\(job.jobID) state=\(stateWord(job, overlay: overlay)) done=\(job.counts.succeeded) failed=\(job.counts.failed) "
            + "cancelled=\(job.counts.cancelled) pending=\(job.counts.pending) skipped=\(job.counts.skipped) total=\(job.counts.total) "
            + "stage=\(shownStage) error=\(job.errorCode?.rawValue ?? "none")"
    }

    public static func stateText(_ job: ExportJobSummary, overlay: Overlay, stage: ExportStage?) -> String {
        switch overlay {
        case .cancelling: return "Cancelling…"
        case .cancelNotSaved: return "Stopped (cancel not saved)"
        case .none: break
        }
        return switch job.state {
        case .queued: "Queued"
        case .running: stage?.title ?? "Running"
        case .interrupted: "Interrupted"
        case .cancelled: "Cancelled"
        case .completed: "Completed"
        case .failed: "Stopped"
        }
    }

    /// One item's text. In a stopped job no open item is "Saving" or "Waiting". S21e: a completed
    /// item whose record lists catalog values that were not written says so: "Done · 1 metadata note".
    public static func itemText(state: ExportItemState, outcomeDetail: String?, jobState: ExportJobState, overlay: Overlay) -> String {
        switch state {
        case .succeeded:
            let notes = ExportNotWrittenNote.entries(in: outcomeDetail).count
            return notes == 0 ? "Done" : "Done · " + ExportNotWrittenNote.countText(notes)
        case .failed: return outcomeDetail ?? "Failed"
        case .cancelled: return "Cancelled"
        case .skipped: return "Skipped"
        case .promoting: return overlay == .cancelNotSaved ? "Stopped" : "Saving"
        case .pending: return overlay == .cancelNotSaved ? "Stopped" : (jobState == .running ? "Waiting" : "Pending")
        }
    }

    /// S21e: the metadata note of a completed item ("Not written: Title (longer than 1,024 bytes)."),
    /// for the row's tooltip; nil for an item without one or one that did not complete.
    public static func itemNote(state: ExportItemState, outcomeDetail: String?) -> String? {
        state == .succeeded ? ExportNotWrittenNote.note(in: outcomeDetail) : nil
    }

    /// The item row's accessibility value (S06 brief 5): `state=… name=… attempt=… code=…
    /// config=… subpath=… notes=<count>`, and, only when there is a metadata note, ` note=<its
    /// text>` as the **last** part (the text holds spaces; every key before it is one word).
    public static func itemAccessibilityValue(_ item: ExportItemRecord) -> String {
        let note = itemNote(state: item.state, outcomeDetail: item.outcomeDetail)
        let count = note == nil ? 0 : ExportNotWrittenNote.entries(in: item.outcomeDetail).count
        return "state=\(item.state.rawValue) name=\(item.outputName) attempt=\(item.attempt) code=\(item.outcomeCode ?? "none") "
            + "config=\(item.configIndex) subpath=\(item.outputSubpath ?? "none") notes=\(count)" + (note.map { " note=" + $0 } ?? "")
    }

    /// S21e: what a job's status line adds about its completed items' metadata notes
    /// (" · 2 metadata notes" over all of them), or "" when there is none.
    public static func jobNotesText(items: [ExportItemRecord]) -> String {
        let count = items.reduce(0) { $0 + (itemNote(state: $1.state, outcomeDetail: $1.outcomeDetail) == nil ? 0 : ExportNotWrittenNote.entries(in: $1.outcomeDetail).count) }
        return count == 0 ? "" : " · " + ExportNotWrittenNote.countText(count)
    }

    /// S21e: every metadata note of a job's completed items, one line per item ("IMG_0001.jpg: Not
    /// written: …"), for the status line's tooltip; nil when there is none.
    public static func jobNotesDetail(items: [ExportItemRecord]) -> String? {
        let lines = items.compactMap { item in itemNote(state: item.state, outcomeDetail: item.outcomeDetail).map { "\(item.outputName): \($0)" } }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The toolbar's Jobs text: "Exporting 4/12" for the running (else the first queued) job;
    /// "Export stopped 0/3 (cancel not saved)" when that job's cancel could not be saved.
    public static func toolbarText(jobs: [ExportJobSummary], cancelNotSaved: Set<JobID>) -> String? {
        guard let job = jobs.first(where: { $0.state == .running }) ?? jobs.first(where: { $0.state == .queued }) else { return nil }
        let progress = "\(job.counts.succeeded)/\(job.counts.outputs)"
        return cancelNotSaved.contains(job.jobID) ? "Export stopped \(progress) (cancel not saved)" : "Exporting \(progress)"
    }
}
