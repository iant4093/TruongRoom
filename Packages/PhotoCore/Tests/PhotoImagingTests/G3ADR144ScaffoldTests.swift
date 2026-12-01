import CoreImage
import Foundation
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 scaffold (packet P0), rewritten by P1b for the real executors (P2/P3/P4): the `ProcessBump2` switch, the
/// stored versions of `presence` and `basicTone`, the version dispatch and the kernel fields. Version-1 values compile
/// to the same nodes and encode as version 1; version 2 / 5 reach the new executors (a typed error without kernels, a
/// render that is not the version-1 / version-4 render with them); the new kernels load at `rgbHandoffFormat`.
/// Plan: TestWork/adr144-plan/PLAN.md §4, §7, §9 (P0).
@Suite("G3 ADR-144 scaffold: versions stored, dispatch to the version-2 / 5 executors, version 1 unchanged")
struct G3ADR144ScaffoldTests {
    static let image = Pixels.image([0.02, 0.1, 0.3, 1, 1.4, 0.9, 0.2, 1, -0.125, 0, 2047, 1], width: 3, colorSpace: WorkingSpaces.linearRec2020)

    @Test("The switch is off; existing call sites build version 1; identity carries version 1; with keeps the version")
    func storedVersions() throws {
        // P1 (versioning) replaced the scaffold's "accept 1…2" with renderableVersions: version 2 exists only with the
        // switch on (ADR144VersionTests covers the version rules; here the scaffold's own expectations, per state).
        #expect(!ProcessBump2.shipped || ProcessBump2.isEnabled)
        #expect(ProcessBump2.$testOverride.withValue(true) { ProcessBump2.isEnabled })
        try ProcessBump2.$testOverride.withValue(false) {
            #expect(PresenceValues.algorithmVersion == 1 && BasicToneValues.algorithmVersion == 1)
            let presence = try PresenceValues(saturation: -3, vibrance: 11)
            let tone = try BasicToneValues(contrast: 12, whites: 9)
            #expect(presence.version == 1 && tone.version == 1)
            #expect(presence == (try PresenceValues(saturation: -3, vibrance: 11, version: 1)))
            #expect(tone == (try BasicToneValues(contrast: 12, whites: 9, version: 1)))
            #expect(PresenceValues.identity.version == 1 && BasicToneValues.identity.version == 1)
            #expect(presence.with(.vibrance, 20).version == 1 && tone.with(.blacks, -4).version == 1)
            for bad in [0, 2, 3, -1] {
                #expect(caughtPhotoError { _ = try PresenceValues(vibrance: 5, version: bad) }?.code == .invalidInput)
                #expect(caughtPhotoError { _ = try BasicToneValues(whites: 5, version: bad) }?.code == .invalidInput)
            }
        }
        try ProcessBump2.$testOverride.withValue(true) {
            let presence = try PresenceValues(saturation: -3, vibrance: 11, version: 1)
            let tone = try BasicToneValues(contrast: 12, whites: 9, version: 1)
            // Equality includes the version; values at identity always carry the current version (no operation to version).
            let presence2 = try PresenceValues(saturation: -3, vibrance: 11, version: 2)
            let tone2 = try BasicToneValues(contrast: 12, whites: 9, version: 2)
            #expect(presence2 != presence && tone2 != tone)
            #expect(presence2.with(.vibrance, 20).version == 2 && tone2.with(.blacks, -4).version == 2)
            #expect(presence.with(.vibrance, 20).version == 1 && tone.with(.blacks, -4).version == 1)
            let presenceZero1 = try PresenceValues(version: 1)
            let toneZero1 = try BasicToneValues(version: 1)
            #expect(presenceZero1 == .identity && toneZero1 == .identity && PresenceValues.identity.version == 2)
            #expect(presence2.with(.saturation, 0).with(.vibrance, 0) == .identity)
            for bad in [0, 3, -1] {
                #expect(caughtPhotoError { _ = try PresenceValues(vibrance: 5, version: bad) }?.code == .invalidInput)
                #expect(caughtPhotoError { _ = try BasicToneValues(whites: 5, version: bad) }?.code == .invalidInput)
            }
        }
    }

