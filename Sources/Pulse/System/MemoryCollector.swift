import Darwin
import Foundation

final class MemoryCollector {
    private let totalBytes: UInt64
    private let pageSize: UInt64
    private let hostPort: mach_port_t = mach_host_self()

    init() {
        var mem: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &mem, &size, nil, 0)
        self.totalBytes = mem

        var vmPageSize: vm_size_t = 0
        host_page_size(hostPort, &vmPageSize)
        self.pageSize = UInt64(vmPageSize > 0 ? vmPageSize : 16384)
    }

    func sampleMenuBarPercent() -> Int? {
        guard totalBytes > 0 else { return nil }
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        let internalBytes = UInt64(stats.internal_page_count) * pageSize
        let purgeableBytes = UInt64(stats.purgeable_count) * pageSize
        let appBytes = internalBytes >= purgeableBytes ? (internalBytes - purgeableBytes) : internalBytes
        let wiredBytes = UInt64(stats.wire_count) * pageSize
        let compressedBytes = UInt64(stats.compressor_page_count) * pageSize
        let used = min(totalBytes, appBytes + wiredBytes + compressedBytes)
        return min(100, max(0, Int((Double(used) / Double(totalBytes) * 100.0).rounded())))
    }

    func samplePressureLevel() -> MemoryPressureLevel {
        var pressureVal: Int32 = 1
        var pressureSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureVal, &pressureSize, nil, 0) == 0 {
            switch pressureVal {
            case 2: return .warning
            case 4: return .critical
            default: return .normal
            }
        }
        return .normal
    }

    /// Ultra-fast memory snapshot: 1 Mach call + 2 tiny sysctls, ZERO allocations.
    func sample() -> MemorySnapshot {
        var snap = MemorySnapshot()
        snap.totalBytes = totalBytes

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }

        if kr == KERN_SUCCESS {
            let internalBytes = UInt64(stats.internal_page_count) * pageSize
            let purgeableBytes = UInt64(stats.purgeable_count) * pageSize
            let appBytes = internalBytes >= purgeableBytes ? (internalBytes - purgeableBytes) : internalBytes
            let wiredBytes = UInt64(stats.wire_count) * pageSize
            let compressedBytes = UInt64(stats.compressor_page_count) * pageSize
            let externalBytes = UInt64(stats.external_page_count) * pageSize

            let used = appBytes + wiredBytes + compressedBytes
            snap.appBytes = appBytes
            snap.wiredBytes = wiredBytes
            snap.compressedBytes = compressedBytes
            snap.cachedBytes = externalBytes + purgeableBytes
            snap.usedBytes = min(totalBytes, used)
            snap.availableBytes = totalBytes > snap.usedBytes ? (totalBytes - snap.usedBytes) : 0
        }

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            snap.swapTotalBytes = swap.xsu_total
            snap.swapUsedBytes = swap.xsu_used
        }

        snap.pressure = samplePressureLevel()
        return snap
    }
}
