import Darwin
import Foundation

/// Pure-native `libproc` Top CPU & Memory process sampler.
/// Only runs while the popover is open; zero background overhead when closed.
final class ProcessCollector {
    private var prevCPUTimes: [Int32: UInt64] = [:]
    private var prevSampleUptime: TimeInterval = 0
    private var cachedNames: [Int32: String] = [:]
    private let timebaseNumer: Double
    private let timebaseDenom: Double

    init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebaseNumer = Double(info.numer == 0 ? 1 : info.numer)
        self.timebaseDenom = Double(info.denom == 0 ? 1 : info.denom)
    }

    func resetBaseline() {
        prevCPUTimes.removeAll(keepingCapacity: true)
        prevSampleUptime = 0
    }

    func sample(limit: Int = 5) -> ProcessSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let byteCount = proc_listallpids(nil, 0)
        guard byteCount > 0 else { return ProcessSnapshot() }

        let capacity = Int(byteCount) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let filledBytes = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard filledBytes > 0 else { return ProcessSnapshot() }

        let count = Int(filledBytes) / MemoryLayout<pid_t>.size
        let dt = prevSampleUptime > 0 ? (now - prevSampleUptime) : 0
        let validDt = dt >= 0.25

        var nextCPUTimes: [Int32: UInt64] = [:]
        nextCPUTimes.reserveCapacity(count)

        var items: [ProcessItem] = []
        items.reserveCapacity(min(count, 256))

        let taskInfoSize = Int32(MemoryLayout<proc_taskinfo>.size)
        var nameBuf = [CChar](repeating: 0, count: 256)

        for i in 0..<count {
            let pid = pids[i]
            if pid <= 0 { continue }

            var taskInfo = proc_taskinfo()
            let res = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, taskInfoSize)
            if res != taskInfoSize { continue }

            let totalMachTime = taskInfo.pti_total_user &+ taskInfo.pti_total_system
            nextCPUTimes[pid] = totalMachTime

            var cpuPct = 0.0
            if validDt, let prev = prevCPUTimes[pid], totalMachTime >= prev {
                let deltaMach = Double(totalMachTime - prev)
                let deltaSec = (deltaMach * timebaseNumer / timebaseDenom) / 1_000_000_000.0
                cpuPct = max(0, (deltaSec / dt) * 100.0)
            }

            let memBytes = taskInfo.pti_resident_size
            // Skip tiny idle daemons unless they have non-trivial CPU or memory
            if cpuPct < 0.05 && memBytes < 8 * 1_048_576 { continue }

            let name: String
            if let cached = cachedNames[pid] {
                name = cached
            } else {
                let len = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
                if len > 0 {
                    let bytes = nameBuf.prefix(Int(len)).map { UInt8(bitPattern: $0) }
                    let resolved = String(decoding: bytes, as: UTF8.self)
                    cachedNames[pid] = resolved
                    name = resolved
                } else {
                    name = "PID \(pid)"
                }
            }

            items.append(ProcessItem(id: pid, name: name, cpuPercent: cpuPct, memoryBytes: memBytes))
        }

        // Prune dead PIDs from name cache
        if cachedNames.count > nextCPUTimes.count + 64 {
            cachedNames = cachedNames.filter { nextCPUTimes[$0.key] != nil }
        }

        prevCPUTimes = nextCPUTimes
        prevSampleUptime = now

        let topCPU = items
            .filter { $0.cpuPercent >= 0.1 }
            .sorted { $0.cpuPercent > $1.cpuPercent }
            .prefix(limit)

        let topMem = items
            .sorted { $0.memoryBytes > $1.memoryBytes }
            .prefix(limit)

        return ProcessSnapshot(
            topCPU: Array(topCPU),
            topMemory: Array(topMem)
        )
    }
}
