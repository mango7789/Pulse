import Foundation

// MARK: - User Preferences Enums

enum MenuBarMetric: String, CaseIterable, Codable, Sendable, Identifiable {
    case cpu = "cpu"
    case memory = "mem"
    case network = "net"
    case power = "pwr"
    case battery = "bat"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cpu: return "CPU 占用"
        case .memory: return "内存占用"
        case .network: return "实时网速"
        case .power: return "功耗与温度"
        case .battery: return "电池电量"
        }
    }
}

enum MenuBarDividerStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    case line = "line"
    case dot = "dot"
    case none = "none"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .line: return "渐隐线"
        case .dot: return "圆点"
        case .none: return "无"
        }
    }
}

enum AppearanceMode: String, CaseIterable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色外观"
        case .dark: return "深色外观"
        }
    }
}

enum RefreshIntervalOption: Double, CaseIterable, Sendable {
    case fast = 1.0
    case normal = 2.0
    case relaxed = 5.0

    var title: String {
        switch self {
        case .fast: return "1 秒（高频）"
        case .normal: return "2 秒（默认）"
        case .relaxed: return "5 秒（省电）"
        }
    }
}

struct MenuBarReading: Equatable, Sendable {
    var metrics: [MenuBarMetric] = [.cpu]
    var showSparkline: Bool = false
    var cpuSparkline: [Double] = []
    var cpuPercent: Int = 0
    var memoryPercent: Int? = nil
    var downloadBytesPerSec: Double? = nil
    var uploadBytesPerSec: Double? = nil
    var systemWatts: Double? = nil
    var cpuCelsius: Int? = nil
    var batteryPercent: Int? = nil
    var batteryCharging: Bool = false
}

// MARK: - CPU Models

enum CPUCoreKind: UInt8, Sendable {
    case efficiency = 0
    case performance = 1
    case standard = 2

    var shortPrefix: String {
        switch self {
        case .efficiency: return "E"
        case .performance: return "P"
        case .standard: return "#"
        }
    }
}

struct CPUHistorySample: Identifiable, Equatable, Sendable {
    let id: Int
    let timestamp: Date
    let userPercent: Double
    let systemPercent: Double

    var totalPercent: Double {
        min(100, max(0, userPercent + systemPercent))
    }
}

struct CPUSnapshot: Sendable {
    var totalPercent: Double = 0
    var userPercent: Double = 0
    var systemPercent: Double = 0
    var idlePercent: Double = 100
    var loadAvg: (Double, Double, Double) = (0, 0, 0)
    var coreCount: Int = 0
    var eCoreCount: Int = 0
    var pCoreCount: Int = 0
    var perCoreUsage: [Double] = []
    var coreKinds: [CPUCoreKind] = []
    var history: [CPUHistorySample] = []

    var peakPercent: Double {
        history.map(\.totalPercent).max() ?? totalPercent
    }

    var avgPercent: Double {
        guard !history.isEmpty else { return totalPercent }
        return history.map(\.totalPercent).reduce(0, +) / Double(history.count)
    }
}

// MARK: - Process Models

struct ProcessItem: Identifiable, Equatable, Sendable {
    let id: Int32
    let name: String
    let cpuPercent: Double
    let memoryBytes: UInt64
}

struct ProcessSnapshot: Sendable {
    var topCPU: [ProcessItem] = []
    var topMemory: [ProcessItem] = []
}

// MARK: - GPU Models

struct GPUSnapshot: Sendable {
    var isAvailable: Bool = false
    var devicePercent: Double = 0
    var rendererPercent: Double = 0
    var tilerPercent: Double = 0
    var inUseMemoryBytes: UInt64 = 0
    var allocMemoryBytes: UInt64 = 0
    var history: [Double] = []
}

// MARK: - Memory Models

enum MemoryPressureLevel: String, Sendable {
    case normal = "正常"
    case warning = "偏高"
    case critical = "紧张"
}

