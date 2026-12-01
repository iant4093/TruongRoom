import Foundation
import PhotoContracts
import PhotoDomain

/// The develop preset popup of the import sheet and the preset step's re-derivation on resume
/// (S22c A17; docs/33:30; S22 brief section 9): only **Fully supported** presets are listed, and
/// the application is exactly S22's full apply of the preset's current version under this
/// build's capability set (the same fields ``PresetApplyCoordinator/decide(preset:report:base:)``
/// fills for `.apply`). The import applies it to each photo's baseline; a photo whose baseline
/// already holds the settings gets no step ("unchanged"), as in Develop.
public struct ImportPresetResolver: ImportPresetResolving {
    private let library: any PresetLibraryService

    public init(library: any PresetLibraryService) {
        self.library = library
    }

    /// One entry of the import sheet's preset popup.
    public struct Entry: Sendable, Hashable, Identifiable {
        public let preset: PresetRecord
        public let choice: ImportPresetChoice
        public var id: PresetID { preset.presetID }
        /// "Group / Name" (the panel's grouping).
        public var title: String { preset.group.isEmpty ? preset.name : "\(preset.group) / \(preset.name)" }
    }

    /// Every visible preset whose current version is Fully supported (with or without
    /// substitutions) under this build, in the panel's order. Partial, adaptive and
    /// unsupported presets are not offered at import (they need "Apply supported settings only").
    public func fullySupported() async -> [Entry] {
        var entries: [Entry] = []
        for preset in await library.snapshot().visible {
            guard let version = preset.currentVersion,
                  let report = try? await library.report(for: version.versionID, destination: nil),
                  let application = Self.application(preset: preset, version: version, report: report),
                  let choice = try? ImportPresetChoice(application: application)
            else { continue }
            entries.append(Entry(preset: preset, choice: choice))
        }
        return entries
    }

    public func application(presetID: PresetID, versionID: PresetVersionID) async -> PresetApplication? {
        guard let preset = await library.snapshot().preset(presetID), !preset.isDeleted,
              let version = preset.versions.first(where: { $0.versionID == versionID }),
              let report = try? await library.report(for: versionID, destination: nil)
        else { return nil }
        return Self.application(preset: preset, version: version, report: report)
    }

    /// The full application of a Fully supported version, or nil.
    static func application(preset: PresetRecord, version: PresetVersionRecord, report: PresetCompatibilityReport) -> PresetApplication? {
        guard report.applyBlockedReason == nil, report.canApplyFully else { return nil }
        return PresetApplication(
            presetID: preset.presetID, versionID: version.versionID, sourceHash: version.sourceHash, capabilityHash: report.capabilityHash,
            tableVersion: report.tableVersion, mode: .full, name: preset.name, appliedRowIDs: report.appliedRowIDs, delta: report.delta
        )
    }
}
