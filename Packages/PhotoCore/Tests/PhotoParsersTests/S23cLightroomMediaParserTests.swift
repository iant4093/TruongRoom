import Foundation
import PhotoParsers
import Testing

/// S23c: the bounded readers of Lightroom's side files (ADR-057): a preview level file (plain JPEG)
/// and a Smart Preview's DNG container. Every committed seed (Tests/Fixtures/fuzz-seeds/lrmedia,
/// written by Tests/Fuzz/make_lightroom_media_seeds.py with its expected outcome), hand-built
/// containers for each rule, and 10,000 seeded mutations per reader (the macOS half of
/// FuzzLightroomPreview / FuzzSmartPreviewDNG): typed failures only, never a trap.
@Suite("S23c Lightroom preview and Smart Preview readers")
struct S23cLightroomMediaParserTests {
    static let folder = LuaTableParserTests.seedFolder.deletingLastPathComponent().appending(path: "lrmedia", directoryHint: .isDirectory)

    static func expectations() throws -> [String: String] {
        let data = try Data(contentsOf: folder.appending(path: "expect.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
    }

    static func seeds(_ kind: String) -> [(name: String, bytes: [UInt8])] {
        let sub = folder.appending(path: kind, directoryHint: .isDirectory)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: sub.path(percentEncoded: false))) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        return names.compactMap { name in (try? Data(contentsOf: sub.appending(path: name))).map { ("\(kind)/\(name)", [UInt8]($0)) } }
    }

    /// "valid", the typed failure's kind, or "untyped" (a reader must never throw anything else).
    static func outcome(_ body: () throws -> Void) -> String {
        do {
            try body()
            return "valid"
        } catch let failure as ParseFailure {
            return failure.kind.rawValue
        } catch {
            return "untyped"
        }
    }

    // MARK: Committed seeds

    @Test("every committed JPEG seed has its expected outcome")
    func jpegSeeds() throws {
        let expect = try Self.expectations()
        let seeds = Self.seeds("jpeg")
        #expect(seeds.count >= 12, "the generator writes at least 12 JPEG seeds")
        for seed in seeds {
            let wanted = try #require(expect[seed.name], "\(seed.name) has an expectation")
            #expect(Self.outcome { _ = try LightroomPreviewFile.validate(seed.bytes) } == wanted, "\(seed.name)")
        }
    }

    @Test("every committed DNG seed has its expected outcome")
    func dngSeeds() throws {
        let expect = try Self.expectations()
        let seeds = Self.seeds("dng")
        #expect(seeds.count >= 16, "the generator writes at least 16 DNG seeds")
        for seed in seeds {
            let wanted = try #require(expect[seed.name], "\(seed.name) has an expectation")
            #expect(Self.outcome { _ = try SmartPreviewDNG.validate(seed.bytes, maximumLongEdge: 2560) } == wanted, "\(seed.name)")
        }
    }

    // MARK: JPEG rules

    /// A minimal well-formed baseline JPEG (one 8×8 gray block): SOI, DQT, SOF0, DHT, SOS, data, EOI.
    static func tinyJPEG(width: Int = 8, height: Int = 8, frame: UInt8 = 0xC0) -> [UInt8] {
        var bytes: [UInt8] = [0xFF, 0xD8]
        bytes += [0xFF, 0xDB, 0x00, 0x43, 0x00] + [UInt8](repeating: 1, count: 64)
        bytes += [0xFF, frame, 0x00, 0x0B, 0x08, UInt8(height >> 8), UInt8(height & 0xFF), UInt8(width >> 8), UInt8(width & 0xFF), 0x01, 0x01, 0x11, 0x00]
        // DC table 0 with one code (category 0) and AC table 0 with one code (EOB).
        bytes += [0xFF, 0xC4, 0x00, 0x14, 0x00, 0x01] + [UInt8](repeating: 0, count: 15) + [0x00]
        bytes += [0xFF, 0xC4, 0x00, 0x14, 0x10, 0x01] + [UInt8](repeating: 0, count: 15) + [0x00]
        bytes += [0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00]
        bytes += [0x00, 0x00]
        bytes += [0xFF, 0xD9]
        return bytes
    }

