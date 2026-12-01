import Foundation

/// An integer pixel rectangle in upright output pixels, origin top-left.
public struct WatermarkPixelRect: Sendable, Hashable, Codable, CustomStringConvertible {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    /// [x, y, width, height] (provenance and the independent checks).
    public var array: [Int] { [x, y, width, height] }
    public var description: String { "\(width)x\(height)+\(x)+\(y)" }

    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        self.init(x: try container.decode(Int.self), y: try container.decode(Int.self), width: try container.decode(Int.self),
                  height: try container.decode(Int.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(x)
        try container.encode(y)
        try container.encode(width)
        try container.encode(height)
    }
}

/// What the preflight and the panel say about a mark on one output (never blocking).
public enum WatermarkWarning: String, Sendable, Hashable, Codable, CaseIterable {
    /// The em size is below 8 output pixels.
    case verySmall
    /// The mark was larger than the image inside its insets and was scaled down to fit.
    case scaledToFit
    /// The text resolved to nothing for this photo (its tokens have no value), so nothing is drawn.
    case emptyText

    public var message: String {
        switch self {
        case .verySmall: "Watermark is very small at this size"
        case .scaledToFit: "Watermark was scaled down to fit inside its insets"
        case .emptyText: "Watermark text is empty for this photo (no copyright or year in the file), so nothing is drawn"
        }
    }
}

/// Where one mark goes on one output (OP-WATERMARK-1 geometry; S21 brief section 4). The same
/// value drives the export layer, the placement preview and the numbers the panel shows.
public struct WatermarkPlacement: Sendable, Hashable {
    /// The output size the placement is for.
    public let outputSize: OutputPixelSize
    /// The mark's box after rotation, in output pixels (text: the typographic box of the line).
    public let rect: WatermarkPixelRect
    /// The mark's own size before rotation (text: advance width × ascent + descent, rounded up).
    public let markWidth: Int
    public let markHeight: Int
    /// The margin around the box on every side that the layer also covers (text overhang and
    /// shadow; 0 for images).
    public let margin: Int
    /// Text marks: the em size in output pixels after any fit-inside scaling.
    public let fontPixels: Double?
    public let scaledToFit: Bool
    public let warnings: [WatermarkWarning]

    public init(outputSize: OutputPixelSize, rect: WatermarkPixelRect, markWidth: Int, markHeight: Int, margin: Int, fontPixels: Double?,
                scaledToFit: Bool, warnings: [WatermarkWarning]) {
        self.outputSize = outputSize
        self.rect = rect
        self.markWidth = markWidth
        self.markHeight = markHeight
        self.margin = margin
        self.fontPixels = fontPixels
        self.scaledToFit = scaledToFit
        self.warnings = warnings
    }

    /// The layer's rectangle: the box grown by the margin (it may extend past the image; the
    /// composite clips it).
    public var layerRect: WatermarkPixelRect {
        WatermarkPixelRect(x: rect.x - margin, y: rect.y - margin, width: rect.width + 2 * margin, height: rect.height + 2 * margin)
    }
}

/// The geometry of OP-WATERMARK-1 v1, in exact steps (the independent Python reference
/// `Tests/IndependentVerifier/watermark_reference.py` implements the same rules separately):
///
/// 1. `S` = the output's short edge. Insets: `ix = ⌊S·insetX‰/1000 + ½⌋`, `iy` likewise. The area
///    inside the insets is `(W − 2·ix) × (H − 2·iy)`.
/// 2. The mark's natural size: text, the line measured at em `S·size‰/1000`; image, the image
///    scaled so its long edge is `S·size‰/1000` (C21-10). Rotation 90 or 270 swaps its sides.
/// 3. Fit inside: `f = min(1, areaWidth / rotatedWidth, areaHeight / rotatedHeight)`. Text is
///    measured again at em × f; an image's sides become `max(1, ⌊side·f + ½⌋)`; text sides are
///    the measured sides rounded up. Either is clamped to the area.
/// 4. Placement of the rotated box (W' × H'): left `x = ix`, centre `x = ⌊(W − W')/2⌋`, right
///    `x = W − ix − W'`; top `y = iy`, middle `y = ⌊(H − H')/2⌋`, bottom `y = H − iy − H'`.
public enum WatermarkGeometry {
    /// ⌊value + ½⌋ for value ≥ 0.
    @inline(__always) static func roundHalfUp(_ value: Double) -> Int { Int((value + 0.5).rounded(.down)) }

