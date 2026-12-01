import Foundation
import PhotoDomain
import PhotoParsers

/// The camera defaults file as Domain values (S18b): PhotoParsers' strict reader, then the Domain
/// validators. nil for bytes either refuses — the caller then runs with camera defaults **off**
/// and says so (never a crash, never a guess; test U-5). The composition root hands this function
/// to PhotoApplication's `CameraDefaultsController`, which depends on no parser.
public enum CameraDefaultsDecoding {
    public static func decode(_ data: Data) -> CameraDefaults? {
        let parsed: ParsedCameraDefaults
        do throws(ParseFailure) {
            parsed = try CameraDefaultsDocumentParser.parse([UInt8](data))
        } catch {
            return nil
        }
        var entries: [CameraDefaultEntry] = []
        for entry in parsed.defaults {
            guard let made = try? CameraDefaultEntry(make: entry.make, model: entry.model, lookID: entry.lookID) else { return nil }
            entries.append(made)
        }
        return try? CameraDefaults(entries: entries)
    }
}
