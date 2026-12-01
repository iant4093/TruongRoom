import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The sidecar side of WF-21 (S22b; S22 brief section 9 items 3–6; lab sidecar-read spec sections
/// 3–5; ADR-049, ADR-054.1, ADR-073). One sidecar's bytes, read once by the import, become:
///
/// 1. **Classification in sidecar context** (the order of the spec):
///    - unreadable, over a limit, a DTD or entity → `unreadable` with the typed error (the photo
///      still imports with the neutral baseline);
///    - `crs:PresetType` present → "preset file next to photo, not applied" (nothing from it);
///    - `crs:AlreadyApplied=True` → not applied (rendered output metadata; nothing from it);
///    - `crs:RawFileName` present and not the original's name (NFC, case-insensitive) → "names
///      another file", not applied (nothing from it);
///    - no Camera Raw property → `metadataOnly`;
///    - PV2003/PV2010 → develop settings not applied, metadata read (ADR-054.1); other PV2012
///      versions apply with the warning (ADR-049.1);
///    - an invalid develop value → develop settings not applied, metadata read (never guessed);
///    - otherwise the state-document evaluation (``StateDocumentAdapter``): `fully`,
///      `fullyWithSubstitutions` or `partial`.
/// 2. **Metadata** on the same baseline revision: `xmp:Rating` 0…5; −1 → Rejected with rating 0
///    (reported); `xmp:Label` matched against the three known label sets (unmatched text is
///    reported, never guessed); `lr:hierarchicalSubject` (else `dc:subject`) as the baseline's
///    keywords, winning over the original's own (a difference is reported); a `tiff:Orientation`
///    that differs from the file's EXIF is reported, not applied (C22-11, unverified).
/// 3. **Retained bytes**: the exact bytes of a sidecar that is this photo's own (zlib-compressed,
///    with their length and SHA-256) so a later build can apply what this one defers.
///
/// The result is structural (ADR-049.5): "settings mapped", never "looks as in Lightroom".
public struct SidecarInterchangeAdapter: SidecarInterchangeAdapting {
    let capabilities: DevelopCapabilitySet

    public init(capabilities: DevelopCapabilitySet = .current) {
        self.capabilities = capabilities
    }

    public var identity: String {
        "crs field table \(CRSFieldTable.version) / \(XMPFieldMap.version) / capabilities \(PresetCompatibility.capabilityHash(capabilities).hex.prefix(12))"
    }

    var tableVersion: String { "\(CRSFieldTable.version) \(XMPFieldMap.version)" }

    enum Phrase {
        static let rejectedRating = "xmp:Rating -1 (reject) read as the Rejected flag with no rating"
        static let unmatchedLabel = "the label text matches none of the three known label sets; no label was set"
        static let orientation = "rotation in sidecar not applied (unverified)"
        static let embeddedKeywords = "the photo's own keywords differ; the sidecar's keywords are used"
        static let keywordsDropped = "keywords that are not valid names were not applied"
        static let keywordsCapped = "only the first 512 keywords were applied"
        static let notRetained = "the sidecar bytes could not be kept for a later build"
    }

    // MARK: Adapt

    public func adapt(_ file: SidecarFileBytes, sidecarFileName: String, photo: SidecarPhotoContext) -> SidecarAdaptation {
        var report = SidecarReadReport(sidecarFileName: Self.fileName(sidecarFileName), outcome: .unreadable, tableVersion: tableVersion)
        report.sidecarSHA256 = file.sha256
        report.sidecarSize = file.byteLength
        let document: SidecarDocument
        do {
            document = try SidecarReader.read(file.bytes)
        } catch {
            report.error = "parse.\(error.kind.rawValue)"
            report.note(error.reason)
            return finished(report, delta: .empty, metadata: .none, retained: nil)
        }
        let settings = document.settings
        report.processVersion = settings.field("ProcessVersion")?.lexical.map { String($0.prefix(16)) }

        // Files that are not this photo's own sidecar: nothing is taken from them.
        switch settings.documentClass {
        case .developPreset, .lookProfile, .unknownSettingsFile:
            return notApplied(report, .presetFile)
        case .renderedOutput:
            return notApplied(report, .alreadyApplied)
        case .photoSidecar, .noCameraRawSettings:
            break
        }
        if let named = settings.field("RawFileName"), named.problem == nil, let text = named.text, !text.isEmpty,
           ImportPaths.destinationKey(text) != ImportPaths.destinationKey(photo.originalFileName) {
            return notApplied(report, .namesAnotherFile)
        }

        // This photo's sidecar: its metadata applies whatever happens to its develop settings.
        var metadata = Self.metadata(document.metadata, photo: photo, report: &report)
        let retained = Self.retained(file, report: &report)
        if settings.documentClass == .noCameraRawSettings {
            report.outcome = .metadataOnly
            return finished(report, delta: .empty, metadata: metadata, retained: retained)
        }
        if case .legacy = settings.processVersion {
            report.outcome = .notApplied
            report.reason = SidecarNotAppliedReason.processVersionUnsupported.rawValue
            return finished(report, delta: .empty, metadata: metadata, retained: retained)
        }
        let invalid = settings.invalidFields
        if !invalid.isEmpty {
            report.outcome = .notApplied
            report.reason = SidecarNotAppliedReason.invalidSettings.rawValue
            report.unsupported = invalid.map { "\($0.name): \($0.problem?.reason ?? "invalid")" }
            return finished(report, delta: .empty, metadata: metadata, retained: retained)
        }
        let evaluation = StateDocumentAdapter.evaluate(settings, capabilities: capabilities, destination: PresetDestination(cameraModel: photo.cameraModel, renderingDecoder: photo.renderingDecoder, requiresKnownDecoder: true))
        report.outcome = evaluation.outcome
        report.applied = evaluation.applied
        report.substituted = evaluation.substituted
        report.deferred = evaluation.deferred
        report.unsupported = evaluation.unsupported
        report.unknown = evaluation.unknown
        report.defaultAssumed = evaluation.defaultAssumed
        report.unverifiedMapping = evaluation.unverifiedMapping
        report.localCorrections = evaluation.localCorrections
        report.lensSettings = evaluation.lensSettings
        for note in evaluation.notes { report.note(note) }
        if metadata.isEmpty { metadata = .none }
        var adaptation = finished(report, delta: evaluation.delta, metadata: metadata, retained: retained)
        // ADR-101.6: the lens profile Lightroom names ("Camera Settings" → built-in correction on, unverified).
        if let name = settings.field("LensProfileName"), name.problem == nil, let text = name.text, !text.isEmpty {
            adaptation.lightroomLensProfileName = String(text.prefix(256))
        }
        return adaptation
    }

    public func notRead(sidecarFileName: String, problem: SidecarFileProblem?, reason: SidecarNotAppliedReason?) -> SidecarAdaptation {
        var report = SidecarReadReport(sidecarFileName: Self.fileName(sidecarFileName), outcome: problem == nil ? .notApplied : .unreadable,
                                       tableVersion: tableVersion)
        report.error = problem?.token
        report.reason = reason?.rawValue
        return finished(report, delta: .empty, metadata: .none, retained: nil)
    }

    private func notApplied(_ report: SidecarReadReport, _ reason: SidecarNotAppliedReason) -> SidecarAdaptation {
        var report = report
        report.outcome = .notApplied
        report.reason = reason.rawValue
        return finished(report, delta: .empty, metadata: .none, retained: nil)
    }

    private func finished(_ report: SidecarReadReport, delta: PresetRecipeDelta, metadata: SidecarMetadataDecision, retained: RetainedSidecar?) -> SidecarAdaptation {
        // The counts of the CSV come from the full lists; the stored lists are bounded.
        var bounded = report
        bounded.bound()
        return SidecarAdaptation(
            report: bounded, counts: SidecarCounts(report), delta: report.outcome.appliesDevelopSettings ? delta : .empty, metadata: metadata,
            retained: retained
        )
    }

    // MARK: Metadata

    static func metadata(_ fields: SidecarMetadataFields, photo: SidecarPhotoContext, report: inout SidecarReadReport) -> SidecarMetadataDecision {
        var decision = SidecarMetadataDecision()
        var values = PhotoMetadata.unmarked
        var touched = false
        switch fields.rating {
        case .absent: break
        case .invalid(let problem): report.note("xmp:Rating not applied: \(problem.reason)")
        case .value(let stars):
            report.rating = stars
            if stars == -1 {
                values.pick = .rejected
                report.note(Phrase.rejectedRating)
                touched = true
            } else if let rating = try? Rating(stars) {
                values.rating = rating
                touched = true
            }
        }
        switch fields.label {
        case .absent: break
        case .invalid(let problem): report.note("xmp:Label not applied: \(problem.reason)")
        case .value(let text):
            report.label = text
            if let slot = XMPLabelSets.slot(for: text) {
                report.labelSlot = slot.label
                values.colorLabel = slot.label
                touched = true
            } else {
                report.note(Phrase.unmatchedLabel)
            }
        }
        if touched { decision.metadata = values }

        // Batch B1-H (decision 9): descriptive text, each field read once, bounded, listed in the report.
        let texts: [(DescriptiveField, String, SidecarReading<String>)] = [
            (.title, "dc:title", fields.title), (.caption, "dc:description", fields.caption),
            (.creator, "dc:creator", fields.creator), (.copyright, "dc:rights", fields.copyright),
        ]
        for (field, name, reading) in texts {
            switch reading {
            case .absent: break
            case .invalid(let problem): report.note("\(name) not applied: \(problem.reason)")
            case .value(let text):
                if let stored = try? DescriptiveText.normalized(text, for: field), !stored.isEmpty {
                    decision.descriptive[field] = stored
                    report.note("\(name) read: \(field.rawValue)")
                } else {
                    report.note("\(name) not applied: not storable as \(field.rawValue)")
                }
            }
        }

        // Keywords: the hierarchy when the sidecar has one, else the flat names.
        if let problem = fields.hierarchicalSubjects.problem { report.note("lr:hierarchicalSubject not applied: \(problem.reason)") }
        if let problem = fields.subjects.problem { report.note("dc:subject not applied: \(problem.reason)") }
        var names: [String] = []
        if let paths = fields.hierarchicalSubjects.value, !paths.isEmpty {
            var kept: [[String]] = []
            for path in paths {
                let levels = path.compactMap(KeywordName.normalized)
                guard levels.count == path.count, !levels.isEmpty else {
                    report.note(Phrase.keywordsDropped)
                    continue
                }
                if !kept.contains(levels) { kept.append(levels) }
            }
            if kept.count > DescriptiveSet.maximumKeywords {
                kept = Array(kept.prefix(DescriptiveSet.maximumKeywords))
                report.note(Phrase.keywordsCapped)
            }
            decision.keywordPaths = kept
            names = kept.compactMap(\.last)
        } else if let flat = fields.subjects.value, !flat.isEmpty {
            var kept: [String] = []
            for name in flat {
                if let normalized = KeywordName.normalized(name) {
                    if !kept.contains(normalized) { kept.append(normalized) }
                } else {
                    report.note(Phrase.keywordsDropped)
                }
            }
            if kept.count > DescriptiveSet.maximumKeywords {
                kept = Array(kept.prefix(DescriptiveSet.maximumKeywords))
                report.note(Phrase.keywordsCapped)
            }
            decision.keywordNames = kept
            names = kept
        }
        report.keywordCount = names.count
        if !names.isEmpty, !photo.embeddedKeywords.isEmpty,
           Set(names.map(ImportPaths.destinationKey)) != Set(photo.embeddedKeywords.map(ImportPaths.destinationKey)) {
            report.note(Phrase.embeddedKeywords)
        }
        if let orientation = fields.orientation.value, orientation != photo.orientation {
            report.note(Phrase.orientation)
        }
        return decision
    }

    // MARK: Retained bytes

    static func retained(_ file: SidecarFileBytes, report: inout SidecarReadReport) -> RetainedSidecar? {
        guard !file.bytes.isEmpty, let compressed = try? BoundedZlib.deflate(file.bytes) else {
            report.note(Phrase.notRetained)
            return nil
        }
        return RetainedSidecar(compressed: Data(compressed), decodedLength: file.bytes.count, sha256: file.sha256)
    }

    /// A file name (never a path), at most 255 characters.
    static func fileName(_ name: String) -> String {
        String((name as NSString).lastPathComponent.prefix(255))
    }
}
