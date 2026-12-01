import PhotoDomain
import PhotoParsers

/// Turns the structural reading of a preset (``CRSClassifiedDocument``) into what this build does
/// with it: a per-field outcome, the listed local corrections, the preset outcome and the delta of
/// native values (S22 brief section 5; lab classifier spec sections 4–6; ADR-049, ADR-054.1).
///
/// - A field is **supported** only when its mapped operation and version are in the capability
///   set, a converter exists *and* its value converts. Otherwise a mapped field is **deferred**
///   with the reason "operator not available in this build (arrives with S18)", or
///   **unsupported** with the value's reason (vignette style 2/3, a non-default Color Detail,
///   Upright…). Nothing is silently dropped.
/// - Value rules (INT-3): `WhiteBalance` Auto is deferred (E-AWB) and the illuminant presets are
///   unsupported; `Dehaze` applies with the note "approximate — not matching Lightroom" (ADR-130);
///   `AutoTone` False is inert and True deferred (per-photo Auto from presets is not in this
///   build); `Camera Monochrome` is substituted by the Black & White treatment.
/// - A mapped field whose units or semantics are unverified carries the **unverified mapping**
///   label, applied or deferred (ADR-049.5). A preset that states no process version carries
///   the **default assumed** label (the current process is assumed).
/// - Old and new process versions of the PV2012 family apply with a warning; PV2003/PV2010,
///   RGB tables, non-presets and any invalid value make the preset **unsupported**.
/// - Local corrections are listed and never applied here. A correction with an AI-mask component
///   makes the preset **needs adaptive masks**.
/// - Categorical dependencies are resolved per destination photo: `Adobe Standard` and the
///   `Adobe Color` look are *substituted* by Apple's native rendering (ADR-049.4); `Camera
///   Faithful` only where a matched look exists for the photo's camera; a non-empty
///   `CameraModelRestriction` blocks other cameras.
/// - The result is structural (document 32 levels 1–3). The wording is "settings mapped", never
///   "looks the same as Lightroom" (ADR-049.5).
public enum PresetCompatibility {
    /// The stored text of a scalar shown in the report is cut to this many characters.
    public static let lexicalDisplayLimit = 64
    static let correctionRoot = "MaskGroupBasedCorrections"

    enum Phrase {
        static let unknownField = "no field-table row for this Camera Raw field (never matched by name similarity)"
        static let notInBuild = "operator not available in this build"
        /// Batch B1-H (orchestrator decision 2026-10-11): `IncrementalTemperature`/`IncrementalTint`,
        /// the white balance of rendered files (OP-WB-RGB-1). No slice brings the operator (a backlog
        /// item), so the reason never names one.
        static let renderedWhiteBalance = "white balance for rendered files (JPEG, HEIC, TIFF, PNG): not available for this file type in this build"
        static let renderedWhiteBalanceOperation = "whiteBalanceRGB"
        static let noConverter = "the mapping for this field is not implemented in this build"
        static let local = "local adjustments arrive in Beta 2"
        static let adaptive = "needs adaptive masks (Beta 3)"
        static let substitutedNative = "Apple's native rendering is used (profile substituted)"
        static let nativeKept = "no substitute exists; Apple's native rendering is kept"
        static let noSettings = "the file contains no develop setting"
        static let rgbTables = "requires RGB tables (this build has no table renderer)"
        static let legacyProcess = "process version before 2012 (PV2003/PV2010) is not supported"
        /// ADR-096: a Defringe number of a colour whose amount is 0 or not stated, while Defringe is inert.
        static let defringeNeutral = "no Defringe amount for this color; " + DefringeAvailability.notAppliedNote
        /// ADR-096: the "slice" a deferred Defringe number waits for.
        static let defringeSlice = "R1"
    }

    /// ADR-096: the amount a document states for one Defringe colour (`crs:DefringePurpleAmount`,
    /// `crs:DefringeGreenAmount`), 0 when it is absent. A stated value that is not a number counts as
    /// not 0 (its own field is reported invalid).
    static func defringeAmount(of color: DefringeColor, in document: CRSClassifiedDocument) -> Double {
        guard let field = document.field(DefringeXMPMapping.crsName(color.amountField)) else { return 0 }
        return field.value?.number ?? .nan
    }

    /// ADR-096: whether any field of the evaluated reports is a Defringe number deferred to R1 (a state
    /// document's report then carries ``DefringeAvailability/notAppliedNote`` once).
    static func defersDefringe(_ reports: [PresetFieldReport]) -> Bool {
        reports.contains { $0.operation == DefringeValues.operationID && $0.outcome == .deferred }
    }

