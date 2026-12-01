import Foundation
import os
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// S21c over the S06 in-memory fakes (S21 brief sections 4, 5.6): the job's frozen watermark
/// reaches the render with its tokens resolved for each photo and its image read by hash; the
/// spec hash is verified; a missing image fails the item ("watermark image missing") with its own
/// remedy; a later edit or delete of the watermark never changes a queued job; the provenance
/// records the mark; WatermarkLibrary's rules (unique names, the image must be in the store,
/// the reference's hash).
@Suite("S21c export coordinator and watermark library (fakes)", .serialized)
struct S21cCoordinatorTests {
    typealias Harness = S06CoordinatorTests.Harness

    /// An in-memory asset store.
    final class MemoryAssets: ExportAssetStore, @unchecked Sendable {
        let state = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
        let reads = OSAllocatedUnfairLock(initialState: 0)

        func put(_ data: Data) -> String {
            let hash = FakeDigester().sha256(of: data).hex
            state.withLock { $0[hash] = data }
            return hash
        }

        func importAsset(from url: URL) throws -> ExportAssetFacts {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "not in this fake")
        }

        func read(sha256: String) throws -> Data {
            reads.withLock { $0 += 1 }
            guard let data = state.withLock({ $0[sha256] }) else {
                throw PhotoError(.sourceUnavailable, safeDiagnostic: WatermarkErrors.imageMissing)
            }
            return data
        }

