import AppKit
import Combine
import Darwin
import Foundation

@MainActor
final class MonitorEngine: ObservableObject {
    private var isApplyingExternalConfig = false

    @Published var timeRange: TimeRangeFilter = PulseConfig.decodeTimeRange(PulseConfigStore.shared.config.ai.defaultTimeRange) {
        didSet {
            guard !isApplyingExternalConfig else { return }
            PulseConfigStore.shared.update { $0.ai.defaultTimeRange = PulseConfig.encodeTimeRange(timeRange) }
        }
    }

    @Published var providerFilter: ProviderFilter = PulseConfig.decodeProvider(PulseConfigStore.shared.config.ai.defaultProvider) {
        didSet {
            guard !isApplyingExternalConfig else { return }
            PulseConfigStore.shared.update { $0.ai.defaultProvider = PulseConfig.encodeProvider(providerFilter) }
        }
    }

    @Published var allRecords: [RequestRecord] = []
    @Published private(set) var activeRunningSessions = [ActiveSession]()
    @Published var codexQuota: CodexQuotaInfo? = nil
    @Published var lastUpdated: Date = Date()
    @Published var isRefreshing: Bool = false

    @Published var menuBarDisplayMode: MenuBarDisplayMode = {
        if let mode = MenuBarDisplayMode(rawValue: PulseConfigStore.shared.config.menuBar.aiDisplayMode),
           mode == .cost || mode == .tokens {
            return mode
        }
        return .cost
    }() {
        didSet {
            guard !isApplyingExternalConfig else { return }
            PulseConfigStore.shared.update { $0.menuBar.aiDisplayMode = menuBarDisplayMode.rawValue }
        }
    }

    @Published var menuBarCostRange: MenuBarCostRange = {
        MenuBarCostRange(rawValue: PulseConfigStore.shared.config.menuBar.aiCostRange) ?? .sevenDays
    }() {
        didSet {
            guard !isApplyingExternalConfig else { return }
            PulseConfigStore.shared.update { $0.menuBar.aiCostRange = menuBarCostRange.rawValue }
        }
    }

    @Published var customProjectNames: [String: String] = PulseConfigStore.shared.config.ai.customProjectNames {
        didSet {
            guard !isApplyingExternalConfig else { return }
            PulseConfigStore.shared.update { $0.ai.customProjectNames = customProjectNames }
        }
    }

    func applyExternalConfig(_ cfg: PulseConfig) {
        isApplyingExternalConfig = true
        defer { isApplyingExternalConfig = false }

        let nextRange = PulseConfig.decodeTimeRange(cfg.ai.defaultTimeRange)
        if timeRange != nextRange { timeRange = nextRange }
        let nextProvider = PulseConfig.decodeProvider(cfg.ai.defaultProvider)
        if providerFilter != nextProvider { providerFilter = nextProvider }
        if let nextMode = MenuBarDisplayMode(rawValue: cfg.menuBar.aiDisplayMode),
           nextMode == .cost || nextMode == .tokens,
           menuBarDisplayMode != nextMode {
            menuBarDisplayMode = nextMode
        }
        let nextCostRange = MenuBarCostRange(rawValue: cfg.menuBar.aiCostRange) ?? .sevenDays
        if menuBarCostRange != nextCostRange { menuBarCostRange = nextCostRange }
        if customProjectNames != cfg.ai.customProjectNames { customProjectNames = cfg.ai.customProjectNames }
        remotes.applyExternalConfig(cfg)
    }

