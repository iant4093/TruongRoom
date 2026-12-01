import Foundation
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S23c application rules that need no catalog: the relink identity rule (name, pixel size and capture
/// time to the second, and the camera model where both sides have one; anything else asks, unticked —
/// batch B1-I follow-up round 2, orchestrator decision 1) and its report, the full-history settings the
/// planner keeps (only readable steps, by position), the kept preview level, the media paths built
/// from untrusted catalog values, and the import options' compatibility with S23b-era intents.
@Suite("S23c relink check and planner rules")
struct S23cRelinkCheckTests {
    static func original(
        width: Int = 6960, height: Int = 4640, name: String = "IMG_0001.CR3", captureTime: Int64? = S23cRelinkCheckTests.lightroomTime, cameraModel: String? = nil
    ) -> LightroomOfflineOriginal {
        LightroomOfflineOriginal(assetID: AssetID(), rootRowID: LightroomRootRowID(), relativePath: "2026/\(name)", fileName: name, width: width,
                                 height: height, liveVariants: 1, captureTime: captureTime, cameraModel: cameraModel)
    }

    /// Lightroom's `captureTime` text (an offset in it is ignored) and the file's EXIF time, both floating local.
    static let lightroomTime = LightroomCaptureTime.milliseconds("2026-01-02T03:04:05.67+09:00")
    static let fileTime = FloatingCaptureTime.parse(dateTimeOriginal: "2026:01:02 03:04:05", subsecond: "12")

    static func found(
        _ path: String = "2026/IMG_0001.CR3", width: Int? = 6960, height: Int? = 4640, captureTime: Int64? = S23cRelinkCheckTests.fileTime, camera: String? = nil
    ) -> LightroomRelinkFoundFacts {
        LightroomRelinkFoundFacts(relativePath: path, width: width, height: height, captureTime: captureTime, cameraModel: camera)
    }

    static func candidate(_ original: LightroomOfflineOriginal, _ found: LightroomRelinkFoundFacts) throws -> LightroomRelinkCandidate {
        let evidence = LightroomRelinkIdentity.evidence(for: original, found: found)
        let file = LightroomOnlineOriginal(
            rootID: SourceRootID(), relativePath: found.relativePath, byteLength: 4096, modificationNanoseconds: 1, volumeUUID: nil,
            locationKey: try SHA256Digest(bytes: [UInt8](repeating: 1, count: 32)), sourceHash: try SHA256Digest(bytes: [UInt8](repeating: 2, count: 32))
        )
        return LightroomRelinkCandidate(
            original: original, check: evidence.check, evidence: evidence, found: file, metadataJSON: nil, foundWidth: found.width,
            foundHeight: found.height, foundCaptureTime: found.captureTime, foundCameraModel: found.cameraModel, predictedMerge: nil, predictedMergeFileName: nil
        )
    }

    @Test("identity: name, pixel size (either orientation) and capture time to the second all match → bound without asking")
    func identityProven() throws {
        let lightroom = try #require(Self.lightroomTime)
        let file = try #require(Self.fileTime)
        #expect(lightroom != file && LightroomRelinkIdentity.wholeSeconds(lightroom) == LightroomRelinkIdentity.wholeSeconds(file),
                "Lightroom's .67 and the file's .12 are the same second; Lightroom's +09:00 is ignored (both floating local)")
        let original = Self.original()
        let evidence = LightroomRelinkIdentity.evidence(for: original, found: Self.found("2026/img_0001.cr3", width: 4640, height: 6960))
        #expect(evidence.isProven && evidence.check == .matches && evidence.captureTime == .match && evidence.camera == .notCompared,
                "case and the order of the sides are not a mismatch; no camera on the Lightroom side → not compared")
        #expect(LightroomRelinkIdentity.decidedBy(evidence, confirmedByUser: false) == .automatic)
        #expect(LightroomRelinkIdentity.decidedBy(evidence, confirmedByUser: true) == .automatic, "a tick never turns a proven match into a confirmation")
        #expect(LightroomRelinkText.decision(.automatic, evidence: evidence) == "matched automatically: name, pixel size and capture time (camera model not compared)")
        // Applied without a tick, and the window item says nobody had to confirm it.
        let candidate = try Self.candidate(original, Self.found())
        #expect(LightroomRelinkText.confirmationLines(candidate).isEmpty)
        #expect(LightroomRelinkCoordinator.isApplied(candidate, confirmed: []))
        let foundFile = try #require(candidate.found)
        let item = LightroomRelinkCoordinator.item(for: candidate, file: foundFile, confirmed: [original.assetID])
        #expect(!item.confirmedMismatch && item.foundCaptureTime == Self.fileTime && item.foundFacts == Self.found())
        // Camera: equal (case, spaces) where both sides have one is part of the proof.
        let both = LightroomRelinkIdentity.evidence(for: Self.original(cameraModel: "Canon EOS R7"), found: Self.found(camera: " canon eos r7 "))
        #expect(both.camera == .match && both.isProven)
        #expect(LightroomRelinkText.decision(.automatic, evidence: both) == "matched automatically: name, pixel size, capture time and camera model")
        let oneSide = LightroomRelinkIdentity.evidence(for: Self.original(), found: Self.found(camera: "Canon EOS R7"))
        #expect(oneSide.camera == .notCompared && oneSide.isProven)
    }

    @Test("identity: a capture time that differs by any amount, even one second, is not bound silently; whole hours get their own wording")
    func identityCaptureTimeDiffers() throws {
        let lightroom = try #require(Self.lightroomTime)
        let original = Self.original()
        // One second apart: needs confirmation, unticked, not applied.
        let fileTime = try #require(Self.fileTime)
        let second = try Self.candidate(original, Self.found(captureTime: fileTime + 1000))
        #expect(second.check == .captureTimeDiffers && second.check.needsConfirmation && second.evidence?.wholeHourShift == nil)
        #expect(!LightroomRelinkCoordinator.isApplied(second, confirmed: []))
        #expect(LightroomRelinkText.confirmationLines(second) == ["Capture time: Lightroom 2026-01-02 03:04:05; this file 2026-01-02 03:04:06, 1 second later."])
        // Exactly two hours earlier (a time-zone change): shown as such, still unticked and not applied.
        let shifted = try Self.candidate(original, Self.found(captureTime: lightroom - 2 * 3_600_000))
        let shiftedEvidence = try #require(shifted.evidence)
        #expect(shifted.check == .captureTimeDiffers && shiftedEvidence.wholeHourShift == -2 && shiftedEvidence.captureDifferenceSeconds == -7200)
        #expect(!LightroomRelinkCoordinator.isApplied(shifted, confirmed: []))
        #expect(LightroomRelinkText.confirmationLines(shifted) == [
            "Capture time: Lightroom 2026-01-02 03:04:05; this file 2026-01-02 01:04:05, exactly 2 hours earlier (usually a time-zone or camera-clock change).",
        ])
        // Ticked: applied, the window item carries the confirmation, and the report names what differed.
        #expect(LightroomRelinkCoordinator.isApplied(shifted, confirmed: [original.assetID]))
        let shiftedFile = try #require(shifted.found)
        let item = LightroomRelinkCoordinator.item(for: shifted, file: shiftedFile, confirmed: [original.assetID])
        #expect(item.confirmedMismatch)
        #expect(LightroomRelinkIdentity.decidedBy(shiftedEvidence, confirmedByUser: true) == .user)
        #expect(LightroomRelinkText.decision(.user, evidence: shiftedEvidence) == "confirmed by you: capture time differs by exactly 2 hours")
        // 27 hours is wider than any two time zones: an ordinary difference.
        let day = LightroomRelinkIdentity.evidence(for: original, found: Self.found(captureTime: lightroom + 27 * 3_600_000))
        #expect(day.wholeHourShift == nil && LightroomRelinkText.unprovenFacts(day) == ["capture time differs by 1 day 3 hours"])
        // Seconds are whole seconds rounded down, before 1970 too.
        #expect(LightroomRelinkIdentity.wholeSeconds(-1) == -1 && LightroomRelinkIdentity.wholeSeconds(-1000) == -1 && LightroomRelinkIdentity.wholeSeconds(999) == 0)
    }

    @Test("identity: a capture time missing on either side, a camera that differs, another name or size each need the user's tick")
    func identityNeedsConfirmation() throws {
        let original = Self.original()
        let noFileTime = LightroomRelinkIdentity.evidence(for: original, found: Self.found(captureTime: nil))
        #expect(noFileTime.captureTime == .missingInFile && noFileTime.check == .captureTimeUnknown && !noFileTime.isProven)
        #expect(LightroomRelinkText.captureTimeLine(noFileTime) == "Capture time: Lightroom 2026-01-02 03:04:05; this file records none.")
        let noCatalogTime = LightroomRelinkIdentity.evidence(for: Self.original(captureTime: nil), found: Self.found())
        #expect(noCatalogTime.captureTime == .missingInCatalog && noCatalogTime.check == .captureTimeUnknown)
        let neither = LightroomRelinkIdentity.evidence(for: Self.original(captureTime: nil), found: Self.found(captureTime: nil))
        #expect(neither.captureTime == .missingInBoth && LightroomRelinkText.unprovenFacts(neither) == ["no capture time on either side"])
        let camera = LightroomRelinkIdentity.evidence(for: Self.original(cameraModel: "Canon EOS R7"), found: Self.found(camera: "Canon EOS R10"))
        #expect(camera.camera == .differs && camera.check == .cameraDiffers && !camera.isProven)
        let name = LightroomRelinkIdentity.evidence(for: original, found: Self.found("IMG_0002.CR3"))
        #expect(name.check == .nameDiffers)
        let size = LightroomRelinkIdentity.evidence(for: original, found: Self.found(width: 64, height: 48))
        #expect(size.check == .dimensionsDiffer)
        let unreadable = LightroomRelinkIdentity.evidence(for: original, found: Self.found(width: nil, height: nil))
        #expect(unreadable.check == .dimensionsUnknown)
        // Several facts: the review lists each, in the rule's order; the check is the first one.
        let several = try Self.candidate(original, Self.found("IMG_0002.CR3", width: 64, height: 48, captureTime: nil))
        #expect(several.check == .nameDiffers && LightroomRelinkText.confirmationLines(several).count == 3)
        let severalEvidence = try #require(several.evidence)
        #expect(LightroomRelinkText.decision(.notConfirmed, evidence: severalEvidence) == "not confirmed: name differs; pixel size differs; no capture time in the file")
        for check in [LightroomRelinkCheck.captureTimeDiffers, .captureTimeUnknown, .cameraDiffers, .nameDiffers, .dimensionsDiffer, .dimensionsUnknown] {
            #expect(check.needsConfirmation && check.isRelinkable)
        }
        #expect(!LightroomRelinkCheck.notFound.isRelinkable && !LightroomRelinkCheck.locationTaken.isRelinkable && LightroomRelinkCheck.matches.isRelinkable)
        #expect(!LightroomRelinkCheck.matches.needsConfirmation)
        // Each unticked candidate is in the plan's confirmation list; the review applies none of them.
        let plan = LightroomRelinkPlan(scope: .root(LightroomRootRowID()), root: LightroomRelinkRoot(sourceRootID: SourceRootID(), bookmark: Data([1]),
                                                                                                   volumeUUID: nil, displayName: "Located"),
                                       candidates: [several, try Self.candidate(original, Self.found())])
        #expect(plan.needingConfirmation.map(\.original.assetID) == [original.assetID] && plan.count(.matches) == 1)
    }

    @Test("report: how each binding was decided, the merge's collapsed history, and a candidate that could not be relinked")
    func reportLines() throws {
        let original = Self.original()
        let proven = LightroomRelinkIdentity.evidence(for: original, found: Self.found())
        let merged = LightroomRelinkReportLine(assetID: original.assetID, fileName: original.fileName, outcome: .merged, evidence: proven,
                                               decidedBy: .automatic, mergedIntoFileName: "IMG_9000.CR3", historySteps: 3, editsKept: true, stackNotKept: 1)
        #expect(LightroomRelinkText.reportLine(merged) == "added as a new version of IMG_9000.CR3 · matched automatically: name, pixel size and capture "
            + "time (camera model not compared) · its 3 history steps made before the relink are collapsed into one step, “Edits made before relink "
            + "(merged)” · its stack is full (500 photos), so the new version is not stacked")
        let one = LightroomRelinkReportLine(assetID: original.assetID, fileName: original.fileName, outcome: .merged, evidence: proven, decidedBy: .automatic,
                                            historySteps: 1, editsKept: true)
        #expect(LightroomRelinkText.reportLine(one).hasSuffix("its edit made before the relink is kept as the step “Edits made before relink (merged)”"))
        let undone = LightroomRelinkReportLine(assetID: original.assetID, fileName: original.fileName, outcome: .merged, evidence: proven, decidedBy: .automatic,
                                               historySteps: 2, editsKept: false)
        #expect(LightroomRelinkText.reportLine(undone).hasSuffix("its 2 history steps made before the relink are not listed again (the photo was back at its imported settings)"))
        // A file that is another photo's changed original: left offline, and no decision is named.
        var taken = try Self.candidate(original, Self.found())
        taken = LightroomRelinkCandidate(original: taken.original, check: .locationTaken, evidence: taken.evidence, found: taken.found, metadataJSON: nil,
                                         foundWidth: 6960, foundHeight: 4640, predictedMerge: nil, predictedMergeFileName: nil)
        let left = LightroomRelinkCoordinator.reportLine(taken, outcome: .notApplied, confirmed: [])
        #expect(left.decidedBy == nil && LightroomRelinkText.reportLine(left) == "left offline")
        // An unticked candidate that needed confirmation: left offline, "not confirmed" with the facts.
        let unticked = try Self.candidate(original, Self.found(captureTime: nil))
        let line = LightroomRelinkCoordinator.reportLine(unticked, outcome: .notApplied, confirmed: [])
        #expect(LightroomRelinkText.reportLine(line) == "left offline · not confirmed: no capture time in the file")
        var summary = LightroomRelinkSummary()
        summary.report = [merged, line, LightroomRelinkReportLine(assetID: AssetID(), fileName: "B.CR3", outcome: .relinked, evidence: proven, decidedBy: .user)]
        #expect(summary.automatic == 1 && summary.confirmedByUser == 1)
    }

    @Test("full history: the framed settings of readable steps only, by their position")
    func historySettings() throws {
        let digest = try SHA256Digest(bytes: [UInt8](repeating: 7, count: 32))
        let steps = [
            LightroomHistoryStepRecord(name: "Import", dateCreated: 1, settingsSHA256: digest, failureKind: nil, framedSettings: [0, 0, 0, 1, 9, 9],
                                       decodedLength: 1),
            LightroomHistoryStepRecord(name: "Corrupt", dateCreated: 2, settingsSHA256: nil, failureKind: "integrity"),
            LightroomHistoryStepRecord(name: "Exposure", dateCreated: 3, settingsSHA256: digest, failureKind: nil),
            LightroomHistoryStepRecord(name: "Crop", dateCreated: 4, settingsSHA256: digest, failureKind: nil, framedSettings: [0, 0, 0, 2, 8, 8],
                                       decodedLength: 2),
        ]
        let record = LightroomPhotoImportRecord(
            id: 1, globalID: "G", masterID: nil, masterGlobalID: nil, copyName: nil, file: nil, fileFormat: "RAW", captureTime: nil, orientation: "AB",
            width: 10, height: 10, rating: nil, pick: nil, colorLabel: nil, develop: .absent, keywordIDs: [], memberships: [], caption: nil, copyright: nil,
            hasGPS: false, metadataPacket: .absent, snapshots: [], history: steps
        )
        let kept = LightroomImportPlanner.historySettings(of: record)
        #expect(kept.map(\.position) == [0, 3] && kept.map(\.decodedLength) == [1, 2])
    }

    @Test("the kept preview level: the largest not above 1024 px, else the smallest; never over 4096")
    func preferredLevel() {
        func entry(_ sides: [Int]) -> LightroomPreviewEntryRecord {
            LightroomPreviewEntryRecord(imageID: 1, uuid: "020FB1FE-64AF-4AE1-922D-4102B993C668", digest: String(repeating: "a", count: 32), orientation: "AB",
                                        levels: sides.enumerated().map { .init(level: $0.offset + 1, longDimension: $0.element, width: $0.element, height: $0.element) })
        }
        #expect(entry([320, 855, 1710, 3420]).preferredLevel()?.longDimension == 855)
        #expect(entry([1710, 3420]).preferredLevel()?.longDimension == 1710)
        #expect(entry([5000]).preferredLevel() == nil)
        #expect(entry([]).preferredLevel() == nil)
    }

    @Test("media paths from untrusted values: validated components only")
    func paths() {
        let uuid = "020FB1FE-64AF-4AE1-922D-4102B993C668"
        let digest = "61022a0b3ef2387d172397832743d8eb"
        #expect(LightroomMediaPaths.previewLevelPath(uuid: uuid, digest: digest, longDimension: 320) == "0/020F/\(uuid)-\(digest)_320")
        #expect(LightroomMediaPaths.smartPreviewPath(uuid: uuid) == "0/020F/\(uuid).dng")
        #expect(LightroomMediaPaths.previewLevelPath(uuid: "../../etc/passwd-0000-0000-0000-000000", digest: digest, longDimension: 320) == nil)
        #expect(LightroomMediaPaths.previewLevelPath(uuid: uuid, digest: "61022a0b3ef2387d172397832743d8e/", longDimension: 320) == nil)
        #expect(LightroomMediaPaths.previewLevelPath(uuid: uuid, digest: digest, longDimension: 0) == nil)
        #expect(LightroomMediaPaths.smartPreviewPath(uuid: "FILE-101") == nil, "a non-UUID file id names no file")
        #expect(LightroomMediaPaths.previewsFolderName(catalogFileName: "SampleCatalog.lrcat") == "SampleCatalog Previews.lrdata")
        #expect(LightroomMediaPaths.smartPreviewsFolderName(catalogFileName: "Relink.lrcat") == "Relink Smart Previews.lrdata")
        #expect(LightroomMediaPaths.previewsFolderName(catalogFileName: "../x.lrcat") == nil)
        #expect(LightroomMediaPaths.previewsFolderName(catalogFileName: "notes.txt") == nil)
    }

    @Test("options: an S23b-era intent (no keepLightroomMedia) reads as keeping nothing; a new one records both options")
    func optionsCompatibility() throws {
        let old = Data(#"{"historyMode":"namesAndDates","labelMapping":[],"roots":[]}"#.utf8)
        let decoded = try JSONDecoder().decode(LightroomImportOptions.self, from: old)
        #expect(!decoded.keepLightroomMedia && decoded.historyMode == .namesAndDates)
        let new = LightroomImportOptions(roots: [], labelMapping: [], historyMode: .full)
        let encoded = try CanonicalJSON.encode(new)
        // Follow-up round 2 (item 3): `roots` is no longer encoded (the per-root decisions are lightroom_roots rows and the
        // intent's root-plan seal); an old intent that holds it still decodes (above).
        #expect(String(decoding: encoded, as: UTF8.self) == #"{"historyMode":"full","keepLightroomMedia":true,"labelMapping":[]}"#)
        #expect(try JSONDecoder().decode(LightroomImportOptions.self, from: encoded) == new)
    }

    @Test("labels: the merge op and the Remove Imported Photos undo step name what they do")
    func labels() {
        #expect(LightroomRelinkLabels.mergeOp(count: 1) == "Merge 1 relinked Lightroom photo")
        #expect(LightroomRelinkLabels.removeImported(count: 3, catalogFileName: "Synthetic.lrcat") == "Remove 3 photos imported from “Synthetic.lrcat”")
        #expect(LightroomOfflinePresentation(preview: nil, hasSmartPreview: true).badge == "Offline (Lightroom) · Smart Preview")
    }
}
