// CursorQuotaProvider.swift — Cursor 官方周期用量（只读，已验证 200）
//
// 取数链路（2026-12-01 本机实测）：
// 1. 钥匙串 service = cursor-access-token（登录态由 Cursor 自己维护，本工具不刷新、不写回）
// 2. POST https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage
//    header: Authorization: Bearer <access_token>
// 3. 解析 planUsage.totalPercentUsed（已用百分比）、billingCycleStart/End（毫秒时间戳）
//
// 口径说明：
// - Cursor 只有账单周期（约 30 天）一档，没有 5 小时窗；返回几个窗口就画几个环。
// - 失败（钥匙串无凭证 / 401 / 超时 / 解析失败）→ 返回 nil 或 unknown，不编百分比。
// - token 不落盘、不进日志、不进 UI。

import Foundation

@MainActor
final class CursorQuotaProvider: QuotaWindowProvider {
    let source: UsageSource = .cursor
    let displayName = "Cursor"

    static let usageEndpoint = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage")!
    static let keychainService = "cursor-access-token"
    static let cacheTTL: TimeInterval = 290

    var lowThresholdPercent: Double = 80

    private var cachedResult: QuotaWindowResult?
    private var cachedAt: Date?
    private var cachedToken: String?

    init(lowThresholdPercent: Double = 80) {
        self.lowThresholdPercent = lowThresholdPercent
    }

    func fetch(forceRefresh: Bool) async -> QuotaWindowResult? {
        if !forceRefresh, let cached = cachedResult, let at = cachedAt,
           Date().timeIntervalSince(at) < Self.cacheTTL {
            return cached
        }

        let result = await fetchOnce()

        if result.windows.isEmpty {
            // 失败：保留上次值并标已过期
            if let prev = cachedResult, !prev.windows.isEmpty {
                let expired = QuotaWindowResult(
                    source: prev.source,
                    displayName: prev.displayName,
                    windows: prev.windows,
                    planType: prev.planType,
                    limitReached: prev.limitReached,
                    status: prev.status,
                    fetchedAt: prev.fetchedAt,
                    expired: true,
                    errorMessage: result.errorMessage
                )
                cachedResult = expired
                return expired
            }
        }

        cachedResult = result
        cachedAt = Date()
        return result
    }

    private func fetchOnce(retryOnAuthError: Bool = true) async -> QuotaWindowResult {
        guard let token = await readToken(forceReload: !retryOnAuthError) else {
            return unknown("未登录或取不到 Cursor 凭证")
        }

        var req = URLRequest(url: Self.usageEndpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data("{}".utf8)

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return unknown("响应异常")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                cachedToken = nil
                if retryOnAuthError {
                    return await fetchOnce(retryOnAuthError: false)
                }
                return unknown("凭证无效或已过期")
            }
            guard http.statusCode == 200 else {
                return unknown("接口返回 \(http.statusCode)")
            }
            return parse(data: data)
        } catch {
            return unknown("请求失败或超时")
        }
    }

    // MARK: - 解析

    private func parse(data: Data) -> QuotaWindowResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let planUsage = root["planUsage"] as? [String: Any] else {
            return unknown("返回结构无法解析")
        }

        // 已用百分比：优先 totalPercentUsed，其次用 totalSpend / (included+bonus) 兜底
        var usedPercent: Double?
        if let p = Self.number(planUsage["totalPercentUsed"]) {
            usedPercent = p
        } else if let total = Self.number(planUsage["totalSpend"]),
                  let included = Self.number(planUsage["includedSpend"]) {
            let bonus = Self.number(planUsage["bonusSpend"]) ?? 0
            let cap = included + bonus
            if cap > 0 { usedPercent = total / cap * 100 }
        }
        guard let used = usedPercent else {
            return unknown("无可用额度字段")
        }

        // 注意：Cursor 这个接口把时间戳当字符串返回，必须兼容 String
        let endMs = Self.number(root["billingCycleEnd"])
        let startMs = Self.number(root["billingCycleStart"])

        let resetAt: Date? = endMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        let cycleSeconds: Int
        if let s = startMs, let e = endMs, e > s {
            cycleSeconds = Int((e - s) / 1000)
        } else {
            cycleSeconds = 30 * 86400
        }

        let window = UsageWindow(
            limitWindowSeconds: cycleSeconds,
            usedPercent: min(max(used, 0), 999),
            resetAt: resetAt,
            resetAfterSeconds: resetAt.map { max(0, Int($0.timeIntervalSinceNow)) }
        )

        return QuotaWindowResult(
            source: source,
            displayName: displayName,
            windows: [window],
            planType: nil,
            limitReached: used >= 100,
            status: status(for: used),
            fetchedAt: Date(),
            expired: false,
            errorMessage: nil
        )
    }

    /// JSON 数字可能是 Double / NSNumber / String，统一转换
    nonisolated private static func number(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    private func status(for usedPercent: Double) -> QuotaStatus {
        // v1.7：按剩余三档
        QuotaStatus.tier(remainingPercent: 100 - usedPercent)
    }

    private func unknown(_ message: String) -> QuotaWindowResult {
        QuotaWindowResult(
            source: source,
            displayName: displayName,
            windows: [],
            planType: nil,
            limitReached: nil,
            status: .unknown,
            fetchedAt: Date(),
            expired: false,
            errorMessage: message
        )
    }

    // MARK: - 凭证（只读，不刷新、不写回）

    /// 用系统 /usr/bin/security 读钥匙串（内存缓存，401 时才重读；全程后台线程 + 超时保护，零主线程阻塞）
    private func readToken(forceReload: Bool = false) async -> String? {
        if !forceReload, let existing = cachedToken, !existing.isEmpty {
            return existing
        }
        let loaded = await Task.detached(priority: .utility) { () -> String? in
            if let cli = Self.runShortCLI(
                executable: "/usr/bin/security",
                arguments: ["find-generic-password", "-s", Self.keychainService, "-w"],
                timeout: 10
            ) {
                return cli
            }
            return Self.tokenFromCursorState()
        }.value
        cachedToken = loaded
        return loaded
    }

    /// 兜底：只读 Cursor 自己的 state.vscdb（immutable 打开，不加锁、不写回，带超时保护）
    nonisolated private static func tokenFromCursorState() -> String? {
        let db = ("~/Library/Application Support/Cursor/User/globalStorage/state.vscdb" as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: db) else { return nil }
        return runShortCLI(
            executable: "/usr/bin/sqlite3",
            arguments: ["file:\(db)?immutable=1",
                        "select value from ItemTable where key='cursorAuth/accessToken';"],
            timeout: 8
        )
    }

    nonisolated private static func runShortCLI(executable: String, arguments: [String], timeout: TimeInterval) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()

        let sem = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in sem.signal() }
        do { try p.run() } catch { return nil }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            return nil
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard p.terminationStatus == 0,
              let s = String(data: data, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
