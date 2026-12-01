import Foundation
@_spi(Testing) @testable import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// ADR-144 packet P1 (A-U4; PLAN §4, §8.1): with ``ProcessBump2`` on the field map is `crs-map/14`, the Basic tone rows
/// FT-038…042 (one operation) import as `basicTone` version 2 (OP-TONE-BASIC-2), Vibrance/Saturation FT-047/048 as
/// `presence` version 2 (OP-PRESENCE-2) and the grain rows FT-148…150 as `grain` version 5 (OP-GRAIN-5); every other row
/// is unchanged. With it off (the shipped state until packet P5, and the reversal state) the map is ADR-140's. The map's
/// rows and the capability set are cached at the shipped state (`static let`); their switched-on forms are built with
/// `XMPFieldMap.makeEntries()` and `DevelopCapabilitySet.makeRenderedVersions()` inside the task-local override.
@Suite("ADR-144 field map: Basic tone, presence and grain rows, map version, capability hash")
struct ADR144VersionFieldMapTests {
    static let toneRows = (38...42).map { String(format: "FT-%03d", $0) }
    static let presenceRows = ["FT-047", "FT-048"]
    static let grainRows = ["FT-148", "FT-149", "FT-150"]
    static var bumpRows: Set<String> { Set(toneRows + presenceRows + grainRows) }

    @Test("Shipped state: the cached rows are the builder's rows; the map version and the rows follow the shipped switch")
    func shipped() throws {
        #expect(XMPFieldMap.entries == XMPFieldMap.makeEntries(), "the cached table is the shipped state")
        #expect(XMPFieldMap.version == (ProcessBump2.shipped ? "crs-map/14" : "crs-map/13"))
        let tone = ProcessBump2.shipped ? 2 : 1, grain = ProcessBump2.shipped ? 5 : 4
        for row in Self.toneRows {
            let entry = try #require(XMPFieldMap.entry(rowID: row))
            #expect(entry.operation == "basicTone" && entry.version == tone && entry.card == "OP-TONE-BASIC-\(tone)", "\(row)")
        }
        for row in Self.presenceRows {
            let entry = try #require(XMPFieldMap.entry(rowID: row))
            #expect(entry.operation == "presence" && entry.version == tone && entry.card == "OP-PRESENCE-\(tone)", "\(row)")
        }
        for row in Self.grainRows {
            let entry = try #require(XMPFieldMap.entry(rowID: row))
            #expect(entry.operation == "grain" && entry.version == grain && entry.card == "OP-GRAIN-\(grain)", "\(row)")
        }
    }

