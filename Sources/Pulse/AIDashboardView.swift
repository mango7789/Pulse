import AppKit
import SwiftUI

// MARK: - High-Chroma Proportional Tri-Provider (GPT Emerald / Gemini Violet / Claude Amber) Color Mixer

private enum AIProviderBlend {
    private struct RGB {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat

        func nsColor(alpha: CGFloat = 1.0) -> NSColor {
            NSColor(calibratedRed: r, green: g, blue: b, alpha: alpha)
        }
    }

    static func nsEmerald(isDark: Bool) -> NSColor {
        isDark
            ? NSColor(calibratedRed: 0.133, green: 0.773, blue: 0.545, alpha: 1.0)
            : NSColor(calibratedRed: 0.020, green: 0.588, blue: 0.412, alpha: 1.0)
    }

    static func nsViolet(isDark: Bool) -> NSColor {
        isDark
            ? NSColor(calibratedRed: 0.685, green: 0.545, blue: 0.990, alpha: 1.0)
            : NSColor(calibratedRed: 0.545, green: 0.345, blue: 0.965, alpha: 1.0)
    }

    static func nsAmber(isDark: Bool) -> NSColor {
        isDark
            ? NSColor(calibratedRed: 0.960, green: 0.595, blue: 0.215, alpha: 1.0)
            : NSColor(calibratedRed: 0.845, green: 0.445, blue: 0.105, alpha: 1.0)
    }

    /// Blends GPT (Emerald), Gemini (Violet), and Claude (Amber) along high-chroma curves without collapsing into grey.
    static func mixNSColor(
        gpt: Double,
        gemini: Double,
        claude: Double = 0,
        isDark: Bool,
        defaultFilter: ProviderFilter = .all
    ) -> NSColor {
        switch defaultFilter {
        case .gpt: return nsEmerald(isDark: isDark)
        case .gemini: return nsViolet(isDark: isDark)
        case .claude: return nsAmber(isDark: isDark)
        case .all: break
        }
        let g = max(0, gpt)
        let m = max(0, gemini)
        let c = max(0, claude)
        if g <= 0 && m <= 0 && c <= 0 {
            return sampleGptGemini(0.5, isDark: isDark).nsColor()
        }
        let gW = g > 0 ? pow(g, 0.55) : 0
        let mW = m > 0 ? pow(m, 0.55) : 0
        let cW = c > 0 ? pow(c, 0.55) : 0
        let sumW = gW + mW + cW
        guard sumW > 0 else { return sampleGptGemini(0.5, isDark: isDark).nsColor() }
        return sampleTriWeights(u: gW / sumW, v: mW / sumW, w: cW / sumW, isDark: isDark)
    }

    /// Perceptual tri-provider blend for heatmap cells where one provider's batch volume may be 10x-50x larger:
    /// pure single-provider cells keep pure Emerald, Violet, or Amber; multi-provider cells compress volume ratios (`x^0.42`)
    /// with a minimum presence floor so every active provider visibly shifts the cell hue.
    static func heatmapCellNSColor(
        gpt: Double,
        gemini: Double,
        claude: Double = 0,
        isDark: Bool,
        filter: ProviderFilter
    ) -> NSColor {
        switch filter {
        case .gpt:
            return nsEmerald(isDark: isDark)
        case .gemini:
            return nsViolet(isDark: isDark)
        case .claude:
            return nsAmber(isDark: isDark)
        case .all:
            let g = max(0, gpt)
            let m = max(0, gemini)
            let c = max(0, claude)
            let activeCount = (g > 0 ? 1 : 0) + (m > 0 ? 1 : 0) + (c > 0 ? 1 : 0)
            if activeCount == 0 {
                return sampleGptGemini(0.5, isDark: isDark).nsColor()
            }
            if activeCount == 1 {
                if g > 0 { return nsEmerald(isDark: isDark) }
                if m > 0 { return nsViolet(isDark: isDark) }
                return nsAmber(isDark: isDark)
            }
            let gW = g > 0 ? pow(g, 0.42) : 0
            let mW = m > 0 ? pow(m, 0.42) : 0
            let cW = c > 0 ? pow(c, 0.42) : 0
            let sumW = max(1e-9, gW + mW + cW)
            let floorVal = activeCount == 2 ? 0.22 : 0.16
            let span = 1.0 - Double(activeCount) * floorVal
            let u = g > 0 ? (floorVal + span * (gW / sumW)) : 0
            let v = m > 0 ? (floorVal + span * (mW / sumW)) : 0
            let w = c > 0 ? (floorVal + span * (cW / sumW)) : 0
            return sampleTriWeights(u: u, v: v, w: w, isDark: isDark)
        }
    }

    static func mixColor(
        gpt: Double,
        gemini: Double,
        claude: Double = 0,
        isDark: Bool,
        defaultFilter: ProviderFilter = .all
    ) -> Color {
        Color(nsColor: mixNSColor(gpt: gpt, gemini: gemini, claude: claude, isDark: isDark, defaultFilter: defaultFilter))
    }

    private static func sampleStops(_ tRaw: Double, stops: [RGB]) -> RGB {
        let t = max(0.0, min(1.0, tRaw))
        let scaled = CGFloat(t) * CGFloat(stops.count - 1)
        let idx = min(Int(scaled), stops.count - 2)
        let frac = scaled - CGFloat(idx)
        let a = stops[idx]
        let b = stops[idx + 1]
        return RGB(
            r: a.r + (b.r - a.r) * frac,
            g: a.g + (b.g - a.g) * frac,
            b: a.b + (b.b - a.b) * frac
        )
    }

    private static func sampleGptGemini(_ geminiRatio: Double, isDark: Bool) -> RGB {
        let stops: [RGB] = isDark
            ? [
                RGB(r: 0.133, g: 0.773, b: 0.545), // 0.00 Pure GPT Emerald (#22C58B)
                RGB(r: 0.210, g: 0.720, b: 0.650), // 0.25 Emerald-Jade
                RGB(r: 0.415, g: 0.615, b: 0.840), // 0.50 Balanced Sage-Amethyst
                RGB(r: 0.575, g: 0.565, b: 0.945), // 0.75 Soft Amethyst
                RGB(r: 0.685, g: 0.545, b: 0.990)  // 1.00 Pure Gemini Violet (#AF8BFC)
            ]
            : [
                RGB(r: 0.020, g: 0.588, b: 0.412), // 0.00 Pure GPT Emerald (#059669)
                RGB(r: 0.095, g: 0.540, b: 0.560), // 0.25 Deep Jade
                RGB(r: 0.305, g: 0.435, b: 0.785), // 0.50 Balanced Slate-Amethyst
                RGB(r: 0.455, g: 0.375, b: 0.905), // 0.75 Rich Amethyst
                RGB(r: 0.545, g: 0.345, b: 0.965)  // 1.00 Pure Gemini Violet (#8B58F6)
            ]
        return sampleStops(geminiRatio, stops: stops)
    }

    private static func sampleGeminiClaude(_ claudeRatio: Double, isDark: Bool) -> RGB {
        let stops: [RGB] = isDark
            ? [
                RGB(r: 0.685, g: 0.545, b: 0.990), // 0.00 Pure Gemini Violet (#AF8BFC)
                RGB(r: 0.840, g: 0.550, b: 0.710), // 0.25 Warm Amethyst-Amber
                RGB(r: 0.920, g: 0.565, b: 0.485), // 0.50 Sunset Amber-Coral
                RGB(r: 0.950, g: 0.580, b: 0.330), // 0.75 Rich Terracotta-Amber
                RGB(r: 0.960, g: 0.595, b: 0.215)  // 1.00 Pure Claude Amber
            ]
            : [
                RGB(r: 0.545, g: 0.345, b: 0.965), // 0.00 Pure Gemini Violet (#8B58F6)
                RGB(r: 0.720, g: 0.370, b: 0.635), // 0.25 Warm Plum-Amber
                RGB(r: 0.810, g: 0.400, b: 0.405), // 0.50 Sunset Terracotta-Coral
                RGB(r: 0.835, g: 0.425, b: 0.235), // 0.75 Rich Ochre-Coral
                RGB(r: 0.845, g: 0.445, b: 0.105)  // 1.00 Pure Claude Amber
            ]
        return sampleStops(claudeRatio, stops: stops)
    }

    private static func sampleGptClaude(_ claudeRatio: Double, isDark: Bool) -> RGB {
        let stops: [RGB] = isDark
            ? [
                RGB(r: 0.133, g: 0.773, b: 0.545), // 0.00 Pure GPT Emerald (#22C58B)
                RGB(r: 0.435, g: 0.770, b: 0.405), // 0.25 Warm Spring-Lime
                RGB(r: 0.725, g: 0.730, b: 0.295), // 0.50 Citrine Gold
                RGB(r: 0.885, g: 0.660, b: 0.245), // 0.75 Golden Amber
                RGB(r: 0.960, g: 0.595, b: 0.215)  // 1.00 Pure Claude Amber
            ]
            : [
                RGB(r: 0.020, g: 0.588, b: 0.412), // 0.00 Pure GPT Emerald (#059669)
                RGB(r: 0.310, g: 0.590, b: 0.275), // 0.25 Moss-Lime
                RGB(r: 0.595, g: 0.545, b: 0.165), // 0.50 Warm Olive-Gold
                RGB(r: 0.755, g: 0.490, b: 0.130), // 0.75 Ochre-Gold
                RGB(r: 0.845, g: 0.445, b: 0.105)  // 1.00 Pure Claude Amber
            ]
        return sampleStops(claudeRatio, stops: stops)
    }

