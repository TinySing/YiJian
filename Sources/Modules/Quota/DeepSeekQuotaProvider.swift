// DeepSeekQuotaProvider.swift — DeepSeek 官方账户余额查询（GET /user/balance）
//
// 官方公开文档接口，免费调用、不扣 token、无风控风险：
//   GET https://api.deepseek.com/user/balance
//   Authorization: Bearer <API_KEY>
//
// 安全与密钥管理：
// - API Key 通过系统 /usr/bin/security（stdin 模式，不暴露于进程参数）存入 macOS 登录钥匙串；
// - 因为由系统签名的 /usr/bin/security 写入并读取，重编 ad-hoc App 不会失效、不反复弹密码框；
// - 不落盘明文 JSON、不打日志、不回显明文；只请求 /user/balance，绝不调用推理接口。

import Foundation

enum DeepSeekKeychainStore {
    static let service = "com.user.mactool.deepseek"
    static let account = "api-key"

    /// 通过 /usr/bin/security -i（stdin 传入）写入登录钥匙串，不出现在命令行参数中
    static func save(apiKey: String) -> Bool {
        let cleaned = apiKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        guard !cleaned.isEmpty else { return false }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["-i"]

        let inPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = Pipe()
        process.standardError = Pipe()

        do {
            try process.run()
        } catch {
            return false
        }

        let cmd = "add-generic-password -U -a \"\(account)\" -s \"\(service)\" -w \"\(cleaned)\"\n"
        if let data = cmd.data(using: .utf8) {
            inPipe.fileHandleForWriting.write(data)
        }
        try? inPipe.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    static func load() -> String? {
        if let env = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-a", account, "-s", service, "-w"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()

        let sem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in sem.signal() }
        do { try process.run() } catch { return nil }
        if sem.wait(timeout: .now() + 10) == .timedOut {
            process.terminate()
            return nil
        }

        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0,
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func delete() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["delete-generic-password", "-a", account, "-s", service]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }

    static func hasKey() -> Bool {
        load() != nil
    }
}

// MARK: - 官网近 7 天消费明细 cURL 钥匙串存储（platform.deepseek.com/api/v0/usage/by_api_key/cost）

enum DeepSeekUsageCurlKeychainStore {
    static let service = "com.user.mactool.deepseek"
    static let account = "usage-curl"

    static func save(_ request: ParsedCurlRequest) -> Bool {
        guard let json = try? JSONEncoder().encode(request) else { return false }
        let b64 = json.base64EncodedString()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["-i"]

        let inPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = Pipe()
        process.standardError = Pipe()

        do { try process.run() } catch { return false }
        let cmd = "add-generic-password -U -a \"\(account)\" -s \"\(service)\" -w \"\(b64)\"\n"
        if let data = cmd.data(using: .utf8) {
            inPipe.fileHandleForWriting.write(data)
        }
        try? inPipe.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    static func load() -> ParsedCurlRequest? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-a", account, "-s", service, "-w"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()

        let sem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in sem.signal() }
        do { try process.run() } catch { return nil }
        if sem.wait(timeout: .now() + 10) == .timedOut {
            process.terminate()
            return nil
        }

        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0,
              let str = String(data: data, encoding: .utf8),
              let decoded = Data(base64Encoded: str.trimmingCharacters(in: .whitespacesAndNewlines)),
              let req = try? JSONDecoder().decode(ParsedCurlRequest.self, from: decoded) else {
            return nil
        }
        return req
    }

    static func delete() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["delete-generic-password", "-a", account, "-s", service]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }

    static func hasConfig() -> Bool {
        load() != nil
    }
}

@MainActor
final class DeepSeekQuotaProvider: QuotaWindowProvider {
    let source: UsageSource = .deepseek
    let displayName = "DeepSeek"

    static let endpoint = URL(string: "https://api.deepseek.com/user/balance")!
    static let cacheTTL: TimeInterval = 290

    var lowThresholdPercent: Double = 80

