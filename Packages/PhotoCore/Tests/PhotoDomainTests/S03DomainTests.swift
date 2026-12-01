import Foundation
import Testing
@testable import PhotoDomain

/// S03 domain rules: recipe encoder (I2), capture time (C-9), Copy layout (ADR-037),
/// destination keys and collision names (I8), file classes and outcome counts.
@Suite("S03 domain: recipe encoder, capture time, import paths")
struct S03DomainTests {
    // MARK: I2 recipe encoder

    static let goldenRecipe = #"{"acceptedArtifacts":[],"graphVersion":1,"maskRoots":[],"operations":[],"profileDependencies":[],"providerConfig":{"decoderSelection":"providerDefault","kind":"cameraRaw"},"schemaVersion":1,"sourceAssetID":"00112233-4455-6677-8899-aabbccddeeff"}"#

    @Test("I2: the baseline recipe v1 encodes to exactly the golden bytes (sorted keys, no spaces, providerDefault)")
    func baselineGoldenBytes() throws {
        let asset = try AssetID(string: "00112233-4455-6677-8899-AABBCCDDEEFF")
        let bytes = try RecipeEncoder.encode(BaselineRecipe(sourceAssetID: asset))
        #expect(String(decoding: bytes, as: UTF8.self) == Self.goldenRecipe)
        #expect(bytes.count == 245)
        // The SHA-256 of these bytes (b2962631…dd3e) is checked by PhotoFilesTests and by the
        // independent verifier; PhotoDomain has no hashing (Foundation only).
    }

    @Test("I2: key order is sorted and independent of property declaration order")
    func sortedKeys() throws {
        struct Unsorted: Encodable {
            let zeta = 1
            let alpha = "a/b"
            let mid = [3, 2, 1]
        }
        let bytes = try RecipeEncoder.encode(Unsorted())
        #expect(String(decoding: bytes, as: UTF8.self) == #"{"alpha":"a/b","mid":[3,2,1],"zeta":1}"#, "no slash escaping, arrays keep order")
    }

    @Test("I2: NaN and ±Infinity are rejected (invalidInput), never written")
    func nonFiniteRejected() {
        struct Numbers: Encodable { let value: Double }
        for value in [Double.nan, .infinity, -.infinity] {
            #expect(throws: PhotoError.self) { try RecipeEncoder.encode(Numbers(value: value)) }
        }
        do {
            _ = try RecipeEncoder.encode(Numbers(value: .nan))
        } catch {
            #expect(error.code == .invalidInput)
        }
    }

    @Test("I2: recipes are 2 bytes … 1 MiB")
    func sizeBounds() throws {
        struct Big: Encodable { let text: String }
        #expect(throws: PhotoError.self) { try RecipeEncoder.encode(Big(text: String(repeating: "x", count: 1 << 20))) }
        #expect(try RecipeEncoder.encode(Big(text: "")).count == 11)
    }

    // MARK: Capture time (C-9)

    @Test("Floating local capture time: EXIF text + sub-seconds → milliseconds as if UTC")
    func captureTime() {
        #expect(FloatingCaptureTime.parse(dateTimeOriginal: "2026:06:21 14:37:03", subsecond: "05") == 1_782_052_623_050)
        #expect(FloatingCaptureTime.parse(dateTimeOriginal: "2025:09:05 21:21:01", subsecond: "53") == 1_757_107_261_530)
        #expect(FloatingCaptureTime.parse(dateTimeOriginal: "2000:02:29 00:00:00") == 951_782_400_000)
        #expect(FloatingCaptureTime.parse(dateTimeOriginal: "2026:06:21 14:37:03", subsecond: "5") == 1_782_052_623_500, "one digit = tenths")
        #expect(FloatingCaptureTime.parse(dateTimeOriginal: "2026:06:21 14:37:03", subsecond: "0512") == 1_782_052_623_051, "truncated")
        #expect(FloatingCaptureTime.parse(dateTimeOriginal: "2026-06-21T14:37:03") == 1_782_052_623_000)
        for invalid in ["0000:00:00 00:00:00", "2026:02:30 10:00:00", "2026:13:01 10:00:00", "2026:06:21 24:00:00",
                        "2026:06:21", "", "    :  :     :  :  ", "20x6:06:21 14:37:03"] {
            #expect(FloatingCaptureTime.parse(dateTimeOriginal: invalid) == nil, "\(invalid)")
        }
        #expect(FloatingCaptureTime.parse(dateTimeOriginal: "2026:06:21 14:37:03", subsecond: "5a") == nil)
        #expect(FloatingCaptureTime.display(milliseconds: 1_782_052_623_050) == "2026-06-21 14:37:03")
        let before1970 = FloatingCaptureTime.civilDate(milliseconds: -1)
        #expect(before1970?.year == 1969 && before1970?.month == 12 && before1970?.day == 31)
    }

