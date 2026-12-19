import AppKit
import SwiftUI

// MARK: - Shared Axis Time Formatter

private enum ChartTimeFormat {
    private static let hmsFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func string(_ date: Date) -> String {
        hmsFormatter.string(from: date)
    }

    static func axisLabels(timestamps: [Date], maxPoints: Int, intervalSeconds: Double) -> (start: String, mid: String, end: String) {
        let endDate = timestamps.last ?? Date()
        let span = Double(max(1, maxPoints - 1)) * intervalSeconds
        let startDate: Date
        let midDate: Date

        if timestamps.count >= maxPoints {
            startDate = timestamps[0]
            midDate = timestamps[timestamps.count / 2]
        } else {
            startDate = endDate.addingTimeInterval(-span)
            midDate = endDate.addingTimeInterval(-span * 0.5)
        }
        return (string(startDate), string(midDate), string(endDate))
    }
}

// MARK: - Pulse Family Adaptive Theme Tokens (Light & Dark, Zero Italics, Zero Blur Overhead)

struct PulsePalette: Equatable {
    let isDark: Bool
    let bg: Color
    let surface: Color
    let surface2: Color
    let headerBg: Color
    let border: Color
    let borderStrong: Color
    let text: Color
    let text2: Color
    let text3: Color
    let emerald: Color
    let sky: Color
    let indigo: Color
    let violet: Color
    let amber: Color
    let rose: Color

    static let light = PulsePalette(
        isDark: false,
        bg: Color(red: 0.961, green: 0.969, blue: 0.980),            // #F5F7FA
        surface: Color.white,                                         // #FFFFFF
        surface2: Color(red: 0.945, green: 0.961, blue: 0.976),       // #F1F5F9
        headerBg: Color.white,
        border: Color(red: 0.059, green: 0.090, blue: 0.165).opacity(0.08),
        borderStrong: Color(red: 0.059, green: 0.090, blue: 0.165).opacity(0.16),
        text: Color(red: 0.059, green: 0.090, blue: 0.165),           // #0F172A
        text2: Color(red: 0.278, green: 0.333, blue: 0.412),          // #475569
        text3: Color(red: 0.580, green: 0.639, blue: 0.722),          // #94A3B8
        emerald: Color(red: 0.020, green: 0.588, blue: 0.412),        // #059669
        sky: Color(red: 0.008, green: 0.518, blue: 0.780),            // #0284C7
        indigo: Color(red: 0.310, green: 0.275, blue: 0.898),         // #4F46E5
        violet: Color(red: 0.545, green: 0.361, blue: 0.965),         // #8B5CF6
        amber: Color(red: 0.851, green: 0.467, blue: 0.024),          // #D97706
        rose: Color(red: 0.882, green: 0.114, blue: 0.282)            // #E11D48
    )

    static let dark = PulsePalette(
        isDark: true,
        bg: Color(red: 0.047, green: 0.071, blue: 0.125),             // #0C1220
        surface: Color(red: 0.082, green: 0.118, blue: 0.188),        // #151E30
        surface2: Color(red: 0.122, green: 0.165, blue: 0.235),       // #1F2A3C
        headerBg: Color(red: 0.063, green: 0.094, blue: 0.161),       // #101829
        border: Color.white.opacity(0.08),
        borderStrong: Color.white.opacity(0.18),
        text: Color(red: 0.945, green: 0.961, blue: 0.976),           // #F1F5F9
        text2: Color(red: 0.635, green: 0.698, blue: 0.784),          // #A2B2C8
        text3: Color(red: 0.435, green: 0.498, blue: 0.592),          // #6F7F97
        emerald: Color(red: 0.133, green: 0.773, blue: 0.545),        // #22C58B
        sky: Color(red: 0.220, green: 0.741, blue: 0.973),            // #38BDF8
        indigo: Color(red: 0.506, green: 0.549, blue: 0.973),         // #818CF8
        violet: Color(red: 0.655, green: 0.545, blue: 0.980),         // #A78BFA
        amber: Color(red: 0.961, green: 0.620, blue: 0.043),          // #F59E0B
        rose: Color(red: 0.984, green: 0.369, blue: 0.475)            // #FB5E79
    )

    func percentColor(_ p: Double) -> Color {
        if p >= 85 { return rose }
        if p >= 65 { return amber }
        return sky
    }

    func pressureColor(_ level: MemoryPressureLevel) -> Color {
        switch level {
        case .normal: return emerald
        case .warning: return amber
        case .critical: return rose
        }
    }

    func tempColor(_ c: Double) -> Color {
        if c >= 82 { return rose }
        if c >= 65 { return amber }
        return emerald
    }
}

// MARK: - Root Popover View

struct PopoverView: View {
    @ObservedObject var monitor: SystemMonitor
    @ObservedObject var aiEngine: MonitorEngine
    @ObservedObject private var updateChecker = UpdateChecker.shared
    @Environment(\.colorScheme) private var envColorScheme

    private var effectiveScheme: ColorScheme {
        switch monitor.appearanceMode {
        case .system: return envColorScheme
        case .light: return .light
        case .dark: return .dark
        }
    }

    private var theme: PulsePalette {
        effectiveScheme == .dark ? .dark : .light
    }

    private var aiBadgeColor: Color? {
        if !aiEngine.activeRunningSessions.isEmpty { return theme.emerald }
        return nil
    }

    var body: some View {
        let t = theme
        let snap = monitor.dashboard
        let intervalSec = monitor.refreshInterval.rawValue

        VStack(spacing: 0) {
            HeaderBarSection(
                chipBrand: monitor.chipBrand,
                uptimeText: snap.uptimeText,
                activeTab: $monitor.activeTab,
                aiBadgeColor: aiBadgeColor,
                availableUpdateVersion: updateChecker.availableVersion,
                isPopoverPinned: monitor.isPopoverPinned,
                isSettingsExpanded: monitor.isSettingsExpanded,
                alertsEnabled: monitor.alertsEnabled,
                appearanceMode: monitor.appearanceMode,
                effectiveIsDark: t.isDark,
                theme: t,
                onTogglePin: { monitor.isPopoverPinned.toggle() },
                onToggleSettings: { monitor.isSettingsExpanded.toggle() },
                onToggleAlerts: { monitor.alertsEnabled.toggle() },
                onCycleAppearance: { cycleAppearanceMode() },
                onQuit: { NSApp.terminate(nil) }
            )

            ZStack(alignment: .top) {
                VStack(spacing: 7) {
                    if monitor.activeTab == 0 {
                        // Row 1: CPU (+GPU + E/P Cores / Top Processes) | Memory (+Top Processes)
                        HStack(alignment: .top, spacing: 7) {
                            CPUCardSection(
                                cpu: snap.cpu,
                                gpu: snap.gpu,
                                topProcesses: snap.processes.topCPU,
                                intervalSeconds: intervalSec,
                                theme: t,
                                onOpenActivityMonitor: { monitor.openActivityMonitor() },
                                onProcessTabChanged: { active in monitor.setProcessTabActive(source: "cpu", active: active) }
                            )
                            MemoryCardSection(
                                memory: snap.memory,
                                topProcesses: snap.processes.topMemory,
                                theme: t,
                                onOpenActivityMonitor: { monitor.openActivityMonitor() },
                                onProcessTabChanged: { active in monitor.setProcessTabActive(source: "mem", active: active) }
                            )
                        }
                        .frame(height: 196)

                        // Row 2: Disk (+External Volumes Eject) | Interactive Network (+Wi-Fi + Public IP + Ping)
                        let row2Extra = CGFloat(snap.disk.externalVolumes.count) * 18
                        HStack(alignment: .top, spacing: 7) {
                            DiskCardSection(
                                disk: snap.disk,
                                theme: t,
                                onOpenStorage: { monitor.openStorageSettings() },
                                onEjectVolume: { path in monitor.ejectVolume(path: path) }
                            )
                            NetworkCardSection(
                                network: snap.network,
                                intervalSeconds: intervalSec,
                                theme: t,
                                onOpenNetwork: { monitor.openNetworkSettings() },
                                onRefreshPublicIP: { monitor.refreshPublicIP() }
                            )
                        }
                        .frame(height: 124 + row2Extra)

                        // Row 3: Thermal & SMC Power | Battery (or Desktop GPU)
                        let sensorExtra = CGFloat(max(0, snap.thermal.sensors.count - 4)) * 15
                        let row3Extra = CGFloat(snap.thermal.fans.count) * 16 + sensorExtra
                        HStack(alignment: .top, spacing: 7) {
                            ThermalCardSection(
                                thermal: snap.thermal,
                                theme: t
                            )
                            if snap.battery.isPresent {
                                BatteryCardSection(
                                    battery: snap.battery,
                                    dcInWatts: snap.thermal.dcInWatts,
                                    smcBatteryCelsius: snap.thermal.batteryCelsius,
                                    theme: t,
                                    onOpenBattery: { monitor.openBatterySettings() }
                                )
                            } else {
                                GPUDetailCardSection(
                                    gpu: snap.gpu,
                                    theme: t
                                )
                            }
                        }
                        .frame(height: 126 + row3Extra)

                        if !snap.bluetoothDevices.isEmpty {
                            BluetoothBarSection(
                                devices: snap.bluetoothDevices,
                                theme: t,
                                onOpenBluetooth: { monitor.openBluetoothSettings() }
                            )
                        }

                        SystemFooterBarSection(
                            uptimeText: snap.uptimeText,
                            bootTimeText: snap.bootTimeText,
                            keystrokes: snap.keystrokes,
                            theme: t,
                            onRequestInputPermission: { monitor.requestInputMonitoringPermission() }
                        )
                        .frame(height: 30)
                    } else {
                        AIDashboardView(
                            engine: aiEngine,
                            theme: t
                        )
                    }
                }
                .opacity(monitor.isSettingsExpanded ? 0.18 : 1.0)
                .allowsHitTesting(!monitor.isSettingsExpanded)

                if monitor.isSettingsExpanded {
                    Color.black.opacity(0.001)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            monitor.isSettingsExpanded = false
                        }

                    MenuBarSettingsStrip(monitor: monitor, aiEngine: aiEngine, theme: t)
                        .shadow(color: Color.black.opacity(t.isDark ? 0.35 : 0.10), radius: 12, x: 0, y: 4)
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .topTrailing)))
                }
            }
            .animation(.easeOut(duration: 0.14), value: monitor.isSettingsExpanded)
            .padding(9)
        }
        .frame(width: 486)
        .background(t.bg)
        .preferredColorScheme(monitor.appearanceMode == .system ? nil : effectiveScheme)
    }

    private func cycleAppearanceMode() {
        switch monitor.appearanceMode {
        case .system: monitor.appearanceMode = .dark
        case .dark: monitor.appearanceMode = .light
        case .light: monitor.appearanceMode = .system
        }
    }
}

