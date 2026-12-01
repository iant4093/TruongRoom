import Foundation
import PhotoParsers
import Testing

/// S22a A1 (macOS half of the fuzzing, document 26 GAP-26): seeded mutations of the committed
/// synthetic XMP seeds through the reader and the classifier, and of the manifest seeds through
/// the manifest parser. Fixed seeds; at least 10,000 inputs per parser within a 60 s budget.
/// Every input ends in a value that keeps its invariants or in a typed ``ParseFailure``: no
/// crash, trap or hang. Coverage-guided fuzzing of the same entry points runs on Linux
/// (`FuzzXMPReader`, `FuzzCRSClassify`, `FuzzPresetLibraryManifest`). Engine here: seeded mutation.
@Suite("S22a XMP seeded mutation tests", .serialized)
struct XMPMutationTests {
    static let iterations = 10_000
    static let budget: Duration = .seconds(60)

    /// The fuzz dictionary of the S22 brief section 3 item 8.
    static let tokens: [[UInt8]] = [
        "<x:xmpmeta", "xmlns:", "rdf:RDF", "rdf:Description", "rdf:li", "rdf:Seq", "rdf:Bag", "rdf:Alt", "xml:lang", "crs:",
        "<![CDATA[", "]]>", "<?xpacket", "<!DOCTYPE", "<!ENTITY", "&#", "&amp;", "True", "+", "-", "\"", "'", "<", ">", "/>",
        "MaskGroupBasedCorrections", "CorrectionMasks", "ToneCurvePV2012", "Exposure2012=\"+9\"", "PresetType=\"Look\"",
        "ProcessVersion=\"5.7\"", "rdf:parseType=\"Resource\"", "0, 0", "255, 255", "\u{FEFF}",
    ].map { Array($0.utf8) } + [[0x00], [0xFF, 0xFE], [0xC0, 0xAF], [0xEF, 0xBB, 0xBF]]

    static func mutate(_ input: [UInt8], others: [[UInt8]], rng: inout SplitMix64) -> [UInt8] {
        var bytes = input
        for _ in 0..<(1 + Int(rng.next() % 4)) {
            let position = bytes.isEmpty ? 0 : Int(rng.next() % UInt64(bytes.count))
            switch rng.next() % 8 {
            case 0 where !bytes.isEmpty:
                bytes[position] ^= UInt8(1 << (rng.next() % 8))
            case 1 where !bytes.isEmpty:
                bytes[position] = UInt8(truncatingIfNeeded: rng.next())
            case 2 where !bytes.isEmpty:
                bytes.remove(at: position)
            case 3 where !bytes.isEmpty:
                let end = min(bytes.count, position + 1 + Int(rng.next() % 48))
                bytes.insert(contentsOf: bytes[position..<end], at: end)
            case 4:
                bytes = Array(bytes.prefix(position))
            case 5, 6:
                let token = tokens[Int(rng.next() % UInt64(tokens.count))]
                bytes.insert(contentsOf: token, at: min(position, bytes.count))
            default:
                let other = others[Int(rng.next() % UInt64(others.count))]
                if !other.isEmpty {
                    let start = Int(rng.next() % UInt64(other.count))
                    let end = min(other.count, start + 1 + Int(rng.next() % 96))
                    bytes.insert(contentsOf: other[start..<end], at: min(position, bytes.count))
                }
            }
        }
        return bytes
    }

    struct Tally: CustomStringConvertible {
        var iterations = 0
        var accepted = 0
        var rejected: [String: Int] = [:]
        var seconds = 0.0
        var description: String {
            "iterations=\(iterations) accepted=\(accepted) rejected=\(rejected.sorted { $0.key < $1.key }) seconds=\(String(format: "%.1f", seconds))"
        }
    }

    static func run(seed: UInt64, corpus: [[UInt8]], _ body: ([UInt8]) -> ParseFailure?) -> Tally {
        var rng = SplitMix64(seed: seed)
        var tally = Tally()
        let clock = ContinuousClock()
        let start = clock.now
        while tally.iterations < iterations, clock.now - start < budget {
            let base = corpus[Int(rng.next() % UInt64(corpus.count))]
            let input = mutate(base, others: corpus, rng: &rng)
            if let failure = body(input) {
                tally.rejected[failure.kind.rawValue, default: 0] += 1
            } else {
                tally.accepted += 1
            }
            tally.iterations += 1
        }
        let elapsed = clock.now - start
        tally.seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return tally
    }

    static func corpus(_ folder: String, suffix: String) -> [[UInt8]] {
        let root = XMPFixtures.repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/\(folder)", directoryHint: .isDirectory)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false))) ?? []).sorted()
        return names.filter { $0.hasSuffix(suffix) && !$0.hasPrefix("expect") }.compactMap { name in
            (try? Data(contentsOf: root.appending(path: name))).map { [UInt8]($0) }
        }
    }