    // MARK: Copy layout (ADR-037 Q-5)

    @Test("Copy layout: YYYY/YYYY-MM-DD/<original name>, or undated/<name>")
    func copyLayout() throws {
        let time = try #require(FloatingCaptureTime.parse(dateTimeOriginal: "2026:06:21 14:37:03"))
        #expect(CopyLayout.byCaptureDate.relativePath(fileName: "100-400.CR3", captureTime: time) == "2026/2026-06-21/100-400.CR3")
        #expect(CopyLayout.byCaptureDate.relativePath(fileName: "IMG_1.CR3", captureTime: nil) == "undated/IMG_1.CR3")
    }

    // MARK: I8 keys and collision names

    @Test("I8: destination keys fold case and Unicode normalization; collision names add (n) before the extension")
    func destinationKeys() {
        #expect(ImportPaths.destinationKey("2026/IMG.CR3") == ImportPaths.destinationKey("2026/img.cr3"))
        #expect(ImportPaths.destinationKey("Caf\u{E9}.CR3") == ImportPaths.destinationKey("Cafe\u{301}.CR3"), "NFC vs NFD")
        #expect(ImportPaths.destinationKey("a/IMG.CR3") != ImportPaths.destinationKey("b/IMG.CR3"), "same basename, other folder")
        #expect(ImportPaths.candidate("2026/2026-06-21/IMG.CR3", attempt: 1) == "2026/2026-06-21/IMG.CR3")
        #expect(ImportPaths.candidate("2026/2026-06-21/IMG.CR3", attempt: 2) == "2026/2026-06-21/IMG (2).CR3")
        #expect(ImportPaths.candidate("undated/README", attempt: 3) == "undated/README (3)")
        #expect(ImportPaths.candidate("x.tar.gz", attempt: 2) == "x.tar (2).gz")
    }

    @Test("Only the app's own .partial names are removable; unsafe relative paths are rejected")
    func partialNamesAndSafety() {
        let command = CommandID()
        let name = ImportPaths.partialName(commandID: command)
        #expect(name == ".truongroom-\(command).partial")
        #expect(ImportPaths.isOwnPartialName(name))
        for other in ["IMG.CR3", ".truongroom-x.partial", "truongroom-\(command).partial", ".truongroom-\(command).partial.CR3", "photo.partial"] {
            #expect(!ImportPaths.isOwnPartialName(other), "\(other)")
        }
        #expect(ImportPaths.isSafeRelativePath("a/b/IMG.CR3"))
        for unsafe in ["", "/abs", "a/../b", "./a", "a//b", "a\\b", "a/\0"] {
            #expect(!ImportPaths.isSafeRelativePath(unsafe), "\(unsafe)")
        }
    }

    // MARK: Classes and counts

