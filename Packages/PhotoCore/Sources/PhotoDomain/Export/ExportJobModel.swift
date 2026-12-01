import Foundation

public enum OutputRootKind: EntityKind { public static let kindName = "output root" }
/// An export destination folder (`output_roots`, migration v6).
public typealias OutputRootID = EntityID<OutputRootKind>

/// Export job states (`jobs.state` for `kind='export'`; S06 brief section 2.4). One export job
/// runs at a time, FIFO by `enqueue_sequence`. Pause is S07's; "waiting for resources" is an
/// item stage, not a job state.
public enum ExportJobState: String, Sendable, Hashable, Codable, CaseIterable {
    case queued
    case running
    /// After a crash or Stop and Quit (ADR-045 item 4): shown with Resume / Discard; nothing
    /// resumes automatically.
    case interrupted
    case cancelled
    case completed
    /// Stopped by a job-level failure (`diskFull`, destination `permissionDenied`, catalog
    /// `databaseFailure`); the remaining items stay `pending` and Retry continues them.
    case failed

    public var isTerminal: Bool { self == .cancelled || self == .completed }
    /// The runner may pick this job (queued) or is running it.
    public var isActive: Bool { self == .queued || self == .running }
}

/// Export item states (`job_items.state`).
public enum ExportItemState: String, Sendable, Hashable, Codable, CaseIterable {
    case pending
    /// The accept point committed: the verified temporary is being renamed to its final name.
    case promoting
    case succeeded
    case failed
    case cancelled
    /// Removed from the draft at preflight (a blocked row the user removed).
    case skipped
}

/// The stage the running item is in (UI only; docs/33 "current stage, not a timer").
public enum ExportStage: String, Sendable, Hashable, Codable {
    case waitingForMemory
    case checkingSource
    case rendering
    case encoding
    case verifying
    case saving

    public var title: String {
        switch self {
        case .waitingForMemory: "Waiting for memory"
        case .checkingSource: "Checking original"
        case .rendering: "Rendering"
        case .encoding: "Encoding"
        case .verifying: "Verifying"
        case .saving: "Saving"
        }
    }
}

/// Item outcome codes beyond the typed error codes: the job-stopping ones (S06 brief 2.4).
public enum ExportStopReason: Sendable, Hashable {
    public static let stoppingCodes: Set<PhotoErrorCode> = [.diskFull, .permissionDenied, .databaseFailure]

    public static func stopsJob(_ code: PhotoErrorCode) -> Bool { stoppingCodes.contains(code) }
}

/// The immutable intent of an export job (`jobs.intent`, sorted-key JSON ≤ 64 KiB). The start
/// command's intent hash covers exactly these bytes.
///
/// **Schema 2** (S21 brief 5.6). S21a wrote exactly one configuration; S21d's fan-out writes one
/// per checked preset (or the panel's settings), each a **frozen copy** of its settings,
/// destination and naming (ADR-052 item 3: a preset changed or deleted later never changes the
/// job). `config_index` of an item is the position in `configs`, and item IDs are
/// `target × configs.count + config` in frozen target order:
///
///     {"configs":[{"destination":{"mode":"specific|sameAsOriginal|chooseLater","name":…|null,"rootID":…|null,
///                                 "subfolder":…|null},"index":0,
///                  "naming":{"custom":…|null,"start":1,"template":"{originalStem}"},"preset":null|{"id":…,"name":…},
///                  "settings":<ExportSettings schema 2>}, …],
///      "jobID":…,"outputCount":n,"recipeChoice":…,"schema":2,"targetCount":n,"targetManifestHash":…}
///
/// A `specific` or `chooseLater` configuration names its folder's `output_roots` row; a
/// `sameAsOriginal` one names none (each item records its own source-folder grant root and
/// relative folder). The naming template is filename template version 2 (S21d), of which
/// S21a's `{originalStem}` is a part.
///
/// **Schema 1** (S06: `{destinationName, destinationRootID, format, jobID, outputCount,
/// recipeChoice, schema, settings, targetCount, targetManifestHash}` with `format` `jpeg` or
/// `tiff16`) is still read, and maps to the same settings a schema 2 job would carry (TIFF16 →
/// `tiff`, 16-bit, uncompressed, sRGB). A decoded schema 1 intent encodes back to its own bytes.
public struct ExportJobIntent: Sendable, Hashable, Codable {
    public static let currentSchema = 2
    public static let specificFolderMode = "specific"

    public let schema: Int
    public let jobID: JobID
    /// The frozen configurations (1…``ExportLimits/maximumConfigsPerJob``).
    public let configs: [ExportJobConfig]
    public let targetCount: Int
    public let outputCount: Int
    /// SHA-256 hex of the canonical `[{recipeHash, variantID}]` list in item order.
    public let targetManifestHash: String
    public let recipeChoice: ExportRecipeChoice

