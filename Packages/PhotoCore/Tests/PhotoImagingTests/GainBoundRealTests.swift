import CoreGraphics
import CoreImage
import Foundation
import Metal
import Testing
import PhotoContracts
import PhotoDomain
@_spi(Testing) @testable import PhotoImaging

// =====================================================================================================================
// GB-5 PREDECLARATION (ADR-090.1; gain-bound design §5, `TestWork/plans-2026-10-17/gain-bound-design.md`).
// Written 2026-10-17 and committed BEFORE the first GB-5 run: no GB-5 number existed when it was written. It is never
// edited after a result exists; thresholds are the design's and are never relaxed.
//
// THE ROW (design §5, verbatim in substance): "Real extremes at full resolution (5 public R7 files; inputs as decoded,
// Saturation +100, strong look matrix + Saturation +100; sharpen 60/1.2/25 and 150/1.0/25; Texture ±100) | Largest
// |channel| of a dark pixel ≤ 4 (simulated 2.43); sparkle count ≤ 2 % of b1a's on the same input (simulated 74 of
// 5,870 = 1.3 %); dark pixels off by > 64 16-bit codes between preview and export reduced by ≥ 90 % versus b1a on the
// sharpen rows (simulated 98–99.9 %). Texture rows and a synthetic ΔL = +3 EV row are reported only. Count of
// out-of-band pixels at defaults reported." Decision paragraph: a GB-5 peak or sparkle failure points to the single
// fallback arm A (same ρ), which this test does NOT implement (it only reports).
//
// FILES. The design names "the E-DB plan's '5 files at full resolution'". That plan
// (`TestWork/S10-S15-prep/experiments.md` E-DB, "5 files at full resolution only") never lists them, E-DB steps 1–3
// never ran (lab `q06-gb6-2026-10-17/predeclared.md` Part 2), and step 0's `sets.json`
// (the private feasibility lab) has no such list. My choice,
// fixed here: the public R7 members of sets C (colour) and D (detail/noise) of that `sets.json` — 5 files. Reason:
// chroma is what pushes a dark pixel out of band (C = the 3 public R7 with the highest p99 Oklab C), and D is the set
// where sharpening meets dark noise chroma (pb12 ISO 6400; pb29 ISO 1000, flagged outsidePlanRange there). SHA-256 from
// the corpus manifest `q01-r7-public-samples-2026-09-28/results/hashes.txt`, re-checked here with /usr/bin/shasum
// on the clone `<--s03-corpus>/r7/` before decoding (a mismatch fails the test):
//   pb35 (C) pb-canon_eos_r7_35.cr3 96138f65f467f6f3727dbbae7c86959706ae1dc1498a126e4b46b4c9d7b470d4
//   pb22 (C) pb-canon_eos_r7_22.cr3 7390a330dbbe0fed621222324b060725f560f34a4c26904052705887a38d2938
//   pb20 (C) pb-canon_eos_r7_20.cr3 5889c9b5166b67a892cb14024ff5ba38d907b083fe62463e7f48a2e36e6faa89
//   pb12 (D) pb-canon_eos_r7_12.cr3 d6cacccad59e3d17a55ec935134d6cd8c80d0a3df1d37f70f5569c157d222947
//   pb29 (D) pb-canon_eos_r7_29.cr3 afe41af4b3e787bc9eaf48bb58fa2a3642bf0a1409c903975b39545ff81750b0
//
// DECODE. As the export renderer's step 1 (ExportRenderer.swift): provider default decoder and default controls,
// `fullResolutionImage` (oriented, scale 1), ONE whole-frame task through `makeEphemeralProviderContext(.fullFloat)`
// into an RGBA32Float surface (`renderProviderFloat`), copied into a shared buffer (the export input, Float32).
//
// INPUTS (the simulation `gain-bound/gain_bound.py`, lines 47–53, 61–64, 190; reused verbatim). batch-b1a has no
// Saturation and no look operator (`DevelopGraph` stages `.presence` and `.cameraLook` are nil), so both are an
// explicit CPU pre-stage here, in Float64, exactly as the simulation did:
//   - "as decoded": the decoded values;
//   - "Saturation +100": the simulation's `saturate` (lab = M2·cbrt(M1·rgb) with its M1, M2 — M2[1][1], M2[2][1]
//     re-derived as there — a and b × 2, rgb = M1⁻¹·(M2⁻¹·lab)³; signed cube roots), on the working Rec.2020 values;
//   - "strong matrix + Saturation +100": saturate(STRONG·rgb), STRONG = [[1.20, −0.12, −0.08], [−0.08, 1.20, −0.12],
//     [−0.04, −0.16, 1.20]].
//   The export input is the Float64 result rounded to Float32; the preview input is the same Float64 value rounded to
//   half (the simulation's `img.astype(np.float16)`); alpha 1.
//
// ROWS (simulation lines 191–192): sharpen 60/1.2/25/0 and 150/1.0/25/0 (`DevelopGraph.applySharpen`, scale 1);
// Texture +100 and −100 (`DevelopGraph.applyDetailBand`, clarity 0, frame = the whole image, so r_m follows its long
// edge); synthetic ΔL = +3 EV on every pixel (simulation line 142: `dl = full(3)`): `trDetailBandApply` called directly
// with texture planes A = 1, B = −3 (so T = L − (A·L + B) = 3), k_t = 1, the gate off and no clarity.
//
// KERNELS AND CONTEXTS. NEW = the library built from this tree (TR_PHOTOIMAGING_METALLIB, rule A′). PARENT =
// TR_GAINBOUND_PARENT_METALLIB (built from batch-b1a affa3d7b, before A′). Export = Float32 input,
// `exportGraphContext` (RGBAf intermediates), RGBAf output. Preview = half input, the app's half graph context
// `graphContext` (RGBAh intermediates), RGBAh output. (Declared difference: the simulation's preview computed in
// Float32 between a half input and a half output; this one is the app's real half context.) Each output is rendered
// in 512-row bands of the whole-frame graph (Core Image reads each band's halo from the whole image).
//
// DEFINITIONS (simulation lines 203–206, 221–223, 227–241; reused verbatim):
//   - Y = 0.2627 R + 0.6780 G + 0.0593 B of the stage input (its Float32 export values, in Double);
//   - dark pixel: Y < 1e-3;
//   - peak: the largest |channel| (R, G, B) of the EXPORT output over dark pixels (a non-finite channel counts as an
//     infinite peak);
//   - sparkle: a dark pixel whose largest |output channel| (export) > 2 × its largest |input channel| + 0.05 (as numpy:
//     a NaN channel is not a sparkle, an infinite one is);
//   - 16-bit codes: codes(v) = 65535 · OETF(clip(TO_SRGB·v, 0, 1)), TO_SRGB of simulation line 47, the sRGB OETF
//     12.92·s for s ≤ 0.0031308 else 1.055·s^(1/2.4) − 0.055, not rounded; per pixel d = max over R, G, B of
//     |codes(preview) − codes(export)| of the same kernels (any NaN → 65535); "off by > 64" = d > 64 on a dark pixel;
//   - out-of-band pixel: m > 16·max(Y, 2⁻²⁰), m = max |channel − Y|, in Double on the export input (also reported:
//     the same in Float32 arithmetic as the kernels do it, and on the half input).
//
// PASS LINES (per input × sharpen row, pooled over the 5 files as the simulation pooled over its 44):
//   L1 peak: every file × input × sharpen row: NEW export peak ≤ 4 (and no non-finite NEW export value in a dark pixel);
//   L2 sparkle: for each input × sharpen row, Σ files sparkle(NEW) ≤ 0.02 × Σ files sparkle(PARENT) (0 when PARENT's is 0);
//   L3 parity: for each input × sharpen row, Σ files dark-off-by->64(NEW) ≤ 0.10 × Σ files (PARENT) (0 when PARENT's is 0).
// REPORT ONLY: the Texture ±100 and synthetic rows (same quantities, NEW and PARENT); out-of-band counts per input (the
// "as decoded" row is "at defaults"); preview peaks; the largest dark-pixel code difference; pixels whose NEW output
// differs from PARENT's (all and in gamut, export and preview); peak footprint (ri_lifetime_max_phys_footprint) and
// wall time. A band-mapping self-check (the input rendered through each context equals the stored input exactly) is
// required before measuring; it is not a GB-5 line. A line that fails stays FAIL; no retry into a pass.
// =====================================================================================================================
// ADDENDUM (2026-10-17, after run attempt 1; the text above is unchanged). Attempt 1 (logs in
// Evidence/2026-10-17-GAINBOUND/gb5/attempt1/) measured pb35 completely and then stopped at pb22's band-mapping
// self-check ("13 rows differ", memcmp of whole rows). The check is not a GB-5 line; it was a byte comparison that cannot
// say why bytes differ. It now compares value by value and classifies each difference: a subnormal stored value rendered
// as zero (GPU flush-to-zero of a tiny input), both NaN (payload), +0/−0, or "other". Only "other" (a finite, normal
// value changed, which a wrong row mapping would produce everywhere) fails; the counts and examples are recorded per
// file. No GB-5 definition, input, row or line changes.
// SECOND ADDENDUM (2026-10-17, orchestrator's request after attempt 2; nothing above changes). Report only, not a line:
// each sparkle and each dark pixel off by > 64 codes is also counted by whether the operator's input pixel is out of band
// (m > 16·Y_c, in Double as PixelChromaBound.blend), on the export input and on the half input; preview sparkles (the
// same definition on the half output against the half input) are recorded too. Test hygiene: each file runs inside an
// autorelease pool and the Core Image caches are cleared after it (attempt 2 kept 1.3–1.6 GB per file; peak 9.07 GB).
// =====================================================================================================================

