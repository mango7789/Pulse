import Darwin
import Foundation
import IOKit

final class CPUCollector {
    private struct CoreTicks {
        var user: UInt64 = 0
        var system: UInt64 = 0
        var idle: UInt64 = 0
        var nice: UInt64 = 0
    }

    private var prevTotal = CoreTicks()
    private var prevCores: [CoreTicks] = []
    private var lastPerCoreUsage: [Double] = []
    private var lastUserPct: Double = 0
    private var lastSysPct: Double = 0
    private var lastIdlePct: Double = 100
    private var lastTotalPct: Double = 0
    private var lastSampleUptime: TimeInterval = 0
    private var hasPrev = false
    private var hasPrevCores = false

    // Fixed-capacity ring buffer (60 samples), zero array shift in background
    private let capacity = 60
    private var ring: [CPUHistorySample] = []
    private var ringHead: Int = 0
    private var nextSampleID: Int = 0

    private let coreCount: Int
    private let coreKinds: [CPUCoreKind]
    private let eCoreCount: Int
    private let pCoreCount: Int
    private let hostPort: mach_port_t = mach_host_self()

    init() {
        let total = ProcessInfo.processInfo.processorCount
        self.coreCount = total
        self.ring.reserveCapacity(capacity)
        self.prevCores = Array(repeating: CoreTicks(), count: total)
        self.lastPerCoreUsage = Array(repeating: 0, count: total)

        let detected = Self.detectCoreKinds(expectedCount: total)
        self.coreKinds = detected
        self.eCoreCount = detected.filter { $0 == .efficiency }.count
        self.pCoreCount = detected.filter { $0 == .performance }.count
    }

    func resetAfterWake() {
        hasPrev = false
        hasPrevCores = false
        lastSampleUptime = 0
    }

    /// Ultra-lightweight background path: single Mach syscall, ZERO heap allocations.
    /// Also updates preallocated `lastPerCoreUsage` in-place so opening the popover can display
    /// smooth 2-second-window metrics immediately without triggering a short-dt spike sample!
    func sampleMenuBarOnly() -> Int? {
        let now = ProcessInfo.processInfo.systemUptime
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0
        var numCPUs: natural_t = 0

        let kr = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCPUInfo
        )
        guard kr == KERN_SUCCESS, let info = cpuInfo else { return nil }

        let count = Int(numCPUs)
        var curTotal = CoreTicks()
        let stride = Int(CPU_STATE_MAX)

        if prevCores.count == count && lastPerCoreUsage.count == count {
            for i in 0..<count {
                let base = i * stride
                let u = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
                let s = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
                let idl = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
                let n = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
                curTotal.user &+= u
                curTotal.system &+= s
                curTotal.idle &+= idl
                curTotal.nice &+= n

                if hasPrevCores {
                    let du = u &- prevCores[i].user
                    let ds = s &- prevCores[i].system
                    let di = idl &- prevCores[i].idle
                    let dn = n &- prevCores[i].nice
                    let tot = Double(du + ds + di + dn)
                    lastPerCoreUsage[i] = tot > 0 ? min(100, max(0, Double(du + ds + dn) / tot * 100.0)) : 0
                }
                prevCores[i] = CoreTicks(user: u, system: s, idle: idl, nice: n)
            }
            hasPrevCores = true
        } else {
            for i in 0..<count {
                let base = i * stride
                curTotal.user &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
                curTotal.system &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
                curTotal.idle &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
                curTotal.nice &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            }
        }

