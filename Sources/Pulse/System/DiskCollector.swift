import Foundation
import IOKit

final class DiskCollector {
    private var prevReadBytes: UInt64 = 0
    private var prevWriteBytes: UInt64 = 0
    private var prevTime: TimeInterval = 0

    // Cache volume space & external volumes for 20s to avoid expensive DiskArbitration IPC every tick
    private var cachedVolumeName: String = "Macintosh HD"
    private var cachedTotalBytes: UInt64 = 0
    private var cachedUsedBytes: UInt64 = 0
    private var cachedAvailBytes: UInt64 = 0
    private var cachedExternals: [ExternalVolume] = []
    private var lastVolumeQueryUptime: TimeInterval = 0

    func resetRateBaseline() {
        prevTime = 0
    }

    func invalidateVolumeCache() {
        lastVolumeQueryUptime = 0
    }

    func sample() -> DiskSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        if lastVolumeQueryUptime == 0 || (now - lastVolumeQueryUptime) >= 20.0 {
            lastVolumeQueryUptime = now
            refreshVolumeCapacities()
        }

        var snap = DiskSnapshot()
        snap.volumeName = cachedVolumeName
        snap.totalBytes = cachedTotalBytes
        snap.usedBytes = cachedUsedBytes
        snap.availableBytes = cachedAvailBytes
        snap.externalVolumes = cachedExternals

        let (curRead, curWrite) = readIOKitBlockStats()
        if prevTime > 0 {
            let dt = now - prevTime
            if dt > 0.2 {
                let dRead = curRead >= prevReadBytes ? Double(curRead - prevReadBytes) : 0
                let dWrite = curWrite >= prevWriteBytes ? Double(curWrite - prevWriteBytes) : 0
                snap.readBytesPerSec = dRead / dt
                snap.writeBytesPerSec = dWrite / dt
            }
        }
        prevReadBytes = curRead
        prevWriteBytes = curWrite
        prevTime = now

        return snap
    }

    private func refreshVolumeCapacities() {
        let rootURL = URL(fileURLWithPath: "/")
        if let values = try? rootURL.resourceValues(forKeys: [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) {
            if let name = values.volumeName, !name.isEmpty {
                cachedVolumeName = name
            }
            let total = UInt64(max(0, values.volumeTotalCapacity ?? 0))
            let availImportant = values.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) }
            let availBasic = values.volumeAvailableCapacity.map { UInt64(max(0, $0)) }
            let available = availImportant ?? availBasic ?? 0

            cachedTotalBytes = total
            cachedAvailBytes = min(total, available)
            cachedUsedBytes = total > cachedAvailBytes ? (total - cachedAvailBytes) : 0
        }

        cachedExternals = sampleExternalVolumes()
    }

    private func sampleExternalVolumes() -> [ExternalVolume] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeIsBrowsableKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return []
        }

        var externals: [ExternalVolume] = []
        for url in urls {
            let path = url.path
            if path == "/" || path.hasPrefix("/System/Volumes") { continue }
            guard let vals = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if vals.volumeIsBrowsable == false { continue }

            let isInternal = vals.volumeIsInternal ?? true
            let isRemovable = vals.volumeIsRemovable ?? false
            let isEjectable = vals.volumeIsEjectable ?? false
            guard !isInternal || isRemovable || isEjectable else { continue }

            let total = UInt64(max(0, vals.volumeTotalCapacity ?? 0))
            guard total > 0 else { continue }
            let avail = min(total, UInt64(max(0, vals.volumeAvailableCapacity ?? 0)))
            let used = total > avail ? (total - avail) : 0
            let name = vals.volumeName ?? url.lastPathComponent

            externals.append(
                ExternalVolume(
                    id: path,
                    name: name,
                    mountPath: path,
                    isEjectable: isEjectable || isRemovable || !isInternal,
                    totalBytes: total,
                    usedBytes: used,
                    availableBytes: avail
                )
            )
            if externals.count >= 2 { break }
        }
        return externals
    }

    /// Reads ONLY the `Statistics` property per block driver (avoids full dictionary serialization).
    private func readIOKitBlockStats() -> (UInt64, UInt64) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOBlockStorageDriver"),
            &iterator
        ) == KERN_SUCCESS else {
            return (0, 0)
        }
        defer { IOObjectRelease(iterator) }

        var totalRead: UInt64 = 0
        var totalWrite: UInt64 = 0

        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let stats = IORegistryEntryCreateCFProperty(
                service,
                "Statistics" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? [String: Any] {
                if let r = stats["Bytes (Read)"] as? NSNumber {
                    totalRead &+= r.uint64Value
                }
                if let w = stats["Bytes (Write)"] as? NSNumber {
                    totalWrite &+= w.uint64Value
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }

        return (totalRead, totalWrite)
    }
}
