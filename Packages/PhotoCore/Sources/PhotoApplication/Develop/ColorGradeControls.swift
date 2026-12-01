import Foundation
import PhotoDomain

extension DevelopControl {
    /// The S12 rows in panel order: Hue, Saturation and Luminance of Shadows, Midtones,
    /// Highlights and Global, then Balance and Blending (14 rows).
    public static let gradeRows: [DevelopControl] = GradeField.allFields.map { DevelopControl.grade($0) }
}

/// How the color grading rows show and read their values (brief section 7; ADR-053 item 2):
/// a hue reads "215°", a saturation and the Blending "5", a luminance and the Balance "+15".
/// Pure, so it is tested without a window.
public enum ColorGradeText {
    /// The text of a field's value.
    public static func display(_ value: Int, of field: GradeField) -> String {
        switch field {
        case .range(_, .hue): "\(value)\u{00B0}"
        case .range(_, .saturation), .blending: "\(value)"
        case .range(_, .luminance), .balance: value > 0 ? "+\(value)" : "\(value)"
        }
    }

    /// Typed text: an optional sign (`+`, `-` or `−`), one to three digits and, for a hue, an
    /// optional degree sign. Anything else is nil (the field restores the previous value). A hue
    /// is brought onto the circle here (360 is 0, −10 is 350), so the row's clamp never changes
    /// it; every other field is clamped by the row.
    public static func parse(_ text: String, of field: GradeField) -> Int? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\u{2212}", with: "-")
        if field.wraps, body.hasSuffix("\u{00B0}") {
            body = String(body.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        var negative = false
        if let first = body.first, first == "+" || first == "-" {
            negative = first == "-"
            body.removeFirst()
        }
        guard !body.isEmpty, body.count <= 3, body.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let magnitude = Int(body) else { return nil }
        let value = negative ? -magnitude : magnitude
        return field.wraps ? field.normalized(value) : value
    }
}

/// The small swatch beside each range of the Color Grading panel: the color of the range's hue
/// number on the wheel the number is read on (red at 0, yellow at 60, green at 120, cyan at 180,
/// blue at 240, magenta at 300; the same reading as `GradeHueMap`, unverified against
/// Lightroom). It names the hue; it is an indication, **not** a sample of the rendered tint, and
/// it is not a control. Pure, so it is tested without a window.
public enum ColorGradeSwatch {
    /// The sRGB components (0…1, display-encoded) of the fully saturated wheel color at `hue`.
    public static func sRGB(hue: Int) -> (red: Double, green: Double, blue: Double) {
        let degrees = Double(GradeField.range(.shadows, .hue).normalized(hue))
        let sector = degrees / 60
        let x = 1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1)
        switch Int(sector) {
        case 0: return (1, x, 0)
        case 1: return (x, 1, 0)
        case 2: return (0, 1, x)
        case 3: return (0, x, 1)
        case 4: return (x, 0, 1)
        default: return (1, 0, x)
        }
    }

    /// How strongly the swatch is filled: 0 at saturation 0 (an outline only: the hue is stored
    /// but tints nothing), rising to 1 at saturation 100.
    public static func fill(saturation: Int) -> Double {
        guard saturation > 0 else { return 0 }
        return 0.35 + 0.65 * Double(min(saturation, 100)) / 100
    }

    /// The swatch's accessibility value: "hue 215°, saturation 5" or "hue 215°, no tint (saturation 0)".
    public static func description(hue: Int, saturation: Int) -> String {
        saturation > 0 ? "hue \(hue)\u{00B0}, saturation \(saturation)" : "hue \(hue)\u{00B0}, no tint (saturation 0)"
    }
}
