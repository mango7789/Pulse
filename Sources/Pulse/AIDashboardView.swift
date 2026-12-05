import AppKit
import SwiftUI

// MARK: - Precomputed AI Dashboard Snapshot (Off-Main-Thread, Zero UI Jank)

private struct AIModelRowData: Identifiable, Sendable {
    let id: String
    let provider: AIProvider
    let model: String
    let tokens: Int
    let costUSD: Double
    let requests: Int
}

private struct AIProjectUsageRow: Identifiable, Sendable {
    let id: String
    let name: String
    let host: String?
    let dominantProvider: AIProvider
    let providers: [AIProvider]
    let tokens: Int
    let costUSD: Double
    let dailyTokens: [Int]
}

private struct MultiMetricHeatmap: Sendable {
    var dayLabels: [String] = []
    var tokensGrid: [[Double]] = []
    var requestsGrid: [[Double]] = []
    var costsGrid: [[Double]] = []
    var maxTokens: Double = 0
    var maxRequests: Double = 0
    var maxCosts: Double = 0
    var dayTokens: [Int] = []
    var dayRequests: [Int] = []
    var dayCosts: [Double] = []
}

private struct AIDashboardComputed: Sendable {
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cachedTokens: Int = 0
    var totalTokens: Int = 0
    var requestCount: Int = 0
    var gptRequests: Int = 0
    var geminiRequests: Int = 0
    var estimatedCostUSD: Double = 0
    var cacheSavedUSD: Double = 0
    var avgTPS: Double? = nil

    var trendRequests: [Double] = []
    var trendTokens: [Double] = []
    var trendCosts: [Double] = []

    var heatmap = MultiMetricHeatmap()
    var models: [AIModelRowData] = []
    var projects: [AIProjectUsageRow] = []

