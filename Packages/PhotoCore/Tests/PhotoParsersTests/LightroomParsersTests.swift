import Foundation
import PhotoParsers
import Testing

/// S23a: the Lightroom-specific readers on top of the Lua parser: the length + zlib framing of
/// history steps and snapshots, the develop-settings summary (masks, profile, look, classifier
/// leaves) and the smart-rule summary. Synthetic inputs only.
@Suite("Lightroom catalog parsers")
struct LightroomParsersTests {
    static let blobFolder = LuaTableParserTests.seedFolder.deletingLastPathComponent().appending(path: "lrblob", directoryHint: .isDirectory)

    static func blobFailure(_ bytes: [UInt8], cap: Int = LightroomBlob.maximumLuaLength) -> ParseFailure? {
        do {
            _ = try LightroomBlob.inflate(bytes, maximumDecodedLength: cap)
            return nil
        } catch {
            return (error as Any) as? ParseFailure
        }
    }

    static let develop = """
        s = {
        \tProcessVersion = "15.4",
        \tCameraProfile = "Camera Faithful",
        \tExposure2012 = 0.35,
        \tLensProfileEnable = 1,
        \tLensProfileName = "Synthetic Lens Profile",
        \tLensBlur = {  },
        \tLook = {
        \t\tName = "Adobe Color",
        \t\tGroup = {
        \t\t\t["x-default"] = "Profiles",
        \t\t},
        \t},
        \tToneCurvePV2012 = {
        \t\t0,
        \t\t0,
        \t\t255,
        \t\t255,
        \t},
        \tMaskGroupBasedCorrections = {
        \t\t{
        \t\t\tWhat = "Correction",
        \t\t\tLocalExposure2012 = -0.25,
        \t\t\tCorrectionMasks = {
        \t\t\t\t{
        \t\t\t\t\tWhat = "Mask/CircularGradient",
        \t\t\t\t\tMaskInverted = true,
        \t\t\t\t},
        \t\t\t\t{
        \t\t\t\t\tWhat = "Mask/Image",
        \t\t\t\t\tMaskSubType = 3,
        \t\t\t\t\tMaskSubCategoryID = 2,
        \t\t\t\t\tMaskInverted = false,
        \t\t\t\t},
        \t\t\t},
        \t\t},
        \t\t{
        \t\t\tWhat = "Correction",
        \t\t\tCorrectionMasks = {
        \t\t\t\t{
        \t\t\t\t\tWhat = "Mask/Image",
        \t\t\t\t\tMaskSubType = 1,
        \t\t\t\t},
        \t\t\t\t{
        \t\t\t\t\tWhat = "Mask/Gradient",
        \t\t\t\t},
        \t\t\t\t{
        \t\t\t\t\tWhat = "Mask/Paint",
        \t\t\t\t},
        \t\t\t\t{
        \t\t\t\t\tWhat = "Mask/RangeMask",
        \t\t\t\t},
        \t\t\t\t{
        \t\t\t\t\tWhat = "Mask/FutureKind",
        \t\t\t\t},
        \t\t\t},
        \t\t},
        \t},
        \tPreset = {
        \t\tAmount = 0.8,
        \t\tParameters = {
        \t\t\tMaskGroupBasedCorrections = {
        \t\t\t\t{
        \t\t\t\t\tCorrectionMasks = {
        \t\t\t\t\t\t{
        \t\t\t\t\t\t\tWhat = "Mask/Image",
        \t\t\t\t\t\t\tMaskSubType = 2,
        \t\t\t\t\t\t},
        \t\t\t\t\t},
        \t\t\t\t},
        \t\t\t},
        \t\t},
        \t},
        }

        """

    // MARK: Framing

    @Test("Round trip; the header is the big-endian decoded length")
    func blobRoundTrip() throws {
        let text = Array(Self.develop.utf8)
        let framed = try LightroomBlob.deflate(text)
        #expect(Array(framed.prefix(4)) == [0, 0, UInt8(text.count >> 8), UInt8(text.count & 0xFF)])
        #expect(framed[4] == 0x78, "zlib framed")
        #expect(try LightroomBlob.inflate(framed) == text)
    }

