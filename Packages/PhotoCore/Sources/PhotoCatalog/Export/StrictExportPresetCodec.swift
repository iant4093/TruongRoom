import Foundation
import PhotoContracts
import PhotoDomain
import PhotoParsers

/// The production ``ExportPresetCodec`` (S21d): PhotoParsers' strict `ExportPresetDecoder` and
/// `FilenameTemplateParser` mapped to Domain values. PhotoParsers depends on no project module,
/// so the mapping lives here, as `StrictRecipeCodec`'s does.
///
/// - A newer preset or settings schema, a destination mode or enumeration value this build does
///   not know, or a template version above 2 is `unsupportedOperation` (the file is listed as
///   "couldn't be read: needs a newer TruongRoom" and never rewritten).
/// - Anything malformed is `integrityFailure`.
/// - The settings are kept **exactly** as stored (no normalization); `ExportSettings.validate()`
///   judges them at Queue Export and the encoder's `validate` again before any work, so a crafted
///   file can never reach an encoder with, for example, JPEG XL effort 9 (S21 brief 6.6).
/// - The stored template text must be the canonical text of the template it parses to (no
///   alternate spellings that would hash differently).
public struct StrictExportPresetCodec: ExportPresetCodec {
    public init() {}

    public func decode(_ bytes: Data) throws(PhotoError) -> ExportPreset {
        let parsed: ParsedExportPreset
        do {
            parsed = try ExportPresetDecoder.decode([UInt8](bytes))
        } catch {
            throw Self.map((error as Any) as? ParseFailure, reading: true)
        }
        guard let id = UUID(uuidString: parsed.id) else { throw PhotoError(.integrityFailure, safeDiagnostic: "preset id is not a UUID") }
        let template = try Self.template(parsed.naming.template, reading: true)
        guard template.text == parsed.naming.templateText else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the preset's template is not in canonical form")
        }
        guard let mode = ExportDestinationMode(rawValue: parsed.destination.mode) else {
            throw PhotoError(.unsupportedOperation, safeDiagnostic: "the preset's destination needs a newer build")
        }
        var folder: ExportFolderReference?
        if let bookmark = parsed.destination.folderBookmark, let name = parsed.destination.folderName {
            folder = ExportFolderReference(bookmark: Data(bookmark), displayName: name)
        }
        if let subfolder = parsed.destination.subfolder {
            guard case .success(let valid) = ExportDestinationSpec.validatedSubfolder(subfolder), valid == subfolder else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "the preset's subfolder is not a valid folder name")
            }
        }
        guard case .success(let name) = ExportPreset.validatedName(parsed.name), name == parsed.name else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the preset's name is not in canonical form")
        }
        return ExportPreset(
            id: id, name: parsed.name, group: parsed.group, settings: try Self.settings(parsed.settings),
            destination: ExportDestinationSpec(mode: mode, folder: folder, subfolder: parsed.destination.subfolder),
            naming: ExportNamingSpec(template: template, custom: parsed.naming.custom, start: parsed.naming.start)
        )
    }

    public func encode(_ preset: ExportPreset) throws(PhotoError) -> Data {
        let bytes = try preset.canonicalBytes()
        let decoded: ExportPreset
        do {
            decoded = try decode(bytes)
        } catch {
            let reason = ((error as Any) as? PhotoError)?.safeDiagnostic ?? "rejected"
            throw PhotoError(.invalidInput, safeDiagnostic: "the preset does not survive a strict decode: \(reason)")
        }
        guard decoded == preset else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the preset does not read back as written")
        }
        return bytes
    }

    public func template(_ text: String, version: Int) throws(PhotoError) -> FilenameTemplate {
        let parsed: ParsedFilenameTemplate
        do {
            parsed = try FilenameTemplateParser.parse(text, version: version)
        } catch {
            let failure = (error as Any) as? ParseFailure
            throw PhotoError(failure?.kind == .unsupported ? .unsupportedOperation : .invalidInput,
                             safeDiagnostic: "file name template: " + (failure?.reason ?? "rejected"))
        }
        return try Self.template(parsed, reading: false)
    }

    // MARK: Mapping

    static func template(_ parsed: ParsedFilenameTemplate, reading: Bool) throws(PhotoError) -> FilenameTemplate {
        var segments: [FilenameTemplate.Segment] = []
        for segment in parsed.segments {
            switch segment {
            case .literal(let text):
                segments.append(.literal(text))
            case .token(let name, let arguments):
                guard let token = FilenameTemplate.Token(name: name, arguments: arguments) else {
                    throw PhotoError(reading ? .integrityFailure : .invalidInput, safeDiagnostic: "file name template token is not known")
                }
                segments.append(.token(token))
            }
        }
        do {
            return try FilenameTemplate(version: parsed.version, segments: segments)
        } catch {
            let typed = ((error as Any) as? PhotoError) ?? PhotoError(.invalidInput, safeDiagnostic: "file name template rejected")
            throw PhotoError(reading && typed.code == .invalidInput ? .integrityFailure : typed.code, safeDiagnostic: typed.safeDiagnostic)
        }
    }

    /// The parsed settings as Domain values, unnormalized.
    static func settings(_ parsed: ParsedExportSettings) throws(PhotoError) -> ExportSettings {
        func newer(_ field: String) -> PhotoError {
            PhotoError(.unsupportedOperation, safeDiagnostic: "export settings field \(field) has a value this build does not know")
        }
        guard let format = ExportFormat(rawValue: parsed.format), parsed.format != ExportFormat.legacyTIFF16Name else { throw newer("format") }
        guard let space = ExportColorSpace(rawValue: parsed.colorSpace) else { throw newer("colorSpace") }
        var compression: ExportTIFFCompression?
        if let name = parsed.tiffCompression {
            guard let value = ExportTIFFCompression(rawValue: name) else { throw newer("tiffCompression") }
            compression = value
        }
        guard let mode = ExportResizeMode(rawValue: parsed.resize.mode) else { throw newer("resize.mode") }
        guard let unit = ExportResizeUnit(rawValue: parsed.resize.unit) else { throw newer("resize.unit") }
        func decimal(_ text: String?) throws(PhotoError) -> Decimal? {
            guard let text else { return nil }
            guard let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else {
                throw PhotoError(.integrityFailure, safeDiagnostic: "a resize value is not a decimal")
            }
            return ExportResizeSettings.snapped(value)
        }
        guard let medium = ExportSharpeningMedium(rawValue: parsed.sharpening.medium) else { throw newer("sharpening.medium") }
        guard let amount = ExportSharpeningAmount(rawValue: parsed.sharpening.amount) else { throw newer("sharpening.amount") }
        guard let policy = ExportMetadataPolicy(canonicalName: parsed.metadata.policy) else { throw newer("metadata.policy") }
        guard parsed.ppiFits else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "a settings number is out of range")
        }
        return ExportSettings(
            format: format, bitDepth: Int(parsed.bitDepth), colorSpace: space, qualityPercent: parsed.quality.map { Int($0) },
            lossless: parsed.lossless, effort: parsed.effort.map { Int($0) }, tiffCompression: compression,
            resize: ExportResizeSettings(mode: mode, a: try decimal(parsed.resize.a), b: try decimal(parsed.resize.b), unit: unit,
                                         dontEnlarge: parsed.resize.dontEnlarge, ppi: Int(parsed.resize.ppi)),
            sharpening: ExportSharpeningSettings(medium: medium, amount: amount),
            metadata: ExportMetadataSettings(policy: policy, keywords: parsed.metadata.keywords, ratingLabel: parsed.metadata.ratingLabel,
                                             excludeLocation: parsed.metadata.excludeLocation,
                                             removePersonInfo: parsed.metadata.removePersonInfo),
            watermark: try parsed.watermark.map { (watermark) throws(PhotoError) in
                ExportWatermarkReference(id: watermark.id, specHash: watermark.specHash, spec: try Self.watermarkSpec(watermark.spec),
                                         assetSHA256: watermark.assetSHA256)
            }
        )
    }

    /// The frozen watermark spec of a preset's settings (S21 brief 5.2), mapped as PhotoImaging's
    /// `StrictWatermarkFileCodec.spec` maps a watermark file's (PhotoCatalog cannot import
    /// PhotoImaging). A value this build does not know is a newer build's (`unsupportedOperation`);
    /// the ranges, the text grammar and the asset hash are judged by `ExportSettings.validate()` at
    /// Queue Export, and the spec hash by the coordinator before rendering, as for any settings.
    static func watermarkSpec(_ parsed: ParsedWatermarkSpec) throws(PhotoError) -> WatermarkSpec {
        func newer(_ field: String) -> PhotoError {
            PhotoError(.unsupportedOperation, safeDiagnostic: "the preset's watermark field \(field) needs a newer build")
        }
        guard let kind = WatermarkKind(rawValue: parsed.kind) else { throw newer("kind") }
        guard let weight = WatermarkFontWeight(rawValue: parsed.fontWeight) else { throw newer("fontWeight") }
        guard let color = WatermarkColor(hex: parsed.color) else {
            throw PhotoError(.integrityFailure, safeDiagnostic: "the preset's watermark color is not #RRGGBB")
        }
        guard let anchor = WatermarkAnchor(rawValue: parsed.anchor) else { throw newer("anchor") }
        var image: WatermarkImageReference?
        if let parsedImage = parsed.image {
            guard let format = WatermarkImageReference.Format(rawValue: parsedImage.format) else { throw newer("image.format") }
            image = WatermarkImageReference(sha256: parsedImage.sha256, width: parsedImage.width, height: parsedImage.height, format: format)
        }
        return WatermarkSpec(
            kind: kind, text: parsed.text, fontFamily: parsed.fontFamily, fontWeight: weight, color: color, shadow: parsed.shadow, image: image,
            sizePermille: parsed.sizePermille, opacity: parsed.opacity, anchor: anchor, insetXPermille: parsed.insetXPermille,
            insetYPermille: parsed.insetYPermille, rotation: parsed.rotation
        )
    }

    static func map(_ failure: ParseFailure?, reading: Bool) -> PhotoError {
        let reason = failure?.description ?? "unknown parser failure"
        if failure?.kind == .unsupported {
            return PhotoError(.unsupportedOperation, safeDiagnostic: "needs a newer TruongRoom (\(reason))")
        }
        return PhotoError(reading ? .integrityFailure : .invalidInput, safeDiagnostic: "the preset file is damaged (\(reason))")
    }
}

private extension ParsedExportSettings {
    /// The decoder bounds `ppi` to 1…100,000 and `bitDepth` to 1…64; this restates it for Int.
    var ppiFits: Bool { resize.ppi >= 1 && resize.ppi <= 100_000 && bitDepth >= 1 && bitDepth <= 64 }
}