    /// S21a's single-configuration job: a specific folder, `{originalStem}`, no preset.
    public init(
        jobID: JobID, settings: ExportSettings, destinationRootID: OutputRootID, destinationName: String, targetCount: Int,
        outputCount: Int, targetManifestHash: SHA256Digest, recipeChoice: ExportRecipeChoice, schema: Int = ExportJobIntent.currentSchema
    ) {
        self.schema = schema
        self.jobID = jobID
        configs = [ExportJobConfig(
            index: 0, preset: nil, settings: settings,
            destination: ExportJobDestination(mode: .specific, rootID: destinationRootID, name: destinationName, subfolder: nil),
            naming: ExportJobNaming(template: ExportSettings.stemTemplate, custom: nil, start: 1)
        )]
        self.targetCount = targetCount
        self.outputCount = outputCount
        self.targetManifestHash = targetManifestHash.hex
        self.recipeChoice = recipeChoice
    }

    /// S21d: a fan-out job with one or more frozen configurations (schema 2).
    public init(
        jobID: JobID, configs: [ExportJobConfig], targetCount: Int, outputCount: Int, targetManifestHash: SHA256Digest,
        recipeChoice: ExportRecipeChoice
    ) {
        schema = Self.currentSchema
        self.jobID = jobID
        self.configs = configs
        self.targetCount = targetCount
        self.outputCount = outputCount
        self.targetManifestHash = targetManifestHash.hex
        self.recipeChoice = recipeChoice
    }

    /// The first configuration's settings (S06/S21a callers; a fan-out job has one per config).
    public var settings: ExportSettings { configs[0].settings }
    public var format: ExportFormat { settings.format }
    public var exportSettings: ExportSettings { settings }
    /// The first configuration's folder root (nil for "same folder as original").
    public var destinationRootID: OutputRootID? { configs[0].destination.rootID }
    /// The folder's name only (display; docs/30: never a path): one configuration's folder,
    /// "Same folder as original", or "N presets".
    public var destinationName: String {
        if configs.count > 1 { return "\(configs.count) presets" }
        return configs[0].destination.name ?? configs[0].destination.mode.title
    }

    /// The configuration of an item.
    public func config(at index: Int) -> ExportJobConfig? {
        configs.indices.contains(index) ? configs[index] : nil
    }

    enum CodingKeys: String, CodingKey {
        case configs, jobID, outputCount, recipeChoice, schema, targetCount, targetManifestHash
        // Schema 1.
        case destinationName, destinationRootID, format, settings
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(Int.self, forKey: .schema)
        jobID = try container.decode(JobID.self, forKey: .jobID)
        targetCount = try container.decode(Int.self, forKey: .targetCount)
        outputCount = try container.decode(Int.self, forKey: .outputCount)
        targetManifestHash = try container.decode(String.self, forKey: .targetManifestHash)
        recipeChoice = try container.decode(ExportRecipeChoice.self, forKey: .recipeChoice)
        switch schema {
        case 1:
            let format = try container.decode(ExportFormat.self, forKey: .format)
            let settings = try container.decode(ExportSettingsIntent.self, forKey: .settings).exportSettings(format: format)
            let root = try container.decode(OutputRootID.self, forKey: .destinationRootID)
            let name = try container.decode(String.self, forKey: .destinationName)
            configs = [ExportJobConfig(
                index: 0, preset: nil, settings: settings,
                destination: ExportJobDestination(mode: .specific, rootID: root, name: name, subfolder: nil),
                naming: ExportJobNaming(template: ExportSettings.stemTemplate, custom: nil, start: 1)
            )]
        case 2:
            let decoded = try container.decode([ExportJobConfig].self, forKey: .configs)
            guard (1...ExportLimits.maximumConfigsPerJob).contains(decoded.count) else {
                throw DecodingError.dataCorruptedError(forKey: .configs, in: container,
                                                       debugDescription: "an export job has 1...\(ExportLimits.maximumConfigsPerJob) configurations")
            }
            // `index` is the position (config_index of the items); anything else is not ours.
            for (position, config) in decoded.enumerated() where config.index != position {
                throw DecodingError.dataCorruptedError(forKey: .configs, in: container,
                                                       debugDescription: "export configuration indexes are not their positions")
            }
            configs = decoded
        default:
            throw DecodingError.dataCorruptedError(forKey: .schema, in: container, debugDescription: "unsupported export intent schema")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(jobID, forKey: .jobID)
        try container.encode(targetCount, forKey: .targetCount)
        try container.encode(outputCount, forKey: .outputCount)
        try container.encode(targetManifestHash, forKey: .targetManifestHash)
        try container.encode(recipeChoice, forKey: .recipeChoice)
        if schema == 1 {
            // S06's shape, byte for byte (its TIFF was named "tiff16").
            guard let root = destinationRootID else {
                throw EncodingError.invalidValue(schema, EncodingError.Context(codingPath: [], debugDescription: "schema 1 needs a folder"))
            }
            try container.encode(settings.format == .tiff ? ExportFormat.legacyTIFF16Name : settings.format.rawValue, forKey: .format)
            try container.encode(ExportSettingsIntent(settings), forKey: .settings)
            try container.encode(root, forKey: .destinationRootID)
            try container.encode(destinationName, forKey: .destinationName)
            return
        }
        try container.encode(configs, forKey: .configs)
    }
}

/// The destination part of a frozen configuration (intent schema 2).
public struct ExportJobDestination: Sendable, Hashable, Codable {
    public let mode: ExportDestinationMode
    /// The folder's `output_roots` row (`specific`, `chooseLater`); nil for `sameAsOriginal`.
    public let rootID: OutputRootID?
    /// The folder's name only; nil for `sameAsOriginal`.
    public let name: String?
    public let subfolder: String?

