import Foundation
import Testing
@testable import PhotoDomain

/// ADR-115 area review D-2 (2026-11-02): an item planned whole-frame close to the 12 GiB item budget
/// waited in "Waiting for memory" until the user cancelled, because admission compares the **app's**
/// footprint plus the item's need with the budget, while the planner compared the need alone. The
/// planner now plans against the budget less a declared app allowance and the lane's interactive
/// reserve (``ExportRenderPlanner/planningLimit(budget:)``): such an item tiles where its tiled need
/// fits, or is refused with the reason; the path still comes from the descriptor alone.
@Suite("ADR-115 D-2: the export planner leaves room for the app's own footprint")
struct ADR115PlanningHeadroomTests {
    static func descriptor(_ width: Int, _ height: Int, _ format: ExportFormat, model: String? = nil) -> ExportItemDescriptor {
        ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: width, height: height, format: format, encoderIdentity: "t",
                             encoderResidentBytes: 0, outputEstimateBytes: 0, cameraModel: model)
    }

    @Test("The planning limit is the item budget less the declared app allowance (2 GiB) and the interactive reserve (64 MiB)")
    func limit() {
        #expect(ExportLimits.exportPlanningAppAllowanceBytes == 2 << 30)
        #expect(ExportLimits.exportInteractiveReserveBytes == 64 << 20)
        #expect(ExportRenderPlanner.planningLimit() == (12 << 30) - (2 << 30) - (64 << 20))
        #expect(ExportRenderPlanner.planningLimit(budget: 1 << 30) == 0, "never negative")
    }

    @Test("The reviewer's case: an unmeasured ~90 MP 8-bit item (need ≈ 11.3 GiB, under 12 GiB) is planned tiled, not whole-frame")
    func nearBudgetItemTiles() {
        // 11,000 × 8,200 = 90.2 MP; unmeasured model: 134 B/px first-item need (118 + 16, ADR-111 full float).
        let item = Self.descriptor(11_000, 8_200, .jpeg, model: "Unmeasured body")
        let whole = ExportItemDescriptor.wholeFrameNeed(item.wholeFrameEstimate, model: item.cameraModel, precision: item.renderPrecision,
                                                        pixels: 11_000 * 8_200)
        #expect(whole < ExportLimits.exportMemoryBudgetBytes, "precondition: the old rule planned it whole-frame")
        #expect(whole > ExportRenderPlanner.planningLimit(), "precondition: no room left for the app at admission")
        #expect(item.renderPath == .tiled)
        #expect(item.estimate == item.tiledEstimate)
        // Its tiled need leaves room for an app footprint at the allowance at admission.
        let tiled = ExportItemDescriptor.tiledNeed(item.tiledEstimate)
        #expect(tiled + ExportLimits.exportPlanningAppAllowanceBytes + ExportLimits.exportInteractiveReserveBytes
            <= ExportLimits.exportMemoryBudgetBytes)
    }

    @Test("Every plan is admissible with the app at its allowance: whole-frame and tiled needs of planned items both fit beside it")
    func everyPlanIsAdmissible() {
        let allowance = ExportLimits.exportPlanningAppAllowanceBytes + ExportLimits.exportInteractiveReserveBytes
        for pixels in stride(from: 20_000_000, through: 220_000_000, by: 3_000_000) {
            for aspect in [1.0, 1.5, 3.0] {
                let width = Int((Double(pixels) * aspect).squareRoot()), height = max(1, pixels / max(1, width))
                for format in ExportFormat.allCases {
                    for model in [nil, "Canon EOS R7"] {
                        let item = Self.descriptor(width, height, format, model: model)
                        let whole = ExportItemDescriptor.wholeFrameNeed(item.wholeFrameEstimate, model: model, precision: item.renderPrecision,
                                                                        pixels: width * height)
                        let tiled = ExportItemDescriptor.tiledNeed(item.tiledEstimate)
                        switch item.renderPath {
                        case .wholeFrame:
                            #expect(whole + allowance <= ExportLimits.exportMemoryBudgetBytes, "\(width)x\(height) \(format) \(model ?? "-")")
                        case .tiled:
                            #expect(tiled + allowance <= ExportLimits.exportMemoryBudgetBytes, "\(width)x\(height) \(format) \(model ?? "-")")
                        case .refused:
                            #expect(tiled + allowance > ExportLimits.exportMemoryBudgetBytes, "refused only when no tiling fits: \(width)x\(height)")
                        }
                    }
                }
            }
        }
    }

    @Test("Unchanged: the 45 MP D850 and 60 MP A7R IV real-use sources and every ≤ 36 MP source stay whole-frame; 102 MP still tiles")
    func referenceSourcesUnchanged() {
        for format in ExportFormat.allCases {
            #expect(Self.descriptor(8256, 5504, format, model: "NIKON D850").renderPath == .wholeFrame)
            #expect(Self.descriptor(9504, 6336, format, model: "ILCE-7RM4").renderPath == .wholeFrame)
            #expect(Self.descriptor(7_200, 5_000, format).renderPath == .wholeFrame)
            #expect(Self.descriptor(11_648, 8_736, format).renderPath == .tiled)
        }
    }

    @Test("A tiled need beyond the planning limit is refused, and the reason names the limit it exceeds")
    func refusalNamesTheLimit() {
        let limit = ExportRenderPlanner.planningLimit()
        #expect(ExportRenderPlanner.path(width: 20_000, height: 20_000, wholeFrameNeed: .max, tiledNeed: limit + 1) == .refused)
        #expect(ExportRenderPlanner.path(width: 20_000, height: 20_000, wholeFrameNeed: .max, tiledNeed: limit) == .tiled)
        let reason = ExportRenderPlanner.refusalReason(width: 20_000, height: 20_000, tiledNeed: limit + 1, budget: limit)
        #expect(reason.contains("even in tiles") && reason.contains("\(limit / (1 << 20)) MiB"), "\(reason)")
    }
}
