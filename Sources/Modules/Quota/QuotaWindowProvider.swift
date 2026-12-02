// QuotaWindowProvider.swift — 额度窗口取数协议（v0.8 口径）
//
// 额度直接读 provider 官方窗口用量（百分比 + 重置倒计时）。
// 不再用「自填总额 − delta×单价」推额度。delta×单价 只用于「花费金额」（CostStore）。
//
// 状态映射（四态）：
// - 接口失败/未登录/解析失败 → unknown
// - limit_reached 或 used_percent ≥ 100 → overdraft
// - used_percent ≥ 阈值（默认 80%）→ low
// - 否则 active
//
// 聚合：有数据的 CLI 取最严重，全无数据 unknown。优先级 overdraft > low > unknown > active。
// 安全：token 只读不落盘、不进日志、不进 UI、不刷新、不写回凭证文件。

import Foundation

// MARK: - Provider 协议

@MainActor
protocol QuotaWindowProvider: AnyObject {
    var source: UsageSource { get }
    var displayName: String { get }

    /// 拉取窗口用量。成功返回 result，失败返回 nil（由调用方映射 unknown）。
    /// 内部含 60 秒缓存；forceRefresh = true 时跳过缓存。
    func fetch(forceRefresh: Bool) async -> QuotaWindowResult?
}