    static func compute(
        rangeRecords: [RequestRecord],
        allProviderRecords: [RequestRecord],
        timeRange: TimeRangeFilter,
        customNames: [String: String]
    ) -> AIDashboardComputed {
        var out = AIDashboardComputed()
        let now = Date()
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let fmt = DateFormatter()
        fmt.dateFormat = "MM/dd"

        let bucketCount: Int
        let isHourlyTrend: Bool
        switch timeRange {
        case .today:
            bucketCount = 24
            isHourlyTrend = true
        case .sevenDays:
            bucketCount = 7
            isHourlyTrend = false
        case .thirtyDays, .all:
            bucketCount = 30
            isHourlyTrend = false
        }

        var tReqs = Array(repeating: 0.0, count: bucketCount)
        var tToks = Array(repeating: 0.0, count: bucketCount)
        var tCosts = Array(repeating: 0.0, count: bucketCount)

        var calc = Pricing.Calculator()
        var totalCharge = Pricing.Charge()
        var tpsSum = 0.0
        var tpsCount = 0

        struct ModelKey: Hashable {
            let provider: AIProvider
            let model: String
        }
        struct ModelAcc {
            var provider: AIProvider
            var model: String
            var tokens: Int = 0
            var costUSD: Double = 0
            var requests: Int = 0
        }
        var modelMap: [ModelKey: ModelAcc] = [:]

        struct ProjectGroupKey: Hashable {
            let base: String
            let host: String?
            let unassignedBucket: Int8
        }
        struct ProjAcc {
            var name: String
            var host: String?
            var gptTokens: Int = 0
            var geminiTokens: Int = 0
            var totalTokens: Int = 0
            var costUSD: Double = 0
            var daily: [Int]
        }
        let projStripDays = 18
        var projMap: [ProjectGroupKey: ProjAcc] = [:]
        var projMetaCache: [Project: (name: String, base: String, isUnassigned: Bool)] = [:]

        let nowEpoch = now.timeIntervalSince1970
        let todayStart = today.timeIntervalSince1970
        @inline(__always) func dayDiffAndSlot(_ epoch: Double) -> (dayDiff: Int, slot: Int) {
            let delta = epoch - todayStart
            let dFloor = floor(delta / 86400.0)
            let secInDay = delta - dFloor * 86400.0
            let slot = min(5, max(0, Int(secInDay / 14400.0)))
            return (Int(-dFloor), slot)
        }

        for r in rangeRecords {
            out.inputTokens += r.inputTokens
            out.outputTokens += r.outputTokens
            out.cachedTokens += r.cachedTokens
            out.requestCount += r.requestCount
            if r.provider == .gpt {
                out.gptRequests += r.requestCount
            } else if r.provider == .gemini {
                out.geminiRequests += r.requestCount
            }

            let charge = calc.charge(for: r)
            totalCharge.add(charge)

            if let tps = r.tps {
                let samples = r.measuredRequestCount ?? r.requestCount
                tpsSum += tps * Double(samples)
                tpsCount += samples
            }

            let epoch = r.timestamp.timeIntervalSince1970
            let (dayDiff, _) = dayDiffAndSlot(epoch)

            if isHourlyTrend {
                let hoursAgo = Int(floor((nowEpoch - epoch) / 3600.0))
                if hoursAgo >= 0 && hoursAgo < bucketCount {
                    let idx = (bucketCount - 1) - hoursAgo
                    tReqs[idx] += Double(r.requestCount)
                    tToks[idx] += Double(r.totalTokens)
                    tCosts[idx] += charge.usd
                }
            } else if dayDiff >= 0 && dayDiff < bucketCount {
                let idx = (bucketCount - 1) - dayDiff
                tReqs[idx] += Double(r.requestCount)
                tToks[idx] += Double(r.totalTokens)
                tCosts[idx] += charge.usd
            }

            let mKey = ModelKey(provider: r.provider, model: r.model)
            var mEntry = modelMap[mKey] ?? ModelAcc(provider: r.provider, model: r.model)
            mEntry.tokens += r.totalTokens
            mEntry.costUSD += charge.usd
            mEntry.requests += r.requestCount
            modelMap[mKey] = mEntry

            let meta: (name: String, base: String, isUnassigned: Bool)
            if let cachedMeta = projMetaCache[r.project] {
                meta = cachedMeta
            } else {
                let rawPath = r.projectPath ?? ""
                let custom = rawPath.isEmpty ? nil : customNames[rawPath]
                let rawName = (custom ?? r.projectName).trimmingCharacters(in: .whitespacesAndNewlines)
                let unassigned = rawName.isEmpty || rawName == "未归类" || rawName == "未归属" || looksLikeUUIDOrHash(rawName)
                let base = rawPath.isEmpty ? rawName : rawPath
                let computedMeta = (rawName, base, unassigned)
                projMetaCache[r.project] = computedMeta
                meta = computedMeta
            }

            let resolvedName: String
            let groupKey: ProjectGroupKey
            if meta.isUnassigned {
                switch r.provider {
                case .gemini:
                    resolvedName = "独立对话"
                    groupKey = ProjectGroupKey(base: "", host: r.host, unassignedBucket: 1)
                case .gpt:
                    resolvedName = "Codex 对话"
                    groupKey = ProjectGroupKey(base: "", host: r.host, unassignedBucket: 2)
                case .claude:
                    resolvedName = "其他对话"
                    groupKey = ProjectGroupKey(base: "", host: r.host, unassignedBucket: 3)
                }
            } else {
                resolvedName = meta.name
                groupKey = ProjectGroupKey(base: meta.base, host: r.host, unassignedBucket: 0)
            }

            var pEntry = projMap[groupKey] ?? ProjAcc(
                name: resolvedName,
                host: r.host,
                daily: Array(repeating: 0, count: projStripDays)
            )
            pEntry.totalTokens += r.totalTokens
            pEntry.costUSD += charge.usd
            if r.provider == .gpt {
                pEntry.gptTokens += r.totalTokens
            } else {
                pEntry.geminiTokens += r.totalTokens
            }

            if dayDiff >= 0 && dayDiff < projStripDays {
                pEntry.daily[(projStripDays - 1) - dayDiff] += r.totalTokens
            }
            projMap[groupKey] = pEntry
        }

        let earliestDate = allProviderRecords.last?.timestamp ?? (allProviderRecords.map(\.timestamp).min() ?? today)
        let earliestDay = cal.startOfDay(for: earliestDate)
        let rawSpan = (cal.dateComponents([.day], from: earliestDay, to: today).day ?? 0) + 1
        let heatmapDays = max(24, min(730, rawSpan))

        let labels: [String] = (0..<heatmapDays).map { i in
            let d = cal.date(byAdding: .day, value: i - (heatmapDays - 1), to: today) ?? today
            return fmt.string(from: d)
        }
        var tokGrid = Array(repeating: Array(repeating: 0.0, count: 6), count: heatmapDays)
        var reqGrid = Array(repeating: Array(repeating: 0.0, count: 6), count: heatmapDays)
        var costGrid = Array(repeating: Array(repeating: 0.0, count: 6), count: heatmapDays)
        var dayToks = Array(repeating: 0, count: heatmapDays)
        var dayReqs = Array(repeating: 0, count: heatmapDays)
        var dayCosts = Array(repeating: 0.0, count: heatmapDays)

        var heatCalc = Pricing.Calculator()
        for r in allProviderRecords {
            let (dayDiff, slot) = dayDiffAndSlot(r.timestamp.timeIntervalSince1970)
            guard dayDiff >= 0 && dayDiff < heatmapDays else { continue }
            let dayIdx = (heatmapDays - 1) - dayDiff
            let usd = heatCalc.charge(for: r).usd

            tokGrid[dayIdx][slot] += Double(r.totalTokens)
            reqGrid[dayIdx][slot] += Double(r.requestCount)
            costGrid[dayIdx][slot] += usd

            dayToks[dayIdx] += r.totalTokens
            dayReqs[dayIdx] += r.requestCount
            dayCosts[dayIdx] += usd
        }

        out.totalTokens = out.inputTokens + out.outputTokens
        out.estimatedCostUSD = totalCharge.usd
        out.cacheSavedUSD = totalCharge.savings / 1_000_000_000.0
        out.avgTPS = tpsCount > 0 ? (tpsSum / Double(tpsCount)) : nil
        out.trendRequests = tReqs
        out.trendTokens = tToks
        out.trendCosts = tCosts

        out.heatmap = MultiMetricHeatmap(
            dayLabels: labels,
            tokensGrid: tokGrid,
            requestsGrid: reqGrid,
            costsGrid: costGrid,
            maxTokens: tokGrid.flatMap { $0 }.max() ?? 0,
            maxRequests: reqGrid.flatMap { $0 }.max() ?? 0,
            maxCosts: costGrid.flatMap { $0 }.max() ?? 0,
            dayTokens: dayToks,
            dayRequests: dayReqs,
            dayCosts: dayCosts
        )

        out.models = modelMap.values
            .sorted {
                if $0.tokens == $1.tokens { return $0.model < $1.model }
                return $0.tokens > $1.tokens
            }
            .map {
                AIModelRowData(
                    id: "\($0.provider.rawValue)::\($0.model)",
                    provider: $0.provider,
                    model: $0.model,
                    tokens: $0.tokens,
                    costUSD: $0.costUSD,
                    requests: $0.requests
                )
            }

        out.projects = projMap
            .sorted {
                if $0.value.totalTokens == $1.value.totalTokens { return $0.value.name < $1.value.name }
                return $0.value.totalTokens > $1.value.totalTokens
            }
            .map { key, val in
                let dominant: AIProvider = val.gptTokens > val.geminiTokens ? .gpt : .gemini
                var ordered: [AIProvider] = []
                if val.gptTokens >= val.geminiTokens {
                    if val.gptTokens > 0 { ordered.append(.gpt) }
                    if val.geminiTokens > 0 { ordered.append(.gemini) }
                } else {
                    if val.geminiTokens > 0 { ordered.append(.gemini) }
                    if val.gptTokens > 0 { ordered.append(.gpt) }
                }
                if ordered.isEmpty { ordered = [dominant] }
                return AIProjectUsageRow(
                    id: "\(key.unassignedBucket)|\(key.host ?? "")|\(key.base)",
                    name: val.name,
                    host: val.host,
                    dominantProvider: dominant,
                    providers: ordered,
                    tokens: val.totalTokens,
                    costUSD: val.costUSD,
                    dailyTokens: val.daily
                )
            }

        return out
    }

