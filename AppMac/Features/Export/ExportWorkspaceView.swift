import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI

/// Export workspace (document 33 wireframe; S06 brief section 5): left the frozen draft, center
/// the selected target's summary and the persistent queue, right the settings (document 32
/// defaults; later options shown disabled as "arrives later"), bottom the preflight summary and
/// Queue Export. Opening this workspace never starts a job.
struct ExportWorkspaceView: View {
    @Bindable var export: ExportController

    static let settingsSections = [
        "Destination", "Naming", "Format & Size", "Color", "Image Sizing", "Output Sharpening", "Metadata", "Watermark",
    ]

    var body: some View {
        VStack(spacing: 0) {
            ExportBanners(export: export)
            WorkspaceScaffold(
                leftWidth: LayoutMetrics.exportSourceListWidth,
                rightWidth: LayoutMetrics.exportSettingsWidth,
                bottomHeight: LayoutMetrics.exportSummaryHeight,
                leftID: RegionID(identifier: "export.sources", label: "Export sources"),
                centerID: RegionID(identifier: "export.preview", label: "Export preview and results"),
                rightID: RegionID(identifier: "export.settings", label: "Export settings"),
                bottomID: RegionID(identifier: "export.summary", label: "Export summary")
            ) {
                VStack(spacing: 0) {
                    ExportDraftList(export: export)
                    // S21d: the global export presets, checkable for a multi-preset export.
                    ExportPresetList(export: export)
                }
            } center: {
                VStack(spacing: 0) {
                    ExportTargetSummary(export: export)
                    // S21c: the watermark placement preview (only while a watermark is chosen).
                    if let watermarks = export.watermarks, export.settings.watermark != nil {
                        Divider()
                        PlacementPreview(export: export, watermarks: watermarks)
                    }
                    Divider()
                    ExportQueueView(export: export)
                }
                .background(Theme.contentBackground)
            } right: {
                ExportSettingsPanel(export: export)
            } bottom: {
                summaryBar
            }
        }
        .sheet(item: $export.presetSheet) { request in
            ExportPresetSheet(export: export, request: request)
        }
    }

    private var summaryBar: some View {
        HStack(spacing: 12) {
            // S21d: "12 targets · 3 presets · 36 outputs · ≈1.4 GB est. · 2 issues" before anything is queued.
            Text(export.summaryBarText)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("export.summaryText")
                .accessibilityValue(export.summaryBarText)
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("export.fanout")
                .accessibilityValue(export.fanOutAccessibilityValue)
            if let note = export.fanOut.notes.first {
                Image(systemName: "info.circle")
                    .help(note)
                    .accessibilityLabel(note)
                    .accessibilityIdentifier("export.fanout.note")
                    .accessibilityValue(note)
            }
            if let message = export.queueMessage ?? export.queueBlockReason {
                Text(message)
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityIdentifier("export.queueMessage")
                    .accessibilityValue(message)
            }
            Spacer(minLength: 0)
            Button("Queue Export") { export.queueExport() }
                .keyboardShortcut(.defaultAction)
                .disabled(export.queueBlockReason != nil)
                .help(export.queueBlockReason ?? "Export the draft with these settings")
                .accessibilityIdentifier("export.queueButton")
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Interrupted / stopped / draft-replaced notices (nonmodal; focus stays where it was).
private struct ExportBanners: View {
    let export: ExportController

    var body: some View {
        VStack(spacing: 0) {
            if let notice = export.interruptedNotice {
                banner(notice, identifier: "export.interruptedNotice", symbol: "pause.circle")
            }
            if let text = export.banner, let job = export.bannerJob {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                    // The identifier and value sit on the text: macOS exposes no AXValue on a SwiftUI
                    // container (measured in the S06 real-use run).
                    Text(text).font(Theme.secondaryFont)
                        .accessibilityIdentifier("export.banner")
                        .accessibilityValue(text)
                    Spacer(minLength: 0)
                    Button("Retry") { export.retryFromBanner(job) }.accessibilityIdentifier("export.banner.retry")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.18))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("export.bannerRow")
            }
            if let notice = export.draftNotice {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath").accessibilityHidden(true)
                    Text(notice).font(Theme.secondaryFont)
                    Spacer(minLength: 0)
                    Button("OK") { export.dismissDraftNotice() }.accessibilityIdentifier("export.draftNotice.dismiss")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                // A `.contain` group (AXGroup) drops its accessibility value on macOS (B2-A lease 9): the value sits on
                // a static-text fact behind the group, under the group's identifier.
                .background {
                    Color.clear
                        .accessibilityElement()
                        .accessibilityAddTraits(.isStaticText)
                        .accessibilityIdentifier("export.draftNotice")
                        .accessibilityValue(notice)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("export.draftNotice.group")
            }
        }
    }

    private func banner(_ text: String, identifier: String, symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text).font(Theme.secondaryFont)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
        .accessibilityValue(text)
    }
}

/// Left (240): "Draft: N photos", Use Current Selection, rows with a status chip that is
/// text plus a symbol, never color alone (docs/33:28); ⌫ removes the selected row. The button has no
/// plain-key shortcut: `K` is Lightroom's Adjustment Brush "from any module" (keymap pass row 9.2,
/// ADR-090.3), and a SwiftUI shortcut on a plain letter would also bypass the key router's text guard.
private struct ExportDraftList: View {
    @Bindable var export: ExportController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Draft: \(export.draft.targets.count) photo\(export.draft.targets.count == 1 ? "" : "s")")
                    .font(Theme.sectionHeaderFont)
                    .accessibilityIdentifier("export.draft.title")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: LayoutMetrics.sectionHeaderHeight)
            Button("Use Current Selection") { export.useCurrentSelection() }
                .help("Replace the draft with the photos selected in Library")
                .accessibilityIdentifier("export.useSelection")
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            Divider()
            if export.draft.isEmpty {
                Text("No photos in the draft. Select photos in Library, then Use Current Selection.")
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .padding(12)
                Spacer(minLength: 0)
            } else {
                List(selection: $export.selectedRow) {
                    ForEach(Array(export.draft.targets.enumerated()), id: \.element.variantID) { index, target in
                        ExportDraftRow(export: export, target: target, index: index)
                            .tag(target.variantID)
                    }
                }
                .listStyle(.sidebar)
                .onDeleteCommand {
                    if let id = export.selectedRow { export.removeRow(id) }
                }
                .accessibilityIdentifier("export.draft.list")
            }
        }
    }
}

