import AppKit
import PhotoDomain

/// Grid and filmstrip badges for flags, ratings and color labels (S05a brief section 4.1;
/// documents 02/33): a flag glyph (SF Symbol `flag.fill` picked, `xmark.circle` rejected), stars
/// ("★★★", or "3★" in the compact filmstrip) and a label chip of the label's color **with its
/// initial letter** (R/Y/G/B/P), so nothing is color-only. Rejected photos are also dimmed
/// (U5a-4). The system accent color stays reserved for selection and focus.
enum MetadataBadges {
    /// Opacity of a rejected photo's thumbnail (dimmed in addition to the glyph).
    static let rejectedOpacity: Float = 0.5

    static func attributedText(_ metadata: PhotoMetadata, compact: Bool, saving: Bool) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: compact ? 9 : 10, weight: .semibold)
        let result = NSMutableAttributedString()
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        func space() { if result.length > 0 { result.append(NSAttributedString(string: " ", attributes: base)) } }
        switch metadata.pick {
        case .picked:
            result.append(symbol("flag.fill", font: font, color: .labelColor, description: "picked"))
        case .rejected:
            result.append(symbol("xmark.circle", font: font, color: .labelColor, description: "rejected"))
        case .unflagged:
            break
        }
        if metadata.rating.stars > 0 {
            space()
            let stars = compact ? "\(metadata.rating.stars)★" : metadata.rating.starText
            result.append(NSAttributedString(string: stars, attributes: base))
        }
        if metadata.colorLabel != .none {
            space()
            result.append(NSAttributedString(string: " \(metadata.colorLabel.initial) ", attributes: [
                .font: font, .foregroundColor: chipText(metadata.colorLabel), .backgroundColor: chipColor(metadata.colorLabel),
            ]))
        }
        // One fixed line height, so a row with the flag glyph (an image attachment) sits on the
        // same baseline as a row without it (S05a real-use finding, RU-8 screenshot).
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.minimumLineHeight = font.pointSize + 4
        paragraph.maximumLineHeight = font.pointSize + 4
        result.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: result.length))
        if saving, result.length > 0 {
            // A pending value is visibly provisional (the toolbar shows Saving…).
            result.addAttribute(.obliqueness, value: 0.15, range: NSRange(location: 0, length: result.length))
        }
        return result
    }

    /// Chip fill per slot; fixed (not dynamic) colors so light and dark mode keep the same
    /// hue, each with a text color chosen for contrast (every pair ≥4.5:1, WCAG AA for small text).
    static func chipColor(_ label: ColorLabel) -> NSColor {
        switch label {
        case .none: .clear
        case .red: NSColor(srgbRed: 0.84, green: 0.18, blue: 0.16, alpha: 1)
        case .yellow: NSColor(srgbRed: 0.98, green: 0.80, blue: 0.10, alpha: 1)
        case .green: NSColor(srgbRed: 0.12, green: 0.50, blue: 0.20, alpha: 1) // 5.0:1 with white (WCAG AA at 9–10 pt)
        case .blue: NSColor(srgbRed: 0.16, green: 0.40, blue: 0.86, alpha: 1)
        case .purple: NSColor(srgbRed: 0.55, green: 0.27, blue: 0.75, alpha: 1)
        }
    }

    static func chipText(_ label: ColorLabel) -> NSColor {
        label == .yellow ? .black : .white
    }

    private static func symbol(_ name: String, font: NSFont, color: NSColor, description: String) -> NSAttributedString {
        let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .semibold)
            .applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: description)?.withSymbolConfiguration(configuration) else {
            return NSAttributedString(string: description == "picked" ? "⚑" : "⊗", attributes: [.font: font, .foregroundColor: color])
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        // Sit on the text baseline, no taller than the capitals.
        let height = font.capHeight + 2
        let width = image.size.height > 0 ? image.size.width * height / image.size.height : height
        attachment.bounds = CGRect(x: 0, y: -1, width: width, height: height)
        return NSAttributedString(attachment: attachment)
    }
}
