import Foundation
import PhotoDomain
@testable import PhotoInterchange
import PhotoParsers
import Testing

/// S22a A5: the field map and the compatibility classifier (lab classifier cases CL-01…CL-23
/// restated for this build's capability set, with ADR-049.1, ADR-049.2 and ADR-054.1).
///
/// INT-3: the capability set of this build is every operation the Beta 1 graph renders. Every
/// committed vector's stated outcome (`MANIFEST.json`, written by hand and recomputed by the
/// independent oracle) must hold; a mapped field whose operator is not in a capability set is
/// *deferred* with "operator not available in this build" and its slice, never dropped.
@Suite("S22a field map and preset compatibility")
struct PresetCompatibilityTests {
    // MARK: Field map

    @Test("The field map equals the public CSV's native columns; every entry names a row that exists")
    func fieldMapMatchesPublicCSV() throws {
        let text = String(decoding: try Vectors.bytes("crs-field-table.public.csv"), as: UTF8.self)
        let lines = text.split(separator: "\n").map(String.init)
        let header = try #require(lines.first).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let column = { (name: String) in try #require(header.firstIndex(of: name)) }
        let rowID = try column("row_id"), card = try column("operator_card"), operation = try column("native_operation")
        let parameter = try column("native_parameter"), version = try column("native_version"), slice = try column("slice")
        let unverified = try column("unverified_mapping")
        var mapped = 0
        // The native columns hold no comma, so the cells after any quoted enumeration are counted from the end.
        for line in lines.dropFirst() {
            let cells = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            let shift = cells.count - header.count
            let entry = XMPFieldMap.entry(rowID: cells[rowID])
            if cells[operation + shift].isEmpty {
                #expect(entry == nil, "\(cells[rowID]) has no native operation")
                continue
            }
            mapped += 1
            #expect(entry?.card == cells[card + shift], "\(cells[rowID])")
            #expect(entry?.operation == cells[operation + shift], "\(cells[rowID])")
            #expect(entry?.parameter == cells[parameter + shift], "\(cells[rowID])")
            #expect(entry.map { String($0.version) } == cells[version + shift], "\(cells[rowID])")
            #expect(entry?.slice == cells[slice + shift], "\(cells[rowID])")
            #expect(entry?.unverifiedMapping == (cells[unverified + shift] == "yes"), "\(cells[rowID])")
        }
        #expect(mapped == XMPFieldMap.entries.count && mapped == 125, "INT-3: the seven manual Transform rows are mapped; S17d (batch B1-J): the six Defringe rows FT-186…191")
        for entry in XMPFieldMap.entries {
            #expect(CRSFieldTable.rows.contains { $0.rowID == entry.rowID }, "\(entry.rowID) is not a table row")
        }
    }