    public init(mode: ExportDestinationMode, rootID: OutputRootID?, name: String?, subfolder: String?) {
        self.mode = mode
        self.rootID = rootID
        self.name = name
        self.subfolder = subfolder
    }

    enum CodingKeys: String, CodingKey { case mode, name, rootID, subfolder }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decode(ExportDestinationMode.self, forKey: .mode)
        rootID = try container.decodeIfPresent(OutputRootID.self, forKey: .rootID)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        subfolder = try container.decodeIfPresent(String.self, forKey: .subfolder)
        // A folder mode names its root; "same folder as original" never does.
        guard (mode == .sameAsOriginal) == (rootID == nil), (rootID == nil) == (name == nil) else {
            throw DecodingError.dataCorruptedError(forKey: .rootID, in: container, debugDescription: "destination root does not match its mode")
        }
        if let subfolder, case .failure = ExportDestinationSpec.validatedSubfolder(subfolder) {
            throw DecodingError.dataCorruptedError(forKey: .subfolder, in: container, debugDescription: "invalid subfolder")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        if let name { try container.encode(name, forKey: .name) } else { try container.encodeNil(forKey: .name) }
        if let rootID { try container.encode(rootID, forKey: .rootID) } else { try container.encodeNil(forKey: .rootID) }
        if let subfolder { try container.encode(subfolder, forKey: .subfolder) } else { try container.encodeNil(forKey: .subfolder) }
    }
}

/// The naming part of a frozen configuration: filename template version 2 text, Custom Text and
/// the start number.
public struct ExportJobNaming: Sendable, Hashable, Codable {
    public let template: String
    public let custom: String?
    public let start: Int

    public init(template: String, custom: String?, start: Int) {
        self.template = template
        self.custom = custom
        self.start = start
    }

    enum CodingKeys: String, CodingKey { case custom, start, template }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        custom = try container.decodeIfPresent(String.self, forKey: .custom)
        start = try container.decode(Int.self, forKey: .start)
        template = try container.decode(String.self, forKey: .template)
        guard (0...ExportNamingSpec.maximumStart).contains(start), !template.isEmpty, template.utf8.count <= FilenameTemplate.maximumBytes else {
            throw DecodingError.dataCorruptedError(forKey: .template, in: container, debugDescription: "invalid naming")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let custom { try container.encode(custom, forKey: .custom) } else { try container.encodeNil(forKey: .custom) }
        try container.encode(start, forKey: .start)
        try container.encode(template, forKey: .template)
    }
}

/// One frozen configuration of a job (intent schema 2).
public struct ExportJobConfig: Sendable, Hashable, Codable {
    public let index: Int
    public let preset: ExportJobPresetReference?
    public let settings: ExportSettings
    public let destination: ExportJobDestination
    public let naming: ExportJobNaming

    public init(index: Int, preset: ExportJobPresetReference?, settings: ExportSettings, destination: ExportJobDestination,
                naming: ExportJobNaming) {
        self.index = index
        self.preset = preset
        self.settings = settings
        self.destination = destination
        self.naming = naming
    }

    enum CodingKeys: String, CodingKey { case destination, index, naming, preset, settings }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = try container.decode(Int.self, forKey: .index)
        preset = try container.decodeIfPresent(ExportJobPresetReference.self, forKey: .preset)
        settings = try container.decode(ExportSettings.self, forKey: .settings)
        destination = try container.decode(ExportJobDestination.self, forKey: .destination)
        naming = try container.decode(ExportJobNaming.self, forKey: .naming)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(destination, forKey: .destination)
        try container.encode(index, forKey: .index)
        try container.encode(naming, forKey: .naming)
        if let preset { try container.encode(preset, forKey: .preset) } else { try container.encodeNil(forKey: .preset) }
        try container.encode(settings, forKey: .settings)
    }
}

/// The `settings` object inside a **schema 1** job intent (S06 values only; read, and written
/// only when a decoded schema 1 intent is encoded again).
public struct ExportSettingsIntent: Sendable, Hashable, Codable {
    public let bitDepth: Int
    public let colorProfile: String
    public let compression: String
    /// Percent (0…100) for JPEG; nil for TIFF.
    public let quality: Int?
    public let metadataPolicy: ExportMetadataPolicy
    public let resize: String
    public let sharpening: String
    public let naming: String
    public let collision: String

    public init(_ settings: ExportSettings) {
        bitDepth = settings.bitDepth
        colorProfile = settings.colorProfile
        compression = settings.compression
        quality = settings.qualityPercent
        metadataPolicy = settings.metadataPolicy
        resize = ExportSettings.originalSize
        sharpening = ExportSettings.noSharpening
        naming = ExportSettings.stemTemplate
        collision = ExportSettings.createUnique
    }