// MARK: - Isolated Header Section (Matches Actual AppIcon + Aligned Tooltips)

private struct HeaderBarSection: View {
    let chipBrand: String
    let uptimeText: String
    @Binding var activeTab: Int
    let aiBadgeColor: Color?
    let availableUpdateVersion: String?
    let isPopoverPinned: Bool
    let isSettingsExpanded: Bool
    let alertsEnabled: Bool
    let appearanceMode: AppearanceMode
    let effectiveIsDark: Bool
    let theme: PulsePalette
    let onTogglePin: () -> Void
    let onToggleSettings: () -> Void
    let onToggleAlerts: () -> Void
    let onCycleAppearance: () -> Void
    let onQuit: () -> Void

    private var appearanceIconName: String {
        switch appearanceMode {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.stars.fill"
        }
    }

    private var appearanceHint: String {
        switch appearanceMode {
        case .system:
            return "外观：跟随系统（当前\(effectiveIsDark ? "深色" : "浅色")）"
        case .light:
            return "外观：固定浅色"
        case .dark:
            return "外观：固定深色"
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            // Render the exact actual AppIcon of Pulse.app so header icon matches Dock/Finder 1:1
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 24, height: 24)

            HStack(spacing: 6) {
                Text("Pulse")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.text)
                Text(chipBrand)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(theme.sky)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(theme.sky.opacity(0.13), in: Capsule())
            }

            Spacer(minLength: 4)

            // Unified System | AI tab switcher (large hit target + hover/press feedback)
            HStack(spacing: 2) {
                PulseTabButton(
                    title: "系统",
                    isActive: activeTab == 0,
                    badgeColor: nil,
                    accent: theme.sky,
                    theme: theme
                ) { activeTab = 0 }

                PulseTabButton(
                    title: "模型",
                    isActive: activeTab == 1,
                    badgeColor: aiBadgeColor,
                    accent: theme.sky,
                    theme: theme
                ) { activeTab = 1 }
            }
            .padding(2.5)
            .background(theme.surface2, in: Capsule())

            Spacer(minLength: 4)

            HeaderIconButton(
                id: "hdr.pin",
                systemName: isPopoverPinned ? "pin.fill" : "pin",
                tooltip: isPopoverPinned ? "取消钉住" : "钉住面板",
                activeTint: isPopoverPinned ? theme.sky : nil,
                theme: theme,
                action: onTogglePin
            )

            HeaderIconButton(
                id: "hdr.settings",
                systemName: isSettingsExpanded ? "chevron.up" : "slider.horizontal.3",
                tooltip: isSettingsExpanded
                    ? "收起设置"
                    : (availableUpdateVersion.map { "菜单栏设置（发现新版本 v\($0)）" } ?? "菜单栏设置"),
                activeTint: isSettingsExpanded ? theme.sky : nil,
                badgeColor: (!isSettingsExpanded && availableUpdateVersion != nil) ? theme.emerald : nil,
                theme: theme,
                action: onToggleSettings
            )

            HeaderIconButton(
                id: "hdr.alerts",
                systemName: alertsEnabled ? "bell.badge.fill" : "bell",
                tooltip: alertsEnabled ? "高负载/高温告警已开启" : "高负载/高温告警已关闭",
                activeTint: alertsEnabled ? theme.amber : nil,
                theme: theme,
                action: onToggleAlerts
            )

            HeaderIconButton(
                id: "hdr.theme",
                systemName: appearanceIconName,
                tooltip: appearanceHint,
                activeTint: appearanceMode == .system ? nil : theme.sky,
                theme: theme,
                action: onCycleAppearance
            )

            HeaderIconButton(
                id: "hdr.quit",
                systemName: "power",
                tooltip: "退出 Pulse",
                activeTint: nil,
                theme: theme,
                action: onQuit
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(theme.headerBg)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.border)
                .frame(height: 1)
        }
    }
}

// MARK: - Isolated Card 1: CPU (+ GPU + E/P Cores + Interactive Real-Time Chart)

private struct CPUCardSection: View {
    let cpu: CPUSnapshot
    let gpu: GPUSnapshot
    let topProcesses: [ProcessItem]
    let intervalSeconds: Double
    let theme: PulsePalette
    let onOpenActivityMonitor: () -> Void
    let onProcessTabChanged: (Bool) -> Void

    @State private var showProcesses = false
    @State private var isCardHovered = false
    @State private var hoveredSampleIndex: Int? = nil
    @State private var hoveredCoreIndex: Int? = nil

    private var activeSample: CPUHistorySample? {
        guard let idx = hoveredSampleIndex,
              idx >= 0,
              idx < cpu.history.count else { return nil }
        return cpu.history[idx]
    }

    private var displayedTotal: Double {
        activeSample?.totalPercent ?? cpu.totalPercent
    }

    private var displayedUser: Double {
        activeSample?.userPercent ?? cpu.userPercent
    }

    private var displayedSystem: Double {
        activeSample?.systemPercent ?? cpu.systemPercent
    }

    private var displayedCores: [Double] {
        if !cpu.perCoreUsage.isEmpty { return cpu.perCoreUsage }
        let count = max(cpu.coreCount, ProcessInfo.processInfo.processorCount)
        return count > 0 ? Array(repeating: 0, count: count) : []
    }

    var body: some View {
        CardContainer(highlighted: isCardHovered && !showProcesses, theme: theme) {
            HStack(alignment: .center, spacing: 4) {
                Button(action: onOpenActivityMonitor) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        CardTitle(icon: "cpu", title: "CPU", tint: theme.indigo, theme: theme)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(isCardHovered ? theme.sky : theme.text3)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                CardTabToggle(
                    isSecondSelected: $showProcesses,
                    firstTitle: "概览",
                    secondTitle: "进程",
                    accent: theme.sky,
                    theme: theme
                )

                Text(String(format: "%.0f%%", displayedTotal))
                    .font(.system(size: 15.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.percentColor(displayedTotal))
                    .frame(minWidth: 42, alignment: .trailing)
            }

            if showProcesses {
                ProcessRankListView(
                    items: topProcesses,
                    mode: .cpu,
                    accent: theme.sky,
                    theme: theme
                )
            } else {
                HStack {
                    Text(String(format: "均 %.0f%% · 峰 %.0f%%", cpu.avgPercent, cpu.peakPercent))
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(theme.text3)
                    Spacer()
                    Text(String(format: "负载 %.2f", cpu.loadAvg.0))
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(theme.text3)
                }
                .frame(height: 14)

                InteractiveCPUChart(
                    samples: cpu.history,
                    intervalSeconds: intervalSeconds,
                    hoveredIndex: $hoveredSampleIndex,
                    theme: theme
                )
                .frame(height: 66)

                HStack(spacing: 4) {
                    MetricDot(label: "用户", value: String(format: "%.0f%%", displayedUser), color: theme.sky, theme: theme, valueWidth: 28, valueAlignment: .leading)
                    MetricDot(label: "系统", value: String(format: "%.0f%%", displayedSystem), color: theme.amber, theme: theme, valueWidth: 28, valueAlignment: .leading)
                    Spacer(minLength: 0)
                    if gpu.isAvailable {
                        MetricDot(
                            label: "GPU",
                            value: String(format: "%.0f%%", gpu.devicePercent),
                            color: theme.violet,
                            theme: theme,
                            valueWidth: 28,
                            valueAlignment: .trailing
                        )
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active:
                                FloatingTooltip.shared.show(
                                    String(format: "GPU %.0f%% · 活跃显存 %@", gpu.devicePercent, Formatters.bytes(gpu.inUseMemoryBytes)),
                                    ownerID: "cpu.gpu",
                                    isDark: theme.isDark
                                )
                            case .ended:
                                FloatingTooltip.shared.hide(ownerID: "cpu.gpu")
                            }
                        }
                    }
                }
                .frame(height: 14)

                let cores = displayedCores
                if !cores.isEmpty {
                    Rectangle().fill(theme.border).frame(height: 1)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(coreClusterTitle)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(theme.text3)
                            Spacer()
                            if let cIdx = hoveredCoreIndex, cIdx < cores.count {
                                let label = coreDisplayLabel(for: cIdx)
                                let val = cores[cIdx]
                                Text(String(format: "%@ %.0f%%", label, val))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(coreBarColor(index: cIdx, usage: val))
                            }
                        }
                        .frame(height: 13)

                        HStack(alignment: .bottom, spacing: 2.5) {
                            ForEach(Array(cores.enumerated()), id: \.offset) { idx, usage in
                                if shouldInsertClusterDivider(before: idx) {
                                    Rectangle()
                                        .fill(theme.borderStrong)
                                        .frame(width: 1, height: 13)
                                        .padding(.horizontal, 1)
                                }
                                let isHover = hoveredCoreIndex == idx
                                VStack(spacing: 0) {
                                    Spacer(minLength: 0)
                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .fill(coreBarColor(index: idx, usage: usage).opacity(isHover ? 1.0 : 0.85))
                                        .frame(height: max(2, 18.0 * CGFloat(min(100, max(0, usage))) / 100.0))
                                }
                                .frame(maxWidth: .infinity, maxHeight: 18)
                                .background(theme.surface2, in: RoundedRectangle(cornerRadius: 2))
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active:
                                        hoveredCoreIndex = idx
                                        let kindText = coreKindFullLabel(for: idx)
                                        FloatingTooltip.shared.show(
                                            String(format: "%@ %@ · %.1f%%", kindText, coreDisplayLabel(for: idx), usage),
                                            ownerID: "cpu.core.\(idx)",
                                            isDark: theme.isDark
                                        )
                                    case .ended:
                                        if hoveredCoreIndex == idx { hoveredCoreIndex = nil }
                                        FloatingTooltip.shared.hide(ownerID: "cpu.core.\(idx)")
                                    }
                                }
                            }
                        }
                        .frame(height: 18)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .onHover { hovering in
            isCardHovered = hovering
        }
        .onChange(of: showProcesses) { _, newValue in
            onProcessTabChanged(newValue)
        }
    }

    private var coreClusterTitle: String {
        if cpu.eCoreCount > 0 && cpu.pCoreCount > 0 {
            return "\(cpu.eCoreCount)E + \(cpu.pCoreCount)P 核实时"
        }
        return "\(cpu.coreCount) 核实时"
    }

    private func shouldInsertClusterDivider(before index: Int) -> Bool {
        guard index > 0, index < cpu.coreKinds.count else { return false }
        let prev = cpu.coreKinds[index - 1]
        let cur = cpu.coreKinds[index]
        return prev != cur && prev != .standard && cur != .standard
    }

    private func coreDisplayLabel(for index: Int) -> String {
        guard index < cpu.coreKinds.count else { return "#\(index + 1)" }
        let kind = cpu.coreKinds[index]
        if kind == .standard { return "#\(index + 1)" }
        let rank = cpu.coreKinds.prefix(index + 1).filter { $0 == kind }.count
        return "\(kind.shortPrefix)\(rank)"
    }

    private func coreKindFullLabel(for index: Int) -> String {
        guard index < cpu.coreKinds.count else { return "核心" }
        switch cpu.coreKinds[index] {
        case .efficiency: return "能效核"
        case .performance: return "性能核"
        case .standard: return "逻辑核"
        }
    }

    private func coreBarColor(index: Int, usage: Double) -> Color {
        if usage >= 85 { return theme.rose }
        if usage >= 65 { return theme.amber }
        if index < cpu.coreKinds.count, cpu.coreKinds[index] == .efficiency {
            return theme.emerald
        }
        return theme.sky
    }
}