/// A value moved into `concurrentPerform`'s closure (pointers into buffers whose chunks never overlap).
struct GB5Unchecked<T>: @unchecked Sendable {
    let value: T
}

struct GB5Failure: Error, CustomStringConvertible {
    let description: String
}

/// A shared-storage buffer with a linear texture on it: the CPU writes the pixels and Core Image reads the same memory.
final class GB5Plane {
    let buffer: any MTLBuffer
    let texture: any MTLTexture
    let width: Int
    let height: Int
    let rowBytes: Int
    let pixelBytes: Int

    init(device: any MTLDevice, width: Int, height: Int, format: MTLPixelFormat) throws {
        pixelBytes = format == .rgba32Float ? 16 : 8
        let alignment = max(1, device.minimumLinearTextureAlignment(for: format))
        rowBytes = (width * pixelBytes + alignment - 1) / alignment * alignment
        self.width = width
        self.height = height
        guard let buffer = device.makeBuffer(length: rowBytes * height, options: .storageModeShared) else {
            throw GB5Failure(description: "could not allocate a \(width)x\(height) plane")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead]
        guard let texture = buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: rowBytes) else {
            throw GB5Failure(description: "could not make a linear texture on the plane")
        }
        self.buffer = buffer
        self.texture = texture
    }

    var base: UnsafeMutableRawPointer { buffer.contents() }
}

/// Per kernel library, over the dark pixels of a band (or a file, or pooled).
struct GB5Lib {
    var peakExport = 0.0
    var peakPreview = 0.0
    var sparkle = 0
    var nonFiniteExport = 0
    var nonFinitePreview = 0
    var darkOver64 = 0
    var darkLargestCodes = 0.0
    // Report only (second addendum): the split by whether the operator's input pixel is out of band (m > 16·Y_c).
    var sparkleOutOfBand = 0
    var sparklePreview = 0
    var sparklePreviewOutOfBand = 0
    var darkOver64OutOfBandExportInput = 0
    var darkOver64OutOfBandHalfInput = 0

    mutating func merge(_ other: GB5Lib) {
        sparkleOutOfBand += other.sparkleOutOfBand
        sparklePreview += other.sparklePreview
        sparklePreviewOutOfBand += other.sparklePreviewOutOfBand
        darkOver64OutOfBandExportInput += other.darkOver64OutOfBandExportInput
        darkOver64OutOfBandHalfInput += other.darkOver64OutOfBandHalfInput
        peakExport = max(peakExport, other.peakExport)
        peakPreview = max(peakPreview, other.peakPreview)
        sparkle += other.sparkle
        nonFiniteExport += other.nonFiniteExport
        nonFinitePreview += other.nonFinitePreview
        darkOver64 += other.darkOver64
        darkLargestCodes = max(darkLargestCodes, other.darkLargestCodes)
    }

    var json: [String: Any] {
        ["peakDarkExport": GainBoundRealTests.json(peakExport), "peakDarkPreview": GainBoundRealTests.json(peakPreview), "sparkle": sparkle,
         "nonFiniteDarkExport": nonFiniteExport, "nonFiniteDarkPreview": nonFinitePreview, "darkOffBy64Codes": darkOver64,
         "darkLargestCodeDifference": GainBoundRealTests.json(darkLargestCodes),
         "reportOnlyBandSplit": [
            "sparkleExportByExportInput": ["inBand": sparkle - sparkleOutOfBand, "outOfBand": sparkleOutOfBand],
            "sparklePreviewByHalfInput": ["total": sparklePreview, "inBand": sparklePreview - sparklePreviewOutOfBand,
                                          "outOfBand": sparklePreviewOutOfBand],
            "darkOffBy64ByExportInput": ["inBand": darkOver64 - darkOver64OutOfBandExportInput, "outOfBand": darkOver64OutOfBandExportInput],
            "darkOffBy64ByHalfInput": ["inBand": darkOver64 - darkOver64OutOfBandHalfInput, "outOfBand": darkOver64OutOfBandHalfInput],
         ] as [String: Any]]
    }
}

