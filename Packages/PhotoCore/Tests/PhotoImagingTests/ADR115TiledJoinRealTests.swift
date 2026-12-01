import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-115 area review D-1 (2026-11-02): the production tiled path renders the RAW provider once per
/// window, and on some real files (R7 high ISO, iPhone DNG) the provider's output differs from the
/// whole-frame render by region (ADR-102 note 6; stored `identity-real.json`: up to 3.9 % of samples,
/// up to 7,066/65,535). Nothing judged whether **adjacent provider windows meet without a step**:
/// the only join test (`widerThanASurface`) uses a synthetic linear DNG with no demosaic or noise
/// reduction. This test forces `.tiledFromProvider` on real Bayer (and DNG) files and judges the joins.
///
/// **Predeclared line (written 2026-11-02 before any run of this test; no result was known):**
///
/// - D = tiled − whole-frame, per sample, in **8-bit code units** (16-bit codes / 257).
/// - For a band join at row y (y = 512 k), its step is the mean over every column and channel of
///   |D(y) − D(y − 1)|; for a column join at x, the mean over every row and channel of
///   |D(x) − D(x − 1)|. The reference steps are the same statistic for every other adjacent row
///   (column) pair more than ``guardPixels`` (16) from any join.
/// - **L1 (judged): every join's step ≤ the largest reference step + 0.25 code.**
///
/// Rationale: a seam is a discontinuity the tiling adds. Taking the difference from the whole-frame
/// render removes the photo's own content, so a join that only carries the provider's ordinary
/// region-independent scatter is no rougher than any other line of D (the largest of thousands of
/// non-join lines bounds it), while a window whose decode is shifted or smoothed differently from
/// its neighbour adds a step along the whole join, which stands out from every other line. The
/// 0.25-code allowance is a quarter of one 8-bit code as a mean along a line (at most one sample in
/// four moved by a code, or fewer by more): below the one-code step, the smallest change a smooth
/// 8-bit gradient can show.
///
/// **Report-only (recorded, not judged):** where the differing samples are — their density within
/// ``guardPixels`` of a join against their density elsewhere; the joins' step in the tiled raster's
/// own content against the content's neighbouring-line steps (`widerThanASurface`'s measure); the
/// signed mean of D on both sides of every join; the largest |D|.
///
/// Outcome handling (orchestrator, 2026-11-02): if a join steps, this round changes no rendering;
/// the result is recorded and the orchestrator decides (widen and feather the provider window's
/// overlap, or keep those bodies whole-frame by measuring them into `measuredModelDecodeBytesPerPixel`).
///
/// Real files only (explicit list, NOT RUN otherwise): `TR_ADR115_JOIN_FILES` (colon-separated),
/// planned as the R7 ISO 6400 public file, the 5D Mark IV public CR2 and the iPhone DNG of
/// `identity-real.json`. HEAVY (whole-frame renders of 24–33 MP): run under the heavy lease, alone.
@Suite("ADR-115 D-1: provider-window joins of the tiled export path on real files (explicit list)", .serialized)
struct ADR115TiledJoinRealTests {
    static let files: [URL] = ProcessInfo.processInfo.environment["TR_ADR115_JOIN_FILES"].map {
        $0.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    } ?? []

    /// Rows/columns either side of a join that the reference lines leave out (and the "near a join"
    /// zone of the report-only density).
    static let guardPixels = 16
    /// L1's allowance above the largest reference step, in 8-bit codes (predeclared).
    static let joinAllowanceCodes = 0.25
    /// The column route's widest tile (several column joins on every 24–33 MP file).
    static let columnRouteWidth = 2_048