// MARK: - Isolated Card 2: Memory (Clickable -> Activity Monitor)

private struct MemoryCardSection: View {
    let memory: MemorySnapshot
    let topProcesses: [ProcessItem]
    let theme: PulsePalette
    let onOpenActivityMonitor: () -> Void
    let onProcessTabChanged: (Bool) -> Void

    @State private var showProcesses = false
    @State private var isHovered = false

    private var segments: [(Double, Color)] {
        let total = Double(max(1, memory.totalBytes))
        return [
            (Double(memory.appBytes) / total, theme.sky),
            (Double(memory.wiredBytes) / total, theme.violet),
            (Double(memory.compressedBytes) / total, theme.amber)
        ]
    }

    var body: some View {
        CardContainer(highlighted: isHovered && !showProcesses, theme: theme) {
            HStack(alignment: .center, spacing: 4) {
                Button(action: onOpenActivityMonitor) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        CardTitle(icon: "memorychip", title: "内存", tint: theme.violet, theme: theme)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(isHovered ? theme.sky : theme.text3)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                CardTabToggle(
                    isSecondSelected: $showProcesses,
                    firstTitle: "概览",
                    secondTitle: "进程",
                    accent: theme.violet,
                    theme: theme
                )

                Text(String(format: "%.0f%%", memory.usedPercent))
                    .font(.system(size: 15.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.percentColor(memory.usedPercent))
                    .frame(minWidth: 34, alignment: .trailing)
            }

            if showProcesses {
                ProcessRankListView(
                    items: topProcesses,
                    mode: .memory,
                    accent: theme.violet,
                    theme: theme
                )
            } else {
                HStack {
                    Text("\(Formatters.bytes(memory.usedBytes)) / \(Formatters.bytes(memory.totalBytes))")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(theme.text2)
                    Spacer()
                    Text("压力 \(memory.pressure.rawValue)")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(theme.pressureColor(memory.pressure))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(theme.pressureColor(memory.pressure).opacity(0.14), in: Capsule())
                }
                .frame(height: 16)

                SegmentedBar(segments: segments, theme: theme)
                    .frame(height: 7.5)
                    .padding(.vertical, 1.5)

                VStack(spacing: 4.5) {
                    DetailRow(dotColor: theme.sky, label: "应用内存", value: Formatters.bytes(memory.appBytes), theme: theme)
                    DetailRow(dotColor: theme.violet, label: "联动内存", value: Formatters.bytes(memory.wiredBytes), theme: theme)
                    DetailRow(dotColor: theme.amber, label: "已压缩", value: Formatters.bytes(memory.compressedBytes), theme: theme)
                    DetailRow(dotColor: theme.text3, label: "缓存文件", value: Formatters.bytes(memory.cachedBytes), theme: theme)
                    Rectangle().fill(theme.border).frame(height: 1)
                    DetailRow(dotColor: nil, label: "可用内存", value: Formatters.bytes(memory.availableBytes), theme: theme)
                    DetailRow(
                        dotColor: nil,
                        label: "交换空间",
                        value: memory.swapUsedBytes > 0 ? Formatters.bytes(memory.swapUsedBytes) : "未使用",
                        theme: theme
                    )
                }
            }

            Spacer(minLength: 0)
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .onChange(of: showProcesses) { _, newValue in
            onProcessTabChanged(newValue)
        }
    }
}

// MARK: - Isolated Card 3: Disk (2-Decimal Precision + Clickable -> Storage Settings)

private struct DiskCardSection: View {
    let disk: DiskSnapshot
    let theme: PulsePalette
    let onOpenStorage: () -> Void
    let onEjectVolume: (String) -> Void

    @State private var isHovered = false

    var body: some View {
        CardContainer(highlighted: isHovered, theme: theme) {
            Button(action: onOpenStorage) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    CardTitle(icon: "internaldrive", title: "磁盘", tint: theme.amber, theme: theme)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(isHovered ? theme.sky : theme.text3)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(Formatters.decimalBytes(disk.availableBytes))
                    .font(.system(size: 16.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.text)
                Text("可用")
                    .font(.system(size: 10.5))
                    .foregroundStyle(theme.text3)
                Spacer()
                Text(String(format: "%.2f%%", disk.usedPercent))
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.percentColor(disk.usedPercent))
            }

            ProgressBar(
                ratio: disk.usedPercent / 100.0,
                tint: theme.percentColor(disk.usedPercent),
                theme: theme
            )
            .frame(height: 6.5)

            VStack(spacing: 4.5) {
                DetailRow(
                    dotColor: nil,
                    label: disk.volumeName,
                    value: "\(Formatters.decimalBytes(disk.usedBytes)) / \(Formatters.decimalBytes(disk.totalBytes))",
                    theme: theme
                )

                ForEach(disk.externalVolumes) { ext in
                    HStack(spacing: 4) {
                        Image(systemName: "externaldrive")
                            .font(.system(size: 9.5))
                            .foregroundStyle(theme.emerald)
                        Text(ext.name)
                            .font(.system(size: 10))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(theme.text2)
                        Spacer(minLength: 4)
                        Text("余 \(Formatters.decimalBytes(ext.availableBytes))")
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(theme.text)
                        if ext.isEjectable {
                            Button(action: { onEjectVolume(ext.mountPath) }) {
                                Image(systemName: "eject.fill")
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(theme.text3)
                                    .padding(3)
                                    .background(theme.surface2, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help("安全推出 \(ext.name)")
                        }
                    }
                }

                Rectangle()
                    .fill(theme.border)
                    .frame(height: 1)
                    .padding(.vertical, 2.5)

                HStack(spacing: 6) {
                    Text("I/O")
                        .font(.system(size: 10))
                        .foregroundStyle(theme.text2)
                        .fixedSize()
                    Spacer(minLength: 4)
                    HStack(spacing: 8) {
                        HStack(spacing: 3) {
                            Text("读")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(theme.text3)
                                .fixedSize()
                            Text(Formatters.speed(disk.readBytesPerSec))
                                .font(.system(size: 10.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(theme.text)
                                .lineLimit(1)
                                .minimumScaleFactor(0.88)
                                .frame(width: 58, alignment: .trailing)
                        }

                        HStack(spacing: 3) {
                            Text("写")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(theme.text3)
                                .fixedSize()
                            Text(Formatters.speed(disk.writeBytesPerSec))
                                .font(.system(size: 10.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(theme.text)
                                .lineLimit(1)
                                .minimumScaleFactor(0.88)
                                .frame(width: 58, alignment: .trailing)
                        }
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Isolated Card 4: Thermal & Power

private struct ThermalCardSection: View {
    let thermal: ThermalSnapshot
    let theme: PulsePalette

    var body: some View {
        CardContainer(theme: theme) {
            HStack(alignment: .firstTextBaseline) {
                CardTitle(icon: "thermometer.medium", title: "温度与功耗", tint: theme.rose, theme: theme)
                Spacer()
                if thermal.isAvailable {
                    Text(String(format: "%.1f°C", thermal.cpuAvgCelsius))
                        .font(.system(size: 16.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(theme.tempColor(thermal.cpuAvgCelsius))
                } else {
                    Text("读取中")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.text3)
                }
            }

            HStack {
                if thermal.isAvailable {
                    Text(String(format: "峰值 %.0f°C", thermal.cpuMaxCelsius))
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(theme.text3)
                } else {
                    Text("AppleSMC")
                        .font(.system(size: 10))
                        .foregroundStyle(theme.text3)
                }
                Spacer()
                if let watts = thermal.systemWatts {
                    let powerTint: Color = watts >= 35 ? theme.rose : (watts >= 18 ? theme.amber : theme.sky)
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 8.5, weight: .bold))
                        Text("整机 \(Formatters.watts(watts))")
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(powerTint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(powerTint.opacity(0.13), in: Capsule())
                }
            }
            .frame(height: 16)

            VStack(spacing: 4) {
                ForEach(thermal.fans) { fan in
                    HStack(spacing: 4) {
                        Image(systemName: "fanblades")
                            .font(.system(size: 9.5))
                            .foregroundStyle(theme.sky)
                        Text(fan.label)
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.text2)
                        Spacer()
                        Text(fan.rpm > 0 ? "\(fan.rpm) RPM" : "停转")
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(fan.rpm > 0 ? theme.text : theme.text3)
                    }
                }

                ForEach(thermal.sensors) { sensor in
                    HStack {
                        Text(sensor.label)
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.text2)
                        Spacer()
                        Text(String(format: "%.1f°C", sensor.celsius))
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(theme.tempColor(sensor.celsius))
                    }
                }
            }

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Isolated Card 5: Interactive Live Network Card

private struct NetworkCardSection: View {
    let network: NetworkSnapshot
    let intervalSeconds: Double
    let theme: PulsePalette
    let onOpenNetwork: () -> Void
    let onRefreshPublicIP: () -> Void

    @State private var didCopyIP = false
    @State private var showPublicIP = false
    @State private var isCardHovered = false
    @State private var isIPHovered = false
    @State private var hoveredSampleIndex: Int? = nil

    private var activeSample: NetworkHistorySample? {
        guard let idx = hoveredSampleIndex,
              idx >= 0,
              idx < network.history.count else { return nil }
        return network.history[idx]
    }

    private var displayedDown: Double {
        activeSample?.downloadBytesPerSec ?? network.downloadBytesPerSec
    }

    private var displayedUp: Double {
        activeSample?.uploadBytesPerSec ?? network.uploadBytesPerSec
    }

    private var displayedIP: String {
        if showPublicIP {
            return network.publicIP ?? "获取中..."
        }
        return network.localIP
    }

    private var pingColor: Color {
        guard let ok = network.pingReachable else { return theme.text3 }
        guard ok, let ms = network.pingMs else { return theme.rose }
        if ms >= 150 { return theme.amber }
        return theme.emerald
    }

    private var ipTooltipText: String {
        var lines: [String] = []
        if let ssid = network.wifiSSID, !ssid.isEmpty {
            var wifiPart = "Wi-Fi: \(ssid)"
            if let rssi = network.wifiRSSI { wifiPart += " (\(rssi) dBm)" }
            if let tx = network.wifiTxRateMbps { wifiPart += String(format: " · %.0f Mbps", tx) }
            lines.append(wifiPart)
        } else {
            lines.append(network.interfaceName)
        }
        lines.append("内网 \(network.localIP) · 公网 \(network.publicIP ?? "--")")
        lines.append("点击复制当前 IP")
        return lines.joined(separator: " | ")
    }

    var body: some View {
        CardContainer(highlighted: isCardHovered, theme: theme) {
            HStack(alignment: .center, spacing: 3) {
                Button(action: onOpenNetwork) {
                    HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                        CardTitle(icon: "network", title: "网络", tint: theme.sky, theme: theme)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(isCardHovered ? theme.sky : theme.text3)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // Connectivity ping pill
                if let ok = network.pingReachable {
                    HStack(spacing: 2.5) {
                        Circle()
                            .fill(pingColor)
                            .frame(width: 4.5, height: 4.5)
                        Text(ok ? "\(network.pingMs ?? 0)ms" : "离线")
                            .font(.system(size: 8.2, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(pingColor)
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1.5)
                    .background(pingColor.opacity(0.12), in: Capsule())
                }

                Spacer(minLength: 1)

                HStack(spacing: 2.5) {
                    Button(action: copyActiveIP) {
                        HStack(spacing: 2.5) {
                            Text(didCopyIP ? "已复制" : displayedIP)
                                .font(.system(size: 8.6, weight: .medium))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.78)
                            Image(systemName: didCopyIP ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 7.5, weight: .semibold))
                        }
                        .foregroundStyle(didCopyIP ? theme.emerald : (isIPHovered ? theme.sky : theme.text2))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 2)
                        .background(theme.surface2, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .layoutPriority(1)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active:
                            isIPHovered = true
                            if !didCopyIP {
                                FloatingTooltip.shared.show(
                                    ipTooltipText,
                                    ownerID: "net.ip",
                                    isDark: theme.isDark
                                )
                            }
                        case .ended:
                            isIPHovered = false
                            FloatingTooltip.shared.hide(ownerID: "net.ip")
                        }
                    }

                    Button(action: toggleIPMode) {
                        Text(showPublicIP ? "公" : "内")
                            .font(.system(size: 8.2, weight: .semibold))
                            .foregroundStyle(showPublicIP ? theme.sky : theme.text3)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(showPublicIP ? theme.sky.opacity(0.14) : theme.surface2, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(showPublicIP ? "当前显示公网 IP · 点击切回内网 IP" : "当前显示内网 IP · 点击查看公网 IP")
                }
            }
            .frame(height: 18)

            // Dual-color inline Download / Upload rates
            HStack(spacing: 10) {
                HStack(spacing: 2.5) {
                    Text("↓")
                        .font(.system(size: 10.5, weight: .bold))
                    Text(Formatters.speed(displayedDown))
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .foregroundStyle(theme.sky)
                .frame(minWidth: 76, alignment: .leading)

                HStack(spacing: 2.5) {
                    Text("↑")
                        .font(.system(size: 10.5, weight: .bold))
                    Text(Formatters.speed(displayedUp))
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(theme.violet)

                Spacer(minLength: 0)
            }
            .frame(height: 18)

            InteractiveNetworkChart(
                samples: network.history,
                intervalSeconds: intervalSeconds,
                hoveredIndex: $hoveredSampleIndex,
                theme: theme
            )
            .frame(height: 56)

            Spacer(minLength: 0)
        }
        .onHover { hovering in
            isCardHovered = hovering
        }
    }

    private func toggleIPMode() {
        showPublicIP.toggle()
        if showPublicIP && network.publicIP == nil {
            onRefreshPublicIP()
        }
    }

    private func copyActiveIP() {
        let ip = displayedIP
        guard ip != "--", !ip.isEmpty, ip != "获取中..." else {
            if showPublicIP { onRefreshPublicIP() }
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip, forType: .string)
        didCopyIP = true
        FloatingTooltip.shared.hide(ownerID: "net.ip")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            didCopyIP = false
        }
    }
}

// MARK: - Isolated Card 6A: Battery & Power (Clickable -> Battery Settings)

private struct BatteryCardSection: View {
    let battery: BatterySnapshot
    let dcInWatts: Double?
    let smcBatteryCelsius: Double?
    let theme: PulsePalette
    let onOpenBattery: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpenBattery) {
            CardContainer(highlighted: isHovered, theme: theme) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    CardTitle(icon: symbolName, title: "电池与电源", tint: theme.emerald, theme: theme)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(isHovered ? theme.sky : theme.text3)
                    Spacer()
                    Text("\(battery.percent)%")
                        .font(.system(size: 16.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(tintColor)
                }

                HStack {
                    Text(statusText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.text2)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(powerDetailText)
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(
                            battery.isPluggedIn
                                ? theme.emerald
                                : (battery.batteryWatts >= 15 ? theme.amber : theme.text2)
                        )
                }

                ProgressBar(
                    ratio: Double(battery.percent) / 100.0,
                    tint: tintColor,
                    theme: theme
                )
                .frame(height: 6.5)

                Rectangle().fill(theme.border).frame(height: 1)

                VStack(spacing: 4.5) {
                    DetailRow(
                        dotColor: nil,
                        label: "最大容量健康度",
                        value: "\(battery.healthPercent)%",
                        theme: theme
                    )
                    DetailRow(
                        dotColor: nil,
                        label: "循环计数",
                        value: "\(battery.cycleCount) 次",
                        theme: theme
                    )
                    if let temp = battery.temperatureCelsius ?? smcBatteryCelsius {
                        HStack {
                            Text("电池温度")
                                .font(.system(size: 10.5))
                                .foregroundStyle(theme.text2)
                            Spacer()
                            Text(String(format: "%.1f°C", temp))
                                .font(.system(size: 10.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(theme.tempColor(temp))
                        }
                    }
                }

                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    private var symbolName: String {
        if battery.isCharging || battery.isPluggedIn { return "battery.100percent.bolt" }
        if battery.percent >= 85 { return "battery.100percent" }
        if battery.percent >= 45 { return "battery.50percent" }
        return "battery.25percent"
    }

    private var tintColor: Color {
        if battery.isCharging || battery.isPluggedIn { return theme.emerald }
        if battery.percent <= 20 { return theme.rose }
        if battery.percent <= 35 { return theme.amber }
        return theme.emerald
    }

    private var statusText: String {
        if battery.isCharging {
            if let w = battery.adapterWatts { return "正在充电 · \(w)W 电源" }
            return "正在充电"
        }
        if battery.isPluggedIn {
            if let w = battery.adapterWatts { return "外接供电 · \(w)W 适配器" }
            return "外接电源已充满"
        }
        if let mins = battery.timeRemainingMinutes {
            let h = mins / 60
            let m = mins % 60
            return h > 0 ? "电池供电 · 余 \(h)h \(m)m" : "电池供电 · 余 \(m)m"
        }
        return "电池放电中"
    }

    private var powerDetailText: String {
        let bw = battery.batteryWatts
        if battery.isCharging && bw > 0.2 { return "+" + Formatters.watts(bw) }
        if !battery.isPluggedIn && bw > 0.2 { return "-" + Formatters.watts(bw) }
        if let dcIn = dcInWatts, dcIn > 0.1 { return Formatters.watts(dcIn) }
        return "旁路直供"
    }
}

// MARK: - Isolated Card 6B: Dedicated GPU Detail Card (Desktop Macs)

private struct GPUDetailCardSection: View {
    let gpu: GPUSnapshot
    let theme: PulsePalette

    var body: some View {
        CardContainer(theme: theme) {
            HStack(alignment: .firstTextBaseline) {
                CardTitle(icon: "sparkles.tv", title: "GPU 图形引擎", tint: theme.violet, theme: theme)
                Spacer()
                Text(String(format: "%.0f%%", gpu.devicePercent))
                    .font(.system(size: 16.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.percentColor(gpu.devicePercent))
            }

            ProgressBar(
                ratio: gpu.devicePercent / 100.0,
                tint: theme.percentColor(gpu.devicePercent),
                theme: theme
            )
            .frame(height: 6.5)

            CompactTrendSparkline(
                values: gpu.history,
                color: theme.violet,
                theme: theme
            )
            .frame(height: 16)

            VStack(spacing: 4.5) {
                DetailRow(
                    dotColor: theme.violet,
                    label: "渲染器 · 分块",
                    value: String(format: "%.0f%% / %.0f%%", gpu.rendererPercent, gpu.tilerPercent),
                    theme: theme
                )
                Rectangle().fill(theme.border).frame(height: 1)
                DetailRow(
                    dotColor: nil,
                    label: "活跃显存",
                    value: Formatters.bytes(gpu.inUseMemoryBytes),
                    theme: theme
                )
                DetailRow(
                    dotColor: nil,
                    label: "已分配显存",
                    value: Formatters.bytes(gpu.allocMemoryBytes),
                    theme: theme
                )
            }

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Interactive CPU Chart (Real Clock Axis + Top-Right Value Tooltip)

private struct InteractiveCPUChart: View {
    let samples: [CPUHistorySample]
    let intervalSeconds: Double
    @Binding var hoveredIndex: Int?
    let theme: PulsePalette

    private let maxPoints = 60

    var body: some View {
        let axis = ChartTimeFormat.axisLabels(
            timestamps: samples.map(\.timestamp),
            maxPoints: maxPoints,
            intervalSeconds: intervalSeconds
        )

        VStack(spacing: 2) {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let chartW = max(1, w - 22)
                let count = samples.count

                ZStack(alignment: .topLeading) {
                    EquatableView(
                        content: StaticCPUChartSeries(
                            samples: samples,
                            chartW: chartW,
                            height: h,
                            theme: theme
                        )
                    )

                    if count >= 2, let idx = hoveredIndex, idx >= 0, idx < count {
                        let slotCount = max(count - 1, maxPoints - 1)
                        let step = chartW / CGFloat(slotCount)
                        let startOffset = CGFloat(slotCount - (count - 1)) * step
                        let s = samples[idx]
                        let x = startOffset + CGFloat(idx) * step
                        let yTotal = h - h * CGFloat(s.totalPercent / 100.0)
                        let ySys = h - h * CGFloat(min(100, max(0, s.systemPercent)) / 100.0)

                        Path { p in
                            p.move(to: CGPoint(x: x, y: 0))
                            p.addLine(to: CGPoint(x: x, y: h))
                        }
                        .stroke(theme.text3.opacity(0.6), lineWidth: 1)

                        Circle()
                            .fill(theme.sky)
                            .overlay(Circle().stroke(theme.surface, lineWidth: 1.3))
                            .frame(width: 6.5, height: 6.5)
                            .position(x: x, y: yTotal)

                        Circle()
                            .fill(theme.amber)
                            .overlay(Circle().stroke(theme.surface, lineWidth: 1))
                            .frame(width: 5, height: 5)
                            .position(x: x, y: ySys)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        guard count >= 2, loc.x >= 0, loc.x <= chartW else {
                            if hoveredIndex != nil { hoveredIndex = nil }
                            FloatingTooltip.shared.hide(ownerID: "cpu.chart")
                            return
                        }
                        let slotCount = max(count - 1, maxPoints - 1)
                        let step = chartW / CGFloat(slotCount)
                        let startOffset = CGFloat(slotCount - (count - 1)) * step
                        let rawIdx = Int(((loc.x - startOffset) / step).rounded())
                        if rawIdx >= 0 && rawIdx < count {
                            if hoveredIndex != rawIdx { hoveredIndex = rawIdx }
                            let s = samples[rawIdx]
                            let tip = String(
                                format: "%@ · 总 %.1f%%（用 %.0f%% / 系 %.0f%%）",
                                ChartTimeFormat.string(s.timestamp),
                                s.totalPercent,
                                s.userPercent,
                                s.systemPercent
                            )
                            FloatingTooltip.shared.show(tip, ownerID: "cpu.chart", isDark: theme.isDark)
                        } else {
                            if hoveredIndex != nil { hoveredIndex = nil }
                            FloatingTooltip.shared.hide(ownerID: "cpu.chart")
                        }
                    case .ended:
                        if hoveredIndex != nil { hoveredIndex = nil }
                        FloatingTooltip.shared.hide(ownerID: "cpu.chart")
                    }
                }
            }

            HStack {
                Text(axis.start)
                Spacer()
                Text(axis.mid)
                Spacer()
                Text(axis.end)
            }
            .font(.system(size: 8))
            .monospacedDigit()
            .foregroundStyle(theme.text3)
            .padding(.trailing, 22)
        }
    }
}

private struct StaticCPUChartSeries: View, Equatable {
    let samples: [CPUHistorySample]
    let chartW: CGFloat
    let height: CGFloat
    let theme: PulsePalette

    private let maxPoints = 60

    var body: some View {
        Canvas { ctx, size in
            let h = size.height
            let w = chartW

            for frac in [0.0, 0.5, 1.0] {
                let y = h * CGFloat(1.0 - frac)
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: w, y: y))
                ctx.stroke(
                    grid,
                    with: .color(theme.border),
                    style: StrokeStyle(lineWidth: 0.8, dash: frac == 0 ? [] : [3, 3])
                )

                let label = Text("\(Int(frac * 100))")
                    .font(.system(size: 8).monospacedDigit())
                    .foregroundStyle(theme.text3)
                ctx.draw(label, at: CGPoint(x: w + 12, y: min(h - 4, max(4, y))))
            }

            let count = samples.count
            guard count >= 2 else { return }

            let slotCount = max(count - 1, maxPoints - 1)
            let step = w / CGFloat(slotCount)
            let startOffset = CGFloat(slotCount - (count - 1)) * step

            var totalLine = Path()
            var sysLine = Path()

            for (i, s) in samples.enumerated() {
                let x = startOffset + CGFloat(i) * step
                let yTotal = h - h * CGFloat(s.totalPercent / 100.0)
                let ySys = h - h * CGFloat(min(100, max(0, s.systemPercent)) / 100.0)
                if i == 0 {
                    totalLine.move(to: CGPoint(x: x, y: yTotal))
                    sysLine.move(to: CGPoint(x: x, y: ySys))
                } else {
                    totalLine.addLine(to: CGPoint(x: x, y: yTotal))
                    sysLine.addLine(to: CGPoint(x: x, y: ySys))
                }
            }

            let endX = startOffset + CGFloat(count - 1) * step

            var totalArea = totalLine
            totalArea.addLine(to: CGPoint(x: endX, y: h))
            totalArea.addLine(to: CGPoint(x: startOffset, y: h))
            totalArea.closeSubpath()
            ctx.fill(
                totalArea,
                with: .linearGradient(
                    Gradient(colors: [theme.sky.opacity(0.24), theme.sky.opacity(0.02)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: h)
                )
            )

            var sysArea = sysLine
            sysArea.addLine(to: CGPoint(x: endX, y: h))
            sysArea.addLine(to: CGPoint(x: startOffset, y: h))
            sysArea.closeSubpath()
            ctx.fill(
                sysArea,
                with: .linearGradient(
                    Gradient(colors: [theme.amber.opacity(0.34), theme.amber.opacity(0.04)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: h)
                )
            )

            ctx.stroke(totalLine, with: .color(theme.sky), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            ctx.stroke(sysLine, with: .color(theme.amber.opacity(0.9)), style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
        }
    }
}

// MARK: - Interactive Network Chart (Real Clock Axis + Hover Cursor + Top-Right Speed Tooltip)

private struct InteractiveNetworkChart: View {
    let samples: [NetworkHistorySample]
    let intervalSeconds: Double
    @Binding var hoveredIndex: Int?
    let theme: PulsePalette

    private let maxPoints = 40

    var body: some View {
        let axis = ChartTimeFormat.axisLabels(
            timestamps: samples.map(\.timestamp),
            maxPoints: maxPoints,
            intervalSeconds: intervalSeconds
        )
        let rawPeak = samples.map { max($0.downloadBytesPerSec, $0.uploadBytesPerSec) }.max() ?? 0
        let scaleMax = max(16_384.0, rawPeak * 1.12)

        VStack(spacing: 2) {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let count = samples.count

                ZStack(alignment: .topLeading) {
                    EquatableView(content: StaticNetworkSparkline(samples: samples, theme: theme))

                    if count >= 2, let idx = hoveredIndex, idx >= 0, idx < count {
                        let slotCount = max(count - 1, maxPoints - 1)
                        let step = w / CGFloat(slotCount)
                        let startOffset = CGFloat(slotCount - (count - 1)) * step
                        let s = samples[idx]
                        let x = startOffset + CGFloat(idx) * step
                        let rDown = min(1.0, max(0.0, s.downloadBytesPerSec / scaleMax))
                        let rUp = min(1.0, max(0.0, s.uploadBytesPerSec / scaleMax))
                        let yDown = h - (h - 3) * CGFloat(rDown) - 1
                        let yUp = h - (h - 3) * CGFloat(rUp) - 1

                        Path { p in
                            p.move(to: CGPoint(x: x, y: 0))
                            p.addLine(to: CGPoint(x: x, y: h))
                        }
                        .stroke(theme.text3.opacity(0.65), lineWidth: 1)

                        Circle()
                            .fill(theme.sky)
                            .overlay(Circle().stroke(theme.surface, lineWidth: 1.2))
                            .frame(width: 5.5, height: 5.5)
                            .position(x: x, y: yDown)

                        Circle()
                            .fill(theme.violet)
                            .overlay(Circle().stroke(theme.surface, lineWidth: 1.1))
                            .frame(width: 5.0, height: 5.0)
                            .position(x: x, y: yUp)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        guard count >= 2, loc.x >= 0, loc.x <= w else {
                            if hoveredIndex != nil { hoveredIndex = nil }
                            FloatingTooltip.shared.hide(ownerID: "net.chart")
                            return
                        }
                        let slotCount = max(count - 1, maxPoints - 1)
                        let step = w / CGFloat(slotCount)
                        let startOffset = CGFloat(slotCount - (count - 1)) * step
                        let rawIdx = Int(((loc.x - startOffset) / step).rounded())
                        if rawIdx >= 0 && rawIdx < count {
                            if hoveredIndex != rawIdx { hoveredIndex = rawIdx }
                            let s = samples[rawIdx]
                            let tip = "\(ChartTimeFormat.string(s.timestamp)) · ↓ \(Formatters.speed(s.downloadBytesPerSec))  ↑ \(Formatters.speed(s.uploadBytesPerSec))"
                            FloatingTooltip.shared.show(tip, ownerID: "net.chart", isDark: theme.isDark)
                        } else {
                            if hoveredIndex != nil { hoveredIndex = nil }
                            FloatingTooltip.shared.hide(ownerID: "net.chart")
                        }
                    case .ended:
                        if hoveredIndex != nil { hoveredIndex = nil }
                        FloatingTooltip.shared.hide(ownerID: "net.chart")
                    }
                }
            }

            HStack {
                Text(axis.start)
                Spacer()
                Text(axis.mid)
                Spacer()
                Text(axis.end)
            }
            .font(.system(size: 7.5))
            .monospacedDigit()
            .foregroundStyle(theme.text3)
        }
    }
}

private struct StaticNetworkSparkline: View, Equatable {
    let samples: [NetworkHistorySample]
    let theme: PulsePalette

    private let maxPoints = 40

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let bgRect = Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerRadius: 4)
            ctx.fill(bgRect, with: .color(theme.surface2.opacity(0.65)))

            let count = samples.count
            guard count >= 2 else { return }

            let rawPeak = samples.map { max($0.downloadBytesPerSec, $0.uploadBytesPerSec) }.max() ?? 0
            let scaleMax = max(16_384.0, rawPeak * 1.12)
            let slotCount = max(count - 1, maxPoints - 1)
            let step = w / CGFloat(slotCount)
            let startOffset = CGFloat(slotCount - (count - 1)) * step

            var downLine = Path()
            var upLine = Path()

            for (i, s) in samples.enumerated() {
                let x = startOffset + CGFloat(i) * step
                let rDown = min(1.0, max(0.0, s.downloadBytesPerSec / scaleMax))
                let rUp = min(1.0, max(0.0, s.uploadBytesPerSec / scaleMax))
                let yDown = h - (h - 3) * CGFloat(rDown) - 1
                let yUp = h - (h - 3) * CGFloat(rUp) - 1
                if i == 0 {
                    downLine.move(to: CGPoint(x: x, y: yDown))
                    upLine.move(to: CGPoint(x: x, y: yUp))
                } else {
                    downLine.addLine(to: CGPoint(x: x, y: yDown))
                    upLine.addLine(to: CGPoint(x: x, y: yUp))
                }
            }

            var downArea = downLine
            downArea.addLine(to: CGPoint(x: startOffset + CGFloat(count - 1) * step, y: h))
            downArea.addLine(to: CGPoint(x: startOffset, y: h))
            downArea.closeSubpath()

            ctx.fill(downArea, with: .color(theme.sky.opacity(0.20)))
            ctx.stroke(downLine, with: .color(theme.sky), style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
            ctx.stroke(upLine, with: .color(theme.violet.opacity(0.92)), style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round))
        }
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

// MARK: - Lightweight Reusable Primitives

private struct HeaderIconButton: View {
    let id: String
    let systemName: String
    let tooltip: String
    let activeTint: Color?
    var badgeColor: Color? = nil
    let theme: PulsePalette
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button {
            action()
            DispatchQueue.main.async {
                if isHovered {
                    FloatingTooltip.shared.show(
                        tooltip,
                        ownerID: id,
                        isDark: theme.isDark,
                        placement: .belowCursorCentered
                    )
                }
            }
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(activeTint ?? (isHovered ? theme.text : theme.text2))
                .frame(width: 24, height: 24)
                .background(
                    activeTint != nil
                        ? activeTint!.opacity(0.16)
                        : (isHovered ? theme.surface2 : Color.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(alignment: .topTrailing) {
                    if let badgeColor {
                        Circle()
                            .fill(badgeColor)
                            .frame(width: 5.5, height: 5.5)
                            .offset(x: -2.5, y: 2.5)
                    }
                }
        }
        .buttonStyle(.plain)
        .onContinuousHover { phase in
            switch phase {
            case .active:
                if !isHovered { isHovered = true }
                FloatingTooltip.shared.show(
                    tooltip,
                    ownerID: id,
                    isDark: theme.isDark,
                    placement: .belowCursorCentered
                )
            case .ended:
                if isHovered { isHovered = false }
                FloatingTooltip.shared.hide(ownerID: id)
            }
        }
    }
}

private struct CardTitle: View {
    let icon: String
    let title: String
    let tint: Color
    let theme: PulsePalette

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 18, height: 18)
                .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(theme.text)
                .lineLimit(1)
        }
    }
}

private struct CardContainer<Content: View>: View {
    var highlighted: Bool = false
    let theme: PulsePalette
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            content
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(theme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    highlighted ? theme.sky.opacity(0.55) : theme.border,
                    lineWidth: 1
                )
        )
    }
}

private struct DetailRow: View {
    let dotColor: Color?
    let label: String
    let value: String
    let theme: PulsePalette

    var body: some View {
        HStack(spacing: 5) {
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5.5, height: 5.5)
            }
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(theme.text2)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 10.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(theme.text)
        }
    }
}

private struct MetricDot: View {
    let label: String
    let value: String
    let color: Color
    let theme: PulsePalette
    var valueWidth: CGFloat = 28
    var valueAlignment: Alignment = .leading

    var body: some View {
        HStack(spacing: 3.5) {
            Circle()
                .fill(color)
                .frame(width: 5.5, height: 5.5)
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(theme.text2)
                .fixedSize()
            Text(value)
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .frame(width: valueWidth, alignment: valueAlignment)
        }
    }
}

private struct ProgressBar: View {
    let ratio: Double
    let tint: Color
    let theme: PulsePalette

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(theme.surface2)
                Capsule()
                    .fill(tint)
                    .frame(width: max(4, geo.size.width * min(1, max(0, ratio))))
            }
        }
    }
}

private struct SegmentedBar: View {
    let segments: [(Double, Color)]
    let theme: PulsePalette

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(theme.surface2)
                HStack(spacing: 1) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                        let w = max(0, geo.size.width * min(1, seg.0))
                        if w > 0.5 {
                            Rectangle()
                                .fill(seg.1)
                                .frame(width: w)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .clipShape(Capsule())
            }
        }
    }
}

// MARK: - Compact Card Tab Toggle (Overview / Processes)

private struct CardTabToggle: View {
    @Binding var isSecondSelected: Bool
    let firstTitle: String
    let secondTitle: String
    let accent: Color
    let theme: PulsePalette

    var body: some View {
        HStack(spacing: 2) {
            PulseSegmentButton(title: firstTitle, isActive: !isSecondSelected, accent: accent, theme: theme) {
                isSecondSelected = false
            }
            PulseSegmentButton(title: secondTitle, isActive: isSecondSelected, accent: accent, theme: theme) {
                isSecondSelected = true
            }
        }
        .padding(2)
        .background(theme.surface2, in: Capsule())
    }
}

// MARK: - Shared Tactile Interactive Button Primitives

struct PulsePressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .opacity(configuration.isPressed ? 0.80 : 1.0)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

struct PulseTabButton: View {
    let title: String
    let isActive: Bool
    let badgeColor: Color?
    let accent: Color
    let theme: PulsePalette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? theme.text : (isHovered ? theme.text : theme.text2))
                if let badgeColor {
                    Circle()
                        .fill(badgeColor)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 4.5)
            .background(
                isActive
                    ? theme.surface
                    : (isHovered ? theme.surface.opacity(0.55) : Color.clear),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isActive ? theme.borderStrong : Color.clear, lineWidth: 0.75)
            )
            .shadow(color: isActive ? Color.black.opacity(theme.isDark ? 0.22 : 0.06) : .clear, radius: 1.5, y: 0.5)
            .contentShape(Capsule())
        }
        .buttonStyle(PulsePressButtonStyle())
        .onHover { hovering in
            isHovered = hovering
            if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
        .onDisappear {
            if isHovered {
                isHovered = false
                NSCursor.arrow.set()
            }
        }
    }
}

struct PulseSegmentButton: View {
    let title: String
    let isActive: Bool
    let accent: Color
    let theme: PulsePalette
    var horizontalPadding: CGFloat = 8
    var verticalPadding: CGFloat = 3.5
    var fontSize: CGFloat = 10.2
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? theme.text : (isHovered ? theme.text : theme.text2))
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .background(
                    isActive
                        ? theme.surface
                        : (isHovered ? theme.surface.opacity(0.55) : Color.clear),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(isActive ? theme.borderStrong : Color.clear, lineWidth: 0.75)
                )
                .shadow(color: isActive ? Color.black.opacity(theme.isDark ? 0.20 : 0.05) : .clear, radius: 1, y: 0.5)
                .contentShape(Capsule())
        }
        .buttonStyle(PulsePressButtonStyle())
        .onHover { hovering in
            isHovered = hovering
            if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
        .onDisappear {
            if isHovered {
                isHovered = false
                NSCursor.arrow.set()
            }
        }
    }
}

// MARK: - Top Processes Rank List (CPU / Memory)

private enum ProcessRankMode {
    case cpu
    case memory
}

private struct ProcessRankListView: View {
    let items: [ProcessItem]
    let mode: ProcessRankMode
    let accent: Color
    let theme: PulsePalette

    @State private var copiedPID: Int32? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5.5) {
            HStack {
                Text(mode == .cpu ? "CPU 占用 Top 5" : "物理内存 Top 5")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(theme.text3)
                Spacer()
            }
            .frame(height: 13)

            if items.isEmpty {
                VStack {
                    Spacer()
                    Text("正在采样进程...")
                        .font(.system(size: 10.5))
                        .foregroundStyle(theme.text3)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                let maxVal = maxValue()
                ForEach(items) { item in
                    let ratio = maxVal > 0 ? min(1.0, valueFor(item) / maxVal) : 0
                    VStack(spacing: 2.5) {
                        HStack(spacing: 4) {
                            Button(action: { copyPID(item.id) }) {
                                HStack(spacing: 3) {
                                    Text(copiedPID == item.id ? "已复制 \(item.id)" : item.name)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(copiedPID == item.id ? theme.emerald : theme.text)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("PID \(item.id) · 点击复制 PID")

                            Text(formattedValue(item))
                                .font(.system(size: 10, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(theme.text2)
                        }

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(theme.surface2)
                                Capsule()
                                    .fill(accent.opacity(0.82))
                                    .frame(width: max(3, geo.size.width * CGFloat(ratio)))
                            }
                        }
                        .frame(height: 3.5)
                    }
                }
            }
        }
    }

    private func valueFor(_ item: ProcessItem) -> Double {
        mode == .cpu ? item.cpuPercent : Double(item.memoryBytes)
    }

    private func maxValue() -> Double {
        let peak = items.map(valueFor).max() ?? 1
        return mode == .cpu ? max(100.0, peak) : max(1.0, peak)
    }

    private func formattedValue(_ item: ProcessItem) -> String {
        if mode == .cpu {
            return String(format: "%.1f%%", item.cpuPercent)
        }
        return Formatters.bytes(item.memoryBytes)
    }

    private func copyPID(_ pid: Int32) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(pid)", forType: .string)
        copiedPID = pid
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if copiedPID == pid { copiedPID = nil }
        }
    }
}

// MARK: - Compact Trend Sparkline (Memory / GPU History)

private struct CompactTrendSparkline: View {
    let values: [Double]
    let color: Color
    let theme: PulsePalette

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let count = values.count
            guard count >= 2, w > 4, h > 4 else { return }

            let step = w / CGFloat(max(1, count - 1))
            var line = Path()
            for (i, val) in values.enumerated() {
                let x = CGFloat(i) * step
                let clamped = min(100, max(0, val))
                let y = h - 1.5 - (h - 3) * CGFloat(clamped / 100.0)
                if i == 0 {
                    line.move(to: CGPoint(x: x, y: y))
                } else {
                    line.addLine(to: CGPoint(x: x, y: y))
                }
            }

            var area = line
            area.addLine(to: CGPoint(x: w, y: h))
            area.addLine(to: CGPoint(x: 0, y: h))
            area.closeSubpath()

            ctx.fill(
                area,
                with: .linearGradient(
                    Gradient(colors: [color.opacity(0.24), color.opacity(0.02)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: h)
                )
            )
            ctx.stroke(line, with: .color(color.opacity(0.9)), style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
        }
        .background(theme.surface2.opacity(0.45), in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - Inline Continuous Multi-Select Settings Strip

private struct MenuBarSettingsStrip: View {
    @ObservedObject var monitor: SystemMonitor
    @ObservedObject var aiEngine: MonitorEngine
    @ObservedObject private var updateChecker = UpdateChecker.shared
    let theme: PulsePalette
    @State private var launchAtLogin: Bool = false

    private func shortTitle(for metric: MenuBarMetric) -> String {
        switch metric {
        case .cpu: return "CPU"
        case .memory: return "内存"
        case .network: return "网速"
        case .power: return "功耗温度"
        case .battery: return "电池"
        }
    }

    private func shortInterval(_ opt: RefreshIntervalOption) -> String {
        switch opt {
        case .fast: return "1s"
        case .normal: return "2s"
        case .relaxed: return "5s"
        }
    }

    private var hasBothMenuBarSides: Bool {
        monitor.showMenuBarECG && (!monitor.menuBarMetrics.isEmpty || monitor.showMenuBarSparkline)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            systemMetricsRow
            modelReadoutRow
            dividerStyleRow

            Rectangle()
                .fill(theme.border)
                .frame(height: 1)
                .padding(.vertical, 1)

            samplingAndHotKeyRow

            Rectangle()
                .fill(theme.border)
                .frame(height: 1)
                .padding(.vertical, 1)

            updateRow
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(theme.sky.opacity(0.32), lineWidth: 1)
        )
        .onAppear {
            launchAtLogin = monitor.isLaunchAtLoginEnabled
        }
    }

    private func rowTitle(_ title: String, fixedWidth: CGFloat? = 38) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(theme.text)
            .frame(width: fixedWidth, alignment: .leading)
    }

    private var systemMetricsRow: some View {
        HStack(spacing: 5) {
            rowTitle("系统")

            HStack(spacing: 4) {
                ForEach(MenuBarMetric.allCases) { metric in
                    let isOn = monitor.menuBarMetrics.contains(metric)
                    Button(action: { monitor.toggleMenuBarMetric(metric) }) {
                        HStack(spacing: 2.5) {
                            if isOn {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 7.5, weight: .bold))
                            }
                            Text(shortTitle(for: metric))
                                .font(.system(size: 9.5, weight: isOn ? .semibold : .medium))
                        }
                        .foregroundStyle(isOn ? theme.sky : theme.text2)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 3)
                        .background(isOn ? theme.sky.opacity(0.14) : theme.surface2, in: Capsule())
                        .overlay(Capsule().strokeBorder(isOn ? theme.sky.opacity(0.42) : Color.clear, lineWidth: 0.8))
                    }
                    .buttonStyle(PulsePressButtonStyle())
                }

                let sparkOn = monitor.showMenuBarSparkline
                Button(action: { monitor.showMenuBarSparkline.toggle() }) {
                    HStack(spacing: 2.5) {
                        if sparkOn {
                            Image(systemName: "checkmark")
                                .font(.system(size: 7.5, weight: .bold))
                        }
                        Text("走势图")
                            .font(.system(size: 9.5, weight: sparkOn ? .semibold : .medium))
                    }
                    .foregroundStyle(sparkOn ? theme.sky : theme.text2)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 3)
                    .background(sparkOn ? theme.sky.opacity(0.14) : theme.surface2, in: Capsule())
                    .overlay(Capsule().strokeBorder(sparkOn ? theme.sky.opacity(0.42) : Color.clear, lineWidth: 0.8))
                }
                .buttonStyle(PulsePressButtonStyle())
            }
            Spacer(minLength: 0)
        }
    }

    private var modelReadoutRow: some View {
        HStack(spacing: 5) {
            rowTitle("模型")

            let ecgOn = monitor.showMenuBarECG
            Button(action: { monitor.showMenuBarECG.toggle() }) {
                HStack(spacing: 2.5) {
                    if ecgOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 7.5, weight: .bold))
                    }
                    Text("显示")
                        .font(.system(size: 9.5, weight: ecgOn ? .semibold : .medium))
                }
                .foregroundStyle(ecgOn ? theme.sky : theme.text2)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ecgOn ? theme.sky.opacity(0.14) : theme.surface2, in: Capsule())
                .overlay(Capsule().strokeBorder(ecgOn ? theme.sky.opacity(0.42) : Color.clear, lineWidth: 0.8))
            }
            .buttonStyle(PulsePressButtonStyle())

            HStack(spacing: 2) {
                PulseSegmentButton(title: "金额", isActive: aiEngine.menuBarDisplayMode == .cost || aiEngine.menuBarDisplayMode == .iconOnly, accent: theme.sky, theme: theme, horizontalPadding: 7, verticalPadding: 2.5, fontSize: 9.5) {
                    aiEngine.menuBarDisplayMode = .cost
                }
                PulseSegmentButton(title: "Token", isActive: aiEngine.menuBarDisplayMode == .tokens, accent: theme.sky, theme: theme, horizontalPadding: 7, verticalPadding: 2.5, fontSize: 9.5) {
                    aiEngine.menuBarDisplayMode = .tokens
                }
            }
            .padding(2)
            .background(theme.surface2, in: Capsule())
            .opacity(ecgOn ? 1.0 : 0.42)
            .allowsHitTesting(ecgOn)

            HStack(spacing: 1.5) {
                ForEach(MenuBarCostRange.allCases) { r in
                    let label: String = (r == .sevenDays ? "7d" : (r == .thirtyDays ? "30d" : "全部"))
                    PulseSegmentButton(title: label, isActive: aiEngine.menuBarCostRange == r, accent: theme.sky, theme: theme, horizontalPadding: 6.5, verticalPadding: 2.5, fontSize: 9.5) {
                        aiEngine.menuBarCostRange = r
                    }
                }
            }
            .padding(2)
            .background(theme.surface2, in: Capsule())
            .opacity(ecgOn ? 1.0 : 0.42)
            .allowsHitTesting(ecgOn)

            Spacer(minLength: 0)
        }
    }

    private var dividerStyleRow: some View {
        HStack(spacing: 5) {
            rowTitle("分隔")

            HStack(spacing: 1.5) {
                ForEach(MenuBarDividerStyle.allCases) { style in
                    PulseSegmentButton(
                        title: style.shortTitle,
                        isActive: monitor.menuBarDividerStyle == style,
                        accent: theme.sky,
                        theme: theme,
                        horizontalPadding: 7,
                        verticalPadding: 2.5,
                        fontSize: 9.5
                    ) {
                        monitor.menuBarDividerStyle = style
                    }
                }
            }
            .padding(2)
            .background(theme.surface2, in: Capsule())
            .opacity(hasBothMenuBarSides ? 1.0 : 0.45)
            .allowsHitTesting(hasBothMenuBarSides)

            Spacer(minLength: 0)
        }
    }

    private var samplingAndHotKeyRow: some View {
        HStack(spacing: 5) {
            rowTitle("采样")

            HStack(spacing: 2) {
                ForEach(RefreshIntervalOption.allCases, id: \.rawValue) { opt in
                    PulseSegmentButton(
                        title: shortInterval(opt),
                        isActive: monitor.refreshInterval == opt,
                        accent: theme.sky,
                        theme: theme,
                        horizontalPadding: 7.5,
                        verticalPadding: 2.5,
                        fontSize: 9.5
                    ) {
                        monitor.refreshInterval = opt
                    }
                }
            }
            .padding(2)
            .background(theme.surface2, in: Capsule())

            Spacer(minLength: 8)

            rowTitle("快捷键", fixedWidth: nil)

            HStack(spacing: 2) {
                ForEach(GlobalHotKeyPreset.allCases) { preset in
                    PulseSegmentButton(
                        title: preset.label,
                        isActive: monitor.hotKeyPreset == preset,
                        accent: theme.sky,
                        theme: theme,
                        horizontalPadding: 6.5,
                        verticalPadding: 2.5,
                        fontSize: 9.5
                    ) {
                        monitor.hotKeyPreset = preset
                    }
                }
            }
            .padding(2)
            .background(theme.surface2, in: Capsule())
        }
    }

    private var updateRow: some View {
        HStack(spacing: 6) {
            rowTitle("更新")

            Text("v\(updateChecker.currentVersion)")
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(theme.text2)

            Text("·")
                .font(.system(size: 10))
                .foregroundStyle(theme.text3)

            switch updateChecker.status {
            case .checking:
                Text("检查中…")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(theme.text3)

            case .available(let version, _, _):
                Button(action: { updateChecker.openDownload() }) {
                    HStack(spacing: 2.5) {
                        Text("下载 v\(version)")
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .foregroundStyle(theme.emerald)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2.5)
                    .background(theme.emerald.opacity(0.14), in: Capsule())
                }
                .buttonStyle(PulsePressButtonStyle())

            case .upToDate:
                Text("已是最新")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(theme.emerald)

            case .failed(let msg):
                HStack(spacing: 5) {
                    Text(msg)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(theme.amber)
                    Button(action: { updateChecker.checkNow(manual: true) }) {
                        Text("重试")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(theme.sky)
                    }
                    .buttonStyle(.plain)
                }

            case .idle:
                Button(action: { updateChecker.checkNow(manual: true) }) {
                    Text("检查更新")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(theme.sky)
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                Button(action: {
                    monitor.toggleLaunchAtLogin()
                    launchAtLogin = monitor.isLaunchAtLoginEnabled
                }) {
                    HStack(spacing: 3) {
                        Image(systemName: launchAtLogin ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 9.5))
                        Text("登录自启")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(launchAtLogin ? theme.emerald : theme.text2)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3)
                    .background(launchAtLogin ? theme.emerald.opacity(0.14) : theme.surface2, in: Capsule())
                }
                .buttonStyle(PulsePressButtonStyle())

                Button(action: { monitor.autoCheckUpdates.toggle() }) {
                    HStack(spacing: 3) {
                        Image(systemName: monitor.autoCheckUpdates ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 9.5))
                        Text("自动检查")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(monitor.autoCheckUpdates ? theme.emerald : theme.text2)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3)
                    .background(monitor.autoCheckUpdates ? theme.emerald.opacity(0.14) : theme.surface2, in: Capsule())
                }
                .buttonStyle(PulsePressButtonStyle())
            }
        }
    }
}