    @Test("a minimal baseline JPEG passes; its long side must equal the level's")
    func jpegBasics() throws {
        let facts = try LightroomPreviewFile.validate(Self.tinyJPEG(width: 32, height: 16))
        #expect(facts.width == 32 && facts.height == 16 && !facts.progressive && facts.scans == 1 && facts.longEdge == 32)
        #expect(try LightroomPreviewFile.validate(Self.tinyJPEG(width: 32, height: 16), expectedLongEdge: 32) == facts)
        #expect(Self.outcome { _ = try LightroomPreviewFile.validate(Self.tinyJPEG(width: 32, height: 16), expectedLongEdge: 320) } == "integrity")
        #expect(try LightroomPreviewFile.validate(Self.tinyJPEG(frame: 0xC2)).progressive)
    }

    @Test("JPEG rejections are typed", arguments: [
        ("truncated before EOI", "malformed"), ("trailing bytes", "malformed"), ("no SOI", "malformed"), ("too short", "malformed"),
        ("lossless frame", "unsupported"), ("second SOI", "malformed"), ("over 4 MiB", "limitExceeded"), ("side over 4096", "limitExceeded"),
        ("scan before frame", "malformed"), ("segment past end", "malformed"),
    ])
    func jpegRejections(_ name: String, _ kind: String) {
        var bytes = Self.tinyJPEG()
        switch name {
        case "truncated before EOI": bytes.removeLast(2)
        case "trailing bytes": bytes += [0x00]
        case "no SOI": bytes[1] = 0xD9
        case "too short": bytes = [0xFF, 0xD8]
        case "lossless frame": bytes = Self.tinyJPEG(frame: 0xC3)
        case "second SOI": bytes.insert(contentsOf: [0xFF, 0xD8], at: 2)
        case "over 4 MiB": bytes.insert(contentsOf: [0xFF, 0xFE, 0xFF, 0xFF] + [UInt8](repeating: 0x20, count: 65533), at: 2)
            while bytes.count <= LightroomPreviewFile.maximumBytes { bytes.insert(contentsOf: [0xFF, 0xFE, 0xFF, 0xFF] + [UInt8](repeating: 0x20, count: 65533), at: 2) }
        case "side over 4096": bytes = Self.tinyJPEG(width: 4097, height: 8)
        case "scan before frame":
            let sos: [UInt8] = [0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00]
            bytes.insert(contentsOf: sos + [0x00], at: 2)
        case "segment past end": bytes = [0xFF, 0xD8, 0xFF, 0xE1, 0x7F, 0xFF, 0x00]
        default: break
        }
        #expect(Self.outcome { _ = try LightroomPreviewFile.validate(bytes) } == kind, "\(name)")
    }

    // MARK: DNG rules

    /// A little-endian DNG builder for the rules (not a renderable DNG): IFD0 is the main image.
    struct DNG {
        var width = 64
        var height = 48
        var compression = 1
        var photometric = 34892
        var bits: [Int] = [16, 16, 16]
        var samples = 3
        var version: [UInt8] = [1, 4, 0, 0]
        var orientation = 1
        var tiled = false
        var tileSide = 16
        var omitStrips = false
        var loop = false
        var duplicateTag = false
        var extraEntries: [(tag: Int, type: Int, count: Int, value: Int)] = []

