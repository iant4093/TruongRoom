import PhotoApplication
import PhotoDomain
import SwiftUI

/// The S23c sheet (document 33: unsupported and pending states explicit, never color-only): the
/// list of Lightroom imports with their offline folders (*Locate Folder…*, *Remove Imported
/// Photos…*), the check's progress, the review of what a relink will do, and its result.
struct LocateOriginalSheet: View {
    @Bindable var controller: LocateOriginalController

    var body: some View {
        LocateOriginalSheetLayout { content } footer: { footer }
        .overlay(alignment: .topTrailing) {
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("lrRelink.status")
                .accessibilityLabel("Relink state")
                .accessibilityValue(controller.statusValue)
        }
    }

    @ViewBuilder private var content: some View {
        switch controller.phase {
        case .idle, .list:
            list
        case .checking(let checked, let total):
            progress(total == 0 ? "Checking files…" : "Checking file \(checked) of \(total)…")
        case .review:
            if let plan = controller.plan {
                LocateOriginalReview(plan: plan, mismatches: controller.mismatches, planValue: controller.planValue,
                                     isConfirmed: { controller.confirmed.contains($0) }, toggle: { controller.toggle($0) })
            }
        case .relinking(let done, let total):
            progress("Relinking \(done) of \(total)…")
        case .done:
            resultView
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Text("The relink stopped").font(Theme.sectionHeaderFont)
                Text(message)
                    .font(Theme.bodyFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("lrRelink.message")
                    .accessibilityValue(message)
                Text("Photos relinked before it stopped stay relinked; checking the folder again continues with the rest.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if controller.imports.isEmpty {
                    Text("This catalog has no Lightroom import.")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(controller.imports.enumerated()), id: \.element.importID) { index, summary in
                    importRow(summary, index: index)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("lrRelink.list")
    }

    private func importRow(_ summary: LightroomImportSummary, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(summary.intent.catalogFileName)
                    .font(Theme.sectionHeaderFont)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(summary.importedVariants) photos · \(summary.jobState)")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("lrRelink.import.\(index).counts")
                    .accessibilityValue("imported=\(summary.importedVariants);offline=\(summary.offlineAssets);state=\(summary.jobState)")
                Spacer()
                Button("Remove Imported Photos…") { controller.removeImportedPhotos(summary) }
                    .disabled(!controller.catalogWritable || summary.importedVariants == 0 || summary.jobState == "running")
                    .help("Removes this import's photos from the catalog (one undo step). Files are not touched.")
                    .accessibilityIdentifier("lrRelink.import.\(index).remove")
            }
            let roots = controller.roots.filter { $0.importID == summary.importID }
            if roots.isEmpty {
                Text("No offline folders.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
            }
            ForEach(roots) { root in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(root.lrName.isEmpty ? "Lightroom folder" : root.lrName)
                            .font(Theme.bodyFont)
                        // The other machine's path: shown here only (C23-7), never logged.
                        Text(root.lrAbsolutePath)
                            .font(Theme.secondaryFont)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Text("\(root.offline) offline · \(root.relinked) relinked · \(root.merged) added to existing photos")
                        .font(Theme.secondaryFont)
                        .monospacedDigit()
                        .accessibilityIdentifier("lrRelink.root.\(root.lrIDLocal).counts")
                        .accessibilityValue("offline=\(root.offline);relinked=\(root.relinked);merged=\(root.merged)")
                    Button("Locate Folder…") { controller.locateFolder(root) }
                        .disabled(root.offline == 0 || !controller.catalogWritable)
                        .accessibilityIdentifier("lrRelink.root.\(root.lrIDLocal).locate")
                }
                .padding(.leading, 12)
            }
        }
    }

    private func progress(_ text: String) -> some View {
        VStack(spacing: 12) {
            Spacer()
            ProgressView()
            Text(text)
                .font(Theme.secondaryFont)
                .monospacedDigit()
                .accessibilityIdentifier("lrRelink.progress")
                .accessibilityValue(text)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    /// The facts that differ or are missing, one per line (``LightroomRelinkText/confirmationLines(_:)``).
    static func mismatchText(_ candidate: LightroomRelinkCandidate) -> String {
        let lines = LightroomRelinkText.confirmationLines(candidate)
        return (lines.isEmpty ? ["This file differs from what Lightroom recorded."] : lines).joined(separator: "\n") + "\nRelink anyway?"
    }

    private var resultView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let result = controller.result {
                countRow(result.relinked, "relinked: the original is online again", id: "result.relinked")
                countRow(result.merged, "added as new versions of photos already in the catalog", id: "result.merged")
                countRow(result.skipped + result.changedSinceCheck, "not relinked (changed since the check, or no longer offline)", id: "result.skipped")
                countRow(result.notApplied, "left offline (not found, needing confirmation and not ticked, or unusable)", id: "result.notApplied")
                // Orchestrator decision 1: the relink report, one line per photo, with how each binding was decided
                // (and, for a merge, the history collapsed into one step).
                if !result.report.isEmpty {
                    Text("Relink report")
                        .font(Theme.sectionHeaderFont)
                        .padding(.top, 6)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(result.report.enumerated()), id: \.offset) { index, line in
                                Text("\(line.fileName): \(LightroomRelinkText.reportLine(line))")
                                    .font(Theme.secondaryFont)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("lrRelink.report.\(index)")
                                    .accessibilityValue("outcome=\(line.outcome.rawValue);decidedBy=\(line.decidedBy?.rawValue ?? "none")")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                }
                // Batch B1-I: settings that needed the original are not applied by a relink in this build (S23d).
                if controller.settingsWaiting > 0, result.relinked + result.merged > 0 {
                    Text("\(controller.settingsWaiting) photos have settings waiting for their original; they are listed in the import report")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("lrRelink.waitingSettings")
                        .accessibilityValue("\(controller.settingsWaiting)")
                }
            }
            Spacer()
        }
        .overlay(alignment: .topTrailing) {
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("lrRelink.result")
                .accessibilityValue(controller.resultValue)
        }
    }

    private func countRow(_ count: Int, _ label: String, id: String) -> some View { Self.countRow(count, label, id: id) }

    static func countRow(_ count: Int, _ label: String, id: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(count)")
                .monospacedDigit()
                .frame(minWidth: 40, alignment: .trailing)
                .accessibilityIdentifier("lrRelink.count.\(id)")
                .accessibilityValue("\(count)")
            Text(label)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Theme.secondaryFont)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let notice = controller.notice {
                Text(notice)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("lrRelink.notice")
                    .accessibilityValue(notice)
            }
            Spacer()
            switch controller.phase {
            case .checking:
                Button("Cancel") { controller.cancelCheck() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("lrRelink.cancel")
            case .review:
                Button("Back") { controller.backToList() }
                    .accessibilityIdentifier("lrRelink.back")
                Button(controller.relinkCount == 1 ? "Relink 1 Photo" : "Relink \(controller.relinkCount) Photos") { controller.relink() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(controller.relinkCount == 0)
                    .accessibilityIdentifier("lrRelink.confirm")
            case .relinking:
                EmptyView()
            case .done, .failed:
                Button("Back") { controller.backToList() }
                    .accessibilityIdentifier("lrRelink.back")
                Button("Close") { controller.closeSheet() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("lrRelink.close")
            case .idle, .list:
                Button("Close") { controller.closeSheet() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("lrRelink.close")
            }
        }
    }
}

/// The sheet's frame: the title, the explanation, the phase's content and the footer (S23c). Shared with the hosted
/// check of the review at the sheet's minimum size (B1ILocateOriginalReviewVisibleTests).
struct LocateOriginalSheetLayout<Content: View, Footer: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Lightroom Imports")
                .font(.headline)
            Text("Photos whose originals were not on this Mac at import are offline. Point TruongRoom at where they are now; "
                 + "it reads each file to check it is the same photo. Nothing is written to your files or to Lightroom.")
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            content
            Divider()
            footer
        }
        .padding(20)
        .frame(minWidth: 680, idealWidth: 760, minHeight: 440, idealHeight: 580)
    }
}

