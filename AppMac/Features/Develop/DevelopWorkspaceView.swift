import PhotoApplication
import PhotoDomain
import SwiftUI

/// Develop workspace (documents 02/33; S04; S22a adds the Presets section and the preset
/// preview banner): left Navigator/Presets/Snapshots/History, the
/// MTKView canvas with its preview and coverage labels, right histogram (S09) with the
/// adjustment stack (Basic: Exposure and the S09 tone rows; S17a adds the read-only Lens Corrections
/// status), bottom filmstrip. S20b: the Snapshots and History panels are real
/// (``SnapshotsPanelView``, ``HistoryPanelView``). S20d: the canvas region hosts the before/after
/// layouts (``BeforeAfterCanvasArea``).
/// Everything not implemented is an honest, non-interactive empty state.
struct DevelopWorkspaceView: View {
    let contentWidth: CGFloat
    let develop: DevelopController
    @State private var showCoverageDetails = false

    /// Default adjustment order (document 02). Later panels are inserted deliberately.
    static let adjustmentPanels = [
        "Basic", "Tone Curve", "Color Mixer", "Color Grading",
        "Detail", "Lens Corrections", "Transform", "Effects",
    ]

    var body: some View {
        let widths = LayoutMetrics.sidebarWidths(forContentWidth: contentWidth)
        WorkspaceScaffold(
            leftWidth: widths.left,
            rightWidth: widths.right,
            bottomHeight: LayoutMetrics.filmstripHeight,
            leftID: RegionID(identifier: "develop.left", label: "Develop left panel"),
            centerID: RegionID(identifier: "develop.canvas", label: "Photo canvas"),
            rightID: RegionID(identifier: "develop.right", label: "Develop right panel"),
            bottomID: RegionID(identifier: "develop.filmstrip", label: "Filmstrip")
        ) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        PanelSection(title: "Navigator", emptyText: "The navigator arrives in a later build")
                        // S22a: imported Lightroom-format presets (the app ships none, ADR-018). The
                        // proxy keeps the arrow-key row visible.
                        if let presets = develop.presetsPanel {
                            PresetsPanelView(panel: presets, scrollProxy: proxy)
                        } else {
                            PanelSection(title: "Presets", emptyText: "Presets are unavailable in this session")
                        }
                        SnapshotsPanelView(develop: develop)
                        HistoryPanelView(develop: develop)
                    }
                }
            }
        } center: {
            VStack(spacing: 0) {
                canvasHeader
                ZStack(alignment: .top) {
                    Theme.canvasSurround
                    // S20d: the canvas, or the before/after layouts (`\`, Y, ⌥Y, ⇧Y) around it.
                    BeforeAfterCanvasArea(develop: develop)
                    // S16: the crop overlay sits exactly over the canvas while the crop tool is open
                    // (document 33: handles on the canvas; the canvas itself never moves).
                    if develop.cropTool.isActive {
                        HostedAppKitView(view: develop.cropTool.overlay)
                    }
                    canvasOverlay
                    decoderBanner
                }
                canvasFooter
            }
        } right: {
            VStack(alignment: .leading, spacing: 0) {
                histogram
                Divider()
                // S16: the tool strip under the histogram (document 33: Crop · Heal · Mask); the
                // crop controls appear under it while the crop tool is open.
                DevelopToolStrip(develop: develop)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        PanelSectionHeader(title: "Basic")
                        // S10: Treatment Color | Black & White (Panels/PresenceSection.swift).
                        TreatmentRow(develop: develop)
                        // S09: Exposure plus the Basic tone rows and Auto (BasicTonePanel.swift).
                        BasicPanelView(develop: develop)
                        // S10: Presence (Vibrance, Saturation) is inside BasicPanelView's PresenceSection (with S14's rows).
                        // S19d-1: RAW-only controls are shown as unavailable, with the reason,
                        // while a rendered (JPEG/HEIC/TIFF/PNG) photo is open (document 33).
                        if let note = develop.rawOnlyControlsNote {
                            Text(note)
                                .font(Theme.secondaryFont)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 6)
                                .accessibilityIdentifier("develop.rawOnlyControls")
                                .accessibilityValue(note)
                        }
                        // S23c: an offline Lightroom original: its Smart Preview proxy, or how to relink it.
                        if let note = develop.lightroomProxyNote {
                            Text(note)
                                .font(Theme.secondaryFont)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 6)
                                .accessibilityIdentifier("develop.lightroomProxy")
                                .accessibilityValue(note)
                        }
                        Divider()
                        ForEach(Self.adjustmentPanels.dropFirst(), id: \.self) { name in
                            if name == "Detail" {
                                // S13: Sharpening and Noise Reduction (Panels/DetailPanel.swift).
                                DetailPanel(develop: develop)
                            } else if name == "Color Mixer" {
                                // S10: HSL (Hue, Saturation, Luminance, All) or the B&W mix (Panels/ColorMixerPanel.swift).
                                ColorMixerPanel(develop: develop)
                            } else if name == "Tone Curve" {
                                // S11: the point curves, the splits and the region rows (Panels/ToneCurvePanel.swift).
                                ToneCurvePanel(develop: develop)
                            } else if name == "Color Grading" {
                                // S12: Hue/Saturation/Luminance rows per range, Balance, Blending (Panels/ColorGradingPanel.swift).
                                ColorGradingPanel(develop: develop)
                            } else if name == "Effects" {
                                // S15: Post-Crop Vignetting and Grain (Panels/EffectsPanel.swift).
                                EffectsPanel(develop: develop)
                            } else if name == "Lens Corrections", let lens = develop.lensPanel {
                                // S17a status; S17b: Enable, amounts, Manual, Assign Lens…, Import LCP…, rules.
                                LensCorrectionsPanel(model: lens, develop: develop)
                            } else if name == "Transform" {
                                // S16b: the manual Transform sliders (Panels/TransformPanel.swift).
                                PanelSectionHeader(title: name)
                                TransformPanelView(develop: develop)
                            } else {
                                PanelSectionHeader(title: name, dimmed: true)
                            }
                            Divider()
                        }
                    }
                }
                .accessibilityIdentifier("develop.adjustments")
            }
        } bottom: {
            // No SwiftUI accessibility modifier here: the AppKit strip ("develop.filmstripScroll")
            // exposes its items itself.
            HostedAppKitView(view: develop.filmstrip.scrollView)
        }
    }

    /// File name (kept as `develop.activeVariant` for the S03 scenarios), zoom buttons,
    /// and the save state (S05: Saving…/Saved/Save failed; its accessibility value names the
    /// exact acknowledged revision, `saved seq=<n> rev=<uuid>`).
    private var canvasHeader: some View {
        HStack(spacing: 10) {
            Text(develop.activeVariant == nil ? "No photo open" : develop.fileName)
                .font(Theme.secondaryFont.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("develop.activeVariant")
                .accessibilityValue(develop.activeVariant?.description ?? "none")
            Spacer(minLength: 0)
            Button("Fit") { develop.setZoom(.fit, center: .center, timestamp: nil) }
                .disabled(develop.activeVariant == nil || develop.zoom == .fit)
                .accessibilityIdentifier("develop.zoomFit")
                .help("Fit (Z toggles, ⌘-)")
            Button("100%") { develop.setZoom(.actualPixels, center: .center, timestamp: nil) }
                .disabled(!develop.zoomAllowed || develop.zoom == .actualPixels)
                .accessibilityIdentifier("develop.zoom100")
                .help("100%: one image pixel per display pixel (Lightroom 1:1 on Retina unverified). Z toggles, ⌘=")
            // S23c (B1-J INDEX item 117, C3): a refused edit says why (nothing was saved).
            if let refusal = develop.editRefusalNote {
                Text(refusal)
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(refusal)
                    .accessibilityIdentifier("develop.editRefused")
                    .accessibilityLabel(refusal)
            }
            Text(develop.saveStateText)
                .foregroundStyle(develop.saveStateText == DevelopStatusText.saveFailed ? Color.orange : Color.secondary)
                .accessibilityIdentifier("develop.saveState")
                .accessibilityLabel(develop.saveStateText)
                .accessibilityValue(develop.saveStateValue)
        }
        .font(Theme.secondaryFont)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(Theme.panelBackground)
    }

    @ViewBuilder
    private var canvasOverlay: some View {
        if develop.activeVariant == nil {
            EmptyRegionMessage("No photo open", detail: "Open a photo from the Library grid (double-click or Return).")
                .allowsHitTesting(false)
        } else {
            VStack(spacing: 6) {
                // S22a: a preset's hover preview is labeled on the canvas; it is never the photo's edit.
                if !develop.presetPreviewBanner.isEmpty {
                    Text(develop.presetPreviewBanner)
                        .font(Theme.secondaryFont.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("develop.presetPreview")
                        .accessibilityValue(develop.presetPreviewBanner)
                }
                if !develop.previewLabel.isEmpty {
                    Text(develop.previewLabel)
                        .font(Theme.secondaryFont.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("develop.previewState")
                        .accessibilityValue(develop.previewLabel)
                }
            }
            .padding(.top, 8)
            .allowsHitTesting(false)
        }
    }

    /// S04b: the pinned-decoder banner at the bottom of the canvas: "Edited with Apple RAW decoder
    /// 8, which this macOS no longer offers" (or "Rendered with Apple RAW decoder 8, …; decoder 9 is
    /// the current default") with the explicit "Update to Apple RAW decoder N…" button, and the note
    /// after an update. Nothing is shown for a photo on its file's current decoder.
    @ViewBuilder
    private var decoderBanner: some View {
        if develop.activeVariant != nil, let text = develop.decoderBannerText {
            VStack {
                Spacer(minLength: 0)
                HStack(spacing: 10) {
                    Image(systemName: develop.decoderUpgrade?.pinnedUnavailable == true ? "exclamationmark.triangle" : "info.circle")
                        .accessibilityHidden(true)
                    Text(text)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("develop.decoderBanner")
                        .accessibilityValue(text)
                    if let candidate = develop.decoderUpgrade {
                        Button(DecoderUpgradeText.command(candidate.targetVersion)) { develop.upgradeDecoder(source: "banner") }
                            .disabled(develop.decoderUpgradeDisabledReason != nil)
                            .help(develop.decoderUpgradeDisabledReason
                                ?? "Re-pins this photo to Apple RAW decoder \(candidate.targetVersion) (one history step; Edit ▸ Undo restores decoder \(candidate.pinnedVersion)). The look may change.")
                            .accessibilityIdentifier("develop.decoderUpgrade")
                    }
                }
                .font(Theme.secondaryFont)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
                .foregroundStyle(.white)
                .padding(12)
            }
        }
    }

    /// The persistent coverage line (accessibility id `develop.coverage`) with its popover.
    private var canvasFooter: some View {
        HStack(spacing: 8) {
            // Never truncated (S04 review): the caveat at the end must stay readable, so the
            // line wraps (two lines at 1280×800) instead of ending in "…".
            Text(develop.coverageText)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("develop.coverage")
                .accessibilityValue(develop.coverageText)
            Spacer(minLength: 0)
            Button("Details") { showCoverageDetails.toggle() }
                .buttonStyle(.link)
                .disabled(develop.coverageDetails.isEmpty)
                .accessibilityIdentifier("develop.coverageDetails")
                .popover(isPresented: $showCoverageDetails) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(develop.coverageDetails.enumerated()), id: \.offset) { _, line in
                                Text(line).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                        .padding(12)
                    }
                    .frame(width: 460, height: 320)
                    .accessibilityIdentifier("develop.coverageDetailsPopover")
                }
            Text(develop.selectionStatus)
                .accessibilityIdentifier("develop.selectionStatus")
                .accessibilityValue(develop.selectionStatus)
        }
        .font(Theme.secondaryFont)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(minHeight: 24) // grows to two lines rather than truncating or overlapping the filmstrip
        .background(Theme.panelBackground)
    }

    /// S09: the histogram of the presented frame with its clipping triangles (BasicTonePanel.swift).
    private var histogram: some View {
        HistogramView(develop: develop)
    }
}
