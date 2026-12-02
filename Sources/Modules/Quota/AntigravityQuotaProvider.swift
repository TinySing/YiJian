// AntigravityQuotaProvider.swift — Gemini Antigravity 额度（本地语言服务，只读）
//
// 取数链路（2026-12-01 本机实测通过）：
// 1. Antigravity 的语言服务在本机监听 127.0.0.1，端口与 CSRF token 写在
//    ~/.gemini/antigravity/daemon/hub_<port>.json（httpPort / csrfToken，每次启动会变）。
// 2. POST http://127.0.0.1:<httpPort>/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary
//    header: Connect-Protocol-Version: 1 + x-csrf-token / X-Codeium-Csrf-Token
// 3. 返回 groups[].buckets[]：window（"5h" / "weekly"）、remainingFraction、resetTime。
//    一个 provider 行内按窗口类型取最紧的一组（剩余最少），5 小时窗 + 周窗各一个环。
//
// 口径与安全：
// - 只连 127.0.0.1，不访问外网；只发送空 body，不读取、不落盘任何凭证。
// - CSRF token 只在内存里用于本次请求，不进日志、不进 UI。
// - 失败（Antigravity 没运行 / 本地服务拒绝 / 解析失败）→ unknown，不编百分比。
// - remainingFraction 是「剩余」，used = (1 - remaining) × 100；展示层再按用户口径显示剩余。

import Foundation

@MainActor
final class AntigravityQuotaProvider: QuotaWindowProvider {
    let source: UsageSource = .antigravity
    let displayName = "Antigravity"

    var lowThresholdPercent: Double = 80

    private var cachedResult: QuotaWindowResult?
    private var cachedAt: Date?
    private static let cacheTTL: TimeInterval = 290
    private static let servicePath = "exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"

    init(lowThresholdPercent: Double = 80) {
        self.lowThresholdPercent = lowThresholdPercent
    }

    func fetch(forceRefresh: Bool) async -> QuotaWindowResult? {
        if !forceRefresh, let cached = cachedResult, let at = cachedAt,
           Date().timeIntervalSince(at) < Self.cacheTTL {
            return cached
        }

        let result = await fetchOnce()

        if result.windows.isEmpty, let prev = cachedResult, !prev.windows.isEmpty {
            // 失败：保留上次值并标已过期，不把环清空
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

        cachedResult = result
        cachedAt = Date()
        return result
    }

    // MARK: - 本地服务发现

    private struct Endpoint {
        let port: Int
        let csrfToken: String
    }

    /// 按修改时间从新到旧列出本机语言服务端点（旧文件可能指向已退出的进程）
    nonisolated private static func candidateEndpoints() -> [Endpoint] {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/daemon")
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let files = items
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }

        var endpoints: [Endpoint] = []
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let port = (obj["httpPort"] as? NSNumber)?.intValue,
                  let token = obj["csrfToken"] as? String,
                  !token.isEmpty else { continue }
            endpoints.append(Endpoint(port: port, csrfToken: token))
        }
        return endpoints
    }

    // MARK: - 取数

    private func fetchOnce() async -> QuotaWindowResult {
        let (endpoints, installed) = await Task.detached(priority: .utility) {
            (Self.candidateEndpoints(), FileManager.default.fileExists(atPath: Self.installMarkerPath))
        }.value
        guard !endpoints.isEmpty else {
            return unknown(installed
                           ? "Antigravity 未运行（找不到本地服务）"
                           : "未检测到 Antigravity")
        }

        var lastMessage = "本地服务无响应"
        for endpoint in endpoints {
            guard let url = URL(string: "http://127.0.0.1:\(endpoint.port)/\(Self.servicePath)") else { continue }

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 5
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            req.setValue(endpoint.csrfToken, forHTTPHeaderField: "x-csrf-token")
            req.setValue(endpoint.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
            req.httpBody = Data("{}".utf8)

            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    lastMessage = "本地服务响应异常"
                    continue
                }
                if http.statusCode == 401 || http.statusCode == 403 {
                    lastMessage = "本地服务拒绝（未登录？）"
                    continue
                }
                guard http.statusCode == 200 else {
                    lastMessage = "本地服务返回 \(http.statusCode)"
                    continue
                }
                let parsed = parse(data: data)
                if !parsed.windows.isEmpty { return parsed }
                lastMessage = parsed.errorMessage ?? "无可用额度字段"
            } catch {
                lastMessage = "本地服务请求失败"
            }
        }

        return unknown(lastMessage)
    }

    nonisolated private static var installMarkerPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/installation_id").path
    }

    // MARK: - 解析

    private func parse(data: Data) -> QuotaWindowResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unknown("返回结构无法解析")
        }
        let response = (root["response"] as? [String: Any]) ?? root
        guard let groups = response["groups"] as? [[String: Any]], !groups.isEmpty else {
            return unknown("无可用额度字段")
        }

        // 同一窗口类型可能出现在多个模型组里（Gemini 组 / Claude+GPT 组），取最紧的那个
        var tightest: [Int: (remaining: Double, reset: Date?)] = [:]
        for group in groups {
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            for bucket in buckets {
                guard let name = bucket["window"] as? String,
                      let seconds = Self.windowSeconds(name),
                      let remaining = Self.number(bucket["remainingFraction"]) else { continue }

                let fraction = min(max(remaining, 0), 1)
                let reset = (bucket["resetTime"] as? String).flatMap(Self.parseISO8601)
                if let current = tightest[seconds] {
                    if fraction < current.remaining {
                        tightest[seconds] = (fraction, reset ?? current.reset)
                    }
                } else {
                    tightest[seconds] = (fraction, reset)
                }
            }
        }

        guard !tightest.isEmpty else {
            return unknown("无可用额度字段")
        }

        let windows: [UsageWindow] = tightest.map { seconds, value in
            let usedPercent = (1 - value.remaining) * 100
            return UsageWindow(
                limitWindowSeconds: seconds,
                usedPercent: min(max(usedPercent, 0), 999),
                resetAt: value.reset,
                resetAfterSeconds: value.reset.map { max(0, Int($0.timeIntervalSinceNow)) }
            )
        }.sorted { $0.limitWindowSeconds < $1.limitWindowSeconds }

        let worstUsed = windows.map(\.usedPercent).max() ?? 0
        return QuotaWindowResult(
            source: source,
            displayName: displayName,
            windows: windows,
            planType: nil,
            limitReached: worstUsed >= 100,
            status: status(for: worstUsed),
            fetchedAt: Date(),
            expired: false,
            errorMessage: nil
        )
    }

    /// 窗口名 → 秒（接口当前给 "5h" / "weekly"，不写死只认这两个）
    nonisolated private static func windowSeconds(_ name: String) -> Int? {
        let n = name.lowercased().trimmingCharacters(in: .whitespaces)
        switch n {
        case "weekly", "week", "7d": return 7 * 86400
        case "daily", "day", "1d":   return 86400
        default: break
        }
        if n.hasSuffix("h"), let v = Double(n.dropLast()) { return Int(v * 3600) }
        if n.hasSuffix("d"), let v = Double(n.dropLast()) { return Int(v * 86400) }
        if n.hasSuffix("m"), let v = Double(n.dropLast()) { return Int(v * 60) }
        return nil
    }

    nonisolated private static func parseISO8601(_ text: String) -> Date? {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        if let d = fmt.date(from: text) { return d }
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.date(from: text)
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
}
