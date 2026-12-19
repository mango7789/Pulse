import Darwin
import Foundation

enum AIProvider: String, CaseIterable, Identifiable, Sendable {
    case gpt = "GPT"
    case gemini = "Gemini"
    case claude = "Claude"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gpt: return "GPT (Codex)"
        case .gemini: return "Gemini (Antigravity)"
        case .claude: return "Claude (Claude Code)"
        }
    }

    var shortName: String { rawValue }
}

enum SessionActivityState: Equatable, Sendable {
    case idle
    case completed
    case stalled(minutes: Int)
    case running(detail: String)
    case needsAction(reason: String)

    var priority: Int {
        switch self {
        case .idle, .completed: return 0
        case .stalled: return 1
        case .running: return 2
        case .needsAction: return 3
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var isNeedsAction: Bool {
        if case .needsAction = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .idle: return "空闲"
        case .completed: return "已完成"
        case .stalled(let minutes): return "暂无新输出 · 已等待 \(minutes) 分钟"
        case .running(let detail): return detail.isEmpty ? "运行中" : detail
        case .needsAction(let reason): return reason.isEmpty ? "等待操作" : reason
        }
    }
}

struct RequestRecord: Sendable {
    let timestampEpoch: Double
    let inputTokens: Int
    let cachedTokens: Int
    let outputTokens: Int
    private var tpsRaw: Float
    private var requestCountRaw: Int32 = 1
    let modelID: UInt32
    var projectID: UInt32
    private var extraID: UInt32 = 0
    var hostID: UInt16
    let provider: AIProvider
    var isDetail: Bool = true

    init(
        provider: AIProvider,
        model: String,
        timestamp: Date,
        inputTokens: Int,
        cachedTokens: Int,
        outputTokens: Int,
        tps: Double? = nil,
        host: String? = nil,
        project: Project = .unknown
    ) {
        let pool = AIInternPool.shared
        self.provider = provider
        self.modelID = pool.internModel(model)
        self.timestampEpoch = timestamp.timeIntervalSince1970
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
        self.tpsRaw = tps.map(Float.init) ?? -1
        self.hostID = pool.internHost(host)
        self.projectID = pool.internProject(project)
    }

    init(
        provider: AIProvider,
        modelID: UInt32,
        timestampEpoch: Double,
        inputTokens: Int,
        cachedTokens: Int,
        outputTokens: Int,
        tpsRaw: Float,
        hostID: UInt16 = 0,
        projectID: UInt32 = 0
    ) {
        self.provider = provider
        self.modelID = modelID
        self.timestampEpoch = timestampEpoch
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
        self.tpsRaw = tpsRaw
        self.hostID = hostID
        self.projectID = projectID
    }

    var model: String { AIInternPool.shared.model(for: modelID) }
    var timestamp: Date { Date(timeIntervalSince1970: timestampEpoch) }

    var host: String? {
        get { AIInternPool.shared.host(for: hostID) }
        set { hostID = AIInternPool.shared.internHost(newValue) }
    }

    var project: Project {
        get { AIInternPool.shared.project(for: projectID) }
        set { projectID = AIInternPool.shared.internProject(newValue) }
    }

    var rawTPS: Float { tpsRaw }

    var tps: Double? {
        get { tpsRaw >= 0 ? Double(tpsRaw) : nil }
        set { tpsRaw = newValue.map(Float.init) ?? -1 }
    }

    var requestCount: Int {
        get { Int(requestCountRaw) }
        set { requestCountRaw = Int32(clamping: newValue) }
    }

    var measuredRequestCount: Int? {
        get {
            guard extraID != 0 else { return nil }
            let c = AIInternPool.shared.extra(for: extraID).measuredCount
            return c > 0 ? Int(c) : nil
        }
        set {
            var cur = extraID != 0 ? AIInternPool.shared.extra(for: extraID) : RemoteBucketExtra()
            cur.measuredCount = Int32(clamping: newValue ?? 0)
            extraID = AIInternPool.shared.internExtra(cur)
        }
    }

