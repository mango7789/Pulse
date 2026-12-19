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

    private(set) var dashboardBatches: [RecordBatch] = []
    @Published private(set) var dashboardDataRevision: UInt64 = 0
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

    struct MenuTotals: Sendable, Equatable {
        var week = 0, month = 0, all = 0
        var weekCost = 0.0, monthCost = 0.0, allCost = 0.0
        var latestTPS: Double?
    }

    fileprivate struct BatchMenuSummary: Sendable {
        var week = 0, month = 0, all = 0
        var weekCharge = Pricing.Charge()
        var monthCharge = Pricing.Charge()
        var allCharge = Pricing.Charge()
        var latestTPS: (date: Date, value: Double)?
    }

    struct BatchSummaryCache: Sendable {
        fileprivate var dayStart = Date.distantPast
        fileprivate var zone = TimeZone.current
        fileprivate var entries = [UUID: BatchMenuSummary]()

        fileprivate func isCurrent(at now: Date) -> Bool {
            zone == TimeZone.current && dayStart == Calendar.current.startOfDay(for: now)
        }
    }

    private var menu = MenuTotals()
    private var batchSummaries = BatchSummaryCache()
    private var isDashboardVisible = false
    private var isPaused = false
    private var recordsDirty = false
    private var pendingIdleEviction = false
    private var startupGraceElapsed = false
    private var startupEvictionWorkItem: DispatchWorkItem?
    private var lastFullRefreshAt: Date = .distantPast
    private lazy var watcher = DirectoryWatcher { [weak self] in self?.refresh($0) }
    private var refreshPending = WatcherChangeSet()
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
        scheduleStartupIdleEviction()
    }

    private func scheduleStartupIdleEviction() {
        startupEvictionWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.startupGraceElapsed = true
                guard !self.isDashboardVisible else { return }
                self.releaseIdleDashboardMemory()
            }
        }
        startupEvictionWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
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

    private var hasUnevictedColdMemory: Bool {
        codexCollector.hasResidentColdMemory
            || antigravityCollector.hasResidentColdMemory
            || claudeCollector.hasResidentColdMemory
            || remotes.hasResidentColdMemory
    }

    func releaseIdleDashboardMemory() {
        startupGraceElapsed = true
        guard !isDashboardVisible else {
            pendingIdleEviction = false
            return
        }
        if !dashboardBatches.isEmpty {
            dashboardBatches.removeAll(keepingCapacity: false)
            recordsDirty = true
        }
        if isRefreshing || merging {
            pendingIdleEviction = true
            return
        }
        performColdEvictionNow()
    }

    private func performColdEvictionNow() {
        guard !isDashboardVisible, !isRefreshing, !merging else { return }
        if !dashboardBatches.isEmpty {
            dashboardBatches.removeAll(keepingCapacity: false)
            recordsDirty = true
        }
        guard hasUnevictedColdMemory else {
            pendingIdleEviction = false
            return
        }
        // Only evict cold rows AFTER their BatchMenuSummary is safely cached in `batchSummaries`
        let allBatches = (LocalSource.allCases.compactMap { localSnapshots[$0] } + remotes.cachedSnapshots).flatMap(\.batches)
        guard !allBatches.isEmpty,
              allBatches.allSatisfy({ batchSummaries.entries[$0.revision] != nil }) else {
            return
        }
        pendingIdleEviction = false
        if codexCollector.hasResidentColdMemory {
            localSnapshots[.codex] = codexCollector.evictIdleColdMemory()
        }
        if antigravityCollector.hasResidentColdMemory {
            localSnapshots[.antigravity] = antigravityCollector.evictIdleColdMemory()
        }
        if claudeCollector.hasResidentColdMemory {
            localSnapshots[.claude] = claudeCollector.evictIdleColdMemory()
        }
        remotes.evictIdleColdMemory()
        malloc_zone_pressure_relief(nil, 0)
    }

    private func hydrateAllColdSnapshotsIfNeeded() {
        remotes.hydrateColdMemoryIfNeeded()
        if isRefreshing { return }
        if let hydratedCodex = codexCollector.hydrateColdMemoryIfNeeded() {
            localSnapshots[.codex] = hydratedCodex
        }
        if let hydratedAgy = antigravityCollector.hydrateColdMemoryIfNeeded() {
            localSnapshots[.antigravity] = hydratedAgy
        }
        if let hydratedClaude = claudeCollector.hydrateColdMemoryIfNeeded() {
            localSnapshots[.claude] = hydratedClaude
        }
    }

    func setDashboardVisible(_ visible: Bool) {
        guard isDashboardVisible != visible else { return }
        isDashboardVisible = visible
        if visible {
            pendingIdleEviction = false
            startupEvictionWorkItem?.cancel()
        }
        schedulePollTimer()
        if visible {
            remotes.syncIfStale(minInterval: 60)
        }
        if visible && (recordsDirty || dashboardBatches.isEmpty) {
            hydrateAllColdSnapshotsIfNeeded()
            let snapshots = LocalSource.allCases.compactMap { localSnapshots[$0] } + remotes.cachedSnapshots
            if !snapshots.isEmpty {
                let allBatches = snapshots.flatMap(\.batches)
                let hasUnresolvedPlaceholder = allBatches.contains(where: \.isDeferredColdPlaceholder)
                if !hasUnresolvedPlaceholder, Set(allBatches.map(\.revision)) == recordRevisions {
                    dashboardBatches = allBatches
                    recordsDirty = false
                    dashboardDataRevision &+= 1
                    lastUpdated = Date()
                    return
                }
            }
            mergeSnapshots()
        }
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        remotes.setPaused(paused)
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

    func refresh() {
        lastFullRefreshAt = Date()
        refresh(.allFullScan)
    }

    func refreshIfStale(minInterval: TimeInterval = 45) {
        guard Date().timeIntervalSince(lastFullRefreshAt) >= minInterval else { return }
        refresh()
    }

    private func refresh(_ changes: WatcherChangeSet) {
        guard !changes.isEmpty else { return }
        guard !isRefreshing else { refreshPending.merge(changes); return }
        isRefreshing = true
        if changes.fullScanSources.count == LocalSource.allCases.count {
            lastFullRefreshAt = Date()
        }
        let sources = changes.sources
        let codexPaths = changes.specificPaths(for: .codex)
        let agyPaths = changes.specificPaths(for: .antigravity)
        let claudePaths = changes.specificPaths(for: .claude)
        let codex = codexCollector, agy = antigravityCollector, claude = claudeCollector
        let cached = localSnapshots
        Task {
            let snapshots = await Task.detached(priority: .utility) {
                await withTaskGroup(of: (LocalSource, CollectorSnapshot).self) { group in
                    if sources.contains(.codex) {
                        group.addTask(priority: .utility) {
                            (.codex, autoreleasepool { codex.collect(changedPaths: codexPaths) })
                        }
                    }
                    if sources.contains(.antigravity) {
                        group.addTask(priority: .utility) {
                            (.antigravity, autoreleasepool { agy.collect(changedPaths: agyPaths) })
                        }
                    }
                    if sources.contains(.claude) {
                        group.addTask(priority: .utility) {
                            (.claude, autoreleasepool { claude.collect(changedPaths: claudePaths) })
                        }
                    }
                    var result = cached
                    for await (src, snap) in group {
                        result[src] = snap
                    }
                    return result
                }
            }.value
            localSnapshots = snapshots
            health = LocalSource.allCases.compactMap { localSnapshots[$0] }.flatMap(\.health)
            codexQuota = localSnapshots[.codex]?.codexQuota
            isRefreshing = false
            mergeSnapshots()
            if !refreshPending.isEmpty {
                let pending = refreshPending
                refreshPending = WatcherChangeSet()
                refresh(pending)
            } else if !isDashboardVisible && (pendingIdleEviction || (startupGraceElapsed && hasUnevictedColdMemory)) {
                performColdEvictionNow()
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
                let now = Date()
                let current = batchSummaries.isCurrent(at: now)
                var snapshots = LocalSource.allCases.compactMap { localSnapshots[$0] } + remotes.cachedSnapshots
                if snapshots.contains(where: { snapshot in
                    snapshot.batches.contains { batch in
                        batch.isDeferredColdPlaceholder &&
                            (isDashboardVisible || !current || batchSummaries.entries[batch.revision] == nil)
                    }
                }) {
                    hydrateAllColdSnapshotsIfNeeded()
                    snapshots = LocalSource.allCases.compactMap { localSnapshots[$0] } + remotes.cachedSnapshots
                }

                let previous = recordRevisions, cachedMenu = menu, cachedSummaries = batchSummaries
                let needBatches = isDashboardVisible, dirty = recordsDirty
                let (keys, nextBatches, running, result) = await Task.detached(priority: .utility) { [snapshots] in
                    autoreleasepool {
                        let batches = snapshots.flatMap(\.batches)
                        let keys = Set(batches.map(\.revision))
                        let recordsChanged = keys != previous
                        let shouldSyncBatches = needBatches && (recordsChanged || dirty)
                            && !batches.contains(where: \.isDeferredColdPlaceholder)
                        let running = snapshots.flatMap(\.sessions)
                            .filter { $0.state.isRunning }
                            .sorted {
                                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                                return $0.id < $1.id
                            }
                        let result = !recordsChanged && current
                            ? (cachedMenu, cachedSummaries)
                            : Self.menuTotals(batches: batches, cache: cachedSummaries, now: now)
                        return (keys, shouldSyncBatches ? batches : nil, running, result)
                    }
                }.value
                guard revision == mergeRevision else { continue }
                let sessionsChanged = running != activeRunningSessions
                if sessionsChanged { activeRunningSessions = running }
                guard let (totals, nextSummaries) = result else {
                    if sessionsChanged { lastUpdated = Date() }
                    return
                }
                let recordsChanged = keys != recordRevisions
                recordRevisions = keys
                if let nextBatches {
                    dashboardBatches = nextBatches
                    recordsDirty = false
                    dashboardDataRevision &+= 1
                } else if recordsChanged {
                    recordsDirty = true
                }
                let menuChanged = totals != menu
                menu = totals
                batchSummaries = nextSummaries
                if sessionsChanged || menuChanged || nextBatches != nil {
                    lastUpdated = Date()
                }
                if !isDashboardVisible {
                    if !isRefreshing && (pendingIdleEviction || (startupGraceElapsed && (hasUnevictedColdMemory || !dashboardBatches.isEmpty))) {
                        merging = false
                        performColdEvictionNow()
                        return
                    }
                    if recordsChanged {
                        let now = Date()
                        if now.timeIntervalSince(lastPressureReliefAt) >= 30 {
                            lastPressureReliefAt = now
                            malloc_zone_pressure_relief(nil, 0)
                        }
                    }
                }
                return
            }
        }
    }

    // MARK: - Derived State

    var dashboardRecordCount: Int {
        dashboardBatches.reduce(0) { $0 + $1.records.count }
    }

    var remoteRollingStartEpochs: [UInt16: Double] {
        let pool = AIInternPool.shared
        var map: [UInt16: Double] = [:]
        for (h, d) in remotes.rollingDayStarts {
            let hid = pool.internHost(h)
            if hid != 0 { map[hid] = d.timeIntervalSince1970 }
        }
        return map
    }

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

    nonisolated static func menuTotals(
        batches: [RecordBatch],
        cache: BatchSummaryCache,
        now: Date
    ) -> (MenuTotals, BatchSummaryCache)? {
        let dayStart = Calendar.current.startOfDay(for: now)
        let zone = TimeZone.current
        let week = TimeRangeFilter.sevenDays.startDate(at: now)!
        let month = TimeRangeFilter.thirtyDays.startDate(at: now)!

        let canReuseDateZone = cache.dayStart == dayStart && cache.zone == zone
        var nextEntries = [UUID: BatchMenuSummary]()
        nextEntries.reserveCapacity(batches.count)

        var calculator = Pricing.Calculator()
        var totals = MenuTotals()
        var weekCharge = Pricing.Charge(), monthCharge = Pricing.Charge(), allCharge = Pricing.Charge()
        var latestTPS: (date: Date, value: Double)?

        let weekEpoch = week.timeIntervalSince1970
        let monthEpoch = month.timeIntervalSince1970

        for batch in batches {
            let summary: BatchMenuSummary
            if canReuseDateZone, let cached = cache.entries[batch.revision] {
                summary = cached
            } else {
                // An evicted batch has no rows to count. Keep the last complete menu until hydration succeeds.
                guard !batch.isDeferredColdPlaceholder else { return nil }
                var computed = BatchMenuSummary()
                for r in batch.records {
                    let charge = calculator.charge(for: r)
                    if r.timestampEpoch >= weekEpoch { computed.week += r.totalTokens; computed.weekCharge.add(charge) }
                    if r.timestampEpoch >= monthEpoch { computed.month += r.totalTokens; computed.monthCharge.add(charge) }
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
            totals.week += summary.week
            totals.month += summary.month
            totals.all += summary.all
            weekCharge.add(summary.weekCharge)
            monthCharge.add(summary.monthCharge)
            allCharge.add(summary.allCharge)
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
