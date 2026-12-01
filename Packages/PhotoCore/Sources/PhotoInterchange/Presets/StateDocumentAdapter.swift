import PhotoDomain
import PhotoParsers

/// State-document mode (S22 brief section 6; lab sidecar-read spec section 4): a photo sidecar or
/// a Lightroom catalog row records the **state** of a photo, while a preset is a **delta**. The
/// per-field rules are ``PresetCompatibility``'s, field for field (the same capability set, the
/// same converters, the same "unverified mapping" flags, the same per-destination profile rules);
/// what differs is what an absence means and what a refusal blocks:
///
/// - **Sparse defaults.** Lightroom omits some fields at their default. For each field this build
///   converts: present → its value; absent → Lightroom's default for the row. The Lightroom
///   defaults table is NOT RUN (ADR-049.5), so an absent field is known only where its default is
///   documented to equal our operator default (``knownIdentityDefaults``); every other absent
///   converted field is listed as **default assumed (unverified)** and gets our operator default.
///   The result is encoded sparsely by the operators' own rule (equal-to-default parameters are not
///   stored).
/// - The document is the photo's own: deferred, unsupported and unknown fields make it **partial**
///   (listed, never silently dropped), with no "apply supported only" choice, because nothing the
///   user made in TruongRoom is overwritten (the destination is a fresh import baseline).
/// - Local and AI corrections are counted and kept, never applied here (Beta 2/3).
///
/// The caller decides the document class and the process-version gate (a sidecar and a catalog
/// row refuse different things); ``evaluate(_:capabilities:destination:)`` assumes a photo's
/// settings document of the PV2012 family whose fields are all valid. S23b's Lightroom adapter
/// applies the same rules (proposed at integration: it calls this type instead of its own loop).
public enum StateDocumentAdapter {
    /// Converted rows whose Lightroom default is documented to equal our operator's identity
    /// default, so an absent value needs no "default assumed" line: Exposure 0.
    public static let knownIdentityDefaults: Set<String> = [PresetApplyPlan.exposureRowID]

    /// A state document without `crs:ProcessVersion` (PresetWarning's text names a preset).
    public static let processVersionAbsent = "The settings do not state a process version; the current process is assumed (default assumed)."

    /// Field names of the local-correction containers (never applied here; counted).
    static let correctionContainers: Set<String> = [
        "MaskGroupBasedCorrections", "RetouchAreas", "CircularGradientBasedCorrections", "GradientBasedCorrections", "PaintBasedCorrections",
    ]

    public struct Evaluation: Sendable, Hashable {
        public var delta: PresetRecipeDelta = .empty
        public var applied: [String] = []
        public var substituted: [String] = []
        public var deferred: [String] = []
        public var unsupported: [String] = []
        public var unknown: [String] = []
        public var defaultAssumed: [String] = []
        public var unverifiedMapping: [String] = []
        public var localCorrections = 0
        /// A field of ``SidecarLensRule/lensRowIDs`` is present (ADR-073).
        public var lensSettings = false
        public var notes: [String] = []

        /// `fully`, `fullyWithSubstitutions` or `partial`.
        public var outcome: SidecarOutcome {
            if !deferred.isEmpty || !unsupported.isEmpty || !unknown.isEmpty || localCorrections > 0 { return .partial }
            return substituted.isEmpty ? .fully : .fullyWithSubstitutions
        }
    }

    public static func evaluate(
        _ document: CRSClassifiedDocument, capabilities: DevelopCapabilitySet = .current, destination: PresetDestination? = nil
    ) -> Evaluation {
        var result = Evaluation()
        switch document.processVersion {
        case .absent:
            result.defaultAssumed.append("ProcessVersion")
            result.notes.append(processVersionAbsent)
        case .otherPV2012(_, let newer):
            result.notes.append(newer ? PresetWarning.processVersionNewer.text : PresetWarning.processVersionOlder.text)
        case .current, .unreadable, .legacy:
            break
        }
        if document.requiresRGBTables {
            result.unsupported.append("RGBTable")
            result.notes.append(PresetCompatibility.Phrase.rgbTables)
        }

        var deltas: [PresetRecipeDelta] = []
        var present = Set<String>()
        var reports: [PresetFieldReport] = []
        var dehazeApplied = false
        for field in document.fields {
            if let rowID = field.rowID {
                present.insert(rowID)
                if SidecarLensRule.lensRowIDs.contains(rowID) { result.lensSettings = true }
            }
            if correctionContainers.contains(field.name) {
                result.localCorrections += containerCount(field, document: document)
                continue
            }
            let evaluated = PresetCompatibility.evaluate(field, in: document, capabilities: capabilities, destination: destination)
            let entry = evaluated.report
            reports.append(entry)
            switch entry.outcome {
            case .supported:
                result.applied.append(entry.name)
                if let delta = evaluated.delta { deltas.append(delta) }
                if entry.rowID == PresetApplyPlan.dehazeRowID, (field.value?.number ?? 0) != 0 { dehazeApplied = true }
            case .substituted:
                result.substituted.append(entry.name)
            case .deferred:
                result.deferred.append(entry.slice.map { "\(entry.name) (\($0))" } ?? entry.name)
            case .unsupported, .invalid:
                result.unsupported.append(entry.name)
            case .unknown:
                result.unknown.append(entry.name)
            case .inert, .metadata:
                break
            }
            if entry.unverifiedMapping, entry.outcome == .supported || entry.outcome == .deferred {
                result.unverifiedMapping.append(entry.name)
            }
        }
        // Sparse defaults: a converted field the document does not state.
        for entry in XMPFieldMap.entries
        where PresetApplyPlan.hasConverter(rowID: entry.rowID) && capabilities.renders(entry.operation, version: entry.version) {
            if !present.contains(entry.rowID), !knownIdentityDefaults.contains(entry.rowID) {
                result.defaultAssumed.append(fieldName(rowID: entry.rowID))
            }
        }
        if result.localCorrections > 0 {
            result.notes.append("\(result.localCorrections) local adjustments need Beta 2/3 (kept, not applied)")
        }
        // ADR-096: a photo whose settings hold a Defringe amount gets the R1 line once (its values are kept in
        // the retained source bytes and are not applied).
        if PresetCompatibility.defersDefringe(reports) { result.notes.append(DefringeAvailability.notAppliedNote) }
        // ADR-130 item 2: an applied non-zero Dehaze is named approximate in the photo's report, once.
        if dehazeApplied { result.notes.append(DehazeStatus.importedNote) }
        result.delta = PresetApplyPlan.merged(deltas)
        return result
    }

    /// The local field name of a table row (`FT-037` → `Exposure2012`).
    static func fieldName(rowID: String) -> String {
        CRSFieldTable.rows.first { $0.rowID == rowID }?.path ?? rowID
    }

    /// Items of a correction container: `MaskGroupBasedCorrections` from the classifier, the older
    /// containers from their RDF arrays; an empty container counts 0.
    private static func containerCount(_ field: CRSField, document: CRSClassifiedDocument) -> Int {
        if field.name == "MaskGroupBasedCorrections" { return document.corrections.count }
        guard case .opaque(let value)? = field.value else { return field.problem == nil ? 0 : 1 }
        switch value {
        case .array(_, let items): return items.count
        case .structure(let members): return members.isEmpty ? 0 : 1
        case .scalar(let text): return text.isEmpty ? 0 : 1
        }
    }
}