/// One file × input × row.
struct GB5Cell {
    var new = GB5Lib()
    var parent = GB5Lib()
    var dark = 0
    var exportDiffering = 0
    var previewDiffering = 0
    var exportDifferingInGamut = 0
    var previewDifferingInGamut = 0

    mutating func merge(_ other: GB5Cell) {
        new.merge(other.new)
        parent.merge(other.parent)
        dark += other.dark
        exportDiffering += other.exportDiffering
        previewDiffering += other.previewDiffering
        exportDifferingInGamut += other.exportDifferingInGamut
        previewDifferingInGamut += other.previewDifferingInGamut
    }

    var json: [String: Any] {
        ["new": new.json, "parent": parent.json, "darkPixels": dark, "pixelsNewDiffersFromParentExport": exportDiffering,
         "pixelsNewDiffersFromParentPreview": previewDiffering, "inGamutPixelsNewDiffersFromParentExport": exportDifferingInGamut,
         "inGamutPixelsNewDiffersFromParentPreview": previewDifferingInGamut]
    }
}

/// The stage input's own counts.
struct GB5InputStats {
    var pixels = 0
    var dark = 0
    var inGamut = 0
    var outOfBand = 0
    var outOfBandFloat32 = 0
    var outOfBandHalf = 0
    var darkOutOfBand = 0
    var nonFinite = 0
    var largestRatio = 0.0

    mutating func merge(_ other: GB5InputStats) {
        pixels += other.pixels
        dark += other.dark
        inGamut += other.inGamut
        outOfBand += other.outOfBand
        outOfBandFloat32 += other.outOfBandFloat32
        outOfBandHalf += other.outOfBandHalf
        darkOutOfBand += other.darkOutOfBand
        nonFinite += other.nonFinite
        largestRatio = max(largestRatio, other.largestRatio)
    }

    var json: [String: Any] {
        ["pixels": pixels, "darkPixels": dark, "inGamutPixels": inGamut, "outOfBandPixels": outOfBand,
         "outOfBandPixelsFloat32Arithmetic": outOfBandFloat32, "outOfBandPixelsHalfInput": outOfBandHalf, "darkOutOfBandPixels": darkOutOfBand,
         "nonFiniteInputPixels": nonFinite, "largestChromaOverYc": GainBoundRealTests.json(largestRatio),
         "outOfBandPerMillion": Double(outOfBand) / Double(max(pixels, 1)) * 1e6]
    }
}

/// A 3 × 3 matrix as nine fields (no array access in the per-pixel loops).
struct GB5Matrix: Sendable {
    let a00, a01, a02, a10, a11, a12, a20, a21, a22: Double

    init(_ m: [[Double]]) {
        (a00, a01, a02) = (m[0][0], m[0][1], m[0][2])
        (a10, a11, a12) = (m[1][0], m[1][1], m[1][2])
        (a20, a21, a22) = (m[2][0], m[2][1], m[2][2])
    }

    /// `m·v` (numpy's `v @ m.T` for a row vector `v`).
    @inline(__always)
    func callAsFunction(_ v: (Double, Double, Double)) -> (Double, Double, Double) {
        (a00 * v.0 + a01 * v.1 + a02 * v.2, a10 * v.0 + a11 * v.1 + a12 * v.2, a20 * v.0 + a21 * v.1 + a22 * v.2)
    }
}

/// The band-mapping self-check's differing values by kind (the header's addendum).
struct GB5MappingCheck {
    var flushedSubnormal = 0
    var bothNaN = 0
    var signedZero = 0
    var other = 0
    var examples: [String] = []

    mutating func classify(stored: Double, shown: Double, storedIsSubnormal: Bool, shownIsZero: Bool, plane: String, file: String, row: Int,
                           value: Int) {
        if storedIsSubnormal, shownIsZero {
            flushedSubnormal += 1
        } else if stored.isNaN, shown.isNaN {
            bothNaN += 1
        } else if stored == 0, shown == 0 {
            signedZero += 1
        } else {
            other += 1
        }
        if examples.count < 12 {
            examples.append("\(file) \(plane) row \(row) x \(value / 4) channel \(value % 4): stored \(stored), rendered \(shown)")
        }
    }

    var json: [String: Any] {
        ["subnormalInputRenderedAsZero": flushedSubnormal, "bothNaN": bothNaN, "signedZero": signedZero, "other": other, "examples": examples]
    }
}

enum GB5Input: String, CaseIterable {
    case asDecoded = "as decoded"
    case saturation = "Saturation +100"
    case strongSaturation = "strong matrix + Saturation +100"
}

@Suite("ADR-090.1 GB-5: real extremes at full resolution (5 public R7 files), new kernels (rule A′) against batch-b1a's, export and preview", .serialized)
struct GainBoundRealTests {
    static let enabled = ProcessInfo.processInfo.environment["TR_GB5"] == "1" && corpusFolder != nil && photoImagingMetallib != nil
        && GainBoundTests.parentMetallib != nil

    static let files: [(id: String, set: String, name: String, sha256: String)] = [
        ("pb35", "C", "pb-canon_eos_r7_35.cr3", "96138f65f467f6f3727dbbae7c86959706ae1dc1498a126e4b46b4c9d7b470d4"),
        ("pb22", "C", "pb-canon_eos_r7_22.cr3", "7390a330dbbe0fed621222324b060725f560f34a4c26904052705887a38d2938"),
        ("pb20", "C", "pb-canon_eos_r7_20.cr3", "5889c9b5166b67a892cb14024ff5ba38d907b083fe62463e7f48a2e36e6faa89"),
        ("pb12", "D", "pb-canon_eos_r7_12.cr3", "d6cacccad59e3d17a55ec935134d6cd8c80d0a3df1d37f70f5569c157d222947"),
        ("pb29", "D", "pb-canon_eos_r7_29.cr3", "afe41af4b3e787bc9eaf48bb58fa2a3642bf0a1409c903975b39545ff81750b0"),
    ]

