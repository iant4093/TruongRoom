import Foundation
import PhotoParsers
import Testing

/// S22b (S22 brief sections 9 and 11; lab SC-01…SC-08, SC-10): the photo-sidecar reader. One parse
/// through S22a's strict reader gives the Camera Raw settings in sidecar context and the metadata
/// rows; the committed synthetic sidecars (`Tests/Fixtures/xmp/sidecars`, MANIFEST.json) state the
/// reader's verdicts by hand. Plus the macOS half of the sidecar fuzzing: 10,000 seeded mutations.
@Suite("S22b sidecar reader")
struct S22bSidecarReaderTests {
    static let xmpNS = "http://ns.adobe.com/xap/1.0/"
    static let dcNS = "http://purl.org/dc/elements/1.1/"
    static let lrNS = "http://ns.adobe.com/lightroom/1.0/"
    static let tiffNS = "http://ns.adobe.com/tiff/1.0/"

    /// A sidecar packet: crs/xmp/tiff attributes and child elements (invented values).
    static func packet(crs: [(String, String)] = [], xmp: [(String, String)] = [], tiff: [(String, String)] = [], elements: String = "") -> [UInt8] {
        let attributes = crs.map { " crs:\($0.0)=\"\($0.1)\"" } + xmp.map { " xmp:\($0.0)=\"\($0.1)\"" } + tiff.map { " tiff:\($0.0)=\"\($0.1)\"" }
        let text = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\">"
            + "<rdf:Description rdf:about=\"\" xmlns:crs=\"\(XMPNamespace.cameraRaw)\" xmlns:xmp=\"\(xmpNS)\" xmlns:dc=\"\(dcNS)\" xmlns:lr=\"\(lrNS)\" xmlns:tiff=\"\(tiffNS)\""
            + attributes.joined() + ">\(elements)</rdf:Description></rdf:RDF></x:xmpmeta>"
        return Array(text.utf8)
    }

    static func bag(_ prefix: String, _ name: String, _ items: [String]) -> String {
        "<\(prefix):\(name)><rdf:Bag>" + items.map { "<rdf:li>\($0)</rdf:li>" }.joined() + "</rdf:Bag></\(prefix):\(name)>"
    }

    // MARK: Classification in sidecar context (SC-02)

    @Test("A document without PresetType is a photo sidecar; PresetType, AlreadyApplied and no crs keep their classes")
    func classes() throws {
        #expect(try SidecarReader.read(Self.packet(crs: [("Exposure2012", "0.5")])).settings.documentClass == .photoSidecar)
        #expect(try SidecarReader.read(Self.packet(crs: [("PresetType", "Normal"), ("Exposure2012", "0.5")])).settings.documentClass == .developPreset)
        #expect(try SidecarReader.read(Self.packet(crs: [("AlreadyApplied", "True")])).settings.documentClass == .renderedOutput)
        #expect(try SidecarReader.read(Self.packet(xmp: [("Rating", "2")])).settings.documentClass == .noCameraRawSettings)
        #expect(try SidecarReader.read(Self.packet(crs: [("RawFileName", "IMG_1.CR3")])).rawFileName == "IMG_1.CR3")
    }

    // MARK: Metadata rows (SC-08)

    @Test("xmp:Rating: −1…5 typed, other values invalid with a reason, duplicates collapse or conflict")
    func rating() throws {
        #expect(try SidecarReader.read(Self.packet(xmp: [("Rating", "-1")])).metadata.rating == .value(-1))
        #expect(try SidecarReader.read(Self.packet(xmp: [("Rating", "+5")])).metadata.rating == .value(5))
        #expect(try SidecarReader.read(Self.packet(xmp: [("Rating", "6")])).metadata.rating == .invalid(.outOfRange))
        #expect(try SidecarReader.read(Self.packet(xmp: [("Rating", "2.5")])).metadata.rating == .invalid(.notAnInteger))
        #expect(try SidecarReader.read(Self.packet()).metadata.rating == .absent)
        let twice = Self.packet(xmp: [("Rating", "3")], elements: "<xmp:Rating>3</xmp:Rating>")
        #expect(try SidecarReader.read(twice).metadata.rating == .value(3))
        let conflict = Self.packet(xmp: [("Rating", "3")], elements: "<xmp:Rating>4</xmp:Rating>")
        #expect(try SidecarReader.read(conflict).metadata.rating == .invalid(.conflictingDuplicate))
    }

