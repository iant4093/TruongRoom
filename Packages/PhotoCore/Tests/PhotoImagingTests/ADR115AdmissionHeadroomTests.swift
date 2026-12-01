import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// ADR-115 area review D-2 on the engine (re-run spec 2 of `Evidence/REVIEW-B1-ADR115/area-D.md`):
/// with a scripted app footprint of 1.2 GiB, an unmeasured ~90 MP 8-bit item used to be planned
/// whole-frame (need ≈ 11.3 GiB < 12 GiB) and then waited at SP0 for ever (`footprint + need >
/// budget`). It is now planned tiled from its descriptor and admitted, by the engine's interim
/// admission and by the heavy lane's own fit test; a whole-frame plan of the same size is never made.
@Suite("ADR-115 D-2: a near-budget item is planned so that it can be admitted", .serialized)
struct ADR115AdmissionHeadroomTests {
    static let gib = 1 << 30

    @Test("Scripted 1.2 GiB footprint, unmeasured 90 MP JPEG: planned tiled and admitted (the lane's fit agrees); its whole-frame need would not fit",
          .enabled(if: photoImagingMetallib != nil))
    func nearBudgetItemIsAdmitted() throws {
        let footprint = ScriptedFootprint(Int(1.2 * Double(Self.gib)))
        let engine = try DevelopRenderEngine(configuration: DevelopRenderEngine.Configuration(kernelLibraryURL: photoImagingMetallib),
                                             digester: TestDigester(), diskCache: nil, footprint: footprint)
        defer { engine.shutdown() }
        let item = ExportItemDescriptor(jobID: JobID(), itemID: 1, attempt: 0, width: 11_000, height: 8_200, format: .jpeg, encoderIdentity: "t",
                                        encoderResidentBytes: 0, outputEstimateBytes: 0, cameraModel: "Unmeasured body")
        let whole = ExportItemDescriptor.wholeFrameNeed(item.wholeFrameEstimate, model: item.cameraModel, precision: item.renderPrecision,
                                                        pixels: 11_000 * 8_200)
        #expect(footprint.physicalFootprint() + whole > ExportLimits.exportMemoryBudgetBytes,
                "precondition: the whole-frame need cannot be admitted beside a 1.2 GiB app")
        #expect(item.renderPath == .tiled)
        let plan = engine.exportPlan(item)
        #expect(plan.path == .tiled && plan.need < whole, "\(plan)")
        #expect(engine.admitExport(item) == .admitted)
        engine.endExportAdmission()
        // The heavy lane's own fit (S07, with the interactive reserve) admits the planned need too.
        let fit = AdmissionBudget.standard.nonInteractiveFit(footprint: footprint.physicalFootprint(), peakBytes: plan.need, jobClass: .userExport)
        #expect(fit.fits, "\(fit)")
        // At the declared allowance (2 GiB) it still fits; only a larger app footprint makes it wait (the run-time rule).
        footprint.set(ExportLimits.exportPlanningAppAllowanceBytes)
        #expect(engine.admitExport(item) == .admitted)
        engine.endExportAdmission()
    }
}