    @Test("File classes by case-insensitive extension; links and packages never RAW")
    func fileClasses() {
        #expect(ImportFileClass.classify(fileName: "IMG_1.CR3", isSymbolicLink: false, isPackage: false) == .raw)
        #expect(ImportFileClass.classify(fileName: "img_1.cr3", isSymbolicLink: false, isPackage: false) == .raw)
        for raw in ["a.NEF", "a.arw", "a.RAF", "a.rw2", "a.dng", "a.CR2"] {
            #expect(ImportFileClass.classify(fileName: raw, isSymbolicLink: false, isPackage: false) == .raw, "\(raw)")
        }
        #expect(ImportFileClass.classify(fileName: "a.JPG", isSymbolicLink: false, isPackage: false) == .rendered)
        #expect(ImportFileClass.classify(fileName: "a.heic", isSymbolicLink: false, isPackage: false) == .rendered)
        #expect(ImportFileClass.classify(fileName: "a.xmp", isSymbolicLink: false, isPackage: false) == .sidecar)
        #expect(ImportFileClass.classify(fileName: "a.MOV", isSymbolicLink: false, isPackage: false) == .other)
        #expect(ImportFileClass.classify(fileName: "a.CR3", isSymbolicLink: true, isPackage: false) == .symlink)
        #expect(ImportFileClass.classify(fileName: "a.photoslibrary", isSymbolicLink: false, isPackage: true) == .other)
    }

    @Test("Outcome counts obey total = pending + succeeded + failed + cancelled (document 17)")
    func outcomeCounts() {
        let counts = ImportOutcomeCounts(byState: [
            .pending: 2, .imported: 10, .alreadyImported: 3, .duplicate: 1, .unsupported: 4, .unavailable: 1,
            .transferError: 2, .failed: 0, .cancelled: 5,
        ])
        #expect(counts.total == 28)
        #expect(counts.succeeded == 18 && counts.failed == 3 && counts.cancelled == 5 && counts.pending == 2)
        #expect(counts.reconciles)
        #expect(counts.processed == 26)
        #expect(ImportItemState.transferError.isRetryable && !ImportItemState.duplicate.isRetryable)
    }

    @Test("Asset metadata JSON: v1, sorted keys, absent values omitted (no empty lens, no zero aperture)")
    func metadataJSON() throws {
        let viltrox = SourceImageMetadata(
            width: 6960, height: 4640, orientation: 1, orientationInvalid: false, captureTime: nil, captureOffset: nil,
            make: "Canon", model: "Canon EOS R7", lensModel: SourceImageMetadata.cleanedText(""), lensMake: nil,
            focalLength: SourceImageMetadata.positiveFinite(0), fNumber: SourceImageMetadata.positiveFinite(0),
            exposureTime: 1.0 / 320, iso: 100, typeIdentifier: "com.canon.cr3-raw-image"
        )
        let text = String(decoding: try AssetMetadataEncoding.encode(viltrox, originalFileName: "75mm.CR3"), as: UTF8.self)
        #expect(!text.contains("lensModel") && !text.contains("fNumber") && !text.contains("focalLength"))
        #expect(text.hasPrefix(#"{"dimensionsSource":"metadataDeclared","exposureTime":"#))
        #expect(text.contains(#""v":1"#))
        let invalid = SourceImageMetadata.normalizedOrientation(9)
        #expect(invalid.value == 1 && invalid.invalid)
        let absent = SourceImageMetadata.normalizedOrientation(nil)
        #expect(absent.value == 1 && !absent.invalid)
        let rotated = SourceImageMetadata.normalizedOrientation(8)
        #expect(rotated.value == 8 && !rotated.invalid)
        #expect(!SourceImageMetadata.dimensionsAreValid(width: 0, height: 4000))
        #expect(!SourceImageMetadata.dimensionsAreValid(width: 131_073, height: 1))
    }

    @Test("New S03 ID kinds keep distinct names")
    func idKinds() {
        #expect(SourceRootKind.kindName == "source root")
        #expect(AssetLocationKind.kindName == "asset location")
        #expect(JobKind.kindName == "job")
    }
}