    struct JoinStats {
        var bandJoins: [Int] = []
        var columnJoins: [Int] = []
        /// Per row y ≥ 1: mean |D(y) − D(y−1)|; per column x ≥ 1: mean |D(x) − D(x−1)| (8-bit codes).
        var rowStep: [Double] = []
        var columnStep: [Double] = []
        /// The same for the tiled raster's own content (report-only).
        var rowContentStep: [Double] = []
        var columnContentStep: [Double] = []
        var differingNear = 0, samplesNear = 0, differingFar = 0, samplesFar = 0
        var maxAbsCodes = 0.0
        /// Signed mean of D on the row (column) just before and at each join.
        var signedBefore: [Int: Double] = [:], signedAt: [Int: Double] = [:]
    }

    /// One pass over both rasters (packed RGB, 8 or 16 bits per sample); never holds D for more than two rows.
    static func analyse(whole: ADR102TiledExportTests.Rendered, tiled: ADR102TiledExportTests.Rendered, bitDepth: Int,
                        bandJoins: [Int], columnJoins: [Int]) -> JoinStats {
        let width = whole.width, height = whole.height
        let rowSamples = width * 3
        let scale = bitDepth == 16 ? 1.0 / 257.0 : 1.0
        var stats = JoinStats(bandJoins: bandJoins, columnJoins: columnJoins)
        stats.rowStep = [Double](repeating: 0, count: height)
        stats.rowContentStep = [Double](repeating: 0, count: height)
        var columnSum = [Double](repeating: 0, count: width)
        var columnContentSum = [Double](repeating: 0, count: width)
        let bandSet = Set(bandJoins), columnSet = Set(columnJoins)
        func nearJoin(_ value: Int, _ joins: [Int]) -> Bool { joins.contains { abs(value - $0) <= guardPixels } }
        let nearColumn = (0..<width).map { nearJoin($0, columnJoins) }
        var signedColumnBefore = [Int: Double](), signedColumnAt = [Int: Double]()
        var previousD = [Double](repeating: 0, count: rowSamples), currentD = [Double](repeating: 0, count: rowSamples)
        var previousT = [Double](repeating: 0, count: rowSamples), currentT = [Double](repeating: 0, count: rowSamples)
        whole.bytes.withUnsafeBufferPointer { wholeBytes in
            tiled.bytes.withUnsafeBufferPointer { tiledBytes in
                func sample(_ buffer: UnsafeBufferPointer<UInt8>, _ index: Int) -> Double {
                    bitDepth == 16 ? Double(Int(buffer[index * 2]) | Int(buffer[index * 2 + 1]) << 8) * scale : Double(buffer[index])
                }
                for y in 0..<height {
                    let rowNear = nearJoin(y, bandJoins)
                    var rowSigned = 0.0
                    for x in 0..<width {
                        let near = rowNear || nearColumn[x]
                        for channel in 0..<3 {
                            let index = y * rowSamples + x * 3 + channel
                            let t = sample(tiledBytes, index), d = t - sample(wholeBytes, index)
                            currentD[x * 3 + channel] = d
                            currentT[x * 3 + channel] = t
                            rowSigned += d
                            if d != 0 { stats.maxAbsCodes = max(stats.maxAbsCodes, abs(d)) }
                            if near {
                                stats.samplesNear += 1
                                if d != 0 { stats.differingNear += 1 }
                            } else {
                                stats.samplesFar += 1
                                if d != 0 { stats.differingFar += 1 }
                            }
                            if x > 0 {
                                columnSum[x] += abs(d - currentD[(x - 1) * 3 + channel])
                                columnContentSum[x] += abs(t - currentT[(x - 1) * 3 + channel])
                            }
                        }
                    }
                    for join in columnJoins {
                        var before = 0.0, at = 0.0
                        for channel in 0..<3 {
                            before += currentD[(join - 1) * 3 + channel]
                            at += currentD[join * 3 + channel]
                        }
                        signedColumnBefore[join, default: 0] += before
                        signedColumnAt[join, default: 0] += at
                    }
                    if y > 0 {
                        var step = 0.0, content = 0.0
                        for index in 0..<rowSamples {
                            step += abs(currentD[index] - previousD[index])
                            content += abs(currentT[index] - previousT[index])
                        }
                        stats.rowStep[y] = step / Double(rowSamples)
                        stats.rowContentStep[y] = content / Double(rowSamples)
                    }
                    if bandSet.contains(y) { stats.signedAt[y] = rowSigned / Double(rowSamples) }
                    if bandSet.contains(y + 1) { stats.signedBefore[y + 1] = rowSigned / Double(rowSamples) }
                    swap(&previousD, &currentD)
                    swap(&previousT, &currentT)
                }
            }
        }
        stats.columnStep = columnSum.map { $0 / Double(height * 3) }
        stats.columnContentStep = columnContentSum.map { $0 / Double(height * 3) }
        for join in columnSet {
            stats.signedBefore[-join] = (signedColumnBefore[join] ?? 0) / Double(height * 3)
            stats.signedAt[-join] = (signedColumnAt[join] ?? 0) / Double(height * 3)
        }
        return stats
    }