    static let bandRows = 512
    static let darkLimit = 1e-3
    static let rho = 16.0
    static let floorY = BasicToneCurve.floor
    // The simulation's matrices (gain_bound.py lines 47–53).
    static let toSRGB: [[Double]] = [[1.660491, -0.587641, -0.072850], [-0.124550, 1.132900, -0.008349], [-0.018151, -0.100579, 1.118730]]
    static let m1: [[Double]] = [[0.6167557879, 0.3601984021, 0.0230458100], [0.2651330603, 0.6358393714, 0.0990275683],
                                 [0.1001026313, 0.2039065205, 0.6959908482]]
    static let m2: [[Double]] = {
        var m: [[Double]] = [[0.2104542553, 0.7936177850, -0.0040720468], [1.9779984951, -2.4285922050, 0.4505937099],
                             [0.0259040371, 0.7827717289, -0.8086757660]]
        m[1][1] = -(m[1][0] + m[1][2])
        m[2][1] = -(m[2][0] + m[2][2])
        return m
    }()
    static let m1Inverse = inverse(m1)
    static let m2Inverse = inverse(m2)
    static let strong: [[Double]] = [[1.20, -0.12, -0.08], [-0.08, 1.20, -0.12], [-0.04, -0.16, 1.20]]
    static let toSRGBMatrix = GB5Matrix(toSRGB)
    static let m1Matrix = GB5Matrix(m1)
    static let m2Matrix = GB5Matrix(m2)
    static let m1InverseMatrix = GB5Matrix(m1Inverse)
    static let m2InverseMatrix = GB5Matrix(m2Inverse)
    static let strongMatrix = GB5Matrix(strong)

    static let provider = CIRAWFilterProvider(renderContext: S04ExposureAndKernelTests.renderContext)

    static func json(_ value: Double) -> Any { value.isFinite ? value : String(describing: value) }

    static func inverse(_ m: [[Double]]) -> [[Double]] {
        let a = m[0][0], b = m[0][1], c = m[0][2], d = m[1][0], e = m[1][1], f = m[1][2], g = m[2][0], h = m[2][1], i = m[2][2]
        let c00 = e * i - f * h, c01 = -(d * i - f * g), c02 = d * h - e * g
        let det = a * c00 + b * c01 + c * c02
        return [[c00 / det, -(b * i - c * h) / det, (b * f - c * e) / det],
                [c01 / det, (a * i - c * g) / det, -(a * f - c * d) / det],
                [c02 / det, -(a * h - b * g) / det, (a * e - b * d) / det]]
    }

    /// The simulation's `saturate` (gain_bound.py lines 61–64).
    @inline(__always)
    static func saturate(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let lms = m1Matrix(rgb)
        var lab = m2Matrix((cbrt(lms.0), cbrt(lms.1), cbrt(lms.2)))
        lab.1 *= 2
        lab.2 *= 2
        let root = m2InverseMatrix(lab)
        return m1InverseMatrix((root.0 * root.0 * root.0, root.1 * root.1 * root.1, root.2 * root.2 * root.2))
    }

    static func staged(_ input: GB5Input, _ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        switch input {
        case .asDecoded: rgb
        case .saturation: saturate(rgb)
        case .strongSaturation: saturate(strongMatrix(rgb))
        }
    }

    @inline(__always)
    static func encode(_ s: Double) -> Double {
        if s.isNaN { return .nan }
        let c = min(max(s, 0), 1)
        return (c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055) * 65535
    }

    /// The simulation's `codes(v, 16)` difference of two pixels (any NaN → 65535, as `np.nan_to_num(nan=65535)`).
    @inline(__always)
    static func codeDifference(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
        let sa = toSRGBMatrix(a), sb = toSRGBMatrix(b)
        let d0 = abs(encode(sa.0) - encode(sb.0)), d1 = abs(encode(sa.1) - encode(sb.1)), d2 = abs(encode(sa.2) - encode(sb.2))
        if d0.isNaN || d1.isNaN || d2.isNaN { return 65535 }
        return max(d0, d1, d2)
    }

    // MARK: Rows

    /// The synthetic row: ΔL = +3 EV on every pixel through `trDetailBandApply` (texture planes A = 1, B = −3, k_t = 1, ungated).
    static func syntheticGraph(_ kernels: PhotoImagingKernels) -> (CIImage) throws -> CIImage {
        { image in
            let extent = image.extent
            let one = DevelopGraph.packedCoefficientImage([1], width: 1, height: 1).clampedToExtent().cropped(to: extent)
            let minusThree = DevelopGraph.packedCoefficientImage([-3], width: 1, height: 1).clampedToExtent().cropped(to: extent)
            let placeholder = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
            let unused = placeholder.extent
            guard let output = kernels.detailBand.apply.apply(
                extent: extent,
                roiCallback: { index, rect in index == 0 || index >= 5 ? rect : unused },
                arguments: [image.samplingNearest(), placeholder.samplingNearest(), placeholder.samplingNearest(), placeholder.samplingNearest(),
                            placeholder.samplingNearest(), one.samplingNearest(), minusThree.samplingNearest(),
                            CIVector(x: 0, y: 1, z: 0.02, w: 0), CIVector(x: CGFloat(BasicToneCurve.floor), y: 0, z: 1, w: 0),
                            CIVector(x: 0, y: 0, z: 0, w: 0), CIVector(x: 1, y: 1, z: 0, w: 0)]
            ) else {
                throw GB5Failure(description: "the synthetic detail-band row could not be built")
            }
            return output
        }
    }

    /// (name, sharpen row: gated by L1–L3, graph builder).
    static func rows(width: Int, height: Int) throws -> [(String, Bool, (PhotoImagingKernels) -> (CIImage) throws -> CIImage)] {
        let sharpen60 = try SharpenValues(amount: 60, radiusTenths: 12, detail: 25, masking: 0)
        let sharpen150 = try SharpenValues(amount: 150, radiusTenths: 10, detail: 25, masking: 0)
        let texturePlus = try DetailBandValues(texture: 100, clarity: 0, version: 1)
        let textureMinus = try DetailBandValues(texture: -100, clarity: 0, version: 1)
        return [
            ("sharpen 60/1.2/25/0", true, { k in GainBoundTests.sharpenGraph(sharpen60, kernels: k) }),
            ("sharpen 150/1.0/25/0", true, { k in GainBoundTests.sharpenGraph(sharpen150, kernels: k) }),
            ("texture +100", false, { k in GainBoundTests.bandGraph(texturePlus, width: width, height: height, kernels: k) }),
            ("texture −100", false, { k in GainBoundTests.bandGraph(textureMinus, width: width, height: height, kernels: k) }),
            ("detailBand ΔL +3 EV (synthetic, every pixel)", false, { k in syntheticGraph(k) }),
        ]
    }

    // MARK: Inputs

