import Foundation
import PhotoDomain

/// The honest labels of a rendered (non-RAW) photo in Develop (S19d-1; ADR-047; S19 brief
/// section 5.5). A rendered file is either Supported (rendered through ImageIO and the same
/// graph) or Unsupported with a stated reason; RAW-only controls are shown as unavailable.
public enum RenderedStatusText {
    /// Over the canvas while a rendered file's ImageIO thumbnail is shown as a placeholder.
    public static let filePreview = "File preview — not the develop rendering"
    /// Why RAW-only controls are unavailable for a rendered file (documents 33; C19-15: a
    /// relative white balance for rendered files is an S08 decision).
    public static let rawOnlyControlsUnavailable =
        "RAW-only controls are unavailable for this rendered file: white balance in kelvin, RAW decoder version, RAW noise reduction"
    public static let inspecting = "Inspecting the file…"
    public static let exposureWaitsForInspection = "Inspecting the file… Exposure is available in a moment"

    /// The reason a rendered file cannot be developed, as a sentence fragment; nil for the
    /// RAW (Tier C) reasons, which keep their own texts.
    public static func reason(_ reason: RawUnsupportedReason) -> String? {
        switch reason {
        case .providerRejectedFile, .noDecoderVersion, .invalidNativeSize, .emptyOutput: nil
        case .renderedFormatAVIF: "AVIF isn't supported as a source format"
        case .renderedFormatJPEGXL: "JPEG XL isn't supported as a source format"
        case .renderedFormatWebP: "WebP isn't supported as a source format"
        case .renderedFormatGIF: "GIF isn't supported as a source format"
        case .renderedFormatBMP: "BMP isn't supported as a source format"
        case .renderedFormatPSD: "PSD isn't supported as a source format"
        case .renderedFormatOther: "this image format isn't supported"
        case .renderedCMYK: "CMYK color isn't supported"
        case .renderedLab: "Lab color isn't supported"
        case .renderedColorModel: "this color model isn't supported"
        case .renderedIndexedColor: "indexed (palette) color isn't supported"
        case .renderedTransparency: "the file has a transparency channel (alpha), which isn't supported yet"
        case .renderedFloatSamples: "floating-point samples aren't supported"
        case .renderedBitDepth: "this bit depth isn't supported"
        case .renderedTooManyPixels: "the image is larger than 268,435,456 pixels"
        case .renderedOverMemoryEstimate: "the image needs more memory than this Mac can give one photo"
        case .renderedInvalidSize: "the file declares no valid image size"
        case .renderedUndecodable: "macOS can't read this file as an image"
        }
    }

    /// The label over the canvas of an unsupported rendered file: it says "File preview" only
    /// when ImageIO's thumbnail is actually on screen.
    public static func unsupportedPreview(_ text: String, previewShown: Bool) -> String {
        previewShown ? "File preview — unsupported: \(text)" : "Unsupported: \(text)"
    }

    public static func unsupportedCoverage(_ text: String) -> String {
        "Unsupported file: \(text) — not rendered · \(DevelopStatusText.coverageCaveat)"
    }

    public static func exposureUnavailable(_ text: String) -> String {
        "Exposure is unavailable: \(text)"
    }

    /// The persistent coverage line of a supported rendered file. `lens`: what the photo's own
    /// edit applies (``LensStatusText/coverageLinePart(_:profile:)``); nil keeps "none applied".
    public static func coverage(_ facts: RenderedSourceFacts, lens: String? = nil) -> String {
        [
            "Rendered file (\(facts.summary)) through ImageIO",
            "White balance in kelvin, RAW decoder and RAW noise reduction: unavailable for rendered files",
            lens ?? "Lens corrections: none applied (unknown)", DevelopStatusText.coverageCaveat,
        ].joined(separator: " · ")
    }

    /// The coverage popover of a rendered file.
    public static func coverageDetails(inspection: SourceInspection, record: DevelopSourceRecord?) -> [String] {
        let raw = inspection.inspection
        var lines = ["Provider: \(raw.providerID) version \(raw.defaultDecoderVersion) (ImageIO rendered-format provider, ADR-047)"]
        if let facts = raw.rendered {
            lines.append("File: \(facts.typeIdentifier); \(facts.summary)")
            let assumed = facts.notes.contains(.untaggedGray) ? "macOS default gray" : "assumed sRGB"
            lines.append(facts.profileName.map { "Color: embedded profile “\($0)” → extended linear sRGB → extended linear Rec.2020" }
                ?? "Color: no profile in the file; \(assumed) → extended linear sRGB → extended linear Rec.2020")
            if facts.imageCount > 1 { lines.append("Images in the file: \(facts.imageCount) (the first is used)") }
        }
        if let config = inspection.config {
            lines.append("OS build: \(config.osRawIdentity)")
            lines.append("Fit view: ImageIO's bounded thumbnail (a preview approximation); 100% and export decode the file at its own bit depth")
        } else if case .unsupported(let unsupported) = raw.decodability, let text = reason(unsupported) {
            lines.append("Not rendered: \(text)")
        }
        lines.append(rawOnlyControlsUnavailable)
        if raw.nativeWidth > 0, raw.nativeHeight > 0 { lines.append("Size: \(raw.nativeWidth)×\(raw.nativeHeight) (as the file declares)") }
        if inspection.orientationMismatch, let record {
            lines.append("Orientation differs: catalog \(record.orientation), file \(raw.providerOrientation) (rendered with the catalog value)")
        }
        return lines
    }
}
