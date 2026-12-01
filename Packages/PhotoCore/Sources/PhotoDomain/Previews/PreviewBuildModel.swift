import Foundation

/// Background preview building (S07 brief section 3; ADR-039 item 4, ADR-044 item 1): after an
/// import, rendered previews of each variant's **head recipe** are built in the background at the
/// 1024 px and 256 px sizes only (the 2560 px preview is made when a photo is opened). Previews
/// are reconstructible cache data, so a job persists only its **intent** (a `jobs` row of kind
/// `previewBuild` plus its scope); progress is always counted from the cache itself.
public enum PreviewBuildLimits {
    /// ADR-044 item 1: the sizes built in the background (long edge, pixels).
    public static let longEdges = [1024, 256]
    /// Keyset windows over the scope (docs/26:66).
    public static let windowSize = 32
    /// A frozen selection scope holds at most this many variants.
    public static let maximumSelection = 100_000
    /// ADR-044 item 2: building resumes this long after the last Develop input.
    public static let idleSeconds: Double = 1.0
    /// The `jobs.priority` of preview jobs (exports use 0).
    public static let jobPriority: Int64 = 10
    /// `jobs.error_code` when the 5 GiB cache is full (ADR-044 item 1: stop, say so, never self-evict).
    public static let cacheFullCode = "previewCacheFull"
}

/// What a preview-build job covers, frozen at creation (docs/33:28).
public enum PreviewBuildScopeKind: String, Sendable, Hashable, Codable {
    /// Every variant an import job registered (`import_items.state = 'imported'`), growing with
    /// each committed chunk while that import runs.
    case importJob
    /// A frozen list of variants ("Build Previews" for a selection).
    case selection
}

/// Job states (a subset of `jobs.state`). `interrupted` is left by a clean close; at the next
/// writable open every `queued`, `running` or `interrupted` preview job resumes on its own
/// (ADR-044: building resumes; it is cache work, unlike export, ADR-045 item 4). `failed` is a
/// stop with a code (the cache is full); `cancelled` is terminal and never resurrected (docs/17:33).
public enum PreviewBuildJobState: String, Sendable, Hashable, Codable, CaseIterable {
    case queued
    case running
    case interrupted
    case cancelled
    case completed
    case failed

    public var isTerminal: Bool { self == .cancelled || self == .completed }
    public var isResumable: Bool { self == .queued || self == .running || self == .interrupted }
}

/// The immutable intent of one preview-build job (canonical JSON in `jobs.intent`).
public struct PreviewBuildIntent: Sendable, Hashable, Codable {
    public let schema: Int
    public let jobID: JobID
    public let scope: PreviewBuildScopeKind
    public let importJobID: JobID?
    /// SHA-256 of the frozen selection (16-byte variant IDs in order); nil for an import scope.
    public let manifestHash: SHA256Digest?
    public let longEdges: [Int]
    /// Unix milliseconds at creation: previews created at or after this are this job's own and
    /// are never evicted to make room for it (S07 brief section 3, "no self-eviction").
    public let createdUnixMilliseconds: Int64

    public init(jobID: JobID, scope: PreviewBuildScopeKind, importJobID: JobID?, manifestHash: SHA256Digest?,
                longEdges: [Int] = PreviewBuildLimits.longEdges, createdUnixMilliseconds: Int64) {
        schema = 1
        self.jobID = jobID
        self.scope = scope
        self.importJobID = importJobID
        self.manifestHash = manifestHash
        self.longEdges = longEdges
        self.createdUnixMilliseconds = createdUnixMilliseconds
    }

    public var createdAt: Date { Date(timeIntervalSince1970: Double(createdUnixMilliseconds) / 1000) }
}

/// One job as the catalog records it (no per-item rows exist).
public struct PreviewBuildJobSummary: Sendable, Hashable {
    public let jobID: JobID
    public let state: PreviewBuildJobState
    public let generation: Int64
    public let scope: PreviewBuildScopeKind
    public let importJobID: JobID?
    /// Frozen size of a selection scope; nil for an import scope (counted from `import_items`).
    public let selectionCount: Int?
    public let userPaused: Bool
    public let errorCode: String?
    public let enqueueSequence: Int64
    public let intent: PreviewBuildIntent

