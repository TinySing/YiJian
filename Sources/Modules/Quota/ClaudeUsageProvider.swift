// ClaudeUsageProvider.swift — Claude Code 本地用量扫描
//
// 依据：用量数据源实测 §1-§4 + 技术方案 v0.5 差异 5（白名单）+ v0.6 差异 1-2（金额分级 + delta 算法）。
//
// 扫描范围：~/.claude/projects/**/*.jsonl（白名单，不向上遍历）。
// 禁读：settings.json / credentials.json / auth.json（v0.5 差异 5）。
//
// 数据提取：
// - type=assistant：message.usage（per-response delta）+ timestamp + message.model
//   → 每条生成一个 UsageRecord，cost = delta × PricingEntry（v0.7 裁决 3）
// - type=cost-state：totalCostUSD + hasUnknownModelCost
//   → 仅用于「整段历史总额」展示（每会话末条相加），不参与 consumedUSD（裁决 3）
//
// 金额口径（v0.6 差异 1 + v0.7 裁决 3）：
// - consumedUSD = delta × 单价（所有模型都一样，官方模型不读 cost-state）
// - cost-state 的 totalCostUSD 仅用于整段历史总额展示
// - 中转模型（hasUnknownModelCost=true）若用户未填单价 → .unavailable「未计金额」
// - 官方模型若用户未填单价 → .unavailable（用户需填入 Anthropic 官方公开单价）

import Foundation

@MainActor
final class ClaudeUsageProvider: UsageProvider {
    let source: UsageSource = .claude
    let displayName = "Claude Code"

    private(set) var isAvailable: Bool = false
    private(set) var unavailableReason: String?

    private let pricingTable: PricingTable

    init(pricingTable: PricingTable) {
        self.pricingTable = pricingTable
        checkAvailability()
    }

    private func checkAvailability() {
        let root = UsagePathWhitelist.claudeRoot.expandingTilde
        let fm = FileManager.default
        guard fm.fileExists(atPath: root) else {
            isAvailable = false
            unavailableReason = "Claude 未安装或无会话记录（\(root) 不存在）"
            return
        }
        // 检查是否有 jsonl 文件
        let jsonlFiles = findJsonlFiles()
        if jsonlFiles.isEmpty {
            isAvailable = false
            unavailableReason = "Claude 无会话记录（\(root) 下无 .jsonl 文件）"
            return
        }
        isAvailable = true
        unavailableReason = nil
    }

    // MARK: - 扫描

    func scanAll() -> [UsageRecord] {
        guard isAvailable else { return [] }

        let files = findJsonlFiles()
        var records: [UsageRecord] = []

        for fileURL in files {
            // 白名单检查
            guard UsagePathWhitelist.isClaudeAllowed(fileURL.path) else { continue }
            guard !UsagePathWhitelist.isForbidden(fileURL.path) else { continue }

            let sessionId = fileURL.deletingPathExtension().lastPathComponent
            guard let lines = readLines(from: fileURL) else { continue }

            for line in lines {
                guard !line.isEmpty,
                      let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }

                let type = obj["type"] as? String ?? ""
                if type == "assistant" {
                    if let record = parseAssistant(obj, sessionId: sessionId) {
                        records.append(record)
                    }
                }
            }
        }

        return records
    }

    /// 整段历史总额（cost-state 末条相加，仅可信会话，v0.6 差异 2 §2.2）
    func totalHistoryCostUSD() -> Double? {
        guard isAvailable else { return nil }

        let files = findJsonlFiles()
        var total: Double = 0

        for fileURL in files {
            guard UsagePathWhitelist.isClaudeAllowed(fileURL.path) else { continue }
            guard !UsagePathWhitelist.isForbidden(fileURL.path) else { continue }

            guard let lines = readLines(from: fileURL) else { continue }

            // 取最后一条 cost-state（v0.6 差异 2：最后一条 = 会话最终成本）
            var lastCostState: [String: Any]?
            for line in lines {
                guard !line.isEmpty,
                      let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { continue }
                if (obj["type"] as? String) == "cost-state" {
                    lastCostState = obj
                }
            }

            if let cs = lastCostState {
                let hasUnknown = cs["hasUnknownModelCost"] as? Bool ?? false
                // 只加可信会话（官方模型，v0.6 差异 1）
                if !hasUnknown {
                    let cost = cs["totalCostUSD"] as? Double ?? 0
                    total += cost
                }
            }
        }

        return total
    }

    // MARK: - 解析 assistant 记录

    private func parseAssistant(_ obj: [String: Any], sessionId: String) -> UsageRecord? {
        guard let message = obj["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any]
        else { return nil }

        let model = (message["model"] as? String) ?? PricingTable.unknownModel

        // timestamp（ISO8601 UTC）
        let timestampStr = obj["timestamp"] as? String ?? ""
        let timestamp = parseISO8601(timestampStr) ?? Date()

        // token 字段（实测 Q1）
        let inputTokens = (usage["input_tokens"] as? Int) ?? 0
        let outputTokens = (usage["output_tokens"] as? Int) ?? 0
        let cachedInputTokens = (usage["cache_read_input_tokens"] as? Int) ?? 0

        // cache_creation 拆分（实测 Q1）
        let cacheCreation = usage["cache_creation"] as? [String: Any]
        let cacheCreation5m = (cacheCreation?["ephemeral_5m_input_tokens"] as? Int) ?? 0
        let cacheCreation1h = (cacheCreation?["ephemeral_1h_input_tokens"] as? Int) ?? 0

        // thinking tokens（实测 Q1）
        let outputDetails = usage["output_tokens_details"] as? [String: Any]
        let thinkingTokens = (outputDetails?["thinking_tokens"] as? Int) ?? 0

        // cost = delta × PricingEntry（v0.7 裁决 3：所有模型都走 delta × 单价）
        let cost = CostCalculator.calculateCost(
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            cacheCreation5mTokens: cacheCreation5m,
            cacheCreation1hTokens: cacheCreation1h,
            outputTokens: outputTokens,
            thinkingTokens: thinkingTokens,
            model: model,
            pricing: pricingTable
        )

        return UsageRecord(
            timestamp: timestamp,
            source: .claude,
            sessionId: sessionId,
            model: model,
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            cacheCreation5mTokens: cacheCreation5m,
            cacheCreation1hTokens: cacheCreation1h,
            outputTokens: outputTokens,
            thinkingTokens: thinkingTokens,
            cost: cost
        )
    }

    // MARK: - 工具

    private func findJsonlFiles() -> [URL] {
        let root = UsagePathWhitelist.claudeRoot.expandingTilde
        let rootURL = URL(fileURLWithPath: root)
        let fm = FileManager.default

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [URL] = []
        for case let url as URL in enumerator {
            let path = url.path
            // 白名单：只读 *.jsonl，禁读凭据
            guard path.hasSuffix(".jsonl"),
                  !UsagePathWhitelist.isForbidden(path)
            else { continue }
            files.append(url)
        }
        return files.sorted { $0.path < $1.path }
    }

    private func readLines(from url: URL) -> [String]? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return content.components(separatedBy: .newlines)
    }

    private func parseISO8601(_ s: String) -> Date? {
        // Claude timestamp 格式：2026-11-19T04:02:39.036Z
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: s) { return date }
        // fallback without fractional seconds
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: s)
    }
}