struct MemorySnapshot: Sendable {
    var totalBytes: UInt64 = 0
    var usedBytes: UInt64 = 0
    var appBytes: UInt64 = 0
    var wiredBytes: UInt64 = 0
    var compressedBytes: UInt64 = 0
    var cachedBytes: UInt64 = 0
    var availableBytes: UInt64 = 0
    var swapUsedBytes: UInt64 = 0
    var swapTotalBytes: UInt64 = 0
    var pressure: MemoryPressureLevel = .normal

    var usedPercent: Double {
        guard totalBytes > 0 else { return 0 }
        return min(100, max(0, Double(usedBytes) / Double(totalBytes) * 100))
    }
}

// MARK: - Disk Models

struct ExternalVolume: Identifiable, Sendable {
    let id: String
    let name: String
    let mountPath: String
    let isEjectable: Bool
    let totalBytes: UInt64
    let usedBytes: UInt64
    let availableBytes: UInt64

    var usedPercent: Double {
        guard totalBytes > 0 else { return 0 }
        return min(100, max(0, Double(usedBytes) / Double(totalBytes) * 100))
    }
}

struct DiskSnapshot: Sendable {
    var volumeName: String = "Macintosh HD"
    var totalBytes: UInt64 = 0
    var usedBytes: UInt64 = 0
    var availableBytes: UInt64 = 0
    var readBytesPerSec: Double = 0
    var writeBytesPerSec: Double = 0
    var externalVolumes: [ExternalVolume] = []

    var usedPercent: Double {
        guard totalBytes > 0 else { return 0 }
        return min(100, max(0, Double(usedBytes) / Double(totalBytes) * 100))
    }
}

// MARK: - Thermal & Power Models

struct SensorReading: Identifiable, Sendable {
    let id: String
    let label: String
    let celsius: Double
}

struct FanReading: Identifiable, Sendable {
    let id: Int
    let label: String
    let rpm: Int
}

struct ThermalSnapshot: Sendable {
    var cpuMaxCelsius: Double = 0
    var cpuAvgCelsius: Double = 0
    var systemWatts: Double? = nil
    var dcInWatts: Double? = nil
    var batteryCelsius: Double? = nil
    var sensors: [SensorReading] = []
    var fans: [FanReading] = []
    var isAvailable: Bool = false
}

// MARK: - Network Models

struct NetworkHistorySample: Identifiable, Equatable, Sendable {
    let id: Int
    let timestamp: Date
    let downloadBytesPerSec: Double
    let uploadBytesPerSec: Double
}

struct NetworkSnapshot: Sendable {
    var interfaceName: String = "未连接"
    var localIP: String = "--"
    var publicIP: String? = nil
    var wifiSSID: String? = nil
    var wifiRSSI: Int? = nil
    var wifiTxRateMbps: Double? = nil
    var pingMs: Int? = nil
    var pingReachable: Bool? = nil
    var downloadBytesPerSec: Double = 0
    var uploadBytesPerSec: Double = 0
    var totalDownloadBytes: UInt64 = 0
    var totalUploadBytes: UInt64 = 0
    var history: [NetworkHistorySample] = []

    var peakBytesPerSec: Double {
        let maxHist = history.map { max($0.downloadBytesPerSec, $0.uploadBytesPerSec) }.max() ?? 0
        return max(maxHist, max(downloadBytesPerSec, uploadBytesPerSec))
    }
}

// MARK: - Battery Models

struct BatterySnapshot: Sendable {
    var isPresent: Bool = false
    var percent: Int = 0
    var isCharging: Bool = false
    var isPluggedIn: Bool = false
    var isFullyCharged: Bool = false
    var batteryWatts: Double = 0
    var adapterWatts: Int? = nil
    var healthPercent: Int = 100
    var cycleCount: Int = 0
    var timeRemainingMinutes: Int? = nil
    var temperatureCelsius: Double? = nil
}

// MARK: - Bluetooth Battery Models

struct BluetoothBatteryDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let iconName: String
    let batteryPercent: Int
    let detailText: String?
}

// MARK: - Dashboard Snapshot