    /// SHA-256 over the field table version, the field map version and the capability set. A
    /// stored classification belongs to exactly one such hash.
    public static func capabilityHash(_ capabilities: DevelopCapabilitySet) -> SHA256Digest {
        digest(Array("table \(CRSFieldTable.version)\nmap \(XMPFieldMap.version)\n\(capabilities.canonicalText)".utf8))
    }

    static func digest(_ bytes: [UInt8]) -> SHA256Digest {
        guard let digest = try? SHA256Digest(bytes: ParserSHA256.digest(bytes)) else {
            preconditionFailure("SHA-256 is always 32 bytes")
        }
        return digest
    }

    public static func evaluate(
        _ document: CRSClassifiedDocument, capabilities: DevelopCapabilitySet = .current, destination: PresetDestination? = nil
    ) -> PresetCompatibilityReport {
        var reasons: [String] = []
        var warnings: [PresetWarning] = []
        switch document.documentClass {
        case .developPreset: break
        case .lookProfile: reasons.append("not a develop preset: a look or profile (no look renderer in this build)")
        case .photoSidecar: reasons.append("not a develop preset: a photo sidecar")
        case .renderedOutput: reasons.append("not a develop preset: metadata of an already rendered file")
        case .unknownSettingsFile: reasons.append("not a develop preset: Camera Raw settings without PresetType=Normal")
        case .noCameraRawSettings: reasons.append("not a develop preset: no Camera Raw settings")
        }
        if document.requiresRGBTables { reasons.append(Phrase.rgbTables) }
        switch document.processVersion {
        case .absent: warnings.append(.processVersionAbsent)
        case .current, .unreadable: break
        case .otherPV2012(_, let newer): warnings.append(newer ? .processVersionNewer : .processVersionOlder)
        case .legacy: reasons.append(Phrase.legacyProcess)
        }
        for field in document.invalidFields {
            reasons.append("invalid value in \(field.name): \(field.problem?.reason ?? "invalid")")
        }

        var fields: [PresetFieldReport] = []
        var counts = PresetOutcomeCounts()
        var deltas: [PresetRecipeDelta] = []
        var applied: [String] = []
        for field in document.fields where field.name != correctionRoot {
            let evaluated = evaluate(field, in: document, capabilities: capabilities, destination: destination)
            fields.append(evaluated.report)
            counts[evaluated.report.outcome] += 1
            if let delta = evaluated.delta, let rowID = field.rowID {
                deltas.append(delta)
                applied.append(rowID)
            }
        }
        let corrections = document.corrections.enumerated().map { index, correction in
            report(of: correction, index: index + 1)
        }

        let outcome: PresetOutcome
        if !reasons.isEmpty {
            outcome = .unsupported
        } else if counts.settings == 0, corrections.isEmpty {
            reasons.append(Phrase.noSettings)
            outcome = .unsupported
        } else if corrections.contains(where: \.adaptive) {
            outcome = .needsAdaptive
        } else if counts.deferred + counts.unsupported + counts.unknown > 0 || !corrections.isEmpty {
            outcome = .partial
        } else {
            outcome = counts.substituted > 0 ? .fullyWithSubstitutions : .fully
        }
        let usable = outcome != .unsupported
        return PresetCompatibilityReport(
            outcome: outcome, reasons: reasons, fields: fields, corrections: corrections, counts: counts, warnings: warnings,
            capabilityHash: capabilityHash(capabilities), tableVersion: CRSFieldTable.version,
            delta: usable ? PresetApplyPlan.merged(deltas) : .empty, appliedRowIDs: usable ? applied : [],
            destinationBlock: usable ? destinationBlock(document, destination: destination) : nil
        )
    }

    // MARK: Fields

    struct Evaluated {
        let report: PresetFieldReport
        let delta: PresetRecipeDelta?
    }