    private static func looksLikeUUIDOrHash(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("Antigravity 项目 ·") { return true }
        guard trimmed.count >= 20 else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF-_")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

// MARK: - Main Pure-Native Model Usage Dashboard View

struct AIDashboardView: View {
    @ObservedObject var engine: MonitorEngine
    let theme: PulsePalette

    @AppStorage("Pulse.heatmapMetric") private var heatmapMetric: Int = 0        // 0: Tokens, 1: Requests, 2: Cost
    @AppStorage("Pulse.modelMetric") private var modelMetric: Int = 0            // 0: Tokens, 1: Cost
    @State private var showServersPanel: Bool = false
    @State private var newServerHost: String = ""
    @State private var hoveredCell: (day: Int, slot: Int)? = nil
    @State private var selectedHeatmapDay: Int? = nil
    @State private var hoveredModelID: String? = nil
    @State private var computed = AIDashboardComputed()
    @State private var computeTask: Task<Void, Never>? = nil

    private var recomputeKey: String {
        "\(engine.lastUpdated.timeIntervalSince1970)|\(engine.timeRange.rawValue)|\(engine.providerFilter.rawValue)|\(engine.customProjectNames.count)"
    }

    private var chartAccent: Color {
        engine.providerFilter == .gpt ? theme.emerald : theme.sky
    }

    var body: some View {
        let data = computed

        VStack(spacing: 7) {
            toolbarSection

            ZStack(alignment: .top) {
                VStack(spacing: 7) {
                    HStack(alignment: .top, spacing: 7) {
                        requestsKPICard(data: data)
                        tokensKPICard(data: data)
                        costKPICard(data: data)
                    }
                    .frame(height: 104)

                    heatmapCardSection(data: data)
                        .frame(height: 140)

                    HStack(alignment: .top, spacing: 7) {
                        modelDistributionCard(data: data)
                        projectUsageCard(data: data)
                    }
                    .frame(height: 167)
                }
                .opacity(showServersPanel ? 0.18 : 1.0)
                .allowsHitTesting(!showServersPanel)

                if showServersPanel {
                    Color.black.opacity(0.001)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            showServersPanel = false
                        }

                    RemoteServersCard(
                        remotes: engine.remotes,
                        newHost: $newServerHost,
                        theme: theme,
                        onClose: { showServersPanel = false }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .topTrailing)))
                }
            }
            .frame(height: 425)
            .animation(.easeOut(duration: 0.14), value: showServersPanel)
        }
        .onAppear { scheduleRecompute() }
        .onChange(of: recomputeKey) { _, _ in scheduleRecompute() }
        .onDisappear { computeTask?.cancel() }
    }

    private func scheduleRecompute() {
        computeTask?.cancel()
        let rangeRecords = engine.filteredRecords
        let pFilter = engine.providerFilter
        let providerRecords = pFilter == .all
            ? engine.allRecords
            : engine.allRecords.filter { pFilter.includes($0.provider) }
        let tRange = engine.timeRange
        let customNames = engine.customProjectNames

        computeTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                autoreleasepool {
                    AIDashboardComputed.compute(
                        rangeRecords: rangeRecords,
                        allProviderRecords: providerRecords,
                        timeRange: tRange,
                        customNames: customNames
                    )
                }
            }.value
            guard !Task.isCancelled else { return }
            computed = result
        }
    }

    private var toolbarSection: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach(TimeRangeFilter.allCases) { range in
                    AISegmentPill(
                        title: range.rawValue,
                        dotColor: nil,
                        isActive: engine.timeRange == range,
                        theme: theme,
                        horizontalPadding: 9,
                        verticalPadding: 4,
                        fontSize: 10.5
                    ) {
                        engine.timeRange = range
                    }
                }
            }
            .padding(2)
            .background(theme.surface2, in: Capsule())

            Spacer(minLength: 2)

            HStack(spacing: 2) {
                AISegmentPill(title: "全部", dotColor: nil, isActive: engine.providerFilter == .all, theme: theme, horizontalPadding: 9, verticalPadding: 4, fontSize: 10.5) {
                    engine.providerFilter = .all
                }
                AISegmentPill(title: "GPT", dotColor: theme.emerald, isActive: engine.providerFilter == .gpt, theme: theme, horizontalPadding: 9, verticalPadding: 4, fontSize: 10.5) {
                    engine.providerFilter = .gpt
                }
                AISegmentPill(title: "Gemini", dotColor: theme.sky, isActive: engine.providerFilter == .gemini, theme: theme, horizontalPadding: 9, verticalPadding: 4, fontSize: 10.5) {
                    engine.providerFilter = .gemini
                }
            }
            .padding(2)
            .background(theme.surface2, in: Capsule())

            let enabledServers = engine.remotes.statuses.filter(\.enabled).count
            let hasSyncError = engine.remotes.statuses.contains { $0.enabled && $0.lastError != nil }
            AIToolbarIconButton(
                systemName: "server.rack",
                isActive: showServersPanel,
                activeTint: theme.sky,
                badgeCount: enabledServers,
                hasError: hasSyncError,
                tooltip: hasSyncError ? "远端服务器存在同步异常 · 点击查看" : "远端 SSH 服务器同步（已启用 \(enabledServers) 台）",
                theme: theme
            ) {
                showServersPanel.toggle()
            }
        }
        .frame(height: 28)
    }

    private func requestsKPICard(data: AIDashboardComputed) -> some View {
        let tpsText = AIFormatters.tps(data.avgTPS)
        return aiCard {
            HStack(spacing: 4) {
                Text("请求数")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.text2)
                Spacer(minLength: 2)
                Text(tpsText)
                    .font(.system(size: 8.8, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.text2)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(theme.surface2, in: Capsule())
            }

            Text(AIFormatters.tokens(data.requestCount))
                .font(.system(size: 18, weight: .bold))
                .tracking(-0.4)
                .monospacedDigit()
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            HStack(spacing: 4) {
                if engine.providerFilter == .all {
                    Text("GPT \(AIFormatters.tokens(data.gptRequests)) · Agy \(AIFormatters.tokens(data.geminiRequests))")
                        .lineLimit(1)
                } else {
                    Text("曲线窗口 \(trendSpanHint)")
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 8.8))
            .monospacedDigit()
            .foregroundStyle(theme.text3)

            MiniAreaSpark(values: data.trendRequests, color: chartAccent)
                .frame(height: 18)
        }
    }

    private func tokensKPICard(data: AIDashboardComputed) -> some View {
        let cachePct = data.inputTokens > 0
            ? Int(round(Double(data.cachedTokens) * 100.0 / Double(data.inputTokens)))
            : 0
        return aiCard {
            HStack(spacing: 4) {
                Text("Token 总量")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.text2)
                Spacer(minLength: 2)
                Text("缓存 \(cachePct)%")
                    .font(.system(size: 8.8, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(cachePct >= 50 ? theme.emerald : theme.text2)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(cachePct >= 50 ? theme.emerald.opacity(0.13) : theme.surface2, in: Capsule())
            }

            Text(AIFormatters.tokens(data.totalTokens))
                .font(.system(size: 18, weight: .bold))
                .tracking(-0.4)
                .monospacedDigit()
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            HStack(spacing: 3) {
                Text("入 \(AIFormatters.tokens(data.inputTokens)) · 出 \(AIFormatters.tokens(data.outputTokens))")
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.system(size: 8.8))
            .monospacedDigit()
            .foregroundStyle(theme.text3)

            MiniAreaSpark(values: data.trendTokens, color: chartAccent)
                .frame(height: 18)
        }
    }

    private func costKPICard(data: AIDashboardComputed) -> some View {
        let avgReqCost = data.requestCount > 0 ? data.estimatedCostUSD / Double(data.requestCount) : 0
        let hasSavings = data.cacheSavedUSD >= 0.01
        return aiCard {
            HStack(spacing: 4) {
                Text("等效费用")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.text2)
                Spacer(minLength: 2)
                Text(hasSavings ? "省 \(AIFormatters.compactUSD(data.cacheSavedUSD))" : "API 估算")
                    .font(.system(size: 8.8, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(hasSavings ? theme.emerald : theme.text3)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(hasSavings ? theme.emerald.opacity(0.13) : theme.surface2, in: Capsule())
            }

            Text(AIFormatters.compactUSD(data.estimatedCostUSD))
                .font(.system(size: 18, weight: .bold))
                .tracking(-0.4)
                .monospacedDigit()
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            HStack {
                Text(String(format: "均 $%.2f / 次", avgReqCost))
                    .font(.system(size: 9))
                    .monospacedDigit()
                    .foregroundStyle(theme.text3)
                Spacer(minLength: 0)
            }

            MiniAreaSpark(values: data.trendCosts, color: chartAccent)
                .frame(height: 18)
        }
    }

    private var trendSpanHint: String {
        switch engine.timeRange {
        case .today: return "24h"
        case .sevenDays: return "7d"
        case .thirtyDays, .all: return "30d"
        }
    }

    private func heatmapCardSection(data: AIDashboardComputed) -> some View {
        let hm = data.heatmap
        let activeGrid: [[Double]]
        let activeMax: Double
        switch heatmapMetric {
        case 0:
            activeGrid = hm.tokensGrid
            activeMax = hm.maxTokens
        case 1:
            activeGrid = hm.requestsGrid
            activeMax = hm.maxRequests
        default:
            activeGrid = hm.costsGrid
            activeMax = hm.maxCosts
        }
        let totalDays = hm.dayLabels.count

        return aiCard {
            HStack(alignment: .center, spacing: 6) {
                Text("使用热力图")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.text)

                if let cell = hoveredCell,
                   cell.day >= 0, cell.day < totalDays,
                   cell.slot >= 0, cell.slot < 6 {
                    let val = activeGrid[cell.day][cell.slot]
                    Text("\(hm.dayLabels[cell.day]) \(slotRangeText(cell.slot)) · \(formatHeatmapValue(val))")
                        .font(.system(size: 9.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(chartAccent)
                        .lineLimit(1)
                } else if let sel = selectedHeatmapDay,
                          sel >= 0, sel < totalDays {
                    Button(action: { selectedHeatmapDay = nil }) {
                        HStack(spacing: 3) {
                            Text("\(hm.dayLabels[sel]) 全天 · \(AIFormatters.tokens(hm.dayTokens[sel])) · \(hm.dayRequests[sel])次 · \(AIFormatters.compactUSD(hm.dayCosts[sel]))")
                                .font(.system(size: 9.2, weight: .semibold))
                                .monospacedDigit()
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 9))
                        }
                        .foregroundStyle(chartAccent)
                    }
                    .buttonStyle(.plain)
                    .help("点击取消日期锁定")
                } else {
                    Text(totalDays > 25 ? "共 \(totalDays) 天 · 左右滑动浏览" : "共 \(totalDays) 天 · 点击列查看单日")
                        .font(.system(size: 9.2))
                        .foregroundStyle(theme.text3)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                HStack(spacing: 2) {
                    AISegmentPill(title: "Tokens", dotColor: nil, isActive: heatmapMetric == 0, theme: theme, horizontalPadding: 7.5, verticalPadding: 2.5, fontSize: 9.5) { heatmapMetric = 0 }
                    AISegmentPill(title: "请求", dotColor: nil, isActive: heatmapMetric == 1, theme: theme, horizontalPadding: 7.5, verticalPadding: 2.5, fontSize: 9.5) { heatmapMetric = 1 }
                    AISegmentPill(title: "费用", dotColor: nil, isActive: heatmapMetric == 2, theme: theme, horizontalPadding: 7.5, verticalPadding: 2.5, fontSize: 9.5) { heatmapMetric = 2 }
                }
                .padding(2)
                .background(theme.surface2, in: Capsule())
            }

            UsageHeatmapCanvas(
                dayLabels: hm.dayLabels,
                grid: activeGrid,
                maxValue: activeMax,
                tint: chartAccent,
                hoveredCell: $hoveredCell,
                selectedDay: $selectedHeatmapDay,
                theme: theme
            )
            .frame(height: 94)
        }
    }

    private func modelDistributionCard(data: AIDashboardComputed) -> some View {
        let sortedModels: [AIModelRowData] = modelMetric == 0
            ? data.models
            : data.models.sorted {
                if $0.costUSD == $1.costUSD { return $0.tokens > $1.tokens }
                return $0.costUSD > $1.costUSD
            }

        let totalMetricVal: Double = modelMetric == 0
            ? Double(max(1, data.totalTokens))
            : max(0.0001, data.estimatedCostUSD)

        let hoveredModel = sortedModels.first { $0.id == hoveredModelID }

        let centerTop: String = {
            if let m = hoveredModel {
                return modelMetric == 0 ? AIFormatters.tokens(m.tokens) : AIFormatters.compactUSD(m.costUSD)
            }
            return modelMetric == 0 ? AIFormatters.tokens(data.totalTokens) : AIFormatters.compactUSD(data.estimatedCostUSD)
        }()

        let centerBottom: String = {
            if let m = hoveredModel {
                let val = modelMetric == 0 ? Double(m.tokens) : m.costUSD
                let pct = val * 100.0 / totalMetricVal
                return String(format: "%.1f%%", pct)
            }
            return "共 \(sortedModels.count) 个模型"
        }()

        return aiCard {
            HStack {
                Text("模型分布")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.text)
                Spacer()
                HStack(spacing: 2) {
                    AISegmentPill(title: "Token", dotColor: nil, isActive: modelMetric == 0, theme: theme, horizontalPadding: 6.5, verticalPadding: 2, fontSize: 9) { modelMetric = 0 }
                    AISegmentPill(title: "费用", dotColor: nil, isActive: modelMetric == 1, theme: theme, horizontalPadding: 6.5, verticalPadding: 2, fontSize: 9) { modelMetric = 1 }
                }
                .padding(1.5)
                .background(theme.surface2, in: Capsule())
            }

            if sortedModels.isEmpty {
                emptyHint("当前范围暂无模型记录")
            } else {
                HStack(alignment: .center, spacing: 9) {
                    let slices: [(id: String, value: Double, color: Color)] = Array(sortedModels.enumerated()).map { idx, m in
                        let v = modelMetric == 0 ? Double(m.tokens) : max(0.0, m.costUSD)
                        return (m.id, v, modelRankColor(index: idx))
                    }

                    DonutChartView(
                        slices: slices,
                        highlightedID: hoveredModelID,
                        centerTop: centerTop,
                        centerBottom: centerBottom,
                        theme: theme
                    )
                    .frame(width: 78, height: 78)

                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 4) {
                            ForEach(Array(sortedModels.enumerated()), id: \.element.id) { idx, m in
                                let val = modelMetric == 0 ? Double(m.tokens) : m.costUSD
                                let pct = min(100.0, val * 100.0 / totalMetricVal)
                                let rankColor = modelRankColor(index: idx)
                                let isHover = hoveredModelID == m.id

                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(rankColor)
                                        .frame(width: 6, height: 6)

                                    Text(shortModelName(m.model))
                                        .font(.system(size: 9.4, weight: isHover ? .semibold : .medium))
                                        .foregroundStyle(theme.text)
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 2)

                                    Text(
                                        modelMetric == 0
                                            ? (pct >= 1 ? String(format: "%.0f%%", pct) : "<1%")
                                            : AIFormatters.compactUSD(m.costUSD)
                                    )
                                    .font(.system(size: 9, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(isHover ? rankColor : theme.text2)
                                }
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .background(
                                    isHover ? theme.surface2 : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )
                                .contentShape(Rectangle())
                                .onHover { hovering in
                                    if hovering {
                                        hoveredModelID = m.id
                                    } else if hoveredModelID == m.id {
                                        hoveredModelID = nil
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(maxHeight: .infinity)
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }
        }
    }

    private func projectUsageCard(data: AIDashboardComputed) -> some View {
        aiCard {
            HStack {
                Text("项目用量")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.text)
                Spacer()
                Text("共 \(data.projects.count) 个")
                    .font(.system(size: 9))
                    .monospacedDigit()
                    .foregroundStyle(theme.text3)
            }

            if data.projects.isEmpty {
                emptyHint("暂无项目用量记录")
            } else {
                let sum = Double(max(1, data.totalTokens))
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 7) {
                        ForEach(data.projects) { proj in
                            let pct = min(100.0, Double(proj.tokens) * 100.0 / sum)
                            let barColor = providerColor(proj.dominantProvider)

                            VStack(spacing: 2.5) {
                                HStack(spacing: 3.5) {
                                    HStack(spacing: 2) {
                                        ForEach(proj.providers) { p in
                                            Text(shortProviderTag(p))
                                                .font(.system(size: 7.5, weight: .bold))
                                                .foregroundStyle(providerColor(p))
                                                .padding(.horizontal, 3.5)
                                                .padding(.vertical, 0.5)
                                                .background(providerColor(p).opacity(0.13), in: Capsule())
                                        }
                                    }

                                    if let host = proj.host, !host.isEmpty {
                                        Text(host)
                                            .font(.system(size: 7.5, weight: .medium))
                                            .foregroundStyle(theme.text2)
                                            .padding(.horizontal, 3.5)
                                            .padding(.vertical, 0.5)
                                            .background(theme.surface2, in: Capsule())
                                    }

                                    Text(proj.name)
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(theme.text)
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 2)

                                    Text("\(AIFormatters.tokens(proj.tokens)) · \(pct >= 1 ? String(format: "%.0f%%", pct) : "<1%")")
                                        .font(.system(size: 8.8, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(theme.text2)
                                }

                                ProjectDailyStripCanvas(
                                    dailyTokens: proj.dailyTokens,
                                    barColor: barColor,
                                    emptyColor: theme.surface2
                                )
                                .frame(height: 5)
                            }
                        }
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 2)
                }
                .frame(maxHeight: .infinity)
            }
        }
    }

    private func aiCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4.5) {
            content()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8.5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.border, lineWidth: 1))
    }

    private func emptyHint(_ text: String) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Text(text).font(.system(size: 10)).foregroundStyle(theme.text3)
                Spacer()
            }
            Spacer()
        }
    }

    private func modelRankColor(index: Int) -> Color {
        if theme.isDark {
            let darkSlots: [Color] = [
                Color(red: 0.220, green: 0.741, blue: 0.973),
                Color(red: 0.176, green: 0.831, blue: 0.749),
                Color(red: 0.655, green: 0.545, blue: 0.980),
                Color(red: 0.984, green: 0.749, blue: 0.141),
                Color(red: 0.984, green: 0.443, blue: 0.522),
                Color(red: 0.204, green: 0.827, blue: 0.600),
                Color(red: 0.376, green: 0.647, blue: 0.980),
                Color(red: 0.910, green: 0.475, blue: 0.976)
            ]
            return darkSlots[index % darkSlots.count]
        } else {
            let lightSlots: [Color] = [
                Color(red: 0.145, green: 0.388, blue: 0.922),
                Color(red: 0.051, green: 0.580, blue: 0.533),
                Color(red: 0.486, green: 0.227, blue: 0.929),
                Color(red: 0.851, green: 0.467, blue: 0.024),
                Color(red: 0.882, green: 0.114, blue: 0.282),
                Color(red: 0.020, green: 0.588, blue: 0.412),
                Color(red: 0.008, green: 0.518, blue: 0.780),
                Color(red: 0.576, green: 0.200, blue: 0.918)
            ]
            return lightSlots[index % lightSlots.count]
        }
    }

    private func providerColor(_ provider: AIProvider) -> Color {
        switch provider {
        case .gpt: return theme.emerald
        case .gemini: return theme.sky
        case .claude: return theme.violet
        }
    }

    private func formatHeatmapValue(_ val: Double) -> String {
        switch heatmapMetric {
        case 0: return AIFormatters.tokens(Int(val.rounded()))
        case 1: return "\(Int(val.rounded())) 次"
        default: return AIFormatters.compactUSD(val)
        }
    }

    private func slotRangeText(_ slot: Int) -> String {
        let start = slot * 4
        return String(format: "%02d:00-%02d:00", start, start + 4)
    }

    private func shortModelName(_ name: String) -> String {
        name.replacingOccurrences(of: "models/", with: "")
            .replacingOccurrences(of: "-preview", with: "")
            .replacingOccurrences(of: "-latest", with: "")
    }

    private func shortProviderTag(_ provider: AIProvider) -> String {
        switch provider {
        case .gpt: return "GPT"
        case .gemini: return "Agy"
        case .claude: return "Cld"
        }
    }
}

