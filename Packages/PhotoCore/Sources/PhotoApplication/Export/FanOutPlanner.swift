import Foundation
import PhotoContracts
import PhotoDomain

/// Why one planned output will not be written, or that it waits for its folder.
public enum ExportOutputStatus: Sendable, Hashable {
    case ready
    /// The target was removed from the draft: recorded `skipped`.
    case skipped
    /// "Choose folder later": the folder is asked for at Queue Export.
    case waitingForFolder
    /// Not exportable as configured (no write grant, size refused, empty name, offline …).
    case blocked(String)
    /// "Same folder as original" into a source root without a write grant.
    case needsGrant(SourceRootID)

    public var isBlocking: Bool {
        switch self {
        case .blocked, .needsGrant: true
        case .ready, .skipped, .waitingForFolder: false
        }
    }

    public var word: String {
        switch self {
        case .ready: "ready"
        case .skipped: "skipped"
        case .waitingForFolder: "waitingForFolder"
        case .blocked: "blocked"
        case .needsGrant: "needsGrant"
        }
    }

    public var title: String {
        switch self {
        case .ready: "Ready"
        case .skipped: "Skipped"
        case .waitingForFolder: "Folder chosen at Queue Export"
        case .blocked(let reason): reason
        case .needsGrant: "Needs permission to save beside the original"
        }
    }
}

/// One output of the fan-out (target × configuration), in item order.
public struct ExportPlannedOutput: Sendable, Hashable, Identifiable {
    /// `target × configs + config` (the job item ID it becomes).
    public let itemIndex: Int
    public let targetIndex: Int
    public let configIndex: Int
    public let variantID: VariantID
    public let location: ExportOutputLocation?
    /// The sanitized stem the template rendered (nil when blocked before naming).
    public let stem: String?
    public let fileExtension: String
    /// The name it will be saved as ("IMG_0042.jpg", or "IMG_0042-2.jpg" after a collision).
    public var predictedName: String?
    /// The plain name collided with another configuration of this job (S21 brief 5.6 note).
    public var crossConfigCollision: Bool
    public let outputWidth: Int
    public let outputHeight: Int
    public let estimatedBytes: Int64
    public let status: ExportOutputStatus

    public var id: Int { itemIndex }

    /// Counted in "N outputs" (not skipped, not blocked).
    public var isCounted: Bool { status == .ready || status == .waitingForFolder }
}

/// The fan-out plan (S21 brief 5.6; D4/D5): every target × every configuration in frozen
/// target order, the destination of each, the rendered stems, and predicted names with
/// cross-configuration collisions resolved `-2`, `-3` in item order. Pure: the coordinator
/// supplies the catalog facts, the folder listings and the reservations.
///
///     outputs = targets × configs − skipped − blocked
public enum FanOutPlanner {
    /// Step 1: destinations, sizes and stems (no file system, no catalog).
    public static func plan(
        targets: [ExportPlanTarget], configs: [ExportPlanConfig], grants: [SourceRootID: SourceFolderAccess]
    ) -> [ExportPlannedOutput] {
        var outputs: [ExportPlannedOutput] = []
        outputs.reserveCapacity(targets.count * configs.count)
        // {seq} and {total} count the targets that are exported (removed ones are skipped).
        let total = targets.filter { !$0.removed }.count
        var exportedBefore = 0
        for (targetIndex, target) in targets.enumerated() {
            let sequenceIndex = exportedBefore
            if !target.removed { exportedBefore += 1 }
            for (configIndex, config) in configs.enumerated() {
                let itemIndex = targetIndex * configs.count + configIndex
                let fileExtension = config.settings.format.fileExtension
                func output(_ status: ExportOutputStatus, location: ExportOutputLocation? = nil, stem: String? = nil,
                            size: OutputPixelSize? = nil) -> ExportPlannedOutput {
                    let width = size?.width ?? target.frameWidth
                    let height = size?.height ?? target.frameHeight
                    let counted = status == .ready || status == .waitingForFolder
                    return ExportPlannedOutput(
                        itemIndex: itemIndex, targetIndex: targetIndex, configIndex: configIndex, variantID: target.variantID,
                        location: location, stem: stem, fileExtension: fileExtension, predictedName: nil, crossConfigCollision: false,
                        outputWidth: width, outputHeight: height,
                        estimatedBytes: counted ? ExportItemDescriptor.outputEstimateBytes(width: width, height: height, settings: config.settings) : 0,
                        status: status
                    )
                }
                if target.removed {
                    outputs.append(output(.skipped))
                    continue
                }
                if target.status.isBlocking {
                    outputs.append(output(.blocked(target.status.title)))
                    continue
                }
                // The size this configuration gives this photo (refused per output, never reduced;
                // ADR-128: an AVIF output with an odd edge is refused with its reason).
                // INT-1: from the frame after the photo's crop, turns and perspective.
                var size = OutputPixelSize(width: target.frameWidth, height: target.frameHeight)
                if target.frameWidth > 0, target.frameHeight > 0 {
                    switch config.settings.outputSize(sourceWidth: target.frameWidth, sourceHeight: target.frameHeight) {
                    case .success(let planned): size = planned
                    case .failure(let refusal):
                        outputs.append(output(.blocked(refusal.message)))
                        continue
                    }
                }
                let values = FilenameTemplate.Values(
                    originalFileName: target.fileName, captureTime: target.captureTime, camera: target.camera, custom: config.naming.custom,
                    sequenceIndex: sequenceIndex, sequenceStart: config.naming.start, total: total, variantLabel: target.variantLabel, title: target.title,
                    presetName: config.preset?.name, width: size.width, height: size.height
                )
                let stem: String
                switch config.naming.template.stem(values) {
                case .success(let rendered): stem = rendered
                case .failure(let problem):
                    outputs.append(output(.blocked(problem.message), size: size))
                    continue
                }
                switch DestinationPlanner.resolve(config: config, target: target, grants: grants) {
                case .location(let location):
                    outputs.append(output(.ready, location: location, stem: stem, size: size))
                case .chosenAtQueue:
                    outputs.append(output(.waitingForFolder, stem: stem, size: size))
                case .refused(let reason):
                    outputs.append(output(.blocked(reason), stem: stem, size: size))
                case .needsGrant(let root):
                    outputs.append(output(.needsGrant(root), stem: stem, size: size))
                }
            }
        }
        return outputs
    }