    private var cachedResult: QuotaWindowResult?
    private var cachedAt: Date?
    private var cachedAPIKey: String?
    private var cachedUsageCurl: ParsedCurlRequest?
    private var loadedUsageCurl = false
    private let session: URLSession
    private let platformSession: URLSession

    init(lowThresholdPercent: Double = 80) {
        self.lowThresholdPercent = lowThresholdPercent
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        self.session = URLSession(
            configuration: config,
            delegate: SameHostRedirectDelegate(allowedHost: "api.deepseek.com"),
            delegateQueue: nil
        )

        let platConfig = URLSessionConfiguration.ephemeral
        platConfig.timeoutIntervalForRequest = 12
        platConfig.timeoutIntervalForResource = 20
        self.platformSession = URLSession(
            configuration: platConfig,
            delegate: SameHostRedirectDelegate(allowedHost: "platform.deepseek.com"),
            delegateQueue: nil
        )
    }

    deinit {
        session.invalidateAndCancel()
        platformSession.invalidateAndCancel()
    }

    func fetch(forceRefresh: Bool) async -> QuotaWindowResult? {
        let now = Date()
        if !forceRefresh, let cached = cachedResult, let at = cachedAt,
           Calendar.current.isDate(at, inSameDayAs: now),
           now.timeIntervalSince(at) < Self.cacheTTL {
            return cached
        }

        let result = await fetchOnce()

        if !result.hasDisplayData {
            if let prev = cachedResult, prev.hasDisplayData {
                let expired = QuotaWindowResult(
                    source: prev.source,
                    displayName: prev.displayName,
                    windows: prev.windows,
                    planType: prev.planType,
                    limitReached: prev.limitReached,
                    status: prev.status,
                    fetchedAt: prev.fetchedAt,
                    expired: true,
                    errorMessage: result.errorMessage,
                    extraQuotaText: prev.extraQuotaText,
                    balance: prev.balance
                )
                cachedResult = expired
                return expired
            }
        }

        if result.hasDisplayData {
            cachedResult = result
            cachedAt = Date()
        } else {
            cachedResult = result
            cachedAt = nil
        }
        return result
    }

    // MARK: - 请求（并发查官方 /user/balance 实时余额 + 官网 by_api_key/cost 近 7 天真实花费）

    private enum UsageFetchOutcome {
        case notConfigured
        case points([DailySpendPoint])
        case failed(String)
    }

    private func fetchOnce() async -> QuotaWindowResult {
        let key: String?
        if let existing = cachedAPIKey, !existing.isEmpty {
            key = existing
        } else {
            let loaded = await Task.detached(priority: .utility) {
                DeepSeekKeychainStore.load()
            }.value
            cachedAPIKey = loaded
            key = loaded
        }

        let usageCurl: ParsedCurlRequest?
        if loadedUsageCurl {
            usageCurl = cachedUsageCurl
        } else {
            let loaded = await Task.detached(priority: .utility) {
                DeepSeekUsageCurlKeychainStore.load()
            }.value
            cachedUsageCurl = loaded
            loadedUsageCurl = true
            usageCurl = loaded
        }

        guard let apiKey = key, !apiKey.isEmpty else {
            return unknown("未配置 API Key（请在设置中填写）")
        }

        async let balanceResult = fetchBalance(apiKey: apiKey)
        async let usageOutcome = fetchPlatformUsage7Days(curl: usageCurl)

        let balRes = await balanceResult
        let usageRes = await usageOutcome

        guard let bal = balRes.balance else {
            return balRes
        }

        let finalPoints: [DailySpendPoint]
        var extraHint: String? = nil
        switch usageRes {
        case .points(let pts) where !pts.isEmpty:
            finalPoints = pts
        case .failed(let msg):
            finalPoints = []
            extraHint = "官网 7 日明细拉取失败（\(msg)）"
        default:
            finalPoints = []
        }

        let enriched = BalanceInfo(
            currency: bal.currency,
            totalBalance: bal.totalBalance,
            toppedUpBalance: bal.toppedUpBalance,
            grantedBalance: bal.grantedBalance,
            isAvailable: bal.isAvailable,
            recentDailySpends: finalPoints
        )

        return QuotaWindowResult(
            source: balRes.source,
            displayName: balRes.displayName,
            windows: [],
            planType: balRes.planType,
            limitReached: balRes.limitReached,
            status: balRes.status,
            fetchedAt: balRes.fetchedAt,
            expired: balRes.expired,
            errorMessage: balRes.errorMessage,
            extraQuotaText: extraHint,
            balance: enriched
        )
    }

