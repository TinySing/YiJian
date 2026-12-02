// QuotaModels.swift — 额度模块数据模型（v0.8 窗口口径）
//
// v0.8 裁定（覆盖 v0.5/0.6/0.7）：
// - 额度直接读 provider 官方窗口用量（百分比 + 重置倒计时），不推算、不自填总额度。
// - QuotaStatus 四态（删 notSet）：active / low / overdraft / unknown
// - unknown = 未登录 / 接口失败 / 解析失败
// - overdraft = limit_reached 或 used_percent ≥ 100
// - low = used_percent ≥ 阈值（默认 80%，可配）
// - active = 其余
// - 聚合：有数据的 CLI 取最严重，全无数据 unknown。优先级 overdraft > low > unknown > active
// - delta×单价 保留但只用于「花费金额」（CostStore），不参与额度状态。
//
// 作废口径（仅留痕，不再使用）：
// - notSet 态（已删）
// - 自填总额度 / remaining = totalAmount - consumed（已删）
// - consumedUSD 参与额度判定（已删，迁到 CostStore）

import Foundation
import SwiftUI

// MARK: - 额度状态（v0.8 四态）

/// 额度状态。由 provider 窗口 used_percent 判定，UI 只渲染颜色。
enum QuotaStatus: String, Codable, CaseIterable {
    case active      // 正常：所有窗口 used_percent < 阈值
    case low         // 偏低：任一窗口 ≥ 阈值（默认 80%）且 < 100
    case overdraft   // 已用完：limit_reached 或 used_percent ≥ 100
    case unknown     // 未登录或取不到：接口失败/未登录/解析失败

    /// 中文展示名
    var displayName: String {
        switch self {
        case .active:    return "正常"
        case .low:       return "注意"
        case .overdraft: return "告急"
        case .unknown:   return "无法统计"
        }
    }

    /// v1.7 三档：按剩余额度判定，≥60 正常，30–60 注意，<30 告急
    static func tier(remainingPercent: Double) -> QuotaStatus {
        if remainingPercent >= 60 { return .active }
        if remainingPercent >= 30 { return .low }
        return .overdraft
    }

    /// 状态色（v1.2 鲜艳版，统一从 SoftPalette 取）
    var softColor: Color {
        switch self {
        case .active:    return SoftPalette.active
        case .low:       return SoftPalette.low
        case .overdraft: return SoftPalette.overdraft
        case .unknown:   return SoftPalette.unknown
        }
    }
}

// MARK: - 窗口用量模型（v0.8）

/// 单个用量窗口（如 5 小时窗、周窗、额外额度窗）。窗口长度按 limit_window_seconds，不写死 5h/7d。
struct UsageWindow: Codable, Equatable {
    let limitWindowSeconds: Int       // 窗口长度（秒），如 18000=5h、604800=7d
    let usedPercent: Double           // 已用百分比（0-100）
    let resetAt: Date?                // 重置时刻（epoch 秒转 Date）
    let resetAfterSeconds: Int?       // 距重置剩余秒
    let customLabel: String?          // 自定义窗口短标签（如 Muse 的 "额外"）
    let customSubtitle: String?       // 自定义倒计时位说明（如 "剩 250 亿" / "永不过期"）

    init(
        limitWindowSeconds: Int,
        usedPercent: Double,
        resetAt: Date?,
        resetAfterSeconds: Int?,
        customLabel: String? = nil,
        customSubtitle: String? = nil
    ) {
        self.limitWindowSeconds = limitWindowSeconds
        self.usedPercent = usedPercent
        self.resetAt = resetAt
        self.resetAfterSeconds = resetAfterSeconds
        self.customLabel = customLabel
        self.customSubtitle = customSubtitle
    }

    /// 剩余百分比（0-100）= 100 - 已用。展示与环弧都以此为准（用户口径：看剩余，不看已用）
    var remainingPercent: Double {
        min(100, max(0, 100 - usedPercent))
    }

    /// 该窗口自身的状态（v1.7：按剩余三档，不共用 provider 汇总状态）
    var status: QuotaStatus {
        QuotaStatus.tier(remainingPercent: remainingPercent)
    }