    /// The schema 2 settings a schema 1 job ran with (S06: sRGB, JPEG 8-bit or TIFF 16-bit uncompressed).
    public func exportSettings(format: ExportFormat) -> ExportSettings {
        ExportSettings(format: format, qualityPercent: quality, metadataPolicy: metadataPolicy)
    }

    enum CodingKeys: String, CodingKey {
        case bitDepth, colorProfile, compression, quality, metadataPolicy, resize, sharpening, naming, collision
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bitDepth, forKey: .bitDepth)
        try container.encode(colorProfile, forKey: .colorProfile)
        try container.encode(compression, forKey: .compression)
        if let quality { try container.encode(quality, forKey: .quality) } else { try container.encodeNil(forKey: .quality) }
        try container.encode(metadataPolicy, forKey: .metadataPolicy)
        try container.encode(resize, forKey: .resize)
        try container.encode(sharpening, forKey: .sharpening)
        try container.encode(naming, forKey: .naming)
        try container.encode(collision, forKey: .collision)
    }
}

/// The inputs of an item's `dependency_hash` (the job fingerprint, S06 brief 2.2): accepted
/// artifact hashes, graph version, provider, recipe and source hashes. It never contains a
/// revision ID (docs/17:54), so a rating-only revision leaves it unchanged.
public struct ExportDependencyInput: Sendable, Hashable, Encodable {
    public let artifactHashes: [String]
    public let graphVersion: UInt32
    public let providerID: String
    public let recipeHash: String
    public let sourceHash: String

    public init(artifactHashes: [SHA256Digest], graphVersion: UInt32, providerID: String, recipeHash: SHA256Digest, sourceHash: SHA256Digest) {
        self.artifactHashes = artifactHashes.map(\.hex).sorted()
        self.graphVersion = graphVersion
        self.providerID = providerID
        self.recipeHash = recipeHash.hex
        self.sourceHash = sourceHash.hex
    }

    public func canonicalBytes() throws(PhotoError) -> Data { try CanonicalJSON.encode(self) }
}

/// One `{recipeHash, variantID}` entry of the target manifest.
public struct ExportManifestEntry: Sendable, Hashable, Encodable {
    public let recipeHash: String
    public let variantID: String

    public init(variantID: VariantID, recipeHash: SHA256Digest) {
        self.variantID = variantID.description
        self.recipeHash = recipeHash.hex
    }
}

/// Outcome counts of one job. The identity of document 17 holds:
/// `total = pending + promoting + succeeded + failed + cancelled + skipped`.
public struct ExportItemCounts: Sendable, Hashable {
    public var pending = 0
    public var promoting = 0
    public var succeeded = 0
    public var failed = 0
    public var cancelled = 0
    public var skipped = 0
    public var total = 0

    public init() {}

    public init(byState counts: [ExportItemState: Int]) {
        pending = counts[.pending] ?? 0
        promoting = counts[.promoting] ?? 0
        succeeded = counts[.succeeded] ?? 0
        failed = counts[.failed] ?? 0
        cancelled = counts[.cancelled] ?? 0
        skipped = counts[.skipped] ?? 0
        total = pending + promoting + succeeded + failed + cancelled + skipped
    }

    public var identityHolds: Bool { total == pending + promoting + succeeded + failed + cancelled + skipped }
    /// Outputs the user asked for (skipped rows excluded).
    public var outputs: Int { total - skipped }
}

/// A job as the queue shows it.
public struct ExportJobSummary: Sendable, Hashable, Identifiable {
    public let jobID: JobID
    public let state: ExportJobState
    public let generation: Int64
    public let enqueueSequence: Int64
    public let format: ExportFormat
    /// The first configuration's folder root (nil for "same folder as original").
    public let destinationRootID: OutputRootID?
    public let destinationName: String
    public let targetCount: Int
    public let counts: ExportItemCounts
    public let errorCode: PhotoErrorCode?
    public let retryCount: Int
    /// S21d: how many frozen configurations (presets) the job has.
    public let configCount: Int

    public var id: JobID { jobID }

    public init(
        jobID: JobID, state: ExportJobState, generation: Int64, enqueueSequence: Int64, format: ExportFormat,
        destinationRootID: OutputRootID?, destinationName: String, targetCount: Int, counts: ExportItemCounts,
        errorCode: PhotoErrorCode?, retryCount: Int, configCount: Int = 1
    ) {
        self.configCount = configCount
        self.jobID = jobID
        self.state = state
        self.generation = generation
        self.enqueueSequence = enqueueSequence
        self.format = format
        self.destinationRootID = destinationRootID
        self.destinationName = destinationName
        self.targetCount = targetCount
        self.counts = counts
        self.errorCode = errorCode
        self.retryCount = retryCount
    }
}