        let byteSize = vm_size_t(Int(numCPUInfo) * MemoryLayout<integer_t>.stride)
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteSize)

        var userPct = 0.0
        var sysPct = 0.0
        var idlePct = 100.0
        var totalPct = 0.0
        let hadPrev = hasPrev

        if hadPrev {
            let dUser = curTotal.user &- prevTotal.user
            let dSys = curTotal.system &- prevTotal.system
            let dIdle = curTotal.idle &- prevTotal.idle
            let dNice = curTotal.nice &- prevTotal.nice
            let total = Double(dUser + dSys + dIdle + dNice)
            if total > 0 {
                userPct = Double(dUser + dNice) / total * 100.0
                sysPct = Double(dSys) / total * 100.0
                idlePct = Double(dIdle) / total * 100.0
                totalPct = min(100, max(0, userPct + sysPct))
            }
        }

        prevTotal = curTotal
        hasPrev = true
        lastSampleUptime = now

        guard hadPrev else { return nil }
        lastUserPct = userPct
        lastSysPct = sysPct
        lastIdlePct = idlePct
        lastTotalPct = totalPct
        appendHistory(user: userPct, system: sysPct)
        return min(100, max(0, Int(totalPct.rounded())))
    }

    /// Detailed path: enforces a minimum 0.85s delta window so clicking the menu bar NEVER measures
    /// a tiny 20ms burst window (which would turn click/popover creation into a fake 50% CPU spike).
    func sampleDetailed() -> CPUSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        var snapshot = CPUSnapshot()
        snapshot.coreCount = coreCount
        snapshot.eCoreCount = eCoreCount
        snapshot.pCoreCount = pCoreCount
        snapshot.coreKinds = coreKinds

        // If a sample was already taken < 0.85s ago (e.g. right before popover opened), reuse the steady window!
        if hasPrev && lastSampleUptime > 0 && (now - lastSampleUptime) < 0.85 {
            snapshot.userPercent = lastUserPct
            snapshot.systemPercent = lastSysPct
            snapshot.idlePercent = lastIdlePct
            snapshot.totalPercent = lastTotalPct
            snapshot.perCoreUsage = lastPerCoreUsage
            snapshot.history = orderedHistory()
            var loads = [Double](repeating: 0, count: 3)
            if getloadavg(&loads, 3) == 3 {
                snapshot.loadAvg = (loads[0], loads[1], loads[2])
            }
            return snapshot
        }

        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0
        var numCPUs: natural_t = 0

        let kr = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCPUInfo
        )

        if kr == KERN_SUCCESS, let info = cpuInfo {
            let count = Int(numCPUs)
            if prevCores.count != count {
                prevCores = Array(repeating: CoreTicks(), count: count)
                lastPerCoreUsage = Array(repeating: 0, count: count)
                hasPrevCores = false
            }

            var curTotal = CoreTicks()
            let stride = Int(CPU_STATE_MAX)

            for i in 0..<count {
                let base = i * stride
                let u = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
                let s = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
                let idl = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
                let n = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))

                curTotal.user &+= u
                curTotal.system &+= s
                curTotal.idle &+= idl
                curTotal.nice &+= n

                if hasPrevCores {
                    let du = u &- prevCores[i].user
                    let ds = s &- prevCores[i].system
                    let di = idl &- prevCores[i].idle
                    let dn = n &- prevCores[i].nice
                    let tot = Double(du + ds + di + dn)
                    lastPerCoreUsage[i] = tot > 0 ? min(100, max(0, Double(du + ds + dn) / tot * 100.0)) : 0
                }
                prevCores[i] = CoreTicks(user: u, system: s, idle: idl, nice: n)
            }

            let byteSize = vm_size_t(Int(numCPUInfo) * MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteSize)

            if hasPrev {
                let dUser = curTotal.user &- prevTotal.user
                let dSys = curTotal.system &- prevTotal.system
                let dIdle = curTotal.idle &- prevTotal.idle
                let dNice = curTotal.nice &- prevTotal.nice
                let total = Double(dUser + dSys + dIdle + dNice)
                if total > 0 {
                    lastUserPct = Double(dUser + dNice) / total * 100.0
                    lastSysPct = Double(dSys) / total * 100.0
                    lastIdlePct = Double(dIdle) / total * 100.0
                    lastTotalPct = min(100, max(0, lastUserPct + lastSysPct))
                    appendHistory(user: lastUserPct, system: lastSysPct)
                }
            }

            snapshot.userPercent = lastUserPct
            snapshot.systemPercent = lastSysPct
            snapshot.idlePercent = lastIdlePct
            snapshot.totalPercent = lastTotalPct
            snapshot.perCoreUsage = lastPerCoreUsage
            prevTotal = curTotal
            hasPrev = true
            hasPrevCores = true
            lastSampleUptime = now
        }

        snapshot.history = orderedHistory()

        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 {
            snapshot.loadAvg = (loads[0], loads[1], loads[2])
        }

        return snapshot
    }

    private func appendHistory(user: Double, system: Double) {
        let sample = CPUHistorySample(
            id: nextSampleID,
            timestamp: Date(),
            userPercent: user,
            systemPercent: system
        )
        nextSampleID &+= 1
        if ring.count < capacity {
            ring.append(sample)
        } else {
            ring[ringHead] = sample
            ringHead = (ringHead + 1) % capacity
        }
    }

    private func orderedHistory() -> [CPUHistorySample] {
        guard ring.count == capacity, ringHead > 0 else {
            return ring
        }
        var ordered = [CPUHistorySample]()
        ordered.reserveCapacity(capacity)
        ordered.append(contentsOf: ring[ringHead..<capacity])
        ordered.append(contentsOf: ring[0..<ringHead])
        return ordered
    }

    // MARK: - Topology Detection (Executed Once at Startup)

    private static func detectCoreKinds(expectedCount: Int) -> [CPUCoreKind] {
        guard expectedCount > 0 else { return [] }

        let cpusEntry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        if cpusEntry != 0 {
            defer { IOObjectRelease(cpusEntry) }
            var childIter: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(cpusEntry, kIODeviceTreePlane, &childIter) == KERN_SUCCESS {
                defer { IOObjectRelease(childIter) }
                var map: [Int: CPUCoreKind] = [:]
                var child = IOIteratorNext(childIter)
                while child != 0 {
                    var cName = [CChar](repeating: 0, count: 128)
                    if IORegistryEntryGetName(child, &cName) == KERN_SUCCESS {
                        let utf8Bytes = cName.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                        let name = String(decoding: utf8Bytes, as: UTF8.self)
                        if name.hasPrefix("cpu"),
                           let idx = Int(name.dropFirst(3)),
                           let prop = IORegistryEntryCreateCFProperty(child, "cluster-type" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data,
                           let raw = String(data: prop, encoding: .ascii)?.trimmingCharacters(in: .controlCharacters) {
                            if raw.hasPrefix("E") {
                                map[idx] = .efficiency
                            } else if raw.hasPrefix("P") {
                                map[idx] = .performance
                            }
                        }
                    }
                    IOObjectRelease(child)
                    child = IOIteratorNext(childIter)
                }
                if map.count == expectedCount {
                    return (0..<expectedCount).map { map[$0] ?? .standard }
                }
            }
        }

        let pCount = sysctlInt("hw.perflevel0.logicalcpu")
        let eCount = sysctlInt("hw.perflevel1.logicalcpu")
        if pCount > 0 && eCount > 0 && (pCount + eCount == expectedCount) {
            return Array(repeating: .efficiency, count: eCount) + Array(repeating: .performance, count: pCount)
        }

        return Array(repeating: .standard, count: expectedCount)
    }

    private static func sysctlInt(_ name: String) -> Int {
        var val: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname(name, &val, &size, nil, 0) == 0 {
            return Int(val)
        }
        return 0
    }
}