    /// L1 for one family of joins: (every join within the line, the rows of evidence).
    static func judge(steps: [Double], content: [Double], joins: [Int], extent: Int, label: String) -> (Bool, [[String: Any]], Double) {
        let reference = (1..<max(1, extent)).filter { index in !joins.contains { abs(index - $0) <= guardPixels } }.map { steps[$0] }
        let referenceContent = (1..<max(1, extent)).filter { index in !joins.contains { abs(index - $0) <= guardPixels } }.map { content[$0] }
        let largest = reference.max() ?? 0
        let line = largest + joinAllowanceCodes
        var within = true
        var rows: [[String: Any]] = []
        for join in joins where join > 0 && join < extent {
            let step = steps[join]
            within = within && step <= line
            rows.append(["family": label, "join": join, "stepCodes": step, "lineCodes": line, "withinLine": step <= line,
                         "reportOnly_contentStepCodes": content[join], "reportOnly_contentReferenceMax": referenceContent.max() ?? 0])
        }
        return (within, rows, largest)
    }

    @Test("L1: every provider-window join of the tiled path steps no more than the largest non-join line of (tiled − whole-frame) + 0.25 code; where the differences sit is recorded",
          .enabled(if: !files.isEmpty && photoImagingMetallib != nil))
    func providerJoinsOnRealFiles() async throws {
        let engine = try ADR102TiledExportTests.engine()
        defer { engine.shutdown() }
        let chosen = try ADR102TiledExportTests.recipes().filter { ["identity", "all"].contains($0.0) }
        var rows: [[String: Any]] = []
        var verdictRows: [[String: Any]] = []
        for url in Self.files {
            let handle = try S04OrientationAndRealPhotoTests.handle(url)
            for (name, values) in chosen {
                for bitDepth in [8, 16] {
                    let whole = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: bitDepth, route: .wholeFrame)
                    #expect(whole.path == .wholeFrame)
                    let halo = DevelopRenderEngine.declaredExportHalo(values, imageWidth: whole.width, imageHeight: whole.height)
                    let routes: [(String, Int?)] = [("provider-bands512", nil), ("provider-tiles512x\(Self.columnRouteWidth)", Self.columnRouteWidth)]
                    for (label, columns) in routes {
                        let tiled = try await ADR102TiledExportTests.render(engine, url, values, bitDepth: bitDepth,
                                                                            route: .tiledFromProvider(bandRows: 512, maximumColumns: columns))
                        #expect(tiled.path == .tiled && tiled.width == whole.width && tiled.height == whole.height)
                        let bytesPerSample = bitDepth == 16 ? 2 : 1
                        try #require(whole.bytes.count == whole.width * whole.height * 3 * bytesPerSample && tiled.bytes.count == whole.bytes.count,
                                     "packed rasters without row padding")
                        let plan = ExportTilePlan(width: whole.width, height: whole.height, bandRows: 512, maximumColumns: columns, halo: halo)
                        let bandJoins = plan.bands.dropFirst().compactMap { $0.first?.y }
                        var columnJoins: [Int] = []
                        var x = 0
                        for columnWidth in plan.columnWidths.dropLast() { x += columnWidth; columnJoins.append(x) }
                        let stats = Self.analyse(whole: whole, tiled: tiled, bitDepth: bitDepth, bandJoins: bandJoins, columnJoins: columnJoins)
                        let (bandsWithin, bandRows, bandReference) = Self.judge(steps: stats.rowStep, content: stats.rowContentStep, joins: bandJoins,
                                                                                 extent: whole.height, label: "band")
                        let (columnsWithin, columnRows, columnReference) = Self.judge(steps: stats.columnStep, content: stats.columnContentStep,
                                                                                       joins: columnJoins, extent: whole.width, label: "column")
                        let context = "\(url.lastPathComponent) \(name) \(bitDepth)-bit \(label)"
                        #expect(bandsWithin, "\(context): a band join steps beyond L1 \(bandRows.filter { ($0["withinLine"] as? Bool) == false })")
                        #expect(columnsWithin, "\(context): a column join steps beyond L1 \(columnRows.filter { ($0["withinLine"] as? Bool) == false })")
                        let densityNear = Double(stats.differingNear) / Double(max(1, stats.samplesNear))
                        let densityFar = Double(stats.differingFar) / Double(max(1, stats.samplesFar))
                        let signed = (bandJoins + columnJoins.map { -$0 }).map { join -> [String: Any] in
                            ["join": join < 0 ? "column \(-join)" : "band \(join)", "signedMeanBefore": stats.signedBefore[join] ?? 0,
                             "signedMeanAt": stats.signedAt[join] ?? 0]
                        }
                        verdictRows.append(["file": url.lastPathComponent, "recipe": name, "bits": bitDepth, "route": label,
                                            "L1": bandsWithin && columnsWithin ? "PASS" : "FAIL"])
                        rows.append([
                            "file": url.lastPathComponent, "camera": handle.cameraModel ?? "?", "width": whole.width, "height": whole.height,
                            "recipe": name, "bits": bitDepth, "route": label, "declaredHalo": halo, "windows": tiled.windows,
                            "L1": bandsWithin && columnsWithin ? "PASS" : "FAIL",
                            "bandReferenceMaxCodes": bandReference, "columnReferenceMaxCodes": columnReference,
                            "joins": bandRows + columnRows,
                            "reportOnly_differingNearJoins": stats.differingNear, "reportOnly_samplesNearJoins": stats.samplesNear,
                            "reportOnly_differingElsewhere": stats.differingFar, "reportOnly_samplesElsewhere": stats.samplesFar,
                            "reportOnly_densityRatioNearOverElsewhere": densityFar > 0 ? densityNear / densityFar : (densityNear > 0 ? -1 : 0),
                            "reportOnly_maxAbsDifferenceCodes": stats.maxAbsCodes, "reportOnly_signedMeans": signed,
                        ])
                    }
                }
            }
        }
        let predeclared: [String: String] = [
            "metric": "per join: mean |D(y)-D(y-1)| (band) or |D(x)-D(x-1)| (column), D = tiled - whole-frame in 8-bit codes (16-bit / 257)",
            "reference": "the same statistic on every other adjacent line more than \(Self.guardPixels) px from any join",
            "L1": "every join's step <= largest reference step + \(Self.joinAllowanceCodes) code",
            "reportOnly": "density of differing samples near joins vs elsewhere; content steps; signed means; max |D|",
        ]
        let evidence: [String: Any] = ["finding": "ADR-115 area review D-1", "predeclared": predeclared, "verdicts": verdictRows, "rows": rows]
        writeADR102Evidence("adr115-join-real.json", evidence)
    }
}
