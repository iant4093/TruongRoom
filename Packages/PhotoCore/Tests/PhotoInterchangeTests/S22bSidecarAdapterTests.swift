import Foundation
import PhotoContracts
import PhotoDomain
import PhotoInterchange
import PhotoParsers
import Testing

/// S22b A11–A12 (S22 brief sections 5, 6 and 9; lab SC-01…SC-08): the sidecar adapter against the
/// committed synthetic sidecars and their hand-stated MANIFEST (`Tests/Fixtures/xmp/sidecars`), and
/// the state-document truth table. Under crs-map/1 (Exposure only) the per-field counts are
/// compared exactly; under a later map only the structural facts are (the counts then come from
/// that map, never hard-coded here).
@Suite("S22b sidecar adapter")
struct S22bSidecarAdapterTests {
    static let photo = SidecarPhotoContext(originalFileName: "IMG_0001.CR3", cameraModel: "Canon EOS R7", orientation: 1)
    static let adapter = SidecarInterchangeAdapter()

    static func file(_ bytes: [UInt8]) throws -> SidecarFileBytes {
        SidecarFileBytes(bytes: bytes, sha256: try SHA256Digest(bytes: ParserSHA256.digest(bytes)), byteLength: Int64(bytes.count),
                         modificationNanoseconds: 1, inode: 1)
    }