    /// Writes the export input (unless `input` is as decoded: then it is `decoded` itself) and the half preview input, and
    /// counts the input's own pixels.
    static func fill(_ input: GB5Input, decoded: GB5Plane, stage: GB5Plane, half: GB5Plane) -> GB5InputStats {
        let width = decoded.width, height = decoded.height
        let chunk = 32
        let chunks = (height + chunk - 1) / chunk
        let results = UnsafeMutableBufferPointer<GB5InputStats>.allocate(capacity: chunks)
        results.initialize(repeating: GB5InputStats())
        defer { results.deallocate() }
        let shared = GB5Unchecked(value: (decoded.base, decoded.rowBytes, stage.base, stage.rowBytes, half.base, half.rowBytes, results))
        DispatchQueue.concurrentPerform(iterations: chunks) { part in
            let (decodedBase, decodedRowBytes, stageBase, stageRowBytes, halfBase, halfRowBytes, results) = shared.value
            var stats = GB5InputStats()
            let floatFloor = Float(BasicToneCurve.floor)
            for y in (part * chunk)..<min(height, (part + 1) * chunk) {
                let source = (decodedBase + y * decodedRowBytes).assumingMemoryBound(to: Float.self)
                let target = input == .asDecoded ? source : (stageBase + y * stageRowBytes).assumingMemoryBound(to: Float.self)
                let halves = (halfBase + y * halfRowBytes).assumingMemoryBound(to: Float16.self)
                for x in 0..<width {
                    let i = x * 4
                    let value = staged(input, (Double(source[i]), Double(source[i + 1]), Double(source[i + 2])))
                    if input != .asDecoded {
                        target[i] = Float(value.0)
                        target[i + 1] = Float(value.1)
                        target[i + 2] = Float(value.2)
                        target[i + 3] = 1
                    }
                    if input == .asDecoded {
                        halves[i] = Float16(source[i])
                        halves[i + 1] = Float16(source[i + 1])
                        halves[i + 2] = Float16(source[i + 2])
                    } else {
                        halves[i] = Float16(value.0)
                        halves[i + 1] = Float16(value.1)
                        halves[i + 2] = Float16(value.2)
                    }
                    halves[i + 3] = 1
                    // The input's own counts, on the stored export values.
                    let r = target[i], g = target[i + 1], b = target[i + 2]
                    stats.pixels += 1
                    guard r.isFinite, g.isFinite, b.isFinite else { stats.nonFinite += 1; continue }
                    let dr = Double(r), dg = Double(g), db = Double(b)
                    let luma = BasicToneCurve.luminance(dr, dg, db)
                    let m = max(abs(dr - luma), abs(dg - luma), abs(db - luma))
                    let yc = max(luma, floorY)
                    let dark = luma < darkLimit
                    if dark { stats.dark += 1 }
                    if dr >= 0, dg >= 0, db >= 0 { stats.inGamut += 1 }
                    stats.largestRatio = max(stats.largestRatio, m / yc)
                    if m > rho * yc {
                        stats.outOfBand += 1
                        if dark { stats.darkOutOfBand += 1 }
                    }
                    // As the kernels evaluate it: Float32 arithmetic, on the export and on the half input.
                    func outOfBandFloat(_ r: Float, _ g: Float, _ b: Float) -> Bool {
                        let fy = Float(0.2627) * r + Float(0.6780) * g + Float(0.0593) * b
                        let fm = max(abs(r - fy), abs(g - fy), abs(b - fy))
                        return fm > 16 * max(fy, floatFloor)
                    }
                    if outOfBandFloat(r, g, b) { stats.outOfBandFloat32 += 1 }
                    if outOfBandFloat(Float(halves[i]), Float(halves[i + 1]), Float(halves[i + 2])) { stats.outOfBandHalf += 1 }
                }
            }
            results[part] = stats
        }
        var total = GB5InputStats()
        for stats in results { total.merge(stats) }
        return total
    }

    // MARK: Bands

    static func render(_ image: CIImage, context: CIContext, into pointer: UnsafeMutableRawPointer, width: Int, imageHeight: Int, rows: Range<Int>,
                       half: Bool) {
        // NaN first, so that a render that wrote nothing shows up as non-finite output, never as stale values.
        if half {
            _ = pointer.initializeMemory(as: UInt16.self, repeating: 0x7E00, count: width * rows.count * 4)
        } else {
            _ = pointer.initializeMemory(as: UInt32.self, repeating: 0x7FC0_0000, count: width * rows.count * 4)
        }
        let rect = CGRect(x: 0, y: imageHeight - rows.upperBound, width: width, height: rows.count)
        context.render(image, toBitmap: pointer, rowBytes: width * (half ? 8 : 16), bounds: rect, format: half ? .RGBAh : .RGBAf,
                       colorSpace: WorkingSpaces.linearRec2020)
    }

    @inline(__always)
    static func dark(_ lib: inout GB5Lib, export e: UnsafeMutablePointer<Float>, preview p: UnsafeMutablePointer<Float16>, inputLargest: Double,
                     halfInputLargest: Double, exportInputOutOfBand: Bool, halfInputOutOfBand: Bool) {
        let out = (Double(e[0]), Double(e[1]), Double(e[2]))
        var sparkle = false
        if out.0.isFinite, out.1.isFinite, out.2.isFinite {
            let peak = max(abs(out.0), abs(out.1), abs(out.2))
            lib.peakExport = max(lib.peakExport, peak)
            sparkle = peak > 2 * inputLargest + 0.05
        } else {
            lib.nonFiniteExport += 1
            lib.peakExport = .infinity
            sparkle = !(out.0.isNaN || out.1.isNaN || out.2.isNaN)
        }
        if sparkle {
            lib.sparkle += 1
            if exportInputOutOfBand { lib.sparkleOutOfBand += 1 }
        }
        let shown = (Double(p[0]), Double(p[1]), Double(p[2]))
        var previewSparkle = false
        if shown.0.isFinite, shown.1.isFinite, shown.2.isFinite {
            let peak = max(abs(shown.0), abs(shown.1), abs(shown.2))
            lib.peakPreview = max(lib.peakPreview, peak)
            previewSparkle = peak > 2 * halfInputLargest + 0.05
        } else {
            lib.nonFinitePreview += 1
            lib.peakPreview = .infinity
            previewSparkle = !(shown.0.isNaN || shown.1.isNaN || shown.2.isNaN)
        }
        if previewSparkle {
            lib.sparklePreview += 1
            if halfInputOutOfBand { lib.sparklePreviewOutOfBand += 1 }
        }
        let difference = codeDifference(shown, out)
        if difference > 64 {
            lib.darkOver64 += 1
            if exportInputOutOfBand { lib.darkOver64OutOfBandExportInput += 1 }
            if halfInputOutOfBand { lib.darkOver64OutOfBandHalfInput += 1 }
        }
        lib.darkLargestCodes = max(lib.darkLargestCodes, difference)
    }

