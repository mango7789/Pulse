import Foundation
import IOKit

final class BatteryCollector {
    private var service: io_service_t = 0
    private var didLookup = false

    private var cachedSnapshot = BatterySnapshot()
    private var lastDynamicSampleUptime: TimeInterval = 0
    private var lastStaticSampleUptime: TimeInterval = 0

    deinit {
        if service != 0 {
            IOObjectRelease(service)
        }
    }

    private func ensureService() {
        guard !didLookup else { return }
        didLookup = true
        service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    }

    func invalidateCache() {
        lastDynamicSampleUptime = 0
    }

    /// Ultra-light menu bar battery helper.
    func sampleMenuBar() -> (percent: Int, isCharging: Bool, isPluggedIn: Bool)? {
        let snap = sample()
        guard snap.isPresent else { return nil }
        return (snap.percent, snap.isCharging, snap.isPluggedIn)
    }

    /// Reads only lightweight scalar properties on cached `AppleSmartBattery` handle, throttled to every 6s.
    func sample() -> BatterySnapshot {
        ensureService()
        guard service != 0 else { return BatterySnapshot() }

        let now = ProcessInfo.processInfo.systemUptime
        if lastDynamicSampleUptime > 0 && (now - lastDynamicSampleUptime) < 6.0 {
            return cachedSnapshot
        }
        lastDynamicSampleUptime = now

        var snap = cachedSnapshot
        snap.isPresent = boolProp("BatteryInstalled") ?? true

        let curCap = intProp("CurrentCapacity") ?? 0
        let maxCap = intProp("MaxCapacity") ?? 100
        if maxCap > 0 && maxCap != 100 {
            snap.percent = min(100, max(0, Int((Double(curCap) / Double(maxCap) * 100.0).rounded())))
        } else {
            snap.percent = min(100, max(0, curCap))
        }

        snap.isCharging = boolProp("IsCharging") ?? false
        snap.isPluggedIn = boolProp("ExternalConnected") ?? false
        snap.isFullyCharged = boolProp("FullyCharged") ?? false

        if let vMv = doubleProp("Voltage"),
           let aMa = doubleProp("InstantAmperage") ?? doubleProp("Amperage") {
            snap.batteryWatts = abs(vMv * aMa) / 1_000_000.0
        }

        if let mins = intProp("TimeRemaining"), mins > 0 && mins < 6000 {
            snap.timeRemainingMinutes = mins
        } else {
            snap.timeRemainingMinutes = nil
        }

        // AppleSmartBattery reports Temperature in centi-degrees Celsius (e.g. 3120 -> 31.2°C)
        if let rawTemp = doubleProp("Temperature"), rawTemp > 0 {
            let celsius = rawTemp > 100 ? (rawTemp / 100.0) : rawTemp
            if celsius > 5 && celsius < 90 {
                snap.temperatureCelsius = celsius
            }
        }

        // Static health & adapter info only needs refreshing every 60s
        if lastStaticSampleUptime == 0 || (now - lastStaticSampleUptime) >= 60.0 {
            lastStaticSampleUptime = now
            snap.cycleCount = intProp("CycleCount") ?? 0

            let rawMax = doubleProp("NominalChargeCapacity") ?? doubleProp("AppleRawMaxCapacity")
            let designCap = doubleProp("DesignCapacity")
            if let rawMax, let designCap, designCap > 0 {
                snap.healthPercent = min(100, max(1, Int((rawMax / designCap * 100.0).rounded())))
            }

            if let adapter = IORegistryEntryCreateCFProperty(
                service,
                "AdapterDetails" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? [String: Any],
               let watts = (adapter["Watts"] as? NSNumber)?.intValue, watts > 0 {
                snap.adapterWatts = watts
            } else {
                snap.adapterWatts = nil
            }
        }

        cachedSnapshot = snap
        return snap
    }

    private func intProp(_ key: String) -> Int? {
        (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
    }

    private func doubleProp(_ key: String) -> Double? {
        (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.doubleValue
    }

    private func boolProp(_ key: String) -> Bool? {
        guard let val = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        if let b = val as? Bool { return b }
        if let n = val as? NSNumber { return n.intValue != 0 }
        return nil
    }
}
