import Foundation
import Testing
@testable import PhotoDomain

/// ADR-102 (user, 2026-10-24): exports of any size. Pure rules: the path choice (admission's
/// planner), the tile plan, the 16,384 px Metal limit, the tiled estimate and the refusal.
@Suite("ADR-102 any-size export: path choice and tile planning")
struct ADR102DomainTests {
    static func descriptor(_ width: Int, _ height: Int, _ format: ExportFormat, model: String? = nil) -> ExportItemDescriptor {
        ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: width, height: height, format: format, encoderIdentity: "t",
                             encoderResidentBytes: 0, outputEstimateBytes: 0, cameraModel: model)
    }

    @Test("No megapixel ceiling: 45, 61, 102, 150 and 200 MP sources export at 8 and 16 bits; whole-frame where it fits the budget, tiled otherwise")
    func noCeiling() {
        // (width, height): D850, A7R IV, GFX 100 class (both orientations), IQ4 150 class, 200 MP.
        let sizes = [(8256, 5504), (9504, 6336), (11_648, 8_736), (8_736, 11_648), (14_204, 10_652), (16_320, 12_240)]
        for (width, height) in sizes {
            for format in ExportFormat.allCases {
                let item = Self.descriptor(width, height, format)
                let whole = ExportItemDescriptor.wholeFrameNeed(item.wholeFrameEstimate, model: nil, precision: item.renderPrecision,
                                                                pixels: width * height)
                // ADR-115 D-2: whole-frame only within the planning limit (budget less the app's allowance).
                #expect(item.renderPath == (whole <= ExportRenderPlanner.planningLimit() ? .wholeFrame : .tiled), "\(width)x\(height) \(format)")
                #expect(item.estimate == (item.renderPath == .tiled ? item.tiledEstimate : item.wholeFrameEstimate))
                #expect(ExportItemDescriptor.tiledNeed(item.tiledEstimate) < ExportLimits.exportMemoryBudgetBytes)
            }
        }
        // ADR-106 raised the item budget to 12 GiB: a 102 MP 16-bit source still tiles (6.1 GB … 13.6 GB
        // whole-frame first-item need), a 45 MP one no longer has to.
        #expect(Self.descriptor(11_648, 8_736, .tiff).renderPath == .tiled)
        #expect(Self.descriptor(8256, 5504, .tiff).renderPath == .wholeFrame)
        // At ADR-079's 5 GiB (kept as the performance-phase target) the same planner tiles 45–102 MP
        // where the tiled need leaves room for the app's allowance (ADR-115 D-2: 5 GiB − 2 GiB − 64 MiB),
        // and refuses the rest with the reason instead of planning an item that would wait forever.
        for (width, height) in sizes.prefix(4) {
            let item = Self.descriptor(width, height, .jpeg)
            let whole = ExportItemDescriptor.wholeFrameNeed(item.wholeFrameEstimate, model: nil, precision: item.renderPrecision, pixels: width * height)
            let tiled = ExportItemDescriptor.tiledNeed(item.tiledEstimate)
            let limit = ExportRenderPlanner.planningLimit(budget: ExportLimits.performancePhaseExportBudgetBytes)
            #expect(whole > limit, "\(width)x\(height): never whole-frame at 5 GiB")
            #expect(ExportRenderPlanner.path(width: width, height: height, wholeFrameNeed: whole, tiledNeed: tiled,
                                             budget: ExportLimits.performancePhaseExportBudgetBytes) == (tiled <= limit ? .tiled : .refused),
                    "\(width)x\(height) at 5 GiB")
        }
        // The 45 MP D850 still tiles at 5 GiB.
        let d850 = Self.descriptor(8256, 5504, .jpeg)
        #expect(ExportRenderPlanner.path(width: 8256, height: 5504, wholeFrameNeed: .max, tiledNeed: ExportItemDescriptor.tiledNeed(d850.tiledEstimate),
                                         budget: ExportLimits.performancePhaseExportBudgetBytes) == .tiled)
        #expect(ExportRenderPlanner.isExportable(width: 11_648, height: 8_736))
    }

    @Test("Whole-frame is the reference: every source of 36 MP or less takes it at both precisions, for any camera model")
    func wholeFrameWhereItFits() {
        for (width, height) in [(6000, 4000), (6960, 4640), (4640, 6960), (7_200, 5_000), (3000, 2000), (1, 1)] {
            for format in ExportFormat.allCases {
                for model in [nil, "Canon EOS R7", "Unknown body"] {
                    #expect(Self.descriptor(width, height, format, model: model).renderPath == .wholeFrame, "\(width)x\(height) \(format) \(model ?? "-")")
                }
            }
        }
        // The R7's measured provider phase (67/87 B/px + surface, +15 %) fits far larger sources than its own.
        #expect(Self.descriptor(8256, 5504, .jpeg, model: "Canon EOS R7").renderPath == .wholeFrame)
    }

    @Test("The choice uses static figures only: the same inputs always give the same path, and tiled needs less than whole-frame")
    func staticChoice() {
        for pixels in stride(from: 20_000_000, through: 160_000_000, by: 7_000_000) {
            let width = Int((Double(pixels) * 1.5).squareRoot()), height = pixels / max(1, width)
            for format in ExportFormat.allCases {
                let a = Self.descriptor(width, height, format), b = Self.descriptor(width, height, format)
                #expect(a.renderPath == b.renderPath && a.estimate == b.estimate)
                let whole = ExportItemDescriptor.wholeFrameNeed(a.wholeFrameEstimate, model: nil, precision: a.renderPrecision, pixels: width * height)
                #expect(ExportItemDescriptor.tiledNeed(a.tiledEstimate) < whole, "tiling must save memory at \(pixels)")
                // The planner's own rule, applied to the descriptor's figures.
                #expect(a.renderPath == ExportRenderPlanner.path(width: width, height: height, wholeFrameNeed: whole,
                                                                 tiledNeed: ExportItemDescriptor.tiledNeed(a.tiledEstimate)))
            }
        }
    }

    @Test("16,384 px Metal limit: a source wider or taller than one surface always tiles, even when its whole-frame need would fit")
    func metalSideLimit() {
        #expect(ExportLimits.maximumDimension == 16_384)
        for (width, height) in [(16_385, 100), (100, 16_385), (17_000, 96), (20_000, 2_000), (60_000, 400)] {
            #expect(Self.descriptor(width, height, .jpeg).renderPath == .tiled, "\(width)x\(height)")
            #expect(ExportRenderPlanner.path(width: width, height: height, wholeFrameNeed: 0, tiledNeed: 0) == .tiled)
        }
        #expect(ExportRenderPlanner.path(width: 16_384, height: 16_384, wholeFrameNeed: 0, tiledNeed: 0) == .wholeFrame)
    }

    @Test("Refused only when nothing fits: a side over 65,535 px, no pixels, or a tiled need at the budget; the reason says which")
    func refusals() {
        #expect(Self.descriptor(65_536, 10, .jpeg).renderPath == .refused)
        #expect(Self.descriptor(0, 10, .jpeg).renderPath == .refused)
        #expect(ExportRenderPlanner.path(width: 50_000, height: 50_000, wholeFrameNeed: .max, tiledNeed: ExportLimits.exportMemoryBudgetBytes) == .refused)
        let huge = Self.descriptor(60_000, 60_000, .tiff)
        #expect(huge.renderPath == .refused, "3.6 GP does not fit 5 GiB even in tiles")
        #expect(!ExportRenderPlanner.isExportable(width: 60_000, height: 60_000))
        let reason = ExportRenderPlanner.refusalReason(width: 60_000, height: 60_000, tiledNeed: ExportItemDescriptor.tiledNeed(huge.tiledEstimate))
        #expect(reason.contains("even in tiles"), "\(reason)")
        #expect(ExportRenderPlanner.refusalReason(width: 70_000, height: 10, tiledNeed: 0).contains("65535"))
    }

    @Test("Tile plan: bands of 512 rows cover the image exactly once; full width up to 16,384 px; wider sources split into columns that fit a texture with their halo")
    func tilePlan() {
        for (width, height) in [(6960, 4640), (16_384, 700), (16_385, 700), (17_000, 96), (40_001, 1_030), (9, 5), (1, 1), (8_192, 513)] {
            let plan = ExportTilePlan(width: width, height: height)
            var covered = [Int](repeating: 0, count: 0)
            var area = 0
            for band in plan.bands {
                #expect(!band.isEmpty)
                let rows = band[0].height
                #expect(rows <= 512 && band.allSatisfy { $0.height == rows && $0.y == band[0].y })
                var x = 0
                for tile in band {
                    #expect(tile.x == x, "tiles of a band are contiguous")
                    x = tile.maxX
                    area += tile.width * tile.height
                    // The window of a tile (its halo on both sides, clipped to the image) fits one texture.
                    #expect(min(width, tile.width + 2 * ExportTiledPath.estimateHalo) <= ExportLimits.maximumDimension)
                }
                #expect(x == width, "a band spans the width")
                covered.append(rows)
            }
            #expect(area == width * height, "\(width)x\(height): every pixel exactly once")
            #expect(covered.reduce(0, +) == height)
            if width <= ExportLimits.maximumDimension {
                #expect(plan.columnWidths == [width], "full-width bands (the whole-frame rectangles)")
            } else {
                #expect(plan.columnWidths.count >= 2)
                #expect(plan.columnWidths.dropLast().allSatisfy { $0 % 4 == 0 && $0 <= ExportTiledPath.maximumTileColumns })
            }
        }
        // An explicit column bound splits any band wider than it (tests; a memory-bounded plan).
        let split = ExportTilePlan(width: 1000, height: 300, bandRows: 128, maximumColumns: 256, halo: 8)
        #expect(split.columnWidths == [252, 252, 252, 244] || split.columnWidths.allSatisfy { $0 <= 256 })
        #expect(split.columnWidths.reduce(0, +) == 1000 && split.bands.count == 3 && split.tileCount == 3 * split.columnWidths.count)
    }

    @Test("Tiled estimate: the provider share (full float, ADR-111), the overhead, one window, the bands and the packed raster; a 16-bit raster needs more; scratch is one band")
    func tiledEstimate() {
        let width = 11_648, height = 8_736, pixels = width * height
        let eight = ExportItemDescriptor.tiledEstimate(width: width, height: height, bitDepth: 8, encoderResidentBytes: 0, outputEstimateBytes: 0)
        let sixteen = ExportItemDescriptor.tiledEstimate(width: width, height: height, bitDepth: 16, encoderResidentBytes: 0, outputEstimateBytes: 0)
        let window = ExportTiledPath.windowBytes(columns: width, rows: 512, halo: ExportTiledPath.estimateHalo)
        let band = width * 512 * 16
        #expect(eight.residentBytes == pixels * ExportTiledPath.decodeBytesPerPixel(.fullFloat) + window + 4 * band + pixels * 3
            + ExportTiledPath.graphOverheadBytes)
        #expect(sixteen.residentBytes == pixels * ExportTiledPath.decodeBytesPerPixel(.fullFloat) + window + 4 * band + pixels * 6
            + ExportTiledPath.graphOverheadBytes)
        #expect(eight.scratchBytes == band && eight.retainedBytes == 0 && eight.gpu)
        #expect(sixteen.residentBytes > eight.residentBytes)
    }
}