    @Test("INT-3: the capability set is every operation graph v3 renders; every mapped row of a rendered operation has a converter")
    func currentCapabilities() throws {
        let rendered = Set(GraphRegistry.renderedKinds.map(\.operationID))
        let inert = Set(GraphRegistry.inertKinds.map(\.operationID))
        #expect(Set(DevelopCapabilitySet.current.operations.map(\.operation)) == rendered)
        #expect(Set(DevelopCapabilitySet.inert.operations.map(\.operation)) == inert)
        // ADR-099.3: perspective's new values are version 2; every other operation is at version 1.
        // ADR-103: grain's new values are version 4. ADR-131: caAuto's are version 2. ADR-140 P5: postCropVignette's and
        // toneCurve's are version 2. ADR-144 (with ProcessBump2): presence and basicTone 2, grain 5 (their algorithm versions).
        let versionTwo = [PerspectiveValues.operationID, CAAutoValues.operationID, VignetteValues.operationID, ToneCurveValues.operationID]
        let followSwitch = [GrainValues.operationID: GrainValues.algorithmVersion, PresenceValues.operationID: PresenceValues.algorithmVersion,
                            BasicToneValues.operationID: BasicToneValues.algorithmVersion]
        #expect(DevelopCapabilitySet.current.operations.allSatisfy {
            $0.version == (versionTwo.contains($0.operation) ? 2 : followSwitch[$0.operation] ?? 1)
        })
        // ADR-096: Defringe is rendered only when its switch is on (inert until R1), carried either way.
        #expect(rendered.contains("defringe") == DefringeAvailability.isEnabled && (rendered.contains("defringe") || inert.contains("defringe")))
        #expect(rendered.contains("dehaze") && rendered.contains("lensProfile") && rendered.contains("lensManual") && rendered.contains("caAuto")
                && rendered.contains("cameraLook"),
                "Dehaze ships approximate (ADR-130); the lens operations and Remove Chromatic Aberration joined in batch B1-H (S17b, S17c); Defringe and the camera look in batch B1-J (S17d, S18a)")
        // Every operation the capability set claims has a converter for each of its rows.
        for capability in DevelopCapabilitySet.current.operations {
            for entry in XMPFieldMap.entries where entry.operation == capability.operation && entry.version == capability.version {
                #expect(PresetApplyPlan.hasConverter(rowID: entry.rowID), "\(entry.rowID) is claimed but cannot be converted")
            }
        }
        // ADR-096: an inert operation keeps its converters (R1 needs no change; the writer's read-back check uses them),
        // and its fields are still never applied (deferred with the R1 note, or inert at amount 0).
        for capability in DevelopCapabilitySet.inert.operations {
            for entry in XMPFieldMap.entries where entry.operation == capability.operation && entry.version == capability.version {
                #expect(PresetApplyPlan.hasConverter(rowID: entry.rowID), "\(entry.rowID) is carried but cannot be converted")
            }
        }
        // Rows of operations that are neither rendered nor carried have no converter (they stay deferred with their slice).
        for entry in XMPFieldMap.entries where !rendered.contains(entry.operation) && !inert.contains(entry.operation) {
            #expect(!PresetApplyPlan.hasConverter(rowID: entry.rowID), "\(entry.rowID) of \(entry.operation)")
        }
        // Every converted target is a field of the preset table.
        for (rowID, path) in PresetApplyPlan.integerRows {
            #expect(PresetFieldTable.field(path) != nil, "\(rowID) → \(path)")
        }
    }

    @Test("The capability hash is stable for one set and differs between sets")
    func capabilityHash() {
        let current = PresetCompatibility.capabilityHash(.current)
        #expect(current == PresetCompatibility.capabilityHash(DevelopCapabilitySet(operations: DevelopCapabilitySet.current.operations.reversed())))
        #expect(current != PresetCompatibility.capabilityHash(DevelopCapabilitySet(operations: [DevelopCapability(operation: "exposure", version: 1)])))
        #expect(current != PresetCompatibility.capabilityHash(DevelopCapabilitySet(operations: [])))
        #expect(current != PresetCompatibility.capabilityHash(DevelopCapabilitySet(operations: DevelopCapabilitySet.current.operations, matchedLookCameras: ["Canon EOS R7"])))
        #expect(current != PresetCompatibility.capabilityHash(DevelopCapabilitySet(operations: [DevelopCapability(operation: "exposure", version: 2)])))
    }

    // MARK: Committed vectors

    @Test("Every committed preset vector meets its stated class, outcome, counts, warnings and delta under this build's capability set")
    func committedVectors() throws {
        let vectors = try Vectors.section("presets")
        #expect(vectors.count >= 20)
        for (name, facts) in vectors.sorted(by: { $0.key < $1.key }) {
            let document = try Vectors.document("presets/" + name)
            #expect(document.documentClass.rawValue == facts["documentClass"] as? String, "\(name)")
            let report = PresetCompatibility.evaluate(document)
            #expect(report.outcome.rawValue == facts["outcome"] as? String, "\(name): \(report.reasons)")
            guard facts["status"] as? String == "ready" else {
                #expect(report.outcome == .unsupported && !report.reasons.isEmpty && report.delta.isEmpty && report.appliedRowIDs.isEmpty, "\(name)")
                continue
            }
            let counts = try #require(facts["counts"] as? [String: Int])
            #expect(report.counts.supported == counts["supported"], "\(name) supported")
            #expect(report.counts.substituted == counts["substituted"], "\(name) substituted")
            #expect(report.counts.deferred == counts["deferred"], "\(name) deferred: \(report.fields.filter { $0.outcome == .deferred }.map(\.name))")
            #expect(report.counts.unsupported == counts["unsupported"], "\(name) unsupported: \(report.fields.filter { $0.outcome == .unsupported }.map(\.name))")
            #expect(report.counts.unknown == counts["unknown"], "\(name) unknown")
            #expect(report.counts.invalid == counts["invalid"], "\(name) invalid")
            #expect(report.applicableCount == facts["applicable"] as? Int, "\(name) applicable")
            #expect(report.corrections.count == facts["corrections"] as? Int, "\(name) corrections")
            #expect(report.warnings.map(\.rawValue) == facts["warnings"] as? [String], "\(name) warnings")
            #expect(report.delta.exposure?.hundredths == facts["exposureHundredths"] as? Int, "\(name) delta")
            #expect(report.delta.operations.sorted() == facts["operations"] as? [String], "\(name) operations: \(report.delta.operations.sorted())")
            #expect(report.delta.isValid, "\(name): every delta value is one its field accepts")
            // Nothing is dropped: every Camera Raw field of the file is in the report.
            #expect(report.fields.count == document.fields.filter { $0.name != "MaskGroupBasedCorrections" }.count, "\(name)")
            #expect(report.capabilityHash == PresetCompatibility.capabilityHash(.current) && report.tableVersion == "crs-fields/4")  // S17d (batch B1-J): FT-186…191
        }
    }

    @Test("Every setting whose operator is missing from a capability set is deferred with 'operator not available in this build' and its slice")
    func deferredFieldsNameTheirSlice() throws {
        let bytes = try Vectors.bytes("presets/tv-02-global-color.xmp")
        // A build with Exposure only (S22a's set): every other mapped field is deferred with its slice.
        let exposureOnly = DevelopCapabilitySet(operations: [DevelopCapability(operation: "exposure", version: 1)])
        let report = try Vectors.report(bytes, capabilities: exposureOnly)
        #expect(report.outcome == .partial && report.canApplySupportedOnly && !report.canApplyFully)
        let deferred = report.fields.filter { $0.outcome == .deferred }
        // ADR-130: Dehaze is an ordinary mapped field now (deferred here like the others, with its slice).
        #expect(deferred.count == 30)
        for field in deferred {
            #expect(field.reason.hasPrefix("operator not available in this build (arrives with S"), "\(field.name): \(field.reason)")
            #expect(field.slice != nil && field.operation != nil && field.rowID != nil, "\(field.name)")
        }
        let slices = Dictionary(grouping: deferred, by: { $0.slice ?? "" }).mapValues(\.count)
        #expect(slices == ["S09": 5, "S10": 6, "S11": 5, "S12": 5, "S14": 3, "S15": 6])
        let exposure = try #require(report.fields.first { $0.name == "Exposure2012" })
        #expect(exposure.outcome == .supported && exposure.lexical == "+0.25" && exposure.operation == "exposure" && !exposure.unverifiedMapping)
        #expect(report.appliedRowIDs == ["FT-037"] && report.delta.exposure?.hundredths == 25)
        #expect(report.omittedFields.count == 30, "the sheet of 'Apply supported settings only' lists every omitted setting")
        // "Unverified mapping" travels with a field whose units are only proposed, applied or not.
        #expect(report.fields.first { $0.name == "SplitToningBalance" }?.unverifiedMapping == true)
        #expect(report.fields.first { $0.name == "Contrast2012" }?.unverifiedMapping == false)
        #expect(report.unverifiedMappingCount == 3, "SplitToningBalance and the two proposed vignette units")

        // This build: everything is applied; ADR-130: Dehaze too, with the "approximate — not matching Lightroom" note.
        let current = try Vectors.report(bytes)
        #expect(current.outcome != .partial && current.counts.supported == 31 && current.counts.deferred == 0)
        let dehaze = try #require(current.fields.first { $0.name == "Dehaze" })
        #expect(dehaze.outcome == .supported && dehaze.reason == DehazeStatus.importedNote && !dehaze.unverifiedMapping)
        #expect(current.delta.settings[PresetFieldTable.dehazePath] == .integer(4))
        #expect(current.omittedFields.isEmpty)
        #expect(current.unverifiedMappingCount == 3)
    }

    @Test("CL-16/17/18: legacy fields at their defaults are inert and others unsupported; calibration is unsupported; Temperature under As Shot is a readout")
    func valueSpecificRules() throws {
        let report = try Vectors.report(try Vectors.bytes("presets/tv-20-legacy-and-calibration.xmp"))
        func outcome(_ name: String) -> PresetFieldOutcome? { report.fields.first { $0.name == name }?.outcome }
        #expect(outcome("Brightness") == .inert && outcome("Contrast") == .inert)
        #expect(outcome("Shadows") == .unsupported && outcome("RedHue") == .unsupported)
        #expect(outcome("Temperature") == .inert && outcome("Tint") == .inert)
        #expect(outcome("WhiteBalance") == .supported, "As Shot removes the white balance operation (its explicit reset)")
        #expect(report.delta.settings[PresetFieldTable.whiteBalancePath] == .whiteBalance(.asShot))
        #expect(outcome("CameraProfile") == .unsupported)
        #expect(outcome("PresetType") == .metadata && outcome("ProcessVersion") == .metadata)
    }

    @Test("CL-12: Temperature and Tint without WhiteBalance are read as Custom (unverified); Custom needs both; Auto is deferred, illuminants unsupported")
    func whiteBalance() throws {
        let alone = try Vectors.report(Vectors.preset([("Exposure2012", "+0.50"), ("Temperature", "5200"), ("Tint", "+4")]))
        #expect(alone.outcome == .fully)
        #expect(alone.fields.filter { $0.unverifiedMapping }.map(\.name).sorted() == ["Temperature", "Tint"])
        let expected = try WhiteBalanceSetting(mode: .custom, temperature: 5200, tint: 4)
        #expect(alone.delta.settings[PresetFieldTable.whiteBalancePath] == .whiteBalance(expected))
        #expect(alone.appliedRowIDs == ["FT-030", "FT-031", "FT-037"])

        let custom = try Vectors.report(Vectors.preset([("WhiteBalance", "Custom"), ("Temperature", "6100"), ("Tint", "-12")]))
        #expect(custom.outcome == .fully && custom.unverifiedMappingCount == 0)
        #expect(custom.delta.settings[PresetFieldTable.whiteBalancePath] == .whiteBalance(try WhiteBalanceSetting(mode: .custom, temperature: 6100, tint: -12)))
        let customOnly = try Vectors.report(Vectors.preset([("Exposure2012", "+0.50"), ("WhiteBalance", "Custom"), ("Temperature", "6100")]))
        #expect(customOnly.outcome == .partial && customOnly.fields.first { $0.name == "WhiteBalance" }?.outcome == .unsupported)
        #expect(customOnly.delta.settings[PresetFieldTable.whiteBalancePath] == nil, "never half a white balance")

        let asShot = try Vectors.report(Vectors.preset([("WhiteBalance", "As Shot"), ("Temperature", "5200"), ("Tint", "+4")]))
        #expect(asShot.outcome == .fully && asShot.delta.settings == [PresetFieldTable.whiteBalancePath: .whiteBalance(.asShot)])
        #expect(asShot.fields.first { $0.name == "Temperature" }?.outcome == .inert, "a readout under As Shot")

        let auto = try Vectors.report(Vectors.preset([("Exposure2012", "+0.50"), ("WhiteBalance", "Auto")]))
        #expect(auto.outcome == .partial && auto.fields.first { $0.name == "WhiteBalance" }?.outcome == .deferred)
        let daylight = try Vectors.report(Vectors.preset([("Exposure2012", "+0.50"), ("WhiteBalance", "Daylight")]))
        #expect(daylight.outcome == .partial && daylight.fields.first { $0.name == "WhiteBalance" }?.outcome == .unsupported)
        let unrecognized = try Vectors.report(Vectors.preset([("Exposure2012", "+0.50"), ("WhiteBalance", "Moonlight")]))
        #expect(unrecognized.fields.first { $0.name == "WhiteBalance" }?.outcome == .unsupported)

        // Per destination: kelvin white balance does not apply to a rendered file.
        let rendered = PresetDestination(cameraModel: nil, isRenderedFile: true)
        let onJPEG = try Vectors.report(Vectors.preset([("WhiteBalance", "Custom"), ("Temperature", "6100"), ("Tint", "-12")]), destination: rendered)
        #expect(onJPEG.outcome == .partial && onJPEG.delta.isEmpty && onJPEG.counts.unsupported == 3)
        let asShotOnJPEG = try Vectors.report(Vectors.preset([("WhiteBalance", "As Shot")]), destination: rendered)
        #expect(asShotOnJPEG.outcome == .fully, "As Shot changes nothing a decoder does")
    }

    @Test("ADR-049.1 and ADR-054.1: PV 10/11 and newer apply with a warning; PV2003/2010 are unsupported; an absent version is 'default assumed'")
    func processVersions() throws {
        func report(_ process: String?) throws -> PresetCompatibilityReport {
            try Vectors.report(Vectors.preset([("Exposure2012", "+0.50")], process: process))
        }
        #expect(try report("15.4").warnings.isEmpty)
        for older in ["6.7", "10.0", "11.0"] {
            let result = try report(older)
            #expect(result.outcome == .fully && result.warnings == [.processVersionOlder] && result.canApplyFully, "\(older)")
        }
        #expect(try report("16.0").warnings == [.processVersionNewer])
        for legacy in ["5.0", "5.7"] {
            let result = try report(legacy)
            #expect(result.outcome == .unsupported && result.delta.isEmpty && !result.canApplyFully && !result.canApplySupportedOnly, "\(legacy)")
        }
        let absent = try report(nil)
        #expect(absent.outcome == .fully && absent.warnings == [.processVersionAbsent] && absent.defaultAssumedCount == 1)
        #expect(try report("fifteen").outcome == .unsupported, "an unreadable version is an invalid value")
    }

    @Test("CL-05/CL-08/CL-14/CL-15: non-presets, RGB tables and invalid values are unsupported with a reason; no field is applied")
    func unsupportedDocuments() throws {
        let cases: [[UInt8]] = [
            try Vectors.bytes("presets/tv-11-look.xmp"), try Vectors.bytes("presets/tv-12-no-preset-type.xmp"),
            try Vectors.bytes("presets/tv-13-rgb-tables.xmp"), try Vectors.bytes("hostile/h-09-conflicting-duplicate.xmp"),
            try Vectors.bytes("hostile/h-10-out-of-range.xmp"), try Vectors.bytes("hostile/h-11-treatment-conflict.xmp"),
            try Vectors.bytes("hostile/h-12-curve-decreasing.xmp"), Vectors.preset([]),
        ]
        for bytes in cases {
            let report = try Vectors.report(bytes)
            #expect(report.outcome == .unsupported && !report.reasons.isEmpty)
            #expect(report.delta.isEmpty && report.appliedRowIDs.isEmpty && report.applyBlockedReason != nil)
        }
        let conflict = try Vectors.report(try Vectors.bytes("hostile/h-09-conflicting-duplicate.xmp"))
        #expect(conflict.reasons.contains { $0.contains("Exposure2012") }, "the report names the field: \(conflict.reasons)")
    }

    @Test("ADR-049.2: adaptive presets are 'needs adaptive masks'; corrections are listed with candidate selectors and never applied")
    func adaptive() throws {
        let only = try Vectors.report(try Vectors.bytes("presets/tv-04-adaptive-only.xmp"))
        #expect(only.outcome == .needsAdaptive && only.counts.settings == 0 && only.delta.isEmpty)
        #expect(only.applyBlockedReason == "Available when adaptive masks arrive (Beta 3)")
        #expect(only.corrections.map(\.selectors) == [["subject (candidate)"], ["facial skin (candidate)"], ["background, inverted subject (candidate)"]])
        #expect(only.corrections.allSatisfy { $0.adaptive && $0.outcome == .deferred && $0.reason == "needs adaptive masks (Beta 3)" })

        let mixed = try Vectors.report(try Vectors.bytes("presets/tv-05-adaptive-with-global.xmp"))
        #expect(mixed.outcome == .needsAdaptive && mixed.canApplySupportedOnly && !mixed.canApplyFully && mixed.delta.exposure?.hundredths == -30)
        #expect(mixed.corrections.last?.selectors == ["iris and pupil (candidate)"])

        let manual = try Vectors.report(try Vectors.bytes("presets/tv-06-manual-local-only.xmp"))
        #expect(manual.outcome == .partial && manual.corrections.first?.adaptive == false)
        #expect(manual.corrections.first?.reason == "local adjustments arrive in Beta 2" && manual.corrections.first?.selectors == ["manual mask"])
        #expect(manual.applyBlockedReason == "No setting of this preset can be applied in this build")
    }

    @Test("CL-13/CL-23: Adobe Standard is substituted; Camera Faithful is substituted only where a matched look exists for the photo's camera")
    func profilesPerDestination() throws {
        let standard = try Vectors.report(try Vectors.bytes("presets/tv-14-adobe-standard.xmp"))
        #expect(standard.outcome == .fullyWithSubstitutions && standard.canApplyFully)
        #expect(standard.fields.first { $0.name == "CameraProfile" }?.reason.contains("profile substituted") == true)

        let faithful = Vectors.preset([("Exposure2012", "+0.50"), ("CameraProfile", "Camera Faithful")])
        let withLook = DevelopCapabilitySet(operations: DevelopCapabilitySet.current.operations, matchedLookCameras: ["Canon EOS R7"])
        func profile(_ capabilities: DevelopCapabilitySet, _ destination: PresetDestination?) throws -> PresetFieldOutcome? {
            try Vectors.report(faithful, capabilities: capabilities, destination: destination).fields.first { $0.name == "CameraProfile" }?.outcome
        }
        #expect(try profile(.current, nil) == .unsupported, "no matched look in this build")
        #expect(try profile(.current, PresetDestination(cameraModel: "Canon EOS R7")) == .unsupported)
        #expect(try profile(withLook, PresetDestination(cameraModel: "Canon EOS R7")) == .substituted)
        #expect(try profile(withLook, PresetDestination(cameraModel: "Canon EOS R10")) == .unsupported)
        #expect(try profile(withLook, PresetDestination(cameraModel: nil)) == .unsupported, "an unknown camera has no matched look")
        #expect(try Vectors.report(faithful, capabilities: withLook, destination: PresetDestination(cameraModel: "Canon EOS R10")).outcome == .partial)
        #expect(try Vectors.report(faithful, capabilities: withLook, destination: PresetDestination(cameraModel: "Canon EOS R7")).outcome == .fullyWithSubstitutions)

        let other = try Vectors.report(Vectors.preset([("Exposure2012", "+0.50"), ("CameraProfile", "Some Creative Profile")]))
        #expect(other.fields.first { $0.name == "CameraProfile" }?.outcome == .unsupported)
        let look = "<crs:Look><rdf:Description crs:Name=\"Adobe Color\" crs:Amount=\"1\"/></crs:Look>"
        #expect(try Vectors.report(Vectors.preset([("Exposure2012", "+0.50")], elements: look)).fields.first { $0.name == "Look" }?.outcome == .substituted)
        let otherLook = "<crs:Look><rdf:Description crs:Name=\"Vivid\"/></crs:Look>"
        #expect(try Vectors.report(Vectors.preset([("Exposure2012", "+0.50")], elements: otherLook)).fields.first { $0.name == "Look" }?.outcome == .unsupported)
    }

    @Test("A non-empty CameraModelRestriction blocks other cameras per photo and never changes the stored classification")
    func cameraRestriction() throws {
        let bytes = try Vectors.bytes("presets/tv-19-camera-restriction.xmp")
        #expect(try Vectors.report(bytes).destinationBlock == nil)
        #expect(try Vectors.report(bytes, destination: PresetDestination(cameraModel: "Canon EOS R7")).destinationBlock == nil)
        let other = try Vectors.report(bytes, destination: PresetDestination(cameraModel: "Canon EOS R10"))
        #expect(other.outcome == .fully && other.destinationBlock != nil && !other.canApplyFully && other.applyBlockedReason == other.destinationBlock)
        #expect(try Vectors.report(bytes, destination: PresetDestination(cameraModel: nil)).destinationBlock != nil)
    }

    @Test("Support follows the capability set: without Exposure the field is deferred to S04; an operator not in the set is deferred to its slice")
    func capabilitySets() throws {
        let bytes = try Vectors.bytes("presets/tv-02-global-color.xmp")
        let none = try Vectors.report(bytes, capabilities: DevelopCapabilitySet(operations: []))
        // ADR-130: Dehaze is an ordinary mapped field, deferred like the others when nothing renders.
        #expect(none.counts.supported == 0 && none.counts.deferred == 31 && none.counts.unsupported == 0 && none.delta.isEmpty)
        #expect(none.applyBlockedReason != nil)
        #expect(none.fields.first { $0.name == "Exposure2012" }?.slice == "S04")
        // An operation the set claims at another version is not rendered: deferred with its slice.
        // (ADR-144: version 2 is basicTone's current version with ProcessBump2, so the other version is 3.)
        let otherVersion = DevelopCapabilitySet(operations: DevelopCapabilitySet.current.operations.filter { $0.operation != "basicTone" }
            + [DevelopCapability(operation: "basicTone", version: 3)])
        let report = try Vectors.report(bytes, capabilities: otherVersion)
        let contrast = try #require(report.fields.first { $0.name == "Contrast2012" })
        #expect(contrast.outcome == .deferred && contrast.slice == "S09")
        #expect(report.counts.supported == 26 && report.counts.deferred == 5)
    }

    @Test("Exposure2012 converts to the operator's 0.01 EV step; a finer value is rounded and says so; 0 is an explicit value")
    func exposureConversion() throws {
        func exposure(_ text: String) throws -> (Int?, String) {
            let report = try Vectors.report(Vectors.preset([("Exposure2012", text)]))
            return (report.delta.exposure?.hundredths, report.fields.first { $0.name == "Exposure2012" }?.reason ?? "missing")
        }
        #expect(try exposure("+0.50") == (50, ""))
        #expect(try exposure("-5") == (-500, ""))
        #expect(try exposure("5.00") == (500, ""))
        #expect(try exposure("0") == (0, ""), "zero sets the exposure to 0; it is not 'untouched'")
        #expect(try exposure("0.29") == (29, ""))
        #expect(try exposure("+0.333") == (33, "rounded to the nearest 0.01 EV"))
        let zero = try Vectors.report(Vectors.preset([("Exposure2012", "0")]))
        #expect(!zero.delta.isEmpty && zero.outcome == .fully)
    }

    @Test("The preset delta leaves everything it does not name untouched")
    func deltaLeavesOtherSettingsUntouched() throws {
        let asset = try AssetID(string: "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0")
        let base = DevelopRecipe(
            sourceAssetID: asset, providerConfig: .pinned(providerID: "apple.cirawfilter", decoderVersion: "9"),
            exposure: .clamping(hundredths: -120)
        )
        let empty = PresetRecipeDelta.empty.applied(to: base)
        let emptyBytes = try empty.encoded(), baseBytes = try base.encoded()
        #expect(empty == base && emptyBytes == baseBytes, "an empty delta changes no byte")
        let applied = PresetRecipeDelta(exposure: .clamping(hundredths: 50)).applied(to: base)
        #expect(applied.exposure.hundredths == 50 && applied.providerConfig == base.providerConfig && applied.sourceAssetID == base.sourceAssetID)
        #expect(applied.acceptedArtifacts == base.acceptedArtifacts)
    }
}