    @Test("xmp:Label: text as written (bounded, no control characters); empty is no label")
    func label() throws {
        #expect(try SidecarReader.read(Self.packet(xmp: [("Label", "To Print")])).metadata.label == .value("To Print"))
        #expect(try SidecarReader.read(Self.packet(xmp: [("Label", "")])).metadata.label == .absent)
        #expect(try SidecarReader.read(Self.packet(xmp: [("Label", String(repeating: "a", count: 1025))])).metadata.label == .invalid(.outOfRange))
        #expect(try SidecarReader.read(Self.packet(elements: "<xmp:Label>a&#127;b</xmp:Label>")).metadata.label == .invalid(.outOfRange))
    }

    @Test("Batch B1-H decision 9: dc:title, dc:description and dc:rights take the x-default alternative; dc:creator joins its names; wrong shapes and oversize text are invalid")
    func descriptiveText() throws {
        func alt(_ name: String, _ items: [(String, String)]) -> String {
            "<dc:\(name)><rdf:Alt>" + items.map { "<rdf:li xml:lang=\"\($0.0)\">\($0.1)</rdf:li>" }.joined() + "</rdf:Alt></dc:\(name)>"
        }
        let packet = Self.packet(elements: alt("title", [("fr", "Lisbonne"), ("x-default", "Lisbon")]) + alt("description", [("x-default", "Tram 28 at dusk")])
            + "<dc:creator><rdf:Seq><rdf:li>A. Photographer</rdf:li><rdf:li>B. Assistant</rdf:li></rdf:Seq></dc:creator>"
            + alt("rights", [("x-default", "© 2026 A. Photographer")]))
        let read = try SidecarReader.read(packet).metadata
        #expect(read.title == .value("Lisbon") && read.caption == .value("Tram 28 at dusk"))
        #expect(read.creator == .value("A. Photographer, B. Assistant") && read.copyright == .value("© 2026 A. Photographer"))
        let plain = try SidecarReader.read(Self.packet(elements: "<dc:title>Plain</dc:title>" + alt("description", [("de", "Nur Deutsch")]))).metadata
        #expect(plain.title == .value("Plain") && plain.caption == .value("Nur Deutsch"), "a plain string; without x-default the first alternative")
        let none = try SidecarReader.read(Self.packet(xmp: [("Rating", "2")])).metadata
        #expect(none.title == .absent && none.caption == .absent && none.creator == .absent && none.copyright == .absent)
        let structure = try SidecarReader.read(Self.packet(elements: "<dc:title rdf:parseType=\"Resource\"><dc:x>1</dc:x></dc:title>")).metadata
        #expect(structure.title == .invalid(.wrongShape))
        let long = String(repeating: "a", count: SidecarReader.maximumDescriptiveBytes + 1)
        #expect(try SidecarReader.read(Self.packet(elements: "<dc:description>\(long)</dc:description>")).metadata.caption == .invalid(.outOfRange))
    }

    @Test("Keywords: dc:subject flat, lr:hierarchicalSubject split on |, an empty level is invalid")
    func keywords() throws {
        let both = Self.packet(elements: Self.bag("dc", "subject", ["France", "Birds"]) + Self.bag("lr", "hierarchicalSubject", ["Places|Europe|France", "Animals|Birds"]))
        let read = try SidecarReader.read(both).metadata
        #expect(read.subjects == .value(["France", "Birds"]))
        #expect(read.hierarchicalSubjects == .value([["Places", "Europe", "France"], ["Animals", "Birds"]]))
        let empty = try SidecarReader.read(Self.packet(elements: Self.bag("lr", "hierarchicalSubject", ["Places||France"]))).metadata
        #expect(empty.hierarchicalSubjects == .invalid(.wrongShape))
        let structure = try SidecarReader.read(Self.packet(elements: "<dc:subject rdf:parseType=\"Resource\"><dc:x>1</dc:x></dc:subject>")).metadata
        #expect(structure.subjects == .invalid(.wrongShape))
    }

    @Test("tiff:Orientation 1…8")
    func orientation() throws {
        #expect(try SidecarReader.read(Self.packet(tiff: [("Orientation", "6")])).metadata.orientation == .value(6))
        #expect(try SidecarReader.read(Self.packet(tiff: [("Orientation", "9")])).metadata.orientation == .invalid(.outOfRange))
    }

    @Test("A bad metadata value does not invalidate the develop settings, and the reverse")
    func independence() throws {
        let sidecar = try SidecarReader.read(Self.packet(crs: [("Exposure2012", "+9.0")], xmp: [("Rating", "4")]))
        #expect(!sidecar.settings.isValid)
        #expect(sidecar.metadata.rating == .value(4))
        let other = try SidecarReader.read(Self.packet(crs: [("Exposure2012", "0.5")], xmp: [("Rating", "x")]))
        #expect(other.settings.isValid)
        #expect(other.metadata.rating.problem == .notAnInteger)
    }

