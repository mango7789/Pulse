import AppKit
import Combine
import Darwin
import QuartzCore
import SwiftUI

private let showPopoverNotification = Notification.Name("app.pulse.Pulse.ShowPopover")

// MARK: - Lightweight CoreGraphics Mini Sparkline for Menu Bar

private final class MenuBarSparklineView: NSView {
    var values: [Double] = [] {
        didSet { needsDisplay = true }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 22, height: 14)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let w = bounds.width
        let h = bounds.height
        guard w > 4, h > 4 else { return }

        let framePath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 2.5, yRadius: 2.5)
        NSColor.labelColor.withAlphaComponent(0.22).setStroke()
        framePath.lineWidth = 0.75
        framePath.stroke()

        let count = values.count
        guard count > 0 else { return }

        let maxSlots = 12
        let slice = values.suffix(maxSlots)
        let innerW = w - 3.0
        let innerH = h - 3.0
        let barW = innerW / CGFloat(maxSlots)
        let startSlot = maxSlots - slice.count

        for (i, val) in slice.enumerated() {
            let clamped = min(100, max(0, val))
            let ratio = CGFloat(clamped / 100.0)
            let barH = max(1.0, innerH * ratio)
            let x = 1.5 + CGFloat(startSlot + i) * barW
            let rect = NSRect(x: x + 0.25, y: 1.5, width: max(0.8, barW - 0.5), height: barH)

            if clamped >= 80 {
                NSColor.systemRed.withAlphaComponent(0.92).setFill()
            } else if clamped >= 50 {
                NSColor.systemOrange.withAlphaComponent(0.88).setFill()
            } else {
                NSColor.labelColor.withAlphaComponent(0.78).setFill()
            }
            NSBezierPath(rect: rect).fill()
        }
    }
}

// MARK: - Crisp Native Vertical Divider Between Model & System Menu Bar Sections

private final class MenuBarDividerView: NSView {
    var style: MenuBarDividerStyle = .line {
        didSet {
            guard oldValue != style else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: style == .dot ? 3.0 : 1.5, height: 14)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        switch style {
        case .none:
            return
        case .dot:
            let dotSize: CGFloat = 2.6
            let rect = NSRect(
                x: (bounds.width - dotSize) * 0.5,
                y: (bounds.height - dotSize) * 0.5,
                width: dotSize,
                height: dotSize
            )
            NSColor.labelColor.withAlphaComponent(0.36).setFill()
            NSBezierPath(ovalIn: rect).fill()
        case .line:
            guard let cg = NSGraphicsContext.current?.cgContext else { return }
            let barW: CGFloat = 0.85
            let barH: CGFloat = 12.5
            let rect = CGRect(
                x: (bounds.width - barW) * 0.5,
                y: (bounds.height - barH) * 0.5,
                width: barW,
                height: barH
            )
            let cs = CGColorSpaceCreateDeviceRGB()
            let clear = NSColor.labelColor.withAlphaComponent(0.0).cgColor
            let mid = NSColor.labelColor.withAlphaComponent(0.38).cgColor
            let peak = NSColor.labelColor.withAlphaComponent(0.44).cgColor
            let colors: [CGColor] = [clear, mid, peak, mid, clear]
            let locs: [CGFloat] = [0.0, 0.30, 0.50, 0.70, 1.0]
            guard let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locs) else { return }

            cg.saveGState()
            cg.addPath(CGPath(roundedRect: rect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil))
            cg.clip()
            cg.drawLinearGradient(
                grad,
                start: CGPoint(x: rect.midX, y: rect.minY),
                end: CGPoint(x: rect.midX, y: rect.maxY),
                options: []
            )
            cg.restoreGState()
        }
    }
}

// MARK: - Compact Two-Line Metric Slot

@MainActor
private final class MenuBarMetricSlot {
    let stack: NSStackView
    let topLabel: NSTextField
    let bottomLabel: NSTextField
    var lastColorBucket: Int = -1