private struct ExportDraftRow: View {
    let export: ExportController
    let target: ExportDraftTarget
    let index: Int

    var body: some View {
        let row = export.row(target.variantID)
        let status = target.removed ? nil : row?.status
        HStack(spacing: 6) {
            Image(systemName: "photo").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                // The row's identifier and value sit on the file name (no AXValue on a SwiftUI container).
                Text(row?.fileName ?? "…").font(Theme.bodyFont).lineLimit(1).truncationMode(.middle)
                    .accessibilityIdentifier("export.draft.\(index)")
                    .accessibilityValue("variant=\(target.variantID) status=\(target.removed ? "removed" : (status?.word ?? "unknown")) "
                        + "name=\(row?.predictedName ?? "none")")
                if target.removed {
                    Text("Removed (skipped)").font(Theme.secondaryFont).foregroundStyle(.secondary)
                } else if let status {
                    Label(status.title, systemImage: status.isBlocking ? "exclamationmark.circle" : (status == .ready ? "checkmark.circle" : "pencil.circle"))
                        .font(Theme.secondaryFont)
                        .foregroundStyle(status.isBlocking ? Color.orange : .secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if target.removed {
                Button("Restore") { export.restoreRow(target.variantID) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("export.draft.\(index).restore")
            } else if status?.isBlocking == true {
                Button("Remove") { export.removeRow(target.variantID) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("export.draft.\(index).remove")
            }
        }
        .opacity(target.removed ? 0.55 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export.draft.\(index).row")
    }
}

/// Center top: the selected target's output summary and its collision outcome.
private struct ExportTargetSummary: View {
    let export: ExportController

    var body: some View {
        let row = export.selectedRow.flatMap(export.row) ?? export.report.rows.first
        VStack(alignment: .leading, spacing: 4) {
            Text("Preview, not the exported file")
                .font(Theme.secondaryFont)
                .foregroundStyle(.tertiary)
            if let row {
                Text(summary(row))
                    .font(Theme.bodyFont.monospacedDigit())
                    .accessibilityIdentifier("export.targetSummary")
                    .accessibilityValue(summary(row))
                // S21d: one line per configuration (preset) with the name it will be saved as.
                let outputs = export.fanOut.outputs.filter { $0.variantID == row.variantID }
                ForEach(outputs) { output in
                    let title = export.fanOut.configs.indices.contains(output.configIndex) ? export.fanOut.configs[output.configIndex].title : "—"
                    let folder = export.fanOut.configs.indices.contains(output.configIndex) ? export.fanOut.configs[output.configIndex].folderText : ""
                    Text("\(title): \(output.predictedName ?? output.status.title)\(folder.isEmpty ? "" : " → " + folder)")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(output.status.isBlocking ? Color.orange : .secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("export.output.\(output.configIndex)")
                        .accessibilityValue("name=\(output.predictedName ?? "none") status=\(output.status.word) collision=\(String(output.crossConfigCollision))")
                }
                if let first = outputs.first, let predicted = first.predictedName, let stem = first.stem,
                   predicted != OutputNaming.candidate(stem: stem, suffix: 1, fileExtension: first.fileExtension) {
                    Text("A file with this name exists: will be saved as \(predicted)")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("export.collisionNote")
                        .accessibilityValue(predicted)
                }
            } else {
                Text("No export targets").font(Theme.bodyFont).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summary(_ row: ExportPreflightRow) -> String {
        let size = ByteCountFormatter.string(fromByteCount: row.estimatedBytes, countStyle: .file)
        // S21b: the size the file will have; a resized output shows both ("6960 × 4640 → 2048 × 1365").
        // INT-1: a cropped photo shows its cropped frame first ("6960 × 4640, cropped 6100 × 4000 → …").
        var pixels = "\(row.orientedWidth) × \(row.orientedHeight)"
        if row.frameWidth != row.orientedWidth || row.frameHeight != row.orientedHeight {
            pixels += ", cropped \(row.frameWidth) × \(row.frameHeight)"
        }
        if row.outputWidth != row.frameWidth || row.outputHeight != row.frameHeight {
            pixels += " → \(row.outputWidth) × \(row.outputHeight)"
        }
        return "\(row.predictedName ?? row.fileName) · \(pixels) · \(export.settingsSummary) · ≈\(size) est."
    }
}

/// Center bottom: one section per job with per-output rows (S06 brief 5; C6-15).
private struct ExportQueueView: View {
    let export: ExportController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Queue").font(Theme.sectionHeaderFont)
                Spacer(minLength: 0)
                Button("Clear Finished") { export.clearFinished() }
                    .buttonStyle(.borderless)
                    .disabled(!export.jobs.contains { $0.state == .completed || $0.state == .cancelled })
                    .accessibilityIdentifier("export.clearFinished")
            }
            .padding(.horizontal, 12)
            .frame(height: LayoutMetrics.sectionHeaderHeight)
            Divider()
            if export.visibleJobs.isEmpty {
                EmptyRegionMessage("No exports yet", detail: "Queued exports appear here with their progress.")
            } else {
                ScrollView {
                    // One lazy child per job; a job's item rows are built with it, and the whole queue is
                    // built again at every switch to Export (the workspace view is replaced). Measured
                    // (S07 review F4, 2026-10-10): the switch holds the main actor 150–220 ms with a
                    // 60-item job listed. Two changes were tried and are NOT in this view:
                    // - every row as a child of the lazy stack: no gain (the rows on screen are built
                    //   either way), and rows then need a (job, item) identity;
                    // - a tappable text instead of the Reveal button in each row: the switch came down
                    //   to about 100 ms (a hosted view of 45 rows: 63 ms with buttons, 29 ms without).
                    //   It was taken out together with the first while an S06 cancel timing was being
                    //   chased that turned out not to depend on this view; it is the candidate for a
                    //   follow-up, with the keyboard and VoiceOver behavior of the row checked.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(export.visibleJobs.enumerated()), id: \.element.jobID) { index, job in
                            ExportJobSection(export: export, job: job, index: index)
                            Divider()
                        }
                    }
                }
                .accessibilityIdentifier("export.queue")
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct ExportJobSection: View {
    let export: ExportController
    let job: ExportJobSummary
    let index: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Export \(job.counts.outputs) photo\(job.counts.outputs == 1 ? "" : "s") · \(job.format.title) · \(job.destinationName)")
                        .font(Theme.bodyFont.weight(.medium))
                    // The job's identifier and value sit on its status line (no AXValue on a SwiftUI container).
                    // S21e: catalog values that were not written (over a bound) are counted here and
                    // listed per file in the tooltip; each item row says its own.
                    Text("\(export.stateText(job)) · \(export.progressText(job))\(export.notesText(job))")
                        .font(Theme.secondaryFont.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help(export.notesDetail(job) ?? export.progressText(job))
                        .accessibilityIdentifier("export.job.\(index)")
                        .accessibilityValue(export.accessibilityValue(job))
                }
                Spacer(minLength: 0)
                actions
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("export.job.\(index).row")
            ForEach(Array(export.items(of: job.jobID).enumerated()), id: \.element.itemID) { itemIndex, item in
                ExportItemRow(export: export, job: job, item: item, jobIndex: index, itemIndex: itemIndex)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder private var actions: some View {
        switch job.state {
        case .queued, .running:
            Button("Cancel") { export.cancel(job.jobID) }
                .disabled(export.isCancelling(job))
                .accessibilityIdentifier("export.job.\(index).cancel")
        case .interrupted:
            Button("Resume") { export.resume(job.jobID) }.accessibilityIdentifier("export.job.\(index).resume")
            Button("Discard") { export.discard(job.jobID) }.accessibilityIdentifier("export.job.\(index).discard")
        case .failed:
            Button("Retry") { export.retry(job.jobID) }.accessibilityIdentifier("export.job.\(index).retry")
            Button("Discard") { export.discard(job.jobID) }.accessibilityIdentifier("export.job.\(index).discard")
        case .cancelled, .completed:
            if job.counts.failed + job.counts.cancelled > 0 {
                Button("Retry") { export.retry(job.jobID) }.accessibilityIdentifier("export.job.\(index).retry")
            }
        }
        Button("Reveal Folder") { export.reveal(job.jobID, item: nil) }
            .accessibilityIdentifier("export.job.\(index).reveal")
    }
}

private struct ExportItemRow: View {
    let export: ExportController
    let job: ExportJobSummary
    let item: ExportItemRecord
    let jobIndex: Int
    let itemIndex: Int

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(item.outputSubpath.map { $0 + "/" + item.outputName } ?? item.outputName)
                .font(Theme.secondaryFont).lineLimit(1).truncationMode(.middle)
                .accessibilityIdentifier("export.item.\(jobIndex).\(itemIndex)")
                .accessibilityValue(ExportJobPresentation.itemAccessibilityValue(item))
            // S21e: "Done · 1 metadata note"; the note itself ("Not written: …") is the tooltip.
            Text(text).font(Theme.secondaryFont).foregroundStyle(.secondary).lineLimit(1)
                .help(ExportJobPresentation.itemNote(state: item.state, outcomeDetail: item.outcomeDetail) ?? text)
                .accessibilityIdentifier("export.item.\(jobIndex).\(itemIndex).status")
            Spacer(minLength: 0)
            if item.state == .failed {
                Button("Retry") { export.retryItem(job.jobID, item.itemID) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("export.item.\(jobIndex).\(itemIndex).retry")
            }
            if item.state == .succeeded {
                Button("Reveal in Finder") { export.reveal(job.jobID, item: item) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("export.item.\(jobIndex).\(itemIndex).reveal")
            }
        }
        .padding(.leading, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export.item.\(jobIndex).\(itemIndex).row")
    }

    private var symbol: String {
        switch item.state {
        case .succeeded: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        case .cancelled, .skipped: "minus.circle"
        case .promoting: "arrow.down.circle"
        case .pending: "circle"
        }
    }

    private var text: String { export.itemText(item, of: job) }
}

/// Right (320): document 32 defaults; later options disabled with "arrives later" (never
/// enabled-looking, docs/33:59). S21c: Watermark is its own section. S21a: Format & Size, Color and Metadata are their own sections
/// (ExportFormatSection, ExportColorSection, ExportMetadataSection); every combination a format
/// cannot write is shown disabled with its reason. S21b: Image Sizing (resize modes, Don't
/// enlarge, resolution) and Output Sharpening follow Color, in the order of the S21 brief 5.6.
private struct ExportSettingsPanel: View {
    let export: ExportController

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // S21d: destination modes, subfolder and write grants; filename template v2.
                ExportDestinationSection(export: export)
                Divider()

                ExportNamingSection(export: export)
                Divider()

                ExportFormatSection(export: export)
                Divider()

                ExportColorSection(export: export)
                Divider()

                ExportSizeSection(export: export)
                Divider()

                ExportSharpeningSection(export: export)
                Divider()

                ExportMetadataSection(export: export)
                Divider()

                // S21c: Export ▸ Watermark (WatermarkSection.swift).
                if let watermarks = export.watermarks {
                    WatermarkSection(export: export, watermarks: watermarks)
                } else {
                    PanelSectionHeader(title: "Watermark", dimmed: true)
                    Text("Watermarks are unavailable in this window").font(Theme.secondaryFont).foregroundStyle(.tertiary)
                        .padding(.horizontal, 12).padding(.bottom, 10)
                }
                Divider()

                // S21d: Save as Preset… sits at the bottom of the panel (S21 brief 5.6).
                HStack {
                    Button("Save as Preset…") { export.beginSaveAs() }
                        .disabled(export.presetLibrary == nil || export.settings.validationProblem != nil || export.templateProblem != nil)
                        .help(export.presetLibrary == nil ? "Presets are not available in this launch" : "Save these settings as a preset for every catalog")
                        .accessibilityIdentifier("export.presets.saveAs")
                    if let loaded = export.loadedPresetID, let preset = export.presetEntries.compactMap(\.preset).first(where: { $0.id == loaded }) {
                        Text("Loaded: \(preset.name)").font(Theme.secondaryFont).foregroundStyle(.secondary).lineLimit(1)
                            .accessibilityIdentifier("export.presets.loaded")
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
        }
    }
}