    public init(jobID: JobID, state: PreviewBuildJobState, generation: Int64, scope: PreviewBuildScopeKind, importJobID: JobID?,
                selectionCount: Int?, userPaused: Bool, errorCode: String?, enqueueSequence: Int64, intent: PreviewBuildIntent) {
        self.jobID = jobID
        self.state = state
        self.generation = generation
        self.scope = scope
        self.importJobID = importJobID
        self.selectionCount = selectionCount
        self.userPaused = userPaused
        self.errorCode = errorCode
        self.enqueueSequence = enqueueSequence
        self.intent = intent
    }
}

/// One scope member in keyset order: `(ordinal, variantID)` (an import's item ordinal, or the
/// position in a frozen selection).
public struct PreviewScopeEntry: Sendable, Hashable {
    public let ordinal: Int64
    public let variantID: VariantID

    public init(ordinal: Int64, variantID: VariantID) {
        self.ordinal = ordinal
        self.variantID = variantID
    }
}

/// The per-item outcome of one scope member (never persisted: counted, reported, logged).
public enum PreviewItemOutcome: String, Sendable, Hashable, Codable {
    /// Both sizes were written by this job.
    case built
    /// Both sizes already existed (idempotent: another job, Develop or an APFS-clone asset with
    /// the same source and recipe hash wrote them).
    case existed
    /// Tier C: the provider cannot decode it (never retried in a loop, docs/17:47).
    case unsupported
    /// Offline, missing or changed since import.
    case unavailable
    /// The head recipe is unreadable by this build, or pins a decoder that is not offered.
    case blocked
    /// The job was cancelled or paused while this item ran; its result was discarded.
    case discarded
}

/// Progress as the Library footer shows it (ADR-044 item 2).
public struct PreviewBuildProgress: Sendable, Hashable {
    public enum Phase: String, Sendable, Hashable, Codable {
        case idle
        case building
        /// Held automatically: editing in Develop (resumes 1 s after the last input), memory
        /// pressure, or an export running first (ADR-044 item 2).
        case waiting
        /// The user pressed Pause.
        case paused
        /// The cache is full: building stopped and says so (ADR-044 item 1).
        case cacheFull
        case cancelling
        case cancelled
        case completed
    }

    public let jobID: JobID?
    public let phase: Phase
    /// Scope members with both sizes present (built now or already there) plus skipped ones.
    public let done: Int
    public let total: Int
    public let built: Int
    public let skipped: Int
    public let waitReason: String?

    public init(jobID: JobID?, phase: Phase, done: Int, total: Int, built: Int, skipped: Int, waitReason: String?) {
        self.jobID = jobID
        self.phase = phase
        self.done = done
        self.total = total
        self.built = built
        self.skipped = skipped
        self.waitReason = waitReason
    }

    public static let idle = PreviewBuildProgress(jobID: nil, phase: .idle, done: 0, total: 0, built: 0, skipped: 0, waitReason: nil)

    /// The footer line ("Building previews 34/98", "Preview cache full (34 of 98)").
    public var text: String {
        switch phase {
        case .idle: ""
        case .building: "Building previews \(done)/\(total)"
        case .waiting: "Previews waiting \(done)/\(total)" + (waitReason.map { " (\($0))" } ?? "")
        case .paused: "Previews paused \(done)/\(total)"
        case .cacheFull: "Preview cache full (\(done) of \(total))"
        case .cancelling: "Cancelling previews…"
        case .cancelled: "Previews cancelled (\(done) of \(total))"
        case .completed: "Previews built \(done)/\(total)"
        }
    }

    /// The accessibility value the UI tests read (`phase=… done=… total=… built=… skipped=…`).
    public var accessibilityValue: String {
        "phase=\(phase.rawValue) done=\(done) total=\(total) built=\(built) skipped=\(skipped) job=\(jobID?.description ?? "none")"
    }
}
