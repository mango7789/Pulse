import Foundation
import IOKit

/// Exact 80-byte AppleSMC kernel struct layout (works on Apple Silicon M1-M4 and Intel).
private struct SMCKeyData {
    var key: UInt32 = 0
    var versMajor: UInt8 = 0
    var versMinor: UInt8 = 0
    var versBuild: UInt8 = 0
    var versReserved: UInt8 = 0
    var versRelease: UInt16 = 0
    var _pad1: UInt16 = 0
    var pVersion: UInt16 = 0
    var pLength: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
    var _pad2: (UInt8, UInt8, UInt8) = (0, 0, 0)
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var _pad3: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    )
}

private struct CachedSensorKey {
    let key: UInt32
    let dataSize: UInt32
    let dataType: UInt32
}

final class ThermalCollector {
    private var conn: io_connect_t = 0
    private var isInitialized = false

    private var pCoreKeys: [CachedSensorKey] = []
    private var eCoreKeys: [CachedSensorKey] = []
    private var gpuKeys: [CachedSensorKey] = []
    private var ssdKeys: [CachedSensorKey] = []
    private var batteryKeys: [CachedSensorKey] = []
    private var fallbackCPUKeys: [CachedSensorKey] = []

    private var systemPowerKey: CachedSensorKey?
    private var dcInPowerKey: CachedSensorKey?
    private var fanActualKeys: [(index: Int, key: CachedSensorKey)] = []

    private lazy var fltType: UInt32 = fourCC("flt ")
    private lazy var sp78Type: UInt32 = fourCC("sp78")
    private lazy var fpe2Type: UInt32 = fourCC("fpe2")

    deinit {
        if conn != 0 {
            IOServiceClose(conn)
        }
    }

    func warmUp() {
        ensureInitialized()
    }

    private func ensureInitialized() {
        guard !isInitialized else { return }
        isInitialized = true

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS, conn != 0 else {
            conn = 0
            return
        }

        // Cache power keys (System Total Power PSTR & DC-In Power PDTR)
        systemPowerKey = lookupKey("PSTR")
        dcInPowerKey = lookupKey("PDTR")

        // Cache fan RPM keys if machine has fans (FNum > 0)
        if let (_, fBytes) = readRawKey("FNum"), let fanCount = fBytes.first, fanCount > 0 {
            for idx in 0..<Int(min(fanCount, 4)) {
                if let fKey = lookupKey("F\(idx)Ac") {
                    fanActualKeys.append((idx, fKey))
                }
            }
        }

        // Fast-path: probe well-known Apple Silicon (M1-M4) & Intel sensor keys directly (~25 lookups, <0.1ms)
        let fastCandidates: [(prefix: String, key: String)] = [
            ("Tp", "Tp01"), ("Tp", "Tp05"), ("Tp", "Tp09"), ("Tp", "Tp0D"),
            ("Tp", "Tp0P"), ("Tp", "Tp0T"), ("Tp", "Tp0b"), ("Tp", "Tp0f"), ("Tp", "Tp0j"),
            ("Te", "Te04"), ("Te", "Te05"), ("Te", "Te09"), ("Te", "Te0L"), ("Te", "Te0P"), ("Te", "Te0S"), ("Te", "Te0T"),
            ("Tg", "Tg04"), ("Tg", "Tg05"), ("Tg", "Tg0D"), ("Tg", "Tg0L"), ("Tg", "Tg0P"), ("Tg", "Tg0T"),
            ("TH", "TH0a"), ("TH", "TH0b"), ("TH", "TH0x"), ("TH", "TH0A"), ("TH", "TH0B"),
            ("TB", "TB0T"), ("TB", "TB1T"), ("TB", "TB2T"),
            ("TC", "TC0P"), ("TC", "TC0E"), ("TC", "TC0F"), ("TC", "TC0D")
        ]

        for cand in fastCandidates {
            guard let cached = lookupTempKey(cand.key),
                  let val = readNumeric(cached), val > 15 && val < 115 else { continue }
            appendCachedTempKey(prefix: cand.prefix, key: cached)
        }

        // Only fall back to full #KEY table scan if fast-path found no CPU sensors at all
        guard pCoreKeys.isEmpty && eCoreKeys.isEmpty && fallbackCPUKeys.isEmpty else { return }

        guard let countBytes = readRawKey("#KEY")?.1, countBytes.count == 4 else { return }
        let totalKeys = (UInt32(countBytes[0]) << 24)
            | (UInt32(countBytes[1]) << 16)
            | (UInt32(countBytes[2]) << 8)
            | UInt32(countBytes[3])

        for idx in 0..<totalKeys {
            var inp = SMCKeyData()
            inp.data8 = 8 // kSMCGetKeyFromIndex
            inp.data32 = idx
            guard let out = callSMC(&inp) else { continue }
            let keyName = fromFourCC(out.key)
            guard keyName.hasPrefix("T") else { continue }

            let prefix = String(keyName.prefix(2))
            guard ["Tp", "Te", "Tg", "TH", "TB", "TC"].contains(prefix) else { continue }

            var infoInp = SMCKeyData()
            infoInp.key = out.key
            infoInp.data8 = 9 // kSMCGetKeyInfo
            guard let info = callSMC(&infoInp),
                  info.dataSize > 0,
                  (info.dataType == fltType || info.dataType == sp78Type) else { continue }

            let cached = CachedSensorKey(key: out.key, dataSize: info.dataSize, dataType: info.dataType)
            guard let val = readNumeric(cached), val > 15 && val < 115 else { continue }
            appendCachedTempKey(prefix: prefix, key: cached)
        }
    }

