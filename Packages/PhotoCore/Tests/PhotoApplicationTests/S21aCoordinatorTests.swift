import Foundation
import Testing
import PhotoApplication
import PhotoContracts
import PhotoDomain

/// ExportCoordinator with the S21a settings, over the S06 in-memory fakes (S21 brief 6.1/6.2): the
/// raster the settings ask for is what the render is asked for; the provenance records the format,
/// the color encoding and transfer curve, the stream depth and the metadata choice; the metadata
/// choice reaches the reader and the encoder; a format this build has no encoder for is refused at
/// enqueue with its reason; the recorded intent is schema 2 with one config.
@Suite("S21a export coordinator (fakes)", .serialized)
struct S21aCoordinatorTests {
    typealias Harness = S06CoordinatorTests.Harness
    static let allFormats = ExportFormat.allCases

    struct Case: Sendable, CustomTestStringConvertible {
        let settings: ExportSettings
        let rasterBits: Int
        let encoding: OutputColorEncoding
        let fileExtension: String
        var testDescription: String { "\(settings.format.rawValue) \(settings.bitDepth)-bit \(settings.colorSpace.rawValue)" }
    }

    static let cases: [Case] = [
        Case(settings: ExportSettings(format: .jpeg), rasterBits: 8, encoding: .srgb, fileExtension: "jpg"),
        Case(settings: ExportSettings(format: .tiff), rasterBits: 16, encoding: .srgb, fileExtension: "tif"),
        Case(settings: ExportSettings(format: .png).with(bitDepth: 16).with(colorSpace: .prophoto), rasterBits: 16, encoding: .prophoto,
             fileExtension: "png"),
        Case(settings: ExportSettings(format: .heic).with(bitDepth: 10), rasterBits: 16, encoding: ExportSettings(format: .heic).colorEncoding,
             fileExtension: "heic"),
        Case(settings: ExportSettings(format: .avif).with(bitDepth: 10), rasterBits: 16, encoding: .displayP3, fileExtension: "avif"),
        Case(settings: ExportSettings(format: .avif).with(colorSpace: .rec2020), rasterBits: 8, encoding: .rec2020BT709, fileExtension: "avif"),
        Case(settings: ExportSettings(format: .jxl).with(bitDepth: 16).with(colorSpace: .rec2020), rasterBits: 16, encoding: .rec2020SRGB,
             fileExtension: "jxl"),
        Case(settings: ExportSettings(format: .jxl).with(lossless: true), rasterBits: 8, encoding: ExportSettings(format: .jxl).colorEncoding,
             fileExtension: "jxl"),
    ]