        func bytes() -> [UInt8] {
            var data: [UInt8] = [0x49, 0x49, 42, 0, 8, 0, 0, 0]
            let pixelBytes = 64
            var entries: [(tag: Int, type: Int, count: Int, value: [UInt8])] = []
            func short(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
            func long(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }
            entries.append((254, 4, 1, long(0)))
            entries.append((256, 4, 1, long(width)))
            entries.append((257, 4, 1, long(height)))
            entries.append((258, 3, bits.count, bits.flatMap(short)))
            entries.append((259, 3, 1, short(compression)))
            entries.append((262, 3, 1, short(photometric)))
            entries.append((274, 3, 1, short(orientation)))
            entries.append((277, 3, 1, short(samples)))
            let blocks = tiled ? ((width + tileSide - 1) / tileSide) * ((height + tileSide - 1) / tileSide) : 1
            // Placeholders for the block offsets: the image data sits after the IFD and its values.
            if tiled {
                entries.append((322, 3, 1, short(tileSide)))
                entries.append((323, 3, 1, short(tileSide)))
                entries.append((324, 4, blocks, []))
                entries.append((325, 4, blocks, []))
            } else if !omitStrips {
                entries.append((273, 4, 1, []))
                entries.append((279, 4, 1, long(pixelBytes)))
            }
            entries.append((50706, 1, 4, version))
            for extra in extraEntries { entries.append((extra.tag, extra.type, extra.count, long(extra.value))) }
            if duplicateTag { entries.append((256, 4, 1, long(width))) }
            entries.sort { $0.tag < $1.tag }
            let ifdSize = 2 + entries.count * 12 + 4
            var valueArea: [UInt8] = []
            let valueStart = 8 + ifdSize
            // Image data first in the value area so block offsets are known.
            let dataOffset = valueStart
            valueArea += [UInt8](repeating: 0x40, count: pixelBytes * blocks)
            var encoded: [UInt8] = short(entries.count)
            for entry in entries {
                var value = entry.value
                if entry.tag == 273 { value = long(dataOffset) }
                if entry.tag == 324 { value = (0..<blocks).flatMap { long(dataOffset + $0 * pixelBytes) } }
                if entry.tag == 325 { value = (0..<blocks).flatMap { _ in long(pixelBytes) } }
                encoded += short(entry.tag) + short(entry.type) + long(entry.count)
                if value.count <= 4 {
                    encoded += value + [UInt8](repeating: 0, count: 4 - value.count)
                } else {
                    encoded += long(valueStart + valueArea.count)
                    valueArea += value
                    if valueArea.count % 2 == 1 { valueArea.append(0) }
                }
            }
            encoded += long(loop ? 8 : 0)
            data += encoded + valueArea
            return data
        }
    }

    @Test("a minimal LinearRaw DNG passes, in strips and in tiles")
    func dngBasics() throws {
        let strips = try SmartPreviewDNG.validate(DNG().bytes(), maximumLongEdge: 2560)
        #expect(strips.width == 64 && strips.height == 48 && strips.encoding == "uncompressed" && !strips.tiled && strips.bitsPerSample == 16)
        var tiled = DNG()
        tiled.tiled = true
        let tiles = try SmartPreviewDNG.validate(tiled.bytes(), maximumLongEdge: 2560)
        #expect(tiles.tiled && tiles.longEdge == 64)
        var lossy = DNG()
        lossy.compression = 34892
        lossy.bits = [8, 8, 8]
        #expect(try SmartPreviewDNG.validate(lossy.bytes(), maximumLongEdge: 2560).encoding == "lossy-jpeg")
    }

