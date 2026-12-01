import CoreImage
import Foundation
import PhotoDomain

/// OP-GRAIN-1 version 1: the CPU reference (Float64) of grain and the uniforms of the GPU kernel
/// `trGrainApply` (S10–S15 operator sheets section 6.2; C-29, C-30, C-31).
///
/// **Domain.** The pinned Oklab (``Oklab``) of the working image, last before display, export
/// resize and output sharpening. Adobe's noise pattern is not reproduced.
///
/// **Equation.** `L′ = L + 0.04·(amount/100)·bump(L; 0.55, 0.35)·F_c(q)`; a and b are unchanged
/// (monochrome grain); back to RGB. `bump` is 0 for `L ≤ 0.2` or `L ≥ 0.9`, so deep shadows and
/// near-whites are untouched. With `|F_c| ≤ 4` the map `L → L′` has slope
/// `≥ 1 − 0.04·4·1.5/0.35 = 0.314` for every size (build-time test). Alpha is unchanged and
/// nothing is clamped. At amount 0 the operation has no node (GR-F4).
///
/// **The field** `F_c` is content-independent (``GrainFieldGenerator``): it depends on the
/// stored seed, size, roughness and the pixel's lattice coordinate only, so it is generated
/// once per field and cached (``GrainFieldCache``); only this per-pixel amplitude runs on
/// every frame.
///
/// **Scale (C-30; a declared approximation only as the sheet states).** At 100% and in export
/// the field is exact. On the fit surface the same lattice values pass through a Gaussian
/// prefilter (`σ_eff`), so the grain's standard deviation is naturally lower (0.756 at half
/// scale, 0.621 at 0.368), as in a downsized export. The full-resolution field is the
/// reference: ADR-063's settled fit view (the downsized full-resolution render) uses it.
///
/// The constants marked (tune) await E-GRAIN (the look freeze); they are not tuned here.
public struct GrainOperator: Sendable, Hashable {
    /// `L′ = L + amplitude·(amount/100)·bump·F_c` (tune).
    public static let amplitude = 0.04
    /// `bump(L; center, width)` (tune).
    public static let bumpCenter = 0.55
    public static let bumpWidth = 0.35
    /// The least `dL′/dL`: `1 − amplitude·bound·1.5/width`.
    public static let minimumSlope = 1 - amplitude * GrainFieldSpec.bound * 1.5 / bumpWidth

    /// `amplitude · amount/100`.
    public let strength: Double

    public init(_ values: GrainValues) {
        strength = Self.amplitude * Double(values.amount) / 100
    }

    /// `L → L′` for a bounded field value.
    public func lightness(_ lightness: Double, field: Double) -> Double {
        lightness + strength * Oklab.bump(lightness, center: Self.bumpCenter, width: Self.bumpWidth) * field
    }

    /// One pixel (extended linear Rec.2020) for the bounded field value at its lattice point.
    public func apply(_ rgb: Oklab.Vector, field: Double) -> Oklab.Vector {
        let lab = Oklab.lab(fromRGB: rgb)
        return Oklab.rgb(fromLab: Oklab.Vector(lightness(lab.x, field: field), lab.y, lab.z))
    }

    /// The uniform of `trGrainApply` (float32): `(amplitude·amount/100, center, width, 0)`.
    public var kernelParameters: [Float] { [Float(strength), Float(Self.bumpCenter), Float(Self.bumpWidth), 0] }
}

/// What the field image of one render needs: the field, where the image sits in the output
/// frame and in Core Image's space, and whether generated tiles are kept.
///
/// An `NSObject` so that Core Image can compare two requests (equal requests are the same field
/// image); immutable.
final class GrainFieldRequest: NSObject, @unchecked Sendable {
    let spec: GrainFieldSpec
    /// The image's first pixel in the output frame.
    let originX: Int
    let originY: Int
    /// The image's Core Image extent: `minX`, and `maxY` (row 0 of the image is at `maxY`).
    let extentMinX: Int
    let extentMaxY: Int
    /// False for export: tiles are read from the cache but none is kept.
    let store: Bool

    init(spec: GrainFieldSpec, originX: Int, originY: Int, extentMinX: Int, extentMaxY: Int, store: Bool) {
        self.spec = spec
        self.originX = originX
        self.originY = originY
        self.extentMinX = extentMinX
        self.extentMaxY = extentMaxY
        self.store = store
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? GrainFieldRequest else { return false }
        return spec == other.spec && originX == other.originX && originY == other.originY && extentMinX == other.extentMinX
            && extentMaxY == other.extentMaxY && store == other.store
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(spec)
        hasher.combine(originX)
        hasher.combine(originY)
        hasher.combine(extentMinX)
        hasher.combine(extentMaxY)
        return hasher.finalize()
    }
}

/// The field image: a Core Image generator that fills exactly the region a render asks for from
/// the cached field tiles (a 100% view asks for its visible part, an export for one band at a
/// time, so no whole-frame field is ever held for them). One Float32 channel: `F_c`.
///
/// Row order: the first row of the output memory is the **top** row of the region (the highest
/// `y` in Core Image's bottom-up space), as for every Core Image bitmap.
final class GrainFieldProcessor: CIImageProcessorKernel {
    static let requestKey = "request"
    /// One 32-bit float channel. (Should a Core Image release refuse it for processors, the
    /// documented fallback is `.RGBAf` with ``channels`` 4; nothing else changes.)
    static var fieldFormat: CIFormat { .Rf }
    static var channels: Int { 1 }

    override class var outputFormat: CIFormat { fieldFormat }
    override class var outputIsOpaque: Bool { true }
    override class var synchronizeInputs: Bool { false }

    override class func process(with inputs: [any CIImageProcessorInput]?, arguments: [String: Any]?, output: any CIImageProcessorOutput) throws {
        guard let request = arguments?[requestKey] as? GrainFieldRequest else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the grain field was asked for without its request")
        }
        let region = output.region.integral
        let width = Int(region.width), height = Int(region.height)
        guard width > 0, height > 0 else { return }
        // Region column 0 is Core Image x = region.minX; region row 0 (memory) is the top row,
        // Core Image y = region.maxY − 1, which is image row `extentMaxY − region.maxY`.
        let x = request.originX + Int(region.minX) - request.extentMinX
        let y = request.originY + request.extentMaxY - Int(region.maxY)
        let values = GrainFieldCache.shared.field(request.spec, x: x, y: y, width: width, height: height, store: request.store)
        let channels = Self.channels
        let rowBytes = output.bytesPerRow
        let base = output.baseAddress
        values.withUnsafeBufferPointer { source in
            for row in 0..<height {
                let line = base.advanced(by: row * rowBytes).assumingMemoryBound(to: Float.self)
                if channels == 1 {
                    line.update(from: source.baseAddress! + row * width, count: width)
                } else {
                    for column in 0..<width {
                        let value = source[row * width + column]
                        for channel in 0..<channels { line[column * channels + channel] = channel == 3 ? 1 : value }
                    }
                }
            }
        }
    }
}
