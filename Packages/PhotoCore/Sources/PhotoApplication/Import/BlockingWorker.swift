import Foundation
import PhotoContracts

/// A dedicated serial worker for blocking file and ImageIO calls (document 26: "A dedicated
/// bounded worker executes blocking decode/inference/file calls; an actor owning state is
/// not itself proof that blocking work is off the UI thread"). One worker = at most one
/// blocking call at a time, off the main thread and off Swift's cooperative pool.
///
/// S07: every worker is a ``FileLane`` (the same serial utility queue, the same order), so each
/// one is instrumented (queue age per class, running class) and listed in `app-metrics.jsonl`.
/// Import and export finalize moved to the one shared lane F (C-11, S07 brief 2.7); the other
/// workers (backup, restore, migration, storage cleanup, export source checks, Develop's file
/// checks) keep their own queue, unchanged.
public final class BlockingWorker: Sendable {
    public let lane: FileLane

    public init(label: String, jobClass: JobClass = .fileOther) {
        lane = FileLane(label: label, defaultClass: jobClass)
    }

    public func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await lane.run(nil, body)
    }
}