// MARK: - Segmented Pill & Toolbar Icon Button

private struct AISegmentPill: View {
    let title: String
    let dotColor: Color?
    let isActive: Bool
    let theme: PulsePalette
    var horizontalPadding: CGFloat = 8
    var verticalPadding: CGFloat = 3.5
    var fontSize: CGFloat = 10
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                if let dotColor {
                    Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
                }
                Text(title)
                    .font(.system(size: fontSize, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? theme.text : (isHovered ? theme.text : theme.text2))
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(isActive ? theme.surface : (isHovered ? theme.surface.opacity(0.55) : Color.clear), in: Capsule())
            .overlay(Capsule().strokeBorder(isActive ? theme.borderStrong : Color.clear, lineWidth: 0.75))
            .shadow(color: isActive ? Color.black.opacity(theme.isDark ? 0.22 : 0.05) : .clear, radius: 1, y: 0.5)
            .contentShape(Capsule())
        }
        .buttonStyle(PulsePressButtonStyle())
        .onHover { hovering in
            isHovered = hovering
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}

private struct AIToolbarIconButton: View {
    let systemName: String
    let isActive: Bool
    let activeTint: Color
    let badgeCount: Int
    let hasError: Bool
    let tooltip: String
    let theme: PulsePalette
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: systemName)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(hasError ? theme.rose : (isActive ? activeTint : (isHovered ? theme.text : theme.text2)))
                    .frame(width: 26, height: 26)
                    .background(isActive ? activeTint.opacity(0.14) : (isHovered ? theme.surface : theme.surface2), in: Circle())
                    .overlay(Circle().strokeBorder(isActive ? activeTint.opacity(0.35) : (isHovered ? theme.borderStrong : Color.clear), lineWidth: 0.8))