    @Test("The XML limits and refusals of the strict reader apply (SC-06)")
    func limits() throws {
        var tight = XMPLimits.standard
        tight.maximumBytes = 64
        #expect(throws: ParseFailure.self) { try SidecarReader.read(Self.packet(crs: [("Exposure2012", "0.5")]), limits: tight) }
        let doctype = Array("<!DOCTYPE x [<!ENTITY e \"e\">]>".utf8) + Self.packet()
        do {
            _ = try SidecarReader.read(doctype)
            Issue.record("a DTD was accepted")
        } catch {
            #expect(error.kind == .unsupported)
        }
    }

    // MARK: Committed vectors

    static let sidecarRoot = XMPFixtures.root.appending(path: "sidecars", directoryHint: .isDirectory)

    static func vectors() throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: sidecarRoot.appending(path: "MANIFEST.json"))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vectors = object["vectors"] as? [String: [String: Any]] else { throw CocoaError(.fileReadCorruptFile) }
        return vectors
    }

    @Test("Every committed sidecar vector: byte length and SHA-256 as stated; unreadable ones fail with the stated kind")
    func committedVectors() throws {
        let vectors = try Self.vectors()
        #expect(vectors.count >= 23)
        for (name, entry) in vectors.sorted(by: { $0.key < $1.key }) {
            let bytes = [UInt8](try Data(contentsOf: Self.sidecarRoot.appending(path: name)))
            #expect(bytes.count == entry["byteLength"] as? Int, "\(name)")
            #expect(ParserSHA256.digest(bytes).map { String(format: "%02x", $0) }.joined() == entry["sha256"] as? String, "\(name)")
            let outcome = entry["outcome"] as? String
            do {
                let sidecar = try SidecarReader.read(bytes)
                #expect(outcome != "unreadable", "\(name) was read")
                if let rating = entry["readRating"] as? Int { #expect(sidecar.metadata.rating == .value(rating), "\(name)") }
                if let label = entry["label"] as? String { #expect(sidecar.metadata.label == .value(label), "\(name)") }
            } catch {
                #expect(outcome == "unreadable", "\(name): \(error)")
                #expect("parse.\(error.kind.rawValue)" == entry["error"] as? String, "\(name)")
            }
        }
    }

    @Test("Sidecar fuzz seeds match their expect.json")
    func seeds() throws {
        let root = XMPFixtures.repositoryRoot.appending(path: "Tests/Fixtures/fuzz-seeds/xmp-sidecar", directoryHint: .isDirectory)
        let expectations = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "expect.json"))) as? [String: String]
        )
        for (name, verdict) in expectations.sorted(by: { $0.key < $1.key }) {
            let bytes = [UInt8](try Data(contentsOf: root.appending(path: name)))
            do {
                _ = try SidecarReader.read(bytes)
                #expect(verdict == "accept", "\(name)")
            } catch {
                #expect(verdict == "reject:\(error.kind.rawValue)", "\(name)")
            }
        }
    }

    // MARK: Seeded mutations (macOS half of SC-10)

    @Test("SidecarReader: 10,000 seeded mutations end in a bounded reading or a typed failure")
    func mutations() {
        let corpus = XMPMutationTests.corpus("xmp-sidecar", suffix: ".xmp") + XMPMutationTests.corpus("xmp", suffix: ".xmp")
        #expect(!corpus.isEmpty)
        guard !corpus.isEmpty else { return }
        var violations = 0
        let tally = XMPMutationTests.run(seed: 0x5EED_22B1, corpus: corpus) { input in
            do {
                let sidecar = try SidecarReader.read(input)
                violations += XMPMutationTests.violations(in: sidecar.settings)
                let m = sidecar.metadata
                if let rating = m.rating.value, !(-1...5).contains(rating) { violations += 1 }
                if let orientation = m.orientation.value, !(1...8).contains(orientation) { violations += 1 }
                if let label = m.label.value, label.isEmpty || label.utf8.count > SidecarReader.maximumTextBytes { violations += 1 }
                if let paths = m.hierarchicalSubjects.value, paths.contains(where: { $0.isEmpty || $0.contains(where: \.isEmpty) }) { violations += 1 }
                if sidecar.settings.documentClass == .developPreset, sidecar.settings.field("PresetType")?.text != "Normal" { violations += 1 }
                return nil
            } catch let failure as ParseFailure {
                return failure
            } catch {
                violations += 1
                return nil
            }
        }
        print("T4 SidecarReader \(tally)")
        #expect(violations == 0)
        #expect(tally.iterations >= XMPMutationTests.iterations || tally.seconds >= 59, "\(tally)")
        #expect(tally.accepted > 0 && !tally.rejected.isEmpty, "\(tally)")
    }
}
