import AppKit
import Combine
import Darwin
import Foundation
import ServiceManagement

/// Runs all low-level Mach / sysctl / IOKit / SMC / getifaddrs / libproc sampling on a dedicated serial utility queue.
/// When the popover is closed, ONLY the minimal syscall(s) required by the selected `menuBarMetrics` run,
/// with zero heap string building and zero background process/disk/bluetooth/GPU polling.
private final class SamplingBackend: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.pulse.sampler", qos: .utility)
    private let cpuCollector = CPUCollector()
    private let gpuCollector = GPUCollector()
    private let memoryCollector = MemoryCollector()
    private let diskCollector = DiskCollector()
    private let thermalCollector = ThermalCollector()
    private let networkCollector = NetworkCollector()
    private let batteryCollector = BatteryCollector()
    private let processCollector = ProcessCollector()
    private let bluetoothCollector = BluetoothCollector()
    private let alertManager = AlertManager()

    private var timer: DispatchSourceTimer?
    private var isPopoverOpen = false
    private var needCPUProcesses = false
    private var needMemoryProcesses = false
    private var isPaused = false
    private var activeMetrics: [MenuBarMetric] = [.cpu]
    private var showSparkline = false
    private var alertsEnabled = false
    private var intervalSeconds: Double = 2.0
    private var lastSentReading: MenuBarReading? = nil
    private var backgroundTickCount: UInt64 = 0
    private var sparklineRing: [Double] = []
    private let sparklineCapacity = 16

    var onMenuBarUpdate: ((MenuBarReading) -> Void)?
    var onDetailedSnapshot: ((DashboardSnapshot) -> Void)?

    func configure(
        metrics: [MenuBarMetric],
        showSparkline: Bool,
        alertsEnabled: Bool,
        interval: Double
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let nextMetrics = metrics
            let visualChanged = (self.activeMetrics != nextMetrics) || (self.showSparkline != showSparkline)
            let intervalChanged = (abs(self.intervalSeconds - interval) > 0.05)
            self.activeMetrics = nextMetrics
            self.showSparkline = showSparkline
            self.alertsEnabled = alertsEnabled
            self.intervalSeconds = interval

            if alertsEnabled {
                self.alertManager.requestAuthorizationIfNeeded()
            }

            if visualChanged {
                self.lastSentReading = nil
                if self.activeMetrics.contains(.network) {
                    _ = self.networkCollector.sampleRatesOnly()
                }
            }
            if intervalChanged && !self.isPaused {
                self.stopTimerLocked()
                self.startTimerLocked()
            }
            if visualChanged && !self.isPaused {
                self.tickLocked()
            }
        }
    }

    func invalidateVolumeCache() {
        queue.async { [weak self] in
            self?.diskCollector.invalidateVolumeCache()
        }
    }

    func refreshPublicIPNow() {
        queue.async { [weak self] in
            self?.networkCollector.refreshPublicIPNow()
        }
    }

    func setProcessSampling(needCPU: Bool, needMemory: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.needCPUProcesses != needCPU || self.needMemoryProcesses != needMemory else { return }
            self.needCPUProcesses = needCPU
            self.needMemoryProcesses = needMemory
            if !needCPU && !needMemory {
                self.processCollector.resetBaseline()
            } else if self.isPopoverOpen {
                self.tickLocked()
            }
        }
    }

    func start(
        metrics: [MenuBarMetric],
        showSparkline: Bool,
        alertsEnabled: Bool,
        interval: Double
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.activeMetrics = metrics
            self.showSparkline = showSparkline
            self.alertsEnabled = alertsEnabled
            self.intervalSeconds = interval
            if alertsEnabled {
                self.alertManager.requestAuthorizationIfNeeded()
            }
            if self.activeMetrics.contains(.cpu) || showSparkline {
                _ = self.cpuCollector.sampleMenuBarOnly()
            }
            if self.activeMetrics.contains(.network) {
                _ = self.networkCollector.sampleRatesOnly()
            }
            self.startTimerLocked()
            self.queue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.tickLocked()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopTimerLocked()
        }
    }

    func setPopoverOpen(_ open: Bool) {
        queue.async { [weak self] in
            guard let self, self.isPopoverOpen != open else { return }
            self.isPopoverOpen = open
            if open {
                self.diskCollector.resetRateBaseline()
                if !self.activeMetrics.contains(.network) {
                    _ = self.networkCollector.sampleRatesOnly()
                }
                self.bluetoothCollector.invalidateCache()
                self.tickLocked()
            } else {
                self.needCPUProcesses = false
                self.needMemoryProcesses = false
                self.processCollector.resetBaseline()
            }
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self, self.isPaused != paused else { return }
            self.isPaused = paused
            if paused {
                self.stopTimerLocked()
            } else {
                self.cpuCollector.resetAfterWake()
                self.diskCollector.resetRateBaseline()
                self.networkCollector.resetBaseline()
                self.batteryCollector.invalidateCache()
                self.processCollector.resetBaseline()
                self.bluetoothCollector.invalidateCache()
                self.startTimerLocked()
            }
        }
    }

    private func startTimerLocked() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        // Generous leeway (50% of interval) lets macOS coalesce timer wakeups with other system work
        let leewayMs = max(300, Int(intervalSeconds * 500))
        t.schedule(
            deadline: .now() + intervalSeconds,
            repeating: intervalSeconds,
            leeway: .milliseconds(leewayMs)
        )
        t.setEventHandler { [weak self] in
            self?.tickLocked()
        }
        t.resume()
        timer = t
    }

    private func stopTimerLocked() {
        timer?.cancel()
        timer = nil
    }

    private func appendSparkline(_ cpuPercent: Int) {
        if sparklineRing.count >= sparklineCapacity {
            sparklineRing.removeFirst()
        }
        sparklineRing.append(Double(min(100, max(0, cpuPercent))))
    }

    private static func quantizeMenuSpeed(_ bytesPerSec: Double) -> Double {
        if bytesPerSec >= 10_485_760 {
            return (bytesPerSec / 1_048_576.0).rounded() * 1_048_576.0
        } else if bytesPerSec >= 1_048_576 {
            return ((bytesPerSec / 1_048_576.0) * 10.0).rounded() / 10.0 * 1_048_576.0
        } else if bytesPerSec >= 1024 {
            return (bytesPerSec / 1024.0).rounded() * 1024.0
        }
        return 0
    }

    private func normalizeForDiff(_ r: MenuBarReading) -> MenuBarReading {
        var norm = r
        // Quantize floating rates/watts to exact menu bar display resolution so unchanged text never wakes main thread
        if let d = r.downloadBytesPerSec {
            norm.downloadBytesPerSec = Self.quantizeMenuSpeed(d)
        }
        if let u = r.uploadBytesPerSec {
            norm.uploadBytesPerSec = Self.quantizeMenuSpeed(u)
        }
        if let w = r.systemWatts {
            norm.systemWatts = (w * 10.0).rounded() / 10.0
        }
        return norm
    }

    private func tickLocked() {
        guard !isPaused else { return }
        if isPopoverOpen {
            let cpuSnap = cpuCollector.sampleDetailed()
            let gpuSnap = gpuCollector.sample()
            let memSnap = memoryCollector.sample()
            let diskSnap = diskCollector.sample()
            let thermSnap = thermalCollector.sample()
            let netSnap = networkCollector.sampleDetailed()
            let batSnap = batteryCollector.sample()
            let procSnap = (needCPUProcesses || needMemoryProcesses)
                ? processCollector.sample(limit: 5, needCPU: needCPUProcesses, needMemory: needMemoryProcesses)
                : ProcessSnapshot()
            let btDevices = bluetoothCollector.sample()
            let up = Formatters.uptime()
            let bootText = Formatters.bootTimeText()
            let roundedCPU = min(100, max(0, Int(cpuSnap.totalPercent.rounded())))

            if showSparkline {
                appendSparkline(roundedCPU)
            }

            if alertsEnabled {
                alertManager.evaluate(
                    cpuPercent: roundedCPU,
                    cpuCelsius: thermSnap.isAvailable ? thermSnap.cpuAvgCelsius : nil,
                    memoryPressure: memSnap.pressure,
                    batteryPercent: batSnap.isPresent ? batSnap.percent : nil,
                    batteryPluggedIn: batSnap.isPluggedIn
                )
            }

            let detail = DashboardSnapshot(
                cpu: cpuSnap,
                gpu: gpuSnap,
                memory: memSnap,
                disk: diskSnap,
                thermal: thermSnap,
                network: netSnap,
                battery: batSnap,
                processes: procSnap,
                bluetoothDevices: btDevices,
                uptimeText: up,
                bootTimeText: bootText
            )

            let reading = normalizeForDiff(
                MenuBarReading(
                    metrics: activeMetrics,
                    showSparkline: showSparkline,
                    cpuSparkline: showSparkline ? sparklineRing : [],
                    cpuPercent: roundedCPU,
                    memoryPercent: activeMetrics.contains(.memory) ? Int(memSnap.usedPercent.rounded()) : nil,
                    downloadBytesPerSec: activeMetrics.contains(.network) ? netSnap.downloadBytesPerSec : nil,
                    uploadBytesPerSec: activeMetrics.contains(.network) ? netSnap.uploadBytesPerSec : nil,
                    systemWatts: activeMetrics.contains(.power) ? thermSnap.systemWatts : nil,
                    cpuCelsius: activeMetrics.contains(.power) && thermSnap.isAvailable ? Int(thermSnap.cpuAvgCelsius.rounded()) : nil,
                    batteryPercent: activeMetrics.contains(.battery) && batSnap.isPresent ? batSnap.percent : nil,
                    batteryCharging: activeMetrics.contains(.battery) ? batSnap.isCharging : false
                )
            )
            let changed = (reading != lastSentReading)
            if changed { lastSentReading = reading }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onDetailedSnapshot?(detail)
                if changed {
                    self.onMenuBarUpdate?(reading)
                }
            }
        } else {
            // Ultra-light background path: ZERO SwiftUI updates, ZERO unused syscalls, ZERO string allocations
            backgroundTickCount &+= 1
            let shouldCheckAlerts = alertsEnabled && (backgroundTickCount % 3 == 0)

            let needCPU = activeMetrics.contains(.cpu) || showSparkline || shouldCheckAlerts
            let roundedCPU = needCPU ? (cpuCollector.sampleMenuBarOnly() ?? 0) : 0
            if showSparkline {
                appendSparkline(roundedCPU)
            }

            var reading = MenuBarReading(
                metrics: activeMetrics,
                showSparkline: showSparkline,
                cpuSparkline: showSparkline ? sparklineRing : [],
                cpuPercent: roundedCPU
            )

            if activeMetrics.contains(.memory) {
                reading.memoryPercent = memoryCollector.sampleMenuBarPercent()
            }
            if activeMetrics.contains(.network) {
                let netRates = networkCollector.sampleRatesOnly()
                reading.downloadBytesPerSec = netRates.download
                reading.uploadBytesPerSec = netRates.upload
            }

            var sampledTemp: Double? = nil
            if activeMetrics.contains(.power) {
                let pt = thermalCollector.sampleMenuBarPowerAndTemp()
                reading.systemWatts = pt.watts
                reading.cpuCelsius = pt.cpuCelsius
                sampledTemp = pt.cpuCelsius.map(Double.init)
            } else if shouldCheckAlerts {
                sampledTemp = thermalCollector.sampleCPUTempOnly()
            }

            var sampledBat: (percent: Int, isCharging: Bool, isPluggedIn: Bool)? = nil
            if activeMetrics.contains(.battery) || shouldCheckAlerts {
                sampledBat = batteryCollector.sampleMenuBar()
                if activeMetrics.contains(.battery) {
                    reading.batteryPercent = sampledBat?.percent
                    reading.batteryCharging = sampledBat?.isCharging ?? false
                }
            }

            if shouldCheckAlerts {
                let pressure = memoryCollector.samplePressureLevel()
                alertManager.evaluate(
                    cpuPercent: roundedCPU,
                    cpuCelsius: sampledTemp,
                    memoryPressure: pressure,
                    batteryPercent: sampledBat?.percent,
                    batteryPluggedIn: sampledBat?.isPluggedIn ?? true
                )
            }

            let normalized = normalizeForDiff(reading)
            guard normalized != lastSentReading else { return }
            lastSentReading = normalized

            DispatchQueue.main.async { [weak self] in
                self?.onMenuBarUpdate?(normalized)
            }
        }
    }
}

