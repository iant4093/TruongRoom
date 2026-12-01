import Foundation

/// ADR-102 (user, 2026-10-24): exports of any size. The tiled full-resolution path and the rule
/// that chooses it.
///
/// **Why a source tiles.** The whole-frame path renders the provider (Apple's RAW decoder) once
/// into a float32 surface of the whole source. Its decode transient grows with the source:
/// measured on this Mac (lab `adr102-tiled-export-2026-10-24`, one render per process) 76–119 B
/// per pixel with the surface at 45–61 MP, e.g. a 45 MP R5 at full float 4.96 GiB above the
/// process baseline. A 100 MP source would need about 8–12 GiB in one render: more than ADR-079's
/// 5 GiB, and at the edge of ADR-106's 12 GiB item budget (the planner's first-item need puts a
/// 102 MP 16-bit source over it); a source wider or taller than 16,384 px has no whole-frame Metal
/// surface at all. Such sources render **window by window**:
///
/// - **one provider image, decoded at full resolution:** the item configures the provider once
///   (one `CIRAWFilter` image at scale 1, through one provider context for the whole item, so the
///   RAW file's data is read and unpacked once and cached by Core Image across windows), and each
///   window of it (an output band plus the graph's halo) is rendered into a float32 window
///   texture. No float surface of the whole source exists;
/// - **the same graph:** every window is placed at its position in a source image of the
///   **whole** frame's extent (the window, clamped beyond its edges), so every operator sees the
///   whole frame's extent, mirrors at the real image border and reads the frame statistics the
///   whole-frame path reads. Each output band (or tile) is then rendered from exactly the graph the
///   whole-frame path renders, with the same band rectangle; Core Image's own regions of interest
///   (checked against the declared halo of every spatial operator, ``ExportTiledPath/declaredHalo``
///   in PhotoImaging) say how far beyond the band each window reaches;
/// - **bounded output:** each band is quantized straight into the packed output raster (3 or 6 B
///   per pixel), exactly as in the whole-frame path, and the band and window textures are reused.
///
/// **What is and is not identical (ADR-102.3, measured).** Given the same provider pixels, the
/// tiled graph is bit-identical to the whole-frame graph (qualified on ≤ 36 MP files for every
/// operator of the build: `ADR102IdentityTests`). The provider itself is not: Apple's decoder
/// output depends on the region a render asks for (C6-3; S04 bands, M4; this lab: on a high-ISO R7
/// file 0.6 % of the samples of 512-row windows differ, by up to 0.066 linear; on low-ISO files a
/// few dozen samples by ≤ 0.0006), and no overlap removes it (it is not a border effect). So a
/// source that fits the whole-frame path **always** takes it (``ExportRenderPlanner``); only a
/// source that cannot take it tiles, and that difference is declared for it.
public enum ExportTiledPath {
    /// Rows of one output band (the whole-frame path's band height, so the band rectangles a
    /// tiled render asks Core Image for are the whole-frame path's own).
    public static let bandRows = ExportLimits.bandRows
    /// The widest window a band may read: one Metal texture (16,384 px) less the halo it carries
    /// on both sides. A source within it renders full-width bands (the whole-frame rectangles);
    /// a wider one splits each band into equal columns of at most ``maximumTileColumns``.
    public static let maximumTileColumns = 8_192
    /// The halo the **estimate** assumes on each side of a window (the declared halo of every
    /// operator of this build is far below it; a recipe whose declared halo is larger is planned
    /// with its own value).
    public static let estimateHalo = 256

    /// The share of a tiled item's memory that scales with the **whole** source (Core Image keeps the
    /// unpacked RAW data and the decoder's caches of the one provider image across windows), per
    /// native pixel, the packed raster apart, plus ``graphOverheadBytes`` for what does not scale
    /// with the source (the window and band textures, the graph's intermediates per band, the export
    /// context's pipelines, the S13 statistic and S14 analysis). Measured on this Mac, 2026-10-24
    /// (`ADR102LargeExportTests`, peak above the item's starting footprint, sharpening with Masking
    /// + Clarity + Texture, 16-bit unless noted): 45 MP D850 1.93–2.95 GiB, 45 MP R5 2.45–2.61 GiB
    /// (JPEG 2.08), 50 MP 5DS R 2.70 GiB, 60 MP A7R IV 2.61 GiB, a project-made 102 MP Bayer DNG
    /// 2.96 GiB (JPEG 3.55, first item of its process); the identity recipe 1.0 GiB (D850) and
    /// 1.85 GiB (R5). These seeds cover every measurement (R5: 0.75 + 0.48 + 32 B × 44.8 MP + 0.25
    /// = 2.82 GiB) and give a 102 MP source about 4.2 GiB (8-bit) and 4.85 GiB (16-bit), inside even
    /// ADR-079's 5 GiB (ADR-106's item budget is 12 GiB). The engine replaces them per camera model with what it observes
    /// (tiled items are their own population, +15 %).
    public static func decodeBytesPerPixel(_ precision: ExportRenderPrecision) -> Int {
        precision == .fullFloat ? 32 : 28
    }