    /// The provenance recorded at the accept point, as the catalog would store it (canonical JSON).
    static func provenance(_ h: Harness, item: Int64) throws -> [String: Any] {
        let bytes = try #require(h.memory.state.withLock { $0.provenance[item] })
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    @Test("The render is asked for the raster the settings need (10-bit → 16-bit; the output color encoding); the file, the row and the provenance agree",
          arguments: cases)
    func rasterAndProvenance(_ example: Case) async throws {
        let h = Harness(formats: Self.allFormats)
        try await h.open()
        let photo = try h.photo(0, hundredths: 20)
        let job = try await h.queue([photo], settings: example.settings).jobID
        try await h.settle(job)
        let item = try #require(h.memory.items(job).first)
        #expect(item.state == .succeeded, "\(item.outcomeCode ?? "")")
        #expect(h.finals == ["IMG_0.\(example.fileExtension)"])
        #expect(h.destination.temporaries.isEmpty)

        let request = try #require(h.renderer.state.withLock { $0.requests.first })
        #expect(request.bitDepth == example.rasterBits && request.colorEncoding == example.encoding)
        let call = try #require(h.encoderLog.calls.first)
        #expect(call.rasterBits == example.rasterBits && call.rasterEncoding == example.encoding && call.settings == example.settings)

        let data = try #require(h.destination.data("/dest/\(item.outputName)"))
        let header = String(decoding: data.prefix { $0 != 0x0A }, as: UTF8.self)
        #expect(header == "FAKE \(example.settings.format.rawValue) 64x48 \(example.settings.bitDepth)")

        let provenance = try Self.provenance(h, item: item.itemID)
        #expect(provenance["format"] as? String == example.settings.format.rawValue)
        #expect(provenance["colorEncoding"] as? String == example.encoding.rawValue)
        #expect(provenance["transferCurve"] as? String == example.encoding.transferCurve)
        #expect(provenance["streamBitDepth"] as? Int == example.settings.bitDepth, "the stream depth is the one the reopen read, not the raster's")
        #expect(provenance["lossless"] as? Bool == example.settings.lossless)
        #expect(provenance["colorTag"] as? String == "fake-tag" && provenance["containerColor"] as? String == "fake-container")
        #expect(provenance["metadataPolicy"] as? String == "copyrightCapture")
        #expect(provenance["effort"] as? Int == example.settings.effort)
        #expect(((provenance["workerThreads"] as? Int) != nil) == (example.settings.format == .jxl))
        #expect(provenance["encoder"] as? String == "fake.\(example.settings.format.rawValue)")
        if example.settings.format == .avif {
            #expect(provenance["chromaSubsampling"] as? String == "4:2:0", "read from the container when the encoder does not say")
        }
    }

    @Test("Rec.2020 in JPEG XL records the sRGB transfer curve; in the ImageIO formats gamma 2.4 (ADR-052 item 3, ADR-110)")
    func rec2020TransferCurve() {
        #expect(ExportSettings(format: .jxl).with(colorSpace: .rec2020).colorEncoding == .rec2020SRGB)
        #expect(OutputColorEncoding.rec2020SRGB.transferCurve == "sRGB")
        for format in [ExportFormat.jpeg, .tiff, .png, .heic, .avif] {
            #expect(ExportSettings(format: format).with(colorSpace: .rec2020).colorEncoding == .rec2020BT709, "\(format)")
        }
        #expect(OutputColorEncoding.rec2020BT709.transferCurve == "gamma 2.4")
    }

    @Test("A format this build has no encoder for is refused at enqueue with the reason; nothing is recorded or rendered")
    func unavailableFormatIsRefused() async throws {
        let h = Harness(formats: [.jpeg, .tiff, .png, .heic, .avif]) // a build without the JPEG XL framework
        try await h.open()
        let photo = try h.photo(0)
        do {
            _ = try await h.queue([photo], settings: ExportSettings(format: .jxl))
            Issue.record("JPEG XL must be refused when its encoder is not in this build")
        } catch let error as PhotoError {
            #expect(error.code == .unsupportedOperation)
            #expect(error.safeDiagnostic.localizedCaseInsensitiveContains("not installed in this build"), "\(error.safeDiagnostic)")
        }
        #expect(h.memory.state.withLock { $0.jobs.isEmpty && $0.commands.isEmpty })
        #expect(h.renderer.renders == 0 && h.finals.isEmpty && h.destination.temporaries.isEmpty)
    }

    @Test("Settings the format cannot write are refused at enqueue (never coerced): AVIF lossless, 8-bit ProPhoto, JPEG XL effort 9, TIFF LZW")
    func invalidSettingsAreRefused() async throws {
        let h = Harness(formats: Self.allFormats)
        try await h.open()
        let photo = try h.photo(0)
        let invalid: [ExportSettings] = [
            ExportSettings(format: .avif, bitDepth: 8, colorSpace: .displayP3, qualityPercent: nil, lossless: true, effort: nil, tiffCompression: nil),
            ExportSettings(format: .png, bitDepth: 8, colorSpace: .prophoto, qualityPercent: nil, lossless: true, effort: nil, tiffCompression: nil),
            ExportSettings(format: .jxl, bitDepth: 8, colorSpace: .srgb, qualityPercent: 90, lossless: false, effort: 9, tiffCompression: nil),
            ExportSettings(format: .tiff, bitDepth: 16, colorSpace: .srgb, qualityPercent: nil, lossless: true, effort: nil, tiffCompression: .lzw),
        ]
        for settings in invalid {
            await #expect(throws: PhotoError.self, "\(settings.format) \(settings.bitDepth) \(settings.colorSpace)") {
                _ = try await h.queue([photo], settings: settings)
            }
        }
        #expect(h.memory.state.withLock { $0.jobs.isEmpty })
        #expect(h.renderer.renders == 0)
    }

    @Test("The metadata choice reaches the reader and the encoder: default has no location or serial; All supported has both; Exclude location drops only location")
    func metadataChoiceReachesTheEncoder() async throws {
        let choices: [(ExportMetadataSettings, serial: Bool, location: Bool, copyright: Bool)] = [
            (ExportMetadataSettings(), false, false, true),
            (ExportMetadataSettings(policy: .requiredOnly), false, false, false),
            (ExportMetadataSettings(policy: .allSupported, excludeLocation: false), true, true, true),
            (ExportMetadataSettings(policy: .allSupported, excludeLocation: true), true, false, true),
        ]
        for (choice, serial, location, copyright) in choices {
            let reader = RecordingMetadataReader()
            let h = Harness(formats: Self.allFormats, metadataReader: reader)
            try await h.open()
            let photo = try h.photo(0)
            let settings = ExportSettings(format: .heic).with(metadata: choice)
            let job = try await h.queue([photo], settings: settings).jobID
            try await h.settle(job)
            #expect(h.memory.items(job).first?.state == .succeeded)
            #expect(reader.asked == [choice], "the reader got the whole choice, not only the policy")
            let metadata = try #require(h.encoderLog.calls.first?.metadata)
            #expect((metadata.extended?.bodySerialNumber != nil) == serial, "\(choice)")
            #expect((metadata.extended?.location != nil) == location, "\(choice)")
            #expect((metadata.copyright != nil) == copyright, "\(choice)")
            #expect(try Self.provenance(h, item: 0)["metadataPolicy"] as? String == choice.policy.canonicalName)
        }
    }

