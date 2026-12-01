import Foundation
@_spi(Testing) import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// ADR-140 packets P1 and P5 (A-U4): the field map's vignette rows (FT-141…146) and tone curve rows (FT-071…082) carry the
/// operations' algorithm version, and the map version follows ``ToneProcessV3``: `crs-map/13` and version 2 as shipped since
/// P5 (the capability hash changed once, with the switch), main's `crs-map/12` and version 1 with the switch off (the
/// reversal state). The rows are a cached table built at the shipped state; the switch-off half checks the computed parts.
@Suite("ADR-140 field map: vignette and curve rows, map version, capability hash")
struct ADR140FieldMapTests {
    static let vignetteRows = (141...146).map { "FT-\($0)" }
    static let curveRows = (71...82).map { String(format: "FT-%03d", $0) }
    /// The map version of main without ADR-140 (crs-map/12 since ADR-130).
    static let mainMapVersion = "crs-map/12"

    @Test("Shipped (P5): crs-map/13, the rows at version 2 with their version-2 cards, the capability set names version 2")
    func shipped() throws {
        #expect(ToneProcessV3.isEnabled && XMPFieldMap.version == (ProcessBump2.shipped ? "crs-map/14" : "crs-map/13"), "ADR-144: /14 with ProcessBump2")
        for row in Self.vignetteRows {
            let entry = try #require(XMPFieldMap.entry(rowID: row))
            #expect(entry.operation == "postCropVignette" && entry.version == 2 && entry.card == "OP-VIGNETTE-PC-2", "\(row)")
        }
        for row in Self.curveRows {
            let entry = try #require(XMPFieldMap.entry(rowID: row))
            #expect(entry.operation == "toneCurve" && entry.version == 2, "\(row)")
            #expect(entry.card == (["FT-071", "FT-072", "FT-073", "FT-074", "FT-075"].contains(row) ? "OP-CURVE-2" : "OP-CURVE-PARAM-1"), "\(row)")
        }
        #expect(DevelopCapabilitySet.current.renders("postCropVignette", version: 2) && DevelopCapabilitySet.current.renders("toneCurve", version: 2))
        #expect(DevelopCapabilitySet.current.canonicalText.contains("op postCropVignette 2") && DevelopCapabilitySet.current.canonicalText.contains("op toneCurve 2"))
    }

    @Test("Switch off (the reversal state): main's map version and the version-1 cards")
    func switchedOff() {
        ToneProcessV3.$testOverride.withValue(false) {
            // ADR-144: with ProcessBump2 on the map is /14 whatever ToneProcessV3 says; ADR-140's reversal state is checked with it off.
            #expect(ProcessBump2.$testOverride.withValue(false) { XMPFieldMap.version } == Self.mainMapVersion)
            #expect(XMPFieldMap.vignetteCard == "OP-VIGNETTE-PC-1" && XMPFieldMap.pointCurveCard == "OP-CURVE-1")
            #expect(VignetteValues.algorithmVersion == 1 && ToneCurveValues.algorithmVersion == 1)
        }
        #expect(XMPFieldMap.version == (ProcessBump2.shipped ? "crs-map/14" : "crs-map/13") && XMPFieldMap.vignetteCard == "OP-VIGNETTE-PC-2",
                "task-local: back to shipped")
    }
}
