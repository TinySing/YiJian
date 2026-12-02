// CodexQuotaProvider.swift — Codex 官方窗口用量取数（已验证）
//
// 取数链路（一二本机实测 HTTP 200）：
// 1. 读 ~/.codex/auth.json：tokens.access_token、tokens.account_id。只读，不复制/不写回/不落盘明文/不打日志。
// 2. GET https://chatgpt.com/backend-api/wham/usage
//    header: Authorization: Bearer <access_token>、ChatGPT-Account-Id: <account_id>、Accept: application/json
// 3. 解析 rate_limit.primary_window / secondary_window：
//    used_percent、limit_window_seconds、reset_at（epoch 秒）、reset_after_seconds
//
// 失败态：文件缺失/字段缺失/401/403/超时 → unknown。
// 重试：401/403 时重读凭证再试 1 次，仍失败归 unknown；不做重试风暴。
// 缓存：60 秒；刷新失败保留上次值并标 expired。
//
// 安全：token 不落盘、不出日志、不进 UI、不刷新 token、不改 auth.json。

import Foundation

@MainActor
final class CodexQuotaProvider: QuotaWindowProvider {
    let source: UsageSource = .codex
    let displayName = "Codex"

    static let endpoint = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    static let cacheTTL: TimeInterval = 290

    var lowThresholdPercent: Double = 80

    private var cachedResult: QuotaWindowResult?
    private var cachedAt: Date?

    init(lowThresholdPercent: Double = 80) {
        self.lowThresholdPercent = lowThresholdPercent
    }

    func fetch(forceRefresh: Bool) async -> QuotaWindowResult? {
        if !forceRefresh, let cached = cachedResult, let at = cachedAt,
           Date().timeIntervalSince(at) < Self.cacheTTL {
            return cached
        }

        let result = await attemptFetch(retryOnAuthError: true)

        switch result {
        case .success(let r):
            cachedResult = r
            cachedAt = Date()
            return r

        case .failure(let msg):
            if let prev = cachedResult {
                let expired = QuotaWindowResult(
                    source: prev.source,
                    displayName: prev.displayName,
                    windows: prev.windows,
                    planType: prev.planType,
                    limitReached: prev.limitReached,
                    status: prev.status,
                    fetchedAt: prev.fetchedAt,
                    expired: true,
                    errorMessage: msg
                )
                cachedResult = expired
                return expired
            }
            let unknown = QuotaWindowResult(
                source: source,
                displayName: displayName,
                windows: [],
                planType: nil,
                limitReached: nil,
                status: .unknown,
                fetchedAt: Date(),
                expired: false,
                errorMessage: msg
            )
            cachedResult = unknown
            cachedAt = Date()
            return unknown
        }
    }

    // MARK: - 取数

    private enum FetchOutcome {
        case success(QuotaWindowResult)
        case failure(String)
    }

    private func attemptFetch(retryOnAuthError: Bool) async -> FetchOutcome {
        guard let creds = await Task.detached(priority: .utility, operation: { Self.readCredentials() }).value else {
            return .failure("未登录或凭证缺失")
        }

        let httpResult = await requestUsage(accessToken: creds.accessToken, accountId: creds.accountId)

        switch httpResult {
        case .success(let data):
            return parseResponse(data: data)

        case .authError:
            if retryOnAuthError {
                return await attemptFetch(retryOnAuthError: false)
            }
            return .failure("凭证无效或已过期")

        case .networkError(let msg):
            return .failure(msg)

        case .timeout:
            return .failure("请求超时")
        }
    }

    // MARK: - 凭证读取（只读）

    private struct CodexCredentials: Sendable {
        let accessToken: String
        let accountId: String
    }

    nonisolated private static func readCredentials() -> CodexCredentials? {
        let path = "~/.codex/auth.json".expandingTilde
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any]
        else { return nil }

        guard let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty,
              let accountId = tokens["account_id"] as? String, !accountId.isEmpty
        else { return nil }

        return CodexCredentials(accessToken: accessToken, accountId: accountId)
    }

    // MARK: - HTTP 请求

    private enum HTTPResult {
        case success(Data)
        case authError
        case networkError(String)
        case timeout
    }

    private func requestUsage(accessToken: String, accountId: String) async -> HTTPResult {
        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "GET"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 10

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return .networkError("非 HTTP 响应")
            }
            switch http.statusCode {
            case 200...299:
                return .success(data)
            case 401, 403:
                return .authError
            case 408:
                return .timeout
            default:
                return .networkError("HTTP \(http.statusCode)")
            }
        } catch let err as URLError {
            if err.code == .timedOut { return .timeout }
            return .networkError(err.localizedDescription)
        } catch {
            return .networkError(error.localizedDescription)
        }
    }

    // MARK: - 解析

    private func parseResponse(data: Data) -> FetchOutcome {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure("响应解析失败")
        }

        let planType = obj["plan_type"] as? String
        let rateLimit = obj["rate_limit"] as? [String: Any]
        let limitReached = rateLimit?["limit_reached"] as? Bool

        let primaryWindow = parseWindow(rateLimit?["primary_window"])
        let secondaryWindow = parseWindow(rateLimit?["secondary_window"])
        var windows: [UsageWindow] = []
        if let pw = primaryWindow { windows.append(pw) }
        if let sw = secondaryWindow { windows.append(sw) }

        if windows.isEmpty {
            return .failure("无窗口数据")
        }

        let status = mapStatus(windows: windows, limitReached: limitReached)

        return .success(QuotaWindowResult(
            source: source,
            displayName: displayName,
            windows: windows,
            planType: planType,
            limitReached: limitReached,
            status: status,
            fetchedAt: Date(),
            expired: false,
            errorMessage: nil
        ))
    }

    private func parseWindow(_ raw: Any?) -> UsageWindow? {
        guard let w = raw as? [String: Any] else { return nil }

        let usedPercent = (w["used_percent"] as? Double)
            ?? Double(w["used_percent"] as? Int ?? 0)
        let limitWindowSeconds = (w["limit_window_seconds"] as? Int) ?? 0

        let resetAt: Date?
        if let ra = w["reset_at"] as? Double {
            resetAt = Date(timeIntervalSince1970: ra)
        } else if let ra = w["reset_at"] as? Int {
            resetAt = Date(timeIntervalSince1970: TimeInterval(ra))
        } else if let ra = w["reset_at"] as? String, let secs = Double(ra) {
            resetAt = Date(timeIntervalSince1970: secs)
        } else {
            resetAt = nil
        }

        let resetAfterSeconds = w["reset_after_seconds"] as? Int

        guard limitWindowSeconds > 0 else { return nil }

        return UsageWindow(
            limitWindowSeconds: limitWindowSeconds,
            usedPercent: usedPercent,
            resetAt: resetAt,
            resetAfterSeconds: resetAfterSeconds
        )
    }

    // MARK: - 状态映射（四态）

    private func mapStatus(windows: [UsageWindow], limitReached: Bool?) -> QuotaStatus {
        if limitReached == true { return .overdraft }
        // v1.7：按最紧张窗口的剩余额度三档判定
        let used = windows.map(\.usedPercent).max() ?? 0
        return QuotaStatus.tier(remainingPercent: 100 - used)
    }
}
