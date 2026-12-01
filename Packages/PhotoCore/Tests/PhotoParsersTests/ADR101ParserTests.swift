import Foundation
import PhotoParsers
import Testing

/// ADR-101: the in-file lens-correction tags (synthetic files built to the layouts ExifTool reports for the
/// E-EMBEDDED-LENS survey files) and the strict decoder's `providerConfig.builtInLensCorrection`.
@Suite("ADR-101 embedded lens tags and recipe member")
struct ADR101ParserTests {
    // MARK: Byte builders (little-endian TIFF)

    static func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)] }
    static func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) } }
    static func be32(_ value: Int) -> [UInt8] { (0..<4).reversed().map { UInt8((value >> (8 * $0)) & 0xFF) } }

    /// One IFD entry: tag, type, count, 4-byte field.
    static func entry(_ tag: Int, _ type: Int, _ count: Int, _ field: [UInt8]) -> [UInt8] {
        le16(tag) + le16(type) + le32(count) + field + [UInt8](repeating: 0, count: 4 - field.count)
    }

    static func ifd(_ entries: [[UInt8]]) -> [UInt8] { le16(entries.count) + entries.flatMap { $0 } + le32(0) }

    static func ifdSize(_ count: Int) -> Int { 2 + 12 * count + 4 }

    /// An ARW-like file: IFD0 → SubIFD (NewSubfileType 0, 0x7036).
    static func sony(_ setting: Int?) -> [UInt8] {
        let sub = 8 + ifdSize(1)
        var subEntries = [entry(254, 4, 1, le32(0))]
        if let setting { subEntries.append(entry(0x7036, 3, 1, le16(setting))) }
        return [0x49, 0x49, 0x2A, 0x00] + le32(8) + ifd([entry(330, 4, 1, le32(sub))]) + ifd(subEntries)
    }

    /// A NEF-like file: IFD0 → SubIFD with NikonNEFInfo whose embedded TIFF holds DistortionInfo.
    static func nikon(_ value: UInt8) -> [UInt8] {
        let sub = 8 + ifdSize(1)
        let info = sub + ifdSize(2)
        var distortion = [UInt8](repeating: 0, count: 84)
        distortion.replaceSubrange(0..<4, with: Array("0100".utf8))
        distortion[4] = value
        let inner = [0x49, 0x49, 0x2A, 0x00] + le32(8) + ifd([entry(5, 7, 84, le32(8 + ifdSize(1)))]) + distortion
        let nefInfo = Array("Nikon".utf8) + [0, 1, 1, 0, 0] + inner
        return [0x49, 0x49, 0x2A, 0x00] + le32(8) + ifd([entry(330, 4, 1, le32(sub))])
            + ifd([entry(254, 4, 1, le32(0)), entry(0xC7D5, 7, nefInfo.count, le32(info))]) + nefInfo
    }

    /// A RAF-like file: the 0x64 pointer to a FujiIFD (TIFF) → 0xF000 → 0xF00B (SRATIONAL ×23).
    static func raf(coefficients: [Int]) -> [UInt8] {
        var head = Array("FUJIFILMCCD-RAW 0201FF383501".utf8)
        head += [UInt8](repeating: 0, count: 0x100 - head.count)
        let start = 0x100
        let sub = 8 + ifdSize(1)
        let data = sub + ifdSize(1)
        var values: [Int] = [400, 0] + [0, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100].map { $0 } // value 0, knots 1…11
        values = [400] + Array(values.dropFirst(2)) + coefficients
        let rationals = values.flatMap { le32($0) + le32(100) }
        let fuji = [0x49, 0x49, 0x2A, 0x00] + le32(8) + ifd([entry(0xF000, 4, 1, le32(sub))])
            + ifd([entry(0xF00B, 10, values.count, le32(data))]) + rationals
        head.replaceSubrange(0x64..<0x6C, with: be32(start) + be32(fuji.count))
        return head + fuji
    }

    /// A DNG: IFD0 is the raw image (NewSubfileType 0) with DNGVersion and OpcodeList3 (big-endian list).
    static func dng(_ opcodes: [(id: Int, flags: Int)]?) -> [UInt8] {
        var list: [UInt8] = []
        if let opcodes {
            list = be32(opcodes.count)
            for opcode in opcodes { list += be32(opcode.id) + be32(0x0103_0000) + be32(opcode.flags) + be32(4) + be32(0) }
        }
        var entries = [entry(254, 4, 1, le32(0)), entry(50706, 1, 4, [1, 6, 0, 0])]
        if opcodes != nil { entries.append(entry(51022, 7, list.count, list.count <= 4 ? list : le32(8 + ifdSize(3)))) }
        return [0x49, 0x49, 0x2A, 0x00] + le32(8) + ifd(entries) + (list.count <= 4 ? [] : list)
    }

    // MARK: Tags

    @Test("Sony 0x7036 in the raw SubIFD: Off, Auto, Auto fixed by lens, no parameters, absent")
    func sonyTag() {
        for setting in [0, 1, 17, 255] {
            let tags = EmbeddedLensTagReader.read(Self.sony(setting))
            #expect(tags.container == .tiff && tags.sonyDistortionCorrection == setting)
        }
        #expect(EmbeddedLensTagReader.read(Self.sony(nil)).sonyDistortionCorrection == nil)
    }

    @Test("Nikon NEFInfo DistortionInfo byte 4: Optional 1, Off 2, Required 3")
    func nikonTag() {
        for value: UInt8 in [0, 1, 2, 3] {
            #expect(EmbeddedLensTagReader.read(Self.nikon(value)).nikonDistortionCorrection == Int(value))
        }
    }

    @Test("Fujifilm FujiIFD 0xF00B: any non-zero coefficient (not the knots) is geometry")
    func fujiTag() {
        let withGeometry = EmbeddedLensTagReader.read(Self.raf(coefficients: [0, -117, -235, -345, -443, -527, -591, -632, -642, -642, -642]))
        #expect(withGeometry.container == .raf && withGeometry.fujifilmGeometryNonZero == true)
        let zero = EmbeddedLensTagReader.read(Self.raf(coefficients: [Int](repeating: 0, count: 11)))
        #expect(zero.fujifilmGeometryNonZero == false, "the X100F: knots but zero coefficients")
    }

    @Test("DNG OpcodeList3 of the main image: ids and flags; no list; containers by magic")
    func dngAndContainers() {
        let tags = EmbeddedLensTagReader.read(Self.dng([(1, 0), (3, 1), (9, 0)]))
        #expect(tags.container == .dng)
        #expect(tags.dngOpcodeList3 == [.init(id: 1, flags: 0), .init(id: 3, flags: 1), .init(id: 9, flags: 0)])
        #expect(EmbeddedLensTagReader.read(Self.dng(nil)).dngOpcodeList3 == nil)
        #expect(EmbeddedLensTagReader.read(Self.dng([])).dngOpcodeList3 == [])
        var orf = Self.sony(nil)
        orf.replaceSubrange(2..<4, with: [0x52, 0x4F])
        #expect(EmbeddedLensTagReader.read(orf).container == .orf)
        var rw2 = Self.sony(nil)
        rw2.replaceSubrange(2..<4, with: [0x55, 0x00])
        #expect(EmbeddedLensTagReader.read(rw2).container == .rw2)
        let cr3 = [0, 0, 0, 0x18] + Array("ftypcrx ".utf8) + [UInt8](repeating: 0, count: 16)
        #expect(EmbeddedLensTagReader.read(cr3).container == .isobmff)
    }

    @Test("Untrusted bytes: every truncation and a hostile opcode count are 'absent', never a crash")
    func truncations() {
        for file in [Self.sony(17), Self.nikon(3), Self.raf(coefficients: [Int](repeating: 5, count: 11)), Self.dng([(1, 0)])] {
            for length in stride(from: 0, to: file.count, by: 3) {
                _ = EmbeddedLensTagReader.read(Array(file.prefix(length)))
            }
        }
        var hostile = Self.dng([(1, 0)])
        let listStart = hostile.count - 24
        hostile.replaceSubrange(listStart..<(listStart + 4), with: Self.be32(0x7FFF_FFFF))
        #expect(EmbeddedLensTagReader.read(hostile).dngOpcodeList3 == nil)
        #expect(EmbeddedLensTagReader.read([]).container == .unknown)
    }

    // MARK: Strict recipe decoder

    static let asset = "00112233-4455-6677-8899-aabbccddeeff"

    static func recipe(_ provider: String) -> [UInt8] {
        Array(#"{"acceptedArtifacts":[],"graphVersion":1,"maskRoots":[],"operations":[],"profileDependencies":[],"providerConfig":\#(provider),"schemaVersion":1,"sourceAssetID":"\#(asset)"}"#.utf8)
    }

    @Test("providerConfig.builtInLensCorrection: exactly {policy, rule, value} on a camera RAW configuration")
    func strictMember() throws {
        let parsed = try RecipeDecoder.decode(Self.recipe(
            #"{"builtInLensCorrection":{"policy":1,"rule":"sonyInterchangeable","value":"off"},"decoderSelection":"providerDefault","kind":"cameraRaw"}"#
        ), expectedAssetID: Self.asset)
        #expect(parsed.builtInLensCorrection == ParsedBuiltInLensCorrection(policy: 1, rule: "sonyInterchangeable", enabled: false))
        #expect(parsed.providerConfig == .providerDefault(kind: "cameraRaw"))
        let pinned = try RecipeDecoder.decode(Self.recipe(
            #"{"builtInLensCorrection":{"policy":2,"rule":"aLaterRule","value":"on"},"decoderSelection":"pinned","decoderVersion":"8","kind":"cameraRaw","providerID":"apple.cirawfilter"}"#
        ), expectedAssetID: Self.asset)
        #expect(pinned.builtInLensCorrection == ParsedBuiltInLensCorrection(policy: 2, rule: "aLaterRule", enabled: true), "a later policy's rule still decodes")
        #expect(try RecipeDecoder.decode(Self.recipe(#"{"decoderSelection":"providerDefault","kind":"cameraRaw"}"#), expectedAssetID: Self.asset)
            .builtInLensCorrection == nil)
        let malformed = [
            #"{"builtInLensCorrection":{"policy":1,"rule":"x","value":"auto"},"decoderSelection":"providerDefault","kind":"cameraRaw"}"#,
            #"{"builtInLensCorrection":{"policy":0,"rule":"x","value":"on"},"decoderSelection":"providerDefault","kind":"cameraRaw"}"#,
            #"{"builtInLensCorrection":{"policy":1,"rule":"has space","value":"on"},"decoderSelection":"providerDefault","kind":"cameraRaw"}"#,
            #"{"builtInLensCorrection":{"policy":1,"rule":"x"},"decoderSelection":"providerDefault","kind":"cameraRaw"}"#,
            #"{"builtInLensCorrection":{"policy":1,"rule":"x","value":"on","extra":1},"decoderSelection":"providerDefault","kind":"cameraRaw"}"#,
            #"{"builtInLensCorrection":true,"decoderSelection":"providerDefault","kind":"cameraRaw"}"#,
            #"{"builtInLensCorrection":{"policy":1,"rule":"x","value":"on"},"provider":"imageio-rendered","version":1}"#,
        ]
        for provider in malformed {
            #expect(throws: ParseFailure.self, "\(provider)") { try RecipeDecoder.decode(Self.recipe(provider), expectedAssetID: Self.asset) }
        }
    }
}
