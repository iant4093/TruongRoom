import Foundation
import PhotoParsers

/// The committed synthetic XMP test vectors (`Tests/Fixtures/xmp`, made by `make_xmp_fixtures.py`)
/// and their hand-stated expectations (`MANIFEST.json`). No private preset is ever read here.
enum XMPFixtures {
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let root = repositoryRoot.appending(path: "Tests/Fixtures/xmp", directoryHint: .isDirectory)

    static func bytes(_ relative: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: root.appending(path: relative, directoryHint: .notDirectory)))
    }

    static func manifest() throws -> [String: Any] {
        let data = try Data(contentsOf: root.appending(path: "MANIFEST.json", directoryHint: .notDirectory))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }

    static func section(_ name: String) throws -> [String: [String: Any]] {
        guard let section = try manifest()[name] as? [String: [String: Any]] else { throw CocoaError(.fileReadCorruptFile) }
        return section
    }
}

/// Builds small XMP packets for targeted tests (values are invented; nothing here is a preset).
enum XMPBuilder {
    static let crs = XMPNamespace.cameraRaw
    static let rdf = XMPNamespace.rdf

    /// `x:xmpmeta` / `rdf:RDF` / one `rdf:Description` with the given Camera Raw attributes and
    /// child element text.
    static func packet(_ attributes: [(String, String)] = [], elements: String = "", prefix: String = "crs") -> [UInt8] {
        let attributeText = attributes.map { " \(prefix):\($0.0)=\"\($0.1)\"" }.joined()
        let text = "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"\(rdf)\">"
            + "<rdf:Description rdf:about=\"\" xmlns:\(prefix)=\"\(crs)\"\(attributeText)>\(elements)</rdf:Description></rdf:RDF></x:xmpmeta>"
        return Array(text.utf8)
    }

    /// A develop preset: `PresetType="Normal"`, `ProcessVersion="15.4"` and the given settings.
    static func preset(_ settings: [(String, String)] = [], elements: String = "", process: String? = "15.4") -> [UInt8] {
        var attributes = [("PresetType", "Normal")]
        if let process { attributes.append(("ProcessVersion", process)) }
        return packet(attributes + settings, elements: elements)
    }

    static func failure(_ bytes: [UInt8], limits: XMPLimits = .standard) -> ParseFailure? {
        do {
            _ = try XMPReader.parse(bytes, limits: limits)
            return nil
        } catch let failure as ParseFailure {
            return failure
        } catch {
            return nil
        }
    }

    static func classifyFailure(_ bytes: [UInt8]) -> ParseFailure? {
        do {
            _ = try CRSClassifierCore.classify(bytes: bytes, context: .presetFile)
            return nil
        } catch let failure as ParseFailure {
            return failure
        } catch {
            return nil
        }
    }
}
