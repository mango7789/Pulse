import Foundation
import IOKit

final class GPUCollector {
    private var services: [io_service_t] = []
    private var didLookup = false
    private var history: [Double] = []
    private let historyCapacity = 30

    init() {
        history.reserveCapacity(historyCapacity)
    }

    deinit {
        for svc in services where svc != 0 {
            IOObjectRelease(svc)
        }
    }

    private func ensureServices() {
        guard !didLookup else { return }
        didLookup = true

        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &iterator
        ) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }

        var svc = IOIteratorNext(iterator)
        while svc != 0 {
            services.append(svc)
            svc = IOIteratorNext(iterator)
        }
    }

    /// Reads ONLY the `PerformanceStatistics` property on cached IOAccelerator handle(s).
    func sample() -> GPUSnapshot {
        ensureServices()
        guard !services.isEmpty else { return GPUSnapshot() }

        var snap = GPUSnapshot()
        var maxDevice: Double = 0
        var maxRenderer: Double = 0
        var maxTiler: Double = 0
        var totalInUse: UInt64 = 0
        var totalAlloc: UInt64 = 0
        var found = false

        for svc in services {
            guard let perf = IORegistryEntryCreateCFProperty(
                svc,
                "PerformanceStatistics" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? [String: Any] else {
                continue
            }
            found = true
            if let dev = (perf["Device Utilization %"] as? NSNumber)?.doubleValue {
                maxDevice = max(maxDevice, min(100, max(0, dev)))
            }
            if let ren = (perf["Renderer Utilization %"] as? NSNumber)?.doubleValue {
                maxRenderer = max(maxRenderer, min(100, max(0, ren)))
            }
            if let til = (perf["Tiler Utilization %"] as? NSNumber)?.doubleValue {
                maxTiler = max(maxTiler, min(100, max(0, til)))
            }
            if let inUse = (perf["In use system memory"] as? NSNumber)?.uint64Value {
                totalInUse &+= inUse
            }
            if let alloc = (perf["Alloc system memory"] as? NSNumber)?.uint64Value {
                totalAlloc &+= alloc
            }
        }

        if found {
            snap.isAvailable = true
            snap.devicePercent = max(maxDevice, max(maxRenderer, maxTiler))
            snap.rendererPercent = maxRenderer
            snap.tilerPercent = maxTiler
            snap.inUseMemoryBytes = totalInUse
            snap.allocMemoryBytes = totalAlloc

            if history.count >= historyCapacity {
                history.removeFirst()
            }
            history.append(snap.devicePercent)
            snap.history = history
        }
        return snap
    }
}
