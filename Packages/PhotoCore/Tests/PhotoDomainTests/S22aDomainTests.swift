import Foundation
import PhotoDomain
import Testing

/// S22a domain values: preset outcomes and their wording, the capability set, the recipe delta
/// (absent → untouched), the application recorded in a command intent, and the list order.
@Suite("S22a domain values: preset outcomes, capability set, delta, application")
struct S22aDomainTests {
    static let asset = AssetID()

    static func digest(_ byte: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: [UInt8](repeating: byte, count: 32))
    }

    static func preset(_ name: String, group: String, created: Int64, deleted: Int64? = nil) throws -> PresetRecord {
        let version = PresetVersionRecord(
            versionID: PresetVersionID(), ordinal: 1, origin: .xmpFile, sourceHash: try digest(1), byteLength: 10, typedHash: try digest(2),
            tableVersion: "crs-fields/1", createdSequence: created, classifications: []
        )
        return PresetRecord(
            presetID: PresetID(), name: name, group: group, favorite: false, externalUUID: nil, createdSequence: created,
            deletedSequence: deleted, currentVersionID: version.versionID, versions: [version]
        )
    }

    @Test("Outcomes: only fully supported presets allow the default Apply; wording is structural and never names Lightroom parity")
    func outcomes() {
        #expect(PresetOutcome.allCases.filter(\.allowsFullApply) == [.fully, .fullyWithSubstitutions])
        #expect(PresetOutcome.allCases.map(\.rawValue) == ["fully", "fullyWithSubstitutions", "partial", "needsAdaptive", "unsupported"])
        #expect(PresetOutcome.needsAdaptive.badge == "Needs adaptive masks" && PresetOutcome.partial.badge == "Partially supported")
        for outcome in PresetOutcome.allCases {
            #expect(!outcome.badge.lowercased().contains("lightroom"), "\(outcome)")
        }
        #expect(PresetFieldOutcome.allCases.filter(\.blocksFullSupport) == [.deferred, .unsupported, .unknown, .invalid])
        #expect(PresetWarning.allCases.sorted() == [.processVersionAbsent, .processVersionNewer, .processVersionOlder])
        #expect(PresetWarning.processVersionAbsent.text.contains("default assumed"))
        // S22c added `native` (New Preset… / Update with Current Settings; ADR-059).
        #expect(PresetOrigin.allCases.map(\.rawValue) == ["xmpFile", "zipPack", "native"])
    }

    @Test("Counts: settings exclude metadata and inert fields; the subscript reads and writes each outcome")
    func counts() {
        var counts = PresetOutcomeCounts()
        for (index, outcome) in PresetFieldOutcome.allCases.enumerated() { counts[outcome] = index + 1 }
        #expect(PresetFieldOutcome.allCases.map { counts[$0] } == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(counts.metadata == 1 && counts.inert == 2 && counts.settings == 3 + 4 + 5 + 6 + 7 + 8)
    }

    @Test("The list text says what is available in this build, lists local corrections, and notes a process version difference")
    func listText() throws {
        var counts = PresetOutcomeCounts()
        counts.supported = 1
        counts.deferred = 11
        func summary(_ outcome: PresetOutcome, applicable: Int, corrections: Int = 0, warnings: [PresetWarning] = []) throws -> PresetClassificationSummary {
            PresetClassificationSummary(
                capabilityHash: try Self.digest(3), outcome: outcome, counts: counts, applicable: applicable, corrections: corrections,
                unverifiedMapping: 0, defaultAssumed: 0, warnings: warnings, classifiedSequence: 1
            )
        }
        #expect(try summary(.fully, applicable: 1).listText == "Fully supported")
        #expect(try summary(.partial, applicable: 1).listText == "Partially supported · 1 of 12 settings available in this build")
        #expect(try summary(.partial, applicable: 0).listText == "Partially supported · no setting available in this build")
        #expect(try summary(.needsAdaptive, applicable: 1, corrections: 2).listText
            == "Needs adaptive masks · 1 of 12 settings available in this build · 2 local corrections listed")
        #expect(try summary(.needsAdaptive, applicable: 0, corrections: 1).listText.hasSuffix("1 local correction listed"))
        #expect(try summary(.fully, applicable: 1, warnings: [.processVersionAbsent]).listText == "Fully supported · process version assumed")
        #expect(try summary(.fully, applicable: 1, warnings: [.processVersionOlder]).listText == "Fully supported · process version differs")
        #expect(try summary(.unsupported, applicable: 0).listText == "Unsupported")
        #expect(try summary(.fully, applicable: 1, warnings: [.processVersionOlder, .processVersionAbsent]).warnings == [.processVersionAbsent, .processVersionOlder])
    }

    @Test("This build's capability set is every operation graph v3 renders, version 1 (INT-3); sets are canonical (sorted, unique)")
    func capabilitySet() {
        let rendered = GraphRegistry.renderedKinds.map(\.operationID).sorted()
        // ADR-099.3: perspective's new values are version 2 (OP-PERSPECTIVE-2); ADR-103 grain 4; ADR-131 caAuto 2 (OP-CA-AUTO-1 v2);
        // every other operation is at version 1.
        // ADR-140 P5: postCropVignette 2 (VG-1) and toneCurve 2 (V5-PC). ADR-144: presence and basicTone 2 and grain 5 with
        // ProcessBump2 (their algorithm versions; the set is cached at the shipped state).
        let followSwitch = [GrainValues.operationID: GrainValues.algorithmVersion, PresenceValues.operationID: PresenceValues.algorithmVersion,
                            BasicToneValues.operationID: BasicToneValues.algorithmVersion]
        let version = { (operation: String) in
            [PerspectiveValues.operationID, CAAutoValues.operationID, VignetteValues.operationID, ToneCurveValues.operationID].contains(operation) ? 2
                : followSwitch[operation] ?? 1
        }
        #expect(DevelopCapabilitySet.current.operations == rendered.map { DevelopCapability(operation: $0, version: version($0)) })
        // ADR-096: one algorithm version per carried operation; an inert one (Defringe until R1) is in `inert`, not `current`.
        #expect(Set(DevelopCapabilitySet.renderedVersions.keys) == Set(GraphRegistry.availableKinds.map(\.operationID)),
                "one algorithm version per carried operation")
        #expect(DevelopCapabilitySet.inert.operations.map(\.operation) == GraphRegistry.inertKinds.map(\.operationID).sorted())
        #expect(DevelopCapabilitySet.inert.operations.map(\.operation) == (DefringeAvailability.isEnabled ? [] : [DefringeValues.operationID]))
        #expect(DevelopCapabilitySet.current.matchedLookCameras.isEmpty, "no matched camera look exists yet (S18)")
        #expect(DevelopCapabilitySet.current.renders("exposure", version: 1)
            && DevelopCapabilitySet.current.renders("basicTone", version: BasicToneValues.algorithmVersion))
        #expect(!DevelopCapabilitySet.current.renders("exposure", version: 2) && DevelopCapabilitySet.current.renders("dehaze", version: 1)
            && !DevelopCapabilitySet.current.renders("dehaze", version: 2), "ADR-130: Dehaze version 1 only")
        // Batch B1-H rendered the lens operations; batch B1-J the camera look (no matched look exists yet).
        #expect(DevelopCapabilitySet.current.renders("lensProfile") && DevelopCapabilitySet.current.renders("cameraLook"))
        #expect(DevelopCapabilitySet.current.canonicalText == rendered.map { "op \($0) \(version($0))" }.joined(separator: "\n"))
        let set = DevelopCapabilitySet(
            operations: [DevelopCapability(operation: "toneCurve", version: 1), DevelopCapability(operation: "exposure", version: 1),
                         DevelopCapability(operation: "exposure", version: 1)],
            matchedLookCameras: ["Canon EOS R7", "Canon EOS R10", "Canon EOS R7"]
        )
        #expect(set.canonicalText == "op exposure 1\nop toneCurve 1\nlook Canon EOS R10\nlook Canon EOS R7")
        #expect(set == DevelopCapabilitySet(
            operations: [DevelopCapability(operation: "exposure", version: 1), DevelopCapability(operation: "toneCurve", version: 1)],
            matchedLookCameras: ["Canon EOS R10", "Canon EOS R7"]
        ))
    }

    @Test("A delta sets only what it names: an absent member leaves the recipe untouched; the intent form has sorted keys")
    func delta() throws {
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .clamping(hundredths: -120))
        #expect(PresetRecipeDelta.empty.isEmpty && PresetRecipeDelta.empty.applied(to: base) == base)
        let delta = PresetRecipeDelta(exposure: .clamping(hundredths: 37))
        let applied = delta.applied(to: base)
        #expect(applied.exposure.hundredths == 37 && applied.with(exposure: base.exposure) == base, "nothing but the exposure changed")
        #expect(PresetRecipeDelta(exposure: .zero).applied(to: base).exposure == .zero, "0 is an explicit value, not 'untouched'")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(delta), as: UTF8.self) == #"{"exposure":{"hundredths":37}}"#)
        #expect(String(decoding: try encoder.encode(PresetRecipeDelta.empty), as: UTF8.self) == "{}")
        // INT-3: every other setting is `{"<operation>":{"<rest of the path>":<value>}}`, the grain seed beside grain.
        let several = PresetRecipeDelta(settings: [
            PresetFieldTable.tonePath(.contrast): .integer(10), PresetFieldTable.mixerPath(.hue, .red): .integer(5),
            PresetFieldTable.mixerModePath: .token("grayscale"), PresetFieldTable.splitsPath: .splits([20, 50, 80]),
            PresetFieldTable.whiteBalancePath: .whiteBalance(.asShot), PresetFieldTable.grainPath(.amount): .integer(12),
        ]).seeded(99)
        #expect(String(decoding: try encoder.encode(several), as: UTF8.self)
            == #"{"basicTone":{"contrast":10},"colorMixer":{"hue.red":5,"mode":"grayscale"},"grain":{"amount":12,"seed":99},"#
            + #""toneCurve":{"parametric.splits":[20,50,80]},"whiteBalance":{"setting":{"mode":"asShot"}}}"#)
    }

    @Test("An application is one develop.applyPreset patch: label, kind, and an intent that names the version by its source hash")
    func application() throws {
        let presetID = PresetID(), versionID = PresetVersionID()
        let application = PresetApplication(
            presetID: presetID, versionID: versionID, sourceHash: try Self.digest(0xAB), capabilityHash: try Self.digest(0xCD),
            tableVersion: "crs-fields/1", mode: .full, name: "TV 01 Exposure Only", appliedRowIDs: ["FT-037"],
            delta: PresetRecipeDelta(exposure: .clamping(hundredths: 50))
        )
        let patch = EditPatch.applyPreset(application)
        #expect(patch.historyLabel == "Preset: TV 01 Exposure Only" && patch.commandKind == "develop.applyPreset")
        #expect(patch.commandKind == EditCommandKind.applyPreset && EditCommandKind.all.contains(EditCommandKind.applyPreset))
        #expect(EditPatch.setExposure(.zero).commandKind == EditCommandKind.exposure)
        #expect(patch.exposure?.hundredths == 50)
        let base = DevelopRecipe(baseline: BaselineRecipe(sourceAssetID: Self.asset), exposure: .zero)
        #expect(patch.applied(to: base).exposure.hundredths == 50)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(patch), as: UTF8.self)
        let expected = #"{"applyPreset":{"appliedRowIDs":["FT-037"],"capabilityHash":""# + String(repeating: "cd", count: 32)
            + #"","delta":{"exposure":{"hundredths":50}},"mode":"full","name":"TV 01 Exposure Only","presetID":""# + presetID.description
            + #"","sourceHash":""# + String(repeating: "ab", count: 32) + #"","tableVersion":"crs-fields\/1","versionID":""#
            + versionID.description + #""}}"#
        #expect(json == expected)
        let supportedOnly = PresetApplication(
            presetID: presetID, versionID: versionID, sourceHash: try Self.digest(1), capabilityHash: try Self.digest(2), tableVersion: "crs-fields/1",
            mode: .supportedOnly, name: "TV", appliedRowIDs: [], delta: .empty
        )
        #expect(supportedOnly.historyLabel == "Preset: TV (supported settings only)")
        #expect(EditPatch.applyPreset(supportedOnly).exposure == nil && EditPatch.applyPreset(supportedOnly).applied(to: base) == base)
    }

    @Test("The panel lists live presets by group, then name (case-insensitively), then creation order; deleted presets are hidden")
    func visibleOrder() throws {
        let snapshot = PresetLibrarySnapshot(sequence: 9, presets: [
            try Self.preset("beta", group: "Zeta", created: 1), try Self.preset("Alpha", group: "zeta", created: 2),
            try Self.preset("Gone", group: "", created: 3, deleted: 4), try Self.preset("Same", group: "", created: 6),
            try Self.preset("same", group: "", created: 5), try Self.preset("Ungrouped", group: "", created: 7),
        ])
        #expect(snapshot.visible.map(\.name) == ["same", "Same", "Ungrouped", "Alpha", "beta"])
        #expect(snapshot.presets.count == 6 && snapshot.presets[2].isDeleted)
        #expect(snapshot.preset(snapshot.presets[2].presetID)?.name == "Gone", "a deleted preset can still be looked up (history provenance)")
        #expect(PresetLibrarySnapshot.empty.visible.isEmpty && PresetLibrarySnapshot.empty.sequence == 0)
        let first = snapshot.presets[0]
        let otherCapability = try Self.digest(9)
        #expect(first.currentVersion?.versionID == first.currentVersionID && first.currentVersion?.classification(for: otherCapability) == nil)
    }

    @Test("A report's Apply flags follow from its outcome, delta and destination block")
    func reportFlags() throws {
        func report(_ outcome: PresetOutcome, exposure: Int?, block: String? = nil, deferred: Int = 0) throws -> PresetCompatibilityReport {
            var counts = PresetOutcomeCounts()
            counts.deferred = deferred
            counts.supported = exposure == nil ? 0 : 1
            return PresetCompatibilityReport(
                outcome: outcome, reasons: [], fields: [], corrections: [], counts: counts, warnings: [.processVersionOlder, .processVersionAbsent],
                capabilityHash: try Self.digest(7), tableVersion: "crs-fields/1",
                delta: PresetRecipeDelta(exposure: exposure.map { ExposureValue.clamping(hundredths: $0) }),
                appliedRowIDs: exposure == nil ? [] : ["FT-037"], destinationBlock: block
            )
        }
        let full = try report(.fully, exposure: 10)
        #expect(full.canApplyFully && !full.canApplySupportedOnly && full.applyBlockedReason == nil && full.applicableCount == 1)
        #expect(full.warnings == [.processVersionAbsent, .processVersionOlder] && full.defaultAssumedCount == 1)
        let partial = try report(.partial, exposure: 10, deferred: 2)
        #expect(!partial.canApplyFully && partial.canApplySupportedOnly && partial.applyBlockedReason == nil)
        let blocked = try report(.fully, exposure: 10, block: "Camera mismatch")
        #expect(!blocked.canApplyFully && !blocked.canApplySupportedOnly && blocked.applyBlockedReason == "Camera mismatch")
        let nothing = try report(.partial, exposure: nil, deferred: 2)
        #expect(!nothing.canApplyFully && !nothing.canApplySupportedOnly && nothing.applyBlockedReason != nil)
        let summary = partial.summary(classifiedSequence: 4)
        #expect(summary.outcome == .partial && summary.applicable == 1 && summary.counts.deferred == 2 && summary.classifiedSequence == 4)
        #expect(summary.capabilityHash == partial.capabilityHash && summary.defaultAssumed == 1)
    }

    @Test("ADR-121 item 5: no group and \"User Presets\" (any case) are one group; other groups compare without case")
    func userPresetsIsOneGroup() {
        #expect(PresetGroupName.userPresets == "User Presets")
        #expect(PresetGroupName.key("") == "" && PresetGroupName.key("User Presets") == "" && PresetGroupName.key("user presets") == "")
        #expect(PresetGroupName.same("", "USER PRESETS") && PresetGroupName.same("Portraits", "portraits"))
        #expect(!PresetGroupName.same("", "Portraits") && !PresetGroupName.same("User Presets 2", ""))
    }
}
