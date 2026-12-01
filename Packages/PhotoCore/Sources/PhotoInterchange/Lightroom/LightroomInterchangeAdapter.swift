import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The Lightroom → TruongRoom adapter of the catalog import (S23b; S23 brief sections 3, 8 and
/// 9; S22 brief section 6 "state-document mode"; ADR-049, ADR-054.1, ADR-075 item 6).
///
/// **Develop settings.** A photo's current settings (and each snapshot) go through **the one
/// state-document path** presets and sidecars use (batch B1-I): the Lua table becomes the Camera
/// Raw property set (``LightroomStateDocument``), ``CRSClassifierCore`` types every field by the
/// field table, and ``StateDocumentAdapter/evaluate(_:capabilities:destination:)`` evaluates each
/// field by ``PresetCompatibility``'s per-field rules against this build's capability set and the
/// photo (camera, RAW or rendered file, decoder). So every operator the build renders is applied
/// (INT-3's rows and converters, the lens switch and amounts, crop and Transform), with the same
/// "unverified mapping" flags and the same "default assumed" lines as a sidecar. What a catalog row
/// adds or decides itself:
/// - the document class (no `PresetType`) is not a refusal;
/// - PV2003/PV2010 (before 6.7) make the photo *organization only* (ADR-054.1); other PV2012
///   process versions apply with a warning (ADR-049.1);
/// - an invalid value or a parse failure blocks the photo's edits (its organization still
///   imports);
/// - local corrections are counted per mask kind from the Lua text and listed as pending (radial,
///   linear and brush need Beta 2; AI masks are regenerated in Beta 3); spot removals
///   (`RetouchAreas`) are counted and listed as deferred; none is applied here, all are retained;
/// - **Luminance noise reduction** follows the decoder rule of a manual edit (ADR-060 item 2:
///   decoder 8 only; orchestrator decision 10 of batch B1-H). With the decoder that will render
///   the photo not known, a Luminance value other than the default is **not written**: it is
///   listed as deferred with ``Phrase/luminanceDecoderUnknown``, never left in a recipe that
///   another decoder would refuse to render. The import coordinator then resolves the decoder of
///   an online RAW (as the sidecar step does) and adapts again: applied with decoder 8, and the
///   baseline is pinned to it; with another decoder it is reported with that decoder's reason. An
///   offline original and a virtual copy stay "not known";
/// - **lens corrections**: Lightroom's switch, amounts, Manual values and Remove Chromatic
///   Aberration are applied; its profile is never used (no Adobe profile is read, named in a
///   recipe or written; ADR-031). ``Phrase/lensProfile`` says so when the switch is on; the import
///   coordinator then assigns the photo's own matched profile of ours (orchestrator decision 1).
///
/// Nothing claims that the result looks as it did in Lightroom (structural mapping, ADR-049.5).
public struct LightroomInterchangeAdapter: LightroomInterchangeAdapting {
    /// Field-table rows whose converter exists and whose Lightroom default is documented to equal
    /// our operator's identity default: an absent value needs no "default assumed" line (the one
    /// list of the state-document path).
    static var knownIdentityDefaults: Set<String> { StateDocumentAdapter.knownIdentityDefaults }

    /// Fixed phrases of the per-photo report (no path, no value). Each fits one report entry
    /// (``LightroomPhotoReport/maximumEntryScalars``), so it is never stored cut.
    public enum Phrase {
        public static let luminanceDecoderUnknown =
            "Luminance noise reduction: not applied at import (decoder 8 only; this photo's decoder could not be determined)"
        public static let lensProfile =
            "lens profile corrections were on in Lightroom: the switch and amounts are kept; an Adobe profile is never used or named"
        public static let localAdjustments =
            "local adjustments are kept but not applied yet: radial, linear and brush need Beta 2; AI masks are regenerated in Beta 3"
        public static let spots = "spot removals are kept but not applied yet (heal and clone arrive in Beta 2)"
        /// ADR-130 item 2: a Lightroom Dehaze value applies, named approximate (the state-document evaluation adds it).
        public static let dehaze = DehazeStatus.importedNote

        /// Every phrase above, so a test holds each to one report entry (a new phrase belongs here too).
        static let all = [luminanceDecoderUnknown, lensProfile, localAdjustments, spots, dehaze]
    }

    /// The row and Camera Raw name of Luminance noise reduction (`crs:LuminanceSmoothing`).
    static let luminanceRowID = "FT-135"

    let capabilities: DevelopCapabilitySet

    public init(capabilities: DevelopCapabilitySet = .current) {
        self.capabilities = capabilities
    }

    public var identity: String {
        "crs field table \(CRSFieldTable.version) / \(XMPFieldMap.version) / capabilities \(PresetCompatibility.capabilityHash(capabilities).hex.prefix(12))"
    }

    // MARK: Develop settings

    public func adaptDevelopSettings(_ lua: [UInt8], cameraModel: String?) -> LightroomDevelopAdaptation {
        adaptDevelopSettings(lua, destination: PresetDestination(cameraModel: cameraModel))
    }

    public func adaptDevelopSettings(_ lua: [UInt8], destination: PresetDestination) -> LightroomDevelopAdaptation {
        let document: LuaDocument
        do {
            document = try LuaTableParser.parse(lua, limits: .catalog)
        } catch {
            return blocked("the develop settings could not be read (\(error.kind.rawValue))")
        }
        guard document.name == LightroomDevelopSettings.documentName else {
            return blocked("the develop settings could not be read (malformed)")
        }
        return adapt(document, destination: destination)
    }

    func blocked(_ note: String) -> LightroomDevelopAdaptation {
        LightroomDevelopAdaptation(delta: .empty, report: LightroomPhotoReport(outcome: .editsBlocked, notes: [note]), identity: identity)
    }

    func adapt(_ document: LuaDocument, cameraModel: String?) -> LightroomDevelopAdaptation {
        adapt(document, destination: PresetDestination(cameraModel: cameraModel))
    }

    func adapt(_ document: LuaDocument, destination: PresetDestination) -> LightroomDevelopAdaptation {
        let masks = (try? LightroomDevelopSettings.summarize(document))?.masks ?? []
        let spots = document.table["RetouchAreas"]?.tableValue?.array.count ?? 0
        let classified = CRSClassifierCore.classify(LightroomStateDocument.properties(document.table), context: .sidecar)
        var adaptation = evaluate(classified, masks: masks, spots: spots, destination: destination)
        // ADR-101.6: the lens profile Lightroom names ("Camera Settings" → built-in correction on, unverified).
        if let name = document.table["LensProfileName"]?.stringValue, !name.isEmpty {
            adaptation.lightroomLensProfileName = String(name.prefix(256))
        }
        return adaptation
    }

    /// The state-document evaluation (see the type's documentation): ``StateDocumentAdapter``'s
    /// result in the Lightroom report's vocabulary (S23 brief section 9: unknown fields are listed
    /// with the unsupported ones; masks by kind).
    func evaluate(
        _ document: CRSClassifiedDocument, masks: [LightroomMaskComponent], spots: Int = 0, destination: PresetDestination
    ) -> LightroomDevelopAdaptation {
        var report = LightroomPhotoReport(outcome: .fully)
        report.masksPending = Self.maskCounts(masks)

        if case .legacy = document.processVersion {
            report.outcome = .organizationOnly
            report.note("process version before 2012 (PV2003/PV2010): develop settings are not imported; organization and metadata are")
            return LightroomDevelopAdaptation(delta: .empty, report: report, identity: identity)
        }
        let invalid = document.invalidFields
        if !invalid.isEmpty {
            report.outcome = .editsBlocked
            report.unsupported = LightroomPhotoReport.bounded(invalid.map { "\($0.name): \($0.problem?.reason ?? "invalid")" })
            report.note("an invalid value blocks this photo's develop settings (its organization is imported)")
            return LightroomDevelopAdaptation(delta: .empty, report: report, identity: identity)
        }

        // The one state-document path (ADR-075 item 6): the rules a sidecar's settings go through.
        let evaluation = StateDocumentAdapter.evaluate(document, capabilities: capabilities, destination: destination)
        var delta = evaluation.delta
        var applied = evaluation.applied
        var deferred = evaluation.deferred
        var notes = evaluation.notes.filter { !$0.hasSuffix("local adjustments need Beta 2/3 (kept, not applied)") }

        // Luminance noise reduction and the decoder that will render the photo (see the type's documentation).
        let luminancePath = PresetFieldTable.noisePath(.luminance)
        if destination.isRenderedFile != true, destination.renderingDecoder == nil, let value = delta.settings[luminancePath],
           let field = PresetFieldTable.field(luminancePath), !field.isDefault(value) {
            var settings = delta.settings
            settings[luminancePath] = nil
            delta = PresetRecipeDelta(settings: settings, grainSeed: delta.grainSeed)
            let name = StateDocumentAdapter.fieldName(rowID: Self.luminanceRowID)
            applied.removeAll { $0 == name }
            deferred.append(name)
            notes.append(Phrase.luminanceDecoderUnknown)
        }
        // Lens: the switch is Lightroom's; the profile is never Adobe's.
        if case .integer(1)? = delta.settings[PresetFieldTable.lensEnablePath] { notes.append(Phrase.lensProfile) }
        if spots > 0 {
            deferred.append("RetouchAreas (\(spots) spots, Beta 2)")
            notes.append("\(spots) " + Phrase.spots)
        }

        report.applied = LightroomPhotoReport.bounded(applied)
        report.substituted = LightroomPhotoReport.bounded(evaluation.substituted)
        report.deferred = LightroomPhotoReport.bounded(deferred)
        report.unsupported = LightroomPhotoReport.bounded(evaluation.unsupported + evaluation.unknown)
        report.unverifiedMapping = LightroomPhotoReport.bounded(evaluation.unverifiedMapping)
        report.defaultAssumed = LightroomPhotoReport.bounded(evaluation.defaultAssumed)
        if report.masksPendingTotal > 0 {
            notes.append("\(report.masksPendingTotal) " + Phrase.localAdjustments)
        }
        for note in notes { report.note(note) }
        if !report.deferred.isEmpty || !report.unsupported.isEmpty || report.masksPendingTotal > 0 {
            report.outcome = .partial
        } else {
            report.outcome = report.substituted.isEmpty ? .fully : .fullyWithSubstitutions
        }
        return LightroomDevelopAdaptation(delta: delta, report: report, identity: identity)
    }

    /// Mask components by kind: `radial`, `linear`, `brush`, `range`, `ai.subject`,
    /// `ai.background`, `ai.sky`, `ai.person.<part>`, `ai.other`, `unknown` (document 36
    /// candidate tuples; never a mask's display name).
    static func maskCounts(_ masks: [LightroomMaskComponent]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for mask in masks {
            let kind: String
            switch mask.shape {
            case .radialGradient: kind = "radial"
            case .linearGradient: kind = "linear"
            case .brush: kind = "brush"
            case .range: kind = "range"
            case .unknown: kind = "unknown"
            case .image:
                switch (mask.subType, mask.subCategory) {
                case (1, _): kind = mask.inverted ? "ai.background" : "ai.subject"
                case (2, _): kind = "ai.sky"
                case (3, 2): kind = "ai.person.facialSkin"
                case (3, 3): kind = "ai.person.irisAndPupil"
                case (3, 4): kind = "ai.person.bodySkin"
                case (3, 5): kind = "ai.person.hair"
                case (3, 6): kind = "ai.person.lips"
                case (3, 9): kind = "ai.person.eyebrows"
                case (3, _): kind = "ai.person.other"
                default: kind = "ai.other"
                }
            }
            counts[kind, default: 0] += 1
        }
        return counts
    }

    // MARK: Smart rules

    public func convertSmartRule(_ lua: [UInt8]) -> LightroomSmartRuleAdaptation {
        let nothing = Data(LibraryRuleWriter.encode(LightroomSmartRuleConverter.matchesNothing))
        let conversion: LightroomSmartRuleConversion
        do {
            conversion = try LightroomSmartRuleConverter.convert(lua)
        } catch {
            return LightroomSmartRuleAdaptation(status: .unreadable, ruleBytes: nothing, unsupportedItems: ["unreadable (\(error.kind.rawValue))"])
        }
        guard conversion.outcome == .converted, let rule = conversion.rule else {
            return LightroomSmartRuleAdaptation(status: .unsupported, ruleBytes: nothing, unsupportedItems: conversion.unsupportedItems)
        }
        let bytes = LibraryRuleWriter.encode(rule)
        // The strict decoder must accept the bytes (the catalog checks again before storing).
        guard bytes.count <= LibraryRuleDecoder.maximumByteCount, (try? LibraryRuleDecoder.decode(bytes)) != nil else {
            return LightroomSmartRuleAdaptation(status: .unsupported, ruleBytes: nothing, unsupportedItems: ["tooComplex"])
        }
        return LightroomSmartRuleAdaptation(status: .converted, ruleBytes: Data(bytes), unsupportedItems: [])
    }

    // MARK: Metadata packets

    public func readMetadataPacket(_ xmp: [UInt8]) -> LightroomMetadataPacketFields {
        LightroomMetadataPacket.read(xmp)
    }

    public func frame(_ decoded: [UInt8]) throws -> Data {
        do {
            return Data(try LightroomBlob.deflate(decoded))
        } catch {
            throw PhotoError(.invalidInput, safeDiagnostic: "Lightroom bytes cannot be framed: \(error.kind.rawValue)")
        }
    }
}

extension LightroomInterchangeAdapter: LightroomDevelopClassifying {
    public var classifierIdentity: String { identity }

    /// The preview's per-photo classification from the bounded leaf list S23a carries. Array
    /// fields (curves, local corrections) are not in that list as values, so the preview reports
    /// only what the scalars decide and treats any array field as not applied (conservative; the
    /// import itself evaluates the full settings text).
    public func classify(_ document: LightroomDevelopDocument) -> LightroomDevelopClassification {
        var table: [LuaTable.Field] = []
        var hasArray = false
        for field in document.fields {
            let parts = field.path.split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0] == LightroomDevelopSettings.documentName else { continue }
            let name = parts[1]
            if name.contains("[") || name.contains(".") {
                hasArray = hasArray || name.contains("[")
                continue
            }
            let value: LuaValue
            switch field.value {
            case .bool(let flag): value = .bool(flag)
            case .number(let text): value = .number(LuaNumber(text: text, value: Double(text) ?? 0, isInteger: !text.contains(".") && !text.contains("e")))
            case .string(let text): value = .string(text)
            case .longString, .emptyTable: continue
            }
            table.append(LuaTable.Field(key: .name(name), value: value))
        }
        let adaptation = adapt(LuaDocument(name: LightroomDevelopSettings.documentName, table: LuaTable(fields: table)), cameraModel: nil)
        var outcome: LightroomDevelopOutcome
        switch adaptation.report.outcome {
        case .fully: outcome = .fullySupported
        case .fullyWithSubstitutions: outcome = .fullySupportedWithSubstitutions
        case .partial: outcome = .partial
        case .editsBlocked, .organizationOnly: outcome = .unsupported
        }
        if hasArray, outcome == .fullySupported || outcome == .fullySupportedWithSubstitutions { outcome = .partial }
        return LightroomDevelopClassification(
            outcome: outcome, unverifiedMappings: adaptation.report.unverifiedMapping.count, unknownFields: adaptation.report.unsupported.count
        )
    }
}