    /// 窗口长度展示名（优先 customLabel，否则按 limit_window_seconds 推导）
    var windowLabel: String {
        if let custom = customLabel, !custom.isEmpty {
            return custom
        }
        let hours = Double(limitWindowSeconds) / 3600.0
        if hours >= 24 {
            let days = limitWindowSeconds / 86400
            return "\(days)天窗"
        } else if hours >= 1 {
            let h = Int(hours.rounded())
            return "\(h)小时窗"
        } else {
            let m = limitWindowSeconds / 60
            return "\(m)分钟窗"
        }
    }

    /// 重置倒计时展示文本（规格要求倒计时，不展示绝对日期）
    var resetCountdownText: String {
        guard let resetAt else { return "未知" }
        let secs = max(0, Int(resetAt.timeIntervalSinceNow))
        if secs >= 86400 {
            return "\(secs / 86400)天\((secs % 86400) / 3600)h"
        } else if secs >= 3600 {
            return "\(secs / 3600)h\((secs % 3600) / 60)m"
        } else {
            return "\(max(1, secs / 60))m"
        }
    }
}

/// 单日花费采样点（本地余额快照差值累计，用于折线图趋势展示）
struct DailySpendPoint: Codable, Equatable {
    let date: String   // "yyyy-MM-dd"
    var spend: Double  // 当日累计花费（≥0）
}

/// 余额型接口数据（如 DeepSeek API，按金额计费，无百分比上限）
struct BalanceInfo: Codable, Equatable {
    let currency: String          // "CNY" / "USD"
    let totalBalance: Double      // 总余额，如 93.16
    let toppedUpBalance: Double   // 充值余额
    let grantedBalance: Double    // 赠送余额
    let isAvailable: Bool         // 账号余额是否可用
    let recentDailySpends: [DailySpendPoint] // 近 7 天本地记录的每日花费

    init(
        currency: String,
        totalBalance: Double,
        toppedUpBalance: Double,
        grantedBalance: Double,
        isAvailable: Bool,
        recentDailySpends: [DailySpendPoint] = []
    ) {
        self.currency = currency
        self.totalBalance = totalBalance
        self.toppedUpBalance = toppedUpBalance
        self.grantedBalance = grantedBalance
        self.isAvailable = isAvailable
        self.recentDailySpends = recentDailySpends
    }

    var todaySpend: Double {
        recentDailySpends.last?.spend ?? 0
    }

    var recentTotalSpend: Double {
        recentDailySpends.reduce(0) { $0 + $1.spend }
    }

    var currencySymbol: String {
        switch currency.uppercased() {
        case "CNY", "RMB": return "¥"
        case "USD":        return "$"
        case "EUR":        return "€"
        default:           return "\(currency) "
        }
    }

    var formattedTotal: String {
        String(format: "%.2f", totalBalance)
    }

    var formattedToppedUp: String {
        String(format: "%.2f", toppedUpBalance)
    }

    var formattedGranted: String {
        String(format: "%.2f", grantedBalance)
    }
}

/// 按日额度消耗型接口数据（如公司内部模型平台：当日已用 / 每日上限，横向进度条展示）
struct DailySpendInfo: Codable, Equatable {
    let spent: Double             // 当日已消耗金额，如 127.40
    let dailyLimit: Double        // 每日上限，如 500.0
    let currencySymbol: String    // 默认 "¥"
    let requests: Int?            // 当日请求数（可选）
    let totalTokens: Int?         // 当日 Token 总量（可选）
    let dateString: String        // 统计日期 yyyy-MM-dd

    /// 已消耗百分比（0-100）
    var usedPercent: Double {
        guard dailyLimit > 0 else { return 0 }
        return min(100, max(0, (spent / dailyLimit) * 100.0))
    }

    /// 剩余百分比（0-100）
    var remainingPercent: Double {
        max(0, 100.0 - usedPercent)
    }

    /// 当日剩余金额
    var remainingAmount: Double {
        max(0, dailyLimit - spent)
    }

    var formattedSpent: String {
        String(format: "%.2f", spent)
    }

