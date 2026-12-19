import AppKit
import CoreGraphics
import Foundation

struct KeystrokeDayEntry: Sendable, Equatable {
    let label: String
    let count: Int
}

struct KeystrokeSnapshot: Sendable, Equatable {
    var isAuthorized: Bool = false
    var todayCount: Int = 0
    var dailyAverage: Int = 0
    var totalCount: Int = 0
    var recentDays: [KeystrokeDayEntry] = []
}

/// Ultra-lightweight privacy-safe daily keystroke counter backed by a listen-only CGEventTap.
/// Listen-only CGEventTap directly matches macOS "Input Monitoring" permission (no Accessibility needed),
/// never reads or stores key characters or key codes, and uses 30s debounced persistence
/// so idle wakeup overhead is strictly zero.
@MainActor
final class KeystrokeMonitor {
    static let shared = KeystrokeMonitor()

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var dailyCounts: [String: Int] = [:]
    private var cachedTodayKey: String = ""
    private var cachedDayEndEpoch: TimeInterval = 0
    private var isDirty: Bool = false
    private var saveWorkItem: DispatchWorkItem?
    private var isAuthorized: Bool = false
    private var cachedSnapshot: KeystrokeSnapshot? = nil

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let shortDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM/dd"
        return f
    }()

    private lazy var storageURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Pulse", isDirectory: true)
            .appendingPathComponent("keystrokes.json")
    }()

    private init() {
        loadFromDisk()
        refreshTodayBoundary(now: Date())
    }

    func start() {
        refreshAuthorizationAndAttachIfNeeded()
    }

    func stop() {
        flushSynchronously()
        detachTap()
    }

    func refreshAuthorizationAndAttachIfNeeded() {
        let granted = CGPreflightListenEventAccess()
        let nextAuth: Bool
        if granted {
            attachTapIfNeeded()
            nextAuth = (eventTap != nil)
        } else {
            detachTap()
            nextAuth = false
        }
        if nextAuth != isAuthorized {
            isAuthorized = nextAuth
            cachedSnapshot = nil
        }
    }

    func requestPermissionAndOpenSettings() {
        _ = CGRequestListenEventAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
        refreshAuthorizationAndAttachIfNeeded()
    }

    func snapshot() -> KeystrokeSnapshot {
        let now = Date()
        ensureCurrentDay(now: now)
        if let hit = cachedSnapshot {
            return hit
        }

        let todayCount = dailyCounts[cachedTodayKey] ?? 0
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: now)

        var recent: [KeystrokeDayEntry] = []
        recent.reserveCapacity(7)
        for offset in (0..<7).reversed() {
            if let d = cal.date(byAdding: .day, value: -offset, to: todayStart) {
                let key = Self.dayKeyFormatter.string(from: d)
                let label = Self.shortDayFormatter.string(from: d)
                recent.append(KeystrokeDayEntry(label: label, count: dailyCounts[key] ?? 0))
            }
        }

        let total = dailyCounts.values.reduce(0) { $0 + max(0, $1) }
        // Exclude today (incomplete day) from daily average so early-morning typing doesn't drag it down.
        let completedDays = dailyCounts.compactMap { key, count -> Int? in
            guard count > 0, key < cachedTodayKey else { return nil }
            return count
        }
        let avg: Int
        if completedDays.isEmpty {
            avg = todayCount
        } else {
            let completedTotal = completedDays.reduce(0, +)
            avg = Int((Double(completedTotal) / Double(completedDays.count)).rounded())
        }

        let snap = KeystrokeSnapshot(
            isAuthorized: isAuthorized,
            todayCount: todayCount,
            dailyAverage: avg,
            totalCount: total,
            recentDays: recent
        )
        cachedSnapshot = snap
        return snap
    }

    func flushIfNeeded() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard isDirty else { return }
        isDirty = false
        let snapshotToSave = dailyCounts
        let url = storageURL
        DispatchQueue.global(qos: .utility).async {
            Self.writeToDisk(snapshotToSave, url: url)
        }
    }

    func flushSynchronously() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard isDirty else { return }
        isDirty = false
        Self.writeToDisk(dailyCounts, url: storageURL)
    }

    // MARK: - Listen-Only CGEventTap Setup

    private func attachTapIfNeeded() {
        if let tap = eventTap {
            if !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let userInfo {
                        let monitor = Unmanaged<KeystrokeMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                        DispatchQueue.main.async {
                            monitor.reenableTapIfPresent()
                        }
                    }
                    return Unmanaged.passUnretained(event)
                }

                guard type == .keyDown else {
                    return Unmanaged.passUnretained(event)
                }

                // Ignore auto-repeat while holding a key down.
                if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                    return Unmanaged.passUnretained(event)
                }

                // Exclude Cmd/Ctrl shortcuts so the counter reflects typing rather than hotkeys.
                let flags = event.flags
                if flags.contains(.maskCommand) || flags.contains(.maskControl) {
                    return Unmanaged.passUnretained(event)
                }

                if let userInfo {
                    let monitor = Unmanaged<KeystrokeMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                    DispatchQueue.main.async {
                        monitor.incrementTodayCount()
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
    }

    private func reenableTapIfPresent() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func detachTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    private func incrementTodayCount() {
        let now = Date()
        ensureCurrentDay(now: now)
        dailyCounts[cachedTodayKey, default: 0] += 1
        cachedSnapshot = nil
        isDirty = true
        scheduleDebouncedSave()
    }

    private func ensureCurrentDay(now: Date) {
        if now.timeIntervalSince1970 >= cachedDayEndEpoch || cachedTodayKey.isEmpty {
            refreshTodayBoundary(now: now)
        }
    }

    private func refreshTodayBoundary(now: Date) {
        let cal = Calendar.current
        let start = cal.startOfDay(for: now)
        let next = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86400)
        cachedTodayKey = Self.dayKeyFormatter.string(from: start)
        cachedDayEndEpoch = next.timeIntervalSince1970
        cachedSnapshot = nil
    }

    private func scheduleDebouncedSave() {
        guard saveWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flushIfNeeded()
            }
        }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: item)
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return
        }
        dailyCounts = decoded
    }

    private nonisolated static func writeToDisk(_ counts: [String: Int], url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(counts) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