    @Test("Committed XMP seeds match expect.json")
    func seedExpectations() throws {
        let root = XMPFixtures.repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/xmp", directoryHint: .isDirectory)
        let expectations = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "expect.json"))) as? [String: String]
        )
        #expect(expectations.count >= 10)
        for (name, verdict) in expectations.sorted(by: { $0.key < $1.key }) {
            let bytes = [UInt8](try Data(contentsOf: root.appending(path: name)))
            let failure = XMPBuilder.classifyFailure(bytes)
            if verdict == "accept" {
                #expect(failure == nil, "\(name): \(String(describing: failure))")
            } else {
                #expect(failure?.kind.rawValue == String(verdict.dropFirst("reject:".count)), "\(name): \(String(describing: failure))")
            }
        }
    }

    @Test("XMPReader: 10,000 seeded mutations end in a bounded tree or a typed failure")
    func reader() {
        let corpus = Self.corpus("xmp", suffix: ".xmp")
        #expect(!corpus.isEmpty, "the committed seeds are readable")
        guard !corpus.isEmpty else { return }
        var violations = 0
        let tally = Self.run(seed: 0x5EED_2201, corpus: corpus) { input in
            do {
                let document = try XMPReader.parse(input)
                // An accepted document is inside every bound and holds no declaration.
                let limits = XMPLimits.standard
                if document.byteCount != input.count || document.elementCount + document.attributeCount > limits.maximumNodes
                    || document.textByteCount > limits.maximumTextBytes || document.elementCount < 1 { violations += 1 }
                _ = try RDFPropertyReader.read(document)
                return nil
            } catch let failure as ParseFailure {
                return failure
            } catch {
                violations += 1
                return nil
            }
        }
        print("T4 XMPReader \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= Self.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0 && !tally.rejected.isEmpty, "the mutations reach both outcomes: \(tally)")
    }

    @Test("CRSClassifierCore: 10,000 seeded mutations end in a classified document that keeps its invariants or a typed failure")
    func classifier() {
        let corpus = Self.corpus("xmp", suffix: ".xmp")
        guard !corpus.isEmpty else { return }
        var violations = 0
        let tally = Self.run(seed: 0x5EED_2202, corpus: corpus) { input in
            do {
                let document = try CRSClassifierCore.classify(bytes: input, context: .presetFile)
                violations += Self.violations(in: document)
                return nil
            } catch let failure as ParseFailure {
                return failure
            } catch {
                violations += 1
                return nil
            }
        }
        print("T4 CRSClassifierCore \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= Self.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0, "\(tally)")
    }

    /// What every classified document must satisfy, whatever the bytes were.
    static func violations(in document: CRSClassifiedDocument) -> Int {
        var count = 0
        func check(_ field: CRSField) {
            if field.problem != nil, field.value != nil { count += 1 }
            guard field.problem == nil, let row = field.row else { return }
            switch (row.type, field.value) {
            case (.integer(let minimum, let maximum), .integer(let value)?):
                if value < minimum || value > maximum, row.inert != .always { count += 1 }
            case (.decimal(let minimum, let maximum), .decimal(let value)?):
                if !value.isFinite || value < minimum || value > maximum, row.inert != .always { count += 1 }
            case (.curve, .curve(let points)?):
                let xs = points.map(\.x)
                if points.count < 2 || points.count > 64 || xs.first != 0 || xs.last != 255 || zip(xs, xs.dropFirst()).contains(where: { $0 >= $1 }) {
                    count += 1
                }
            case (_, .decimal(let value)?):
                if !value.isFinite { count += 1 }
            default:
                break
            }
        }
        document.fields.forEach(check)
        for correction in document.corrections {
            correction.fields.forEach(check)
            correction.masks.forEach { $0.fields.forEach(check) }
        }
        if document.typedHash.count != 32 { count += 1 }
        if document.processVersion == .unreadable, document.isValid { count += 1 }
        return count
    }

    @Test("PresetLibraryManifest: 10,000 seeded mutations end in a library that round-trips or a typed failure")
    func manifest() {
        let corpus = Self.corpus("preset-library", suffix: ".json")
        #expect(!corpus.isEmpty)
        guard !corpus.isEmpty else { return }
        var violations = 0
        let tally = Self.run(seed: 0x5EED_2203, corpus: corpus) { input in
            do {
                let library = try PresetLibraryManifestParser.parse(input)
                let again = try? PresetLibraryManifestParser.parse(PresetLibraryManifestWriter.encode(library))
                if again != library { violations += 1 }
                return nil
            } catch let failure as ParseFailure {
                return failure
            } catch {
                violations += 1
                return nil
            }
        }
        print("T4 PresetLibraryManifest \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= Self.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0 && !tally.rejected.isEmpty, "\(tally)")
    }
}
