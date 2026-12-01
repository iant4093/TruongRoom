import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// Batch B1-E integration: S19d-1 rendered sources with the export estimates of S06/S07 (ADR-079).
@Suite("Batch B1-E application: export items of rendered files are their own estimate variant")
struct B1EApplicationTests {
    static func item(_ settings: ExportSettings = .jpegDefault, model: String? = "Canon EOS R7", rendered: Bool) -> ExportItemDescriptor {
        ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: 6960, height: 4640, settings: settings, encoderIdentity: "t",
                             encoderResidentBytes: 0, outputEstimateBytes: 1, cameraModel: model, renderedSource: rendered)
    }

    @Test("A JPEG names the camera of that body's RAW files: its export item is observed apart from them (S07 EstimateBook variant), plain and staged")
    func renderedItemsAreTheirOwnVariant() {
        let raw = HeavyJobDescriptor.export(Self.item(rendered: false))
        let jpeg = HeavyJobDescriptor.export(Self.item(rendered: true))
        #expect(raw.estimateVariant == "Canon EOS R7|fullFloat", "a RAW item's variant (ADR-111: every export renders at full float)")
        #expect(jpeg.estimateVariant == "Canon EOS R7|fullFloat|rendered")
        #expect(raw.kind == jpeg.kind && raw.sizeClass == jpeg.sizeClass && raw.jobClass == .userExport && jpeg.jobClass == .userExport)
        let resize = ExportResizeSettings(mode: .longEdge, a: Decimal(2048), b: nil, unit: .px, dontEnlarge: true, ppi: 240)
        let staged = HeavyJobDescriptor.export(Self.item(ExportSettings(format: .jpeg).with(resize: resize), rendered: true))
        #expect(staged.estimateVariant == "Canon EOS R7|fullFloat|rendered|stage")
        #expect(HeavyJobDescriptor.exportVariant(model: nil, precision: .fullFloat, rendered: true) == "unknown|fullFloat|rendered",
                "a rendered file without a camera model is not the population of RAW files without one")
        // The default is a RAW source: descriptors built before this batch keep their variant.
        let unstated = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 1, width: 6960, height: 4640, settings: .jpegDefault,
                                            encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 1, cameraModel: "Canon EOS R7")
        #expect(!unstated.renderedSource && HeavyJobDescriptor.export(unstated).estimateVariant == raw.estimateVariant)
        // The seed (S06's estimate) does not depend on the source kind: no new number is introduced.
        #expect(Self.item(rendered: true).estimate == Self.item(rendered: false).estimate)
    }

    @Test("S20c with S21d: in the fan-out (every export from the Export workspace) a virtual copy is named <stem>-<copy name> by {variantSuffix}; its master keeps the plain stem; no collision suffix is needed")
    func virtualCopyNamesInTheFanOut() {
        let master = S21dFanOutTests.target(42)
        let copy = ExportPlanTarget(
            variantID: VariantID(), sourceRootID: master.sourceRootID, relativePath: master.relativePath, captureTime: nil, camera: master.camera,
            orientedWidth: master.orientedWidth, orientedHeight: master.orientedHeight, status: .ready, removed: false, variantLabel: "Copy 1"
        )
        let renamed = ExportPlanTarget(
            variantID: VariantID(), sourceRootID: master.sourceRootID, relativePath: master.relativePath, captureTime: nil, camera: master.camera,
            orientedWidth: master.orientedWidth, orientedHeight: master.orientedHeight, status: .ready, removed: false, variantLabel: "B&W"
        )
        #expect(master.variantLabel == nil, "a target built before this batch is a master")
        let outputs = FanOutPlanner.plan(targets: [master, copy, renamed], configs: [S21dFanOutTests.config("JPEG")], grants: S21dFanOutTests.grants)
        #expect(outputs.map(\.status) == [.ready, .ready, .ready])
        #expect(outputs.map(\.stem) == ["IMG_42", "IMG_42-Copy 1", "IMG_42-B&W"], "\(outputs.map(\.stem))")
        #expect(Set(outputs.compactMap(\.stem)).count == 3, "three different names: nothing is left to the -2 collision suffix")
        // The same rule as the one-configuration path's stem (OutputNaming.variantStem).
        #expect(outputs[1].stem == OutputNaming.variantStem(originalStem: "IMG_42", variantLabel: "Copy 1"))
    }
}
