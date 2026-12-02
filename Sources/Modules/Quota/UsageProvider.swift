// UsageProvider.swift — 用量数据源 Provider 协议 + 路径白名单 + zstd 检测
//
// 依据：技术方案 v0.2 §2.6（Provider 协议）、v0.4 差异 4（白名单）、
//       v0.5 差异 5（白名单写入方案）、v0.6 差异 4（zstd 三态检测）。
//
// 硬约束：
// - 根路径硬编码，不向上遍历（v0.5 差异 5.3）
// - 后缀过滤：Claude 只读 *.jsonl；Codex 只读 *.jsonl + *.jsonl.zst
// - 显式禁读凭据文件（forbiddenFiles）
// - 不缓存 token 明文，不输出对话内容

import Foundation

// MARK: - Provider 协议

@MainActor
protocol UsageProvider: AnyObject {
    var source: UsageSource { get }
    var displayName: String { get }

    /// CLI 是否可用（已装、有记录、Codex 缺 zstd → false）
    var isAvailable: Bool { get }

    /// 不可用原因（isAvailable=false 时给）
    var unavailableReason: String? { get }

    /// 全量扫描，返回 UsageRecord 列表（per-response delta，带 timestamp）。
    /// 每次调用重算（算法 B）。MVP 不做增量。
    func scanAll() -> [UsageRecord]

    /// 整段历史总额（Claude 用 cost-state 末条相加；Codex 无，返回 nil）
    func totalHistoryCostUSD() -> Double?
}

// MARK: - 路径白名单（v0.5 差异 5.2）

enum UsagePathWhitelist {
    // Claude：只读 projects 下的 jsonl
    static let claudeRoot = "~/.claude/projects/"
    static let claudeGlob = "**/*.jsonl"

    // Codex：只读 sessions / archived_sessions
    static let codexRoots = [
        "~/.codex/sessions/",
        "~/.codex/archived_sessions/"
    ]
    static let codexGlobs = ["**/*.jsonl", "**/*.jsonl.zst"]

    // 显式禁读（即使路径拼接绕过也不得打开）
    static let forbiddenFiles = [
        "~/.claude/settings.json",
        "~/.claude/.credentials.json",
        "~/.claude/credentials.json",
        "~/.codex/auth.json",
        "~/.codex/config.toml"
    ]

    /// 标准化路径后比对禁读清单
    static func isForbidden(_ path: String) -> Bool {
        let expanded = path.expandingTilde
        for f in forbiddenFiles {
            if expanded == f.expandingTilde { return true }
        }
        return false
    }

    /// 判断路径是否在白名单根下
    static func isClaudeAllowed(_ path: String) -> Bool {
        let expanded = path.expandingTilde
        let root = claudeRoot.expandingTilde
        return expanded.hasPrefix(root) && expanded.hasSuffix(".jsonl")
    }

    static func isCodexAllowed(_ path: String) -> Bool {
        let expanded = path.expandingTilde
        for root in codexRoots {
            let r = root.expandingTilde
            if expanded.hasPrefix(r) {
                return expanded.hasSuffix(".jsonl") || expanded.hasSuffix(".jsonl.zst")
            }
        }
        return false
    }
}

// MARK: - zstd 检测（v0.6 差异 4）

enum ZstdAvailability: Equatable {
    case available(libPath: String)    // libzstd 可用
    case cliOnly(cliPath: String)      // 仅 zstd CLI（fallback 调 Process）
    case missing                       // 两者都没有
}

enum ZstdDetector {
    /// 启动时检测 zstd（v0.6 差异 4.2）
    static func detect() -> ZstdAvailability {
        // 1. 检测 libzstd（dlopen 确认符号）
        let libPath = "/opt/homebrew/lib/libzstd.dylib"
        if let handle = dlopen(libPath, RTLD_LAZY) {
            if dlsym(handle, "ZSTD_decompress") != nil {
                return .available(libPath: libPath)
            }
        }

        // 2. 检测 zstd CLI
        let cliPaths = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
        for p in cliPaths {
            if FileManager.default.isExecutableFile(atPath: p) {
                return .cliOnly(cliPath: p)
            }
        }
        // which fallback（简单检查 /opt/homebrew/bin/zstd 是否存在）
        _ = FileManager.default.fileExists(atPath: "/opt/homebrew/bin/zstd")

        return .missing
    }
}

// MARK: - String 扩展

extension String {
    /// ~/ 展开为绝对路径
    var expandingTilde: String {
        NSString(string: self).expandingTildeInPath
    }
}

// MARK: - 价格计算工具

enum CostCalculator {
    /// 按 token delta × PricingEntry 算单条记录的 USD 花费（v0.6 差异 2 §2.3 + v0.7 裁决 3）。
    /// 无 PricingEntry 或单价为 0 → .unavailable（显示「未计金额」）。
    static func calculateCost(
        inputTokens: Int,
        cachedInputTokens: Int,
        cacheCreation5mTokens: Int,
        cacheCreation1hTokens: Int,
        outputTokens: Int,
        thinkingTokens: Int,
        model: String,
        pricing: PricingTable
    ) -> CostEstimate {
        // unknown 模型（v0.5 差异 1）
        if model == PricingTable.unknownModel {
            return .unavailable
        }

        guard let entry = pricing.entry(for: model) else {
            // 价目表无该模型条目 → 归 unknown
            return .unavailable
        }

        // 单价全为 0 → 用户还没填，不可用
        if !entry.hasPricing {
            return .unavailable
        }

        let perMillion = 1_000_000.0
        let cost =
            Double(inputTokens)          * entry.inputPerMillion              / perMillion +
            Double(cachedInputTokens)    * entry.cachedInputPerMillion         / perMillion +
            Double(cacheCreation5mTokens) * entry.cacheCreationEphemeral5mPerMillion / perMillion +
            Double(cacheCreation1hTokens) * entry.cacheCreationEphemeral1hPerMillion / perMillion +
            Double(outputTokens - thinkingTokens) * entry.outputPerMillion    / perMillion +
            Double(thinkingTokens)       * entry.reasoningOutputPerMillion     / perMillion

        // thinkingTokens 可能 > outputTokens（防御性，不取负）
        let safeCost = max(cost, 0)
        return CostEstimate(usd: safeCost, accuracy: .estimated)
    }
}