    /// The candidate names of an output (plain, then `-2` …), for the reservation query.
    public static func candidates(_ output: ExportPlannedOutput, count: Int = 8) -> [String] {
        guard let stem = output.stem else { return [] }
        return (1...max(1, count)).map { FilenameTemplate.candidate(stem: stem, suffix: $0, fileExtension: output.fileExtension) }
    }

    /// Step 2: predicted names in item order. `occupied` gives a folder's plain-name keys (its
    /// listing; empty for a subfolder that does not exist yet); `reserved` gives the keys
    /// (`<subpath>/<name>`) other jobs hold at a location. Names already given to an earlier output
    /// of this plan at the same root are taken too, so two configurations writing the same name
    /// into one folder get `-2` (and the output is marked as a cross-configuration collision).
    public static func allocate(
        _ outputs: [ExportPlannedOutput], occupied: (ExportOutputLocation) -> Set<String>, reserved: (ExportOutputLocation) -> Set<String>
    ) -> [ExportPlannedOutput] {
        var assigned: [OutputRootID: [String: Int]] = [:] // full key → config index that took it
        var result = outputs
        for index in result.indices {
            let output = result[index]
            guard let stem = output.stem else { continue }
            guard output.status == .ready || output.status == .waitingForFolder else { continue }
            guard let location = output.location else {
                // Chosen at Queue Export: the plain name, no listing yet.
                result[index].predictedName = FilenameTemplate.candidate(stem: stem, suffix: 1, fileExtension: output.fileExtension)
                continue
            }
            let listing = occupied(location)
            let held = reserved(location)
            var taken = assigned[location.rootID] ?? [:]
            var collidedWithConfig = false
            for n in 1...10_000 {
                let name = FilenameTemplate.candidate(stem: stem, suffix: n, fileExtension: output.fileExtension)
                let key = FilenameTemplate.collisionKey(name, subpath: location.subpath)
                if let owner = taken[key] {
                    if owner != output.configIndex { collidedWithConfig = true }
                    continue
                }
                if listing.contains(OutputNaming.collisionKey(name)) || held.contains(key) || OutputNaming.isRefusedFinalName(name) { continue }
                result[index].predictedName = name
                taken[key] = output.configIndex
                break
            }
            assigned[location.rootID] = taken
            result[index].crossConfigCollision = collidedWithConfig
        }
        return result
    }
}

/// The fan-out preflight (S21 brief 5.6; docs/33:81): per-target rows (S06's), the
/// configurations, every planned output, the grants it needs and the bottom bar:
/// "12 targets · 3 presets · 36 outputs · ≈1.4 GB est. · 2 issues".
public struct ExportFanOutReport: Sendable, Hashable {
    public struct Config: Sendable, Hashable {
        public let index: Int
        public let title: String
        /// "Exports", "Same folder as original", "Folder chosen at Queue Export", plus "/ Sub".
        public let folderText: String
        /// Why this configuration cannot be queued (naming, settings, destination), or nil.
        public let problem: String?
    }

    public struct GrantRequest: Sendable, Hashable, Identifiable {
        public let sourceRootID: SourceRootID
        public let displayName: String
        public let outputs: Int
        public var id: SourceRootID { sourceRootID }
    }

    public struct Volume: Sendable, Hashable {
        public let rootIDs: [OutputRootID]
        public let availableBytes: Int64
        public let reserveBytes: Int64
        public let estimatedBytes: Int64
        public let refusal: String?
    }