    @Test("All committed framing seeds end in their expect.json outcome (framing, then the Lua parser)")
    func blobSeeds() throws {
        let data = try Data(contentsOf: Self.blobFolder.appending(path: "expect.json"))
        let expectations = try #require(try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        #expect(expectations.count == 15)
        for (name, entry) in expectations.sorted(by: { $0.key < $1.key }) {
            let bytes = [UInt8](try Data(contentsOf: Self.blobFolder.appending(path: name)))
            var outcome = "ok"
            do {
                _ = try LuaTableParser.parse(try LightroomBlob.inflate(bytes))
            } catch {
                outcome = ((error as Any) as? ParseFailure)?.kind.rawValue ?? "untyped"
            }
            #expect(outcome == entry["expect"] as? String, "\(name): \(outcome)")
        }
    }

    @Test("Declared-length bounds, truncation, trailing bytes, corruption and a bomb")
    func blobRejections() throws {
        let text = Array(Self.develop.utf8)
        let framed = try LightroomBlob.deflate(text)
        func redeclared(_ length: Int) -> [UInt8] {
            [UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)] + framed.dropFirst(4)
        }
        #expect(Self.blobFailure(redeclared(text.count - 1))?.kind == .limitExceeded, "decodes to more than declared")
        #expect(Self.blobFailure(redeclared(text.count + 1))?.kind == .malformed, "decodes to fewer than declared")
        #expect(Self.blobFailure(redeclared(0))?.kind == .limitExceeded)
        #expect(Self.blobFailure(redeclared(LightroomBlob.maximumLuaLength + 1))?.kind == .limitExceeded)
        #expect(Self.blobFailure(redeclared(0xFFFF_FFFF))?.kind == .limitExceeded, "a 4 GiB declaration allocates nothing")
        #expect(Self.blobFailure(framed, cap: text.count - 1)?.kind == .limitExceeded, "the caller's cap applies")
        #expect(Self.blobFailure(framed, cap: text.count) == nil)
        #expect(Self.blobFailure(framed + [0])?.kind == .malformed, "trailing byte")
        #expect(Self.blobFailure(Array(framed.dropLast(4)))?.kind == .malformed, "missing trailer")
        #expect(Self.blobFailure(Array(framed.prefix(9)))?.kind == .malformed, "shorter than header + stream")
        #expect(Self.blobFailure([])?.kind == .malformed)
        var corrupted = framed
        corrupted[corrupted.count - 1] ^= 0xFF
        #expect(Self.blobFailure(corrupted)?.kind == .integrity, "bad Adler-32")
        // 16 MiB of zeros declared as 8 MiB: refused without growing past the declared buffer.
        let bomb = try LightroomBlob.deflate([UInt8](repeating: 0, count: 16 << 20))
        #expect(bomb.count < 40_000)
        let lying: [UInt8] = [0x00, 0x80, 0x00, 0x00] + Array(bomb.dropFirst(4))
        #expect(Self.blobFailure(lying)?.kind == .limitExceeded)
    }

    // MARK: Develop settings

    @Test("Summary: masks from the top-level correction groups only, profile, look, lens and preset record")
    func developSummary() throws {
        let summary = try LightroomDevelopSettings.summarize(Array(Self.develop.utf8))
        #expect(summary.processVersion == "15.4")
        #expect(summary.cameraProfile == "Camera Faithful")
        #expect(summary.lookName == "Adobe Color")
        #expect(summary.lensProfileEnabled && summary.hasLensProfileName)
        #expect(summary.hasAppliedPresetRecord)
        #expect(summary.localCorrectionCount == 2)
        #expect(summary.masks == [
            LightroomMaskComponent(shape: .radialGradient, subType: nil, subCategory: nil, inverted: true),
            LightroomMaskComponent(shape: .image, subType: 3, subCategory: 2, inverted: false),
            LightroomMaskComponent(shape: .image, subType: 1, subCategory: nil, inverted: false),
            LightroomMaskComponent(shape: .linearGradient, subType: nil, subCategory: nil, inverted: false),
            LightroomMaskComponent(shape: .brush, subType: nil, subCategory: nil, inverted: false),
            LightroomMaskComponent(shape: .range, subType: nil, subCategory: nil, inverted: false),
            LightroomMaskComponent(shape: .unknown, subType: nil, subCategory: nil, inverted: false),
        ], "the copy inside the applied-preset record is not counted")
        #expect(summary.topLevelFieldCount == 10)
    }

    @Test("Leaves use the field table's lua_path syntax with [i]/[j] placeholders")
    func developLeaves() throws {
        let summary = try LightroomDevelopSettings.summarize(Array(Self.develop.utf8))
        let leaves = Dictionary(summary.leaves.map { ($0.path, $0.value) }, uniquingKeysWith: { first, _ in first })
        #expect(leaves["s.Exposure2012"] == .number("0.35"))
        #expect(leaves["s.CameraProfile"] == .string("Camera Faithful"))
        #expect(leaves["s.LensBlur"] == .emptyTable)
        #expect(leaves["s.Look.Group[\"x-default\"]"] == .string("Profiles"))
        #expect(leaves["s.ToneCurvePV2012[i]"] == .number("0"))
        #expect(leaves["s.MaskGroupBasedCorrections[i].LocalExposure2012"] == .number("-0.25"))
        #expect(leaves["s.MaskGroupBasedCorrections[i].CorrectionMasks[j].What"] == .string("Mask/CircularGradient"))
        #expect(leaves["s.MaskGroupBasedCorrections[i].CorrectionMasks[j].MaskInverted"] == .bool(true))
        #expect(leaves["s.Preset.Parameters.MaskGroupBasedCorrections[i].CorrectionMasks[j].MaskSubType"] == .number("2"))
        #expect(summary.leaves.filter { $0.path == "s.ToneCurvePV2012[i]" }.count == 4)
        #expect(!summary.leavesTruncated)
    }

    @Test("Absent and odd shapes: no masks, numeric process version, string look, long strings, the leaf cap")
    func developEdges() throws {
        let plain = try LightroomDevelopSettings.summarize(Array("s = { ProcessVersion = 11, Look = \"Plain\", LensProfileEnable = false, Preset = {  }, MaskGroupBasedCorrections = \"text\" }".utf8))
        #expect(plain.processVersion == "11" && plain.lookName == "Plain" && !plain.lensProfileEnabled && !plain.hasAppliedPresetRecord)
        #expect(plain.masks.isEmpty && plain.localCorrectionCount == 0 && plain.cameraProfile == nil)
        let empty = try LightroomDevelopSettings.summarize(Array("s = {  }".utf8))
        #expect(empty.leaves == [LightroomDevelopLeaf(path: "s", value: .emptyTable)] && empty.topLevelFieldCount == 0)
        let long = String(repeating: "x", count: LightroomDevelopSettings.maximumLeafStringBytes + 1)
        let longLeaf = try LightroomDevelopSettings.summarize(Array("s = { Name = \"\(long)\", Look = { Name = \"\" } }".utf8))
        #expect(longLeaf.leaves.first?.value == .longString(byteCount: 257) && longLeaf.lookName == nil)
        let many = (0..<5000).map { "\($0)" }.joined(separator: ", ")
        let capped = try LightroomDevelopSettings.summarize(Array("s = { Dabs = { \(many) } }".utf8))
        #expect(capped.leaves.count == LightroomDevelopSettings.maximumLeaves && capped.leavesTruncated)
        // Out-of-range selector identifiers are dropped, never clamped.
        let odd = try LightroomDevelopSettings.summarize(Array("s = { MaskGroupBasedCorrections = { { CorrectionMasks = { { What = \"Mask/Image\", MaskSubType = 1.5, MaskSubCategoryID = -2, MaskInverted = 1 } } } } }".utf8))
        #expect(odd.masks == [LightroomMaskComponent(shape: .image, subType: nil, subCategory: nil, inverted: true)])
    }

    @Test("A long key or deep nesting ends the leaf list as truncated: no path exceeds its bound, so paths never multiply memory")
    func developLongPaths() throws {
        // A 100,000-byte key over 5,000 items: without the bound, 4,096 leaves × 100 KB of path.
        let key = String(repeating: "k", count: 100_000)
        let items = (0..<5000).map { "\($0)" }.joined(separator: ", ")
        let long = try LightroomDevelopSettings.summarize(Array("s = { Exposure2012 = 0.5, [\"\(key)\"] = { \(items) }, Contrast2012 = 10 }".utf8))
        #expect(long.leavesTruncated)
        #expect(long.leaves == [LightroomDevelopLeaf(path: "s.Exposure2012", value: .number("0.5"))], "the list is the prefix before the long path")
        #expect(long.topLevelFieldCount == 3, "the summary itself still reads every top-level field")
        // Thirty nested 53-byte names: the path would pass 1 KiB at the 19th level.
        let name = "abcdefghijklmnopqrstuvwxyz_abcdefghijklmnopqrstuvwxyz"
        let deep = "s = { " + String(repeating: "\(name) = { ", count: 30) + "x = 1" + String(repeating: " }", count: 30) + " }"
        let nested = try LightroomDevelopSettings.summarize(Array(deep.utf8))
        #expect(nested.leavesTruncated && nested.leaves.isEmpty)
        // Ordinary Camera Raw paths are far below the bound.
        let ordinary = try LightroomDevelopSettings.summarize(Array(Self.develop.utf8))
        #expect(!ordinary.leavesTruncated)
        #expect(ordinary.leaves.allSatisfy { $0.path.utf8.count <= LightroomDevelopSettings.maximumPathBytes })
    }

    @Test("A document that is not `s = {…}` is refused; parser failures pass through typed")
    func developRejections() {
        func failure(_ text: String) -> ParseFailure? {
            do {
                _ = try LightroomDevelopSettings.summarize(Array(text.utf8))
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        #expect(failure("properties = { }")?.reason == "unexpected top-level name")
        #expect(failure("{ }")?.reason == "unexpected top-level name")
        #expect(failure("s = " + String(repeating: "{ ", count: 40) + String(repeating: "}", count: 40))?.kind == .limitExceeded)
        #expect(failure("s = { a = os.exit() }")?.kind == .unsupported)
    }

    // MARK: Smart rules

    @Test("Smart rules: rules, nested groups and distinct criteria; values are not kept")
    func smartRules() throws {
        let text = "s = {\n\t{\n\t\tcriteria = \"rating\",\n\t\toperation = \">=\",\n\t\tvalue = 3,\n\t},\n\t{\n\t\t{\n\t\t\tcriteria = \"keywords\",\n\t\t\toperation = \"any\",\n\t\t\tvalue = \"private words\",\n\t\t},\n\t\t{\n\t\t\tcriteria = \"rating\",\n\t\t\toperation = \"==\",\n\t\t\tvalue = 5,\n\t\t},\n\t\tcombine = \"union\",\n\t},\n\t{ criteria = 7, operation = \"==\" },\n\t\"stray\",\n\t{  },\n\tcombine = \"intersect\",\n}\n"
        let summary = try LightroomSmartRules.summarize(Array(text.utf8))
        #expect(summary.ruleCount == 3 && summary.groupCount == 1 && summary.unreadableItems == 3)
        #expect(summary.criteria == ["rating", "keywords"])
        let none = try LightroomSmartRules.summarize(Array("s = { combine = \"intersect\", }".utf8))
        #expect(none.ruleCount == 0 && none.criteria.isEmpty)
    }
}

/// S23a T4: seeded mutation tests of the Lua-table parser and the Lightroom framing on macOS, in
/// every build (document 26 GAP-26; brief: 10,000 fixed-seed mutations; this suite runs the T4
/// budget of 50,000). Coverage-guided fuzzing runs on Linux (FuzzLuaTable, FuzzLightroomBlob in
/// `.github/workflows/fuzz-parsers.yml`). Engine here: none (seeded mutation).
@Suite("T4 seeded mutation tests: Lua tables and Lightroom framing", .serialized)
struct LuaMutationTests {
    static let tokens: [[UInt8]] = [
        "{", "}", "[", "]", "=", ",", ";", "\"", "'", "\\", "\\\n", "\\065", "\\x41", "true", "false", "nil", "s = ", "[\"x-default\"]",
        "What", "Mask/Image", "CorrectionMasks", "e-05", "-", "--", ".", "[[", "0x", "return ", "1e999", "9007199254740993", "\u{FEFF}",
    ].map { Array($0.utf8) } + [[0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xFF], [0x00]]

    /// One mutation: bit flip, byte set, insert, delete, duplicate a slice, truncate, splice a
    /// Lua token, or splice part of another seed.
    static func mutate(_ input: [UInt8], others: [[UInt8]], rng: inout SplitMix64) -> [UInt8] {
        var bytes = input
        for _ in 0..<(1 + Int(rng.next() % 4)) {
            let position = bytes.isEmpty ? 0 : Int(rng.next() % UInt64(bytes.count))
            switch rng.next() % 8 {
            case 0 where !bytes.isEmpty:
                bytes[position] ^= UInt8(1 << (rng.next() % 8))
            case 1 where !bytes.isEmpty:
                bytes[position] = UInt8(truncatingIfNeeded: rng.next())
            case 2:
                bytes.insert(UInt8(truncatingIfNeeded: rng.next()), at: min(position, bytes.count))
            case 3 where !bytes.isEmpty:
                bytes.remove(at: position)
            case 4 where !bytes.isEmpty:
                let end = min(bytes.count, position + 1 + Int(rng.next() % 16))
                bytes.insert(contentsOf: bytes[position..<end], at: end)
            case 5:
                bytes = Array(bytes.prefix(position))
            case 6:
                bytes.insert(contentsOf: tokens[Int(rng.next() % UInt64(tokens.count))], at: min(position, bytes.count))
            default:
                if let other = others.randomElement(using: &rng), !other.isEmpty {
                    let start = Int(rng.next() % UInt64(other.count))
                    let end = min(other.count, start + 1 + Int(rng.next() % 32))
                    bytes.insert(contentsOf: other[start..<end], at: min(position, bytes.count))
                }
            }
        }
        return bytes
    }

    /// The committed seeds of one folder (Tests/Fixtures/fuzz-seeds/<folder>), without
    /// expect.json and without empty files.
    static func seeds(_ folder: String) -> [[UInt8]] {
        let root = LuaTableParserTests.seedFolder.deletingLastPathComponent().appending(path: folder, directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)))?.sorted() ?? []
        return names.filter { $0 != "expect.json" && !$0.hasPrefix(".") }.compactMap { name in
            (try? Data(contentsOf: root.appending(path: name))).map { [UInt8]($0) }
        }.filter { !$0.isEmpty }
    }

    static func run(seed: UInt64, corpus: [[UInt8]], _ body: ([UInt8]) -> ParseFailure?) -> ParserMutationTests.Tally {
        var rng = SplitMix64(seed: seed)
        var tally = ParserMutationTests.Tally()
        let clock = ContinuousClock()
        let start = clock.now
        while tally.iterations < ParserMutationTests.iterations, clock.now - start < ParserMutationTests.budget {
            let base = corpus[Int(rng.next() % UInt64(corpus.count))]
            let input = rng.next() % 50 == 0
                ? (0..<Int(rng.next() % 512)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
                : mutate(base, others: corpus, rng: &rng)
            if let failure = body(input) {
                tally.rejected[failure.kind, default: 0] += 1
            } else {
                tally.accepted += 1
            }
            tally.iterations += 1
        }
        let elapsed = clock.now - start
        tally.seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return tally
    }

    @Test("LuaTableParser: 50,000 seeded mutations end in a bounded tree or a typed failure; summaries never trap")
    func luaTable() {
        let corpus = Self.seeds("lua")
        #expect(corpus.count == 49, "the 50 committed seeds without the empty one")
        var violations = 0
        var slowest = 0.0
        let clock = ContinuousClock()
        let tally = Self.run(seed: 0x5EED_23A3, corpus: corpus) { input in
            let started = clock.now
            defer {
                let elapsed = clock.now - started
                slowest = max(slowest, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
            }
            do {
                let document = try LuaTableParser.parse(input)
                if let summary = try? LightroomDevelopSettings.summarize(document), summary.leaves.count > LightroomDevelopSettings.maximumLeaves {
                    violations += 1
                }
                _ = try? LightroomSmartRules.summarize(document)
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 LuaTableParser \(tally) slowestSeconds=\(String(format: "%.4f", slowest))")
        #expect(violations == 0)
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0 && (tally.rejected[.malformed] ?? 0) > 0 && (tally.rejected[.unsupported] ?? 0) > 0, "\(tally)")
        #expect(slowest < 1, "no input takes a second (libFuzzer -timeout budget)")
    }

    @Test("LightroomBlob: 50,000 seeded mutations of framed streams end in exactly the declared bytes or a typed failure")
    func lightroomBlob() throws {
        let corpus = Self.seeds("lrblob")
        #expect(corpus.count == 15)
        // 64 KiB here, so a mutated declared length never allocates more than that per input.
        let cap = 1 << 16
        var violations = 0
        let tally = Self.run(seed: 0x5EED_23A4, corpus: corpus) { input in
            do {
                let decoded = try LightroomBlob.inflate(input, maximumDecodedLength: cap)
                let declared = Int(input[0]) << 24 | Int(input[1]) << 16 | Int(input[2]) << 8 | Int(input[3])
                if decoded.count != declared || declared > cap { violations += 1 }
                _ = try LuaTableParser.parse(decoded)
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 LightroomBlob \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= ParserMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.rejected.values.reduce(0, +) > 0, "\(tally)")
    }
}
