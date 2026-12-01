import Foundation
import PhotoApplication
import PhotoContracts

/// The one OS memory-pressure source of the app (S07 brief 2.5): it replaces the two sources S04
/// had (Develop and the thumbnail loader) and feeds the central `MemoryPressureCoordinator`.
@MainActor
final class SystemMemoryPressureSource {
    private var source: (any DispatchSourceMemoryPressure)?

    init(coordinator: MemoryPressureCoordinator, ledger: FrameLedger?) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
        source.setEventHandler { [weak source] in
            guard let event = source?.data else { return }
            let level: MemoryPressureLevel = event.contains(.critical) ? .critical : (event.contains(.warning) ? .warning : .normal)
            ledger?.record("memoryPressure", ["level": level.rawValue, "source": "os"])
            coordinator.osEvent(level)
        }
        source.resume()
        self.source = source
    }
}