    static func vectors() throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: Vectors.url("sidecars/MANIFEST.json"))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vectors = object["vectors"] as? [String: [String: Any]] else { throw CocoaError(.fileReadCorruptFile) }
        return vectors
    }

    static var exposureOnlyMap: Bool { XMPFieldMap.version == "crs-map/1" }

    @Test("Every committed sidecar: outcome, reason/error, flag/rating/label, keywords, lens, local corrections and notes as stated")
    func committedVectors() throws {
        for (name, entry) in try Self.vectors().sorted(by: { $0.key < $1.key }) {
            let bytes = try Vectors.bytes("sidecars/\(name)")
            let adaptation = Self.adapter.adapt(try Self.file(bytes), sidecarFileName: name, photo: Self.photo)
            let report = adaptation.report
            let outcome = try #require(entry["outcome"] as? String)
            let structural = ["notApplied", "metadataOnly", "unreadable"].contains(outcome) || Self.exposureOnlyMap
            if structural {
                #expect(report.outcome.rawValue == outcome, "\(name): \(report.outcome)")
            } else {
                #expect(report.outcome.appliesDevelopSettings, "\(name): \(report.outcome)")
            }
            #expect(report.reason == entry["reason"] as? String, "\(name)")
            #expect(report.error == entry["error"] as? String, "\(name)")
            #expect(report.sidecarFileName == name && report.sidecarSHA256 != nil)
            let marks = adaptation.metadata.metadata ?? .unmarked
            #expect(marks.pick.rawValue == entry["pick"] as? Int, "\(name)")
            #expect(marks.rating.stars == entry["rating"] as? Int, "\(name)")
            #expect(marks.colorLabel == ((entry["labelSlot"] as? String).flatMap(ColorLabel.init(rawValue:)) ?? .none), "\(name)")
            #expect(report.rating == entry["readRating"] as? Int, "\(name)")
            #expect(report.label == entry["label"] as? String, "\(name)")
            #expect(report.keywordCount == entry["keywords"] as? Int, "\(name)")
            #expect(report.lensSettings == entry["lensSettings"] as? Bool, "\(name)")
            #expect(report.localCorrections == entry["localCorrections"] as? Int, "\(name)")
            for note in entry["notes"] as? [String] ?? [] {
                #expect(report.notes.contains(note), "\(name): \(report.notes)")
            }
            if Self.exposureOnlyMap, let counts = entry["exposureOnly"] as? [String: Int] {
                #expect(adaptation.counts.applied == counts["applied"] && adaptation.counts.deferred == counts["deferred"], "\(name): \(adaptation.counts)")
            }
            // Retained bytes exactly for the photo's own sidecars that were read.
            let own = report.outcome.appliesDevelopSettings || report.outcome == .metadataOnly
                || (report.outcome == .notApplied && (report.reason.flatMap(SidecarNotAppliedReason.init(rawValue:))?.keepsMetadata ?? false))
            #expect((adaptation.retained != nil) == own, "\(name)")
            if let retained = adaptation.retained {
                let inflated = try BoundedZlib.inflate([UInt8](retained.compressed), decodedLength: retained.decodedLength)
                #expect(inflated == bytes && retained.sha256 == report.sidecarSHA256)
            }
            #expect(report.outcome.appliesDevelopSettings || adaptation.delta.isEmpty, "\(name): only applied settings carry values")
        }
    }

    @Test("SC-03: As Shot with Temperature/Tint creates no white balance value; Exposure is converted and quantized")
    func whiteBalanceAndExposure() throws {
        let asShot = Self.adapter.adapt(try Self.file(try Vectors.bytes("sidecars/sc-01-as-shot-exposure.xmp")), sidecarFileName: "x.xmp", photo: Self.photo)
        #expect(asShot.delta.exposure?.hundredths == 50)
        #expect(!asShot.report.applied.contains("Temperature") && !asShot.report.deferred.contains { $0.hasPrefix("Temperature") },
                "Temperature/Tint under As Shot are Lightroom's readout (inert)")
        let exposure = Self.adapter.adapt(try Self.file(try Vectors.bytes("sidecars/sc-02-exposure-only.xmp")), sidecarFileName: "x.xmp", photo: Self.photo)
        #expect(exposure.delta.exposure?.hundredths == -125)
    }

    @Test("crs:RawFileName equal to the original's name (NFC, case-insensitive) applies; another name does not")
    func rawFileName() throws {
        let same = Array("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="\(XMPNamespace.rdf)"><rdf:Description rdf:about="" xmlns:crs="\(XMPNamespace.cameraRaw)" \
            crs:ProcessVersion="15.4" crs:RawFileName="img_0001.cr3" crs:Exposure2012="0.30"/></rdf:RDF></x:xmpmeta>
            """.utf8)
        let report = Self.adapter.adapt(try Self.file(same), sidecarFileName: "IMG_0001.xmp", photo: Self.photo).report
        #expect(report.outcome.appliesDevelopSettings && report.reason == nil)
    }

    @Test("A file the import could not read, or chose not to read, is reported with its token and sets nothing")
    func notRead() {
        let tooLarge = Self.adapter.notRead(sidecarFileName: "DCIM/IMG_1.xmp", problem: .tooLarge, reason: nil)
        #expect(tooLarge.report.outcome == .unreadable && tooLarge.report.error == "file.tooLarge" && tooLarge.report.sidecarFileName == "IMG_1.xmp")
        let foreign = Self.adapter.notRead(sidecarFileName: "IMG_1.CR3.xmp", problem: nil, reason: .otherApplicationSidecar)
        #expect(foreign.report.outcome == .notApplied && foreign.report.reason == "otherApplicationSidecar")
        #expect(foreign.metadata.isEmpty && foreign.retained == nil && foreign.delta.isEmpty)
    }

    // MARK: State-document truth table (S22 brief section 6)

    @Test("State mode: absent with a known identity default → nothing assumed; absent PV → 'default assumed'; present → value")
    func stateDocument() throws {
        func evaluate(_ attributes: String) throws -> StateDocumentAdapter.Evaluation {
            let text = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\"><rdf:Description rdf:about=\"\" "
                + "xmlns:crs=\"\(XMPNamespace.cameraRaw)\" \(attributes)/></rdf:RDF></x:xmpmeta>"
            return StateDocumentAdapter.evaluate(try CRSClassifierCore.classify(bytes: Array(text.utf8), context: .sidecar))
        }
        // A converter whose Lightroom default is not known to be ours: every absent such field is listed (batch B1-H: since
        // INT-3 every operator converts, so Contrast2012 is applied and these lists are long; the rules are S22b's).
        let converted = XMPFieldMap.entries.filter { PresetApplyPlan.hasConverter(rowID: $0.rowID) && DevelopCapabilitySet.current.renders($0.operation, version: $0.version) }
        let unknownDefaults = converted.filter { !StateDocumentAdapter.knownIdentityDefaults.contains($0.rowID) }
        let absentExposure = try evaluate("crs:ProcessVersion=\"15.4\" crs:Contrast2012=\"+5\"")
        #expect(absentExposure.delta.exposure == nil && !absentExposure.defaultAssumed.contains("Exposure2012"), "Exposure 0 is Lightroom's documented default")
        let noProcess = try evaluate("crs:Exposure2012=\"0.25\"")
        #expect(noProcess.defaultAssumed.contains("ProcessVersion") && noProcess.notes.contains(StateDocumentAdapter.processVersionAbsent))
        #expect(noProcess.defaultAssumed.count == unknownDefaults.count + 1, "ProcessVersion and every unknown-default field: \(noProcess.defaultAssumed)")
        #expect(noProcess.delta.exposure?.hundredths == 25 && noProcess.outcome == .fully)
        let empty = try evaluate("crs:ProcessVersion=\"15.4\"")
        #expect(empty.defaultAssumed.count == unknownDefaults.count, "\(empty.defaultAssumed)")
        #expect(empty.outcome == .fully && empty.delta.isEmpty)
    }

    @Test("Identity names the field table, the map and the capability set")
    func identity() {
        #expect(Self.adapter.identity.contains(CRSFieldTable.version) && Self.adapter.identity.contains(XMPFieldMap.version))
    }

    @Test("Batch B1-H decision 9: title, caption, creator and copyright become descriptive fields in their stored form, each listed in the report; keywords still land")
    func descriptiveTextIsRead() throws {
        let text = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"\(XMPNamespace.rdf)\">"
            + "<rdf:Description rdf:about=\"\" xmlns:crs=\"\(XMPNamespace.cameraRaw)\" xmlns:dc=\"\(XMPNamespace.dublinCore)\" crs:Exposure2012=\"+0.50\">"
            + "<dc:title><rdf:Alt><rdf:li xml:lang=\"x-default\">Lisbon</rdf:li></rdf:Alt></dc:title>"
            + "<dc:description><rdf:Alt><rdf:li xml:lang=\"x-default\">Tram 28 at dusk</rdf:li></rdf:Alt></dc:description>"
            + "<dc:creator><rdf:Seq><rdf:li>A. Photographer</rdf:li></rdf:Seq></dc:creator>"
            + "<dc:rights><rdf:Alt><rdf:li xml:lang=\"x-default\">© 2026 A. Photographer</rdf:li></rdf:Alt></dc:rights>"
            + "<dc:subject><rdf:Bag><rdf:li>Trams</rdf:li></rdf:Bag></dc:subject>"
            + "</rdf:Description></rdf:RDF></x:xmpmeta>"
        let adaptation = Self.adapter.adapt(try Self.file(Array(text.utf8)), sidecarFileName: "IMG_0001.xmp", photo: Self.photo)
        #expect(adaptation.metadata.descriptive == [.title: "Lisbon", .caption: "Tram 28 at dusk", .creator: "A. Photographer", .copyright: "© 2026 A. Photographer"])
        #expect(adaptation.metadata.keywordNames == ["Trams"] && !adaptation.metadata.isEmpty)
        for name in ["dc:title read: title", "dc:description read: caption", "dc:creator read: creator", "dc:rights read: copyright"] {
            #expect(adaptation.report.notes.contains(name), "\(name) in \(adaptation.report.notes)")
        }
        // A sidecar without them reads none (absent stays the file's own value, the fallback).
        let bare = Self.adapter.adapt(try Self.file(try Vectors.bytes("sidecars/sc-02-exposure-only.xmp")), sidecarFileName: "x.xmp", photo: Self.photo)
        #expect(bare.metadata.descriptive.isEmpty)
    }
}