    var billableCachedTokens: Int? {
        get {
            guard extraID != 0 else { return nil }
            let v = AIInternPool.shared.extra(for: extraID).billableCached
            return v >= 0 ? v : nil
        }
        set {
            var cur = extraID != 0 ? AIInternPool.shared.extra(for: extraID) : RemoteBucketExtra()
            cur.billableCached = newValue ?? -1
            extraID = AIInternPool.shared.internExtra(cur)
        }
    }

    var lastMeasuredTPS: (date: Date, value: Double)? {
        get {
            guard extraID != 0 else { return nil }
            let ext = AIInternPool.shared.extra(for: extraID)
            return ext.lastTPSEpoch > 0 ? (Date(timeIntervalSince1970: ext.lastTPSEpoch), Double(ext.lastTPSValue)) : nil
        }
        set {
            var cur = extraID != 0 ? AIInternPool.shared.extra(for: extraID) : RemoteBucketExtra()
            if let nv = newValue {
                cur.lastTPSEpoch = nv.date.timeIntervalSince1970
                cur.lastTPSValue = Float(nv.value)
            } else {
                cur.lastTPSEpoch = 0
                cur.lastTPSValue = 0
            }
            extraID = AIInternPool.shared.internExtra(cur)
        }
    }

    var projectName: String { project.projectName }
    var projectPath: String? { project.projectPath }

    var totalTokens: Int {
        inputTokens + outputTokens
    }

    var measuredTPS: (date: Date, value: Double)? {
        isDetail ? tps.map { (timestamp, $0) } : lastMeasuredTPS
    }
}

struct RemoteBucketExtra: Hashable, Sendable {
    var billableCached: Int = -1
    var lastTPSEpoch: Double = 0
    var lastTPSValue: Float = 0
    var measuredCount: Int32 = 0

    var isDefault: Bool {
        billableCached < 0 && lastTPSEpoch <= 0 && measuredCount <= 0
    }
}

/// Thread-safe global interning tables so `RequestRecord` stays a 56-byte zero-ARC trivial value type.
final class AIInternPool: @unchecked Sendable {
    static let shared = AIInternPool()

    private let lock: UnsafeMutablePointer<os_unfair_lock_s>
    private var models: [String] = [""]
    private var modelToID: [String: UInt32] = ["": 0]

    private var hosts: [String?] = [nil]
    private var hostToID: [String: UInt16] = [:]

    private var projects: [Project] = [.unknown]
    private var projectToID: [Project: UInt32] = [.unknown: 0]

    private var extras: [RemoteBucketExtra] = [RemoteBucketExtra()]
    private var extraToID: [RemoteBucketExtra: UInt32] = [RemoteBucketExtra(): 0]

    private init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock_s())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func internModel(_ raw: String) -> UInt32 {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if let id = modelToID[raw] { return id }
        let id = UInt32(models.count)
        models.append(raw)
        modelToID[raw] = id
        return id
    }

    func model(for id: UInt32) -> String {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let idx = Int(id)
        return idx < models.count ? models[idx] : ""
    }

    func internHost(_ raw: String?) -> UInt16 {
        guard let raw, !raw.isEmpty else { return 0 }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if let id = hostToID[raw] { return id }
        guard hosts.count < Int(UInt16.max) else { return 0 }
        let id = UInt16(hosts.count)
        hosts.append(raw)
        hostToID[raw] = id
        return id
    }

    func host(for id: UInt16) -> String? {
        guard id != 0 else { return nil }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let idx = Int(id)
        return idx < hosts.count ? hosts[idx] : nil
    }

    func internProject(_ proj: Project) -> UInt32 {
        if proj.projectPath == nil && (proj.customName == nil || proj.customName?.isEmpty == true) {
            return 0
        }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if let id = projectToID[proj] { return id }
        let id = UInt32(projects.count)
        projects.append(proj)
        projectToID[proj] = id
        return id
    }