/// The descriptive fields of an `Adobe_AdditionalMetadata` XMP packet (S23 brief section 5;
/// C23-10). Title (`dc:title`), creator (`dc:creator`, joined with "; "), sublocation
/// (`Iptc4xmpCore:Location`), city, state and country (`photoshop:`), caption (`dc:description`)
/// and copyright (`dc:rights`). GPS and every other property stay in the retained packet only
/// (descriptive body v2 is a decision left open; see the S23b report).
public enum LightroomMetadataPacket {
    static let photoshop = "http://ns.adobe.com/photoshop/1.0/"
    static let iptcCore = "http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/"
    static let exif = "http://ns.adobe.com/exif/1.0/"

    public static func read(_ bytes: [UInt8]) -> LightroomMetadataPacketFields {
        let properties: XMPPropertySet
        do {
            properties = try autoreleasepool { () throws(ParseFailure) -> XMPPropertySet in
                try RDFPropertyReader.read(try XMPReader.parse(bytes))
            }
        } catch {
            return LightroomMetadataPacketFields(fields: [:], hasGPS: false, otherProperties: 0, unreadable: true)
        }
        var fields: [DescriptiveField: String] = [:]
        var used = 0
        var gps = false
        for property in properties.properties {
            let name = property.name
            var field: DescriptiveField?
            switch (name.namespace, name.local) {
            case (XMPNamespace.dublinCore, "title"): field = .title
            case (XMPNamespace.dublinCore, "description"): field = .caption
            case (XMPNamespace.dublinCore, "rights"): field = .copyright
            case (XMPNamespace.dublinCore, "creator"): field = .creator
            case (iptcCore, "Location"): field = .sublocation
            case (photoshop, "City"): field = .city
            case (photoshop, "State"): field = .state
            case (photoshop, "Country"): field = .country
            case (exif, "GPSLatitude"), (exif, "GPSLongitude"):
                gps = true
                used += 1
                continue
            default:
                continue
            }
            guard let field, fields[field] == nil, let text = text(property.value), !text.isEmpty,
                  let normalized = try? DescriptiveText.normalized(text, for: field), !normalized.isEmpty
            else { continue }
            fields[field] = normalized
            used += 1
        }
        let other = properties.properties.filter { $0.name.namespace != XMPNamespace.cameraRaw }.count - used
        return LightroomMetadataPacketFields(fields: fields, hasGPS: gps, otherProperties: max(0, other), unreadable: false)
    }

    /// A scalar; the `x-default` (else first) item of an `rdf:Alt`; the items of an `rdf:Seq` or
    /// `rdf:Bag` joined with "; ".
    static func text(_ value: XMPValue) -> String? {
        switch value {
        case .scalar(let text):
            return text
        case .array(.alt, let items):
            let chosen = items.first { $0.language == "x-default" } ?? items.first
            if case .scalar(let text)? = chosen?.value { return text }
            return nil
        case .array(_, let items):
            let texts = items.compactMap { item -> String? in
                if case .scalar(let text) = item.value { return text }
                return nil
            }
            return texts.isEmpty ? nil : texts.joined(separator: "; ")
        case .structure:
            return nil
        }
    }
}