    public let rows: ExportPreflightReport
    public let configs: [Config]
    public let outputs: [ExportPlannedOutput]
    public let grantsNeeded: [GrantRequest]
    /// Free space per destination volume (refused folders included with their reason).
    public let volumes: [Volume]

    public init(rows: ExportPreflightReport, configs: [Config], outputs: [ExportPlannedOutput], grantsNeeded: [GrantRequest], volumes: [Volume]) {
        self.rows = rows
        self.configs = configs
        self.outputs = outputs
        self.grantsNeeded = grantsNeeded
        self.volumes = volumes
    }

    public static let empty = ExportFanOutReport(rows: .empty, configs: [], outputs: [], grantsNeeded: [], volumes: [])

    public var targetCount: Int { rows.targetCount }
    public var configCount: Int { configs.count }
    public var skippedCount: Int { outputs.filter { $0.status == .skipped }.count }
    public var blockedOutputs: [ExportPlannedOutput] { outputs.filter { $0.status.isBlocking } }
    /// targets × configs − skipped − blocked.
    public var outputCount: Int { outputs.filter(\.isCounted).count }
    public var estimatedBytes: Int64 { outputs.reduce(0) { $0 + $1.estimatedBytes } }
    public var crossConfigCollisions: Int { outputs.filter(\.crossConfigCollision).count }
    /// Issues: blocking targets plus blocked outputs of non-blocked targets, plus configuration problems.
    public var issueCount: Int {
        let blockedTargets = Set(rows.issues.map(\.variantID))
        let blockedOutputs = outputs.filter { $0.status.isBlocking && !blockedTargets.contains($0.variantID) }.count
        return blockedTargets.count + blockedOutputs + configs.filter { $0.problem != nil }.count
    }

    /// The identity D4 checks: targets × configs = counted + skipped + blocked.
    public var countIdentityHolds: Bool {
        targetCount * configCount == outputCount + skippedCount + blockedOutputs.count
    }

    /// The panel alone (no preset checked): S06's wording, so earlier slices read the same line.
    public var isPanelOnly: Bool { configs.count == 1 && configs[0].title == "Current settings" }

    /// "12 targets · 3 presets · 36 outputs · ≈1.4 GB est. · 2 issues"; with the panel alone,
    /// S06's "12 targets · 12 outputs · ≈168 MB · 1 issue".
    public var summaryText: String {
        let size = ByteCountFormatter.string(fromByteCount: estimatedBytes, countStyle: .file)
        func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        if isPanelOnly {
            return "\(plural(targetCount, "target")) · \(plural(outputCount, "output")) · ≈\(size) · \(plural(issueCount, "issue"))"
        }
        return "\(plural(targetCount, "target")) · \(plural(configCount, "preset")) · \(plural(outputCount, "output")) · ≈\(size) est. · "
            + plural(issueCount, "issue")
    }

    /// Notes under the summary (never errors): cross-configuration collisions suggest `{preset}`.
    public var notes: [String] {
        crossConfigCollisions == 0 ? [] : [
            "\(crossConfigCollisions) output\(crossConfigCollisions == 1 ? "" : "s") would share a name with another preset's output and get -2. "
                + "Add {preset} to the file name or use a subfolder to keep them apart.",
        ]
    }

    /// Why Queue Export is disabled, or nil.
    public var queueBlockReason: String? {
        if rows.rows.isEmpty { return "Nothing to export" }
        if rows.outputCount == 0 { return "Every photo was removed from the draft" }
        if configs.isEmpty { return "Check a preset or use the current settings" }
        if let problem = configs.first(where: { $0.problem != nil }) {
            return configs.count == 1 ? problem.problem : "\(problem.title): \(problem.problem ?? "")"
        }
        if let volume = volumes.first(where: { $0.refusal != nil }) { return volume.refusal }
        if let grant = grantsNeeded.first {
            return "Allow TruongRoom to save into “\(grant.displayName)” (Grant…) or remove \(grant.outputs == 1 ? "that photo" : "those photos")"
        }
        if issueCount > 0 {
            let noun = isPanelOnly ? "photo" : "output"
            return "\(issueCount) \(noun)\(issueCount == 1 ? "" : "s") cannot be exported: fix or remove \(issueCount == 1 ? "it" : "them")"
        }
        if rows.rows.contains(where: { !$0.removed && $0.status == .checking }) { return "Checking photos…" }
        if let volume = volumes.first(where: { $0.estimatedBytes > $0.availableBytes - $0.reserveBytes }) {
            let shortfall = volume.estimatedBytes - (volume.availableBytes - volume.reserveBytes)
            return "Not enough space on the destination: \(ByteCountFormatter.string(fromByteCount: shortfall, countStyle: .file)) more needed"
        }
        return nil
    }
}