    init(topText: String, bottomText: String, monoBottom: Bool, widthTemplate: String? = nil) {
        let top = Self.makeLabel(topText, size: 9.4, weight: .medium, alpha: 0.88, monospaced: true)
        let bot = Self.makeLabel(bottomText, size: 7.9, weight: .regular, alpha: 0.72, monospaced: monoBottom)

        let st = NSStackView(views: [top, bot])
        st.orientation = .vertical
        st.alignment = .centerX
        st.spacing = -1.5
        st.detachesHiddenViews = true

        if let template = widthTemplate {
            let probe = Self.makeLabel(template, size: 9.4, weight: .medium, alpha: 1.0, monospaced: true)
            let minW = ceil(probe.intrinsicContentSize.width)
            NSLayoutConstraint.activate([
                st.widthAnchor.constraint(greaterThanOrEqualToConstant: minW),
                top.widthAnchor.constraint(equalTo: st.widthAnchor),
                bot.widthAnchor.constraint(equalTo: st.widthAnchor)
            ])
        }

        self.stack = st
        self.topLabel = top
        self.bottomLabel = bot
    }

    func applyColorBucket(_ bucket: Int) {
        guard bucket != lastColorBucket else { return }
        lastColorBucket = bucket
        switch bucket {
        case 2:
            topLabel.textColor = .systemRed
            topLabel.alphaValue = 0.96
            bottomLabel.textColor = .systemRed
            bottomLabel.alphaValue = 0.84
        case 1:
            topLabel.textColor = .systemOrange
            topLabel.alphaValue = 0.92
            bottomLabel.textColor = .systemOrange
            bottomLabel.alphaValue = 0.80
        default:
            topLabel.textColor = .labelColor
            topLabel.alphaValue = 0.88
            bottomLabel.textColor = .labelColor
            bottomLabel.alphaValue = 0.72
        }
    }

    private static func makeLabel(
        _ text: String,
        size: CGFloat,
        weight: NSFont.Weight,
        alpha: CGFloat,
        monospaced: Bool
    ) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = monospaced
            ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        lbl.textColor = .labelColor
        lbl.alphaValue = alpha
        lbl.alignment = .center
        lbl.lineBreakMode = .byClipping
        return lbl
    }
}