    var formattedCompactSpent: String {
        spent >= 100 ? String(format: "%.1f", spent) : String(format: "%.2f", spent)
    }

    var formattedRemaining: String {
        remainingAmount >= 100 ? String(format: "%.1f", remainingAmount) : String(format: "%.2f", remainingAmount)
    }

    var formattedLimit: String {
        dailyLimit.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", dailyLimit)
            : String(format: "%.1f", dailyLimit)
    }

    var formattedTokens: String? {
        guard let totalTokens, totalTokens > 0 else { return nil }
        if totalTokens >= 1_000_000_000 {
            return String(format: "%.1fB", Double(totalTokens) / 1_000_000_000)
        } else if totalTokens >= 1_000_000 {
            return String(format: "%.1fM", Double(totalTokens) / 1_000_000)
        } else if totalTokens >= 1_000 {
            return String(format: "%.1fK", Double(totalTokens) / 1_000)
        }
        return "\(totalTokens)"
    }
}

/// 单个 provider 的取数结果
struct QuotaWindowResult: Equatable {
    let source: UsageSource
    let displayName: String
    let windows: [UsageWindow]
    let planType: String?
    let limitReached: Bool?
    let status: QuotaStatus
    let fetchedAt: Date
    let expired: Bool                 // 刷新失败保留上次值时标 true
    let errorMessage: String?         // 失败原因（不暴露 token/敏感信息）
    let extraQuotaText: String?       // 额外额度文案（如 Muse top-up，独立于周额度环）
    let balance: BalanceInfo?         // 余额型数据（如 DeepSeek，不画假百分比环）
    let dailySpend: DailySpendInfo?   // 按日消耗进度条数据（如公司内部模型平台）

    var hasDisplayData: Bool {
        !windows.isEmpty || balance != nil || dailySpend != nil
    }

    init(
        source: UsageSource,
        displayName: String,
        windows: [UsageWindow],
        planType: String?,
        limitReached: Bool?,
        status: QuotaStatus,
        fetchedAt: Date,
        expired: Bool,
        errorMessage: String?,
        extraQuotaText: String? = nil,
        balance: BalanceInfo? = nil,
        dailySpend: DailySpendInfo? = nil
    ) {
        self.source = source
        self.displayName = displayName
        self.windows = windows
        self.planType = planType
        self.limitReached = limitReached
        self.status = status
        self.fetchedAt = fetchedAt
        self.expired = expired
        self.errorMessage = errorMessage
        self.extraQuotaText = extraQuotaText
        self.balance = balance
        self.dailySpend = dailySpend
    }
}

// MARK: - 用量来源

enum UsageSource: String, Codable, CaseIterable {
    case codex
    case cursor
    case antigravity
    case grokbot
    case muse
    case deepseek
    case companyModel
    case claude
    /// 花费源（OpenBot），不是额度，不参与四态聚合
    case openbot

    var displayName: String {
        switch self {
        case .codex:        return "Codex"
        case .cursor:       return "Cursor"
        case .antigravity:  return "Antigravity"
        case .grokbot:      return "Grok Bot"
        case .muse:         return "Muse"
        case .deepseek:     return "DeepSeek"
        case .companyModel: return "DeepBank"
        case .claude:       return "Claude"
        case .openbot:      return "OpenBot"
        }
    }

    /// 额度源（参与聚合、面板展示）。Claude 与 OpenBot 不统计。
    /// 顺序：Cursor → Grok Bot → Codex → Antigravity → Muse → DeepSeek → 公司模型
    static var quotaSources: [UsageSource] {
        [.cursor, .grokbot, .codex, .antigravity, .muse, .deepseek, .companyModel]
    }
}

// MARK: - 花费（OpenBot，独立于四态）

struct CostSummary: Equatable {
    let todayUSD: Double
    let last7DaysUSD: Double
    let totalUSD: Double
    let fetchedAt: Date
    let errorMessage: String?
}

// MARK: - provider 持久化配置（额度相关）