    func project(for id: UInt32) -> Project {
        guard id != 0 else { return .unknown }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let idx = Int(id)
        return idx < projects.count ? projects[idx] : .unknown
    }

    func internExtra(_ extra: RemoteBucketExtra) -> UInt32 {
        if extra.isDefault { return 0 }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if let id = extraToID[extra] { return id }
        if extras.count >= 65_536 {
            extras = [RemoteBucketExtra()]
            extraToID = [RemoteBucketExtra(): 0]
        }
        let id = UInt32(extras.count)
        extras.append(extra)
        extraToID[extra] = id
        return id
    }

    func extra(for id: UInt32) -> RemoteBucketExtra {
        guard id != 0 else { return RemoteBucketExtra() }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let idx = Int(id)
        return idx < extras.count ? extras[idx] : RemoteBucketExtra()
    }
}

extension Sequence where Element == RequestRecord {
    var requestCount: Int { reduce(0) { $0 + $1.requestCount } }

    var latestMeasuredTPS: Double? {
        var latest: (date: Date, value: Double)?
        for record in self {
            guard let sample = record.measuredTPS else { continue }
            if let latest, latest.date >= sample.0 { continue }
            latest = sample
        }
        return latest?.value
    }

    var averageTPS: Double? {
        var sum = 0.0
        var count = 0
        for record in self {
            guard let tps = record.tps else { continue }
            let samples = record.measuredRequestCount ?? record.requestCount
            sum += tps * Double(samples)
            count += samples
        }
        return count > 0 ? sum / Double(count) : nil
    }
}

struct ActiveSession: Identifiable, Equatable, Sendable {
    let id: String
    let provider: AIProvider
    let sourceApp: String
    let title: String
    let model: String
    let state: SessionActivityState
    let updatedAt: Date
    let totalTokens: Int
    let latestTPS: Double?
    var host: String? = nil
    var project = Project.unknown
    var stateLabel: String {
        if host != nil, case .stalled = state {
            return SessionActivityState.stalled(minutes: max(0, Int(Date().timeIntervalSince(updatedAt) / 60))).label
        }
        return state.label
    }
    var projectName: String { project.projectName }
    var projectPath: String? { project.projectPath }
    let lastViewedAt: Date?

    init(
        id: String,
        provider: AIProvider,
        sourceApp: String,
        title: String,
        model: String,
        state: SessionActivityState,
        updatedAt: Date,
        totalTokens: Int,
        latestTPS: Double?,
        lastViewedAt: Date? = nil, project: Project = .unknown, host: String? = nil
    ) {
        self.host = host
        self.project = project
        self.id = id
        self.provider = provider
        self.sourceApp = sourceApp
        self.title = title
        self.model = model
        self.state = state
        self.updatedAt = updatedAt
        self.totalTokens = totalTokens
        self.latestTPS = latestTPS
        self.lastViewedAt = lastViewedAt
    }
}

struct ModelAggregate: Identifiable, Sendable {
    var id: String { "\(provider.rawValue)::\(model)" }
    let provider: AIProvider
    let model: String
    let requestCount: Int
    let inputTokens: Int
    let cachedTokens: Int
    let outputTokens: Int
    let avgTPS: Double?
    let latestTPS: Double?
    let lastActive: Date

    var totalTokens: Int { inputTokens + outputTokens }
}

enum TimeRangeFilter: String, CaseIterable, Identifiable, Sendable {
    case today = "近1天"
    case sevenDays = "7天"
    case thirtyDays = "30天"
    case all = "全部"

    var id: String { rawValue }

    func startDate(at now: Date = Date()) -> Date? {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        switch self {
        case .today:
            return now.addingTimeInterval(-24 * 3600)
        case .sevenDays:
            return cal.date(byAdding: .day, value: -6, to: today)
        case .thirtyDays:
            return cal.date(byAdding: .day, value: -29, to: today)
        case .all:
            return nil
        }
    }
}

enum MenuBarDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case iconOnly = "none"
    case tps = "tps"
    case cost = "cost"
    case tokens = "tokens"

    var id: String { rawValue }
}

