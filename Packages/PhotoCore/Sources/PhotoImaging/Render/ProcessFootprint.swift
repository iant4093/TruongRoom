import Foundation
import PhotoContracts

/// This process's footprint from `proc_pid_rusage(RUSAGE_INFO_V4)` (S07 brief 2.4, 4.2): the
/// physical footprint, the kernel's lifetime maximum, the kernel's interval maximum (recorded as
/// is: the macOS 27 SDK has no public interval reset, C7-14) and the disk I/O counters.
public struct RusageFootprintReader: ProcessFootprintReader {
    public init() {}

    private static func info() -> rusage_info_v4? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return rc == 0 ? info : nil
    }

    public func physicalFootprint() -> Int {
        Self.info().map { Int($0.ri_phys_footprint) } ?? 0
    }

    public func lifetimeMaximumFootprint() -> Int {
        Self.info().map { Int($0.ri_lifetime_max_phys_footprint) } ?? 0
    }

    public func kernelIntervalMaximumFootprint() -> Int {
        Self.info().map { Int($0.ri_interval_max_phys_footprint) } ?? 0
    }

    public func diskIO() -> (bytesRead: UInt64, bytesWritten: UInt64) {
        guard let info = Self.info() else { return (0, 0) }
        return (info.ri_diskio_bytesread, info.ri_diskio_byteswritten)
    }
}
