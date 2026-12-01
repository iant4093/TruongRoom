import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging
import PhotoParsers
import Testing

/// ADR-115 area review B1-B/B1-C, finding F2: a lens with two Lensfun calibrations (the same
/// `maker|model` twice) must keep the entry the user chose, through Assign Lens, re-resolution
/// (aperture, focal length, Update) and a lens rule. Before the fix both Assign Lens rows had one
/// ID, the `#2` ID found nothing, and re-resolution always returned to the first entry.
@Suite("B1 review F2: duplicated Lensfun entries")
struct B1ReviewDuplicateLensEntryTests {
    static let duplicate = "<lensdatabase><lens><maker>Testlens</maker><model>Testlens 20-60mm F2.8 Q</model><mount>Testmount Q</mount><cropfactor>1.0</cropfactor>"
        + "<calibration><distortion model=\"poly3\" focal=\"20\" k1=\"0.01\"/><distortion model=\"poly3\" focal=\"60\" k1=\"0.02\"/></calibration></lens></lensdatabase>"

    @Test("Keys: the first entry keeps `maker|model`; the n-th is `maker|model#n`, and the key finds exactly that entry again")
    func keys() throws {
        let loaded = try S17Lens.synthetic(extraXML: [Self.duplicate])
        let entries = loaded.database.lenses.filter { LensProfileResolver.lensfunKey($0) == "Testlens|Testlens 20-60mm F2.8 Q" }
        try #require(entries.count == 2)
        #expect(LensProfileResolver.lensfunEntry(entries[0], in: loaded.database) == 1)
        #expect(LensProfileResolver.lensfunEntry(entries[1], in: loaded.database) == 2)
        #expect(LensProfileResolver.lensfunKey(entries[0], entry: 1) == "Testlens|Testlens 20-60mm F2.8 Q")
        #expect(LensProfileResolver.lensfunKey(entries[1], entry: 2) == "Testlens|Testlens 20-60mm F2.8 Q#2")
        let first = try #require(LensProfileResolver.lensfunLens(forKey: "Testlens|Testlens 20-60mm F2.8 Q", in: loaded.database))
        let second = try #require(LensProfileResolver.lensfunLens(forKey: "Testlens|Testlens 20-60mm F2.8 Q#2", in: loaded.database))
        #expect(first.lens == entries[0] && first.entry == 1)
        #expect(second.lens == entries[1] && second.entry == 2 && second.lens.cropFactor == 1.0)
        #expect(LensProfileResolver.lensfunLens(forKey: "Testlens|Testlens 20-60mm F2.8 Q#3", in: loaded.database) == nil, "no third entry")
        #expect(LensProfileResolver.splitLensfunKey("Testlens|Testlens 20-60mm F2.8 Q#+2").entry == 1, "only plain ASCII digits name an entry")
        #expect(LensProfileResolver.splitLensfunKey("Testlens|Testlens 20-60mm F2.8 Q#1").entry == 1)

        // The assignment of the second entry stores its own key and calibration.
        let assignment = try #require(LensProfileResolver.lensfunAssignment(
            lens: entries[1], entry: 2, mountRelation: .native, sourceVersion: loaded.source.version, imageCrop: 1.6, orientation: .up,
            shot: LensProfileResolver.Shot(focal: 40, focalSource: .exif, fNumber: 4, apertureSource: .exif), selection: .auto
        ))
        #expect(assignment.profile.key == "Testlens|Testlens 20-60mm F2.8 Q#2" && assignment.profile.calibCrop == 1.0)
        // The status's qualification lookup uses the names without the entry number.
        let names = LensCorrectionStatusBuilder.makerAndModel(assignment.profile)
        #expect(names.maker == "Testlens" && names.model == "Testlens 20-60mm F2.8 Q")
    }

    @Test("Matcher: the candidate IDs of the two entries carry the entry number, so each names its own database entry")
    func matcherIDs() throws {
        let loaded = try S17Lens.synthetic(extraXML: [Self.duplicate])
        let shot = LensShotIdentity(cameraMake: "Testmaker", cameraModel: "Testmaker Q1", lensModel: "Testlens 20-60mm F2.8 Q", focalLength: 35,
                                    fNumber: 4, imageWidth: 6000, imageHeight: 4000)
        let match = LensMatcher.match(shot: shot, loaded: loaded)
        let ids = match.outcome.candidates.map(\.id)
        #expect(ids == ["lensfun-test|Testlens|Testlens 20-60mm F2.8 Q|Testmount Q", "lensfun-test|Testlens|Testlens 20-60mm F2.8 Q|Testmount Q#2"])
        #expect(match.lenses[ids[1]]?.cropFactor == 1.0 && match.lenses[ids[0]]?.cropFactor == 1.6)
    }

    static func r7(_ lens: String, focal: Double = 24, aperture: Double = 4) -> LensShotIdentity {
        LensShotIdentity(cameraMake: "Canon", cameraModel: "Canon EOS R7", lensModel: lens, focalLength: focal, fNumber: aperture,
                         imageWidth: 6960, imageHeight: 4640)
    }

    @Test("Pinned database: Assign Lens on the RF 24mm F1.8 Macro (two calibrations) offers two rows, applies the chosen one, and keeps it on re-resolution",
          .enabled(if: S17Lens.pinnedFolder != nil, "needs the pinned database: Scripts/fetch-lens-database.sh (NOT RUN otherwise)"))
    func assignDuplicate() async throws {
        let resources = try S17Lens.bundleLikeResources()
        defer { try? FileManager.default.removeItem(at: resources) }
        let provider = LensProfileProvider(resources: resources)
        let name = "Canon RF 24mm F1.8 MACRO IS STM"
        let shot = Self.r7(name)
        let options = await provider.assignOptions(for: shot, search: "RF 24mm F1.8 MACRO", includeOtherMounts: false, limit: 200)
            .filter { $0.candidate.model == name }
        try #require(options.count == 2, "both calibrations are offered: \(options.map(\.id))")
        #expect(Set(options.map(\.id)).count == 2, "each row has its own ID")
        let crops = options.map(\.candidate.calibrationCrop)
        #expect(crops == [1.613, 1.0], "database order: \(crops)")

        for (index, option) in options.enumerated() {
            let result = await provider.assignment(for: LensAssignmentRequest(
                shot: shot, orientation: .up, mode: .candidate(id: option.id, focalMM: nil, fNumber: nil, distanceM: nil)
            ))
            guard case .assigned(let assignment, let step) = result else {
                Issue.record("row \(index + 1): \(result)")
                continue
            }
            #expect(step == .assign)
            #expect(assignment.profile.calibCrop == option.candidate.calibrationCrop, "row \(index + 1) applies its own calibration")
            #expect(assignment.profile.key == "Canon|\(name)" + (index == 0 ? "" : "#2"))

            // Re-resolution at another aperture and an Update keep the same entry.
            let values = LensProfileValues.identity.with(assignment, enable: true)
            for mode in [LensAssignmentMode.reresolve(values, fNumber: 8, focalMM: nil), .reresolve(values, fNumber: nil, focalMM: nil)] {
                let again = await provider.assignment(for: LensAssignmentRequest(shot: shot, orientation: .up, mode: mode))
                guard case .assigned(let resolved, _) = again else {
                    Issue.record("re-resolve row \(index + 1): \(again)")
                    continue
                }
                #expect(resolved.profile == assignment.profile, "row \(index + 1) is kept")
                // Distortion depends on the focal length only, so it is that entry's at 24 mm.
                #expect(resolved.resolved?.distortion == assignment.resolved?.distortion)
            }
        }
        // The two entries resolve to different distortion terms (the choice matters).
        var terms: [LensDistortionTerms?] = []
        for option in options {
            if case .assigned(let assignment, _) = await provider.assignment(for: LensAssignmentRequest(
                shot: shot, orientation: .up, mode: .candidate(id: option.id, focalMM: nil, fNumber: nil, distanceM: nil)
            )) { terms.append(assignment.resolved?.distortion) }
        }
        #expect(terms.count == 2 && terms[0] != terms[1])
    }
}