// MARK: - Connected Bluetooth Peripherals Battery Strip

private struct BluetoothBarSection: View {
    let devices: [BluetoothBatteryDevice]
    let theme: PulsePalette
    let onOpenBluetooth: () -> Void

    var body: some View {
        Button(action: onOpenBluetooth) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.sky)
                    Text("蓝牙电量")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.text)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(devices) { dev in
                            let batColor: Color = dev.batteryPercent <= 15
                                ? theme.rose
                                : (dev.batteryPercent <= 30 ? theme.amber : theme.emerald)
                            HStack(spacing: 4) {
                                Image(systemName: dev.iconName)
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(theme.text2)
                                Text(dev.name)
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(theme.text2)
                                    .lineLimit(1)
                                Text(dev.detailText ?? "\(dev.batteryPercent)%")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(batColor)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(theme.surface2, in: Capsule())
                        }
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(theme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - System Uptime & Daily Keystroke Footer Bar

private struct SystemFooterBarSection: View {
    let uptimeText: String
    let bootTimeText: String
    let keystrokes: KeystrokeSnapshot
    let theme: PulsePalette
    let onRequestInputPermission: () -> Void

    @State private var metricMode: Int = 0 // 0: 今日, 1: 日均, 2: 累计
    @State private var isKeystrokeHovered: Bool = false

    private static let intFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    private func formatCount(_ value: Int) -> String {
        Self.intFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private var metricLabel: String {
        switch metricMode {
        case 1: return "日均打字"
        case 2: return "累计打字"
        default: return "今日打字"
        }
    }

    private var metricValue: Int {
        switch metricMode {
        case 1: return keystrokes.dailyAverage
        case 2: return keystrokes.totalCount
        default: return keystrokes.todayCount
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.sky)
                Text("已开机")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.text)
                Text(uptimeText)
                    .font(.system(size: 10.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.text2)
                Text("·")
                    .font(.system(size: 10))
                    .foregroundStyle(theme.text3)
                Text(bootTimeText)
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(theme.text3)
            }
            .lineLimit(1)

            Spacer(minLength: 8)

            if keystrokes.isAuthorized {
                Button {
                    metricMode = (metricMode + 1) % 3
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(theme.emerald)
                        Text(metricLabel)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(theme.text)
                        Text("\(formatCount(metricValue))")
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(theme.emerald)

                        KeystrokeMiniBars(days: keystrokes.recentDays, theme: theme)
                            .frame(width: 26, height: 12)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        isKeystrokeHovered ? theme.surface2 : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .lineLimit(1)
                .onHover { hovering in
                    isKeystrokeHovered = hovering
                    if hovering {
                        NSCursor.pointingHand.set()
                    } else {
                        NSCursor.arrow.set()
                    }
                }
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.text3)
                    Text("今日打字")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.text2)
                    Button(action: onRequestInputPermission) {
                        Text("授权统计")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(theme.sky)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(theme.sky.opacity(0.13), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering {
                            NSCursor.pointingHand.set()
                        } else {
                            NSCursor.arrow.set()
                        }
                    }
                }
                .lineLimit(1)
            }
        }
        .padding(.horizontal, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(theme.border, lineWidth: 1)
        )
    }
}