                if hasError {
                    Circle().fill(theme.rose).frame(width: 6.5, height: 6.5).offset(x: 1, y: -1)
                } else if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 7.5, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3.5)
                        .padding(.vertical, 0.5)
                        .background(theme.sky, in: Capsule())
                        .offset(x: 3, y: -2)
                }
            }
        }
        .buttonStyle(PulsePressButtonStyle())
        .onHover { hovering in
            isHovered = hovering
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .help(tooltip)
    }
}

// MARK: - In-Place Overlay Remote SSH Servers Drawer

private struct RemoteServersCard: View {
    @ObservedObject var remotes: RemoteSyncManager
    @Binding var newHost: String
    let theme: PulsePalette
    let onClose: () -> Void

    private var anySyncing: Bool {
        remotes.statuses.contains { $0.enabled && $0.isSyncing }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "server.rack")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.sky)
                    .frame(width: 21, height: 21)
                    .background(theme.sky.opacity(0.13), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text("远端 SSH 服务器同步")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(theme.text)
                    let enabledCount = remotes.statuses.filter(\.enabled).count
                    Text("已启用 \(enabledCount) / \(remotes.statuses.count) 台 · 自动聚合远端 Codex 与 Antigravity 用量")
                        .font(.system(size: 9))
                        .foregroundStyle(theme.text3)
                }

                Spacer()

                Button(action: { remotes.syncNow() }) {
                    HStack(spacing: 3.5) {
                        Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 9, weight: .semibold))
                        Text(anySyncing ? "同步中" : "立即同步").font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(theme.sky)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 4)
                    .background(theme.sky.opacity(0.13), in: Capsule())
                }
                .buttonStyle(PulsePressButtonStyle())

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(theme.text2)
                        .frame(width: 22, height: 22)
                        .background(theme.surface2, in: Circle())
                }
                .buttonStyle(PulsePressButtonStyle())
            }

            Rectangle().fill(theme.border).frame(height: 1)

            if remotes.statuses.isEmpty {
                Text("未检测到 SSH 主机，可在下方输入 ~/.ssh/config 中的 Host 别名添加")
                    .font(.system(size: 10))
                    .foregroundStyle(theme.text3)
                    .padding(.vertical, 10)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 5) {
                        ForEach(remotes.statuses, id: \.host) { st in
                            RemoteHostRow(status: st, theme: theme) {
                                remotes.setEnabled(!st.enabled, host: st.host)
                            }
                        }
                    }
                }
                .frame(maxHeight: 190)
            }

            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "terminal").font(.system(size: 9.5)).foregroundStyle(theme.text3)
                    TextField("输入 SSH Host 别名（如 GPU-1）回车添加", text: $newHost)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10.5))
                        .onSubmit { submitNewHost() }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .background(theme.surface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(theme.borderStrong, lineWidth: 0.75))

                Button(action: submitNewHost) {
                    Text("添加主机")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background(theme.sky, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(PulsePressButtonStyle())
            }
        }
        .padding(12)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(theme.borderStrong, lineWidth: 1))
        .shadow(color: Color.black.opacity(theme.isDark ? 0.45 : 0.12), radius: 14, y: 6)
    }

    private func submitNewHost() {
        let trimmed = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        remotes.addHost(trimmed)
        newHost = ""
    }
}

