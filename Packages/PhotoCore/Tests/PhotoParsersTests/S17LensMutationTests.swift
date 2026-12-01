import Foundation
@testable import PhotoParsers
import Testing

/// L-4 (S17a brief sections 1 and 12; document 26 GAP-26): the bounded macOS half of fuzzing for
/// the lens parsers. 25,000 seeded mutations per parser (fixed seeds, 120 s budget each) of the
/// committed synthetic seeds — and, when the pinned database is installed, of two of its files —
/// must each end in a value or a typed ``ParseFailure``: no crash, trap or hang (an input slower
/// than one second is counted). The process's physical footprint is sampled during each run: its
/// growth must stay under 100 MB, which holds only because every parse runs inside
/// `withParsePool` (the Q15 lab measured 456 MB without it). Engine: seeded mutation (macOS);
/// coverage-guided libFuzzer runs on Linux (`.github/workflows/fuzz-parsers.yml`).
@Suite("L-4 lens parser mutation tests", .serialized)
struct S17LensMutationTests {
    static let iterations = 25_000
    static let budget: Duration = .seconds(120)
    static let footprintGrowthLimit: UInt64 = 100 << 20

    static let xmlTokens: [[UInt8]] = [
        "<", ">", "</", "/>", "<!--", "-->", "<![CDATA[", "]]>", "<?", "?>", "&amp;", "&#x41;", "&xxe;", "<!DOCTYPE a [", "<!ENTITY a 'b'>",
        "xmlns:p=\"urn:p\"", "xmlns=\"\"", "p:", "=\"", "'", "1e999", "nan", "-0", "0.5", "model=\"acm\"", "model=\"ptlens\"", "focal=\"",
        "<lens>", "</lens>", "<calibration>", "<distortion ", "<vignetting ", "<rdf:li>", "<stCamera:PerspectiveModel>", "stCamera:Make=\"M\"",
        "rdf:parseType=\"Resource\"", "\u{FEFF}", "\u{00e9}",
    ].map { Array($0.utf8) } + [[0xC0, 0xAF], [0xFF, 0xFE], [0x00], [0xED, 0xA0, 0x80]]

    /// One mutation: the T4 byte mutations, or an XML token spliced in.
    static func mutate(_ input: [UInt8], others: [[UInt8]], rng: inout SplitMix64) -> [UInt8] {
        var bytes = ParserMutationTests.mutate(input, others: others, rng: &rng)
        if rng.next() % 3 == 0 {
            let token = xmlTokens[Int(rng.next() % UInt64(xmlTokens.count))]
            let position = bytes.isEmpty ? 0 : Int(rng.next() % UInt64(bytes.count + 1))
            bytes.insert(contentsOf: token, at: position)
        }
        return bytes
    }

    struct Tally: CustomStringConvertible {
        var iterations = 0
        var accepted = 0
        var rejected: [ParseFailure.Kind: Int] = [:]
        var untyped = 0
        var slow = 0
        var seconds = 0.0
        var footprintStart: UInt64 = 0
        var footprintMaximum: UInt64 = 0
        var footprintGrowth: UInt64 { footprintMaximum > footprintStart ? footprintMaximum - footprintStart : 0 }
        var description: String {
            "iterations=\(iterations) accepted=\(accepted) rejected=\(rejected.map { "\($0.key.rawValue):\($0.value)" }.sorted()) untyped=\(untyped) "
                + "slowOver1s=\(slow) seconds=\(String(format: "%.1f", seconds)) footprintGrowthMB=\(String(format: "%.1f", Double(footprintGrowth) / 1_048_576)) "
                + "footprintMaxMB=\(String(format: "%.1f", Double(footprintMaximum) / 1_048_576)) engine=seededMutation(macOS)"
        }
    }