    @Test("The encoders still write version 1, byte for byte")
    func encoderBytes() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let presence = PresenceOperationElement(try PresenceValues(saturation: -3, vibrance: 11, version: 1))
        #expect(String(decoding: try encoder.encode(presence), as: UTF8.self)
            == #"{"id":"presence","params":{"saturation":-3,"vibrance":11},"version":1}"#)
        let tone = BasicToneOperationElement(try BasicToneValues(contrast: 12, whites: 9, blacks: -5, version: 1))
        #expect(String(decoding: try encoder.encode(tone), as: UTF8.self)
            == #"{"id":"basicTone","params":{"blacks":-5,"contrast":12,"highlights":0,"shadows":0,"whites":9},"version":1}"#)
    }

    @Test("Version-1 recipes compile to the same node lists (the nodes carry version-1 values)")
    func versionOneNodes() throws {
        let tone = try BasicToneValues(contrast: 30, highlights: -40, shadows: 25, version: 1)
        let presence = try PresenceValues(saturation: 10, vibrance: 20, version: 1)
        let grain = try GrainValues(amount: 25, size: 25, roughness: 50, seed: GrainSeed.lightroomLike, version: 4)
        let values = DevelopValues(exposure: .clamping(hundredths: 30), basicTone: tone, presence: presence, grain: grain)
        let explicit = DevelopValues(exposure: .clamping(hundredths: 30), basicTone: try BasicToneValues(contrast: 30, highlights: -40, shadows: 25, version: 1),
                                     presence: try PresenceValues(saturation: 10, vibrance: 20, version: 1), grain: grain)
        #expect(DevelopGraph.nodes(values) == DevelopGraph.nodes(explicit))
        #expect(DevelopGraph.nodes(values) == [.exposure(hundredths: 30), .basicTone(tone), .presence(presence), .grain(grain)])
        #expect(DevelopGraph.compile(values).map(\.slot) == GraphSlot.allCases)
    }

    @Test("Without kernels, versions 2 / 5 reach their executors and fail like versions 1 / 4 (resourceUnavailable), never a silent render")
    func dispatch() throws {
        // P1: version-2 / version-5 values exist only with the switch on (renderableVersions).
        let (tone2, presence2, grain5) = try ProcessBump2.$testOverride.withValue(true) {
            (try BasicToneValues(contrast: 12, blacks: -30, version: 2), try PresenceValues(vibrance: 20, version: 2),
             try GrainValues(amount: 25, seed: GrainSeed.lightroomLike, version: 5))
        }
        for exposure in [ExposureValue.zero, .clamping(hundredths: 120)] {
            let error = caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(exposure: exposure, basicTone: tone2), to: Self.image) }
            #expect(error?.code == .resourceUnavailable && error?.safeDiagnostic == "the Basic tone kernel is unavailable", "EV \(exposure.hundredths)")
        }
        let presence = caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(presence: presence2), to: Self.image) }
        #expect(presence?.code == .resourceUnavailable && presence?.safeDiagnostic == DevelopGraph.colorKernelsUnavailable)
        let grain = caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(grain: grain5), to: Self.image) }
        #expect(grain?.code == .resourceUnavailable && grain?.safeDiagnostic == DevelopGraph.effectsKernelsUnavailable)
        // Version 1 still takes its own executors (without kernels: their own resourceUnavailable diagnostics).
        let tone1 = caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(basicTone: try BasicToneValues(contrast: 12, version: 1)), to: Self.image) }
        #expect(tone1?.code == .resourceUnavailable)
        let presence1 = caughtPhotoError { _ = try DevelopGraph.apply(DevelopValues(presence: try PresenceValues(vibrance: 20, version: 1)), to: Self.image) }
        #expect(presence1?.code == .resourceUnavailable && presence1?.safeDiagnostic == DevelopGraph.colorKernelsUnavailable)
        #expect(ProcessBump2.$testOverride.withValue(false) {
            caughtPhotoError { _ = try GrainValues(amount: 25, seed: GrainSeed.lightroomLike, version: 5) }?.code
        } == .invalidInput)
    }

    /// A 32×16 linear Rec.2020 test image with saturated, neutral and dark pixels (RGBA, alpha 1).
    static let varied: CIImage = {
        var rgba: [Float] = []
        for y in 0..<16 {
            for x in 0..<32 {
                let t = Float(x) / 31, u = Float(y) / 15
                rgba += [0.002 + 0.9 * t * t, 0.01 + 0.4 * u * (1 - t), 0.004 + 0.6 * (1 - u) * t, 1]
            }
        }
        return Pixels.image(rgba, width: 32, colorSpace: WorkingSpaces.linearRec2020)
    }()

    @Test("With the kernels, versions 2 / 5 render through the new executors: finite, and not the version-1 / version-4 render",
          .enabled(if: photoImagingMetallib != nil))
    func dispatchRenders() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        func render(_ values: DevelopValues) throws -> [Float] {
            let output = try DevelopGraph.apply(values, to: Self.varied, kernels: kernels)
            return Pixels.renderFloat(output, context: S04ExposureAndKernelTests.floatContext, width: 32, height: 16,
                                      colorSpace: WorkingSpaces.linearRec2020)
        }
        try ProcessBump2.$testOverride.withValue(true) {
            // Blacks only (Whites would need the analysis node's anchor), vibrance > 0 (VP-b⁺), grain 25/25/50.
            let pairs: [(String, DevelopValues, DevelopValues)] = [
                ("basicTone", DevelopValues(basicTone: try BasicToneValues(contrast: 12, blacks: -30, version: 1)),
                 DevelopValues(basicTone: try BasicToneValues(contrast: 12, blacks: -30, version: 2))),
                ("basicTone fused", DevelopValues(exposure: .clamping(hundredths: 40), basicTone: try BasicToneValues(blacks: -30, version: 1)),
                 DevelopValues(exposure: .clamping(hundredths: 40), basicTone: try BasicToneValues(blacks: -30, version: 2))),
                ("presence", DevelopValues(presence: try PresenceValues(saturation: 10, vibrance: 30, version: 1)),
                 DevelopValues(presence: try PresenceValues(saturation: 10, vibrance: 30, version: 2))),
                ("grain", DevelopValues(grain: try GrainValues(amount: 25, seed: GrainSeed.lightroomLike, version: 4)),
                 DevelopValues(grain: try GrainValues(amount: 25, seed: GrainSeed.lightroomLike, version: 5))),
            ]
            for (name, old, new) in pairs {
                let a = try render(old), b = try render(new)
                #expect(b.allSatisfy { $0.isFinite }, "\(name): version 2 / 5 output is finite")
                #expect(zip(a, b).contains { $0.bitPattern != $1.bitPattern }, "\(name): the new executor ran (not the old render)")
            }
            // Vibrance ≤ 0 at version 2 is version 1's maths byte for byte (D-V2 / PLAN §3.1).
            let negative1 = try render(DevelopValues(presence: try PresenceValues(saturation: 10, vibrance: -20, version: 1)))
            let negative2 = try render(DevelopValues(presence: try PresenceValues(saturation: 10, vibrance: -20, version: 2)))
            #expect(zip(negative1, negative2).allSatisfy { $0.bitPattern == $1.bitPattern })
        }
    }

    @Test("The process-bump-2 kernels load from the compiled library, each function at rgbHandoffFormat only",
          .enabled(if: photoImagingMetallib != nil))
    func kernelsLoad() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        #expect(kernels.presenceV2 != nil, "trPresenceV2 is missing from the compiled library (TRPresenceV2Kernels.ci.metal)")
        #expect(kernels.basicToneT10 != nil, "trBasicToneT10 is missing from the compiled library (TRToneT10Kernels.ci.metal)")
        #expect(kernels.grainV5 != nil, "grain v5's kernels are missing from the compiled library (TRGrainV5Kernels.ci.metal)")
        #expect(ProcessBump2.shipped && PhotoImagingKernels.kernelVersion == 10, "packet P5 set 10 with the switch")
        // ADR-143's guard sees the new loads, each with the one format rgbHandoffFormat.
        let loads = try ADR143HalfPrecisionTests.kernelLoads()
        for function in ["trPresenceV2", "trBasicToneT10", "trGrainApplyV5", "trGrainV5BlurH", "trGrainV5BlurV"] {
            let formats = loads.filter { $0.function == function }.map { ADR143HalfPrecisionTests.normalized($0.format) }
            #expect(formats == ["rgbHandoffFormat"], "\(function): \(formats)")
        }
    }
}