    @Test("Switch on: crs-map/14; FT-038…042 → basicTone 2, FT-047/048 → presence 2, FT-148…150 → grain 5; every other row unchanged")
    func switchedOnRows() throws {
        let off = ProcessBump2.$testOverride.withValue(false) { XMPFieldMap.makeEntries() }
        let on = ProcessBump2.$testOverride.withValue(true) { XMPFieldMap.makeEntries() }
        #expect(ProcessBump2.$testOverride.withValue(true) { XMPFieldMap.version } == "crs-map/14")
        #expect(ProcessBump2.$testOverride.withValue(false) { XMPFieldMap.version } == "crs-map/13")
        #expect(on.map(\.rowID) == off.map(\.rowID))
        let changed = Set(zip(off, on).filter { $0 != $1 }.map(\.0.rowID))
        #expect(changed == Self.bumpRows, "\(changed.sorted())")
        let byRow = Dictionary(uniqueKeysWithValues: on.map { ($0.rowID, $0) })
        let parameters = ["FT-038": "contrast", "FT-039": "highlights", "FT-040": "shadows", "FT-041": "whites", "FT-042": "blacks",
                          "FT-047": "vibrance", "FT-048": "saturation", "FT-148": "amount", "FT-149": "size", "FT-150": "roughness"]
        for row in Self.toneRows {
            let entry = try #require(byRow[row])
            #expect(entry.operation == "basicTone" && entry.version == 2 && entry.card == "OP-TONE-BASIC-2" && entry.parameter == parameters[row], "\(row)")
        }
        for row in Self.presenceRows {
            let entry = try #require(byRow[row])
            #expect(entry.operation == "presence" && entry.version == 2 && entry.card == "OP-PRESENCE-2" && entry.parameter == parameters[row], "\(row)")
        }
        for row in Self.grainRows {
            let entry = try #require(byRow[row])
            #expect(entry.operation == "grain" && entry.version == 5 && entry.card == "OP-GRAIN-5" && entry.parameter == parameters[row], "\(row)")
        }
        // Switched off: ADR-140's rows (version 1 / 4 and their cards).
        let offByRow = Dictionary(uniqueKeysWithValues: off.map { ($0.rowID, $0) })
        #expect(Self.toneRows.allSatisfy { offByRow[$0]?.version == 1 && offByRow[$0]?.card == "OP-TONE-BASIC-1" })
        #expect(Self.presenceRows.allSatisfy { offByRow[$0]?.version == 1 && offByRow[$0]?.card == "OP-PRESENCE-1" })
        #expect(Self.grainRows.allSatisfy { offByRow[$0]?.version == 4 && offByRow[$0]?.card == "OP-GRAIN-4" })
        // Both switches off (the state before ADR-140): crs-map/12, ADR-144's rows at the old versions.
        ProcessBump2.$testOverride.withValue(false) {
            ToneProcessV3.$testOverride.withValue(false) { #expect(XMPFieldMap.version == "crs-map/12") }
        }
        #expect(XMPFieldMap.version == (ProcessBump2.shipped ? "crs-map/14" : "crs-map/13"), "task-local: back to shipped")
    }

    @Test("Every switched-on row's operation and version is in the switched-on capability set and has a converter")
    func switchedOnCapabilities() throws {
        let (entries, versions) = ProcessBump2.$testOverride.withValue(true) {
            (XMPFieldMap.makeEntries(), DevelopCapabilitySet.makeRenderedVersions())
        }
        let set = DevelopCapabilitySet.makeCurrent(versions)
        for entry in entries where Self.bumpRows.contains(entry.rowID) {
            #expect(set.renders(entry.operation, version: entry.version), "\(entry.rowID)")
            #expect(PresetApplyPlan.hasConverter(rowID: entry.rowID), "\(entry.rowID)")
        }
    }

    @Test("The capability hash changes exactly once, with the switch (rows, versions and the map version together)")
    func capabilityHashOnce() {
        func hash(_ enabled: Bool) -> SHA256Digest {
            ProcessBump2.$testOverride.withValue(enabled) {
                PresetCompatibility.capabilityHash(DevelopCapabilitySet.makeCurrent(DevelopCapabilitySet.makeRenderedVersions()))
            }
        }
        let off = hash(false), on = hash(true)
        #expect(off != on)
        #expect(off == hash(false) && on == hash(true), "stable within each state")
        #expect(PresetCompatibility.capabilityHash(.current) == (ProcessBump2.shipped ? on : off), "the shipped hash is one of the two")
        // The change is the three operations' versions and the map version; nothing else.
        let offText = ProcessBump2.$testOverride.withValue(false) { DevelopCapabilitySet.makeCurrent(DevelopCapabilitySet.makeRenderedVersions()).canonicalText }
        let onText = ProcessBump2.$testOverride.withValue(true) { DevelopCapabilitySet.makeCurrent(DevelopCapabilitySet.makeRenderedVersions()).canonicalText }
        let offLines = Set(offText.split(separator: "\n")), onLines = Set(onText.split(separator: "\n"))
        #expect(offLines.subtracting(onLines) == ["op basicTone 1", "op grain 4", "op presence 1"])
        #expect(onLines.subtracting(offLines) == ["op basicTone 2", "op grain 5", "op presence 2"])
    }

    @Test("PresetCompatibility (structure only, local fixtures): the Basic tone, presence and grain fields are supported at the rows' versions")
    func presetStructure() throws {
        let report = try Vectors.report(try Vectors.bytes("presets/tv-02-global-color.xmp"))
        for name in ["Contrast2012", "Highlights2012", "Shadows2012", "Whites2012", "Blacks2012", "Vibrance", "Saturation",
                     "GrainAmount", "GrainSize", "GrainFrequency"] {
            guard let field = report.fields.first(where: { $0.name == name }) else { continue }
            #expect(field.outcome == .supported, "\(name): \(field.outcome)")
        }
        #expect(DevelopCapabilitySet.current.renders("basicTone", version: BasicToneValues.algorithmVersion))
        #expect(DevelopCapabilitySet.current.renders("presence", version: PresenceValues.algorithmVersion))
        #expect(DevelopCapabilitySet.current.renders("grain", version: GrainValues.algorithmVersion))
    }
}
