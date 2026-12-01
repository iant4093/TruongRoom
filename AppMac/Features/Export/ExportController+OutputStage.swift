import Foundation
import PhotoDomain

/// The text of the Image Sizing fields (S21b). What is typed is applied only when it is a valid
/// size; otherwise `problem` says why, the last valid settings stay in force and Queue Export is
/// disabled until the fields are valid again (a field never shows one size while another is used).
struct ExportSizeFields: Equatable {
    var a = ""
    var b = ""
    var ppi = "\(ExportResizeSettings.defaultPPI)"
    var problem: String?

    init() {}

    init(_ resize: ExportResizeSettings) {
        a = resize.a.map(Self.text) ?? ""
        b = resize.b.map(Self.text) ?? ""
        ppi = "\(resize.ppi)"
    }

    /// "2048", "20.5": plain digits with a point, whatever the system's number format.
    static func text(_ value: Decimal) -> String { NSDecimalNumber(decimal: value).stringValue }

    /// A typed number: digits with at most four decimals. A comma is accepted as the decimal
    /// separator. Anything else (signs, exponents, units, spaces inside) is not a number here.
    static func decimal(_ text: String) -> Decimal? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let whole = parts.first, !whole.isEmpty, whole.count <= 7,
              whole.allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }
        if parts.count == 2 {
            guard !parts[1].isEmpty, parts[1].count <= ExportResizeLimits.fractionDigits,
                  parts[1].allSatisfy({ $0.isASCII && $0.isNumber })
            else { return nil }
        }
        return Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX"))
    }
}

/// Image Sizing and Output Sharpening of the Export panel (S21b; ADR-052 item 4: Don't enlarge on,
/// 240 ppi, sharpening off by default). Every choice goes through `applyOutputStage`, so it is
/// remembered per catalog, re-runs the preflight and is frozen into the job at Queue Export.
extension ExportController {
    // MARK: Text for the summary line and the real-use tests

    /// `resize=longEdge a=2048 b=none unit=px dontEnlarge=true ppi=240 sharpen=screen amount=standard`
    var outputStageAccessibilityValue: String {
        let resize = settings.resize
        let first: String = resize.a.map(ExportSizeFields.text) ?? "none"
        let second: String = resize.b.map(ExportSizeFields.text) ?? "none"
        let size: String = "resize=\(resize.mode.rawValue) a=\(first) b=\(second) unit=\(resize.unit.rawValue) dontEnlarge=\(resize.dontEnlarge)"
        let sharpening: String = "sharpen=\(settings.sharpening.medium.rawValue) amount=\(settings.sharpening.amount.rawValue)"
        return "\(size) ppi=\(resize.ppi) \(sharpening)"
    }

    /// "Long edge 2048 px", "Sharpen: Screen, Standard" (nothing at original size without sharpening).
    var outputStageSummaryParts: [String] {
        var parts: [String] = []
        if settings.resize.mode != .none { parts.append(settings.resize.summary) }
        if settings.sharpening.medium != .none { parts.append("Sharpen: \(settings.sharpening.summary)") }
        return parts
    }

    // MARK: Image Sizing

    /// Another resize mode, starting from that mode's usual values in pixels.
    func setResizeMode(_ mode: ExportResizeMode) {
        let current = settings.resize
        guard mode != current.mode else { return }
        let values = mode.defaultValues
        let next = ExportResizeSettings(mode: mode, a: values.a, b: values.b, unit: .px, dontEnlarge: current.dontEnlarge, ppi: current.ppi)
        sizeFields = ExportSizeFields(next)
        applyOutputStage(resize: next)
    }

    func setResizeText(a text: String) {
        guard text != sizeFields.a else { return }
        sizeFields.a = text
        commitSizeFields()
    }

    func setResizeText(b text: String) {
        guard text != sizeFields.b else { return }
        sizeFields.b = text
        commitSizeFields()
    }

    func setResolutionText(_ text: String) {
        guard text != sizeFields.ppi else { return }
        sizeFields.ppi = text
        commitSizeFields()
    }

