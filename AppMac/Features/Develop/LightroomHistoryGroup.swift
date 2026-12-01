import Observation
import PhotoContracts
import PhotoDomain
import SwiftUI

/// The read-only "Lightroom history (read-only)" group of the History panel (S23b; ADR-050.5;
/// S23 brief section 8): an imported photo's Lightroom step names and dates, collapsed under its
/// "Imported from Lightroom" step. The rows are not buttons: they are no undo targets and viewing
/// them creates no history step. The same model gives Develop its inline notes (local
/// adjustments kept but not applied; an offline original).
@MainActor
@Observable
final class LightroomHistoryGroupModel {
    private(set) var info: LightroomVariantImportInfo?
    private(set) var variantID: VariantID?
    var expanded = false

    @ObservationIgnored private let load: @Sendable (VariantID) async -> LightroomVariantImportInfo?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(load: @escaping @Sendable (VariantID) async -> LightroomVariantImportInfo?) {
        self.load = load
    }

    func setActive(_ id: VariantID?) {
        guard id != variantID else { return }
        variantID = id
        info = nil
        expanded = false
        task?.cancel()
        guard let id else { return }
        let load = self.load
        task = Task { [weak self] in
            let info = await load(id)
            guard !Task.isCancelled, let self, self.variantID == id else { return }
            self.info = info
        }
    }

    /// S23c: the active photo's facts changed (relinked, merged): read them again.
    func reload() {
        let id = variantID
        variantID = nil
        setActive(id)
    }

    /// `rows=… outcome=… masks=… offline=…` for the UI tests (empty when not imported). S23c appends
    /// ` settings=<n> merged=<bool> proxy=<bool>` only when one of them is set (S23b's value unchanged).
    var accessibilityValue: String {
        guard let info else { return "" }
        let base = "rows=\(info.history.count) outcome=\(info.outcome.rawValue) masks=\(info.masksPending) offline=\(info.offline)"
        guard !info.fullSettingsPositions.isEmpty || info.mergedOnRelink || info.hasSmartPreview else { return base }
        return base + " settings=\(info.fullSettingsPositions.count) merged=\(info.mergedOnRelink) proxy=\(info.hasSmartPreview)"
    }
}

struct LightroomHistoryGroupView: View {
    @Bindable var model: LightroomHistoryGroupModel

    var body: some View {
        if let info = model.info {
            VStack(alignment: .leading, spacing: 2) {
                if info.masksPending > 0 {
                    PanelNote(text: LightroomImportReportText.masksNote(info.masksPending), identifier: "develop.lightroom.masksNote")
                }
                if info.offline, !info.hasSmartPreview {
                    PanelNote(text: LightroomImportReportText.offlineNote, identifier: "develop.lightroom.offlineNote")
                }
                // S23c: a variant re-created on an existing photo when its original was relinked (ADR-050.3).
                if info.mergedOnRelink {
                    PanelNote(text: "Imported from Lightroom; its original turned out to be a photo already in this catalog, so these "
                              + "settings were added to it as a new version (nothing was overwritten).", identifier: "develop.lightroom.mergedNote")
                }
                if !info.history.isEmpty {
                    DisclosureGroup(isExpanded: $model.expanded) {
                        // Lease 12 round 2 (orchestrator 2026-11-08, INDEX 134): the group's own identifier below replaced every
                        // content element's identifier on macOS 27 (all step rows read `develop.lightroomHistory`), so
                        // `develop.lightroomHistory.row.N` never existed. The rows sit in one `.contain` element with its own
                        // identifier; the spacing keeps the group's observed 8 pt layout.
                        VStack(alignment: .leading, spacing: 8) {
                            Text(LightroomImportReportText.historyGroupNote)
                                .font(Theme.secondaryFont)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 12)
                            // Newest first, like the History panel; plain text rows (no action).
                            ForEach(Array(info.history.reversed().enumerated()), id: \.offset) { index, step in
                                HStack(spacing: 6) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .frame(width: 16)
                                    Text(step.name)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    // S23c (Keep full Lightroom history): the step's settings are kept, still read-only.
                                    if info.fullSettingsPositions.contains(step.position) {
                                        Text("settings kept")
                                            .font(Theme.secondaryFont)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .font(Theme.secondaryFont)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .frame(height: 20)
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("develop.lightroomHistory.row.\(index)")
                                .accessibilityLabel("Lightroom step \(step.name), read-only")
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("develop.lightroomHistory.rows")
                    } label: {
                        Text("\(LightroomImportReportText.historyGroupTitle) · \(info.history.count)")
                            .font(Theme.secondaryFont)
                    }
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("develop.lightroomHistory")
                }
            }
            // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
            // a static-text fact behind the group, under the group's identifier.
            .background {
                Color.clear
                    .accessibilityElement()
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityIdentifier("develop.lightroom")
                    .accessibilityValue(model.accessibilityValue)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("develop.lightroom.group")
        }
    }
}
