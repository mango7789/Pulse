import AppKit
import Darwin
import Foundation
import ServiceManagement
import Combine

@MainActor
final class MonitorEngine: ObservableObject {
    @Published var timeRange: TimeRangeFilter = {
        if let raw = UserDefaults.standard.string(forKey: "Pulse.aiTimeRange"),
           let val = TimeRangeFilter(rawValue: raw) {
            return val
        }
        return .today
    }() {
        didSet {
            UserDefaults.standard.set(timeRange.rawValue, forKey: "Pulse.aiTimeRange")
        }
    }

    @Published var providerFilter: ProviderFilter = {
        if let raw = UserDefaults.standard.string(forKey: "Pulse.aiProviderFilter"),
           let val = ProviderFilter(rawValue: raw),
           val != .claude {
            return val
        }
        return .all
    }() {
        didSet {
            UserDefaults.standard.set(providerFilter.rawValue, forKey: "Pulse.aiProviderFilter")
        }
    }
    @Published var allRecords: [RequestRecord] = []
    @Published var allSessions: [ActiveSession] = []
    @Published var codexQuota: CodexQuotaInfo? = nil
    @Published var lastUpdated: Date = Date()
    @Published var isRefreshing: Bool = false
    @Published var menuBarDisplayMode: MenuBarDisplayMode = {
        if let raw = UserDefaults.standard.string(forKey: "menuBarDisplayMode"),
           let mode = MenuBarDisplayMode(rawValue: raw),
           mode != .iconOnly {
            return mode
        }
        return .cost
    }() {
        didSet {
            UserDefaults.standard.set(menuBarDisplayMode.rawValue, forKey: "menuBarDisplayMode")
        }
    }

    @Published var menuBarCostRange: MenuBarCostRange = {
        if let raw = UserDefaults.standard.string(forKey: "menuBarCostRange"),
           let range = MenuBarCostRange(rawValue: raw) {
            return range
        }
        return .sevenDays
    }() {
        didSet {
            UserDefaults.standard.set(menuBarCostRange.rawValue, forKey: "menuBarCostRange")
        }
    }

