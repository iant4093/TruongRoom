import PhotoApplication
import SwiftUI

/// The persistent save-failure banner (document 33: "Persistent actionable banner Retry /
/// Preserve recovery / Discard unsaved"; S05 brief C5-8) and the nonmodal launch-recovery
/// notice (ADR-040 item 2). Shown above every workspace; never a modal dialog.
struct SaveStatusBanners: View {
    let edits: DurableEditController

    var body: some View {
        VStack(spacing: 0) {
            if let failure = edits.failure {
                failureBanner(failure)
            }
            if let note = edits.discardNote {
                noteRow(note, identifier: "saveBanner.discardNote")
            }
            if let notice = edits.recoveryNotice {
                noticeRow(notice)
            }
            if let notice = edits.batchNotice {
                batchNoticeRow(notice)
            }
        }
    }

    private func failureBanner(_ failure: DurableEditController.SaveFailure) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(failure.message)
                .font(Theme.secondaryFont.weight(.medium))
                .accessibilityIdentifier("saveBanner.message")
                .accessibilityValue(failure.code.rawValue)
            Spacer(minLength: 8)
            if failure.canRetry {
                // No default-button shortcut: Return keeps its Library/Develop meaning.
                Button("Retry") { edits.retryFailed() }
                    .accessibilityIdentifier("saveBanner.retry")
            }
            if failure.canKeepForRecovery {
                Button("Keep for Recovery") { Task { await edits.discardFailed(preserveRecovery: true) } }
                    .accessibilityIdentifier("saveBanner.keep")
                    .help("Stop trying now; the unfinished edit is offered as a recovered edit at the next launch")
            }
            Button("Discard Unsaved") { Task { await edits.discardFailed(preserveRecovery: false) } }
                .accessibilityIdentifier("saveBanner.discard")
                .help("Drop the edits that were not saved; everything saved earlier is kept")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.18))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("saveBanner")
    }

    private func noticeRow(_ notice: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.uturn.backward.circle")
                .accessibilityHidden(true)
            // ⌘Z works in Develop on the photo's own history (Library ⌘Z undoes flag/rating/label batches).
            Text(notice + ". In Develop, ⌘Z on that photo removes it.")
                .accessibilityIdentifier("notice.recovered")
                .accessibilityValue(notice)
            Spacer(minLength: 8)
            Button("Dismiss") { edits.dismissRecoveryNotice() }
                .accessibilityIdentifier("notice.recovered.dismiss")
        }
        .font(Theme.secondaryFont)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.accentColor.opacity(0.12))
    }

    /// S05a: after a Library undo/redo that kept changed photos ("Undo: 1 photo changed since; kept").
    private func batchNoticeRow(_ notice: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .accessibilityHidden(true)
            Text(notice)
                .accessibilityIdentifier("notice.batch")
                .accessibilityValue(notice)
            Spacer(minLength: 8)
            Button("Dismiss") { edits.dismissBatchNotice() }
                .accessibilityIdentifier("notice.batch.dismiss")
        }
        .font(Theme.secondaryFont)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.12))
    }

    private func noteRow(_ note: String, identifier: String) -> some View {
        HStack {
            Text(note)
                .accessibilityIdentifier(identifier)
            Spacer(minLength: 8)
            Button("Dismiss") { edits.dismissDiscardNote() }
        }
        .font(Theme.secondaryFont)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

/// The shared nonmodal action banner (S05b: generalized from the save-failure banner, brief
/// section 7.3): an icon, a message, buttons and an optional Dismiss. Never modal, never blocks
/// quit; Return keeps its workspace meaning (no default-button shortcut).
struct ActionBannerRow: View {
    struct Action: Identifiable {
        let id: String
        let title: String
        let perform: () -> Void
    }

    let identifier: String
    let symbol: String
    let tint: Color
    let message: String
    let value: String
    let actions: [Action]
    let dismiss: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(message)
                .font(Theme.secondaryFont.weight(.medium))
                .accessibilityIdentifier(identifier + ".message")
                .accessibilityValue(value)
            Spacer(minLength: 8)
            ForEach(actions) { action in
                Button(action.title, action: action.perform)
                    .accessibilityIdentifier(identifier + ".action." + action.id)
            }
            if let dismiss {
                Button("Dismiss", action: dismiss)
                    .accessibilityIdentifier(identifier + ".dismiss")
                    .help("Hide this for 24 hours")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(tint.opacity(0.18))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}