@MainActor
final class SystemMonitor: ObservableObject {
    private static let activeTabDefaultsKey = "Pulse.activeTab"
    private var isApplyingExternalConfig = false

    /// Single coalesced @Published state so each sample emits only ONE Combine notification.
    @Published private(set) var dashboard = DashboardSnapshot()
    @Published var isSettingsExpanded: Bool = false
    @Published var isPopoverPinned: Bool = false {
        didSet {
            guard oldValue != isPopoverPinned else { return }
            onPopoverPinChanged?(isPopoverPinned)
        }
    }
    @Published var activeTab: Int { // 0: System, 1: Models
        didSet {
            guard oldValue != activeTab else { return }
            if !PulseConfigStore.shared.isPersistenceSuspended {
                UserDefaults.standard.set(activeTab, forKey: Self.activeTabDefaultsKey)
            }
            backend.setPopoverOpen(isPopoverCurrentlyOpen && activeTab == 0)
        }
    }

    @Published var showMenuBarECG: Bool {
        didSet {
            guard !isApplyingExternalConfig else { return }
            PulseConfigStore.shared.update { $0.menuBar.showModel = showMenuBarECG }
        }
    }

    @Published var menuBarMetrics: Set<MenuBarMetric> {
        didSet {
            let ordered = orderedMenuBarMetrics
            if !isApplyingExternalConfig {
                PulseConfigStore.shared.update { $0.menuBar.metrics = ordered.map(\.rawValue) }
            }
            syncBackendConfig()
        }
    }

