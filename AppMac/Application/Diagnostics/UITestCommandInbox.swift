import Foundation
import Observation
import PhotoApplication
import PhotoContracts

/// What the window shows about test-only diagnostics (a visible label, never silent).
@MainActor
@Observable
final class DiagnosticsStatus {
    /// "Simulated memory pressure: critical (test)" while a simulated level is in effect
    /// (ADR-044 item 3: labeled as simulated).
    private(set) var simulatedPressureText: String?
    /// The latency experiments of this launch (profiling runs only; empty normally).
    private(set) var experiments: [String] = []

    /// ADR-153 (UI-test runs only): the last location the run was refused, with the arguments' names.
    private(set) var refusedLocationText: String?

    func setRefusedLocation(_ text: String) {
        refusedLocationText = text
    }

    func setSimulatedPressure(_ level: MemoryPressureLevel?) {
        simulatedPressureText = level.map { "Simulated memory pressure: \($0.rawValue) (test)" }
    }

    func setExperiments(_ names: [String]) {
        experiments = names
    }
}

/// The test-build hook of S07 (brief 6 step 6; ADR-044 item 3): under the UI-test guard only, the
/// app polls `<ledger folder>/commands/` at 4 Hz for one-line JSON commands written by the
/// independent probe (the sandboxed runner cannot reach the app otherwise):
///
///     {"command":"simulatePressure","level":"warning"|"critical"|"normal"}
///
/// The simulated level goes to the `MemoryPressureCoordinator` as a **labeled** simulated input
/// (`scheduler.jsonl` `pressure` events carry `simulated: true`; the window shows a label); the
/// system-wide `memory_pressure` tool is never used. Each command file is read once and removed.
@MainActor
final class UITestCommandInbox {
    private let folder: URL
    private let pressure: MemoryPressureCoordinator
    private let ledger: FrameLedger
    private let status: DiagnosticsStatus
    private var timer: Timer?

    init(ledger: FrameLedger, pressure: MemoryPressureCoordinator, status: DiagnosticsStatus) {
        folder = ledger.folder.appending(path: "commands", directoryHint: .isDirectory)
        self.pressure = pressure
        self.ledger = ledger
        self.status = status
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func poll() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) else { return }
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            guard let data = try? Data(contentsOf: url), data.count <= 4096 else { continue }
            try? FileManager.default.removeItem(at: url)
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let command = object["command"] as? String
            else {
                ledger.record("testCommandRejected", ["file": String(name.prefix(64))])
                continue
            }
            switch command {
            case "simulatePressure":
                let level = (object["level"] as? String).flatMap(MemoryPressureLevel.init(rawValue:))
                guard let level else {
                    ledger.record("testCommandRejected", ["command": command])
                    continue
                }
                let simulated: MemoryPressureLevel? = level == .normal ? nil : level
                ledger.record("simulatedPressure", ["level": level.rawValue, "simulated": true,
                                                    "t0": Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9])
                status.setSimulatedPressure(simulated)
                pressure.simulate(simulated)
            default:
                ledger.record("testCommandRejected", ["command": String(command.prefix(64))])
            }
        }
    }
}

/// S07 latency switches (brief 5.3). **E1 is adopted** (phase 2, measured on the R7 corpus, two runs
/// each, ≥ 118 events per kind): drawing when a frame arrives instead of at the next display pass
/// took the main-present → glass segment from 42 ms to 25 ms (p50) with no stale frame and the same
/// memory, so it is the default for every launch. `-TRLatencyExperiment E1OFF[,E2,E4]`, honored only
/// under the UI-test guard, turns it off (the S04 display path, kept as the control) or adds the
/// experiments that showed no gain (E2 two drawables, E4 early pending start). E3 (10-bit drawable)
/// is not implemented: it needs a shader pass and a docs/20/33 decision (recorded NOT RUN).
struct LatencyExperiments: Sendable, Hashable {
    /// E1 (adopted): draw at once when a frame arrives instead of waiting for the next display pass.
    var drawOnArrival = true
    /// E2: two drawables instead of three.
    var twoDrawables = false
    /// E4: start the pending render at GPU completion, before main-actor delivery.
    var startPendingBeforeDelivery = false

    /// What differs from the default, for the ledger's launch record.
    var names: [String] {
        var names: [String] = []
        if !drawOnArrival { names.append("E1off") }
        if twoDrawables { names.append("E2") }
        if startPendingBeforeDelivery { names.append("E4") }
        return names
    }

    /// `defaults`: tests only; a launch reads its own arguments (B1-A review item 9).
    static func fromLaunchArguments(uiTestSuite: String?, defaults: UserDefaults? = nil) -> LatencyExperiments {
        guard uiTestSuite != nil, let list = LaunchArguments.of(defaults).string(forKey: "TRLatencyExperiment") else { return LatencyExperiments() }
        let names = Set(list.uppercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        return LatencyExperiments(drawOnArrival: !names.contains("E1OFF"), twoDrawables: names.contains("E2"),
                                  startPendingBeforeDelivery: names.contains("E4"))
    }
}
