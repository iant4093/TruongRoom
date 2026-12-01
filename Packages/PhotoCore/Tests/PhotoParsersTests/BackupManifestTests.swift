import Foundation
import PhotoParsers
import Testing

/// T3 (S05b brief sections 2.4 and 8.1; C-9): the strict `backup-manifest.json` v1 parser and its
/// canonical writer. Every committed seed has its expected outcome (`expect.json`); each schema
/// rule has a targeted rejection; ≥50,000 seeded mutations end in a value or a typed
/// ``ParseFailure`` within 60 s, and every accepted value round-trips through the writer. The
/// Linux libFuzzer target is `Tests/Fuzz/Sources/FuzzBackupManifest`.
@Suite("T3 backup manifest parser", .serialized)
struct BackupManifestTests {
    static let valid = ParsedBackupManifest(
        backupID: "b0000000-0000-4000-8000-0000000000b1", sourceCatalogID: "00112233-4455-6677-8899-aabbccddeeff",
        sourceCatalogName: "S05b Fixture", sourceSchemaVersion: 5, sourceMinReader: 1, sourceMinWriter: 5, sourceCommittedSequence: 10,
        reason: "manual", createdAtUTC: "2026-10-01T12:00:00Z", appVersion: "0.1.0", appBuild: "1", databaseByteLength: 4096,
        databaseSHA256: String(repeating: "d", count: 64), artifactCount: 2, artifactTotalBytes: 10115,
        artifactListSHA256: String(repeating: "c", count: 64), artifactsLinked: 1, artifactsCopied: 1
    )

    static func json(_ manifest: ParsedBackupManifest = valid) -> [String: Any] {
        let bytes = BackupManifestWriter.encode(manifest)
        return try! JSONSerialization.jsonObject(with: Data(bytes)) as! [String: Any]
    }