    private static func sampleTriWeights(u: Double, v: Double, w: Double, isDark: Bool) -> NSColor {
        if v <= 0 && w <= 0 { return nsEmerald(isDark: isDark) }
        if u <= 0 && w <= 0 { return nsViolet(isDark: isDark) }
        if u <= 0 && v <= 0 { return nsAmber(isDark: isDark) }
        if w <= 0 { return sampleGptGemini(v / (u + v), isDark: isDark).nsColor() }
        if u <= 0 { return sampleGeminiClaude(w / (v + w), isDark: isDark).nsColor() }
        if v <= 0 { return sampleGptClaude(w / (u + w), isDark: isDark).nsColor() }

        let cGM = sampleGptGemini(v / (u + v), isDark: isDark)
        let cMC = sampleGeminiClaude(w / (v + w), isDark: isDark)
        let cGC = sampleGptClaude(w / (u + w), isDark: isDark)
        let wGM = CGFloat(u * v)
        let wMC = CGFloat(v * w)
        let wGC = CGFloat(u * w)
        let denom = max(1e-9, wGM + wMC + wGC)
        let edgeR = (wGM * cGM.r + wMC * cMC.r + wGC * cGC.r) / denom
        let edgeG = (wGM * cGM.g + wMC * cMC.g + wGC * cGC.g) / denom
        let edgeB = (wGM * cGM.b + wMC * cMC.b + wGC * cGC.b) / denom

        let bubble = CGFloat(min(1.0, 27.0 * u * v * w)) * 0.68
        let center = isDark
            ? RGB(r: 0.895, g: 0.575, b: 0.425)
            : RGB(r: 0.785, g: 0.445, b: 0.315)
        return NSColor(
            calibratedRed: edgeR * (1.0 - bubble) + center.r * bubble,
            green: edgeG * (1.0 - bubble) + center.g * bubble,
            blue: edgeB * (1.0 - bubble) + center.b * bubble,
            alpha: 1.0
        )
    }
}

// MARK: - Precomputed AI Dashboard Snapshot (Off-Main-Thread, Dual-Provider Split)

private struct DualSplitValue: Sendable, Equatable {
    var gpt: Double = 0
    var gemini: Double = 0
    var claude: Double = 0
    var total: Double { gpt + gemini + claude }
}

private struct AIModelRowData: Identifiable, Sendable {
    let id: String
    let provider: AIProvider
    let rawModel: String
    let displayModel: String
    let tokens: Int
    let costUSD: Double
    let requests: Int
}

private struct ProjectDayBucket: Sendable {
    var gptTokens: Int = 0
    var geminiTokens: Int = 0
    var claudeTokens: Int = 0
    var gptCostUSD: Double = 0
    var geminiCostUSD: Double = 0
    var claudeCostUSD: Double = 0
    var requests: Int = 0

    var totalTokens: Int { gptTokens + geminiTokens + claudeTokens }
    var totalCostUSD: Double { gptCostUSD + geminiCostUSD + claudeCostUSD }
}

private struct AIProjectUsageRow: Identifiable, Sendable {
    let id: String
    let name: String
    let host: String?
    let providers: [AIProvider]
    let gptTokens: Int
    let geminiTokens: Int
    let claudeTokens: Int
    let gptCostUSD: Double
    let geminiCostUSD: Double
    let claudeCostUSD: Double
    let requests: Int
    let firstActiveAt: Date
    let lastActiveAt: Date
    let daily: [ProjectDayBucket]

    var tokens: Int { gptTokens + geminiTokens + claudeTokens }
    var costUSD: Double { gptCostUSD + geminiCostUSD + claudeCostUSD }
}

private struct HeatmapCellMetrics: Sendable {
    var gptTokens: Double = 0
    var geminiTokens: Double = 0
    var claudeTokens: Double = 0
    var gptRequests: Double = 0
    var geminiRequests: Double = 0
    var claudeRequests: Double = 0
    var gptCost: Double = 0
    var geminiCost: Double = 0
    var claudeCost: Double = 0

    func pair(for metric: Int) -> DualSplitValue {
        switch metric {
        case 0: return DualSplitValue(gpt: gptTokens, gemini: geminiTokens, claude: claudeTokens)
        case 1: return DualSplitValue(gpt: gptRequests, gemini: geminiRequests, claude: claudeRequests)
        default: return DualSplitValue(gpt: gptCost, gemini: geminiCost, claude: claudeCost)
        }
    }
}

private struct MultiMetricHeatmap: Sendable {
    var dayLabels: [String] = []
    var flatCells: [HeatmapCellMetrics] = [] // 1D contiguous [day * 6 + slot] (1 heap block instead of 265)
    var maxTokens: Double = 0
    var maxRequests: Double = 0
    var maxCosts: Double = 0
    var maxGptTokens: Double = 0
    var maxGeminiTokens: Double = 0
    var maxClaudeTokens: Double = 0
    var maxGptRequests: Double = 0
    var maxGeminiRequests: Double = 0
    var maxClaudeRequests: Double = 0
    var maxGptCosts: Double = 0
    var maxGeminiCosts: Double = 0
    var maxClaudeCosts: Double = 0
    var dayTokens: [DualSplitValue] = []
    var dayRequests: [DualSplitValue] = []
    var dayCosts: [DualSplitValue] = []

    @inline(__always)
    func cell(day: Int, slot: Int) -> HeatmapCellMetrics {
        let idx = day * 6 + slot
        return (idx >= 0 && idx < flatCells.count) ? flatCells[idx] : HeatmapCellMetrics()
    }
}

private struct AIDashboardComputed: Sendable {
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cachedTokens: Int = 0
    var gptInputTokens: Int = 0
    var gptOutputTokens: Int = 0
    var gptCachedTokens: Int = 0
    var geminiInputTokens: Int = 0
    var geminiOutputTokens: Int = 0
    var geminiCachedTokens: Int = 0
    var claudeInputTokens: Int = 0
    var claudeOutputTokens: Int = 0
    var claudeCachedTokens: Int = 0

    var totalTokens: Int = 0
    var requestCount: Int = 0
    var gptRequests: Int = 0
    var geminiRequests: Int = 0
    var claudeRequests: Int = 0

    var estimatedCostUSD: Double = 0
    var gptCostUSD: Double = 0
    var geminiCostUSD: Double = 0
    var claudeCostUSD: Double = 0
    var cacheSavedUSD: Double = 0
    var avgTPS: Double? = nil

    var bucketLabels: [String] = []
    var trendRequests: [DualSplitValue] = []
    var trendTokens: [DualSplitValue] = []
    var trendCosts: [DualSplitValue] = []

    var heatmap = MultiMetricHeatmap()
    var models: [AIModelRowData] = []
    var projects: [AIProjectUsageRow] = []

