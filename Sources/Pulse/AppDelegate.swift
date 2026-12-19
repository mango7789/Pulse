import AppKit
import Combine
import CoreText
import Darwin
import QuartzCore
import SwiftUI

private let showPopoverNotification = Notification.Name("app.pulse.Pulse.ShowPopover")

// MARK: - Single-View Zero-AutoLayout Menu Bar Canvas

private struct MenuBarSlotRenderItem: Equatable {
    let top: String
    let bottom: String
    let monoBottom: Bool
    let colorBucket: Int // 0 normal, 1 orange, 2 red
    let minWidth: CGFloat
}

private struct MenuBarRenderState: Equatable {
    var showFallbackIcon: Bool = false
    var showAI: Bool = false
    var aiText: String = "$0.00"
    var aiWidth: CGFloat = 38.0
    var aiIsRunning: Bool = false
    var dividerStyle: MenuBarDividerStyle = .line
    var showDivider: Bool = false
    var showSparkline: Bool = false
    var sparklineValues: [UInt8] = []
    var slots: [MenuBarSlotRenderItem] = []
}

@MainActor
private final class MenuBarCanvasView: NSView {
    private static let aiFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
    private static let slotTopFont = NSFont.monospacedDigitSystemFont(ofSize: 9.4, weight: .medium)
    private static let slotBotMonoFont = NSFont.monospacedDigitSystemFont(ofSize: 7.9, weight: .regular)
    private static let slotBotFont = NSFont.systemFont(ofSize: 7.9, weight: .regular)

