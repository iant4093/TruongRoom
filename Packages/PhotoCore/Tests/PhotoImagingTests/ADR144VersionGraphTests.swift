import CoreImage
import Foundation
@_spi(Testing) import PhotoDomain
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-144 packet P1 (A-U3, imaging half; PLAN §4): `DevelopGraph.preflight` refuses a `basicTone`/`presence` version 2
/// or `grain` version 5 node while ``ProcessBump2`` is off (as for Dehaze: `unsupportedOperation`, never rendered as
/// another version), and lets it through with the switch on when the library has the optional kernel; version-1 / 4
/// nodes are unchanged. Auto Tone (ruling Q5, D-W2): the solver is unchanged and models version 1's Whites/Blacks; its
/// values do not depend on the switch, and only the recorded version of a new operation follows it.
@Suite("ADR-144 graph: preflight version refusals and kernel checks; Auto Tone versions")
struct ADR144VersionGraphTests {
    static func values() throws -> (on: DevelopValues, v1: DevelopValues) {
        let on = try ProcessBump2.$testOverride.withValue(true) {
            DevelopValues(basicTone: try BasicToneValues(contrast: 12, whites: 30, blacks: -30, version: 2),
                          presence: try PresenceValues(saturation: 10, vibrance: 30, version: 2),
                          grain: try GrainValues(amount: 15, size: 18, roughness: 36, seed: GrainSeed.lightroomLike, version: 5))
        }
        let v1 = DevelopValues(basicTone: try BasicToneValues(contrast: 12, whites: 30, blacks: -30, version: 1),
                               presence: try PresenceValues(saturation: 10, vibrance: 30, version: 1),
                               grain: try GrainValues(amount: 15, size: 18, roughness: 36, seed: GrainSeed.lightroomLike, version: 4))
        return (on, v1)
    }

    @Test("Preflight: versions 2 / 5 are refused while the switch is off, pass with it on (kernels present); versions 1 / 4 pass in both",
          .enabled(if: photoImagingMetallib != nil))
    func preflightVersions() throws {
        let kernels = try PhotoImagingKernels(metallibURL: try #require(photoImagingMetallib))
        #expect(kernels.basicToneT10 != nil && kernels.presenceV2 != nil && kernels.grainV5 != nil, "the scaffold's kernels load")
        let (on, v1) = try Self.values()
        let single: [(String, DevelopValues)] = [
            ("basicTone", DevelopValues(basicTone: on.basicTone)), ("presence", DevelopValues(presence: on.presence)),
            ("grain", DevelopValues(grain: on.grain)),
        ]
        try ProcessBump2.$testOverride.withValue(false) {
            for (operation, values) in single {
                let error = caughtPhotoError { try DevelopGraph.preflight(values, kernels: kernels) }
                let version = operation == "grain" ? 5 : 2
                #expect(error?.code == .unsupportedOperation, "\(operation)")
                #expect(error?.safeDiagnostic == "operation \(operation) version \(version) is not available in this build", "\(operation)")
            }
            try DevelopGraph.preflight(v1, kernels: kernels)
        }
        try ProcessBump2.$testOverride.withValue(true) {
            try DevelopGraph.preflight(on, kernels: kernels)
            try DevelopGraph.preflight(v1, kernels: kernels)
        }
        // Stored values without a node (grain at amount 0 / identity) are never refused for their version.
        let inert = try ProcessBump2.$testOverride.withValue(true) {
            DevelopValues(grain: try GrainValues(amount: 0, size: 40, seed: GrainSeed.lightroomLike, version: 5))
        }
        try ProcessBump2.$testOverride.withValue(false) { try DevelopGraph.preflight(inert, kernels: kernels) }
    }

    @Test("Preflight without kernels: the existing resourceUnavailable refusals come first, unchanged")
    func preflightWithoutKernels() throws {
        let (on, v1) = try Self.values()
        for values in [on, v1] {
            let error = ProcessBump2.$testOverride.withValue(true) { caughtPhotoError { try DevelopGraph.preflight(values, kernels: nil) } }
            #expect(error?.code == .resourceUnavailable)
        }
    }

    @Test("Version-1 values compile to the same nodes in both states of the switch (compile identity)")
    func compileIdentity() throws {
        let (_, v1) = try Self.values()
        let off = ProcessBump2.$testOverride.withValue(false) { DevelopGraph.nodes(v1) }
        let on = ProcessBump2.$testOverride.withValue(true) { DevelopGraph.nodes(v1) }
        #expect(off == on && off.contains(.basicTone(v1.basicTone)) && off.contains(.presence(v1.presence)) && off.contains(.grain(v1.grain)))
    }

    @Test("Auto Tone: the solver's numbers do not depend on the switch; the result records a new operation's version")
    func autoToneVersions() {
        let analysis = S09Synthetic.analysis(rgb: S09Synthetic.logRamp(count: 1024, from: -8, to: 2), width: 1024, height: 1)
        let off = ProcessBump2.$testOverride.withValue(false) { AutoToneSolver.solve(analysis) }
        let on = ProcessBump2.$testOverride.withValue(true) { AutoToneSolver.solve(analysis) }
        #expect(off.tone.version == 1 && on.tone.version == 2)
        #expect(ToneField.allCases.allSatisfy { off.tone[$0] == on.tone[$0] } && off.exposure == on.exposure && off.report == on.report,
                "Auto Tone targets use v1 Whites/Blacks maths in both states (D-W2)")
        // Applied to a photo with a version-1 basicTone, the version is kept (ruling Q5).
        let kept = ProcessBump2.$testOverride.withValue(true) {
            on.keepingVersion(of: (try? BasicToneValues(contrast: 20, version: 1)) ?? .identity)
        }
        #expect(kept.tone.version == 1 && ToneField.allCases.allSatisfy { kept.tone[$0] == on.tone[$0] })
    }
}
