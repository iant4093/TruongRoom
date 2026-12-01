import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// One mark ready to composite: premultiplied **linear Rec. 2020** RGBA at output resolution, with
/// the opacity applied (`rgb = C·α·o`, `a = α·o`), placed at `origin` in upright output pixels
/// (it may extend past the image; the composite clips it). Row-major, top-down.
struct WatermarkLayer: Sendable, Equatable {
    let originX: Int
    let originY: Int
    let image: FloatImage

    var width: Int { image.width }
    var height: Int { image.height }

    /// True when the layer covers any of output rows `range`.
    func intersects(rows range: Range<Int>) -> Bool {
        originY < range.upperBound && originY + height > range.lowerBound
    }
}

/// What building a mark produced: the layer (nil when nothing is drawn), where it went and the
/// provenance the job item records.
struct WatermarkBuild: Sendable {
    let layer: WatermarkLayer?
    let placement: WatermarkPlacement
    let provenance: WatermarkProvenance
}

/// OP-WATERMARK-1 (S21c; S21 brief section 4; C21-9, C21-10): builds the mark of one output, on
/// the CPU, with the same code for the export and the placement preview.
///
/// - **Text** is laid out by CoreText in one line with an installed font (the system UI font when
///   the spec names none; nothing is bundled), measured with `CTLineGetTypographicBounds`
///   (advance × ascent + descent) and placed by ``WatermarkGeometry``. Its coverage is rasterized
///   into an 8-bit gray context at output resolution (antialiasing on, font smoothing off, white
///   on black, so the gray value is the coverage). The color is the spec's 8-bit sRGB value
///   converted analytically to linear Rec. 2020. The optional shadow is the coverage shifted
///   0.08 em down and right, blurred with σ 0.06 em, black at 50 %, under the text.
/// - **Images** are decoded by ImageIO at their header size. One without an ICC profile is sRGB and
///   is converted analytically (ADR-129: the sRGB curve and the BT.709 → BT.2020 matrix, like the text
///   color); one with a profile is drawn by CoreGraphics (ColorSync) into a float32 premultiplied
///   **linear Rec. 2020** context. Then each is resized with OP-RESIZE-1 (`ResampleReference`, Lanczos-3 with V1 anti-ringing,
///   premultiplied) to the placed size, then α is clamped to 0…1 and the color to ≥ 0.
/// - Then the opacity is applied and the mark is rotated (90° steps clockwise; an exact pixel
///   permutation).
///
/// The composite (``WatermarkCompositor``) is `out = rgb + base·(1 − a)`, in linear working RGB,
/// after output sharpening and before the destination transform (docs/29:245).
enum WatermarkRenderer {
    // MARK: Color