    private func lookupTempKey(_ keyStr: String) -> CachedSensorKey? {
        guard let k = lookupKey(keyStr),
              (k.dataType == fltType || k.dataType == sp78Type) else { return nil }
        return k
    }

    private func appendCachedTempKey(prefix: String, key: CachedSensorKey) {
        switch prefix {
        case "Tp": pCoreKeys.append(key)
        case "Te": eCoreKeys.append(key)
        case "Tg": gpuKeys.append(key)
        case "TH": ssdKeys.append(key)
        case "TB": batteryKeys.append(key)
        case "TC": fallbackCPUKeys.append(key)
        default: break
        }
    }

    /// Lightweight path for background thermal alert checks (skips power keys, ZERO heap allocations).
    func sampleCPUTempOnly() -> Double? {
        ensureInitialized()
        guard conn != 0 else { return nil }
        let pStat = readGroupStats(pCoreKeys)
        let eStat = readGroupStats(eCoreKeys)
        let totalCount = pStat.count + eStat.count
        if totalCount > 0 {
            return (pStat.sum + eStat.sum) / Double(totalCount)
        }
        let fbStat = readGroupStats(fallbackCPUKeys)
        return fbStat.count > 0 ? (fbStat.sum / Double(fbStat.count)) : nil
    }

    /// Lightweight path for `CPU + Power/Temp` menu bar mode (ZERO heap allocations).
    func sampleMenuBarPowerAndTemp() -> (watts: Double?, cpuCelsius: Int?) {
        ensureInitialized()
        guard conn != 0 else { return (nil, nil) }

        var watts: Double? = nil
        if let pKey = systemPowerKey, let v = readNumeric(pKey), v >= 0 && v < 500 {
            watts = v
        } else if let dKey = dcInPowerKey, let v = readNumeric(dKey), v >= 0 && v < 500 {
            watts = v
        }

        let celsius = sampleCPUTempOnly().map { Int($0.rounded()) }
        return (watts, celsius)
    }

    func sample() -> ThermalSnapshot {
        ensureInitialized()
        guard conn != 0 else { return ThermalSnapshot() }

        var snap = ThermalSnapshot()
        var readings: [SensorReading] = []
        readings.reserveCapacity(4)

        if let pKey = systemPowerKey, let v = readNumeric(pKey), v >= 0 && v < 500 {
            snap.systemWatts = v
        }
        if let dKey = dcInPowerKey, let v = readNumeric(dKey), v >= 0 && v < 500 {
            snap.dcInWatts = v
            if snap.systemWatts == nil {
                snap.systemWatts = v
            }
        }

        if !fanActualKeys.isEmpty {
            var fanReadings: [FanReading] = []
            fanReadings.reserveCapacity(fanActualKeys.count)
            for item in fanActualKeys {
                if let rpmVal = readNumeric(item.key), rpmVal >= 0 && rpmVal < 12000 {
                    let label = fanActualKeys.count > 1 ? "风扇 #\(item.index + 1)" : "散热风扇"
                    fanReadings.append(FanReading(id: item.index, label: label, rpm: Int(rpmVal.rounded())))
                }
            }
            snap.fans = fanReadings
        }

        let pStat = readGroupStats(pCoreKeys)
        let eStat = readGroupStats(eCoreKeys)
        let gStat = readGroupStats(gpuKeys)
        let sStat = readGroupStats(ssdKeys)
        let bStat = readGroupStats(batteryKeys)

        let cpuCount = pStat.count + eStat.count
        if cpuCount > 0 {
            snap.cpuAvgCelsius = (pStat.sum + eStat.sum) / Double(cpuCount)
            snap.cpuMaxCelsius = max(pStat.maxVal, eStat.maxVal)
            snap.isAvailable = true
        } else {
            let fbStat = readGroupStats(fallbackCPUKeys)
            if fbStat.count > 0 {
                snap.cpuAvgCelsius = fbStat.sum / Double(fbStat.count)
                snap.cpuMaxCelsius = fbStat.maxVal
                snap.isAvailable = true
            }
        }

        if pStat.count > 0 {
            readings.append(SensorReading(id: "pcore", label: "CPU 性能核", celsius: pStat.sum / Double(pStat.count)))
        }
        if eStat.count > 0 {
            readings.append(SensorReading(id: "ecore", label: "CPU 能效核", celsius: eStat.sum / Double(eStat.count)))
        }
        if gStat.count > 0 {
            readings.append(SensorReading(id: "gpu", label: "GPU 核心", celsius: gStat.sum / Double(gStat.count)))
        }
        if sStat.count > 0 {
            readings.append(SensorReading(id: "ssd", label: "SSD 储存", celsius: sStat.sum / Double(sStat.count)))
        }
        if bStat.count > 0 {
            snap.batteryCelsius = bStat.sum / Double(bStat.count)
        }

        snap.sensors = readings
        return snap
    }