enum MenuBarCostRange: String, CaseIterable, Identifiable, Sendable {
    case sevenDays = "7d"
    case thirtyDays = "30d"
    case all = "all"

    var id: String { rawValue }

    var tooltipLabel: String {
        switch self {
        case .sevenDays: return "近 7 天"
        case .thirtyDays: return "近 30 天"
        case .all: return "全部"
        }
    }
}

enum ProviderFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case gpt = "GPT"
    case gemini = "Gemini"
    case claude = "Claude"

    var id: String { rawValue }

    func includes(_ provider: AIProvider) -> Bool {
        self == .all || rawValue == provider.rawValue
    }
}

enum Pricing {
    struct Estimate {
        var estimatedCostUSD = 0.0
        var cacheSavedUSD = 0.0
        var pricedRequests = 0
    }

    private struct Rates {
        let input: Double
        let cached: Double
        let output: Double
        let longContextThreshold: Int
        let longInput: Double
        let longCached: Double
        let longOutput: Double

        init(
            input: Double,
            cached: Double,
            output: Double,
            longContextThreshold: Int = 0,
            longInput: Double = 0,
            longCached: Double = 0,
            longOutput: Double = 0
        ) {
            self.input = input
            self.cached = cached
            self.output = output
            self.longContextThreshold = longContextThreshold
            self.longInput = longInput
            self.longCached = longCached
            self.longOutput = longOutput
        }
    }

    /// Keep amounts in the original integer rate units until all rows have been summed.
    struct Charge {
        var cost = 0.0
        var savings = 0.0
        var count = 0
        var usd: Double { cost / 1_000_000_000 }

        mutating func add(_ charge: Charge) {
            cost += charge.cost
            savings += charge.savings
            count += charge.count
        }
    }

    struct Calculator {
        private var known = [UInt32: Rates]()
        private var unpriced = Set<UInt32>()

        mutating func charge(for record: RequestRecord) -> Charge {
            let mid = record.modelID
            let rates: Rates
            if let cached = known[mid] { rates = cached }
            else if unpriced.contains(mid) { return Charge() }
            else if let rate = Pricing.rates(for: record.model) { known[mid] = rate; rates = rate }
            else { unpriced.insert(mid); return Charge() }

            let perRequestInput = record.isDetail
                ? record.inputTokens
                : record.inputTokens / max(record.requestCount, 1)
            let isLong = rates.longContextThreshold > 0 && perRequestInput > rates.longContextThreshold
            let inRate = isLong ? rates.longInput : rates.input
            let cacheRate = isLong ? rates.longCached : rates.cached
            let outRate = isLong ? rates.longOutput : rates.output

            let cached = Double(record.billableCachedTokens ?? min(max(record.cachedTokens, 0), max(record.inputTokens, 0)))
            let uncached = max(0, Double(record.inputTokens) - cached)
            let output = Double(max(record.outputTokens, 0))
            return Charge(cost: uncached * inRate + cached * cacheRate + output * outRate,
                          savings: cached * (inRate - cacheRate), count: record.requestCount)
        }
    }

    static func estimate(_ records: some Sequence<RequestRecord>) -> Estimate {
        var calculator = Calculator(), total = Charge()
        for record in records { total.add(calculator.charge(for: record)) }
        return Estimate(estimatedCostUSD: total.usd, cacheSavedUSD: total.savings / 1_000_000_000, pricedRequests: total.count)
    }

