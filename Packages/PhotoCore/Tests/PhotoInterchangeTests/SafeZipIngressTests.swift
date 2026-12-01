import Foundation
@testable import PhotoInterchange
import Testing

/// S22a A2: safe ZIP pack ingress (document 26 limits; the sixteen EXP-003 adversarial cases
/// re-created as committed synthetic archives, a declared-size bomb, and the ADR-054.1 "other
/// files are listed" pack). Every refusal is a typed ``ZipRejection``; nothing is ever written
/// outside the staging folder, and no entry path becomes a file name.
@Suite("S22a safe ZIP ingress")
struct SafeZipIngressTests {
    /// Extracts a committed pack into a fresh staging folder and returns the outcome and the
    /// files the extraction left there.
    static func ingest(_ name: String, limits: SafeZipLimits = .standard) throws -> (Result<StagedPack, ZipRejection>, [String], Scratch) {
        let scratch = try Scratch("zip")
        let staging = scratch.root.appending(path: "staging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let outcome: Result<StagedPack, ZipRejection>
        do {
            outcome = .success(try SafeZipIngress.extract(archiveAt: Vectors.url("packs/" + name), into: staging, limits: limits))
        } catch let rejection as ZipRejection {
            outcome = .failure(rejection)
        } catch {
            outcome = .failure(ZipRejection(.extractionFailed))
        }
        return (outcome, scratch.files(), scratch)
    }

    @Test("Every committed pack meets its stated verdict (the sixteen EXP-003 cases, the bomb and the listed-files pack)")
    func committedPacks() throws {
        let packs = try Vectors.section("packs")
        #expect(packs.keys.filter { $0.hasPrefix("zip-") }.count == 17)
        for (name, facts) in packs.sorted(by: { $0.key < $1.key }) {
            let verdict = try #require(facts["verdict"] as? String)
            let (outcome, files, scratch) = try Self.ingest(name)
            defer { scratch.remove() }
            switch outcome {
            case .success(let pack):
                #expect(verdict == "accept", "\(name) was accepted")
                #expect(pack.members.count == facts["members"] as? Int, "\(name) members")
                #expect(pack.skipped.count == facts["skipped"] as? Int, "\(name) skipped")
                // Members are staged flat as 0000.xmp, 0001.xmp …: no entry path names a file.
                #expect(files == (0..<pack.members.count).map { String(format: "staging/%04ld.xmp", $0) }, "\(name): \(files)")
                for member in pack.members {
                    let staged = try Data(contentsOf: member.stagedURL)
                    #expect(staged.count == member.byteLength && member.byteLength > 0 && member.byteLength <= 8 << 20)
                }
            case .failure(let rejection):
                #expect("reject:" + rejection.code.rawValue == verdict, "\(name): \(rejection)")
                #expect(!rejection.reason.contains("tv-") && !rejection.reason.contains("readme"), "\(name): the reason quotes an entry name")
                // A refused pack leaves at most its own partial files inside the staging folder; the
                // owner (the registry) removes that folder. Nothing appears anywhere else.
                #expect(files.allSatisfy { $0.hasPrefix("staging/") && $0.hasSuffix(".xmp") }, "\(name): \(files)")
            }
        }
    }

    @Test("The valid nested pack yields the exact bytes of its members, in directory order")
    func exactPayload() throws {
        let (outcome, _, scratch) = try Self.ingest("zip-01-valid-nested.zip")
        defer { scratch.remove() }
        let pack = try outcome.get()
        #expect(pack.members.map(\.path) == [
            "Test Vectors/tv-01-exposure-only.xmp", "Test Vectors/More/tv-02-global-color.xmp",
            "Test Vectors/More/Deep/tv-05-adaptive-with-global.xmp",
        ])
        for (member, name) in zip(pack.members, ["tv-01-exposure-only.xmp", "tv-02-global-color.xmp", "tv-05-adaptive-with-global.xmp"]) {
            let staged = [UInt8](try Data(contentsOf: member.stagedURL)), original = try Vectors.bytes("presets/" + name)
            #expect(staged == original, "\(name)")
        }
    }

    @Test("ADR-054.1: files that are not .xmp and macOS archive metadata are listed as skipped and never extracted")
    func otherFilesAreListed() throws {
        let (outcome, files, scratch) = try Self.ingest("pack-with-other-files.zip")
        defer { scratch.remove() }
        let pack = try outcome.get()
        #expect(pack.members.map(\.path) == ["Pack/tv-01-exposure-only.xmp", "Pack/tv-11-look.xmp", "Pack/tv-05-adaptive-with-global.xmp"])
        #expect(pack.skipped.map(\.path) == ["Pack/readme.txt", "Pack/.DS_Store", "__MACOSX/Pack/._tv-01-exposure-only.xmp"])
        #expect(pack.skipped.map(\.reason) == ["not an .xmp file", "macOS archive metadata", "macOS archive metadata"])
        #expect(files.count == 3)
    }

    @Test("Limits are enforced from the archive's declarations before extraction, and from the bytes during it")
    func limits() throws {
        func code(_ name: String, _ limits: SafeZipLimits) throws -> ZipRejection.Code? {
            let (outcome, _, scratch) = try Self.ingest(name, limits: limits)
            scratch.remove()
            if case .failure(let rejection) = outcome { return rejection.code }
            return nil
        }
        #expect(try code("zip-01-valid-nested.zip", SafeZipLimits(maximumEntries: 4)) == nil, "a directory and three files")
        #expect(try code("zip-01-valid-nested.zip", SafeZipLimits(maximumEntries: 3)) == .tooManyEntries)
        #expect(try code("zip-01-valid-nested.zip", SafeZipLimits(maximumEntryBytes: 600)) == .memberTooLarge)
        #expect(try code("zip-01-valid-nested.zip", SafeZipLimits(maximumTotalBytes: 3_000)) == .totalTooLarge)
        #expect(try code("zip-01-valid-nested.zip", SafeZipLimits(maximumPathBytes: 20)) == .pathTooLong)
        #expect(try code("zip-01-valid-nested.zip", SafeZipLimits(maximumArchiveBytes: 1_000)) == .archiveTooLarge)
        #expect(try code("zip-01-valid-nested.zip", SafeZipLimits(chunkBytes: 7)) == nil, "tiny chunks give the same bytes")
        // The bomb passes every declared check (1 KiB declared) and is stopped by the first chunk.
        #expect(try code("zip-17-declared-size-bomb.zip", .standard) == .sizeExceedsDeclared)
    }

    @Test("Path rules, one by one")
    func pathRules() {
        func code(_ path: String, directory: Bool = false) -> ZipRejection.Code? {
            do {
                try SafeZipIngress.validate(path, isDirectory: directory, position: 1, limits: .standard)
                return nil
            } catch let rejection as ZipRejection {
                return rejection.code
            } catch {
                return nil
            }
        }
        #expect(code("a/b/c.xmp") == nil && code("folder/", directory: true) == nil && code("é/ü.xmp") == nil)
        #expect(code("") == .emptyPath)
        #expect(code("/a.xmp") == .absolutePath)
        #expect(code("a\\b.xmp") == .backslash)
        #expect(code("C:/a.xmp") == .drivePath && code("a:b.xmp") == .drivePath)
        #expect(code("a/../b.xmp") == .pathSegment && code("../b.xmp") == .pathSegment && code("a/./b.xmp") == .pathSegment)
        #expect(code("a//b.xmp") == .pathSegment && code("a/") == .pathSegment, "a file path may not end in a slash")
        #expect(code("a\u{0}b.xmp") == .nulInPath)
        #expect(code(String(repeating: "p", count: 1_021) + ".xmp") == .pathTooLong)
        #expect(code(String(repeating: "p", count: 1_020) + ".xmp") == nil)
        #expect(SafeZipIngress.isArchiveMetadata("__MACOSX/a/._b.xmp") && SafeZipIngress.isArchiveMetadata("a/.DS_Store"))
        #expect(!SafeZipIngress.isArchiveMetadata("a/b.xmp") && !SafeZipIngress.isArchiveMetadata("a/MACOSX/b.xmp"))
    }

    @Test("Not a ZIP at all, an empty file and a missing file are unreadable archives")
    func unreadable() throws {
        let scratch = try Scratch("zip-unreadable")
        defer { scratch.remove() }
        let staging = scratch.root.appending(path: "staging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        func code(_ url: URL) -> ZipRejection.Code? {
            do {
                _ = try SafeZipIngress.extract(archiveAt: url, into: staging)
                return nil
            } catch let rejection as ZipRejection {
                return rejection.code
            } catch {
                return nil
            }
        }
        let text = scratch.root.appending(path: "not-a-zip.zip")
        try Data("TruongRoom test vector: not a ZIP archive, only text".utf8).write(to: text)
        let empty = scratch.root.appending(path: "empty.zip")
        try Data().write(to: empty)
        #expect(code(text) == .unreadableArchive && code(empty) == .unreadableArchive)
        #expect(code(scratch.root.appending(path: "missing.zip")) == .unreadableArchive)
        #expect(code(Vectors.url("presets/tv-01-exposure-only.xmp")) == .unreadableArchive, "an XMP file is not a pack")
    }

    @Test("Cancellation stops the extraction with a typed refusal")
    func cancellation() throws {
        let scratch = try Scratch("zip-cancel")
        defer { scratch.remove() }
        do {
            _ = try SafeZipIngress.extract(archiveAt: Vectors.url("packs/zip-01-valid-nested.zip"), into: scratch.root, isCancelled: { true })
            Issue.record("a cancelled extraction returned a pack")
        } catch let rejection as ZipRejection {
            #expect(rejection.code == .cancelled)
        }
    }

    @Test("Bounded mutation (macOS engine for ZIP, C22-9): 400 seeded mutations of valid packs end in a pack or a typed refusal, inside staging")
    func mutations() throws {
        let scratch = try Scratch("zip-mutation")
        defer { scratch.remove() }
        let seeds = try ["zip-01-valid-nested.zip", "pack-with-other-files.zip", "zip-10-symlink.zip"].map { try Vectors.bytes("packs/" + $0) }
        var state: UInt64 = 0x5EED_2204
        func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        var accepted = 0
        var refused: [ZipRejection.Code: Int] = [:]
        for iteration in 0..<400 {
            var bytes = seeds[Int(next() % UInt64(seeds.count))]
            for _ in 0..<(1 + Int(next() % 3)) {
                let position = Int(next() % UInt64(bytes.count))
                switch next() % 4 {
                case 0: bytes[position] ^= UInt8(1 << (next() % 8))
                case 1: bytes[position] = UInt8(truncatingIfNeeded: next())
                case 2: bytes = Array(bytes.prefix(max(position, 1)))
                default: bytes.insert(UInt8(truncatingIfNeeded: next()), at: position)
                }
            }
            let archive = scratch.root.appending(path: "m\(iteration).zip")
            let staging = scratch.root.appending(path: "s\(iteration)", directoryHint: .isDirectory)
            try Data(bytes).write(to: archive)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            do {
                let pack = try SafeZipIngress.extract(archiveAt: archive, into: staging)
                #expect(!pack.members.isEmpty && pack.members.allSatisfy { $0.byteLength <= 8 << 20 })
                accepted += 1
            } catch let rejection as ZipRejection {
                refused[rejection.code, default: 0] += 1
            }
            // Whatever happened, only flat NNNN.xmp files exist, and only inside this staging folder.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: staging.path(percentEncoded: false))) ?? []
            #expect(names.allSatisfy { $0.count == 8 && $0.hasSuffix(".xmp") && $0.dropLast(4).allSatisfy(\.isNumber) }, "\(names)")
            try FileManager.default.removeItem(at: staging)
            try FileManager.default.removeItem(at: archive)
        }
        print("T4 SafeZipIngress iterations=400 accepted=\(accepted) refused=\(refused.map { "\($0.key.rawValue):\($0.value)" }.sorted())")
        #expect(accepted + refused.values.reduce(0, +) == 400)
        #expect(!refused.isEmpty, "the mutations reach refusals")
        #expect(scratch.files().isEmpty, "nothing is left outside the removed staging folders")
    }
}