    public static func shortEdge(_ size: OutputPixelSize) -> Int { min(size.width, size.height) }

    /// The insets in output pixels.
    public static func insets(_ spec: WatermarkSpec, outputSize: OutputPixelSize) -> (x: Int, y: Int) {
        let short = Double(shortEdge(outputSize))
        return (roundHalfUp(short * Double(spec.insetXPermille) / 1000), roundHalfUp(short * Double(spec.insetYPermille) / 1000))
    }

    /// The area inside the insets (at least 1 × 1).
    public static func area(_ spec: WatermarkSpec, outputSize: OutputPixelSize) -> (width: Int, height: Int) {
        let inset = insets(spec, outputSize: outputSize)
        return (max(1, outputSize.width - 2 * inset.x), max(1, outputSize.height - 2 * inset.y))
    }

    /// The nominal mark size in output pixels: the em of a text mark, the long edge of an image.
    public static func nominalPixels(_ spec: WatermarkSpec, outputSize: OutputPixelSize) -> Double {
        Double(shortEdge(outputSize)) * Double(spec.sizePermille) / 1000
    }

    public static func swapsSides(_ rotation: Int) -> Bool { rotation == 90 || rotation == 270 }

    /// Step 3's factor for a mark of natural size `width` × `height` (before rotation).
    public static func fitFactor(width: Double, height: Double, spec: WatermarkSpec, outputSize: OutputPixelSize) -> Double {
        let available = area(spec, outputSize: outputSize)
        let rotatedWidth = swapsSides(spec.rotation) ? height : width
        let rotatedHeight = swapsSides(spec.rotation) ? width : height
        guard rotatedWidth > 0, rotatedHeight > 0 else { return 1 }
        return min(1, Double(available.width) / rotatedWidth, Double(available.height) / rotatedHeight)
    }

    /// Step 4: the rotated box of a mark `markWidth` × `markHeight` (before rotation), clamped to the area.
    public static func rect(markWidth: Int, markHeight: Int, spec: WatermarkSpec, outputSize: OutputPixelSize) -> WatermarkPixelRect {
        let inset = insets(spec, outputSize: outputSize)
        let available = area(spec, outputSize: outputSize)
        let width = min(available.width, max(1, swapsSides(spec.rotation) ? markHeight : markWidth))
        let height = min(available.height, max(1, swapsSides(spec.rotation) ? markWidth : markHeight))
        let x: Int
        switch spec.anchor.horizontal {
        case .leading: x = inset.x
        case .center: x = (outputSize.width - width) / 2
        case .trailing: x = outputSize.width - inset.x - width
        }
        let y: Int
        switch spec.anchor.vertical {
        case .top: y = inset.y
        case .middle: y = (outputSize.height - height) / 2
        case .bottom: y = outputSize.height - inset.y - height
        }
        return WatermarkPixelRect(x: x, y: y, width: width, height: height)
    }

    /// The complete placement of an **image** mark (no measuring needed: the image's pixel size is in the spec).
    public static func imagePlacement(_ spec: WatermarkSpec, outputSize: OutputPixelSize) -> WatermarkPlacement? {
        guard spec.kind == .image, let image = spec.image, image.width > 0, image.height > 0 else { return nil }
        let nominal = nominalPixels(spec, outputSize: outputSize)
        let scale = nominal / Double(max(image.width, image.height))
        let width = Double(image.width) * scale
        let height = Double(image.height) * scale
        let factor = fitFactor(width: width, height: height, spec: spec, outputSize: outputSize)
        let markWidth = max(1, roundHalfUp(width * factor))
        let markHeight = max(1, roundHalfUp(height * factor))
        let box = rect(markWidth: markWidth, markHeight: markHeight, spec: spec, outputSize: outputSize)
        let unrotatedWidth = swapsSides(spec.rotation) ? box.height : box.width
        let unrotatedHeight = swapsSides(spec.rotation) ? box.width : box.height
        return WatermarkPlacement(outputSize: outputSize, rect: box, markWidth: unrotatedWidth, markHeight: unrotatedHeight, margin: 0,
                                  fontPixels: nil, scaledToFit: factor < 1, warnings: factor < 1 ? [.scaledToFit] : [])
    }