    // Milli-USD per million tokens, aligned with official provider / LiteLLM rate tables.
    // Claude cache creation counts as uncached input.
    private static func rates(for model: String) -> Rates? {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let modelID = name.split(separator: "/").last.map(String.init) ?? name

        // Gemini family
        if modelID.hasPrefix("gemini") {
            if modelID.contains("4-carbon") {
                return Rates(input: 4000, cached: 200, output: 20000)
            }
            if modelID.contains("4-neon") {
                return Rates(input: 3000, cached: 150, output: 15000)
            }
            if modelID.contains("4-hydrogen") {
                return Rates(input: 1500, cached: 75, output: 7500)
            }
            if modelID.contains("4-helium") {
                return Rates(input: 750, cached: 37.5, output: 3750)
            }
            if modelID.contains("3.8-flash-cyber") {
                return Rates(input: 1500, cached: 150, output: 7500)
            }
            if modelID.contains("3.8-flash") {
                return Rates(input: 750, cached: 75, output: 3750)
            }
            if modelID.contains("3-flash") {
                return Rates(input: 500, cached: 50, output: 3000)
            }
            if modelID.contains("2.5-flash-lite") {
                return Rates(input: 100, cached: 10, output: 400)
            }
            if modelID.contains("2.5-flash") {
                return Rates(input: 300, cached: 30, output: 2500)
            }
            if modelID.contains("2.5-pro") {
                return Rates(input: 1250, cached: 125, output: 10000,
                             longContextThreshold: 200_000, longInput: 2500, longCached: 250, longOutput: 15000)
            }
            if modelID.contains("flash") || modelID.contains("lite") {
                return Rates(input: 300, cached: 30, output: 2500)
            }
            if modelID.contains("ultra") || modelID.contains("tiered-high") {
                return Rates(input: 2500, cached: 250, output: 15000)
            }
            return Rates(input: 1250, cached: 125, output: 10000)
        }

        // GPT-6 / GPT-5.6 / GPT-5.5 / GPT-5 / Codex family
        if modelID.contains("6.3-astra") || modelID.contains("6.2-astra") {
            return Rates(input: 8000, cached: 400, output: 40000,
                         longContextThreshold: 272_000, longInput: 16000, longCached: 800, longOutput: 60000)
        }
        if modelID.contains("6-astra") || modelID.contains("6.0-astra") {
            return Rates(input: 10000, cached: 1000, output: 50000,
                         longContextThreshold: 272_000, longInput: 20000, longCached: 2000, longOutput: 75000)
        }
        if modelID.contains("6.2-sol") || modelID.contains("6.1-sol") {
            return Rates(input: 2000, cached: 100, output: 10000,
                         longContextThreshold: 272_000, longInput: 4000, longCached: 200, longOutput: 15000)
        }
        if modelID.contains("6-sol") || modelID.contains("6.0-sol") {
            return Rates(input: 2000, cached: 200, output: 10000,
                         longContextThreshold: 272_000, longInput: 4000, longCached: 400, longOutput: 15000)
        }
        if modelID.contains("5.6-luna") {
            return Rates(input: 200, cached: 20, output: 1200,
                         longContextThreshold: 272_000, longInput: 400, longCached: 40, longOutput: 1800)
        }
        if modelID.contains("5.6-terra") {
            return Rates(input: 2000, cached: 200, output: 12000,
                         longContextThreshold: 272_000, longInput: 4000, longCached: 400, longOutput: 18000)
        }
        if modelID.contains("5.6-sol") || modelID.hasPrefix("gpt-5.5") {
            return Rates(input: 5000, cached: 500, output: 30000,
                         longContextThreshold: 272_000, longInput: 10000, longCached: 1000, longOutput: 45000)
        }
        if modelID.hasPrefix("gpt-5.4-nano") {
            return Rates(input: 200, cached: 20, output: 1250)
        }
        if modelID.hasPrefix("gpt-5.4-mini") {
            return Rates(input: 750, cached: 75, output: 4500)
        }
        if modelID.hasPrefix("gpt-5.4") {
            return Rates(input: 2500, cached: 250, output: 15000,
                         longContextThreshold: 272_000, longInput: 5000, longCached: 500, longOutput: 22500)
        }
        if modelID.hasPrefix("gpt-5.3") || modelID.hasPrefix("gpt-5.2") {
            return Rates(input: 1750, cached: 175, output: 14000)
        }
        if modelID.hasPrefix("gpt-5-nano") {
            return Rates(input: 50, cached: 5, output: 400)
        }
        if modelID.hasPrefix("gpt-5-mini") {
            return Rates(input: 250, cached: 25, output: 2000)
        }
        if modelID.hasPrefix("gpt-5.1") || modelID.hasPrefix("gpt-5") {
            return Rates(input: 1250, cached: 125, output: 10000)
        }
        if modelID.contains("mini") || modelID.contains("nano") || modelID.contains("luna") || modelID.contains("auto-review") {
            return Rates(input: 250, cached: 25, output: 2000)
        }
        if ["gpt", "o1", "o3", "o4", "codex", "astra", "sol", "terra"].contains(where: { modelID.hasPrefix($0) }) {
            return Rates(input: 2000, cached: 200, output: 10000)
        }

        // Claude family
        if ["claude-opus", "opus"].contains(where: { modelID.hasPrefix($0) }) {
            return Rates(input: 5000, cached: 500, output: 25000)
        }
        if ["claude-sonnet", "sonnet"].contains(where: { modelID.hasPrefix($0) }) {
            return Rates(input: 3000, cached: 300, output: 15000)
        }
        if modelID.contains("haiku-4") {
            return Rates(input: 1000, cached: 100, output: 5000)
        }
        if ["claude-haiku", "haiku"].contains(where: { modelID.hasPrefix($0) }) {
            return Rates(input: 800, cached: 80, output: 4000)
        }
        return nil
    }
}