    @Published var showMenuBarSparkline: Bool {
        didSet {
            if !isApplyingExternalConfig {
                PulseConfigStore.shared.update { $0.menuBar.showSparkline = showMenuBarSparkline }
            }
            syncBackendConfig()
        }
    }

    @Published var menuBarDividerStyle: MenuBarDividerStyle {
        didSet {
            guard oldValue != menuBarDividerStyle else { return }
            if !isApplyingExternalConfig {
                PulseConfigStore.shared.update { $0.menuBar.dividerStyle = menuBarDividerStyle.rawValue }
            }
            onDividerStyleChanged?(menuBarDividerStyle)
        }
    }

    @Published var alertsEnabled: Bool {
        didSet {
            if !isApplyingExternalConfig {
                PulseConfigStore.shared.update { $0.general.alertsEnabled = alertsEnabled }
            }
            syncBackendConfig()
        }
    }

    @Published var appearanceMode: AppearanceMode {
        didSet {
            if !isApplyingExternalConfig {
                PulseConfigStore.shared.update { $0.general.appearance = appearanceMode.rawValue }
            }
            onAppearanceChanged?(appearanceMode)
        }
    }

    @Published var refreshInterval: RefreshIntervalOption {
        didSet {
            if !isApplyingExternalConfig {
                PulseConfigStore.shared.update { $0.general.refreshInterval = refreshInterval.rawValue }
            }
            syncBackendConfig()
        }
    }

