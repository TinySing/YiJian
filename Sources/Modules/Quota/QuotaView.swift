// QuotaView.swift — 额度模块 SwiftUI 视图（v0.8 窗口口径 + Soft v0.7 视觉）
//
// Popover 摘要 + 面板卡片 + 设置页。
// Soft 风格：柔色（softColor）+ 双嵌套磨玻璃（SoftGlassContainer）+ MiniRingView。
// 状态四态：active / low / overdraft / unknown。

import AppKit
import SwiftUI

// MARK: - 渐变软分割线（Soft 风格，不用硬 Divider）

struct SoftDivider: View {
    var body: some View {
        LinearGradient(
            colors: [.clear, Color.white.opacity(0.08), .clear],
            startPoint: .leading, endPoint: .trailing
        )
        .frame(height: 0.5)
    }
}

// MARK: - Popover 摘要（菜单栏点开看到的额度行）

struct QuotaPopoverSummary: View {
    @ObservedObject var store: QuotaStore

    var body: some View {
        SoftGlassContainer(outerRadius: 16, innerRadius: 13, padding: 4) {
            VStack(alignment: .leading, spacing: 8) {
                // 头部
                HStack {
                    Text("AI 用量")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(SoftPalette.textSecondary)
                        .textCase(.uppercase)
                        .tracking(0.6)
                    Spacer()
                    if store.isFetching {
                        Text("刷新中…")
                            .font(.system(size: 10))
                            .foregroundStyle(SoftPalette.textTertiary)
                    } else {
                        Button {
                            Task { await store.refreshQuota(forceRefresh: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10))
                                .foregroundStyle(SoftPalette.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                SoftDivider()

                // 各 provider 行
                ForEach(UsageSource.quotaSources, id: \.self) { source in
                    if let result = store.windowResult(for: source) {
                        providerRow(result)
                    }
                }

                SoftDivider()

                // 聚合状态行
                HStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.aggregateStatus.softColor)
                            .frame(width: 7, height: 7)
                            .shadow(color: store.aggregateStatus.softColor.opacity(0.4), radius: 4)
                        Text("整体")
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.textSecondary)
                    }
                    Spacer()
                    Text(store.aggregateStatus.displayName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(store.aggregateStatus.softColor)
                }

                if let date = store.lastRefreshDate {
                    Text("截至 \(timeText(date))")
                        .font(.system(size: 9))
                        .foregroundStyle(SoftPalette.textTertiary)
                        .monospacedDigit()
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func providerRow(_ result: QuotaWindowResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(result.displayName)
                    .font(.system(size: 11, weight: .semibold))
                if let plan = result.planType {
                    Text(plan)
                        .font(.system(size: 9))
                        .foregroundStyle(SoftPalette.textTertiary)
                }
                Spacer()
                Circle()
                    .fill(result.status.softColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: result.status.softColor.opacity(0.3), radius: 3)
            }

            if let spend = result.dailySpend {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(spend.currencySymbol)\(spend.formattedCompactSpent) / \(spend.currencySymbol)\(spend.formattedLimit)")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(SoftPalette.textPrimary)
                            .monospacedDigit()
                        Spacer()
                        Text("\(Int(spend.usedPercent.rounded()))%")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(result.status.softColor)
                            .monospacedDigit()
                    }
                    HorizontalSpendBar(percent: spend.usedPercent, status: result.status, height: 6)
                }
            } else if let bal = result.balance {
                HStack(spacing: 6) {
                    Text("\(bal.currencySymbol)\(bal.formattedTotal)")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(result.status.softColor)
                        .monospacedDigit()
                    Text(bal.currency)
                        .font(.system(size: 9))
                        .foregroundStyle(SoftPalette.textSecondary)
                }
            } else if result.windows.isEmpty {
                // unknown 态：虚线小环 + 文案
                HStack(spacing: 8) {
                    Circle()
                        .stroke(result.status.softColor.opacity(0.4), style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
                        .frame(width: 28, height: 28)
                        .overlay(Text("—").font(.system(size: 10)).foregroundStyle(result.status.softColor.opacity(0.55)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("无法统计")
                            .font(.system(size: 10))
                            .foregroundStyle(result.status.softColor)
                        Text(result.errorMessage ?? "未登录或取不到")
                            .font(.system(size: 9))
                            .foregroundStyle(SoftPalette.textSecondary)
                    }
                }
            } else {
                // 有数据：每窗口一个 MiniRingView（28pt），环弧与数字都是剩余额度
                HStack(spacing: 10) {
                    ForEach(Array(result.windows.sorted { $0.limitWindowSeconds < $1.limitWindowSeconds }.enumerated()), id: \.offset) { _, w in
                        VStack(spacing: 2) {
                            MiniRingView(
                                remainingPercent: w.remainingPercent,
                                status: w.status,
                                size: 28
                            )
                            Text("剩余\(Int(w.remainingPercent))%")
                                .font(.system(size: 9, weight: .semibold, design: .rounded))
                                .foregroundStyle(w.status.softColor)
                            Text(w.windowLabel)
                                .font(.system(size: 8))
                                .foregroundStyle(SoftPalette.textTertiary)
                        }
                    }
                }
            }

            if result.expired {
                Text("已过期（上次值）")
                    .font(.system(size: 9))
                    .foregroundStyle(SoftPalette.low)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(SoftPalette.low.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(SoftPalette.low.opacity(0.15), lineWidth: 0.5)
                    )
            }
        }
        .padding(8)
        .background(Color.white.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 格式化

    private static let hhmmFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private func timeText(_ date: Date) -> String {
        Self.hhmmFormatter.string(from: date)
    }
}

// MARK: - 面板卡片（展开面板 / 悬浮窗用）

struct QuotaPanelCard: View {
    @ObservedObject var store: QuotaStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("AI 用量")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(SoftPalette.textSecondary)
                .textCase(.uppercase)
                .tracking(0.6)

            if store.windowResults.isEmpty {
                Text(store.isFetching ? "获取中…" : "未获取")
                    .font(.caption)
                    .foregroundStyle(SoftPalette.textSecondary)
            } else {
                ForEach(UsageSource.quotaSources, id: \.self) { source in
                    if let result = store.windowResult(for: source) {
                        providerCard(result)
                    }
                }

                SoftDivider()

                HStack {
                    Text("聚合")
                        .font(.system(size: 10))
                        .foregroundStyle(SoftPalette.textSecondary)
                    Spacer()
                    Text(store.aggregateStatus.displayName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(store.aggregateStatus.softColor)
                }
            }
        }
    }

    @ViewBuilder
    private func providerCard(_ result: QuotaWindowResult) -> some View {
        SoftGlassContainer(outerRadius: 12, innerRadius: 9, padding: 4) {
            HStack(spacing: 10) {
                if result.windows.isEmpty {
                    Circle()
                        .stroke(result.status.softColor.opacity(0.4), style: StrokeStyle(lineWidth: 3, dash: [3, 3]))
                        .frame(width: 44, height: 44)
                        .overlay(Text("—").font(.caption).foregroundStyle(result.status.softColor.opacity(0.55)))
                } else {
                    ForEach(Array(result.windows.sorted { $0.limitWindowSeconds < $1.limitWindowSeconds }.enumerated()), id: \.offset) { _, w in
                        RingView(
                            remainingPercent: w.remainingPercent,
                            windowLabel: w.windowLabel,
                            resetText: "重置 \(w.resetCountdownText)",
                            status: w.status,
                            size: 52
                        )
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(result.displayName)
                        .font(.system(size: 11, weight: .medium))
                    if result.windows.isEmpty {
                        Text(result.errorMessage ?? "未登录或取不到")
                            .font(.system(size: 9))
                            .foregroundStyle(SoftPalette.textSecondary)
                            .lineLimit(2)
                    } else if let plan = result.planType {
                        Text(plan)
                            .font(.system(size: 9))
                            .foregroundStyle(SoftPalette.textTertiary)
                    }
                }
                Spacer()
            }
            .padding(8)
        }
    }
}

// MARK: - 设置页（自定义深色玻璃卡片布局）

struct QuotaSettingsView: View {
    @ObservedObject var store: QuotaStore
    @State private var deepSeekKeyInput: String = ""
    @State private var editingDeepSeekKey: Bool = false
    @State private var companyCurlInput: String = ""
    @State private var companyLimitInput: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 顶部标题栏 + 刷新操作
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("AI 用量")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .foregroundStyle(SoftPalette.textPrimary)
                        if let date = store.lastRefreshDate {
                            Text("上次刷新：\(date.formatted(.dateTime.month().day().hour().minute())) · 展开面板 5 分钟防抖")
                                .font(.system(size: 11))
                                .foregroundStyle(SoftPalette.textSecondary)
                        } else {
                            Text("直读各平台官方用量与余额，凭证只读或存钥匙串")
                                .font(.system(size: 11))
                                .foregroundStyle(SoftPalette.textSecondary)
                        }
                    }

                    Spacer()

                    Button {
                        Task { await store.refreshQuota(forceRefresh: true) }
                    } label: {
                        HStack(spacing: 6) {
                            if store.isFetching {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.7)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            Text(store.isFetching ? "刷新中…" : "立即刷新")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            LinearGradient(
                                colors: [Color(hex: 0x30D158).opacity(0.85), Color(hex: 0x24A847).opacity(0.85)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isFetching)
                }
                .padding(.bottom, 2)

                // 各 provider 独立卡片（每个卡片自适应内容高度，绝不重叠）
                ForEach(UsageSource.quotaSources, id: \.self) { source in
                    providerDetailRow(source: source, result: store.windowResult(for: source))
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 36)
            .padding(.bottom, 22)
        }
    }

    @ViewBuilder
    private func providerDetailRow(source: UsageSource, result: QuotaWindowResult?) -> some View {
        let isEnabled = store.enabledSources.contains(source)
        SoftGlassContainer(outerRadius: 14, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                // 顶行：官方图标 + 名称 + 套餐 + 状态 + 开关
                HStack(spacing: 8) {
                    settingsLogoBadge(source)

                    Text(source.displayName)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(SoftPalette.textPrimary)

                    if let plan = result?.planType, !plan.isEmpty {
                        Text(plan)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(SoftPalette.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.08))
                            .clipShape(Capsule())
                    }

                    Spacer()

                    if isEnabled, let result {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(result.status.softColor)
                                .frame(width: 7, height: 7)
                                .shadow(color: result.status.softColor.opacity(0.45), radius: 3)
                            Text(result.status.displayName)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(result.status.softColor)
                        }
                    } else if !isEnabled {
                        Text("已隐藏")
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.textTertiary)
                    } else {
                        Text("未获取")
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.textSecondary)
                    }

                    Toggle("", isOn: Binding(
                        get: { store.enabledSources.contains(source) },
                        set: { store.setSource(source, enabled: $0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .padding(.leading, 4)
                }

                if isEnabled {
                    if let result, !result.windows.isEmpty {
                        HStack(spacing: 20) {
                            ForEach(Array(result.windows.sorted { $0.limitWindowSeconds < $1.limitWindowSeconds }.enumerated()), id: \.offset) { _, w in
                                RingView(
                                    remainingPercent: w.remainingPercent,
                                    windowLabel: w.windowLabel,
                                    resetText: w.customSubtitle ?? "重置 \(w.resetCountdownText)",
                                    status: w.status,
                                    size: 56
                                )
                            }
                            Spacer()
                        }
                        .padding(.top, 2)
                    } else if let result, let spend = result.dailySpend {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(spend.currencySymbol)\(spend.formattedSpent)")
                                    .font(.system(size: 22, weight: .bold, design: .rounded))
                                    .foregroundStyle(SoftPalette.spendAmountColor(for: result.status))
                                    .monospacedDigit()
                                Text("/ \(spend.currencySymbol)\(spend.formattedLimit)")
                                    .font(.system(size: 13, weight: .medium, design: .rounded))
                                    .foregroundStyle(SoftPalette.textSecondary)
                                    .monospacedDigit()
                                Spacer()
                                Text("已用 \(String(format: "%.1f%%", spend.usedPercent))")
                                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(result.status.softColor)
                                    .monospacedDigit()
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3)
                                    .background(result.status.softColor.opacity(0.14))
                                    .clipShape(Capsule())
                            }

                            HorizontalSpendBar(percent: spend.usedPercent, status: result.status, height: 10)

                            HStack(spacing: 12) {
                                Text("日期：\(spend.dateString)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(SoftPalette.textSecondary)
                                Text("剩余：\(spend.currencySymbol)\(spend.formattedRemaining)")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(SoftPalette.textPrimary)
                                if let reqs = spend.requests {
                                    Text("请求：\(reqs) 次")
                                        .font(.system(size: 11))
                                        .foregroundStyle(SoftPalette.textSecondary)
                                }
                                if let tok = spend.formattedTokens {
                                    Text("Tokens：\(tok)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(SoftPalette.textSecondary)
                                }
                                Spacer()
                            }
                            .monospacedDigit()
                        }
                        .padding(.top, 2)
                    } else if let result, let bal = result.balance {
                        let balanceColor = SoftPalette.balanceAmountColor(for: result.status, isAvailable: bal.isAvailable)
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 14) {
                                HStack(alignment: .firstTextBaseline, spacing: 2) {
                                    Text(bal.currencySymbol)
                                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                                        .foregroundStyle(balanceColor.opacity(0.85))
                                    Text(bal.formattedTotal)
                                        .font(.system(size: 24, weight: .bold, design: .rounded))
                                        .foregroundStyle(balanceColor)
                                        .monospacedDigit()
                                    Text(bal.currency)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(SoftPalette.textSecondary)
                                        .padding(.leading, 3)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(balanceColor.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(balanceColor.opacity(0.32), lineWidth: 0.75)
                                )

                                VStack(alignment: .leading, spacing: 3) {
                                    Text("充值余额：\(bal.currencySymbol)\(bal.formattedToppedUp)  ·  赠送：\(bal.currencySymbol)\(bal.formattedGranted)")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(SoftPalette.textPrimary)
                                    if !bal.recentDailySpends.isEmpty {
                                        Text("今日花费：\(bal.currencySymbol)\(String(format: "%.2f", bal.todaySpend))  ·  近 \(bal.recentDailySpends.count) 天累计：\(bal.currencySymbol)\(String(format: "%.2f", bal.recentTotalSpend))")
                                            .font(.system(size: 11))
                                            .foregroundStyle(SoftPalette.spendAmountColor(for: .active))
                                    }
                                }
                                .monospacedDigit()
                                Spacer()
                            }

                            if !bal.recentDailySpends.isEmpty {
                                SpendSparklineView(
                                    points: bal.recentDailySpends,
                                    accentColor: SoftPalette.deepSeekLogo,
                                    height: 42,
                                    showNodes: true
                                )
                            }
                        }
                        .padding(.top, 2)
                    } else {
                        let statusColor = (result?.status ?? .unknown).softColor
                        HStack(spacing: 8) {
                            Circle()
                                .stroke(statusColor.opacity(0.5), style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
                                .frame(width: 20, height: 20)
                            Text(result?.errorMessage ?? "未获取或未登录")
                                .font(.system(size: 12))
                                .foregroundStyle(SoftPalette.textSecondary)
                        }
                        .padding(.vertical, 2)
                    }

                    if let extra = result?.extraQuotaText, !extra.isEmpty {
                        Text(extra)
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.textSecondary)
                    }

                    if result?.expired == true {
                        let reason = result?.errorMessage.flatMap { $0.isEmpty ? nil : "：\($0)" } ?? ""
                        Text("上次刷新失败\(reason)，当前展示缓存值")
                            .font(.system(size: 11))
                            .foregroundStyle(SoftPalette.low)
                    }
                }

                // DeepSeek API Key 安全配置（已配置时默认收起输入框，直接提供「立即重试 / 更换 Key / 清除」）
                if source == .deepseek {
                    VStack(alignment: .leading, spacing: 8) {
                        if store.deepSeekConfigured && !editingDeepSeekKey {
                            HStack(spacing: 8) {
                                HStack(spacing: 5) {
                                    Image(systemName: "key.fill")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(SoftPalette.active)
                                    Text("已保存 API Key（钥匙串）")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(SoftPalette.textSecondary)
                                }

                                Spacer()

                                Button("立即重试") {
                                    Task { await store.refreshSingle(.deepseek, forceRefresh: true) }
                                }
                                .buttonStyle(AccentPillButtonStyle())
                                .font(.system(size: 11.5, weight: .semibold))

                                Button("更换 Key") {
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        editingDeepSeekKey = true
                                    }
                                }
                                .buttonStyle(GhostPillButtonStyle())
                                .font(.system(size: 11.5, weight: .medium))

                                Button("清除") {
                                    store.clearDeepSeekAPIKey()
                                }
                                .buttonStyle(GhostPillButtonStyle())
                                .font(.system(size: 11.5, weight: .medium))
                            }
                        } else {
                            HStack(spacing: 8) {
                                SecureField(
                                    store.deepSeekConfigured ? "输入新的 DeepSeek API Key (sk-...)" : "粘贴 DeepSeek API Key (sk-...)",
                                    text: $deepSeekKeyInput
                                )
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                                .foregroundStyle(SoftPalette.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.07))
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
                                )

                                Button("粘贴") {
                                    if let pasted = NSPasteboard.general.string(forType: .string)?
                                        .trimmingCharacters(in: .whitespacesAndNewlines),
                                       !pasted.isEmpty {
                                        deepSeekKeyInput = pasted
                                    }
                                }
                                .buttonStyle(GhostPillButtonStyle())
                                .font(.system(size: 11.5, weight: .medium))

                                Button("保存并查询") {
                                    let key = deepSeekKeyInput
                                    deepSeekKeyInput = ""
                                    editingDeepSeekKey = false
                                    store.saveDeepSeekAPIKey(key)
                                }
                                .buttonStyle(AccentPillButtonStyle(isDisabled: deepSeekKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                                .font(.system(size: 11.5, weight: .semibold))
                                .disabled(deepSeekKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                if store.deepSeekConfigured {
                                    Button("取消") {
                                        deepSeekKeyInput = ""
                                        withAnimation(.easeOut(duration: 0.15)) {
                                            editingDeepSeekKey = false
                                        }
                                    }
                                    .buttonStyle(GhostPillButtonStyle())
                                    .font(.system(size: 11.5, weight: .medium))
                                }
                            }
                        }

                        // 官网近 7 天真实花费明细 cURL 配置（与 API Key 余额互补）
                        HStack(spacing: 8) {
                            HStack(spacing: 5) {
                                Image(systemName: store.deepSeekUsageCurlConfigured ? "chart.xyaxis.line" : "waveform.path.ecg")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(store.deepSeekUsageCurlConfigured ? Color(hex: 0x7FD4FF) : SoftPalette.textTertiary)
                                Text(store.deepSeekUsageCurlConfigured ? "已接官网 7 日花费明细（自动滑动日期）" : "近 7 天花费明细（可粘贴官网 cost 接口 cURL）")
                                    .font(.system(size: 11))
                                    .foregroundStyle(SoftPalette.textSecondary)
                            }

                            Spacer()

                            Button {
                                if let pasted = NSPasteboard.general.string(forType: .string)?
                                    .trimmingCharacters(in: .whitespacesAndNewlines),
                                   !pasted.isEmpty {
                                    store.saveDeepSeekUsageCurl(pasted)
                                } else {
                                    store.saveDeepSeekUsageCurl("")
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "doc.on.clipboard")
                                        .font(.system(size: 10))
                                    Text(store.deepSeekUsageCurlConfigured ? "更新明细 cURL" : "粘贴明细 cURL")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                            }
                            .buttonStyle(AccentPillButtonStyle())

                            if store.deepSeekUsageCurlConfigured {
                                Button("清除明细") {
                                    store.clearDeepSeekUsageCurl()
                                }
                                .buttonStyle(GhostPillButtonStyle())
                                .font(.system(size: 11, weight: .medium))
                            }
                        }

                        HStack(spacing: 10) {
                            Link("打开 DeepSeek 用量页 ↗", destination: URL(string: "https://platform.deepseek.com/usage")!)
                                .font(.system(size: 11))

                            if let msg = store.deepSeekStatusMessage, !msg.isEmpty {
                                Text(msg)
                                    .font(.system(size: 11))
                                    .foregroundStyle(SoftPalette.textSecondary)
                            }
                        }
                    }
                }

                // 公司内部模型当日消耗配置（支持直接粘贴 Chrome Copy as cURL + 每日上限）
                if source == .companyModel {
                    VStack(alignment: .leading, spacing: 10) {
                        // 第一行：一键从剪贴板导入 cURL + 每日上限配置
                        HStack(spacing: 8) {
                            Button {
                                if let pasted = NSPasteboard.general.string(forType: .string)?
                                    .trimmingCharacters(in: .whitespacesAndNewlines),
                                   !pasted.isEmpty {
                                    companyCurlInput = ""
                                    store.saveCompanyModelCurl(pasted)
                                } else {
                                    store.saveCompanyModelCurl("")
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "doc.on.clipboard")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text("从剪贴板一键导入 cURL")
                                        .font(.system(size: 11.5, weight: .semibold))
                                }
                            }
                            .buttonStyle(AccentPillButtonStyle())

                            if store.companyModelConfigured {
                                Button("清除配置") {
                                    companyCurlInput = ""
                                    store.clearCompanyModelConfig()
                                }
                                .buttonStyle(GhostPillButtonStyle())
                                .font(.system(size: 11.5, weight: .medium))
                            }

                            Spacer()

                            // 每日上限输入
                            HStack(spacing: 5) {
                                Text("每日上限 ¥")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(SoftPalette.textSecondary)
                                TextField("500", text: $companyLimitInput)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .foregroundStyle(SoftPalette.textPrimary)
                                    .multilineTextAlignment(.trailing)
                                    .monospacedDigit()
                                    .frame(width: 54)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.07))
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
                                    )
                                    .onAppear {
                                        if companyLimitInput.isEmpty {
                                            let v = store.companyModelDailyLimit
                                            companyLimitInput = v.truncatingRemainder(dividingBy: 1) == 0
                                                ? String(format: "%.0f", v)
                                                : String(format: "%.1f", v)
                                        }
                                    }
                                    .onSubmit {
                                        if let num = Double(companyLimitInput.trimmingCharacters(in: .whitespaces)), num > 0 {
                                            store.updateCompanyModelDailyLimit(num)
                                        }
                                    }
                                Button("更新") {
                                    if let num = Double(companyLimitInput.trimmingCharacters(in: .whitespaces)), num > 0 {
                                        store.updateCompanyModelDailyLimit(num)
                                    }
                                }
                                .buttonStyle(GhostPillButtonStyle())
                                .font(.system(size: 11, weight: .medium))
                            }
                        }

                        // 第二行：手动粘贴输入框（支持粘贴后再点保存）
                        HStack(spacing: 8) {
                            TextField(
                                store.companyModelConfigured
                                    ? "已配置 cURL（可粘贴新 cURL 覆盖更新凭证）"
                                    : "或在此粘贴 Chrome DevTools → Copy as cURL 命令…",
                                text: $companyCurlInput
                            )
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(SoftPalette.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Color.white.opacity(0.11), lineWidth: 0.75)
                            )
                            .onSubmit {
                                let raw = companyCurlInput
                                companyCurlInput = ""
                                store.saveCompanyModelCurl(raw)
                            }

                            Button("保存并测试") {
                                let raw = companyCurlInput
                                companyCurlInput = ""
                                store.saveCompanyModelCurl(raw)
                            }
                            .buttonStyle(AccentPillButtonStyle(isDisabled: companyCurlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                            .font(.system(size: 11.5, weight: .semibold))
                            .disabled(companyCurlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        if let ep = store.companyModelEndpoint, !ep.isEmpty {
                            Text("当前接口：\(ep)（请求时自动将 start_date / end_date 替换为今日）")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(SoftPalette.textSecondary)
                                .lineLimit(2)
                        }

                        if let msg = store.companyModelStatusMessage, !msg.isEmpty {
                            Text(msg)
                                .font(.system(size: 11))
                                .foregroundStyle(SoftPalette.textSecondary)
                        }
                    }
                }

                // Muse 默认浏览器登录 + 实时同步
                if source == .muse {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Button("在浏览器登录 muse.ai") {
                                store.openMuseLogin()
                            }
                            .buttonStyle(AccentPillButtonStyle())
                            .font(.system(size: 11.5, weight: .semibold))

                            Button("立即同步刷新") {
                                store.importMuseFromBrowser()
                            }
                            .buttonStyle(GhostPillButtonStyle())
                            .font(.system(size: 11.5, weight: .medium))
                        }

                        if let msg = store.museImportMessage, !msg.isEmpty {
                            Text(msg)
                                .font(.system(size: 11))
                                .foregroundStyle(SoftPalette.textSecondary)
                        }
                    }
                }

                // Grok Bot 重新检测
                if source == .grokbot {
                    Button("检测并刷新 Grok Bot") {
                        Task { await store.refreshSingle(.grokbot, forceRefresh: true) }
                    }
                    .buttonStyle(GhostPillButtonStyle())
                    .font(.system(size: 11.5, weight: .medium))
                }

                Text("凭证：\(credentialText(for: source))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(SoftPalette.textTertiary)
            }
        }
    }

    private func settingsLogoBadge(_ source: UsageSource) -> some View {
        Group {
            if source == .companyModel {
                DeepBankTriBarIcon(size: 22)
            } else if let image = FloatQuotaSection.logoImage(source) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(FloatQuotaSection.logoColor(source).opacity(0.18))
                    Image(systemName: FloatQuotaSection.logoSymbol(source))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(FloatQuotaSection.logoColor(source))
                }
            }
        }
        .frame(width: 22, height: 22)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}


// MARK: - 凭证文案（按 source 映射，不再默认写 Claude）

func credentialText(for source: UsageSource) -> String {
    switch source {
    case .codex:       return "~/.codex/auth.json（只读）"
    case .cursor:      return "钥匙串 cursor-access-token（只读）"
    case .antigravity: return "~/.gemini/antigravity 本地服务（只读）"
    case .grokbot:     return "~/Library/Application Support/Grok Bot/sand-secrets.json + 钥匙串（只读）"
    case .muse:        return "默认浏览器登录（实时只读 Chrome / Arc / Brave / Edge Cookie）"
    case .deepseek:     return "系统钥匙串 DeepSeek API Key（仅调官方 /user/balance）"
    case .companyModel: return "系统钥匙串 cURL 配置（跨天自动替换今日日期，凭证不落盘）"
    case .claude:       return "~/.claude/.credentials.json（未验证，已不统计）"
    case .openbot:     return "openbot.db（已不统计）"
    }
}