private struct RemoteHostRow: View {
    let status: RemoteHostStatus
    let theme: PulsePalette
    let onToggle: () -> Void
    @State private var isHovered = false

    private var statusColor: Color {
        if !status.enabled { return theme.text3 }
        if status.isSyncing { return theme.sky }
        if status.lastError != nil { return theme.rose }
        return status.lastSyncAt != nil ? theme.emerald : theme.text3
    }

    private var detailText: String {
        if !status.enabled { return "未启用同步" }
        if let err = status.lastError { return err }
        if status.isSyncing { return "正在通过 SSH 拉取增量快照..." }
        if let t = status.lastSyncAt {
            if status.recordCount > 0 {
                return "\(status.recordCount) 条记录 · \(AIFormatters.relativeTime(t))"
            }
            return "已同步 · \(AIFormatters.relativeTime(t))"
        }
        return "等待首次同步"
    }

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 7, height: 7)
                Text(status.host)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(status.enabled ? theme.text : theme.text2)
                    .lineLimit(1)
                Text(detailText)
                    .font(.system(size: 9.5))
                    .foregroundStyle(status.lastError != nil && status.enabled ? theme.rose : theme.text3)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                ZStack(alignment: status.enabled ? .trailing : .leading) {
                    Capsule().fill(status.enabled ? theme.emerald : theme.text3.opacity(0.32)).frame(width: 26, height: 15)
                    Circle().fill(Color.white).frame(width: 11.5, height: 11.5).padding(.horizontal, 1.8)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .background(isHovered ? theme.surface2 : theme.surface2.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PulsePressButtonStyle())
        .onHover { hovering in
            isHovered = hovering
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}

// MARK: - Tiled LazyHStack Scrollable Heatmap (<1 MB VRAM Instead of 82 MB Wide Texture!)

private struct HeatmapChunkRange: Identifiable {
    let id: Int
    let startDay: Int
    let endDay: Int // exclusive
}

private struct UsageHeatmapCanvas: View {
    let dayLabels: [String]
    let grid: [[Double]]
    let maxValue: Double
    let tint: Color
    @Binding var hoveredCell: (day: Int, slot: Int)?
    @Binding var selectedDay: Int?
    let theme: PulsePalette

    private static func makeChunks(totalDays: Int) -> [HeatmapChunkRange] {
        guard totalDays > 0 else { return [] }
        if totalDays <= 24 {
            return [HeatmapChunkRange(id: 0, startDay: 0, endDay: totalDays)]
        }
        // Offset chunk seams by 3 days from 7-day tick multiples so MM/dd labels never touch tile edges
        var reversed: [(Int, Int)] = []
        var end = totalDays
        var isFirstRightChunk = true
        while end > 0 {
            let span = isFirstRightChunk ? 17 : 14
            isFirstRightChunk = false
            let start = max(0, end - span)
            reversed.append((start, end))
            end = start
        }
        return reversed.reversed().enumerated().map { idx, pair in
            HeatmapChunkRange(id: idx, startDay: pair.0, endDay: pair.1)
        }
    }

    var body: some View {
        let days = dayLabels.count
        let maxV = max(1e-6, maxValue)
        let chunks = Self.makeChunks(totalDays: days)

        GeometryReader { geo in
            let horizontalPad: CGFloat = 4
            let colSpacing: CGFloat = 2.8
            let rowSpacing: CGFloat = 2.8
            let labelAreaH: CGFloat = 14
            let gridH = max(36, geo.size.height - labelAreaH)
            let cellH = max(5, (gridH - rowSpacing * 5) / 6.0)
            let availW = max(40, geo.size.width - horizontalPad * 2)
            let minFillW = (availW - colSpacing * CGFloat(max(1, days - 1))) / CGFloat(max(1, days))
            let cellW = max(14.5, minFillW)
            let stepX = cellW + colSpacing
            let stepY = cellH + rowSpacing

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 0) {
                        ForEach(chunks) { chunk in
                            let isFirst = chunk.startDay == 0
                            let isLast = chunk.endDay == days
                            let count = chunk.endDay - chunk.startDay
                            let leadPad: CGFloat = isFirst ? horizontalPad : 0
                            let trailPad: CGFloat = isLast ? horizontalPad : colSpacing
                            let tileW = leadPad + CGFloat(count) * cellW + CGFloat(max(0, count - 1)) * colSpacing + trailPad

                            Canvas { ctx, _ in
                                for localIdx in 0..<count {
                                    let day = chunk.startDay + localIdx
                                    let x = leadPad + CGFloat(localIdx) * stepX
                                    let isDaySelected = selectedDay == day
                                    let distFromEnd = (days - 1) - day
                                    let showTick = (distFromEnd % 7 == 0) || day == 0

                                    for slot in 0..<6 {
                                        let y = CGFloat(slot) * stepY
                                        let rect = CGRect(x: x, y: y, width: cellW, height: cellH)
                                        let val = grid[day][slot]
                                        let norm = val > 0 ? pow(min(1.0, val / maxV), 0.52) : 0
                                        let path = Path(roundedRect: rect, cornerRadius: 2.5, style: .continuous)

                                        ctx.fill(path, with: .color(val > 0 ? tint.opacity(0.18 + 0.82 * norm) : theme.surface2))

                                        let isHover = hoveredCell?.day == day && hoveredCell?.slot == slot
                                        if isHover {
                                            ctx.stroke(path, with: .color(theme.text), lineWidth: 1.1)
                                        } else if isDaySelected {
                                            ctx.stroke(path, with: .color(tint.opacity(0.78)), lineWidth: 0.85)
                                        }
                                    }

                                    if showTick && (day == 0 ? distFromEnd >= 4 : true) {
                                        let text = Text(dayLabels[day])
                                            .font(.system(size: 7.8).monospacedDigit())
                                            .foregroundStyle(isDaySelected ? tint : theme.text3)
                                        let labelY = gridH + 7.5
                                        if day == days - 1 {
                                            ctx.draw(text, at: CGPoint(x: x + cellW, y: labelY), anchor: .trailing)
                                        } else if day == 0 {
                                            ctx.draw(text, at: CGPoint(x: x, y: labelY), anchor: .leading)
                                        } else {
                                            ctx.draw(text, at: CGPoint(x: x + cellW * 0.5, y: labelY), anchor: .center)
                                        }
                                    }
                                }
                            }
                            .frame(width: tileW, height: geo.size.height)
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let loc):
                                    let relX = loc.x - leadPad
                                    guard count > 0, relX >= 0, loc.y >= 0, loc.y <= gridH else {
                                        if let h = hoveredCell, h.day >= chunk.startDay && h.day < chunk.endDay {
                                            hoveredCell = nil
                                        }
                                        return
                                    }
                                    let localIdx = Int(relX / stepX)
                                    let s = Int(loc.y / stepY)
                                    let d = chunk.startDay + localIdx
                                    if localIdx >= 0 && localIdx < count && s >= 0 && s < 6 {
                                        if hoveredCell?.day != d || hoveredCell?.slot != s {
                                            hoveredCell = (d, s)
                                        }
                                    } else if let h = hoveredCell, h.day >= chunk.startDay && h.day < chunk.endDay {
                                        hoveredCell = nil
                                    }
                                case .ended:
                                    if let h = hoveredCell, h.day >= chunk.startDay && h.day < chunk.endDay {
                                        hoveredCell = nil
                                    }
                                }
                            }
                            .onTapGesture { loc in
                                let relX = loc.x - leadPad
                                guard count > 0, relX >= 0 else { return }
                                let localIdx = Int(relX / stepX)
                                if localIdx >= 0 && localIdx < count {
                                    let d = chunk.startDay + localIdx
                                    selectedDay = (selectedDay == d) ? nil : d
                                }
                            }
                            .id(isLast ? "heatmap-end" : "heatmap-chunk-\(chunk.id)")
                        }
                    }
                }
                .defaultScrollAnchor(.trailing)
                .onAppear { scrollToLatest(proxy: proxy, days: days) }
                .onChange(of: days) { _, newDays in scrollToLatest(proxy: proxy, days: newDays) }
                .onChange(of: dayLabels.last) { _, _ in scrollToLatest(proxy: proxy, days: days) }
            }
        }
    }

    private func scrollToLatest(proxy: ScrollViewProxy, days: Int) {
        guard days > 0 else { return }
        proxy.scrollTo("heatmap-end", anchor: .trailing)
        DispatchQueue.main.async {
            proxy.scrollTo("heatmap-end", anchor: .trailing)
        }
    }
}