    static func evaluate(
        _ field: CRSField, in document: CRSClassifiedDocument, capabilities: DevelopCapabilitySet, destination: PresetDestination?
    ) -> Evaluated {
        let row = field.row
        let entry = row.flatMap { XMPFieldMap.entry(rowID: $0.rowID) }
        var lexical: String?
        if let text = field.lexical { lexical = String(text.prefix(lexicalDisplayLimit)) }
        func make(
            _ outcome: PresetFieldOutcome, _ reason: String, slice: String? = nil, unverified: Bool = false, delta: PresetRecipeDelta? = nil
        ) -> Evaluated {
            Evaluated(
                report: PresetFieldReport(
                    name: field.name, rowID: field.rowID, outcome: outcome, reason: reason, lexical: lexical, operation: entry?.operation,
                    slice: slice, unverifiedMapping: unverified
                ),
                delta: delta
            )
        }
        if let problem = field.problem { return make(.invalid, problem.reason) }
        guard let row else { return make(.unknown, Phrase.unknownField) }

        // The mapping's units or semantics are unverified (ADR-049.5): the label travels with the
        // field whether it is applied now or deferred.
        var unverified = entry?.unverifiedMapping ?? false
        // ADR-115 area review EF finding 5: a Transform field at its neutral value (0; Scale 100) is applied, and
        // maps exactly whatever the unverified signs and units are, so it carries no unverified label.
        if let perspective = PresetApplyPlan.perspectiveRows[row.rowID], field.value?.number == Double(perspective.defaultValue) {
            unverified = false
        }

        // Value-specific rules (lab classifier spec section 4).
        switch field.name {
        case "Temperature", "Tint":
            // Under a white balance that is not Custom the numbers are Lightroom's readout.
            if let mode = document.field("WhiteBalance")?.text, mode != "Custom" {
                return make(.inert, "a readout under a white balance that is not Custom")
            }
            // Without WhiteBalance in a preset they are read as Custom: an unverified reading (lab OQ-03).
            if document.field("WhiteBalance") == nil { unverified = true }
        case "WhiteBalance":
            switch field.text {
            case "Auto"?:
                // No Auto in Beta 1 (ADR-150 item 14); never Lightroom's values.
                return make(.deferred, WhiteBalanceFeatures.autoUnavailableReason)
            case "As Shot"?, "Custom"?, nil:
                break
            default:
                if !field.isUnrecognizedValue {
                    return make(.unsupported, "white balance presets (Daylight, Cloudy, …) have no counterpart in this build")
                }
            }
        case "AutoTone":
            if field.boolean == false { return make(.inert, "Auto Tone off") }
            return make(.deferred, "Auto Tone from a preset (computed per photo) is not available in this build")
        case "CameraProfile":
            return cameraProfile(field, capabilities: capabilities, destination: destination, make: make)
        case "Look":
            let name = field.member("Name") ?? ""
            if field.value?.isEmpty ?? true { return make(.inert, "empty") }
            return name == "Adobe Color"
                ? make(.substituted, "the Adobe Color look: " + Phrase.substitutedNative + "; look tables are never used")
                : make(.unsupported, "this look: " + Phrase.nativeKept)
        default:
            break
        }

        if field.isInertValue {
            switch row.inert {
            case .always: return make(.inert, "bookkeeping; no rendering effect")
            case .number: return make(.inert, "at its default value")
            case .zeroOrEmpty, .none: return make(.inert, "at its neutral value")
            }
        }
        switch row.support {
        case .metadata:
            return make(.metadata, "")
        case .inertBookkeeping:
            return make(.unsupported, "a legacy or bookkeeping field with a non-default value")
        case .beta2Local:
            if field.value?.isEmpty ?? false { return make(.inert, "empty") }
            return make(.deferred, Phrase.local)
        case .beta3Adaptive:
            return make(.deferred, Phrase.adaptive)
        case .r1Unassigned:
            return make(.unsupported, "planned for the first release; no operator in this build")
        case .r2:
            return make(.unsupported, "planned after the first release")
        case .excluded:
            return make(.unsupported, "an excluded feature")
        case .unsupported:
            return make(.unsupported, "no operator is planned (legacy field or unknown semantics)")
        case .beta1Supported, .beta1Substituted:
            guard let entry else { return make(.unsupported, "not a develop setting of a preset") }
            if field.isUnrecognizedValue { return make(.unsupported, "the value is not recognized") }
            guard capabilities.renders(entry.operation, version: entry.version) else {
                if entry.operation == Phrase.renderedWhiteBalanceOperation {
                    return make(.deferred, Phrase.renderedWhiteBalance, slice: nil, unverified: unverified)
                }
                // ADR-096: Defringe is inert until R1. A colour whose amount is 0 (or not stated) changes
                // nothing, so its numbers are inert; otherwise each number of that colour is deferred with
                // the R1 note. The values stay in the stored source bytes; nothing is applied.
                if entry.operation == DefringeValues.operationID, let field = DefringeXMPMapping.field(rowID: row.rowID) {
                    if Self.defringeAmount(of: field.color, in: document) == 0 {
                        return make(.inert, Phrase.defringeNeutral, unverified: false)
                    }
                    return make(.deferred, DefringeAvailability.notAppliedNote, slice: Phrase.defringeSlice, unverified: unverified)
                }
                return make(.deferred, Phrase.notInBuild + " (arrives with \(entry.slice))", slice: entry.slice, unverified: unverified)
            }
            switch PresetApplyPlan.conversion(of: field, in: document) {
            case .noConverter:
                return make(.deferred, Phrase.noConverter, slice: entry.slice, unverified: unverified)
            case .unsupported(let reason):
                return make(.unsupported, reason, unverified: unverified)
            case .converted(let converted):
                // Per destination: a provider-stage setting the photo cannot apply (a rendered file,
                // Luminance noise reduction on another decoder) is unsupported for that photo.
                if let destination {
                    if destination.isRenderedFile == true, field.name == "Temperature" || field.name == "Tint" {
                        return make(.unsupported, "for this photo: white balance in kelvin is available for RAW photos only", unverified: unverified)
                    }
                    for (path, value) in converted.delta.settings {
                        if let reason = destination.unavailableReason(path: path, value: value) {
                            return make(.unsupported, "for this photo: " + reason, unverified: unverified)
                        }
                    }
                }
                return make(.supported, converted.note, unverified: unverified, delta: converted.delta)
            }
        }
    }