    /// The process's physical footprint (task_vm_info), in bytes.
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(task_self_trap(), task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// `body` returns nil for an accepted input, the typed failure for a rejected one, and throws
    /// only for an error that is not a ``ParseFailure`` (counted as untyped).
    static func run(seed: UInt64, corpus: [[UInt8]], _ body: ([UInt8]) throws -> ParseFailure?) -> Tally {
        var rng = SplitMix64(seed: seed)
        var tally = Tally()
        let clock = ContinuousClock()
        let start = clock.now
        tally.footprintStart = footprint()
        tally.footprintMaximum = tally.footprintStart
        while tally.iterations < iterations, clock.now - start < budget {
            let base = corpus[Int(rng.next() % UInt64(corpus.count))]
            let input = rng.next() % 50 == 0
                ? (0..<Int(rng.next() % 512)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
                : mutate(base, others: corpus, rng: &rng)
            let before = clock.now
            do {
                if let failure = try body(input) {
                    tally.rejected[failure.kind, default: 0] += 1
                } else {
                    tally.accepted += 1
                }
            } catch {
                tally.untyped += 1
            }
            if clock.now - before > .seconds(1) { tally.slow += 1 }
            tally.iterations += 1
            if tally.iterations % 64 == 0 { tally.footprintMaximum = max(tally.footprintMaximum, footprint()) }
        }
        tally.footprintMaximum = max(tally.footprintMaximum, footprint())
        let elapsed = clock.now - start
        tally.seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return tally
    }

    static func check(_ name: String, _ tally: Tally) {
        print("L-4 \(name) \(tally)")
        #expect(tally.iterations >= iterations || tally.seconds >= 119, "\(tally)")
        #expect(tally.untyped == 0, "every rejection is a typed ParseFailure: \(tally)")
        #expect(tally.slow == 0, "no input takes longer than a second: \(tally)")
        #expect(tally.accepted > 0 && tally.rejected.values.reduce(0, +) > 0, "the mutations reach both outcomes: \(tally)")
        #expect(tally.footprintGrowth <= footprintGrowthLimit, "footprint growth stays under 100 MB with withParsePool: \(tally)")
    }

    /// Up to two real pinned files as extra seeds (small ones, so 25,000 iterations fit the budget).
    static func pinnedSeeds() -> [[UInt8]] {
        guard let folder = S17Fixtures.pinnedDatabase else { return [] }
        return ["contax.xml", "slr-ussr.xml"].compactMap { name in
            (try? Data(contentsOf: folder.appending(path: name))).flatMap { $0.count <= 64 << 10 ? [UInt8]($0) : nil }
        }
    }

    @Test("Lensfun reader: 25,000 seeded mutations end in a database file that keeps its invariants or a typed failure")
    func lensfun() throws {
        let corpus = ParserMutationTests.seeds("lensfun") + Self.pinnedSeeds()
        try #require(corpus.count >= 3, "the committed lensfun seeds are readable")
        var violations = 0
        let tally = Self.run(seed: 0x5EED_1701, corpus: corpus) { input in
            do throws(ParseFailure) {
                let file = try LensfunReader.parse(input)
                if !LensfunReader.supportedVersions.contains(file.version) { violations += 1 }
                for lens in file.lenses {
                    if lens.models.isEmpty || lens.mounts.isEmpty || !(lens.minFocal <= lens.maxFocal) || lens.aspectRatio < 1 { violations += 1 }
                    if !lens.distortion.allSatisfy({ $0.terms.allSatisfy(\.isFinite) && $0.realFocal.isFinite }) { violations += 1 }
                    if !lens.vignetting.allSatisfy({ $0.terms.allSatisfy(\.isFinite) }) || !lens.tca.allSatisfy({ $0.terms.allSatisfy(\.isFinite) }) { violations += 1 }
                }
                for camera in file.cameras where camera.mount.isEmpty || !(camera.cropFactor >= 0.01 && camera.cropFactor <= 100) { violations += 1 }
                return nil
            } catch {
                return error
            }
        }
        Self.check("LensfunReader", tally)
        #expect(violations == 0)
    }

    @Test("LCP reader: 25,000 seeded mutations end in a profile that keeps its invariants or a typed failure")
    func lcp() throws {
        let corpus = ParserMutationTests.seeds("lcp")
        try #require(corpus.count >= 4, "the committed lcp seeds are readable")
        var violations = 0
        let tally = Self.run(seed: 0x5EED_1702, corpus: corpus) { input in
            do throws(ParseFailure) {
                let profile = try LCPReader.parse(input)
                if profile.subProfiles.isEmpty || profile.subProfiles.count > LCPLimits.standard.maximumSubProfiles || profile.lensName.isEmpty { violations += 1 }
                for sub in profile.subProfiles {
                    if sub.make.isEmpty || (sub.geometry == nil && sub.vignette == nil) { violations += 1 }
                    if let number = sub.fNumber, !(number.isFinite && number > 0) { violations += 1 }
                    for model in [sub.geometry, sub.chromaticGreen, sub.chromaticRedGreen, sub.chromaticBlueGreen, sub.vignette] {
                        if let model, !(model.radial + model.tangential + model.vignette + [model.scaleFactor]).allSatisfy(\.isFinite) { violations += 1 }
                    }
                }
                return nil
            } catch {
                return error
            }
        }
        Self.check("LCPReader", tally)
        #expect(violations == 0)
    }

    @Test("Lens profile manifest: 25,000 seeded mutations end in a manifest that keeps its invariants or a typed failure")
    func manifest() throws {
        var corpus = ParserMutationTests.seeds("lens-manifest")
        let committed = S17Fixtures.repositoryRoot.appending(path: "Resources/ProfileManifests/lens-profiles.json")
        if let data = try? Data(contentsOf: committed) { corpus.append([UInt8](data)) }
        try #require(!corpus.isEmpty, "the committed manifest seeds are readable")
        var violations = 0
        let tally = Self.run(seed: 0x5EED_1703, corpus: corpus) { input in
            do throws(ParseFailure) {
                let manifest = try LensProfileManifestParser.parse(input)
                let ids = Set(manifest.sources.map(\.id))
                if ids.count != manifest.sources.count { violations += 1 }
                if !manifest.aliases.allSatisfy({ ids.contains($0.source) }) { violations += 1 }
                if manifest.qualification.contains(where: { $0.status == "qualified" && $0.evidenceRow.isEmpty }) { violations += 1 }
                if manifest.sources.contains(where: { $0.files.contains { $0.path.contains("/") || $0.sha256.utf8.count != 64 } }) { violations += 1 }
                return nil
            } catch {
                return error
            }
        }
        Self.check("LensProfileManifest", tally)
        #expect(violations == 0)
    }

    @Test("Stress: a file at the size cap full of calibration entries, and one with too many elements, are typed limit failures in bounded memory")
    func stress() {
        let start = Self.footprint()
        // About 8 MiB of vignetting entries on one lens: the per-lens entry cap ends the parse.
        let entry = "<vignetting model=\"pa\" focal=\"35\" aperture=\"2.8\" distance=\"1000\" k1=\"-0.5\" k2=\"0.1\" k3=\"-0.02\"/>"
        let count = ((8 << 20) - 200) / entry.utf8.count
        let big = "<lensdatabase><lens><maker>M</maker><model>M 35mm</model><mount>X</mount><calibration>" + String(repeating: entry, count: count)
            + "</calibration></lens></lensdatabase>"
        let first = S17Fixtures.failure { () throws(ParseFailure) in _ = try LensfunReader.parse(Array(big.utf8)) }
        #expect(first?.kind == .limitExceeded, "\(String(describing: first))")
        let lens = "<lens><maker>M</maker><model>X</model><mount>A</mount></lens>"
        let many = "<lensdatabase>" + String(repeating: lens, count: 30_000) + "</lensdatabase>"
        let second = S17Fixtures.failure { () throws(ParseFailure) in _ = try LensfunReader.parse(Array(many.utf8)) }
        #expect(second?.kind == .limitExceeded, "\(String(describing: second))")
        let end = Self.footprint()
        let growth = end > start ? end - start : 0
        print("L-4 stress footprintGrowthMB=\(String(format: "%.1f", Double(growth) / 1_048_576))")
        #expect(growth <= 200 << 20, "the retained footprint after two cap-sized files stays bounded")
    }
}