struct ProviderConfig: Codable, Identifiable, Equatable {
    var id: String { source.rawValue }
    var source: UsageSource
    var displayName: String
    var lowThresholdPercent: Double   // 默认 80
    var enabled: Bool                 // 是否纳入聚合
    var credentialPath: String        // 只读展示，如 ~/.codex/auth.json
}

struct QuotaConfigData: Codable {
    var schemaVersion: Int
    var lowThresholdPercent: Double   // 全局默认阈值
    var providers: [ProviderConfig]
}

// MARK: - 花费金额模型（独立于额度，仅展示用）

/// 花费估算（delta × 单价，仅用于「花费金额」展示，不影响额度状态）
struct CostEstimate: Codable, Equatable {
    let usd: Double
    let accuracy: Accuracy

    enum Accuracy: String, Codable {
        case exact         // 官方模型 cost-state 可信（仅历史总额）
        case estimated     // delta × 单价表
        case unavailable   // 中转/未知模型 → 「未计金额」
    }

    static let unavailable = CostEstimate(usd: 0, accuracy: .unavailable)
}

/// 单条用量记录（per-response delta，非累计）。仅用于花费金额计算。
struct UsageRecord: Codable, Identifiable {
    let id: UUID
    let timestamp: Date
    let source: UsageSource
    let sessionId: String
    let model: String
    let inputTokens: Int
    let cachedInputTokens: Int
    let cacheCreation5mTokens: Int
    let cacheCreation1hTokens: Int
    let outputTokens: Int
    let thinkingTokens: Int
    let cost: CostEstimate

    var isUnknownPricing: Bool { model == PricingTable.unknownModel }

    init(
        timestamp: Date, source: UsageSource, sessionId: String, model: String,
        inputTokens: Int, cachedInputTokens: Int,
        cacheCreation5mTokens: Int, cacheCreation1hTokens: Int,
        outputTokens: Int, thinkingTokens: Int,
        cost: CostEstimate
    ) {
        self.id = UUID()
        self.timestamp = timestamp
        self.source = source
        self.sessionId = sessionId
        self.model = model
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheCreation5mTokens = cacheCreation5mTokens
        self.cacheCreation1hTokens = cacheCreation1hTokens
        self.outputTokens = outputTokens
        self.thinkingTokens = thinkingTokens
        self.cost = cost
    }
}

// MARK: - 单价表（仅花费金额用）

struct PricingTable: Codable {
    var version: String
    var lastUpdated: Date
    var entries: [PricingEntry]

    static let unknownModel = "unknown"

    func entry(for model: String) -> PricingEntry? {
        entries.first { $0.model == model }
    }

    static var defaultClaude: PricingTable {
        PricingTable(
            version: "2026-11",
            lastUpdated: Date(),
            entries: [
                PricingEntry(model: "claude-opus-5",       inputPerMillion: 0, outputPerMillion: 0, cachedInputPerMillion: 0, cacheCreationEphemeral5mPerMillion: 0, cacheCreationEphemeral1hPerMillion: 0, reasoningOutputPerMillion: 0),
                PricingEntry(model: "claude-sonnet-5",     inputPerMillion: 0, outputPerMillion: 0, cachedInputPerMillion: 0, cacheCreationEphemeral5mPerMillion: 0, cacheCreationEphemeral1hPerMillion: 0, reasoningOutputPerMillion: 0),
                PricingEntry(model: "claude-haiku-5-5",    inputPerMillion: 0, outputPerMillion: 0, cachedInputPerMillion: 0, cacheCreationEphemeral5mPerMillion: 0, cacheCreationEphemeral1hPerMillion: 0, reasoningOutputPerMillion: 0),
            ]
        )
    }

    static var defaultCodex: PricingTable {
        PricingTable(version: "2026-11", lastUpdated: Date(), entries: [])
    }
}

struct PricingEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    var model: String
    var inputPerMillion: Double
    var outputPerMillion: Double
    var cachedInputPerMillion: Double
    var cacheCreationEphemeral5mPerMillion: Double
    var cacheCreationEphemeral1hPerMillion: Double
    var reasoningOutputPerMillion: Double

    var hasPricing: Bool {
        inputPerMillion > 0 || outputPerMillion > 0
    }
}