    /// Another unit. The values are converted so the size in pixels stays the same (to three
    /// decimals in inches and centimetres).
    func setResizeUnit(_ unit: ExportResizeUnit) {
        let current = settings.resize
        guard current.mode.hasUnit, unit != current.unit, sizeFields.problem == nil else { return }
        func converted(_ value: Decimal?) -> Decimal? {
            guard let value else { return nil }
            let ppi = Decimal(current.ppi)
            let pixels: Decimal
            switch current.unit {
            case .px: pixels = value
            case .in: pixels = value * ppi
            case .cm: pixels = value * ppi / Decimal(string: "2.54")!
            }
            var result: Decimal
            switch unit {
            case .px: result = pixels
            case .in: result = pixels / ppi
            case .cm: result = pixels * Decimal(string: "2.54")! / ppi
            }
            var rounded = Decimal()
            NSDecimalRound(&rounded, &result, unit == .px ? 0 : 3, .plain)
            return rounded
        }
        let next = ExportResizeSettings(mode: current.mode, a: converted(current.a), b: converted(current.b), unit: unit,
                                        dontEnlarge: current.dontEnlarge, ppi: current.ppi)
        guard next.validationProblem() == nil else { return }
        sizeFields = ExportSizeFields(next)
        applyOutputStage(resize: next)
    }

    func setDontEnlarge(_ dontEnlarge: Bool) {
        let current = settings.resize
        guard current.mode != .none, dontEnlarge != current.dontEnlarge, sizeFields.problem == nil else { return }
        applyOutputStage(resize: ExportResizeSettings(mode: current.mode, a: current.a, b: current.b, unit: current.unit,
                                                      dontEnlarge: dontEnlarge, ppi: current.ppi))
    }

    /// What the first and the second field are called in the current mode.
    func sizeFieldTitle(second: Bool) -> String {
        switch settings.resize.mode {
        case .none: ""
        case .longEdge: "Long edge"
        case .shortEdge: "Short edge"
        case .widthHeight: second ? "Height" : "Width"
        case .dimensions: second ? "Second side" : "First side"
        case .megapixels: "Megapixels"
        case .percent: "Percentage"
        }
    }

    /// Applies the fields when they describe a valid size; otherwise explains why they do not.
    private func commitSizeFields() {
        let current = settings.resize
        guard let ppi = Int(sizeFields.ppi.trimmingCharacters(in: .whitespaces)), ExportResizeLimits.ppiRange.contains(ppi) else {
            sizeFields.problem = "Resolution needs a whole number from 1 to 9600 pixels per inch"
            return
        }
        var first: Decimal?
        var second: Decimal?
        if current.mode != .none {
            guard let value = ExportSizeFields.decimal(sizeFields.a), value > 0 else {
                sizeFields.problem = "\(sizeFieldTitle(second: false)) needs a number above 0 (at most 4 decimals)"
                return
            }
            first = value
            if current.mode.hasSecondValue {
                guard let value = ExportSizeFields.decimal(sizeFields.b), value > 0 else {
                    sizeFields.problem = "\(sizeFieldTitle(second: true)) needs a number above 0 (at most 4 decimals)"
                    return
                }
                second = value
            }
        }
        let next = ExportResizeSettings(mode: current.mode, a: first, b: second, unit: current.unit, dontEnlarge: current.dontEnlarge, ppi: ppi)
        if let problem = next.validationProblem() {
            let title = problem.field == "b" ? sizeFieldTitle(second: true) : problem.field == "ppi" ? "Resolution" : sizeFieldTitle(second: false)
            sizeFields.problem = "\(title) \(problem.reason)"
            return
        }
        sizeFields.problem = nil
        applyOutputStage(resize: next)
    }

    // MARK: Output Sharpening

    /// None, Screen, Matte paper or Glossy paper. The amount is kept between media; None has no
    /// amount, so the next medium starts at Standard.
    func setSharpeningMedium(_ medium: ExportSharpeningMedium) {
        guard medium != settings.sharpening.medium else { return }
        applyOutputStage(sharpening: ExportSharpeningSettings(medium: medium, amount: settings.sharpening.amount))
    }

    /// Low, Standard or High (only with a medium: None has no amount).
    func setSharpeningAmount(_ amount: ExportSharpeningAmount) {
        guard settings.sharpening.medium != .none, amount != settings.sharpening.amount else { return }
        applyOutputStage(sharpening: ExportSharpeningSettings(medium: settings.sharpening.medium, amount: amount))
    }
}