    /// What a tiled item needs beyond its window, bands, raster and the per-pixel share (see
    /// ``decodeBytesPerPixel(_:)``): 768 MiB.
    public static let graphOverheadBytes = 768 << 20

    /// The window texture of one band: (columns + 2·halo) × (rows + 2·halo) float32 RGBA.
    public static func windowBytes(columns: Int, rows: Int, halo: Int) -> Int {
        (max(0, columns) + 2 * max(0, halo)) * (max(0, rows) + 2 * max(0, halo)) * 16
    }

    /// The largest window one render may cover (pixels): neighbouring tiles of a band share one
    /// window up to this size (one full-width band of a 16,384 px source with a 256 px halo is just
    /// within it), so a rotated crop's tiles never ask for one huge window.
    public static let maximumWindowPixels = ExportLimits.maximumDimension * (bandRows + 2 * estimateHalo)

    /// The local operators' bands a tile may hold besides its own (S13 statistic and halo, S14 halo):
    /// four, as the whole-frame seed of batch B1-D counts them.
    public static let localOperatorBands = 4
    /// S14 Clarity's analysis decodes the fit surface (at most a 2560 px long edge) before any window.
    public static let clarityFitPixels = 2560 * 1920

}

/// The tiles of a tiled export (ADR-102): output bands of ``ExportTiledPath/bandRows`` rows from
/// the top; each band is one tile when the source is narrow enough for one window, else equal
/// columns of at most ``ExportTiledPath/maximumTileColumns`` (every column but the last a multiple
/// of 4 pixels wide). Pure geometry, top-down pixel coordinates.
public struct ExportTilePlan: Sendable, Hashable {
    public let width: Int
    public let height: Int
    public let bandRows: Int
    /// The column widths of every band, left to right (one entry: full-width bands).
    public let columnWidths: [Int]

    /// `maximumColumns` (nil: the default rule) bounds a tile's width; `halo` is the window's
    /// reach beyond the tile. By default a band is one full-width tile whenever the image fits one
    /// Metal texture (16,384 px; the whole-frame path's own band rectangles, whose windows are
    /// clipped to the image), else equal columns of at most ``ExportTiledPath/maximumTileColumns``
    /// whose windows (with the halo on both sides) fit one texture. An explicit `maximumColumns` splits any band
    /// wider than it (tests; a memory-bounded plan).
    public init(width: Int, height: Int, bandRows: Int = ExportTiledPath.bandRows, maximumColumns: Int? = nil,
                halo: Int = ExportTiledPath.estimateHalo) {
        self.width = max(0, width)
        self.height = max(0, height)
        self.bandRows = max(1, bandRows)
        let halo = max(0, halo)
        let textureLimit = max(4, ExportLimits.maximumDimension - 2 * halo)
        let limit: Int
        if let maximumColumns {
            limit = max(4, min(maximumColumns, textureLimit))
        } else {
            // A full-width band's window is clipped to the image, so it fits one texture whenever the
            // image does; a column's window carries the halo on both sides.
            limit = self.width <= ExportLimits.maximumDimension ? self.width : min(ExportTiledPath.maximumTileColumns, textureLimit)
        }
        if self.width <= limit {
            columnWidths = self.width > 0 ? [self.width] : []
        } else {
            let count = (self.width + limit - 1) / limit
            // Equal columns, each a multiple of 4 pixels (the packed raster's byte offset of every
            // column then stays 4-byte aligned), the remainder in the last.
            var even = (self.width + count - 1) / count
            even = min(limit / 4 * 4, (even + 3) / 4 * 4)
            var widths: [Int] = []
            var used = 0
            while used < self.width {
                let columns = min(even, self.width - used)
                widths.append(columns)
                used += columns
            }
            columnWidths = widths
        }
    }