/// The facts recorded on a `succeeded` item (S06 brief 2.4 step 4).
public struct ExportOutputFacts: Sendable, Hashable {
    public let outputHash: SHA256Digest
    public let byteCount: Int64
    public let width: Int
    public let height: Int
    public let bitDepth: Int
    /// Sorted-key JSON (S06 brief 2.2): decoder actually resolved, OS build, graph version,
    /// encoder identity, ICC hash, chroma subsampling, stage timings.
    public let provenance: Data

    public init(outputHash: SHA256Digest, byteCount: Int64, width: Int, height: Int, bitDepth: Int, provenance: Data) {
        self.outputHash = outputHash
        self.byteCount = byteCount
        self.width = width
        self.height = height
        self.bitDepth = bitDepth
        self.provenance = provenance
    }
}

/// Per-item provenance (sorted-key JSON; never a path or a revision ID as a key). S21a adds what
/// the format, depth and color choice actually produced: the raster's color encoding and its
/// transfer curve (C21-12: "Rec. 2020" has two), how the file is tagged, the stream depth read
/// back from the container, and the JPEG XL effort and worker threads (V166).
public struct ExportProvenance: Sendable, Hashable, Encodable {
    public let providerID: String
    public let decoderVersion: String
    public let decoderSelection: String
    public let osBuild: String
    public let graphVersion: UInt32
    public let encoder: String
    public let iccSHA256: String?
    public let chromaSubsampling: String?
    public let renderPath: String
    public let stageMilliseconds: [String: Int]
    public let format: String?
    public let colorEncoding: String?
    public let transferCurve: String?
    /// What the encoder was asked to write: "icc", "nclx 2/2/6 (unspecified = sRGB), no ICC", "jxl-enum p3/srgb", …
    public let colorTag: String?
    /// What the reopened container declares (HEIC, AVIF, JPEG XL): "icc", "nclx 2/2/6", "jxl-enum p3/srgb", "jxl-icc".
    public let containerColor: String?
    /// SHA-256 of the ICC profile the encoder embedded (nil when the tag is not an ICC profile).
    public let embeddedICCSHA256: String?
    /// Bits per sample of the coded stream (av1C / hvcC / JPEG XL header / TIFF / PNG / JPEG).
    public let streamBitDepth: Int?
    public let lossless: Bool?
    public let effort: Int?
    public let workerThreads: Int?
    public let metadataPolicy: String?
    /// S21b: the output-stage operators applied, in order (["OP-RESIZE-1/V1", "OP-OUTPUT-SHARPEN-1"]);
    /// nil when the photo kept its size and nothing was sharpened.
    public let outputOperators: [String]?
    /// S21b: the rendered size before the output stage, [width, height] (nil on the S06 path).
    public let sourceSize: [Int]?
    /// S21b: the resolution written into the file, in pixels per inch.
    public let ppi: Int?
    /// S21c: the mark drawn (OP-WATERMARK-1), nil without a watermark. Omitted from the JSON when nil,
    /// so outputs without a watermark keep S21b's provenance bytes.
    public let watermark: WatermarkProvenance?
    /// S21e: what the output took from the catalog's descriptive metadata; nil (and omitted from the
    /// JSON) when the catalog contributed nothing, so such outputs keep their provenance bytes.
    public let catalogMetadata: ExportCatalogMetadataProvenance?
    /// Batch B1-J (ADR-096 item 3): what a JPEG's or TIFF's IPTC-IIM left out ("IPTC keywords limited
    /// to 75; full list in XMP"); nil (and omitted from the JSON) when nothing was left out.
    public let iptcNote: String?
    /// ADR-140 (plan §5.5): `sceneTap/1` when the recipe's scene stage rendered with the scene tap, `sceneStage/oracle` when
    /// it rendered its labelled oracle form (no scene data); nil (and omitted from the JSON) without a scene-stage node, so
    /// every version-1 output keeps its provenance bytes.
    public let sceneStage: String?

    public init(
        providerID: String, decoderVersion: String, decoderSelection: String, osBuild: String, graphVersion: UInt32, encoder: String,
        iccSHA256: String?, chromaSubsampling: String?, renderPath: String, stageMilliseconds: [String: Int], format: String? = nil,
        colorEncoding: String? = nil, transferCurve: String? = nil, colorTag: String? = nil, containerColor: String? = nil,
        embeddedICCSHA256: String? = nil, streamBitDepth: Int? = nil, lossless: Bool? = nil, effort: Int? = nil, workerThreads: Int? = nil,
        metadataPolicy: String? = nil, outputOperators: [String]? = nil, sourceSize: [Int]? = nil, ppi: Int? = nil,
        watermark: WatermarkProvenance? = nil, catalogMetadata: ExportCatalogMetadataProvenance? = nil, iptcNote: String? = nil,
        sceneStage: String? = nil
    ) {
        self.sceneStage = sceneStage
        self.iptcNote = iptcNote
        self.catalogMetadata = catalogMetadata
        self.watermark = watermark
        self.outputOperators = outputOperators
        self.sourceSize = sourceSize
        self.ppi = ppi
        self.containerColor = containerColor
        self.providerID = providerID
        self.decoderVersion = decoderVersion
        self.decoderSelection = decoderSelection
        self.osBuild = osBuild
        self.graphVersion = graphVersion
        self.encoder = encoder
        self.iccSHA256 = iccSHA256
        self.chromaSubsampling = chromaSubsampling
        self.renderPath = renderPath
        self.stageMilliseconds = stageMilliseconds
        self.format = format
        self.colorEncoding = colorEncoding
        self.transferCurve = transferCurve
        self.colorTag = colorTag
        self.embeddedICCSHA256 = embeddedICCSHA256
        self.streamBitDepth = streamBitDepth
        self.lossless = lossless
        self.effort = effort
        self.workerThreads = workerThreads
        self.metadataPolicy = metadataPolicy
    }
}