    /// sRGB (IEC 61966-2-1) 8-bit → linear.
    static func srgbToLinear(_ value: Int) -> Double {
        let c = Double(value) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// Linear BT.709/sRGB → linear BT.2020 primaries (both D65), from the primaries' chromaticities.
    static let rec709ToRec2020: [[Double]] = {
        func toXYZ(_ primaries: [(Double, Double)]) -> [[Double]] {
            let white = (0.3127, 0.3290)
            func column(_ xy: (Double, Double)) -> [Double] { [xy.0 / xy.1, 1, (1 - xy.0 - xy.1) / xy.1] }
            let columns = primaries.map(column)
            let m = [[columns[0][0], columns[1][0], columns[2][0]], [columns[0][1], columns[1][1], columns[2][1]],
                     [columns[0][2], columns[1][2], columns[2][2]]]
            let w = column(white)
            let s = solve3(m, w)
            return m.map { row in [row[0] * s[0], row[1] * s[1], row[2] * s[2]] }
        }
        let from = toXYZ([(0.640, 0.330), (0.300, 0.600), (0.150, 0.060)])
        let to = toXYZ([(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)])
        return multiply(inverse3(to), from)
    }()

    /// The spec's color as linear Rec. 2020 (Float, the working space of the output stage).
    static func linearRec2020(_ color: WatermarkColor) -> (Float, Float, Float) {
        let linear = [srgbToLinear(color.red), srgbToLinear(color.green), srgbToLinear(color.blue)]
        let m = rec709ToRec2020
        func row(_ r: Int) -> Float { Float(m[r][0] * linear[0] + m[r][1] * linear[1] + m[r][2] * linear[2]) }
        return (row(0), row(1), row(2))
    }

    static func solve3(_ m: [[Double]], _ v: [Double]) -> [Double] {
        let inv = inverse3(m)
        return (0..<3).map { r in inv[r][0] * v[0] + inv[r][1] * v[1] + inv[r][2] * v[2] }
    }

    static func inverse3(_ m: [[Double]]) -> [[Double]] {
        let a = m[0][0], b = m[0][1], c = m[0][2], d = m[1][0], e = m[1][1], f = m[1][2], g = m[2][0], h = m[2][1], i = m[2][2]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        return [[(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
                [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
                [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det]]
    }

    static func multiply(_ x: [[Double]], _ y: [[Double]]) -> [[Double]] {
        (0..<3).map { (r: Int) -> [Double] in
            (0..<3).map { (c: Int) -> Double in
                let first: Double = x[r][0] * y[0][c]
                let second: Double = x[r][1] * y[1][c]
                let third: Double = x[r][2] * y[2][c]
                return first + second + third
            }
        }
    }

    // MARK: Fonts

    /// The installed font families a text mark may use (hidden system families excluded), sorted.
    static func availableFontFamilies() -> [String] {
        let names = (CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The font of a spec at `size` px, or nil when the named family is not installed on this Mac.
    static func font(family: String?, weight: WatermarkFontWeight, size: Double) -> CTFont? {
        let traits: [CFString: Any] = [kCTFontWeightTrait: weight.weightTrait]
        guard let family else {
            let base = CTFontCreateUIFontForLanguage(.system, CGFloat(size), nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, CGFloat(size), nil)
            if weight == .regular { return base }
            let descriptor = CTFontDescriptorCreateCopyWithAttributes(
                CTFontCopyFontDescriptor(base), [kCTFontTraitsAttribute: traits] as CFDictionary
            )
            return CTFontCreateWithFontDescriptor(descriptor, CGFloat(size), nil)
        }
        let attributes: [CFString: Any] = [kCTFontFamilyNameAttribute: family, kCTFontTraitsAttribute: traits]
        let wanted = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        let mandatory: Set<String> = [kCTFontFamilyNameAttribute as String]
        guard let matched = CTFontDescriptorCreateMatchingFontDescriptor(wanted, mandatory as CFSet) else { return nil }
        let font = CTFontCreateWithFontDescriptor(matched, CGFloat(size), nil)
        guard (CTFontCopyFamilyName(font) as String) == family else { return nil }
        return font
    }

    static func line(_ text: String, font: CTFont) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes) as CFAttributedString)
    }

    /// The line's advance width and ascent + descent at em `size` (and the descent), in pixels.
    static func measure(_ text: String, spec: WatermarkSpec, size: Double) throws -> (width: Double, height: Double, descent: Double) {
        guard let font = font(family: spec.fontFamily, weight: spec.fontWeight, size: size) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent,
                             safeDiagnostic: "the watermark font is not installed on this Mac")
        }
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(Self.line(text, font: font), &ascent, &descent, &leading)
        return (Double(width), Double(ascent + descent), Double(descent))
    }

    // MARK: Placement (the panel's numbers, the preflight warnings, the preview and the export)

    /// Where the mark of `input` goes on an output of `outputSize`. Image marks need no file.
    static func placement(_ input: WatermarkRenderInput, outputSize: OutputPixelSize) throws -> WatermarkPlacement {
        switch input.spec.kind {
        case .image:
            guard let placement = WatermarkGeometry.imagePlacement(input.spec, outputSize: outputSize) else {
                throw PhotoError(.invalidInput, safeDiagnostic: "the image watermark has no image")
            }
            return placement
        case .text:
            let text = input.text ?? ""
            var failure: PhotoError?
            let placed = WatermarkGeometry.textPlacement(input.spec, outputSize: outputSize, text: text) { size in
                do {
                    let measured = try Self.measure(text, spec: input.spec, size: size)
                    return (measured.width, measured.height)
                } catch {
                    failure = error as? PhotoError
                    return (1, 1)
                }
            }
            if let failure { throw failure }
            guard let placed else { throw PhotoError(.invalidInput, safeDiagnostic: "the text watermark has no text") }
            return placed
        }
    }

    // MARK: Build

    /// The mark of `input` for an output of `outputSize` (S21c), with its placement and provenance.
    static func build(_ input: WatermarkRenderInput, outputSize: OutputPixelSize) throws -> WatermarkBuild {
        let spec = input.spec
        try spec.validate()
        let placement = try Self.placement(input, outputSize: outputSize)
        let opacity = Float(spec.opacity) / 100
        var unrotated: FloatImage?
        var fontName: String?
        var fontVersion: String?
        switch spec.kind {
        case .text:
            let text = input.text ?? ""
            if !text.isEmpty, let em = placement.fontPixels {
                let raster = try rasterizeText(text, spec: spec, em: em, placement: placement)
                fontName = raster.postScriptName
                fontVersion = raster.version
                unrotated = textLayer(coverage: raster.coverage, width: raster.width, height: raster.height, spec: spec, em: em,
                                      opacity: opacity)
            }
        case .image:
            guard let bytes = input.imageBytes else {
                throw PhotoError(.sourceUnavailable, safeDiagnostic: WatermarkErrors.imageMissing)
            }
            let decoded = try decodeLinear(bytes, expected: spec.image)
            unrotated = imageLayer(decoded, width: placement.markWidth, height: placement.markHeight, opacity: opacity)
        }
        let layerRect = placement.layerRect
        let layer = unrotated.map { image in
            WatermarkLayer(originX: layerRect.x, originY: layerRect.y, image: rotate(image, degrees: spec.rotation))
        }
        let provenance = WatermarkProvenance(
            kind: spec.kind.rawValue, specHash: input.specHash, assetSHA256: spec.image?.sha256, rect: placement.rect.array,
            layerRect: layerRect.array, markSize: [placement.markWidth, placement.markHeight], rotation: spec.rotation, opacity: spec.opacity,
            fontPostScriptName: fontName, fontVersion: fontVersion, fontPixels: placement.fontPixels,
            textCharacters: spec.kind == .text ? (input.text ?? "").count : nil, scaledToFit: placement.scaledToFit, drawn: layer != nil,
            warnings: placement.warnings.map(\.rawValue)
        )
        return WatermarkBuild(layer: layer, placement: placement, provenance: provenance)
    }

    // MARK: Text

    struct TextRaster {
        let coverage: [Float]
        let width: Int
        let height: Int
        let postScriptName: String
        let version: String?
    }

    /// The line's coverage (0…1), top-down, in a layer of the box plus the margin on every side.
    static func rasterizeText(_ text: String, spec: WatermarkSpec, em: Double, placement: WatermarkPlacement) throws -> TextRaster {
        guard let font = font(family: spec.fontFamily, weight: spec.fontWeight, size: em) else {
            throw PhotoError(.resourceUnavailable, retryability: .permanent, safeDiagnostic: "the watermark font is not installed on this Mac")
        }
        let margin = placement.margin
        let width = placement.markWidth + 2 * margin
        let height = placement.markHeight + 2 * margin
        guard width > 0, height > 0, width <= ExportLimits.maximumDimension + 4096, height <= ExportLimits.maximumDimension + 4096,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate the watermark text layer") }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(false)
        context.setShouldSmoothFonts(false)
        context.setFillColor(gray: 1, alpha: 1)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let textLine = Self.line(text, font: font)
        _ = CTLineGetTypographicBounds(textLine, &ascent, &descent, &leading)
        // CoreGraphics' origin is bottom-left: the baseline sits `descent` above the box's bottom.
        context.textPosition = CGPoint(x: CGFloat(margin), y: CGFloat(margin) + descent)
        CTLineDraw(textLine, context)
        guard let data = context.data else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "the watermark text layer has no memory") }
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height)
        var coverage = [Float](repeating: 0, count: width * height)
        for index in 0..<(width * height) { coverage[index] = Float(bytes[index]) / 255 }
        let version = CTFontCopyName(font, kCTFontVersionNameKey).map { $0 as String }
        return TextRaster(coverage: coverage, width: width, height: height, postScriptName: CTFontCopyPostScriptName(font) as String,
                          version: version)
    }

    /// Coverage → premultiplied linear layer with the opacity and the optional shadow under the text:
    /// `At = cov·o`, `As = 0.5·blur(shift(cov))·o`, `a = At + As·(1 − At)`, `rgb = C·At`.
    static func textLayer(coverage: [Float], width: Int, height: Int, spec: WatermarkSpec, em: Double, opacity: Float) -> FloatImage {
        let color = linearRec2020(spec.color)
        var shadow: [Float]?
        if spec.shadow {
            let offset = Int((WatermarkLimits.shadowOffsetEm * em).rounded())
            let sigma = WatermarkLimits.shadowSigmaEm * em
            var shifted = [Float](repeating: 0, count: width * height)
            for y in 0..<height where y - offset >= 0 {
                for x in 0..<width where x - offset >= 0 {
                    shifted[y * width + x] = coverage[(y - offset) * width + (x - offset)]
                }
            }
            shadow = gaussianBlur(shifted, width: width, height: height, sigma: sigma)
        }
        var layer = FloatImage(width: width, height: height, channels: 4)
        let shadowOpacity = Float(WatermarkLimits.shadowOpacity)
        for index in 0..<(width * height) {
            let textAlpha = coverage[index] * opacity
            var alpha = textAlpha
            if let shadow { alpha = textAlpha + shadowOpacity * shadow[index] * opacity * (1 - textAlpha) }
            layer.samples[index * 4] = color.0 * textAlpha
            layer.samples[index * 4 + 1] = color.1 * textAlpha
            layer.samples[index * 4 + 2] = color.2 * textAlpha
            layer.samples[index * 4 + 3] = alpha
        }
        return layer
    }

    /// Separable Gaussian (σ px, cut at ⌈3σ⌉, weights normalized), zero outside the layer.
    static func gaussianBlur(_ values: [Float], width: Int, height: Int, sigma: Double) -> [Float] {
        guard sigma >= 0.05 else { return values }
        let radius = Int((3 * sigma).rounded(.up))
        var weights = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let total = weights.reduce(0, +)
        weights = weights.map { $0 / total }
        var horizontal = [Float](repeating: 0, count: values.count)
        for y in 0..<height {
            for x in 0..<width {
                var sum = 0.0
                for k in -radius...radius where x + k >= 0 && x + k < width {
                    sum += weights[k + radius] * Double(values[y * width + x + k])
                }
                horizontal[y * width + x] = Float(sum)
            }
        }
        var output = [Float](repeating: 0, count: values.count)
        for y in 0..<height {
            for x in 0..<width {
                var sum = 0.0
                for k in -radius...radius where y + k >= 0 && y + k < height {
                    sum += weights[k + radius] * Double(horizontal[(y + k) * width + x])
                }
                output[y * width + x] = Float(sum)
            }
        }
        return output
    }

    // MARK: Image

    /// Decodes a stored watermark image (header checked again first) into premultiplied linear
    /// Rec. 2020 float RGBA at its own size. An image without an ICC profile is sRGB.
    ///
    /// ADR-129 (S21c V111): an untagged RGB image is converted **analytically** — the sRGB curve (IEC 61966-2-1) and the
    /// BT.709 → BT.2020 matrix from the primaries, in double precision, then premultiplied by its straight alpha — the
    /// same math as the text color (``linearRec2020(_:)``), ADR-112's analytic quantize path and the independent
    /// reference, so preview, export and verifier agree near black. ColorSync's sRGB conversion differed there by up to
    /// 69 LSB16 after the composite. A tagged image (any ICC profile) is still converted by ColorSync from its profile.
    static func decodeLinear(_ bytes: Data, expected: WatermarkImageReference?) throws -> FloatImage {
        let header = try ImageIOExportAssetInspector().inspectHeader(bytes)
        if let expected, expected.width != header.width || expected.height != header.height || expected.format != header.format {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the watermark image does not have the size its watermark recorded")
        }
        guard header.width * header.height <= WatermarkLimits.maximumAssetPixels else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the watermark image is over 16 megapixels")
        }
        var image = try ImageIOExportAssetInspector.decodeImage(bytes, header: header)
        if !header.hasICCProfile, image.colorSpace?.model == .rgb, let analytic = untaggedSRGBLinear(image) {
            return analytic
        }
        if !header.hasICCProfile, let srgb = CGColorSpace(name: CGColorSpace.sRGB), image.colorSpace?.model == .rgb,
           let tagged = image.copy(colorSpace: srgb) {
            image = tagged
        }
        let width = header.width, height = header.height
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 32, bytesPerRow: width * 16, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "could not allocate the watermark image") }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { throw PhotoError(.resourceUnavailable, safeDiagnostic: "the watermark image has no memory") }
        let floats = data.bindMemory(to: Float.self, capacity: width * height * 4)
        return FloatImage(width: width, height: height, channels: 4, samples: Array(UnsafeBufferPointer(start: floats, count: width * height * 4)))
    }

    /// sRGB (IEC 61966-2-1) encoded 0…1 → linear (the same curve as the 8-bit `srgbToLinear`).
    static func srgbToLinear(encoded c: Double) -> Double {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// ADR-129: an untagged 8- or 16-bit RGB(A) bitmap as premultiplied linear Rec. 2020 float RGBA, analytically: each
    /// straight sample / max through the sRGB curve, the BT.709 → BT.2020 matrix (``rec709ToRec2020``), × straight alpha,
    /// in double precision, rounded once to Float (the independent reference's `watermark_reference.image_layer` before
    /// its resize). Reads the layouts ImageIO gives (alpha none/skip/first/last, straight or premultiplied, either byte
    /// order); nil for any other layout (a float, packed or decode-mapped bitmap), which ColorSync then converts.
    static func untaggedSRGBLinear(_ image: CGImage) -> FloatImage? {
        let bitsPerComponent = image.bitsPerComponent
        guard bitsPerComponent == 8 || bitsPerComponent == 16, !image.bitmapInfo.contains(.floatComponents), image.decode == nil,
              image.pixelFormatInfo == .packed, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data)
        else { return nil }
        let components: Int
        let hasAlpha: Bool
        let alphaFirst: Bool
        let premultiplied: Bool
        switch image.alphaInfo {
        case .none: (components, hasAlpha, alphaFirst, premultiplied) = (3, false, false, false)
        case .noneSkipLast: (components, hasAlpha, alphaFirst, premultiplied) = (4, false, false, false)
        case .noneSkipFirst: (components, hasAlpha, alphaFirst, premultiplied) = (4, false, true, false)
        case .last: (components, hasAlpha, alphaFirst, premultiplied) = (4, true, false, false)
        case .first: (components, hasAlpha, alphaFirst, premultiplied) = (4, true, true, false)
        case .premultipliedLast: (components, hasAlpha, alphaFirst, premultiplied) = (4, true, false, true)
        case .premultipliedFirst: (components, hasAlpha, alphaFirst, premultiplied) = (4, true, true, true)
        default: return nil
        }
        let bytesPerComponent = bitsPerComponent / 8
        let bytesPerPixel = components * bytesPerComponent
        guard image.bitsPerPixel == bitsPerComponent * components else { return nil }
        // Memory order of the logical components (R, G, B, A or A, R, G, B) and the sample byte order.
        let littleEndianSamples: Bool
        let reversed: Bool
        switch (bitsPerComponent, image.byteOrderInfo) {
        case (8, .orderDefault), (8, .order32Big): (littleEndianSamples, reversed) = (false, false)
        case (8, .order32Little) where components == 4: (littleEndianSamples, reversed) = (false, true)
        case (16, .orderDefault), (16, .order16Big): (littleEndianSamples, reversed) = (false, false)
        case (16, .order16Little): (littleEndianSamples, reversed) = (true, false)
        default: return nil
        }
        let width = image.width, height = image.height, bytesPerRow = image.bytesPerRow
        guard width > 0, height > 0, bytesPerRow >= width * bytesPerPixel, CFDataGetLength(data) >= bytesPerRow * (height - 1) + width * bytesPerPixel
        else { return nil }
        let maximum = Double((1 << bitsPerComponent) - 1)
        // Logical index of red, green, blue and alpha.
        let logical = alphaFirst ? (r: 1, g: 2, b: 3, a: 0) : (r: 0, g: 1, b: 2, a: 3)
        func memoryIndex(_ index: Int) -> Int { reversed ? components - 1 - index : index }
        let m = rec709ToRec2020
        var samples = [Float](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let row = bytes + y * bytesPerRow
            for x in 0..<width {
                let pixel = row + x * bytesPerPixel
                func sample(_ index: Int) -> Double {
                    let at = pixel + memoryIndex(index) * bytesPerComponent
                    if bytesPerComponent == 1 { return Double(at[0]) }
                    return littleEndianSamples ? Double(UInt16(at[0]) | UInt16(at[1]) << 8) : Double(UInt16(at[0]) << 8 | UInt16(at[1]))
                }
                let alphaSample = hasAlpha ? sample(logical.a) : maximum
                let alpha = alphaSample / maximum
                func linear(_ index: Int) -> Double {
                    let encoded = premultiplied ? (alphaSample > 0 ? min(1, sample(index) / alphaSample) : 0) : sample(index) / maximum
                    return srgbToLinear(encoded: encoded)
                }
                let l0 = linear(logical.r), l1 = linear(logical.g), l2 = linear(logical.b)
                let out = (y * width + x) * 4
                samples[out] = Float((m[0][0] * l0 + m[0][1] * l1 + m[0][2] * l2) * alpha)
                samples[out + 1] = Float((m[1][0] * l0 + m[1][1] * l1 + m[1][2] * l2) * alpha)
                samples[out + 2] = Float((m[2][0] * l0 + m[2][1] * l1 + m[2][2] * l2) * alpha)
                samples[out + 3] = Float(alpha)
            }
        }
        return FloatImage(width: width, height: height, channels: 4, samples: samples)
    }

    /// OP-RESIZE-1 to the placed size (premultiplied), α clamped to 0…1 and color to ≥ 0, × opacity.
    static func imageLayer(_ decoded: FloatImage, width: Int, height: Int, opacity: Float) -> FloatImage {
        var resized = ResampleReference.resize(decoded, to: OutputPixelSize(width: width, height: height))
        for index in 0..<(width * height) {
            let alpha = min(1, max(0, resized.samples[index * 4 + 3]))
            for channel in 0..<3 {
                resized.samples[index * 4 + channel] = max(0, resized.samples[index * 4 + channel]) * opacity
            }
            resized.samples[index * 4 + 3] = alpha * opacity
        }
        return resized
    }

    // MARK: Rotation

    /// Rotates clockwise by 0, 90, 180 or 270 degrees (an exact permutation of the samples).
    static func rotate(_ image: FloatImage, degrees: Int) -> FloatImage {
        let w = image.width, h = image.height, c = image.channels
        switch degrees {
        case 90, 270:
            var output = FloatImage(width: h, height: w, channels: c)
            for y in 0..<w {
                for x in 0..<h {
                    // 90: new(x, y) = old(y, h − 1 − x); 270: new(x, y) = old(w − 1 − y, x).
                    let sourceX = degrees == 90 ? y : w - 1 - y
                    let sourceY = degrees == 90 ? h - 1 - x : x
                    for channel in 0..<c { output[x, y, channel] = image[sourceX, sourceY, channel] }
                }
            }
            return output
        case 180:
            var output = FloatImage(width: w, height: h, channels: c)
            for y in 0..<h {
                for x in 0..<w {
                    for channel in 0..<c { output[x, y, channel] = image[w - 1 - x, h - 1 - y, channel] }
                }
            }
            return output
        default:
            return image
        }
    }
}