    /// The bands of the plan, each the list of its tiles, top to bottom and left to right.
    public var bands: [[PixelRect]] {
        guard width > 0, height > 0 else { return [] }
        var result: [[PixelRect]] = []
        var row = 0
        while row < height {
            let rows = min(bandRows, height - row)
            var x = 0
            var tiles: [PixelRect] = []
            for columns in columnWidths {
                tiles.append(PixelRect(x: x, y: row, width: columns, height: rows))
                x += columns
            }
            result.append(tiles)
            row += rows
        }
        return result
    }

    public var tileCount: Int { bands.reduce(0) { $0 + $1.count } }
    /// The widest tile.
    public var maximumTileWidth: Int { columnWidths.max() ?? 0 }
}

/// ADR-102: which path one export item takes, from **static** figures only (the source size, the
/// output depth, the camera model's measured table and the seeds), never from what this launch
/// observed or from the memory free right now, so one photo with one recipe and one set of
/// settings always renders the same way (and gives the same file).
///
/// 1. No pixels, or a side over ``ExportLimits/maximumOutputSide``: refused.
/// 2. Both sides within one Metal surface (16,384 px) and the whole-frame need within the
///    **planning limit** (``planningLimit(budget:)``): **whole-frame** (the reference; every source
///    of 36 MP or less of a measured or unmeasured body takes it at either precision).
/// 3. Otherwise the tiled need within the planning limit: **tiled**.
/// 4. Otherwise refused: no tiling fits (`refusalReason`).
///
/// The whole-frame need is what admission assumes for a camera model's first item in a launch
/// (``ExportItemDescriptor/firstItemNeed(model:precision:pixels:)``, at least the phase seed).
///
/// ADR-115 area review D-2: the planning limit is the item budget less what the app itself and
/// the heavy lane's interactive reserve occupy at admission (``ExportLimits/exportPlanningAppAllowanceBytes``
/// + ``ExportLimits/exportInteractiveReserveBytes``). Admission compares `footprint + need` with
/// the budget, so a plan whose need left no room for the app's own footprint could never be
/// admitted and waited forever; such an item is now planned tiled (or refused with the reason when
/// even its tiled need leaves no room), decided from the descriptor alone as before.
public enum ExportRenderPlanner {
    /// What one item's planned need may reach under `budget` (never below 0).
    public static func planningLimit(budget: Int = ExportLimits.exportMemoryBudgetBytes) -> Int {
        max(0, budget - ExportLimits.exportPlanningAppAllowanceBytes - ExportLimits.exportInteractiveReserveBytes)
    }

    public static func path(width: Int, height: Int, wholeFrameNeed: Int, tiledNeed: Int,
                            budget: Int = ExportLimits.exportMemoryBudgetBytes) -> ExportRenderPath {
        guard width > 0, height > 0, width <= ExportLimits.maximumOutputSide, height <= ExportLimits.maximumOutputSide else {
            return .refused
        }
        let limit = planningLimit(budget: budget)
        if width <= ExportLimits.maximumDimension, height <= ExportLimits.maximumDimension, wholeFrameNeed <= limit {
            return .wholeFrame
        }
        return tiledNeed <= limit ? .tiled : .refused
    }

    /// Why an item is refused (the item's error text and the row's reason).
    /// `stage`: the item has an output stage (resize, output sharpening or a watermark).
    public static func refusalReason(width: Int, height: Int, tiledNeed: Int, budget: Int = ExportLimits.exportMemoryBudgetBytes,
                                     stage: Bool = false) -> String {
        if width <= 0 || height <= 0 { return "the photo has no pixels" }
        if width > ExportLimits.maximumOutputSide || height > ExportLimits.maximumOutputSide {
            return "\(width)x\(height) is larger than \(ExportLimits.maximumOutputSide) pixels on a side, which no export format of this build can store"
        }
        if stage, tiledNeed < budget {
            return "\(width)x\(height) is wider or taller than \(ExportLimits.maximumDimension) pixels: export it without resize, output sharpening or a watermark"
        }
        return "\(width)x\(height) needs about \(tiledNeed / (1 << 20)) MiB even in tiles, more than the \(budget / (1 << 20)) MiB an export may use"
    }

    /// Whether a source of this size can be exported at all (the row check before a job exists):
    /// the most permissive output (8-bit) of an unmeasured body.
    public static func isExportable(width: Int, height: Int) -> Bool {
        ExportItemDescriptor.renderPath(width: width, height: height, bitDepth: 8, cameraModel: nil, encoderResidentBytes: 0,
                                        outputEstimateBytes: 0) != .refused
    }
}