/// The review of what a relink will do (S23c), with the files that need the user's confirmation.
///
/// Lease 12 round 2 (orchestrator 2026-11-08, INDEX 134): at the sheet's 440 pt minimum the first mismatch row sat below the
/// scroll view's visible area while Relink was disabled ("Relink 0 Photos"), and the overlay scroller was not drawn, so the
/// only control to act on was out of sight. When the review shows mismatches it scrolls the first one into view, and the
/// scroll indicators are shown. Every text wraps (no truncation).
struct LocateOriginalReview: View {
    let plan: LightroomRelinkPlan
    let mismatches: [LightroomRelinkCandidate]
    let planValue: String
    let isConfirmed: (AssetID) -> Bool
    let toggle: (AssetID) -> Void

    static let firstMismatchID = "lrRelink.firstMismatch"

    private func countRow(_ count: Int, _ label: String, id: String) -> some View { LocateOriginalSheet.countRow(count, label, id: id) }

    /// Scrolls the first mismatch row into view (its bottom edge at the visible area's bottom), so its checkbox can be seen.
    private func revealFirstMismatch(_ proxy: ScrollViewProxy) {
        guard !mismatches.isEmpty else { return }
        proxy.scrollTo(Self.firstMismatchID, anchor: .bottom)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Folder “\(plan.root.displayName)”")
                        .font(Theme.sectionHeaderFont)
                    // Batch B1-I follow-up round 2 (orchestrator decision 1): the identity rule, stated before the counts.
                    Text(LightroomRelinkText.rule)
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("lrRelink.rule")
                    countRow(plan.count(.matches) - plan.candidates.filter { $0.check == .matches && $0.predictedMerge != nil }.count,
                             "will be relinked (name, pixel size and capture time match Lightroom's)", id: "relink")
                    countRow(plan.predictedMerges,
                             "are byte-identical to a photo already in this catalog: their Lightroom edits become new versions of it (nothing is overwritten)",
                             id: "merge")
                    countRow(plan.count(.notFound), "were not found in this folder (they stay offline)", id: "notFound")
                    countRow(plan.count(.unreadable) + plan.count(.locationTaken),
                             "cannot be used (unreadable, or another photo's original that changed since it was imported)", id: "unusable")
                    if !mismatches.isEmpty {
                        countRow(mismatches.count, "need your confirmation (not relinked unless ticked)", id: "confirm")
                        Text(LightroomRelinkText.confirmationHeading)
                            .font(Theme.bodyFont)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 6)
                            .accessibilityIdentifier("lrRelink.confirmationHeading")
                        ForEach(Array(mismatches.enumerated()), id: \.element.id) { index, candidate in
                            LocateOriginalMismatchRow(index: index, fileName: candidate.original.fileName,
                                                      facts: LocateOriginalSheet.mismatchText(candidate),
                                                      isOn: Binding(get: { isConfirmed(candidate.original.assetID) },
                                                                    set: { _ in toggle(candidate.original.assetID) }))
                            .id(index == 0 ? Self.firstMismatchID : "lrRelink.mismatchRow.\(index)")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.visible)
            .onAppear { revealFirstMismatch(proxy) }
            .onChange(of: mismatches.map(\.id)) { revealFirstMismatch(proxy) }
        }
        .overlay(alignment: .topTrailing) {
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("lrRelink.plan")
                .accessibilityValue(planValue)
        }
    }
}

/// One file of the review that needs the user's confirmation: the checkbox, titled with the file name only, and below it,
/// indented under that name, each fact that differs or is missing with both values (the two capture times).
///
/// S23c C5 (lease 12 round 2): the facts used to sit inside the checkbox Toggle's label. macOS exposes a checkbox's label
/// as its title, not as children, so `lrRelink.mismatch.N.facts` never existed for accessibility and VoiceOver read the
/// facts as part of the checkbox's name. The facts are a sibling element now, with their own identifier and value.
struct LocateOriginalMismatchRow: View {
    let index: Int
    let fileName: String
    let facts: String
    @Binding var isOn: Bool

    /// The checkbox's box and its gap to the title, so the facts line up under the file name as they did in the label.
    static let factsIndent: CGFloat = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: $isOn) { Text(fileName) }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("lrRelink.mismatch.\(index)")
                .accessibilityValue(isOn ? "use" : "skip")
            Text(facts)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Self.factsIndent)
                .accessibilityIdentifier("lrRelink.mismatch.\(index).facts")
                .accessibilityValue(facts)
        }
    }
}