/// The watermark image checks (S21c): PhotoParsers' bounded header reader first (format, size,
/// the 64 MP decompression-bomb ceiling), then one ImageIO decode at exactly the header's size.
public struct ImageIOExportAssetInspector: ExportAssetInspector {
    public init() {}

    public func inspectHeader(_ bytes: Data) throws -> ExportAssetHeader {
        let header: RasterImageHeader
        do {
            header = try RasterImageHeaderReader.header([UInt8](bytes), maximumPixels: WatermarkLimits.maximumAssetHeaderPixels)
        } catch let failure {
            switch failure.kind {
            case .limitExceeded:
                throw PhotoError(.invalidInput, safeDiagnostic: "the image declares more than 64 megapixels and was not opened")
            case .unsupported:
                throw PhotoError(.unsupportedFormat, safeDiagnostic: "watermark images must be PNG or baseline or progressive JPEG (\(failure.reason))")
            case .malformed, .integrity:
                throw PhotoError(.invalidInput, safeDiagnostic: "the image file is damaged (\(failure.reason))")
            }
        }
        guard header.orientation == 1 else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "this JPEG is stored rotated (Exif orientation \(header.orientation)); "
                             + "save it upright, then choose it again")
        }
        return ExportAssetHeader(
            format: header.format == .png ? .png : .jpeg, width: header.width, height: header.height, bitDepth: header.bitDepth,
            hasAlpha: header.hasAlpha, hasICCProfile: header.hasICCProfile, declaresSRGB: header.declaresSRGB, orientation: header.orientation
        )
    }

    public func verifyDecodes(_ bytes: Data, header: ExportAssetHeader) throws {
        // The working limit is judged here too, before the decode, whoever calls (the store
        // checks it first; a 64 MP header must never reach a full decode through this entry).
        guard header.width <= WatermarkLimits.maximumAssetSide, header.height <= WatermarkLimits.maximumAssetSide,
              header.width * header.height <= WatermarkLimits.maximumAssetPixels
        else {
            throw PhotoError(.invalidInput, safeDiagnostic: "watermark images are limited to 8192 pixels a side and 16 megapixels in this build")
        }
        _ = try Self.decodeImage(bytes, header: header)
    }

    /// One ImageIO decode, refused unless ImageIO sees exactly one image of the header's size.
    static func decodeImage(_ bytes: Data, header: ExportAssetHeader) throws -> CGImage {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options), CGImageSourceGetCount(source) >= 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              (properties[kCGImagePropertyPixelWidth] as? Int) == header.width, (properties[kCGImagePropertyPixelHeight] as? Int) == header.height,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == header.width, image.height == header.height
        else { throw PhotoError(.invalidInput, safeDiagnostic: "the image could not be decoded at the size its header declares") }
        return image
    }
}