struct QuotaWindow: Sendable {
    let label: String          // e.g. "5 小时窗口" or "7 天窗口"
    let usedPercent: Double    // 0...100
    let resetsAt: Date?
    let windowMinutes: Int
}

struct CodexQuotaInfo: Sendable {
    let planType: String       // e.g. "prolite", "plus", "pro"
    let primary: QuotaWindow?
    let secondary: QuotaWindow?
    let hasCredits: Bool
    let unlimited: Bool
    let creditBalance: String?
    let recordedAt: Date
}

/// Immutable arrays share their storage with the per-file parser until the next append.
/// When `isDeferredColdPlaceholder` is true, `records` was evicted while the dashboard is closed
/// and `MonitorEngine` reuses its cached `BatchMenuSummary` keyed by `revision` until midnight or popover open.
struct RecordBatch: Sendable {
    let revision: UUID
    let records: [RequestRecord]
    var isDeferredColdPlaceholder: Bool = false
}

/// Session-only log events leave the request revision and sorted history intact.
struct RequestHistory {
    var rows = [RequestRecord]() { didSet { changed = true } }
    private var changed = false
    private var revision = UUID()

    mutating func batch() -> RecordBatch? {
        guard !rows.isEmpty else { return nil }
        if changed { revision = UUID(); changed = false }
        return RecordBatch(revision: revision, records: rows)
    }
}

struct CollectorSnapshot: Sendable {
    let batches: [RecordBatch]
    var records: [RequestRecord] {
        if batches.count == 1 { return batches[0].records }
        return batches.flatMap(\.records)
    }
    let sessions: [ActiveSession]
    let quotaSamples: [CodexQuotaInfo]
    let health: [CollectorHealth]
    let codexQuota: CodexQuotaInfo?

    init(records: [RequestRecord], sessions: [ActiveSession], codexQuota: CodexQuotaInfo? = nil, quotaSamples: [CodexQuotaInfo] = [], health: [CollectorHealth] = []) {
        self.init(batches: records.isEmpty ? [] : [RecordBatch(revision: UUID(), records: records)],
                  sessions: sessions, codexQuota: codexQuota, quotaSamples: quotaSamples, health: health)
    }

    init(batches: [RecordBatch], sessions: [ActiveSession], codexQuota: CodexQuotaInfo? = nil,
         quotaSamples: [CodexQuotaInfo] = [], health: [CollectorHealth] = []) {
        self.quotaSamples = quotaSamples
        self.health = health
        self.batches = batches
        self.sessions = sessions
        self.codexQuota = codexQuota
    }
}