    private func fetchBalance(apiKey: String) async -> QuotaWindowResult {
        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        // 启动并发或代理抖动时自动重试 1 次（仅对网络瞬断 / 5xx 重试）
        for attempt in 0..<2 {
            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    return unknown("响应异常")
                }
                if http.statusCode == 401 || http.statusCode == 403 {
                    return unknown("API Key 无效或已失效")
                }
                if http.statusCode == 429 {
                    return unknown("请求过于频繁（429）")
                }
                if http.statusCode >= 500 && attempt == 0 {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    continue
                }
                guard http.statusCode == 200 else {
                    return unknown("接口返回 \(http.statusCode)")
                }
                return parse(data: data)
            } catch let err as URLError {
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    continue
                }
                switch err.code {
                case .timedOut:
                    return unknown("请求超时，请点重试")
                case .notConnectedToInternet, .networkConnectionLost:
                    return unknown("网络连接中断，请点重试")
                case .cannotFindHost, .cannotConnectToHost:
                    return unknown("无法连接 api.deepseek.com（请检查网络/代理）")
                case .secureConnectionFailed, .serverCertificateUntrusted:
                    return unknown("TLS 握手失败（请检查代理设置）")
                default:
                    return unknown("网络请求失败（\(err.code.rawValue)）")
                }
            } catch {
                return unknown("网络请求失败")
            }
        }
        return unknown("网络请求失败")
    }

    // MARK: - 官网近 7 天真实花费明细（platform.deepseek.com/api/v0/usage/by_api_key/cost）

    private static let bucketDayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt
    }()

    private func fetchPlatformUsage7Days(curl: ParsedCurlRequest?) async -> UsageFetchOutcome {
        guard let curl else { return .notConfigured }

        // 自动按当前时区计算最近 7 天（含今天）：[今天0点 - 6天, 明天0点)
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let endEpoch = Int(todayStart.timeIntervalSince1970) + 86400
        let startEpoch = endEpoch - 7 * 86400
        let tzOffset = TimeZone.current.secondsFromGMT()

        guard var comps = URLComponents(string: curl.url) else {
            return .failed("URL 无效")
        }
        var items = (comps.queryItems ?? []).filter { item in
            let lower = item.name.lowercased()
            return lower != "start" && lower != "end" && lower != "tz"
        }
        items.append(URLQueryItem(name: "start", value: "\(startEpoch)"))
        items.append(URLQueryItem(name: "end", value: "\(endEpoch)"))
        items.append(URLQueryItem(name: "tz", value: "\(tzOffset)"))
        comps.queryItems = items

        guard let targetURL = comps.url else {
            return .failed("URL 组装失败")
        }

        var req = URLRequest(url: targetURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 12
        req.assumesHTTP3Capable = false
        for (k, v) in curl.headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        do {
            let (data, response) = try await platformSession.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return .failed("响应异常")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return .failed("网页登录态已过期，请重新粘贴 cURL")
            }
            guard http.statusCode == 200 else {
                return .failed("HTTP \(http.statusCode)")
            }
            return parsePlatformCostResponse(data: data)
        } catch {
            return .failed("网络请求失败")
        }
    }

    private func parsePlatformCostResponse(data: Data) -> UsageFetchOutcome {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failed("返回非 JSON")
        }

        // DeepSeek 网页接口可能外层包 { code, data: { biz_code, biz_data } }，也可能直接 { biz_code, biz_data }
        let bizContainer = (root["data"] as? [String: Any]) ?? root
        if let bizCode = (bizContainer["biz_code"] as? NSNumber)?.intValue, bizCode != 0 {
            let msg = (bizContainer["biz_msg"] as? String) ?? ""
            return .failed(msg.isEmpty ? "登录态已过期（code \(bizCode)）" : msg)
        }
        if let code = (root["code"] as? NSNumber)?.intValue, code != 0 {
            let msg = (root["msg"] as? String) ?? ""
            return .failed(msg.isEmpty ? "登录态已过期（code \(code)）" : msg)
        }

        guard let bizData = (bizContainer["biz_data"] as? [String: Any]) ?? (root["biz_data"] as? [String: Any]),
              let currencies = bizData["data"] as? [[String: Any]],
              !currencies.isEmpty else {
            return .failed("未找到花费明细字段")
        }

        let chosen = currencies.first { ($0["currency"] as? String)?.uppercased() == "CNY" } ?? currencies[0]

        var totalsByEpoch: [Int: Double] = [:]

        func accumulate(_ seriesList: [[String: Any]]?) {
            guard let seriesList else { return }
            for entry in seriesList {
                guard let buckets = entry["buckets"] as? [[String: Any]] else { continue }
                for bucket in buckets {
                    guard let ts = (bucket["time"] as? NSNumber)?.intValue else { continue }
                    let cost = Self.number(bucket["cost"]) ?? 0
                    totalsByEpoch[ts, default: 0] += max(0, cost)
                }
            }
        }

        // 同时累加模型调用花费（series）与工具搜索花费（function_series），与官网图表完全一致
        accumulate(chosen["series"] as? [[String: Any]])
        accumulate(chosen["function_series"] as? [[String: Any]])

        guard !totalsByEpoch.isEmpty else {
            return .failed("无每日花费记录")
        }

        let sorted = totalsByEpoch.keys.sorted().suffix(7)
        let points: [DailySpendPoint] = sorted.map { ts in
            let dateStr = Self.bucketDayFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
            return DailySpendPoint(date: dateStr, spend: totalsByEpoch[ts] ?? 0)
        }
        return .points(points)
    }

    // MARK: - 解析

    private func parse(data: Data) -> QuotaWindowResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unknown("返回结构无法解析")
        }

        let isAvailable = (root["is_available"] as? Bool) ?? true
        guard let infos = root["balance_infos"] as? [[String: Any]], !infos.isEmpty else {
            return unknown("无余额字段")
        }

        // 优先取 CNY 币种，其次取第一条
        let chosen = infos.first { ($0["currency"] as? String)?.uppercased() == "CNY" } ?? infos[0]
        let currency = ((chosen["currency"] as? String)?.uppercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "CNY"

        guard let total = Self.number(chosen["total_balance"]) else {
            return unknown("余额字段缺失")
        }
        let toppedUp = Self.number(chosen["topped_up_balance"]) ?? 0
        let granted = Self.number(chosen["granted_balance"]) ?? 0

        let balance = BalanceInfo(
            currency: currency,
            totalBalance: total,
            toppedUpBalance: toppedUp,
            grantedBalance: granted,
            isAvailable: isAvailable,
            recentDailySpends: []
        )

        let status = Self.status(for: balance)

        return QuotaWindowResult(
            source: source,
            displayName: displayName,
            windows: [],
            planType: "API",
            limitReached: !isAvailable || total <= 0,
            status: status,
            fetchedAt: Date(),
            expired: false,
            errorMessage: nil,
            extraQuotaText: nil,
            balance: balance
        )
    }

    /// 余额型状态分档：CNY ≥20 正常 / 5–20 注意 / <5 告急；USD ≥3 正常 / 1–3 注意 / <1 告急
    nonisolated private static func status(for balance: BalanceInfo) -> QuotaStatus {
        if !balance.isAvailable || balance.totalBalance <= 0 {
            return .overdraft
        }
        let isCNY = balance.currency.uppercased() == "CNY" || balance.currency.uppercased() == "RMB"
        let okThreshold: Double = isCNY ? 20.0 : 3.0
        let lowThreshold: Double = isCNY ? 5.0 : 1.0
        if balance.totalBalance >= okThreshold { return .active }
        if balance.totalBalance >= lowThreshold { return .low }
        return .overdraft
    }

    nonisolated private static func number(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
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