    /// The placement of a **text** mark from its line measured twice: `measure(em)` returns the
    /// line's advance width and ascent + descent at that em size (CoreText, in PhotoImaging).
    public static func textPlacement(
        _ spec: WatermarkSpec, outputSize: OutputPixelSize, text: String, measure: (Double) -> (width: Double, height: Double)
    ) -> WatermarkPlacement? {
        guard spec.kind == .text else { return nil }
        let nominal = nominalPixels(spec, outputSize: outputSize)
        var warnings: [WatermarkWarning] = []
        guard !text.isEmpty else {
            return WatermarkPlacement(outputSize: outputSize, rect: WatermarkPixelRect(x: 0, y: 0, width: 0, height: 0), markWidth: 0,
                                      markHeight: 0, margin: 0, fontPixels: nominal, scaledToFit: false, warnings: [.emptyText])
        }
        let natural = measure(nominal)
        let factor = fitFactor(width: natural.width, height: natural.height, spec: spec, outputSize: outputSize)
        let em = nominal * factor
        let measured = factor < 1 ? measure(em) : natural
        let markWidth = max(1, Int(measured.width.rounded(.up)))
        let markHeight = max(1, Int(measured.height.rounded(.up)))
        let box = rect(markWidth: markWidth, markHeight: markHeight, spec: spec, outputSize: outputSize)
        if factor < 1 { warnings.append(.scaledToFit) }
        if em < WatermarkLimits.smallTextPixels { warnings.append(.verySmall) }
        let unrotatedWidth = swapsSides(spec.rotation) ? box.height : box.width
        let unrotatedHeight = swapsSides(spec.rotation) ? box.width : box.height
        return WatermarkPlacement(outputSize: outputSize, rect: box, markWidth: unrotatedWidth, markHeight: unrotatedHeight,
                                  margin: textMargin(em: em, shadow: spec.shadow), fontPixels: em, scaledToFit: factor < 1, warnings: warnings)
    }

    /// The text layer's margin: room for glyph overhang (0.1 em) and, with a shadow, its offset
    /// and blur (0.08 em + 3 × 0.06 em), rounded up.
    public static func textMargin(em: Double, shadow: Bool) -> Int {
        var margin = WatermarkLimits.textMarginEm * em
        if shadow { margin += WatermarkLimits.shadowOffsetEm * em + 3 * WatermarkLimits.shadowSigmaEm * em }
        return max(1, Int(margin.rounded(.up)))
    }
}

/// What the export recorded about the mark it drew (job item provenance; S21 brief section 4:
/// the font's PostScript name and version, because CoreText output can change with the OS, whose
/// build the provenance records already).
public struct WatermarkProvenance: Sendable, Hashable, Codable {
    public let operatorID: String
    public let kind: String
    public let specHash: String
    public let assetSHA256: String?
    /// The rotated box [x, y, width, height] in output pixels.
    public let rect: [Int]
    /// The layer [x, y, width, height] (box plus margin).
    public let layerRect: [Int]
    /// The mark's own size before rotation, [width, height].
    public let markSize: [Int]
    public let rotation: Int
    public let opacity: Int
    public let fontPostScriptName: String?
    public let fontVersion: String?
    /// Text marks: the em size in output pixels, rounded to 1/1000 px.
    public let fontPixels: Double?
    public let textCharacters: Int?
    public let scaledToFit: Bool
    /// False when nothing was drawn (the text resolved to nothing).
    public let drawn: Bool
    public let warnings: [String]

    public init(
        kind: String, specHash: String, assetSHA256: String?, rect: [Int], layerRect: [Int], markSize: [Int], rotation: Int, opacity: Int,
        fontPostScriptName: String?, fontVersion: String?, fontPixels: Double?, textCharacters: Int?, scaledToFit: Bool, drawn: Bool,
        warnings: [String]
    ) {
        operatorID = OutputOperators.watermark
        self.kind = kind
        self.specHash = specHash
        self.assetSHA256 = assetSHA256
        self.rect = rect
        self.layerRect = layerRect
        self.markSize = markSize
        self.rotation = rotation
        self.opacity = opacity
        self.fontPostScriptName = fontPostScriptName
        self.fontVersion = fontVersion
        self.fontPixels = fontPixels.map { ($0 * 1000).rounded() / 1000 }
        self.textCharacters = textCharacters
        self.scaledToFit = scaledToFit
        self.drawn = drawn
        self.warnings = warnings
    }
}