    /// One band's four outputs (NEW/PARENT × export/preview) against its input.
    static func analyse(rows: Range<Int>, width: Int, input: GB5Plane, half: GB5Plane,
                        outputs: (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafeMutableRawPointer)) -> GB5Cell {
        let chunk = 8
        let chunks = (rows.count + chunk - 1) / chunk
        let results = UnsafeMutableBufferPointer<GB5Cell>.allocate(capacity: chunks)
        results.initialize(repeating: GB5Cell())
        defer { results.deallocate() }
        let shared = GB5Unchecked(value: (input.base, input.rowBytes, half.base, half.rowBytes, outputs, results))
        let first = rows.lowerBound, count = rows.count
        DispatchQueue.concurrentPerform(iterations: chunks) { part in
            let (inputBase, inputRowBytes, halfBase, halfRowBytes, outputs, results) = shared.value
            var cell = GB5Cell()
            for row in (part * chunk)..<min(count, (part + 1) * chunk) {
                let y = first + row
                let source = (inputBase + y * inputRowBytes).assumingMemoryBound(to: Float.self)
                let halves = (halfBase + y * halfRowBytes).assumingMemoryBound(to: Float16.self)
                let newExport = (outputs.0 + row * width * 16).assumingMemoryBound(to: Float.self)
                let parentExport = (outputs.1 + row * width * 16).assumingMemoryBound(to: Float.self)
                let newPreview = (outputs.2 + row * width * 8).assumingMemoryBound(to: Float16.self)
                let parentPreview = (outputs.3 + row * width * 8).assumingMemoryBound(to: Float16.self)
                for x in 0..<width {
                    let i = x * 4
                    let r = Double(source[i]), g = Double(source[i + 1]), b = Double(source[i + 2])
                    if newExport[i].bitPattern != parentExport[i].bitPattern || newExport[i + 1].bitPattern != parentExport[i + 1].bitPattern
                        || newExport[i + 2].bitPattern != parentExport[i + 2].bitPattern {
                        cell.exportDiffering += 1
                        if r >= 0, g >= 0, b >= 0 { cell.exportDifferingInGamut += 1 }
                    }
                    if newPreview[i].bitPattern != parentPreview[i].bitPattern || newPreview[i + 1].bitPattern != parentPreview[i + 1].bitPattern
                        || newPreview[i + 2].bitPattern != parentPreview[i + 2].bitPattern {
                        cell.previewDiffering += 1
                        if halves[i] >= 0, halves[i + 1] >= 0, halves[i + 2] >= 0 { cell.previewDifferingInGamut += 1 }
                    }
                    guard BasicToneCurve.luminance(r, g, b) < darkLimit else { continue }
                    cell.dark += 1
                    let largest = max(abs(r), abs(g), abs(b))
                    let hr = Double(halves[i]), hg = Double(halves[i + 1]), hb = Double(halves[i + 2])
                    let halfLargest = max(abs(hr), abs(hg), abs(hb))
                    // Report only: out of band as PixelChromaBound.blend decides it (Double), on each context's input.
                    func outOfBand(_ r: Double, _ g: Double, _ b: Double) -> Bool {
                        let luma = BasicToneCurve.luminance(r, g, b)
                        return max(abs(r - luma), abs(g - luma), abs(b - luma)) > rho * max(luma, floorY)
                    }
                    let exportOut = outOfBand(r, g, b), halfOut = outOfBand(hr, hg, hb)
                    dark(&cell.new, export: newExport + i, preview: newPreview + i, inputLargest: largest, halfInputLargest: halfLargest,
                         exportInputOutOfBand: exportOut, halfInputOutOfBand: halfOut)
                    dark(&cell.parent, export: parentExport + i, preview: parentPreview + i, inputLargest: largest, halfInputLargest: halfLargest,
                         exportInputOutOfBand: exportOut, halfInputOutOfBand: halfOut)
                }
            }
            results[part] = cell
        }
        var total = GB5Cell()
        for cell in results { total.merge(cell) }
        return total
    }

    static func sha256(_ url: URL) throws -> String {
        let result = try S09Oracle.run("/usr/bin/shasum", ["-a", "256", url.path(percentEncoded: false)])
        guard result.status == 0 else { throw GB5Failure(description: "shasum failed: \(result.stderr)") }
        return String(String(decoding: result.stdout, as: UTF8.self).prefix(64))
    }

    // MARK: The test

