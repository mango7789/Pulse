import AppKit
import Foundation
import QuartzCore
import SwiftUI

@MainActor
enum PreviewCaptureRunner {
    struct Options {
        var outputDir: URL
        var warmupSeconds: Double = 12.0
        var appearance: AppearanceMode = .light
        var showSettings: Bool = false
        var tab: String = "all"
        var provider: ProviderFilter = .all
        var format: String = "jpg"

        static func parse(_ args: [String]) -> Options {
            var dir = URL(fileURLWithPath: "/tmp/pulse-previews", isDirectory: true)
            var warmup = 12.0
            var appearance: AppearanceMode = .light
            var showSettings = false
            var tab = "all"
            var provider: ProviderFilter = .all
            var format = "jpg"

            var i = 1
            while i < args.count {
                let arg = args[i]
                switch arg {
                case "--capture-previews":
                    if i + 1 < args.count && !args[i + 1].hasPrefix("--") {
                        dir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
                        i += 1
                    }
                case "--warmup":
                    if i + 1 < args.count, let v = Double(args[i + 1]) {
                        warmup = max(1.0, min(120.0, v))
                        i += 1
                    }
                case "--appearance":
                    if i + 1 < args.count {
                        switch args[i + 1].lowercased() {
                        case "dark": appearance = .dark
                        case "system": appearance = .system
                        default: appearance = .light
                        }
                        i += 1
                    }
                case "--settings":
                    if i + 1 < args.count {
                        showSettings = args[i + 1].lowercased() == "on"
                        i += 1
                    }
                case "--tab":
                    if i + 1 < args.count {
                        tab = args[i + 1].lowercased()
                        i += 1
                    }
                case "--provider":
                    if i + 1 < args.count {
                        provider = PulseConfig.decodeProvider(args[i + 1])
                        i += 1
                    }
                case "--format":
                    if i + 1 < args.count {
                        format = args[i + 1].lowercased() == "png" ? "png" : "jpg"
                        i += 1
                    }
                default:
                    break
                }
                i += 1
            }

            return Options(
                outputDir: dir,
                warmupSeconds: warmup,
                appearance: appearance,
                showSettings: showSettings,
                tab: tab,
                provider: provider,
                format: format
            )
        }
    }

    private static var activeWindow: NSWindow?
    private static var activeMonitor: SystemMonitor?
    private static var activeEngine: MonitorEngine?

    static func run(args: [String]) -> Never {
        let opts = Options.parse(args)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        try? FileManager.default.createDirectory(at: opts.outputDir, withIntermediateDirectories: true)

        let monitor = SystemMonitor()
        let aiEngine = MonitorEngine()
        activeMonitor = monitor
        activeEngine = aiEngine

        // Snapshot user preferences so preview capture never pollutes live settings.
        let savedTab = monitor.activeTab
        let savedSettings = monitor.isSettingsExpanded
        let savedAppearance = monitor.appearanceMode
        let savedInterval = monitor.refreshInterval
        let savedProvider = aiEngine.providerFilter
        let savedRange = aiEngine.timeRange

        let restorePreferences = {
            monitor.activeTab = savedTab
            monitor.isSettingsExpanded = savedSettings
            monitor.appearanceMode = savedAppearance
            monitor.refreshInterval = savedInterval
            aiEngine.providerFilter = savedProvider
            aiEngine.timeRange = savedRange
        }

        monitor.appearanceMode = opts.appearance
        monitor.isSettingsExpanded = opts.showSettings
        monitor.refreshInterval = .fast
        aiEngine.providerFilter = opts.provider
        aiEngine.timeRange = .all

        let captureSystem = (opts.tab == "all" || opts.tab == "system")
        let captureModel = (opts.tab == "all" || opts.tab == "model")
        monitor.activeTab = captureSystem ? 0 : 1

        monitor.start()
        monitor.setPopoverOpen(true)
        aiEngine.startPolling()
        aiEngine.setDashboardVisible(true)

        let rootView = PopoverView(monitor: monitor, aiEngine: aiEngine)
        let hosting = NSHostingView(rootView: rootView)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 486, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = opts.appearance == .dark
            ? NSAppearance(named: .darkAqua)
            : (opts.appearance == .light ? NSAppearance(named: .aqua) : nil)
        window.contentView = hosting
        window.orderBack(nil)
        activeWindow = window

        let finalizeAndExit: (Int32) -> Void = { code in
            monitor.setPopoverOpen(false)
            monitor.stop()
            aiEngine.setDashboardVisible(false)
            aiEngine.stopPolling()
            restorePreferences()
            activeWindow?.orderOut(nil)
            activeWindow = nil
            exit(code)
        }

        let waitForSystem = captureSystem ? opts.warmupSeconds : min(opts.warmupSeconds, 2.5)
        DispatchQueue.main.asyncAfter(deadline: .now() + waitForSystem) {
            if captureSystem {
                monitor.activeTab = 0
                Self.layout(window: window, hosting: hosting)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    Self.layout(window: window, hosting: hosting)
                    let name = "preview-system.\(opts.format)"
                    Self.save(view: hosting, to: opts.outputDir.appendingPathComponent(name), format: opts.format)

                    if captureModel {
                        Self.captureModelTab(
                            monitor: monitor,
                            window: window,
                            hosting: hosting,
                            opts: opts,
                            completion: { finalizeAndExit(0) }
                        )
                    } else {
                        finalizeAndExit(0)
                    }
                }
            } else if captureModel {
                Self.captureModelTab(
                    monitor: monitor,
                    window: window,
                    hosting: hosting,
                    opts: opts,
                    completion: { finalizeAndExit(0) }
                )
            } else {
                finalizeAndExit(0)
            }
        }

        app.run()
        exit(0)
    }

    private static func captureModelTab(
        monitor: SystemMonitor,
        window: NSWindow,
        hosting: NSHostingView<PopoverView>,
        opts: Options,
        completion: @escaping () -> Void
    ) {
        monitor.activeTab = 1
        layout(window: window, hosting: hosting)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            layout(window: window, hosting: hosting)
            let name = "preview-model.\(opts.format)"
            save(view: hosting, to: opts.outputDir.appendingPathComponent(name), format: opts.format)
            completion()
        }
    }

    private static func layout(window: NSWindow, hosting: NSHostingView<PopoverView>) {
        hosting.invalidateIntrinsicContentSize()
        let fit = hosting.fittingSize
        let size = NSSize(width: max(486, ceil(fit.width)), height: max(300, ceil(fit.height)))
        window.setContentSize(size)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        CATransaction.flush()
    }

    private static func save(view: NSView, to url: URL, format: String) {
        let bounds = view.bounds
        let scale: CGFloat = 2.0
        let pxW = max(1, Int(round(bounds.width * scale)))
        let pxH = max(1, Int(round(bounds.height * scale)))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            fputs("PreviewCapture: failed to allocate bitmap rep for \(url.lastPathComponent)\n", stderr)
            return
        }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)

        let data: Data?
        if format == "png" {
            data = rep.representation(using: .png, properties: [:])
        } else {
            data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92])
        }

        if let data {
            do {
                try data.write(to: url, options: .atomic)
                print("Saved \(url.path) (\(pxW)x\(pxH))")
            } catch {
                fputs("PreviewCapture: failed to write \(url.path): \(error)\n", stderr)
            }
        }
    }
}