    @Published var hotKeyPreset: GlobalHotKeyPreset {
        didSet {
            guard oldValue != hotKeyPreset else { return }
            if !isApplyingExternalConfig {
                PulseConfigStore.shared.update { $0.general.globalHotKey = hotKeyPreset.rawValue }
            }
            onHotKeyPresetChanged?(hotKeyPreset)
        }
    }

    @Published var autoCheckUpdates: Bool {
        didSet {
            guard oldValue != autoCheckUpdates else { return }
            if !isApplyingExternalConfig {
                PulseConfigStore.shared.update { $0.general.autoCheckUpdates = autoCheckUpdates }
            }
            if autoCheckUpdates {
                UpdateChecker.shared.checkIfDue(autoCheckEnabled: true)
            }
        }
    }

    var orderedMenuBarMetrics: [MenuBarMetric] {
        MenuBarMetric.allCases.filter { menuBarMetrics.contains($0) }
    }

    let chipBrand: String = Formatters.chipBrand()

    var onMenuBarUpdate: ((MenuBarReading) -> Void)?
    var onAppearanceChanged: ((AppearanceMode) -> Void)?
    var onRequestClosePopover: (() -> Void)?
    var onPopoverPinChanged: ((Bool) -> Void)?
    var onHotKeyPresetChanged: ((GlobalHotKeyPreset) -> Void)?
    var onDividerStyleChanged: ((MenuBarDividerStyle) -> Void)?