    func setCustomProjectName(_ name: String, forPath path: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            customProjectNames.removeValue(forKey: path)
        } else {
            customProjectNames[path] = trimmed
        }
    }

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
        var hostStart: Date? = nil
    }

    private struct BatchSummaryCache: Sendable {
        var dayStart = Date.distantPast
        var zone = TimeZone.current
        var entries = [UUID: BatchMenuSummary]()
    }

    private var menu = MenuTotals()
    private var batchSummaries = BatchSummaryCache()
    private var isDashboardVisible = false
    private var isPaused = false
    private var recordsDirty = false
    private lazy var watcher = DirectoryWatcher { [weak self] in self?.refresh($0) }
    private var refreshPending = Set<LocalSource>()
    @Published private(set) var health: [CollectorHealth] = []
    private let codexCollector = CodexCollector()
    private let antigravityCollector = AntigravityCollector()
    private let claudeCollector = ClaudeCollector()
    let remotes = RemoteSyncManager()
    private var localSnapshots = [LocalSource: CollectorSnapshot]()
    private var recordRevisions = Set<UUID>()
    private var merging = false
    private var lastPressureReliefAt: Date = .distantPast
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
        let interval: TimeInterval = isDashboardVisible ? 20 : 120
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        t.tolerance = isDashboardVisible ? 4.0 : 30.0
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
        if visible {
            remotes.syncIfStale(minInterval: 60)
        }
        if visible && (recordsDirty || allRecords.isEmpty) {
            let snapshots = LocalSource.allCases.compactMap { localSnapshots[$0] } + remotes.cachedSnapshots
            if !snapshots.isEmpty {
                let immediate = autoreleasepool {
                    snapshots
                        .flatMap(\.batches)
                        .flatMap(\.records)
                        .sorted { $0.timestamp > $1.timestamp }
                }
                if !immediate.isEmpty {
                    allRecords = immediate
                    recordsDirty = false
                    lastUpdated = Date()
                }
            }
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
        isRefreshing = true
        let codex = codexCollector, agy = antigravityCollector, claude = claudeCollector
        let cached = localSnapshots
        Task {
            let snapshots = await Task.detached(priority: .utility) {
                var result = cached
                if sources.contains(.codex) { result[.codex] = autoreleasepool { codex.collect() } }
                if sources.contains(.antigravity) { result[.antigravity] = autoreleasepool { agy.collect() } }
                if sources.contains(.claude) { result[.claude] = autoreleasepool { claude.collect() } }
                return result
            }.value
            localSnapshots = snapshots
            health = LocalSource.allCases.compactMap { localSnapshots[$0] }.flatMap(\.health)
            codexQuota = localSnapshots[.codex]?.codexQuota
            mergeSnapshots()
            isRefreshing = false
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
                let (keys, updated, sortedComputed, running, totals, nextSummaries) = await Task.detached(priority: .utility) {
                    autoreleasepool {
                        let batches = snapshots.flatMap(\.batches)
                        let keys = Set(batches.map(\.revision))
                        let recordsChanged = keys != previous
                        let shouldSort = needSorted && (recordsChanged || dirty)
                        let updated: [RequestRecord]? = shouldSort
                            ? batches.flatMap(\.records).sorted { $0.timestamp > $1.timestamp }
                            : nil
                        let running = snapshots.flatMap(\.sessions)
                            .filter { $0.state.isRunning }
                            .sorted {
                                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                                return $0.id < $1.id
                            }
                        let now = Date()
                        let reuse = !recordsChanged && now < cachedMenu.validUntil && now >= cachedMenu.computedAt
                            && starts == cachedMenu.rollingStarts && TimeZone.current == cachedMenu.zone
                        let (totals, nextSummaries): (MenuTotals, BatchSummaryCache) = reuse
                            ? (cachedMenu, cachedSummaries)
                            : Self.menuTotals(batches: batches, cache: cachedSummaries, starts: starts, now: now)
                        return (keys, updated, shouldSort, running, totals, nextSummaries)
                    }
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
                if running != activeRunningSessions {
                    sessionsChanged = true
                    activeRunningSessions = running
                }
                if sortedComputed || sessionsChanged || menuChanged {
                    lastUpdated = Date()
                }
                if !isDashboardVisible && recordsChanged {
                    let now = Date()
                    if now.timeIntervalSince(lastPressureReliefAt) >= 30 {
                        lastPressureReliefAt = now
                        malloc_zone_pressure_relief(nil, 0)
                    }
                }
                return
            }
        }
    }

    // MARK: - Derived State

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

    var menuBarEstimatedCostUSD: Double {
        switch menuBarCostRange {
        case .sevenDays: return menu.weekCost
        case .thirtyDays: return menu.monthCost
        case .all: return menu.allCost
        }
    }

    var menuBarTokens: Int {
        switch menuBarCostRange {
        case .sevenDays: return menu.week
        case .thirtyDays: return menu.month
        case .all: return menu.all
        }
    }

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

        let canReuseDateZone = cache.dayStart == dayStart && cache.zone == zone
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
            let batchHost = batch.records.first?.host
            let batchHostStart = batchHost.flatMap { starts[$0] }
            let summary: BatchMenuSummary
            if canReuseDateZone,
               let cached = cache.entries[batch.revision],
               now < cached.validUntil,
               cached.hostStart == batchHostStart {
                summary = cached
            } else {
                var computed = BatchMenuSummary()
                computed.validUntil = dayEnd
                computed.hostStart = batchHostStart
                for r in batch.records {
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

        let nextCache = BatchSummaryCache(dayStart: dayStart, zone: zone, entries: nextEntries)
        return (totals, nextCache)
    }
}
