import Foundation
import PhotoDomain

// S22c: making, updating and exporting develop presets (S22 brief section 10; documents 12, 32;
// ADR-049.5, ADR-054.1, ADR-059). PhotoInterchange's `PresetLibrary` implements
// ``PresetAuthoringService`` next to ``PresetLibraryService``; it is a separate protocol so the
// S22a fakes of the import service stay valid.
//
// A preset the user makes is a `native` version in the shared library: its settings are stored
// by native field path (a native preset document under `sources/`), one manifest replace per
// change, durable before the call returns. Export writes a Lightroom-format file only from
// settings that have an export encoder and a mapping this build supports; an unmodified imported
// preset is exported as its original bytes.

/// The result of New Preset… or Update with Current Settings.
public struct PresetAuthoringResult: Sendable, Hashable {
    public let snapshot: PresetLibrarySnapshot
    public let presetID: PresetID
    /// The new current version, or nil when Update found the same settings (nothing written).
    public let versionID: PresetVersionID?

    public init(snapshot: PresetLibrarySnapshot, presetID: PresetID, versionID: PresetVersionID?) {
        self.snapshot = snapshot
        self.presetID = presetID
        self.versionID = versionID
    }

    public var changed: Bool { versionID != nil }
}

/// What Export Preset… produced.
public enum PresetExportResult: Sendable, Hashable {
    /// The file to save: UTF-8 RDF/XMP, already read back by the strict reader. The suggested
    /// name is the preset's name made safe for a file name, with `.xmp`.
    case ready(bytes: Data, suggestedFileName: String, report: PresetExportReport)
    /// The default export would leave settings out; nothing was written. The report lists them;
    /// the user may choose "Export Supported Settings Only".
    case blocked(PresetExportReport)

    public var report: PresetExportReport {
        switch self {
        case .ready(_, _, let report), .blocked(let report): report
        }
    }
}

public protocol PresetAuthoringService: Sendable {
    /// The settings this build can write to a Lightroom-format file, by title ("Exposure"), for
    /// the dialogs' honest note.
    var exportableSettingTitles: [String] { get }
    /// Registers a new preset whose only version holds `settings` (at least one). A live preset
    /// with the same name in the same group is refused (`invalidInput`): Update with Current
    /// Settings changes an existing preset.
    func createPreset(name: String, group: String, settings: PresetRecipeDelta) async throws -> PresetAuthoringResult
    /// Adds a native version with exactly `settings` and makes it current; the older versions
    /// stay. Identical settings to a native current version write nothing.
    func updatePreset(_ presetID: PresetID, settings: PresetRecipeDelta) async throws -> PresetAuthoringResult
    /// The Lightroom-format bytes of the preset's current version (nothing is written to disk).
    func exportPreset(_ presetID: PresetID, mode: PresetExportMode) async throws -> PresetExportResult
}