struct DashboardSnapshot: Sendable {
    var cpu = CPUSnapshot()
    var gpu = GPUSnapshot()
    var memory = MemorySnapshot()
    var disk = DiskSnapshot()
    var thermal = ThermalSnapshot()
    var network = NetworkSnapshot()
    var battery = BatterySnapshot()
    var processes = ProcessSnapshot()
    var bluetoothDevices: [BluetoothBatteryDevice] = []
    var uptimeText: String = Formatters.uptime()
    var bootTimeText: String = Formatters.bootTimeText()
    var keystrokes = KeystrokeSnapshot()
}

// MARK: - Formatters

enum Formatters {
    static func bytes(_ value: UInt64) -> String {
        let gb = Double(value) / 1_073_741_824.0
        if gb >= 100 {
            return String(format: "%.0f GB", gb)
        } else if gb >= 1 {
            return String(format: "%.1f GB", gb)
        }
        let mb = Double(value) / 1_048_576.0
        return String(format: "%.0f MB", mb)
    }

    static func decimalBytes(_ value: UInt64) -> String {
        // macOS Storage uses decimal GB (1000^3), displayed to 2 decimal places
        let gb = Double(value) / 1_000_000_000.0
        if gb >= 1000 {
            return String(format: "%.2f TB", gb / 1000.0)
        } else if gb >= 1 {
            return String(format: "%.2f GB", gb)
        }
        let mb = Double(value) / 1_000_000.0
        return String(format: "%.2f MB", mb)
    }

    static func speed(_ bytesPerSec: Double) -> String {
        if bytesPerSec >= 1_073_741_824 {
            return String(format: "%.2f GB/s", bytesPerSec / 1_073_741_824.0)
        } else if bytesPerSec >= 1_048_576 {
            let mb = bytesPerSec / 1_048_576.0
            return mb >= 100 ? String(format: "%.0f MB/s", mb) : String(format: "%.1f MB/s", mb)
        } else if bytesPerSec >= 1024 {
            return String(format: "%.0f KB/s", bytesPerSec / 1024.0)
        }
        return "0 KB/s"
    }

    static func compactMenuSpeed(_ bytesPerSec: Double) -> String {
        if bytesPerSec >= 1_048_576 {
            let mb = bytesPerSec / 1_048_576.0
            return mb >= 10 ? String(format: "%.0fM", mb) : String(format: "%.1fM", mb)
        } else if bytesPerSec >= 1024 {
            let kb = bytesPerSec / 1024.0
            return String(format: "%.0fK", kb)
        }
        return "0K"
    }

    static func watts(_ value: Double) -> String {
        if value >= 100 {
            return String(format: "%.0f W", value)
        }
        return String(format: "%.1f W", value)
    }

    static func bootDate() -> Date {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        if sysctl(&mib, 2, &tv, &size, nil, 0) == 0, tv.tv_sec > 0 {
            return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000.0)
        }
        return Date(timeIntervalSinceNow: -ProcessInfo.processInfo.systemUptime)
    }

    static func uptime() -> String {
        let secs = max(0, Int(Date().timeIntervalSince(bootDate())))
        let days = secs / 86400
        let hours = (secs % 86400) / 3600
        let mins = (secs % 3600) / 60
        if days > 0 {
            return "\(days)天 \(hours)小时"
        } else if hours > 0 {
            return "\(hours)小时 \(mins)分"
        }
        return "\(mins)分钟"
    }

    static func bootTimeText() -> String {
        let boot = bootDate()
        let cal = Calendar.current
        let sameYear = cal.component(.year, from: boot) == cal.component(.year, from: Date())
        let fmt = DateFormatter()
        fmt.dateFormat = sameYear ? "MM/dd HH:mm" : "yyyy/MM/dd HH:mm"
        return fmt.string(from: boot)
    }

    static func chipBrand() -> String {
        var size: Int = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return "Apple Silicon" }
        var buf = [UInt8](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        if let nul = buf.firstIndex(of: 0) {
            return String(decoding: buf[..<nul], as: UTF8.self)
        }
        return String(decoding: buf, as: UTF8.self)
    }
}