    private static let centeredParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineBreakMode = .byClipping
        return p
    }()

    private static let fallbackImage: NSImage? = {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let img = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Pulse")?
            .withSymbolConfiguration(cfg)
        img?.isTemplate = true
        return img
    }()

    static let metricMinWidths: [MenuBarMetric: CGFloat] = {
        let templates: [MenuBarMetric: String] = [
            .cpu: "99%",
            .memory: "99%",
            .network: "↓999K",
            .power: "99.9W",
            .battery: "99%"
        ]
        var result: [MenuBarMetric: CGFloat] = [:]
        for (metric, text) in templates {
            let w = ceil((text as NSString).size(withAttributes: [.font: slotTopFont]).width)
            result[metric] = w
        }
        return result
    }()

    static func measureAITextWidth(_ text: String) -> CGFloat {
        let w = (text as NSString).size(withAttributes: [.font: aiFont]).width
        return max(14.0, ceil(w))
    }

    private struct LayoutCache {
        var contentWidth: CGFloat = 0
        var fallbackX: CGFloat? = nil
        var aiRect: CGRect = .zero
        var dividerX: CGFloat? = nil
        var dividerWidth: CGFloat = 0
        var sparklineX: CGFloat? = nil
        var slotFrames: [(x: CGFloat, width: CGFloat, topSize: NSSize, botSize: NSSize)] = []
    }

    private struct SlotGlyphKey: Hashable {
        let text: String
        let isTop: Bool
        let mono: Bool
        let colorBucket: Int
        let isDark: Bool
    }

    private struct CachedGlyphLine {
        let line: CTLine
        let inkBounds: CGRect
    }

    private static let rgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private var glyphCache: [SlotGlyphKey: CachedGlyphLine] = [:]
    private var cachedDividerGradientDark: CGGradient?
    private var cachedDividerGradientLight: CGGradient?

    private var state = MenuBarRenderState()
    private var layout = LayoutCache()
    private var waveFrameDark: CGImage?
    private var waveFrameLight: CGImage?
    private var lastObservedIsDark: Bool?

    /// Dedicated sublayer for running wave frames so frame swaps only update a GPU texture pointer
    /// without invalidating `draw(_:)` (zero NSAttributedString / divider / slot redraws per frame).
    private let waveLayer: CALayer = {
        let l = CALayer()
        l.contentsScale = 2.0
        l.contentsGravity = .resizeAspect
        l.isHidden = true
        l.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "hidden": NSNull()
        ]
        return l
    }()

    /// Called lazily only when the view switches to an appearance whose cached wave frame is missing.
    var onNeedWaveAppearance: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(waveLayer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.addSublayer(waveLayer)
    }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let NSStatusBarButton handle all clicks, right-clicks, and Cmd-drag reordering natively.
        nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncWaveLayerGeometry()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if lastObservedIsDark != isDark {
            lastObservedIsDark = isDark
            if state.showAI && state.aiIsRunning {
                let missing = isDark ? (waveFrameDark == nil) : (waveFrameLight == nil)
                if missing {
                    onNeedWaveAppearance?(isDark)
                }
                syncWaveLayerContents()
            }
            needsDisplay = true
        }
    }

    private func syncWaveLayerGeometry() {
        let showWave = state.showAI && state.aiIsRunning && layout.aiRect.width > 0 && bounds.width > 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        waveLayer.isHidden = !showWave
        if showWave {
            let startX = (bounds.width - layout.contentWidth) * 0.5
            waveLayer.frame = CGRect(
                x: startX + layout.aiRect.minX,
                y: (bounds.height - 20.0) * 0.5,
                width: layout.aiRect.width,
                height: 20.0
            )
        } else {
            waveLayer.contents = nil
        }
        CATransaction.commit()
    }

    private func syncWaveLayerContents() {
        let showWave = state.showAI && state.aiIsRunning && layout.aiRect.width > 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        waveLayer.isHidden = !showWave
        if showWave {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            waveLayer.contents = isDark ? (waveFrameDark ?? waveFrameLight) : (waveFrameLight ?? waveFrameDark)
        } else {
            waveLayer.contents = nil
        }
        CATransaction.commit()
    }

    /// Applies the new display state only when the final visual output actually changed.
    /// Returns the required `statusItem.length` (>= contentWidth so non-key screen replicants never clip).
    func apply(state next: MenuBarRenderState, waveFrameDark nextDark: CGImage?, waveFrameLight nextLight: CGImage?) -> CGFloat {
        let stateChanged = (next != state)
        let frameChanged = (nextDark !== waveFrameDark) || (nextLight !== waveFrameLight)
        guard stateChanged || frameChanged else {
            return requiredLength(for: state, contentWidth: layout.contentWidth)
        }

        if stateChanged {
            state = next
            waveFrameDark = nextDark
            waveFrameLight = nextLight
            recomputeLayout()
            syncWaveLayerGeometry()
            syncWaveLayerContents()
            needsDisplay = true
        } else if frameChanged {
            waveFrameDark = nextDark
            waveFrameLight = nextLight
            syncWaveLayerContents()
        }

        return requiredLength(for: state, contentWidth: layout.contentWidth)
    }

    func updateWaveFrameOnly(dark nextDark: CGImage?, light nextLight: CGImage?) {
        guard (nextDark !== waveFrameDark) || (nextLight !== waveFrameLight) else { return }
        waveFrameDark = nextDark
        waveFrameLight = nextLight
        guard state.showAI && state.aiIsRunning else { return }
        syncWaveLayerContents()
    }

    private func requiredLength(for state: MenuBarRenderState, contentWidth: CGFloat) -> CGFloat {
        if state.showFallbackIcon {
            return max(20.0, ceil(contentWidth))
        }
        // Match exact content width so system status bar padding stays compact while keeping
        // 100% of pixels inside button.bounds (prevents left/right clipping on non-key displays).
        return max(14.0, ceil(contentWidth))
    }

    private func recomputeLayout() {
        var cache = LayoutCache()
        var cursor: CGFloat = 0
        var hasPrevious = false

        func advanceGap(_ gap: CGFloat) {
            if hasPrevious { cursor += gap }
        }

        if state.showFallbackIcon {
            cache.fallbackX = cursor
            cursor += 18.0
            hasPrevious = true
        }

        let hasSystemBlocks = state.showSparkline || !state.slots.isEmpty

        if state.showAI {
            advanceGap(4.0)
            cache.aiRect = CGRect(x: cursor, y: 0, width: state.aiWidth, height: 20.0)
            cursor += state.aiWidth
            hasPrevious = true
        }

        if state.showDivider {
            advanceGap(4.0)
            let divW: CGFloat = (state.dividerStyle == .dot) ? 3.0 : 1.5
            cache.dividerX = cursor
            cache.dividerWidth = divW
            cursor += divW
            hasPrevious = true
        }

        if state.showSparkline {
            if state.showDivider {
                advanceGap(4.0)
            } else if state.showAI && hasSystemBlocks {
                advanceGap(6.5)
            } else {
                advanceGap(4.0)
            }
            cache.sparklineX = cursor
            cursor += 22.0
            hasPrevious = true
        }

        var slotFrames: [(x: CGFloat, width: CGFloat, topSize: NSSize, botSize: NSSize)] = []
        slotFrames.reserveCapacity(state.slots.count)
        for (idx, item) in state.slots.enumerated() {
            if idx == 0 && !state.showSparkline {
                if state.showDivider {
                    advanceGap(4.0)
                } else if state.showAI {
                    advanceGap(5.5)
                } else {
                    advanceGap(4.0)
                }
            } else {
                advanceGap(4.0)
            }

            let topSize = (item.top as NSString).size(withAttributes: [.font: Self.slotTopFont])
            let botFont = item.monoBottom ? Self.slotBotMonoFont : Self.slotBotFont
            let botSize = (item.bottom as NSString).size(withAttributes: [.font: botFont])
            let slotW = max(item.minWidth, ceil(max(topSize.width, botSize.width)))
            slotFrames.append((x: cursor, width: slotW, topSize: topSize, botSize: botSize))
            cursor += slotW
            hasPrevious = true
        }

        cache.slotFrames = slotFrames
        cache.contentWidth = cursor
        self.layout = cache
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let startX = (bounds.width - layout.contentWidth) * 0.5
        let midY = bounds.height * 0.5

        if let fx = layout.fallbackX, let img = Self.fallbackImage {
            let iconRect = NSRect(x: startX + fx, y: (bounds.height - 18.0) * 0.5, width: 18.0, height: 18.0)
            if iconRect.intersects(dirtyRect) {
                img.draw(in: iconRect)
            }
        }

        if state.showAI && !state.aiIsRunning {
            let aiRect = NSRect(
                x: startX + layout.aiRect.minX,
                y: (bounds.height - 20.0) * 0.5,
                width: layout.aiRect.width,
                height: 20.0
            )
            if aiRect.intersects(dirtyRect) {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: Self.aiFont,
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: Self.centeredParagraph
                ]
                let sz = (state.aiText as NSString).size(withAttributes: attrs)
                let textRect = NSRect(
                    x: aiRect.minX,
                    y: aiRect.minY + (aiRect.height - sz.height) * 0.5,
                    width: aiRect.width,
                    height: sz.height
                )
                (state.aiText as NSString).draw(in: textRect, withAttributes: attrs)
            }
        }

        if let dx = layout.dividerX {
            let divRect = NSRect(
                x: startX + dx,
                y: floor(midY - 7.0),
                width: layout.dividerWidth,
                height: 14.0
            )
            if divRect.intersects(dirtyRect) {
                drawDivider(in: divRect, cg: cg)
            }
        }

        if let sx = layout.sparklineX {
            let sparkRect = NSRect(
                x: startX + sx,
                y: floor(midY - 7.0),
                width: 22.0,
                height: 14.0
            )
            if sparkRect.intersects(dirtyRect) {
                drawSparkline(in: sparkRect, cg: cg)
            }
        }

        for (item, frame) in zip(state.slots, layout.slotFrames) {
            let slotRect = NSRect(x: startX + frame.x, y: 0, width: frame.width, height: bounds.height)
            guard slotRect.intersects(dirtyRect) else { continue }
            drawSlot(item: item, frame: frame, in: slotRect, cg: cg)
        }
    }

    private func drawDivider(in rect: NSRect, cg: CGContext) {
        switch state.dividerStyle {
        case .none:
            return
        case .dot:
            let dotSize: CGFloat = 2.6
            let dotRect = CGRect(
                x: rect.minX + (rect.width - dotSize) * 0.5,
                y: rect.minY + (rect.height - dotSize) * 0.5,
                width: dotSize,
                height: dotSize
            )
            cg.saveGState()
            cg.setFillColor(NSColor.labelColor.withAlphaComponent(0.36).cgColor)
            cg.fillEllipse(in: dotRect)
            cg.restoreGState()
        case .line:
            let barW: CGFloat = 0.85
            let barH: CGFloat = 12.5
            let barRect = CGRect(
                x: rect.minX + (rect.width - barW) * 0.5,
                y: rect.minY + (rect.height - barH) * 0.5,
                width: barW,
                height: barH
            )
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let grad: CGGradient?
            if isDark, let cached = cachedDividerGradientDark {
                grad = cached
            } else if !isDark, let cached = cachedDividerGradientLight {
                grad = cached
            } else {
                let clear = NSColor.labelColor.withAlphaComponent(0.0).cgColor
                let mid = NSColor.labelColor.withAlphaComponent(0.38).cgColor
                let peak = NSColor.labelColor.withAlphaComponent(0.44).cgColor
                let colors: [CGColor] = [clear, mid, peak, mid, clear]
                let locs: [CGFloat] = [0.0, 0.30, 0.50, 0.70, 1.0]
                let built = CGGradient(colorsSpace: Self.rgbColorSpace, colors: colors as CFArray, locations: locs)
                if isDark { cachedDividerGradientDark = built } else { cachedDividerGradientLight = built }
                grad = built
            }
            guard let grad else { return }

            cg.saveGState()
            cg.addPath(CGPath(roundedRect: barRect, cornerWidth: barW * 0.5, cornerHeight: barW * 0.5, transform: nil))
            cg.clip()
            cg.drawLinearGradient(
                grad,
                start: CGPoint(x: barRect.midX, y: barRect.minY),
                end: CGPoint(x: barRect.midX, y: barRect.maxY),
                options: []
            )
            cg.restoreGState()
        }
    }

    private func drawSparkline(in rect: NSRect, cg: CGContext) {
        cg.saveGState()
        let borderRect = rect.insetBy(dx: 0.5, dy: 0.5)
        let borderPath = CGPath(roundedRect: borderRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
        cg.addPath(borderPath)
        cg.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.22).cgColor)
        cg.setLineWidth(0.75)
        cg.strokePath()

        let values = state.sparklineValues
        if !values.isEmpty {
            let maxSlots = 12
            let slice = values.suffix(maxSlots)
            let innerW = rect.width - 3.0
            let innerH = rect.height - 3.0
            let barW = innerW / CGFloat(maxSlots)
            let startSlot = maxSlots - slice.count

            let redColor = NSColor.systemRed.withAlphaComponent(0.92).cgColor
            let orangeColor = NSColor.systemOrange.withAlphaComponent(0.88).cgColor
            let normalColor = NSColor.labelColor.withAlphaComponent(0.78).cgColor

            for (i, val) in slice.enumerated() {
                let clamped = min(100, Int(val))
                let barH = max(1.0, innerH * CGFloat(clamped) / 100.0)
                let x = rect.minX + 1.5 + CGFloat(startSlot + i) * barW
                let barRect = CGRect(
                    x: x + 0.25,
                    y: rect.minY + 1.5,
                    width: max(0.8, barW - 0.5),
                    height: barH
                )
                if clamped >= 80 {
                    cg.setFillColor(redColor)
                } else if clamped >= 50 {
                    cg.setFillColor(orangeColor)
                } else {
                    cg.setFillColor(normalColor)
                }
                cg.fill(barRect)
            }
        }
        cg.restoreGState()
    }

    private func cachedGlyphLine(
        text: String,
        isTop: Bool,
        mono: Bool,
        colorBucket: Int,
        isDark: Bool
    ) -> CachedGlyphLine {
        let key = SlotGlyphKey(text: text, isTop: isTop, mono: mono, colorBucket: colorBucket, isDark: isDark)
        if let hit = glyphCache[key] { return hit }

        let color: NSColor
        switch (isTop, colorBucket) {
        case (true, 2): color = NSColor.systemRed.withAlphaComponent(0.96)
        case (false, 2): color = NSColor.systemRed.withAlphaComponent(0.84)
        case (true, 1): color = NSColor.systemOrange.withAlphaComponent(0.92)
        case (false, 1): color = NSColor.systemOrange.withAlphaComponent(0.80)
        case (true, _): color = NSColor.labelColor.withAlphaComponent(0.88)
        case (false, _): color = NSColor.labelColor.withAlphaComponent(0.72)
        }
        let font = isTop ? Self.slotTopFont : (mono ? Self.slotBotMonoFont : Self.slotBotFont)
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: color]
        ))
        let ink = CTLineGetBoundsWithOptions(ctLine, .useGlyphPathBounds)
        let entry = CachedGlyphLine(line: ctLine, inkBounds: ink)
        if glyphCache.count >= 96 {
            glyphCache.removeAll(keepingCapacity: true)
        }
        glyphCache[key] = entry
        return entry
    }

    private func drawSlot(
        item: MenuBarSlotRenderItem,
        frame: (x: CGFloat, width: CGFloat, topSize: NSSize, botSize: NSSize),
        in slotRect: NSRect,
        cg: CGContext
    ) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let topGlyph = cachedGlyphLine(
            text: item.top,
            isTop: true,
            mono: true,
            colorBucket: item.colorBucket,
            isDark: isDark
        )
        let botGlyph = cachedGlyphLine(
            text: item.bottom,
            isTop: false,
            mono: item.monoBottom,
            colorBucket: item.colorBucket,
            isDark: isDark
        )

        // Align both rows by their true optical ink centers (eliminates monospaced "1" left-bearing bias).
        let topInk = topGlyph.inkBounds
        let botInk = botGlyph.inkBounds

        let rowGap: CGFloat = 2.0
        let totalInkH = topInk.height + botInk.height + rowGap
        let inkBottomY = (slotRect.height - totalInkH) * 0.5

        let botBaselineY = inkBottomY - botInk.minY
        let topBaselineY = inkBottomY + botInk.height + rowGap - topInk.minY

        let topOriginX = slotRect.midX - topInk.midX
        let botOriginX = slotRect.midX - botInk.midX

        cg.saveGState()
        cg.textMatrix = .identity
        cg.textPosition = CGPoint(x: topOriginX, y: topBaselineY)
        CTLineDraw(topGlyph.line, cg)
        cg.textPosition = CGPoint(x: botOriginX, y: botBaselineY)
        CTLineDraw(botGlyph.line, cg)
        cg.restoreGState()
    }
}