/// Strict watermark files (S21c): PhotoParsers' decoder, then the domain's validation.
public struct StrictWatermarkFileCodec: WatermarkFileCodec {
    public init() {}

    public func decode(_ bytes: Data) throws -> WatermarkRecord {
        let parsed: ParsedWatermarkFile
        do {
            parsed = try WatermarkFileDecoder.decode([UInt8](bytes))
        } catch let failure {
            switch failure.kind {
            case .unsupported: throw PhotoError(.unsupportedOperation, safeDiagnostic: "made by a newer version (\(failure.reason))")
            default: throw PhotoError(.integrityFailure, safeDiagnostic: "it is damaged (\(failure.reason))")
            }
        }
        let record = WatermarkRecord(id: parsed.id, name: parsed.name, spec: try Self.spec(parsed.spec))
        if let problem = record.validationProblem() { throw PhotoError(.integrityFailure, safeDiagnostic: problem) }
        return record
    }

    public func encode(_ record: WatermarkRecord) throws -> Data {
        if let problem = record.validationProblem() { throw PhotoError(.invalidInput, safeDiagnostic: problem) }
        return try CanonicalJSON.encode(WatermarkFileShape(id: record.id, name: record.name, schema: WatermarkLimits.schema, spec: record.spec))
    }

    struct WatermarkFileShape: Encodable {
        let id: String
        let name: String
        let schema: Int
        let spec: WatermarkSpec
    }