private struct KeystrokeMiniBars: View {
    let days: [KeystrokeDayEntry]
    let theme: PulsePalette

    var body: some View {
        Canvas { ctx, size in
            let count = 7
            let gap: CGFloat = 1.6
            let barW = (size.width - gap * CGFloat(count - 1)) / CGFloat(count)
            let values: [Int] = days.count >= count
                ? Array(days.suffix(count).map(\.count))
                : Array(repeating: 0, count: max(0, count - days.count)) + days.map(\.count)
            let maxVal = max(1, values.max() ?? 1)

            for i in 0..<count {
                let v = values[i]
                let x = CGFloat(i) * (barW + gap)
                let h: CGFloat = v > 0
                    ? max(2.5, (size.height - 1.0) * CGFloat(v) / CGFloat(maxVal))
                    : 2.0
                let rect = CGRect(x: x, y: size.height - h, width: barW, height: h)
                let path = Path(roundedRect: rect, cornerRadius: 1.0)
                let fill: Color
                if v == 0 {
                    fill = theme.borderStrong.opacity(0.45)
                } else if i == count - 1 {
                    fill = theme.emerald
                } else {
                    fill = theme.emerald.opacity(0.45)
                }
                ctx.fill(path, with: .color(fill))
            }
        }
    }
}