// MARK: - Unified Pulse AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var canvasView: MenuBarCanvasView!

    private var popover: NSPopover?
    private var hostingController: NSHostingController<PopoverView>?

    private let monitor = SystemMonitor()
    private let aiEngine = MonitorEngine()

    private var lastAppliedLength: CGFloat = -1
    private var lastMenuBarReading = MenuBarReading()
    private var lastMeasuredAIText: String = ""
    private var lastMeasuredAIWidth: CGFloat = 38.0
    private var distributedObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var notificationObservers: [NSObjectProtocol] = []
    private var idleTeardownWorkItem: DispatchWorkItem?
    private var sigtermSource: DispatchSourceSignal?
    private var cancellables = Set<AnyCancellable>()
    private let hotKeyManager = GlobalHotKeyManager()

    // Pre-rendered CGImage running animation state (zero AutoLayout passes, 0 timers & 0 bytes when idle)
    private var waveTimer: Timer?
    private var waveTimerInterval: TimeInterval = 0
    private var wavePhase: Double = 0
    private var waveSpeed: Double = 0.76
    private var runningFrameKey: String = ""
    private var runningFramesDark: [CGImage] = []
    private var runningFramesLight: [CGImage] = []
    private var runningFrameBadgeText: String = ""
    private var runningFrameTargetW: CGFloat = 0
    private var runningFrameProviders: [AIProvider] = []
    private var runningFrameCount: Int = 0
    private var lastFrameIndex: Int = -1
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

        signal(SIGTERM, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler {
            NSApp.terminate(nil)
        }
        termSrc.resume()
        sigtermSource = termSrc

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.title = ""
            button.image = nil

            let canvas = MenuBarCanvasView(frame: button.bounds)
            canvas.autoresizingMask = [.width, .height]
            canvas.onNeedWaveAppearance = { [weak self] isDark in
                self?.ensureWaveAppearance(isDark)
            }
            button.addSubview(canvas)
            self.canvasView = canvas
            statusItem.length = 48
            lastAppliedLength = 48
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
        for sleepName in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            workspaceObservers.append(
                nc.addObserver(forName: sleepName, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.isScreenSuspended = true
                        self?.aiEngine.setPaused(true)
                        self?.refreshMenuBar()
                    }
                }
            )
        }
        for wakeName in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            workspaceObservers.append(
                nc.addObserver(forName: wakeName, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.isScreenSuspended = false
                        self?.aiEngine.setPaused(false)
                        self?.refreshMenuBar()
                    }
                }
            )
        }
        workspaceObservers.append(
            nc.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshMenuBar()
                }
            }
        )

        let center = NotificationCenter.default
        notificationObservers.append(
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshMenuBar()
                }
            }
        )
        notificationObservers.append(
            center.addObserver(
                forName: .NSProcessInfoPowerStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshMenuBar()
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
            self?.refreshMenuBar()
        }
        .store(in: &cancellables)

        monitor.$showMenuBarECG
            .sink { [weak self] _ in
                self?.refreshMenuBar()
            }
            .store(in: &cancellables)

        monitor.onMenuBarUpdate = { [weak self] reading in
            self?.lastMenuBarReading = reading
            self?.refreshMenuBar(reading)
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
            self?.refreshMenuBar()
        }

        registerGlobalHotKey(monitor.hotKeyPreset)
        monitor.start()
        refreshMenuBar()
        UpdateChecker.shared.scheduleStartupCheckIfNeeded(autoCheckEnabled: monitor.autoCheckUpdates)
    }

    func applicationWillTerminate(_ notification: Notification) {
        sigtermSource?.cancel()
        sigtermSource = nil
        hotKeyManager.unregister()
        PulseConfigStore.shared.flushNow()
        if let obs = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { nc.removeObserver(obs) }
        workspaceObservers.removeAll()
        let center = NotificationCenter.default
        for obs in notificationObservers { center.removeObserver(obs) }
        notificationObservers.removeAll()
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

    // MARK: - Unified Menu Bar State & Adaptive Running Wave

    private func currentAIBadgeText() -> String {
        switch aiEngine.menuBarDisplayMode {
        case .tokens:
            return AIFormatters.compactTokens(aiEngine.menuBarTokens)
        case .iconOnly, .cost, .tps:
            return AIFormatters.compactUSD(aiEngine.menuBarEstimatedCostUSD)
        }
    }

    private func waveAnimationProfile() -> (interval: TimeInterval?, tolerance: TimeInterval, frameCount: Int) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled {
            return (nil, 0, 1)
        }
        // Single-view canvas with dedicated CALayer & dual dark/light BGRA caches keeps redraws lightweight.
        if NSScreen.screens.count > 1 {
            return (0.10, 0.02, 12)
        }
        return (0.085, 0.02, 14)
    }

    private func renderWaveFrames(
        badgeText: String,
        targetW: CGFloat,
        providers: [AIProvider],
        isDark: Bool,
        count: Int
    ) -> [CGImage] {
        if count == 1 {
            // Static mid-crest brand highlight frame (0 timers, 0 wakeups)
            let preview = PulseECGIcon.renderRunningBadgeFrames(
                text: badgeText,
                width: targetW,
                height: 20.0,
                providers: providers,
                isDark: isDark,
                frameCount: 3
            )
            return preview.count > 1 ? [preview[1]] : preview
        }
        return PulseECGIcon.renderRunningBadgeFrames(
            text: badgeText,
            width: targetW,
            height: 20.0,
            providers: providers,
            isDark: isDark,
            frameCount: count
        )
    }

    private func ensureWaveAppearance(_ isDark: Bool) {
        guard !runningFrameKey.isEmpty, runningFrameCount > 0 else { return }
        if isDark {
            guard runningFramesDark.isEmpty else { return }
            runningFramesDark = renderWaveFrames(
                badgeText: runningFrameBadgeText,
                targetW: runningFrameTargetW,
                providers: runningFrameProviders,
                isDark: true,
                count: runningFrameCount
            )
        } else {
            guard runningFramesLight.isEmpty else { return }
            runningFramesLight = renderWaveFrames(
                badgeText: runningFrameBadgeText,
                targetW: runningFrameTargetW,
                providers: runningFrameProviders,
                isDark: false,
                count: runningFrameCount
            )
        }
        let totalCount = max(runningFramesDark.count, runningFramesLight.count)
        guard totalCount > 0 else { return }
        let idx = min(totalCount - 1, max(0, lastFrameIndex >= 0 ? lastFrameIndex : Int(wavePhase * Double(totalCount))))
        canvasView?.updateWaveFrameOnly(
            dark: idx < runningFramesDark.count ? runningFramesDark[idx] : nil,
            light: idx < runningFramesLight.count ? runningFramesLight[idx] : nil
        )
    }

    private func syncRunningWaveFrames(badgeText: String, targetW: CGFloat) -> (isRunning: Bool, dark: CGImage?, light: CGImage?) {
        guard monitor.showMenuBarECG, let button = statusItem.button else {
            stopWaveAnimation()
            return (false, nil, nil)
        }

        let runningSessions = aiEngine.activeRunningSessions
        guard !runningSessions.isEmpty && !isScreenSuspended else {
            stopWaveAnimation()
            return (false, nil, nil)
        }

        let profile = waveAnimationProfile()
        let isDark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var activeProviders: [AIProvider] = []
        for s in runningSessions where !activeProviders.contains(s.provider) {
            activeProviders.append(s.provider)
        }
        let providerKey = activeProviders.map(\.rawValue).joined(separator: "+")
        let cacheKey = "\(badgeText)|\(Int(targetW * 2))|\(providerKey)|\(profile.frameCount)"

        if runningFrameKey != cacheKey {
            runningFramesDark.removeAll(keepingCapacity: false)
            runningFramesLight.removeAll(keepingCapacity: false)
            runningFrameKey = cacheKey
            runningFrameBadgeText = badgeText
            runningFrameTargetW = targetW
            runningFrameProviders = activeProviders
            runningFrameCount = max(1, profile.frameCount)
            lastFrameIndex = -1
        }

        if isDark && runningFramesDark.isEmpty {
            runningFramesDark = renderWaveFrames(
                badgeText: badgeText,
                targetW: targetW,
                providers: activeProviders,
                isDark: true,
                count: runningFrameCount
            )
        } else if !isDark && runningFramesLight.isEmpty {
            runningFramesLight = renderWaveFrames(
                badgeText: badgeText,
                targetW: targetW,
                providers: activeProviders,
                isDark: false,
                count: runningFrameCount
            )
        }

        let clampedTPS = max(10.0, min(180.0, aiEngine.liveLatestTPS ?? 45))
        waveSpeed = 0.68 + (clampedTPS - 10.0) / 170.0 * 0.48

        let totalCount = max(runningFramesDark.count, runningFramesLight.count)
        guard totalCount > 0 else { return (false, nil, nil) }

        if profile.interval != nil && totalCount > 1 {
            // Align timer interval directly to 1 distinct frame step so every wakeup swaps a frame (zero no-op ticks)
            let dt = max(0.08, min(0.14, 1.0 / (Double(totalCount) * waveSpeed)))
            if waveTimer == nil || abs(waveTimerInterval - dt) > 0.012 {
                waveTimer?.invalidate()
                let t = Timer.scheduledTimer(withTimeInterval: dt, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.stepWaveFrame() }
                }
                t.tolerance = max(0.02, dt * 0.28)
                waveTimer = t
                waveTimerInterval = dt
            }
        } else {
            waveTimer?.invalidate()
            waveTimer = nil
            waveTimerInterval = 0
        }

        let idx = min(totalCount - 1, max(0, lastFrameIndex >= 0 ? lastFrameIndex : Int(wavePhase * Double(totalCount))))
        lastFrameIndex = idx
        return (
            true,
            idx < runningFramesDark.count ? runningFramesDark[idx] : nil,
            idx < runningFramesLight.count ? runningFramesLight[idx] : nil
        )
    }

    private func stepWaveFrame() {
        let totalCount = max(runningFramesDark.count, runningFramesLight.count)
        guard totalCount > 1 else { return }
        let idx = (max(0, lastFrameIndex) + 1) % totalCount
        lastFrameIndex = idx
        wavePhase = Double(idx) / Double(totalCount)
        canvasView?.updateWaveFrameOnly(
            dark: idx < runningFramesDark.count ? runningFramesDark[idx] : nil,
            light: idx < runningFramesLight.count ? runningFramesLight[idx] : nil
        )
    }

    private func stopWaveAnimation() {
        waveTimer?.invalidate()
        waveTimer = nil
        waveTimerInterval = 0
        if !runningFramesDark.isEmpty || !runningFramesLight.isEmpty || !runningFrameKey.isEmpty {
            runningFramesDark.removeAll(keepingCapacity: false)
            runningFramesLight.removeAll(keepingCapacity: false)
            runningFrameKey = ""
            runningFrameBadgeText = ""
            runningFrameTargetW = 0
            runningFrameProviders.removeAll(keepingCapacity: false)
            runningFrameCount = 0
            lastFrameIndex = -1
        }
    }

    private func refreshMenuBar(_ overrideReading: MenuBarReading? = nil) {
        guard let canvasView else { return }
        let reading = overrideReading ?? lastMenuBarReading

        let hasAIBlock = monitor.showMenuBarECG
        let aiText = hasAIBlock ? currentAIBadgeText() : ""
        let aiWidth: CGFloat
        if hasAIBlock {
            if aiText == lastMeasuredAIText {
                aiWidth = lastMeasuredAIWidth
            } else {
                let measured = MenuBarCanvasView.measureAITextWidth(aiText)
                lastMeasuredAIText = aiText
                lastMeasuredAIWidth = measured
                aiWidth = measured
            }
        } else {
            aiWidth = 0
        }
        let wave = syncRunningWaveFrames(badgeText: aiText, targetW: aiWidth)

        let activeSet = Set(reading.metrics)
        var slotItems: [MenuBarSlotRenderItem] = []
        slotItems.reserveCapacity(reading.metrics.count)

        for metric in MenuBarMetric.allCases {
            guard activeSet.contains(metric) else { continue }
            let minW = MenuBarCanvasView.metricMinWidths[metric] ?? 24.0
            switch metric {
            case .cpu:
                let bucket = reading.cpuPercent >= 80 ? 2 : (reading.cpuPercent >= 50 ? 1 : 0)
                slotItems.append(MenuBarSlotRenderItem(
                    top: "\(reading.cpuPercent)%",
                    bottom: "CPU",
                    monoBottom: false,
                    colorBucket: bucket,
                    minWidth: minW
                ))
            case .memory:
                let memPct = reading.memoryPercent ?? 0
                let bucket = memPct >= 88 ? 2 : (memPct >= 75 ? 1 : 0)
                slotItems.append(MenuBarSlotRenderItem(
                    top: "\(memPct)%",
                    bottom: "MEM",
                    monoBottom: false,
                    colorBucket: bucket,
                    minWidth: minW
                ))
            case .network:
                slotItems.append(MenuBarSlotRenderItem(
                    top: "↓" + Formatters.compactMenuSpeed(reading.downloadBytesPerSec ?? 0),
                    bottom: "↑" + Formatters.compactMenuSpeed(reading.uploadBytesPerSec ?? 0),
                    monoBottom: true,
                    colorBucket: 0,
                    minWidth: minW
                ))
            case .power:
                let top = reading.systemWatts.map { String(format: "%.1fW", $0) } ?? "--W"
                let bot = reading.cpuCelsius.map { "\($0)°C" } ?? "--°C"
                let temp = reading.cpuCelsius ?? 0
                let bucket = temp >= 82 ? 2 : (temp >= 65 ? 1 : 0)
                slotItems.append(MenuBarSlotRenderItem(
                    top: top,
                    bottom: bot,
                    monoBottom: true,
                    colorBucket: bucket,
                    minWidth: minW
                ))
            case .battery:
                guard let bat = reading.batteryPercent else { continue }
                let bucket = (!reading.batteryCharging && bat <= 20) ? 2 : ((!reading.batteryCharging && bat <= 35) ? 1 : 0)
                slotItems.append(MenuBarSlotRenderItem(
                    top: "\(bat)%",
                    bottom: reading.batteryCharging ? "⚡BAT" : "BAT",
                    monoBottom: false,
                    colorBucket: bucket,
                    minWidth: minW
                ))
            }
        }

        let systemBlocks = slotItems.count + (reading.showSparkline ? 1 : 0)
        let hasBothSides = hasAIBlock && systemBlocks > 0
        let dividerStyle = monitor.menuBarDividerStyle
        let showDivider = hasBothSides && dividerStyle != .none
        let showFallbackIcon = !hasAIBlock && systemBlocks == 0

        let sparkValues: [UInt8] = reading.showSparkline
            ? reading.cpuSparkline.map { UInt8(min(100, max(0, Int($0.rounded())))) }
            : []

        let state = MenuBarRenderState(
            showFallbackIcon: showFallbackIcon,
            showAI: hasAIBlock,
            aiText: aiText,
            aiWidth: aiWidth,
            aiIsRunning: wave.isRunning,
            dividerStyle: dividerStyle,
            showDivider: showDivider,
            showSparkline: reading.showSparkline,
            sparklineValues: sparkValues,
            slots: slotItems
        )

        let targetLength = canvasView.apply(state: state, waveFrameDark: wave.dark, waveFrameLight: wave.light)
        if abs(targetLength - lastAppliedLength) >= 0.5 {
            lastAppliedLength = targetLength
            statusItem.length = targetLength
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
            aiEngine.refreshIfStale(minInterval: 45)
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
                FloatingTooltip.shared.releaseIdleResources()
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
        refreshMenuBar()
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