// MARK: - Interactive Donut Distribution Chart

private struct DonutChartView: View {
    let slices: [(id: String, value: Double, color: Color)]
    let highlightedID: String?
    let centerTop: String
    let centerBottom: String
    let theme: PulsePalette

    var body: some View {
        let total = max(1e-6, slices.map(\.value).reduce(0, +))
        ZStack {
            Canvas { ctx, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) / 2 - 5.0
                let baseLineW: CGFloat = 7.5

                var bg = Path()
                bg.addArc(center: center, radius: radius, startAngle: .zero, endAngle: .degrees(360), clockwise: false)
                ctx.stroke(bg, with: .color(theme.surface2), lineWidth: baseLineW)

                var startDeg = -90.0
                let visibleSlices = slices.filter { ($0.value / total) * 360.0 >= 0.6 }
                for item in visibleSlices {
                    let sweep = (item.value / total) * 360.0
                    let gap = visibleSlices.count > 1 ? min(2.4, sweep * 0.20) : 0
                    let isHighlighted = highlightedID == item.id
                    let isDimmed = highlightedID != nil && !isHighlighted
                    let strokeW: CGFloat = isHighlighted ? 9.2 : baseLineW
                    let color = isDimmed ? item.color.opacity(0.32) : item.color

                    var p = Path()
                    p.addArc(
                        center: center,
                        radius: radius,
                        startAngle: .degrees(startDeg + gap / 2),
                        endAngle: .degrees(startDeg + sweep - gap / 2),
                        clockwise: false
                    )
                    ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: strokeW, lineCap: .butt))
                    startDeg += sweep
                }
            }

            VStack(spacing: 0.5) {
                Text(centerTop)
                    .font(.system(size: 11.5, weight: .bold))
                    .tracking(-0.3)
                    .monospacedDigit()
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                Text(centerBottom)
                    .font(.system(size: 7.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(theme.text3)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
        }
    }
}