    @Test("GB-5: 5 public R7 files at full resolution × 3 inputs × (sharpen 60/1.2/25, 150/1.0/25; Texture ±100 and the synthetic ΔL = +3 EV reported only); new kernels against batch-b1a's, float32 export and half preview: dark peak ≤ 4, sparkle ≤ 2 % of b1a's, dark pixels off by > 64 codes reduced ≥ 90 %",
          .enabled(if: GainBoundRealTests.enabled))
    func gb5RealExtremes() throws {
        let started = MetalRenderContext.now()
        let footprint = RusageFootprintReader()
        let footprintAtStart = footprint.physicalFootprint()
        let context = S04ExposureAndKernelTests.renderContext
        let corpus = try #require(corpusFolder)
        let newURL = try #require(photoImagingMetallib)
        let parentURL = try #require(GainBoundTests.parentMetallib)
        recordGatedRun("GB-5")  // B1-A review item 13
        let newKernels = try PhotoImagingKernels(metallibURL: newURL)
        let parentKernels = try PhotoImagingKernels(metallibURL: parentURL)
        // The matrix inverses (numpy's `inv` in the simulation): M·M⁻¹ = I within 1e-12.
        for (m, inverse) in [(Self.m1, Self.m1Inverse), (Self.m2, Self.m2Inverse)] {
            for row in 0..<3 {
                for column in 0..<3 {
                    let product = (0..<3).reduce(0.0) { $0 + m[row][$1] * inverse[$1][column] }
                    try #require(abs(product - (row == column ? 1 : 0)) < 1e-12, "matrix inverse \(row), \(column): \(product)")
                }
            }
        }

        var fileRows: [[String: Any]] = []
        // Pooled over the files, per input × row name.
        var pooled: [String: GB5Cell] = [:]
        // L1 per file × input × sharpen row.
        var peakFailures: [String] = []
        var rowNames: [String] = []
        var gatedRows: Set<String> = []

        for file in Self.files {
            // Test hygiene (second addendum): each file's planes, images and Core Image state are released before the next.
            try autoreleasepool {
                let fileStart = MetalRenderContext.now()
                let url = corpus.appending(path: "r7/\(file.name)")
                let hash = try Self.sha256(url)
                try #require(hash == file.sha256, "\(file.name): SHA-256 \(hash), predeclared \(file.sha256)")
                let handle = try S04OrientationAndRealPhotoTests.handle(url)
                let inspection = Self.provider.inspect(handle)
                let (config, _) = S04OrientationAndRealPhotoTests.config(handle, inspection)
                let full = try Self.provider.fullResolutionImage(handle, config: config)
                let width = Int(full.extent.width), height = Int(full.extent.height)
                let footprintBeforeDecode = footprint.physicalFootprint()

                // Decode: one whole-frame task into an RGBA32Float surface (as the export renderer), copied into a shared plane.
                let decoded = try GB5Plane(device: context.device, width: width, height: height, format: .rgba32Float)
                try autoreleasepool {
                    let surface = try context.makeFloatTexture(width: width, height: height)
                    try context.renderProviderFloat(full, into: surface, context: context.makeEphemeralProviderContext(precision: .fullFloat))
                    guard let buffer = context.queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else {
                        throw GB5Failure(description: "no blit encoder")
                    }
                    blit.copy(from: surface, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                              sourceSize: MTLSize(width: width, height: height, depth: 1), to: decoded.buffer, destinationOffset: 0,
                              destinationBytesPerRow: decoded.rowBytes, destinationBytesPerImage: decoded.rowBytes * height)
                    blit.endEncoding()
                    buffer.commit()
                    buffer.waitUntilCompleted()
                    _ = surface.setPurgeableState(.empty)
                }
                let decodeSeconds = MetalRenderContext.now() - fileStart
                let footprintAfterDecode = footprint.physicalFootprint()
                let stage = try GB5Plane(device: context.device, width: width, height: height, format: .rgba32Float)
                let half = try GB5Plane(device: context.device, width: width, height: height, format: .rgba16Float)
                let bandFloatBytes = width * Self.bandRows * 16, bandHalfBytes = width * Self.bandRows * 8
                let outputs = (UnsafeMutableRawPointer.allocate(byteCount: bandFloatBytes, alignment: 64),
                               UnsafeMutableRawPointer.allocate(byteCount: bandFloatBytes, alignment: 64),
                               UnsafeMutableRawPointer.allocate(byteCount: bandHalfBytes, alignment: 64),
                               UnsafeMutableRawPointer.allocate(byteCount: bandHalfBytes, alignment: 64))
                defer {
                    outputs.0.deallocate()
                    outputs.1.deallocate()
                    outputs.2.deallocate()
                    outputs.3.deallocate()
                }
                let rows = try Self.rows(width: width, height: height)
                rowNames = rows.map { $0.0 }
                gatedRows = Set(rows.filter { $0.1 }.map { $0.0 })
                var inputRows: [[String: Any]] = []
                var mapping = GB5MappingCheck()
                for input in GB5Input.allCases {
                    let inputStart = MetalRenderContext.now()
                    let stats = Self.fill(input, decoded: decoded, stage: stage, half: half)
                    let plane = input == .asDecoded ? decoded : stage
                    let floatImage = context.topDownImage(plane.texture)
                    let halfImage = context.topDownImage(half.texture)
                    if input == .asDecoded {
                        // Band-mapping self-check (not a GB-5 line): the first and last bands of the input, rendered through each
                        // context, equal the stored input value for value. The header's addendum: a differing value is classified; only
                        // an "other" difference (a finite, non-subnormal value changed, or a value moved) fails the check.
                        for rowsChecked in [0..<min(Self.bandRows, height), max(0, height - Self.bandRows)..<height] {
                            Self.render(floatImage, context: context.exportGraphContext, into: outputs.0, width: width, imageHeight: height,
                                        rows: rowsChecked, half: false)
                            Self.render(halfImage, context: context.graphContext, into: outputs.2, width: width, imageHeight: height,
                                        rows: rowsChecked, half: true)
                            for (index, y) in rowsChecked.enumerated() {
                                let storedFloat = (plane.base + y * plane.rowBytes).assumingMemoryBound(to: Float.self)
                                let shownFloat = (outputs.0 + index * width * 16).assumingMemoryBound(to: Float.self)
                                let storedHalf = (half.base + y * half.rowBytes).assumingMemoryBound(to: Float16.self)
                                let shownHalf = (outputs.2 + index * width * 8).assumingMemoryBound(to: Float16.self)
                                for value in 0..<(width * 4) {
                                    let a = storedFloat[value], b = shownFloat[value]
                                    if a.bitPattern != b.bitPattern {
                                        mapping.classify(stored: Double(a), shown: Double(b), storedIsSubnormal: a.isSubnormal, shownIsZero: b == 0,
                                                         plane: "export float32", file: file.id, row: y, value: value)
                                    }
                                    let c = storedHalf[value], d = shownHalf[value]
                                    if c.bitPattern != d.bitPattern {
                                        mapping.classify(stored: Double(c), shown: Double(d), storedIsSubnormal: c.isSubnormal, shownIsZero: d == 0,
                                                         plane: "preview half", file: file.id, row: y, value: value)
                                    }
                                }
                            }
                            try #require(mapping.other == 0, "\(file.id): band mapping self-check, rows \(rowsChecked): \(mapping.json)")
                        }
                    }
                    var rowResults: [[String: Any]] = []
                    for (name, gated, make) in rows {
                        let rowStart = MetalRenderContext.now()
                        let graphs = (try make(newKernels)(floatImage), try make(parentKernels)(floatImage),
                                      try make(newKernels)(halfImage), try make(parentKernels)(halfImage))
                        var cell = GB5Cell()
                        var first = 0
                        while first < height {
                            let band = first..<min(height, first + Self.bandRows)
                            autoreleasepool {
                                Self.render(graphs.0, context: context.exportGraphContext, into: outputs.0, width: width, imageHeight: height, rows: band, half: false)
                                Self.render(graphs.1, context: context.exportGraphContext, into: outputs.1, width: width, imageHeight: height, rows: band, half: false)
                                Self.render(graphs.2, context: context.graphContext, into: outputs.2, width: width, imageHeight: height, rows: band, half: true)
                                Self.render(graphs.3, context: context.graphContext, into: outputs.3, width: width, imageHeight: height, rows: band, half: true)
                            }
                            cell.merge(Self.analyse(rows: band, width: width, input: plane, half: half, outputs: outputs))
                            first = band.upperBound
                        }
                        context.exportGraphContext.clearCaches()
                        context.graphContext.clearCaches()
                        pooled["\(input.rawValue) | \(name)", default: GB5Cell()].merge(cell)
                        if gated, !(cell.new.peakExport <= 4 && cell.new.nonFiniteExport == 0) {
                            peakFailures.append("\(file.id) \(input.rawValue) \(name): peak \(cell.new.peakExport), non-finite \(cell.new.nonFiniteExport)")
                        }
                        var row = cell.json
                        row["row"] = name
                        row["gated"] = gated
                        row["seconds"] = MetalRenderContext.now() - rowStart
                        rowResults.append(row)
                        print("GB-5 \(file.id) | \(input.rawValue) | \(name): dark \(cell.dark); peak new \(cell.new.peakExport) parent \(cell.parent.peakExport); "
                              + "sparkle new \(cell.new.sparkle) parent \(cell.parent.sparkle); >64 new \(cell.new.darkOver64) parent \(cell.parent.darkOver64); "
                              + "differing export \(cell.exportDiffering) (in gamut \(cell.exportDifferingInGamut)); "
                              + String(format: "%.1f s", MetalRenderContext.now() - rowStart))
                    }
                    var inputRow = stats.json
                    inputRow["input"] = input.rawValue
                    inputRow["rows"] = rowResults
                    inputRow["seconds"] = MetalRenderContext.now() - inputStart
                    inputRows.append(inputRow)
                    print("GB-5 \(file.id) | \(input.rawValue): out of band \(stats.outOfBand) of \(stats.pixels) (dark \(stats.darkOutOfBand)), dark \(stats.dark)")
                }
                fileRows.append(["id": file.id, "set": file.set, "file": "r7/\(file.name)", "sha256": hash, "width": width, "height": height,
                                 "decoder": config.decoderVersion, "decodeSeconds": decodeSeconds,
                                 "footprintBeforeDecode": footprintBeforeDecode, "footprintAfterDecode": footprintAfterDecode,
                                 "footprintAfterFile": footprint.physicalFootprint(), "lifetimeMaximumFootprintSoFar": footprint.lifetimeMaximumFootprint(),
                                 "seconds": MetalRenderContext.now() - fileStart, "inputs": inputRows, "bandMappingSelfCheck": mapping.json])
                writeS13Evidence("GB-5-partial.json", ["files": fileRows, "note": "written after each file; GB-5.json is the final record"] as [String: Any])
            }
            context.exportGraphContext.clearCaches()
            context.graphContext.clearCaches()
            context.providerContext.clearCaches()
        }

        // Pooled lines.
        var pooledRows: [[String: Any]] = []
        var sparkleFailures: [String] = [], parityFailures: [String] = [], inGamutFailures: [String] = []
        for input in GB5Input.allCases {
            for name in rowNames {
                guard let cell = pooled["\(input.rawValue) | \(name)"] else { continue }
                let gated = gatedRows.contains(name)
                var row = cell.json
                row["input"] = input.rawValue
                row["row"] = name
                row["gated"] = gated
                let sparkleRatio = cell.parent.sparkle > 0 ? Double(cell.new.sparkle) / Double(cell.parent.sparkle) : (cell.new.sparkle == 0 ? 0 : Double.infinity)
                let parityReduction = cell.parent.darkOver64 > 0 ? 1 - Double(cell.new.darkOver64) / Double(cell.parent.darkOver64) : (cell.new.darkOver64 == 0 ? 1 : -Double.infinity)
                row["sparkleNewOverParent"] = Self.json(sparkleRatio)
                row["darkOffBy64Reduction"] = Self.json(parityReduction)
                // B1-A review item 12 (GB-1 on real pixels): an in-gamut pixel is in band, so A′ must leave it exactly as
                // batch-b1a rendered it, in both contexts, on every row.
                if cell.exportDifferingInGamut != 0 || cell.previewDifferingInGamut != 0 {
                    inGamutFailures.append("\(input.rawValue) \(name): export \(cell.exportDifferingInGamut), preview \(cell.previewDifferingInGamut)")
                }
                if gated {
                    let sparklePass = Double(cell.new.sparkle) <= 0.02 * Double(cell.parent.sparkle)
                    let parityPass = Double(cell.new.darkOver64) <= 0.10 * Double(cell.parent.darkOver64)
                    let peakPass = cell.new.peakExport <= 4 && cell.new.nonFiniteExport == 0
                    row["L1peak"] = peakPass ? "PASS" : "FAIL"
                    row["L2sparkle"] = sparklePass ? "PASS" : "FAIL"
                    row["L3parity"] = parityPass ? "PASS" : "FAIL"
                    if !sparklePass { sparkleFailures.append("\(input.rawValue) \(name): new \(cell.new.sparkle), parent \(cell.parent.sparkle)") }
                    if !parityPass { parityFailures.append("\(input.rawValue) \(name): new \(cell.new.darkOver64), parent \(cell.parent.darkOver64)") }
                }
                pooledRows.append(row)
            }
        }
        let wall = MetalRenderContext.now() - started
        let lines: [String: Any] = [
            "L1 peak ≤ 4 (every file × input × sharpen row, NEW export)": peakFailures.isEmpty ? "PASS" : "FAIL",
            "L1 failures": peakFailures,
            "L2 sparkle NEW ≤ 0.02 × PARENT (pooled, per input × sharpen row)": sparkleFailures.isEmpty ? "PASS" : "FAIL",
            "L2 failures": sparkleFailures,
            "L3 dark off by > 64 codes NEW ≤ 0.10 × PARENT (pooled, per input × sharpen row)": parityFailures.isEmpty ? "PASS" : "FAIL",
            "L3 failures": parityFailures,
            "in-gamut pixels identical to batch-b1a (every input × row, export and preview)": inGamutFailures.isEmpty ? "PASS" : "FAIL",
            "in-gamut failures": inGamutFailures,
        ]
        writeS13Evidence("GB-5.json", [
            "predeclaration": "GainBoundRealTests.swift header comment (committed before the first GB-5 run)",
            "files": fileRows, "pooled": pooledRows, "lines": lines,
            "newLibrary": newURL.path(percentEncoded: false), "parentLibrary": parentURL.path(percentEncoded: false),
            "footprintAtStart": footprintAtStart, "lifetimeMaximumFootprint": footprint.lifetimeMaximumFootprint(),
            "footprintTool": "proc_pid_rusage RUSAGE_INFO_V4 ri_lifetime_max_phys_footprint (whole test process)",
            "wallSeconds": wall, "timing": "shared machine; indicative only (ADR-081)",
        ] as [String: Any])
        print("GB-5 lines: L1 \(peakFailures.isEmpty ? "PASS" : "FAIL"), L2 \(sparkleFailures.isEmpty ? "PASS" : "FAIL"), L3 \(parityFailures.isEmpty ? "PASS" : "FAIL"); "
              + "lifetime max footprint \(footprint.lifetimeMaximumFootprint()) B; \(Int(wall)) s")
        #expect(peakFailures.isEmpty, "GB-5 L1 (dark peak ≤ 4): \(peakFailures)")
        #expect(sparkleFailures.isEmpty, "GB-5 L2 (sparkle ≤ 2 % of batch-b1a's): \(sparkleFailures)")
        #expect(parityFailures.isEmpty, "GB-5 L3 (dark pixels off by > 64 codes reduced ≥ 90 %): \(parityFailures)")
        #expect(inGamutFailures.isEmpty, "GB-5: in-gamut pixels differ from batch-b1a (exportDifferingInGamut / previewDifferingInGamut must be 0): \(inGamutFailures)")
    }
}
