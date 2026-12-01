import Foundation
import PhotoParsers
import Testing

/// T4 (S05 brief section 4.4; document 26 GAP-26): seeded random and mutation tests over
/// every PhotoParsers entry point on macOS, in every build. Fixed seeds; ≥50,000 iterations
/// per parser within a 60 s budget each. The expected outcome of every input is a value or a
/// typed ``ParseFailure`` (typed throws make any other error impossible): no crash, trap or
/// hang. Coverage-guided fuzzing runs on Linux (`.github/workflows/fuzz-parsers.yml`); this
/// suite is the bounded macOS complement and records which engine ran: none (seeded mutation).
@Suite("T4 seeded mutation tests", .serialized)
struct ParserMutationTests {
    static let iterations = 50_000
    static let budget: Duration = .seconds(60)

    /// Committed synthetic seeds (Tests/Fixtures/fuzz-seeds), plus in-code seeds when the
    /// folder is not readable.
    static func seeds(_ folder: String) -> [[UInt8]] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/fuzz-seeds/\(folder)", directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)))?.sorted() ?? []
        return names.compactMap { name in
            (try? Data(contentsOf: root.appending(path: name))).map { [UInt8]($0) }
        }
    }

    static let jsonTokens: [[UInt8]] = [
        "{", "}", "[", "]", ",", ":", "\"", "\\", "\\u", "\\ud800", "1e400", "-0", "NaN", "null", "true",
        "\"exposure\"", "\"ev\"", "\"schemaVersion\"", "0.29", "\u{FEFF}", "\u{00e9}",
    ].map { Array($0.utf8) } + [[0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xFF], [0x00]]

    /// One mutation of `input`: bit flip, byte set, insert, delete, duplicate a slice,
    /// truncate, splice a token, or splice part of another seed.
    static func mutate(_ input: [UInt8], others: [[UInt8]], rng: inout SplitMix64) -> [UInt8] {
        var bytes = input
        let rounds = 1 + Int(rng.next() % 4)
        for _ in 0..<rounds {
            let choice = rng.next() % 8
            let position = bytes.isEmpty ? 0 : Int(rng.next() % UInt64(bytes.count))
            switch choice {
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
                let token = jsonTokens[Int(rng.next() % UInt64(jsonTokens.count))]
                bytes.insert(contentsOf: token, at: min(position, bytes.count))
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

    struct Tally: CustomStringConvertible {
        var accepted = 0
        var rejected: [ParseFailure.Kind: Int] = [:]
        var iterations = 0
        var seconds = 0.0
        var description: String {
            "iterations=\(iterations) accepted=\(accepted) rejected=\(rejected.map { "\($0.key.rawValue):\($0.value)" }.sorted()) seconds=\(String(format: "%.1f", seconds))"
        }
    }

    static func run(seed: UInt64, corpus: [[UInt8]], _ body: ([UInt8]) -> ParseFailure?) -> Tally {
        var rng = SplitMix64(seed: seed)
        var tally = Tally()
        let clock = ContinuousClock()
        let start = clock.now
        while tally.iterations < iterations, clock.now - start < budget {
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

    static var recipeSeeds: [[UInt8]] {
        let committed = seeds("recipe")
        return committed.isEmpty ? [RecipeDecoderTests.recipe()] : committed
    }

    @Test("StrictJSON: 50,000 seeded mutations end in a value or a typed failure")
    func strictJSON() {
        let corpus = Self.seeds("json") + Self.recipeSeeds
        let tally = Self.run(seed: 0x5EED_0001, corpus: corpus) { input in
            do {
                _ = try StrictJSON.parse(input)
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 StrictJSON \(tally)")
        #expect(tally.iterations >= Self.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.rejected.values.reduce(0, +) > 0 && tally.accepted > 0, "the mutations reach both outcomes: \(tally)")
    }

    @Test("RecipeDecoder: 50,000 seeded mutations end in a recipe that keeps its invariants or a typed failure")
    func recipeDecoder() {
        let corpus = Self.recipeSeeds
        var violations = 0
        let tally = Self.run(seed: 0x5EED_0002, corpus: corpus) { input in
            do {
                let parsed = try RecipeDecoder.decode(input)
                // A decoded recipe always satisfies the schema's invariants.
                for case .exposure(let hundredths) in parsed.operations where hundredths == 0 || abs(hundredths) > 500 {
                    violations += 1
                }
                // S09: basicTone only under graph 2 or later, in range, never all zero; at most one
                // of each operation, exposure before basicTone. G3: graph 1, 2 or 3; the operations
                // are in the canonical order and each is one this build implements.
                violations += S09RecipeInvariants.violations(parsed)
                violations += G3RecipeInvariants.violations(parsed)
                violations += S08RecipeInvariants.violations(parsed)
                violations += S13RecipeInvariants.violations(parsed)
                violations += S14RecipeInvariants.violations(parsed)
                // S10: presence and colorMixer only under graph 3, in range, eight values per list, never all defaults.
                violations += S10RecipeInvariants.violations(parsed)
                // S11: toneCurve only under graph 3, every knot list a point curve, parametric values and splits in range, never all defaults.
                violations += S11RecipeInvariants.violations(parsed)
                // S12: colorGrade only under graph 3, every value in its range, never every value at its default.
                violations += S12RecipeInvariants.violations(parsed)
                // S15: postCropVignette and grain only under graph 3, in range, a declared style, never all defaults.
                violations += S15RecipeInvariants.violations(parsed)
                if parsed.schemaVersion != 1 || ![1, 2, 3].contains(parsed.graphVersion) || parsed.sourceAssetID.utf8.count != 36 { violations += 1 }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 RecipeDecoder \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= Self.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0, "some mutations stay valid recipes: \(tally)")
    }

    @Test("LibraryRuleDecoder: 50,000 seeded mutations end in a rule within its bounds that round-trips, or a typed failure")
    func libraryRuleDecoder() {
        // S19a. The reject seeds are part of the corpus: mutations repair as well as break them.
        var corpus = Self.seeds("library-rule").filter { $0.first == UInt8(ascii: "{") && !$0.starts(with: Array("{\n".utf8)) }
        if corpus.isEmpty {
            corpus = [Array(#"{"match":"all","rules":[{"field":"rating","op":">=","value":3}],"v":1}"#.utf8)]
        }
        func nodes(_ rule: ParsedLibraryRule, depth: Int, deepest: inout Int) -> Int {
            deepest = max(deepest, depth)
            var count = 0
            for node in rule.rules {
                count += 1
                if case .group(let nested) = node { count += nodes(nested, depth: depth + 1, deepest: &deepest) }
            }
            return count
        }
        var violations = 0
        let tally = Self.run(seed: 0x5EED_0019, corpus: corpus) { input in
            do {
                let rule = try LibraryRuleDecoder.decode(input)
                var deepest = 0
                if nodes(rule, depth: 1, deepest: &deepest) > LibraryRuleDecoder.maximumNodes || deepest > LibraryRuleDecoder.maximumDepth {
                    violations += 1
                }
                let canonical = LibraryRuleWriter.encode(rule)
                let again = try? LibraryRuleDecoder.decode(canonical)
                if again != LibraryRuleWriter.canonical(rule) { violations += 1 }
                if again.map({ LibraryRuleWriter.encode($0) }) != canonical { violations += 1 }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 LibraryRuleDecoder \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= Self.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0 && tally.rejected.values.reduce(0, +) > 0, "the mutations reach both outcomes: \(tally)")
    }

    @Test("BoundedZlib: 50,000 seeded mutations of zlib streams end in bytes or a typed failure, never past the cap")
    func boundedZlib() throws {
        var corpus: [[UInt8]] = []
        for (index, count) in [1, 64, 1000, 4096].enumerated() {
            let input = BoundedZlibTests.sample(count, seed: UInt64(index))
            corpus.append(try BoundedZlib.deflate(input))
        }
        let lengths = [1, 64, 1000, 4096]
        var oversize = 0
        var rng = SplitMix64(seed: 0x5EED_0003)
        let tally = Self.run(seed: 0x5EED_0004, corpus: corpus) { input in
            let declared = lengths[Int(rng.next() % UInt64(lengths.count))]
            do {
                let output = try BoundedZlib.inflate(input, decodedLength: declared)
                if output.count != declared { oversize += 1 }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 BoundedZlib \(tally)")
        #expect(oversize == 0)
        #expect(tally.iterations >= Self.iterations || tally.seconds >= 59, "\(tally)")
    }

    @Test("PEALPHAReader: 50,000 seeded mutations of PEALPHA files end in valid coverage or a typed failure")
    func pealphaReader() throws {
        // Small files only (mutations of the 262 KB area-cap seed are covered by libFuzzer).
        var corpus = (Self.seeds("pealpha") + Self.seeds("../artifacts/pealpha")).filter { $0.count <= 24_576 && $0.starts(with: PEALPHAFormat.magic) }
        if corpus.isEmpty {
            corpus = [try PEALPHAWriter.encode([0.5, -0.0, 1, 0], width: 2, height: 2, manifest: PEALPHATests.manifest(2, 2))]
        }
        var violations = 0
        let tally = Self.run(seed: 0x5EED_0005, corpus: corpus) { input in
            do {
                let structure = try PEALPHAReader.structure(input)
                if structure.header.width * structure.header.height > 1 << 20 {
                    _ = try PEALPHAReader.verify(input)
                    return nil
                }
                let coverage = try PEALPHAReader.decode(input)
                if coverage.values.count != structure.header.width * structure.header.height { violations += 1 }
                if !coverage.values.allSatisfy({ PEALPHAFormat.isValidCoverage(bits: $0.bitPattern) }) { violations += 1 }
                return nil
            } catch {
                return (error as Any) as? ParseFailure
            }
        }
        print("T4 PEALPHAReader \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= Self.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.rejected.values.reduce(0, +) > 0, "\(tally)")
    }
}