    private let backend = SamplingBackend()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var activeProcessTabSources: Set<String> = []
    private var isPopoverCurrentlyOpen: Bool = false

    init() {
        let cfg = PulseConfigStore.shared.config
        let parsedMetrics = Set(cfg.menuBar.metrics.compactMap(MenuBarMetric.init(rawValue:)))
        self.menuBarMetrics = parsedMetrics
        self.showMenuBarSparkline = cfg.menuBar.showSparkline
        self.showMenuBarECG = cfg.menuBar.showModel
        self.menuBarDividerStyle = MenuBarDividerStyle(rawValue: cfg.menuBar.dividerStyle) ?? .line
        self.alertsEnabled = cfg.general.alertsEnabled
        self.appearanceMode = AppearanceMode(rawValue: cfg.general.appearance) ?? .system
        self.refreshInterval = RefreshIntervalOption(rawValue: cfg.general.refreshInterval) ?? .normal
        self.hotKeyPreset = GlobalHotKeyPreset(rawValue: cfg.general.globalHotKey) ?? .optionShiftP
        self.autoCheckUpdates = cfg.general.autoCheckUpdates
        self.activeTab = UserDefaults.standard.integer(forKey: Self.activeTabDefaultsKey) == 1 ? 1 : 0
    }

    func applyExternalConfig(_ cfg: PulseConfig) {
        isApplyingExternalConfig = true
        defer { isApplyingExternalConfig = false }

        let parsedMetrics = Set(cfg.menuBar.metrics.compactMap(MenuBarMetric.init(rawValue:)))
        if menuBarMetrics != parsedMetrics { menuBarMetrics = parsedMetrics }
        if showMenuBarSparkline != cfg.menuBar.showSparkline { showMenuBarSparkline = cfg.menuBar.showSparkline }
        if showMenuBarECG != cfg.menuBar.showModel { showMenuBarECG = cfg.menuBar.showModel }
        let nextDivider = MenuBarDividerStyle(rawValue: cfg.menuBar.dividerStyle) ?? .line
        if menuBarDividerStyle != nextDivider { menuBarDividerStyle = nextDivider }
        if alertsEnabled != cfg.general.alertsEnabled { alertsEnabled = cfg.general.alertsEnabled }
        let nextAppearance = AppearanceMode(rawValue: cfg.general.appearance) ?? .system
        if appearanceMode != nextAppearance { appearanceMode = nextAppearance }
        let nextInterval = RefreshIntervalOption(rawValue: cfg.general.refreshInterval) ?? .normal
        if refreshInterval != nextInterval { refreshInterval = nextInterval }
        let nextHotKey = GlobalHotKeyPreset(rawValue: cfg.general.globalHotKey) ?? .optionShiftP
        if hotKeyPreset != nextHotKey { hotKeyPreset = nextHotKey }
        if autoCheckUpdates != cfg.general.autoCheckUpdates { autoCheckUpdates = cfg.general.autoCheckUpdates }
    }

    private func syncBackendConfig() {
        backend.configure(
            metrics: orderedMenuBarMetrics,
            showSparkline: showMenuBarSparkline,
            alertsEnabled: alertsEnabled,
            interval: refreshInterval.rawValue
        )
    }

    func toggleMenuBarMetric(_ metric: MenuBarMetric) {
        if menuBarMetrics.contains(metric) {
            menuBarMetrics.remove(metric)
        } else {
            menuBarMetrics.insert(metric)
        }
    }

    func setProcessTabActive(source: String, active: Bool) {
        if active {
            activeProcessTabSources.insert(source)
        } else {
            activeProcessTabSources.remove(source)
        }
        backend.setProcessSampling(
            needCPU: activeProcessTabSources.contains("cpu"),
            needMemory: activeProcessTabSources.contains("mem")
        )
    }