enum AIFormatters {
    static func tokens(_ value: Int) -> String {
        let v = max(0, value)
        if v >= 1_000_000_000_000_000 {
            return String(format: "%.2fP", Double(v) / 1_000_000_000_000_000.0)
        } else if v >= 1_000_000_000_000 {
            return String(format: "%.2fT", Double(v) / 1_000_000_000_000.0)
        } else if v >= 1_000_000_000 {
            return String(format: "%.2fB", Double(v) / 1_000_000_000.0)
        } else if v >= 1_000_000 {
            return String(format: "%.2fM", Double(v) / 1_000_000.0)
        } else if v >= 1_000 {
            return String(format: "%.1fK", Double(v) / 1_000.0)
        }
        return "\(v)"
    }

    static func compactUSD(_ value: Double) -> String {
        let v = max(0, value.isFinite ? value : 0)
        if v == 0 {
            return "$0.00"
        } else if v < 0.01 {
            return "<$0.01"
        } else if v >= 1_000_000_000_000 {
            return String(format: "$%.2fT", v / 1_000_000_000_000.0)
        } else if v >= 1_000_000_000 {
            return String(format: "$%.2fB", v / 1_000_000_000.0)
        } else if v >= 1_000_000 {
            return String(format: "$%.2fM", v / 1_000_000.0)
        } else if v >= 1_000 {
            return String(format: "$%.2fK", v / 1_000.0)
        } else {
            return String(format: "$%.2f", v)
        }
    }

    /// Width-bounded USD string (`<= 6` chars) for compact model/project table columns so names never truncate.
    static func shortUSD(_ value: Double) -> String {
        let v = max(0, value.isFinite ? value : 0)
        if v == 0 { return "$0.00" }
        if v < 0.01 { return "<$0.01" }
        if v >= 1_000 { return compactUSD(v) }
        if v >= 100 { return String(format: "$%.0f", v) }
        if v >= 10 { return String(format: "$%.1f", v) }
        return String(format: "$%.2f", v)
    }

    /// Width-bounded token string (`<= 5` chars) for compact project rows while preserving full precision in tooltips.
    static func shortTokens(_ value: Int) -> String {
        let v = max(0, value)
        if v >= 100_000_000_000 { return String(format: "%.0fB", Double(v) / 1_000_000_000.0) }
        if v >= 10_000_000_000 { return String(format: "%.1fB", Double(v) / 1_000_000_000.0) }
        if v >= 1_000_000_000 { return String(format: "%.2fB", Double(v) / 1_000_000_000.0) }
        if v >= 100_000_000 { return String(format: "%.0fM", Double(v) / 1_000_000.0) }
        if v >= 10_000_000 { return String(format: "%.1fM", Double(v) / 1_000_000.0) }
        if v >= 1_000_000 { return String(format: "%.2fM", Double(v) / 1_000_000.0) }
        if v >= 100_000 { return String(format: "%.0fK", Double(v) / 1_000.0) }
        if v >= 1_000 { return String(format: "%.1fK", Double(v) / 1_000.0) }
        return "\(v)"
    }

    static func compactTokens(_ value: Int) -> String {
        let v = max(0, value)
        if v >= 1_000_000_000_000_000 {
            return String(format: "%.2fP", Double(v) / 1_000_000_000_000_000.0)
        } else if v >= 1_000_000_000_000 {
            return String(format: "%.2fT", Double(v) / 1_000_000_000_000.0)
        } else if v >= 1_000_000_000 {
            return String(format: "%.2fB", Double(v) / 1_000_000_000.0)
        } else if v >= 1_000_000 {
            return String(format: "%.2fM", Double(v) / 1_000_000.0)
        } else if v >= 1_000 {
            return String(format: "%.2fK", Double(v) / 1_000.0)
        } else {
            return "\(v)"
        }
    }

