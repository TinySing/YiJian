// ClaudeQuotaProvider.swift — Claude 官方窗口用量取数（占位，未验证）
//
// 本机 Claude Code 未登录（无 ~/.claude/.credentials.json，钥匙串无凭证），
// 接口未验证。先返回 unknown，等本机登录后再补。
// 思路（未验证）：用 Claude Code 的 OAuth 凭证调 api.anthropic.com/api/oauth/usage，
// 取 five_hour / seven_day 的 utilization、resets_at。

import Foundation

@MainActor
final class ClaudeQuotaProvider: QuotaWindowProvider {
    let source: UsageSource = .claude
    let displayName = "Claude"

    private var cachedResult: QuotaWindowResult?

    func fetch(forceRefresh: Bool) async -> QuotaWindowResult? {
        if !forceRefresh, let cached = cachedResult {
            return cached
        }
        let result = QuotaWindowResult(
            source: source,
            displayName: displayName,
            windows: [],
            planType: nil,
            limitReached: nil,
            status: .unknown,
            fetchedAt: Date(),
            expired: false,
            errorMessage: "Claude 未登录或接口未验证"
        )
        cachedResult = result
        return result
    }
}