    /// `crs:CameraProfile`, per destination (S22 brief section 5; contradictions C22-5).
    private static func cameraProfile(
        _ field: CRSField, capabilities: DevelopCapabilitySet, destination: PresetDestination?,
        make: (PresetFieldOutcome, String, String?, Bool, PresetRecipeDelta?) -> Evaluated
    ) -> Evaluated {
        let name = field.text ?? ""
        switch name {
        case "":
            return make(.inert, "empty", nil, false, nil)
        case "Adobe Standard":
            return make(.substituted, "Adobe Standard: " + Phrase.substitutedNative, nil, false, nil)
        case "Camera Faithful":
            let matched: Bool
            if let destination {
                matched = destination.cameraModel.map { capabilities.matchedLookCameras.contains($0) } ?? false
            } else {
                matched = !capabilities.matchedLookCameras.isEmpty
            }
            return matched
                ? make(.substituted, "Camera Faithful: the matched Faithful look is used where the photo's camera has one", nil, false, nil)
                : make(.unsupported, "Camera Faithful has no matched look here; " + Phrase.nativeKept, nil, false, nil)
        case "Camera Monochrome":
            // S10's Black & White treatment stands in for the monochrome profile (its mixer keeps
            // its own values); a categorical substitution, always listed.
            guard capabilities.renders(ColorMixerValues.operationID, version: ColorMixerValues.algorithmVersion) else {
                return make(.deferred, "needs the black-and-white treatment; " + Phrase.notInBuild + " (arrives with S10)", "S10", false, nil)
            }
            let delta = PresetRecipeDelta(settings: [PresetFieldTable.mixerModePath: .token(MixerMode.grayscale.rawValue)])
            return make(.substituted, "Camera Monochrome: our Black & White treatment is used (profile substituted)", nil, false, delta)
        default:
            return make(.unsupported, "this profile: " + Phrase.nativeKept, nil, false, nil)
        }
    }

    /// A non-empty `CameraModelRestriction` applies only to exactly that camera model.
    private static func destinationBlock(_ document: CRSClassifiedDocument, destination: PresetDestination?) -> String? {
        guard let destination, let restriction = document.field("CameraModelRestriction")?.text, !restriction.isEmpty else { return nil }
        guard let model = destination.cameraModel else {
            return "Camera mismatch: this preset is restricted to one camera model and this photo's model is unknown"
        }
        return model == restriction ? nil : "Camera mismatch: this preset is restricted to another camera model"
    }

    // MARK: Local corrections

    private static func report(of correction: CRSCorrection, index: Int) -> PresetCorrectionReport {
        let maskFields = correction.masks.flatMap(\.fields)
        let adaptive = maskFields.contains { $0.row?.support == .beta3Adaptive }
        let invalid = correction.fields.contains { $0.problem != nil } || maskFields.contains { $0.problem != nil }
        return PresetCorrectionReport(
            index: index, outcome: invalid ? .invalid : .deferred,
            reason: invalid ? "an invalid value" : (adaptive ? Phrase.adaptive : Phrase.local), adaptive: adaptive,
            selectors: correction.masks.map(selector), fieldCount: correction.fields.count + maskFields.count
        )
    }

    /// The candidate selector of a mask component from its observed structural tuple (document
    /// 36: candidate mappings, restricted to the fixture context; never from the mask's name).
    static func selector(_ mask: CRSMaskComponent) -> String {
        func integer(_ name: String) -> Int? {
            if case .integer(let value) = mask.field(name)?.value { return value }
            return nil
        }
        guard let subType = integer("MaskSubType") else { return "manual mask" }
        // -1 stands for "no subcategory".
        let category = integer("MaskSubCategoryID") ?? -1
        let inverted = mask.field("MaskInverted")?.boolean ?? false
        switch (subType, category) {
        case (1, -1): return inverted ? "background, inverted subject (candidate)" : "subject (candidate)"
        case (2, -1): return "sky (candidate)"
        case (3, 2): return "facial skin (candidate)"
        case (3, 3): return "iris and pupil (candidate)"
        case (3, 4): return "body skin (candidate)"
        case (3, 5): return "hair (candidate)"
        case (3, 6): return "lips (candidate)"
        case (3, 9): return "eyebrows (candidate)"
        default: return "unrecognized selector"
        }
    }
}
