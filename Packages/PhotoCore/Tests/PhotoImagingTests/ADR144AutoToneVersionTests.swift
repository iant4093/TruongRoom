import Foundation
import PhotoContracts
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 packet P1b (ruling Q5, D-W2): single-photo Auto Tone (`DevelopRenderEngine.autoTone(_:values:)`, then the
/// `.applyAutoTone` edit) keeps the version of a photo's existing `basicTone`: with ``ProcessBump2`` on, Auto on a
/// version-1 operation stays version 1; on a photo without one it creates version 2. The numbers are the solver's in
/// both cases (Auto Tone targets use v1 Whites/Blacks maths).
@Suite("ADR-144 Auto Tone versions: an existing basicTone keeps its version, a new one is current", .serialized)
struct ADR144AutoToneVersionTests {
    static let report = AutoToneReport(analysisWidth: 1, analysisHeight: 1, includedPixels: 1, clippedPixels: 0, trimmedMeanEV: 0, whitePointEV: 0,
                                       blackPointEV: 0, whitesCapped: false, blacksCapped: false, highlightClipBaseline: 0, highlightClipAfter: 0,
                                       shadowClipBaseline: 0, shadowClipAfter: 0)

    @Test("The edit: .applyAutoTone keeps a version-1 basicTone at version 1 (switch on); a photo without one takes the result's version")
    func editKeepsVersion() throws {
        try ProcessBump2.$testOverride.withValue(true) {
            let asset = AssetID()
            let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero).upgradedToCurrentGraph()
            let solved = try BasicToneValues(highlights: -16, shadows: 10, whites: 37, blacks: -12)
            #expect(solved.version == 2)
            let v1 = base.with(basicTone: try BasicToneValues(contrast: 20, whites: 5, version: 1))
            let onV1 = EditPatch.applyAutoTone(.clamping(hundredths: 45), solved).applied(to: v1)
            #expect(onV1.basicTone == (try BasicToneValues(highlights: -16, shadows: 10, whites: 37, blacks: -12, version: 1)), "v1 stays v1")
            #expect(onV1.exposure == .clamping(hundredths: 45))
            let fresh = EditPatch.applyAutoTone(.clamping(hundredths: 45), solved).applied(to: base)
            #expect(fresh.basicTone == solved && fresh.basicTone.version == 2, "a new operation is version 2")
            let v2 = base.with(basicTone: try BasicToneValues(whites: 5, version: 2))
            #expect(EditPatch.applyAutoTone(.zero, solved).applied(to: v2).basicTone == solved)
            // An all-zero result removes the operation (identity), whatever version the photo had.
            #expect(EditPatch.applyAutoTone(.zero, .identity).applied(to: v1).basicTone.isIdentity)
        }
        // Switch off: everything is version 1, as before ADR-144.
        try ProcessBump2.$testOverride.withValue(false) {
            let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: AssetID()), exposure: .zero).upgradedToCurrentGraph()
            let solved = try BasicToneValues(whites: 37, blacks: -12)
            #expect(EditPatch.applyAutoTone(.zero, solved).applied(to: base).basicTone.version == 1)
        }
    }

    @Test("The engine: Auto on a version-1 basicTone returns version 1; on a photo without one, the current version (switch on)",
          .enabled(if: photoImagingMetallib != nil))
    func engineKeepsVersion() async throws {
        let engine = try S09AnalysisAutoHistogramTests.engine()
        defer { engine.shutdown() }
        let source = S09AnalysisAutoHistogramTests.source(144)
        _ = try engine.materializeTestPattern(for: source, width: 640, height: 426)
        try await ProcessBump2.$testOverride.withValue(true) {
            let existing = try BasicToneValues(contrast: 20, whites: 5, version: 1)
            let onV1 = try await engine.autoTone(source, values: DevelopValues(basicTone: existing))
            let fresh = try await engine.autoTone(source, values: DevelopValues())
            #expect(!fresh.tone.isIdentity, "the test pattern gives Auto something to do: \(fresh.tone)")
            #expect(onV1.tone.version == 1 && fresh.tone.version == 2, "\(onV1.tone) / \(fresh.tone)")
            #expect(ToneField.allCases.allSatisfy { onV1.tone[$0] == fresh.tone[$0] } && onV1.exposure == fresh.exposure && onV1.report == fresh.report,
                    "the solver's numbers do not depend on the photo's version")
            // Applied as the single-photo edit (what Develop commits).
            let asset = AssetID()
            let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: asset), exposure: .zero).upgradedToCurrentGraph()
            #expect(EditPatch.applyAutoTone(onV1.exposure, onV1.tone).applied(to: base.with(basicTone: existing)).basicTone.version == 1)
            #expect(EditPatch.applyAutoTone(fresh.exposure, fresh.tone).applied(to: base).basicTone.version == 2)
        }
        let off = try await ProcessBump2.$testOverride.withValue(false) { try await engine.autoTone(source, values: DevelopValues()) }
        #expect(off.tone.version == 1)
    }

    @Test("AutoToneResult.keepingVersion keeps an existing operation's version and the report and exposure")
    func resultKeepsVersion() throws {
        try ProcessBump2.$testOverride.withValue(true) {
            let result = AutoToneResult(exposure: .clamping(hundredths: 12), tone: try BasicToneValues(whites: 30), report: Self.report)
            let kept = result.keepingVersion(of: try BasicToneValues(blacks: -3, version: 1))
            #expect(kept.tone == (try BasicToneValues(whites: 30, version: 1)) && kept.exposure == result.exposure && kept.report == result.report)
        }
    }
}