// MARK: - Single-Canvas Daily Strip (1 View Instead of 18 Views Per Project Row)

private struct ProjectDailyStripCanvas: View {
    let dailyTokens: [Int]
    let barColor: Color
    let emptyColor: Color

    var body: some View {
        Canvas { ctx, size in
            let n = dailyTokens.count
            guard n > 0, size.width > 4, size.height > 1 else { return }
            let pMax = Double(max(1, dailyTokens.max() ?? 1))
            let gap: CGFloat = 1.5
            let cellW = max(1.0, (size.width - gap * CGFloat(n - 1)) / CGFloat(n))
            for i in 0..<n {
                let x = CGFloat(i) * (cellW + gap)
                let rect = CGRect(x: x, y: 0, width: cellW, height: size.height)
                let path = Path(roundedRect: rect, cornerRadius: 1.5, style: .continuous)
                let v = dailyTokens[i]
                if v > 0 {
                    let intensity = max(0.24, min(1.0, Double(v) / pMax))
                    ctx.fill(path, with: .color(barColor.opacity(intensity)))
                } else {
                    ctx.fill(path, with: .color(emptyColor))
                }
            }
        }
    }
}

// MARK: - Cohesive Gradient Area Sparkline

private struct MiniAreaSpark: View {
    let values: [Double]
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let count = values.count
            guard count >= 2, size.width > 4, size.height > 4 else { return }
            let maxV = max(1e-6, values.max() ?? 1)
            let hasSignal = (values.max() ?? 0) > 0
            let step = size.width / CGFloat(count - 1)

            var line = Path()
            for (i, v) in values.enumerated() {
                let x = CGFloat(i) * step
                let ratio = hasSignal ? CGFloat(min(1.0, max(0.0, v / maxV))) : 0
                let y = size.height - 1.5 - (size.height - 3.5) * ratio
                if i == 0 {
                    line.move(to: CGPoint(x: x, y: y))
                } else {
                    line.addLine(to: CGPoint(x: x, y: y))
                }
            }

            if hasSignal {
                var area = line
                area.addLine(to: CGPoint(x: size.width, y: size.height))
                area.addLine(to: CGPoint(x: 0, y: size.height))
                area.closeSubpath()
                ctx.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: [color.opacity(0.22), color.opacity(0.01)]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )
            }

            ctx.stroke(
                line,
                with: .color(hasSignal ? color.opacity(0.9) : color.opacity(0.28)),
                style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round)
            )
        }
    }
}