    @Published var soundAlertEnabled: Bool = UserDefaults.standard.object(forKey: "soundAlertEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(soundAlertEnabled, forKey: "soundAlertEnabled")
        }
    }

    @Published var customProjectNames: [String: String] =
        (UserDefaults.standard.dictionary(forKey: "customProjectNames") as? [String: String]) ?? [:] {
        didSet {
            UserDefaults.standard.set(customProjectNames, forKey: "customProjectNames")
        }
    }

    func setCustomProjectName(_ name: String, forPath path: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            customProjectNames.removeValue(forKey: path)
        } else {
            customProjectNames[path] = trimmed
        }
    }

    var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }
    var launchAtLoginNeedsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    /// Dismissed alert signatures (sessionId -> updatedAt timestamp) so a dismissed alert
    /// stays quiet until the session updates again.
    @Published private var dismissedAlerts: [String: Date] = [:]
    /// Sessions that transitioned from explicitly completed and haven't been viewed yet.
    @Published private(set) var unreadCompletedSessions: [ActiveSession] = []

    private struct MenuTotals: Sendable, Equatable {
        var day = 0, week = 0, month = 0, all = 0
        var weekCost = 0.0, monthCost = 0.0, allCost = 0.0
        var latestTPS: Double?
        var validUntil = Date.distantPast
        var computedAt = Date.distantPast
        var zone = TimeZone.current
        var rollingStarts = [String: Date]()

        func displayEquals(_ other: MenuTotals) -> Bool {
            day == other.day && week == other.week && month == other.month && all == other.all
                && weekCost == other.weekCost && monthCost == other.monthCost && allCost == other.allCost
                && latestTPS == other.latestTPS
        }
    }
    private struct BatchMenuSummary: Sendable {
        var day = 0, week = 0, month = 0, all = 0
        var weekCharge = Pricing.Charge()
        var monthCharge = Pricing.Charge()
        var allCharge = Pricing.Charge()
        var latestTPS: (date: Date, value: Double)?
        var validUntil = Date.distantFuture
    }
    private struct BatchSummaryCache: Sendable {
        var dayStart = Date.distantPast
        var zone = TimeZone.current
        var rollingStarts = [String: Date]()
        var entries = [UUID: BatchMenuSummary]()
    }
    private var menu = MenuTotals()
    private var batchSummaries = BatchSummaryCache()
    private var isDashboardVisible = false
    private var isPaused = false
    private var recordsDirty = false
    private var seenAlerts = [String: Date]()
    @Published private(set) var activeRunningSessions = [ActiveSession]()
    @Published private(set) var activeNeedsActionSessions = [ActiveSession]()
    private var focusTarget: ActiveSession?
    private struct SessionChanges {
        var byID = [String: ActiveSession]()
        var open = [String: (date: Date, id: String)]()
        var finished = [ActiveSession]()
    }
    private var previousSessions: [String: ActiveSession] = [:]
    private var openSessionIDs = [String: String]()
    private var lastPollStarted = [LocalSource: Date]()
    private lazy var watcher = DirectoryWatcher { [weak self] in self?.refresh($0) }
    private var refreshPending = Set<LocalSource>()
    @Published private(set) var health: [CollectorHealth] = []
    @Published private(set) var quotaWarning = ""
    private var samples: [String: [(Date, Double)]] = [:]
    private var warned = UserDefaults.standard.dictionary(forKey: "quotaWarnedUntil") as? [String: Double] ?? [:]
    private var unreadCompletedAt: [String: Date] = [:]
    private let codexCollector = CodexCollector()
    private let antigravityCollector = AntigravityCollector()
    let remotes = RemoteSyncManager()
    private var localSnapshots = [LocalSource: CollectorSnapshot]()
    private var recordRevisions = Set<UUID>()
    private var merging = false
    private var mergeRevision = 0
    private var timer: Timer?

    init() {
        remotes.onUpdate = { [weak self] in self?.mergeSnapshots() }
        refresh()
        startPolling()
    }

    func startPolling() {
        schedulePollTimer()
        watcher.start()
        remotes.start()
    }

    private func schedulePollTimer() {
        timer?.invalidate()
        guard !isPaused else { timer = nil; return }
        // DirectoryWatcher (FSEvents) handles real-time log updates; fallback timer can stay relaxed
        let interval: TimeInterval = isDashboardVisible ? 20 : 120
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        t.tolerance = isDashboardVisible ? 3.0 : 30.0
        timer = t
    }

    func releaseIdleDashboardMemory() {
        guard !isDashboardVisible else { return }
        if !allRecords.isEmpty {
            allRecords.removeAll(keepingCapacity: false)
            recordsDirty = true
        }
        malloc_zone_pressure_relief(nil, 0)
    }

    func setDashboardVisible(_ visible: Bool) {
        guard isDashboardVisible != visible else { return }
        isDashboardVisible = visible
        schedulePollTimer()
        if visible && recordsDirty {
            mergeSnapshots()
        }
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            timer?.invalidate()
            timer = nil
            watcher.stop()
        } else {
            schedulePollTimer()
            watcher.start()
            refresh()
        }
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
        watcher.stop()
        remotes.stop()
    }

    func refresh() { refresh(Set(LocalSource.allCases)) }

    private func refresh(_ sources: Set<LocalSource>) {
        guard !isRefreshing else { refreshPending.formUnion(sources); return }
        let started = Date()
        isRefreshing = true
        let codex = codexCollector, agy = antigravityCollector
        let cached = localSnapshots, previous = previousSessions, priorPolls = lastPollStarted
        Task {
            let (snapshots, sessions) = await Task.detached(priority: .utility) {
                var result = cached
                if sources.contains(.codex) { result[.codex] = autoreleasepool { codex.collect() } }
                if sources.contains(.antigravity) { result[.antigravity] = autoreleasepool { agy.collect() } }
                return (result, Self.sessionChanges(in: result, previous: previous, pollStarts: priorPolls))
            }.value
            localSnapshots = snapshots
            let local = LocalSource.allCases.compactMap { localSnapshots[$0] }
            updateUnreadCompletedSessions(from: sessions)
            for source in sources { lastPollStarted[source] = started }
            health = local.flatMap(\.health)
            codexQuota = localSnapshots[.codex]?.codexQuota
            mergeSnapshots()
            isRefreshing = false
            if !isDashboardVisible {
                malloc_zone_pressure_relief(nil, 0)
            }
            if !refreshPending.isEmpty {
                let pending = refreshPending
                refreshPending.removeAll()
                refresh(pending)
            }
        }
    }

    private func mergeSnapshots() {
        mergeRevision += 1
        guard !merging else { return }
        merging = true
        Task {
            defer { merging = false }
            while true {
                let revision = mergeRevision
                let snapshots = LocalSource.allCases.compactMap { localSnapshots[$0] } + remotes.cachedSnapshots
                let previous = recordRevisions, cachedMenu = menu, cachedSummaries = batchSummaries
                let needSorted = isDashboardVisible, dirty = recordsDirty
                let starts = remotes.rollingDayStarts
                let (keys, updated, sortedComputed, sessions, totals, nextSummaries) = await Task.detached(priority: .utility) {
                    let batches = snapshots.flatMap(\.batches)
                    let keys = Set(batches.map(\.revision))
                    let recordsChanged = keys != previous
                    let shouldSort = needSorted && (recordsChanged || dirty)
                    let updated = shouldSort
                        ? batches.flatMap(\.records).filter { $0.provider != .claude }.sorted { $0.timestamp > $1.timestamp }
                        : nil
                    let sessions = snapshots.flatMap(\.sessions).filter { $0.provider != .claude }.sorted {
                        if $0.state.priority != $1.state.priority { return $0.state.priority > $1.state.priority }
                        if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                        return $0.id < $1.id
                    }
                    let now = Date()
                    let reuse = !recordsChanged && now < cachedMenu.validUntil && now >= cachedMenu.computedAt
                        && starts == cachedMenu.rollingStarts && TimeZone.current == cachedMenu.zone
                    let (totals, nextSummaries): (MenuTotals, BatchSummaryCache) = reuse
                        ? (cachedMenu, cachedSummaries)
                        : Self.menuTotals(batches: batches, cache: cachedSummaries, starts: starts, now: now)
                    return (keys, updated, shouldSort, sessions, totals, nextSummaries)
                }.value
                guard revision == mergeRevision else { continue }
                let recordsChanged = keys != recordRevisions
                recordRevisions = keys
                if sortedComputed {
                    if let updated { allRecords = updated }
                    recordsDirty = false
                } else if recordsChanged {
                    recordsDirty = true
                }
                let menuChanged = !totals.displayEquals(menu)
                menu = totals
                batchSummaries = nextSummaries
                var sessionsChanged = false
                if sessions != allSessions {
                    sessionsChanged = true
                    allSessions = sessions
                    activeRunningSessions = sessions.filter { $0.state.isRunning }
                    let ids = Set(sessions.map(\.id))
                    seenAlerts = seenAlerts.filter { ids.contains($0.key) }
                    if dismissedAlerts.keys.contains(where: { !ids.contains($0) }) {
                        dismissedAlerts = dismissedAlerts.filter { ids.contains($0.key) }
                    }
                    updateActionSessions()
                }
                if sortedComputed || sessionsChanged || menuChanged {
                    lastUpdated = Date()
                }
                return
            }
        }
    }

    private func updateQuotaWarning(_ quota: CodexQuotaInfo?, samples recent: [CodexQuotaInfo]) {
        let now = Date()
        let previousWarnings = warned
        warned = warned.filter { $0.value > now.timeIntervalSince1970 }
        var messages = [String]()
        var liveKeys = Set<String>()
        var sound = false
        for window in [quota?.primary, quota?.secondary].compactMap({ $0 }) {
            guard let reset = window.resetsAt, reset > now, let date = quota?.recordedAt else { continue }
            let key = "\(window.windowMinutes)/\(reset.timeIntervalSince1970)"
            liveKeys.insert(key)
            let used = max(0, min(100, window.usedPercent))
            var points = samples[key] ?? []
            for sample in recent {
                guard points.last.map({ sample.recordedAt > $0.0 }) ?? true,
                      let value = [sample.primary, sample.secondary].compactMap({ $0 }).first(where: {
                          $0.resetsAt == reset && $0.windowMinutes == window.windowMinutes
                      })?.usedPercent else { continue }
                if let last = points.last, value < last.1 { points.removeAll() }
                points.append((sample.recordedAt, value))
            }
            points = Array(points.filter { date.timeIntervalSince($0.0) <= 3600 }.suffix(12))
            samples[key] = points
            var estimate: Date?
            if let first = points.first, date.timeIntervalSince(first.0) >= 30, used > first.1,
               now.timeIntervalSince(date) < 3600 {
                let seconds = (100 - used) * date.timeIntervalSince(first.0) / (used - first.1)
                let end = date.addingTimeInterval(seconds)
                if end >= now && end < reset { estimate = end }
            }
            guard used >= 85 || estimate != nil else { continue }
            var text = "\(window.label)剩余 \(Int((100 - used).rounded()))%"
            if let estimate { text += " · 预计 " + estimate.formatted(date: .omitted, time: .shortened) + " 耗尽" }
            text += " · " + reset.formatted(date: .abbreviated, time: .shortened) + " 重置"
            messages.append(text)
            if warned[key] == nil { warned[key] = reset.timeIntervalSince1970; sound = true }
        }
        samples = samples.filter { liveKeys.contains($0.key) }
        if warned != previousWarnings { UserDefaults.standard.set(warned, forKey: "quotaWarnedUntil") }
        quotaWarning = messages.joined(separator: " / ")
        if sound && soundAlertEnabled { NSSound(named: "Pop")?.play() }
    }

    func setLaunchAtLogin(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled, service.status != .enabled && service.status != .requiresApproval {
            try service.register()
        } else if !enabled, service.status == .enabled || service.status == .requiresApproval {
            try service.unregister()
        }
    }

    private func playSoundForNewAlerts() {
        var hasNewAlert = false
        for session in activeNeedsActionSessions {
            if seenAlerts[session.id] != session.updatedAt {
                seenAlerts[session.id] = session.updatedAt
                hasNewAlert = true
            }
        }
        if hasNewAlert && soundAlertEnabled {
            NSSound(named: "Pop")?.play()
        }
    }

    func dismissAlert(for session: ActiveSession) {
        dismissedAlerts[session.id] = session.updatedAt
        updateActionSessions()
    }

    func focusRequested(for session: ActiveSession) {
        focusTarget = session
        markCompletedAsRead(sessionId: session.id)
    }

    func markCompletedAsRead(sessionId: String) {
        unreadCompletedSessions.removeAll { $0.id == sessionId }
        unreadCompletedAt.removeValue(forKey: sessionId)
    }

    func markAllCompletedAsRead() {
        guard !unreadCompletedSessions.isEmpty else { return }
        unreadCompletedSessions.removeAll()
        unreadCompletedAt.removeAll()
    }

    private func matchesApp(sourceApp: String, appName: String, bundleIdentifier: String?) -> Bool {
        let lowerName = appName.lowercased()
        let lowerBundle = (bundleIdentifier ?? "").lowercased()
        let isTerminal = ["terminal", "iterm", "warp", "ghostty", "alacritty", "kitty", "wezterm", "cursor"]
            .contains { lowerName.contains($0) || lowerBundle.contains($0) }

        switch sourceApp {
        case "Antigravity":
            return !lowerName.contains("ide") && !lowerBundle.contains("antigravity-ide") && (lowerName.contains("antigravity") || lowerBundle.contains("antigravity"))
        case "Antigravity IDE":
            return lowerName.contains("antigravity ide")
        case "Codex", "Claude Code", "Antigravity CLI":
            return isTerminal
        default:
            return false
        }
    }

    func markCompletedAsRead(forActivatedApp appName: String, bundleIdentifier: String?) {
        if let target = focusTarget {
            if matchesApp(sourceApp: target.sourceApp, appName: appName, bundleIdentifier: bundleIdentifier) { return }
            focusTarget = nil
        }
        guard !unreadCompletedSessions.isEmpty else { return }

        unreadCompletedSessions.removeAll { session in
            guard matchesApp(sourceApp: session.sourceApp, appName: appName, bundleIdentifier: bundleIdentifier) else {
                return false
            }
            guard ["Antigravity", "Antigravity IDE"].contains(session.sourceApp), session.lastViewedAt != nil else { return false }
            // For Antigravity, clear ONLY the conversation that is currently open in that window!
            if openSessionIDs[session.sourceApp] == session.id {
                unreadCompletedAt.removeValue(forKey: session.id)
                return true
            }
            return false
        }
    }

    nonisolated private static func sessionChanges(in snapshots: [LocalSource: CollectorSnapshot],
                                                   previous: [String: ActiveSession],
                                                   pollStarts: [LocalSource: Date]) -> SessionChanges {
        var changes = SessionChanges()
        for source in LocalSource.allCases {
            guard let snapshot = snapshots[source] else { continue }
            for s in snapshot.sessions {
                changes.byID[s.id] = s
                if let viewed = s.lastViewedAt, changes.open[s.sourceApp].map({ viewed > $0.date }) ?? true {
                    changes.open[s.sourceApp] = (viewed, s.id)
                }
                guard let start = pollStarts[source], s.state == .completed else { continue }
                if let viewed = s.lastViewedAt, viewed >= s.updatedAt { continue }
                let old = previous[s.id]
                let transitioned = old.map { $0.state != .completed } ?? false
                // A CLI turn can start and finish between two samples.
                let recent = (old == nil || source != .antigravity) && s.updatedAt >= start && old?.updatedAt != s.updatedAt
                if transitioned || recent { changes.finished.append(s) }
            }
        }
        return changes
    }

    private func updateUnreadCompletedSessions(from changes: SessionChanges) {
        previousSessions = changes.byID
        openSessionIDs = changes.open.mapValues(\.id)
        guard !changes.finished.isEmpty || !unreadCompletedSessions.isEmpty else { return }
        let front = NSWorkspace.shared.frontmostApplication
        func isOpenInFront(_ s: ActiveSession) -> Bool {
            guard openSessionIDs[s.sourceApp] == s.id, let front else { return false }
            return matchesApp(sourceApp: s.sourceApp, appName: front.localizedName ?? "", bundleIdentifier: front.bundleIdentifier)
        }
        var newlyAddedUnread = false
        for s in changes.finished where s.provider != .claude {
            if isOpenInFront(s) { continue }
            let wasPresent = unreadCompletedAt[s.id] == s.updatedAt
            unreadCompletedSessions.removeAll { $0.id == s.id }
            unreadCompletedSessions.insert(s, at: 0)
            unreadCompletedAt[s.id] = s.updatedAt
            if !wasPresent { newlyAddedUnread = true }
        }
        _ = newlyAddedUnread

        // Refresh metadata & auto-clear any specific conversation once viewed or resumed
        let remaining = unreadCompletedSessions.compactMap { unread -> ActiveSession? in
            guard let current = changes.byID[unread.id] else { return unread }
            if current.state != .completed {
                unreadCompletedAt.removeValue(forKey: unread.id)
                return nil
            }
            if let viewed = current.lastViewedAt,
               let doneAt = unreadCompletedAt[unread.id],
               viewed >= doneAt.addingTimeInterval(-1.0) {
                unreadCompletedAt.removeValue(forKey: unread.id)
                return nil
            }
            if focusTarget?.sourceApp != current.sourceApp, isOpenInFront(current) {
                unreadCompletedAt.removeValue(forKey: unread.id)
                return nil
            }
            return current
        }
        if remaining != unreadCompletedSessions { unreadCompletedSessions = remaining }
    }

    // MARK: - Derived State

    private func updateActionSessions() {
        activeNeedsActionSessions = allSessions.filter { session in
            guard session.host == nil, session.state.isNeedsAction else { return false }
            if let dismissedAt = dismissedAlerts[session.id], dismissedAt >= session.updatedAt {
                return false
            }
            return true
        }
    }

    var overallState: SessionActivityState {
        if let first = activeNeedsActionSessions.first {
            return first.state
        }
        if let first = activeRunningSessions.first {
            return first.state
        }
        return .idle
    }

    private func records(in range: TimeRangeFilter, provider: ProviderFilter = .all) -> [RequestRecord] {
        let start = range.startDate()
        let remoteStarts = range == .today ? remotes.rollingDayStarts : [:]
        return allRecords.filter { record in
            let cutoff = record.host.flatMap { remoteStarts[$0] } ?? start
            if let cutoff, record.timestamp < cutoff { return false }
            return provider.includes(record.provider)
        }
    }

    var filteredRecords: [RequestRecord] { records(in: timeRange, provider: providerFilter) }
    var timeFilteredRecordsAllProviders: [RequestRecord] { records(in: timeRange) }

    var totalInputTokens: Int {
        filteredRecords.reduce(0) { $0 + $1.inputTokens }
    }

    var totalCachedTokens: Int {
        filteredRecords.reduce(0) { $0 + $1.cachedTokens }
    }

    var totalOutputTokens: Int {
        filteredRecords.reduce(0) { $0 + $1.outputTokens }
    }

    var totalTokens: Int {
        totalInputTokens + totalOutputTokens
    }

    /// Always computes rolling 24h total tokens (cached per refresh).
    var todayTotalTokens: Int { menu.day }

    /// Always computes 7-day equivalent API cost in USD (matching the 7d panel tab, cached per refresh).
    var last7dEstimatedCostUSD: Double { menu.weekCost }

    /// Menu bar equivalent API cost in USD according to selected menuBarCostRange (cached per refresh).
    var menuBarEstimatedCostUSD: Double {
        switch menuBarCostRange {
        case .sevenDays: return menu.weekCost
        case .thirtyDays: return menu.monthCost
        case .all: return menu.allCost
        }
    }

    /// Menu bar total tokens according to selected menuBarCostRange (cached per refresh).
    var menuBarTokens: Int {
        switch menuBarCostRange {
        case .sevenDays: return menu.week
        case .thirtyDays: return menu.month
        case .all: return menu.all
        }
    }

    /// Unfiltered latest TPS (cached per refresh).
    var liveLatestTPS: Double? { activeRunningSessions.lazy.compactMap(\.latestTPS).first ?? menu.latestTPS }

    nonisolated private static func menuTotals(
        batches: [RecordBatch],
        cache: BatchSummaryCache,
        starts: [String: Date],
        now: Date
    ) -> (MenuTotals, BatchSummaryCache) {
        let calendar = Calendar.current
        let zone = TimeZone.current
        let dayInterval = calendar.dateInterval(of: .day, for: now)
        let dayStart = dayInterval?.start ?? calendar.startOfDay(for: now)
        let dayEnd = dayInterval?.end ?? now
        let day = now.addingTimeInterval(-86400)
        let week = TimeRangeFilter.sevenDays.startDate(at: now)!
        let month = TimeRangeFilter.thirtyDays.startDate(at: now)!

        let canReuseCache = cache.dayStart == dayStart && cache.zone == zone && cache.rollingStarts == starts
        var nextEntries = [UUID: BatchMenuSummary]()
        nextEntries.reserveCapacity(batches.count)

        var calculator = Pricing.Calculator()
        var totals = MenuTotals()
        totals.computedAt = now
        totals.rollingStarts = starts
        totals.zone = zone
        totals.validUntil = dayEnd

        var weekCharge = Pricing.Charge(), monthCharge = Pricing.Charge(), allCharge = Pricing.Charge()
        var latestTPS: (date: Date, value: Double)?

        for batch in batches {
            let summary: BatchMenuSummary
            if canReuseCache, let cached = cache.entries[batch.revision], now < cached.validUntil {
                summary = cached
            } else {
                var computed = BatchMenuSummary()
                computed.validUntil = dayEnd
                for r in batch.records where r.provider != .claude {
                    let charge = calculator.charge(for: r)
                    let hostStart = r.host.flatMap { starts[$0] }
                    if r.timestamp >= (hostStart ?? day) {
                        computed.day += r.totalTokens
                        if hostStart == nil {
                            computed.validUntil = min(computed.validUntil, r.timestamp.addingTimeInterval(86400))
                        }
                    }
                    if r.timestamp >= week { computed.week += r.totalTokens; computed.weekCharge.add(charge) }
                    if r.timestamp >= month { computed.month += r.totalTokens; computed.monthCharge.add(charge) }
                    computed.allCharge.add(charge)
                    computed.all += r.totalTokens
                    if let sample = r.measuredTPS {
                        if computed.latestTPS == nil || sample.date > computed.latestTPS!.date {
                            computed.latestTPS = sample
                        }
                    }
                }
                summary = computed
            }
            nextEntries[batch.revision] = summary
            totals.day += summary.day
            totals.week += summary.week
            totals.month += summary.month
            totals.all += summary.all
            weekCharge.add(summary.weekCharge)
            monthCharge.add(summary.monthCharge)
            allCharge.add(summary.allCharge)
            totals.validUntil = min(totals.validUntil, summary.validUntil)
            if let sample = summary.latestTPS {
                if latestTPS == nil || sample.date > latestTPS!.date {
                    latestTPS = sample
                }
            }
        }

        totals.weekCost = weekCharge.usd
        totals.monthCost = monthCharge.usd
        totals.allCost = allCharge.usd
        totals.latestTPS = latestTPS?.value

        let nextCache = BatchSummaryCache(dayStart: dayStart, zone: zone, rollingStarts: starts, entries: nextEntries)
        return (totals, nextCache)
    }

    var antigravityRecent5hTokens: Int {
        let cutoff = Date().addingTimeInterval(-5 * 3600)
        return allRecords
            .filter { $0.provider == .gemini && $0.timestamp >= cutoff }
            .reduce(0) { $0 + $1.totalTokens }
    }

    var antigravityTodayTokens: Int {
        let start = Calendar.current.startOfDay(for: Date())
        return allRecords
            .filter { $0.provider == .gemini && $0.timestamp >= start }
            .reduce(0) { $0 + $1.totalTokens }
    }

    var averageTPS: Double? {
        filteredRecords.averageTPS
    }

    var latestTPS: Double? {
        filteredRecords.latestMeasuredTPS
    }

    var gptTokensInRange: Int {
        timeFilteredRecordsAllProviders
            .filter { $0.provider == .gpt }
            .reduce(0) { $0 + $1.totalTokens }
    }

    var geminiTokensInRange: Int {
        timeFilteredRecordsAllProviders
            .filter { $0.provider == .gemini }
            .reduce(0) { $0 + $1.totalTokens }
    }

    var claudeTokensInRange: Int {
        timeFilteredRecordsAllProviders
            .filter { $0.provider == .claude }
            .reduce(0) { $0 + $1.totalTokens }
    }

    var modelAggregates: [ModelAggregate] { Self.aggregateModels(filteredRecords) }

    nonisolated static func aggregateModels(_ records: [RequestRecord]) -> [ModelAggregate] {
        struct Key: Hashable {
            let provider: AIProvider
            let model: String
        }
        struct Totals {
            var requests = 0, input = 0, cached = 0, output = 0
            var sumTPS = 0.0, samples = 0
            var latest: (date: Date, value: Double)?
            var lastActive = Date.distantPast

            mutating func add(_ record: RequestRecord) {
                requests += record.requestCount
                input += record.inputTokens
                cached += record.cachedTokens
                output += record.outputTokens
                lastActive = max(lastActive, record.timestamp)
                if let rate = record.tps {
                    let n = record.measuredRequestCount ?? record.requestCount
                    sumTPS += rate * Double(n)
                    samples += n
                }
                if let sample = record.measuredTPS, latest == nil || sample.date > latest!.date { latest = sample }
            }
        }

        var groups = [Key: Totals]()
        for r in records {
            groups[Key(provider: r.provider, model: r.model), default: Totals()].add(r)
        }
        return groups.map { key, t in
            ModelAggregate(provider: key.provider, model: key.model, requestCount: t.requests,
                           inputTokens: t.input, cachedTokens: t.cached, outputTokens: t.output,
                           avgTPS: t.samples > 0 ? t.sumTPS / Double(t.samples) : nil,
                           latestTPS: t.latest?.value, lastActive: t.lastActive)
        }
        .sorted {
            if $0.totalTokens == $1.totalTokens { return $0.id < $1.id }
            return $0.totalTokens > $1.totalTokens
        }
    }

    var filteredSessions: [ActiveSession] {
        allSessions.filter { providerFilter.includes($0.provider) }
    }
}
