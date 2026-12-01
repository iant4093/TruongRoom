import PhotoDomain
import PhotoParsers

/// The capability report of a **native** version (a preset made in TruongRoom, S22c), in the same
/// form as an imported preset's so the list, the report sheet, hover preview and apply need no
/// second path.
///
/// - A known setting whose operation and version this build renders is *supported*; otherwise
///   it is *deferred* ("operator not available in this build"), which can happen when a library
///   made by a newer build is opened by an older one.
/// - A path this build does not know is *unknown* ("a setting from a newer TruongRoom").
/// - Native settings are TruongRoom's own values, so there is no unverified mapping, no process
///   version and no default assumed.
/// - The applied row IDs are the mapped Camera Raw rows (`FT-037`), so the command intent of a
///   native apply reads like an imported one; a TruongRoom-only setting is named `native:<path>`.
public enum NativePresetCompatibility {
    static let newerSetting = "a setting from a newer TruongRoom; this build does not know it"

    public static func evaluate(
        _ document: NativePresetDocument, capabilities: DevelopCapabilitySet, destination: PresetDestination? = nil
    ) throws(ParseFailure) -> PresetCompatibilityReport {
        // Every known value is validated first: a damaged stored value is an integrity failure, never a partial reading.
        let reading = try NativePresetFields.read(document)
        var fields: [PresetFieldReport] = []
        var counts = PresetOutcomeCounts()
        var applied: [String] = []
        var settings: [String: PresetSettingValue] = [:]
        for setting in document.settings {
            guard let field = NativePresetFields.field(setting.path), let value = reading.delta.settings[setting.path] else {
                fields.append(PresetFieldReport(
                    name: setting.path, rowID: nil, outcome: .unknown, reason: newerSetting, lexical: lexical(setting.value), operation: nil, slice: nil
                ))
                counts[.unknown] += 1
                continue
            }
            let outcome: PresetFieldOutcome
            var reason = ""
            if !capabilities.renders(field.operation, version: field.version) {
                outcome = .deferred
                // ADR-096: a native preset made while Defringe rendered (none in user builds) keeps its numbers;
                // they are not applied until R1.
                reason = field.operation == DefringeValues.operationID ? DefringeAvailability.notAppliedNote : PresetCompatibility.Phrase.notInBuild
            } else if let blocked = destination?.unavailableReason(path: field.path, value: value) {
                // Per destination (a rendered file, Luminance noise reduction on another decoder).
                outcome = .unsupported
                reason = "for this photo: " + blocked
            } else {
                outcome = .supported
                settings[field.path] = value
                applied.append(field.crsRowID ?? "native:" + field.path)
            }
            fields.append(PresetFieldReport(
                name: field.title, rowID: field.crsRowID, outcome: outcome, reason: reason, lexical: lexical(setting.value), operation: field.operation,
                slice: nil
            ))
            counts[outcome] += 1
        }
        let builder = NativePresetFields.Builder(settings: settings)
        var reasons: [String] = []
        let outcome: PresetOutcome
        if counts.settings == 0 {
            reasons.append(PresetCompatibility.Phrase.noSettings)
            outcome = .unsupported
        } else if counts.deferred + counts.unsupported + counts.unknown > 0 {
            outcome = .partial
        } else {
            outcome = .fully
        }
        return PresetCompatibilityReport(
            outcome: outcome, reasons: reasons, fields: fields, corrections: [], counts: counts, warnings: [],
            capabilityHash: PresetCompatibility.capabilityHash(capabilities), tableVersion: NativePresetFields.tableVersion,
            delta: outcome == .unsupported ? .empty : builder.delta, appliedRowIDs: outcome == .unsupported ? [] : applied,
            destinationBlock: nil
        )
    }

    private static func lexical(_ value: CRSEncodedValue) -> String {
        switch value {
        case .scalar(let text): String(text.prefix(PresetCompatibility.lexicalDisplayLimit))
        case .sequence(let items): String(items.joined(separator: "; ").prefix(PresetCompatibility.lexicalDisplayLimit))
        }
    }
}