/// S21e: the catalog's part in one output's metadata (job item provenance).
public struct ExportCatalogMetadataProvenance: Sendable, Hashable, Codable {
    /// SHA-256 (hex) of the descriptive set the output used: the set of the item's frozen revision
    /// (`revisions.descriptive_hash`); nil for the empty set.
    public let descriptiveHash: String?
    /// The fields taken from the catalog, by name, in panel order; "Keywords" last.
    public let fields: [String]
    /// Catalog values the policy admits that were not written, with the reason.
    public let notWritten: [String]
    public let flatKeywords: Int
    public let hierarchicalKeywords: Int
    /// The keyword text actually written (`dc:subject`), so the file is described by its own record:
    /// keyword definitions are read when the item renders, not when it is queued. Nil when no
    /// keyword was written, or when the two lists together exceed
    /// ``ExportDescriptiveLimits/maximumProvenanceKeywordBytes`` (then the counts and the hash describe them).
    public let keywordList: [String]?
    /// The hierarchy paths actually written (`lr:hierarchicalSubject`); nil as `keywordList`.
    public let hierarchyList: [String]?
    /// SHA-256 (hex) of ``ExportCatalogMetadataProvenance/keywordListBytes(flat:hierarchy:)``; nil when no keyword was written.
    public let keywordListSHA256: String?
    /// What was written in an unusual way ("caption: XMP only, too long for IIM"); omitted when empty.
    public let notes: [String]?
    /// "Remove person info" as the item applied it; present exactly when the settings write
    /// keywords for this photo ("Keywords" is in `fields`). The counts, lists and hash above then
    /// describe the keywords without the people.
    public let personInfoRemoved: Bool?
    /// How many person keywords were left out (their names are never recorded); present with
    /// `personInfoRemoved: true`.
    public let personKeywordsLeftOut: Int?

    public init(descriptiveHash: String?, fields: [String], notWritten: [String], flatKeywords: Int, hierarchicalKeywords: Int,
                keywordList: [String]? = nil, hierarchyList: [String]? = nil, keywordListSHA256: String? = nil, notes: [String]? = nil,
                personInfoRemoved: Bool? = nil, personKeywordsLeftOut: Int? = nil) {
        self.personInfoRemoved = personInfoRemoved
        self.personKeywordsLeftOut = personInfoRemoved == true ? (personKeywordsLeftOut ?? 0) : nil
        self.descriptiveHash = descriptiveHash
        self.fields = fields
        self.notWritten = notWritten
        self.flatKeywords = flatKeywords
        self.hierarchicalKeywords = hierarchicalKeywords
        self.keywordList = keywordList
        self.hierarchyList = hierarchyList
        self.keywordListSHA256 = keywordListSHA256
        self.notes = (notes?.isEmpty ?? true) ? nil : notes
    }

    /// The bytes the keyword hash covers: the flat names, one per line, an empty line, the paths, one
    /// per line (UTF-8, LF; a keyword name holds no control character).
    public static func keywordListBytes(flat: [String], hierarchy: [String]) -> Data {
        Data((flat.joined(separator: "\n") + "\n\n" + hierarchy.joined(separator: "\n")).utf8)
    }

    /// The lists fit an item's provenance record in full.
    public static func listsFit(flat: [String], hierarchy: [String]) -> Bool {
        keywordListBytes(flat: flat, hierarchy: hierarchy).count <= ExportDescriptiveLimits.maximumProvenanceKeywordBytes
    }
}

/// One persisted output item (`job_items`), as the runner and the queue read it.
public struct ExportItemRecord: Sendable, Hashable, Identifiable {
    public let jobID: JobID
    public let itemID: Int64
    public let itemToken: UUID
    public let variantID: VariantID
    public let revisionID: RevisionID
    public let recipeHash: SHA256Digest
    public let sourceHash: SHA256Digest
    public let dependencyHash: SHA256Digest
    public let configIndex: Int
    public let settingsHash: SHA256Digest
    public let outputRootID: OutputRootID
    /// S21d: the relative folder below the root (subfolder, or the original's folder for "same
    /// folder as original"); nil for the root itself.
    public let outputSubpath: String?
    public let outputName: String
    public let nameSuffix: Int?
    public let state: ExportItemState
    public let attempt: Int
    public let outputHash: SHA256Digest?
    public let outputBytes: Int64?
    public let outputWidth: Int?
    public let outputHeight: Int?
    public let outcomeCode: String?
    public let outcomeDetail: String?