// MARK: - Unified Pulse AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var fallbackIconView: NSImageView!
    private var aiContainer: NSView!
    private var aiContainerWidth: NSLayoutConstraint!
    private var aiTextField: NSTextField!
    private var aiRunningLayerView: NSView!
    private var dividerView: MenuBarDividerView!
    private var dividerWidthConstraint: NSLayoutConstraint!
    private var sparklineView: MenuBarSparklineView!
    private var slots: [MenuBarMetric: MenuBarMetricSlot] = [:]
    private var rootRowStack: NSStackView!

    private var popover: NSPopover?
    private var hostingController: NSHostingController<PopoverView>?

    private let monitor = SystemMonitor()
    private let aiEngine = MonitorEngine()

    private var lastAppliedLength: CGFloat = -1
    private var lastMenuBarReading = MenuBarReading()
    private var distributedObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var idleTeardownWorkItem: DispatchWorkItem?
    private var cancellables = Set<AnyCancellable>()
    private let hotKeyManager = GlobalHotKeyManager()

    // Pre-rendered CGImage running animation state (zero AutoLayout passes, 0 timers & 0 bytes when idle)
    private var waveTimer: Timer?
    private var wavePhase: Double = 0
    private var waveSpeed: Double = 0.76
    private var runningFrameKey: String = ""
    private var runningFrames: [CGImage] = []
    private var lastFrameIndex: Int = -1
    private var lastMenuBarIsDark: Bool?
    private var isScreenSuspended: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleId = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                DistributedNotificationCenter.default().postNotificationName(
                    showPopoverNotification,
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.title = ""
            button.image = nil

            let fallbackImgView = NSImageView(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
            let symbolCfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
            let symbolImg = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Pulse")?
                .withSymbolConfiguration(symbolCfg)
            symbolImg?.isTemplate = true
            fallbackImgView.image = symbolImg
            fallbackImgView.imageScaling = .scaleProportionallyDown
            fallbackImgView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                fallbackImgView.widthAnchor.constraint(equalToConstant: 18),
                fallbackImgView.heightAnchor.constraint(equalToConstant: 18)
            ])
            fallbackImgView.isHidden = true
            self.fallbackIconView = fallbackImgView

            let container = NSView(frame: NSRect(x: 0, y: 0, width: 38, height: 20))
            container.translatesAutoresizingMaskIntoConstraints = false
            let wConstraint = container.widthAnchor.constraint(equalToConstant: 38)
            NSLayoutConstraint.activate([
                wConstraint,
                container.heightAnchor.constraint(equalToConstant: 20)
            ])
            container.isHidden = !monitor.showMenuBarECG
            self.aiContainer = container
            self.aiContainerWidth = wConstraint

            let aiLabel = NSTextField(labelWithString: "$0.00")
            aiLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
            aiLabel.textColor = .labelColor
            aiLabel.alignment = .center
            aiLabel.lineBreakMode = .byClipping
            aiLabel.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(aiLabel)
            NSLayoutConstraint.activate([
                aiLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                aiLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            self.aiTextField = aiLabel

            let runningLayerView = NSView(frame: NSRect(x: 0, y: 0, width: 38, height: 20))
            runningLayerView.wantsLayer = true
            runningLayerView.layer?.contentsGravity = .center
            runningLayerView.layer?.contentsScale = 2.0
            runningLayerView.isHidden = true
            runningLayerView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(runningLayerView)
            NSLayoutConstraint.activate([
                runningLayerView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                runningLayerView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                runningLayerView.topAnchor.constraint(equalTo: container.topAnchor),
                runningLayerView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            self.aiRunningLayerView = runningLayerView

            let divider = MenuBarDividerView(frame: NSRect(x: 0, y: 0, width: 1.5, height: 14))
            divider.style = monitor.menuBarDividerStyle
            divider.translatesAutoresizingMaskIntoConstraints = false
            let divW = divider.widthAnchor.constraint(equalToConstant: monitor.menuBarDividerStyle == .dot ? 3.0 : 1.5)
            NSLayoutConstraint.activate([
                divW,
                divider.heightAnchor.constraint(equalToConstant: 14)
            ])
            divider.isHidden = true
            self.dividerView = divider
            self.dividerWidthConstraint = divW

            let spark = MenuBarSparklineView(frame: NSRect(x: 0, y: 0, width: 22, height: 14))
            spark.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                spark.widthAnchor.constraint(equalToConstant: 22),
                spark.heightAnchor.constraint(equalToConstant: 14)
            ])
            spark.isHidden = !monitor.showMenuBarSparkline
            self.sparklineView = spark

            let cpuSlot = MenuBarMetricSlot(topText: "--%", bottomText: "CPU", monoBottom: false, widthTemplate: "99%")
            let memSlot = MenuBarMetricSlot(topText: "--%", bottomText: "MEM", monoBottom: false, widthTemplate: "99%")
            let netSlot = MenuBarMetricSlot(topText: "↓0K", bottomText: "↑0K", monoBottom: true, widthTemplate: "↓999K")
            let pwrSlot = MenuBarMetricSlot(topText: "--W", bottomText: "--°C", monoBottom: true, widthTemplate: "99.9W")
            let batSlot = MenuBarMetricSlot(topText: "--%", bottomText: "BAT", monoBottom: false, widthTemplate: "99%")

            slots = [
                .cpu: cpuSlot,
                .memory: memSlot,
                .network: netSlot,
                .power: pwrSlot,
                .battery: batSlot
            ]

            var orderedViews: [NSView] = [fallbackImgView, container, divider, spark]
            for metric in MenuBarMetric.allCases {
                if let slot = slots[metric] {
                    slot.stack.isHidden = !monitor.menuBarMetrics.contains(metric)
                    orderedViews.append(slot.stack)
                }
            }

            let hStack = NSStackView(views: orderedViews)
            hStack.orientation = .horizontal
            hStack.alignment = .centerY
            hStack.spacing = 4.0
            hStack.setCustomSpacing(4.0, after: container)
            hStack.setCustomSpacing(4.0, after: divider)
            hStack.detachesHiddenViews = true
            hStack.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(hStack)

            NSLayoutConstraint.activate([
                hStack.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                hStack.centerYAnchor.constraint(equalTo: button.centerYAnchor)
            ])

            self.rootRowStack = hStack
            statusItem.length = 48
        }

        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: showPopoverNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let isClose = (note.userInfo?["action"] as? String) == "close"
            MainActor.assumeIsolated {
                guard let self else { return }
                if isClose {
                    self.closePopover()
                } else if self.popover?.isShown != true {
                    self.togglePopover()
                }
            }
        }

        let nc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isScreenSuspended = true
                    self?.syncAIReadout()
                    self?.aiEngine.setPaused(true)
                }
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isScreenSuspended = false
                    self?.aiEngine.setPaused(false)
                    self?.syncAIReadout()
                }
            }
        )

        Publishers.MergeMany([
            aiEngine.$lastUpdated.map { _ in () }.eraseToAnyPublisher(),
            aiEngine.$activeRunningSessions.map { _ in () }.eraseToAnyPublisher(),
            aiEngine.$menuBarDisplayMode.map { _ in () }.eraseToAnyPublisher(),
            aiEngine.$menuBarCostRange.map { _ in () }.eraseToAnyPublisher()
        ])
        .debounce(for: .milliseconds(40), scheduler: RunLoop.main)
        .sink { [weak self] in
            guard let self else { return }
            self.syncAIReadout()
            self.renderMenuBar(self.lastMenuBarReading)
        }
        .store(in: &cancellables)

        monitor.$showMenuBarECG
            .sink { [weak self] _ in
                guard let self else { return }
                self.syncAIReadout()
                self.renderMenuBar(self.lastMenuBarReading)
            }
            .store(in: &cancellables)

        monitor.onMenuBarUpdate = { [weak self] reading in
            self?.lastMenuBarReading = reading
            self?.renderMenuBar(reading)
        }
        monitor.onAppearanceChanged = { [weak self] mode in
            self?.applyPopoverAppearance(mode)
        }
        monitor.onRequestClosePopover = { [weak self] in
            self?.closePopover()
        }
        monitor.onPopoverPinChanged = { [weak self] pinned in
            self?.applyPopoverPin(pinned)
        }
        monitor.onHotKeyPresetChanged = { [weak self] preset in
            self?.registerGlobalHotKey(preset)
        }
        monitor.onDividerStyleChanged = { [weak self] _ in
            guard let self else { return }
            self.renderMenuBar(self.lastMenuBarReading)
        }

        registerGlobalHotKey(monitor.hotKeyPreset)
        monitor.start()
        syncAIReadout()
        UpdateChecker.shared.scheduleStartupCheckIfNeeded(autoCheckEnabled: monitor.autoCheckUpdates)
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyManager.unregister()
        PulseConfigStore.shared.flushNow()
        if let obs = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { nc.removeObserver(obs) }
        workspaceObservers.removeAll()
        waveTimer?.invalidate()
        monitor.stop()
        aiEngine.stopPolling()
    }

    private func applyPopoverAppearance(_ mode: AppearanceMode) {
        switch mode {
        case .system: popover?.appearance = nil
        case .light: popover?.appearance = NSAppearance(named: .aqua)
        case .dark: popover?.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func applyPopoverPin(_ pinned: Bool) {
        popover?.behavior = pinned ? .applicationDefined : .transient
    }

    private func registerGlobalHotKey(_ preset: GlobalHotKeyPreset) {
        hotKeyManager.register(preset: preset) { [weak self] in
            self?.togglePopover()
        }
    }

    // MARK: - Hybrid AI Menu Bar Readout (Native NSTextField when Idle, White-Wave Sweep when Running)

    private func currentAIBadgeText() -> String {
        switch aiEngine.menuBarDisplayMode {
        case .tokens:
            return AIFormatters.compactTokens(aiEngine.menuBarTokens)
        case .iconOnly, .cost, .tps:
            return AIFormatters.compactUSD(aiEngine.menuBarEstimatedCostUSD)
        }
    }

    private func syncAIReadout() {
        guard let button = statusItem.button,
              let container = aiContainer,
              let aiLabel = aiTextField,
              let runningLayerView = aiRunningLayerView else { return }

        guard monitor.showMenuBarECG else {
            container.isHidden = true
            stopWaveAnimation()
            return
        }
        container.isHidden = false

        let badgeText = currentAIBadgeText()
        if aiLabel.stringValue != badgeText {
            aiLabel.stringValue = badgeText
        }
        let targetW = max(14.0, ceil(aiLabel.intrinsicContentSize.width - 0.5))
        let widthChanged = abs((aiContainerWidth?.constant ?? 0) - targetW) > 0.4
        if widthChanged {
            aiContainerWidth?.constant = targetW
        }

        let runningSessions = aiEngine.activeRunningSessions
        if !runningSessions.isEmpty && !isScreenSuspended {
            let isDark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            var activeProviders: [AIProvider] = []
            for s in runningSessions where !activeProviders.contains(s.provider) {
                activeProviders.append(s.provider)
            }
            let providerKey = activeProviders.map(\.rawValue).joined(separator: "+")
            let cacheKey = "\(badgeText)|\(Int(targetW * 2))|\(providerKey)|\(isDark)"
            if runningFrameKey != cacheKey || runningFrames.isEmpty {
                runningFrames = PulseECGIcon.renderRunningBadgeFrames(
                    text: badgeText,
                    width: targetW,
                    height: 20.0,
                    providers: activeProviders,
                    isDark: isDark,
                    frameCount: 14
                )
                runningFrameKey = cacheKey
                lastFrameIndex = -1
            }

            aiLabel.isHidden = true
            runningLayerView.isHidden = false
            applyCurrentWaveFrame()

            let clampedTPS = max(10.0, min(180.0, aiEngine.liveLatestTPS ?? 45))
            waveSpeed = 0.68 + (clampedTPS - 10.0) / 170.0 * 0.48

            if waveTimer == nil {
                let dt = 0.085
                let t = Timer.scheduledTimer(withTimeInterval: dt, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.advanceWaveFrame(by: dt) }
                }
                t.tolerance = 0.025
                waveTimer = t
            }
        } else {
            stopWaveAnimation()
        }

        if widthChanged {
            renderMenuBar(lastMenuBarReading)
        }
    }

    private func applyCurrentWaveFrame() {
        guard !runningFrames.isEmpty, let layer = aiRunningLayerView?.layer else { return }
        let idx = min(runningFrames.count - 1, max(0, Int(wavePhase * Double(runningFrames.count))))
        if idx != lastFrameIndex {
            lastFrameIndex = idx
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = runningFrames[idx]
            CATransaction.commit()
        }
    }

    private func advanceWaveFrame(by dt: TimeInterval) {
        guard !runningFrames.isEmpty else { return }
        wavePhase = (wavePhase + dt * waveSpeed).truncatingRemainder(dividingBy: 1.0)
        applyCurrentWaveFrame()
    }

    private func stopWaveAnimation() {
        waveTimer?.invalidate()
        waveTimer = nil
        if let runningLayerView = aiRunningLayerView {
            runningLayerView.isHidden = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            runningLayerView.layer?.contents = nil
            CATransaction.commit()
        }
        aiTextField?.isHidden = false
        if !runningFrames.isEmpty {
            runningFrames.removeAll(keepingCapacity: false)
            runningFrameKey = ""
            lastFrameIndex = -1
        }
    }

    // MARK: - Combined Menu Bar Layout

    private func renderMenuBar(_ reading: MenuBarReading) {
        if let button = statusItem.button {
            let isDark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if lastMenuBarIsDark != isDark {
                lastMenuBarIsDark = isDark
                syncAIReadout()
            }
        }
        let activeSet = Set(reading.metrics)
        let hasAIBlock = monitor.showMenuBarECG
        var systemBlocks = 0

        aiContainer?.isHidden = !hasAIBlock

        if reading.showSparkline {
            sparklineView?.isHidden = false
            sparklineView?.values = reading.cpuSparkline
            systemBlocks += 1
        } else {
            sparklineView?.isHidden = true
        }

        for metric in MenuBarMetric.allCases {
            guard let slot = slots[metric] else { continue }
            guard activeSet.contains(metric) else {
                slot.stack.isHidden = true
                continue
            }

            var top = ""
            var bot = ""
            var bucket = 0

            switch metric {
            case .cpu:
                top = "\(reading.cpuPercent)%"
                bot = "CPU"
                bucket = reading.cpuPercent >= 80 ? 2 : (reading.cpuPercent >= 50 ? 1 : 0)
            case .memory:
                let memPct = reading.memoryPercent ?? 0
                top = "\(memPct)%"
                bot = "MEM"
                bucket = memPct >= 88 ? 2 : (memPct >= 75 ? 1 : 0)
            case .network:
                top = "↓" + Formatters.compactMenuSpeed(reading.downloadBytesPerSec ?? 0)
                bot = "↑" + Formatters.compactMenuSpeed(reading.uploadBytesPerSec ?? 0)
                bucket = 0
            case .power:
                top = reading.systemWatts.map { String(format: "%.1fW", $0) } ?? "--W"
                bot = reading.cpuCelsius.map { "\($0)°C" } ?? "--°C"
                let temp = reading.cpuCelsius ?? 0
                bucket = temp >= 82 ? 2 : (temp >= 65 ? 1 : 0)
            case .battery:
                if let bat = reading.batteryPercent {
                    top = "\(bat)%"
                    bot = reading.batteryCharging ? "⚡BAT" : "BAT"
                    bucket = (!reading.batteryCharging && bat <= 20) ? 2 : ((!reading.batteryCharging && bat <= 35) ? 1 : 0)
                } else {
                    slot.stack.isHidden = true
                    continue
                }
            }

            slot.stack.isHidden = false
            slot.topLabel.stringValue = top
            slot.bottomLabel.stringValue = bot
            slot.applyColorBucket(bucket)
            systemBlocks += 1
        }

        let hasBothSides = hasAIBlock && systemBlocks > 0
        let dividerStyle = monitor.menuBarDividerStyle
        let showDivider = hasBothSides && dividerStyle != .none
        dividerView?.style = dividerStyle
        dividerWidthConstraint?.constant = (dividerStyle == .dot) ? 3.0 : 1.5
        dividerView?.isHidden = !showDivider
        if hasBothSides, let container = aiContainer {
            if showDivider {
                rootRowStack?.setCustomSpacing(4.0, after: container)
                let rightGap: CGFloat = reading.showSparkline ? 4.0 : 3.5
                rootRowStack?.setCustomSpacing(rightGap, after: dividerView)
            } else {
                let plainGap: CGFloat = reading.showSparkline ? 6.5 : 5.5
                rootRowStack?.setCustomSpacing(plainGap, after: container)
            }
        }

        let showFallbackIcon = !hasAIBlock && systemBlocks == 0
        fallbackIconView?.isHidden = !showFallbackIcon

        rootRowStack?.layoutSubtreeIfNeeded()
        let exactW = rootRowStack?.fittingSize.width ?? 36
        let clamped = showFallbackIcon ? max(22, ceil(exactW)) : max(14, ceil(exactW - 10.0))
        if abs(clamped - lastAppliedLength) >= 0.5 {
            lastAppliedLength = clamped
            statusItem.length = clamped
        }
    }

    // MARK: - Popover & Idle Memory Reclamation

    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }
        if event.type == .rightMouseUp {
            showContextMenu()
            return
        }
        togglePopover()
    }

    private func togglePopover() {
        if let pop = popover, pop.isShown {
            closePopover()
        } else if let button = statusItem.button {
            syncExternalConfigIfChanged()
            UpdateChecker.shared.checkIfDue(autoCheckEnabled: monitor.autoCheckUpdates)
            idleTeardownWorkItem?.cancel()
            idleTeardownWorkItem = nil
            let pop: NSPopover
            if let existing = popover {
                pop = existing
            } else {
                let created = NSPopover()
                created.behavior = monitor.isPopoverPinned ? .applicationDefined : .transient
                created.animates = false
                created.delegate = self
                popover = created
                pop = created
            }
            if hostingController == nil {
                let hc = NSHostingController(rootView: PopoverView(monitor: monitor, aiEngine: aiEngine))
                hostingController = hc
                pop.contentViewController = hc
            }
            applyPopoverAppearance(monitor.appearanceMode)
            applyPopoverPin(monitor.isPopoverPinned)
            monitor.setPopoverOpen(true)
            aiEngine.setDashboardVisible(true)
            aiEngine.refresh()
            pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate()
        }
    }

    private func closePopover() {
        popover?.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        FloatingTooltip.shared.hide()
        monitor.isPopoverPinned = false
        monitor.setPopoverOpen(false)
        aiEngine.setDashboardVisible(false)

        idleTeardownWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.popover?.isShown != true else { return }
                self.popover?.contentViewController = nil
                self.popover = nil
                self.hostingController = nil
                self.monitor.releaseIdleDashboardMemory()
                self.aiEngine.releaseIdleDashboardMemory()
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        idleTeardownWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    // MARK: - Native Context Menu

    private func showContextMenu() {
        let menu = NSMenu()

        let settingsItem = NSMenuItem(title: "菜单栏设置…", action: #selector(openMenuBarSettingsAction), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let appMenu = NSMenu()
        for mode in AppearanceMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectAppearanceAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (monitor.appearanceMode == mode) ? .on : .off
            appMenu.addItem(item)
        }
        let appParent = NSMenuItem(title: "外观主题", action: nil, keyEquivalent: "")
        appParent.submenu = appMenu
        menu.addItem(appParent)

        let intMenu = NSMenu()
        for opt in RefreshIntervalOption.allCases {
            let item = NSMenuItem(title: opt.title, action: #selector(selectIntervalAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (monitor.refreshInterval == opt) ? .on : .off
            intMenu.addItem(item)
        }
        let intParent = NSMenuItem(title: "采样间隔", action: nil, keyEquivalent: "")
        intParent.submenu = intMenu
        menu.addItem(intParent)

        let alertItem = NSMenuItem(title: "高负载与高温系统告警", action: #selector(toggleAlertsAction), keyEquivalent: "")
        alertItem.target = self
        alertItem.state = monitor.alertsEnabled ? .on : .off
        menu.addItem(alertItem)

        let loginItem = NSMenuItem(title: "登录时自动打开", action: #selector(toggleLaunchAtLoginAction), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = monitor.isLaunchAtLoginEnabled ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let activityItem = NSMenuItem(title: "打开活动监视器", action: #selector(openActivityAction), keyEquivalent: "")
        activityItem.target = self
        menu.addItem(activityItem)

        let updateTitle = UpdateChecker.shared.availableVersion.map { "发现新版本 v\($0) — 前往下载" } ?? "检查更新…"
        let updateItem = NSMenuItem(title: updateTitle, action: #selector(checkUpdatesAction), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        let configItem = NSMenuItem(title: "打开配置文件…", action: #selector(openConfigFileAction), keyEquivalent: "")
        configItem.target = self
        menu.addItem(configItem)

        let quitItem = NSMenuItem(title: "退出 Pulse", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func syncExternalConfigIfChanged() {
        guard let updated = PulseConfigStore.shared.reloadIfModifiedOnDisk() else { return }
        monitor.applyExternalConfig(updated)
        aiEngine.applyExternalConfig(updated)
        syncAIReadout()
        renderMenuBar(lastMenuBarReading)
    }

    @objc private func openConfigFileAction() {
        PulseConfigStore.shared.openConfigFile()
    }

    @objc private func checkUpdatesAction() {
        if UpdateChecker.shared.availableVersion != nil {
            UpdateChecker.shared.openDownload()
            return
        }
        UpdateChecker.shared.checkNow(manual: true)
        monitor.isSettingsExpanded = true
        if popover?.isShown != true { togglePopover() }
    }

    @objc private func openMenuBarSettingsAction() {
        monitor.isSettingsExpanded = true
        if popover?.isShown != true { togglePopover() }
    }

    @objc private func toggleAlertsAction() { monitor.alertsEnabled.toggle() }
    @objc private func toggleLaunchAtLoginAction() { monitor.toggleLaunchAtLogin() }
    @objc private func openActivityAction() { monitor.openActivityMonitor() }
    @objc private func quitAction() { NSApp.terminate(nil) }

    @objc private func selectAppearanceAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = AppearanceMode(rawValue: raw) else { return }
        monitor.appearanceMode = mode
    }

    @objc private func selectIntervalAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Double, let opt = RefreshIntervalOption(rawValue: raw) else { return }
        monitor.refreshInterval = opt
    }
}