    private static func formatMonthDay(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.month, .day], from: date)
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%02d/%02d", m, d)
    }

    private static func formatHourBucket(_ date: Date, calendar: Calendar) -> String {
        let h = calendar.component(.hour, from: date)
        return String(format: "%02d:00", h)
    }

    static func compute(
        batches: [RecordBatch],
        timeRange: TimeRangeFilter,
        providerFilter: ProviderFilter,
        remoteStartEpochs: [UInt16: Double],
        customNames: [String: String]
    ) -> AIDashboardComputed {
        var out = AIDashboardComputed()
        let now = Date()
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)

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

        var bLabels: [String] = []
        bLabels.reserveCapacity(bucketCount)
        if isHourlyTrend {
            for i in 0..<bucketCount {
                let hoursAgo = (bucketCount - 1) - i
                let d = now.addingTimeInterval(-Double(hoursAgo) * 3600.0)
                bLabels.append(formatHourBucket(d, calendar: cal))
            }
        } else {
            for i in 0..<bucketCount {
                let d = cal.date(byAdding: .day, value: i - (bucketCount - 1), to: today) ?? today
                bLabels.append(formatMonthDay(d, calendar: cal))
            }
        }
        out.bucketLabels = bLabels

        var tReqs = Array(repeating: DualSplitValue(), count: bucketCount)
        var tToks = Array(repeating: DualSplitValue(), count: bucketCount)
        var tCosts = Array(repeating: DualSplitValue(), count: bucketCount)

        var calc = Pricing.Calculator()
        var totalCharge = Pricing.Charge()
        var gptCharge = Pricing.Charge()
        var geminiCharge = Pricing.Charge()
        var claudeCharge = Pricing.Charge()
        var tpsSum = 0.0
        var tpsCount = 0

        struct ModelKey: Hashable {
            let provider: AIProvider
            let modelID: UInt32
        }
        struct ModelAcc {
            var provider: AIProvider
            var modelID: UInt32
            var tokens: Int = 0
            var costUSD: Double = 0
            var requests: Int = 0
        }
        var modelMap: [ModelKey: ModelAcc] = [:]

        struct ProjectGroupKey: Hashable {
            let base: String
            let hostID: UInt16
            let unassignedBucket: Int8
        }
        let projStripDays = 18

        struct ProjAcc {
            var name: String
            var hostID: UInt16
            var gptTokens: Int = 0
            var geminiTokens: Int = 0
            var claudeTokens: Int = 0
            var gptCostUSD: Double = 0
            var geminiCostUSD: Double = 0
            var claudeCostUSD: Double = 0
            var requests: Int = 0
            var firstActiveEpoch: Double
            var lastActiveEpoch: Double
            var daily: [ProjectDayBucket]
        }
        var projMap: [ProjectGroupKey: ProjAcc] = [:]
        var projMetaCache: [UInt32: (name: String, base: String, isUnassigned: Bool)] = [:]

        let nowEpoch = now.timeIntervalSince1970
        let todayStart = today.timeIntervalSince1970
        @inline(__always) func dayDiffAndSlot(_ epoch: Double) -> (dayDiff: Int, slot: Int) {
            let delta = epoch - todayStart
            let dFloor = floor(delta / 86400.0)
            let secInDay = delta - dFloor * 86400.0
            let slot = min(5, max(0, Int(secInDay / 14400.0)))
            return (Int(-dFloor), slot)
        }

        var earliestEpoch = todayStart
        var sawAnyProviderRecord = false
        for batch in batches {
            for r in batch.records where providerFilter.includes(r.provider) {
                if !sawAnyProviderRecord || r.timestampEpoch < earliestEpoch {
                    earliestEpoch = r.timestampEpoch
                    sawAnyProviderRecord = true
                }
            }
        }
        let earliestDay = cal.startOfDay(for: Date(timeIntervalSince1970: earliestEpoch))
        let rawSpan = (cal.dateComponents([.day], from: earliestDay, to: today).day ?? 0) + 1
        let heatmapDays = max(24, min(730, rawSpan))
        let labels: [String] = (0..<heatmapDays).map { i in
            let d = cal.date(byAdding: .day, value: i - (heatmapDays - 1), to: today) ?? today
            return formatMonthDay(d, calendar: cal)
        }
        var flatCells = Array(repeating: HeatmapCellMetrics(), count: heatmapDays * 6)
        var dayToks = Array(repeating: DualSplitValue(), count: heatmapDays)
        var dayReqs = Array(repeating: DualSplitValue(), count: heatmapDays)
        var dayCosts = Array(repeating: DualSplitValue(), count: heatmapDays)
        let startEpoch = timeRange.startDate(at: now)?.timeIntervalSince1970
        let useRemoteRollingToday = (timeRange == .today && !remoteStartEpochs.isEmpty)

        @inline(__always) func accumulateHeatmap(record r: RequestRecord, dayDiff: Int, slot: Int, usd: Double) {
            guard dayDiff >= 0 && dayDiff < heatmapDays else { return }
            let dayIdx = (heatmapDays - 1) - dayDiff
            let cellIdx = dayIdx * 6 + slot
            let tok = Double(r.totalTokens)
            let req = Double(r.requestCount)
            if r.provider == .gpt {
                flatCells[cellIdx].gptTokens += tok
                flatCells[cellIdx].gptRequests += req
                flatCells[cellIdx].gptCost += usd
                dayToks[dayIdx].gpt += tok
                dayReqs[dayIdx].gpt += req
                dayCosts[dayIdx].gpt += usd
            } else if r.provider == .claude {
                flatCells[cellIdx].claudeTokens += tok
                flatCells[cellIdx].claudeRequests += req
                flatCells[cellIdx].claudeCost += usd
                dayToks[dayIdx].claude += tok
                dayReqs[dayIdx].claude += req
                dayCosts[dayIdx].claude += usd
            } else {
                flatCells[cellIdx].geminiTokens += tok
                flatCells[cellIdx].geminiRequests += req
                flatCells[cellIdx].geminiCost += usd
                dayToks[dayIdx].gemini += tok
                dayReqs[dayIdx].gemini += req
                dayCosts[dayIdx].gemini += usd
            }
        }

        let pool = AIInternPool.shared

        for batch in batches {
            for r in batch.records {
                guard providerFilter.includes(r.provider) else { continue }

                let charge = calc.charge(for: r)
                let chargeUSD = charge.usd
                let epoch = r.timestampEpoch
                let (dayDiff, slot) = dayDiffAndSlot(epoch)
                accumulateHeatmap(record: r, dayDiff: dayDiff, slot: slot, usd: chargeUSD)

                if let cutoff = (useRemoteRollingToday && r.hostID != 0 ? remoteStartEpochs[r.hostID] : nil) ?? startEpoch,
                   epoch < cutoff {
                    continue
                }

                out.inputTokens += r.inputTokens
                out.outputTokens += r.outputTokens
                out.cachedTokens += r.cachedTokens
                out.requestCount += r.requestCount
                totalCharge.add(charge)

                let isGPT = (r.provider == .gpt)
                if isGPT {
                    out.gptRequests += r.requestCount
                    out.gptInputTokens += r.inputTokens
                    out.gptOutputTokens += r.outputTokens
                    out.gptCachedTokens += r.cachedTokens
                    gptCharge.add(charge)
                } else if r.provider == .gemini {
                    out.geminiRequests += r.requestCount
                    out.geminiInputTokens += r.inputTokens
                    out.geminiOutputTokens += r.outputTokens
                    out.geminiCachedTokens += r.cachedTokens
                    geminiCharge.add(charge)
                } else if r.provider == .claude {
                    out.claudeRequests += r.requestCount
                    out.claudeInputTokens += r.inputTokens
                    out.claudeOutputTokens += r.outputTokens
                    out.claudeCachedTokens += r.cachedTokens
                    claudeCharge.add(charge)
                }

                if let tps = r.tps {
                    let samples = r.measuredRequestCount ?? r.requestCount
                    tpsSum += tps * Double(samples)
                    tpsCount += samples
                }

                let bucketIdx: Int?
                if isHourlyTrend {
                    let hoursAgo = Int(floor((nowEpoch - epoch) / 3600.0))
                    bucketIdx = (hoursAgo >= 0 && hoursAgo < bucketCount) ? ((bucketCount - 1) - hoursAgo) : nil
                } else {
                    bucketIdx = (dayDiff >= 0 && dayDiff < bucketCount) ? ((bucketCount - 1) - dayDiff) : nil
                }
                if let idx = bucketIdx {
                    if isGPT {
                        tReqs[idx].gpt += Double(r.requestCount)
                        tToks[idx].gpt += Double(r.totalTokens)
                        tCosts[idx].gpt += chargeUSD
                    } else if r.provider == .claude {
                        tReqs[idx].claude += Double(r.requestCount)
                        tToks[idx].claude += Double(r.totalTokens)
                        tCosts[idx].claude += chargeUSD
                    } else {
                        tReqs[idx].gemini += Double(r.requestCount)
                        tToks[idx].gemini += Double(r.totalTokens)
                        tCosts[idx].gemini += chargeUSD
                    }
                }

                let mKey = ModelKey(provider: r.provider, modelID: r.modelID)
                var mEntry = modelMap[mKey] ?? ModelAcc(provider: r.provider, modelID: r.modelID)
                mEntry.tokens += r.totalTokens
                mEntry.costUSD += chargeUSD
                mEntry.requests += r.requestCount
                modelMap[mKey] = mEntry

                let meta: (name: String, base: String, isUnassigned: Bool)
                if let cachedMeta = projMetaCache[r.projectID] {
                    meta = cachedMeta
                } else {
                    let proj = pool.project(for: r.projectID)
                    let rawPath = proj.projectPath ?? ""
                    let custom = rawPath.isEmpty ? nil : customNames[rawPath]
                    let rawName = (custom ?? proj.projectName).trimmingCharacters(in: .whitespacesAndNewlines)
                    let unassigned = rawName.isEmpty || rawName == "未归类" || rawName == "未归属" || looksLikeUUIDOrHash(rawName)
                    let base = rawPath.isEmpty ? rawName : rawPath
                    let computedMeta = (rawName, base, unassigned)
                    projMetaCache[r.projectID] = computedMeta
                    meta = computedMeta
                }

                let resolvedName: String
                let groupKey: ProjectGroupKey
                if meta.isUnassigned {
                    switch r.provider {
                    case .gemini:
                        resolvedName = "独立对话"
                        groupKey = ProjectGroupKey(base: "", hostID: r.hostID, unassignedBucket: 1)
                    case .gpt:
                        resolvedName = "Codex 对话"
                        groupKey = ProjectGroupKey(base: "", hostID: r.hostID, unassignedBucket: 2)
                    case .claude:
                        resolvedName = "其他对话"
                        groupKey = ProjectGroupKey(base: "", hostID: r.hostID, unassignedBucket: 3)
                    }
                } else {
                    resolvedName = meta.name
                    groupKey = ProjectGroupKey(base: meta.base, hostID: r.hostID, unassignedBucket: 0)
                }

                var pEntry = projMap[groupKey] ?? ProjAcc(
                    name: resolvedName,
                    hostID: r.hostID,
                    firstActiveEpoch: epoch,
                    lastActiveEpoch: epoch,
                    daily: Array(repeating: ProjectDayBucket(), count: projStripDays)
                )
                pEntry.requests += r.requestCount
                if epoch < pEntry.firstActiveEpoch { pEntry.firstActiveEpoch = epoch }
                if epoch > pEntry.lastActiveEpoch { pEntry.lastActiveEpoch = epoch }

                if isGPT {
                    pEntry.gptTokens += r.totalTokens
                    pEntry.gptCostUSD += chargeUSD
                } else if r.provider == .claude {
                    pEntry.claudeTokens += r.totalTokens
                    pEntry.claudeCostUSD += chargeUSD
                } else {
                    pEntry.geminiTokens += r.totalTokens
                    pEntry.geminiCostUSD += chargeUSD
                }

                if dayDiff >= 0 && dayDiff < projStripDays {
                    let dIdx = (projStripDays - 1) - dayDiff
                    pEntry.daily[dIdx].requests += r.requestCount
                    if isGPT {
                        pEntry.daily[dIdx].gptTokens += r.totalTokens
                        pEntry.daily[dIdx].gptCostUSD += chargeUSD
                    } else if r.provider == .claude {
                        pEntry.daily[dIdx].claudeTokens += r.totalTokens
                        pEntry.daily[dIdx].claudeCostUSD += chargeUSD
                    } else {
                        pEntry.daily[dIdx].geminiTokens += r.totalTokens
                        pEntry.daily[dIdx].geminiCostUSD += chargeUSD
                    }
                }
                projMap[groupKey] = pEntry
            }
        }

        var maxTok = 0.0, maxReq = 0.0, maxCost = 0.0
        var maxGptTok = 0.0, maxGemTok = 0.0, maxCldTok = 0.0
        var maxGptReq = 0.0, maxGemReq = 0.0, maxCldReq = 0.0
        var maxGptCost = 0.0, maxGemCost = 0.0, maxCldCost = 0.0
        for c in flatCells {
            maxTok = max(maxTok, c.gptTokens + c.geminiTokens + c.claudeTokens)
            maxReq = max(maxReq, c.gptRequests + c.geminiRequests + c.claudeRequests)
            maxCost = max(maxCost, c.gptCost + c.geminiCost + c.claudeCost)
            maxGptTok = max(maxGptTok, c.gptTokens)
            maxGemTok = max(maxGemTok, c.geminiTokens)
            maxCldTok = max(maxCldTok, c.claudeTokens)
            maxGptReq = max(maxGptReq, c.gptRequests)
            maxGemReq = max(maxGemReq, c.geminiRequests)
            maxCldReq = max(maxCldReq, c.claudeRequests)
            maxGptCost = max(maxGptCost, c.gptCost)
            maxGemCost = max(maxGemCost, c.geminiCost)
            maxCldCost = max(maxCldCost, c.claudeCost)
        }

        out.totalTokens = out.inputTokens + out.outputTokens
        out.estimatedCostUSD = totalCharge.usd
        out.gptCostUSD = gptCharge.usd
        out.geminiCostUSD = geminiCharge.usd
        out.claudeCostUSD = claudeCharge.usd
        out.cacheSavedUSD = totalCharge.savings / 1_000_000_000.0
        out.avgTPS = tpsCount > 0 ? (tpsSum / Double(tpsCount)) : nil
        out.trendRequests = tReqs
        out.trendTokens = tToks
        out.trendCosts = tCosts

        out.heatmap = MultiMetricHeatmap(
            dayLabels: labels,
            flatCells: flatCells,
            maxTokens: maxTok,
            maxRequests: maxReq,
            maxCosts: maxCost,
            maxGptTokens: maxGptTok,
            maxGeminiTokens: maxGemTok,
            maxClaudeTokens: maxCldTok,
            maxGptRequests: maxGptReq,
            maxGeminiRequests: maxGemReq,
            maxClaudeRequests: maxCldReq,
            maxGptCosts: maxGptCost,
            maxGeminiCosts: maxGemCost,
            maxClaudeCosts: maxCldCost,
            dayTokens: dayToks,
            dayRequests: dayReqs,
            dayCosts: dayCosts
        )

        out.models = modelMap.values
            .map { acc -> (acc: ModelAcc, rawModel: String) in
                (acc, pool.model(for: acc.modelID))
            }
            .sorted {
                if $0.acc.tokens == $1.acc.tokens { return $0.rawModel < $1.rawModel }
                return $0.acc.tokens > $1.acc.tokens
            }
            .map { item in
                AIModelRowData(
                    id: "\(item.acc.provider.rawValue)::\(item.rawModel)",
                    provider: item.acc.provider,
                    rawModel: item.rawModel,
                    displayModel: compactModelDisplayName(item.rawModel),
                    tokens: item.acc.tokens,
                    costUSD: item.acc.costUSD,
                    requests: item.acc.requests
                )
            }

        out.projects = projMap
            .sorted {
                let aTot = $0.value.gptTokens + $0.value.geminiTokens + $0.value.claudeTokens
                let bTot = $1.value.gptTokens + $1.value.geminiTokens + $1.value.claudeTokens
                if aTot == bTot { return $0.value.name < $1.value.name }
                return aTot > bTot
            }
            .map { key, val in
                let ranked: [(AIProvider, Int)] = [
                    (.gpt, val.gptTokens),
                    (.gemini, val.geminiTokens),
                    (.claude, val.claudeTokens)
                ]
                var ordered = ranked.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }.map(\.0)
                if ordered.isEmpty { ordered = [.gemini] }
                let hostStr = pool.host(for: val.hostID)
                return AIProjectUsageRow(
                    id: "\(key.unassignedBucket)|\(hostStr ?? "")|\(key.base)",
                    name: val.name,
                    host: hostStr,
                    providers: ordered,
                    gptTokens: val.gptTokens,
                    geminiTokens: val.geminiTokens,
                    claudeTokens: val.claudeTokens,
                    gptCostUSD: val.gptCostUSD,
                    geminiCostUSD: val.geminiCostUSD,
                    claudeCostUSD: val.claudeCostUSD,
                    requests: val.requests,
                    firstActiveAt: Date(timeIntervalSince1970: val.firstActiveEpoch),
                    lastActiveAt: Date(timeIntervalSince1970: val.lastActiveEpoch),
                    daily: val.daily
                )
            }

        return out
    }

    private static func compactModelDisplayName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slash = s.lastIndex(of: "/") {
            s = String(s[s.index(after: slash)...])
        }
        let lower = s.lowercased()
        for prefix in ["gemini-", "gpt-", "codex-", "claude-"] {
            if lower.hasPrefix(prefix) && s.count > prefix.count {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        for suffix in ["-preview", "-latest"] {
            if s.lowercased().hasSuffix(suffix) && s.count > suffix.count {
                s = String(s.dropLast(suffix.count))
            }
        }
        return s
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
    @AppStorage("Pulse.projectSortMode") private var projectSortMode: Int = 0    // 0: Tokens, 1: Recent
    @State private var showServersPanel: Bool = false
    @State private var newServerHost: String = ""
    @State private var hoveredCell: (day: Int, slot: Int)? = nil
    @State private var selectedHeatmapDay: Int? = nil
    @State private var hoveredModelID: String? = nil
    @State private var computed = AIDashboardComputed()
    @State private var computeTask: Task<Void, Never>? = nil

    private var recomputeKey: String {
        let namesSig = engine.customProjectNames.isEmpty
            ? ""
            : engine.customProjectNames.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ";")
        return "\(engine.dashboardDataRevision)|\(engine.timeRange.rawValue)|\(engine.providerFilter.rawValue)|\(namesSig)"
    }

    private func blendedAccent(gpt: Double, gemini: Double, claude: Double = 0) -> Color {
        switch engine.providerFilter {
        case .gpt: return theme.emerald
        case .gemini: return theme.violet
        case .claude: return theme.amber
        case .all:
            return AIProviderBlend.mixColor(gpt: gpt, gemini: gemini, claude: claude, isDark: theme.isDark, defaultFilter: .all)
        }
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
                    .frame(height: 204)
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
            .frame(height: 462)
            .animation(.easeOut(duration: 0.14), value: showServersPanel)
        }
        .onAppear { scheduleRecompute(immediateIfSmall: true) }
        .onChange(of: recomputeKey) { _, _ in
            selectedHeatmapDay = nil
            hoveredCell = nil
            scheduleRecompute(immediateIfSmall: true)
        }
        .onDisappear {
            computeTask?.cancel()
            FloatingTooltip.shared.hide()
        }
    }

    private func scheduleRecompute(immediateIfSmall: Bool = false) {
        computeTask?.cancel()
        let batches = engine.dashboardBatches
        let totalCount = engine.dashboardRecordCount
        let pFilter = engine.providerFilter
        let tRange = engine.timeRange
        let remoteStarts = tRange == .today ? engine.remoteRollingStartEpochs : [:]
        let customNames = engine.customProjectNames

        if (immediateIfSmall && totalCount <= 30_000) || (computed.requestCount == 0 && totalCount > 0) {
            computed = autoreleasepool {
                AIDashboardComputed.compute(
                    batches: batches,
                    timeRange: tRange,
                    providerFilter: pFilter,
                    remoteStartEpochs: remoteStarts,
                    customNames: customNames
                )
            }
            return
        }

        computeTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                autoreleasepool {
                    AIDashboardComputed.compute(
                        batches: batches,
                        timeRange: tRange,
                        providerFilter: pFilter,
                        remoteStartEpochs: remoteStarts,
                        customNames: customNames
                    )
                }
            }.value
            guard !Task.isCancelled else { return }
            computed = result
        }
    }

    // MARK: - Top Filter Toolbar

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
                AISegmentPill(title: "全部", dotColor: nil, isActive: engine.providerFilter == .all, theme: theme, horizontalPadding: 7.5, verticalPadding: 4, fontSize: 10.5) {
                    engine.providerFilter = .all
                }
                AISegmentPill(title: "GPT", dotColor: theme.emerald, isActive: engine.providerFilter == .gpt, theme: theme, horizontalPadding: 7.5, verticalPadding: 4, fontSize: 10.5) {
                    engine.providerFilter = .gpt
                }
                AISegmentPill(title: "Gemini", dotColor: theme.violet, isActive: engine.providerFilter == .gemini, theme: theme, horizontalPadding: 7.5, verticalPadding: 4, fontSize: 10.5) {
                    engine.providerFilter = .gemini
                }
                AISegmentPill(title: "Claude", dotColor: theme.amber, isActive: engine.providerFilter == .claude, theme: theme, horizontalPadding: 7.5, verticalPadding: 4, fontSize: 10.5) {
                    engine.providerFilter = .claude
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

    // MARK: - 3 Dual-Blended KPI Cards with Cursor Top-Right Breakdown Tooltip

    private func requestsKPICard(data: AIDashboardComputed) -> some View {
        let tpsText = AIFormatters.tps(data.avgTPS)
        let cardAccent = blendedAccent(
            gpt: Double(data.gptRequests),
            gemini: Double(data.geminiRequests),
            claude: Double(data.claudeRequests)
        )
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

            HStack(spacing: 5) {
                if engine.providerFilter == .all {
                    HStack(spacing: 2.5) {
                        Circle().fill(theme.emerald).frame(width: 4.5, height: 4.5)
                        Text(AIFormatters.tokens(data.gptRequests))
                    }
                    HStack(spacing: 2.5) {
                        Circle().fill(theme.violet).frame(width: 4.5, height: 4.5)
                        Text(AIFormatters.tokens(data.geminiRequests))
                    }
                    if data.claudeRequests > 0 {
                        HStack(spacing: 2.5) {
                            Circle().fill(theme.amber).frame(width: 4.5, height: 4.5)
                            Text(AIFormatters.tokens(data.claudeRequests))
                        }
                    }
                } else {
                    Text("曲线窗口 \(trendSpanHint)")
                }
                Spacer(minLength: 0)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .font(.system(size: 8.8))
            .monospacedDigit()
            .foregroundStyle(theme.text3)

            BlendedAreaSpark(
                values: data.trendRequests,
                providerFilter: engine.providerFilter,
                fallbackColor: cardAccent,
                theme: theme
            )
            .frame(height: 18)
        }
    }

    private func tokensKPICard(data: AIDashboardComputed) -> some View {
        let cachePct = data.inputTokens > 0
            ? Int(round(Double(data.cachedTokens) * 100.0 / Double(data.inputTokens)))
            : 0
        let gptTok = Double(data.gptInputTokens + data.gptOutputTokens)
        let gemTok = Double(data.geminiInputTokens + data.geminiOutputTokens)
        let cldTok = Double(data.claudeInputTokens + data.claudeOutputTokens)
        let cardAccent = blendedAccent(gpt: gptTok, gemini: gemTok, claude: cldTok)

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
                Text("↑ \(AIFormatters.tokens(data.inputTokens)) · ↓ \(AIFormatters.tokens(data.outputTokens))")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .font(.system(size: 8.8))
            .monospacedDigit()
            .foregroundStyle(theme.text3)

            BlendedAreaSpark(
                values: data.trendTokens,
                providerFilter: engine.providerFilter,
                fallbackColor: cardAccent,
                theme: theme
            )
            .frame(height: 18)
        }
    }

    private func costKPICard(data: AIDashboardComputed) -> some View {
        let avgReqCost = data.requestCount > 0 ? data.estimatedCostUSD / Double(data.requestCount) : 0
        let hasSavings = data.cacheSavedUSD >= 0.01
        let cardAccent = blendedAccent(gpt: data.gptCostUSD, gemini: data.geminiCostUSD, claude: data.claudeCostUSD)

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

            BlendedAreaSpark(
                values: data.trendCosts,
                providerFilter: engine.providerFilter,
                fallbackColor: cardAccent,
                theme: theme
            )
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

    // MARK: - Heatmap Section (Native AppKit NSScrollView + Per-Cell Proportional Blend + Cursor Tooltip)

    private func heatmapCardSection(data: AIDashboardComputed) -> some View {
        let hm = data.heatmap
        let (activeMax, activeGptMax, activeGemMax, activeCldMax): (Double, Double, Double, Double) = {
            switch heatmapMetric {
            case 0: return (hm.maxTokens, hm.maxGptTokens, hm.maxGeminiTokens, hm.maxClaudeTokens)
            case 1: return (hm.maxRequests, hm.maxGptRequests, hm.maxGeminiRequests, hm.maxClaudeRequests)
            default: return (hm.maxCosts, hm.maxGptCosts, hm.maxGeminiCosts, hm.maxClaudeCosts)
            }
        }()
        let totalDays = hm.dayLabels.count

        return aiCard {
            HStack(alignment: .center, spacing: 6) {
                Text("使用热力图")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.text)

                if let cell = hoveredCell,
                   cell.day >= 0, cell.day < totalDays,
                   cell.slot >= 0, cell.slot < 6 {
                    let pair = hm.cell(day: cell.day, slot: cell.slot).pair(for: heatmapMetric)
                    let hdrColor = Color(
                        nsColor: AIProviderBlend.heatmapCellNSColor(
                            gpt: pair.gpt,
                            gemini: pair.gemini,
                            claude: pair.claude,
                            isDark: theme.isDark,
                            filter: engine.providerFilter
                        )
                    )
                    Text("\(hm.dayLabels[cell.day]) \(slotRangeText(cell.slot)) · \(formatHeatmapValue(pair.total))")
                        .font(.system(size: 9.4, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(hdrColor)
                        .lineLimit(1)
                } else if let sel = selectedHeatmapDay,
                          sel >= 0, sel < totalDays {
                    let dTok = hm.dayTokens[sel]
                    let dReq = hm.dayRequests[sel]
                    let dCost = hm.dayCosts[sel]
                    let hdrColor = Color(
                        nsColor: AIProviderBlend.heatmapCellNSColor(
                            gpt: dTok.gpt,
                            gemini: dTok.gemini,
                            claude: dTok.claude,
                            isDark: theme.isDark,
                            filter: engine.providerFilter
                        )
                    )
                    Button(action: { selectedHeatmapDay = nil }) {
                        HStack(spacing: 3) {
                            Text("\(hm.dayLabels[sel]) 全天 · \(AIFormatters.tokens(Int(dTok.total.rounded()))) · \(Int(dReq.total.rounded()))次 · \(AIFormatters.compactUSD(dCost.total))")
                                .font(.system(size: 9.2, weight: .semibold))
                                .monospacedDigit()
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 9))
                        }
                        .foregroundStyle(hdrColor)
                    }
                    .buttonStyle(.plain)
                    .help("点击取消日期锁定")
                } else {
                    Text(totalDays > 30 ? "共 \(totalDays) 天 · 左右滑动浏览" : "共 \(totalDays) 天 · 悬浮查看明细")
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

            NativeHeatmapScrollView(
                dayLabels: hm.dayLabels,
                flatCells: hm.flatCells,
                metric: heatmapMetric,
                maxValue: activeMax,
                maxGptValue: activeGptMax,
                maxGeminiValue: activeGemMax,
                maxClaudeValue: activeCldMax,
                providerFilter: engine.providerFilter,
                hoveredCell: $hoveredCell,
                selectedDay: $selectedHeatmapDay,
                theme: theme
            )
            .frame(height: 94)
        }
    }

    // MARK: - Model Distribution (Prefix-Stripped Green/Purple Model Names + Zero Ellipsis)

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
                HStack(alignment: .center, spacing: 5.5) {
                    let slices: [(id: String, value: Double, color: Color)] = Array(sortedModels.enumerated()).map { idx, m in
                        let v = modelMetric == 0 ? Double(m.tokens) : max(0.0, m.costUSD)
                        return (m.id, v, modelSliceColor(model: m, index: idx))
                    }

                    DonutChartView(
                        slices: slices,
                        highlightedID: hoveredModelID,
                        centerTop: centerTop,
                        centerBottom: centerBottom,
                        theme: theme
                    )
                    .frame(width: 70, height: 70)

                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 3.0) {
                            ForEach(Array(sortedModels.enumerated()), id: \.element.id) { idx, m in
                                let val = modelMetric == 0 ? Double(m.tokens) : m.costUSD
                                let pct = min(100.0, val * 100.0 / totalMetricVal)
                                let sliceColor = modelSliceColor(model: m, index: idx)
                                let nameColor = providerColor(m.provider)
                                let isHover = hoveredModelID == m.id

                                HStack(spacing: 3.5) {
                                    Circle()
                                        .fill(sliceColor)
                                        .frame(width: 5.2, height: 5.2)

                                    Text(m.displayModel)
                                        .font(.system(size: 9.0, weight: isHover ? .semibold : .medium))
                                        .foregroundStyle(nameColor)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.66)
                                        .truncationMode(.tail)
                                        .layoutPriority(-1)

                                    Spacer(minLength: 2)

                                    Text(
                                        modelMetric == 0
                                            ? (pct >= 1 ? String(format: "%.0f%%", pct) : "<1%")
                                            : AIFormatters.shortUSD(m.costUSD)
                                    )
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(isHover ? nameColor : theme.text2)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                }
                                .padding(.horizontal, 2.5)
                                .padding(.vertical, 1.8)
                                .background(
                                    isHover ? theme.surface2 : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )
                                .contentShape(Rectangle())
                                .onHover { hovering in
                                    if hovering {
                                        if hoveredModelID != m.id { hoveredModelID = m.id }
                                    } else if hoveredModelID == m.id {
                                        hoveredModelID = nil
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    .frame(maxHeight: .infinity)
                    .mask(
                        LinearGradient(
                            stops: sortedModels.count > 8
                                ? [
                                    .init(color: .black, location: 0.0),
                                    .init(color: .black, location: 0.90),
                                    .init(color: .black.opacity(0.0), location: 1.0)
                                ]
                                : [.init(color: .black, location: 0.0), .init(color: .black, location: 1.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }
        }
    }

    // MARK: - Project Usage (Concrete Values + Active Dates + Daily Hover Tooltip)

    private func projectUsageCard(data: AIDashboardComputed) -> some View {
        let sortedProjects: [AIProjectUsageRow] = projectSortMode == 0
            ? data.projects
            : data.projects.sorted {
                if $0.lastActiveAt == $1.lastActiveAt { return $0.tokens > $1.tokens }
                return $0.lastActiveAt > $1.lastActiveAt
            }

        return aiCard {
            HStack(spacing: 4) {
                Text("项目用量")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.text)
                Text("\(data.projects.count)")
                    .font(.system(size: 9, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(theme.text3)
                Spacer()
                HStack(spacing: 2) {
                    AISegmentPill(title: "用量", dotColor: nil, isActive: projectSortMode == 0, theme: theme, horizontalPadding: 6.5, verticalPadding: 2, fontSize: 9) { projectSortMode = 0 }
                    AISegmentPill(title: "最近", dotColor: nil, isActive: projectSortMode == 1, theme: theme, horizontalPadding: 6.5, verticalPadding: 2, fontSize: 9) { projectSortMode = 1 }
                }
                .padding(1.5)
                .background(theme.surface2, in: Capsule())
            }

            if sortedProjects.isEmpty {
                emptyHint("暂无项目用量记录")
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 6.2) {
                        ForEach(sortedProjects) { proj in
                            ProjectUsageRowView(
                                proj: proj,
                                providerFilter: engine.providerFilter,
                                theme: theme
                            )
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(maxHeight: .infinity)
                .mask(
                    LinearGradient(
                        stops: data.projects.count > 6
                            ? [
                                .init(color: .black, location: 0.0),
                                .init(color: .black, location: 0.90),
                                .init(color: .black.opacity(0.0), location: 1.0)
                            ]
                            : [.init(color: .black, location: 0.0), .init(color: .black, location: 1.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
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

    private func modelSliceColor(model: AIModelRowData, index: Int) -> Color {
        if model.provider == .claude {
            let amberShades: [Color] = theme.isDark
                ? [
                    Color(red: 0.955, green: 0.575, blue: 0.285), // Warm Terracotta
                    Color(red: 0.990, green: 0.705, blue: 0.365), // Soft Amber
                    Color(red: 0.885, green: 0.455, blue: 0.235), // Burnt Sienna
                    Color(red: 0.965, green: 0.635, blue: 0.425)  // Peach Coral
                ]
                : [
                    Color(red: 0.835, green: 0.425, blue: 0.135), // Deep Terracotta
                    Color(red: 0.910, green: 0.535, blue: 0.165), // Warm Amber
                    Color(red: 0.745, green: 0.345, blue: 0.115), // Rust Orange
                    Color(red: 0.875, green: 0.485, blue: 0.265)  // Clay Coral
                ]
            return amberShades[index % amberShades.count]
        } else if model.provider == .gemini {
            let violetShades: [Color] = theme.isDark
                ? [
                    Color(red: 0.685, green: 0.545, blue: 0.990), // Vivid Violet
                    Color(red: 0.815, green: 0.505, blue: 0.985), // Bright Orchid
                    Color(red: 0.560, green: 0.485, blue: 0.975), // Deep Iris
                    Color(red: 0.760, green: 0.630, blue: 0.995), // Soft Lavender
                    Color(red: 0.630, green: 0.410, blue: 0.930)  // Royal Amethyst
                ]
                : [
                    Color(red: 0.545, green: 0.345, blue: 0.965), // Vivid Violet
                    Color(red: 0.685, green: 0.285, blue: 0.925), // Rich Orchid
                    Color(red: 0.435, green: 0.315, blue: 0.915), // Deep Iris
                    Color(red: 0.615, green: 0.455, blue: 0.975), // Medium Lavender
                    Color(red: 0.505, green: 0.245, blue: 0.840)  // Royal Amethyst
                ]
            return violetShades[index % violetShades.count]
        } else {
            let emeraldPalette: [Color] = theme.isDark
                ? [
                    Color(red: 0.133, green: 0.773, blue: 0.545), // Pure Emerald
                    Color(red: 0.260, green: 0.865, blue: 0.655), // Bright Mint
                    Color(red: 0.085, green: 0.650, blue: 0.470), // Forest Emerald
                    Color(red: 0.365, green: 0.875, blue: 0.520), // Spring Green
                    Color(red: 0.145, green: 0.760, blue: 0.665), // Jade Green
                    Color(red: 0.220, green: 0.695, blue: 0.410)  // Moss Emerald
                ]
                : [
                    Color(red: 0.020, green: 0.588, blue: 0.412), // Pure Emerald
                    Color(red: 0.065, green: 0.705, blue: 0.505), // Vivid Mint
                    Color(red: 0.015, green: 0.465, blue: 0.335), // Deep Forest
                    Color(red: 0.135, green: 0.665, blue: 0.365), // Leaf Emerald
                    Color(red: 0.045, green: 0.595, blue: 0.535), // Rich Jade
                    Color(red: 0.195, green: 0.745, blue: 0.545)  // Seafoam Green
                ]
            return emeraldPalette[index % emeraldPalette.count]
        }
    }

    private func providerColor(_ provider: AIProvider) -> Color {
        switch provider {
        case .gpt: return theme.emerald
        case .gemini: return theme.violet
        case .claude: return theme.amber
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
}

// MARK: - Project Usage Row with Concrete Values, Active Date, & Per-Day Strip Hover Tooltip

private struct ProjectUsageRowView: View {
    let proj: AIProjectUsageRow
    let providerFilter: ProviderFilter
    let theme: PulsePalette

    private static let shortDateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM/dd"
        return f
    }()

    private var recencyBadge: String {
        let cal = Calendar.current
        if cal.isDateInToday(proj.lastActiveAt) { return "今天" }
        if cal.isDateInYesterday(proj.lastActiveAt) { return "昨天" }
        return Self.shortDateFmt.string(from: proj.lastActiveAt)
    }

    var body: some View {
        VStack(spacing: 2.5) {
            HStack(spacing: 2.5) {
                HStack(spacing: 1.5) {
                    ForEach(proj.providers) { p in
                        let pColor: Color = p == .gpt ? theme.emerald : (p == .claude ? theme.amber : theme.violet)
                        Text(p.rawValue)
                            .font(.system(size: 6.6, weight: .bold))
                            .foregroundStyle(pColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 2.8)
                            .padding(.vertical, 0.5)
                            .background(pColor.opacity(0.13), in: Capsule())
                    }
                }
                .fixedSize(horizontal: true, vertical: false)

                if let host = proj.host, !host.isEmpty {
                    Text(host)
                        .font(.system(size: 6.6, weight: .medium))
                        .foregroundStyle(theme.text2)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 2.8)
                        .padding(.vertical, 0.5)
                        .background(theme.surface2, in: Capsule())
                }

                Text(proj.name)
                    .font(.system(size: 9.0, weight: .medium))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.74)
                    .truncationMode(.tail)
                    .layoutPriority(-1)

                Spacer(minLength: 1.5)

                Text(recencyBadge)
                    .font(.system(size: 7.4))
                    .monospacedDigit()
                    .foregroundStyle(theme.text3)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Text("\(AIFormatters.shortTokens(proj.tokens)) · \(AIFormatters.shortUSD(proj.costUSD))")
                    .font(.system(size: 8.1, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.text2)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Canvas { ctx, size in
                let n = proj.daily.count
                guard n > 0, size.width > 4 else { return }
                let gap: CGFloat = 1.5
                let cellW = max(1.0, (size.width - gap * CGFloat(max(1, n - 1))) / CGFloat(max(1, n)))
                let stepX = cellW + gap
                let pMax = Double(max(1, proj.daily.map(\.totalTokens).max() ?? 1))
                for i in 0..<n {
                    let x = CGFloat(i) * stepX
                    let rect = CGRect(x: x, y: 0, width: cellW, height: size.height)
                    let path = Path(roundedRect: rect, cornerRadius: 1.5, style: .continuous)
                    let d = proj.daily[i]
                    let tot = d.totalTokens
                    if tot > 0 {
                        let color: Color
                        switch providerFilter {
                        case .gpt: color = theme.emerald
                        case .gemini: color = theme.violet
                        case .claude: color = theme.amber
                        case .all:
                            color = AIProviderBlend.mixColor(
                                gpt: Double(d.gptTokens),
                                gemini: Double(d.geminiTokens),
                                claude: Double(d.claudeTokens),
                                isDark: theme.isDark,
                                defaultFilter: .all
                            )
                        }
                        let intensity = max(0.28, min(1.0, pow(Double(tot) / pMax, 0.55)))
                        ctx.fill(path, with: .color(color.opacity(intensity)))
                    } else {
                        ctx.fill(path, with: .color(theme.surface2))
                    }
                }
            }
            .frame(height: 5.5)
        }
    }
}

// MARK: - Rock-Solid Pure AppKit NSScrollView Heatmap (<400 KB Memory, Zero Blank Bug, Native Hover Tooltip)

private final class HeatmapScrollContainerView: NSScrollView {
    var lastLaidOutSize: NSSize = .zero
    var onViewportResized: ((NSSize) -> Void)?

    override func layout() {
        super.layout()
        let sz = bounds.size
        if sz.width > 10 && sz.height > 10 &&
            (abs(sz.width - lastLaidOutSize.width) > 0.5 || abs(sz.height - lastLaidOutSize.height) > 0.5) {
            lastLaidOutSize = sz
            onViewportResized?(sz)
        }
    }
}

private struct NativeHeatmapScrollView: NSViewRepresentable {
    let dayLabels: [String]
    let flatCells: [HeatmapCellMetrics]
    let metric: Int
    let maxValue: Double
    let maxGptValue: Double
    let maxGeminiValue: Double
    let maxClaudeValue: Double
    let providerFilter: ProviderFilter
    @Binding var hoveredCell: (day: Int, slot: Int)?
    @Binding var selectedDay: Int?
    let theme: PulsePalette

    func makeNSView(context: Context) -> HeatmapScrollContainerView {
        let sv = HeatmapScrollContainerView()
        sv.drawsBackground = false
        sv.hasHorizontalScroller = false
        sv.hasVerticalScroller = false
        sv.autohidesScrollers = true
        sv.borderType = .noBorder

        let doc = HeatmapDocumentNSView()
        doc.layerContentsRedrawPolicy = .duringViewResize
        sv.documentView = doc
        sv.onViewportResized = { [weak sv, weak doc] newSize in
            guard let sv, let doc else { return }
            doc.updateViewportOnly(newSize)
            Self.scrollToRightEdge(sv: sv, doc: doc)
        }
        return sv
    }

    func updateNSView(_ sv: HeatmapScrollContainerView, context: Context) {
        guard let doc = sv.documentView as? HeatmapDocumentNSView else { return }
        let hoveredBinding = $hoveredCell
        let selectedBinding = $selectedDay

        doc.onHoverChanged = { next in
            if hoveredBinding.wrappedValue?.day != next?.day || hoveredBinding.wrappedValue?.slot != next?.slot {
                hoveredBinding.wrappedValue = next
            }
        }
        doc.onSelectDay = { day in
            selectedBinding.wrappedValue = (selectedBinding.wrappedValue == day) ? nil : day
        }

        let viewportW = max(320, sv.bounds.width > 10 ? sv.bounds.width : 448)
        let viewportH = max(70, sv.bounds.height > 10 ? sv.bounds.height : 94)
        let scrollAnchorSig = "\(dayLabels.count)|\(dayLabels.last ?? "")|\(providerFilter.rawValue)"
        let shouldAnchorRight = doc.lastScrollAnchorSig != scrollAnchorSig

        doc.apply(
            dayLabels: dayLabels,
            flatCells: flatCells,
            metric: metric,
            maxValue: maxValue,
            maxGptValue: maxGptValue,
            maxGeminiValue: maxGeminiValue,
            maxClaudeValue: maxClaudeValue,
            providerFilter: providerFilter,
            hoveredCell: hoveredCell,
            selectedDay: selectedDay,
            isDark: theme.isDark,
            viewportSize: NSSize(width: viewportW, height: viewportH)
        )

        if shouldAnchorRight {
            doc.lastScrollAnchorSig = scrollAnchorSig
            Self.scrollToRightEdge(sv: sv, doc: doc)
            DispatchQueue.main.async { [weak sv, weak doc] in
                guard let sv, let doc else { return }
                Self.scrollToRightEdge(sv: sv, doc: doc)
            }
        } else {
            let clipW = sv.contentView.bounds.width > 10 ? sv.contentView.bounds.width : viewportW
            let maxOffset = max(0, doc.frame.width - clipW)
            if sv.contentView.bounds.origin.x > maxOffset + 0.5 {
                sv.contentView.scroll(to: NSPoint(x: maxOffset, y: 0))
                sv.reflectScrolledClipView(sv.contentView)
                doc.needsDisplay = true
            }
        }
    }

    private static func scrollToRightEdge(sv: NSScrollView, doc: HeatmapDocumentNSView) {
        let clipW = sv.contentView.bounds.width > 10 ? sv.contentView.bounds.width : sv.bounds.width
        guard clipW > 10 else { return }
        let maxOffset = max(0, doc.frame.width - clipW)
        sv.contentView.scroll(to: NSPoint(x: maxOffset, y: 0))
        sv.reflectScrolledClipView(sv.contentView)
        doc.needsDisplay = true
    }
}

private final class HeatmapDocumentNSView: NSView {
    override var isFlipped: Bool { true }

    var lastScrollAnchorSig: String = ""
    var onHoverChanged: (((day: Int, slot: Int)?) -> Void)?
    var onSelectDay: ((Int) -> Void)?

    private var dayLabels: [String] = []
    private var flatCells: [HeatmapCellMetrics] = []
    private var metric: Int = 0
    private var maxValue: Double = 1
    private var maxGptValue: Double = 1
    private var maxGeminiValue: Double = 1
    private var maxClaudeValue: Double = 1
    private var providerFilter: ProviderFilter = .all
    private var hoveredCell: (day: Int, slot: Int)? = nil
    private var selectedDay: Int? = nil
    private var isDark: Bool = false

    private let horizontalPad: CGFloat = 4
    private let colSpacing: CGFloat = 2.6
    private let rowSpacing: CGFloat = 2.8
    private let labelAreaH: CGFloat = 14
    private var cellW: CGFloat = 12.2
    private var cellH: CGFloat = 11
    private var gridH: CGFloat = 80
    private var trackingRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingRef = area
    }

    func updateViewportOnly(_ viewportSize: NSSize) {
        recomputeGeometry(viewportSize: viewportSize)
        needsDisplay = true
    }

    func apply(
        dayLabels: [String],
        flatCells: [HeatmapCellMetrics],
        metric: Int,
        maxValue: Double,
        maxGptValue: Double,
        maxGeminiValue: Double,
        maxClaudeValue: Double,
        providerFilter: ProviderFilter,
        hoveredCell: (day: Int, slot: Int)?,
        selectedDay: Int?,
        isDark: Bool,
        viewportSize: NSSize
    ) {
        self.dayLabels = dayLabels
        self.flatCells = flatCells
        self.metric = metric
        self.maxValue = max(1e-6, maxValue)
        self.maxGptValue = max(1e-6, maxGptValue)
        self.maxGeminiValue = max(1e-6, maxGeminiValue)
        self.maxClaudeValue = max(1e-6, maxClaudeValue)
        self.providerFilter = providerFilter
        self.hoveredCell = hoveredCell
        self.selectedDay = selectedDay
        self.isDark = isDark

        recomputeGeometry(viewportSize: viewportSize)
        needsDisplay = true
    }

    private func recomputeGeometry(viewportSize: NSSize) {
        let days = dayLabels.count
        gridH = max(36, viewportSize.height - labelAreaH)
        cellH = max(5, (gridH - rowSpacing * 5) / 6.0)
        let availW = max(40, viewportSize.width - horizontalPad * 2)
        let minFillW = (availW - colSpacing * CGFloat(max(1, days - 1))) / CGFloat(max(1, days))
        // Up to 30 days fit cleanly inside one 448pt viewport without horizontal scrolling or edge label clipping
        cellW = max(12.2, minFillW)

        let totalW = max(
            viewportSize.width,
            horizontalPad * 2 + CGFloat(max(1, days)) * cellW + CGFloat(max(0, days - 1)) * colSpacing
        )
        let targetSize = NSSize(width: ceil(totalW), height: viewportSize.height)
        if abs(frame.width - targetSize.width) > 0.5 || abs(frame.height - targetSize.height) > 0.5 {
            setFrameSize(targetSize)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let days = dayLabels.count
        guard days > 0, flatCells.count == days * 6, let cg = NSGraphicsContext.current?.cgContext else { return }

        let stepX = cellW + colSpacing
        let stepY = cellH + rowSpacing
        let emptyFill: NSColor = isDark
            ? NSColor(calibratedRed: 0.122, green: 0.165, blue: 0.235, alpha: 1.0)
            : NSColor(calibratedRed: 0.945, green: 0.961, blue: 0.976, alpha: 1.0)
        let hoverStroke: NSColor = isDark
            ? NSColor(calibratedRed: 0.945, green: 0.961, blue: 0.976, alpha: 1.0)
            : NSColor(calibratedRed: 0.059, green: 0.090, blue: 0.165, alpha: 1.0)
        let tickTextColor: NSColor = isDark
            ? NSColor(calibratedRed: 0.435, green: 0.498, blue: 0.592, alpha: 1.0)
            : NSColor(calibratedRed: 0.580, green: 0.639, blue: 0.722, alpha: 1.0)
        let tickFont = NSFont.monospacedDigitSystemFont(ofSize: 7.8, weight: .regular)

        let minDay = max(0, Int(floor((dirtyRect.minX - horizontalPad) / stepX)) - 2)
        let maxDay = min(days - 1, Int(ceil((dirtyRect.maxX - horizontalPad) / stepX)) + 2)
        guard minDay <= maxDay else { return }

        for day in minDay...maxDay {
            let x = horizontalPad + CGFloat(day) * stepX
            let isDaySelected = (selectedDay == day)
            let distFromEnd = (days - 1) - day
            let showTick = (distFromEnd % 7 == 0) || day == 0

            for slot in 0..<6 {
                let y = CGFloat(slot) * stepY
                let rect = CGRect(x: x, y: y, width: cellW, height: cellH)
                let path = CGPath(roundedRect: rect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
                let pair = flatCells[day * 6 + slot].pair(for: metric)
                let val = pair.total

                cg.setFillColor(emptyFill.cgColor)
                cg.addPath(path)
                cg.fillPath()

                if val > 0 {
                    let baseColor = AIProviderBlend.heatmapCellNSColor(
                        gpt: pair.gpt,
                        gemini: pair.gemini,
                        claude: pair.claude,
                        isDark: isDark,
                        filter: providerFilter
                    )
                    let relIntensity: Double
                    if providerFilter == .all {
                        let gRel = pair.gpt / maxGptValue
                        let mRel = pair.gemini / maxGeminiValue
                        let cRel = pair.claude / maxClaudeValue
                        relIntensity = min(1.0, max(val / maxValue, max(gRel * 0.88, max(mRel * 0.90, cRel * 0.90))))
                    } else {
                        relIntensity = min(1.0, val / maxValue)
                    }
                    let norm = pow(relIntensity, 0.46)
                    cg.setFillColor(baseColor.withAlphaComponent(0.32 + 0.68 * norm).cgColor)
                    cg.addPath(path)
                    cg.fillPath()
                }

                let isHover = (hoveredCell?.day == day && hoveredCell?.slot == slot)
                if isHover {
                    cg.setStrokeColor(hoverStroke.cgColor)
                    cg.setLineWidth(1.1)
                    cg.addPath(path)
                    cg.strokePath()
                } else if isDaySelected {
                    let selColor = AIProviderBlend.heatmapCellNSColor(
                        gpt: pair.gpt,
                        gemini: pair.gemini,
                        claude: pair.claude,
                        isDark: isDark,
                        filter: providerFilter
                    )
                    cg.setStrokeColor(selColor.withAlphaComponent(0.85).cgColor)
                    cg.setLineWidth(0.9)
                    cg.addPath(path)
                    cg.strokePath()
                }
            }

            let remToNextTick = distFromEnd % 7
            if showTick && (day == 0 ? (remToNextTick == 0 || remToNextTick >= 4) : true) {
                let labelStr = dayLabels[day] as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: tickFont,
                    .foregroundColor: isDaySelected ? hoverStroke : tickTextColor
                ]
                let sz = labelStr.size(withAttributes: attrs)
                let labelY = gridH + 2.0
                let labelX: CGFloat
                if day == days - 1 {
                    labelX = x + cellW - sz.width
                } else if day == 0 {
                    labelX = x
                } else {
                    labelX = x + (cellW - sz.width) * 0.5
                }
                labelStr.draw(at: NSPoint(x: labelX, y: labelY), withAttributes: attrs)
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        guard let hit = hitCell(at: loc) else {
            clearHover()
            return
        }
        if hoveredCell?.day != hit.day || hoveredCell?.slot != hit.slot {
            hoveredCell = hit
            needsDisplay = true
            onHoverChanged?(hit)
        }
        showCellTooltip(day: hit.day, slot: hit.slot)
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
    }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        let days = dayLabels.count
        let stepX = cellW + colSpacing
        let relX = loc.x - horizontalPad
        guard days > 0, relX >= 0 else { return }
        let d = Int(relX / stepX)
        if d >= 0 && d < days {
            onSelectDay?(d)
        }
    }

    private func hitCell(at loc: NSPoint) -> (day: Int, slot: Int)? {
        let days = dayLabels.count
        guard days > 0, flatCells.count == days * 6, loc.y >= 0, loc.y <= gridH else { return nil }
        let stepX = cellW + colSpacing
        let stepY = cellH + rowSpacing
        let relX = loc.x - horizontalPad
        guard relX >= 0 else { return nil }
        let d = Int(relX / stepX)
        let s = Int(loc.y / stepY)
        guard d >= 0 && d < days, s >= 0 && s < 6 else { return nil }
        return (d, s)
    }

    private func clearHover() {
        if hoveredCell != nil {
            hoveredCell = nil
            needsDisplay = true
            onHoverChanged?(nil)
        }
        FloatingTooltip.shared.hide(ownerID: "ai.heatmap")
    }

    private func showCellTooltip(day: Int, slot: Int) {
        guard day >= 0, day < dayLabels.count, slot >= 0, slot < 6, day * 6 + slot < flatCells.count else { return }
        let c = flatCells[day * 6 + slot]
        let slotStart = slot * 4
        let timeStr = String(format: "%02d:00–%02d:00", slotStart, slotStart + 4)
        let totTok = Int((c.gptTokens + c.geminiTokens + c.claudeTokens).rounded())
        let totReq = Int((c.gptRequests + c.geminiRequests + c.claudeRequests).rounded())
        let totCost = c.gptCost + c.geminiCost + c.claudeCost

        let gColor = AIProviderBlend.nsEmerald(isDark: isDark)
        let mColor = AIProviderBlend.nsViolet(isDark: isDark)
        let cColor = AIProviderBlend.nsAmber(isDark: isDark)

        var lines: [TooltipDetailLine] = [
            TooltipDetailLine("\(dayLabels[day]) \(timeStr)", bold: true)
        ]
        if totTok == 0 && totReq == 0 {
            lines.append(TooltipDetailLine("该时段无调用记录"))
        } else {
            switch providerFilter {
            case .gpt:
                lines.append(
                    TooltipDetailLine(
                        "GPT: \(AIFormatters.compactUSD(c.gptCost)) · \(AIFormatters.tokens(Int(c.gptTokens.rounded()))) · \(Int(c.gptRequests.rounded())) 次",
                        color: gColor
                    )
                )
            case .gemini:
                lines.append(
                    TooltipDetailLine(
                        "Gemini: \(AIFormatters.compactUSD(c.geminiCost)) · \(AIFormatters.tokens(Int(c.geminiTokens.rounded()))) · \(Int(c.geminiRequests.rounded())) 次",
                        color: mColor
                    )
                )
            case .claude:
                lines.append(
                    TooltipDetailLine(
                        "Claude: \(AIFormatters.compactUSD(c.claudeCost)) · \(AIFormatters.tokens(Int(c.claudeTokens.rounded()))) · \(Int(c.claudeRequests.rounded())) 次",
                        color: cColor
                    )
                )
            case .all:
                var providerLines: [TooltipDetailLine] = []
                let gptTok = Int(c.gptTokens.rounded())
                let gptReq = Int(c.gptRequests.rounded())
                if gptTok > 0 || gptReq > 0 || c.gptCost > 0 {
                    providerLines.append(
                        TooltipDetailLine(
                            "GPT: \(AIFormatters.compactUSD(c.gptCost)) · \(AIFormatters.tokens(gptTok)) · \(gptReq) 次",
                            color: gColor
                        )
                    )
                }
                let gemTok = Int(c.geminiTokens.rounded())
                let gemReq = Int(c.geminiRequests.rounded())
                if gemTok > 0 || gemReq > 0 || c.geminiCost > 0 {
                    providerLines.append(
                        TooltipDetailLine(
                            "Gemini: \(AIFormatters.compactUSD(c.geminiCost)) · \(AIFormatters.tokens(gemTok)) · \(gemReq) 次",
                            color: mColor
                        )
                    )
                }
                let cldTok = Int(c.claudeTokens.rounded())
                let cldReq = Int(c.claudeRequests.rounded())
                if cldTok > 0 || cldReq > 0 || c.claudeCost > 0 {
                    providerLines.append(
                        TooltipDetailLine(
                            "Claude: \(AIFormatters.compactUSD(c.claudeCost)) · \(AIFormatters.tokens(cldTok)) · \(cldReq) 次",
                            color: cColor
                        )
                    )
                }
                if providerLines.count > 1 {
                    lines.append(TooltipDetailLine("合计: \(AIFormatters.compactUSD(totCost)) · \(AIFormatters.tokens(totTok)) · \(totReq) 次"))
                }
                lines.append(contentsOf: providerLines)
            }
        }
        FloatingTooltip.shared.showLines(lines, ownerID: "ai.heatmap", isDark: isDark)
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
            if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
        .onDisappear {
            if isHovered {
                isHovered = false
                NSCursor.arrow.set()
            }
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
                        .background(activeTint, in: Capsule())
                        .offset(x: 3, y: -2)
                }
            }
        }
        .buttonStyle(PulsePressButtonStyle())
        .onContinuousHover { phase in
            switch phase {
            case .active:
                if !isHovered {
                    isHovered = true
                    NSCursor.pointingHand.set()
                }
                FloatingTooltip.shared.show(
                    tooltip,
                    ownerID: "ai.toolbar.ssh",
                    isDark: theme.isDark,
                    placement: .belowCursorCentered
                )
            case .ended:
                if isHovered {
                    isHovered = false
                    NSCursor.arrow.set()
                }
                FloatingTooltip.shared.hide(ownerID: "ai.toolbar.ssh")
            }
        }
        .onDisappear {
            if isHovered {
                isHovered = false
                NSCursor.arrow.set()
            }
            FloatingTooltip.shared.hide(ownerID: "ai.toolbar.ssh")
        }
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
                    Text("已启用 \(enabledCount) / \(remotes.statuses.count) 台 · 自动聚合远端模型用量")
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
        return status.lastSyncAt != nil ? theme.sky : theme.text3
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
                    Capsule().fill(status.enabled ? theme.sky : theme.text3.opacity(0.32)).frame(width: 26, height: 15)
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
            if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
        .onDisappear {
            if isHovered {
                isHovered = false
                NSCursor.arrow.set()
            }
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
                let radius = min(size.width, size.height) / 2 - 3.6
                let baseLineW: CGFloat = 5.2

                var bg = Path()
                bg.addArc(center: center, radius: radius, startAngle: .zero, endAngle: .degrees(360), clockwise: false)
                ctx.stroke(bg, with: .color(theme.surface2), lineWidth: baseLineW)

                var startDeg = -90.0
                let visibleSlices = slices.filter { ($0.value / total) * 360.0 >= 0.6 }
                for item in visibleSlices {
                    let sweep = (item.value / total) * 360.0
                    let gap = visibleSlices.count > 1 ? min(2.0, sweep * 0.20) : 0
                    let isHighlighted = highlightedID == item.id
                    let isDimmed = highlightedID != nil && !isHighlighted
                    let strokeW: CGFloat = isHighlighted ? 6.5 : baseLineW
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
                    .font(.system(size: 9.6, weight: .bold))
                    .tracking(-0.3)
                    .monospacedDigit()
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.58)
                Text(centerBottom)
                    .font(.system(size: 6.9, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(theme.text3)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 6.5)
        }
    }
}

// MARK: - Proportional Blended Area Sparkline with Per-Bucket Hover Tooltip

private struct BlendedAreaSpark: View {
    let values: [DualSplitValue]
    let providerFilter: ProviderFilter
    let fallbackColor: Color
    let theme: PulsePalette

    var body: some View {
        Canvas { ctx, size in
            let count = values.count
            guard count >= 2, size.width > 4, size.height > 4 else { return }
            let step = size.width / CGFloat(count - 1)
            let totals = values.map(\.total)
            let maxV = max(1e-6, totals.max() ?? 1)
            let hasSignal = (totals.max() ?? 0) > 0

            var line = Path()
            var stops: [Gradient.Stop] = []
            stops.reserveCapacity(count)

            for i in 0..<count {
                let x = CGFloat(i) * step
                let v = values[i]
                let ratio = hasSignal ? CGFloat(min(1.0, max(0.0, v.total / maxV))) : 0
                let y = size.height - 1.5 - (size.height - 3.5) * ratio
                if i == 0 {
                    line.move(to: CGPoint(x: x, y: y))
                } else {
                    line.addLine(to: CGPoint(x: x, y: y))
                }

                let bucketColor: Color
                switch providerFilter {
                case .gpt: bucketColor = theme.emerald
                case .gemini: bucketColor = theme.violet
                case .claude: bucketColor = theme.amber
                case .all:
                    bucketColor = v.total > 0
                        ? AIProviderBlend.mixColor(gpt: v.gpt, gemini: v.gemini, claude: v.claude, isDark: theme.isDark, defaultFilter: .all)
                        : fallbackColor
                }
                stops.append(Gradient.Stop(color: bucketColor, location: CGFloat(i) / CGFloat(count - 1)))
            }

            let horizGrad = Gradient(stops: stops)

            if hasSignal {
                var area = line
                area.addLine(to: CGPoint(x: size.width, y: size.height))
                area.addLine(to: CGPoint(x: 0, y: size.height))
                area.closeSubpath()
                let fillStops = stops.map { Gradient.Stop(color: $0.color.opacity(0.20), location: $0.location) }
                ctx.fill(
                    area,
                    with: .linearGradient(
                        Gradient(stops: fillStops),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: size.width, y: 0)
                    )
                )
            }

            ctx.stroke(
                line,
                with: hasSignal
                    ? .linearGradient(horizGrad, startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: size.width, y: 0))
                    : .color(fallbackColor.opacity(0.28)),
                style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round)
            )
        }
    }
}