    public var id: Int64 { itemID }

    public init(
        jobID: JobID, itemID: Int64, itemToken: UUID, variantID: VariantID, revisionID: RevisionID, recipeHash: SHA256Digest,
        sourceHash: SHA256Digest, dependencyHash: SHA256Digest, configIndex: Int, settingsHash: SHA256Digest, outputRootID: OutputRootID,
        outputName: String, nameSuffix: Int?, state: ExportItemState, attempt: Int, outputHash: SHA256Digest?, outputBytes: Int64?,
        outputWidth: Int?, outputHeight: Int?, outcomeCode: String?, outcomeDetail: String?, outputSubpath: String? = nil
    ) {
        self.outputSubpath = outputSubpath
        self.jobID = jobID
        self.itemID = itemID
        self.itemToken = itemToken
        self.variantID = variantID
        self.revisionID = revisionID
        self.recipeHash = recipeHash
        self.sourceHash = sourceHash
        self.dependencyHash = dependencyHash
        self.configIndex = configIndex
        self.settingsHash = settingsHash
        self.outputRootID = outputRootID
        self.outputName = outputName
        self.nameSuffix = nameSuffix
        self.state = state
        self.attempt = attempt
        self.outputHash = outputHash
        self.outputBytes = outputBytes
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.outcomeCode = outcomeCode
        self.outcomeDetail = outcomeDetail
    }

    /// The temporary name of this attempt.
    public var partialName: String { OutputNaming.partialName(itemToken: itemToken, attempt: attempt) }

    /// S21d: the folder this item is written to.
    public var location: ExportOutputLocation { ExportOutputLocation(rootID: outputRootID, subpath: outputSubpath) }
}

/// An export destination as the catalog records it.
public struct OutputRootRecord: Sendable, Hashable {
    /// S21d: the bookmark of a revoked "same folder as original" grant (one zero byte; the row
    /// stays because items reference it, and a new grant replaces the bookmark in place).
    public static let revokedBookmark = Data([0])

    public let rootID: OutputRootID
    public let bookmark: Data
    public let volumeUUID: String?
    /// The folder's name only (docs/30:165).
    public let displayName: String
    /// S21d: a chosen folder, or a write grant into a source root.
    public let kind: OutputRootKindValue
    /// S21d: the source root a `sourceFolder` grant belongs to.
    public let sourceRootID: SourceRootID?

    public var isRevoked: Bool { bookmark == Self.revokedBookmark }

    public init(rootID: OutputRootID, bookmark: Data, volumeUUID: String?, displayName: String, kind: OutputRootKindValue = .chosenFolder,
                sourceRootID: SourceRootID? = nil) {
        self.kind = kind
        self.sourceRootID = sourceRootID
        self.rootID = rootID
        self.bookmark = bookmark
        self.volumeUUID = volumeUUID
        self.displayName = displayName
    }
}

/// The working precision of an export's provider render. ADR-111 (supersedes ADR-079 item 1):
/// **every export renders at float32**, whatever its bits per sample. Half float measured up to
/// 549–4,892 levels off on 16-bit TIFFs (ADR-079, V66 limit 64) and, for 8-bit outputs, small
/// smooth blobs 3–55 codes off on 0.002–6 % of samples (S21a V162 lossless-8: maxAbs ≤ 1; R7
/// ISO 100–6400, ADR111FullFloatExportTests); float32 meets both.
public enum ExportRenderPrecision: String, Sendable, Hashable, Codable {
    /// Core Image half-float working format (`RGBAh`). No export uses it since ADR-111; kept so
    /// recorded provenance and need-book keys of earlier runs still decode.
    case halfFloat
    /// Core Image float32 working format (`RGBAf`): every export (ADR-111).
    case fullFloat

    public init(outputBitDepth: Int) {
        self = .fullFloat
    }
}

