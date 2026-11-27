import Foundation
import os

enum ResourceMonitor {
    static func sample() -> ResourceSample {
        let thermal: ThermalLevel
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = .nominal
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        @unknown default: thermal = .unknown
        }
        return ResourceSample(
            thermal: thermal,
            availableMemoryBytes: UInt64(os_proc_available_memory())
        )
    }
}
