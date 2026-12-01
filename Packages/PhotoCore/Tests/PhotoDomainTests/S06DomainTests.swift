import Foundation
import Testing
@testable import PhotoDomain

/// S06 domain tests: T1 names and collision keys, T2's canonical hash inputs (no revision IDs),
/// the settings' canonical bytes, the descriptor estimates of hook G (T12 part) and the count
/// identity (S06 brief sections 2 and 4.2).
@Suite("S06 domain: output naming, canonical export inputs, descriptors")
struct S06DomainTests {
    static func digest(_ seed: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: (0..<32).map { UInt8(truncatingIfNeeded: Int($0) &* 13 &+ Int(seed)) })
    }

    // MARK: T1 naming

    @Test("T1: the original stem plus .jpg/.tif; -2, -3 … on collision; never the plain name twice")
    func candidates() {
        #expect(OutputNaming.originalStem(ofRelativePath: "2026/10/IMG_0042.CR3") == "IMG_0042")
        #expect(OutputNaming.candidate(stem: "IMG_0042", suffix: 1, fileExtension: ExportFormat.jpeg.fileExtension) == "IMG_0042.jpg")
        #expect(OutputNaming.candidate(stem: "IMG_0042", suffix: 2, fileExtension: ExportFormat.tiff.fileExtension) == "IMG_0042-2.tif")
        #expect(OutputNaming.candidate(stem: "IMG_0042", suffix: 13, fileExtension: "jpg") == "IMG_0042-13.jpg")
        let taken: Set<String> = [OutputNaming.collisionKey("IMG_0001.jpg"), OutputNaming.collisionKey("IMG_0001-2.jpg")]
        let allocated = OutputNaming.allocate(stem: "IMG_0001", fileExtension: "jpg") { taken.contains($0) }
        #expect(allocated?.name == "IMG_0001-3.jpg" && allocated?.suffix == 3)
        #expect(OutputNaming.allocate(stem: "IMG_0005", fileExtension: "jpg") { _ in false }.map { $0.suffix == nil && $0.name == "IMG_0005.jpg" } == true)
    }

    @Test("T1: NFC, illegal characters replaced, leading dots stripped, empty stem → photo")
    func sanitizing() {
        let decomposed = "Cafe\u{0301}" // e + combining acute
        #expect(OutputNaming.sanitizedStem(decomposed) == "Caf\u{00E9}")
        #expect(OutputNaming.sanitizedStem("a/b:c\u{0}d\u{7}e\u{7F}f") == "a_b_c_d_e_f")
        #expect(OutputNaming.sanitizedStem("...hidden") == "hidden")
        #expect(OutputNaming.sanitizedStem("..") == OutputNaming.emptyStemReplacement)
        #expect(OutputNaming.sanitizedStem(" .hidden") == "hidden" && OutputNaming.sanitizedStem(". .x") == "x", "no dot left after trimming")
        #expect(!OutputNaming.isRefusedFinalName(OutputNaming.candidate(stem: " .hidden", suffix: 1, fileExtension: "jpg")))
        #expect(OutputNaming.sanitizedStem("") == OutputNaming.emptyStemReplacement)
    }

    @Test("T1: names are capped at 255 UTF-8 bytes on a grapheme boundary, before the suffix and extension")
    func byteCap() {
        let stem = String(repeating: "\u{1F600}", count: 100) // 4 bytes each
        for suffix in [1, 2, 99] {
            let name = OutputNaming.candidate(stem: stem, suffix: suffix, fileExtension: "jpg")
            #expect(name.utf8.count <= 255, "\(name.utf8.count)")
            #expect(name.hasSuffix(suffix > 1 ? "-\(suffix).jpg" : ".jpg"))
            #expect(name.unicodeScalars.allSatisfy { $0 == "\u{1F600}" || "-.0123456789jpg".unicodeScalars.contains($0) }, "no split grapheme")
        }
        let family = String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", count: 30) // 18 bytes per grapheme
        let capped = OutputNaming.candidate(stem: family, suffix: 2, fileExtension: "tif")
        #expect(capped.utf8.count <= 255)
        #expect(capped.dropLast("-2.tif".count).count * 18 == capped.utf8.count - "-2.tif".utf8.count, "whole graphemes only")
    }

    @Test("T1: collision keys fold case and normalization (IMG_0001.JPG collides with IMG_0001.jpg)")
    func collisionKeys() {
        #expect(OutputNaming.collisionKey("IMG_0001.JPG") == OutputNaming.collisionKey("img_0001.jpg"))
        #expect(OutputNaming.collisionKey("Cafe\u{0301}.jpg") == OutputNaming.collisionKey("CAF\u{00C9}.JPG"))
        #expect(OutputNaming.collisionKey("IMG_0001.jpg") != OutputNaming.collisionKey("IMG_0001.tif"))
        #expect(OutputNaming.collisionKey("a.jpg", subpath: "sub") == OutputNaming.collisionKey("SUB/A.JPG"))
    }

    @Test("T1: the temporary pattern is recognized exactly and refused as a final name")
    func temporaryPattern() {
        let token = UUID()
        let name = OutputNaming.partialName(itemToken: token, attempt: 3)
        #expect(name.hasPrefix(".truongroom-export-") && name.hasSuffix("-a3.partial"))
        #expect(OutputNaming.partialToken(name)?.token == token && OutputNaming.partialToken(name)?.attempt == 3)
        #expect(OutputNaming.isRefusedFinalName(name))
        #expect(!OutputNaming.isOwnPartialName(".truongroom-export-\(token.uuidString)-a1.partial"), "uppercase UUIDs are not ours")
        #expect(!OutputNaming.isOwnPartialName(".truongroom-export-\(token.uuidString.lowercased())-a.partial"))
        #expect(!OutputNaming.isOwnPartialName(".truongroom-\(token.uuidString.lowercased()).partial"), "the import pattern is not export's")
        #expect(!OutputNaming.isOwnPartialName("IMG_0001.jpg"))
        #expect(OutputNaming.isRefusedFinalName(".hidden.jpg") && OutputNaming.isRefusedFinalName("a/b.jpg"))
        #expect(OutputNaming.isRefusedFinalName(String(repeating: "x", count: 252) + ".jpg"))
        #expect(!OutputNaming.isRefusedFinalName("IMG_0001-2.jpg"))
    }

    // MARK: T2 canonical inputs

    // S21a: the settings are schema 2 (S21 brief 5.2); S06's v1 bytes are read, no longer written.
    @Test("T2: settings bytes are canonical sorted-key JSON (schema 2); JPEG 90 and TIFF 16 differ; quality is an integer percent")
    func settingsBytes() throws {
        let jpeg = String(decoding: try ExportSettings.jpegDefault.canonicalBytes(), as: UTF8.self)
        #expect(jpeg == #"{"bitDepth":8,"colorSpace":"srgb","effort":null,"format":"jpeg","lossless":false,"#
            + #""metadata":{"excludeLocation":true,"keywords":false,"policy":"copyrightCapture","ratingLabel":false},"quality":90,"#
            + #""resize":{"a":null,"b":null,"dontEnlarge":true,"mode":"none","ppi":240,"unit":"px"},"schema":2,"#
            + #""sharpening":{"amount":"standard","medium":"none"},"tiffCompression":null,"watermark":null}"#)
        let tiff = String(decoding: try ExportSettings.tiff16Default.canonicalBytes(), as: UTF8.self)
        #expect(tiff.contains(#""quality":null"#) && tiff.contains(#""bitDepth":16"#) && tiff.contains(#""format":"tiff""#)
            && tiff.contains(#""tiffCompression":"none""#) && tiff.contains(#""lossless":true"#))
        #expect(try ExportSettings.jpegDefault.canonicalBytes() == ExportSettings(format: .jpeg, qualityPercent: 90).canonicalBytes())
        #expect(try ExportSettings.jpegDefault.canonicalBytes() != ExportSettings(format: .jpeg, qualityPercent: 85).canonicalBytes())
        #expect(ExportSettings(format: .tiff, qualityPercent: 50).qualityPercent == nil, "TIFF carries no quality")
        #expect(ExportSettings(format: .jpeg, qualityPercent: 140).qualityPercent == 100)
    }

    @Test("T2: the dependency input is recipe/source/artifact hashes, provider and graph — no revision ID; a rating-only revision keeps it")
    func dependencyInput() throws {
        let recipe = try Self.digest(1)
        let source = try Self.digest(2)
        let a = try ExportDependencyInput(artifactHashes: [Self.digest(4), Self.digest(3)], graphVersion: 1, providerID: "apple.cirawfilter",
                                          recipeHash: recipe, sourceHash: source).canonicalBytes()
        // Two revisions with identical recipe bytes (a rating change, ADR-041) give identical inputs.
        let b = try ExportDependencyInput(artifactHashes: [Self.digest(3), Self.digest(4)], graphVersion: 1, providerID: "apple.cirawfilter",
                                          recipeHash: recipe, sourceHash: source).canonicalBytes()
        #expect(a == b, "artifact order does not matter")
        let text = String(decoding: a, as: UTF8.self)
        #expect(text.hasPrefix(#"{"artifactHashes":["#) && text.contains(#""graphVersion":1"#) && text.contains(#""recipeHash":""# + recipe.hex))
        #expect(!text.lowercased().contains("revision"), "never a revision ID (docs/17:54)")
        let changed = try ExportDependencyInput(artifactHashes: [], graphVersion: 1, providerID: "apple.cirawfilter", recipeHash: Self.digest(9),
                                                sourceHash: source).canonicalBytes()
        #expect(changed != a)
    }

    @Test("T2: the job intent is canonical JSON with settings, counts and the manifest hash; decoding restores the settings")
    func intent() throws {
        let intent = ExportJobIntent(
            jobID: try JobID(string: "00000000-0000-4000-8000-0000000000aa"), settings: .jpegDefault,
            destinationRootID: try OutputRootID(string: "00000000-0000-4000-8000-0000000000bb"), destinationName: "Exports",
            targetCount: 3, outputCount: 2, targetManifestHash: try Self.digest(7), recipeChoice: .currentSaved
        )
        let bytes = try CanonicalJSON.encode(intent)
        let decoded = try CanonicalJSON.decode(ExportJobIntent.self, from: bytes)
        #expect(decoded == intent && decoded.exportSettings == .jpegDefault)
        let text = String(decoding: bytes, as: UTF8.self)
        // S21a: intent schema 2 with exactly one configuration (S21 brief 5.6).
        #expect(text.contains(#""schema":2"#) && text.contains(#""targetCount":3"#) && text.contains(#""outputCount":2"#))
        #expect(text.contains(#""quality":90"#) && text.hasPrefix(#"{"configs":[{"destination":{"mode":"specific","name":"Exports","#))
        let tiff = ExportJobIntent(
            jobID: intent.jobID, settings: .tiff16Default, destinationRootID: try #require(intent.destinationRootID), destinationName: "Exports",
            targetCount: 1, outputCount: 1, targetManifestHash: try Self.digest(7), recipeChoice: .asAdded
        )
        #expect(String(decoding: try CanonicalJSON.encode(tiff), as: UTF8.self).contains(#""quality":null"#))
    }

    // MARK: Descriptors (hook G, T12 part) and counts

    @Test("T12 (G): descriptor estimates at 24, 32.5, 45 and 61 MP; ADR-102: over the whole-frame fit they tile; resident is the largest phase")
    func descriptorEstimates() throws {
        let job = JobID()
        let cases: [(Int, Int, SourceSizeClass)] = [(6000, 4000, .upTo26MP), (6960, 4640, .from26To36MP), (8256, 5504, .from36To62MP),
                                                    (9504, 6336, .from36To62MP)]
        for (width, height, sizeClass) in cases {
            for format in ExportFormat.allCases {
                let output = ExportItemDescriptor.outputEstimateBytes(width: width, height: height, format: format)
                let descriptor = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 0, width: width, height: height, format: format,
                                                      encoderIdentity: "test", encoderResidentBytes: 0, outputEstimateBytes: output)
                let pixels = width * height
                #expect(descriptor.sizeClass == sizeClass)
                // ADR-102: no ceiling; whole-frame where the first-item need fits the item budget
                // (ADR-106: 12 GiB, so every one of these sizes), else tiled.
                let whole = ExportItemDescriptor.wholeFrameNeed(descriptor.wholeFrameEstimate, model: nil, precision: descriptor.renderPrecision,
                                                                pixels: pixels)
                #expect(descriptor.renderPath == (whole <= ExportRenderPlanner.planningLimit() ? .wholeFrame : .tiled), "\(width)x\(height) \(format)")
                // The provider phase dominates the whole-frame estimate; every output adds the
                // full-float decode extra (ADR-111: every export renders at float32).
                let decode = 72 + 28
                #expect(descriptor.wholeFrameEstimate.residentBytes == pixels * (decode + 16), "the provider phase dominates: \(pixels) \(format)")
                #expect(descriptor.estimate == (descriptor.renderPath == .tiled ? descriptor.tiledEstimate : descriptor.wholeFrameEstimate))
                #expect(descriptor.renderPrecision == .fullFloat)
                #expect(descriptor.wholeFrameEstimate.scratchBytes == width * 512 * 16)
                #expect(descriptor.estimate.retainedBytes == 0 && descriptor.estimate.gpu)
                if format == .tiff { #expect(output == Int64(pixels) * 6 + 65_536) }
            }
        }
        let r7 = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 0, width: 6960, height: 4640, format: .tiff, encoderIdentity: "t",
                                      encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(abs(Double(r7.estimate.residentBytes) - 3.75e9) < 0.01e9,
                "R7 TIFF 16 seed ≈ 3.75 GB (2.33 decoder at 72 B/px + 0.90 full-float extra + 0.52 surface)")
        let r7JPEG = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 0, width: 6960, height: 4640, format: .jpeg, encoderIdentity: "t",
                                          encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(abs(Double(r7JPEG.estimate.residentBytes) - 3.75e9) < 0.01e9, "ADR-111: the R7 JPEG seed is the TIFF's provider phase too (≈ 3.75 GB)")
        let huge = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 0, width: 11_648, height: 8_736, format: .tiff, encoderIdentity: "t",
                                        encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(huge.renderPath == .tiled && huge.sizeClass == .above62MP, "ADR-102: medium format tiles")
        let tall = ExportItemDescriptor(jobID: job, itemID: 0, attempt: 0, width: 17_000, height: 100, format: .jpeg, encoderIdentity: "t",
                                        encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(tall.renderPath == .tiled, "ADR-102: beyond the Metal surface limit a source tiles")
    }

    @Test("ADR-111 (supersedes ADR-079 item 1): every output bit depth renders at full float")
    func renderPrecisionByDepth() {
        for bits in [8, 10, 12, 16] { #expect(ExportRenderPrecision(outputBitDepth: bits) == .fullFloat, "\(bits) bits") }
        #expect(ExportFormat.jpeg.defaultBitDepth == 8 && ExportFormat.tiff.defaultBitDepth == 16)
        // Every output's estimate carries the full-float decode extra (the provider phase is the same at 8 and 10 bits).
        let ten = ExportItemDescriptor.estimate(width: 6000, height: 4000, bitDepth: 10, encoderResidentBytes: 0, outputEstimateBytes: 0)
        let eight = ExportItemDescriptor.estimate(width: 6000, height: 4000, bitDepth: 8, encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(ten.residentBytes == eight.residentBytes)
        #expect(eight.residentBytes == 6000 * 4000 * (ExportItemDescriptor.decodeBytesPerPixel + ExportItemDescriptor.fullFloatDecodeExtraBytesPerPixel
            + ExportItemDescriptor.floatSurfaceBytesPerPixel))
    }

    @Test("ADR-079/102: one export item's budget is 5 GiB (editing keeps 3 GiB); every source of 36 MP or less takes the whole-frame path inside it")
    func exportMemoryBudget() {
        #expect(ExportLimits.exportMemoryBudgetBytes == 12 << 30 && ExportLimits.editingMemoryBudgetBytes == 8 << 30, "ADR-106")
        #expect(ExportLimits.performancePhaseExportBudgetBytes == 5 << 30 && ExportLimits.performancePhaseEditingBudgetBytes == 3 << 30)
        // The largest whole-frame-qualified class (36 MP, 16-bit, unmeasured body) fits the export budget.
        let largest = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: 7_200, height: 5_000, format: .tiff,
                                           encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(largest.renderPath == .wholeFrame)
        #expect(largest.estimate.residentBytes + largest.estimate.scratchBytes < ExportLimits.exportMemoryBudgetBytes)
        // ADR-102: just over 36 MP is no longer refused (it takes whichever path fits).
        let over = ExportItemDescriptor(jobID: JobID(), itemID: 0, attempt: 0, width: 7_201, height: 5_000, format: .jpeg,
                                        encoderIdentity: "t", encoderResidentBytes: 0, outputEstimateBytes: 0)
        #expect(over.renderPath != .refused)
    }

    @Test("Count identity: total = pending + promoting + succeeded + failed + cancelled + skipped; outputs exclude skipped")
    func counts() {
        let counts = ExportItemCounts(byState: [.pending: 2, .promoting: 1, .succeeded: 4, .failed: 1, .cancelled: 3, .skipped: 1])
        #expect(counts.total == 12 && counts.identityHolds && counts.outputs == 11)
        #expect(ExportJobState.cancelled.isTerminal && ExportJobState.completed.isTerminal && !ExportJobState.failed.isTerminal)
        #expect(ExportStopReason.stopsJob(.diskFull) && ExportStopReason.stopsJob(.permissionDenied) && !ExportStopReason.stopsJob(.sourceUnavailable))
        #expect(ExportSafePoint.betweenBands(3).description == "SP3.3" && ExportSafePoint.acceptPoint.description == "SP7")
    }
}
