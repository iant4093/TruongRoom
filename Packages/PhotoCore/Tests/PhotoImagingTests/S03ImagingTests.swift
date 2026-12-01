import Foundation
import ImageIO
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// `<root>/Packages/PhotoCore/Tests/PhotoImagingTests/S03ImagingTests.swift` → `<root>`.
let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

/// Real inputs are explicit, never guessed (document 14): `Scripts/test-unit.sh
/// --s03-corpus <clone folder> --s03-oracle <exif-full.json>` sets these. The clone folder
/// holds APFS clones made by `Tests/IndependentVerifier/s03_corpus.py clone` (user files
/// under `user/`); without the variables the real-file tests are skipped (NOT RUN).
let corpusFolder = ProcessInfo.processInfo.environment["TR_S03_CORPUS"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
let oracleFile = ProcessInfo.processInfo.environment["TR_S03_EXIF_ORACLE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
let evidenceFolder = ProcessInfo.processInfo.environment["TR_S03_EVIDENCE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

@Suite("S03 imaging: ImageIO metadata rules and embedded previews", .serialized)
struct S03ImagingTests {
    // MARK: Pure mapping (synthetic property dictionaries)

    private func photo(_ result: SourceMetadataResult) -> SourceImageMetadata? {
        if case .photo(let metadata) = result { return metadata }
        return nil
    }

    @Test("Mapping: LensModel exact; empty lens and zero focal/aperture omitted; ISO; capture time; orientation")
    func mapping() throws {
        let yongnuo: [CFString: Any] = [
            kCGImagePropertyPixelWidth: 6960, kCGImagePropertyPixelHeight: 4640, kCGImagePropertyOrientation: 8,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensModel: "YN33mm F/1.4R DA DSM", kCGImagePropertyExifFNumber: 2.0,
                kCGImagePropertyExifFocalLength: 33.0, kCGImagePropertyExifISOSpeedRatings: [160],
                kCGImagePropertyExifDateTimeOriginal: "2026:08:27 19:54:16", kCGImagePropertyExifSubsecTimeOriginal: "33",
                kCGImagePropertyExifOffsetTimeOriginal: "-06:00", kCGImagePropertyExifExposureTime: 1.0 / 160,
            ] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R7"] as [CFString: Any],
        ]
        let y = try #require(photo(ImageIOMetadataReader.metadata(from: yongnuo, typeIdentifier: "com.canon.cr3-raw-image")))
        #expect(y.lensModel == "YN33mm F/1.4R DA DSM")
        #expect(y.orientation == 8 && !y.orientationInvalid)
        #expect(y.iso == 160 && y.fNumber == 2.0 && y.focalLength == 33.0)
        #expect(y.captureTime == FloatingCaptureTime.parse(dateTimeOriginal: "2026:08:27 19:54:16", subsecond: "33"))
        #expect(y.captureOffset == "-06:00" && y.model == "Canon EOS R7")

        let viltrox: [CFString: Any] = [
            kCGImagePropertyPixelWidth: 6960, kCGImagePropertyPixelHeight: 4640,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensModel: "", kCGImagePropertyExifFNumber: 0.0, kCGImagePropertyExifFocalLength: 0.0,
            ] as [CFString: Any],
        ]
        let v = try #require(photo(ImageIOMetadataReader.metadata(from: viltrox, typeIdentifier: "com.canon.cr3-raw-image")))
        #expect(v.lensModel == nil && v.fNumber == nil && v.focalLength == nil, "absent, not zero")
        #expect(v.orientation == 1 && v.captureTime == nil)

        let badOrientation: [CFString: Any] = [kCGImagePropertyPixelWidth: 10, kCGImagePropertyPixelHeight: 10, kCGImagePropertyOrientation: 42]
        let b = try #require(photo(ImageIOMetadataReader.metadata(from: badOrientation, typeIdentifier: "public.camera-raw-image")))
        #expect(b.orientation == 1 && b.orientationInvalid)

        let zeroSize: [CFString: Any] = [kCGImagePropertyPixelWidth: 0, kCGImagePropertyPixelHeight: 0]
        #expect(ImageIOMetadataReader.metadata(from: zeroSize, typeIdentifier: "com.fuji.raw-image") == .unsupported(.invalidDimensions))
        let huge: [CFString: Any] = [kCGImagePropertyPixelWidth: 200_000, kCGImagePropertyPixelHeight: 10]
        #expect(ImageIOMetadataReader.metadata(from: huge, typeIdentifier: "com.canon.cr3-raw-image") == .unsupported(.invalidDimensions))
    }

    @Test("A non-RAW or unreadable file is unsupported, and no preview is ever made from a non-image")
    func unsupportedFiles() throws {
        let folder = repositoryRoot.appending(path: "TestWork/S03/package-tests/imaging-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = folder.appending(path: "notes.CR3")
        try Data("not a raw".utf8).write(to: text)
        let result = ImageIOMetadataReader().readMetadata(at: text)
        #expect(result == .unsupported(.unreadable) || result == .unsupported(.notRaw), "\(result)")
        #expect(EmbeddedPreviewReader().embeddedPreview(at: text) == nil)
    }

    // MARK: I9 metadata vs the ExifTool oracle (real user files, clones)

    @Test("I9: ImageIO metadata of the 16 user CR3 clones matches the EXP-006 ExifTool oracle; LensType never stored",
          .enabled(if: corpusFolder != nil && oracleFile != nil, "needs --s03-corpus and --s03-oracle (NOT RUN otherwise)"))
    func metadataMatchesOracle() throws {
        let corpus = try #require(corpusFolder).appending(path: "user", directoryHint: .isDirectory)
        let oracleURL = try #require(oracleFile)
        let oracle = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: oracleURL)) as? [[String: Any]])
        #expect(oracle.count == 16)
        var clones: [String: URL] = [:]
        let userFiles = try #require(FileManager.default.enumerator(at: corpus, includingPropertiesForKeys: nil))
        for case let url as URL in userFiles {
            clones[url.lastPathComponent] = url
        }
        var rows: [[String: String]] = []
        for entry in oracle {
            let name = try #require(entry["System:FileName"] as? String)
            let url = try #require(clones[name], "clone of \(name) missing")
            let metadata = try #require(photo(ImageIOMetadataReader().readMetadata(at: url)), "\(name) not read as a photo")
            let lens = (entry["ExifIFD:LensModel"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            #expect(metadata.lensModel == (lens.isEmpty ? nil : lens), "\(name) lens")
            #expect(metadata.width == entry["ExifIFD:ExifImageWidth"] as? Int, "\(name) width \(metadata.width)")
            #expect(metadata.height == entry["ExifIFD:ExifImageHeight"] as? Int, "\(name) height \(metadata.height)")
            #expect(metadata.orientation == Self.exifToolOrientation(entry["IFD0:Orientation"] as? String), "\(name) orientation")
            let expectedTime = FloatingCaptureTime.parse(
                dateTimeOriginal: try #require(entry["ExifIFD:DateTimeOriginal"] as? String),
                subsecond: Self.text(entry["ExifIFD:SubSecTimeOriginal"])
            )
            #expect(metadata.captureTime == expectedTime, "\(name) capture time")
            // ImageIO on macOS 27 does not expose OffsetTimeOriginal for CR3 (measured); the
            // offset is recorded when available and must never be a wrong value.
            let oracleOffset = Self.text(entry["ExifIFD:OffsetTimeOriginal"])
            #expect(metadata.captureOffset == nil || metadata.captureOffset == oracleOffset, "\(name) offset")
            #expect(metadata.iso == entry["ExifIFD:ISO"] as? Int, "\(name) ISO \(String(describing: metadata.iso))")
            #expect(metadata.fNumber == ((entry["ExifIFD:FNumber"] as? Double).flatMap { $0 > 0 ? $0 : nil }), "\(name) aperture")
            #expect(metadata.model == entry["IFD0:Model"] as? String)
            let json = String(decoding: try AssetMetadataEncoding.encode(metadata, originalFileName: name), as: UTF8.self)
            #expect(!json.contains("LensType") && !json.contains("EF-S 35mm"), "Canon LensType never stored")
            if lens.isEmpty {
                #expect(!json.contains("lensModel") && !json.contains("fNumber") && !json.contains("focalLength"), "\(name): Viltrox writes no lens data")
            }
            rows.append(["file": name, "lensModel": metadata.lensModel ?? "(absent)", "width": "\(metadata.width)",
                         "height": "\(metadata.height)", "orientation": "\(metadata.orientation)",
                         "iso": metadata.iso.map(String.init) ?? "(absent)",
                         "captureOffsetFromImageIO": metadata.captureOffset ?? "(not exposed)", "oracleOffset": oracleOffset ?? "(none)"])
        }
        try writeEvidence(["files": rows], name: "s03-I9-metadata-oracle.json")
    }

    // MARK: I11 embedded previews: never a full RAW decode

    @Test("I11: embedded previews for every corpus clone stay fast and small (no full RAW decode); per-format placeholder recorded",
          .enabled(if: corpusFolder != nil, "needs --s03-corpus (NOT RUN otherwise)"))
    func previewsNeverDecodeFully() throws {
        let corpus = try #require(corpusFolder)
        var files: [URL] = []
        let allFiles = try #require(FileManager.default.enumerator(at: corpus, includingPropertiesForKeys: [.isRegularFileKey]))
        for case let url as URL in allFiles {
            if ImportFileClass.classify(fileName: url.lastPathComponent, isSymbolicLink: false, isPackage: false) == .raw { files.append(url) }
        }
        #expect(files.count >= 98, "corpus clones: \(files.count)")
        let reader = EmbeddedPreviewReader()
        var perFormat: [String: [String: Any]] = [:]
        var rows: [[String: Any]] = []
        for url in files.sorted(by: { $0.path < $1.path }) {
            let before = Self.footprint()
            let start = ContinuousClock.now
            let image = reader.embeddedPreview(at: url)
            let elapsed = ContinuousClock.now - start
            let after = Self.footprint()
            let milliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            let peakGrowth = Int64(after.peak) - Int64(max(before.peak, before.current))
            let ext = url.pathExtension.lowercased()
            var format = perFormat[ext] ?? ["files": 0, "withPreview": 0, "maxMilliseconds": 0.0, "maxPeakGrowthMB": 0.0]
            format["files"] = (format["files"] as! Int) + 1
            format["withPreview"] = (format["withPreview"] as! Int) + (image == nil ? 0 : 1)
            format["maxMilliseconds"] = max(format["maxMilliseconds"] as! Double, milliseconds)
            format["maxPeakGrowthMB"] = max(format["maxPeakGrowthMB"] as! Double, Double(peakGrowth) / 1_048_576)
            perFormat[ext] = format
            rows.append(["file": url.lastPathComponent, "ms": milliseconds, "peakGrowthMB": Double(peakGrowth) / 1_048_576,
                         "preview": image.map { "\($0.width)x\($0.height)" } ?? "none"])
            // Thresholds (predeclared): a full RAW decode of these 20–45 MP files takes >1 s
            // and hundreds of MB; an embedded preview must stay under both.
            #expect(milliseconds < 1500, "\(url.lastPathComponent): \(milliseconds) ms")
            #expect(peakGrowth < 150 * 1_048_576, "\(url.lastPathComponent): peak grew \(peakGrowth / 1_048_576) MB")
            if let image { #expect(max(image.width, image.height) <= EmbeddedPreviewReader.defaultMaxPixelSize) }
        }
        try writeEvidence(["perFormat": perFormat, "files": rows], name: "s03-I11-embedded-previews.json")
    }

    // MARK: Helpers

    static func exifToolOrientation(_ text: String?) -> Int {
        switch text {
        case "Horizontal (normal)", nil: 1
        case "Mirror horizontal": 2
        case "Rotate 180": 3
        case "Mirror vertical": 4
        case "Mirror horizontal and rotate 270 CW": 5
        case "Rotate 90 CW": 6
        case "Mirror horizontal and rotate 90 CW": 7
        case "Rotate 270 CW": 8
        default: -1
        }
    }

    static func text(_ value: Any?) -> String? {
        switch value {
        case let string as String: string.isEmpty ? nil : string
        case let number as NSNumber: String(format: "%02d", number.intValue)
        default: nil
        }
    }

    /// Physical footprint and its lifetime peak (task_vm_info).
    static func footprint() -> (current: UInt64, peak: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let task = task_self_trap()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(task, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard status == KERN_SUCCESS else { return (0, 0) }
        return (info.phys_footprint, UInt64(max(0, info.ledger_phys_footprint_peak)))
    }

    private func writeEvidence(_ object: [String: Any], name: String) throws {
        let folder = evidenceFolder ?? repositoryRoot.appending(path: "TestWork/S03/package-tests", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appending(path: name))
    }
}