    static func spec(_ parsed: ParsedWatermarkSpec) throws -> WatermarkSpec {
        func bad(_ field: String) -> PhotoError { PhotoError(.integrityFailure, safeDiagnostic: "watermark field \(field) has an unknown value") }
        guard let kind = WatermarkKind(rawValue: parsed.kind) else { throw bad("kind") }
        guard let weight = WatermarkFontWeight(rawValue: parsed.fontWeight) else { throw bad("fontWeight") }
        guard let color = WatermarkColor(hex: parsed.color) else { throw bad("color") }
        guard let anchor = WatermarkAnchor(rawValue: parsed.anchor) else { throw bad("anchor") }
        var image: WatermarkImageReference?
        if let parsedImage = parsed.image {
            guard let format = WatermarkImageReference.Format(rawValue: parsedImage.format) else { throw bad("image.format") }
            image = WatermarkImageReference(sha256: parsedImage.sha256, width: parsedImage.width, height: parsedImage.height, format: format)
        }
        return WatermarkSpec(
            kind: kind, text: parsed.text, fontFamily: parsed.fontFamily, fontWeight: weight, color: color, shadow: parsed.shadow, image: image,
            sizePermille: parsed.sizePermille, opacity: parsed.opacity, anchor: anchor, insetXPermille: parsed.insetXPermille,
            insetYPermille: parsed.insetYPermille, rotation: parsed.rotation
        )
    }
}

/// The text and font services the Export panel uses through the composition root (S21c).
public enum WatermarkTextServices {
    /// Installed font families for the editor's font menu (system fonts only; none bundled).
    public static func availableFontFamilies() -> [String] { WatermarkRenderer.availableFontFamilies() }

    /// The PostScript name the font and weight resolve to on this Mac, or nil when the family is
    /// not installed (the editor shows it, so a weight a family lacks is never silently pretended).
    public static func faceName(family: String?, weight: WatermarkFontWeight) -> String? {
        WatermarkRenderer.font(family: family, weight: weight, size: 12).map { CTFontCopyPostScriptName($0) as String }
    }

    /// The placement of a mark on an output of `outputSize` (the numbers the panel shows), or the
    /// typed reason it cannot be placed (for example a font that is not installed).
    public static func placement(_ input: WatermarkRenderInput, outputSize: OutputPixelSize) throws -> WatermarkPlacement {
        try WatermarkRenderer.placement(input, outputSize: outputSize)
    }
}