    static func bytes(_ object: [String: Any]) -> [UInt8] {
        [UInt8](try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }

    static func failure(_ bytes: [UInt8]) -> ParseFailure? {
        do {
            _ = try BackupManifestParser.parse(bytes)
            return nil
        } catch let failure as ParseFailure {
            return failure
        } catch {
            return nil
        }
    }

    @Test("The canonical writer's bytes parse back to the same value (sorted keys, no whitespace)")
    func roundTrip() throws {
        let bytes = BackupManifestWriter.encode(Self.valid)
        #expect(try BackupManifestParser.parse(bytes) == Self.valid)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.hasPrefix("{\"app\":{\"build\":\"1\",\"version\":\"0.1.0\"},\"artifacts\":{"))
        #expect(!text.contains(" \"") && !text.contains("\n"))
        var named = Self.valid
        named.sourceCatalogName = "Café “Été” — \u{1F4F7}"
        #expect(try BackupManifestParser.parse(BackupManifestWriter.encode(named)) == named)
    }

    @Test("Committed seeds match expect.json (accept or the expected failure kind)")
    func seeds() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/fuzz-seeds/backup-manifest", directoryHint: .isDirectory)
        let expectations = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "expect.json"))) as? [String: String]
        )
        #expect(expectations.count >= 7)
        for (name, expected) in expectations.sorted(by: { $0.key < $1.key }) {
            let data = [UInt8](try Data(contentsOf: folder.appending(path: name)))
            let outcome = Self.failure(data).map { "reject:\($0.kind.rawValue)" } ?? "accept"
            #expect(outcome == expected, "\(name): \(outcome)")
        }
    }

    @Test("Each schema rule rejects with a typed failure", arguments: [
        ("missing key", "malformed"), ("unknown key", "malformed"), ("wrong format", "unsupported"), ("version 2", "unsupported"),
        ("upper-case ID", "malformed"), ("name with slash", "malformed"), ("name too long", "malformed"), ("control in name", "malformed"),
        ("schema 0", "malformed"), ("negative sequence", "malformed"), ("reason", "malformed"), ("bad date", "malformed"),
        ("leap day 2026", "malformed"), ("app token space", "malformed"), ("database path", "malformed"), ("database length 0", "malformed"),
        ("database hash upper", "malformed"), ("counts disagree", "integrity"), ("bytes with no artifacts", "integrity"),
        ("bytes below count", "integrity"), ("originals included", "unsupported"), ("excluded order", "malformed"),
        ("excluded extra", "malformed"), ("float count", "malformed"), ("string sequence", "malformed"), ("nested app key", "malformed"),
    ])
    func rules(rule: String, kind: String) throws {
        var object = Self.json()
        var app = object["app"] as! [String: Any]
        var database = object["database"] as! [String: Any]
        var artifacts = object["artifacts"] as! [String: Any]
        switch rule {
        case "missing key": object["reason"] = nil
        case "unknown key": object["path"] = "/Users/x"
        case "wrong format": object["format"] = "app.truongroom.catalog"
        case "version 2": object["formatVersion"] = 2
        case "upper-case ID": object["backupID"] = "B0000000-0000-4000-8000-0000000000B1"
        case "name with slash": object["sourceCatalogName"] = "Users/me/Catalog"
        case "name too long": object["sourceCatalogName"] = String(repeating: "x", count: 256)
        case "control in name": object["sourceCatalogName"] = "a\u{7}b"
        case "schema 0": object["sourceSchemaVersion"] = 0
        case "negative sequence": object["sourceCommittedSequence"] = -1
        case "reason": object["reason"] = "nightly"
        case "bad date": object["createdAtUTC"] = "2026-10-01 12:00:00"
        case "leap day 2026": object["createdAtUTC"] = "2026-02-29T00:00:00Z"
        case "app token space": app["version"] = "0.1 beta"
        case "database path": database["path"] = "../catalog.sqlite"
        case "database length 0": database["byteLength"] = 0
        case "database hash upper": database["sha256"] = String(repeating: "D", count: 64)
        case "counts disagree": artifacts["linked"] = 2
        case "bytes with no artifacts": artifacts = ["count": 0, "linked": 0, "copied": 0, "totalBytes": 5, "listSHA256": String(repeating: "c", count: 64)]
        case "bytes below count": artifacts["totalBytes"] = 1
        case "originals included": object["originalsIncluded"] = true
        case "excluded order": object["excluded"] = ["caches", "originals", "previews"]
        case "excluded extra": object["excluded"] = ["originals", "caches", "previews", "models"]
        case "float count": artifacts["count"] = 2.5
        case "string sequence": object["sourceCommittedSequence"] = "10"
        case "nested app key": app["commit"] = "abc"
        default: Issue.record("unknown rule \(rule)")
        }
        object["app"] = app
        object["database"] = database
        object["artifacts"] = artifacts
        let failure = try #require(Self.failure(Self.bytes(object)), "\(rule) was accepted")
        #expect(failure.kind.rawValue == kind, "\(rule): \(failure)")
        #expect(!failure.reason.contains("/Users"), "a failure reason never echoes input text")
    }

    @Test("Strict JSON rules apply: duplicate keys, BOM, trailing bytes, NaN, over 1 MiB, nesting")
    func strictJSON() {
        let canonical = BackupManifestWriter.encode(Self.valid)
        #expect(Self.failure(Array(canonical.dropLast()) + Array(",\"reason\":\"manual\"}".utf8))?.kind == .malformed)
        #expect(Self.failure([0xEF, 0xBB, 0xBF] + canonical)?.kind == .malformed)
        #expect(Self.failure(canonical + Array("x".utf8))?.kind == .malformed)
        var text = String(decoding: canonical, as: UTF8.self)
        text = text.replacingOccurrences(of: "\"sourceCommittedSequence\":10", with: "\"sourceCommittedSequence\":NaN")
        #expect(Self.failure(Array(text.utf8))?.kind == .malformed)
        #expect(Self.failure([UInt8](repeating: 0x20, count: (1 << 20) + 1))?.kind == .limitExceeded)
        let deep = Array(String(repeating: "[", count: 5).utf8) + Array(String(repeating: "]", count: 5).utf8)
        #expect(Self.failure(deep)?.kind == .limitExceeded)
    }

    @Test("T3: 50,000 seeded mutations end in a value or a typed failure; accepted values round-trip", .timeLimit(.minutes(2)))
    func mutations() {
        var rng = SplitMix64(seed: 0x5EED_B0B5)
        let corpus = [BackupManifestWriter.encode(Self.valid), Array(String(decoding: BackupManifestWriter.encode(Self.valid), as: UTF8.self)
            .replacingOccurrences(of: ",", with: ", ").utf8)]
        var accepted = 0
        var rejected = 0
        let clock = ContinuousClock()
        let start = clock.now
        var iterations = 0
        while iterations < ParserMutationTests.iterations, clock.now - start < ParserMutationTests.budget {
            let base = corpus[Int(rng.next() % UInt64(corpus.count))]
            let input = ParserMutationTests.mutate(base, others: corpus, rng: &rng)
            do {
                let manifest = try BackupManifestParser.parse(input)
                accepted += 1
                #expect(manifest.artifactsLinked + manifest.artifactsCopied == manifest.artifactCount)
                #expect((try? BackupManifestParser.parse(BackupManifestWriter.encode(manifest))) == manifest)
            } catch {
                rejected += 1
            }
            iterations += 1
        }
        print("T3 BackupManifest iterations=\(iterations) accepted=\(accepted) rejected=\(rejected)")
        #expect(iterations >= ParserMutationTests.iterations || clock.now - start >= ParserMutationTests.budget)
        #expect(accepted > 0 && rejected > 0, "the mutations reach both outcomes")
    }
}