    func releaseIdleDashboardMemory() {
        activeProcessTabSources.removeAll()
        backend.setProcessSampling(needCPU: false, needMemory: false)
        dashboard = DashboardSnapshot()
    }

    func start() {
        backend.onMenuBarUpdate = { [weak self] reading in
            MainActor.assumeIsolated {
                self?.onMenuBarUpdate?(reading)
            }
        }
        backend.onDetailedSnapshot = { [weak self] detail in
            MainActor.assumeIsolated {
                guard let self else { return }
                var merged = detail
                merged.keystrokes = KeystrokeMonitor.shared.snapshot()
                self.dashboard = merged
            }
        }

        let nc = NSWorkspace.shared.notificationCenter
        let pauseNames: [NSNotification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification
        ]
        let resumeNames: [NSNotification.Name] = [
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.didWakeNotification
        ]
        let mountNames: [NSNotification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification
        ]

        for name in pauseNames {
            workspaceObservers.append(
                nc.addObserver(forName: name, object: nil, queue: .main) { [backend] _ in
                    backend.setPaused(true)
                    MainActor.assumeIsolated {
                        KeystrokeMonitor.shared.flushIfNeeded()
                    }
                }
            )
        }
        for name in resumeNames {
            workspaceObservers.append(
                nc.addObserver(forName: name, object: nil, queue: .main) { [backend] _ in
                    backend.setPaused(false)
                }
            )
        }
        for name in mountNames {
            workspaceObservers.append(
                nc.addObserver(forName: name, object: nil, queue: .main) { [backend] _ in
                    backend.invalidateVolumeCache()
                }
            )
        }

        KeystrokeMonitor.shared.start()
        backend.start(
            metrics: orderedMenuBarMetrics,
            showSparkline: showMenuBarSparkline,
            alertsEnabled: alertsEnabled,
            interval: refreshInterval.rawValue
        )
    }

    func stop() {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        KeystrokeMonitor.shared.stop()
        backend.stop()
    }

    func setPopoverOpen(_ open: Bool) {
        isPopoverCurrentlyOpen = open
        if open {
            KeystrokeMonitor.shared.refreshAuthorizationAndAttachIfNeeded()
            dashboard.keystrokes = KeystrokeMonitor.shared.snapshot()
        } else {
            activeProcessTabSources.removeAll()
        }
        backend.setPopoverOpen(open && activeTab == 0)
    }

    func requestInputMonitoringPermission() {
        KeystrokeMonitor.shared.requestPermissionAndOpenSettings()
        dashboard.keystrokes = KeystrokeMonitor.shared.snapshot()
    }

    // MARK: - Interactive Utility Actions

    func refreshPublicIP() {
        backend.refreshPublicIPNow()
    }

    func ejectVolume(path: String) {
        let url = URL(fileURLWithPath: path)
        DispatchQueue.global(qos: .userInitiated).async { [backend] in
            try? NSWorkspace.shared.unmountAndEjectDevice(at: url)
            backend.invalidateVolumeCache()
        }
    }

    // MARK: - Launch at Login (SMAppService)

    var isLaunchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    func toggleLaunchAtLogin() {
        do {
            if isLaunchAtLoginEnabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            // Ignore when unbundled
        }
    }

    // MARK: - System Shortcuts

    func openStorageSettings() {
        openSystemSettings([
            "x-apple.systempreferences:com.apple.settings.Storage",
            "x-apple.systempreferences:com.apple.preference.Storage"
        ])
    }

    func openNetworkSettings() {
        openSystemSettings([
            "x-apple.systempreferences:com.apple.Network-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.network"
        ])
    }

    func openBatterySettings() {
        openSystemSettings([
            "x-apple.systempreferences:com.apple.Battery-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.battery"
        ])
    }

    func openBluetoothSettings() {
        openSystemSettings([
            "x-apple.systempreferences:com.apple.BluetoothSettings",
            "x-apple.systempreferences:com.apple.preference.bluetooth"
        ])
    }

    private func openSystemSettings(_ candidates: [String]) {
        onRequestClosePopover?()
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    func openActivityMonitor() {
        onRequestClosePopover?()
        let appURL = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.open(appURL)
    }
}
