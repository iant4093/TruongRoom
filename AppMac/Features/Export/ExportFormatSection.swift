import PhotoDomain
import SwiftUI

/// Export ▸ Format & Size (S21a; ADR-038, ADR-052): format, bit depth, quality or lossless, JPEG XL
/// effort and TIFF compression. Every choice a format cannot write is listed **disabled with its
/// reason**, never hidden and never enabled-looking (docs/33:59):
///
/// - a format without an encoder in this build (JPEG XL when libjxl is not linked) is disabled in
///   the Format menu and explained below it;
/// - depths the format does not offer (10-bit outside HEIC/AVIF, 16-bit outside TIFF/PNG/JPEG XL);
/// - lossless for AVIF (ImageIO has none), for JPEG and HEIC;
/// - JPEG XL efforts 8 and 9 (effort 9 measured 8.6 GiB on this Mac's 8 GB, Q17);
/// - TIFF LZW and Deflate until they are qualified.
struct ExportFormatSection: View {
    let export: ExportController

    static let bitDepthChoices = [8, 10, 16]

    var body: some View {
        let settings = export.settings
        let unavailable = export.formatUnavailableReason(settings.format)
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Format & Size")
            VStack(alignment: .leading, spacing: 6) {
                Picker("Format", selection: Binding(get: { export.settings.format }, set: { export.setFormat($0) })) {
                    ForEach(ExportFormat.allCases, id: \.self) { format in
                        let reason = export.formatUnavailableReason(format)
                        Text(reason == nil ? format.title : "\(format.title) (encoder not installed in this build)")
                            .tag(format)
                            .selectionDisabled(reason != nil)
                    }
                }
                .accessibilityIdentifier("export.format")
                if let unavailable {
                    note(unavailable + " Choose another format.", identifier: "export.format.unavailable", warning: true)
                } else if let reason = ExportFormat.allCases.compactMap({ export.formatUnavailableReason($0) }).first {
                    note(reason, identifier: "export.format.note", warning: false)
                }

                Picker("Bit depth", selection: Binding(get: { export.settings.bitDepth }, set: { export.setBitDepth($0) })) {
                    ForEach(Self.bitDepthChoices, id: \.self) { depth in
                        let refusal = settings.format.refusal(bitDepth: depth)
                        Text(refusal == nil ? "\(depth)-bit" : "\(depth)-bit (\(refusal ?? ""))")
                            .tag(depth)
                            .selectionDisabled(refusal != nil)
                    }
                }
                .accessibilityIdentifier("export.bitDepth")
                if settings.bitDepth == 10 {
                    note("10-bit files are written from 16-bit pixels; the result's depth is checked after writing.",
                         identifier: "export.bitDepth.note", warning: false)
                }

                if settings.format.offersLosslessChoice {
                    Toggle("Lossless", isOn: Binding(get: { export.settings.lossless }, set: { export.setLossless($0) }))
                        .accessibilityIdentifier("export.lossless")
                } else {
                    Toggle("Lossless", isOn: .constant(settings.format.isAlwaysLossless))
                        .disabled(true)
                        .accessibilityIdentifier("export.lossless")
                    note(losslessExplanation(settings.format), identifier: "export.lossless.note", warning: false)
                }

                if settings.qualityPercent != nil {
                    HostedAppKitView(view: export.qualitySlider)
                        .frame(height: SliderRowView.rowHeight)
                    if settings.format == .avif {
                        note("AVIF quality goes up to 99: it has no lossless mode here.", identifier: "export.quality.note", warning: false)
                    }
                } else {
                    Text("Quality: not used (lossless)")
                        .font(Theme.secondaryFont).foregroundStyle(.secondary)
                        .accessibilityIdentifier("export.quality.unused")
                }

                if let range = settings.format.effortRange {
                    Picker("Effort", selection: Binding(get: { export.settings.effort ?? ExportSettings.defaultJXLEffort },
                                                        set: { export.setEffort($0) })) {
                        ForEach(1...9, id: \.self) { effort in
                            Text(range.contains(effort)
                                 ? "\(effort)" + (effort == ExportSettings.defaultJXLEffort ? " (default)" : "")
                                 : "\(effort) (needs more memory than this Mac has)")
                                .tag(effort)
                                .selectionDisabled(!range.contains(effort))
                        }
                    }
                    .accessibilityIdentifier("export.effort")
                    note("Higher effort is slower and smaller. Efforts 8 and 9 are not offered: they need several times this Mac's memory.",
                         identifier: "export.effort.note", warning: false)
                }

                if settings.format == .tiff {
                    Picker("Compression", selection: Binding(get: { export.settings.tiffCompression ?? ExportTIFFCompression.none },
                                                             set: { export.setTIFFCompression($0) })) {
                        ForEach(ExportTIFFCompression.allCases, id: \.self) { compression in
                            let qualified = settings.format.qualifiedTIFFCompressions.contains(compression)
                            Text(qualified ? compression.title : "\(compression.title) (not qualified in this build yet)")
                                .tag(compression)
                                .selectionDisabled(!qualified)
                        }
                    }
                    .accessibilityIdentifier("export.tiffCompression")
                }

                Text(export.settingsSummary)
                    .font(Theme.secondaryFont.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("export.settings.value")
                    .accessibilityLabel("Export settings")
                    .accessibilityValue(export.settingsAccessibilityValue)
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
    }

    private func losslessExplanation(_ format: ExportFormat) -> String {
        switch format {
        case .tiff, .png: "\(format.title) is always lossless."
        case .avif: "AVIF has no lossless mode here. For lossless files use JPEG XL, TIFF or PNG."
        case .jpeg, .heic: "\(format.title) has no lossless mode. For lossless files use JPEG XL, TIFF or PNG."
        case .jxl: ""
        }
    }

    private func note(_ text: String, identifier: String, warning: Bool) -> some View {
        Label(text, systemImage: warning ? "exclamationmark.triangle" : "info.circle")
            .font(Theme.secondaryFont)
            .foregroundStyle(warning ? Color.orange : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(text)
    }
}
