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
    let model: String
    let timestamp: Date
    let inputTokens: Int
    let cachedTokens: Int
    let outputTokens: Int
    var host: String?
    var project: Project
    private var billableCachedRaw: Int = -1
    private var lastTPSEpoch: Double = 0
    private var tpsRaw: Float
    private var lastTPSValueRaw: Float = 0
    private var requestCountRaw: Int32 = 1
    private var measuredCountRaw: Int32 = 0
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
        self.provider = provider
        self.model = model
        self.timestamp = timestamp
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
        self.tpsRaw = tps.map(Float.init) ?? -1
        self.host = host
        self.project = project
    }

    var tps: Double? {
        get { tpsRaw >= 0 ? Double(tpsRaw) : nil }
        set { tpsRaw = newValue.map(Float.init) ?? -1 }
    }

    var requestCount: Int {
        get { Int(requestCountRaw) }
        set { requestCountRaw = Int32(clamping: newValue) }
    }

    var measuredRequestCount: Int? {
        get { measuredCountRaw > 0 ? Int(measuredCountRaw) : nil }
        set { measuredCountRaw = Int32(clamping: newValue ?? 0) }
    }

    var billableCachedTokens: Int? {
        get { billableCachedRaw >= 0 ? billableCachedRaw : nil }
        set { billableCachedRaw = newValue ?? -1 }
    }

    var lastMeasuredTPS: (date: Date, value: Double)? {
        get { lastTPSEpoch > 0 ? (Date(timeIntervalSince1970: lastTPSEpoch), Double(lastTPSValueRaw)) : nil }
        set {
            if let nv = newValue {
                lastTPSEpoch = nv.date.timeIntervalSince1970
                lastTPSValueRaw = Float(nv.value)
            } else {
                lastTPSEpoch = 0
                lastTPSValueRaw = 0
            }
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
        private var known = [String: Rates]()
        private var unpriced = Set<String>()

        mutating func charge(for record: RequestRecord) -> Charge {
            let rates: Rates
            if let cached = known[record.model] { rates = cached }
            else if unpriced.contains(record.model) { return Charge() }
            else if let rate = Pricing.rates(for: record.model) { known[record.model] = rate; rates = rate }
            else { unpriced.insert(record.model); return Charge() }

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
struct RecordBatch: Sendable {
    let revision: UUID
    let records: [RequestRecord]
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
        let text = str.contains(" ") ? str.replacingOccurrences(of: " ", with: "T") : str
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")).parse(text)
    }
}
