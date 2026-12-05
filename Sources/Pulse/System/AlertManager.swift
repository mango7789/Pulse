import Foundation
import UserNotifications

/// Lightweight native macOS notification alert manager for high CPU, thermal spike,
/// critical memory pressure, and low battery warnings. Built-in cooldown prevents spam.
final class AlertManager: @unchecked Sendable {
    private var lastAlertUptime: [String: TimeInterval] = [:]
    private var highCPUStreak: Int = 0
    private let cooldownSeconds: TimeInterval = 300 // 5 minutes per alert category
    private var didRequestAuth = false

    func requestAuthorizationIfNeeded() {
        guard !didRequestAuth else { return }
        didRequestAuth = true
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func evaluate(
        cpuPercent: Int,
        cpuCelsius: Double?,
        memoryPressure: MemoryPressureLevel?,
        batteryPercent: Int?,
        batteryPluggedIn: Bool
    ) {
        let now = ProcessInfo.processInfo.systemUptime

        // 1. Sustained High CPU (>= 90% for 5 consecutive ticks)
        if cpuPercent >= 90 {
            highCPUStreak += 1
            if highCPUStreak >= 5 {
                sendIfCooledDown(
                    key: "cpu_high",
                    now: now,
                    title: "CPU 负载过高",
                    body: "当前 CPU 占用持续达到 \(cpuPercent)%，建议点击菜单栏查看 Top 进程。"
                )
            }
        } else {
            highCPUStreak = 0
        }

        // 2. High Temperature (>= 88°C)
        if let temp = cpuCelsius, temp >= 88.0 {
            sendIfCooledDown(
                key: "thermal_high",
                now: now,
                title: "芯片温度偏高",
                body: String(format: "当前核心温度达到 %.0f°C，请注意散热或检查高负载进程。", temp)
            )
        }

        // 3. Critical Memory Pressure
        if memoryPressure == .critical {
            sendIfCooledDown(
                key: "mem_critical",
                now: now,
                title: "内存压力紧张",
                body: "系统内存压力已进入紧张状态，建议清理闲置应用或查看内存占用排行。"
            )
        }

        // 4. Low Battery (<= 20% and unplugged)
        if let bat = batteryPercent, !batteryPluggedIn, bat > 0, bat <= 20 {
            sendIfCooledDown(
                key: "bat_low",
                now: now,
                title: "电池电量偏低",
                body: "当前剩余电量 \(bat)%，建议尽快连接电源适配器。"
            )
        }
    }

    private func sendIfCooledDown(key: String, now: TimeInterval, title: String, body: String) {
        if let last = lastAlertUptime[key], (now - last) < cooldownSeconds {
            return
        }
        lastAlertUptime[key] = now

        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = "SysPulse · \(title)"
        content.body = body
        content.sound = .default

        let req = UNNotificationRequest(
            identifier: "syspulse.\(key).\(Int(now))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}