/// Hard limits of the S06 export path.
public enum ExportLimits {
    /// Outputs per job (one enqueue transaction; the bound is measured in phase 2).
    public static let maximumOutputsPerJob = 10_000
    /// S21d: checked presets (configurations) per job; keeps the intent far below 64 KiB.
    public static let maximumConfigsPerJob = 16
    /// S21d: distinct destination folders listed at preflight and enqueue (one bounded listing each).
    public static let maximumDestinationFolders = 512
    /// Item descriptors read into memory at once (docs/26:66).
    public static let windowSize = 32
    // ADR-102 (user, 2026-10-24): there is **no megapixel ceiling** any more. The S06 limit (36 MP,
    // `maximumPixels`) is gone: a source whose whole-frame render does not fit the item budget (ADR-106: 12 GiB)
    // item budget, or that is wider or taller than a Metal surface, renders through the tiled path
    // (`ExportRenderPath.tiled`, ``ExportRenderPlanner``); only a source for which no tiling fits is
    // refused, with that reason.
    /// The largest dimension a Metal surface may have on this hardware: the whole-frame path needs
    /// both sides of the source within it (one float surface); larger sources tile (ADR-102.1).
    public static let maximumDimension = 16_384
    /// ADR-102: the largest side of any export output. JPEG cannot store more than 65,535 rows or
    /// columns (the strictest format of this build); the provider's own limit is 131,072.
    public static let maximumOutputSide = 65_535
    /// ADR-079 item 2: the physical-footprint budget of **one export item** while no other heavy
    /// work runs (exports hold the one heavy lane, one item at a time; admission enforces it with
    /// the item's estimate). ADR-106 (user, 2026-10-30; Lightroom accuracy first, performance
    /// later): raised from 5 GiB to **12 GiB**, the hard ceiling that protects the 36 GB reference
    /// Mac; the 5 GiB figure stays recorded as the performance-phase target
    /// (``performancePhaseExportBudgetBytes``). ADR-102: whole-frame where an item fits it, tiled
    /// otherwise, refused only when nothing fits.
    public static let exportMemoryBudgetBytes = 12 << 30
    /// ADR-106: the editing (and every other non-export) budget, raised from 3 GiB to **8 GiB**
    /// (docs/26:68's 3 GiB stays the performance-phase target, ``performancePhaseEditingBudgetBytes``).
    public static let editingMemoryBudgetBytes = 8 << 30
    /// ADR-079/088 budgets kept as the performance phase's targets (ADR-106.3); nothing enforces them now.
    public static let performancePhaseExportBudgetBytes = 5 << 30
    public static let performancePhaseEditingBudgetBytes = 3 << 30
    /// ADR-115 area review D-2 (2026-11-02): what the **planner** sets aside beside an item's own
    /// need, so that a path it plans can actually be admitted. Admission is `footprint + need ≤
    /// budget` (engine), and the heavy lane adds ``exportInteractiveReserveBytes`` (`AdmissionBudget
    /// .nonInteractiveFit`), where `footprint` is the **whole app's** footprint at the item
    /// boundary after eviction (catalog, leased Develop fit surfaces, thumbnails, Core Image caches).
    /// A whole-frame plan whose need is within a few hundred MiB of the budget therefore waited in
    /// "Waiting for memory" until cancelled, although its tiled need fitted easily.
    ///
    /// This is a **declared allowance, not a measurement**: 2 GiB covers the reviewer's estimate of
    /// the app at an item boundary after eviction (about 1–1.5 GiB) and the median item-start
    /// footprint of the S06/S07 export test processes (1.1 GiB; their 95th percentile 1.6 GiB). An
    /// app footprint above it can still make an item wait (the run-time rule is unchanged: wait,
    /// never fail on time; ADR-102 note 6: never switch path at run time). The real-use row that
    /// records the app's item-boundary footprint replaces it with a measured figure.
    public static let exportPlanningAppAllowanceBytes = 2 << 30
    /// The heavy lane's interactive reserve on a non-interactive admission (`AdmissionBudget`'s
    /// default `reserveInteractiveBytes`, two presentation frames of a large canvas).
    public static let exportInteractiveReserveBytes = 64 << 20
    /// Review F1: after its first item, a job's items must each start within this band of
    /// footprint (nothing accumulates from item to item).
    public static let flatBaselineBandBytes = 256 << 20
    /// Graph band height (512 rows, docs/20).
    public static let bandRows = 512
    /// How long Queue Export waits for pending saves (U6-4, ADR-045 item 5).
    public static let saveDrainSeconds = 10
    /// The interim admission re-checks memory this often while an item waits (S06 brief 3.3).
    public static let admissionRetrySeconds = 2.0
    /// How often an item that waits in the heavy lane checks whether the lane declines it for memory
    /// ("Waiting for memory" on its row; B1-A lease 10).
    public static let laneWaitPollMilliseconds = 500
    /// JPEG size estimate: 1.3 × the measured R7 q0.90 maximum of 17 MB for 32.3 MP (Q17),
    /// per pixel.
    public static let jpegEstimateBytesPerPixel = 1.3 * 17_000_000 / 32_294_400
    /// S21 brief 5.6: the largest Q17 size ratio to JPEG q0.90 (the 1.3 margin is already in the
    /// JPEG figure). 10-bit AVIF measured 1.22–1.31 × its 8-bit size (Q17 sweep); 10-bit HEIC is a
    /// seed from the same factor until M21-1 measures it.
    public static let avifToJPEGRatio = (eightBit: 0.84, tenBit: 0.84 * 1.31)
    public static let heicToJPEGRatio = (eightBit: 0.95, tenBit: 0.95 * 1.31)
    public static let jxlLossyToJPEGRatio = 0.60
    /// JPEG XL lossless, bytes per pixel: 16-bit measured 116.9 MB for 32.3 MP (Q17) × 1.3; 8-bit is
    /// a seed from one lab crop (0.86 B/px) until M21-1.
    public static let jxlLosslessBytesPerPixel = (eightBit: 1.5, sixteenBit: 1.3 * 116_900_000 / 32_294_400)
    /// Reserve kept free on the destination: min(1 GiB, 5 % of the volume).
    public static func reserveBytes(volumeCapacity: Int64) -> Int64 { min(1 << 30, volumeCapacity / 20) }
}
