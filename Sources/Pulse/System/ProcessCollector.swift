import Darwin
import Foundation

/// Zero-blindspot Top CPU & Physical Memory (`phys_footprint`) sampler matching macOS Activity Monitor.
/// Strictly on-demand: runs ONLY while the popover is open AND the user has switched to a "进程" tab.
final class ProcessCollector {
    private var cachedNames: [Int32: String] = [:]
    private var cachedTopMemory: [ProcessItem] = []
    private var lastMemorySampleUptime: TimeInterval = 0

    func resetBaseline() {
        cachedTopMemory.removeAll(keepingCapacity: false)
        lastMemorySampleUptime = 0
        if cachedNames.count > 128 {
            cachedNames.removeAll(keepingCapacity: false)
        }
    }

    func sample(limit: Int = 5, needCPU: Bool, needMemory: Bool) -> ProcessSnapshot {
        guard needCPU || needMemory else { return ProcessSnapshot() }
        return autoreleasepool {
            let topCPU: [ProcessItem] = needCPU ? sampleTopCPU(limit: limit) : []
            let topMem: [ProcessItem]
            if needMemory {
                let now = ProcessInfo.processInfo.systemUptime
                if !cachedTopMemory.isEmpty && (now - lastMemorySampleUptime) < 3.6 {
                    topMem = cachedTopMemory
                } else {
                    let fresh = sampleTopPhysicalMemory(limit: limit)
                    cachedTopMemory = fresh
                    lastMemorySampleUptime = now
                    topMem = fresh
                }
            } else {
                topMem = []
            }
            return ProcessSnapshot(topCPU: topCPU, topMemory: topMem)
        }
    }

    /// Reads kernel-smoothed %CPU across ALL system/root/hardened processes via `/bin/ps -Aceo pid=,pcpu=,comm= -r` (~14ms).
    private func sampleTopCPU(limit: Int) -> [ProcessItem] {
        guard let output = runCommand("/bin/ps", args: ["-Aceo", "pid=,pcpu=,comm=", "-r"], maxBytes: 8192) else {
            return []
        }
        var result: [ProcessItem] = []
        result.reserveCapacity(limit)

        for rawLine in output.split(whereSeparator: \.isNewline) {
            if result.count >= limit { break }
            let trimmed = rawLine.drop(while: { $0 == " " || $0 == "\t" })
            guard let sp1 = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }),
                  let pid = Int32(trimmed[..<sp1]), pid >= 0 else { continue }

            let afterPID = trimmed[sp1...].drop(while: { $0 == " " || $0 == "\t" })
            guard let sp2 = afterPID.firstIndex(where: { $0 == " " || $0 == "\t" }),
                  let cpu = Double(afterPID[..<sp2]) else { continue }

            let commSlice = afterPID[sp2...].drop(while: { $0 == " " || $0 == "\t" })
            let name = cleanProcessName(String(commSlice), pid: pid)
            cachedNames[pid] = name
            result.append(ProcessItem(id: pid, name: name, cpuPercent: max(0, cpu), memoryBytes: 0))
        }
        return result
    }

    /// Reads true Activity Monitor `phys_footprint` (including compressed & IOKit pages) via `/usr/bin/top`.
    private func sampleTopPhysicalMemory(limit: Int) -> [ProcessItem] {
        let fetchCount = max(limit + 3, 8)
        guard let output = runCommand(
            "/usr/bin/top",
            args: ["-l", "1", "-n", "\(fetchCount)", "-o", "mem", "-stats", "pid,mem"],
            maxBytes: 16384
        ) else {
            return []
        }

        var parsed: [(pid: Int32, bytes: UInt64)] = []
        var seenHeader = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if !seenHeader {
                if line.hasPrefix("PID") && line.contains("MEM") {
                    seenHeader = true
                }
                continue
            }
            if parsed.count >= limit { break }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2,
                  let pid = Int32(parts[0]),
                  let memBytes = Self.parseTopMemoryBytes(parts[1]),
                  memBytes > 0 else { continue }
            parsed.append((pid, memBytes))
        }

        guard !parsed.isEmpty else { return [] }

        let missingPIDs = parsed.map(\.pid).filter { cachedNames[$0] == nil }
        if !missingPIDs.isEmpty {
            let pidCSV = missingPIDs.map(String.init).joined(separator: ",")
            if let psOut = runCommand("/bin/ps", args: ["-p", pidCSV, "-o", "pid=,comm="], maxBytes: 8192) {
                for rawLine in psOut.split(whereSeparator: \.isNewline) {
                    let trimmed = rawLine.drop(while: { $0 == " " || $0 == "\t" })
                    guard let sp = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }),
                          let pid = Int32(trimmed[..<sp]) else { continue }
                    let comm = trimmed[sp...].drop(while: { $0 == " " || $0 == "\t" })
                    if !comm.isEmpty {
                        cachedNames[pid] = cleanProcessName(String(comm), pid: pid)
                    }
                }
            }
        }

        return parsed.prefix(limit).map { entry in
            let name = cachedNames[entry.pid] ?? (entry.pid == 0 ? "kernel_task" : "PID \(entry.pid)")
            return ProcessItem(id: entry.pid, name: name, cpuPercent: 0, memoryBytes: entry.bytes)
        }
    }

    private func cleanProcessName(_ raw: String, pid: Int32) -> String {
        if pid == 0 { return "kernel_task" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "PID \(pid)" }
        if trimmed.hasPrefix("/") {
            return (trimmed as NSString).lastPathComponent
        }
        return trimmed
    }

    private static func parseTopMemoryBytes(_ token: Substring) -> UInt64? {
        var s = token
        while let last = s.last, last == "+" || last == "-" || last == "*" {
            s = s.dropLast()
        }
        guard let unitChar = s.last else { return nil }
        let multiplier: Double
        let numSlice: Substring
        switch unitChar {
        case "B", "b":
            multiplier = 1.0
            numSlice = s.dropLast()
        case "K", "k":
            multiplier = 1024.0
            numSlice = s.dropLast()
        case "M", "m":
            multiplier = 1024.0 * 1024.0
            numSlice = s.dropLast()
        case "G", "g":
            multiplier = 1024.0 * 1024.0 * 1024.0
            numSlice = s.dropLast()
        case "T", "t":
            multiplier = 1024.0 * 1024.0 * 1024.0 * 1024.0
            numSlice = s.dropLast()
        default:
            multiplier = 1.0
            numSlice = s
        }
        guard let val = Double(numSlice), val >= 0 else { return nil }
        return UInt64(val * multiplier)
    }

    private func runCommand(_ launchPath: String, args: [String], maxBytes: Int) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = args
        proc.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let fh = pipe.fileHandleForReading
        let data = (try? fh.read(upToCount: maxBytes)) ?? Data()
        try? fh.close()
        if proc.isRunning {
            proc.terminate()
        }
        proc.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
