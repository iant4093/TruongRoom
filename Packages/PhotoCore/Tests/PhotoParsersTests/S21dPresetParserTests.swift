import Foundation
import PhotoParsers
import Testing

/// T21-10 (parser half) and T21-11 (grammar half), S21 brief 6.2: the strict export preset
/// decoder and the filename template parser on the committed synthetic seeds, on hand-made
/// edge cases, and under seeded mutation (the bounded macOS complement of the Linux libFuzzer
/// targets `FuzzExportPresetDecoder` and `FuzzFilenameTemplateParser`).
@Suite("S21d export preset decoder and filename template parser", .serialized)
struct S21dPresetParserTests {
    /// The committed seed files by name.
    static func seeds(_ folder: String) -> [String: [UInt8]] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/fuzz-seeds/\(folder)", directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)))?.sorted() ?? []
        var result: [String: [UInt8]] = [:]
        for name in names {
            if let data = try? Data(contentsOf: root.appending(path: name)) { result[name] = [UInt8](data) }
        }
        return result
    }

    /// A valid preset in the canonical shape (the same one the seed generator writes).
    static func preset(
        id: String = "00000001-0000-4000-8000-000000000001", name: String = "Web", mode: String = "specific",
        folder: String = #"{"bookmark":"c3ludGhldGlj","name":"Exports"}"#, subfolder: String = "null",
        template: String = "{originalStem}{variantSuffix}", templateVersion: Int = 2, schema: Int = 1, settingsSchema: Int = 2,
        extraTopLevel: String = "", effort: String = "null", format: String = "jpeg", quality: String = "90", lossless: String = "false"
    ) -> [UInt8] {
        let settings = #"{"bitDepth":8,"colorSpace":"srgb","effort":"# + effort + #","format":""# + format + #"","lossless":"# + lossless
            + #","metadata":{"excludeLocation":true,"keywords":false,"policy":"copyrightCapture","ratingLabel":false},"quality":"# + quality
            + #","resize":{"a":null,"b":null,"dontEnlarge":true,"mode":"none","ppi":240,"unit":"px"},"schema":"# + String(settingsSchema)
            + #","sharpening":{"amount":"standard","medium":"none"},"tiffCompression":null,"watermark":null}"#
        let text = #"{"destination":{"folder":"# + folder + #","mode":""# + mode + #"","subfolder":"# + subfolder + #"},"#
            + extraTopLevel + #""group":null,"id":""# + id + #"","name":""# + name + #"","#
            + #""naming":{"custom":null,"start":1,"template":""# + template + #"","templateVersion":"# + String(templateVersion) + #"},"#
            + #""schema":"# + String(schema) + #","settings":"# + settings + "}"
        return Array(text.utf8)
    }

    /// Untyped on purpose: a trailing closure's thrown type is inferred as `any Error`, so a
    /// `throws(ParseFailure)` parameter would not accept `{ _ = try … }`. Any non-ParseFailure
    /// error reads as nil kind, which no expectation accepts as a refusal.
    static func kind(_ body: () throws -> Void) -> ParseFailure.Kind? {
        do {
            try body()
            return nil
        } catch {
            return (error as? ParseFailure)?.kind
        }
    }

    // MARK: T21-10 decoder

    @Test("T21-10: the committed seeds decode or are refused exactly as the generator documents")
    func seedOutcomes() throws {
        let seeds = Self.seeds("export-preset")
        #expect(seeds.count == 14, "make_export_preset_seeds.py writes 14 preset seeds (13 and 14 since batch B1-D)")
        for name in ["01-jpeg-web.json", "02-avif-same-folder.json", "03-jxl-lossless-subfolder.json", "04-tiff16-sequence.json",
                     "05-unicode-name.json", "06-png-all-metadata.json", "07-v1-template.json", "09-jxl-effort-9.json",
                     "10-avif-lossless.json"] {
            let bytes = try #require(seeds[name])
            #expect(Self.kind { _ = try ExportPresetDecoder.decode(bytes) } == nil, "\(name) decodes (validate() judges 09 and 10)")
        }
        let newer = try #require(seeds["08-newer-schema.json"])
        let badTemplate = try #require(seeds["11-bad-template.json"])
        let folderOnSame = try #require(seeds["12-folder-on-same.json"])
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(newer) } == .unsupported)
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(badTemplate) } == .malformed)
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(folderOnSame) } == .malformed)
        let effort = try ExportPresetDecoder.decode(try #require(seeds["09-jxl-effort-9.json"]))
        #expect(effort.settings.effort == 9 && effort.settings.format == "jxl", "kept exactly as stored for validate() to refuse")
        let web = try ExportPresetDecoder.decode(try #require(seeds["01-jpeg-web.json"]))
        #expect(web.settings.resize.a == "2048" && web.settings.resize.mode == "longEdge" && web.destination.folderName == "Exports")
        let unicode = try ExportPresetDecoder.decode(try #require(seeds["05-unicode-name.json"]))
        #expect(unicode.name == "Ünïcödé 写真 📷")
        // Batch B1-D: settings schema 2's watermark carries the frozen spec (S21 brief 5.2); S21a's shape without it is malformed.
        let marked = try ExportPresetDecoder.decode(try #require(seeds["13-watermark-text.json"]))
        #expect(marked.settings.watermark?.spec.kind == "text" && marked.settings.watermark?.spec.sizePermille == 30)
        let withoutSpec = try #require(seeds["14-watermark-without-spec.json"])
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(withoutSpec) } == .malformed)
    }

    @Test("T21-10: exact keys at every level; newer schemas are unsupported; bounds and types are malformed or limitExceeded")
    func strictness() {
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset()) } == nil)
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(extraTopLevel: #""extra":1,"#)) } == .malformed, "unknown key")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(schema: 2)) } == .unsupported, "newer preset schema")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(schema: 0)) } == .malformed)
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(settingsSchema: 3)) } == .unsupported, "newer settings schema")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(templateVersion: 3)) } == .unsupported, "newer template version")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(id: "00000001-0000-4000-8000-00000000000A")) } == .malformed,
                "uppercase id")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(name: "   ")) } == .malformed, "blank name")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(name: "a\\u0007b")) } == .malformed, "control character")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(mode: "cloud")) } == .unsupported, "unknown destination mode")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(mode: "chooseLater")) } == .malformed,
                "a folder outside a specific destination")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(mode: "chooseLater", folder: "null", subfolder: #""Masters""#)) } == nil)
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(folder: #"{"bookmark":"c3ludGhldGlj=","name":"x"}"#)) } == .malformed,
                "non-canonical base64")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(quality: "101")) } == .malformed)
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(quality: "90.5")) } == .malformed)
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(Self.preset(template: "{originalStem")) } == .malformed)
        // A duplicate key anywhere is refused by StrictJSON.
        var duplicate = Self.preset()
        duplicate.insert(contentsOf: Array(#""name":"x","#.utf8), at: 1)
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(duplicate) } == .malformed)
        // Over 256 KiB: refused before parsing.
        let large = Self.preset(subfolder: "\"" + String(repeating: "a", count: 300_000) + "\"")
        #expect(Self.kind { _ = try ExportPresetDecoder.decode(large) } == .limitExceeded)
    }

    // MARK: T21-11 template grammar

    @Test("T21-11: every token of each version, escapes, Unicode literals; v2 tokens are refused in v1; refusals never guess")
    func templateGrammar() throws {
        let all = "{originalStem}{originalNumber}{seq:3}{seq:4,10}{date:YYYY}{date:MM}{date:DD}{date:YYYYMMDD}{time:HHmmss}{camera}{custom}"
        let v1 = try FilenameTemplateParser.parse(all, version: 1)
        #expect(v1.segments.count == 11 && v1.version == 1)
        let v2 = try FilenameTemplateParser.parse(all + "{total}{variantSuffix}{title}{preset}{width}{height}", version: 2)
        #expect(v2.segments.count == 17)
        #expect(FilenameTemplateParser.tokenNames(version: 1).count == 7 && FilenameTemplateParser.tokenNames(version: 2).count == 13)
        let escaped = try FilenameTemplateParser.parse("{{a}} b-{originalStem} 写真", version: 2)
        #expect(escaped.segments == [.literal("{a} b-"), .token(name: "originalStem", arguments: []), .literal(" 写真")])
        #expect(try FilenameTemplateParser.parse("{seq:4,10}", version: 2).segments == [.token(name: "seq", arguments: ["4", "10"])])

        let refused: [(String, Int, ParseFailure.Kind)] = [
            ("{preset}", 1, .malformed), ("{unknown}", 2, .malformed), ("{originalStem", 2, .malformed), ("a}b", 2, .malformed),
            ("a/b", 2, .malformed), ("a:b", 2, .malformed), ("a\u{0}b", 2, .malformed), ("a\u{7}b", 2, .malformed), ("", 2, .malformed),
            ("{seq}", 2, .malformed), ("{seq:0}", 2, .malformed), ("{seq:10}", 2, .malformed), ("{seq:3,01}", 2, .malformed),
            ("{seq:3,-1}", 2, .malformed), ("{seq:3,1000000000}", 2, .malformed), ("{date}", 2, .malformed), ("{date:YY}", 2, .malformed),
            ("{time:HHmm}", 2, .malformed), ("{camera:x}", 2, .malformed), ("{1abc}", 2, .malformed), ("{a{b}}", 2, .malformed),
            ("{originalStem}", 3, .unsupported), ("{originalStem}", 0, .unsupported),
            (String(repeating: "a", count: 1025), 2, .limitExceeded),
            (String(repeating: "{width}x", count: 70), 2, .limitExceeded),
        ]
        for (text, version, kind) in refused {
            #expect(Self.kind { _ = try FilenameTemplateParser.parse(text, version: version) } == kind, "\(text.prefix(40)) v\(version)")
        }
        // Invalid UTF-8 bytes.
        #expect(Self.kind { _ = try FilenameTemplateParser.parse(bytes: [0x61, 0xC0, 0xAF], version: 2) } == .malformed)
        // The template seeds: 01–05 parse, 06–08 are refused.
        let seeds = Self.seeds("filename-template")
        #expect(seeds.count == 8)
        for (name, bytes) in seeds {
            let outcome = Self.kind { _ = try FilenameTemplateParser.parse(bytes: Array(bytes.dropFirst()), version: Int(bytes[0])) }
            #expect((outcome == nil) == (name < "06"), "\(name): \(String(describing: outcome))")
        }
    }

    // MARK: Seeded mutation (T4 pattern)

    @Test("T4: 50,000 seeded mutations of preset files end in a preset that keeps its invariants or a typed failure")
    func presetMutations() {
        var corpus = Array(Self.seeds("export-preset").values)
        if corpus.isEmpty { corpus = [Self.preset()] }
        var violations = 0
        let tally = ParserMutationTests.run(seed: 0x5EED_21D1, corpus: corpus) { input in
            do {
                let preset = try ExportPresetDecoder.decode(input)
                if preset.schema != 1 || preset.settings.schema != 2 || preset.id.utf8.count != 36 { violations += 1 }
                if preset.destination.folderBookmark != nil && preset.destination.mode != "specific" { violations += 1 }
                if (try? FilenameTemplateParser.parse(preset.naming.templateText, version: preset.naming.template.version)) != preset.naming.template {
                    violations += 1
                }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 ExportPresetDecoder \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0 && tally.rejected.values.reduce(0, +) > 0, "\(tally)")
    }

    @Test("T4: 50,000 seeded mutations of templates end in a template that keeps the grammar or a typed failure")
    func templateMutations() {
        var corpus = Array(Self.seeds("filename-template").values)
        if corpus.isEmpty { corpus = [[2] + Array("{originalStem}{variantSuffix}".utf8)] }
        var violations = 0
        let tally = ParserMutationTests.run(seed: 0x5EED_21D2, corpus: corpus) { input in
            guard let first = input.first else { return ParseFailure(.malformed, "empty") }
            do {
                let template = try FilenameTemplateParser.parse(bytes: Array(input.dropFirst()), version: Int(first % 4))
                let names = FilenameTemplateParser.tokenNames(version: template.version)
                for segment in template.segments {
                    switch segment {
                    case .literal(let text):
                        if text.isEmpty || text.unicodeScalars.contains(where: FilenameTemplateParser.isForbiddenLiteral) { violations += 1 }
                    case .token(let name, _):
                        if !names.contains(name) { violations += 1 }
                    }
                }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 FilenameTemplateParser \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0, "\(tally)")
    }
}