        func contains(sha256: String) -> Bool { state.withLock { $0[sha256] != nil } }
    }

    /// Copyright and capture date for the tokens, whatever the policy asked.
    struct TokenMetadataReader: OutputMetadataReader {
        func read(sourceAt url: URL, policy: ExportMetadataPolicy, software: String) -> OutputMetadata {
            read(sourceAt: url, settings: ExportMetadataSettings(policy: policy), software: software)
        }

        func read(sourceAt url: URL, settings: ExportMetadataSettings, software: String) -> OutputMetadata {
            var metadata = OutputMetadata.requiredOnly(software: software)
            guard settings.policy != .requiredOnly else { return metadata }
            metadata.copyright = "  Test Owner "
            metadata.dateTimeOriginal = "2025:06:01 10:00:00"
            return metadata
        }
    }

    static func reference(_ spec: WatermarkSpec, id: String = "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6") throws -> ExportWatermarkReference {
        ExportWatermarkReference(id: id, specHash: FakeDigester().sha256(of: try spec.canonicalBytes()).hex, spec: spec)
    }

    @Test("A text watermark: the render gets the frozen spec with {year} and {copyright} resolved from the original (even with the “none” metadata policy); the provenance records the mark")
    func textTokensReachTheRender() async throws {
        let h = Harness(formats: ExportFormat.allCases, metadataReader: TokenMetadataReader())
        try await h.open()
        let photo = try h.photo(0)
        let reference = try Self.reference(.defaultTextSpec)
        for policy in [ExportMetadataPolicy.copyrightAndCapture, .requiredOnly] {
            let settings = ExportSettings(format: .jpeg, metadataPolicy: policy).with(watermark: reference)
            let job = try await h.queue([photo], settings: settings).jobID
            try await h.settle(job)
            let item = try #require(h.memory.items(job).first)
            #expect(item.state == .succeeded, "\(policy): \(item.outcomeCode ?? "") \(item.outcomeDetail ?? "")")
            let request = try #require(h.renderer.state.withLock { $0.requests.last })
            #expect(request.watermark?.text == "© 2025 Test Owner", "\(policy): \(request.watermark?.text ?? "nil")")
            #expect(request.watermark?.spec == reference.spec && request.watermark?.specHash == reference.specHash && request.watermark?.imageBytes == nil)
            let provenance = try S21aCoordinatorTests.provenance(h, item: item.itemID)
            #expect(provenance["outputOperators"] as? [String] == ["OP-WATERMARK-1"], "a watermark alone runs the stage")
            let mark = try #require(provenance["watermark"] as? [String: Any])
            #expect(mark["operatorID"] as? String == "OP-WATERMARK-1" && mark["specHash"] as? String == reference.specHash)
            #expect(mark["rect"] as? [Int] == [1, 2, 3, 4] && mark["fontPostScriptName"] as? String == "FakeFont")
        }
    }

    @Test("An image watermark: the bytes are read from the asset store by hash for each item; a missing image fails the item with sourceUnavailable and the watermark remedy, and no file is written")
    func imageAssetsByHash() async throws {
        let assets = MemoryAssets()
        let png = Data("fake png bytes".utf8)
        let hash = assets.put(png)
        let h = Harness(formats: ExportFormat.allCases, watermarkAssets: assets)
        try await h.open()
        let first = try h.photo(1)
        let second = try h.photo(2)
        let spec = WatermarkSpec.defaultImageSpec(WatermarkImageReference(sha256: hash, width: 400, height: 120, format: .png))
        let settings = ExportSettings(format: .tiff).with(watermark: try Self.reference(spec))
        let job = try await h.queue([first, second], settings: settings).jobID
        try await h.settle(job)
        #expect(h.memory.items(job).allSatisfy { $0.state == .succeeded })
        #expect(h.renderer.state.withLock { $0.requests.suffix(2).allSatisfy { $0.watermark?.imageBytes == png } })
        #expect(assets.reads.withLock { $0 } == 2, "read once per item, verified by the store")

        let missing = WatermarkSpec.defaultImageSpec(WatermarkImageReference(sha256: String(repeating: "c", count: 64), width: 400, height: 120,
                                                                              format: .png))
        let rendersBefore = h.renderer.renders
        let failed = try await h.queue([first], settings: ExportSettings(format: .tiff).with(watermark: try Self.reference(missing))).jobID
        try await h.settle(failed)
        let item = try #require(h.memory.items(failed).first)
        #expect(item.state == .failed && item.outcomeCode == PhotoErrorCode.sourceUnavailable.rawValue)
        #expect(item.outcomeDetail?.contains("watermark image is missing") == true, "\(item.outcomeDetail ?? "")")
        #expect(h.renderer.renders == rendersBefore, "nothing was rendered without the mark")
        #expect(h.destination.temporaries.isEmpty)
    }

    @Test("Without an asset store an image watermark fails the same way; a spec that does not match its hash fails with integrityFailure before any render")
    func integrity() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let photo = try h.photo(3)
        let image = WatermarkSpec.defaultImageSpec(WatermarkImageReference(sha256: String(repeating: "d", count: 64), width: 10, height: 10, format: .png))
        let noStore = try await h.queue([photo], settings: ExportSettings(format: .jpeg).with(watermark: try Self.reference(image))).jobID
        try await h.settle(noStore)
        #expect(h.memory.items(noStore).first?.outcomeCode == PhotoErrorCode.sourceUnavailable.rawValue)
        let forged = ExportWatermarkReference(id: "0f3c2a1e-5b6d-4c7e-8f90-a1b2c3d4e5f6", specHash: String(repeating: "e", count: 64),
                                              spec: .defaultTextSpec)
        let job = try await h.queue([photo], settings: ExportSettings(format: .jpeg).with(watermark: forged)).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .failed && item.outcomeCode == PhotoErrorCode.integrityFailure.rawValue)
        #expect(h.renderer.renders == 0)
    }

    @Test("An invalid watermark is refused at enqueue (invalidInput naming watermark.<field>); the frozen intent keeps the spec byte for byte")
    func enqueueAndFrozenIntent() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let photo = try h.photo(4)
        let invalid = ExportSettings(format: .jpeg).with(watermark: try Self.reference(.defaultTextSpec.with(opacity: 0)))
        do {
            _ = try await h.queue([photo], settings: invalid)
            Issue.record("an invalid watermark must be refused")
        } catch let error as PhotoError {
            #expect(error.code == .invalidInput && error.safeDiagnostic.contains("watermark.spec.opacity"), "\(error.safeDiagnostic)")
        }
        let reference = try Self.reference(.defaultTextSpec.with(anchor: .topLeft, rotation: 90))
        let settings = ExportSettings(format: .png).with(watermark: reference)
        let job = try await h.queue([photo], settings: settings).jobID
        try await h.settle(job)
        let recorded = try #require(h.memory.state.withLock { state in state.commands.values.first { $0.first == UInt8(ascii: "{") } })
        let intent = try JSONDecoder().decode(ExportJobIntent.self, from: recorded)
        #expect(intent.settings.watermark == reference, "the job keeps its own copy of the spec and its hash")
        #expect(try CanonicalJSON.encode(intent) == recorded, "decode then encode is byte-identical")
    }

    // MARK: WatermarkLibrary

    final class MemoryWatermarkFiles: WatermarkFileStore, @unchecked Sendable {
        let state = OSAllocatedUnfairLock<[String: WatermarkRecord]>(initialState: [:])
        var folderURL: URL { URL(fileURLWithPath: "/fake/Watermarks", isDirectory: true) }

        func list() throws -> [WatermarkFileEntry] {
            state.withLock { $0.values.sorted { $0.name < $1.name }.map { WatermarkFileEntry(fileName: "\($0.id).trwatermark.json", record: $0, problem: nil) } }
        }

        func save(_ record: WatermarkRecord) throws { state.withLock { $0[record.id] = record } }

        func delete(id: String) throws {
            guard state.withLock({ $0.removeValue(forKey: id) }) != nil else {
                throw PhotoError(.sourceUnavailable, safeDiagnostic: "the watermark file is already gone")
            }
        }
    }

    @Test("WatermarkLibrary: names are unique after NFC and case folding, an image watermark needs its asset in the store, saves are normalized, the reference's hash is the spec's")
    func library() async throws {
        let files = MemoryWatermarkFiles()
        let assets = MemoryAssets()
        let library = WatermarkLibrary(files: files, assets: assets, digester: FakeDigester())
        let first = try await library.save(WatermarkRecord.new(name: "Café", spec: .defaultTextSpec))
        do {
            try await library.save(WatermarkRecord.new(name: "CAFE\u{0301}", spec: .defaultTextSpec))
            Issue.record("a name that differs only by case and normalization must be refused")
        } catch let error as PhotoError {
            #expect(error.code == .invalidInput && error.detail == .targetExists)
        }
        // Renaming the same watermark to its own name is fine.
        _ = try await library.save(WatermarkRecord(id: first.id, name: "café", spec: first.spec.with(opacity: 70)))
        let image = WatermarkSpec.defaultImageSpec(WatermarkImageReference(sha256: String(repeating: "f", count: 64), width: 4, height: 4, format: .png))
        do {
            try await library.save(WatermarkRecord.new(name: "Logo", spec: image))
            Issue.record("an image watermark without its asset must be refused")
        } catch let error as PhotoError {
            #expect(error.code == .sourceUnavailable && error.safeDiagnostic == WatermarkErrors.imageMissing)
        }
        let hash = assets.put(Data("logo".utf8))
        let stored = WatermarkSpec(kind: .image, text: "dropped", shadow: true,
                                   image: WatermarkImageReference(sha256: hash, width: 4, height: 4, format: .png), sizePermille: 150, opacity: 60,
                                   anchor: .bottomRight, insetXPermille: 20, insetYPermille: 20)
        let logo = try await library.save(WatermarkRecord.new(name: "Logo", spec: stored))
        #expect(logo.spec.text == nil && !logo.spec.shadow, "saved normalized")
        let reference = try library.reference(for: logo)
        #expect(reference.specHash == FakeDigester().sha256(of: try logo.spec.canonicalBytes()).hex && reference.assetSHA256 == hash)
        #expect(reference.validationProblem() == nil)
        #expect(try await library.entries().count == 2)
        try await library.delete(id: logo.id)
        #expect(try await library.entries().compactMap(\.record?.name) == ["café"])
        #expect(await library.assetAvailable(sha256: hash), "deleting a watermark never deletes its image (a queued job may need it)")
    }
}