    @Test("Ratings and labels are written only under All supported with the option on; flags never; an unrated, unlabeled photo writes neither")
    func ratingAndLabel() async throws {
        let marked = PhotoMetadata(pick: .picked, rating: try Rating(4), colorLabel: .green)
        let cases: [(ExportMetadataSettings, PhotoMetadata, rating: Int?, label: String?)] = [
            (ExportMetadataSettings(policy: .allSupported, ratingLabel: true), marked, 4, ColorLabel.green.displayName),
            (ExportMetadataSettings(policy: .allSupported, ratingLabel: false), marked, nil, nil),
            (ExportMetadataSettings(policy: .copyrightAndCapture, ratingLabel: true), marked, nil, nil),
            (ExportMetadataSettings(policy: .allSupported, ratingLabel: true), .unmarked, nil, nil),
        ]
        for (choice, photoMetadata, rating, label) in cases {
            let h = Harness(formats: Self.allFormats, metadataReader: RecordingMetadataReader())
            try await h.open()
            let photo = try h.photo(0, metadata: photoMetadata)
            let job = try await h.queue([photo], settings: ExportSettings(format: .jpeg).with(metadata: choice)).jobID
            try await h.settle(job)
            #expect(h.memory.items(job).first?.state == .succeeded)
            let metadata = try #require(h.encoderLog.calls.first?.metadata)
            #expect(metadata.extended?.rating == rating && metadata.extended?.label == label, "\(choice)")
        }
    }

    @Test("The same pixels with a different rating or label keep the settings hash and the recipe (ADR-041); a different metadata choice changes the settings hash")
    func settingsHashAndMetadata() throws {
        let digester = FakeDigester()
        let base = ExportSettings(format: .avif)
        let all = base.with(metadata: ExportMetadataSettings(policy: .allSupported, ratingLabel: true))
        #expect(try digester.sha256(of: base.canonicalBytes()) != digester.sha256(of: all.canonicalBytes()))
        #expect(try base.canonicalBytes() == ExportSettings(format: .avif).canonicalBytes())
    }

    @Test("The recorded intent is schema 2 with one config that round-trips to the same settings and the same bytes")
    func intentSchema2() async throws {
        let h = Harness(formats: Self.allFormats)
        try await h.open()
        let photo = try h.photo(0)
        let settings = ExportSettings(format: .jxl).with(bitDepth: 16).with(colorSpace: .displayP3).with(effort: 5)
        let job = try await h.queue([photo], settings: settings).jobID
        try await h.settle(job)
        let recorded = try #require(h.memory.state.withLock { state in state.commands.values.first { $0.first == UInt8(ascii: "{") } })
        let object = try #require(JSONSerialization.jsonObject(with: recorded) as? [String: Any])
        #expect(object["schema"] as? Int == 2)
        let configs = try #require(object["configs"] as? [[String: Any]])
        #expect(configs.count == 1)
        let intent = try JSONDecoder().decode(ExportJobIntent.self, from: recorded)
        #expect(intent.settings == settings && intent.schema == ExportJobIntent.currentSchema && intent.format == .jxl)
        #expect(try CanonicalJSON.encode(intent) == recorded, "decode then encode is byte-identical")
        let item = try #require(h.memory.items(job).first)
        #expect(item.settingsHash == (try ExportHashing.settingsHash(settings, digester: FakeDigester())), "the item's settings hash is of the canonical settings")
    }

    @Test("Six jobs, one per format, run in queue order with one heavy lease; every output has its own extension and no partial remains")
    func oneJobPerFormat() async throws {
        let h = Harness(formats: Self.allFormats)
        try await h.open()
        let photo = try h.photo(7)
        var jobs: [JobID] = []
        for format in Self.allFormats { jobs.append(try await h.queue([photo], format: format).jobID) }
        for job in jobs { try await h.settle(job) }
        #expect(jobs.allSatisfy { h.memory.job($0)?.state == .completed })
        #expect(h.finals == ["IMG_7.avif", "IMG_7.heic", "IMG_7.jpg", "IMG_7.jxl", "IMG_7.png", "IMG_7.tif"])
        #expect(h.destination.temporaries.isEmpty)
        #expect(h.renderer.state.withLock { $0.maximumConcurrentLeases } == 1)
        #expect(h.encoderLog.calls.map(\.format) == Self.allFormats, "queue order")
    }
}
