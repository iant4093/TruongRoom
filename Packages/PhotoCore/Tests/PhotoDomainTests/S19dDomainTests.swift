import Foundation
import PhotoDomain
import Testing

/// S19d Domain values (S19 brief sections 5.1, 5.3–5.6; WF-18/19/20; ADR-037, ADR-048): folder
/// layouts, the rename at import (S21d's engine, version 1), the second-copy folder, the frozen
/// intent version 2, RAW + companion pairing and the Synchronize Folder diff.
@Suite("S19d domain: layouts, rename, second copy, intent v2, pairing, folder sync diff")
struct S19dDomainTests {
    /// 2026-06-21 10:23:43 floating local.
    static let time: Int64 = 1_782_037_423_000

    static func template(_ segments: [FilenameTemplate.Segment]) throws -> FilenameTemplate {
        try FilenameTemplate(version: FilenameTemplate.importVersion, segments: segments)
    }

    // MARK: Layouts

    @Test("D1 layouts: YYYY/YYYY-MM-DD (default), YYYY-MM-DD, one folder, source folders; undated without a date")
    func layouts() {
        #expect(CopyLayout.byCaptureDate.relativePath(fileName: "a.CR3", captureTime: Self.time) == "2026/2026-06-21/a.CR3")
        #expect(CopyLayout.byCaptureDateFlat.relativePath(fileName: "a.CR3", captureTime: Self.time, sourceRelativePath: "x/a.CR3", singleFolderName: nil)
                == "2026-06-21/a.CR3")
        #expect(CopyLayout.byCaptureDateFlat.relativePath(fileName: "a.CR3", captureTime: nil, sourceRelativePath: "a.CR3", singleFolderName: nil)
                == "undated/a.CR3")
        #expect(CopyLayout.singleFolder.relativePath(fileName: "a.CR3", captureTime: Self.time, sourceRelativePath: "x/a.CR3", singleFolderName: "Trip")
                == "Trip/a.CR3")
        #expect(CopyLayout.keepSourceFolders.relativePath(fileName: "b.CR3", captureTime: Self.time, sourceRelativePath: "DCIM/100CANON/a.CR3",
                                                          singleFolderName: nil) == "DCIM/100CANON/b.CR3")
        #expect(CopyLayout.keepSourceFolders.relativePath(fileName: "a.CR3", captureTime: nil, sourceRelativePath: "a.CR3", singleFolderName: nil) == "a.CR3")
        // S03's spelling is unchanged.
        #expect(CopyLayout.byCaptureDate.relativePath(fileName: "IMG_1.CR3", captureTime: nil) == "undated/IMG_1.CR3")
    }

    @Test("Folder names: NFC, trimmed; refused when empty, dot-leading, with / : or a control character, or over 255 bytes")
    func folderNames() {
        #expect(ImportFolderName.normalized("  Trip  ") == "Trip")
        #expect(ImportFolderName.normalized("Cafe\u{0301}") == "Caf\u{00E9}")
        for bad in ["", "  ", ".hidden", "..", "a/b", "a:b", "a\u{0007}b", String(repeating: "é", count: 200)] {
            #expect(ImportFolderName.normalized(bad) == nil, "\(bad.prefix(10))")
        }
    }

    // MARK: Rename

    @Test("D1 rename: the S21d engine at version 1; original extension kept as written; -2 on a collision; empty stem refused")
    func rename() throws {
        let dated = try Self.template([.token(.date(.yearMonthDay)), .literal("-"), .token(.originalNumber)])
        #expect(try ImportRenamePlanner.fileName(template: dated, originalFileName: "IMG_0042.CR3", captureTime: Self.time, camera: nil, custom: nil,
                                                 sequenceIndex: 0, start: 1, attempt: 1).get() == "20260621-0042.CR3")
        #expect(try ImportRenamePlanner.fileName(template: dated, originalFileName: "IMG_0042.cr3", captureTime: Self.time, camera: nil, custom: nil,
                                                 sequenceIndex: 0, start: 1, attempt: 2).get() == "20260621-0042-2.cr3")
        #expect(try ImportRenamePlanner.fileName(template: dated, originalFileName: "IMG_0042.CR3", captureTime: nil, camera: nil, custom: nil,
                                                 sequenceIndex: 0, start: 1, attempt: 1).get() == "undated-0042.CR3")
        let sequence = try Self.template([.token(.custom), .literal("-"), .token(.sequence(digits: 4, start: nil))])
        #expect(try ImportRenamePlanner.fileName(template: sequence, originalFileName: "a.JPG", captureTime: nil, camera: nil, custom: "Kyoto",
                                                 sequenceIndex: 6, start: 10, attempt: 1).get() == "Kyoto-0016.JPG")
        // A value with / or : is sanitized; NFC output.
        let camera = try Self.template([.token(.camera)])
        #expect(try ImportRenamePlanner.fileName(template: camera, originalFileName: "x.CR3", captureTime: nil, camera: "R7/a:b", custom: nil,
                                                 sequenceIndex: 0, start: 1, attempt: 1).get() == "R7_a_b.CR3")
        // Nothing to name the file with: refused, never replaced.
        let custom = try Self.template([.token(.custom)])
        #expect(ImportRenamePlanner.fileName(template: custom, originalFileName: "x.CR3", captureTime: nil, camera: nil, custom: " ",
                                             sequenceIndex: 0, start: 1, attempt: 1) == .failure(.emptyStem))
        // 255 bytes with the suffix and the extension.
        let long = try ImportRenamePlanner.fileName(template: custom, originalFileName: "x.CR3", captureTime: nil, camera: nil,
                                                    custom: String(repeating: "é", count: 300), sequenceIndex: 0, start: 1, attempt: 3).get()
        #expect(long.utf8.count <= 255 && long.hasSuffix("-3.CR3"))
    }

    @Test("A rename spec freezes version 1 text; a version 2 template or a missing Custom Text is refused")
    func renameSpec() throws {
        let spec = try ImportRenameSpec(template: try Self.template([.token(.originalStem), .literal("-"), .token(.sequence(digits: 3, start: nil))]),
                                        custom: "ignored", start: 5)
        #expect(spec.template == "{originalStem}-{seq:3}" && spec.templateVersion == 1 && spec.custom == nil && spec.start == 5)
        let v2 = try FilenameTemplate(version: 2, segments: [.token(.originalStem)])
        #expect(throws: PhotoError.self) { try ImportRenameSpec(template: v2, custom: nil) }
        #expect(throws: PhotoError.self) { try ImportRenameSpec(template: try Self.template([.token(.custom)]), custom: "  ") }
    }

    // MARK: Second copy

    @Test("D2 second copy: “Imported on YYYY-MM-DD” of the start date, the destination's relative path below it")
    func secondCopy() throws {
        #expect(ImportSecondCopySpec.folderName(year: 2026, month: 10, day: 3) == "Imported on 2026-10-03")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let date = Date(timeIntervalSince1970: 1_791_000_000) // 2026-10-03 04:00 UTC = 13:00 in Tokyo
        #expect(ImportSecondCopySpec.folderName(for: date, calendar: calendar) == "Imported on 2026-10-03")
        let spec = try ImportSecondCopySpec(outputRootID: OutputRootID(), folder: "Imported on 2026-10-03")
        #expect(spec.relativePath(forDestination: "2026/2026-06-21/a.CR3") == "Imported on 2026-10-03/2026/2026-06-21/a.CR3")
        #expect(throws: PhotoError.self) { try ImportSecondCopySpec(outputRootID: OutputRootID(), folder: "a/b") }
    }

    // MARK: Intent

    @Test("Intent v2: a plain Add/Copy keeps the exact version 1 bytes; any option makes it version 2 and round-trips")
    func intentVersions() throws {
        let source = SourceRootID()
        let plain = ImportJobIntent(mode: .copy, duplicatePolicy: .skipSuspectedDuplicates, layout: .byCaptureDate, sourceRootID: source,
                                    destinationRootID: SourceRootID(), sourceName: "card")
        let bytes = String(decoding: try CanonicalJSON.encode(plain), as: UTF8.self)
        #expect(plain.v == 1 && !bytes.contains("rename") && !bytes.contains("origin") && !bytes.contains("secondCopy"))
        #expect(bytes.hasSuffix("\"v\":1}"))
        let keywords = try ImportMetadataSpec(template: nil, keywords: [["Places", "Japan"]])
        let options = ImportJobIntent(
            mode: .copy, duplicatePolicy: .skipSuspectedDuplicates, layout: .singleFolder, sourceRootID: source, destinationRootID: SourceRootID(),
            sourceName: "card", layoutFolder: "Trip", copyOtherFiles: true, metadata: keywords
        )
        #expect(options.v == 2)
        let decoded = try CanonicalJSON.decode(ImportJobIntent.self, from: try CanonicalJSON.encode(options))
        #expect(decoded == options && decoded.copiesOtherFiles && decoded.effectiveLayout == .singleFolder)
        let sync = ImportJobIntent(mode: .add, duplicatePolicy: .skipSuspectedDuplicates, layout: nil, sourceRootID: source, destinationRootID: nil,
                                   sourceName: "a", origin: .folderSync, syncFolder: "2026/a")
        #expect(sync.v == 2 && sync.isFolderSync && !sync.copiesOtherFiles)
        // Copy other files never applies to Add.
        let add = ImportJobIntent(mode: .add, duplicatePolicy: .skipSuspectedDuplicates, layout: nil, sourceRootID: source, destinationRootID: nil,
                                  sourceName: "a", copyOtherFiles: true)
        #expect(!add.copiesOtherFiles)
    }

    @Test("Metadata at import: labels; no template and no keywords is refused; invalid keyword paths are refused")
    func metadataSpec() throws {
        #expect(try ImportMetadataSpec(template: nil, keywords: [["Travel"]]).label == "Import: Keywords")
        #expect(throws: PhotoError.self) { try ImportMetadataSpec(template: nil, keywords: []) }
        #expect(throws: PhotoError.self) { try ImportMetadataSpec(template: nil, keywords: [[]]) }
        let preset = ImportPresetSpec(
            presetID: PresetID(), versionID: PresetVersionID(), name: String(repeating: "x", count: 300), sourceHash: try SHA256Digest(bytes: Array(repeating: 1, count: 32)),
            capabilityHash: try SHA256Digest(bytes: Array(repeating: 2, count: 32)), applicationHash: try SHA256Digest(bytes: Array(repeating: 3, count: 32))
        )
        #expect(preset.label.hasPrefix("Import: Preset ") && preset.label.utf8.count <= 256)
    }

    // MARK: Pairing (D5)

    @Test("D5 pair keys: folder + stem, NFC and case folded; another folder never pairs")
    func pairKeys() {
        #expect(ImportPairing.pairKey(relativePath: "DCIM/100CANON/IMG_0042.CR3") == ImportPairing.pairKey(relativePath: "dcim/100canon/img_0042.jpg"))
        #expect(ImportPairing.pairKey(relativePath: "Cafe\u{0301}/a.CR3") == ImportPairing.pairKey(relativePath: "Caf\u{00E9}/A.HIF"))
        #expect(ImportPairing.pairKey(relativePath: "a/IMG_1.CR3") != ImportPairing.pairKey(relativePath: "b/IMG_1.JPG"))
        #expect(ImportPairing.pairKey(relativePath: "IMG_1.CR3") != ImportPairing.pairKey(relativePath: "IMG_10.JPG"))
        #expect(ImportPairing.pairKey(relativePath: "noextension") == nil)
        #expect(ImportPairing.companionKind(fileName: "a.JPG", fileClass: .rendered) == .rendered)
        #expect(ImportPairing.companionKind(fileName: "a.HIF", fileClass: .rendered) == .rendered)
        #expect(ImportPairing.companionKind(fileName: "a.tif", fileClass: .rendered) == nil)
        #expect(ImportPairing.companionKind(fileName: "a.xmp", fileClass: .sidecar) == .xmp)
        #expect(ImportPairing.companionKind(fileName: "a.THM", fileClass: .sidecar) == .thm)
        #expect(ImportPairing.phase(fileName: "a.JPG", fileClass: .rendered) == 1 && ImportPairing.phase(fileName: "a.CR3", fileClass: .raw) == 0)
        #expect(ImportPairing.phase(fileName: "a.png", fileClass: .rendered) == 0)
    }

    @Test("D5 decisions: exactly one RAW attaches; two RAWs are ambiguous; none is standalone; RAW outcomes decide the rest")
    func pairDecisions() {
        let asset = AssetID()
        func raw(_ state: ImportItemState, ordinal: Int64 = 0, asset: AssetID? = nil, path: String? = nil) -> ImportPairing.Member {
            ImportPairing.Member(ordinal: ordinal, fileClass: .raw, state: state, assetID: asset, matchedAssetID: state == .duplicate ? asset : nil,
                                 destinationRelativePath: path)
        }
        let jpeg = ImportPairing.Member(ordinal: 9, fileClass: .rendered, state: .pending, assetID: nil, matchedAssetID: nil, destinationRelativePath: nil)
        #expect(ImportPairing.decide(members: [raw(.imported, asset: asset, path: "2026/x/20260621-0042.CR3"), jpeg])
                == .attach(asset: asset, rawOrdinal: 0, destinationStem: "2026/x/20260621-0042"))
        #expect(ImportPairing.decide(members: [raw(.imported, asset: asset), raw(.imported, ordinal: 1, asset: AssetID()), jpeg]) == .ambiguous(rawCount: 2))
        #expect(ImportPairing.decide(members: [jpeg]) == .noRaw)
        #expect(ImportPairing.decide(members: [raw(.transferError), jpeg]) == .rawNotImported(rawOrdinal: 0))
        #expect(ImportPairing.decide(members: [raw(.duplicate, asset: asset), jpeg]) == .rawSkipped(rawOrdinal: 0, matched: asset))
        #expect(ImportPairing.decide(members: [raw(.unsupported), jpeg]) == .rawUnsupported(rawOrdinal: 0))
        #expect(ImportPairing.companionPath(rawDestinationStem: "2026/x/20260621-0042", companionFileName: "IMG_0042.JPG", attempt: 1)
                == "2026/x/20260621-0042.JPG")
        #expect(ImportPairing.companionPath(rawDestinationStem: "a/b", companionFileName: "b.xmp", attempt: 2) == "a/b (2).xmp")
    }

    // MARK: Folder sync (D7)

    @Test("D7 sync diff: missing, changed (size or time; never re-hashed), back, unchanged")
    func syncDiff() {
        func entry(_ availability: LocationAvailability, size: Int64 = 100, time: Int64? = 5) -> FolderSyncDiff.CatalogEntry {
            FolderSyncDiff.CatalogEntry(reference: .location(AssetLocationID()), assetID: AssetID(), variantID: VariantID(), relativePath: "a/b.CR3",
                                        verifiedSize: size, verifiedModificationNanoseconds: time, availability: availability)
        }
        #expect(FolderSyncDiff.availability(for: entry(.available), disk: .absent) == .missing)
        #expect(FolderSyncDiff.availability(for: entry(.available), disk: .other) == .missing)
        #expect(FolderSyncDiff.availability(for: entry(.available), disk: .file(size: 100, modificationNanoseconds: 5)) == nil)
        #expect(FolderSyncDiff.availability(for: entry(.available), disk: .file(size: 101, modificationNanoseconds: 5)) == .changed)
        #expect(FolderSyncDiff.availability(for: entry(.available), disk: .file(size: 100, modificationNanoseconds: 6)) == .changed)
        #expect(FolderSyncDiff.availability(for: entry(.missing), disk: .file(size: 100, modificationNanoseconds: 5)) == .available)
        #expect(FolderSyncDiff.availability(for: entry(.missing), disk: .absent) == nil)
        #expect(FolderSyncDiff.availability(for: entry(.changed), disk: .file(size: 100, modificationNanoseconds: 9)) == nil)
        // No recorded time: size alone decides.
        #expect(FolderSyncDiff.availability(for: entry(.available, time: nil), disk: .file(size: 100, modificationNanoseconds: 9)) == nil)
    }

    /// Review B1 (ADR-115) major 3: a file already marked missing is still missing now (Remove missing
    /// photos needs it) although no new mark is written. Before the fix only `availability(for:disk:)`
    /// existed and answered nil for it, so the scan dropped the photo.
    @Test("Review B1 major 3: the current availability of a file already marked missing is missing; only the mark is nil")
    func syncCurrentAvailability() {
        let entry = FolderSyncDiff.CatalogEntry(reference: .location(AssetLocationID()), assetID: AssetID(), variantID: VariantID(),
                                                relativePath: "a/b.CR3", verifiedSize: 100, verifiedModificationNanoseconds: 5, availability: .missing)
        #expect(FolderSyncDiff.currentAvailability(for: entry, disk: .absent) == .missing)
        #expect(FolderSyncDiff.availability(for: entry, disk: .absent) == nil, "no new mark")
        #expect(FolderSyncDiff.currentAvailability(for: entry, disk: .file(size: 100, modificationNanoseconds: 5)) == .available)
        #expect(FolderSyncDiff.currentAvailability(for: entry, disk: .unreadable) == nil)
        #expect(FolderSyncDiff.availability(for: entry, disk: .unreadable) == nil)
    }

    /// Review B1 (ADR-115) minor 19: before the fix the scan took every failed read (EACCES, EIO, ELOOP…)
    /// as absent, so those photos were marked missing and offered for removal.
    @Test("Review B1 minor 19: only “no such file” is absent and “not a regular file” other; every other read failure is unreadable")
    func syncReadErrors() {
        #expect(FolderSyncDiff.diskState(readError: PhotoError(.sourceUnavailable, safeDiagnostic: "open failed: ENOENT (2)")) == .absent)
        #expect(FolderSyncDiff.diskState(readError: PhotoError(.unsupportedFormat, safeDiagnostic: "not a regular file")) == .other)
        #expect(FolderSyncDiff.diskState(readError: PhotoError(.permissionDenied, safeDiagnostic: "open failed: EACCES (13)")) == .unreadable)
        #expect(FolderSyncDiff.diskState(readError: PhotoError(.ioFailure, retryability: .transient, safeDiagnostic: "open failed: EIO (5)")) == .unreadable)
        #expect(FolderSyncDiff.diskState(readError: PhotoError(.invalidInput, safeDiagnostic: "open failed: ELOOP (62)")) == .unreadable)
        #expect(FolderSyncDiff.diskState(readError: PhotoError(.resourceUnavailable, safeDiagnostic: "open failed: EBUSY (16)")) == .unreadable)
        #expect(FolderSyncDiff.diskState(readError: PhotoError(.sourceUnavailable, detail: .staleBookmark, safeDiagnostic: "stale")) == .unreadable)
    }

    /// Review B1 (ADR-115) major 4: the Remove missing choice names the virtual copies that go with the
    /// missing photos, as the Remove from Catalog dialog does (U20-7).
    @Test("Review B1 major 4: “Remove missing photos” names the virtual copies removed with them")
    func syncRemoveMissingLabel() {
        let tail = " from catalog (files are not deleted; ⌘Z undoes it)"
        #expect(FolderSyncLabels.removeMissing(photos: 0, copies: 0) == "Remove missing photos" + tail)
        #expect(FolderSyncLabels.removeMissing(photos: 1, copies: 0) == "Remove 1 missing photo" + tail)
        #expect(FolderSyncLabels.removeMissing(photos: 1, copies: 1) == "Remove 1 missing photo and its virtual copy" + tail)
        #expect(FolderSyncLabels.removeMissing(photos: 1, copies: 2) == "Remove 1 missing photo and its 2 virtual copies" + tail)
        #expect(FolderSyncLabels.removeMissing(photos: 3, copies: 1) == "Remove 3 missing photos and 1 virtual copy" + tail)
        #expect(FolderSyncLabels.removeMissing(photos: 3, copies: 4) == "Remove 3 missing photos and 4 virtual copies" + tail)
    }

    @Test("D7 new files: photos, companions beside a catalogued RAW, other files, links; keys and root-relative paths")
    func syncNewFiles() {
        typealias Input = FolderSyncDiff.DiscoveredFileClassInput
        #expect(FolderSyncDiff.newFileClass(Input(relativePath: "a/x.CR3", fileClass: .raw, hasCataloguedRawSibling: false)) == .photo)
        #expect(FolderSyncDiff.newFileClass(Input(relativePath: "a/x.JPG", fileClass: .rendered, hasCataloguedRawSibling: true)) == .companion)
        #expect(FolderSyncDiff.newFileClass(Input(relativePath: "a/x.JPG", fileClass: .rendered, hasCataloguedRawSibling: false)) == .photo)
        #expect(FolderSyncDiff.newFileClass(Input(relativePath: "a/x.xmp", fileClass: .sidecar, hasCataloguedRawSibling: false)) == .nonPhoto)
        #expect(FolderSyncDiff.newFileClass(Input(relativePath: "a/x.MOV", fileClass: .other, hasCataloguedRawSibling: false)) == .nonPhoto)
        #expect(FolderSyncDiff.newFileClass(Input(relativePath: "a/l", fileClass: .symlink, hasCataloguedRawSibling: false)) == .symbolicLink)
        #expect(FolderSyncDiff.key("A/IMG.CR3") == FolderSyncDiff.key("a/img.cr3"))
        #expect(FolderSyncDiff.rootRelative("x.CR3", inFolder: "") == "x.CR3" && FolderSyncDiff.rootRelative("x.CR3", inFolder: "2026/a") == "2026/a/x.CR3")
        var summary = FolderSyncSummary()
        for index in 0..<30 { summary.note("f\(index)", as: "missing") }
        #expect(summary.examples["missing"]?.count == FolderSyncSummary.maximumExamples && summary.isEmpty)
        let mark = SyncMark(reference: .sidecar(SidecarID()), before: .available, after: .missing)
        #expect(mark.kind == SyncMark.sidecarKind)
    }

    @Test("folder.syncMark is a Library op kind with photo items and is never an undo step")
    func syncMarkKind() {
        #expect(LibraryOpKind.all.contains(LibraryOpKind.folderSyncMark))
        #expect(LibraryOpKind.itemKinds.contains(LibraryOpKind.folderSyncMark))
        #expect(!LibraryOpKind.undoable.contains(LibraryOpKind.folderSyncMark))
        #expect(LibraryOpKind.commandKind(LibraryOpKind.folderSyncMark) == "folder.syncMark")
    }
}