    static func tps(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "--" }
        if value >= 100 {
            return String(format: "%.0f t/s", value)
        }
        return String(format: "%.1f t/s", value)
    }

    static func relativeTime(_ date: Date) -> String {
        let diff = Int(Date().timeIntervalSince(date))
        if diff < 5 { return "刚刚" }
        if diff < 60 { return "\(diff)秒前" }
        if diff < 3600 { return "\(diff / 60)分钟前" }
        if diff < 86400 { return "\(diff / 3600)小时前" }
        return "\(diff / 86400)天前"
    }

    static func parseISO8601(_ str: String) -> Date? {
        var utf8 = str
        if let epoch = utf8.withUTF8({ parseISO8601Epoch($0) }) {
            return Date(timeIntervalSince1970: epoch)
        }
        let text = str.contains(" ") ? str.replacingOccurrences(of: " ", with: "T") : str
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")).parse(text)
    }

    static func parseISO8601Data(_ data: Data) -> Date? {
        let epoch: Double? = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return parseISO8601Epoch(UnsafeBufferPointer(start: base, count: raw.count))
        }
        if let epoch { return Date(timeIntervalSince1970: epoch) }
        guard let str = String(data: data, encoding: .utf8) else { return nil }
        return parseISO8601(str)
    }

    /// Zero-allocation O(1) ASCII ISO-8601 parser (`YYYY-MM-DD[T ]HH:MM:SS[.f+][Z|±HH:?MM]`).
    static func parseISO8601Epoch(_ buf: UnsafeBufferPointer<UInt8>) -> Double? {
        let n = buf.count
        guard n >= 19 else { return nil }

        @inline(__always) func digit(_ idx: Int) -> Int? {
            let b = buf[idx]
            return (b >= 48 && b <= 57) ? Int(b - 48) : nil
        }
        @inline(__always) func two(_ idx: Int) -> Int? {
            guard let a = digit(idx), let b = digit(idx + 1) else { return nil }
            return a * 10 + b
        }
        @inline(__always) func four(_ idx: Int) -> Int? {
            guard let hi = two(idx), let lo = two(idx + 2) else { return nil }
            return hi * 100 + lo
        }

        guard let year = four(0),
              buf[4] == 45, // '-'
              let month = two(5), (1...12).contains(month),
              buf[7] == 45, // '-'
              let day = two(8), (1...31).contains(day),
              (buf[10] == 84 || buf[10] == 116 || buf[10] == 32), // 'T', 't', ' '
              let hour = two(11), (0...23).contains(hour),
              buf[13] == 58, // ':'
              let minute = two(14), (0...59).contains(minute),
              buf[16] == 58, // ':'
              let second = two(17), (0...60).contains(second) else {
            return nil
        }

        var i = 19
        var frac = 0.0
        if i < n && buf[i] == 46 { // '.'
            i += 1
            var scale = 0.1
            var digits = 0
            while i < n, let d = digit(i) {
                if digits < 9 {
                    frac += Double(d) * scale
                    scale *= 0.1
                }
                digits += 1
                i += 1
            }
            guard digits > 0 else { return nil }
        }

        var tzOffsetSec = 0
        if i == n - 1 && (buf[i] == 90 || buf[i] == 122) { // 'Z', 'z'
            i += 1
        } else if i < n && (buf[i] == 43 || buf[i] == 45) { // '+', '-'
            let sign = (buf[i] == 45) ? -1 : 1
            i += 1
            guard i + 2 <= n, let tzH = two(i), (0...23).contains(tzH) else { return nil }
            i += 2
            if i < n && buf[i] == 58 { i += 1 }
            var tzM = 0
            if i + 2 <= n, let m = two(i), (0...59).contains(m) {
                tzM = m
                i += 2
            }
            tzOffsetSec = sign * (tzH * 3600 + tzM * 60)
        } else {
            return nil
        }
        guard i == n else { return nil }

        let yr = year - (month <= 2 ? 1 : 0)
        let era = (yr >= 0 ? yr : yr - 399) / 400
        let yoe = yr - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468
        let totalSec = days * 86400 + hour * 3600 + minute * 60 + min(59, second) - tzOffsetSec
        return Double(totalSec) + frac
    }
}