    private func lookupKey(_ keyStr: String) -> CachedSensorKey? {
        var inp = SMCKeyData()
        inp.key = fourCC(keyStr)
        inp.data8 = 9 // kSMCGetKeyInfo
        guard let info = callSMC(&inp), info.dataSize > 0 else { return nil }
        return CachedSensorKey(key: inp.key, dataSize: info.dataSize, dataType: info.dataType)
    }

    private func readGroupStats(_ keys: [CachedSensorKey]) -> (sum: Double, maxVal: Double, count: Int) {
        var sum = 0.0
        var maxVal = 0.0
        var count = 0
        for k in keys {
            guard let v = readNumeric(k), v > 15 && v < 115 else { continue }
            sum += v
            if v > maxVal { maxVal = v }
            count += 1
        }
        return (sum, maxVal, count)
    }

    private func readNumeric(_ cached: CachedSensorKey) -> Double? {
        var inp = SMCKeyData()
        inp.key = cached.key
        inp.dataSize = cached.dataSize
        inp.data8 = 5 // kSMCReadKey
        guard let out = callSMC(&inp), out.result == 0 else { return nil }
        return withUnsafeBytes(of: out.bytes) { raw -> Double? in
            if cached.dataType == fltType, cached.dataSize == 4, raw.count >= 4 {
                var bits: UInt32 = 0
                _ = withUnsafeMutableBytes(of: &bits) { raw.copyBytes(to: $0, from: 0..<4) }
                return Double(Float(bitPattern: UInt32(littleEndian: bits)))
            } else if cached.dataType == sp78Type, cached.dataSize == 2, raw.count >= 2 {
                let hi = Int16(raw[0]) << 8
                let lo = Int16(raw[1])
                return Double(hi | lo) / 256.0
            } else if cached.dataType == fpe2Type, cached.dataSize == 2, raw.count >= 2 {
                let hi = UInt16(raw[0]) << 8
                let lo = UInt16(raw[1])
                return Double(hi | lo) / 4.0
            }
            return nil
        }
    }

    private func readRawKey(_ keyStr: String) -> (UInt32, [UInt8])? {
        var inp = SMCKeyData()
        inp.key = fourCC(keyStr)
        inp.data8 = 9
        guard let info = callSMC(&inp), info.dataSize > 0 else { return nil }
        inp.dataSize = info.dataSize
        inp.data8 = 5
        guard let out = callSMC(&inp), out.result == 0 else { return nil }
        let bytes = withUnsafeBytes(of: out.bytes) { Array($0.prefix(Int(info.dataSize))) }
        return (info.dataType, bytes)
    }

    private func callSMC(_ input: inout SMCKeyData) -> SMCKeyData? {
        guard conn != 0 else { return nil }
        var output = SMCKeyData()
        var outSize = MemoryLayout<SMCKeyData>.stride
        let kr = IOConnectCallStructMethod(
            conn,
            2,
            &input,
            MemoryLayout<SMCKeyData>.stride,
            &output,
            &outSize
        )
        return kr == KERN_SUCCESS ? output : nil
    }

    private func fourCC(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private func fromFourCC(_ v: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((v >> 24) & 0xff),
            UInt8((v >> 16) & 0xff),
            UInt8((v >> 8) & 0xff),
            UInt8(v & 0xff)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }
}