    @Test("DNG rejections are typed")
    func dngRejections() {
        func kind(_ change: (inout DNG) -> Void, bound: Int = 2560) -> String {
            var dng = DNG()
            change(&dng)
            return Self.outcome { _ = try SmartPreviewDNG.validate(dng.bytes(), maximumLongEdge: bound) }
        }
        #expect(kind({ $0.width = 3000 }) == "limitExceeded", "larger than a Smart Preview")
        #expect(kind({ _ in }, bound: 32) == "limitExceeded", "a smaller bound")
        #expect(kind({ $0.compression = 5 }) == "unsupported", "LZW is not a known DNG compression here")
        #expect(kind({ $0.version = [2, 0, 0, 0] }) == "unsupported", "DNG major 2")
        #expect(kind({ $0.photometric = 2 }) == "malformed", "no raw main image")
        #expect(kind({ $0.bits = [12, 16, 16] }) == "malformed", "unequal bits")
        #expect(kind({ $0.bits = [4] }) == "malformed", "4-bit samples")
        #expect(kind({ $0.samples = 5 }) == "malformed")
        #expect(kind({ $0.orientation = 9 }) == "malformed")
        #expect(kind({ $0.omitStrips = true }) == "malformed", "no strips or tiles")
        #expect(kind({ $0.loop = true }) == "malformed", "an IFD loop")
        #expect(kind({ $0.duplicateTag = true }) == "malformed", "a tag twice")
        #expect(kind({ $0.width = 0 }) == "malformed")
        #expect(Self.outcome { _ = try SmartPreviewDNG.validate([0x49, 0x49, 43, 0, 8, 0, 0, 0, 0, 0], maximumLongEdge: 2560) } == "unsupported", "BigTIFF")
        #expect(Self.outcome { _ = try SmartPreviewDNG.validate([0x41, 0x41, 42, 0, 8, 0, 0, 0], maximumLongEdge: 2560) } == "malformed")
        var truncated = DNG().bytes()
        truncated.removeLast(10)
        #expect(Self.outcome { _ = try SmartPreviewDNG.validate(truncated, maximumLongEdge: 2560) } == "malformed", "a strip past the end")
    }

    // MARK: Mutations

    /// SplitMix64: a fixed-seed generator, so a failing mutation is reproducible.
    struct Mix {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(max(1, n))) }
    }

    static func mutate(_ base: [UInt8], _ random: inout Mix) -> [UInt8] {
        var bytes = base
        for _ in 0...random.below(4) {
            switch random.below(5) {
            case 0 where !bytes.isEmpty: bytes[random.below(bytes.count)] = UInt8(truncatingIfNeeded: random.next())
            case 1 where !bytes.isEmpty: bytes.removeSubrange(random.below(bytes.count)..<bytes.count)
            case 2: bytes.insert(UInt8(truncatingIfNeeded: random.next()), at: random.below(bytes.count + 1))
            case 3 where bytes.count > 4:
                let at = random.below(bytes.count - 4)
                for offset in 0..<4 { bytes[at + offset] = [0xFF, 0x00, 0x7F, 0x80][random.below(4)] }
            default: if !bytes.isEmpty { bytes.remove(at: random.below(bytes.count)) }
            }
        }
        return bytes
    }

    @Test("10,000 seeded mutations of the JPEG seeds: typed failures or bounded facts, never a trap")
    func jpegMutations() {
        var random = Mix(state: 0x5A23_C001)
        let bases = Self.seeds("jpeg").map(\.bytes) + [Self.tinyJPEG(width: 24, height: 9)]
        var accepted = 0
        for _ in 0..<10_000 {
            let bytes = Self.mutate(bases[random.below(bases.count)], &random)
            if let facts = try? LightroomPreviewFile.validate(bytes) {
                accepted += 1
                #expect((1...LightroomPreviewFile.maximumSide).contains(facts.width) && facts.scans >= 1)
            }
        }
        #expect(accepted < 10_000, "most mutations are rejected")
    }

    @Test("10,000 seeded mutations of the DNG seeds: typed failures or bounded facts, never a trap")
    func dngMutations() {
        var random = Mix(state: 0x5A23_C002)
        var tiled = DNG()
        tiled.tiled = true
        let bases = Self.seeds("dng").map(\.bytes) + [DNG().bytes(), tiled.bytes()]
        for _ in 0..<10_000 {
            let bytes = Self.mutate(bases[random.below(bases.count)], &random)
            if let facts = try? SmartPreviewDNG.validate(bytes, maximumLongEdge: 2560) {
                #expect(facts.longEdge <= 2560 && facts.encoding != "unknown" && (1...8).contains(facts.orientation))
            }
        }
    }
}
