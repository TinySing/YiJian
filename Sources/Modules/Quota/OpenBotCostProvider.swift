// OpenBotCostProvider.swift — OpenBot 花费（只读本地会话记录）
//
// 数据源：~/.local/share/opencode/opencode.db 的 session_v2 表
//   cost (REAL, 权威金额)、time_created (毫秒时间戳)
// 只读：sqlite3 用 URI mode + immutable=1 打开，不写库、不加锁。
// 安全：只查 cost / time_created；不读 account / control_account 的 token 字段。
//
// 口径（契约 v0.9 §3.3）：
//   今日 = 本地自然日 0 点起
//   近 7 天 = 滚动 7×24 小时

import Foundation

@MainActor
final class OpenBotCostProvider {
    static let dbPath = ("~/.local/share/opencode/opencode.db" as NSString).expandingTildeInPath
    static let cacheTTL: TimeInterval = 60

    private var cached: CostSummary?
    private var cachedAt: Date?

    func fetch(forceRefresh: Bool) async -> CostSummary? {
        if !forceRefresh, let cached, let at = cachedAt,
           Date().timeIntervalSince(at) < Self.cacheTTL {
            return cached
        }

        let result = await Task.detached(priority: .utility) { Self.read() }.value
        if result.errorMessage == nil {
            cached = result
            cachedAt = Date()
            return result
        }
        // 读失败：保留上次值并标错误
        if let prev = cached {
            let expired = CostSummary(
                todayUSD: prev.todayUSD,
                last7DaysUSD: prev.last7DaysUSD,
                totalUSD: prev.totalUSD,
                fetchedAt: prev.fetchedAt,
                errorMessage: result.errorMessage
            )
            return expired
        }
        return result
    }

    nonisolated private static func read() -> CostSummary {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return CostSummary(todayUSD: 0, last7DaysUSD: 0, totalUSD: 0,
                               fetchedAt: Date(), errorMessage: "无法读取花费")
        }

        // 一次查出三个口径；CAST 防止 strftime 的 TEXT 和整数比较恒假
        let sql = """
        select
          round(sum(case when date(time_created/1000,'unixepoch','localtime') = date('now','localtime') then cost else 0 end), 2),
          round(sum(case when time_created/1000 >= CAST(strftime('%s','now','-7 days') AS INTEGER) then cost else 0 end), 2),
          round(sum(cost), 2)
        from session_v2;
        """

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["file:\(dbPath)?immutable=1", sql]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try process.run()
        } catch {
            return CostSummary(todayUSD: 0, last7DaysUSD: 0, totalUSD: 0,
                               fetchedAt: Date(), errorMessage: "无法读取花费")
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else {
            return CostSummary(todayUSD: 0, last7DaysUSD: 0, totalUSD: 0,
                               fetchedAt: Date(), errorMessage: "无法读取花费")
        }

        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|")
        guard parts.count == 3,
              let today = Double(parts[0]),
              let week = Double(parts[1]),
              let total = Double(parts[2]) else {
            return CostSummary(todayUSD: 0, last7DaysUSD: 0, totalUSD: 0,
                               fetchedAt: Date(), errorMessage: "无法读取花费")
        }

        return CostSummary(todayUSD: today, last7DaysUSD: week, totalUSD: total,
                           fetchedAt: Date(), errorMessage: nil)
    }
}
